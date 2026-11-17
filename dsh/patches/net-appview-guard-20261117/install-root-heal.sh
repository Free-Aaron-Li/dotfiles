#!/bin/bash
# install-root-heal.sh — 以 root 身份安装免重启恢复阶梯（由 osascript … with administrator privileges 调用一次）
set -eu
P=/Users/lijc/.files/dsh/patches/net-appview-guard-20261117
DST=/usr/local/libexec/net-heal.sh

/bin/mkdir -p /usr/local/libexec
/usr/bin/install -o root -g wheel -m 755 "$P/net-heal.sh" "$DST"

TMP="$(/usr/bin/mktemp /tmp/net-heal-sudoers.XXXXXX)"
/usr/bin/tee "$TMP" >/dev/null <<'EOF'
# 2026-11-17 断网免重启恢复阶梯：只放行固定脚本 + 固定数字参数
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 0
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 1
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 2
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 3
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 4
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 5
EOF
chmod 0440 "$TMP"
/usr/sbin/visudo -cf "$TMP" >/dev/null
/usr/bin/install -o root -g wheel -m 440 "$TMP" /etc/sudoers.d/net-heal
rm -f "$TMP"

echo "== installed =="
/bin/ls -l "$DST" /etc/sudoers.d/net-heal
echo "== sudoers syntax =="
/usr/sbin/visudo -c | /usr/bin/tail -3
echo "== verify (as lijc) =="
/usr/bin/sudo -u lijc /usr/bin/sudo -n /bin/bash /usr/local/libexec/net-heal.sh 0 && echo "SUDO_NOPASSWD_OK"
