#requires -Version 5.1
<#
DSH AI Cluster 聚合部署（聊天 LLM + 生图，单卡 12G 友好，顺序切换）
- 复用 worker-oneclick.ps1 里的 Find-Proxy / Get-RangeFile / Install-OllamaSetup / Find-Node / 模型下载器
- 部署两个模型：默认 qwen3.5-9b-heretic（LLM）+ qwen-image-2.1-turbo-uncensored（生图）
- 运行期由 combo-agent.mjs 做调度：同一时间只让一个模型占显存，切到另一个前先卸载前一个
- 注册计划任务 dsh-worker-agent 指向 worker-supervisor.ps1（combo 模式），开机自启
#>
param(
  [string]$CenterUrl = '',
  [string]$AgentToken = '',
  [string]$NodeName = '',
  [string]$LlmModel = 'qwen3.5-9b-heretic',
  [string]$ImageModel = 'qwen-image-2.1-turbo-uncensored',
  [string]$OutputDir = '',
  [string]$ConfigFile = '',
  [int]$ProxyWaitMs = 900000
)
$ErrorActionPreference = 'Stop'
function Say([string]$m) { Write-Host ("[{0}] {1}" -f (Get-Date -Format HH:mm:ss), $m) -ForegroundColor Cyan }
$Root = Split-Path -Parent $PSScriptRoot
if (-not $ConfigFile) { $ConfigFile = Join-Path $Root 'worker-config.json' }
if (-not $OutputDir) { $OutputDir = 'C:\dsh-cluster' }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw '请用管理员运行 worker-combo.bat' }

# 读取已有配置（BAT 会以参数覆盖中心地址/令牌/节点名）
$cfg = $null
if (Test-Path -LiteralPath $ConfigFile) { try { $cfg = [IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $cfg = $null } }
if (-not $cfg) { $cfg = [pscustomobject]@{ centerUrl = ''; agentToken = ''; nodeName = $env:COMPUTERNAME; outputDir = $OutputDir; mode = 'combo'; llmModel = $LlmModel; imageModel = $ImageModel } }
if ($CenterUrl) { $cfg | Add-Member -NotePropertyName centerUrl -NotePropertyValue $CenterUrl -Force }
if ($AgentToken) { $cfg | Add-Member -NotePropertyName agentToken -NotePropertyValue $AgentToken -Force }
if ($NodeName) { $cfg | Add-Member -NotePropertyName nodeName -NotePropertyValue $NodeName -Force }
if ($OutputDir) { $cfg | Add-Member -NotePropertyName outputDir -NotePropertyValue $OutputDir -Force }
$cfg | Add-Member -NotePropertyName mode -NotePropertyValue 'combo' -Force
if ($LlmModel) { $cfg | Add-Member -NotePropertyName llmModel -NotePropertyValue $LlmModel -Force }
if ($ImageModel) { $cfg | Add-Member -NotePropertyName imageModel -NotePropertyValue $ImageModel -Force }
if (-not $cfg.centerUrl) { throw '缺少中心地址：-CenterUrl https://ssh.sxdshh.kdns.fr 或在 worker-config.json 配置' }
if (-not $cfg.nodeName) { $cfg.nodeName = $env:COMPUTERNAME }
$out = [string]$cfg.outputDir; if (-not $out) { $out = $OutputDir }
if (-not $cfg.agentToken) { throw '缺少 agentToken：面板生成的 BAT 自带 -AgentToken' }
$llm = [string]$cfg.llmModel; if (-not $llm) { $llm = $LlmModel }
$img = [string]$cfg.imageModel; if (-not $img) { $img = $ImageModel }
$cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ConfigFile -Encoding UTF8
try {
  $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  & icacls.exe $ConfigFile /inheritance:r /grant:r "*${sid}:F" '*S-1-5-18:F' '*S-1-5-32-544:F' /Q | Out-Null
} catch { }
Say "聚合部署：中心 $($cfg.centerUrl)，节点 $($cfg.nodeName)，LLM=$llm，生图=$img，输出目录 $out"

# 1) 从 worker-oneclick.ps1 提取公用函数（代理/下载/Node/Ollama），不执行它的参数/配置逻辑
$oneclick = Join-Path $PSScriptRoot 'worker-oneclick.ps1'
$ocText = [IO.File]::ReadAllText($oneclick, [Text.Encoding]::UTF8)
# 用词边界正则找每个函数的起点（避免 "function X" 被前缀误匹配），取到下一个 "function " 之前
$fnNames = 'Find-Proxy', 'Find-Node', 'Install-NodePortable', 'Find-Ollama', 'Install-OllamaSetup', 'Get-RangeFile'
$allStarts = @()
foreach ($mm in [regex]::Matches($ocText, "(?m)^[ \t]*function[ \t]+([A-Za-z0-9_\-]+)[ \t]*[\{\(]")) { $allStarts += [pscustomobject]@{ Name = $mm.Groups[1].Value; Index = $mm.Index } }
$allStarts = $allStarts | Sort-Object Index
# 用 PowerShell 自己的 AST 切函数体（Extent 精确到函数块结尾），不靠下一个 function 猜——最后一个函数后面是脚本主体代码
foreach ($mk in ($allStarts | Where-Object { $fnNames -contains $_.Name })) {
  $next = $allStarts | Where-Object { $_.Index -gt $mk.Index } | Select-Object -First 1
  # 块状：找出这个函数对应的 AST（按起点匹配）；若 AST 不可得则保守截到末尾 '}' 行
  $ast = $null; $astErr = $null
  try { $ast = [System.Management.Automation.Language.Parser]::ParseInput($ocText, [ref]$null, [ref]$astErr) } catch { $ast = $null }
  $bodyText = $null
  if ($ast) {
    $fnAst = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $mk.Name }, $true) | Select-Object -First 1
    if ($fnAst) { $bodyText = $ocText.Substring($fnAst.Extent.StartOffset, $fnAst.Extent.EndOffset - $fnAst.Extent.StartOffset) }
  }
  if (-not $bodyText) { throw "无法用 AST 提取函数 $($mk.Name)" }
  Invoke-Expression $bodyText
  if (-not (Get-Command $mk.Name -ErrorAction SilentlyContinue)) { throw "函数 $($mk.Name) 未能加载" }
}
Say "公用函数已加载：$($fnNames -join ', ')"


