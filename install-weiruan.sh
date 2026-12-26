#!/usr/bin/env bash
# 微软云专用 一键安装（定版）：基础组件 -> BBR+TCP调优(16MB) -> VLESS节点10010
# -> socat保活(原参数) -> S5代理 -> weiruan管理命令 -> 自测 -> 打印链接和S5信息
# 用法（Debian 12/13，root）：bash install-weiruan.sh
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行：sudo bash install-weiruan.sh" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

echo "=== 1. 基础组件 ==="
apt-get update -qq
apt-get install -y -qq curl wget socat iptables ca-certificates openssl python3 python3-cryptography iproute2 >/dev/null
echo APT_OK

echo "=== 2. BBR + TCP 调优 ==="
printf "net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n" > /etc/sysctl.d/99-bbr.conf
printf "net.core.rmem_max=16777216\nnet.core.wmem_max=16777216\nnet.ipv4.tcp_rmem=4096 87380 16777216\nnet.ipv4.tcp_wmem=4096 65536 16777216\nnet.ipv4.tcp_slow_start_after_idle=0\n" > /etc/sysctl.d/99-tcp-tune.conf
modprobe tcp_bbr 2>/dev/null || true
sysctl --system >/dev/null 2>&1 || true
echo "拥塞控制: $(cat /proc/sys/net/ipv4/tcp_congestion_control)"

echo "=== 3. sing-box 节点 (VLESS+Reality+Vision+xudp, 10010) ==="
curl -fsSL https://sing-box.app/install.sh | sh
sing-box version | head -1
UUID=$(sing-box generate uuid)
KEYPAIR=$(sing-box generate reality-keypair)
PRIVATE_KEY=$(echo "$KEYPAIR" | awk -F': ' '/PrivateKey/{print $2}')
PUBLIC_KEY=$(echo "$KEYPAIR" | awk -F': ' '/PublicKey/{print $2}')
SHORT_ID=$(sing-box generate rand --hex 8)
mkdir -p /etc/sing-box
cat > /etc/sing-box/config.json <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "inbounds": [{
    "type": "vless", "tag": "vless-reality-in",
    "listen": "::", "listen_port": 10010,
    "users": [{ "name": "primary", "uuid": "$UUID", "flow": "xtls-rprx-vision" }],
    "tls": { "enabled": true, "server_name": "azure.microsoft.com",
      "reality": { "enabled": true,
        "handshake": { "server": "azure.microsoft.com", "server_port": 443 },
        "private_key": "$PRIVATE_KEY", "short_id": ["$SHORT_ID"] } }
  }],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF
chown root:sing-box /etc/sing-box/config.json 2>/dev/null || true
chmod 640 /etc/sing-box/config.json
sing-box check -c /etc/sing-box/config.json && echo CONFIG_OK
systemctl enable sing-box >/dev/null 2>&1 || true
systemctl restart sing-box

echo "=== 4. socat 保活 (10010->10011, 原参数) ==="
printf "net.ipv4.tcp_keepalive_time=60\nnet.ipv4.tcp_keepalive_intvl=30\nnet.ipv4.tcp_keepalive_probes=3\n" > /etc/sysctl.d/99-keepalive.conf
sysctl --system >/dev/null 2>&1 || true
cat > /etc/systemd/system/socat-keepalive.service <<'UNIT'
[Unit]
Description=Socat KeepAlive
After=network.target
[Service]
ExecStartPre=-/usr/bin/env iptables -t nat -D PREROUTING -p tcp --dport 10010 -j REDIRECT --to-ports 10011
ExecStartPre=/usr/bin/env iptables -t nat -A PREROUTING -p tcp --dport 10010 -j REDIRECT --to-ports 10011
ExecStart=/usr/bin/socat TCP4-LISTEN:10011,fork,reuseaddr,keepalive,keepidle=60,keepintvl=180,keepcnt=127 TCP4:127.0.0.1:10010
ExecStopPost=-/usr/bin/env iptables -t nat -D PREROUTING -p tcp --dport 10010 -j REDIRECT --to-ports 10011
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable socat-keepalive >/dev/null 2>&1 || true
systemctl restart socat-keepalive

echo "=== 5. S5 代理 (独立服务, 随机端口账号密码) ==="
SING_BOX="$(command -v sing-box)"
if [ -f /etc/sing-box-s5/config.json ]; then
  echo "S5 已存在，不覆盖原端口/凭据"
else
  while :; do PORT=$((20000 + RANDOM % 40001)); ss -tln | grep -q ":$PORT " || break; done
  S5USER="s5$(openssl rand -hex 4)"
  S5PASS="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24)"
  install -d -m 700 /etc/sing-box-s5
  cat > /etc/sing-box-s5/config.json <<EOF
{
  "log": { "level": "warn" },
  "inbounds": [{ "type": "socks", "tag": "s5-in", "listen": "::", "listen_port": $PORT,
    "users": [ { "username": "$S5USER", "password": "$S5PASS" } ] }],
  "outbounds": [ { "type": "direct", "tag": "direct" } ],
  "route": { "final": "direct" }
}
EOF
  chmod 600 /etc/sing-box-s5/config.json
  "$SING_BOX" check -c /etc/sing-box-s5/config.json
  cat > /etc/systemd/system/sing-box-s5.service <<EOF
