#Requires -Version 5.1
<#
.SYNOPSIS
    本机档案扫描器：生成 index.json（全量明细）与 index.md（<2KB 摘要）。

.DESCRIPTION
    只做“发现”，不做“担保”。命中任何工具后仍应现场复核一次。
    不记录 token、密码、api key、浏览器数据、聊天记录。

.PARAMETER OutDir
    输出目录，默认脚本所在目录。

.PARAMETER ProjectRoots
    需要扫描“自己写的脚本”（scripts/bin/tools）的项目根目录，默认见 $script:DefaultProjectRoots。

.PARAMETER ExtraProbeRoots
    额外的“装了但不在 PATH”探针根目录。默认探针根见 Get-DefaultProbeRoots（程序目录 + 非系统盘 PATH 里的软件集合根），一般不用传。

.PARAMETER SkipWinget
    跳过 winget list（它是最慢的一步，约 9 秒）。

.PARAMETER TimeoutSec
    并行外部命令的总等待上限，默认 25 秒。

.PARAMETER MaxSummaryBytes
    index.md 的字节上限，默认 2048。超了自动改用精简版（类别少列一项、不写仅会话说明和多份命中明细）。

.PARAMETER KeepHistory
    每次扫描把 index.json 快照到 history\index-<时间戳>.json，只保留最近 30 份。默认开启，用 -KeepHistory:$false 关掉。

.EXAMPLE
    .\scan.ps1

.EXAMPLE
    .\scan.ps1 -SkipWinget -Quiet
#>
[CmdletBinding()]
param(
    [string]$OutDir,
    [string[]]$ProjectRoots,
    [string[]]$ExtraProbeRoots,
    [switch]$SkipWinget,
    [int]$TimeoutSec = 25,
    [switch]$Quiet,
    [switch]$DebugRaw,
    [switch]$PassThru,
    [int]$MaxSummaryBytes = 2048,
    [bool]$KeepHistory = $true
)

$ErrorActionPreference = 'Continue'
$scanStartedAt = Get-Date
$swTotal = [System.Diagnostics.Stopwatch]::StartNew()
# 注意别叫 $script:Version：下面能力表循环里有脚本级的 $version（大小写不敏感，会互相覆盖）
$script:ScannerVersion = '0.2.0'

if (-not $OutDir) { $OutDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path } }
if (-not (Test-Path -LiteralPath $OutDir)) { $null = New-Item -ItemType Directory -Path $OutDir -Force }

# 默认项目根：不写死盘符/用户名。“我的文档”可能被重定向到别的盘（本机就在 D:），
# 所以先问系统要 MyDocuments，再退回 %USERPROFILE%\Documents。
$script:DefaultProjectRoots = @()
$docsDir = [Environment]::GetFolderPath('MyDocuments')
foreach ($cand in @(
        $(if ($docsDir) { Join-Path $docsDir 'ChatGPT' }),
        (Join-Path $env:USERPROFILE 'Documents\ChatGPT')
    )) {
    if ($cand -and (Test-Path -LiteralPath $cand)) { $script:DefaultProjectRoots += $cand }
}
$script:DefaultProjectRoots = @($script:DefaultProjectRoots | Select-Object -Unique)
if (-not $ProjectRoots -or $ProjectRoots.Count -eq 0) { $ProjectRoots = $script:DefaultProjectRoots }

$script:ExcludedDirNames = @(
    'node_modules', '.git', '.venv', 'venv', 'env', 'dist', 'build', 'target',
    'site-packages', '__pycache__', '.next', '.cache', '.gradle', '.idea',
    'out', 'obj', 'binaries', 'tmp', 'temp'
)

$script:Warnings = New-Object System.Collections.Generic.List[string]
$script:OffPathTools = New-Object System.Collections.Generic.List[object]
$script:SessionOnlyTools = New-Object System.Collections.Generic.List[object]

function Add-Warning {
    param([string]$Message)
    if ($script:Warnings -notcontains $Message) { $script:Warnings.Add($Message) }
}

function Format-ShortError {
    # 异常消息可能带几 MB 原文（ConvertFrom-Json 就干过），只留第一行并截断
    param($ErrorRecord, [int]$MaxLength = 160)
    $msg = if ($ErrorRecord.Exception) { $ErrorRecord.Exception.Message } else { [string]$ErrorRecord }
    if (-not $msg) { return '未知错误' }
    $msg = ($msg -split "`r?`n")[0]
    if ($msg.Length -gt $MaxLength) { $msg = $msg.Substring(0, $MaxLength) + '…' }
    return $msg
}

# ---------------------------------------------------------------- 并行执行外部命令

function Start-NativeBatch {
    <#
        一次性把所有外部命令拉起来，用 .NET Process 异步读 stdout，避免串行等待。
        $Jobs: @{ Id; File; Argv; Env; Utf8 }
    #>
    param([object[]]$Jobs)

    $defaultEnc = [Console]::OutputEncoding
    if (-not $defaultEnc) { $defaultEnc = [System.Text.Encoding]::Default }
    $handles = New-Object System.Collections.Generic.List[object]

    foreach ($j in $Jobs) {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $j.File
        if ($j.Argv -and $j.Argv.Count -gt 0) { $psi.Arguments = ($j.Argv -join ' ') }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $enc = if ($j.Utf8) { [System.Text.Encoding]::UTF8 } else { $defaultEnc }
        $psi.StandardOutputEncoding = $enc
        $psi.StandardErrorEncoding = $enc
        if ($j.Env) {
            foreach ($k in $j.Env.Keys) { $psi.EnvironmentVariables[$k] = [string]$j.Env[$k] }
        }
        $proc = [System.Diagnostics.Process]::new()
        $proc.StartInfo = $psi
        try {
            if (-not $proc.Start()) { continue }
        }
        catch {
            Add-Warning "无法启动 $($j.File)：$(Format-ShortError $_)"
            continue
        }
        $handles.Add([pscustomobject]@{
                Id      = $j.Id
                Proc    = $proc
                OutTask = $proc.StandardOutput.ReadToEndAsync()
                ErrTask = $proc.StandardError.ReadToEndAsync()
                TimedOut = $false
            })
    }
    return [pscustomobject]@{ Handles = $handles }
}

function Receive-NativeBatch {
    param($Batch, [int]$TimeoutSec)

    $tasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
    foreach ($h in $Batch.Handles) {
        $tasks.Add($h.OutTask)
        $tasks.Add($h.ErrTask)
    }
    if ($tasks.Count -gt 0) {
        try { $null = [System.Threading.Tasks.Task]::WaitAll($tasks.ToArray(), [Math]::Max(1000, $TimeoutSec * 1000)) }
        catch { }
    }
    foreach ($h in $Batch.Handles) {
        if (-not $h.OutTask.IsCompleted) {
            $h.TimedOut = $true
            try { $h.Proc.Kill() } catch { }
        }
    }

    $result = @{}
    foreach ($h in $Batch.Handles) {
        $out = ''
        $err = ''
        try { $null = $h.OutTask.Wait(3000); $out = $h.OutTask.Result } catch { }
        try { $null = $h.ErrTask.Wait(1500); $err = $h.ErrTask.Result } catch { }
        $code = $null
        try { if ($h.Proc.WaitForExit(1500)) { $code = $h.Proc.ExitCode } } catch { }
        try { $h.Proc.Dispose() } catch { }
        $result[$h.Id] = [ordered]@{
            exit     = $code
            out      = $out
            err      = $err
            timedOut = [bool]$h.TimedOut
        }
    }
    return $result
}

function Get-VersionToken {
    param([string]$Text)
    if (-not $Text) { return $null }
    $line = $Text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1
    if (-not $line) { return $null }
    $line = $line.Trim()
    # 优先取带点号的版本号（避免 "aria2 version 1.36.0" 里的 2 被当成版本）
    $m = [regex]::Match($line, '\d+\.\d+(\.\d+){0,2}([-\+][0-9A-Za-z\.\+\-]+)?')
    if ($m.Success) { return $m.Value }
    $m = [regex]::Match($line, '\d+(\.\d+){0,3}')
    if ($m.Success) { return $m.Value }
    if ($line.Length -gt 60) { return $line.Substring(0, 60) }
    return $line
}

# ---------------------------------------------------------------- 能力表（事实层）

