#!/bin/bash
# macOS 外接 NTFS 移动硬盘：插拔 / 重启自动挂载与自检（静默守护版）
#
# 触发机制（LaunchAgent，用户登录后常驻）：
#   - StartOnMount：任何卷挂载时（插盘、开机自动挂载）触发
#   - RunAtLoad：登录 / 重启后触发
#   - WatchPaths：/Volumes 目录变化时触发
#   - StartInterval：每 3600 秒兜底检查（可读写状态下 1 小时内不重复自检）
#
# 静默设计（避免反复弹出 Terminal 窗口干扰用户）：
#   - 只保留一个最小化的 Terminal 常驻守护窗口，循环监听触发文件
#   - LaunchAgent 事件入口仅写触发文件，不再调用 open / AppleScript 开新窗口
#   - 在途锁：上一次自检未结束前，任何事件都不重复触发
#   - 挂载与四项读写自检由守护窗口内进程完成（Terminal 已获 FDA / 网络卷授权）
#
# 用法：
#   bash ntfs_autocheck.sh --install     安装自动自检（LaunchAgent + 免密白名单）
#   bash ntfs_autocheck.sh --uninstall   卸载自动自检
#   bash ntfs_autocheck.sh --now         立即执行一次完整自检
#   bash ntfs_autocheck.sh --event       LaunchAgent 事件入口（一般不用手动调用）
#   bash ntfs_autocheck.sh --status      查看最近一次自检结果与日志位置

set -uo pipefail
unset PYTHONPATH PYTHONHOME

PRIV_DIR="/opt/homebrew/var"
SRC_SCRIPT="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
PRIV_SCRIPT="$PRIV_DIR/ntfs_autocheck.sh"
RUNNER="$PRIV_DIR/ntfs_autocheck_runner.sh"
DAEMON="$PRIV_DIR/ntfs_autocheck_daemon.command"
DAEMON_STARTER="$PRIV_DIR/ntfs_autocheck_daemon_start.sh"
DAEMON_PID="$PRIV_DIR/.ntfs_autocheck_daemon.pid"
TRIGGER="$PRIV_DIR/.ntfs_autocheck_trigger"
CLEANER="$PRIV_DIR/ntfs_autocheck_clean.applescript"
MOUNT_SRC="$(cd "$(dirname "$0")" && pwd)/mount_ntfs_rw.sh"
MOUNT_PRIV="$PRIV_DIR/ntfs_rw_mount.sh"
LAUNCH_LABEL="local.ntfs-autocheck"
LAUNCH_PLIST="$HOME/Library/LaunchAgents/$LAUNCH_LABEL.plist"
LOG_FILE="$HOME/Library/Logs/ntfs-autocheck.log"
STATUS_FILE="$PRIV_DIR/ntfs_autocheck_status.json"
LOCK_DIR="$PRIV_DIR/.ntfs_autocheck.lock"
INFLIGHT="$PRIV_DIR/.ntfs_autocheck_inflight"
SUDOERS_FILE="/etc/sudoers.d/ntfs_rw_mount"
SUDOERS_HELPER="$PRIV_DIR/ntfs_autocheck_sudoers.sh"
GUI_URL="http://127.0.0.1:8765"
GUI_LAUNCHER="$(/usr/bin/dirname "$SRC_SCRIPT")/启动 MacNTFS 一键写.command"
GUI_PID_FILE="$PRIV_DIR/.ntfs_gui.pid"
THROTTLE_SEC=3600
INFLIGHT_TTL=180

c_info() { printf '\033[0;36m[INFO]\033[0m %s\n' "$*"; }
c_ok()   { printf '\033[0;32m[ OK ]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[0;33m[WARN]\033[0m %s\n' "$*"; }
c_err()  { printf '\033[0;31m[FAIL]\033[0m %s\n' "$*" >&2; }

# ---------- 状态读写 ----------
write_status() {
  local result="$1" msg="$2" volume="${3:-}" point="${4:-}"
  /usr/bin/python3 -I - "$STATUS_FILE" "$result" "$msg" "$volume" "$point" <<'PY'
import json, sys, datetime
path, result, msg, volume, point = sys.argv[1:6]
data = {
    "time": datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
    "epoch": int(datetime.datetime.now().timestamp()),
    "result": result,
    "message": msg,
    "volume": volume,
    "mount_point": point,
}
try:
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False)
except OSError:
    pass
