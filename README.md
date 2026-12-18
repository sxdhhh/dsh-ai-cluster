# DSH AI Cluster · 6×RTX 3060 12G 私有加密内网一键部署包

面向 **6 台无公网 IP、RTX 3060 12GB** 的 Windows GPU 机器：Headscale 自建控制面 + Tailscale/WireGuard 私有网状网（固定 `100.x` 地址），节点间 Ray/vLLM 通信走虚拟内网，Cloudflare Tunnel 只负责按需暴露最终 API。

> 本仓库为一体式部署工具包，不包含任何真实预授权 Key、密码、Cloudflare Token 或用户数据。

## 1. 一键入口

下载 Release 中的 `dsh-ai-cluster-v1.0.0.zip`，解压后双击 `cluster.bat`：

```
[1] 环境预检并自动安装依赖（Tailscale 官方安装包；WSL 检测）
[2] 生成/修改 cluster.json（Headscale URL、预授权 Key、节点名、Ray 角色）
[3] 自动加入 Headscale 私有内网（tailscale up，获取 100.x IP）
[4] 选择 3 个模型之一并按 32 线程下载（官方优先，<1MB/s 自动切镜像）
[5] 一键部署本机推理节点（下载校验 → 生成计划 → WSL2/Linux Ray+vLLM）
[6] 查看本机/模型状态
[7] 自测（不下载大模型、不改网络）
```

也支持命令行：

```bat
cluster.bat -Action selftest
cluster.bat -Action download -Model qwen3.5-9b-heretic
cluster.bat -Action join
```

PowerShell 参数：`-Model <id>`、`-Threads 32`、`-MinSpeedMBps 1.0`、`-Proxy auto|none|http://...`、`-Source auto|official|mirror`、`-OutputDir`、`-OnlyFile`、`-ProbeOnly`。

## 2. 可选模型（我们现有的 3 个）

| 菜单 | 模型 ID | 类型 | 文件/大小 | 适配 |
|---|---|---|---|---|
| 1 | `qwen3.5-9b-heretic` | 文本/多模态 LLM | Qwen3.5-9B-heretic-v2 Q4_K_M 5.25GiB + mmproj Q8_0 0.58GiB | 3060 12G 单卡可跑，可做 Ray/vLLM 多副本 |
| 2 | `qwen3-vl-8b-abliterated` | 视觉 LLM | Qwen3-VL-8B-Instruct-abliterated-v2 Q4_K_M 4.69GiB + mmproj Q8_0 0.70GiB | 3060 12G 单卡可跑 |
| 3 | `qwen-image-2.1-turbo-uncensored` | 文生图 | DiT Q4_K 3.91GiB + 文本编码器 Q4_K 4.92GiB + VAE 0.64GiB | stable-diffusion.cpp；12G 建议 `--offload-to-cpu` |

清单在 [`models.json`](models.json)，每个文件带精确字节数与 SHA-256。要换成别的模型，改清单即可。

## 3. 32 线程下载器（已实测）

`scripts/model-downloader.ps1` 零额外依赖（Windows 自带 PowerShell 5.1 + `curl.exe`）：

1. **官方源优先**：先对 `huggingface.co` 做 8 秒 Range 测速；自动探测本地代理 `127.0.0.1:7890`（有则走代理）。
2. 官方源 ≥ `1.00 MB/s`：全程只用官方源，不访问镜像。
3. 官方源低于阈值/不可达：自动切 `hf-mirror.com`，并提示镜像速度。
4. 每个文件按 Range 切成最多 **32 段并发**（`-Threads 32`，实测真正 32 个 curl worker），段落盘、失败单片重试、重跑复用已完成段。
5. 合并前逐段核长度，合并后整文件 SHA-256 与清单比对，通过才原子改名；已存在且哈希正确直接跳过。

实测（2026-12-18，本机已有 mihomo `127.0.0.1:7890`）：

