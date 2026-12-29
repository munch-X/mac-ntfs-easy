# macOS NTFS 移动硬盘管理台

基于 **FUSE-T + ntfs-3g** 的 macOS 外接 NTFS 移动硬盘读写挂载与图形化管理工具。

无需内核扩展、无需进入恢复模式、无需重启、无需降低系统安全策略，插盘后可一键挂载为可读写，并在浏览器中完成文件增删、移动、搜索与自检。

![管理台主界面](docs/images/gui-main.png)

## 功能

- **一键读写挂载**：自动发现外置 NTFS 卷，绕过 macOS 原生只读限制，挂载后自带四项读写自检（新增 → 读取比对 → 重命名 → 删除）
- **文件管理**：新建文件夹 / 文件、重命名、删除、多选批量删除、显示隐藏文件、递归统计目录大小、在访达中打开
- **移动与搜索**：剪切 / 粘贴 / 移动到指定目录；支持全盘递归或仅当前目录按名称搜索，结果可一键定位
- **静默自动自检**：插盘、重启 / 登录自动挂载并自检，单个最小化常驻守护窗口，不反复弹窗
- **只读保护**：未挂载为可读写时，写操作按钮自动禁用
- **安全边界**：所有文件操作被限制在外置 NTFS 卷挂载点内，阻止路径越界

![文件搜索](docs/images/gui-search.png)

## 环境要求

| 项目 | 要求 |
|---|---|
| 系统 | macOS 12 或更高（Apple Silicon / Intel 均支持） |
| 依赖 | Homebrew、Python 3、Flask |
| 驱动 | FUSE-T（用户态，免内核扩展）+ ntfs-3g |

> 示例截图中的卷名、设备号、容量与文件名均为脱敏占位内容。

## 安装

### 1. 安装 ntfs-3g

```bash
brew install gromgit/fuse/ntfs-3g-mac
```

### 2. 安装 FUSE-T

```bash
brew install --cask fuse-t
```

若 Homebrew 沙箱受限，可从 [FUSE-T Releases](https://github.com/macos-fuse-t/fuse-t/releases) 下载官方 `.pkg` 安装包直接安装。

### 3. 安装 Python 依赖

```bash
python3 -m pip install flask
```

### 4. 启动管理台

双击 `启动 NTFS 管理台.command`（会自动选择空闲端口并打开浏览器），或在项目目录执行：

```bash
python3 app.py
```

默认访问 `http://127.0.0.1:8765`，仅监听本机回环地址。

## 使用

### 图形界面

1. 插入 NTFS 移动硬盘，打开管理台，确认徽章显示 `✅ FUSE-T 已就绪`
2. 点击磁盘卡片上的「**挂载为可读写**」，在 macOS 原生弹窗输入开机密码
3. 状态变为 `✅ 可读写` 后，即可在右侧新建、重命名、删除、剪切 / 粘贴、搜索文件
4. 点击页头「**自检读写**」可随时复验读写能力
5. 点击「**开启自动自检**」安装插盘 / 重启自动挂载服务（需管理员授权一次）

### 命令行

```bash
# 挂载全部外置 NTFS 卷并自检
sudo bash mount_ntfs_rw.sh

# 仅挂载指定卷名或设备号；脏卷可加 --force
sudo bash mount_ntfs_rw.sh MyDrive
sudo bash mount_ntfs_rw.sh --force

# 自动自检服务
bash ntfs_autocheck.sh --install     # 安装（插盘 / 重启 / 登录触发）
bash ntfs_autocheck.sh --uninstall   # 卸载
bash ntfs_autocheck.sh --now         # 立即自检一次
bash ntfs_autocheck.sh --status      # 查看服务与最近自检结果
```

自动自检日志：`~/Library/Logs/ntfs-autocheck.log`

## 卸载

### 关闭自动自检

在界面点击「**关闭自动自检**」，或执行：

```bash
bash ntfs_autocheck.sh --uninstall
```

会移除 LaunchAgent、最小化守护窗口、免密 sudoers 白名单及状态文件。

### 卸载磁盘挂载

在界面点击磁盘卡片上的「**卸载**」，或执行：

```bash
diskutil unmount /Volumes/<你的卷名>
```

### 彻底清理

```bash
# 关闭自动自检（若已启用）
bash ntfs_autocheck.sh --uninstall

# 清理运行时文件
sudo rm -rf /opt/homebrew/var/ntfs-3g-fuset \
            /opt/homebrew/var/fuse-t-runtime \
            /opt/homebrew/var/ntfs_rw_mount.sh \
            /opt/homebrew/var/ntfs_autocheck* \
            /opt/homebrew/var/.ntfs_autocheck* \
            ~/Library/Logs/ntfs-autocheck.log

# 卸载 FUSE-T 与 ntfs-3g（按实际安装方式二选一）
brew uninstall --cask fuse-t
brew uninstall gromgit/fuse/ntfs-3g-mac
```

图形界面本身无需安装：关闭服务窗口并删除本项目目录即可完整移除。

## 目录结构

```text
.
├── 启动 NTFS 管理台.command   # 双击启动器（自动选空闲端口并打开浏览器）
├── app.py                     # 本地 Flask 服务与 API
├── ntfs_core.py               # 磁盘发现、提权挂载、文件操作核心
├── index.html                 # 单文件浅色全宽前端界面
├── mount_ntfs_rw.sh           # FUSE-T + ntfs-3g 挂载与自检脚本
├── ntfs_autocheck.sh          # 静默自动自检服务安装 / 卸载脚本
└── docs/images/               # README 脱敏截图
```

## 常见问题

**提示「完全磁盘访问权限」或 `Operation not permitted`**
到「系统设置 → 隐私与安全性 → 完全磁盘访问权限」添加并开启 **Terminal.app**，然后重新挂载。

**提示文件删除被拒**
到「系统设置 → 隐私与安全性 → 文件和文件夹 → 网络卷」为 **Terminal.app** 开启权限（FUSE-T 通过本地 NFS 后端挂载，macOS 将其识别为网络卷）。

**提示 `unsafe state` / 脏卷**
Windows 快速启动或休眠会让 NTFS 带脏标志，可先尝试 `mount_ntfs_rw.sh --force`；彻底处理请在 Windows 中关闭快速启动并运行 `chkdsk X: /f` 后完全关机再接入 Mac。

**为什么需要 Terminal 作为责任进程**
macOS 的 TCC 权限按「责任进程」判定，后台 launchd 进程无法打开外接磁盘设备节点，也无法删除 NFS 卷文件。自动自检只保留一个最小化的 Terminal 守护窗口来完成挂载与自检，避免反复弹窗。

## 安全说明

- 服务仅监听 `127.0.0.1`，不对外暴露，不上传任何数据
- 所有文件增删移动均限制在外置 NTFS 卷内，拒绝越界路径与跨卷移动
- 自动自检的免密 sudo 白名单仅放行两条 root:wheel 受保护的运行时脚本，不包含任意命令