PY
}

log_line() {
  /bin/mkdir -p "$(/usr/bin/dirname "$LOG_FILE")"
  printf '%s %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}
log() { log_line "$@"; }

# 发现外置 NTFS 卷（返回 dev\tvolname）
discover_ntfs() {
  /usr/sbin/diskutil list -plist | /usr/bin/python3 -I -c '
import plistlib, sys, subprocess
p = plistlib.loads(sys.stdin.buffer.read())
for d in p.get("AllDisksAndPartitions", []):
    for part in d.get("Partitions", []):
        dev = part.get("DeviceIdentifier", "")
        if not dev:
            continue
        try:
            info = plistlib.loads(subprocess.check_output(
                ["diskutil", "info", "-plist", dev], stderr=subprocess.DEVNULL))
        except Exception:
            continue
        if info.get("FilesystemType") == "ntfs" and info.get("OSInternalMedia") is False:
            print("\t".join([dev, info.get("VolumeName") or "UNTITLED"]))
'
}

# 判断指定卷是否已由 FUSE-T 可读写挂载
fuse_mounted() {
  local name="$1"
  /sbin/mount | /usr/bin/grep -F "fuse-t:/$name on /Volumes/$name (" >/dev/null 2>&1
}

# ---------- 静默守护 ----------
# 确保唯一的最小化 Terminal 守护窗口在运行
ensure_daemon() {
  local pid=""
  if [ -f "$DAEMON_PID" ]; then
    pid="$(/bin/cat "$DAEMON_PID" 2>/dev/null || echo '')"
    case "$pid" in ''|*[!0-9]*) pid='' ;; esac
  fi
  if [ -n "$pid" ] && /bin/kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  # 通过免密白名单由 root 发起 AppleScript，在 Terminal 内启动守护（普通用户无 AppleEvents 权限）
  if [ -x "$DAEMON_STARTER" ]; then
    /usr/bin/sudo -n "$DAEMON_STARTER" >/dev/null 2>&1 || true
    local i
    for i in $(/usr/bin/seq 1 20); do
      if [ -s "$DAEMON_PID" ]; then return 0; fi
      /bin/sleep 0.5
    done
  fi
  # 兜底：直接让 Terminal 打开守护脚本
  /usr/bin/open -a Terminal "$DAEMON" >/dev/null 2>&1 || return 1
  local j
  for j in $(/usr/bin/seq 1 20); do
    if [ -s "$DAEMON_PID" ]; then return 0; fi
    /bin/sleep 0.5
  done
  return 1
}

# 返回 0 表示本次确实触发了自检，1 表示被在途锁跳过或守护启动失败
trigger_runner() {
  local now age ts
  now="$(/bin/date +%s)"
  if [ -d "$INFLIGHT" ]; then
    ts="$(/bin/cat "$INFLIGHT/ts" 2>/dev/null || echo 0)"
    case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
    age=$((now - ts))
    if [ "$age" -lt "$INFLIGHT_TTL" ]; then
      return 1
    fi
    /bin/rm -rf "$INFLIGHT"
  fi
  /bin/mkdir "$INFLIGHT" 2>/dev/null || return 1
  printf '%s' "$now" > "$INFLIGHT/ts"
  if ! ensure_daemon; then
    log "守护窗口启动失败，已释放在途锁"
    /bin/rm -rf "$INFLIGHT"
    return 1
  fi
  /usr/bin/touch "$TRIGGER"
  return 0
}

