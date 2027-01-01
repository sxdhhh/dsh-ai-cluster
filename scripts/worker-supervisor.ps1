# Worker 开机守护：读取 worker-config.json（一键脚本自动生成，含令牌仅当前管理员可读）。
# LLM 节点：确保 Ollama 常驻监听、启动即加载模型并 keep_alive=-1 预热，再守护 Agent。
# 图片节点：交给 worker-agent 常驻 sd-server（DiT/VAE 权重驻留专用显存）并预热，再守护 Agent。
# 断线/崩溃 3 秒重启；不修改任何配置、无需人工操作。
param([string]$ConfigFile, [string]$Root)
$ErrorActionPreference = 'Continue'
$cfg = [IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
$out = [string]$cfg.outputDir; if (-not $out) { $out = 'C:\dsh-cluster' }
$agent = Join-Path $Root 'worker-agent.mjs'
$node = @('C:\Program Files\nodejs\node.exe', $env:DSH_PUBLIC_NODE, (Get-Command node.exe -ErrorAction SilentlyContinue).Source) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if (-not $node) { exit 2 }
$env:CENTER_URL = [string]$cfg.centerUrl; $env:AGENT_TOKEN = [string]$cfg.agentToken; $env:NODE_NAME = [string]$cfg.nodeName
$isImage = [bool]([string]$cfg.model -match '^qwen-image-')
$logDir = Join-Path $out 'logs'; New-Item -ItemType Directory -Force -Path $logDir | Out-Null
function Log([string]$m) { Add-Content -LiteralPath (Join-Path $logDir 'worker-supervisor.log') -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8 }
# ===== basalt 模式（Qwen4-35B-A3B STQ-Basalt，RTX 40 系 Basalt-Ada 引擎）：由 worker-basalt.ps1 生成 cfg.mode='basalt' =====
if ([string]$cfg.mode -eq 'basalt') {
  $basaltDir = Join-Path $out 'basalt-ada'
  $basaltExe = Get-ChildItem -LiteralPath $basaltDir -Recurse -Filter 'basalt.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
  $bport = if ($cfg.basaltPort) { [int]$cfg.basaltPort } else { 8080 }
  $bctx = if ($cfg.basaltMaxContext) { [int]$cfg.basaltMaxContext } else { 131072 }
  $bkv = if ($cfg.basaltKv) { [string]$cfg.basaltKv } else { 'int8' }
  $balias = if ($cfg.model) { [string]$cfg.model } else { 'qwen4-35b-a3b' }
  $bpack = if ($cfg.basaltPack) { [string]$cfg.basaltPack } else { 'Qwen4-35B-A3B-Uncensored-STQ-3.000bpw-16GB.basalt' }
  $packFile = Join-Path $out ('models\' + $bpack)
  Log "basalt supervisor start pack=$packFile ctx=$bctx kv=$bkv port=$bport alias=$balias"
  while ($true) {
    try {
      $upB = $false
      try { $tcB = New-Object Net.Sockets.TcpClient; $upB = $tcB.ConnectAsync('127.0.0.1', $bport).Wait(500) -and $tcB.Connected; $tcB.Dispose() } catch { $upB = $false }
      if (-not $upB -and $basaltExe -and (Test-Path -LiteralPath $packFile)) {
        Log "starting basalt serve ($bpack)"
        $cublas = Join-Path $out 'cublas-path.txt'
        $bargs = "serve `"$packFile`" --gpu 0 --kv $bkv --max-context $bctx --max-running 1 --ple-io direct --vision dynamic --ram-reserve-mib 4096 --vram-reserve-mib 300 --port $bport --alias $balias"
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $basaltExe
        $psi.Arguments = $bargs
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = Split-Path -Parent $basaltExe
        $procB = [System.Diagnostics.Process]::Start($psi)
        $null = $procB
        Log "basalt started pid=$($procB.Id); waiting port $bport"
        for ($wB = 0; $wB -lt 150; $wB++) { Start-Sleep -Seconds 1; try { $tcB2 = New-Object Net.Sockets.TcpClient; $okB = $tcB2.ConnectAsync('127.0.0.1', $bport).Wait(300) -and $tcB2.Connected; $tcB2.Dispose(); if ($okB) { break } } catch { } }
        Log "basalt port $bport ready"
      }
      $env:OPENAI_BASE_URL = "http://127.0.0.1:$bport/v1"
      & $node $agent "--models=$balias" "--openai-base=http://127.0.0.1:$bport/v1" *>> (Join-Path $logDir 'worker-agent.log')
    } catch { Log "basalt supervisor exception: $($_.Exception.Message)" }
    Start-Sleep -Seconds 3
  }
}
// ===== combo 模式（聊天 LLM + 生图 同机顺序切换）：由 worker-combo.ps1 生成 cfg.mode='combo' =====
if ([string]$cfg.mode -eq 'combo') {
  $combo = Join-Path $Root 'combo-agent.mjs'
  if (-not (Test-Path -LiteralPath $combo)) { Log 'combo-agent.mjs missing'; exit 3 }
  $env:OLLAMA_MODELS = if ($cfg.ollamaModels) { [string]$cfg.ollamaModels } else { Join-Path $out 'ollama-models' }
  $env:OLLAMA_HOST = '127.0.0.1:11434'; $env:OLLAMA_KEEP_ALIVE = '5m'; $env:OLLAMA_FLASH_ATTENTION = '1'; $env:OLLAMA_NUM_PARALLEL = '1'
  $env:OLLAMA_MAX_LOADED_MODELS = '1'; $env:OLLAMA_KV_CACHE_TYPE = 'q8_0'; $env:OLLAMA_LOAD_TIMEOUT = '30m'
  $env:OLLAMA_URL = 'http://127.0.0.1:11434'
  $env:IMAGE_MODEL = [string]$cfg.imageModel; $env:IMAGE_DIR = $out; $env:IMAGE_MAX_VRAM = if ($cfg.imageMaxVram) { [string]$cfg.imageMaxVram } else { '11' }
  $env:LLM_MODEL = [string]$cfg.llmModel; $env:IMAGE_SERVER_URL = 'http://127.0.0.1:17860'
  $env:COMBO_MODELS = ([string]$cfg.llmModel) + ',' + ([string]$cfg.imageModel)
  $ollamaCombo = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
  if (-not (Test-Path -LiteralPath $ollamaCombo)) { $ollamaCombo = 'C:\Program Files\Ollama\ollama.exe' }
  Log "combo supervisor start llm=$($cfg.llmModel) image=$($cfg.imageModel) dir=$out"
  while ($true) {
    try {
      $upCombo = $false
      try { $tc2 = New-Object Net.Sockets.TcpClient; $upCombo = $tc2.ConnectAsync('127.0.0.1', 11434).Wait(500) -and $tc2.Connected; $tc2.Dispose() } catch { $upCombo = $false }
      if (-not $upCombo -and (Test-Path -LiteralPath $ollamaCombo)) {
        Start-Process -FilePath $ollamaCombo -ArgumentList 'serve' -WindowStyle Hidden | Out-Null
        Start-Sleep -Seconds 4
      }
      & $node $combo "--llm-model=$($cfg.llmModel)" "--image-model=$($cfg.imageModel)" "--image-dir=$out" "--image-max-vram=$($env:IMAGE_MAX_VRAM)" "--models=$($env:COMBO_MODELS)" "--center=$($cfg.centerUrl)" "--token=$($cfg.agentToken)" "--name=$($cfg.nodeName)" "--ollama=http://127.0.0.1:11434" *>> (Join-Path $logDir 'combo-agent.log')
    } catch { Log "combo agent exception: $($_.Exception.Message)" }
    Start-Sleep -Seconds 3
  }
}

if ($isImage) {
  $env:IMAGE_MODEL = [string]$cfg.model; $env:IMAGE_DIR = $out; $env:IMAGE_MAX_VRAM = '10'
  Log "image supervisor start model=$($cfg.model) dir=$out"
  while ($true) {
    try { & $node $agent "--image-model=$($cfg.model)" "--image-dir=$out" '--image-max-vram=10' } catch { Log "agent exception: $($_.Exception.Message)" }
    Start-Sleep -Seconds 3
  }
}

# ---------------- Ollama LLM ----------------
$modelsDir = [string]$cfg.ollamaModels; if (-not $modelsDir) { $modelsDir = Join-Path $out 'ollama-models' }
$env:OLLAMA_MODELS = $modelsDir; $env:OLLAMA_HOST = '127.0.0.1:11434'
$env:OLLAMA_KEEP_ALIVE = '-1'; $env:OLLAMA_FLASH_ATTENTION = '1'; $env:OLLAMA_NUM_PARALLEL = '1'
$env:OLLAMA_MAX_LOADED_MODELS = '1'; $env:OLLAMA_KV_CACHE_TYPE = 'q8_0'; $env:OLLAMA_LOAD_TIMEOUT = '30m'
$env:OLLAMA_URL = 'http://127.0.0.1:11434'
$ollama = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
if (-not (Test-Path -LiteralPath $ollama)) { $ollama = 'C:\Program Files\Ollama\ollama.exe' }
$warmBody = @{
  model = [string]$cfg.model; messages = @(@{ role = 'user'; content = 'hi' }); stream = $false; think = $false; keep_alive = -1
  options = @{ num_predict = 1; num_ctx = 65536; num_batch = 512; num_thread = 32 }
} | ConvertTo-Json -Depth 8 -Compress
Log "llm supervisor start model=$($cfg.model) models=$modelsDir"
while ($true) {
  try {
    $up = $false
    try { $tc = New-Object Net.Sockets.TcpClient; $up = $tc.ConnectAsync('127.0.0.1', 11434).Wait(500) -and $tc.Connected; $tc.Dispose() } catch { $up = $false }
    if (-not $up) {
      Log 'starting ollama serve'
      if (Test-Path -LiteralPath $ollama) { Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden | Out-Null }
      Start-Sleep -Seconds 5
    }
    # 每次 Agent 重启/开机都确保模型热在显存（首 token 不冷启动），keep_alive=-1 永不自动卸载。
    try {
      $t0 = Get-Date
      $warm = Invoke-RestMethod -Method Post -Uri 'http://127.0.0.1:11434/api/chat' -ContentType 'application/json' -Body $warmBody -TimeoutSec 300
      Log ("warmed model={0} in {1:N2}s done_reason={2}" -f $cfg.model, ((Get-Date) - $t0).TotalSeconds, $warm.done_reason)
    } catch { Log "warm failed: $($_.Exception.Message)" }
    & $node $agent
  } catch { Log "supervisor exception: $($_.Exception.Message)" }
  Start-Sleep -Seconds 3
}
