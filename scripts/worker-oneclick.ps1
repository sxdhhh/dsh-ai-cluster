#requires -Version 5.1
# Windows RTX3060 worker 一键部署：自动装 Ollama/Node、32线程下载并导入模型、注册开机守护 Agent。
# 用法：把 worker-config.example.json 复制为 worker-config.json 填 agentToken/nodeName/model，双击 worker-oneclick.bat。
[CmdletBinding()]
param([string]$ConfigFile = '')
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
if (-not $ConfigFile) { $ConfigFile = Join-Path $Root 'worker-config.json' }
if (-not (Test-Path -LiteralPath $ConfigFile)) { throw "缺少 $ConfigFile；先复制 worker-config.example.json 填写 agentToken、nodeName、model" }
$cfg = [IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
if (-not $cfg.agentToken -or $cfg.agentToken -match '^<') { throw 'worker-config.json 的 agentToken 为空或仍是占位符' }
if ($cfg.model -match 'image') { throw '反向 Agent 当前承载 Ollama LLM（qwen3.5-9b-heretic / qwen3-vl-8b-abliterated）；生图模型由本机 dsh-public 生图栈负责。' }
$id = Split-Path -Parent $MyInvocation.MyCommand.Path
function Say([string]$m) { Write-Host "[$(Get-Date -Format HH:mm:ss)] $m" -ForegroundColor Cyan }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw '请用管理员运行 worker-oneclick.bat' }

function Find-Node {
  foreach ($p in @('C:\Program Files\nodejs\node.exe', $env:DSH_PUBLIC_NODE, (Get-Command node.exe -ErrorAction SilentlyContinue).Source)) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  return $null
}
function Find-Ollama { $p = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'; if (Test-Path -LiteralPath $p) { return $p }; return $null }
if (-not (Find-Node)) {
  Say '安装 Node.js LTS（供 worker-agent 主动拨号守护）...'
  & winget.exe install --id OpenJS.NodeJS.LTS -e --silent --accept-source-agreements --accept-package-agreements
}
$node = Find-Node; if (-not $node) { throw 'Node.js 安装后仍找不到 node.exe' }
if (-not (Find-Ollama)) {
  Say '安装官方 Ollama（静默）...'
  & winget.exe install --id Ollama.Ollama -e --silent --accept-source-agreements --accept-package-agreements
  Start-Sleep 3
}
$ollama = Find-Ollama; if (-not $ollama) { throw 'Ollama 安装后仍找不到 ollama.exe' }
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

# 启动本机 Ollama（仅回环）并导入 GGUF
$env:OLLAMA_MODELS = $models
$env:OLLAMA_HOST = '127.0.0.1:11434'
$env:OLLAMA_KEEP_ALIVE = '5m'
$env:OLLAMA_FLASH_ATTENTION = '1'
$env:OLLAMA_NUM_PARALLEL = '4'
$env:OLLAMA_MAX_LOADED_MODELS = '1'
$tcp = New-Object Net.Sockets.TcpClient
$up = $false
try { $iar = $tcp.BeginConnect('127.0.0.1', 11434, $null, $null); $up = $iar.AsyncWaitHandle.WaitOne(500) -and $tcp.Connected } catch {} finally { $tcp.Dispose() }
if (-not $up) { Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden | Out-Null; Start-Sleep 3 }
$mf = Join-Path $env:TEMP ("dsh-worker-{0}.Modelfile" -f $cfg.model)
$lines = @()
foreach ($f in $profile.files) { $lines += ('FROM "' + (Join-Path $out ($f.dest -replace '/', '\')) + '"') }
$lines += @('PARAMETER num_ctx 32768', 'PARAMETER num_thread 32', 'PARAMETER temperature 0.7')
[IO.File]::WriteAllText($mf, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
Say "导入 Ollama 模型标签 $($cfg.model)..."
& $ollama create $cfg.model -f $mf
Remove-Item $mf -Force -ErrorAction SilentlyContinue

$agentScript = Join-Path $Root 'worker-agent.mjs'
$state = Join-Path $out 'run'; New-Item -ItemType Directory -Force -Path $state | Out-Null
$env:CENTER_URL = [string]$cfg.centerUrl; $env:AGENT_TOKEN = [string]$cfg.agentToken; $env:NODE_NAME = [string]$cfg.nodeName; $env:OLLAMA_URL = 'http://127.0.0.1:11434'
$env:AGENT_NODE = $node; $env:AGENT_SCRIPT = $agentScript
$taskName = 'dsh-worker-agent'
$cmd = "`$env:CENTER_URL='" + $env:CENTER_URL + "';`$env:AGENT_TOKEN='" + $env:AGENT_TOKEN + "';`$env:NODE_NAME='" + $env:NODE_NAME + "';`$env:OLLAMA_URL='http://127.0.0.1:11434';while(`$true){ & '" + $node + "' '" + $agentScript + "'; Start-Sleep -Seconds 3 }"
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand $encoded" -WorkingDirectory $Root
$trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
Say "完成：Ollama 已导入 $($cfg.model)，Agent [$($cfg.nodeName)] 正在主动连接 $($cfg.centerUrl)（断开自动重连，登录自启）。"
Say '网关管理员面板 /panel/nodes 会自动出现这台机子；无需在网关配置任何入站地址。'