# ---------- 安装 / 卸载 ----------
install_autocheck() {
  /bin/mkdir -p "$PRIV_DIR" "$HOME/Library/LaunchAgents" "$(/usr/bin/dirname "$LOG_FILE")"
  /bin/cp "$SRC_SCRIPT" "$PRIV_SCRIPT"
  /bin/chmod 755 "$PRIV_SCRIPT"
  if [ ! -f "$MOUNT_PRIV" ]; then
    /bin/cp "$MOUNT_SRC" "$MOUNT_PRIV"
    /bin/chmod 755 "$MOUNT_PRIV"
  fi

  # 清理历史遗留的自动自检窗口（旧版每事件新开一个），由 root 执行 AppleScript
  cat > "$CLEANER" <<'CLEANER_EOF'
tell application "Terminal"
  repeat with w in (every window)
    try
      if (custom title of w is "NTFS 自动自检") or (name of w contains "ntfs_autocheck_runner") or (name of w contains "ntfs_autocheck_daemon") then
        close w saving no
      end if
    end try
  end repeat
end tell
CLEANER_EOF
  /bin/rm -rf "$INFLIGHT" "$LOCK_DIR" "$TRIGGER"

  # 生成 Terminal 责任进程执行的负载脚本（非 .command，避免新开窗口）
  cat > "$RUNNER" <<RUNNER_EOF
#!/bin/bash
# 由常驻守护窗口作为 TCC 责任进程执行：挂载 + 四项读写自检
LOG_FILE="$LOG_FILE"
STATUS_FILE="$STATUS_FILE"
MOUNT_PRIV="$MOUNT_PRIV"
LOCK_DIR="$LOCK_DIR"
INFLIGHT="$INFLIGHT"
PRIV_DIR="$PRIV_DIR"
LAUNCH_PLIST="\${HOME:-/Users/munch}/Library/LaunchAgents/local.ntfs-autocheck.plist"

# 自愈：确保插盘/重启自动自检的 LaunchAgent 已注册
if ! /bin/launchctl print "gui/\$(/usr/bin/id -u)/local.ntfs-autocheck" >/dev/null 2>&1; then
  /bin/launchctl bootout "gui/\$(/usr/bin/id -u)/local.ntfs-autocheck" >/dev/null 2>&1 || true
  /bin/launchctl bootstrap "gui/\$(/usr/bin/id -u)" "\$LAUNCH_PLIST" >/dev/null 2>&1 || true
fi

log() { printf '%s %s\\n' "\$(/bin/date '+%Y-%m-%d %H:%M:%S')" "\$*" >> "\$LOG_FILE"; }
write_status() {
  /usr/bin/python3 -I - "\$STATUS_FILE" "\$1" "\$2" "\$3" "\$4" <<'PY'
import json, sys, datetime
path, result, msg, volume, point = sys.argv[1:6]
now = datetime.datetime.now()
data = {"time": now.strftime("%Y-%m-%d %H:%M:%S"), "epoch": int(now.timestamp()),
        "result": result, "message": msg, "volume": volume, "mount_point": point}
try:
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False)
except OSError:
    pass
PY
}

# 退出时释放并发锁与在途锁
trap '/bin/rmdir "\$LOCK_DIR" 2>/dev/null || true; /bin/rm -rf "\$INFLIGHT"' EXIT

# 并发锁：同一时刻只允许一个自检实例
if ! /bin/mkdir "\$LOCK_DIR" 2>/dev/null; then
  exit 0
fi

VOL=""
DEV=""
for i in \$(/usr/bin/seq 1 20); do
  MAP="\$(/usr/sbin/diskutil list -plist | /usr/bin/python3 -I -c '
import plistlib, sys, subprocess
p = plistlib.loads(sys.stdin.buffer.read())
for d in p.get("AllDisksAndPartitions", []):
    for part in d.get("Partitions", []):
        dev = part.get("DeviceIdentifier", "")
        if not dev: continue
        try:
            info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", dev], stderr=subprocess.DEVNULL))
        except Exception: continue
        if info.get("FilesystemType") == "ntfs" and info.get("OSInternalMedia") is False:
            print(dev, info.get("VolumeName") or "UNTITLED")
')"
  if [ -n "\$MAP" ]; then
    DEV="\$(echo "\$MAP" | /usr/bin/awk '{print \$1; exit}')"
    VOL="\$(echo "\$MAP" | /usr/bin/awk '{print \$2; exit}')"
    break
  fi
  /bin/sleep 1
done

if [ -z "\$VOL" ]; then
  log "未检测到外置 NTFS 卷，跳过自检"
  write_status "idle" "未检测到外置 NTFS 卷" "" ""
  exit 0
