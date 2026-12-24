# 本机档案（benji-dangan）

**这是什么**：给一台 Windows 电脑建"家底账本"——装了哪些软件、工具装在哪、能不能直接敲、没有的话装什么——再配一份给 AI 看的查询规则。一个 PowerShell 脚本，不需要装任何依赖，扫一次 5-7 秒。它擅长找出"装了但不在 PATH"的隐藏工具，并给「装前先查替代、删前反查依赖」提供依据；不擅长保证时效——清单会过期，维护靠人，所以命中后一律现场复核。一句话：清单当索引用，不当真相用。

**给谁用**：日常用 Codex / Claude 这类 AI 客户端干活的人。它最大的用处不是给你看报表，而是让 AI 动手前先查账：不瞎找、不重复装、也不把"只在这个会话里能用"当成"你已经装好了"。

跑完长这样（`index.md` 节选）：

```text
- 视频转码剪辑：ffmpeg 7.1(不在PATH) ffprobe 7.1(不在PATH)
- OCR 文字识别：tesseract 5.4.0
...
装了但不在PATH：ffmpeg* ffprobe* tesseract（多份取首选 ffmpeg→bin ffprobe→bin）
```

## 60 秒试用

不需要装任何东西，有 PowerShell 就能跑：

```powershell
git clone https://github.com/BEIBEI1426/benji-dangan.git
cd benji-dangan
pwsh -NoProfile -File .\scan.ps1
```

扫完打开 `index.md`，十几行看完这台机器能干什么、缺什么；想看明细查 `index.json`。想接给 AI 用，照下面「作为 AI 技能使用」三步走。

档案目录不在默认位置时，设置环境变量 `BENJI_DANGAN_HOME` 指向实际目录，SKILL.md 里的查询命令会优先读它。

## 它解决什么问题

- 要干活时，先知道本机有没有能用的工具，而不是现场满硬盘翻。
- 要装东西时，先查有没有现成替代（包括"装了但不在 PATH"的），没有才提安装。
- 要删东西时，能反查谁依赖它，避免删坏。
- 以前写过的脚本、装过的技能，能被找出来，不重复造轮子。

## 文件说明

| 文件 | 作用 | 谁维护 |
| --- | --- | --- |
| `scan.ps1` | 快扫，**5-7 秒**：PATH、注册表软件、pip/npm/winget、技能、MCP、自写脚本 | 自动生成数据 |
| `index.json` | 快扫明细（约 200KB）：路径、版本、来源、卸载命令 | 脚本生成，别手改 |
| `index.md` | 快扫摘要（**< 2KB**）：13 类能力命中情况，给人和模型看 | 脚本生成，别手改 |
| `scan-full.ps1` | 全盘扫，**2-4 分钟**：每个盘每个目录都走一遍 | 自动生成数据 |
| `full.json` | 全盘明细：108 万文件里筛出的 5000+ 可执行文件、目录占用、>200MB 大文件 | 脚本生成 |
| `full.md` | 全盘摘要：各盘占用、每盘一级目录、大工具全盘几份、最大文件 | 脚本生成 |
| `manual.md` | 说明书：每类活"首选/备选/注意"，安装候选表，删前反查依赖，已知坑 | **人工维护** |
| `SKILL.md` | 技能：什么时候必须查、怎么查、什么时候必须现场复核 | **人工维护** |
| `index.json → storeApps` | 当前用户的 Store/MSIX 应用（已过滤框架包、资源包、运行库），与注册表卸载项 `apps` 分开 | 脚本生成 |
| `scan-extras.ps1` | 可选：额外采集下载压缩包和浏览器下载记录，输出 `extras.json` / `extras.md`（**敏感，默认不跑**） | 人工 |
| `history/` | 每次扫描的 `index-<时间戳>.json` 快照，只留最近 30 份（`.gitignore` 已挡） | 脚本生成 |
| `examples/` | 脱敏样例：`index.sample.md` / `index.sample.json`，只说明结构，不含真实机器信息 | 人工 |
| `CHANGELOG.md` / `LICENSE` | 版本记录 / MIT 许可证 | 人工 |
| `.github/workflows/ci.yml` | CI：PSScriptAnalyzer（error）+ 冒烟扫描 + 产物断言 | 人工 |

`index.*` 和 `full.*` 是本机快照（含用户名、盘符、软件清单），已在 `.gitignore` 里，默认不提交。

## 快速开始

```powershell
# 日常快扫（5-7 秒）
pwsh -NoProfile -File .\scan.ps1

# 全盘扫（2-4 分钟，装了大软件之后或每季度一次）
pwsh -NoProfile -File .\scan-full.ps1

# 只看结果
Get-Content .\index.md
```

`scan.ps1` 会自动读取 `full.json`（不超过 30 天）当作全盘工具索引，
所以"别的软件夹带的 ffmpeg / aria2c"这类也能扫出来。

脚本里没有写死盘符或用户名：项目根按系统的"我的文档"推导（`<我的文档>\ChatGPT`），找不到就用 `-ProjectRoots <目录>` 指定；装在自建目录里的软件用 `-ExtraProbeRoots <目录>` 补，默认探针根见 `Get-DefaultProbeRoots`（程序目录 + 非系统盘 PATH 里的软件集合根）。