# 2) Node（生图 / Agent 需要 Node 18+）
$node = Find-Node
if (-not $node) {
  Say '安装 Node.js（npmmirror zip → C:\Program Files\nodejs）...'
  $zip = Join-Path $env:TEMP 'node-lts.zip'
  $urls = @('https://npmmirror.com/mirrors/node/v22.14.0/node-v22.14.0-win-x64.zip', 'https://nodejs.org/dist/v22.14.0/node-v22.14.0-win-x64.zip')
  foreach ($u in $urls) {
    & curl.exe --ssl-no-revoke -fsSL --connect-timeout 15 -m 900 -o $zip $u
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $zip)) { break }
  }
  if (-not (Test-Path -LiteralPath $zip)) { throw 'Node.js 下载失败' }
  $extract = Join-Path $env:TEMP 'node-extract'
  Remove-Item $extract -Recurse -Force -ErrorAction SilentlyContinue
  Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force
  $top = Get-ChildItem $extract -Directory | Select-Object -First 1
  if ($top) { New-Item -ItemType Directory -Force -Path 'C:\Program Files\nodejs' | Out-Null; Copy-Item -Path (Join-Path $top.FullName '*') -Destination 'C:\Program Files\nodejs' -Recurse -Force }
  $node = Join-Path 'C:\Program Files\nodejs' 'node.exe'
  if (-not (Test-Path -LiteralPath $node)) { throw 'Node.js 解压失败' }
  Remove-Item $zip, $extract -Recurse -Force -ErrorAction SilentlyContinue
}
Say "Node：$node"
$env:AGENT_NODE = $node
$env:AGENT_SCRIPT = (Join-Path $Root 'worker-agent.mjs')

# 3) Ollama + LLM 模型
if (-not (Find-Ollama)) { Install-OllamaSetup }
$ollama = Find-Ollama
if (-not $ollama) { throw 'Ollama 安装后仍找不到 ollama.exe' }
$download = Join-Path $PSScriptRoot 'model-downloader.ps1'
Say "下载 LLM 模型 $llm（32 线程）..."
& powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $download -Model $llm -OutputDir $out -Threads 32 -MinSpeedMBps 1.0
if ($LASTEXITCODE -ne 0) { throw "LLM 模型下载失败，退出码 $LASTEXITCODE" }

