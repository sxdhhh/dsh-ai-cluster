#requires -Version 5.1
<#
DSH AI Cluster 模型下载器（Windows PowerShell 5.1+）
- 官方源优先：先测 https://huggingface.co 速度，低于阈值自动切 https://hf-mirror.com
- 32 路 Range 并发（-Threads 可调），分段落盘、断点复用、整文件 SHA-256 校验
- 仅下载所选模型的 GGUF/权重；不下载模型运行环境
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$Model,
  [string]$OutputDir = 'C:\dsh-ai-cluster\models',
  [int]$Threads = 32,
  [double]$MinSpeedMBps = 1.0,
  [string]$Proxy = 'auto',
  [ValidateSet('auto','official','mirror')][string]$Source = 'auto',
  [string]$OnlyFile = '',
  [switch]$ProbeOnly,
  [switch]$Force
)
$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'models.json'
$manifest = [IO.File]::ReadAllText($manifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
$profile = @($manifest.models | Where-Object { $_.id -eq $Model })
if (-not $profile) { throw "models.json 中没有模型 '$Model'。可选：$(($manifest.models.id) -join ', ')" }
$profile = $profile[0]
$OutputDir = [IO.Path]::GetFullPath($OutputDir)
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$curl = Join-Path $env:SystemRoot 'System32\curl.exe'
if (-not (Test-Path $curl)) { throw '缺少系统 curl.exe' }

function Write-Line([string]$Msg, [string]$Color = 'Gray') {
  Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg) -ForegroundColor $Color
}
function Test-Port([int]$Port) {
  $c = New-Object Net.Sockets.TcpClient
  try { $iar = $c.BeginConnect('127.0.0.1', $Port, $null, $null); return ($iar.AsyncWaitHandle.WaitOne(250) -and $c.Connected) }
  catch { return $false } finally { $c.Dispose() }
}
function Resolve-Proxy([string]$Setting) {
  if (-not $Setting -or $Setting -eq 'none') { return '' }
  if ($Setting -ne 'auto') { return $Setting }
  foreach ($c in @('http://127.0.0.1:7890','http://127.0.0.1:7891','http://127.0.0.1:10809')) {
    $u = [uri]$c
    if (-not (Test-Port $u.Port)) { continue }
    $code = (& $curl -s -o NUL -m 5 -x $c -w '%{http_code}' 'https://huggingface.co/' 2>$null | Out-String).Trim()
    if ($code -match '^(200|301|302|307)$') { return $c }
  }
  return ''
}

$proxyUrl = Resolve-Proxy $Proxy
$officialBase = [string]$manifest.officialBase
$mirrorBase = [string]$manifest.mirrorBase
function Get-Url($File, [string]$Base) {
  # curl.exe 多进程命令行参数用空格分隔，仓库名含空格时必须编码为 %20
  $repo = ([string]$File.repo).Replace(' ', '%20')
  $rf = ([string]$File.rfilename).Replace(' ', '%20')
  return "$Base/$repo/resolve/main/$rf"
}
function Get-ProbeMBps([string]$Url, [int]$Seconds = 8) {
  $oldEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  $pargs = @('--ssl-no-revoke','-sS','-L','-m',"$Seconds",'-r','0-16777215','-o','NUL','-w','%{speed_download}')
  if ($proxyUrl) { $pargs += @('-x', $proxyUrl) }
  try { $out = (& $curl @pargs $Url 2>$null | Out-String).Trim() } catch { $out = '' } finally { $ErrorActionPreference = $oldEap }
  $num = 0.0
  [void][double]::TryParse($out, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$num)
  return $num / 1048576.0
}

$files = @($profile.files)
if ($OnlyFile) { $files = @($files | Where-Object { $_.name -like "*$OnlyFile*" -or $_.dest -like "*$OnlyFile*" }) }
if (-not $files.Count) { throw "当前模型没有匹配 -OnlyFile '$OnlyFile' 的文件" }
$totalBytes = [long](($files | Measure-Object size -Sum).Sum)
Write-Line ("模型：{0} — {1}" -f $profile.id, $profile.label) 'Cyan'
Write-Line ("文件：{0} 个，共 {1:N2} GB；并发线程：{2}；测速阈值：{3:N2} MB/s" -f $files.Count, ($totalBytes / 1GB), $Threads, $MinSpeedMBps)
if ($proxyUrl) { Write-Line "检测到本机代理：$proxyUrl" } else { Write-Line '未检测到本地代理：将直连官方源，低于阈值再切镜像' }