fi
MNT="/Volumes/\$VOL"

# 四项闭环自检：新增 → 读取 → 重命名 → 删除（普通用户身份，Terminal 责任进程）
selfcheck() {
  local dir="\$MNT/.ntfs_autocheck_\$\$"
  /bin/mkdir "\$dir" 2>/dev/null || return 1
  /usr/bin/printf 'ntfs-autocheck-ok\\n' > "\$dir/check.txt" 2>/dev/null || return 1
  [ "\$(/bin/cat "\$dir/check.txt" 2>/dev/null)" = "ntfs-autocheck-ok" ] || return 1
  /bin/mv "\$dir/check.txt" "\$dir/check2.txt" 2>/dev/null || return 1
  /bin/rm -f "\$dir/check2.txt" 2>/dev/null || return 1
  /bin/rmdir "\$dir" 2>/dev/null || return 1
  return 0
}

NEED_MOUNT=0
if ! /sbin/mount | /usr/bin/grep -Fq "fuse-t:/\$VOL on \$MNT ("; then
  NEED_MOUNT=1
fi

if [ "\$NEED_MOUNT" -eq 1 ]; then
  log "检测到 \$VOL (\$DEV) 未以 FUSE-T 可读写挂载，开始自动挂载"
  # 免密白名单仅授权无参数调用，确保静默执行不弹管理员密码框
  if ! /usr/bin/sudo -n "\$MOUNT_PRIV" >> "\$LOG_FILE" 2>&1; then
    log "免密挂载失败，尝试向系统申请管理员授权"
    /usr/bin/osascript -e "do shell script \"sudo '\$MOUNT_PRIV'\" with administrator privileges" >> "\$LOG_FILE" 2>&1
  fi
  for i in \$(/usr/bin/seq 1 45); do
    if /sbin/mount | /usr/bin/grep -Fq "fuse-t:/\$VOL on \$MNT ("; then break; fi
    /bin/sleep 1
  done
fi

if ! /sbin/mount | /usr/bin/grep -Fq "fuse-t:/\$VOL on \$MNT ("; then
  MSG="❌ 自动挂载失败，未出现 FUSE-T 可读写挂载"
  log "\${MSG}（详见 /var/log/mount-ntfs-3g.log）"
  WAS_FAIL=0
  /usr/bin/grep -Fq '"result": "fail"' "\$STATUS_FILE" 2>/dev/null && WAS_FAIL=1
  write_status "fail" "\$MSG" "\$VOL" ""
  if [ "\$WAS_FAIL" -eq 0 ]; then
    /usr/bin/osascript -e 'display notification "自动挂载失败，请打开 MacNTFS 一键写查看日志" with title "NTFS 自动自检"' >/dev/null 2>&1
  fi
  exit 1
fi

if selfcheck; then
  MSG="✅ 新增 / 读取 / 重命名 / 删除 四项自检全部通过"
  log "\$VOL (\$DEV) 挂载正常，\$MSG"
  write_status "ok" "\$MSG" "\$VOL" "\$MNT"
  exit 0
fi

# 自检失败：尝试强制重挂一次（应对 Windows 快速启动脏卷）
log "\$VOL 首次自检未通过，尝试强制重挂后复检"
/usr/bin/osascript -e "do shell script \"sudo '\$MOUNT_PRIV' --force\" with administrator privileges" >> "\$LOG_FILE" 2>&1 || true
/bin/sleep 2
if selfcheck; then
  MSG="✅ 强制重挂后四项自检全部通过"
  log "\$VOL \$MSG"
  write_status "ok" "\$MSG" "\$VOL" "\$MNT"
  /usr/bin/osascript -e "display notification \"\$VOL \$MSG\" with title \"NTFS 自动自检\"" >/dev/null 2>&1
  exit 0
fi

