#!/usr/bin/env bash
# Linux/WSL2 GPU 节点依赖与 Ray/vLLM 启动脚本（实验性，需要在真实 Linux+CUDA 节点验证）
# 用法： bash scripts/linux/deploy-node.sh deploy <model-id> [threads]
# 环境变量：RAY_ROLE=head|worker  RAY_HEAD_IP=100.x.x.x  RAY_NODE_IP=自动取 tailscale0 的 100.x
#           PIP_INDEX_URL（可选国内镜像，例如 https://pypi.tuna.tsinghua.edu.cn/simple）
set -euo pipefail
ACTION="${1:-deploy}"
MODEL_ID="${2:-qwen3.5-9b-heretic}"
THREADS="${3:-32}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
STATE_DIR="/opt/dsh-ai-cluster"
VENV="${STATE_DIR}/venv"

if [ "$(id -u)" -ne 0 ]; then echo "请用 root 运行（WSL 用 -u root）"; exit 1; fi
if ! command -v nvidia-smi >/dev/null 2>&1; then echo "未检测到 nvidia-smi：需要 Linux/WSL2 NVIDIA GPU 直通"; exit 1; fi
if [ "$ACTION" = "plan" ]; then nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader; exit 0; fi

export DEBIAN_FRONTEND=noninteractive
echo "[1/4] 安装基础依赖..."
if command -v apt-get >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq python3 python3-venv python3-pip curl ca-certificates iproute2
fi
if ! command -v tailscale >/dev/null 2>&1; then
  echo "未找到 tailscale：请先加入 Headscale 私有内网（Windows 由 cluster.bat -Action join，Linux 用 tailscale up --login-server ... --auth-key ...）"
  exit 1
fi
NODE_IP="${RAY_NODE_IP:-$(ip -4 addr show tailscale0 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2);print $2;exit}')}"
if [[ ! "$NODE_IP" =~ ^100\. ]]; then echo "tailscale0 上没有 100.x 地址（当前：${NODE_IP:-空}）；先连接私有内网"; exit 1; fi
echo "节点 Tailscale IP: $NODE_IP；GPU: $(nvidia-smi --query-gpu=name --format=csv,noheader | head -n1)"

echo "[2/4] 创建 Python venv 并安装 Ray + vLLM（首次较慢）..."
mkdir -p "$STATE_DIR"
if [ ! -x "$VENV/bin/python" ]; then python3 -m venv "$VENV"; fi
"$VENV/bin/pip" install -q --upgrade pip wheel
"$VENV/bin/pip" install -q "ray[default]" vllm
"$VENV/bin/python" -c 'import ray,vllm,torch; print("ray",ray.__version__,"vllm",vllm.__version__,"torch",torch.__version__,"cuda",torch.cuda.is_available())'

echo "[3/4] 启动/加入 Ray 集群（节点间流量只走 100.x WireGuard 地址）..."
ROLE="${RAY_ROLE:-worker}"
HEAD_IP="${RAY_HEAD_IP:-}"
"$VENV/bin/ray" stop --force >/dev/null 2>&1 || true
if [ "$ROLE" = "head" ]; then
  "$VENV/bin/ray" start --head --node-ip-address="$NODE_IP" --port=6379 --dashboard-host=0.0.0.0 --num-cpus="$THREADS" --block=false
else
  if [[ ! "$HEAD_IP" =~ ^100\. ]]; then echo "worker 需要 RAY_HEAD_IP=100.x.x.x"; exit 1; fi
  "$VENV/bin/ray" start --address="${HEAD_IP}:6379" --node-ip-address="$NODE_IP" --num-cpus="$THREADS" --block=false
fi

echo "[4/4] Ray 状态..."
"$VENV/bin/ray" status || true
cat <<EOF

部署阶段完成：依赖、Tailscale 100.x、Ray 节点已就绪。
模型：${MODEL_ID}；下载目录：${ROOT}/models/models/${MODEL_ID}（由 Windows 端 cluster.bat 32 线程下载并 SHA-256 校验）
请在 Ray head 上按 plans/plan-${MODEL_ID}.json 启动对应 vLLM/stable-diffusion.cpp 服务；本脚本不擅自对未知架构启用跨节点 tensor parallel。
NCCL 直连前提：节点间 100.x 可直连；若 tailscale status 显示 relay/DERP，延迟会变高，需要公网 DERP/端口映射。
EOF
