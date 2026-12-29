#!/usr/bin/env python3
"""NTFS 移动硬盘图形化管理台 - 本地 Flask 服务。"""

from __future__ import annotations

import mimetypes
import os
import threading
import webbrowser
from pathlib import Path

from flask import Flask, jsonify, request, send_file

import ntfs_core as core

app = Flask(__name__, static_folder=None)
PRIV_LOCK = threading.Lock()
BASE_DIR = Path(__file__).resolve().parent
PORT = int(os.environ.get("NTFS_GUI_PORT", "8765"))
IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".ico"}
MAX_IMAGE_BYTES = 25 * 1024 * 1024


@app.after_request
def no_cache(resp):
    resp.headers["Cache-Control"] = "no-store"
    return resp


@app.get("/")
def index():
    return send_file(BASE_DIR / "index.html")


@app.get("/api/state")
def state():
    try:
        return jsonify({"ok": True, "env": core.get_environment(), "volumes": core.list_volumes()})
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.get("/api/files")
def files():
    try:
        path = request.args.get("path", "")
        hidden = request.args.get("hidden", "0") == "1"
        return jsonify({"ok": True, **core.list_files(path, hidden)})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.get("/api/dirsize")
def dirsize():
    """递归统计某个文件夹的总大小（含所有子文件夹）。"""
    try:
        path = request.args.get("path", "")
        fresh = request.args.get("fresh", "0") == "1"
        cont = request.args.get("cont", "0") == "1"
        peek = request.args.get("peek", "0") == "1"
        return jsonify({"ok": True, **core.dir_size(path, fresh=fresh, cont=cont, peek=peek)})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


def _privileged_action(fn, **kwargs):
    with PRIV_LOCK:
        ok, output = fn(**kwargs)
    return jsonify({"ok": ok, "output": output, **({"error": output} if not ok else {})}), (200 if ok else 400)


@app.post("/api/mount")
def mount():
    body = request.get_json(silent=True) or {}
    device = body.get("device") or None
    with PRIV_LOCK:
        ok, output = core.mount_volume(device=device, force=bool(body.get("force")))
    if not ok:
        return jsonify({"ok": False, "error": output, "output": output}), 400
    volumes = core.list_volumes()
    target = next((v for v in volumes if (not device or v["device"] == device) and v["writable"]), None)
    verified, vmsg = core.verify_writable(target["mount_point"]) if target else (False, "未检测到可读写挂载点")
    return jsonify({"ok": True, "output": output, "verified": verified, "verify_message": vmsg})


@app.post("/api/selfcheck")
def selfcheck():
    body = request.get_json(silent=True) or {}
    path = body.get("path") or ""
    if not path:
        volumes = core.list_volumes()
        target = next((v for v in volumes if v["writable"] and v["mount_point"]), None)
        path = target["mount_point"] if target else ""
    if not path:
        return jsonify({"ok": False, "error": "未检测到已挂载的 NTFS 盘，请先点击「挂载为可读写」"}), 400
    try:
        ok, msg = core.verify_writable(path)
        return jsonify({"ok": ok, "output": msg, "path": path}), (200 if ok else 400)
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.post("/api/unmount")
def unmount():
    body = request.get_json(silent=True) or {}
    device = body.get("device", "")
    if not device:
        return jsonify({"ok": False, "error": "缺少设备号"}), 400
    return _privileged_action(core.unmount_volume, device=device)


@app.post("/api/check_driver")
def check_driver():
    ok, output = core.check_driver()
    return jsonify({"ok": ok, "output": output, **({"error": output} if not ok else {})}), (200 if ok else 400)


@app.post("/api/automount")
def automount():
    body = request.get_json(silent=True) or {}
    fn = core.install_automount if body.get("enable") else core.uninstall_automount
    try:
        ok, output = fn()
        return jsonify({"ok": ok, "output": output, **({"error": output} if not ok else {})}), (200 if ok else 400)
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.post("/api/autocheck_now")
def autocheck_now():
    try:
        ok, output = core.run_autocheck_now()
        return jsonify({"ok": ok, "output": output, **({"error": output} if not ok else {})}), (200 if ok else 400)
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.post("/api/create")
def create():
    try:
        body = request.get_json(silent=True) or {}
        result = core.create_item(
            body.get("dir", ""),
            body.get("name", ""),
            bool(body.get("is_dir")),
            body.get("content", ""),
        )
        return jsonify({"ok": True, **result})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.post("/api/delete")
def delete():
    try:
        body = request.get_json(silent=True) or {}
        return jsonify({"ok": True, **core.delete_items(body.get("paths", []))})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.post("/api/rename")
def rename():
    try:
        body = request.get_json(silent=True) or {}
        return jsonify({"ok": True, **core.rename_item(body.get("path", ""), body.get("new_name", ""))})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.post("/api/move")
def move():
    try:
        body = request.get_json(silent=True) or {}
        return jsonify({"ok": True, **core.move_items(body.get("paths", []), body.get("dest", ""))})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.get("/api/subdirs")
def subdirs():
    try:
        return jsonify({"ok": True, **core.list_subdirs(request.args.get("path", ""))})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.get("/api/search")
def search():
    try:
        return jsonify({"ok": True, **core.search_files(
            root=request.args.get("path", ""),
            query=request.args.get("q", ""),
            recursive=request.args.get("recursive", "1") == "1",
            show_hidden=request.args.get("hidden", "0") == "1",
            limit=int(request.args.get("limit", "300")),
        )})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.get("/api/image")
def image():
    """安全返回外置 NTFS 卷上的图片文件，供界面缩略图与大图预览使用。"""
    try:
        path = core._safe_path(request.args.get("path", ""))
        if not path.is_file() or path.suffix.lower() not in IMAGE_EXTS:
            return jsonify({"ok": False, "error": "不支持的图片格式"}), 400
        if path.stat().st_size > MAX_IMAGE_BYTES:
            return jsonify({"ok": False, "error": "图片超过 25 MB 预览上限"}), 400
        mime = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
        return send_file(path, mimetype=mime, conditional=False)
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400
    except Exception as exc:
        return jsonify({"ok": False, "error": str(exc)}), 500


@app.post("/api/finder")
def finder():
    try:
        body = request.get_json(silent=True) or {}
        return jsonify({"ok": True, **core.open_finder(body.get("path", ""))})
    except core.CoreError as exc:
        return jsonify({"ok": False, "error": str(exc)}), 400


if __name__ == "__main__":
    url = f"http://127.0.0.1:{PORT}"
    print("=" * 56)
    print("  NTFS 移动硬盘管理台已启动")
    print(f"  请在浏览器打开：{url}")
    print("  关闭本窗口即停止服务")
    print("=" * 56, flush=True)
    try:
        if os.environ.get("NTFS_GUI_NO_OPEN") != "1":
            threading.Timer(0.8, lambda: webbrowser.open(url)).start()
        app.run(host="127.0.0.1", port=PORT, debug=False, threaded=True)
    except OSError as exc:
        print(f"启动失败：{exc}（可能端口 {PORT} 已被占用）")
