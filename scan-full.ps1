#Requires -Version 5.1
<#
.SYNOPSIS
    全盘扫描：走遍每个盘、每个目录，产出 full.json（明细）与 full.md（摘要）。

.DESCRIPTION
    和 scan.ps1 的分工：
    - scan.ps1      ：只扫常用位置（PATH、Program Files、注册表、包管理器），约 5 秒，日常用。
    - scan-full.ps1 ：全盘遍历，几分钟，找"装了但没人知道在哪"的工具，以及看磁盘被谁占了。
    跳过符号链接/联接点（防死循环）、回收站、系统卷信息。
    只记路径、大小、修改日期，不记 token/密码。

.PARAMETER Drives
    要扫的盘符，默认所有固定磁盘。

.PARAMETER OutDir
    输出目录，默认脚本所在目录。

.PARAMETER ProgressSeconds
    进度打印间隔，默认 5 秒。

.EXAMPLE
    .\scan-full.ps1
#>
[CmdletBinding()]
param(
    [string[]]$Drives,
    [string]$OutDir,
    [int]$ProgressSeconds = 5
)

$ErrorActionPreference = 'Continue'
$startedAt = Get-Date
$swTotal = [System.Diagnostics.Stopwatch]::StartNew()

if (-not $OutDir) { $OutDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path } }

if (-not $Drives -or $Drives.Count -eq 0) {
    $Drives = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue |
            Sort-Object DeviceID | ForEach-Object { $_.DeviceID })
}
# -File 传参时 "C:,D:,E:" 会整串进来，这里按逗号拆开再规范化
$Drives = @($Drives |
        ForEach-Object { $_ -split '[,; ]+' } |
        Where-Object { $_ } |
        ForEach-Object {
            if ($_ -match '^[A-Za-z]:') { $_.Substring(0, 2).ToUpper() }
            elseif ($_ -match '^[A-Za-z]$') { "$($_):".ToUpper() }
        } |
        Select-Object -Unique)

$cs = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;

public class FullScan
{
    public volatile bool Done;
    public volatile string CurrentDir = "";
    public long Files, Dirs, Bytes, Errors;
    public List<string> DirRows = new List<string>();
    public List<string> ToolRows = new List<string>();
    public List<string> BigRows = new List<string>();
    public List<string> ErrRows = new List<string>();
    Dictionary<string, long[]> Sub = new Dictionary<string, long[]>(StringComparer.OrdinalIgnoreCase);

    static readonly HashSet<string> Exts = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    { ".exe", ".cmd", ".bat", ".ps1", ".sh", ".jar", ".msi", ".com" };

    int maxDirDepth;
    long bigThreshold;

    public FullScan(int maxDirDepth, long bigThreshold)
    {
        this.maxDirDepth = maxDirDepth;
        this.bigThreshold = bigThreshold;
    }

    static bool IsNoisePath(string p)
    {
        string s = p.ToLowerInvariant();
        return s.Contains("\\node_modules\\") || s.Contains("\\site-packages\\")
            || s.Contains("\\.git\\") || s.Contains("\\__pycache__\\")
            || s.Contains("\\winsxs\\") || s.Contains("\\servicing\\")
            || s.Contains("\\.cache\\") || s.Contains("\\temp\\");
    }

    static bool IsSkipDir(string name)
    {
        string n = name.ToLowerInvariant();
        return n == "$recycle.bin" || n == "system volume information";
    }

