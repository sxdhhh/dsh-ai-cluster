#requires -Version 5.1
<#
DSH AI Cluster · Basalt-Ada 节点部署（RTX 40 系 / Ada sm_89 原生，Qwen4-35B-A3B Uncensored STQ 3.000bpw-16GB）
- 引擎：Basalt-Ada（KurrynDev13/Basalt-Ada，fork 自 Basalt，提供 sm_89 RTX 40xx CUDA 内核；官方 Basalt 只支持 Blackwell/RTX 50）
- 权重包：svpak/Qwen4-35B-A3B-Uncensored-STQ-12GB-16GB-Basalt 的 16GB 档
          Qwen4-35B-A3B-Uncensored-STQ-3.000bpw-16GB.basalt（26.55 GiB，无审查 base=benthecarman/Qwen4-35B-A3B-uncensored）
- 启动参数取自 svpak 模型卡 16GB 档示例（--kv int8 --ple-io direct --vision dynamic --ram-reserve-mib 4096 --vram-reserve-mib 300）
- 产物：C:\dsh-cluster\basalt-ada\（引擎）、C:\dsh-cluster\models\（权重包）、serve-basalt.cmd（启动器）、basalt-config.json
- 运行期由 worker-supervisor.ps1 的 basalt 分支守护，worker-agent 以 --models qwen4-35b-a3b 上报中心
#>
param(
  [string]$CenterUrl = '',
  [string]$AgentToken = '',
  [string]$NodeName = '',
  [string]$OutputDir = '',
  [string]$ConfigFile = '',
  [string]$Pack = 'Qwen4-35B-A3B-Uncensored-STQ-3.000bpw-16GB.basalt',
  [string]$PackRepo = 'svpak/Qwen4-35B-A3B-Uncensored-STQ-12GB-16GB-Basalt',
  [long]$PackSize = 28512196042,
  [string]$PackSha = '62982666a231163aa939e506be84ed9ab99388f370890ea9cf5877cf489d4482',
  [string]$ModelAlias = 'qwen4-35b-a3b',
  [string]$EngineRepo = 'KurrynDev13/Basalt-Ada',
  [string]$EngineTag = 'v0.12.0-ada.3',
  [string]$EngineAsset = 'basalt-v0.12.0-ada.3-windows-x64.zip',
  [int]$Port = 8080,
  [int]$MaxContext = 131072,
  [string]$Kv = 'int8',
  [switch]$AllowNonAda
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
if (-not $ConfigFile) { $ConfigFile = Join-Path $Root 'worker-config.json' }
if (-not $OutputDir) { $OutputDir = 'C:\dsh-cluster' }
function Say([string]$m) { Write-Host ("[{0}] {1}" -f (Get-Date -Format HH:mm:ss), $m) -ForegroundColor Cyan }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw '请用管理员运行 worker-basalt.bat' }

