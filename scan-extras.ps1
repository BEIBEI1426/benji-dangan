#Requires -Version 5.1
<#
    ###########################################################################
    #  敏感数据警告 —— 用之前先读这一段
    #
    #  这个脚本会在本机读取两类隐私数据：
    #    1) 你下载目录里的压缩包/镜像（只记路径、大小、时间）
    #    2) Edge / Chrome 的下载历史（从浏览器 SQLite 库的 downloads 表读）
    #
    #  规矩：
    #    - 只在本机跑。产物 extras.json / extras.md 不要提交、不要上传、不要发给别人。
    #    - .gitignore 已经挡住 extras.json / extras.md / history/，但请你自己也确认一遍。
    #    - 浏览器库是"先复制到临时目录再读"，读完自动删副本，不会锁住正在用的浏览器。
    #    - scan.ps1 不会自动调用这个脚本；不跑就完全不会有这类数据。
    ###########################################################################

.SYNOPSIS
    额外采集（敏感）：下载的压缩包 + 浏览器下载记录，输出 extras.json / extras.md。

.DESCRIPTION
    独立脚本，不改 index.json / index.md。默认不跑。

.PARAMETER OutDir
    输出目录，默认脚本所在目录。

.PARAMETER MinArchiveMB
    压缩包大小门槛，默认 10MB。

.PARAMETER Days
    浏览器下载记录回看天数，默认 180。

.PARAMETER MaxDownloads
    浏览器下载记录最多取多少条，默认 200。

.EXAMPLE
    .\scan-extras.ps1

.EXAMPLE
    .\scan-extras.ps1 -Days 30 -MinArchiveMB 100 -Quiet
#>
[CmdletBinding()]
param(
    [string]$OutDir,
    [double]$MinArchiveMB = 10,
    [int]$Days = 180,
    [int]$MaxDownloads = 200,
    [switch]$Quiet,
    [switch]$PassThru
)

$ErrorActionPreference = 'Continue'
$startedAt = Get-Date
$swTotal = [System.Diagnostics.Stopwatch]::StartNew()
$warnings = New-Object System.Collections.Generic.List[string]
$notes = New-Object System.Collections.Generic.List[string]

if (-not $OutDir) { $OutDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path } }
if (-not (Test-Path -LiteralPath $OutDir)) { $null = New-Item -ItemType Directory -Path $OutDir -Force }

$archiveExts = @('.zip', '.rar', '.7z', '.iso', '.tar', '.gz', '.tgz', '.xz', '.cab', '.msi')