MSG="❌ 四项自检未通过，请检查「隐私与安全性 → 文件和文件夹 → 网络卷」授权"
log "\$VOL \$MSG"
write_status "fail" "\$MSG" "\$VOL" "\$MNT"
/usr/bin/osascript -e "display notification \"\$VOL 读写自检失败，请打开 MacNTFS 一键写\" with title \"NTFS 自动自检\"" >/dev/null 2>&1
exit 1
RUNNER_EOF
  /bin/chmod 755 "$RUNNER"

  # 常驻守护：唯一的最小化 Terminal 窗口，循环监听触发文件
  PYTHON_EXPORT=""
  [ -n "${NTFS_GUI_PYTHON:-}" ] && PYTHON_EXPORT="export NTFS_GUI_PYTHON=\"$NTFS_GUI_PYTHON\""
  cat > "$DAEMON" <<DAEMON_EOF
#!/bin/bash
$PYTHON_EXPORT
# 静默守护：唯一 Terminal 窗口，监听触发文件执行自检（不新开窗口）
DAEMON_PID="$DAEMON_PID"
TRIGGER="$TRIGGER"
RUNNER="$RUNNER"
INFLIGHT="$INFLIGHT"
LOG_FILE="$LOG_FILE"

if [ -f "\$DAEMON_PID" ]; then
  OLD="\$(/bin/cat "\$DAEMON_PID" 2>/dev/null || echo '')"
  case "\$OLD" in ''|*[!0-9]*) OLD='' ;; esac
  if [ -n "\$OLD" ] && [ "\$OLD" != "\$\$" ] && /bin/kill -0 "\$OLD" 2>/dev/null; then
    exit 0
  fi
fi
printf '%s' "\$\$" > "\$DAEMON_PID"
trap '/bin/rm -f "\$DAEMON_PID"' EXIT

# 最小化自身窗口（Terminal 内部自控制，不新建窗口）
/usr/bin/osascript -e 'tell application "Terminal" to set miniaturized of front window to true' >/dev/null 2>&1 || true

# 顺带拉起管理台服务：由本 Terminal 窗口作为责任进程，保证文件的增删权限
start_gui() {
  if [ -f "$GUI_PID_FILE" ]; then
    local rec pid
    rec="\$(/bin/cat "$GUI_PID_FILE" 2>/dev/null || echo '')"
    pid="\${rec%%:*}"
    case "\$pid" in ''|*[!0-9]*) pid='' ;; esac
    if [ -n "\$pid" ] && /bin/kill -0 "\$pid" 2>/dev/null; then return 0; fi
  fi
  if /usr/bin/curl -s --noproxy '*' -m 2 -o /dev/null http://127.0.0.1:8765/api/state; then return 0; fi
  if [ -x "$GUI_LAUNCHER" ]; then
    /usr/bin/nohup /usr/bin/env NTFS_GUI_NO_OPEN=1 "$GUI_LAUNCHER" >> "\$LOG_FILE" 2>&1 &
  fi
}
start_gui
TICK=0
while true; do
  TICK=\$((TICK+1))
  if [ \$((TICK % 15)) -eq 0 ]; then start_gui; fi
  if [ -f "\$TRIGGER" ]; then
    /bin/rm -f "\$TRIGGER"
    /bin/bash "\$RUNNER" >> "\$LOG_FILE" 2>&1 || true
    /bin/rm -rf "\$INFLIGHT"
  fi
  /bin/sleep 1
done
DAEMON_EOF
  /bin/chmod 755 "$DAEMON"

  # LaunchAgent：插盘 / 登录 / 长间隔兜底（避免高频触发）
  cat > "$LAUNCH_PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LAUNCH_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$PRIV_SCRIPT</string>
    <string>--event</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>StartOnMount</key><true/>
  <key>WatchPaths</key><array><string>/Volumes</string></array>
  <key>StartInterval</key><integer>3600</integer>
  <key>StandardOutPath</key><string>$LOG_FILE</string>
  <key>StandardErrorPath</key><string>$LOG_FILE</string>
</dict>
</plist>
PLIST_EOF
  /bin/chmod 644 "$LAUNCH_PLIST"

  # 由 root 发起 Terminal 守护窗口的启动脚本（普通用户无 AppleEvents 权限）
  # 已存在则保留（可能被设为 root:wheel 受保护）
  if [ ! -f "$DAEMON_STARTER" ]; then
  cat > "$DAEMON_STARTER" <<STARTER_EOF
