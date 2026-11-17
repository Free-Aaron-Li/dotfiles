#!/bin/bash
# net-heal.sh — 免重启网络恢复阶梯（root 专用）
# 由 net-guard.sh 经 `sudo -n /bin/bash /usr/local/libexec/net-heal.sh <rung>` 调用。
# 每一级只做一件事；调用方负责在每级之后复检（App 视角 nscurl + direct + gateway）。
#
# 授权面：/etc/sudoers.d/net-heal 只放行本文件 + 数字参数 0..5，不留任意命令执行。
#
# 0 = 空动作（仅用于探测 sudo 是否已授权）
# 1 = 刷新 DNS 缓存 / 重启 mDNSResponder（最轻，不动接口）
# 2 = 向 DHCP 续租（重建 en0 配置，常能重置系统的网络路径状态）
# 3 = 重启网络扩展会话 nesessionmanager（Little Snitch / 卡巴 IDS / 应用防火墙 都挂它下面）
# 4 = 网络服务停用→启用（等价于「系统设置 → 网络」里那个开关）
# 5 = en0 down→up + 续租（接口层重置）
set -u

rung="${1:-}"

case "$rung" in
  0)
    exit 0
    ;;
  1)
    /usr/bin/dscacheutil -flushcache
    /usr/bin/killall -HUP mDNSResponder 2>/dev/null || true
    ;;
  2)
    /usr/sbin/ipconfig set en0 DHCP
    ;;
  3)
    /bin/launchctl kickstart -k system/com.apple.nesessionmanager
    ;;
  4)
    /usr/sbin/networksetup -setnetworkserviceenabled "Wi-Fi" off
    sleep 3
    /usr/sbin/networksetup -setnetworkserviceenabled "Wi-Fi" on
    ;;
  5)
    /sbin/ifconfig en0 down
    sleep 2
    /sbin/ifconfig en0 up
    sleep 1
    /usr/sbin/ipconfig set en0 DHCP
    ;;
  *)
    echo "usage: net-heal.sh <0|1|2|3|4|5>" >&2
    exit 64
    ;;
esac
exit 0