## 可选：额外采集（敏感）

`scan-extras.ps1` 是单独的脚本，**默认不跑**，`scan.ps1` 也不会调用它。它采集两类隐私数据：

- 下载目录里 ≥10MB 的压缩包/镜像：`Downloads`、`Desktop`，以及其它盘同名用户目录下的 `Downloads`；
- Edge / Chrome 最近 180 天的**下载记录**：从浏览器 `History` 这个 SQLite 库的 `downloads` 表读，先复制到临时目录再读，读完自动删副本。

产物是 `extras.json`（明细）+ `extras.md`（≤1KB 摘要），**不会**改动 `index.json` / `index.md`。

```powershell
pwsh -NoProfile -File .\scan-extras.ps1                       # 默认：≥10MB / 180 天 / 最多 200 条
pwsh -NoProfile -File .\scan-extras.ps1 -Days 30 -MinArchiveMB 100
```

**为什么默认不跑**：这是"你下载过什么"，跟"机器上装了什么"不是一回事，属于隐私。只有真要查"某个文件还在不在 / 我什么时候下的"时才手动跑一次。

**绝不要提交或上传**：`.gitignore` 已经挡住 `extras.json`、`extras.md`、`history/`，但请你自己再确认一遍——别把产物贴进 issue、聊天或任何公开地方。

## 作为 AI 技能使用

这是它和普通"系统信息脚本"最大的区别：清单不只给人看，更是给 AI 的检索入口。

1. **装成技能**：把 `SKILL.md` 复制到 AI 客户端的技能目录，Codex 是 `~/.codex/skills/benji-dangan/`（同一个目录里放上 `scan.ps1`、`scan-full.ps1`、`manual.md`）。
2. **生成自己的清单**：在档案目录跑一次 `pwsh -NoProfile -File ./scan.ps1`，得到 `index.json` / `index.md`；想定期刷新就加一条计划任务。
3. **之后直接问**：问「本机有没有 X」「这个能不能删」，AI 会先读 `index.md` / `index.json` 再回答，按 `SKILL.md` 的规则做复核、安装三件事、删除前反查，而不是满硬盘翻或凭印象。

再补一步更稳：在 AI 的全局规则（如 `~/.codex/AGENTS.md`）里加一句"涉及有没有某工具 / 能不能装 / 能不能删时，先查本机档案"，这样不依赖模型自己想起来。

## 设计原则

1. **清单只做发现，不做担保。** 命中后仍要 `Get-Command` 或跑一次版本命令确认，索引过期很正常，复核很便宜。
2. **摘要给模型，明细给脚本。** `index.md` 控制在 2KB 内塞进上下文；`index.json` 按需用命令检索。
3. **只记事实，不记秘密。** 只写路径、版本、包名；不写 token、密码、api key、浏览器数据、聊天记录。MCP 配置只记环境变量名。
4. **扫描要快。** 快扫 5-7 秒；全盘扫另开脚本，别把日常路径拖慢。
5. **"在 PATH 里"只认注册表。** Codex/终端会给进程 PATH 塞自己的一堆目录（poppler、tectonic、powershell、自带 rg），直接读 `$env:PATH` 会把"只在会话里能用"算成"用户敲得到"。所以快扫取注册表 用户+机器 合并去重，进程独有目录单列 `path.processOnly`，摘要里标 `(仅会话)`。

## 两个容易踩的坑

- `scan.ps1`、`scan-full.ps1` 必须存成 **UTF-8 with BOM**，否则 Windows PowerShell 5.1 会按 GBK 解析中文并报语法错。
- `scan-full.ps1 -Drives C:,D:,E:` 在 `-File` 模式下整串会被当成一个字符串，脚本里已按逗号拆开处理。
- 读 `index.json` / `full.json` 时一定带 `-Encoding UTF8`：这两份是 UTF-8 无 BOM，PowerShell 5.1 的 `Get-Content -Raw` 默认按 GBK 读，中文路径会读坏，`ConvertFrom-Json` 报 "Unrecognized escape sequence"。
- 两个引擎写出的 `index.json` 体积不同：Windows PowerShell 5.1 的 `ConvertTo-Json` 缩进更大、还会把 `&` 转成 `\u0026`，同一份数据在 5.1 下约 444KB、pwsh 7 下约 245KB。**内容一致、都能解析**，只是文件大小和格式不同，不必当成异常。

## 公开仓库前请注意

`index.json` / `index.md` / `full.json` / `full.md` 是**本机快照**，包含用户名、主机名、完整文件路径、已装软件清单、MCP 服务器名。它们已写进 `.gitignore`，新提交不会再带上。

但 v0.1.0 之前的提交历史里还留着当时的快照（那时还没忽略）。要把仓库从 private 改成 public，必须先处理历史——改写历史或另起一个干净仓库只推当前版本——**不要直接点 public**。

另外 `manual.md` 在本仓库里是**模板版**（路径都是占位写法）。你自己填的版本会带本机真实路径和软件版本，属于快照，别提交上来。

脚本本身（`scan.ps1`、`scan-full.ps1`、`SKILL.md`、`README.md`、`examples/`）不含个人信息。