#!/bin/bash
PIDFILE="$DAEMON_PID"
if [ -f "\$PIDFILE" ]; then
  P="\$(/bin/cat "\$PIDFILE" 2>/dev/null || echo '')"
  case "\$P" in ''|*[!0-9]*) P='' ;; esac
  if [ -n "\$P" ] && /bin/kill -0 "\$P" 2>/dev/null; then exit 0; fi
fi
/usr/bin/osascript -e 'tell application "Terminal" to do script "bash $DAEMON"' >/dev/null 2>&1
STARTER_EOF
  /bin/chmod 755 "$DAEMON_STARTER"
  fi

  # 管理员授权一次完成：清理旧窗口、同步 root 属主脚本、免密白名单、注册 LaunchAgent
  cat > "$SUDOERS_HELPER" <<SUDOERS_EOF
# 挂载脚本副本已由普通用户同步到 ${PRIV_DIR}；root 不读取 ~/Documents（TCC 限制）
/usr/sbin/chown root:wheel "$MOUNT_PRIV"
/bin/chmod 0755 "$MOUNT_PRIV"
/usr/sbin/chown root:wheel "$DAEMON_STARTER"
/bin/chmod 0755 "$DAEMON_STARTER"
/usr/bin/osascript "$CLEANER" >/dev/null 2>&1 || true
/bin/cat > "$SUDOERS_FILE" <<'SUDOERS'
$(/usr/bin/id -un) ALL=(root) NOPASSWD: $MOUNT_PRIV, $DAEMON_STARTER
SUDOERS
/usr/sbin/chown root:wheel "$SUDOERS_FILE"
/bin/chmod 0440 "$SUDOERS_FILE"
/usr/sbin/visudo -cf "$SUDOERS_FILE"
/bin/launchctl bootout "gui/$(/usr/bin/id -u)/$LAUNCH_LABEL" 2>/dev/null || true
/bin/launchctl asuser $(/usr/bin/id -u) /bin/launchctl bootstrap "gui/$(/usr/bin/id -u)" "$LAUNCH_PLIST"
SUDOERS_EOF
  /bin/chmod 755 "$SUDOERS_HELPER"
  if [ "${NTFS_AUTOCHECK_SKIP_SUDOERS:-0}" != "1" ]; then
    if ! /usr/bin/osascript -e "do shell script \"bash '$SUDOERS_HELPER'\" with administrator privileges" >/dev/null 2>&1; then
      /bin/launchctl bootout "gui/$(/usr/bin/id -u)/$LAUNCH_LABEL" 2>/dev/null || true
      /bin/launchctl bootstrap "gui/$(/usr/bin/id -u)" "$LAUNCH_PLIST" 2>/dev/null || \
        /bin/launchctl load -w "$LAUNCH_PLIST" 2>/dev/null || true
    fi
  fi
  ensure_daemon || true

  log "已安装静默自动自检服务（插盘 / 重启 / 登录触发，日志：${LOG_FILE}）"
  c_ok "✅ 静默自动自检已安装并启用"
  c_info "日志：$LOG_FILE"
  c_info "状态：$STATUS_FILE"
  c_info "触发：插盘、重启/登录，以及每 3600 秒兜底（单个最小化守护窗口，不弹新窗口）"
  return 0
}

uninstall_autocheck() {
  /bin/launchctl bootout "gui/$(/usr/bin/id -u)/$LAUNCH_LABEL" 2>/dev/null || true
  /bin/rm -f "$LAUNCH_PLIST"
  if [ -f "$DAEMON_PID" ]; then
    local pid
    pid="$(/bin/cat "$DAEMON_PID" 2>/dev/null || echo '')"
    case "$pid" in ''|*[!0-9]*) pid='' ;; esac
    [ -n "$pid" ] && /bin/kill "$pid" 2>/dev/null || true
  fi
  /bin/rm -rf "$INFLIGHT" "$LOCK_DIR" "$TRIGGER"
  /bin/rm -f "$RUNNER" "$DAEMON" "$DAEMON_STARTER" "$DAEMON_PID" "$PRIV_SCRIPT" "$CLEANER" "$STATUS_FILE" "$GUI_PID_FILE"
  log "已卸载自动自检服务"
  c_ok "已卸载自动自检服务"
  return 0
}

