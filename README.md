# rclone-dual-track-backup

面向 Linux 开发 / GPU 训练服务器的 **双轨增量云端自动备份工具**（`rclone` 独立运维脚本，一键安装 / 巡检 / 卸载），同时根目录内置 [SKILL.md](SKILL.md)，可直接作为 AI Agent（Antigravity / Claude Code / Codex 等）的 Skill 使用。

> Lightweight dual-track incremental cloud backup tool for Linux/GPU servers (`rclone` realtime code watcher + periodic safe large-file sync), usable both standalone via CLI scripts and as an Agent Skill.

---

## 为什么需要双轨备份？

在远程 Linux / GPU 服务器上直接用 `rclone` 备份常见 4 个痛点：
1. **训练大文件边写边传报错**：训练时每个 epoch 覆盖写入 `latest.pt`（几 GB），实时上传容易触发 `md5 hashes differ` 并反复重试。
2. **SSH 隧道代理间歇在线**：很多服务器只在本地 SSH 登录时才转发代理端口，断连后 `cron` 任务会报错刷屏或漏传修改。
3. **代码改一行却要全盘扫几万文件**：每次跑全量 `rclone copy` 对比几万个文件耗时数分钟，体验不够“保存即上云”。
4. **虚拟环境与缓存白占云盘空间**：`.venv`、`__pycache__`、`.pytest_cache`、`.cache` 动辄占数 GB，却毫无备份价值。

## 架构概览

```mermaid
flowchart LR
    A["本地文件改动"] --> B{"文件类型"}
    B -->|"代码 / 文档 / 脚本"| C["轨道 1: autosync_daemon.py<br/>5s 轻量轮询 + 15s 防抖<br/>rclone copy --files-from --no-traverse"]
    B -->|"训练权重 / 数据集 / 大文件"| D["轨道 2: cron_sync.sh<br/>每 30 分钟 + --min-age 10m<br/>flock 锁 + nice 19 / ionice 3"]
    E["SSH 代理 离线 -> 在线"] --> C
    E -->|"重连自动补传 (10m 冷却)"| D
    C --> F["任意 rclone 网盘<br/>(Google Drive / OneDrive / S3 ...)"]
    D --> F
```

## 核心特性

- **极低资源占用**：轨道 1 为纯 Python 3 零依赖守护进程，常驻内存约 **15–25 MB**、CPU **< 0.1%**，完全不碰 GPU。
- **零干扰训练**：轨道 2 使用 `nice -n 19 ionice -c 3` 最低优先级 + `flock` 防重入锁 + `--min-age 10m` 跳过正在写入的权重文件。
- **SSH 间歇代理友好**：本地毫秒级 TCP 端口探测；未开代理时静默暂存代码改动，一旦重新连上 SSH 代理立即补传队列并触发一次大文件增量同步。
- **删本地不删云端**：默认全部使用 `rclone copy`（只增改、不删除），服务器硬盘空间不足时可以安心清理本地旧实验而不影响云端备份。
- **支持任意 rclone 网盘**：Google Drive、OneDrive、Dropbox、S3、阿里云 OSS 等通用。

---

## 项目结构

```text
rclone-dual-track-backup-skill/
├── README.md
├── SKILL.md                      # AI Agent Skill 入口
├── LICENSE
├── .gitignore
├── scripts/
│   ├── install.sh                # 一键安装：部署脚本、生成 backup.env、配置 crontab、启动守护进程
│   ├── status.sh                 # 一键只读巡检：检查进程、代理、crontab 与最近日志
│   ├── uninstall.sh              # 一键卸载：清理 crontab 托管块并停止守护进程（不删数据）
│   ├── sync_to_remote.sh         # 核心增量同步脚本（可单独手动调用）
│   ├── cron_sync.sh              # 轨道 2：定时 & 重连触发入口
│   └── autosync_daemon.py        # 轨道 1：轻量代码实时守护进程
├── examples/
│   └── backup.env.example        # 配置模板参考
└── references/
    └── troubleshooting.md        # 无浏览器 SSH OAuth、MD5 排错、云端缓存清理
```

---

## 快速开始（独立工具用法）

### 1. 一键安装与启动

```bash
git clone https://github.com/abcElla/rclone-dual-track-backup-skill.git
cd rclone-dual-track-backup-skill

# 先预览部署计划（不修改任何文件）
bash scripts/install.sh \
  --src /path/to/your/workspace \
  --remote gdrive:ServerBackup \
  --proxy 127.0.0.1:17890 \
  --watch-dirs "src,tools,scripts,docs" \
  --dry-run

# 确认无误后正式安装（直连网盘可省略 --proxy）
bash scripts/install.sh \
  --src /path/to/your/workspace \
  --remote gdrive:ServerBackup \
  --proxy 127.0.0.1:17890 \
  --watch-dirs "src,tools,scripts,docs"
```

安装完成后，建议先用演练模式确认同步范围：
```bash
~/.local/share/rclone-dual-track-backup/sync_to_remote.sh -n
```

### 2. 一键巡检状态与日志

```bash
bash scripts/status.sh
```

### 3. 卸载与还原

```bash
# 移除 crontab 托管块并停止守护进程（不删任何本地/云端数据）
bash scripts/uninstall.sh

# 如需连同部署目录一并删除
bash scripts/uninstall.sh --purge-dir
```

---

## 作为 Agent Skill 使用

本仓库根目录包含标准 [SKILL.md](SKILL.md)，直接软链或复制到你的 Agent Skills 目录即可（兼容 Antigravity、Claude Code、Codex 等）：

```bash
mkdir -p ~/.gemini/config/skills
ln -s "$(pwd)" ~/.gemini/config/skills/rclone-dual-track-backup
```

加载后直接对 AI 助手说：
> “帮我用 rclone-dual-track-backup 给当前服务器配置双轨自动备份到 Google Drive”

AI 会自动确认你的网盘路径、代理模式、监控目录与排除规则，调用 `scripts/install.sh` 完成部署，并用 `scripts/status.sh` 与 `--dry-run` 做端到端验证。

---

## 参数说明（`scripts/install.sh`）

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--src <dir>` | *(必填)* | 需要备份的本地目录 |
| `--remote <remote:path>` | *(必填)* | `rclone` 远端路径（如 `gdrive:ServerBackup`） |
| `--install-dir <dir>` | `~/.local/share/rclone-dual-track-backup` | 脚本与 `backup.env` 部署目录 |
| `--proxy <host:port>` | 空（直连） | 可选代理地址（如 `127.0.0.1:17890`） |
| `--watch-dirs <csv>` | `src,tools,scripts,docs` | 轨道 1 递归监控的轻量代码/文档目录 |
| `--watch-shallow <csv>` | `.` | 轨道 1 仅监控顶层文件的目录 |
| `--cron <expr>` | `*/30 * * * *` | 轨道 2 定时周期 |
| `--min-age <duration>` | `10m` | 跳过最近修改中的大文件，防 MD5 冲突 |
| `--no-cron` | 关 | 不写入 `crontab` |
| `--dry-run` | 关 | 仅预览，不做任何修改 |

## 安全提示

- `backup.env` 默认权限为 `600` 且已被 `.gitignore` 忽略，请勿提交到公开仓库。
- 删除本地大文件释放硬盘前，建议先通过 `bash scripts/status.sh` 确认最近一次同步已完成，或手动执行 `sync_to_remote.sh <subdir>` 补传后再删除本地文件。
- 无浏览器服务器配置 OAuth、MD5 排错等详见 [references/troubleshooting.md](references/troubleshooting.md)。

## License

MIT