| 模型 | 官方源探测 | 选择 |
|---|---:|---|
| qwen3.5-9b-heretic | 3.72 MB/s | official |
| qwen3-vl-8b-abliterated | 3.00 MB/s | official |
| qwen-image-2.1-turbo-uncensored | 3.33 MB/s | official |

强制 `-Proxy none` 模拟官方不可达：官方 `0.00 MB/s`（超时），自动切镜像（镜像探测 0.22 MB/s），退出码 0。  
真实下载测试：qwen3.5 mmproj 624,229,824 字节，32 路并发平均 **20.2 MB/s**，SHA-256 `1065dae1…564dca` 通过。

## 4. 集群架构

```
       公网用户
          │ HTTPS（只暴露最终入口，加 Access/鉴权）
          ▼
   Cloudflare Tunnel ──► 网关/vLLM OpenAI API（仅选定端口）
                              │
        ┌─────────────────────┴─────────────────────┐
        │        Headscale 私有控制面（Linux）       │
        │   只协调登录/密钥/ACL，不转发业务大流量     │
        └─────────────────────┬─────────────────────┘
                              │ WireGuard 点对点 / 必要时 DERP
   ┌──────────┬──────────┬────┴─────┬──────────┬──────────┐
 gpu-01     gpu-02     gpu-03     gpu-04     gpu-05     gpu-06
 100.64.0.1 … 每台固定 100.x，Tailscale NIC
 Ray head：gpu-01:6379（dashboard 8265，仅内网）
 Ray workers：--address=100.64.0.1:6379
 vLLM/Ray 模型 RPC、NCCL：只绑/走 tailscale0 的 100.x 地址
```

- **控制面**：Headscale 官方 `v0.29.8` Linux x86_64 二进制（校验 SHA-256 后安装），systemd 服务；仅 HTTPS 暴露控制面。
- **入网**：`scripts/cluster.ps1 -Action join` 执行 `tailscale up --login-server=<url> --auth-key=<key> --hostname=<name> --accept-routes=false`，校验拿到 `100.x`。
- **Ray**：`scripts/linux/deploy-node.sh` 安装 `ray[default]` 与 `vllm`，head 绑定 `--node-ip-address=<100.x>`，worker `--address=<rayHead>:6379`。
- **Cloudflare**：Tunnel 只发布最终 OpenAI 兼容入口或经网关鉴权的路由；不要把 Headscale 管理端口、Ray dashboard/GCS、NCCL 端口直接公开。

### 必须知道的技术边界

- **Headscale 没有官方原生 Windows 服务端**。本机当前 `WSL / VirtualMachinePlatform / Hyper-V` 功能均为 Disabled，需要管理员执行 `wsl --install -d Ubuntu` 并**重启**后才能在 WSL2 内运行 Headscale；或放到任意一台 Linux 节点/小 VPS。因此本包没有在这台 Windows 上谎称已启动 Headscale，`deploy-node.sh` 的 WSL/Linux 路径也未能在当前机器实跑。
- vLLM/Ray GPU 推理官方面向 **Linux + NVIDIA CUDA**；Windows 节点需 WSL2 GPU 直通。当前 Windows 本机只有 RTX 4060 8GB，且已按需求只跑生图，不作为 3060 推理节点。
- Tailscale 是 L3 WireGuard 覆盖网：NCCL 可走 100.x 的 TCP，但不是 RDMA/InfiniBand，跨节点张量并行收益取决于是否直连与网卡。**无公网 IP 且双方都是对称 NAT 时会回落 DERP 中继**，延迟不会低于 Cloudflare 边缘；需要至少一个可达公网端点/端口映射或自建 DERP 才能保证点对点。Headscale 仅控制面，不提供高速转发。
- 三套模型是 GGUF 资产：vLLM 对 GGUF/多模态的支持随版本变化；一键脚本已负责下载、校验、Ray/vLLM 环境安装和启动计划，生产跨节点 TP/PP 的 vLLM 启动参数仍需在真实 6 台节点上做一次 smoke test，不应假定 NCCL 自动满速。