# 用第一个文件测官方源；官方达标绝不碰镜像。
$probeFile = $files[0]
$officialUrl = Get-Url $probeFile $officialBase
$mirrorUrl = Get-Url $probeFile $mirrorBase
$officialSpeed = -1.0
$mirrorSpeed = -1.0
$chosen = 'official'
if ($Source -eq 'mirror') { $chosen = 'mirror'; Write-Line '用户指定镜像源优先' 'Yellow' }
else {
  Write-Line '测速官方源 huggingface.co（8 秒 / 16MB Range）...'
  $officialSpeed = Get-ProbeMBps $officialUrl 8
  Write-Line ("官方源速度：{0:N2} MB/s" -f $officialSpeed) $(if ($officialSpeed -ge $MinSpeedMBps) { 'Green' } else { 'Yellow' })
  if ($Source -eq 'auto' -and $officialSpeed -lt $MinSpeedMBps) {
    $chosen = 'mirror'
    Write-Line ("官方源低于 {0:N2} MB/s，自动切换镜像源 hf-mirror.com" -f $MinSpeedMBps) 'Yellow'
    $mirrorSpeed = Get-ProbeMBps $mirrorUrl 8
    Write-Line ("镜像源速度：{0:N2} MB/s" -f $mirrorSpeed) $(if ($mirrorSpeed -ge $MinSpeedMBps) { 'Green' } else { 'Yellow' })
  }
}
$base = if ($chosen -eq 'official') { $officialBase } else { $mirrorBase }
Write-Line ("选定源：{0}（{1}）" -f $chosen, $base) 'Green'
if ($ProbeOnly) {
  [pscustomobject]@{ Model=$profile.id; Source=$chosen; Base=$base; OfficialMBps=[math]::Round($officialSpeed,3); MirrorMBps=[math]::Round($mirrorSpeed,3); Threads=$Threads; ThresholdMBps=$MinSpeedMBps } | ConvertTo-Json -Compress
  exit 0
}