[Unit]
Description=sing-box SOCKS5 (independent)
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=$SING_BOX run -c /etc/sing-box-s5/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
fi
systemctl enable --now sing-box-s5 >/dev/null 2>&1 || systemctl restart sing-box-s5

echo "=== 6. weiruan 管理命令 ==="
cat > /usr/local/bin/weiruan <<'WEIRUAN_EOF'
#!/bin/bash
case "$1" in
  status|"")
    echo "=== 服务状态 ==="
    systemctl status sing-box socat-keepalive --no-pager -l | head -30
    echo "=== 端口 ==="
    ss -ltnp | grep -E ':(10010|10011) '
    echo "=== 保活转发规则 ==="
    iptables -t nat -S PREROUTING | grep 10010 || echo "无规则"
    echo "=== BBR ==="
    sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control
    ;;
  restart)
    systemctl restart sing-box socat-keepalive
    sleep 2
    systemctl is-active sing-box socat-keepalive
    ;;
  stop)
    systemctl stop socat-keepalive sing-box
    echo stopped
    ;;
  start)
    systemctl start sing-box socat-keepalive
    sleep 2
    systemctl is-active sing-box socat-keepalive
    ;;
  log)
    journalctl -u sing-box -f --no-pager
    ;;
  check)
    sing-box check -c /etc/sing-box/config.json && echo CONFIG_OK
    sing-box version | head -1
    ;;
  config)
    cat /etc/sing-box/config.json
    ;;
  link)
    python3 - <<'PY'
import json, base64, subprocess
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives import serialization
c=json.load(open('/etc/sing-box/config.json'))
ib=c['inbounds'][0]; u=ib['users'][0]['uuid']; r=ib['tls']['reality']
priv=base64.urlsafe_b64decode(r['private_key']+'==')
pub=X25519PrivateKey.from_private_bytes(priv).public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
pbk=base64.urlsafe_b64encode(pub).decode().rstrip('=')
sid=r['short_id'][0]; sni=ib['tls']['server_name']; port=ib['listen_port']
ip=subprocess.check_output(['curl','-s','-4','--max-time','5','ifconfig.me']).decode().strip()
name='VLESS+Reality'
for _url in ('https://ipinfo.io/country','http://ip-api.com/line/?fields=countryCode'):
    try:
        cc=subprocess.check_output(['curl','-s','--max-time','5',_url]).decode().strip().upper()
        if len(cc)==2 and cc.isalpha():
            name=''.join(chr(0x1F1E6+ord(ch)-65) for ch in cc)
            break
    except Exception:
        pass
print(f"vless://{u}@{ip}:{port}?encryption=none&security=reality&sni={sni}&fp=chrome&pbk={pbk}&sid={sid}&type=tcp&flow=xtls-rprx-vision&packetEncoding=xudp&allowInsecure=1#{name}")
import os
if os.path.exists('/etc/sing-box-s5/config.json'):
    s=json.load(open('/etc/sing-box-s5/config.json'))
    ib2=s['inbounds'][0]; user=ib2['users'][0]
    print("=== S5 代理 ===")
    print(f"协议: socks5")
    print(f"IP: {ip}")
    print(f"端口: {ib2['listen_port']}")
    print(f"用户名: {user['username']}")
    print(f"密码: {user['password']}")
PY
    ;;
  s5)
    python3 - <<'PY'
import json, subprocess, os
if not os.path.exists('/etc/sing-box-s5/config.json'):
    print("未安装 S5")
else:
    s=json.load(open('/etc/sing-box-s5/config.json'))
    ib=s['inbounds'][0]; user=ib['users'][0]
    ip=subprocess.check_output(['curl','-s','-4','--max-time','5','ifconfig.me']).decode().strip()
    print("=== S5 代理 ===")
    print(f"协议: socks5")
    print(f"IP: {ip}")
    print(f"端口: {ib['listen_port']}")
    print(f"用户名: {user['username']}")
    print(f"密码: {user['password']}")
PY
    ;;
  passwd|uuid)
    cp /etc/sing-box/config.json /etc/sing-box/config.json.bak
    python3 - <<'PY'