# ---------- 配置 ----------
$cfg = $null
if (Test-Path -LiteralPath $ConfigFile) { try { $cfg = [IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $cfg = $null } }
if (-not $cfg) { $cfg = [pscustomobject]@{} }
foreach ($prop in @('centerUrl','agentToken','nodeName','outputDir','mode','model','basaltPort','basaltMaxContext','basaltKv','basaltPack','llmModel','imageModel')) {
  if (-not ($cfg.PSObject.Properties | Where-Object { $_.Name -eq $prop })) {
    $cfg | Add-Member -NotePropertyName $prop -NotePropertyValue ''
  }
}
if (-not $cfg.nodeName) { $cfg.nodeName = $env:COMPUTERNAME }
if (-not $cfg.outputDir) { $cfg.outputDir = $OutputDir }

# 直接赋值（PS 5.1 对已有属性用 Add-Member -Force 不会覆盖旧值，导致旧配置中的空 centerUrl 覆盖 BAT 参数）
if ($CenterUrl) { $cfg.centerUrl = $CenterUrl }
if ($AgentToken) { $cfg.agentToken = $AgentToken }
if ($NodeName) { $cfg.nodeName = $NodeName }
if ($OutputDir) { $cfg.outputDir = $OutputDir }
$cfg.mode = 'basalt'
$cfg.model = $ModelAlias
$cfg.basaltPort = $Port
$cfg.basaltMaxContext = $MaxContext
$cfg.basaltKv = $Kv
$cfg.basaltPack = $Pack
if (-not $cfg.centerUrl) { throw '缺少中心地址：-CenterUrl https://ssh.sxdshh.kdns.fr' }
if (-not $cfg.nodeName) { $cfg.nodeName = $env:COMPUTERNAME }
if (-not $cfg.agentToken) { throw '缺少 agentToken：面板生成的 BAT 自带 -AgentToken' }
$out = [string]$cfg.outputDir; if (-not $out) { $out = $OutputDir }
$cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ConfigFile -Encoding UTF8
try {
  $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  & icacls.exe $ConfigFile /inheritance:r /grant:r "*${sid}:F" '*S-1-5-18:F' '*S-1-5-32-544:F' /Q | Out-Null
} catch { }
Say "Basalt-Ada 部署：中心 $($cfg.centerUrl)，节点 $($cfg.nodeName)，模型 alias=$ModelAlias，包 $Pack，输出 $out"

# ---------- 公用函数（AST 精确取 worker-oneclick.ps1 的函数体） ----------
$oneclick = Join-Path $PSScriptRoot 'worker-oneclick.ps1'
$ocText = [IO.File]::ReadAllText($oneclick, [Text.Encoding]::UTF8)
$fnNames = 'Find-Proxy', 'Find-Node', 'Install-NodePortable'
$ast = $null; $astErr = $null
try { $ast = [System.Management.Automation.Language.Parser]::ParseInput($ocText, [ref]$null, [ref]$astErr) } catch { $ast = $null }
foreach ($name2 in $fnNames) {
  if (-not $ast) { throw '无法解析 worker-oneclick.ps1' }
  $fnAst = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name2 }, $true) | Select-Object -First 1
  if (-not $fnAst) { throw "worker-oneclick.ps1 缺少函数 $name2" }
  Invoke-Expression $ocText.Substring($fnAst.Extent.StartOffset, $fnAst.Extent.EndOffset - $fnAst.Extent.StartOffset)
  if (-not (Get-Command $name2 -ErrorAction SilentlyContinue)) { throw "函数 $name2 未能加载" }
}
Say "公用函数已加载：$($fnNames -join ', ')"

# ---------- GPU 检查（需要 NVIDIA RTX 40 系 / Ada sm_89；官方 Basalt 要 Blackwell，这里用 Basalt-Ada） ----------
$gpuName = ''
try { $gpuName = (& nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>$null | Select-Object -First 1) } catch { $gpuName = '' }
if ($gpuName) { Say "GPU：$gpuName" } else { Say '未检测到 nvidia-smi（没有 NVIDIA 显卡或驱动未装）' }
if (-not $AllowNonAda) {
  if (-not $gpuName) { throw '没检测到 NVIDIA GPU（Basalt-Ada 需要 RTX 40 系 Ada 显卡）' }
  if ($gpuName -match 'RTX 30|RTX 20|GTX|RTX A|Tesla|Quadro') { throw "Basalt-Ada 只支持 RTX 40 系（Ada sm_89），检测到：$gpuName。RTX 30 系请用 Basalt-Ampere，RTX 50 系请用官方 Basalt。" }
}
$freeGB = 0.0
try { $sys = Get-CimInstance Win32_OperatingSystem; $freeGB = [math]::Round($sys.FreePhysicalMemory / 1MB, 1) } catch { }
Say "系统可用内存：$freeGB GB（16GB 档包建议 ≥ 32GB 总内存，运行时 --ram-reserve-mib 4096）"

# ---------- Node ----------
$node = Find-Node
if (-not $node) { Say '安装 Node.js LTS（npmmirror zip → C:\Program Files\nodejs）...'; Install-NodePortable; $node = Find-Node }
if (-not $node) { throw 'Node.js 安装后仍找不到 node.exe' }
Say "Node：$node"
$env:AGENT_NODE = $node

