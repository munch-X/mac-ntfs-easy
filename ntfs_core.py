#!/usr/bin/env python3
"""macOS NTFS 移动硬盘管理核心：磁盘发现、提权挂载、文件增删。"""

from __future__ import annotations

import datetime
import json
import os
import plistlib
import shutil
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

BASE_DIR = Path(__file__).resolve().parent
MOUNT_SCRIPT = BASE_DIR / "mount_ntfs_rw.sh"
# macOS TCC 会阻止提权后的 root 进程读取 ~/Documents 下的脚本，
# 因此执行前同步一份到不受 TCC 保护的目录。
PRIV_SCRIPT = Path("/opt/homebrew/var/ntfs_rw_mount.sh")
FALLBACK_PRIV_SCRIPT = Path("/tmp/ntfs_rw_mount.sh")
NTFS3G = "/opt/homebrew/bin/ntfs-3g"
FUSE_T_LIB = "/usr/local/lib/libfuse-t.dylib"
FUSE_T_BIN_DIR = Path("/Library/Application Support/fuse-t/bin")
FUSE_T_RUNTIME = Path("/opt/homebrew/var/fuse-t-runtime")
NTFS3G_FUSED = Path("/opt/homebrew/var/ntfs-3g-fuset")
AUTOCHECK_SCRIPT = BASE_DIR / "ntfs_autocheck.sh"
PRIV_AUTOCHECK = Path("/opt/homebrew/var/ntfs_autocheck.sh")
AUTOCHECK_PLIST = Path.home() / "Library/LaunchAgents/local.ntfs-autocheck.plist"
AUTOCHECK_STATUS = Path("/opt/homebrew/var/ntfs_autocheck_status.json")
AUTOCHECK_LOG = Path.home() / "Library/Logs/ntfs-autocheck.log"


class CoreError(Exception):
    """面向前端展示的业务错误。"""


def _run(cmd: list[str], timeout: int = 30) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def _plist_output(plist_bytes: bytes) -> dict[str, Any]:
    return plistlib.loads(plist_bytes)


def sync_priv_script() -> str:
    """同步挂载脚本到不受 TCC 保护的目录，并准备 FUSE-T 运行时。"""
    chosen = str(MOUNT_SCRIPT)
    for target in (PRIV_SCRIPT, FALLBACK_PRIV_SCRIPT):
        try:
            target.parent.mkdir(parents=True, exist_ok=True)
            if target.exists() and not os.access(target, os.W_OK):
                # root:wheel 受保护副本，已由自动自检安装流程同步为最新版本
                chosen = str(target)
                break
            shutil.copy2(MOUNT_SCRIPT, target)
            target.chmod(0o755)
            chosen = str(target)
            break
        except OSError:
            continue
    ensure_fuse_t_runtime()
    return chosen


def find_fuse_t_server() -> Path | None:
    """自动发现 FUSE-T 用户态 NFS 服务（兼容不同版本）。"""
    if not FUSE_T_BIN_DIR.is_dir():
        return None
    candidates = sorted(FUSE_T_BIN_DIR.glob("go-nfsv4-*"), reverse=True)
    return next((p for p in candidates if os.access(p, os.X_OK)), None)


def ensure_fuse_t_runtime() -> tuple[bool, str]:
    """准备直连 FUSE-T 库的 ntfs-3g 副本与 NFS 服务包装脚本（幂等）。"""
    server = find_fuse_t_server()
    if not Path(FUSE_T_LIB).exists() or server is None:
        return False, "未检测到 FUSE-T 运行时"
    try:
        lib_dir = FUSE_T_RUNTIME / "lib"
        lib_dir.mkdir(parents=True, exist_ok=True)
        link = lib_dir / "libfuse.2.dylib"
        if not link.exists():
            link.symlink_to(FUSE_T_LIB)
        server_sh = FUSE_T_RUNTIME / "server.sh"
        if not server_sh.exists():
            server_sh.write_text(
                "#!/bin/sh\n"
                f"exec '{server}' --logfile {FUSE_T_RUNTIME}/fuse-t.log "
                f'--debug -c "$@" >> {FUSE_T_RUNTIME}/server-console.log 2>&1\n',
                encoding="utf-8",
            )
            server_sh.chmod(0o755)
        if not NTFS3G_FUSED.exists() and Path(NTFS3G).exists():
            shutil.copy2(NTFS3G, NTFS3G_FUSED)
            _run(["install_name_tool", "-change", "/usr/local/lib/libfuse.2.dylib", FUSE_T_LIB, str(NTFS3G_FUSED)])
            _run(["codesign", "-f", "-s", "-", str(NTFS3G_FUSED)])
            NTFS3G_FUSED.chmod(0o755)
        return NTFS3G_FUSED.exists(), "FUSE-T 驱动就绪"
    except OSError as exc:
        return False, f"准备 FUSE-T 运行时失败：{exc}"


