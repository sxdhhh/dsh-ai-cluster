#requires -Version 5.1
<#
DSH AI Cluster 一键入口（由 cluster.bat 调用，也可直接 powershell -File 本文件）
  -Action menu           交互菜单（双击 cluster.bat）
  -Action selftest       本机自测：预检 + 三个模型源选择 + 模板完整性（不下载大模型、不改网络）
  -Action preflight      只输出硬件/依赖预检
  -Action config         交互生成 cluster.json（Headscale 地址、预授权 Key、节点名、Ray 调度信息）
  -Action install-deps   自动安装 Windows 依赖（Tailscale 官方安装包；检测 WSL2）
  -Action join           按 cluster.json 自动加入 Headscale 私有内网
  -Action download       按 -Model 下载模型（32 线程，官方优先，低于阈值切镜像）
  -Action deploy         下载模型 + 生成 Ray/vLLM 节点启动计划；有 WSL2 时调用 linux/deploy-node.sh
  -Action status         查看本机集群配置/网络/模型下载状态
  -Action all            预检→依赖→入网→下载→部署
#>
[CmdletBinding()]
param(
  [ValidateSet('menu','selftest','preflight','config','install-deps','join','download','deploy','status','all')]
  [string]$Action = 'menu',
  [string]$Model = '',
  [string]$ConfigFile = '',
  [string]$OutputDir = '',
  [int]$Threads = 32,
  [double]$MinSpeedMBps = 1.0,
  [string]$Proxy = 'auto',
  [ValidateSet('auto','official','mirror')][string]$Source = 'auto',
  [string]$OnlyFile = '',
  [switch]$ProbeOnly
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
if (-not $ConfigFile) { $ConfigFile = Join-Path $Root 'cluster.json' }
if (-not $OutputDir) { $OutputDir = Join-Path $Root 'models' }
$manifest = [IO.File]::ReadAllText((Join-Path $Root 'models.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
$downloader = Join-Path $PSScriptRoot 'model-downloader.ps1'
$Utf8NoBom = New-Object Text.UTF8Encoding($false)

function Write-Title([string]$Text) { Write-Host "`n=== $Text ===" -ForegroundColor Cyan }
function Write-Step([string]$Text, [string]$Color = 'Gray') { Write-Host "[$(Get-Date -Format HH:mm:ss)] $Text" -ForegroundColor $Color }
function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Read-ClusterConfig([switch]$Required) {
  if (-not (Test-Path -LiteralPath $ConfigFile)) {
    if ($Required) { throw "缺少 $ConfigFile；先运行 cluster.bat -Action config 生成。" }
    return $null
  }
  return ([IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json)
}
function Select-ModelInteractive {
  Write-Title '选择要安装的模型（我们的 3 个本地模型）'
  $i = 1
  foreach ($m in $manifest.models) {
    $gb = [math]::Round((($m.files | Measure-Object size -Sum).Sum) / 1GB, 2)
    Write-Host ("  [{0}] {1}  ({2} GB, {3})" -f $i, $m.label, $gb, $m.kind) -ForegroundColor White
    $i++
  }
  $pick = Read-Host '输入编号 1-3'
  $n = 0
  if ([int]::TryParse($pick, [ref]$n) -and $n -ge 1 -and $n -le $manifest.models.Count) { return [string]$manifest.models[$n - 1].id }
  throw "无效模型编号：$pick"
}
function Resolve-Model([string]$Id) {
  if (-not $Id) { $Id = Select-ModelInteractive }
  $aliases = @{ '1'='qwen3.5-9b-heretic'; '2'='qwen3-vl-8b-abliterated'; '3'='qwen-image-2.1-turbo-uncensored' }
  if ($aliases.ContainsKey($Id)) { $Id = $aliases[$Id] }
  $m = @($manifest.models | Where-Object { $_.id -eq $Id })
  if (-not $m.Count) { throw "未知模型 '$Id'；可选：$(($manifest.models.id) -join ', ')" }
  return $m[0]
}
function Find-Tailscale {
  foreach ($p in @(
    (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Tailscale\tailscale.exe')
  )) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  $c = Get-Command tailscale.exe -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  return $null
}
function Test-Wsl {
  $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
  if (-not $wsl) { return [pscustomobject]@{ Available=$false; Detail='wsl.exe 不存在' } }
  $out = Join-Path $env:TEMP ("dsh-wsl-{0}.txt" -f [guid]::NewGuid().ToString('N'))
  $p = Start-Process -FilePath $wsl.Source -ArgumentList @('--list','--quiet') -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError ($out+'.err')
  [void]$p.WaitForExit(8000)
  $txt = ''
  if (Test-Path $out) { $txt = ([IO.File]::ReadAllText($out) -replace "`0",'' -replace "`r",'').Trim(); Remove-Item $out -Force -ErrorAction SilentlyContinue }
  Remove-Item ($out+'.err') -Force -ErrorAction SilentlyContinue
  if ($p.ExitCode -eq 0 -and $txt) { return [pscustomobject]@{ Available=$true; Detail=($txt -replace "`n",', ') } }
  return [pscustomobject]@{ Available=$false; Detail='WSL 未启用或没有发行版（当前机器属 Disabled，需启用 WSL2 并重启）' }
}
function Get-Preflight {
  $gpu = $null
  $smi = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
  if (Test-Path $smi) {
    try {
      $line = ((& $smi --query-gpu=name,memory.total,driver_version --format=csv,noheader,nounits 2>$null | Select-Object -First 1) -join ' ').Trim()
      if ($line) { $gpu = $line }
    } catch { }
  }
  $os = Get-CimInstance Win32_OperatingSystem
  $ts = Find-Tailscale
  $wsl = Test-Wsl
  return [pscustomobject]@{
    ComputerName = $env:COMPUTERNAME
    Windows      = "$($os.Caption) $($os.Version)"
    IsAdmin      = (Test-Admin)
    CPUThreads   = [Environment]::ProcessorCount
    RAM_GB       = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
    CFree_GB     = [math]::Round((Get-PSDrive $env:SystemDrive.TrimEnd(':')).Free / 1GB, 1)
    GPU          = $gpu
    Tailscale    = if ($ts) { $ts } else { '未安装' }
    WSL          = $wsl.Detail
    Downloader   = $downloader
    Models       = @($manifest.models.id)
  }
}
function Show-Preflight($p) {
  Write-Title '环境预检'
  $p.PSObject.Properties | Where-Object { $_.Name -notin @('Models','Downloader') } | ForEach-Object {
    $color = if ($_.Name -eq 'WSL' -and $_.Value -match '未|没有') { 'Yellow' } elseif ($_.Name -eq 'Tailscale' -and $_.Value -eq '未安装') { 'Yellow' } else { 'White' }
    Write-Host ("  {0,-12} {1}" -f $_.Name, $_.Value) -ForegroundColor $color
  }
  Write-Host ("  Models       {0}" -f ($p.Models -join ', ')) -ForegroundColor White
  if ($p.GPU -and $p.GPU -match '(\d+)\s*$') { }
}
function Invoke-Downloader([string[]]$ExtraArgs) {
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $all = @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',$downloader) + $ExtraArgs
  & $ps @all
  if ($LASTEXITCODE -ne 0) { throw "model-downloader.ps1 退出码 $LASTEXITCODE" }
}
function Install-Tailscale {
  if (Find-Tailscale) { Write-Step 'Tailscale 已安装' 'Green'; return }
  if (-not (Test-Admin)) { throw '安装 Tailscale 需要管理员权限' }
  $url = 'https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe'
  $exe = Join-Path $env:TEMP 'tailscale-setup-latest.exe'
  Write-Step "下载官方 Tailscale 安装包：$url"
  & curl.exe -sS -L --fail --retry 3 -m 180 -o $exe $url
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path $exe)) { throw 'Tailscale 安装包下载失败' }
  $sig = Get-AuthenticodeSignature -FilePath $exe
  if ($sig.Status -ne 'Valid') { throw "Tailscale 安装包数字签名无效：$($sig.Status)" }
  Write-Step "签名有效：$($sig.SignerCertificate.Subject)"
  $p = Start-Process -FilePath $exe -ArgumentList @('/quiet','/norestart') -PassThru -Wait -WindowStyle Hidden
  Start-Sleep -Seconds 2
  if (-not (Find-Tailscale)) { throw "Tailscale 安装后未找到 tailscale.exe（安装器退出码 $($p.ExitCode)）" }
  Write-Step 'Tailscale 安装完成' 'Green'
}
function Install-Dependencies {
  Write-Title '自动安装/检查依赖'
  Install-Tailscale
  $wsl = Test-Wsl
  if ($wsl.Available) { Write-Step "WSL 可用：$($wsl.Detail)" 'Green' }
  else {
    Write-Step "WSL2 尚不可用：$($wsl.Detail)" 'Yellow'
    Write-Host '  Ray + vLLM + CUDA/NCCL 官方要求 Linux。Windows 节点请以管理员运行一次：' -ForegroundColor Yellow
    Write-Host '    wsl --install -d Ubuntu' -ForegroundColor White
    Write-Host '  重启后再次运行 cluster.bat -Action deploy；或直接在原生 Linux 3060 节点运行 scripts/linux。' -ForegroundColor Yellow
  }
  Write-Host '  模型下载器零额外依赖（Windows 自带 PowerShell 5.1 + curl.exe）。' -ForegroundColor DarkGray
}
function Invoke-ConfigWizard {
  Write-Title '生成 cluster.json（私有 Headscale 内网 + Ray 节点配置）'
  $old = Read-ClusterConfig
  $control = Read-Host ("Headscale 控制面 URL [{0}]" -f $(if ($old) { $old.headscaleUrl } else { 'https://headscale.example.com' }))
  if (-not $control) { $control = if ($old) { $old.headscaleUrl } else { 'https://headscale.example.com' } }
  $key = Read-Host 'Headscale 预授权 Key（headscale preauthkeys create ... 生成；可留空稍后手填）'
  if (-not $key -and $old) { $key = [string]$old.preauthKey }
  $node = Read-Host ("本节点名（如 gpu-3060-01）[{0}]" -f $(if ($old) { $old.nodeName } else { $env:COMPUTERNAME }))
  if (-not $node) { $node = if ($old) { $old.nodeName } else { $env:COMPUTERNAME } }
  $role = Read-Host ("节点角色 head/worker [{0}]" -f $(if ($old) { $old.role } else { 'worker' }))
  if (-not $role) { $role = if ($old) { $old.role } else { 'worker' } }
  $headIp = Read-Host ("Ray head 的 100.x 地址（head 可留空）[{0}]" -f $(if ($old) { $old.rayHeadIp } else { '' }))
  if (-not $headIp -and $old) { $headIp = [string]$old.rayHeadIp }
  $m = if ($old -and $old.model) { [string]$old.model } else { '' }
  $pick = Read-Host ("默认模型 ID（可留空运行菜单时再选）[{0}]" -f $m)
  if ($pick) { $m = $pick }
  $cfg = [ordered]@{
    headscaleUrl = $control.TrimEnd('/'); preauthKey = $key; nodeName = $node; role = $role
    rayHeadIp = $headIp; rayPort = 6379; vllmPort = 8000; model = $m
    tags = 'tag:gpu'; acceptRoutes = $false; updatedAt = (Get-Date).ToString('o')
  }
  [IO.File]::WriteAllText($ConfigFile, ($cfg | ConvertTo-Json -Depth 6), $Utf8NoBom)
  try {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $ConfigFile /inheritance:r /grant:r "*${me}:F" '*S-1-5-18:F' '*S-1-5-32-544:F' /Q | Out-Null
  } catch { }
  Write-Step "已写入 $ConfigFile（preauthKey 属敏感凭据，已限制 ACL；不要上传）" 'Green'
}
function Invoke-JoinMesh {
  $cfg = Read-ClusterConfig -Required
  if (-not $cfg.preauthKey -or $cfg.preauthKey -match '^<') { throw 'cluster.json 的 preauthKey 为空或仍是占位符；先在 Headscale 生成预授权 Key。' }
  $ts = Find-Tailscale
  if (-not $ts) { Install-Tailscale; $ts = Find-Tailscale }
  if (-not $ts) { throw '找不到 tailscale.exe' }
  Write-Title '自动加入 Headscale 私有内网'
  $args = @('up', "--login-server=$($cfg.headscaleUrl)", "--auth-key=$($cfg.preauthKey)", "--hostname=$($cfg.nodeName)", '--accept-routes=false')
  if ($cfg.tags) { $args += "--advertise-tags=$($cfg.tags)" }
  & $ts @args
  if ($LASTEXITCODE -ne 0) { throw "tailscale up 失败，退出码 $LASTEXITCODE。检查 Headscale URL、预授权 Key、服务状态与 DNS。" }
  $ip = (& $ts ip -4 2>$null | Out-String).Trim()
  if ($ip -notmatch '^100\.') { throw "tailscale up 返回成功但未拿到 100.x 地址（当前：$ip）" }
  Write-Step "已加入加密内网，Tailscale IP：$ip" 'Green'
  return $ip
}
function New-DeployPlan($Profile) {
  $cfg = Read-ClusterConfig
  $nodeIp = ''
  $ts = Find-Tailscale
  if ($ts -and (Test-Path -LiteralPath $ConfigFile)) { try { $nodeIp = (& $ts ip -4 2>$null | Out-String).Trim() } catch {} }
  $planDir = Join-Path $Root 'plans'
  New-Item -ItemType Directory -Force -Path $planDir | Out-Null
  $plan = [ordered]@{
    createdAt = (Get-Date).ToString('o'); model = $Profile.id; kind = $Profile.kind; engine = $Profile.engine
    modelDir = (Join-Path $OutputDir ("models\$($Profile.id)"))
    mesh = [ordered]@{ nodeName = $(if ($cfg) { $cfg.nodeName } else { $env:COMPUTERNAME }); meshIp = $nodeIp; controlPlane = $(if ($cfg) { $cfg.headscaleUrl } else { '' }) }
    ray = [ordered]@{ role = $(if ($cfg) { $cfg.role } else { 'worker' }); headIp = $(if ($cfg) { $cfg.rayHeadIp } else { '' }); port = 6379 }
    notes = @(
      'NCCL/GPU 通信只走 Linux/WSL2 CUDA；请确认每个节点已安装 NVIDIA 驱动与 WSL2 GPU 透传。',
      'Headscale 只负责控制面协调；数据面为 Tailscale WireGuard。无公网 IP 的对称 NAT 节点可能回落 DERP，需公网中继/端口映射才能保证直连低延迟。'
    )
  }
  $path = Join-Path $planDir ("plan-{0}.json" -f $Profile.id)
  [IO.File]::WriteAllText($path, ($plan | ConvertTo-Json -Depth 8), $Utf8NoBom)
  return $path
}
function Invoke-DeployNode([string]$ModelId) {
  $profile = Resolve-Model $ModelId
  Write-Title "部署节点推理：$($profile.id)"
  $dl = @('-Model',$profile.id,'-OutputDir',$OutputDir,'-Threads',"$Threads",'-MinSpeedMBps',"$MinSpeedMBps",'-Proxy',$Proxy,'-Source',$Source)
  if ($OnlyFile) { $dl += @('-OnlyFile',$OnlyFile) }
  Invoke-Downloader $dl
  $plan = New-DeployPlan $profile
  Write-Step "启动计划已生成：$plan" 'Green'
  $wsl = Test-Wsl
  if (-not $wsl.Available) { throw '模型已下载并校验，但当前 Windows 未启用 WSL2，无法运行 Linux 版 Ray/vLLM/NCCL；先 wsl --install -d Ubuntu 并重启。' }
  $linuxScript = Join-Path $PSScriptRoot 'linux\deploy-node.sh'
  if (-not (Test-Path $linuxScript)) { throw "缺少 $linuxScript" }
  $winPath = (Resolve-Path $linuxScript).Path
  $wslPath = '/mnt/' + $winPath.Substring(0,1).ToLower() + ($winPath.Substring(2).Replace('\','/'))
  $distro = ($wsl.Detail -split ',')[0].Trim()
  & wsl.exe -d $distro -u root -- bash $wslPath deploy $profile.id $Threads
  if ($LASTEXITCODE -ne 0) { throw "WSL Linux 节点部署脚本失败，退出码 $LASTEXITCODE" }
}
function Invoke-SelfTest {
  Write-Title 'DSH AI Cluster 本机自测（不下载大模型、不修改 Tailscale 网络）'
  $fail = 0
  foreach ($f in @('cluster.bat','models.json','scripts\model-downloader.ps1','scripts\cluster.ps1','templates\headscale-acl.hujson','scripts\linux\install-headscale.sh','scripts\linux\deploy-node.sh','README.md')) {
    $ok = Test-Path -LiteralPath (Join-Path $Root $f)
    Write-Host ("  [{0}] {1}" -f $(if ($ok) { 'OK' } else { 'FAIL' }), $f) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
    if (-not $ok) { $fail++ }
  }
  $pre = Get-Preflight
  Write-Host ("  [{0}] GPU = {1}" -f $(if ($pre.GPU) { 'OK' } else { 'WARN' }), $pre.GPU) -ForegroundColor $(if ($pre.GPU) { 'Green' } else { 'Yellow' })
  Write-Host ("  [{0}] WSL2 = {1}" -f $(if ($pre.WSL -match '未|没有') { 'WARN' } else { 'OK' }), $pre.WSL) -ForegroundColor $(if ($pre.WSL -match '未|没有') { 'Yellow' } else { 'Green' })
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  foreach ($m in $manifest.models) {
    $out = Join-Path $env:TEMP ("dsh-probe-{0}.json" -f $m.id)
    $p = Start-Process -FilePath $ps -ArgumentList @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',$downloader,'-Model',$m.id,'-ProbeOnly','-Threads',"$Threads",'-MinSpeedMBps',"$MinSpeedMBps",'-Proxy',$Proxy,'-OutputDir',$OutputDir) -PassThru -Wait -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError ($out+'.err')
    $raw = if (Test-Path $out) { ([IO.File]::ReadAllLines($out,[Text.Encoding]::UTF8) | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1) } else { $null }
    try { $r = $raw | ConvertFrom-Json } catch { $r = $null }
    if ($p.ExitCode -eq 0 -and $r -and $r.Source) {
      Write-Host ("  [OK] {0}: source={1} official={2} MB/s mirror={3} MB/s threads={4} threshold={5}" -f $m.id,$r.Source,$r.OfficialMBps,$r.MirrorMBps,$r.Threads,$r.ThresholdMBps) -ForegroundColor Green
    } else {
      $fail++
      $err = if (Test-Path ($out+'.err')) { (Get-Content -Raw -Encoding UTF8 ($out+'.err')).Trim() } else { '' }
      Write-Host ("  [FAIL] {0}: {1}" -f $m.id,$err) -ForegroundColor Red
    }
    Remove-Item $out,($out+'.err') -Force -ErrorAction SilentlyContinue
  }
  if ($fail -gt 0) { throw "自测失败项：$fail" }
  Write-Host "`nSELFTEST PASS" -ForegroundColor Green
}
function Show-Status {
  Write-Title '集群节点状态'
  $pre = Get-Preflight
  Show-Preflight $pre
  $cfg = Read-ClusterConfig
  if ($cfg) {
    Write-Host ("`n  Headscale    {0}" -f $cfg.headscaleUrl)
    Write-Host ("  节点名       {0}  角色 {1}" -f $cfg.nodeName,$cfg.role)
    $ts = Find-Tailscale
    if ($ts) {
      $ip = (& $ts ip -4 2>$null | Out-String).Trim()
      Write-Host ("  Tailscale IP {0}" -f $(if ($ip) { $ip } else { '未连接' }))
      & $ts status --peers=false 2>$null | Select-Object -First 8 | ForEach-Object { "    $_" }
    }
  } else { Write-Host '  尚未生成 cluster.json' -ForegroundColor Yellow }
  Write-Title '模型文件状态'
  foreach ($m in $manifest.models) {
    foreach ($f in $m.files) {
      $path = Join-Path $OutputDir $f.dest
      if (Test-Path -LiteralPath $path) {
        $len = (Get-Item -LiteralPath $path).Length
        $ok = ($len -eq [long]$f.size)
        Write-Host ("  [{0}] {1}  {2:N1}/{3:N1} MB" -f $(if ($ok) { 'OK' } else { 'BAD' }),$f.dest,($len/1MB),($f.size/1MB)) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
      } else { Write-Host ("  [--] {0}（未下载）" -f $f.dest) -ForegroundColor DarkGray }
    }
  }
}
function Show-Menu {
  while ($true) {
    Write-Host "`n============================================================" -ForegroundColor DarkCyan
    Write-Host ' DSH AI Cluster · 6x RTX3060 12G 私有加密内网一键部署' -ForegroundColor Cyan
    Write-Host '============================================================' -ForegroundColor DarkCyan
    Write-Host '  [1] 环境预检并自动安装依赖（Tailscale/WSL 检测）'
    Write-Host '  [2] 生成/修改集群配置 cluster.json（Headscale/Ray）'
    Write-Host '  [3] 自动加入 Headscale 私有加密内网（Tailscale）'
    Write-Host '  [4] 选择 3 个模型之一并下载（32 线程，官方优先，<1MB/s 切镜像）'
    Write-Host '  [5] 一键部署本机推理节点（下载模型 + Ray/vLLM 计划/WSL 部署）'
    Write-Host '  [6] 查看本机与模型下载状态'
    Write-Host '  [7] 自测（不下载模型、不改网络）'
    Write-Host '  [0] 退出'
    $choice = Read-Host '请选择'
    try {
      switch ($choice) {
        '1' { Install-Dependencies }
        '2' { Invoke-ConfigWizard }
        '3' { [void](Invoke-JoinMesh) }
        '4' { $id = Select-ModelInteractive; Invoke-Downloader @('-Model',$id,'-OutputDir',$OutputDir,'-Threads',"$Threads",'-MinSpeedMBps',"$MinSpeedMBps",'-Proxy',$Proxy,'-Source',$Source) }
        '5' { $id = Select-ModelInteractive; Invoke-DeployNode $id }
        '6' { Show-Status }
        '7' { Invoke-SelfTest }
        '0' { return }
        default { Write-Host '无效选择' -ForegroundColor Yellow }
      }
    } catch { Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red }
  }
}

try {
  switch ($Action) {
    'menu' { Show-Menu }
    'preflight' { Show-Preflight (Get-Preflight) }
    'selftest' { Invoke-SelfTest }
    'config' { Invoke-ConfigWizard }
    'install-deps' { Install-Dependencies }
    'join' { [void](Invoke-JoinMesh) }
    'download' {
      $profile = Resolve-Model $Model
      $a = @('-Model',$profile.id,'-OutputDir',$OutputDir,'-Threads',"$Threads",'-MinSpeedMBps',"$MinSpeedMBps",'-Proxy',$Proxy,'-Source',$Source)
      if ($OnlyFile) { $a += @('-OnlyFile',$OnlyFile) }
      if ($ProbeOnly) { $a += '-ProbeOnly' }
      Invoke-Downloader $a
    }
    'deploy' { Invoke-DeployNode $Model }
    'status' { Show-Status }
    'all' { Show-Preflight (Get-Preflight); Install-Dependencies; [void](Invoke-JoinMesh); Invoke-DeployNode $Model }
  }
} catch {
  Write-Host "`n[FAILED] $($_.Exception.Message)" -ForegroundColor Red
  exit 1
}
