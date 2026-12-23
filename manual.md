# 本机使用手册（模板版）

> 这份文件回答「这类活该用谁」。机器只负责发现事实（`index.json` / `index.md`），
> 判断和坑写在这里。事实每跑一次 `scan.ps1` 会变，判断要人复核。
>
> **这是模板版**：里面的路径都是占位写法。先在自己机器上跑一次 `scan.ps1`，再按 `index.json` 里的真实路径替换。
> 最近核对：（扫描后自动回写）

## 0. 先记住几件事

1. 工具在本机有四种状态，别搞混：
   - **在 PATH 里**：直接敲名字就能用。
   - **装了但不在 PATH**：必须写绝对路径，`index.json` 的 `offPathInstalled` 里查。
   - **真没有**：才谈安装，安装前按第 2 节说清三件事。
   - **只在 AI 会话的 PATH 里**：摘要写 `(仅会话)`，明细在 `index.json` 的 `sessionOnlyInstalled`。这些命令在当前 AI 会话里能跑，你自己开 cmd 敲不到；脚本里要用就写绝对路径，而且客户端更新或清缓存后可能消失（poppler、tectonic、pnpm 的 shim 常是这类）。
2. **python 是万能备胎**：pillow / opencv / pymupdf / paddleocr / easyocr / pandas / torch 这类常见库通常已经在 site-packages 里（具体清单看 `index.json` 的 `packages.pip`），很多"要装个工具"的活写 20 行脚本就完事。
3. **盘符**：别凭印象，`index.json` 的 `host.disks` 有每个盘的剩余空间；大文件、模型权重、转码临时文件放到空间最大的那个盘。
4. **硬件天花板**：内存和显存决定能干什么（看 `index.json` 的 `host` 段）。小模型推理、普通转码没问题；大模型微调、4K 多轨别指望。

## 1. 能力类别：每类三行

### 视频转码剪辑

- 首选：能拿到**完整版 ffmpeg**（libx264/libaom/libsvtav1/libvpx/mp3lame 齐全）就用它。软件夹带的那份通常也能用，但有的夹带版是裁剪过的、编解码器不全，只当最后手段。
  路径形如 `C:\Users\<user>\AppData\Local\<软件名>\<版本目录>\...\ffmpeg.exe`。
- 备选：`winget install Gyan.FFmpeg`，装完进 PATH，一劳永逸。
- 注意：夹带版路径带版本号，软件一升级就变，别写死进脚本，用 `index.json` / `full.json` 现查；共享库版本要从它自己目录运行（同目录 dll 要跟着）。

### 图片批量处理

- 首选：**python + pillow**（缩放、水印、格式转换、EXIF、批量重命名）或 **opencv**（滤波、检测、视频帧）。
- 备选：确实要 `magick` 命令行就 `winget install ImageMagick.ImageMagick`。
- 注意：Windows 自带 `System32\convert.exe` 是磁盘转换工具，不是 ImageMagick，别调错。

### OCR 文字识别

- 首选：`tesseract`（通常装在 `C:\Program Files\Tesseract-OCR\`，安装时勾上 `chi_sim` / `eng` / `osd`），多数情况**不在 PATH，要写全路径**。
- 备选：python 的 `paddleocr`（中文竖排/表格更强，首次跑要联网下模型）、`easyocr`（吃显存）。
- 注意：中文识别加 `-l chi_sim`；PDF 先 `pdftoppm -r 300 -png` 转图再 OCR，直接喂 PDF 会失败（`pdftoppm` 一般也不在 PATH）。

### 文档转换（PDF / Word / Excel / PPT）

- 首选：**pymupdf**（PDF 拆页、提文字、转图、加密）+ **python-docx / openpyxl / python-pptx** 读写 Office 文件。
- 备选：`pdftoppm` / `pdfinfo`（poppler）、`pdftotext`（Git 自带，在 `<盘符>:\<软件目录>\git\mingw64\bin`）、WPS 专业版 COM `kwps.Application` 做 docx→pdf。
- 注意：Pandoc、LibreOffice 要单独装；「PDF 扫回可编辑 Word」这种排版还原一般做不了，别硬吹。WPS COM 用前先拿小文件试。

### 压缩解压

- 首选：**WinRAR 命令行** `<盘符>:\<软件目录>\winrar\Rar.exe`（**不在 PATH**）；GUI 是同目录的 `WinRAR.exe`。或者干脆 `winget install 7zip.7zip`。
- 备选：`tar`（bsdtar，能读 zip/7z/tar 全家桶）、PowerShell `Compress-Archive`（只 zip，2GB 以上容易炸）。
- 注意：全盘经常能找到好几份 `7z.exe`，基本都是别的软件夹带的（驱动、更新框架、聊天软件插件），版本旧、随时可能被删，**不要当通用 7z 用**。

### 下载抓取

- 首选：`curl`（系统自带）。走代理加 `-x http://127.0.0.1:<代理端口>`，直连加 `--noproxy *`。
- 备选：`Invoke-WebRequest`（PowerShell 原生）、`Start-BitsTransfer`（大文件断点续传）、`aria2c`（多线程，常由下载软件夹带：`<盘符>:\<软件目录>\...\aria2c.exe`）。
- 注意：yt-dlp 一般要自己装 `yt-dlp.yt-dlp`，装完配 ffmpeg 合并音视频。