function Get-CapabilityTable {
    # kind: exe（PATH 里找）/ pip（python 包）/ py（python 模块可导入）/ builtin（PowerShell 内置）
    @(
        @{
            key    = 'video'
            label  = '视频转码剪辑'
            hint   = 'winget install Gyan.FFmpeg'
            tools  = @(
                @{ n = 'ffmpeg'; v = @('-version'); kind = 'exe' }
                @{ n = 'ffprobe'; v = @('-version'); kind = 'exe' }
                @{ n = 'mkvmerge'; v = @('--version'); kind = 'exe' }
                @{ n = 'mpv'; v = @('--version'); kind = 'exe' }
                @{ n = 'imageio-ffmpeg'; v = $null; kind = 'pip' }
                @{ n = 'moviepy'; v = $null; kind = 'pip' }
                @{ n = 'av'; v = $null; kind = 'pip' }
            )
        }
        @{
            key    = 'image'
            label  = '图片批量处理'
            hint   = 'winget install ImageMagick.ImageMagick'
            tools  = @(
                @{ n = 'magick'; v = @('-version'); kind = 'exe' }
                @{ n = 'gm'; v = @('-version'); kind = 'exe' }
                @{ n = 'exiftool'; v = @('-ver'); kind = 'exe' }
                @{ n = 'optipng'; v = @('-v'); kind = 'exe' }
                @{ n = 'pngquant'; v = @('--version'); kind = 'exe' }
                @{ n = 'cwebp'; v = @('-version'); kind = 'exe' }
                @{ n = 'pillow'; v = $null; kind = 'pip' }
                @{ n = 'opencv-python'; v = $null; kind = 'pip' }
            )
        }
        @{
            key    = 'ocr'
            label  = 'OCR 文字识别'
            hint   = 'winget install UB-Mannheim.TesseractOCR'
            tools  = @(
                @{ n = 'tesseract'; v = @('--version'); kind = 'exe' }
                @{ n = 'pytesseract'; v = $null; kind = 'pip' }
                # paddleocr / easyocr 的 exe 是 pip 包的 console_scripts，只留 pip 那条（有版本号）
                @{ n = 'paddleocr'; v = $null; kind = 'pip' }
                @{ n = 'easyocr'; v = $null; kind = 'pip' }
            )
        }
        @{
            key    = 'doc'
            label  = '文档转换 PDF/Office'
            hint   = 'winget install JohnMacFarlane.Pandoc / TheDocumentFoundation.LibreOffice'
            tools  = @(
                @{ n = 'soffice'; v = @('--version'); kind = 'exe' }
                @{ n = 'pandoc'; v = @('--version'); kind = 'exe' }
                @{ n = 'pdftoppm'; v = @('-v'); kind = 'exe' }
                @{ n = 'pdftotext'; v = @('-v'); kind = 'exe' }
                @{ n = 'pdfinfo'; v = @('-v'); kind = 'exe' }
                @{ n = 'pdftocairo'; v = @('-v'); kind = 'exe' }
                @{ n = 'qpdf'; v = @('--version'); kind = 'exe' }
                @{ n = 'mutool'; v = @('-v'); kind = 'exe' }
                @{ n = 'wkhtmltopdf'; v = @('--version'); kind = 'exe' }
                @{ n = 'docx2pdf'; v = $null; kind = 'pip' }
                @{ n = 'pypdf'; v = $null; kind = 'pip' }
                @{ n = 'python-docx'; v = $null; kind = 'pip' }
                @{ n = 'pymupdf'; v = $null; kind = 'pip' }
                @{ n = 'openpyxl'; v = $null; kind = 'pip' }
                @{ n = 'python-pptx'; v = $null; kind = 'pip' }
                @{ n = 'pdfplumber'; v = $null; kind = 'pip' }
            )
        }
        @{
            key    = 'archive'
            label  = '压缩解压'
            hint   = 'winget install 7zip.7zip'
            tools  = @(
                @{ n = '7z'; v = @(); kind = 'exe' }
                @{ n = '7za'; v = @(); kind = 'exe' }
                @{ n = 'rar'; v = $null; kind = 'exe' }
                @{ n = 'unrar'; v = $null; kind = 'exe' }
                @{ n = 'tar'; v = @('--version'); kind = 'exe' }
                @{ n = 'zstd'; v = @('--version'); kind = 'exe' }
                @{ n = 'xz'; v = @('--version'); kind = 'exe' }
                @{ n = 'gzip'; v = @('--version'); kind = 'exe' }
                @{ n = 'Compress-Archive'; v = $null; kind = 'builtin' }
            )
        }
        @{
            key    = 'download'
            label  = '下载抓取'
            hint   = 'winget install yt-dlp.yt-dlp / aria2.aria2'
            tools  = @(
                @{ n = 'curl'; v = @('--version'); kind = 'exe' }
                @{ n = 'wget'; v = @('--version'); kind = 'exe' }
                @{ n = 'aria2c'; v = @('--version'); kind = 'exe' }
                @{ n = 'yt-dlp'; v = @('--version'); kind = 'exe' }
                @{ n = 'axcel'; v = $null; kind = 'exe' }
                @{ n = 'Invoke-WebRequest'; v = $null; kind = 'builtin' }
                @{ n = 'Start-BitsTransfer'; v = $null; kind = 'builtin' }
            )
        }
        @{
            key    = 'transcribe'
            label  = '音视频转写'
            hint   = 'pip install faster-whisper（ffmpeg 用绝对路径）'
            tools  = @(
                @{ n = 'whisper'; v = $null; kind = 'exe' }
                @{ n = 'whisper-ctranslate2'; v = $null; kind = 'exe' }
                @{ n = 'faster-whisper'; v = $null; kind = 'pip' }
                @{ n = 'openai-whisper'; v = $null; kind = 'pip' }
                @{ n = 'funasr'; v = $null; kind = 'pip' }
                @{ n = 'torchaudio'; v = $null; kind = 'pip' }
            )
        }
        @{
            key    = 'text'
            label  = '文本处理'
            hint   = 'winget install jqlang.jq / BurntSushi.ripgrep.MSVC'
            tools  = @(
                @{ n = 'rg'; v = @('--version'); kind = 'exe' }
                @{ n = 'jq'; v = @('--version'); kind = 'exe' }
                @{ n = 'sed'; v = @('--version'); kind = 'exe' }
                @{ n = 'awk'; v = @('--version'); kind = 'exe' }
                @{ n = 'perl'; v = @('-v'); kind = 'exe' }
                @{ n = 'ConvertFrom-Json'; v = $null; kind = 'builtin' }
                @{ n = 'Import-Csv'; v = $null; kind = 'builtin' }
                @{ n = 'Select-String'; v = $null; kind = 'builtin' }
            )
        }
        @{
            key    = 'dev'
            label  = '开发运行时'
            hint   = '按需：go / rustup / temurin JDK'
            tools  = @(
                @{ n = 'python'; v = @('--version'); kind = 'exe' }
                @{ n = 'node'; v = @('-v'); kind = 'exe' }
                @{ n = 'npm'; v = @('-v'); kind = 'exe' }
                @{ n = 'pnpm'; v = @('-v'); kind = 'exe' }
                @{ n = 'git'; v = @('--version'); kind = 'exe' }
                @{ n = 'gh'; v = @('--version'); kind = 'exe' }
                @{ n = 'uv'; v = @('--version'); kind = 'exe' }
                @{ n = 'code'; v = @('-v'); kind = 'exe' }
                @{ n = 'adb'; v = @('version'); kind = 'exe' }
                @{ n = 'go'; v = @('version'); kind = 'exe' }
                @{ n = 'rustc'; v = @('-V'); kind = 'exe' }
                @{ n = 'cargo'; v = @('-V'); kind = 'exe' }
                @{ n = 'java'; v = @('-version'); kind = 'exe' }
                @{ n = 'javac'; v = @('-version'); kind = 'exe' }
                # 有运行时没 SDK 时 --version 必然失败，换成 --list-runtimes（SDK 另行探测）
                @{ n = 'dotnet'; v = @('--list-runtimes'); kind = 'exe' }
                @{ n = 'deno'; v = @('--version'); kind = 'exe' }
                @{ n = 'bun'; v = @('--version'); kind = 'exe' }
            )
        }
        @{
            key    = 'cleanup'
            label  = '系统清理卸载'
            hint   = '本机已有 winget，优先用它'
            tools  = @(
                @{ n = 'winget'; v = @('--version'); kind = 'exe' }
                @{ n = 'choco'; v = @('--version'); kind = 'exe' }
                @{ n = 'scoop'; v = @('--version'); kind = 'exe' }
                @{ n = 'Get-Package'; v = $null; kind = 'builtin' }
                @{ n = 'Remove-AppxPackage'; v = $null; kind = 'builtin' }
            )
        }
        @{
            key    = 'net'
            label  = '网络诊断'
            hint   = '系统自带 ping/tracert/nslookup 已够用'
            tools  = @(
                @{ n = 'ping'; v = $null; kind = 'exe' }
                @{ n = 'tracert'; v = $null; kind = 'exe' }
                @{ n = 'nslookup'; v = $null; kind = 'exe' }
                @{ n = 'curl'; v = @('--version'); kind = 'exe' }
                @{ n = 'ssh'; v = @('-V'); kind = 'exe' }
                @{ n = 'telnet'; v = $null; kind = 'exe' }
                @{ n = 'Test-NetConnection'; v = $null; kind = 'builtin' }
                @{ n = 'Resolve-DnsName'; v = $null; kind = 'builtin' }
            )
        }
        @{
            key    = 'db'
            label  = '数据库'
            hint   = 'winget install SQLite.SQLite（psql/mysql 按需）'
            tools  = @(
                @{ n = 'sqlite3'; v = @('--version'); kind = 'exe' }
                @{ n = 'psql'; v = @('--version'); kind = 'exe' }
                @{ n = 'mysql'; v = @('--version'); kind = 'exe' }
                @{ n = 'redis-cli'; v = @('--version'); kind = 'exe' }
                @{ n = 'mongosh'; v = @('--version'); kind = 'exe' }
                @{ n = 'sqlite3'; v = @('-c'); kind = 'py'; pyArgs = @('-c', 'import sqlite3; print(sqlite3.sqlite_version)') }
                @{ n = 'sqlalchemy'; v = $null; kind = 'pip' }
            )
        }
        @{
            key    = 'ai'
            label  = '本地 AI 模型'
            hint   = 'winget install Ollama.Ollama（或 pip install torch）'
            tools  = @(
                @{ n = 'ollama'; v = @('--version'); kind = 'exe' }
                @{ n = 'llama-cli'; v = @('--version'); kind = 'exe' }
                @{ n = 'llama-server'; v = @('--version'); kind = 'exe' }
                @{ n = 'torch'; v = $null; kind = 'pip' }
                @{ n = 'transformers'; v = $null; kind = 'pip' }
                @{ n = 'llama-cpp-python'; v = $null; kind = 'pip' }
                @{ n = 'onnxruntime'; v = $null; kind = 'pip' }
                @{ n = 'diffusers'; v = $null; kind = 'pip' }
                @{ n = 'sentence-transformers'; v = $null; kind = 'pip' }
            )
        }
    )
}

# ---------------------------------------------------------------- PATH 扫描