# ---------- 下载工具（curl 带 --ssl-no-revoke；有本机代理就走代理） ----------
$proxy = $null
try { $proxy = Find-Proxy } catch { $proxy = $null }
if ($proxy) { Say "检测到本机代理：$proxy（下载走代理）" } else { Say '未检测到本机代理：直连下载' }
function Invoke-Download([string]$Url, [string]$Dest, [long]$MinBytes = 1000000, [long]$ExpectedSize = 0) {
  if (Test-Path -LiteralPath $Dest) {
    $len = (Get-Item -LiteralPath $Dest).Length
    if ($ExpectedSize -gt 0 -and $len -ne $ExpectedSize) { Say "已存在但大小不符：$Dest（$len ≠ $ExpectedSize），删除重下"; Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue }
    elseif ($len -ge $MinBytes) { Say "已存在：$Dest（$([math]::Round($len/1MB)) MB），跳过"; return $true }
    else { Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue }
  }
  $ua = @('--ssl-no-revoke', '-fLsS', '-L', '--connect-timeout', '20', '-m', '7200', '-o', $Dest)
  if ($proxy) { $ua = @('-x', $proxy) + $ua }
  $ua += $Url
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { & curl.exe @ua 2>$null } catch { } finally { $ErrorActionPreference = $prevEap }
  if (-not (Test-Path -LiteralPath $Dest)) { return $false }
  $len = (Get-Item -LiteralPath $Dest).Length
  if ($ExpectedSize -gt 0 -and $len -ne $ExpectedSize) { Say "下载大小不符：$len ≠ $ExpectedSize"; Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue; return $false }
  return ($LASTEXITCODE -eq 0 -and $len -ge $MinBytes)
}

