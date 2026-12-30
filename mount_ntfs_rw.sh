#!/bin/bash
# macOS 外接 NTFS 移动硬盘读写挂载脚本（FUSE-T + ntfs-3g）
# 无需内核扩展、无需恢复模式、无需重启、无需降低系统安全策略。
#
# 原理：FUSE-T 1.2.9 提供 libfuse-t.dylib（libfuse2 兼容）与用户态 NFS 服务，
#       ntfs-3g 直接链接该库，绕过 macFUSE 内核扩展。
#
# 用法:
#   sudo bash mount_ntfs_rw.sh                   # 自动挂载所有外置 NTFS 盘为读写并自检
#   sudo bash mount_ntfs_rw.sh MyDrive           # 仅挂载指定卷名或设备号(如 disk2s1)
#   sudo bash mount_ntfs_rw.sh --force           # 脏卷强制挂载
#   sudo bash mount_ntfs_rw.sh --no-verify       # 跳过脚本内写入自检
#   插盘/重启自动挂载请运行 ntfs_autocheck.sh --install

set -uo pipefail
unset PYTHONPATH PYTHONHOME

PRIV_DIR="/opt/homebrew/var"
FUSE_LIB="/usr/local/lib/libfuse-t.dylib"
NTFS3G_SRC="/opt/homebrew/bin/ntfs-3g"
NTFS3G_FUSED="$PRIV_DIR/ntfs-3g-fuset"
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

c_info() { printf '\033[0;36m[INFO]\033[0m %s\n' "$*"; }
c_ok()   { printf '\033[0;32m[ OK ]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[0;33m[WARN]\033[0m %s\n' "$*"; }
c_err()  { printf '\033[0;31m[FAIL]\033[0m %s\n' "$*" >&2; }

# ---------- 参数解析 ----------
TARGET=""
FORCE=0
VERIFY=1
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --no-verify) VERIFY=0 ;;
    -h|--help)
      sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) TARGET="$arg" ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  c_err "需要管理员权限，请在终端执行：sudo bash \"$SCRIPT_PATH\" $*"
  exit 1
fi

# 自愈：/Volumes 在 macOS 上应为 1777（粘滞位全局可写）；
# 权限变成 755 会导致 FUSE-T 的 NFS 挂载创建不了挂载点（exit status 66）。
VOL_MODE="$(/usr/bin/stat -f %Lp /Volumes 2>/dev/null || echo 755)"
if [ "$VOL_MODE" != "1777" ]; then
  if /bin/chmod 1777 /Volumes 2>/dev/null; then
    c_info "已修复 /Volumes 权限：$VOL_MODE → 1777"
  else
    c_warn "无法修复 /Volumes 权限（当前 $VOL_MODE）"
  fi
fi

# ---------- 准备 FUSE-T 环境 ----------
if [ ! -f "$FUSE_LIB" ]; then
  c_err "未安装 FUSE-T（缺少 $FUSE_LIB），请先安装 fuse-t 1.2.9 官方安装包"
  exit 1
fi
if [ ! -x "$NTFS3G_SRC" ]; then
  c_err "未找到 ntfs-3g，请先安装：brew install gromgit/fuse/ntfs-3g-mac"
  exit 1
fi

# 生成直连 FUSE-T 库的 ntfs-3g 副本（避免 macFUSE kext 与 DYLD 环境变量问题）
if [ ! -x "$NTFS3G_FUSED" ]; then
  c_info "准备直连 FUSE-T 的 ntfs-3g 驱动副本..."
  cp "$NTFS3G_SRC" "$NTFS3G_FUSED" || { c_err "复制 ntfs-3g 失败"; exit 1; }
  install_name_tool -change /usr/local/lib/libfuse.2.dylib "$FUSE_LIB" "$NTFS3G_FUSED" 2>/dev/null
  codesign -f -s - "$NTFS3G_FUSED" >/dev/null 2>&1
  chmod 755 "$NTFS3G_FUSED"
fi

# ---------- 发现外置 NTFS 卷 ----------
discover_ntfs() {
  diskutil list -plist | /usr/bin/python3 -I -c '
import plistlib, sys, subprocess
p = plistlib.loads(sys.stdin.buffer.read())
for d in p.get("AllDisksAndPartitions", []):
    for part in d.get("Partitions", []):
        dev = part.get("DeviceIdentifier", "")
        if not dev:
            continue
        try:
            info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", dev], stderr=subprocess.DEVNULL))
        except Exception:
            continue
        if info.get("FilesystemType") == "ntfs" and info.get("OSInternalMedia") is False:
            name = info.get("VolumeName") or "UNTITLED"
            mnt = info.get("MountPoint") or ""
            ro = info.get("Writable") is False
            print("\t".join([dev, name, mnt, "1" if ro else "0"]))
'
}

MAP="$(discover_ntfs)"
if [ -z "$MAP" ]; then
  c_err "未检测到外置 NTFS 卷，请确认移动硬盘已连接"
  exit 1
fi

if [ -n "$TARGET" ]; then
  MATCH="$(printf '%s\n' "$MAP" | awk -F'\t' -v t="$TARGET" '$1==t || $2==t || "/dev/"$1==t {print}')"
  if [ -z "$MATCH" ]; then
    c_err "未找到目标 '$TARGET'。当前外置 NTFS 卷："
    printf '%s\n' "$MAP" | awk -F'\t' '{printf "  - %s (%s)\n", $2, $1}'
    exit 1
  fi
  MAP="$MATCH"
fi

