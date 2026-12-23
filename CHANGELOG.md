# 更新记录

格式照 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号用 [语义化版本](https://semver.org/lang/zh-CN/)。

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
