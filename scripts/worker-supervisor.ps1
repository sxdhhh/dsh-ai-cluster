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
