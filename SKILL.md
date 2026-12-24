---
name: benji-dangan
description: 本机能力清单（本机档案）。接活前用它判断本机有没有能用的工具、装在哪、能不能替代；安装前生成"装什么/装哪/干什么用"三件事；删除前反查依赖。涉及任何"本机有没有 X""怎么装""能不能删"的问题都必须先查这里。
---

# 本机档案：查询与维护

档案位置：优先读环境变量 `BENJI_DANGAN_HOME`；未设置时默认在 `<我的文档>\ChatGPT\本机档案\`（Windows 上通常是 `%USERPROFILE%\Documents\ChatGPT\本机档案`）。装在别处时设置该环境变量，或把下面的 `$archive` 换成实际目录。

**生效版本只有一份**：你的 AI 客户端技能目录（如 `~/.codex/skills/benji-dangan`）应是指向这个档案目录的链接。改规则就改这里的 `SKILL.md`，不要从 GitHub 那个公开仓库自动拉取或覆盖——那是给外人看的分发版，谁都能提 PR，拉下来改的是模型行为。

| 文件 | 用途 | 维护 |
| --- | --- | --- |
| `index.md` | 约 2KB 摘要，13 类能力命中情况 | 自动（scan.ps1） |
| `index.json` | 全量明细：PATH 可执行、注册表软件、pip/npm/winget 包、技能、MCP、脚本、环境 | 自动（scan.ps1） |
| `full.md` | 全盘扫描摘要：各盘占用、每盘一级目录、大工具全盘几份几路径、最大文件 | 自动（scan-full.ps1） |
| `full.json` | 全盘明细：108 万文件里筛出的 5000+ 个可执行文件、目录占用、>200MB 大文件 | 自动（scan-full.ps1） |
| `manual.md` | 每类活该用谁、有什么坑（公开模板版） | 人工 |
| `manual.local.md` | 同一份手册的本机真实版，含本机绝对路径；不入库，存在时优先读它 | 人工 |
| `scan.ps1` | 扫描器，5-7 秒 | 人工 |
| `scan-full.ps1` | 全盘扫描器，2-4 分钟 | 人工 |

## 什么时候必须查

1. 用户问「能不能做某件事」「本机有没有 X」——先读 `index.md`，不要去扫机器或凭印象。
2. 要做的事可能用到外部工具（转码、OCR、压缩、下载、文档转换、数据库、AI 模型）——先读 `index.md`，再读手册对应小节（`manual.local.md` 存在就读它，否则读 `manual.md`）。
3. 准备安装任何东西——先查是否已有替代（含"装了但不在 PATH"的），没有才提安装。
4. 准备卸载/删除软件或目录——先按手册第 3 节反查依赖（同上，本机版优先）。
5. 用户问某段以前写的脚本/某个技能在哪——查 `index.json` 的 `customScripts`、`codex.skills`、`codex.skillScripts`。

不需要查的场景：纯文本处理、纯 Windows 系统命令（`Get-ChildItem` 之类）、用户已经点名要用某个工具且本机显然有。

## 怎么查（别整段塞进上下文）

```powershell
$archive = if ($env:BENJI_DANGAN_HOME) { $env:BENJI_DANGAN_HOME } else { Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ChatGPT\本机档案' }
$j = Get-Content (Join-Path $archive 'index.json') -Raw -Encoding UTF8 | ConvertFrom-Json

# 某能力类别命中了什么
$j.capabilities | Where-Object { $_.category -match 'OCR' } | Format-Table tool,kind,version,path

# 某命令在不在 PATH、装在哪
$j.path.entries | Where-Object { $_.name -eq 'ffmpeg' }

# 装了但不在 PATH 的（必须用绝对路径）
$j.offPathInstalled

# 已装软件：谁发布的、装哪、怎么卸
$j.apps | Where-Object { $_.name -match 'Adobe' } | Format-Table name,version,publisher,installDir,uninstall

# python 包 / npm 全局包
$j.packages.pip | Where-Object { $_.name -eq 'pillow' }
```

`index.md` 里标 `(不在PATH)` 的工具：`path` 字段是绝对路径，直接调，别先装一遍。

标 `(仅会话)` 的是另一种情况：工具只在 Codex 会话注入的 PATH 里（poppler、tectonic、Codex 自带 rg、pnpm shim 等）。这个会话里能敲到，用户自己开的 cmd 里敲不到——脚本里要用就写绝对路径，别写成长期依赖，也别据此跟用户说"你已经装好了"。

```powershell
$j.sessionOnlyInstalled          # 仅会话可用的工具 + 绝对路径
$j.path.processOnly              # 会话独有目录（不计入 PATH 计数）
```

## 全盘索引怎么用

`scan.ps1` 会自动读 `full.json`（存在且不超过 30 天），把全盘找到的工具也算进能力清单——所以"别的软件夹带的 ffmpeg/aria2c"这类也能答出来。要查某个工具在全盘有几份：

```powershell
$f = Get-Content (Join-Path $archive 'full.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$f.tools | Where-Object { $_.name -eq 'ffmpeg.exe' } | Select-Object path, mb, modified
$f.dirs  | Sort-Object { [double]$_['mb'] } -Descending | Select-Object -First 10 path, mb
```

夹带工具的坑：路径里常带版本号（如 `app-1.2.3` 这种目录），软件一升级就失效，**不要写死进脚本**。日常扫描只扫重点目录（5 秒）；装了大软件之后跑一次 `scan-full.ps1` 更新全盘索引。

## 「我下载过什么」/「某个文件还在不在」

这类问题不要凭印象，也别现场翻浏览器。按顺序来：

1. 先跑一次额外采集（默认不跑，因为含隐私）：

```powershell
pwsh -NoProfile -File (Join-Path $archive 'scan-extras.ps1')
```

2. 再查 `extras.json`：

```powershell
$x = Get-Content (Join-Path $archive 'extras.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$x.archives.items        | Where-Object { $_.path -match '关键词' }
$x.browserDownloads.items | Where-Object { $_.target -match '关键词' } | Select-Object time, target, mb, browser
```

3. 回答时说清来源（下载目录扫描 / 浏览器下载表）和采集时间。没跑过 extras、或文件是采集之后才删的，就说"可能不在里面"，不要断言"没下载过"。

隐私：`extras.json` / `extras.md` 只在本机，绝不提交、上传或转发；引用时提文件名，别把完整路径贴给外部。

## 复核规则（清单只做发现，不做担保）

命中之后，动手前跑一次便宜且确定的检查：

```powershell
Get-Command <名> -ErrorAction SilentlyContinue           # 在 PATH 里吗
& <绝对路径> --version                                  # 能用吗
python -c "import X; print(X.__version__)"               # python 包在吗
```

清单过期很正常，复核很便宜。**不要**因为清单说"有"就直接写进交付脚本。

## 过期判定

```powershell
$j.generatedAt   # 例如 2026-12-23 23:34:52
```

- 7 天内：直接用，仍按上面复核。
- 超过 7 天：**先问机主要不要重扫**，不要自己跑。他同意后再执行 `pwsh -NoProfile -File (Join-Path $archive 'scan.ps1')`（或 `powershell -ExecutionPolicy Bypass -File ...`）。
- 机主不想重扫、或者跑不了（脚本报错、被策略拦）：继续用，但回答里必须写明「索引是 X 天前的，可能有变」。

扫描器常用参数：`-SkipWinget`（省 ~9 秒）、`-Quiet`（少输出）、`-DebugRaw`（把外部命令原始输出写到 `debug\`）、`-PassThru`（返回结果对象）、`-MaxSummaryBytes`（摘要上限，默认 2048，超了自动出精简版）。

注意：`scan.ps1` 存成 UTF-8 with BOM（5.1 才不会乱码报错）；用 `powershell.exe` 或 `pwsh` 跑都行，两者结果会有细微差异（如 `Remove-AppxPackage` 只在 5.1 里存在）。

## 安装规则

提安装前必须给出三件事，然后等确认：**装什么**（winget id / pip 包 + 版本）、**装到哪**（目录、是否改 PATH）、**干什么用**（解决哪个具体问题）。

`manual.md` 第 2 节有已核实存在的 winget id 表，优先从里面选。装完重跑 `scan.ps1` 验证清单变化。

## 删除规则

回答「能不能删」必须包含：谁装的（`apps[].hive`/`key`/`installSource`）、谁在依赖（PATH 反查 + `Get-Command` + 配置里搜绝对路径）、删了会坏什么。本机已知耦合见 `manual.md` 第 3 节。

## 维护

- 事实层：改了 PATH、装了/卸了软件、加了 MCP/技能/插件 → 重跑 `scan.ps1`。它扫完会顺手把 `manual.md` 头部「最近核对」那行的日期和计数改成这次的，其余内容不动。
- 语义层：判断变了（换首选、发现新坑）→ 改 `manual.md`，并在文件头更新"最近核对"日期。
- 隐私红线：脚本只记路径、版本、包名；**不记 token、密码、api key、聊天记录**。`config.toml` 的 MCP 环境变量只记变量名，不记值。
- 摘要体积：`index.md` 必须 < 2048 字节，脚本会打印实际字节数；超了要精简渲染模板而不是删能力类别。
