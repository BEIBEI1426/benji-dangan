# 更新记录

格式照 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号用 [语义化版本](https://semver.org/lang/zh-CN/)。

## [0.2.0] - 2026-12-24

### 新增

- **商店应用采集**：当前用户的 Store/MSIX 应用写进 `index.json` 的 `storeApps`（已过滤 `IsFramework` / `IsResourcePackage` 和 .NET、VCLibs、UI.Xaml 等运行库），`counts.storeApps` 计数，摘要计数行尾部显示「商店应用 N 个」。Appx 模块加载不了时自动退回注册表 AppModel Repository。
- **可选额外采集** `scan-extras.ps1`（默认不跑）：下载目录 ≥10MB 压缩包 + Edge/Chrome 最近 180 天下载记录，输出 `extras.json` / `extras.md`（≤1KB）。浏览器库先复制到临时目录再读，读完删副本。
- **扫描历史**：每次扫描把 `index.json` 快照到 `history\index-<时间戳>.json`，只保留最近 30 份；`-KeepHistory:$false` 可关。

### 变更

- `winget list` 只查 `winget` 源：`msstore` 源在网络差时会卡到几十秒（本机实测 100 秒、只多 2 条），商店应用改由 `storeApps` 覆盖。
- `.gitignore` 增加 `extras.json`、`extras.md`、`history/`。

### 注意

- `scan-extras.ps1` 的产物是隐私数据，只在本机用，绝不要提交或上传。

## [0.1.0] - 2026-12-24

首个可用版本。

### 新增

- `scan.ps1` 快扫（5-7 秒）：PATH 可执行、注册表软件、winget / pip / npm / pnpm / uv 包、Codex 技能与 MCP、自写脚本，产出 `index.json`（明细）和 `index.md`（< 2KB 摘要）。
- `scan-full.ps1` 全盘扫描（2-4 分钟）：各盘占用、一级目录、全盘工具几份几路径、>200MB 大文件，产出 `full.json` / `full.md`；快扫会自动读取 `full.json` 当全盘工具索引。
- 13 类能力清单（视频转码、图片、OCR、文档、压缩、下载、转写、文本、开发运行时、清理、网络、数据库、本地 AI），每类给出"已有什么、装在哪、没有的话装什么"。
- PATH 以注册表 用户+机器 为准；Codex 会话注入的目录单列，命中工具标 `(仅会话)`，避免"只在这个 AI 会话里能敲"被当成"用户已装好"。
- "装了但不在 PATH"探测：白名单目录 + 全盘索引，命中多份时按分数和路径稳定挑选，摘要里标明取了哪份。
- `manual.md`（人工维护的首选工具与坑）+ `SKILL.md`（AI 技能：什么时候必须查、怎么查、怎么复核）。
- 摘要硬约束 2048 字节，超了自动出精简版。
- 隐私红线：只记路径、版本、包名；MCP 只记环境变量名，不记值。

### 说明

- `scan.ps1` 必须存成 UTF-8 with BOM，否则 Windows PowerShell 5.1 会按 GBK 解析中文并报语法错。
- `index.json` / `index.md` / `full.json` / `full.md` 是本机快照，已在 `.gitignore` 里，不要随仓库发布。