## 5. 部署步骤

1. **Linux 控制面**（任选一台常开 Linux/WSL2）：编辑/上传 `scripts/linux/install-headscale.sh`，运行
   `HEADSCALE_PUBLIC_URL=https://headscale.example.com sudo -E bash scripts/linux/install-headscale.sh`
   按输出创建预授权 Key，配置 HTTPS 反代/Tunnel 到 `127.0.0.1:8080`，ACL 参考 `templates/headscale-acl.hujson`。
2. **6 台 3060 Windows**：解压 Release，双击 `cluster.bat`：
   - `[1]` 自动安装 Tailscale（下载官方安装包并校验 Authenticode 签名）并检查 WSL2；
   - `[2]` 填 Headscale URL、预授权 Key、节点名 `gpu-3060-01..06`、第一台 `head` + `rayHeadIp=100.x`，其余 `worker`；
   - 第一台 `[3]` 入网后 `tailscale ip -4` 得 `rayHeadIp`，填到 worker 配置；
   - 每台 `[4]` 选择同一模型下载（32 线程）；
   - `[5]` 在启用 WSL2 的节点生成计划并执行 Linux 依赖/Ray 启动。
3. **暴露最终服务**：只把 vLLM/网关监听的入口加到 Cloudflare Tunnel/现有 dsh 网关，配 Bearer/登录门；ray dashboard 不暴露公网。

## 6. 本机测试记录与限制

- 已验证：`cluster.bat -Action selftest`、三个模型官方优先探测、强制官方不可达时镜像回退、32 并发真实下载+SHA-256。
- 未验证（缺条件）：本机 Windows 未启用 WSL2/Hyper-V，无法运行 Headscale、Tailscale Linux、Ray/vLLM GPU；**没有 6 台 3060 的 IP/SSH/Headscale 控制面访问权**，因此未做真实 6 节点组网/NCCL 压测。脚本对 Linux/WSL 的安装路径已给出但属于待实机验证，报告问题时请附 `cluster.bat -Action status` 输出。

## 7. 本机 dsh-public 当前状态

按用户要求，当前这台 RTX 4060 8GB 机器 **只跑本地生图**：Ollama 已停止且 `llm.autostart=false`，`/v1/models` 只返回 `qwen-image-2.1-turbo-uncensored`，512² 生图 smoke test 成功。模型集群相关任务不再占用本机 LLM。

## 8. 安全

- `cluster.json`（含预授权 Key）与 `models/`、`plans/` 已 `.gitignore`，Release 不含任何真实凭据。
- 预授权 Key 可复用但应设短有效期、使用后撤销；Tailscale 标签 ACL 限制 tag:gpu 只访问所需端口。
- Release 仅提供脚本与清单，模型权重通过官方/镜像 HTTPS 下载并 SHA-256 校验，不内嵌第三方闭源运行时。


## 9. 反向 Agent 隧道（v1.1.0，不走 Tailscale 官方/Headscale）

- 网关新增 `/agent/poll` / `/agent/result` 出站长轮询隧道；其它 Windows 机子只主动拨中心，不需要公网 IP。
- 中心 `config.json.cluster.agentToken` 为共享密钥（至少16位）。
- 每台 3060：复制 `worker-config.example.json` 为 `worker-config.json` 填 agentToken/nodeName/model，双击 `worker-oneclick.bat`：自动装 Node/Ollama、32线程下载导入模型、注册登录自启 Agent 守护。运行后无需手工维护。
- 实测：本机 mock Ollama + worker-agent 反向收到 8 个并发 chat 请求并原路返回；中心 admin 面板可见 agent 节点与模型。真实 6 台 3060 仍需各自执行一次该 BAT（需要配置里的 token）。


### v1.1.1 修正