# ---------- 1) Basalt-Ada 引擎（RTX 40 系 sm_89 内核） ----------
$engDir = Join-Path $out 'basalt-ada'
$engZip = Join-Path $env:TEMP $EngineAsset
$engExpectedSize = 73382463
$engCandidates = @(
  "http://8.163.55.49:8808/frp/$EngineAsset",
  ("$CenterUrl/worker/$EngineAsset"),
  "https://github.com/$EngineRepo/releases/download/$EngineTag/$EngineAsset"
)
Say "下载 Basalt-Ada 引擎 $EngineTag（$EngineAsset，阿里云高速 → 中心 → GitHub）..."
$engOk = $false
foreach ($u in $engCandidates) {
  if (Invoke-Download $u $engZip 10000000 $engExpectedSize) { $engOk = $true; break }
}
if (-not $engOk) { throw "Basalt-Ada 引擎下载失败（$EngineRepo $EngineTag $EngineAsset）" }
# 先停掉可能占用 basalt.exe 的守护任务与进程，否则目录删不掉、解压会写进旧目录
try { Stop-ScheduledTask -TaskName 'dsh-worker-agent' -ErrorAction SilentlyContinue } catch { }
Get-Process basalt -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 500
Remove-Item -LiteralPath $engDir -Recurse -Force -ErrorAction SilentlyContinue
Get-ChildItem -LiteralPath $out -Directory -Filter 'basalt-*-windows-x64' -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
if (Test-Path -LiteralPath $engDir) { throw "无法清理旧引擎目录 $engDir（被占用？请关闭 basalt.exe 后重试）" }
if (Test-Path (Join-Path $env:SystemRoot 'System32\tar.exe')) { & (Join-Path $env:SystemRoot 'System32\tar.exe') -xf $engZip -C $out } else { Expand-Archive -LiteralPath $engZip -DestinationPath $out -Force }
# 按 pyproject.toml 找解压出来的引擎目录（不假设目录名）
$pyproj = Get-ChildItem -LiteralPath $out -Recurse -Filter 'pyproject.toml' -ErrorAction SilentlyContinue | Where-Object { $_.Directory.Name -like 'basalt-*-windows-x64' } | Select-Object -First 1
if (-not $pyproj) { throw "引擎 zip 解压失败：$out 下找不到 basalt-*-windows-x64\pyproject.toml（zip 大小 $((Get-Item -LiteralPath $engZip).Length)）" }
$srcRoot = $pyproj.Directory.FullName
if ($srcRoot -ne $engDir) {
  try { Move-Item -LiteralPath $srcRoot -Destination $engDir -Force -ErrorAction Stop } catch { Say "移动引擎目录失败：$($_.Exception.Message)" }
}
if (-not (Test-Path -LiteralPath (Join-Path $engDir 'pyproject.toml'))) { $engDir = $srcRoot; Say "改用解压目录作为引擎目录：$engDir" }
Remove-Item $engZip -Force -ErrorAction SilentlyContinue
$basaltExe = Get-ChildItem -LiteralPath $engDir -Recurse -Filter 'basalt.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
if (-not $basaltExe) { throw "解压后找不到 basalt.exe（$engDir）" }
$engineRoot = $engDir
Say "Basalt-Ada 引擎：$basaltExe"
Say "引擎根目录：$engineRoot（pyproject.toml=$([bool](Test-Path -LiteralPath (Join-Path $engineRoot 'pyproject.toml')))）"
try { $ver = (& $basaltExe --version 2>$null | Select-Object -First 1); if ($ver) { Say "版本：$ver" } } catch { }
# ---------- 2) 运行依赖：uv + uv sync + cuBLAS 13 DLL ----------
$uv = (Get-Command uv.exe -ErrorAction SilentlyContinue).Source
if (-not $uv) { $c = Join-Path $env:LOCALAPPDATA 'Programs\uv\uv.exe'; if (Test-Path -LiteralPath $c) { $uv = $c } }
if (-not $uv) { $c = Join-Path $env:USERPROFILE '.local\bin\uv.exe'; if (Test-Path -LiteralPath $c) { $uv = $c } }
if (-not $uv) { $c = Join-Path $out 'uv\uv.exe'; if (Test-Path -LiteralPath $c) { $uv = $c } }
if (-not $uv) {
  Say '安装 uv（阿里云 8808 → 中心 → winget/官方脚本）...'
  $uvZip = Join-Path $env:TEMP 'uv-x86_64-pc-windows-msvc.zip'
  $uvUrls = @(
    'http://8.163.55.49:8808/frp/uv-x86_64-pc-windows-msvc.zip',
    "$CenterUrl/worker/uv-x86_64-pc-windows-msvc.zip",
    'https://github.com/astral-sh/uv/releases/download/0.14.0/uv-x86_64-pc-windows-msvc.zip'
  )
  $gotUv = $false
  foreach ($u in $uvUrls) { if (Invoke-Download $u $uvZip 10000000) { $gotUv = $true; break } }
  if ($gotUv) {
    $uvDir = Join-Path $out 'uv'
    if (Test-Path -LiteralPath $uvDir) { Remove-Item -LiteralPath $uvDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Force -Path $uvDir | Out-Null
    if (Test-Path (Join-Path $env:SystemRoot 'System32\tar.exe')) { & (Join-Path $env:SystemRoot 'System32\tar.exe') -xf $uvZip -C $uvDir } else { Expand-Archive -LiteralPath $uvZip -DestinationPath $uvDir -Force }
    $uv = Get-ChildItem -LiteralPath $uvDir -Recurse -Filter 'uv.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
    Remove-Item $uvZip -Force -ErrorAction SilentlyContinue
  }
  if (-not $uv) {
    try { & winget install --id astral-sh.uv -e --accept-source-agreements --accept-package-agreements --silent 2>$null | Out-Null } catch { }
    $uv = (Get-Command uv.exe -ErrorAction SilentlyContinue).Source
    if (-not $uv) { try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "irm https://astral.sh/uv/install.ps1 | iex" 2>$null | Out-Null } catch { } }
    $uv = (Get-Command uv.exe -ErrorAction SilentlyContinue).Source
    if (-not $uv) { $c = Join-Path $env:LOCALAPPDATA 'Programs\uv\uv.exe'; if (Test-Path -LiteralPath $c) { $uv = $c } }
  }
}
if (-not $uv) { throw 'uv 安装失败（阿里云/中心/GitHub/winget 都不通），Basalt 引擎无法创建运行环境' }
Say "uv：$uv"
if (Test-Path -LiteralPath (Join-Path $engineRoot 'pyproject.toml')) {
  $env:UV_DEFAULT_INDEX = 'https://mirrors.aliyun.com/pypi/simple/'
  $env:UV_INDEX_URL = 'https://mirrors.aliyun.com/pypi/simple/'
  $env:UV_PYTHON_INSTALL_MIRROR = 'https://registry.npmmirror.com/-/binary/python-build-standalone/'
  Say "uv sync（$engineRoot，pyproject=$(Test-Path -LiteralPath (Join-Path $engineRoot 'pyproject.toml'))，索引 mirrors.aliyun.com + npmmirror Python）..."
  Push-Location $engineRoot
  $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try {
    $uvOut = (& $uv sync 2>&1 | Out-String)
    $uvCode = $LASTEXITCODE
    New-Item -ItemType Directory -Force -Path (Join-Path $out 'logs') | Out-Null
    [IO.File]::WriteAllText((Join-Path $out 'logs\uv-sync.log'), $uvOut, (New-Object Text.UTF8Encoding($false)))
    ($uvOut -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 10) | ForEach-Object { Say "  uv: $($_.Trim())" }
  } catch { $uvCode = 1; Say "uv sync 异常：$($_.Exception.Message)" } finally { $ErrorActionPreference = $prevEap; Pop-Location }
  Say "uv sync 退出码 $uvCode"
  if ($uvCode -ne 0) { Say '警告：uv sync 失败，详情见 logs\uv-sync.log' }
} else { Say '警告：引擎目录无 pyproject.toml，跳过 uv sync' }

