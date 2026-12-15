# Rclone Dual-Track Backup Skill

一套面向 Linux 开发 / GPU 训练服务器的 **双轨增量云端自动备份方案**，打包为标准 **Agent Skill**（兼容 Antigravity、Claude Code、Codex 等 AI 编程助手），同时也支持作为独立脚本直接部署。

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

## 项目结构

```text
rclone-dual-track-backup-skill/
├── README.md
├── LICENSE
├── .gitignore
└── skills/
    └── rclone-dual-track-backup/
        ├── SKILL.md                      # Agent Skill 主指令
        ├── scripts/
        │   ├── sync_to_remote.sh         # 核心增量同步脚本（可单独手动调用）
        │   ├── cron_sync.sh              # 轨道 2：定时 & 重连触发入口
        │   └── autosync_daemon.py        # 轨道 1：轻量代码实时守护进程
        ├── examples/
        │   └── backup.env.example        # 统一配置模板
        └── references/
            └── troubleshooting.md        # 无浏览器 SSH OAuth、MD5 排错、云端缓存清理
```

---

## 用法一：作为 Agent Skill 安装（推荐）

将 `skills/rclone-dual-track-backup` 复制到你的 Agent Skill 目录即可：

- **Antigravity（项目级）**：复制到 `<your-repo>/.agents/skills/rclone-dual-track-backup/`
- **Antigravity（全局）**：复制到 `~/.gemini/config/skills/rclone-dual-track-backup/`
- **Claude Code / Codex 等**：复制到对应工具的 `skills/` 目录

安装后直接对你的 AI 助手说：
> “帮我用 rclone-dual-track-backup 给当前服务器配置双轨自动备份到 Google Drive”

AI 会自动引导你确认网盘路径、代理模式、排除目录和静默期，完成部署并做端到端 `--dry-run` 与实时同步验证。

---

## 用法二：手动独立部署

1. 复制脚本与配置模板到目标目录：
   ```bash
   cp skills/rclone-dual-track-backup/scripts/* /path/to/your/workspace/
   cp skills/rclone-dual-track-backup/examples/backup.env.example /path/to/your/workspace/backup.env
   chmod +x /path/to/your/workspace/{sync_to_remote.sh,cron_sync.sh,autosync_daemon.py}
   ```
2. 编辑 `backup.env`，填写 `SRC_ROOT`、`REMOTE_ROOT`、代理配置、`WATCH_DIRS` 与 `EXCLUDES_CSV`。
3. 先演练确认：
   ```bash
   cd /path/to/your/workspace
   ./sync_to_remote.sh -n
   ```
4. 配置用户级 `crontab`（`crontab -e`）：
   ```cron
   */30 * * * * /path/to/your/workspace/cron_sync.sh --reason cron >/dev/null 2>&1
   @reboot /usr/bin/python3 /path/to/your/workspace/autosync_daemon.py --ensure-running >/dev/null 2>&1
   */5 * * * * /usr/bin/python3 /path/to/your/workspace/autosync_daemon.py --ensure-running >/dev/null 2>&1
   ```
5. 立即启动守护进程并查看日志：
   ```bash
   python3 /path/to/your/workspace/autosync_daemon.py --ensure-running
   tail -f /tmp/gdrive_watch.log
   tail -f /tmp/gdrive_cron.log
   ```

## 安全提示

- 请勿将包含个人路径或私密配置的 `backup.env` 提交到公开 GitHub 仓库（`.gitignore` 已默认忽略 `backup.env`）。
- 删除本地大文件释放硬盘前，建议先确认 `/tmp/gdrive_cron.log` 中已完成最近一次同步，或手动运行 `./sync_to_remote.sh <subdir>` 补传后再删除本地文件。

## License

MIT