# ---------- 逐卷挂载 ----------
FAIL_COUNT=0
while IFS=$'\t' read -r DEV VOLNAME MNTPT WAS_RO; do
  [ -z "$DEV" ] && continue
  MNT="/Volumes/$VOLNAME"
  /bin/mkdir -p "$MNT" 2>/dev/null || true

  # 已由 FUSE-T 读写挂载则跳过（幂等）
  CUR_MOUNT="$(/sbin/mount | grep " on $MNT (" || true)"
  if echo "$CUR_MOUNT" | grep -q "fuse-t:\|ntfs-3g\|macfuse" && ! echo "$CUR_MOUNT" | grep -q "read-only"; then
    c_ok "$VOLNAME ($DEV) 已是可读写挂载，跳过"
    continue
  fi

  c_info "处理 $VOLNAME ($DEV) ..."

  # macOS fskit 会在卸载后自动把 NTFS 卷回挂为只读，抢占挂载点；
  # 循环卸载直到 /Volumes/$VOLNAME 真正空闲，并在 FUSE-T 接管前持续拦截回挂。
  for i in $(/usr/bin/seq 1 20); do
    LINE="$(/sbin/mount | grep " on $MNT (" || true)"
    [ -z "$LINE" ] && break
    if echo "$LINE" | grep -q "fuse-t:\|ntfs-3g\|macfuse"; then break; fi
    /usr/sbin/diskutil unmount "$DEV" >/dev/null 2>&1 || /sbin/umount -f "$MNT" >/dev/null 2>&1 || true
    /bin/sleep 0.15
  done

  GUARD_PID=""
  (
    for i in $(/usr/bin/seq 1 240); do
      LINE="$(/sbin/mount | grep " on $MNT (" || true)"
      if [ -z "$LINE" ]; then
        /bin/sleep 0.15
        continue
      fi
      if echo "$LINE" | grep -q "fuse-t:\|ntfs-3g\|macfuse"; then exit 0; fi
      if echo "$LINE" | grep -q "fskit\|read-only"; then
        /sbin/umount -f "$MNT" >/dev/null 2>&1 || /usr/sbin/diskutil unmount "$DEV" >/dev/null 2>&1 || true
      fi
      /bin/sleep 0.15
    done
  ) &
  GUARD_PID=$!

  CONSOLE_UID="$(stat -f %u /dev/console 2>/dev/null || echo 501)"
  CONSOLE_GID="$(stat -f %g /dev/console 2>/dev/null || echo 20)"

  OPTS="local,allow_other,auto_xattr,auto_cache,noatime,windows_names,big_writes,uid=$CONSOLE_UID,gid=$CONSOLE_GID"
  [ "$FORCE" -eq 1 ] && OPTS="$OPTS,force"

  FUSE_NFSSRV_PATH="$PRIV_DIR/fuse-t-runtime/server.sh" \
    "$NTFS3G_FUSED" -o "$OPTS" "/dev/$DEV" "$MNT" >> /var/log/mount-ntfs-3g.log 2>&1

  # 等待 FUSE-T NFS 挂载完成（只读 fskit 回挂不算成功）
  FOUND=0
  for i in $(/usr/bin/seq 1 35); do
    if /sbin/mount | grep -F " on $MNT (" | grep -q "fuse-t:\|ntfs-3g\|macfuse"; then FOUND=1; break; fi
    /bin/sleep 1
  done
  if [ -n "$GUARD_PID" ]; then
    /bin/kill "$GUARD_PID" 2>/dev/null || true
    /bin/wait "$GUARD_PID" 2>/dev/null || true
  fi
  if [ "$FOUND" -ne 1 ]; then
    c_err "$VOLNAME ($DEV) 挂载超时，详情见 /var/log/mount-ntfs-3g.log"
    tail -6 /var/log/mount-ntfs-3g.log >&2
    diskutil mount "$DEV" >/dev/null 2>&1 || true
    FAIL_COUNT=$((FAIL_COUNT+1))
    continue
  fi

  if [ "$VERIFY" -eq 1 ]; then
    TEST_DIR="$MNT/.ntfs_rw_check_$$"
    if mkdir -p "$TEST_DIR" 2>/dev/null && \
       printf 'ntfs-rw-ok\n' > "$TEST_DIR/check.txt" 2>/dev/null && \
       [ "$(cat "$TEST_DIR/check.txt" 2>/dev/null)" = "ntfs-rw-ok" ] && \
       mv "$TEST_DIR/check.txt" "$TEST_DIR/check2.txt" 2>/dev/null && \
       rm -f "$TEST_DIR/check2.txt" 2>/dev/null && \
       rmdir "$TEST_DIR" 2>/dev/null; then
      c_ok "$VOLNAME ($DEV) 挂载为可读写 ✅ 新增/读取/重命名/删除自检通过 → $MNT"
    else
      c_warn "$VOLNAME ($DEV) 挂载成功但写入自检未通过（可能是 TCC 网络卷权限或脏卷）"
      c_info "可检查「系统设置 → 隐私与安全性 → 文件和文件夹 → 网络卷」；或尝试 --force"
      FAIL_COUNT=$((FAIL_COUNT+1))
    fi
  else
    c_ok "$VOLNAME ($DEV) 挂载完成 → $MNT"
  fi
done <<< "$MAP"

echo "----------------------------------------"
if [ "$FAIL_COUNT" -eq 0 ]; then
  c_ok "全部完成，现在可在访达中直接新增、修改、删除文件"
  exit 0
else
  c_err "$FAIL_COUNT 个卷未达到读写状态"
  exit 1
fi