### 音视频转写

- 首选：ffmpeg + faster-whisper（`pip install faster-whisper`）；代码里指定 ffmpeg 绝对路径最稳，别指望它在 PATH。
- 备选：whisper.cpp 这类本地实现，按显存选模型。
- 注意：内存/显存有限时别一上来 `large-v3`，`small` / `medium` 往往就是上限附近。

### 文本处理

- 首选：`rg`（找内容）+ PowerShell 原生 `ConvertFrom-Json` / `Import-Csv` / `Select-String` / `ConvertTo-Json`。
- 备选：python + pandas（表格类）；Git 自带 `sed` / `awk` / `perl`（在 `<盘符>:\<软件目录>\git\usr\bin`）。
- 注意：jq 不一定有，写管道前先确认；确实要就 `winget install jqlang.jq`。

### 开发运行时

- 首选：python（`%LOCALAPPDATA%\Programs\Python\PythonXXX`）、node + npm、git、gh、VS Code；装在自建目录里的用 `<盘符>:\<软件目录>` 自己拼。
- 备选：pnpm（见坑 1）；dotnet 常常只有运行时没 SDK；java / go / rust 按需装。
- 注意：PATH 里有非标准安装根（比如 `X:\Tools`）时，动 PATH 前先看清依赖，别把开发链搞断。

### 系统清理卸载

- 首选：`winget` → `winget list` 查、`winget uninstall --id <ID>` 卸；注册表全量明细在 `index.json` 的 `apps`（含 Publisher / InstallLocation / UninstallString / EstimatedSize）。
- 备选：直接跑 `apps[].uninstall` 里的原始卸载命令；UWP/MSIX 用 `Remove-AppxPackage`（只有 Windows PowerShell 5.1 有，pwsh 7 里没有这个 cmdlet）。
- 注意：删之前必须按第 3 节反查依赖，别看完注册表就动手。

### 网络诊断

- 首选：`Test-NetConnection -ComputerName x -Port y` / `Resolve-DnsName`（PowerShell，输出好读）。
- 备选：`ping` / `tracert` / `nslookup`；`curl -v` 看 TLS 握手；`ssh -V`。
- 注意：系统代理端口以 `index.json` 的 `env.proxy` 为准，诊断"连不上"时先分清是代理挂了还是目标挂了。

### 数据库

- 首选：`sqlite3`（常随 Android platform-tools 一起装）+ python 内置 `sqlite3`。
- 备选：psql / mysql / redis-cli / mongosh 按需装客户端。
- 注意：夹带进来的 `sqlite3` 会随原软件升级变版本，别写死路径。

### 本地 AI 模型

- 首选：`torch`（有 NVIDIA 显卡且 CUDA 可用就能跑推理脚本）；微调只能挑小模型 + 量化。
- 备选：要"本地跑对话模型"就装 `Ollama.Ollama` 或 llama.cpp。
- 注意：有 torch ≠ 有模型权重；内存 + 显存决定只玩得动多大的量化模型。

## 2. 装东西之前必须说的三件事

模板：**装什么**（包名/版本）、**装到哪**（目录 + 是否改 PATH）、**干什么用**（解决哪个具体问题）。等确认再动手。

候选包（先用 `winget show <id>` 核实当前版本再动手）：

| 需求 | winget id | 装完怎么验 |
| --- | --- | --- |
| 视频转码 / 转写前置 | `Gyan.FFmpeg` | `ffmpeg -version` |
| 图片命令行批处理 | `ImageMagick.ImageMagick` | `magick -version` |
| 通用 OCR | `UB-Mannheim.TesseractOCR` | `tesseract --version` |
| 文档互转 | `JohnMacFarlane.Pandoc` | `pandoc --version` |
| Office 转 PDF（无 WPS 时） | `TheDocumentFoundation.LibreOffice` | `soffice --version` |
| 7z 压缩 | `7zip.7zip` | `7z i` |
| 视频/音频下载 | `yt-dlp.yt-dlp` | `yt-dlp --version` |
| 多线程下载 | `aria2.aria2` | `aria2c --version` |
| JSON 处理 | `jqlang.jq` | `jq --version` |
| 快速搜索 | `BurntSushi.ripgrep.MSVC` | `rg --version` |
| 本地大模型运行 | `Ollama.Ollama` | `ollama --version` |
| 独立 sqlite 命令行 | `SQLite.SQLite` | `sqlite3 --version` |

装完一律：重跑 `.\scan.ps1`，确认 `index.md` 里对应类别从"无"变成有。

## 3. 删东西之前：怎么反查依赖