# cuBLAS 13 DLL：从阿里云 8808 下载官方 redist 的 cublas64_13.dll + cublasLt64_13.dll 放到 basalt.exe 旁
$binDir = Split-Path -Parent $basaltExe
foreach ($dll in @(@('cublas64_13.dll', 51776624L), @('cublasLt64_13.dll', 478140016L))) {
  $dllName = $dll[0]; $dllSize = $dll[1]
  $dst = Join-Path $binDir $dllName
  if (Test-Path -LiteralPath $dst) { Say "cuBLAS DLL 已存在：$dllName"; continue }
  $urlsDll = @(
    "http://8.163.55.49:8808/frp/$dllName",
    "$CenterUrl/worker/$dllName"
  )
  $okDll = $false
  foreach ($u in $urlsDll) { if (Invoke-Download $u $dst 10000000 $dllSize) { $okDll = $true; break } }
  if ($okDll) { Say "cuBLAS DLL 就绪：$dllName ($([math]::Round((Get-Item -LiteralPath $dst).Length/1MB)) MB)" } else { Say "警告：$dllName 下载失败；doctor 会提示缺 cuBLAS 13 DLL" }
}
$cublasDir = $binDir
if ($cublasDir -and (Test-Path -LiteralPath $cublasDir)) { [IO.File]::WriteAllText((Join-Path $out 'cublas-path.txt'), $cublasDir, (New-Object Text.UTF8Encoding($false))) }
New-Item -ItemType Directory -Force -Path (Join-Path $out 'logs') | Out-Null
# 引擎自检（stderr 不再被 $ErrorActionPreference=Stop 当异常）
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
try {
  $docOut = (& $basaltExe doctor 2>&1 | Out-String)
  [IO.File]::WriteAllText((Join-Path $out 'logs\basalt-doctor.log'), $docOut, (New-Object Text.UTF8Encoding($false)))
  ($docOut -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 12) | ForEach-Object { Say "  doctor: $($_.Trim())" }
} catch { Say "basalt doctor 运行失败：$($_.Exception.Message)" } finally { $ErrorActionPreference = $prevEap }
# ---------- 3) 无审查 STQ 权重包（26.55 GiB，断点续传 + 大小/SHA 校验） ----------
if (-not $PackSize -or $PackSize -le 0) { $PackSize = 28512196042 }
$modelsDir = Join-Path $out 'models'
New-Item -ItemType Directory -Force -Path $modelsDir | Out-Null
$packPath = Join-Path $modelsDir $Pack
Say "下载权重包 $Pack（$([math]::Round($PackSize/1GB,2)) GB，断点续传）..."
if (-not (Test-Path -LiteralPath $packPath) -or (Get-Item -LiteralPath $packPath).Length -ne $PackSize) {
  $packUrls = @(
    "https://hf-mirror.com/$PackRepo/resolve/main/$Pack",
    "https://huggingface.co/$PackRepo/resolve/main/$Pack"
  )
  $okPack = $false
  foreach ($u in $packUrls) {
    for ($attempt = 1; $attempt -le 3 -and -not $okPack; $attempt++) {
      $ua = @('--ssl-no-revoke', '-C', '-', '-fLsS', '-L', '--connect-timeout', '20', '-m', '10800', '--retry', '3', '--retry-delay', '3', '-o', $packPath)
      if ($proxy) { $ua = @('-x', $proxy) + $ua }
      $ua += $u
      Say "  [$attempt] $u"
      $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
      try { & curl.exe @ua 2>$null } catch { } finally { $ErrorActionPreference = $prevEap }
      if ((Test-Path -LiteralPath $packPath) -and (Get-Item -LiteralPath $packPath).Length -eq $PackSize) { $okPack = $true; break }
    }
    if ($okPack) { break }
  }
  if (-not $okPack) { throw "权重包下载失败：$Pack" }
}
$gotLen = (Get-Item -LiteralPath $packPath).Length
if ($gotLen -ne $PackSize) { throw "权重包大小不对：$gotLen vs $PackSize" }
Say '权重包大小正确。'
if ($PackSha) {
  Say '校验 SHA-256（26.5 GB，约 1-2 分钟）...'
  $gotSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $packPath).Hash.ToLowerInvariant()
  if ($gotSha -ne $PackSha.ToLowerInvariant()) { throw "SHA-256 校验失败：期望 $PackSha，实际 $gotSha" }
  Say 'SHA-256 校验通过。'
}

