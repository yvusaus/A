#!/bin/bash
set -e

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 sudo 运行：sudo bash root.sh" >&2
  exit 1
fi

passwd root

mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-root-login.conf <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
EOF

if command -v sshd >/dev/null 2>&1; then
  sshd -t
fi

if command -v systemctl >/dev/null 2>&1; then
  systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
elif command -v service >/dev/null 2>&1; then
  service ssh restart 2>/dev/null || service sshd restart 2>/dev/null || true
fi
