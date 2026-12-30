#!/bin/bash
# 双击启动「MacNTFS 一键写」图形化管理台（自动打开浏览器）
cd "$(dirname "$0")" || exit 1
GUI_PID_FILE="/opt/homebrew/var/.ntfs_gui.pid"

# 已有实例在运行则直接打开浏览器，避免重复启动
if [ -f "$GUI_PID_FILE" ]; then
  REC="$(cat "$GUI_PID_FILE" 2>/dev/null || true)"
  OLD_PID="${REC%%:*}"
  OLD_PORT="${REC##*:}"
  if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null && [ -n "$OLD_PORT" ]; then
    open "http://127.0.0.1:$OLD_PORT"
    exit 0
  fi
fi

for PY in "${NTFS_GUI_PYTHON:-}" python3 /opt/homebrew/bin/python3 /usr/local/bin/python3 /Library/Frameworks/Python.framework/Versions/3.*/bin/python3 "$HOME"/.workbuddy/binaries/python/versions/3.*/bin/python3; do
  if "$PY" -c "import flask" 2>/dev/null; then
    PORT=8765
    while lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; do
      PORT=$((PORT+1))
    done
    export NTFS_GUI_PORT=$PORT
    printf '%s:%s' "$$" "$PORT" > "$GUI_PID_FILE" 2>/dev/null || true
    echo "============================================"
    echo "  MacNTFS 一键写启动中..."
    echo "  浏览器地址：http://127.0.0.1:$PORT"
    echo "  如需命令行（CLI）操作，请另开「终端」执行："
    echo "    cd \"$(pwd)\""
    echo "    sudo bash mount_ntfs_rw.sh"
    echo "  详细用法见 README.md；关闭本窗口即停止图形服务"
    echo "============================================"
    exec "$PY" app.py
  fi
done
echo "未找到已安装 Flask 的 Python，请先执行：python3 -m pip install flask"
read -r -p "按回车键关闭..."