function Test-Hash([string]$Path, [long]$Size, [string]$Sha) {
  if (-not (Test-Path -LiteralPath $Path)) { return $false }
  if ((Get-Item -LiteralPath $Path).Length -ne $Size) { return $false }
  return ((Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() -eq $Sha.ToLowerInvariant())
}

function Get-FileParallel($File) {
  $dest = Join-Path $OutputDir ([string]$File.dest)
  $size = [long]$File.size
  $sha = ([string]$File.sha256).ToLowerInvariant()
  if (-not $Force -and (Test-Hash $dest $size $sha)) {
    Write-Line ("已存在且 SHA-256 校验通过，跳过：{0}" -f $File.dest) 'DarkGray'
    return
  }
  $destDir = Split-Path -Parent $dest
  New-Item -ItemType Directory -Force -Path $destDir | Out-Null
  if (Test-Path -LiteralPath $dest) { for ($try0 = 0; $try0 -lt 20; $try0++) { try { Remove-Item -Force -LiteralPath $dest -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 300 } } }
  $partCount = [int][Math]::Max(1, [Math]::Min($Threads, [Math]::Ceiling($size / 8MB)))
  $workDir = Join-Path (Join-Path $OutputDir '.parts') ($sha.Substring(0,16))
  New-Item -ItemType Directory -Force -Path $workDir | Out-Null
  $baseLen = [long][Math]::Floor($size / $partCount)
  $rem = [int]($size % $partCount)
  $tasks = New-Object System.Collections.ArrayList
  [long]$start = 0
  [long]$already = 0
  for ($i=0; $i -lt $partCount; $i++) {
    $len = $baseLen + $(if ($i -lt $rem) { 1 } else { 0 })
    $part = Join-Path $workDir ('{0:D3}.part' -f $i)
    if ((Test-Path -LiteralPath $part) -and ((Get-Item -LiteralPath $part).Length -eq $len)) {
      $already += $len
    } else {
      if (Test-Path -LiteralPath $part) { for ($try = 0; $try -lt 30; $try++) { try { Remove-Item -Force -LiteralPath $part -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 300 } } }
      [void]$tasks.Add([pscustomobject]@{ Index=$i; Start=$start; End=($start+$len-1); Len=$len; Path=$part; Attempt=0; Proc=$null; Err='' })
    }
    $start += $len
  }
  $url = Get-Url $File $base
  Write-Line ("下载 {0}：{1:N1} MB，{2} 段并发{3}" -f $File.dest, ($size / 1MB), $partCount, $(if ($already -gt 0) { "（复用已完成 $([math]::Round($already/1MB,1)) MB）" } else { '' })) 'Cyan'
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $running = New-Object System.Collections.ArrayList
  $failures = 0
  $lastReport = Get-Date
  $lastGot = [long]$already
  $errDir = Join-Path $workDir 'logs'
  New-Item -ItemType Directory -Force -Path $errDir | Out-Null
  while ($tasks.Count -gt 0 -or $running.Count -gt 0) {
    while ($running.Count -lt $Threads -and $tasks.Count -gt 0) {
      $t = $tasks[0]; $tasks.RemoveAt(0)
      $errFile = Join-Path $errDir ("{0:D3}.err.log" -f $t.Index)
      $outFile = Join-Path $errDir ("{0:D3}.out.log" -f $t.Index)
      Remove-Item $errFile, $outFile -Force -ErrorAction SilentlyContinue
      $argLine = "--ssl-no-revoke --silent --show-error --location --fail --retry 3 --retry-delay 2 --connect-timeout 25 --max-time 1800 --range $($t.Start)-$($t.End) --output `"$($t.Path)`""
      if ($proxyUrl) { $argLine = "--proxy `"$proxyUrl`" " + $argLine }
      $argLine += " `"$url`""
      $t.Proc = Start-Process -FilePath $curl -ArgumentList $argLine -PassThru -WindowStyle Hidden -RedirectStandardError $errFile -RedirectStandardOutput $outFile
      $t.Err = $errFile
      [void]$running.Add($t)
    }
    Start-Sleep -Milliseconds 300
    for ($k=$running.Count-1; $k -ge 0; $k--) {
      $t = $running[$k]
      if (-not $t.Proc.HasExited) { continue }
      try { [void]$t.Proc.WaitForExit(15000) } catch {}
      $ok = (Test-Path -LiteralPath $t.Path) -and ((Get-Item -LiteralPath $t.Path).Length -eq $t.Len)
      $running.RemoveAt($k)
      if ($ok) { continue }
      $t.Attempt++
      $why = ''
      if (Test-Path -LiteralPath $t.Err) { try { $why = ((Get-Content -Raw -LiteralPath $t.Err) -replace '\s+',' ').Trim() } catch {} }
      if (Test-Path -LiteralPath $t.Path) { for ($try2 = 0; $try2 -lt 30; $try2++) { try { Remove-Item -Force -LiteralPath $t.Path -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 300 } } }
      if ($t.Attempt -le 4) {
        Write-Line ("  分片 {0} 重试 {1}/4：{2}" -f $t.Index,$t.Attempt,$why.Substring(0,[Math]::Min(110,$why.Length))) 'Yellow'
        $tasks.Add($t)
      } else { $failures++; Write-Line ("  分片 {0} 最终失败：{1}" -f $t.Index,$why) 'Red' }
    }
    $now = Get-Date
    if (($now - $lastReport).TotalSeconds -ge 4) {
      # 注意：文件仍被 curl 写入时，Get-ChildItem 目录枚举的 Length 可能是 0/旧值；这里逐个用 FileInfo 重新取实时大小
      [long]$got = $already
      foreach ($p in @(Get-ChildItem -LiteralPath $workDir -Filter '*.part' -ErrorAction SilentlyContinue)) {
        $live = 0
        try { $live = (New-Object System.IO.FileInfo($p.FullName)).Length } catch { $live = 0 }
        if ($live -gt 0) { $got += $live }
      }
      $dt = ($now - $lastReport).TotalSeconds
      if ($dt -lt 0.001) { $dt = 0.001 }
      $pct = [math]::Round(100.0 * [Math]::Min($got,$size) / $size,1)
      $rate = (($got - $lastGot) / $dt) / 1MB
      $lastReport = $now
      $lastGot = $got
      Write-Line ("  进度 {0:N1}%  {1:N1} MB/s（已下 {2:N0}/{3:N0} MB）  活动连接 {4}/{5}" -f $pct,$rate,($got/1MB),($size/1MB),$running.Count,$partCount)
    }    if ($failures -gt 0) { throw "下载失败：$($File.dest) 有 $failures 个分片超过重试次数" }
  }
  # 段大小逐一核对后合并
  $parts = @(Get-ChildItem -LiteralPath $workDir -Filter '*.part' -ErrorAction SilentlyContinue | Sort-Object Name)
  if ($parts.Count -ne $partCount) { throw "分片数量不对：$($File.dest) 期望 $partCount 实际 $($parts.Count)" }
  [long]$checkTotal = 0
  for ($i=0; $i -lt $parts.Count; $i++) {
    $expect = $baseLen + $(if ($i -lt $rem) { 1 } else { 0 })
    if ($parts[$i].Length -ne $expect) { throw "分片 $i 长度不符：$($File.dest)" }
    $checkTotal += $parts[$i].Length
  }
  if ($checkTotal -ne $size) { throw "合并前总长度不符：$($File.dest)" }
  $tmp = "$dest.assembling"
  $outFs = [IO.File]::Open($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try {
    foreach ($p in $parts) {
      $in = [IO.File]::OpenRead($p.FullName)
      try { $in.CopyTo($outFs, 4194304) } finally { $in.Dispose() }
    }
  } finally { $outFs.Dispose() }
  $gotHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash.ToLowerInvariant()
  if ($gotHash -ne $sha) {
    Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    throw "SHA-256 校验失败：$($File.dest) 期望 $sha 实际 $gotHash（分片保留在 $workDir，可重跑）"
  }
  Move-Item -Force -LiteralPath $tmp -Destination $dest
  Remove-Item -Recurse -Force -LiteralPath $workDir -ErrorAction SilentlyContinue
  $sw.Stop()
  Write-Line ("完成并校验 {0}（{1:N1} MB，用时 {2:N1}s，平均 {3:N1} MB/s）" -f $File.dest,($size/1MB),$sw.Elapsed.TotalSeconds,($size/1MB/$sw.Elapsed.TotalSeconds)) 'Green'
}

$totalSw = [Diagnostics.Stopwatch]::StartNew()
foreach ($f in $files) { Get-FileParallel $f }
$totalSw.Stop()
Write-Line ("全部完成：{0}，共 {1:N2} GB，用时 {2:N1}s" -f $profile.id,($totalBytes/1GB),$totalSw.Elapsed.TotalSeconds) 'Green'
