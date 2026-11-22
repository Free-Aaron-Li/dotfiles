#!/bin/bash
# net-heal-install.sh — 部署「免重启网络恢复阶梯」到 root 侧
#
# 为什么要有两份：
#   ~/.files/dsh/bin/net-heal.sh   = 源码/主副本（用户可写，方便改）
#   /usr/local/libexec/net-heal.sh = 部署副本（root:wheel 755，**必须不可被用户改写**）
#   sudoers 放行的是部署副本 ⇒ 若放行的是用户可写路径，任何进程改一下就能拿到 root。
#
# 用法:
#   bash ~/.files/dsh/bin/net-heal-install.sh           # 部署/更新（弹一次管理员密码）
#   bash ~/.files/dsh/bin/net-heal-install.sh --check    # 只检查：sudo 是否通、两副本是否一致
set -eu

SRC="$(cd "$(dirname "$0")" && pwd)/net-heal.sh"
DST=/usr/local/libexec/net-heal.sh
SUDOERS=/etc/sudoers.d/net-heal
U="$(id -un)"

[ -f "$SRC" ] || { echo "缺少源码 $SRC"; exit 2; }
[ "$U" = "lijc" ] || { echo "本机用户不是 lijc（当前 ${U}），请先改脚本里的用户名"; exit 2; }

if [ "${1:-}" = "--check" ]; then
  echo "-- 部署副本 --"
  ls -l "$DST" "$SUDOERS" 2>/dev/null || echo "未安装"
  echo "-- sha256（应一致）--"
  shasum -a 256 "$SRC" "$DST" 2>/dev/null | awk '{print substr($1,1,20), $2}'
  echo "-- sudo -n 探活 --"
  if sudo -n /bin/bash "$DST" 0 >/dev/null 2>&1; then echo "OK: sudo -n 可用（阶梯可被看门脚本调用）"; else echo "FAIL: sudo -n 不可用"; fi
  exit 0
fi

# 生成 root 侧安装脚本（内容可审阅，随后经 osascript 以管理员权限执行一次）
T="$(mktemp /tmp/net-heal-install.XXXXXX.sh)"
trap 'rm -f "$T"' EXIT
cat >"$T" <<EOF
#!/bin/bash
set -eu
/usr/bin/install -d -o root -g wheel -m 755 /usr/local/libexec
/usr/bin/install -o root -g wheel -m 755 "$SRC" "$DST"
C=\$(/usr/bin/mktemp /tmp/net-heal-sudoers.XXXXXX)
/usr/bin/tee "\$C" >/dev/null <<'SUD'
# 2026-11-17 断网免重启恢复阶梯：只放行固定脚本 + 固定数字参数，无任意命令执行面
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 0
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 1
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 2
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 3
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 4
lijc ALL=(root) NOPASSWD: /bin/bash /usr/local/libexec/net-heal.sh 5
SUD
/usr/bin/chmod 0440 "\$C"
/usr/sbin/visudo -cf "\$C" >/dev/null
/usr/bin/install -o root -g wheel -m 440 "\$C" "$SUDOERS"
/usr/bin/rm -f "\$C"
echo "== 已部署 =="
/usr/bin/ls -l "$DST" "$SUDOERS"
EOF
chmod 700 "$T"

echo "即将部署到 $DST 并写入 ${SUDOERS}（会弹一次管理员密码）…"
osascript -e "do shell script \"/bin/bash $T\" with administrator privileges"
echo
bash "$0" --check