- 不再要求手动复制/编辑 `worker-config.json`：首次双击 `worker-oneclick.bat` 会交互提示粘贴一次 `agentToken` 和节点名并保存；也可命令行传 `-AgentToken ... -NodeName gpu-3060-01 -Model qwen3.5-9b-heretic`，或设环境变量 `DSH_AGENT_TOKEN`。
- 注意正确文件名是 `worker-config.example.json`（只是示例），不要把它当正式配置；正式配置由脚本自动生成 `worker-config.json`。


### v1.2.0 最终形态

- worker 零配置：管理员在 /panel/nodes 选模型下载专属 BAT，双击即自动部署；模型每人可选不同，每台仅一个 Ollama 模型。
- 数据面：worker 先经 CF HTTPS 长轮询注册；下发网关 UDP 候选+nonce，worker 主动 HELLO 打洞；网关从真实来源固定直连地址。推理请求优先走 AES-256-GCM 加密 UDP 分片/ACK/重传，不再经过 CF；UDP 失败自动回退 CF 长轮询。
- 开机自启：worker 计划任务 AtLogOn+AtStartup；中心 dsh-public、mgcloud 均已 Running。
- 实测：本机 mock Ollama + worker-agent 主动打洞成功，网关日志 agent udp direct，worker 日志 UDP job，chat HTTP 200 121ms，未走 CF。
- 仍为原生 Windows 数据并行 Ollama 副本，不是 vLLM/NCCL 模型切分。


### v1.2.1 补齐第三个生图模型集群节点

- 零配置 BAT 第三选项 qwen-image-2.1-turbo-uncensored：自动下载 Qwen-Image 2.1 Turbo Uncensored 三件套 + stable-diffusion.cpp CUDA12 运行时，本机 sd-cli 出图。
- worker-agent 支持 IMAGE_MODEL/IMAGE_DIR，图片结果 base64 经同一加密 UDP 分片通道回传网关保存为签名 PNG URL；本地 sd-cli 仍作无节点备份。
- 实测：本机 worker-agent 用 C:\\llm\\img 作为远端节点，512 与 256 生图 HTTP 200；稳态日志 UDP job ... /v1/images/generations，访问日志 image-agent gpu-3060-img 256x256 ... 6.2s，未走 CF。
- 一键自动安装 sd 运行时/导入仅在脚本语法和现有模型路径联调，真实 3060 新机未跑。


### v1.3.0 预热常驻与显存加速

- 中心生图改为常驻 sd-server（dsh-image-server 任务，SYSTEM 开机自启）：--eager-load --max-vram 7 --weight-residency-ttl -1 --attn-type diffusion=flash -t 32，启动后立即 256 预热，DiT/VAE 权重常驻专用显存；sd-cli 仅作故障回退。
- 图片 worker：worker-agent --image-model 会用同一套常驻 sd-server（RTX3060 12G --max-vram 10），启动即预热，/sdapi/v1/txt2img 出图经加密 UDP 原路返回；sd-cli 仅回退。
- LLM worker：新 worker-supervisor.ps1 开机/崩溃重启守护；Ollama KEEP_ALIVE=-1、FLASH_ATTENTION=1、NUM_PARALLEL=4、KV_CACHE_TYPE=q8_0、num_batch512；启动即发 1 token 预热，keep_alive=-1 常驻显存，避免首 token 冷启动。
- 本机 RTX4060 8G 实测（独占在线队列）：256 热图约 1.29s，512 约 6.28s，768 约 13.11s，1024 约 24.46s；取样完成 sample 1.09s(256)，GPU 采样时利用率 95–99%，空闲显存驻留约 5.7–6.4GB。8G 总显存放不下 9.47GB 全部权重，max-vram7 保留约 1.5GB 余量；12G worker 预算更大且自动适配。
- worker-supervisor.ps1 与 Ollama 预热流程做了语法/接口实现；真实 3060 机的 Ollama 预热耗时尚未实机测量。