    void Walk(string root)
    {
        var stack = new Stack<object[]>();
        stack.Push(new object[] { root, 0 });
        while (stack.Count > 0)
        {
            var item = stack.Pop();
            string dir = (string)item[0];
            int depth = (int)item[1];
            CurrentDir = dir;

            string[] files;
            try { files = Directory.GetFiles(dir); }
            catch (Exception e)
            {
                Errors++;
                if (ErrRows.Count < 200) ErrRows.Add(dir + " :: " + e.GetType().Name);
                continue;
            }

            long dbytes = 0;
            int dcount = 0;
            foreach (var f in files)
            {
                long len;
                DateTime mt;
                try
                {
                    var fi = new FileInfo(f);
                    len = fi.Length;
                    mt = fi.LastWriteTime;
                }
                catch { Errors++; continue; }

                Files++;
                Bytes += len;
                dbytes += len;
                dcount++;

                if (len >= bigThreshold) BigRows.Add(f + "|" + len);

                string ext;
                try { ext = Path.GetExtension(f); } catch { continue; }
                if (ext.Length > 0 && Exts.Contains(ext) && !IsNoisePath(f))
                    ToolRows.Add(f + "|" + len + "|" + mt.ToString("yyyy-MM-dd"));
            }

            Accumulate(dir, depth, dcount, dbytes);

            string[] subs;
            try { subs = Directory.GetDirectories(dir); }
            catch (Exception e)
            {
                Errors++;
                if (ErrRows.Count < 200) ErrRows.Add(dir + " :: " + e.GetType().Name);
                continue;
            }

            foreach (var sd in subs)
            {
                try
                {
                    var di = new DirectoryInfo(sd);
                    if ((di.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    if (IsSkipDir(di.Name)) continue;
                    Dirs++;
                    stack.Push(new object[] { sd, depth + 1 });
                }
                catch { Errors++; }
            }
        }
    }

    public void StartAsync(string root)
    {
        Done = false;
        var t = new Thread(() =>
        {
            try { Walk(root); }
            catch (Exception e) { if (ErrRows.Count < 200) ErrRows.Add("FATAL " + e.Message); }
            Done = true;
        });
        t.IsBackground = true;
        t.Start();
    }

    // 把本目录的文件量累加到它自己和所有祖先（只到 maxDirDepth），这样 dirs 里存的是整棵子树的量
    void Accumulate(string dir, int depth, long files, long bytes)
    {
        string cur = dir;
        int cd = depth;
        while (true)
        {
            if (cd <= maxDirDepth)
            {
                long[] v;
                if (!Sub.TryGetValue(cur, out v)) { v = new long[2]; Sub[cur] = v; }
                v[0] += files;
                v[1] += bytes;
            }
            if (cur.Length <= 3) break;                 // 形如 "C:\"
            string parent = Path.GetDirectoryName(cur.TrimEnd('\\'));
            if (string.IsNullOrEmpty(parent)) break;
            cur = parent;
            cd--;
        }
    }

    public List<string> GetDirRows()
    {
        var rows = new List<string>();
        foreach (var kv in Sub) rows.Add(kv.Key + "|" + kv.Value[0] + "|" + kv.Value[1]);
        return rows;
    }
}
'@

if (-not ('FullScan' -as [type])) { Add-Type -TypeDefinition $cs -Language CSharp }

$allTools = New-Object System.Collections.Generic.List[object]
$allDirs = New-Object System.Collections.Generic.List[object]
$allBig = New-Object System.Collections.Generic.List[object]
$allErr = New-Object System.Collections.Generic.List[string]
$perDrive = New-Object System.Collections.Generic.List[object]
$totalFiles = 0L
$totalDirs = 0L
$totalBytes = 0L
$totalErrors = 0L

foreach ($d in $Drives) {
    $root = "$d\"
    if (-not (Test-Path -LiteralPath $root)) {
        Write-Host "跳过 $d（不可访问）" -ForegroundColor Yellow
        continue
    }

    Write-Host "开始扫描 $root …" -ForegroundColor Cyan
    $w = [FullScan]::new([int]3, [long]209715200)
    $w.StartAsync($root)

    while (-not $w.Done) {
        Start-Sleep -Seconds $ProgressSeconds
        if ($w.Done) { break }
        $cur = $w.CurrentDir
        if ($cur.Length -gt 60) { $cur = '…' + $cur.Substring($cur.Length - 60) }
        Write-Host ("  {0} 文件 {1:N0}  目录 {2:N0}  {3:N1}GB  {4}" -f $d, $w.Files, $w.Dirs, ($w.Bytes / 1GB), $cur) -ForegroundColor DarkGray
    }

    $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$d'" -ErrorAction SilentlyContinue
    $perDrive.Add([ordered]@{
            drive   = $d
            totalGB = if ($disk) { [Math]::Round($disk.Size / 1GB, 1) } else { $null }
            freeGB  = if ($disk) { [Math]::Round($disk.FreeSpace / 1GB, 1) } else { $null }
            files   = $w.Files
            dirs    = $w.Dirs
            usedGB  = [Math]::Round($w.Bytes / 1GB, 1)
            errors  = $w.Errors
        })
    Write-Host ("完成 {0}：文件 {1:N0}，目录 {2:N0}，{3:N1}GB，权限失败 {4}" -f $d, $w.Files, $w.Dirs, ($w.Bytes / 1GB), $w.Errors) -ForegroundColor Green

    foreach ($row in $w.ToolRows) {
        $p = $row.Split('|')
        $allTools.Add([ordered]@{
                drive    = $d
                name     = [System.IO.Path]::GetFileName($p[0])
                path     = $p[0]
                mb       = [Math]::Round([double]$p[1] / 1MB, 1)
                modified = $p[2]
            })
    }
    foreach ($row in $w.GetDirRows()) {
        $p = $row.Split('|')
        $depth = ($p[0].TrimEnd('\') -split '\\').Count - 1
        $allDirs.Add([ordered]@{
                depth = $depth
                path  = $p[0]
                files = [int]$p[1]
                mb    = [Math]::Round([double]$p[2] / 1MB, 1)
            })
    }
    foreach ($row in $w.BigRows) {
        $p = $row.Split('|')
        $allBig.Add([ordered]@{ path = $p[0]; mb = [Math]::Round([double]$p[1] / 1MB, 1) })
    }
    foreach ($row in $w.ErrRows) { $allErr.Add("$d :: $row") }

    $totalFiles += $w.Files
    $totalDirs += $w.Dirs
    $totalBytes += $w.Bytes
    $totalErrors += $w.Errors
}

$swTotal.Stop()
$durSec = [Math]::Round($swTotal.Elapsed.TotalSeconds, 1)

$doc = [ordered]@{
    schemaVersion   = 1
    generatedAt     = $startedAt.ToString('yyyy-MM-dd HH:mm:ss')
    durationSeconds = $durSec
    drives          = $perDrive.ToArray()
    totals          = [ordered]@{
        files  = $totalFiles
        dirs   = $totalDirs
        usedGB = [Math]::Round($totalBytes / 1GB, 1)
        errors = $totalErrors
    }
    tools       = $allTools.ToArray()
    dirs        = $allDirs.ToArray()
    bigFiles    = @($allBig | Sort-Object -Property @{ Expression = { [double]$_['mb'] } } -Descending)
    errorSample = @($allErr | Select-Object -First 100)
}

$jsonPath = Join-Path $OutDir 'full.json'
[System.IO.File]::WriteAllText($jsonPath, ($doc | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

$toolGroups = $allTools | Group-Object { $_.name.ToLowerInvariant() } | Sort-Object Count -Descending
$interesting = @('ffmpeg.exe', 'ffprobe.exe', 'ffplay.exe', 'magick.exe', '7z.exe', '7za.exe', 'rar.exe',
    'unrar.exe', 'tesseract.exe', 'yt-dlp.exe', 'pandoc.exe', 'soffice.exe', 'qpdf.exe', 'pdftotext.exe',
    'gswin64c.exe', 'aria2c.exe', 'exiftool.exe', 'ollama.exe', 'sqlite3.exe', 'docker.exe', 'wget.exe',
    'jq.exe', 'python.exe', 'node.exe', 'deno.exe', 'bun.exe', 'go.exe', 'cargo.exe', 'java.exe',
    'dotnet.exe', 'adb.exe')

$md = New-Object System.Text.StringBuilder
$null = $md.AppendLine("# 全盘扫描 $($startedAt.ToString('yyyy-MM-dd HH:mm'))")
$null = $md.AppendLine("")
$null = $md.AppendLine("盘 $($Drives -join ' ')｜用时 ${durSec}s｜文件 $('{0:N0}' -f $totalFiles)｜目录 $('{0:N0}' -f $totalDirs)｜共 $([Math]::Round($totalBytes / 1GB,1))GB｜权限失败 $totalErrors")
$null = $md.AppendLine("明细：full.json（tools 全部可执行文件、dirs 深度3以内、bigFiles 大于200MB）")
$null = $md.AppendLine("")
$null = $md.AppendLine("## 各盘占用")
foreach ($p in $perDrive) {
    $null = $md.AppendLine(("- {0} 扫到 {1}GB / 总 {2}GB（剩 {3}GB），文件 {4:N0}，目录 {5:N0}" -f $p.drive, $p.usedGB, $p.totalGB, $p.freeGB, $p.files, $p.dirs))
}
$null = $md.AppendLine("")
$null = $md.AppendLine("## 各盘一级目录（含整棵子树）")
foreach ($dr in $Drives) {
    $top = @($allDirs | Where-Object { $_.depth -eq 1 -and $_.path -like "$dr*" } |
            Sort-Object -Property @{ Expression = { [double]$_['mb'] } } -Descending)
    if ($top.Count -eq 0) { continue }
    $null = $md.AppendLine("")
    $null = $md.AppendLine("### $dr")
    foreach ($d in ($top | Select-Object -First 8)) {
        $null = $md.AppendLine(("- {0} ｜ {1}GB ｜ {2:N0} 文件" -f $d.path, [Math]::Round($d.mb / 1024, 1), $d.files))
    }
}
$null = $md.AppendLine("")
$null = $md.AppendLine("## 全局最占地方的二级目录")
foreach ($d in ($allDirs | Where-Object { $_.depth -eq 2 } |
            Sort-Object -Property @{ Expression = { [double]$_['mb'] } } -Descending | Select-Object -First 12)) {
    $null = $md.AppendLine(("- {0} ｜ {1}GB ｜ {2:N0} 文件" -f $d.path, [Math]::Round($d.mb / 1024, 1), $d.files))
}
$null = $md.AppendLine("")
$null = $md.AppendLine("## 关心的大工具：全盘找到几份")
foreach ($name in $interesting) {
    $g = $toolGroups | Where-Object { $_.Name -eq $name }
    if (-not $g) { continue }
    $paths = @($g.Group | Select-Object -First 4 | ForEach-Object { $_.path })
    $tail = ''
    if ($g.Count -gt $paths.Count) { $tail = " …（共 $($g.Count) 份）" }
    $null = $md.AppendLine(("- **{0}**（{1}份）：{2}{3}" -f $name, $g.Count, ($paths -join ' ；'), $tail))
}
$null = $md.AppendLine("")
$null = $md.AppendLine("## 最大的文件")
foreach ($f in ($allBig | Sort-Object -Property @{ Expression = { [double]$_['mb'] } } -Descending | Select-Object -First 12)) {
    $null = $md.AppendLine(("- {0}GB ｜ {1}" -f ([Math]::Round($f.mb / 1024, 2)), $f.path))
}

$mdText = $md.ToString()
$mdPath = Join-Path $OutDir 'full.md'
[System.IO.File]::WriteAllText($mdPath, $mdText, (New-Object System.Text.UTF8Encoding($false)))

Write-Host ''
Write-Host "全盘扫描完成：$jsonPath" -ForegroundColor Green
Write-Host "摘要：$mdPath" -ForegroundColor Green
Write-Host ("用时 {0}s｜文件 {1:N0}｜目录 {2:N0}｜{3}GB｜工具记录 {4} 条" -f $durSec, $totalFiles, $totalDirs, [Math]::Round($totalBytes / 1GB, 1), $allTools.Count)