1. **定位是谁**：`winget list --id <ID>` 或看 `index.json → apps[]` 的 `hive` / `key` / `installDir`。
2. **谁在调用它**（三条一起看，缺一条就会删错）：
   - PATH 反查：`index.json → path.byDir`（注册表用户+机器）和 `path.processOnly`（只在 AI 会话里）里有没有它的目录；
   - 命令反查：`Get-Command <名> -All`、`where.exe <名>`；
   - 配置反查：在 AI 客户端配置、项目 `AGENTS.md`、脚本里搜绝对路径。
3. **常见耦合**（按自己机器替换）：
   - Android platform-tools（winget 包）→ 同时提供 `adb`、`fastboot`、`sqlite3`；
   - Git for Windows → 提供 `pdftotext`、`sed`、`awk`、`perl`；
   - WPS 专业版 → 注册了 COM `kwps.Application`，docx→pdf 的备选方案依赖它；
   - AI 运行时缓存 `C:\Users\<user>\.cache\<运行时>\...` → 提供 `pdftoppm`、`pdfinfo`、`pnpm` shim，删缓存这些就没了；
   - 自建软件根 `<盘符>:\<软件目录>` → node / git / VS Code 可能都在这，动它等于废掉开发链。
4. **删之前先备份**：`InstallLocation` 里的配置、`%APPDATA%` 下同名目录、以及你自己改过的 PATH 片段。

## 4. 已知坑（按踩坑概率排序）

1. **pnpm 全局 bin 不在 PATH**：`C:\Users\<user>\AppData\Local\pnpm\bin` 可能缺失，pnpm 装的全局命令敲不出来。修：`pnpm setup` 后重开终端。
2. **dotnet 常常只有运行时没有 SDK**：`C:\Program Files\dotnet\dotnet.exe` 在 PATH，`dotnet --list-runtimes` 正常，但 `dotnet --version` 报 "The command could not be loaded"、`dotnet build/new` 用不了。要用得装 .NET SDK；档案因此改看 `--list-runtimes`，不再误报"装得不完整"。
3. **第三方夹带的工具路径会变**：路径里带版本目录，软件一升级就失效。别把这类绝对路径写死进脚本，用 `index.json` / `full.json` 现查。
4. **装了但不在 PATH**：tesseract、Rar/UnRAR、pdftotext、7za 之类，写命令时要绝对路径。
5. **poppler 是借来的**：`pdftoppm` / `pdfinfo` 来自 AI 运行时缓存，客户端更新或清缓存后可能消失，别写成永久依赖。
6. **代理端口别写死**：以系统代理为准（`index.json` 的 `env.proxy`）；同时注意全局 `url.*.insteadOf` 的代理改写会破坏 git 认证。
7. **内存吃紧**：转码、本地模型、`npm install` 并行时容易卡，先看任务管理器或监控工具的历史再判断。
8. **pnpm 的 shim 可能在 AI 运行时里**（`...\dependencies\bin\fallback\pnpm.cmd`），不是独立安装。
9. **同名工具全盘有多份**：删东西前先确认删的是哪一份，`full.md` 里有完整分布。

## 5. 维护约定

- 事实层：`.\scan.ps1`（约 5-7 秒）。改了 PATH、装了/卸了软件、加了 MCP 或技能，都重跑一次。
- 头部那行「最近核对」由 `scan.ps1` 扫完自动回写（日期 + PATH 可执行/注册表软件/winget/pip 四个计数），别手改；其余内容仍归人工。
- `index.json` 的 `path.byDir` 只取注册表 用户+机器 的 PATH；AI 会话注入的目录单列在 `path.processOnly`，能力表里对应工具标 `仅会话`。
- 语义层：这份 `manual.md` 只在**判断变了**的时候改（换了首选工具、发现新坑），不要每次扫描重写。
- 过期判定：`index.json → generatedAt` 超过 7 天，下次用之前先刷新，或者明确告诉用户"这是旧清单"。
- 脚本编码：`scan.ps1` 必须存成 **UTF-8 with BOM**，否则 Windows PowerShell 5.1 会按 GBK 解析中文并报语法错。
- 两个引擎结果会有细微差异（例如 pwsh 7 没有 `Remove-AppxPackage`），以实际运行环境为准。
- 想自动刷新（可选）：

```powershell
schtasks /Create /SC WEEKLY /D SUN /ST 20:00 /TN "本机档案扫描" `
  /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"<档案目录>\scan.ps1\" -Quiet" /F
```

## 6. 全盘扫描（找漏网的，一两分钟）

日常的 `scan.ps1` 只扫常用位置，会漏掉"别的软件夹带"的工具——全盘扫一遍才能发现。

```powershell
pwsh -NoProfile -File .\scan-full.ps1
```

- 耗时看磁盘大小，一般一两分钟。
- 产出 `full.md`：各盘占用、每盘一级目录、大工具全盘几份几路径、最大文件。
- 产出 `full.json`：全盘可执行文件清单（不含 node_modules/site-packages/WinSxS 噪音）。
- `scan.ps1` 会自动读 `full.json`，把全盘找到的工具也算进能力清单；`full.json` 超过 30 天会提示过期。
- 什么时候跑：装了大软件之后，或者每季度一次。平时不用。