function Get-RegistryPathDirs {
    <#
        权威 PATH：注册表 Machine + User 合并去重。
        不能直接读 $env:PATH：Codex/终端会往进程 PATH 里注入自己的目录
        （poppler、tectonic、powershell、Codex 自带的 rg 等），那样扫出来的
        "在 PATH"结论在用户自己开的 cmd 里根本不成立，计数还会随会话变化。
    #>
    $list = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($scope in @('Machine', 'User')) {
        $raw = $null
        try { $raw = [Environment]::GetEnvironmentVariable('Path', $scope) } catch { $raw = $null }
        if (-not $raw) { continue }
        foreach ($piece in ($raw -split ';')) {
            $d = $piece.Trim()
            if (-not $d) { continue }
            $d = [Environment]::ExpandEnvironmentVariables($d).TrimEnd('\')
            if (-not $d) { continue }
            $lower = $d.ToLowerInvariant()
            if ($seen.ContainsKey($lower)) { continue }
            $seen[$lower] = $true
            $list.Add($d)
        }
    }
    return $list.ToArray()
}

function Get-PathDirStats {
    <#
        统计每个目录里 PATHEXT 命中的文件数；给了 ExeMap 就顺手填
        "基础名（小写，无扩展）-> 完整路径"，先出现的赢。
    #>
    param([string[]]$Dirs, [string[]]$PathExt, [hashtable]$ExeMap)

    $byDir = New-Object System.Collections.Generic.List[object]
    foreach ($d in $Dirs) {
        if (-not (Test-Path -LiteralPath $d)) {
            $byDir.Add([ordered]@{ dir = $d; exists = $false; count = 0 })
            continue
        }
        $files = Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue |
            Where-Object { $PathExt -contains $_.Extension.ToUpperInvariant() }
        $byDir.Add([ordered]@{ dir = $d; exists = $true; count = $files.Count })
        if ($null -ne $ExeMap) {
            foreach ($f in $files) {
                $base = [System.IO.Path]::GetFileNameWithoutExtension($f.Name).ToLowerInvariant()
                if (-not $ExeMap.ContainsKey($base)) { $ExeMap[$base] = $f.FullName }
            }
        }
    }
    return $byDir.ToArray()
}

function Get-PathScan {
    $pathext = @()
    try {
        $pathext = ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PATHEXT -ErrorAction Stop).PATHEXT -split ';')
    }
    catch { $pathext = ($env:PATHEXT -split ';') }
    $pathext = @($pathext | Where-Object { $_ } | ForEach-Object { $_.ToUpperInvariant() })

    $authDirs = @(Get-RegistryPathDirs)
    $source = 'registry'
    if ($authDirs.Count -eq 0) {
        # 只有注册表都读不到的受限环境才退回进程 PATH，并明确标注
        $authDirs = @($env:PATH -split ';' | Where-Object { $_ } | ForEach-Object { $_.Trim().TrimEnd('\') } | Select-Object -Unique)
        $source = 'process'
        Add-Warning '注册表 PATH 读不到，退化为进程 PATH 采样（结果可能混入仅当前会话可用的目录）'
    }

    $exeMap = @{}   # 权威 PATH：用户自己开 cmd 敲得到的
    $byDir = @(Get-PathDirStats -Dirs $authDirs -PathExt $pathext -ExeMap $exeMap)

    # 进程独有目录：只在 Codex/终端这个会话里有效，单列，不参与"在 PATH"判定
    $authLower = @{}
    foreach ($d in $authDirs) { $authLower[$d.ToLowerInvariant()] = $true }
    $sessionDirs = @($env:PATH -split ';' | Where-Object { $_ } | ForEach-Object { $_.Trim().TrimEnd('\') } | Select-Object -Unique)
    $processOnlyDirs = @($sessionDirs | Where-Object { -not $authLower.ContainsKey($_.ToLowerInvariant()) })
    $sessionExeMap = @{}
    $processOnlyStats = @(Get-PathDirStats -Dirs $processOnlyDirs -PathExt $pathext -ExeMap $sessionExeMap)
    foreach ($k in @($sessionExeMap.Keys)) {
        if ($exeMap.ContainsKey($k)) { $sessionExeMap.Remove($k) }   # 权威 PATH 里有就以权威的为准
    }

    $entries = foreach ($k in ($exeMap.Keys | Sort-Object)) {
        [ordered]@{ name = $k; path = $exeMap[$k] }
    }
    $sessionEntries = foreach ($k in ($sessionExeMap.Keys | Sort-Object)) {
        [ordered]@{ name = $k; path = $sessionExeMap[$k] }
    }

    return [pscustomobject]@{
        Source           = $source
        Dirs             = $byDir
        ExeMap           = $exeMap
        Entries          = @($entries)
        DirCount         = $authDirs.Count
        ExeCount         = $exeMap.Count
        PathExt          = $pathext
        RawPath          = $authDirs
        ProcessOnly      = $processOnlyStats
        ProcessOnlyCount = $processOnlyDirs.Count
        SessionExeMap    = $sessionExeMap
        SessionEntries   = @($sessionEntries)
        SessionExeCount  = $sessionExeMap.Count
    }
}

# ---------------------------------------------------------------- 各类采集

function Get-HostFingerprint {
    <#
        主机名/用户名不进索引：这两个字段会随 index.json 进入模型上下文。
        只保留一个稳定的短指纹，方便区分机器，又不能直接读出原名。
    #>
    param([string]$Value)
    if (-not $Value) { return '' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value.ToLowerInvariant() + '|benji-dangan')
    $hash = [System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)
    return ('h' + (($hash[0..2] | ForEach-Object { $_.ToString('x2') }) -join ''))
}

function Get-MachineInfo {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue |
            Where-Object { $_.Name } |
            ForEach-Object {
                [ordered]@{
                    name    = $_.Name
                    vramGB  = if ($_.AdapterRAM -and $_.AdapterRAM -gt 0) { [Math]::Round($_.AdapterRAM / 1GB, 1) } else { $null }
                    driver  = $_.DriverVersion
                }
            })
    $disks = Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue |
        Sort-Object DeviceID
    $ramGb = if ($cs.TotalPhysicalMemory) { [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1) } else { $null }
    $allDisks = @($disks | ForEach-Object {
            [ordered]@{
                drive    = $_.DeviceID
                totalGB  = [Math]::Round($_.Size / 1GB, 1)
                freeGB   = [Math]::Round($_.FreeSpace / 1GB, 1)
                fileSystem = $_.FileSystem
            }
        })
    # 非系统盘也算上，方便看盘符布局（X:\Tools 之类的自建软件目录）
    [ordered]@{
        os          = ($os.Caption -replace '\s+', ' ').Trim()
        version     = $os.Version
        build       = $os.BuildNumber
        installDate = if ($os.InstallDate) { $os.InstallDate.ToString('yyyy-MM-dd') } else { $null }
    # 隐私：主机名和用户名会随 index.json 一起进模型上下文，这里只留指纹，不留真名
    computer    = (Get-HostFingerprint $cs.Name)
    user        = (Get-HostFingerprint $env:USERNAME)
        cpu         = if ($cpu) { ($cpu.Name -replace '\s+', ' ').Trim() } else { $null }
        cpuCores    = if ($cpu) { $cpu.NumberOfCores } else { $null }
        cpuThreads  = if ($cpu) { $cpu.NumberOfLogicalProcessors } else { $null }
        ramGB       = $ramGb
        gpus        = $gpus
        disks       = $allDisks
        psVersion   = $PSVersionTable.PSVersion.ToString()
        psEdition   = $PSVersionTable.PSEdition
    }
}

function Get-InstalledApps {
    $locations = @(
        @{ hive = 'hklm64'; path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' }
        @{ hive = 'hklm32'; path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' }
        @{ hive = 'hkcu'; path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' }
    )
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($loc in $locations) {
        $items = Get-ItemProperty -Path $loc.path -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName }
        foreach ($i in $items) {
            $list.Add([ordered]@{
                    name          = ([string]$i.DisplayName).Trim()
                    version       = if ($i.DisplayVersion) { [string]$i.DisplayVersion } else { $null }
                    publisher     = if ($i.Publisher) { [string]$i.Publisher } else { $null }
                    installDate   = if ($i.InstallDate) { [string]$i.InstallDate } else { $null }
                    installSource = if ($i.InstallSource) { [string]$i.InstallSource } else { $null }
                    installDir    = if ($i.InstallLocation) { ([string]$i.InstallLocation).Trim() } else { $null }
                    uninstall     = if ($i.QuietUninstallString) { [string]$i.QuietUninstallString } elseif ($i.UninstallString) { [string]$i.UninstallString } else { $null }
                    sizeMB        = if ($i.EstimatedSize) { [Math]::Round([double]$i.EstimatedSize / 1024, 1) } else { $null }
                    hive          = $loc.hive
                    key           = [string]$i.PSChildName
                    systemComponent = if ($null -ne $i.SystemComponent) { [int]$i.SystemComponent } else { 0 }
                })
        }
    }
    return , $list.ToArray()
}

function ConvertFrom-WingetList {
    param([string]$Text)
    $rows = New-Object System.Collections.Generic.List[object]
    if (-not $Text) { return , $rows.ToArray() }
    $lines = $Text -split "`r?`n"
    $seenHeader = $false
    foreach ($line in $lines) {
        $t = $line.Trim()
        if (-not $t) { continue }
        if ($t -match '^-{5,}') { $seenHeader = $true; continue }
        if ($t -match '^名称\s+ID\s+版本' -or $t -match '^Name\s+ID\s+Version') { $seenHeader = $true; continue }
        if (-not $seenHeader) { continue }
        if ($t -match '^(有|The following|没有|No installed)') { continue }
        $parts = @($line -split '\s{2,}' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($parts.Count -lt 2) { continue }
        $name = $parts[0]
        $id = $parts[1]
        $rest = @($parts | Select-Object -Skip 2)
        $version = $null; $available = $null; $source = $null
        foreach ($r in $rest) {
            if ($r -in @('winget', 'msstore')) { $source = $r; continue }
            if ($r -match '^\d') {
                if (-not $version) { $version = $r } elseif (-not $available) { $available = $r }
                continue
            }
        }
        $rows.Add([ordered]@{ name = $name; id = $id; version = $version; available = $available; source = $source })
    }
    return , $rows.ToArray()
}

function ConvertFrom-PnpmGlobal {
    param([string]$Text)
    $rows = New-Object System.Collections.Generic.List[object]
    if (-not $Text) { return , $rows.ToArray() }
    foreach ($line in ($Text -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -match '^([\w@/\.\-]+)\s+(v?\d[\w\.\-\+]*)$') {
            $rows.Add([ordered]@{ name = $Matches[1]; version = $Matches[2].TrimStart('v') })
        }
    }
    return , $rows.ToArray()
}

function Get-SkillInfo {
    param([string]$Root)
    $result = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $Root)) { return }
    $dirs = Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue
    foreach ($d in $dirs) {
        $skillFile = Join-Path $d.FullName 'SKILL.md'
        if (-not (Test-Path -LiteralPath $skillFile)) {
            # 分组目录（如 skills/.system）：把里面的子技能也展开
            $subSkills = @(Get-ChildItem -LiteralPath $d.FullName -Directory -ErrorAction SilentlyContinue |
                    Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'SKILL.md') })
            if ($subSkills.Count -gt 0) {
                foreach ($item in @(Get-SkillInfo -Root $d.FullName)) { if ($item) { $result.Add($item) } }
                continue
            }
        }
        $name = $d.Name
        $desc = $null
        if (Test-Path -LiteralPath $skillFile) {
            $head = Get-Content -LiteralPath $skillFile -TotalCount 12 -Encoding UTF8 -ErrorAction SilentlyContinue
            $inFront = $false
            for ($i = 0; $i -lt $head.Count; $i++) {
                $l = $head[$i]
                if ($l -match '^---\s*$') {
                    if ($inFront) { break } else { $inFront = $true; continue }
                }
                if (-not $inFront) { continue }
                if ($l -match '^name:\s*(.+)$') { $name = $Matches[1].Trim(' ', '"', "'") }
                elseif ($l -match '^description:\s*(.*)$') {
                    $val = $Matches[1].Trim()
                    if ($val -and $val -ne '|' -and $val -ne '>') { $desc = $val.Trim('"', "'") }
                    elseif ($i + 1 -lt $head.Count) { $desc = $head[$i + 1].Trim() }
                }
            }
        }
        if ($desc -and $desc.Length -gt 160) { $desc = $desc.Substring(0, 160) + '…' }
        $scripts = @()
        $scriptDir = Join-Path $d.FullName 'scripts'
        if (Test-Path -LiteralPath $scriptDir) {
            $scripts = @(Get-ChildItem -LiteralPath $scriptDir -File -Recurse -ErrorAction SilentlyContinue |
                    Select-Object -First 40 | ForEach-Object { $_.FullName })
        }
        $result.Add([ordered]@{
                name        = $name
                dir         = $d.Name
                path        = $d.FullName
                description = $desc
                hasSkillMd  = (Test-Path -LiteralPath $skillFile)
                scripts     = $scripts
            })
    }
    return $result.ToArray()
}

function Get-CodexAssets {
    $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
    $configPath = Join-Path $codexHome 'config.toml'

    $skillList = New-Object System.Collections.Generic.List[object]
    $skillScripts = New-Object System.Collections.Generic.List[string]
    foreach ($root in @((Join-Path $codexHome 'skills'), (Join-Path $env:USERPROFILE '.agents\skills'))) {
        foreach ($s in @(Get-SkillInfo -Root $root)) {
            if (-not $s) { continue }
            $skillList.Add($s)
            foreach ($sc in $s.scripts) { $skillScripts.Add([string]$sc) }
        }
    }

    $mcpServers = New-Object System.Collections.Generic.List[object]
    $plugins = New-Object System.Collections.Generic.List[object]
    $settings = [ordered]@{}
    if (Test-Path -LiteralPath $configPath) {
        $lines = Get-Content -LiteralPath $configPath -Encoding UTF8 -ErrorAction SilentlyContinue
        $current = $null
        $currentMcp = $null
        foreach ($line in $lines) {
            # 注意：先判断 .env 子表，否则 [mcp_servers.x.env] 会被当成一个服务器
            if ($line -match '^\[mcp_servers\.(?:"([^"]+)"|([^\.\]]+))\.env\]') {
                $current = @{ table = 'mcp-env' }
                continue
            }
            if ($line -match '^\[mcp_servers\.(?:"([^"]+)"|([^\.\]]+))\]') {
                $name = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
                $current = @{ table = 'mcp'; name = $name }
                $entry = [ordered]@{ name = $name; command = $null; args = $null; url = $null; note = $null }
                $mcpServers.Add($entry)
                $currentMcp = $entry
                continue
            }
            if ($line -match '^\[plugins\."?(?<n>[^"\]]+)"?\]') {
                $pname = $Matches['n']
                $current = @{ table = 'plugin'; name = $pname }
                $plugins.Add([ordered]@{ name = $pname; enabled = $null })
                continue
            }
            if ($line -match '^\[') { $current = @{ table = 'other' }; continue }

            if ($current -and $current.table -eq 'mcp') {
                $entry = $currentMcp
                if ($line -match '^command\s*=\s*(.+)$') { $entry.command = $Matches[1].Trim().Trim('"', "'") }
                elseif ($line -match '^args\s*=\s*\[(.*)\]') { $entry.args = $Matches[1].Trim() }
                elseif ($line -match '^url\s*=\s*(.+)$') { $entry.url = $Matches[1].Trim().Trim('"', "'") }
            }
            elseif ($current -and $current.table -eq 'mcp-env') {
                # 只记录出现过哪些环境变量名，绝不记录值（可能含 token）
                if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)\s*=' -and $currentMcp) {
                    $entry = $currentMcp
                    $keys = if ($entry.note) { "$($entry.note),$($Matches[1])" } else { $Matches[1] }
                    $entry.note = $keys
                }
            }
            elseif ($current -and $current.table -eq 'plugin') {
                if ($line -match '^enabled\s*=\s*(true|false)') {
                    $plugins[$plugins.Count - 1].enabled = [bool]::Parse($Matches[1])
                }
            }
            else {
                if ($line -match '^(model|model_provider|model_reasoning_effort|personality|sandbox_mode|approval_policy)\s*=\s*(.+)$') {
                    $settings[$Matches[1]] = $Matches[2].Trim().Trim('"', "'")
                }
            }
        }
    }

    $agentsFiles = @()
    foreach ($p in @((Join-Path $codexHome 'AGENTS.md'), (Join-Path $env:USERPROFILE '.agents\AGENTS.md'))) {
        if (Test-Path -LiteralPath $p) {
            $agentsFiles += [ordered]@{ path = $p; lines = @(Get-Content -LiteralPath $p -Encoding UTF8 -ErrorAction SilentlyContinue).Count }
        }
    }

    [ordered]@{
        codexHome    = $codexHome
        configPath   = $configPath
        settings     = $settings
        skills       = $skillList.ToArray()
        plugins      = $plugins.ToArray()
        mcpServers   = $mcpServers.ToArray()
        agentsFiles  = $agentsFiles
        skillScripts = $skillScripts.ToArray()
    }
}

function Get-ScriptHead {
    <#
        脚本首行注释当描述：读前几行，跳过 shebang / #Requires / @echo off，
        取第一条像注释的行。读不动就返回 $null。
    #>
    param([string]$Path)
    try {
        $head = Get-Content -LiteralPath $Path -TotalCount 6 -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    catch { return $null }
    if (-not $head) { return $null }
    foreach ($line in $head) {
        $t = ([string]$line).Trim()
        if (-not $t) { continue }
        if ($t -match '^#!') { continue }
        if ($t -match '^#Requires') { continue }
        if ($t -match '^@echo\s+off') { continue }
        if ($t -match '^(#|//|::|rem\s+|REM\s+)') {
            $t = ($t -replace '^(#|//|::|rem\s+|REM\s+)', '').Trim()
            if (-not $t) { continue }          # 空注释行、<# 开关行，接着往下看
            if ($t -match '^<#') { continue }
            $t = $t.TrimEnd('"', "'")           # 行尾的文档字符串收尾符不算描述
            if ($t.Length -gt 120) { $t = $t.Substring(0, 120) + '…' }
            return $t
        }
        # Python/JS 文档字符串第一行
        if ($t -match '^("""|'''''')') {
            $t = ($t -replace '^("""|'''''')', '').Trim()
            $t = $t.TrimEnd('"', "'")
            if ($t) { return $t }
            continue                              # 单独一行 """ ，描述在下一行
        }
        break
    }
    return $null
}

function Get-CustomScripts {
    param([string[]]$Roots)
    $found = New-Object System.Collections.Generic.List[object]
    $interesting = @('scripts', 'bin', 'tools', '.scripts')
    $fileExts = @('.ps1', '.cmd', '.bat', '.sh', '.py', '.js', '.mjs')
    foreach ($root in $Roots) {
        if (-not (Test-Path -LiteralPath $root)) {
            Add-Warning "项目根目录不存在：$root"
            continue
        }

        # 广度优先，最多下探 3 层，跳过 node_modules 之类的噪音目录
        $level = @($root)
        for ($depth = 0; $depth -le 3; $depth++) {
            $next = New-Object System.Collections.Generic.List[string]
            foreach ($dir in $level) {
                $children = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)
                foreach ($c in $children) {
                    if ($script:ExcludedDirNames -contains $c.Name.ToLowerInvariant()) { continue }
                    if ($interesting -contains $c.Name.ToLowerInvariant()) {
                        $files = Get-ChildItem -LiteralPath $c.FullName -File -Recurse -ErrorAction SilentlyContinue |
                            Where-Object { $fileExts -contains $_.Extension.ToLowerInvariant() } |
                            Where-Object { $_.FullName -notmatch '\\(node_modules|\.git|venv|\.venv|__pycache__|site-packages)\\' } |
                            Select-Object -First 40
                        foreach ($f in $files) {
                            $found.Add([ordered]@{
                                    name     = $f.Name
                                    path     = $f.FullName
                                    project  = Split-Path -Leaf $dir
                                    desc     = Get-ScriptHead -Path $f.FullName
                                    sizeKB   = [Math]::Round($f.Length / 1KB, 1)
                                    modified = $f.LastWriteTime.ToString('yyyy-MM-dd')
                                })
                        }
                        continue   # scripts 目录本身不再往下钻
                    }
                    $next.Add($c.FullName)
                }
            }
            $level = $next.ToArray()
            if ($level.Count -eq 0) { break }
        }
    }
    return , $found.ToArray()
}

function Update-ManualStamp {
    <#
        manual.md 头部的"最近核对"是人写的，日期和计数会随扫描漂移。
        这里按本次结果回写这一行，其余内容一个字不动；手动改过其他内容不受影响。
    #>
    param([string]$Dir, [string]$Stamp)

    # 本机真实版优先：manual.local.md（不入库），没有才回写模板 manual.md
    $p = Join-Path $Dir 'manual.md'
    $local = Join-Path $Dir 'manual.local.md'
    if (Test-Path -LiteralPath $local) { $p = $local }
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $manualName = Split-Path -Leaf $p
    try {
        $bytes = [System.IO.File]::ReadAllBytes($p)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        # 显式 UTF8：5.1 的默认编码会把中文读坏
        $text = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
    }
    catch {
        Add-Warning "$manualName 读取失败：$(Format-ShortError $_)"
        return $false
    }
    if ($text -notmatch '(?m)^> 最近核对：') { return $false }

    $eol = if ($text -match "`r`n") { "`r`n" } else { "`n" }
    $lines = $text -split "`r?`n"
    $changed = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^> 最近核对：') {
            $newLine = '> 最近核对：' + $Stamp
            if ($lines[$i] -ne $newLine) { $lines[$i] = $newLine; $changed = $true }
            break
        }
    }
    if (-not $changed) { return $false }
    try {
        [System.IO.File]::WriteAllText($p, ($lines -join $eol), (New-Object System.Text.UTF8Encoding($hasBom)))
        return $true
    }
    catch {
        Add-Warning "$manualName 回写失败：$(Format-ShortError $_)"
        return $false
    }
}

function Get-DefaultProbeRoots {
    <#
        “装了但不在 PATH”的探针根，不写死盘符：
        1) 常见程序目录、WinGet 包目录；
        2) PATH 里出现的“某个盘的软件集合根”——例如 PATH 有 X:\Tools\git\cmd，
           就把 X:\Tools 也当探针根，这样软件装在自建目录里也能找到。
    #>
    $roots = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $addRoot = {
        param([string]$Path)
        if (-not $Path) { return }
        $p = $Path.TrimEnd('\')
        if (-not $p) { return }
        $key = $p.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { return }
        $seen[$key] = $true
        $roots.Add($p)
    }

    foreach ($p in @($env:ProgramFiles, ${env:ProgramFiles(x86)},
            (Join-Path $env:LOCALAPPDATA 'Programs'),
            (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'))) {
        & $addRoot $p
    }

    $sysDrive = ([string]$env:SystemDrive).ToLowerInvariant()
    foreach ($entry in ($env:PATH -split ';')) {
        $t = $entry.Trim()
        if (-not $t) { continue }
        $m = [regex]::Match($t.TrimEnd('\'), '^([A-Za-z]:)\\([^\\]+)')
        if (-not $m.Success) { continue }
        if ($m.Groups[1].Value.ToLowerInvariant() -eq $sysDrive) { continue }   # 系统盘的程序目录上面已经覆盖
        $first = $m.Groups[2].Value
        if ($first -match '^(?i)(program files|windows|users)') { continue }     # 标准目录不算自建集合
        $root = $m.Groups[1].Value + '\' + $first
        if (Test-Path -LiteralPath $root) { & $addRoot $root }
    }
    return $roots.ToArray()
}

function Get-DiskProbe {
    <#
        装了但不在 PATH 的工具：只查几个固定目录、限定深度，控制在 2 秒内。
    #>
    param([string[]]$Roots, [string[]]$FileNames)

    $hits = New-Object System.Collections.Generic.List[object]
    $seen = New-Object System.Collections.Generic.HashSet[string]
    foreach ($root in $Roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        try {
            # 用 Where-Object 过滤而不是 -Include：-Include 在 pwsh 7 与 5.1 下行为不一致，会漏结果
            $found = Get-ChildItem -LiteralPath $root -Recurse -Depth 3 -File -ErrorAction SilentlyContinue |
                Where-Object { $FileNames -contains $_.Name }
        }
        catch { continue }
        foreach ($f in $found) {
            if ($seen.Add($f.FullName)) {
                $hits.Add([ordered]@{ name = $f.Name.ToLowerInvariant(); path = $f.FullName })
            }
        }
    }
    return , $hits.ToArray()
}

function Get-EnvHabits {
    $proxy = $null
    try {
        $ie = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        $proxy = [ordered]@{
            enabled = [bool]$ie.ProxyEnable
            server  = [string]$ie.ProxyServer
            bypass  = if ($ie.ProxyOverride) { '有' } else { '无' }
        }
    }
    catch { }

    $listening = @()
    try {
        $listening = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                Where-Object { $_.LocalPort -in 1080, 1081, 7890, 7891, 7896, 7897, 8080, 8888, 10808, 10809 } |
                Select-Object -ExpandProperty LocalPort -Unique | Sort-Object)
    }
    catch { }

    $envKeys = @('JAVA_HOME', 'ANDROID_HOME', 'ANDROID_SDK_ROOT', 'GOPATH', 'CARGO_HOME', 'NODE_PATH', 'PNPM_HOME', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'UV_HOME', 'PIPX_HOME')
    $envVars = [ordered]@{}
    foreach ($k in $envKeys) {
        $v = [Environment]::GetEnvironmentVariable($k, 'User')
        if (-not $v) { $v = [Environment]::GetEnvironmentVariable($k, 'Machine') }
        if ($v) { $envVars[$k] = $v }
    }

    [ordered]@{
        proxy           = $proxy
        proxyPortsInUse = $listening
        envVars         = $envVars
        tempDir         = $env:TEMP
    }
}

# ---------------------------------------------------------------- Store 应用 / 历史快照

function Get-StoreApps {
    <#
        当前用户的 Store/MSIX 应用（不含框架包、资源包、运行库）。
        首选 Get-AppxPackage；某些 PowerShell（便携版、精简运行时）加载不了 Appx 模块，
        这时退回 HKCU 的 AppModel Repository —— 同一份数据的注册表视图，只是字段少一点。
    #>
    $skipPrefixes = @(
        'Microsoft.NET.', 'Microsoft.VCLibs', 'Microsoft.UI.Xaml', 'Microsoft.WindowsAppRuntime',
        'Microsoft.Services.Store.Engagement'
    )
    $items = New-Object System.Collections.Generic.List[object]
    $source = 'Get-AppxPackage'
    $note = $null

    $pkgs = $null
    try {
        Import-Module Appx -ErrorAction Stop
        $pkgs = @(Get-AppxPackage -ErrorAction Stop)
    }
    catch {
        $pkgs = $null
        $note = "Get-AppxPackage 不可用（$(Format-ShortError $_)），改用注册表 AppModel Repository"
    }

    if ($null -ne $pkgs) {
        foreach ($p in $pkgs) {
            if ($p.IsFramework -or $p.IsResourcePackage) { continue }
            $skip = $false
            foreach ($pre in $skipPrefixes) { if ($p.Name -like "$pre*") { $skip = $true; break } }
            if ($skip) { continue }
            $items.Add([ordered]@{
                    name            = $p.Name
                    packageFullName = $p.PackageFullName
                    version         = [string]$p.Version
                    publisher       = $p.Publisher
                    installLocation = $p.InstallLocation
                    signatureKind   = [string]$p.SignatureKind
                })
        }
    }
    else {
        $source = 'Registry'
        $repoKey = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages'
        foreach ($sub in @(Get-ChildItem -LiteralPath $repoKey -ErrorAction SilentlyContinue)) {
            # 键名就是 PackageFullName：Name_Version_Arch_ResourceId_PublisherId
            # 键名就是 PackageFullName：Name_Version_Arch_ResourceId_PublisherId，中性包的 ResourceId 常为空
            $m = [regex]::Match($sub.PSChildName, '^(?<name>.+?)_(?<ver>\d+(?:\.\d+){1,3})_(?<arch>[^_]+)_(?<res>[^_]*)_(?<pub>[^_]+)$')
            if (-not $m.Success) { continue }
            $resId = $m.Groups['res'].Value
            if ($resId -and $resId -ne 'neutral' -and $resId -ne '~') { continue }   # 语言/缩放资源包
            $name = $m.Groups['name'].Value
            $skip = $false
            foreach ($pre in $skipPrefixes) { if ($name -like "$pre*") { $skip = $true; break } }
            if ($skip) { continue }
            $props = Get-ItemProperty -LiteralPath $sub.PSPath -ErrorAction SilentlyContinue
            $items.Add([ordered]@{
                    name            = $name
                    packageFullName = $sub.PSChildName
                    version         = $m.Groups['ver'].Value
                    publisher       = $m.Groups['pub'].Value
                    installLocation = [string]$props.PackageRootFolder
                    signatureKind   = $null
                })
        }
        # 注册表里同名包可能留着旧版本，取最高版本，和 Get-AppxPackage 的语义对齐
        $items = @($items | Group-Object { $_.name } | ForEach-Object {
                $_.Group | Sort-Object -Property @{ Expression = {
                        try { [version]$_.version } catch { [version]'0.0' }
                    } } -Descending | Select-Object -First 1
            })
    }

    return [pscustomobject]@{
        Source = $source
        Note   = $note
        Items  = @($items | Sort-Object { $_.name })
    }
}

function Save-ScanHistory {
    <#
        扫描历史：把 index.json 存一份带时间戳的副本，只留最近 N 份。
        默认目录是本仓库的 history\（已进 .gitignore，不会上传）。
    #>
    param([string]$Dir, [string]$JsonPath, [datetime]$Stamp, [int]$Keep = 30)

    try {
        $hdir = Join-Path $Dir 'history'
        if (-not (Test-Path -LiteralPath $hdir)) { $null = New-Item -ItemType Directory -Path $hdir -Force }
        $target = Join-Path $hdir ("index-{0}.json" -f $Stamp.ToString('yyyyMMdd-HHmmss'))
        Copy-Item -LiteralPath $JsonPath -Destination $target -Force
        $old = @(Get-ChildItem -LiteralPath $hdir -File -Filter 'index-*.json' -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending)
        if ($old.Count -gt $Keep) {
            foreach ($f in @($old | Select-Object -Skip $Keep)) {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
            }
        }
        return $true
    }
    catch {
        Add-Warning "扫描历史写入失败：$(Format-ShortError $_)"
        return $false
    }
}

# ---------------------------------------------------------------- 主流程

if (-not $Quiet) { Write-Host '扫描中：启动并行外部命令…' -ForegroundColor Cyan }

$pathScan = Get-PathScan

# 1) 包管理器 + 版本探测一次性并行启动
$jobs = New-Object System.Collections.Generic.List[object]
function Add-Job {
    # 注意：参数名不能叫 Args（会撞 PowerShell 自动变量 $args），统一用 -Argv。
    param([string]$Id, [string]$File, [string[]]$Argv, [hashtable]$Env, [switch]$Utf8)
    $jobs.Add(@{ Id = $Id; File = $File; Argv = $Argv; Env = $Env; Utf8 = [bool]$Utf8 })
}

function Get-ScanExe {
    # 扫描器自己调工具用：权威 PATH 优先，没有再退到会话独有目录（查包管理器信息用哪个都行）
    param([string]$Name)
    $k = $Name.ToLowerInvariant()
    if ($pathScan.ExeMap.ContainsKey($k)) { return $pathScan.ExeMap[$k] }
    if ($pathScan.SessionExeMap.ContainsKey($k)) { return $pathScan.SessionExeMap[$k] }
    return $null
}

$pythonExe = Get-ScanExe 'python'
$wingetExe = Get-ScanExe 'winget'
$npmCmd = Get-ScanExe 'npm.cmd'
if (-not $npmCmd) { $npmCmd = Get-ScanExe 'npm' }
$pnpmCmd = Get-ScanExe 'pnpm.cmd'
if (-not $pnpmCmd) { $pnpmCmd = Get-ScanExe 'pnpm' }
$uvExe = Get-ScanExe 'uv'
$wslExe = Get-ScanExe 'wsl'

if ($wingetExe -and -not $SkipWinget) {
    # 只查 winget 源：msstore 源经常在网络上卡死（本机实测 100 秒，只多 2 条），
    # 商店应用已由 storeApps（Get-AppxPackage / 注册表）单独覆盖。
    Add-Job -Id 'pkg:winget' -File $wingetExe -Argv @('list', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
}
if ($pythonExe) { Add-Job -Id 'pkg:pip' -File $pythonExe -Argv @('-m', 'pip', 'list', '--format=json', '--disable-pip-version-check') }
if ($npmCmd) { Add-Job -Id 'pkg:npm' -File $npmCmd -Argv @('ls', '-g', '--depth=0', '--json') }
if ($pnpmCmd) { Add-Job -Id 'pkg:pnpm' -File $pnpmCmd -Argv @('ls', '-g', '--depth', '0') }
if ($uvExe) { Add-Job -Id 'pkg:uv' -File $uvExe -Argv @('tool', 'list') }
if ($wslExe) { Add-Job -Id 'wsl' -File $wslExe -Argv @('-l', '-v') -Env @{ WSL_UTF8 = '1' } -Utf8 }

$capTable = Get-CapabilityTable
foreach ($cap in $capTable) {
    foreach ($t in $cap.tools) {
        if ($t.kind -ne 'exe') { continue }
        if (-not $t.v) { continue }                       # 只探测有版本命令的
        $exe = Get-ScanExe $t.n
        if (-not $exe) { continue }
        if ($t.n -eq 'dotnet') {
            # 本机可能只有运行时没有 SDK：--version 必然失败，--list-runtimes 才是正常探测
            Add-Job -Id 'ver:dotnet' -File $exe -Argv @('--list-runtimes')
            Add-Job -Id 'ver:dotnet-sdks' -File $exe -Argv @('--list-sdks')
            continue
        }
        Add-Job -Id ("ver:" + $t.n) -File $exe -Argv $t.v
    }
    foreach ($t in $cap.tools) {
        if ($t.kind -ne 'py') { continue }
        if (-not $pythonExe) { continue }
        Add-Job -Id ("py:" + $t.n) -File $pythonExe -Argv $t.pyArgs
    }
}

$batch = Start-NativeBatch -Jobs $jobs.ToArray()
if (-not $Quiet) { Write-Host ("已启动 {0} 个外部命令，同时采集系统信息…" -f $jobs.Count) -ForegroundColor DarkGray }

# 2) 等待并行命令的同时做本地采集
$machine = Get-MachineInfo
$apps = Get-InstalledApps
$storeApps = Get-StoreApps
if ($storeApps.Note) { Add-Warning $storeApps.Note }
$codex = Get-CodexAssets
$envHabits = Get-EnvHabits
$customScripts = Get-CustomScripts -Roots $ProjectRoots

$results = Receive-NativeBatch -Batch $batch -TimeoutSec $TimeoutSec
if (-not $Quiet) { Write-Host '外部命令已回收，整理结果…' -ForegroundColor DarkGray }

# 2.5) 装了但不在 PATH 的目标查找（只查少数目录，约 2 秒）
$probeNames = @('ffmpeg.exe', 'ffprobe.exe', 'magick.exe', '7z.exe', '7za.exe', 'rar.exe', 'unrar.exe',
    'tesseract.exe', 'yt-dlp.exe', 'pandoc.exe', 'soffice.exe', 'qpdf.exe', 'pdftotext.exe',
    'gswin64c.exe', 'aria2c.exe', 'exiftool.exe', 'ollama.exe', 'mutool.exe',
    'sed.exe', 'awk.exe', 'perl.exe', 'xz.exe', 'gzip.exe', 'zip.exe', 'unzip.exe', 'make.exe', 'gcc.exe')
# 白名单目录：整盘 -Recurse -Depth 3 太慢，盘根这种大树一换机器就失控。其它位置交给 full.json
$probeRoots = @(Get-DefaultProbeRoots)
if ($ExtraProbeRoots -and $ExtraProbeRoots.Count -gt 0) { $probeRoots = @($probeRoots + $ExtraProbeRoots) }
$diskHits = Get-DiskProbe -Roots $probeRoots -FileNames $probeNames
$diskMap = @{}
foreach ($h in $diskHits) {
    if (-not $diskMap.ContainsKey($h.name)) { $diskMap[$h.name] = New-Object System.Collections.Generic.List[string] }
    $diskMap[$h.name].Add($h.path)
}
# 优先选“正主”目录，避开 AMD/NVIDIA/腾讯 之类软件夹带的同名 exe
foreach ($k in @($diskMap.Keys)) {
    # 先算分数再排序：Sort-Object 给多个 -Property 时，脚本块之间会串变量，改成分步来
    $scored = @($diskMap[$k] | ForEach-Object {
            $p = [string]$_
            $sc = 0
            # 注意：条件先落到变量里再判断，管道里直接写 if (… -match …) 会串上一轮的结果
            # 认目录名前缀：\NVIDIA\ 和 \NVIDIA Corporation\ 都算夹带
            $penalty = $p -match '\\(AMD|NVIDIA|Microsoft|Windows|Tencent|Baidu|360|Intel)[^\\]*\\'
            if ($penalty) { $sc = 1 }
            [pscustomobject]@{ score = $sc; path = $p }
        } | Sort-Object -Property score, path)   # 同分按路径排，多份命中每次取同一份
    $diskMap[$k] = New-Object System.Collections.Generic.List[string]
    foreach ($s in $scored) { $diskMap[$k].Add($s.path) }
}

# 2.6) 若存在全盘扫描结果 full.json，把它当成"全盘工具索引"一起用
$fullJsonPath = Join-Path $OutDir 'full.json'
$fullToolMap = @{}
$fullInfo = $null
if (Test-Path -LiteralPath $fullJsonPath) {
    try {
        # 必须显式 -Encoding UTF8：Windows PowerShell 5.1 的 Get-Content 默认按 GBK 读，UTF-8 无 BOM 的中文路径会读坏
        $full = Get-Content -LiteralPath $fullJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $ageDays = [int]((Get-Date) - [datetime]$full.generatedAt).TotalDays
        $fullInfo = [ordered]@{
            path        = $fullJsonPath
            generatedAt = $full.generatedAt
            ageDays     = $ageDays
            tools       = @($full.tools).Count
            files       = $full.totals.files
            usedGB      = $full.totals.usedGB
        }
        foreach ($t in $full.tools) {
            $k = ([string]$t.name).ToLowerInvariant()
            if (-not $fullToolMap.ContainsKey($k)) { $fullToolMap[$k] = New-Object System.Collections.Generic.List[object] }
            $fullToolMap[$k].Add($t)
        }
        if ($ageDays -gt 30) { Add-Warning "full.json 已 $ageDays 天未更新，全盘索引可能过期" }
    }
    catch { Add-Warning "full.json 读取失败：$(Format-ShortError $_)" }
}

if ($DebugRaw) {
    $rawDir = Join-Path $OutDir 'debug'
    if (-not (Test-Path -LiteralPath $rawDir)) { $null = New-Item -ItemType Directory -Path $rawDir -Force }
    foreach ($k in $results.Keys) {
        $safe = $k -replace '[:\\/]', '-'
        $r = $results[$k]
        $text = "exit=$($r.exit) timedOut=$($r.timedOut)`n--- STDOUT ---`n$($r.out)`n--- STDERR ---`n$($r.err)"
        [System.IO.File]::WriteAllText((Join-Path $rawDir "$safe.txt"), $text, (New-Object System.Text.UTF8Encoding($false)))
    }
}

# 3) 解析包管理器结果
$wingetRows = @()
if ($results.ContainsKey('pkg:winget')) { $wingetRows = ConvertFrom-WingetList -Text $results['pkg:winget'].out }

$pipRows = @()
if ($results.ContainsKey('pkg:pip')) {
    $txt = $results['pkg:pip'].out
    try {
        $json = ($txt -join '') | ConvertFrom-Json -ErrorAction Stop
        $pipRows = @($json | ForEach-Object { [ordered]@{ name = $_.name; version = $_.version } })
    }
    catch { Add-Warning 'pip list 输出无法解析为 JSON' }
}

$npmRows = @()
if ($results.ContainsKey('pkg:npm')) {
    $txt = $results['pkg:npm'].out
    try {
        $json = ($txt -join '') | ConvertFrom-Json -ErrorAction Stop
        if ($json.dependencies) {
            $npmRows = @($json.dependencies.PSObject.Properties | ForEach-Object {
                    [ordered]@{ name = $_.Name; version = $_.Value.version }
                })
        }
    }
    catch { Add-Warning 'npm ls -g 输出无法解析为 JSON' }
}

$pnpmRows = @()
if ($results.ContainsKey('pkg:pnpm')) {
    $res = $results['pkg:pnpm']
    $pnpmRows = ConvertFrom-PnpmGlobal -Text ($res.out + "`n" + $res.err)
    if ($res.err -match 'not in PATH') {
        Add-Warning 'pnpm 全局 bin 目录不在 PATH，pnpm 装的全局命令无法直接调用（pnpm setup 可修）'
    }
}

$uvRows = @()
if ($results.ContainsKey('pkg:uv')) {
    $cur = $null
    foreach ($line in ($results['pkg:uv'].out -split "`r?`n")) {
        if ($line -match '^(\S+)\s+(v[\d\.\w\-\+]+)') {
            $cur = [ordered]@{ name = $Matches[1]; version = $Matches[2].TrimStart('v') }
            $uvRows += $cur
        }
    }
}

$wslInfo = [ordered]@{ available = [bool]$wslExe; distros = @(); raw = $null }
if ($results.ContainsKey('wsl')) {
    $raw = $results['wsl'].out
    $wslInfo.raw = ($raw -replace "`0", '').Trim()
    $distros = @()
    foreach ($line in ($wslInfo.raw -split "`r?`n")) {
        if ($line -match '^\s*\*?\s*(\S+)\s+(Running|Stopped|运行中|已停止)\s+(\d+)\s*$') {
            $distros += [ordered]@{
                name    = $Matches[1]
                state   = $Matches[2]
                version = [int]$Matches[3]
                default = $line.TrimStart().StartsWith('*')
            }
        }
    }
    $wslInfo.distros = $distros
}

# 4) 版本解析 + 能力表落地
$pipIndex = @{}
foreach ($p in $pipRows) {
    $key = ([string]$p.name).ToLowerInvariant() -replace '_', '-'
    $pipIndex[$key] = $p.version
}

function Get-BuiltinPresence {
    param([string]$Name)
    $cmd = Get-Command -Name $Name -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.CommandType -in @('Cmdlet', 'Function')) { return $cmd.Source }
    return $null
}

$capabilities = New-Object System.Collections.Generic.List[object]
$script:FullProbes = New-Object System.Collections.Generic.List[object]
foreach ($cap in $capTable) {
    foreach ($t in $cap.tools) {
        $present = $false
        $path = $null
        $version = $null
        $ok = $null
        $exitCode = $null
        $inPath = $null
        $sessionOnly = $false
        $module = $null
        switch ($t.kind) {
            'exe' {
                $path = $pathScan.ExeMap[$t.n.ToLowerInvariant()]
                $present = [bool]$path
                $inPath = $present
                if (-not $present) {
                    # 只在 Codex 会话注入的 PATH 里：这里能跑，用户自己开 cmd 敲不到
                    $sp = $pathScan.SessionExeMap[$t.n.ToLowerInvariant()]
                    if ($sp) {
                        $path = $sp
                        $present = $true
                        $inPath = $false
                        $sessionOnly = $true
                        $script:SessionOnlyTools.Add([ordered]@{ tool = $t.n; path = $path })
                    }
                }
                if (-not $present) {
                    # PATH 里没有，但机器上装了：记下来，用绝对路径仍可用
                    $fname = ($t.n.ToLowerInvariant()) + '.exe'
                    if ($diskMap.ContainsKey($fname)) {
                        $path = $diskMap[$fname][0]
                        $present = $true
                        $inPath = $false
                        $script:OffPathTools.Add([ordered]@{ tool = $t.n; path = $path; source = 'disk'; candidates = $diskMap[$fname].Count })
                        if ($t.v) { $script:FullProbes.Add([ordered]@{ tool = $t.n; path = $path; argv = $t.v }) }
                    }
                    elseif ($fullToolMap.ContainsKey($fname)) {
                        # 全盘扫描记录里有：挑一条最像样的（排除 node_modules、显卡驱动夹带物）
                        # 先算分数再排序（Sort-Object 多 -Property 时脚本块会串变量），同分按路径排
                        $cand = @($fullToolMap[$fname] |
                                Where-Object { $_.path -notmatch '\\(node_modules|site-packages|\.git|\.cache)\\' } |
                                ForEach-Object {
                                    $cp = [string]$_.path
                                    $sc = 0
                                    # 条件先落到变量里再判断（管道里直接 if (… -match …) 会串上一轮结果）
                                    $isBackup = $cp -match '\.backup\\'
                                    $isVendor = $cp -match '\\(AMD|NVIDIA|Tencent|Microsoft|Windows|GamePP|PCBenchmark|ProgramData)[^\\]*\\'
                                    if ($isBackup) { $sc += 4 }
                                    if ($isVendor) { $sc += 2 }
                                    [pscustomobject]@{ score = $sc; path = $cp }
                                } |
                                Sort-Object -Property score, path)
                        if ($cand.Count -gt 0) {
                            $path = $cand[0].path
                            $present = $true
                            $inPath = $false
                            $script:OffPathTools.Add([ordered]@{ tool = $t.n; path = $path; source = 'full'; candidates = $cand.Count })
                            if ($t.v) { $script:FullProbes.Add([ordered]@{ tool = $t.n; path = $path; argv = $t.v }) }
                            if ($cand.Count -gt 1) {
                                Add-Warning "$($t.n) 全盘有 $($cand.Count) 份，用的是 $path"
                            }
                        }
                    }
                }
                if ($present -and $t.v) {
                    $key = 'ver:' + $t.n
                    if (($inPath -or $sessionOnly) -and $results.ContainsKey($key)) {
                        $r = $results[$key]
                        $exitCode = $r.exit
                        $ok = ($r.exit -eq 0)
                        if ($r.timedOut) {
                            $ok = $false
                            $version = $null
                        }
                        else {
                            $rawText = $r.out + "`n" + $r.err
                            if ($t.n -eq 'dotnet') {
                                # 运行时信息才是关键；SDK 有没有另算
                                $rt = [regex]::Match($rawText, 'Microsoft\.NETCore\.App\s+(\d+\.\d+\.\d+)')
                                if ($rt.Success) { $ok = $true; $version = $rt.Groups[1].Value }
                            }
                            if (-not $version) {
                                $token = Get-VersionToken -Text $rawText
                                # 只有带点号的版本号才可信（避免把报错文本当版本）
                                if ($token -and $token -match '\d+\.\d+') { $version = $token }
                            }
                        }
                    }
                }
            }
            'pip' {
                $key = $t.n.ToLowerInvariant() -replace '_', '-'
                if ($pipIndex.ContainsKey($key)) { $present = $true; $version = $pipIndex[$key]; $path = 'python -m pip' }
            }
            'py' {
                $key = 'py:' + $t.n
                if ($results.ContainsKey($key) -and $results[$key].exit -eq 0) {
                    $present = $true
                    $path = 'python -c "import ' + $t.n + '"'
                    $version = Get-VersionToken -Text $results[$key].out
                }
            }
            'builtin' {
                $src = Get-BuiltinPresence -Name $t.n
                # 模块名不是路径，不要写进 path（下游会当路径用）
                if ($src) { $present = $true; $module = $src }
                else {
                    # 非 cmdlet 的别名/函数调用一次不执行，只判断命令是否存在
                    if (Get-Command -Name $t.n -ErrorAction SilentlyContinue) { $present = $true; $module = 'PowerShell 内置' }
                }
            }
        }
        if ($present) {
            $capabilities.Add([ordered]@{
                    category = $cap.label
                    key      = $cap.key
                    tool     = $t.n
                    kind     = $t.kind
                    path     = $path
                module   = $module
                    version  = $version
                    ok       = $ok
                    exit     = $exitCode
                    inPath   = $inPath
                sessionOnly = if ($t.kind -eq 'exe') { [bool]$sessionOnly } else { $null }
                })
            if ($t.kind -eq 'exe' -and $t.v -and $ok -eq $false -and
                $t.n -in @('dotnet', 'java', 'javac', 'python', 'node', 'npm', 'git', 'winget', 'code', 'adb', 'uv', 'pnpm')) {
                Add-Warning "$($t.n) 在 PATH 里但版本命令失败（exit $exitCode），可能装得不完整"
            }
        }
    }
}

# dotnet：运行时和 SDK 是两回事，只有运行时的话 dotnet build/new 用不了
if ($results.ContainsKey('ver:dotnet-sdks')) {
    $sdkLines = @(([string]$results['ver:dotnet-sdks'].out) -split "`r?`n" | Where-Object { $_.Trim() })
    if ($sdkLines.Count -eq 0) {
        Add-Warning 'dotnet 只有运行时、没有 SDK：跑现成程序和脚本可以，dotnet build/new 用不了'
    }
}

$capIndex = @{}
$capSeen = @{}

# 全盘索引里挑出来的工具，跑一次版本命令（数量很少），把版本补上
if ($script:FullProbes.Count -gt 0) {
    $probeJobs = New-Object System.Collections.Generic.List[object]
    $i = 0
    foreach ($fp in $script:FullProbes) {
        $i++
        $probeJobs.Add(@{ Id = "fullprobe:$i"; File = $fp.path; Argv = $fp.argv; Env = $null; Utf8 = $false })
    }
    $pb = Start-NativeBatch -Jobs $probeJobs.ToArray()
    $pres = Receive-NativeBatch -Batch $pb -TimeoutSec 10
    $i = 0
    foreach ($fp in $script:FullProbes) {
        $i++
        $r = $pres["fullprobe:$i"]
        if (-not $r) { continue }
        $token = Get-VersionToken -Text ($r.out + "`n" + $r.err)
        $entry = $capabilities | Where-Object { $_.tool -eq $fp.tool -and $_.path -eq $fp.path } | Select-Object -First 1
        if ($entry) {
            $entry.ok = ($r.exit -eq 0)
            $entry.exit = $r.exit
            if ($token -and $token -match '\d+\.\d+') { $entry.version = $token }
        }
    }
}

if ($script:OffPathTools.Count -gt 0) {
    Add-Warning ("不在 PATH 但已安装，" + ($script:OffPathTools.Count) + " 个：" + (($script:OffPathTools | ForEach-Object { $_.tool }) -join ', ') + "（绝对路径见 index.json）")
}
foreach ($c in $capabilities) {
    if (-not $capIndex.ContainsKey($c.key)) { $capIndex[$c.key] = New-Object System.Collections.Generic.List[object] }
    if (-not $capSeen.ContainsKey($c.key)) { $capSeen[$c.key] = New-Object System.Collections.Generic.HashSet[string] }
    if (-not $capSeen[$c.key].Add([string]$c.tool)) { continue }   # 同名工具只保留第一条（exe 优先于 pip）
    $label = [string]$c.tool
    if ($c.version) { $label = "$label $($c.version)" }
    if ($c.kind -eq 'pip') { $label = "$label(pip)" }
    elseif ($c.kind -eq 'py') { $label = "$label(py)" }
    elseif ($c.sessionOnly) { $label = "$label(仅会话)" }
    elseif ($c.inPath -eq $false) { $label = "$label(不在PATH)" }
    $capIndex[$c.key].Add($label)
}

$swTotal.Stop()
$durSec = [Math]::Round($swTotal.Elapsed.TotalSeconds, 1)

# 5) 写 index.json
$document = [ordered]@{
    schemaVersion = 1
    scannerVersion = $script:ScannerVersion
    generatedAt   = $scanStartedAt.ToString('yyyy-MM-dd HH:mm:ss')
    generatedBy   = 'scan.ps1'
    durationMs    = $swTotal.ElapsedMilliseconds
    host          = $machine
    counts        = [ordered]@{
        pathDirs  = $pathScan.DirCount
        pathExes  = $pathScan.ExeCount
        pathSessionExes = $pathScan.SessionExeCount
        pathSessionDirs = $pathScan.ProcessOnlyCount
        apps      = $apps.Count
        storeApps = $storeApps.Items.Count
        winget    = $wingetRows.Count
        pip       = $pipRows.Count
        npmGlobal = $npmRows.Count
        pnpmGlobal = $pnpmRows.Count
        uvTools   = $uvRows.Count
        capabilities = $capabilities.Count
        customScripts = $customScripts.Count
    }
    warnings      = $script:Warnings.ToArray()
    capabilities  = $capabilities.ToArray()
    offPathInstalled = $script:OffPathTools.ToArray()
    sessionOnlyInstalled = $script:SessionOnlyTools.ToArray()
    path          = [ordered]@{
        source   = $pathScan.Source
        rawPath  = $pathScan.RawPath
        pathExt  = $pathScan.PathExt
        byDir    = $pathScan.Dirs
        entries  = $pathScan.Entries
        processOnly = $pathScan.ProcessOnly
        sessionEntries = $pathScan.SessionEntries
    }
    packages      = [ordered]@{
        winget     = $wingetRows
        pip        = $pipRows
        npmGlobal  = $npmRows
        pnpmGlobal = $pnpmRows
        uvTools    = $uvRows
    }
    apps          = $apps
    storeApps     = $storeApps.Items
    storeAppsSource = $storeApps.Source
    wsl           = $wslInfo
    codex         = $codex
    customScripts = $customScripts
    env           = $envHabits
    fullScan      = $fullInfo
}

$jsonPath = Join-Path $OutDir 'index.json'
$json = $document | ConvertTo-Json -Depth 8 -Compress:$false
[System.IO.File]::WriteAllText($jsonPath, $json, (New-Object System.Text.UTF8Encoding($false)))

$historySaved = $false
if ($KeepHistory) { $historySaved = Save-ScanHistory -Dir $OutDir -JsonPath $jsonPath -Stamp $scanStartedAt -Keep 30 }

# 5.5) 把 manual.md 头部"最近核对"对齐到本次扫描，免得日期和计数各说各话
$manualStamp = '{0}（对应 index.json 那次扫描：PATH 可执行 {1}、注册表软件 {2}、winget {3}、pip {4}）。' -f `
    $scanStartedAt.ToString('yyyy-MM-dd'), $pathScan.ExeCount, $apps.Count, $wingetRows.Count, $pipRows.Count
$manualStamped = Update-ManualStamp -Dir $OutDir -Stamp $manualStamp

# 6) 写 index.md（摘要，目标 <2KB）
function Format-CapabilityLine {
    param($Cap, [int]$MaxPresent = 4)
    $key = $Cap.key
    $present = @()
    if ($capIndex.ContainsKey($key)) { $present = $capIndex[$key].ToArray() }
    if ($present.Count -eq 0) {
        return ("- {0}：无 → {1}" -f $Cap.label, $Cap.hint)
    }
    $shown = @($present | Select-Object -First $MaxPresent)
    $extra = ''
    if ($present.Count -gt $shown.Count) { $extra = " 等$($present.Count)项" }
    return ("- {0}：{1}{2}" -f $Cap.label, ($shown -join ' '), $extra)
}

function Build-SummaryMarkdown {
    <#
        -Compact：摘要超过 2048 字节时的降级版——少列一项、不写"仅会话"说明行和多份命中明细。
        -IncludeStoreCount：计数行尾部带"商店应用 N"，超预算时先去它。
    #>
    param([switch]$Compact, [switch]$IncludeStoreCount)
    $maxPresent = if ($Compact) { 3 } else { 4 }

    $md = New-Object System.Text.StringBuilder
    $null = $md.AppendLine("# 本机档案 $( $scanStartedAt.ToString('yyyy-MM-dd HH:mm') )")
    $null = $md.AppendLine("")
    $gpuLabel = ''
    if ($machine.gpus -and $machine.gpus.Count -gt 0) {
        $g0 = $machine.gpus | Where-Object { $_.name -notmatch 'Radeon|Intel' } | Select-Object -First 1
        if (-not $g0) { $g0 = $machine.gpus[0] }
        $gpuLabel = ' / ' + ($g0.name -replace 'NVIDIA ', '')
        if ($g0.vramGB) { $gpuLabel += " $($g0.vramGB)G" }
    }
    $null = $md.AppendLine("$($machine.os) / $($machine.cpuCores)C$($machine.cpuThreads)T / $($machine.ramGB)GB$gpuLabel / 扫于 $( $scanStartedAt.ToString('HH:mm:ss') ) 用时 $($durSec.ToString('0.0'))s")
    $null = $md.AppendLine("明细 index.json｜选型 manual.md｜使用规则 SKILL.md｜复核：Get-Command <名>")
    $null = $md.AppendLine("")
    foreach ($cap in $capTable) { $null = $md.AppendLine((Format-CapabilityLine -Cap $cap -MaxPresent $maxPresent)) }
    $null = $md.AppendLine("")
    $psLabel = if ($machine.psEdition -eq 'Core') { "pwsh $($machine.psVersion)" } else { "Windows PowerShell $($machine.psVersion)" }
    $storeTail = if ($IncludeStoreCount) { " / 商店应用 $($storeApps.Items.Count)" } else { '' }
    $null = $md.AppendLine("运行：$psLabel｜计数：PATH可执行 $($pathScan.ExeCount)（$($pathScan.DirCount) 目录，注册表）/ 软件 $($apps.Count) / winget $($wingetRows.Count) / pip $($pipRows.Count) / npm $($npmRows.Count) / uv $($uvRows.Count)$storeTail")
    if ($pathScan.ProcessOnlyCount -gt 0 -and -not $Compact) {
        $null = $md.AppendLine("另有 $($pathScan.ProcessOnlyCount) 目录/$($pathScan.SessionExeCount) 命令仅 Codex 会话可用（类别标 仅会话）")
    }
    if ($envHabits.proxy -and $envHabits.proxy.server) {
        $pyPath = $pathScan.ExeMap['python']
        if ($pyPath) { $pyPath = '…\' + (Split-Path -Leaf (Split-Path -Parent $pyPath)) + '\' + (Split-Path -Leaf $pyPath) }
        $null = $md.AppendLine("环境：代理 $($envHabits.proxy.server)；Python $pyPath")
    }
    if ($script:OffPathTools.Count -gt 0) {
        # * 号 = 全盘/目录里有多份，取的是评分最高的那份（取用目录写在括号里）
        $offNames = @($script:OffPathTools | ForEach-Object { if ($_.candidates -gt 1) { "$($_.tool)*" } else { $_.tool } })
        $offLine = ($offNames | Select-Object -First 10) -join ' '
        if ($offNames.Count -gt 10) { $offLine += " 等$($offNames.Count)个" }
        $starred = @($script:OffPathTools | Where-Object { $_.candidates -gt 1 })
        $offTail = '绝对路径见 index.json'
        if ($starred.Count -gt 0 -and -not $Compact) {
            $picked = @($starred | Select-Object -First 4 | ForEach-Object { $_.tool + '→' + (Split-Path -Leaf (Split-Path -Parent $_.path)) })
            $offTail = '多份取首选 ' + ($picked -join ' ')
        }
        $null = $md.AppendLine("装了但不在PATH：$offLine（$offTail）")
    }
    $mdWarnings = @($script:Warnings | Where-Object { $_ -notmatch '不在 PATH 但已安装' -and $_ -notmatch '全盘有' })
    if ($mdWarnings.Count -gt 0) {
        $null = $md.AppendLine("")
        $null = $md.AppendLine("注意：")
        foreach ($w in ($mdWarnings | Select-Object -First 3)) { $null = $md.AppendLine("- $w") }
    }
    return $md.ToString()
}

$mdPath = Join-Path $OutDir 'index.md'
$mdUtf8 = New-Object System.Text.UTF8Encoding($false)
# 三级降级：带商店计数 → 去掉商店计数 → 整体精简。硬约定是最终必须 < 上限
$mdText = Build-SummaryMarkdown -IncludeStoreCount
$mdBytes = $mdUtf8.GetByteCount($mdText)
if ($mdBytes -gt $MaxSummaryBytes) {
    $mdText = Build-SummaryMarkdown
    $mdBytes = $mdUtf8.GetByteCount($mdText)
}
if ($mdBytes -gt $MaxSummaryBytes) {
    $beforeCompact = $mdBytes
    $mdText = Build-SummaryMarkdown -Compact
    $mdBytes = $mdUtf8.GetByteCount($mdText)
    Add-Warning "摘要 $beforeCompact 字节超过 $MaxSummaryBytes，已自动精简到 $mdBytes 字节"
}
[System.IO.File]::WriteAllText($mdPath, $mdText, $mdUtf8)

if (-not $Quiet) {
    Write-Host ''
    Write-Host ("清单已生成：{0}" -f $jsonPath) -ForegroundColor Green
    Write-Host ("摘要 {0} 字节（目标 <{1}）：{2}" -f $mdBytes, $MaxSummaryBytes, $mdPath) -ForegroundColor $(if ($mdBytes -le $MaxSummaryBytes) { 'Green' } else { 'Yellow' })
    Write-Host ("用时 {0:N1}s｜PATH 可执行 {1}｜注册表软件 {2}｜winget {3}｜pip {4}｜能力命中 {5}" -f `
            $durSec, $pathScan.ExeCount, $apps.Count, $wingetRows.Count, $pipRows.Count, $capabilities.Count)
    Write-Host ("PATH 来源：{0}（{1} 目录）；会话独有目录 {2} 个、不再计入" -f `
            $(if ($pathScan.Source -eq 'registry') { '注册表 用户+机器' } else { '进程 PATH（退化）' }), $pathScan.DirCount, $pathScan.ProcessOnlyCount) -ForegroundColor DarkGray
    if ($manualStamped) { Write-Host 'manual.md 的"最近核对"已对齐本次扫描' -ForegroundColor DarkGray }
    if ($script:Warnings.Count -gt 0) {
        Write-Host '提示：' -ForegroundColor Yellow
        foreach ($w in $script:Warnings) { Write-Host "  - $w" -ForegroundColor Yellow }
    }
}

if ($PassThru) {
    [pscustomobject]@{
        Version         = $script:ScannerVersion
        Json            = $jsonPath
        Markdown        = $mdPath
        MarkdownBytes   = $mdBytes
        DurationSeconds = $durSec
        PathSource      = $pathScan.Source
        PathDirs        = $pathScan.DirCount
        PathExes        = $pathScan.ExeCount
        SessionOnlyExes = $pathScan.SessionExeCount
        ManualStamped   = $manualStamped
        StoreApps       = $storeApps.Items.Count
        StoreAppsSource = $storeApps.Source
        HistorySaved    = $historySaved
    }
}