# ---------- 事件入口 ----------
run_event() {
  local map vol dev
  map="$(discover_ntfs)"
  if [ -z "$map" ]; then
    return 0
  fi
  vol="$(printf '%s\n' "$map" | /usr/bin/awk -F'\t' 'NR==1{print $2; exit}')"
  dev="$(printf '%s\n' "$map" | /usr/bin/awk -F'\t' 'NR==1{print $1; exit}')"

  # 未以 FUSE-T 可读写挂载 → 立即执行挂载 + 自检（在途锁防止重复触发）
  if ! fuse_mounted "$vol"; then
    if trigger_runner; then
      log "事件触发：$vol ($dev) 未处于可读写状态，启动静默自动自检"
    fi
    return 0
  fi

  # 已挂载 → 按长节流间隔做一次完整自检
  local last=0 now age
  now="$(/bin/date +%s)"
  if [ -f "$STATUS_FILE" ]; then
    last="$(/usr/bin/python3 -I -c '
import json,sys
try: print(int(json.load(open(sys.argv[1])).get("epoch",0)))
except Exception: print(0)
' "$STATUS_FILE" 2>/dev/null || echo 0)"
  fi
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  age=$((now - last))
  if [ "$last" -eq 0 ] || [ "$age" -ge "$THROTTLE_SEC" ]; then
    if trigger_runner; then
      log "事件触发：$vol 已可读写，距上次自检 $age 秒，启动静默复检"
    fi
  fi
  return 0
}

run_now() {
  /bin/mkdir -p "$PRIV_DIR" "$(/usr/bin/dirname "$LOG_FILE")"
  [ -x "$RUNNER" ] || install_autocheck >/dev/null
  if ! trigger_runner; then
    c_ok "已有自检正在进行中，本次跳过（日志：${LOG_FILE}）"
    return 0
  fi
  log "手动触发完整自检（静默守护）"
  # 等待自检结果，给出即时反馈
  local i st=""
  for i in $(/usr/bin/seq 1 30); do
    if [ ! -d "$INFLIGHT" ]; then
      st="$(/usr/bin/python3 -I -c '
import json,sys
try: print(json.load(open(sys.argv[1])).get("message",""))
except Exception: print("")
' "$STATUS_FILE" 2>/dev/null || echo '')"
      break
    fi
    /bin/sleep 1
  done
  if [ -n "$st" ]; then c_ok "$st"; else c_ok "已启动静默自检，结果将写入状态文件（日志：${LOG_FILE}）"; fi
}

show_status() {
  if /bin/launchctl print "gui/$(/usr/bin/id -u)/$LAUNCH_LABEL" >/dev/null 2>&1; then
    c_ok "自动自检服务：已安装并运行（静默守护模式）"
  elif [ -f "$LAUNCH_PLIST" ]; then
    c_warn "自动自检服务：已安装但未加载（运行 bash \"$SRC_SCRIPT\" --install 重试）"
  else
    c_warn "自动自检服务：未安装（运行 bash \"$SRC_SCRIPT\" --install 启用）"
  fi
  if [ -f "$DAEMON_PID" ] && /bin/kill -0 "$(/bin/cat "$DAEMON_PID" 2>/dev/null)" 2>/dev/null; then
    c_info "守护窗口：运行中（最小化）"
  else
    c_info "守护窗口：未运行（下次事件将自动恢复）"
  fi
  if [ -d "$INFLIGHT" ]; then
    c_info "当前状态：自检进行中"
  else
    c_info "当前状态：空闲"
  fi
  if [ -f "$STATUS_FILE" ]; then
    /usr/bin/python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1]))
print("最近自检：", d.get("time"), d.get("result"), d.get("message"), "卷：", d.get("volume") or "-")
' "$STATUS_FILE"
  else
    c_info "尚无自检记录"
  fi
  c_info "日志：$LOG_FILE"
}

case "${1:-}" in
  --install)   install_autocheck ;;
  --uninstall) uninstall_autocheck ;;
  --now)       run_now ;;
  --event)     run_event ;;
  --status)    show_status ;;
  -h|--help)   sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)           c_err "未知参数：${1:-}（用 --help 查看用法）"; exit 1 ;;
esac
