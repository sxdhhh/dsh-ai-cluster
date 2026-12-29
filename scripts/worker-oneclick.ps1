#requires -Version 5.1
# Windows RTX3060 worker 一键部署：自动装 Ollama/Node、32线程下载并导入模型、注册开机守护 Agent。
# 用法：把 worker-config.example.json 复制为 worker-config.json 填 agentToken/nodeName/model，双击 worker-oneclick.bat。
[CmdletBinding()]
param(
  [string]$ConfigFile = '',
  [string]$AgentToken = '',
  [string]$NodeName = '',
  [string]$Model = '',
  [string]$CenterUrl = ''
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
if (-not $ConfigFile) { $ConfigFile = Join-Path $Root 'worker-config.json' }
$cfg = $null
if (Test-Path -LiteralPath $ConfigFile) {
  try { $cfg = [IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $cfg = $null }
}
# 命令行 / 环境变量优先于 JSON；缺少配置文件时无需手工复制，直接交互初始化或由参数一次性生成。
if (-not $AgentToken) { $AgentToken = [string]$env:DSH_AGENT_TOKEN }
if (-not $NodeName) { $NodeName = [string]$env:DSH_NODE_NAME }
if (-not $Model) { $Model = [string]$env:DSH_MODEL }
if (-not $CenterUrl) { $CenterUrl = [string]$env:DSH_CENTER_URL }
$needSave = $false
if (-not $cfg) {
  $cfg = [pscustomobject]@{
    centerUrl = 'https://ssh.sxdshh.kdns.fr'
    agentToken = ''
    nodeName = $env:COMPUTERNAME
    model = 'qwen3.5-9b-heretic'
    ollamaModels = 'C:\dsh-cluster\ollama-models'
    outputDir = 'C:\dsh-cluster'
  }
  $needSave = $true
}
if ($CenterUrl) { $cfg.centerUrl = $CenterUrl }
if ($AgentToken) { $cfg.agentToken = $AgentToken }
if ($NodeName) { $cfg.nodeName = $NodeName }
if ($Model) { $cfg.model = $Model }
if (-not $cfg.agentToken -or $cfg.agentToken -match '^<' -or $cfg.agentToken -match '^\s*$') {
  Write-Host ''
  Write-Host '=== 首次运行：初始化 Worker（只填一次，保存到 worker-config.json）===' -ForegroundColor Cyan
  Write-Host 'agentToken 在中心机器 C:\dsh-public\config.json 的 cluster.agentToken（不要外泄）。' -ForegroundColor Yellow
  $a = Read-Host '请粘贴 agentToken（也可回车后改用环境变量 DSH_AGENT_TOKEN）'
  if (-not $a) { throw '缺少 agentToken。双击后按提示粘贴一次，或运行：worker-oneclick.bat -AgentToken "xxx" -NodeName "gpu-3060-01" -Model "qwen3.5-9b-heretic"' }
  $cfg.agentToken = $a.Trim()
  $needSave = $true
}
if (-not $cfg.nodeName -or $cfg.nodeName -eq $env:COMPUTERNAME -and -not (Test-Path -LiteralPath $ConfigFile)) {
  $n = Read-Host ("节点名（如 gpu-3060-01）[{0}]" -f $cfg.nodeName)
  if ($n) { $cfg.nodeName = $n.Trim() }
}
if (-not $cfg.model) { $cfg.model = 'qwen3.5-9b-heretic' }
if ($needSave -or -not (Test-Path -LiteralPath $ConfigFile)) {
  [IO.File]::WriteAllText($ConfigFile, ($cfg | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
  try {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $ConfigFile /inheritance:r /grant:r "*${sid}:F" '*S-1-5-18:F' '*S-1-5-32-544:F' /Q | Out-Null
  } catch { }
  Write-Host "已保存节点配置：$ConfigFile（含 agentToken，仅本机管理员可读）" -ForegroundColor Green
}
$isImage = [bool]($cfg.model -match '^qwen-image-')
function Say([string]$m) { Write-Host "[$(Get-Date -Format HH:mm:ss)] $m" -ForegroundColor Cyan }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw '请用管理员运行 worker-oneclick.bat' }

function Find-Node {
  foreach ($p in @('C:\Program Files\nodejs\node.exe', (Join-Path $Root 'node\node.exe'), $env:DSH_PUBLIC_NODE, (Get-Command node.exe -ErrorAction SilentlyContinue).Source)) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  return $null
}
function Find-Ollama {
  foreach ($p in @((Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'), 'C:\Program Files\Ollama\ollama.exe')) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  return $null
}
function Install-NodePortable {
  # 不依赖 winget：直接下载 Node LTS zip（国内镜像优先），解压到 C:\Program Files\nodejs
  $ver = ''
  foreach ($idxUrl in @('https://npmmirror.com/mirrors/node/index.json', 'https://nodejs.org/dist/index.json')) {
    try {
      $idx = Invoke-RestMethod -Uri $idxUrl -TimeoutSec 20 -UseBasicParsing
      $rel = @($idx | Where-Object { $_.lts }) | Select-Object -First 1
      if ($rel -and $rel.version) { $ver = [string]$rel.version; break }
    } catch { }
  }
  if (-not $ver) { $ver = 'v22.12.0' }
  $file = "node-$ver-win-x64.zip"
  $urls = @(
    "https://npmmirror.com/mirrors/node/$ver/$file",
    "https://nodejs.org/dist/$ver/$file",
    "https://mirrors.aliyun.com/nodejs-release/$ver/$file"
  )
  $zip = Join-Path $env:TEMP $file
  $ok = $false
  foreach ($u in $urls) {
    try {
      & curl.exe --ssl-no-revoke -fsSL --connect-timeout 15 -m 900 -o $zip $u
      if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $zip) -and (Get-Item -LiteralPath $zip).Length -gt 10MB) { $ok = $true; break }
    } catch { }
  }
  if (-not $ok) { throw "Node.js 下载失败（$ver）" }
  $tmp = Join-Path $env:TEMP ("node-extract-" + [guid]::NewGuid().ToString('N'))
  Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
  $inner = Get-ChildItem -LiteralPath $tmp -Directory | Select-Object -First 1
  if (-not $inner -or -not (Test-Path -LiteralPath (Join-Path $inner.FullName 'node.exe'))) { throw 'Node.js 压缩包结构异常' }
  $dest = 'C:\Program Files\nodejs'
  New-Item -ItemType Directory -Force -Path $dest | Out-Null
  Copy-Item -Path (Join-Path $inner.FullName '*') -Destination $dest -Recurse -Force
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
  try {
    $mp = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if ($mp -and (@($mp -split ';' | Where-Object { $_.TrimEnd('\') -ieq $dest }).Count -eq 0)) {
      [Environment]::SetEnvironmentVariable('Path', ($mp.TrimEnd(';') + ';' + $dest), 'Machine')
    }
  } catch { }
}
function Find-Proxy {
  # 自动检测本机 mihomo/Sparkle 代理（DSH_OLLAMA_PROXY 可手动指定）；用小请求验证真的能出去
  $cands = New-Object System.Collections.Generic.List[string]
  if ($env:DSH_OLLAMA_PROXY -eq 'none') { return $null }
  if ($env:DSH_OLLAMA_PROXY) { $cands.Add([string]$env:DSH_OLLAMA_PROXY) }
  $hasMihomo = [bool](Get-Process -Name 'mihomo','clash','clash-meta','verge-mihomo','mihomo-party' -ErrorAction SilentlyContinue)
  $ports = if ($hasMihomo) { @(7890, 7891, 7897, 10809, 10808, 1080, 2080) } else { @(7890, 7897, 10809, 1080) }
  foreach ($p in $ports) { $cands.Add("http://127.0.0.1:$p") }
  $seen = @{}
  $probeUrl = 'https://cdn.akaere.online/https://github.com/ollama/ollama/releases/latest/download/OllamaSetup.exe'
  foreach ($c in $cands) {
    $c = ([string]$c).Trim()
    if (-not $c) { continue }
    if ($c -notmatch '^https?://') { $c = 'http://' + $c }
    if ($seen.ContainsKey($c)) { continue }
    $seen[$c] = $true
    $code = ''
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $code = (& curl.exe --ssl-no-revoke -x $c -s -m 10 --connect-timeout 4 -r 0-0 -o NUL -w '%{http_code}' $probeUrl 2>$null | Out-String).Trim() } catch { $code = '' } finally { $ErrorActionPreference = $prevEap }
    if ($code -eq '206' -or $code -eq '200') { return $c }
  }
  return $null
}
function Install-OllamaSetup {
  # 不依赖 winget：自动检测本机 mihomo 代理；32 并发 worker 池 + 96 块动态调度（慢块 30 秒低于 4KB/s 自动中止并重试），
  # cdn.akaere.online 优先，支持 Range 时断点续传 + 总大小校验；失败回退单连接（代理/直连依次）
  $setup = Join-Path $env:TEMP 'OllamaSetup.exe'
  $sources = @(
    'https://cdn.akaere.online/https://github.com/ollama/ollama/releases/latest/download/OllamaSetup.exe',
    'https://ollama.com/download/OllamaSetup.exe',
    'https://github.com/ollama/ollama/releases/latest/download/OllamaSetup.exe',
    'https://gh-proxy.com/https://github.com/ollama/ollama/releases/latest/download/OllamaSetup.exe'
  )
  if (Test-Path -LiteralPath $setup) { Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue }
  $proxy = Find-Proxy
  if ($proxy) { Say "检测到本机代理 $proxy，Ollama 下载走代理（32 并发）..." } else { Say '未检测到可用本机 mihomo 代理，直连下载（32 并发）...' }
  $workers = 32
  $chunks = 96
  $done = $false
  foreach ($src in $sources) {
    if ($done) { break }
    $total = 0
    $hdrs = ''
    $pArgs = @('--ssl-no-revoke', '-s', '-L', '-m', '20', '--connect-timeout', '8', '-r', '0-0', '-D', '-', '-o', 'NUL')
    if ($proxy) { $pArgs = @('-x', $proxy) + $pArgs }
    $pArgs += $src
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $hdrs = (& curl.exe @pArgs 2>$null | Out-String) } catch { $hdrs = '' } finally { $ErrorActionPreference = $prevEap }
    $m = [regex]::Match([string]$hdrs, '(?im)^content-range:\s*bytes\s+0-0/(\d+)')
    if ($m.Success) { $total = [long]$m.Groups[1].Value }
    if ($total -lt 100MB) { continue }
    $hostName = $src -replace '^https?://([^/]+).*$', '$1'
    $via = if ($proxy) { '经代理 ' + $proxy } else { '直连' }
    Say ("下载 OllamaSetup.exe（{0:N0} MB，{1} 并发 / {2} 块动态调度，{3}，源：{4}）..." -f ($total / 1MB), $workers, $chunks, $via, $hostName)
    $partsDir = Join-Path $env:TEMP 'ollama-parts'
    New-Item -ItemType Directory -Force -Path $partsDir | Out-Null
    $len = [long][math]::Floor($total / $chunks)
    $lens = @()
    $pending = New-Object System.Collections.Queue
    $attempts = @{}
    $completeBytes = [long]0
    for ($i = 0; $i -lt $chunks; $i++) {
      $s = [long]$i * $len
      $e = if ($i -eq $chunks - 1) { $total - 1 } else { [long](($i + 1) * $len - 1) }
      $plen = $e - $s + 1
      $lens += $plen
      $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
      if ((Test-Path -LiteralPath $pf) -and ((Get-Item -LiteralPath $pf).Length -eq $plen)) { $completeBytes += $plen; continue }
      $attempts[$i] = 0
      $pending.Enqueue($i)
    }
    $active = @{}
    $failed = $false
    $lastReport = Get-Date
    $lastBytes = $completeBytes
    while ($pending.Count -gt 0 -or $active.Count -gt 0) {
      while ($active.Count -lt $workers -and $pending.Count -gt 0) {
        $i = $pending.Dequeue()
        $s = [long]$i * $len
        $e = if ($i -eq $chunks - 1) { $total - 1 } else { [long](($i + 1) * $len - 1) }
        $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
        if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Force -ErrorAction SilentlyContinue }
        $arg = "--ssl-no-revoke -fsSL --connect-timeout 15 -m 3600 --speed-limit 4096 --speed-time 30 -r $s-$e -o `"$pf`""
        if ($proxy) { $arg += " -x `"$proxy`"" }
        $arg += " `"$src`""
        $p = Start-Process -FilePath 'curl.exe' -ArgumentList $arg -PassThru -WindowStyle Hidden
        $active[$i] = $p
      }
      Start-Sleep -Milliseconds 250
      foreach ($i in @($active.Keys)) {
        $p = $active[$i]
        if (-not $p.HasExited) { continue }
        $active.Remove($i)
        $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
        $okPart = (Test-Path -LiteralPath $pf) -and ((Get-Item -LiteralPath $pf).Length -eq $lens[$i])
        if ($okPart) { $completeBytes += $lens[$i] }
        else {
          $attempts[$i] = [int]$attempts[$i] + 1
          if ($attempts[$i] -lt 4) { $pending.Enqueue($i) } else { $failed = $true }
        }
      }
      if ($failed) { break }
      if (((Get-Date) - $lastReport).TotalSeconds -ge 10) {
        $sum = [long]0
        for ($i = 0; $i -lt $chunks; $i++) {
          $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
          try { $sum += (New-Object System.IO.FileInfo($pf)).Length } catch { }
        }
        $dt = ((Get-Date) - $lastReport).TotalSeconds
        $spd = ($sum - $lastBytes) / 1MB / $dt
        $errs = @($attempts.Keys | Where-Object { $attempts[$_] -gt 0 }).Count
        Say ("  OllamaSetup.exe 已下载 {0:N0}/{1:N0} MB，速度 {2:N1} MB/s，进行中 {3}，待下 {4}，重试块 {5}" -f ($sum / 1MB), ($total / 1MB), $spd, $active.Count, $pending.Count, $errs)
        $lastReport = Get-Date
        $lastBytes = $sum
      }
    }
    if ($failed) {
      Say '  该源分段多次失败，换下一个源...'
      continue
    }
    $allOk = $true
    for ($i = 0; $i -lt $chunks; $i++) {
      $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
      if (-not (Test-Path -LiteralPath $pf)) { $allOk = $false; break }
      if ((Get-Item -LiteralPath $pf).Length -ne $lens[$i]) { $allOk = $false; break }
    }
    if ($allOk) {
      try {
        $out = [IO.File]::Open($setup, [IO.FileMode]::Create, [IO.FileAccess]::Write)
        for ($i = 0; $i -lt $chunks; $i++) {
          $in = [IO.File]::OpenRead((Join-Path $partsDir ("{0:D3}.part" -f $i)))
          try { $in.CopyTo($out) } finally { $in.Close() }
        }
        $out.Close()
        if ((Test-Path -LiteralPath $setup) -and ((Get-Item -LiteralPath $setup).Length -eq $total)) {
          $done = $true
          Remove-Item -LiteralPath $partsDir -Recurse -Force -ErrorAction SilentlyContinue
        }
      } catch { Say "合并分片失败：$($_.Exception.Message)" }
      if (-not $done) { Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue }
    }
  }
  if (-not $done) {
    Say '分段下载失败，改用单连接回退（代理/直连依次尝试）...'
    foreach ($u in $sources) {
      if ($done) { break }
      $tries = @()
      if ($proxy) { $tries += $proxy }
      $tries += ''
      foreach ($px in $tries) {
        if ($done) { break }
        $fArgs = @('--ssl-no-revoke', '-fsSL', '--connect-timeout', '15', '-m', '3600', '-o', $setup)
        if ($px) { $fArgs += @('-x', $px) }
        $fArgs += $u
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { & curl.exe @fArgs 2>$null } catch { } finally { $ErrorActionPreference = $prevEap }
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $setup) -and (Get-Item -LiteralPath $setup).Length -gt 100MB) { $done = $true; break }
        if (Test-Path -LiteralPath $setup) { Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue }
      }
    }
  }
  if (-not $done) { throw 'OllamaSetup.exe 下载失败（CDN/官方源均失败）' }
  Say '运行 Ollama 静默安装（约 1~2 分钟）...'
  $p = Start-Process -FilePath $setup -ArgumentList '/SILENT', '/NORESTART' -PassThru -WindowStyle Hidden
  $null = $p.WaitForExit(1800000)
  Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue
}
if (-not (Find-Node)) {
  Say '安装 Node.js LTS（供 worker-agent 主动拨号守护）...'
  try { Install-NodePortable } catch { Say "Node 直链安装失败：$($_.Exception.Message)" }
  if (-not (Find-Node)) {
    Say '尝试 winget 安装 Node.js LTS...'
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & winget.exe install --id OpenJS.NodeJS.LTS -e --silent --accept-source-agreements --accept-package-agreements 2>$null | Out-Null } catch { } finally { $ErrorActionPreference = $prevEap }
  }
}
$node = Find-Node; if (-not $node) { throw 'Node.js 安装后仍找不到 node.exe' }
if (-not $isImage -and -not (Find-Ollama)) {
  Say '安装官方 Ollama（静默）...'
  try { Install-OllamaSetup } catch { Say "Ollama 直链安装失败：$($_.Exception.Message)" }
  if (-not (Find-Ollama)) {
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & winget.exe install --id Ollama.Ollama -e --silent --accept-source-agreements --accept-package-agreements 2>$null | Out-Null } catch { } finally { $ErrorActionPreference = $prevEap }
  }
  Start-Sleep 3
}
$ollama = if ($isImage) { $null } else { Find-Ollama }
if (-not $isImage -and -not $ollama) { throw 'Ollama 安装后仍找不到 ollama.exe' }
$out = [string]$cfg.outputDir; if (-not $out) { $out = 'C:\dsh-cluster' }
$models = [string]$cfg.ollamaModels; if (-not $models) { $models = Join-Path $out 'ollama-models' }
New-Item -ItemType Directory -Force -Path $models | Out-Null

# 已存在则跳过；否则调用已实测的 32 线程下载器（官方优先 <1MB/s 切镜像）
$dl = Join-Path $PSScriptRoot 'model-downloader.ps1'
$profile = @((Get-Content -Raw -Encoding UTF8 (Join-Path $Root 'models.json') | ConvertFrom-Json).models | Where-Object id -eq $cfg.model)[0]
$main = Join-Path $out $profile.files[0].dest
if (-not (Test-Path -LiteralPath $main) -or (Get-Item -LiteralPath $main).Length -ne [long]$profile.files[0].size) {
  Say "下载模型 $($cfg.model)（32 线程，官方优先，<1MB/s 切镜像）..."
  & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $dl -Model $cfg.model -OutputDir $out -Threads 32 -MinSpeedMBps 1.0
  if ($LASTEXITCODE -ne 0) { throw "模型下载失败，退出码 $LASTEXITCODE" }
}

function Get-RangeFile([string]$Name, [string]$Url, [string]$Dest, [long]$ExpectedSize, [string]$ExpectedSha) {
  # 32 并发 worker 池 + Range 分片：自动检测本机 mihomo 并挂代理；cdn.akaere.online 优先；
  # 断点续传、慢块 30 秒低于 4KB/s 自动中止重试、合并后大小与 SHA-256 校验；失败回退单连接
  $proxy = Find-Proxy
  if ($proxy) { Say "  $Name 走代理 $proxy（32 并发）" } else { Say "  $Name 直连（32 并发）" }
  $sources = @("https://cdn.akaere.online/$Url", $Url, "https://gh-proxy.com/$Url", "https://ghfast.top/$Url")
  $workers = 32
  $chunks = [int][Math]::Max(8, [Math]::Min(48, [Math]::Ceiling($ExpectedSize / 12MB)))
  $partsDir = Join-Path $env:TEMP ("rt-parts-" + $Name)
  $shaWant = ([string]$ExpectedSha).ToLowerInvariant()
  if (Test-Path -LiteralPath $Dest) {
    try {
      if ((Get-Item -LiteralPath $Dest).Length -eq $ExpectedSize -and (Get-FileHash -Algorithm SHA256 -LiteralPath $Dest).Hash.ToLowerInvariant() -eq $shaWant) { return $true }
    } catch { }
    Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue
  }
  $baseLen = [long][math]::Floor($ExpectedSize / $chunks)
  $rem = [int]($ExpectedSize % $chunks)
  $done = $false
  foreach ($src in $sources) {
    if ($done) { break }
    $code = ''
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
      $pa = @('--ssl-no-revoke','-s','-L','-m','20','--connect-timeout','8','-r','0-0','-o','NUL','-w','%{http_code}')
      if ($proxy) { $pa = @('-x',$proxy) + $pa }
      $pa += $src
      $code = (& curl.exe @pa 2>$null | Out-String).Trim()
    } catch { $code = '' } finally { $ErrorActionPreference = $prevEap }
    if ($code -ne '206' -and $code -ne '200') { continue }
    $hostName = $src -replace '^https?://([^/]+).*$', '$1'
    $via = if ($proxy) { '经代理' } else { '直连' }
    Say ("  {0}：{1:N0} MB，{2} 并发 / {3} 块，{4}，源：{5}" -f $Name, ($ExpectedSize / 1MB), $workers, $chunks, $via, $hostName)
    New-Item -ItemType Directory -Force -Path $partsDir | Out-Null
    $lens = @()
    $pending = New-Object System.Collections.Queue
    $attempts = @{}
    $completeBytes = [long]0
    for ($i = 0; $i -lt $chunks; $i++) {
      $plen = $baseLen + $(if ($i -lt $rem) { 1 } else { 0 })
      $lens += $plen
      $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
      if ((Test-Path -LiteralPath $pf) -and ((New-Object System.IO.FileInfo($pf)).Length -eq $plen)) { $completeBytes += $plen; continue }
      $attempts[$i] = 0
      $pending.Enqueue($i)
    }
    $active = @{}
    $failed = $false
    $lastReport = Get-Date
    $lastGot = $completeBytes
    while ($pending.Count -gt 0 -or $active.Count -gt 0) {
      while ($active.Count -lt $workers -and $pending.Count -gt 0) {
        $i = $pending.Dequeue()
        $s = [long]0
        for ($k = 0; $k -lt $i; $k++) { $s += $lens[$k] }
        $e = $s + $lens[$i] - 1
        $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
        if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Force -ErrorAction SilentlyContinue }
        $arg = "--ssl-no-revoke -fsSL --connect-timeout 15 --retry 2 --retry-delay 2 -m 3600 --speed-limit 4096 --speed-time 30 -r $s-$e -o `"$pf`""
        if ($proxy) { $arg += " -x `"$proxy`"" }
        $arg += " `"$src`""
        $active[$i] = Start-Process -FilePath 'curl.exe' -ArgumentList $arg -PassThru -WindowStyle Hidden
      }
      Start-Sleep -Milliseconds 250
      foreach ($i in @($active.Keys)) {
        $p = $active[$i]
        if (-not $p.HasExited) { continue }
        $active.Remove($i)
        $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
        $live = 0; try { $live = (New-Object System.IO.FileInfo($pf)).Length } catch { $live = 0 }
        if ($live -eq $lens[$i]) { $completeBytes += $lens[$i] }
        else {
          $attempts[$i] = [int]$attempts[$i] + 1
          if ($attempts[$i] -lt 4) { $pending.Enqueue($i) } else { $failed = $true }
        }
      }
      if ($failed) { break }
      $now = Get-Date
      if (($now - $lastReport).TotalSeconds -ge 4) {
        $sum = [long]0
        for ($i = 0; $i -lt $chunks; $i++) { $pf = Join-Path $partsDir ("{0:D3}.part" -f $i); try { $sum += (New-Object System.IO.FileInfo($pf)).Length } catch { } }
        $dt = [Math]::Max(0.001, ($now - $lastReport).TotalSeconds)
        $rate = (($sum - $lastGot) / $dt) / 1MB
        $pct = [math]::Round(100.0 * [Math]::Min($sum,$ExpectedSize) / $ExpectedSize,1)
        $errs = @($attempts.Keys | Where-Object { $attempts[$_] -gt 0 }).Count
        Say ("    {0} {1:N1}%  {2:N1} MB/s（{3:N0}/{4:N0} MB，进行中 {5}，待下 {6}，重试块 {7}）" -f $Name, $pct, $rate, ($sum / 1MB), ($ExpectedSize / 1MB), $active.Count, $pending.Count, $errs)
        $lastReport = $now
        $lastGot = $sum
      }
    }
    if ($failed) { Say "  $Name 该源多次失败，换下一个源..."; continue }
    $allOk = $true
    for ($i = 0; $i -lt $chunks; $i++) {
      $pf = Join-Path $partsDir ("{0:D3}.part" -f $i)
      if (-not (Test-Path -LiteralPath $pf)) { $allOk = $false; break }
      if ((New-Object System.IO.FileInfo($pf)).Length -ne $lens[$i]) { $allOk = $false; break }
    }
    if ($allOk) {
      $tmp = $Dest + '.tmp'
      try {
        $out = [IO.File]::Open($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write)
        for ($i = 0; $i -lt $chunks; $i++) {
          $in = [IO.File]::OpenRead((Join-Path $partsDir ("{0:D3}.part" -f $i)))
          try { $in.CopyTo($out, 4194304) } finally { $in.Close() }
        }
        $out.Close()
        $gotSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash.ToLowerInvariant()
        if ($gotSha -eq $shaWant) {
          Move-Item -Force -LiteralPath $tmp -Destination $Dest
          Remove-Item -LiteralPath $partsDir -Recurse -Force -ErrorAction SilentlyContinue
          Say "  $Name 下载并校验完成（$([math]::Round($ExpectedSize/1MB)) MB）"
          $done = $true
        } else { Say "  $Name SHA-256 不匹配（$($gotSha.Substring(0,12))…），删除重来"; Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $partsDir -Recurse -Force -ErrorAction SilentlyContinue }
      } catch { Say "  $Name 合并失败：$($_.Exception.Message)"; Remove-Item -LiteralPath ($Dest + '.tmp') -Force -ErrorAction SilentlyContinue }
    }
  }
  if (-not $done) {
    Say "  $Name 分段失败，改用单连接回退..."
    foreach ($src in $sources) {
      if ($done) { break }
      $tries = @(); if ($proxy) { $tries += $proxy }; $tries += ''
      foreach ($px in $tries) {
        if ($done) { break }
        $fa = @('--ssl-no-revoke','-fsSL','--connect-timeout','15','-m','3600','-o',$Dest)
        if ($px) { $fa += @('-x',$px) }
        $fa += $src
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { & curl.exe @fa 2>$null } catch { } finally { $ErrorActionPreference = $prevEap }
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $Dest) -and (Get-Item -LiteralPath $Dest).Length -eq $ExpectedSize) {
          if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Dest).Hash.ToLowerInvariant() -eq $shaWant) { $done = $true; break }
        }
        Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue
      }
    }
  }
  if (-not $done) { throw "生图运行时下载失败：$Name" }
  return $true
}
if ($isImage) {
  # 生图模型节点：下载 stable-diffusion.cpp CUDA12 运行时（原生 Windows，无需 Ollama）
  $bin = Join-Path $out 'bin'
  if (-not (Test-Path (Join-Path $bin 'sd-cli.exe'))) {
    New-Item -ItemType Directory -Force -Path $bin | Out-Null
    $tag = 'master-1236-da52b0f'
    $assets = @(
      @{ n='sd.zip'; u="https://github.com/leejet/stable-diffusion.cpp/releases/download/$tag/sd-master-da52b0f-bin-win-cuda12-x64.zip"; size=[long]443919262; sha='03a971e4261d65a486e55472d1e9181571f2bb5c98214df60657e5d9776c349a' },
      @{ n='cudart.zip'; u="https://github.com/leejet/stable-diffusion.cpp/releases/download/$tag/cudart-sd-bin-win-cu12-x64.zip"; size=[long]563452046; sha='fe20366827d357c00797eebb58244dddab7fd9a348d70090c3871004c320f38d' }
    )
    foreach ($asset in $assets) {
      $arc = Join-Path $env:TEMP $asset.n
      $okArc = $false
      if (Test-Path -LiteralPath $arc) {
        try { $okArc = ((Get-Item -LiteralPath $arc).Length -eq $asset.size) -and ((Get-FileHash -Algorithm SHA256 -LiteralPath $arc).Hash.ToLowerInvariant() -eq $asset.sha) } catch { $okArc = $false }
      }
      if ($okArc) { Say "$($asset.n) 已存在且校验通过，直接解压" }
      else {
        Say "下载生图运行时 $($asset.n)（$([math]::Round($asset.size / 1MB)) MB）..."
        [void](Get-RangeFile $asset.n $asset.u $arc $asset.size $asset.sha)
      }
      if (Test-Path (Join-Path $env:SystemRoot 'System32\tar.exe')) { & (Join-Path $env:SystemRoot 'System32\tar.exe') -xf $arc -C $bin } else { Expand-Archive -LiteralPath $arc -DestinationPath $bin -Force }
      Remove-Item $arc -Force -ErrorAction SilentlyContinue
    }  }
  $env:IMAGE_MODEL = [string]$cfg.model; $env:IMAGE_DIR = $out; $env:IMAGE_MAX_VRAM = '10'
} else {
# 启动本机 Ollama（仅回环）并导入 GGUF
$env:OLLAMA_MODELS = $models
$env:OLLAMA_HOST = '127.0.0.1:11434'
$env:OLLAMA_KEEP_ALIVE = '-1'
$env:OLLAMA_FLASH_ATTENTION = '1'
$env:OLLAMA_NUM_PARALLEL = '1'
$env:OLLAMA_MAX_LOADED_MODELS = '1'
$env:OLLAMA_KV_CACHE_TYPE = 'q8_0'
$env:OLLAMA_LOAD_TIMEOUT = '30m'
$tcp = New-Object Net.Sockets.TcpClient
$up = $false
try { $iar = $tcp.BeginConnect('127.0.0.1', 11434, $null, $null); $up = $iar.AsyncWaitHandle.WaitOne(500) -and $tcp.Connected } catch {} finally { $tcp.Dispose() }
if (-not $up) { Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden | Out-Null; Start-Sleep 3 }
$mf = Join-Path $env:TEMP ("dsh-worker-{0}.Modelfile" -f $cfg.model)
$lines = @()
foreach ($f in $profile.files) { $lines += ('FROM "' + (Join-Path $out ($f.dest -replace '/', '\')) + '"') }
$lines += @('PARAMETER num_ctx 65536', 'PARAMETER num_thread 32', 'PARAMETER num_batch 512', 'PARAMETER temperature 0.7')
[IO.File]::WriteAllText($mf, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
Say "导入 Ollama 模型标签 $($cfg.model)..."
& $ollama create $cfg.model -f $mf
Remove-Item $mf -Force -ErrorAction SilentlyContinue
# 安装完成立即预热到 GPU/显存并永久驻留（随后开机守护也会再次确保预热）。
try {
  $warmBody = @{ model = [string]$cfg.model; messages = @(@{ role = 'user'; content = 'hi' }); stream = $false; think = $false; keep_alive = -1; options = @{ num_predict = 1; num_ctx = 65536; num_batch = 512; num_thread = 32 } } | ConvertTo-Json -Depth 8 -Compress
  $t0 = Get-Date
  $warm = Invoke-RestMethod -Method Post -Uri 'http://127.0.0.1:11434/api/chat' -ContentType 'application/json' -Body $warmBody -TimeoutSec 300
  Say ("模型预热完成并常驻显存：{0}，耗时 {1:N1}s" -f $cfg.model, ((Get-Date) - $t0).TotalSeconds)
} catch { Say "预热失败，Agent 启动后会继续重试：$($_.Exception.Message)" }
}

$agentScript = Join-Path $Root 'worker-agent.mjs'
$state = Join-Path $out 'run'; New-Item -ItemType Directory -Force -Path $state | Out-Null
$env:CENTER_URL = [string]$cfg.centerUrl; $env:AGENT_TOKEN = [string]$cfg.agentToken; $env:NODE_NAME = [string]$cfg.nodeName; $env:OLLAMA_URL = 'http://127.0.0.1:11434'
$env:AGENT_NODE = $node; $env:AGENT_SCRIPT = $agentScript
$taskName = 'dsh-worker-agent'
$supervisor = Join-Path $Root 'scripts\worker-supervisor.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"{0}`" -ConfigFile `"{1}`" -Root `"{2}`"" -f $supervisor, $ConfigFile, $Root) -WorkingDirectory $Root
$triggers = @((New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"), (New-ScheduledTaskTrigger -AtStartup))
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
Say "完成：$($cfg.model) 已部署并预热常驻；Agent [$($cfg.nodeName)] 正在主动连接 $($cfg.centerUrl)（断开自动重连，开机自启）。"
Say '网关管理员面板 /panel/nodes 会自动出现这台机子；无需在网关配置任何入站地址。'