# ---------- 4) 启动器（参数来自 svpak 模型卡 16GB 档） ----------
# --drafter dflash2：vfork 的 Basalt-Ada 若没有 dflash2 内核则回退不加（由用户设置 $DrafterFlag 控制）
$drafter = ''
try {
  $helpOut = (& $basaltExe serve --help 2>$null | Out-String)
  if ($helpOut -match 'dflash2') { $drafter = 'dflash2' }
} catch { }
Say ("drafter 支持检测：$(if ($drafter) { 'dflash2（已启用）' } else { '未检测到 dflash2，使用默认（不加 --drafter）' })")
$launcher = Join-Path $out 'serve-basalt.cmd'
$launcherText = @'
@echo off
setlocal
chcp 65001 >nul
set "ENGINE=__ENGINE__"
set "PACK=__PACK__"
taskkill /F /IM basalt.exe >nul 2>&1
ping -n 3 127.0.0.1 >nul
cd /d "%ENGINE%"
if not exist "%PACK%" ( echo [ERROR] pack missing: "%PACK%" & exit /b 1 )
if exist "%~dp0cublas-path.txt" for /f "usebackq delims=" %%P in ("%~dp0cublas-path.txt") do set "PATH=%%P;%PATH%"
bin\basalt.exe serve "%PACK%" --gpu 0 --kv __KV__ --max-context __CTX__ --max-running 1 --ple-io direct --vision dynamic __DRAFTER__ --ram-reserve-mib 4096 --vram-reserve-mib 300 --port __PORT__ --alias __ALIAS__ >> "%~dp0basalt-serve.log" 2>&1
echo [%date% %time%] basalt exited code=%ERRORLEVEL% >> "%~dp0basalt-serve.log"
'@
$launcherText = $launcherText.Replace('__ENGINE__', $engineRoot).Replace('__PACK__', $packPath).Replace('__KV__', $Kv).Replace('__CTX__', [string]$MaxContext).Replace('__PORT__', [string]$Port).Replace('__ALIAS__', $ModelAlias).Replace('__DRAFTER__', $(if ($drafter) { '--drafter ' + $drafter } else { '' }))
[IO.File]::WriteAllText($launcher, ($launcherText -replace "`r`n", "`n" -replace "`n", "`r`n"), (New-Object Text.UTF8Encoding($false)))

Say "启动器：$launcher"
$basaltConfig = [ordered]@{
  engine = 'Basalt-Ada'; engineRepo = $EngineRepo; engineTag = $EngineTag
  engineDir = $engineRoot; basaltExe = $basaltExe; pack = $packPath; packRepo = $PackRepo; packSize = $PackSize; packSha = $PackSha
  modelAlias = $ModelAlias; port = $Port; maxContext = $MaxContext; kv = $Kv
  pleIo = 'direct'; drafter = ''; vision = 'dynamic'; ramReserveMib = 4096; vramReserveMib = 300
  openaiBase = "http://127.0.0.1:$Port/v1"
} | ConvertTo-Json -Depth 4
[IO.File]::WriteAllText((Join-Path $out 'basalt-config.json'), $basaltConfig, (New-Object Text.UTF8Encoding($false)))

# ---------- 5) 计划任务：worker-supervisor（basalt 模式） ----------
$state = Join-Path $out 'run'; New-Item -ItemType Directory -Force -Path $state | Out-Null
$env:CENTER_URL = [string]$cfg.centerUrl; $env:AGENT_TOKEN = [string]$cfg.agentToken; $env:NODE_NAME = [string]$cfg.nodeName
$taskName = 'dsh-worker-agent'
$supervisor = Join-Path $Root 'scripts\worker-supervisor.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"{0}`" -ConfigFile `"{1}`" -Root `"{2}`"" -f $supervisor, $ConfigFile, $Root) -WorkingDirectory $Root
$triggers = @((New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"), (New-ScheduledTaskTrigger -AtStartup))
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
Say "完成：Basalt-Ada 节点 [$($cfg.nodeName)] 已部署，模型 $ModelAlias（$Pack）；服务 http://127.0.0.1:$Port/v1，Agent 连接 $($cfg.centerUrl)。"
Say '首次加载约 40-50 秒；/panel/nodes 会出现该节点（模型 qwen4-35b-a3b）。'
