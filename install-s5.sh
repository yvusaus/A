#!/usr/bin/env bash
# S5 一键安装：独立 sing-box SOCKS5 服务（sing-box-s5），与已有节点/保活互不影响。
# 用法（root）：bash install-s5.sh
# 已装过则不覆盖原端口/账号密码，直接打印现有信息（面板里已填的不用改）。
set -euo pipefail

CONF_DIR=/etc/sing-box-s5
CONF="$CONF_DIR/config.json"
UNIT=/etc/systemd/system/sing-box-s5.service

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 运行：sudo bash install-s5.sh" >&2
  exit 1
fi

print_info() {
  local port="$1" user="$2" pass="$3" ip
  ip="$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null || echo '（查不到，填这台机器的公网IP）')"
  echo "===== 填进开机面板「代理管理」 ====="
  echo "协议: socks5"
  echo "主机: $ip"
  echo "端口: $port"
  echo "用户名: $user"
  echo "密码: $pass"
  echo "===================================="
}

# 已安装：复用现有配置，不动凭据
if [ -f "$CONF" ] && command -v python3 >/dev/null 2>&1; then
  read -r PORT USER PASS < <(python3 - "$CONF" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
ib = c["inbounds"][0]
u = ib["users"][0]
print(ib["listen_port"], u["username"], u["password"])
PY
)
  systemctl enable --now sing-box-s5 >/dev/null 2>&1 || true
  echo "S5 已经装过了，没有覆盖原配置。"
  print_info "$PORT" "$USER" "$PASS"
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates openssl iproute2 python3 >/dev/null

if ! command -v sing-box >/dev/null 2>&1; then
  curl -fsSL https://sing-box.app/install.sh | sh
fi
SING_BOX="$(command -v sing-box)"

# 随机空闲端口 20000-60000
while :; do
  PORT=$((20000 + RANDOM % 40001))
  ss -tln | grep -q ":$PORT " || break
done
USER="s5$(openssl rand -hex 4)"
PASS="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24)"

install -d -m 700 "$CONF_DIR"
cat > "$CONF" <<EOF
{
  "log": { "level": "warn" },
  "inbounds": [
    {
      "type": "socks",
      "tag": "s5-in",
      "listen": "::",
      "listen_port": $PORT,
      "users": [ { "username": "$USER", "password": "$PASS" } ]
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ],
  "route": { "final": "direct" }
}
EOF
chmod 600 "$CONF"
"$SING_BOX" check -c "$CONF"

cat > "$UNIT" <<EOF
[Unit]
Description=sing-box SOCKS5 (independent)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$SING_BOX run -c $CONF
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now sing-box-s5

# 本机防火墙放行（ufw 开着才加；云厂商安全组需另行放行该端口）
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow "$PORT/tcp" >/dev/null
fi

sleep 1
EXIT_IP="$(curl -fsS --max-time 15 --socks5-hostname "$USER:$PASS@127.0.0.1:$PORT" https://api.ipify.org || true)"
if [ -n "$EXIT_IP" ]; then
  echo "自测通过，S5 出口 IP: $EXIT_IP"
else
  echo "警告：本机自测没通，查一下 systemctl status sing-box-s5" >&2
fi
echo "提醒：云厂商安全组/防火墙记得放行 TCP $PORT，否则面板连不上。"
print_info "$PORT" "$USER" "$PASS"