function Get-ArchiveRoots {
    <# 当前用户的 Downloads/Desktop + 其它盘同名用户目录下的 Downloads #>
    $roots = New-Object System.Collections.Generic.List[string]
    $cands = New-Object System.Collections.Generic.List[string]
    $cands.Add((Join-Path $env:USERPROFILE 'Downloads'))
    $cands.Add((Join-Path $env:USERPROFILE 'Desktop'))
    try {
        foreach ($d in ([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' })) {
            $cands.Add((Join-Path $d.RootDirectory.FullName ("Users\{0}\Downloads" -f $env:USERNAME)))
        }
    }
    catch { $warnings.Add("枚举盘符失败：$($_.Exception.Message)") }
    foreach ($c in $cands) {
        if (-not $c) { continue }
        if (-not (Test-Path -LiteralPath $c)) { continue }
        if ($roots -contains $c) { continue }
        $roots.Add($c)
    }
    return $roots.ToArray()
}

function Get-ArchiveItems {
    param([string[]]$Roots, [double]$MinMB, [string[]]$Exts)

    $minBytes = [long]($MinMB * 1MB)
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($root in $Roots) {
        $found = @(Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
                ($Exts -contains $_.Extension.ToLowerInvariant()) -and
                ($_.Length -ge $minBytes) -and
                ($_.FullName -notmatch '(?i)\\(node_modules|\.git|AppData)\\')
            })
        foreach ($f in $found) {
            $items.Add([ordered]@{
                    path     = $f.FullName
                    mb       = [Math]::Round($f.Length / 1MB, 1)
                    modified = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                    ext      = $f.Extension.ToLowerInvariant()
                })
        }
    }
    return @($items | Sort-Object { $_.modified } -Descending)
}

function Get-BrowserDownloads {
    <#
        读 Edge/Chrome 的 History 库。先把库复制到临时目录，再让 sqlite3 读副本，
        避免锁住正在运行的浏览器；临时文件在 finally 里删掉。
    #>
    param([int]$Days, [int]$MaxRows)

    $sqliteCmd = Get-Command sqlite3 -ErrorAction SilentlyContinue
    if (-not $sqliteCmd) {
        $notes.Add('没有 sqlite3，跳过浏览器下载记录（装 SQLite.SQLite，或让 Android platform-tools 进 PATH）')
        return @()
    }

    $browsers = @(
        @{ name = 'Edge'; dataDir = (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data') }
        @{ name = 'Chrome'; dataDir = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data') }
    )

    # Chrome/Edge 的时间戳是"1601-01-01 起的微秒数"
    $cutoffUs = [long](([datetime]::UtcNow.ToFileTimeUtc() - [timespan]::FromDays($Days).Ticks) / 10)
    $rows = New-Object System.Collections.Generic.List[object]
    $tempDir = Join-Path $env:TEMP ('benji-extras-' + [guid]::NewGuid().ToString('N').Substring(0, 8))

    try {
        foreach ($b in $browsers) {
            if (-not (Test-Path -LiteralPath $b.dataDir)) {
                $notes.Add("$($b.name)：没找到 User Data 目录，跳过")
                continue
            }
            $profiles = @(Get-ChildItem -LiteralPath $b.dataDir -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' })
            if ($profiles.Count -eq 0) { $notes.Add("$($b.name)：没有找到 profile 目录"); continue }

            foreach ($p in $profiles) {
                $hist = Join-Path $p.FullName 'History'
                if (-not (Test-Path -LiteralPath $hist)) { continue }

                if (-not (Test-Path -LiteralPath $tempDir)) { $null = New-Item -ItemType Directory -Path $tempDir -Force }
                $copy = Join-Path $tempDir ("{0}-{1}.sqlite" -f $b.name, ($p.Name -replace '[^\w\.-]', '_'))
                Copy-Item -LiteralPath $hist -Destination $copy -Force -ErrorAction SilentlyContinue
                # WAL/SHM 一起拷，避免读到半截数据
                foreach ($suffix in @('-wal', '-shm')) {
                    $side = $hist + $suffix
                    if (Test-Path -LiteralPath $side) { Copy-Item -LiteralPath $side -Destination ($copy + $suffix) -Force -ErrorAction SilentlyContinue }
                }

                $sql = "SELECT current_path, target_path, start_time, received_bytes, tab_url, referrer FROM downloads WHERE start_time >= $cutoffUs ORDER BY start_time DESC LIMIT $MaxRows;"
                $raw = & $sqliteCmd.Source -json $copy $sql 2>$null
                if ($LASTEXITCODE -ne 0 -or -not $raw) {
                    if ($LASTEXITCODE -ne 0) { $notes.Add("$($b.name)/$($p.Name)：读 downloads 表失败（表不存在或库版本不兼容）") }
                    continue
                }
                $parsed = $null
                try { $parsed = ($raw -join "`n") | ConvertFrom-Json -ErrorAction Stop } catch { $notes.Add("$($b.name)/$($p.Name)：sqlite3 输出解析失败"); continue }
                foreach ($r in @($parsed)) {
                    $us = [long]$r.start_time
                    $when = if ($us -gt 0) { [datetime]::FromFileTimeUtc([long]($us * 10)).ToLocalTime().ToString('yyyy-MM-dd HH:mm') } else { $null }
                    $rows.Add([ordered]@{
                            browser   = $b.name
                            profile   = $p.Name
                            target    = if ($r.target_path) { [string]$r.target_path } else { [string]$r.current_path }
                            mb        = if ($r.received_bytes) { [Math]::Round([double]$r.received_bytes / 1MB, 1) } else { $null }
                            time      = $when
                            tabUrl    = [string]$r.tab_url
                            referrer  = [string]$r.referrer
                        })
                }
            }
        }
    }
    catch {
        $warnings.Add("浏览器下载记录采集失败：$($_.Exception.Message)")
    }
    finally {
        # 删掉临时副本（敏感数据不留宿）
        if (Test-Path -LiteralPath $tempDir) {
            Get-ChildItem -LiteralPath $tempDir -File -ErrorAction SilentlyContinue | ForEach-Object {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
            }
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    return @($rows | Sort-Object { $_.time } -Descending | Select-Object -First $MaxRows)
}

if (-not $Quiet) { Write-Host '额外采集：扫下载目录 + 浏览器下载记录（敏感数据，只在本机）…' -ForegroundColor Yellow }

$roots = @(Get-ArchiveRoots)
$archives = @(Get-ArchiveItems -Roots $roots -MinMB $MinArchiveMB -Exts $archiveExts)
$downloads = @(Get-BrowserDownloads -Days $Days -MaxRows $MaxDownloads)

$swTotal.Stop()
$durSec = [Math]::Round($swTotal.Elapsed.TotalSeconds, 1)
$totalArchiveMB = 0
if ($archives.Count -gt 0) {
    $totalArchiveMB = [Math]::Round((($archives | ForEach-Object { [double]$_.mb }) | Measure-Object -Sum).Sum, 1)
}

$document = [ordered]@{
    schemaVersion = 1
    generatedAt   = $startedAt.ToString('yyyy-MM-dd HH:mm:ss')
    durationMs    = $swTotal.ElapsedMilliseconds
    sensitive     = $true
    roots         = $roots
    archives      = [ordered]@{
        minMB   = $MinArchiveMB
        count   = $archives.Count
        totalMB = $totalArchiveMB
        items   = $archives
    }
    browserDownloads = [ordered]@{
        days    = $Days
        count   = $downloads.Count
        items   = $downloads
        notes   = $notes.ToArray()
    }
    warnings      = $warnings.ToArray()
}

$jsonPath = Join-Path $OutDir 'extras.json'
$json = $document | ConvertTo-Json -Depth 8
[System.IO.File]::WriteAllText($jsonPath, $json, (New-Object System.Text.UTF8Encoding($false)))

# 摘要控制 1KB 内：只列条数 + 最近几条
$md = New-Object System.Text.StringBuilder
$null = $md.AppendLine("# 额外采集 $( $startedAt.ToString('yyyy-MM-dd HH:mm') )")
$null = $md.AppendLine("> 含本机下载记录，只在本机看：不要提交、不要上传、不要转发。")
$null = $md.AppendLine("")
$null = $md.AppendLine("压缩包（≥${MinArchiveMB}MB）：$($archives.Count) 个，共 $totalArchiveMB MB")
foreach ($a in @($archives | Select-Object -First 5)) {
    $null = $md.AppendLine("- $([System.IO.Path]::GetFileName($a.path))  $($a.mb)MB  $($a.modified)")
}
if ($archives.Count -gt 5) { $null = $md.AppendLine("- …还有 $($archives.Count - 5) 个，见 extras.json") }
$null = $md.AppendLine("")
$null = $md.AppendLine("浏览器下载：$($downloads.Count) 条（最近 $Days 天，最多 $MaxDownloads 条）")
foreach ($d in @($downloads | Select-Object -First 3)) {
    $name = if ($d.target) { [System.IO.Path]::GetFileName($d.target) } else { '(未知)' }
    $null = $md.AppendLine("- $($d.time)  $name  $($d.browser)")
}
if ($notes.Count -gt 0) {
    $null = $md.AppendLine("")
    $null = $md.AppendLine("说明：")
    foreach ($n in @($notes | Select-Object -First 3)) { $null = $md.AppendLine("- $n") }
}
$mdText = $md.ToString()
$mdBytes = (New-Object System.Text.UTF8Encoding($false)).GetByteCount($mdText)
if ($mdBytes -gt 1024) {
    # 超 1KB 就只留头两行
    $mdText = ($md.ToString() -split "`r?`n" | Select-Object -First 10) -join "`r`n"
    $mdBytes = (New-Object System.Text.UTF8Encoding($false)).GetByteCount($mdText)
}
$mdPath = Join-Path $OutDir 'extras.md'
[System.IO.File]::WriteAllText($mdPath, $mdText, (New-Object System.Text.UTF8Encoding($false)))

if (-not $Quiet) {
    Write-Host ''
    Write-Host ("已生成：{0}" -f $jsonPath) -ForegroundColor Green
    Write-Host ("摘要 {0} 字节（目标 <1024）：{1}" -f $mdBytes, $mdPath) -ForegroundColor Green
    Write-Host ("用时 {0:N1}s｜压缩包 {1} 个（{2} MB）｜浏览器下载 {3} 条" -f $durSec, $archives.Count, $totalArchiveMB, $downloads.Count)
    if ($notes.Count -gt 0) {
        Write-Host '说明：' -ForegroundColor Yellow
        foreach ($n in $notes) { Write-Host "  - $n" -ForegroundColor Yellow }
    }
    if ($warnings.Count -gt 0) {
        Write-Host '警告：' -ForegroundColor Yellow
        foreach ($w in $warnings) { Write-Host "  - $w" -ForegroundColor Yellow }
    }
    Write-Host '提醒：extras.json / extras.md 是敏感数据，别提交、别上传。' -ForegroundColor Yellow
}

if ($PassThru) {
    [pscustomobject]@{
        Json             = $jsonPath
        Markdown         = $mdPath
        MarkdownBytes    = $mdBytes
        DurationSeconds  = $durSec
        ArchiveCount     = $archives.Count
        DownloadCount    = $downloads.Count
    }
}
