<#
    把 index.json 里的用户名、主机名替换成占位符，生成 index.share.json。
    只用于「要把清单给别人看」的场景，日常查询还是用原版 index.json。
    用法：pwsh -NoProfile -File .\redact-index.ps1
#>
param(
    [string]$Source = (Join-Path $PSScriptRoot 'index.json'),
    [string]$Destination = (Join-Path $PSScriptRoot 'index.share.json')
)

if (-not (Test-Path -LiteralPath $Source)) { throw "找不到 $Source" }

$user = $env:USERNAME
$machine = $env:COMPUTERNAME

$text = Get-Content -LiteralPath $Source -Raw -Encoding UTF8
$before = $text.Length

if ($user) { $text = $text -replace [regex]::Escape($user), '<user>' }
if ($machine) { $text = $text -replace [regex]::Escape($machine), '<host>' }

[System.IO.File]::WriteAllText($Destination, $text, (New-Object System.Text.UTF8Encoding($false)))

$hitsUser = ([regex]::Matches($text, [regex]::Escape($user))).Count
$hitsHost = ([regex]::Matches($text, [regex]::Escape($machine))).Count

"已生成：$Destination"
"替换 用户名 $hitsUser 处、主机名 $hitsHost 处（替换后残留应为 0）"
"检查：'$user' 残留 $((Select-String -LiteralPath $Destination -SimpleMatch $user | Measure-Object).Count) 行"