$modelsJson = [IO.File]::ReadAllText((Join-Path $Root 'models.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
function Import-OllamaModel([string]$modelId) {
  $prof = @($modelsJson.models | Where-Object { $_.id -eq $modelId })[0]
  if (-not $prof) { throw "models.json 中没有 $modelId" }
  $mf = Join-Path $env:TEMP ("dsh-worker-{0}.Modelfile" -f $modelId)
  $ml = @()
  foreach ($f in $prof.files) { $ml += ('FROM "' + (Join-Path $out ($f.dest -replace '/', '\')) + '"') }
  $ml += @('PARAMETER num_ctx 65536', 'PARAMETER num_thread 32', 'PARAMETER num_batch 512', 'PARAMETER temperature 0.7')
  [IO.File]::WriteAllText($mf, ($ml -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
  Say "导入 Ollama 模型标签 $modelId ..."
  & $ollama create $modelId -f $mf
  Remove-Item $mf -Force -ErrorAction SilentlyContinue
}
# 启动 Ollama（未运行时）
$tcp = New-Object Net.Sockets.TcpClient
$up = $false
try { $iar = $tcp.BeginConnect('127.0.0.1', 11434, $null, $null); $up = $iar.AsyncWaitHandle.WaitOne(500) -and $tcp.Connected } catch {} finally { $tcp.Dispose() }
if (-not $up) { Start-Process -FilePath $ollama -ArgumentList 'serve' -WindowStyle Hidden | Out-Null; Start-Sleep 3 }
Import-OllamaModel $llm
# 安装完先预热一次（不要常驻；由 combo-agent 调度按需加载）
try {
  $warmBody = @{ model = [string]$llm; messages = @(@{ role = 'user'; content = 'hi' }); stream = $false; think = $false; keep_alive = '5m'; options = @{ num_predict = 1; num_ctx = 4096; num_batch = 512; num_thread = 32 } } | ConvertTo-Json -Depth 8 -Compress
  $t0 = Get-Date
  $null = Invoke-RestMethod -Method Post -Uri 'http://127.0.0.1:11434/api/chat' -ContentType 'application/json' -Body $warmBody -TimeoutSec 300
  Say ("LLM 预热完成：{0}，耗时 {1:N1}s（之后按需加载/卸载）" -f $llm, ((Get-Date) - $t0).TotalSeconds)
} catch { Say "预热失败（不影响部署）：$($_.Exception.Message)" }
# 4) 生图运行时 sd.zip / cudart.zip + 权重（9.47GB）
$bin = Join-Path $out 'bin'
if (-not (Test-Path (Join-Path $bin 'sd-cli.exe'))) { New-Item -ItemType Directory -Force -Path $bin | Out-Null }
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
}
Say "下载生图模型 $img（9.47GB，32 线程）..."
& powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $download -Model $img -OutputDir $out -Threads 32 -MinSpeedMBps 1.0
if ($LASTEXITCODE -ne 0) { throw "生图模型下载失败，退出码 $LASTEXITCODE" }

# 5) 注册计划任务：worker-supervisor.ps1（combo 模式）
$state = Join-Path $out 'run'; New-Item -ItemType Directory -Force -Path $state | Out-Null
$env:CENTER_URL = [string]$cfg.centerUrl; $env:AGENT_TOKEN = [string]$cfg.agentToken; $env:NODE_NAME = [string]$cfg.nodeName
$env:OLLAMA_URL = 'http://127.0.0.1:11434'
$taskName = 'dsh-worker-agent'
$supervisor = Join-Path $Root 'scripts\worker-supervisor.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"{0}`" -ConfigFile `"{1}`" -Root `"{2}`"" -f $supervisor, $ConfigFile, $Root) -WorkingDirectory $Root
$triggers = @((New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"), (New-ScheduledTaskTrigger -AtStartup))
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
Say "完成：聚合节点 [$($cfg.nodeName)] 已部署（$llm + $img）；Agent 正在连接 $($cfg.centerUrl)，按需顺序切换显存。"
Say '网关管理员面板 /panel/nodes 会自动出现这台机子；无需在网关配置任何入站地址。'