import json, uuid
p='/etc/sing-box/config.json'; c=json.load(open(p))
c['inbounds'][0]['users'][0]['uuid']=str(uuid.uuid4())
json.dump(c,open(p,'w'),indent=2)
print('UUID changed')
PY
    chown root:sing-box /etc/sing-box/config.json; chmod 640 /etc/sing-box/config.json
    sing-box check -c /etc/sing-box/config.json && systemctl restart sing-box && sleep 2 && systemctl is-active sing-box
    echo "新链接："
    "$0" link
    ;;
  update)
    echo "当前版本: $(sing-box version | head -1)"
    rm -rf /tmp/sing-box-backup /tmp/sing-box-s5-backup
    cp -a /etc/sing-box /tmp/sing-box-backup 2>/dev/null || true
    cp -a /etc/sing-box-s5 /tmp/sing-box-s5-backup 2>/dev/null || true
    curl -fsSL https://sing-box.app/install.sh | sh
    rm -rf /etc/sing-box /etc/sing-box-s5
    cp -a /tmp/sing-box-backup /etc/sing-box 2>/dev/null || true
    cp -a /tmp/sing-box-s5-backup /etc/sing-box-s5 2>/dev/null || true
    sing-box check -c /etc/sing-box/config.json && echo CONFIG_OK
    if [ -f /etc/sing-box-s5/config.json ]; then sing-box check -c /etc/sing-box-s5/config.json && echo S5_CONFIG_OK; fi
    systemctl restart sing-box
    if [ -f /etc/sing-box-s5/config.json ]; then systemctl restart sing-box-s5; fi
    sleep 2
    systemctl is-active sing-box
    echo "更新后版本: $(sing-box version | head -1)"
    ;;
  uninstall)
    systemctl disable --now sing-box sing-box-s5 2>/dev/null || true
    rm -rf /etc/sing-box /etc/sing-box-s5 /tmp/sing-box-backup /tmp/sing-box-s5-backup
    rm -f /etc/systemd/system/sing-box-s5.service "$(command -v sing-box 2>/dev/null)" /usr/local/bin/weiruan
    systemctl daemon-reload
    echo "sing-box 节点和 S5 已卸载（保活/调优/基础组件保留）"
    ;;
  *)
    echo "用法: weiruan [status|restart|start|stop|log|check|config|link|s5|passwd|update|uninstall]"
    ;;
esac
WEIRUAN_EOF
chmod +x /usr/local/bin/weiruan

sleep 2
echo "=== 服务状态 ==="
echo "sing-box: $(systemctl is-active sing-box) / socat保活: $(systemctl is-active socat-keepalive) / S5: $(systemctl is-active sing-box-s5)"
IP=$(curl -fsS --max-time 10 https://api.ipify.org || curl -s -4 --max-time 5 ifconfig.me || echo "查不到公网IP")
echo "=== 自测（经公网IP+保活） ==="
cat > /tmp/client-test.json <<TESTEOF
{ "log": {"level":"error"},
  "inbounds": [{ "type":"mixed","tag":"in","listen":"127.0.0.1","listen_port":18080 }],
  "outbounds": [{ "type":"vless","tag":"out","server":"$IP","server_port":10010,
    "uuid":"$UUID","flow":"xtls-rprx-vision","packet_encoding":"xudp",
    "tls":{"enabled":true,"server_name":"azure.microsoft.com","insecure":true,
      "utls":{"enabled":true,"fingerprint":"chrome"},
      "reality":{"enabled":true,"public_key":"$PUBLIC_KEY","short_id":"$SHORT_ID"}}} ] }
TESTEOF
sing-box run -c /tmp/client-test.json >/tmp/client-test.log 2>&1 &
TEST_PID=$!
sleep 2
curl -sS -m 15 -x socks5h://127.0.0.1:18080 -o /dev/null -w "SELFTEST TCP google: %{http_code}\n" https://www.google.com/ || echo TCP_GOOGLE_FAILED
python3 - <<'PYEOF'
import socket, struct
s=socket.create_connection(("127.0.0.1",18080),timeout=10)
s.sendall(b"\x05\x01\x00"); s.recv(2)
s.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00")
resp=s.recv(10)
relay=("127.0.0.1", struct.unpack(">H", resp[8:10])[0])
q=b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"
pkt=b"\x00\x00\x00\x01"+socket.inet_aton("8.8.8.8")+struct.pack(">H",53)+q
u=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); u.settimeout(10)
u.sendto(pkt,relay)
try:
    data,_=u.recvfrom(2048); print("SELFTEST UDP DNS reply bytes:",len(data))
except Exception as e:
    print("SELFTEST UDP FAILED:",e)
PYEOF
kill $TEST_PID 2>/dev/null || true
rm -f /tmp/client-test.json /tmp/client-test.log
echo ""
echo "===== 节点链接 ====="
FLAG=$(for u in https://ipinfo.io/country 'http://ip-api.com/line/?fields=countryCode'; do curl -s --max-time 5 "$u"; echo; done | python3 -c "import sys;cc=[l.strip().upper() for l in sys.stdin if len(l.strip())==2 and l.strip().isalpha()];print(''.join(chr(0x1F1E6+ord(c)-65) for c in cc[0]) if cc else 'VLESS+Reality')" 2>/dev/null)
[ -n "$FLAG" ] || FLAG='VLESS+Reality'
echo "vless://$UUID@$IP:10010?encryption=none&security=reality&sni=azure.microsoft.com&fp=chrome&pbk=$PUBLIC_KEY&sid=$SHORT_ID&type=tcp&flow=xtls-rprx-vision&packetEncoding=xudp&allowInsecure=1#$FLAG"
echo ""
weiruan s5 || true
echo ""
echo "提醒：云厂商安全组放行 TCP 10010 和上面 S5 的端口。以后查链接+S5：weiruan link"
echo ALL_DONE