def run_privileged(shell_cmd: str, timeout: int = 180) -> tuple[bool, str]:
    """通过 macOS 原生授权弹窗以管理员权限执行 shell 命令。"""
    escaped = shell_cmd.replace("\\", "\\\\").replace('"', '\\"')
    script = f'do shell script "{escaped}" with administrator privileges'
    try:
        proc = subprocess.run(
            ["osascript", "-e", script],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as exc:
        return False, f"操作超时（{timeout}s）：{exc}"
    out = (proc.stdout or proc.stderr or "").strip()
    if proc.returncode == 0:
        return True, out or "完成"
    if "canceled" in out.lower() or "cancelled" in out.lower():
        return False, "已取消管理员授权"
    return False, out or f"执行失败（退出码 {proc.returncode}）"


_KB = 1024
_MB = 1024 ** 2
_GB = 1024 ** 3
_TB = 1024 ** 4


def _human_size(n: int | float | None, allow_tb: bool = False) -> str:
    """统一大小格式：≥1G 用 G，≥1M 用 M，更小用 K / B（1024 进制）。

    allow_tb=True 时（卷容量等超大数值）继续用 T，避免出现 1862.6 G 这种读数。
    """
    if n is None:
        return "—"
    try:
        value = float(n)
    except (TypeError, ValueError):
        return "—"
    if value < 0:
        return "—"
    if allow_tb and value >= _TB:
        return f"{value / _TB:.1f} T"
    if value >= _GB:
        return f"{value / _GB:.1f} G"
    if value >= _MB:
        return f"{value / _MB:.1f} M"
    if value >= _KB:
        return f"{value / _KB:.1f} K"
    return f"{int(value)} B"


# ---- 目录体积统计（递归扫描子文件夹，带缓存与时间预算）----
_DIR_SIZE_CACHE: dict[str, tuple[int, bool, int, float]] = {}
_DIR_SIZE_PROGRESS: dict[str, dict[str, Any]] = {}   # 未扫完目录的断点（stack/total/files）
_DIR_SIZE_TTL_OK = 1800.0      # 完整统计结果缓存 30 分钟（要最新值点一下重扫）
_DIR_SIZE_TTL_PARTIAL = 15.0   # 未扫完的部分结果缓存 15s
_DIR_SIZE_BUDGET = 6.0         # 单次扫描时间上限（秒）
_DIR_SIZE_MAX_ENTRIES = 400000
_DIR_SIZE_LOCKS: dict[str, Any] = {}
_DIR_SIZE_BG: set[str] = set()
_DIR_SIZE_GUARD = threading.Lock()
_DIR_SIZE_BG_SEM = threading.Semaphore(1)   # 后台最多同时扫 1 个目录
_DIR_SIZE_SCAN_SEM = threading.Semaphore(1)  # 全局同一时刻只扫一个目录，独占磁盘带宽更快
_DIR_SIZE_WAITING = [0]                       # 正在排队等扫描的“前端请求”数量（后台线程会让路）


def _dir_lock(key: str):
    with _DIR_SIZE_GUARD:
        lock = _DIR_SIZE_LOCKS.get(key)
        if lock is None:
            lock = _DIR_SIZE_LOCKS[key] = threading.RLock()
        return lock


def _dir_size_result(key: str, size: int, complete: bool, files: int,
                     cached: bool, remaining: int = 0) -> dict[str, Any]:
    return {
        "path": key,
        "size": size,
        "size_h": _human_size(size),
        "files": files,
        "complete": complete,
        "remaining": remaining,
        "cached": cached,
    }


def _spawn_dir_size_bg(key: str) -> None:
    """大目录在请求里扫不完时，交给后台线程继续扫，前端只需轮询进度。"""
    with _DIR_SIZE_GUARD:
        if key in _DIR_SIZE_BG:
            return
        _DIR_SIZE_BG.add(key)

    def _worker():
        try:
            with _DIR_SIZE_BG_SEM:
                while True:
                    # 有前端请求在排队就让路，避免大目录一直占着磁盘把别人的小目录拖住
                    while _DIR_SIZE_WAITING[0] > 0:
                        time.sleep(0.5)
                        r = _cached_dir_size(Path(key))
                        if r and r[1]:
                            return
                    r = dir_size(key, cont=True, background=False, bg_thread=True)
                    if r["complete"]:
                        break
                    time.sleep(1.5)
        except Exception:
            pass
        finally:
            with _DIR_SIZE_GUARD:
                _DIR_SIZE_BG.discard(key)

    threading.Thread(target=_worker, daemon=True).start()


def _cached_dir_size(path: Path) -> tuple[int, bool, int] | None:
    ent = _DIR_SIZE_CACHE.get(str(path))
    if not ent:
        return None
    size, complete, files, ts = ent
    ttl = _DIR_SIZE_TTL_OK if complete else _DIR_SIZE_TTL_PARTIAL
    if time.time() - ts > ttl:
        _DIR_SIZE_CACHE.pop(str(path), None)
        return None
    return size, complete, files


def _remember_dir_size(path: Path, size: int, complete: bool, files: int) -> None:
    _DIR_SIZE_CACHE[str(path)] = (size, complete, files, time.time())
    if len(_DIR_SIZE_CACHE) > 2000:  # 简单上限，防止长期运行无限增长
        for key in list(_DIR_SIZE_CACHE)[:1000]:
            _DIR_SIZE_CACHE.pop(key, None)


def dir_size(dir_path: str, budget: float = _DIR_SIZE_BUDGET, fresh: bool = False,
             cont: bool = False, peek: bool = False,
             background: bool = True,
             bg_thread: bool = False) -> dict[str, Any]:
    """递归统计目录内所有文件的总大小（不含符号链接）。

    - 超过时间预算时保存扫描进度并标记 complete=False，同时（background=True 时）
      启动后台线程继续扫，前端用 peek=1 轮询进度即可，无需反复触发重扫。
    - peek=1 只返回当前已知结果，不读盘。
    """
    path = _safe_path(dir_path)
    if not path.is_dir():
        raise CoreError("目录不存在或不可访问")
    key = str(path)

    if peek:
        progress = _DIR_SIZE_PROGRESS.get(key)
        if progress:
            return _dir_size_result(key, progress["total"], False, progress["files"],
                                    True, len(progress["frames"]))
        hit = _cached_dir_size(path)
        if hit:
            size, complete, files = hit
            return _dir_size_result(key, size, complete, files, True, 0)
        return _dir_size_result(key, 0, False, 0, True, -1)   # -1：还没有任何结果

    with _dir_lock(key):
        if fresh:
            _DIR_SIZE_CACHE.pop(key, None)
            _DIR_SIZE_PROGRESS.pop(key, None)
        else:
            hit = _cached_dir_size(path)
            if hit:
                size, complete, files = hit
                if complete:
                    # 已有完整结果，直接返回：即使带 cont=1 也不重复扫
                    return _dir_size_result(key, size, True, files, True, 0)
                # 未完成的缓存继续往下扫（进度里保留断点）

        progress = _DIR_SIZE_PROGRESS.get(key)
        if progress and time.time() - progress["ts"] > 900:
            progress = None
            _DIR_SIZE_PROGRESS.pop(key, None)
        if progress:
            total = progress["total"]
            files = progress["files"]
            frames: list[list[Any]] = progress["frames"]
        else:
            total = 0
            files = 0
            # 每一帧 = [目录路径, 该目录条目列表(None 表示未读取), 下一个待处理下标]
            frames = [[key, None, 0]]


        if not bg_thread:
            _DIR_SIZE_WAITING[0] += 1
        try:
            with _DIR_SIZE_SCAN_SEM:
                started = time.monotonic()
                deadline = started + max(0.5, float(budget))
                scanned = 0
                complete = True
                while frames:
                    frame = frames[-1]
                    entries = frame[1]
                    if entries is None:
                        try:
                            entries = list(os.scandir(frame[0]))
                        except OSError:
                            entries = []
                        frame[1] = entries
                        frame[2] = 0
                    idx = frame[2]
                    if idx >= len(entries):
                        frames.pop()          # 该目录处理完毕，回到上一层
                        continue
                    entry = entries[idx]
                    frame[2] = idx + 1        # 先推进下标，即使随后进入子目录也不会重复统计
                    scanned += 1
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            frames.append([entry.path, None, 0])
                            continue
                        if entry.is_file(follow_symlinks=False):
                            total += entry.stat(follow_symlinks=False).st_size
                            files += 1
                    except OSError:
                        pass
                    if scanned >= _DIR_SIZE_MAX_ENTRIES or time.monotonic() >= deadline:
                        complete = False
                        break
        finally:
            if not bg_thread:
                _DIR_SIZE_WAITING[0] -= 1

        remaining = len(frames)
        if complete:
            _DIR_SIZE_PROGRESS.pop(key, None)
        else:
            _DIR_SIZE_PROGRESS[key] = {"total": total, "files": files,
                                       "frames": frames, "ts": time.time()}
        _remember_dir_size(path, total, complete, files)
        result = _dir_size_result(key, total, complete, files, False, remaining)

    if not complete and background:
        _spawn_dir_size_bg(key)
    return result


def _dir_size_field(full_path: str) -> tuple[int, str, bool]:
    """给列表/搜索结果用：命中缓存返回 (size, size_h, pending=False)。"""
    hit = _cached_dir_size(Path(full_path))
    if hit:
        size, complete, _files = hit
        return size, ("≥" + _human_size(size)) if not complete else _human_size(size), False
    return 0, "…", True


def _autocheck_enabled() -> bool:
    """检查 LaunchAgent 是否已注册（而非仅看 plist 文件是否存在）。"""
    p = _run(["launchctl", "print", f"gui/{os.getuid()}/local.ntfs-autocheck"])
    return p.returncode == 0


def _autocheck_status() -> dict[str, Any] | None:
    try:
        return json.loads(AUTOCHECK_STATUS.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


_ENV_CACHE: dict[str, Any] = {"ts": 0.0}
_VOLUMES_CACHE: dict[str, Any] = {"ts": 0.0, "data": []}


def invalidate_cache() -> None:
    """挂载/卸载等状态变更后主动失效缓存，保证刷新立即反映最新状态。"""
    _VOLUMES_CACHE["ts"] = 0.0
    _ENV_CACHE["ts"] = 0.0


def _static_env() -> dict[str, Any]:
    """缓存变化缓慢的环境字段，避免每次刷新都启动多个外部进程。"""
    now = time.monotonic()
    if now - _ENV_CACHE.get("ts", 0.0) < 30:
        return _ENV_CACHE
    fuset_ok, _ = ensure_fuse_t_runtime()
    ntfs3g_ver = "未安装"
    if Path(NTFS3G).exists():
        p = _run([NTFS3G, "--version"])
        first = (p.stdout or p.stderr).splitlines()[0] if (p.stdout or p.stderr) else ""
        ntfs3g_ver = first.strip() or "已安装"
    macos = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    _ENV_CACHE.update({
        "ts": now,
        "fuset_active": fuset_ok,
        "ntfs3g_version": ntfs3g_ver,
        "macos": macos,
        "mount_script": sync_priv_script(),
    })
    return _ENV_CACHE


def get_environment() -> dict[str, Any]:
    """返回 FUSE-T 驱动与自动自检状态（动态字段实时读取）。"""
    static = _static_env()
    enabled = _autocheck_enabled()
    return {
        "macos": static["macos"],
        "fuset_active": static["fuset_active"],
        "ntfs3g_version": static["ntfs3g_version"],
        "automount": enabled,
        "autocheck": enabled,
        "autocheck_status": _autocheck_status(),
        "autocheck_log": str(AUTOCHECK_LOG),
        "mount_script": static["mount_script"],
    }


def _fuse_mounts() -> dict[str, str]:
    """读取由 FUSE-T/ntfs-3g 挂载的 NFS 卷（diskutil info 不报告这种挂载）。"""
    result: dict[str, str] = {}
    try:
        p = _run(["/sbin/mount"])
        for line in p.stdout.splitlines():
            if "fuse-t:" not in line and "ntfs-3g" not in line and "macfuse" not in line:
                continue
            parts = line.split()
            if len(parts) < 3:
                continue
            src, point = parts[0], parts[2]
            name = src.rsplit("/", 1)[-1]
            result[name] = point
    except Exception:
        pass
    return result


def list_volumes() -> list[dict[str, Any]]:
    """发现所有外置 NTFS 卷（短缓存 + 候选分区预筛，避免每次刷新全量 diskutil info）。"""
    now = time.monotonic()
    if now - _VOLUMES_CACHE.get("ts", 0.0) < 2.0:
        return list(_VOLUMES_CACHE["data"])
    fuse_mounts = _fuse_mounts()
    p = _run(["diskutil", "list", "-plist"])
    if p.returncode != 0:
        raise CoreError(f"读取磁盘列表失败：{p.stderr.strip()}")
    data = _plist_output(p.stdout.encode())

    parts = [part for disk in data.get("AllDisksAndPartitions", [])
             for part in disk.get("Partitions", []) if part.get("DeviceIdentifier")]
    candidates = [part for part in parts
                  if any(k in str(part.get("Content") or "") for k in ("Basic Data", "NTFS", "Windows"))]
    if not candidates:
        candidates = parts

    volumes: list[dict[str, Any]] = []
    for part in candidates:
        dev = part.get("DeviceIdentifier")
        if not dev:
            continue
        info_p = _run(["diskutil", "info", "-plist", dev])
        if info_p.returncode != 0:
            continue
        info = _plist_output(info_p.stdout.encode())
        if info.get("FilesystemType") != "ntfs" or info.get("OSInternalMedia") is not False:
            continue

        total = info.get("TotalSize") or info.get("VolumeSize") or 0
        free = info.get("FreeSpace") or 0
        vol_name = info.get("VolumeName") or "UNTITLED"
        mount_point = info.get("MountPoint") or ""
        fuse_point = fuse_mounts.get(vol_name)
        if fuse_point:
            mount_point = fuse_point
        # FUSE-T 走 NFS 挂载时 diskutil 认为分区未挂载，FreeSpace 恒为 0；
        # 从实际挂载点用 statvfs 读取真实容量
        if mount_point and (fuse_point or not free):
            try:
                st = os.statvfs(mount_point)
                total = st.f_blocks * st.f_frsize
                free = st.f_bavail * st.f_frsize
            except OSError:
                pass
        used = max(total - free, 0)
        writable = bool(fuse_point or (info.get("Writable") and info.get("WritableVolume")))

        volumes.append({
            "device": dev,
            "raw_device": f"/dev/rdisk{dev.removeprefix('disk')}",
            "name": info.get("VolumeName") or "UNTITLED",
            "mount_point": mount_point,
            "mounted": bool(mount_point),
            "writable": writable,
            "total": total,
            "used": used,
            "free": free,
            "total_h": _human_size(total, allow_tb=True),
            "used_h": _human_size(used, allow_tb=True),
            "free_h": _human_size(free, allow_tb=True),
            "percent": round(used / total * 100, 1) if total else 0,
            "protocol": info.get("BusProtocol") or "—",
            "uuid": info.get("VolumeUUID") or "",
            "read_only_media": not bool(info.get("WritableMedia")),
        })
    _VOLUMES_CACHE.update(ts=now, data=volumes)
    return volumes


def mount_volume(device: str | None = None, force: bool = False) -> tuple[bool, str]:
    """调用挂载脚本，弹 macOS 管理员授权框。"""
    args = [f"bash '{sync_priv_script()}'"]
    if force:
        args.append("--force")
    args.append("--no-verify")
    if device:
        args.append(f"'{device}'")
    ok, out = run_privileged(" ".join(args))
    invalidate_cache()
    return ok, out


def unmount_volume(device: str) -> tuple[bool, str]:
    ok, out = run_privileged(f"diskutil unmount '/dev/{device}'")
    invalidate_cache()
    return ok, out


def check_driver() -> tuple[bool, str]:
    """检查并准备 FUSE-T 驱动运行时（免内核扩展，无需重启）。"""
    ok, msg = ensure_fuse_t_runtime()
    if ok:
        return True, f"{msg}（用户态驱动，无需内核扩展/重启）"
    return False, f"{msg}。请先安装 FUSE-T 官方安装包"


def _sync_autocheck_script() -> str:
    """同步自动自检脚本到不受 TCC 保护的目录。"""
    if AUTOCHECK_SCRIPT.exists():
        try:
            PRIV_AUTOCHECK.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(AUTOCHECK_SCRIPT, PRIV_AUTOCHECK)
            PRIV_AUTOCHECK.chmod(0o755)
            return str(PRIV_AUTOCHECK)
        except OSError:
            pass
    return str(AUTOCHECK_SCRIPT)


def install_automount() -> tuple[bool, str]:
    """安装插盘/重启自动自检服务（脚本内部弹一次管理员授权）。"""
    script = _sync_autocheck_script()
    p = _run(["bash", script, "--install"], timeout=120)
    out = (p.stdout or p.stderr or "").strip()
    return (p.returncode == 0 and _autocheck_enabled(), out or ("自动自检已启用" if _autocheck_enabled() else "安装失败"))


def uninstall_automount() -> tuple[bool, str]:
    script = _sync_autocheck_script()
    p = _run(["bash", script, "--uninstall"], timeout=60)
    out = (p.stdout or p.stderr or "").strip()
    return (p.returncode == 0, out or "已关闭自动自检")


def run_autocheck_now() -> tuple[bool, str]:
    script = _sync_autocheck_script()
    p = _run(["bash", script, "--now"], timeout=60)
    out = (p.stdout or p.stderr or "").strip()
    return (p.returncode == 0, out or "已启动自动自检")


def _allowed_roots() -> list[Path]:
    """仅允许操作外置 NTFS 卷挂载点内的文件。"""
    roots: list[Path] = []
    for v in list_volumes():
        if v["mount_point"]:
            roots.append(Path(v["mount_point"]).resolve())
    return roots


def _safe_path(raw: str) -> Path:
    if not raw:
        raise CoreError("路径不能为空")
    path = Path(raw).resolve()
    roots = _allowed_roots()
    if not roots or not any(path == r or r in path.parents for r in roots):
        raise CoreError("安全限制：只能操作已挂载的外置 NTFS 移动硬盘目录")
    return path


def _safe_name(name: str) -> str:
    name = name.strip()
    if not name or name in (".", ".."):
        raise CoreError("名称无效")
    if "/" in name or "\x00" in name:
        raise CoreError("名称不能包含路径分隔符")
    if name.startswith("."):
        raise CoreError("不建议创建隐藏文件")
    return name


def _fmt_time(ts: float) -> str:
    return datetime.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M")


def list_files(dir_path: str, show_hidden: bool = False) -> dict[str, Any]:
    path = _safe_path(dir_path)
    if not path.is_dir():
        raise CoreError("目录不存在或不可访问")
    entries: list[dict[str, Any]] = []
    with os.scandir(path) as it:
        for e in it:
            if not show_hidden and e.name.startswith("."):
                continue
            try:
                st = e.stat(follow_symlinks=False)
                is_dir = e.is_dir(follow_symlinks=False)
                size = st.st_size if not is_dir else 0
                mtime = _fmt_time(st.st_mtime)
            except OSError:
                is_dir = e.is_dir(follow_symlinks=False)
                size, mtime = 0, "—"
            full_path = str(Path(e.path).resolve())
            if is_dir:
                # 目录大小需要递归扫描子文件夹，先给缓存值/占位符，由前端按行异步回填
                size, size_h, pending = _dir_size_field(full_path)
            else:
                size_h, pending = _human_size(size), False
            entries.append({
                "name": e.name,
                "is_dir": is_dir,
                "size": size,
                "size_h": size_h,
                "size_pending": pending,
                "mtime": mtime,
                "path": full_path,
            })
    entries.sort(key=lambda x: (not x["is_dir"], x["name"].lower()))
    return {"path": str(path), "entries": entries, "writable": path.is_dir() and os.access(path, os.W_OK)}


def create_item(dir_path: str, name: str, is_dir: bool = False, content: str = "") -> dict[str, Any]:
    parent = _safe_path(dir_path)
    if not parent.is_dir():
        raise CoreError("目标目录不存在")
    clean = _safe_name(name)
    target = parent / clean
    if target.exists():
        raise CoreError(f"「{clean}」已存在")
    try:
        if is_dir:
            target.mkdir()
        else:
            target.write_text(content, encoding="utf-8")
    except OSError as exc:
        raise CoreError(f"创建失败：{exc.strerror or exc}（若提示只读，请先点击「挂载为可读写」）") from exc
    return {"ok": True, "name": clean, "path": str(target)}


def delete_items(paths: list[str]) -> dict[str, Any]:
    if not paths:
        raise CoreError("未选择要删除的项目")
    roots = _allowed_roots()
    done, failed = [], []
    for raw in paths:
        p = _safe_path(raw)
        if any(p == r for r in roots):
            failed.append(f"{p.name}: 不允许删除磁盘根目录")
            continue
        try:
            if p.is_dir() and not p.is_symlink():
                shutil.rmtree(p)
            else:
                p.unlink()
            done.append(p.name)
        except OSError as exc:
            failed.append(f"{p.name}: {exc.strerror or exc}")
    if failed and not done:
        raise CoreError("；".join(failed))
    return {"ok": True, "deleted": done, "failed": failed}


def rename_item(path: str, new_name: str) -> dict[str, Any]:
    src = _safe_path(path)
    clean = _safe_name(new_name)
    dst = src.parent / clean
    if dst.exists():
        raise CoreError(f"「{clean}」已存在")
    try:
        src.rename(dst)
    except OSError as exc:
        raise CoreError(f"重命名失败：{exc.strerror or exc}") from exc
    return {"ok": True, "name": clean, "path": str(dst)}


def move_items(paths: list[str], dest_dir: str) -> dict[str, Any]:
    """把选中的文件/文件夹移动到同一块外置 NTFS 盘内的目标目录。"""
    if not paths:
        raise CoreError("未选择要移动的项目")
    dest = _safe_path(dest_dir)
    if not dest.is_dir():
        raise CoreError("目标目录不存在")
    roots = _allowed_roots()
    moved: list[str] = []
    failed: list[str] = []
    for raw in paths:
        src = _safe_path(raw)
        if any(src == r for r in roots):
            failed.append(f"{src.name}: 不允许移动磁盘根目录")
            continue
        if src.parent == dest:
            failed.append(f"{src.name}: 已在目标目录中")
            continue
        if dest == src or src in dest.parents:
            failed.append(f"{src.name}: 不能移动到自身或其子目录")
            continue
        if not src.exists():
            failed.append(f"{src.name}: 源文件不存在")
            continue
        target = dest / src.name
        if target.exists():
            failed.append(f"{src.name}: 目标位置已有同名项目")
            continue
        try:
            os.rename(src, target)
        except OSError:
            try:
                shutil.move(str(src), str(target))
            except OSError as exc:
                failed.append(f"{src.name}: {exc.strerror or exc}")
                continue
        moved.append(src.name)
    if failed and not moved:
        raise CoreError("；".join(failed))
    return {"ok": True, "moved": moved, "failed": failed, "dest": str(dest)}


def list_subdirs(dir_path: str, show_hidden: bool = False) -> dict[str, Any]:
    """列出某目录下的直接子目录，供「移动到…」弹窗选择。"""
    path = _safe_path(dir_path)
    if not path.is_dir():
        raise CoreError("目录不存在")
    dirs: list[str] = []
    with os.scandir(path) as it:
        for e in it:
            if not show_hidden and e.name.startswith("."):
                continue
            try:
                if e.is_dir(follow_symlinks=False):
                    dirs.append(str(Path(e.path).resolve()))
            except OSError:
                continue
    dirs.sort(key=lambda x: x.lower())
    return {"ok": True, "path": str(path), "dirs": dirs[:300]}


def search_files(root: str, query: str, recursive: bool = True,
                 show_hidden: bool = False, limit: int = 300) -> dict[str, Any]:
    """按名称在外置 NTFS 盘内搜索文件/文件夹（广度优先 + 数量/时间上限保护）。"""
    from collections import deque
    base = _safe_path(root)
    if not base.is_dir():
        raise CoreError("搜索目录不存在")
    q = query.strip().lower()
    if not q:
        raise CoreError("请输入搜索关键词")
    limit = max(1, min(int(limit or 300), 1000))
    started = time.monotonic()
    deadline = started + 8.0
    max_scan = 40000
    scanned = 0
    truncated = False
    entries: list[dict[str, Any]] = []

    def record(name: str, full: Path, is_dir: bool) -> None:
        try:
            st = full.stat()
            size = st.st_size if not is_dir else 0
            mtime = _fmt_time(st.st_mtime)
        except OSError:
            size, mtime = 0, "—"
        try:
            rel = str(full.relative_to(base))
        except ValueError:
            rel = str(full)
        if is_dir:
            size, size_h, pending = _dir_size_field(str(full))
        else:
            size_h, pending = _human_size(size), False
        entries.append({
            "name": name,
            "path": str(full),
            "parent": str(full.parent),
            "rel": rel,
            "is_dir": is_dir,
            "size": size,
            "size_h": size_h,
            "size_pending": pending,
            "mtime": mtime,
        })

    def over_limit() -> bool:
        return len(entries) >= limit or scanned >= max_scan or time.monotonic() >= deadline

    # 广度优先：先匹配浅层目录，避免深度优先在超时前搜不到新文件
    queue = deque([base])
    while queue and not truncated:
        cur = queue.popleft()
        try:
            with os.scandir(cur) as it:
                for e in it:
                    scanned += 1
                    if over_limit():
                        truncated = True
                        break
                    if not show_hidden and e.name.startswith("."):
                        continue
                    try:
                        is_dir = e.is_dir(follow_symlinks=False)
                    except OSError:
                        continue
                    full = Path(e.path)
                    if q in e.name.lower():
                        record(e.name, full, is_dir)
                    if recursive and is_dir:
                        queue.append(full)
        except OSError:
            continue
    entries.sort(key=lambda x: (not x["is_dir"], x["rel"].lower()))
    return {
        "ok": True, "query": query.strip(), "root": str(base),
        "entries": entries, "count": len(entries), "scanned": scanned,
        "truncated": truncated, "elapsed": round(time.monotonic() - started, 2),
        "recursive": recursive,
    }


def verify_writable(path: str) -> tuple[bool, str]:
    """由普通用户进程做完整闭环自检：新增 → 读取 → 重命名 → 删除。"""
    parent = None
    folder = None
    try:
        parent = _safe_path(path)
        if not parent.is_dir():
            return False, "挂载点尚未就绪"
        folder = parent / f".ntfs_rw_check_{os.getpid()}"
        folder.mkdir()
        test = folder / "check.txt"
        test.write_text("ntfs-rw-ok", encoding="utf-8")
        content = test.read_text(encoding="utf-8")
        if content != "ntfs-rw-ok":
            return False, "读取内容不一致"
        renamed = folder / "check_renamed.txt"
        test.rename(renamed)
        renamed.unlink()
        folder.rmdir()
        return True, "✅ 新增 / 读取 / 重命名 / 删除 四项自检全部通过"
    except Exception as exc:
        # 尽力清理残留，避免污染用户磁盘
        try:
            if folder:
                if folder.exists():
                    for child in folder.iterdir():
                        child.unlink()
                    folder.rmdir()
        except OSError:
            pass
        return False, f"自检失败：{exc}（若提示 Operation not permitted，请检查「隐私与安全性 → 文件和文件夹 → 网络卷」授权）"


def open_finder(path: str) -> dict[str, Any]:
    p = _safe_path(path)
    if not p.exists():
        raise CoreError("目标不存在")
    subprocess.run(["open", "-R", str(p)] if p.is_file() else ["open", str(p)], check=False)
    return {"ok": True}
