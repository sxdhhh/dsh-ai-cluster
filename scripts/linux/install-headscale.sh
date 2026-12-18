#!/usr/bin/env bash
# Headscale v0.29.8 控制面安装脚本（Debian/Ubuntu x86_64，root）
# 注意：Headscale 官方只提供 Linux 二进制；Windows 请用 WSL2 Ubuntu 或独立 Linux VPS/节点运行本脚本。
# 用法： HEADSCALE_PUBLIC_URL=https://headscale.example.com sudo -E bash scripts/linux/install-headscale.sh
set -euo pipefail
VERSION="0.29.8"
BASE="https://github.com/juanfont/headscale/releases/download/v${VERSION}"
PUBLIC_URL="${HEADSCALE_PUBLIC_URL:-https://headscale.example.com}"
if [ "$(id -u)" -ne 0 ]; then echo "请用 root / sudo 运行"; exit 1; fi
case "$(uname -m)" in x86_64|amd64) ;; *) echo "当前仅打包 x86_64 二进制"; exit 1;; esac

export DEBIAN_FRONTEND=noninteractive
if command -v apt-get >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates
elif command -v dnf >/dev/null 2>&1; then
  dnf install -y -q curl ca-certificates
fi

mkdir -p /opt/headscale /etc/headscale /var/lib/headscale /var/log/headscale
cd /tmp
echo "[1/5] 下载 Headscale ${VERSION} 官方二进制与校验文件..."
curl -fL --retry 4 --retry-delay 2 -o "headscale_${VERSION}_linux_amd64" "${BASE}/headscale_${VERSION}_linux_amd64"
curl -fL --retry 4 --retry-delay 2 -o checksums.txt "${BASE}/checksums.txt"
want="$(grep "headscale_${VERSION}_linux_amd64$" checksums.txt | awk '{print $1}')"
got="$(sha256sum "headscale_${VERSION}_linux_amd64" | awk '{print $1}')"
if [ -z "$want" ] || [ "$want" != "$got" ]; then echo "Headscale SHA-256 校验失败"; exit 1; fi
install -m 0755 "headscale_${VERSION}_linux_amd64" /opt/headscale/headscale

echo "[2/5] 生成配置（server_url=${PUBLIC_URL}）..."
if [ ! -f /etc/headscale/config.yaml ]; then
  curl -fL --retry 4 -o /etc/headscale/config.yaml "https://raw.githubusercontent.com/juanfont/headscale/v${VERSION}/config-example.yaml"
  sed -i "s|^server_url:.*|server_url: ${PUBLIC_URL}|" /etc/headscale/config.yaml
  sed -i 's|^listen_addr:.*|listen_addr: 0.0.0.0:8080|' /etc/headscale/config.yaml
  sed -i 's|^grpc_listen_addr:.*|grpc_listen_addr: 127.0.0.1:50443|' /etc/headscale/config.yaml
  sed -i 's|^metrics_listen_addr:.*|metrics_listen_addr: 127.0.0.1:9090|' /etc/headscale/config.yaml
fi

echo "[3/5] 安装 systemd 服务..."
cat >/etc/systemd/system/headscale.service <<'EOF'
[Unit]
Description=Headscale private mesh control server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/headscale/headscale serve
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now headscale
sleep 2
systemctl --no-pager --full status headscale | head -n 8 || true

echo "[4/5] 创建管理员用户与预授权 Key（仅首次）..."
if ! /opt/headscale/headscale users list 2>/dev/null | grep -qw admin; then
  /opt/headscale/headscale users create admin
fi
USER_ID="$(/opt/headscale/headscale users list 2>/dev/null | awk '$2=="admin"{print $1; exit}')"
if [ -n "${USER_ID:-}" ]; then
  echo "一次性创建可复用预授权 Key（复制到各节点 cluster.json，勿公开）："
  /opt/headscale/headscale preauthkeys create --user "$USER_ID" --reusable --expiration 24h || true
fi

echo "[5/5] 完成。"
echo "控制面本地监听 0.0.0.0:8080；公网必须用 HTTPS 反向代理/Tunnel 暴露 ${PUBLIC_URL}，并让 Tailscale 客户端能访问。"
echo "Cloudflare Tunnel 只应发布 Headscale 控制面与最终受保护的推理入口，不要把 Ray/NCCL/Tailscale 控制端口直接公开。"
