#!/bin/bash
set -euo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
[[ $EUID == 0 && -d /run/systemd/system ]] || { echo "需要 root 和运行中的 systemd" >&2; exit 1; }
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT
cat >"$dir/check" <<'CHECK'
#!/bin/bash
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
key=net.ipv4.tcp_congestion_control
current=$(sysctl -n "$key")
if [[ $current == bbr ]]; then exit 0; fi
echo "当前 TCP 算法: $current"
if ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
  modprobe tcp_bbr || echo "模块加载失败，尝试直接启用" >&2
fi
sysctl -w "$key=bbr" || { echo "启用失败，请检查内核支持和宿主机权限" >&2; exit 1; }
[[ $(sysctl -n "$key") == bbr ]] || { echo "BBR 回读验证失败" >&2; exit 1; }
echo "BBR 已生效"

CHECK
bash "$dir/check"
install -Dm755 "$dir/check" /usr/local/sbin/bbr-lock
echo 'tcp_bbr' >"$dir/modules"
echo 'net.ipv4.tcp_congestion_control = bbr' >"$dir/sysctl"
install -Dm644 "$dir/modules" /etc/modules-load.d/bbr-lock.conf
install -Dm644 "$dir/sysctl" /etc/sysctl.d/99-zz-bbr-lock.conf
cat >"$dir/bbr-lock.service" <<'UNIT'
[Unit]
Description=Restore TCP BBR if changed
After=systemd-modules-load.service systemd-sysctl.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bbr-lock

[Install]
WantedBy=multi-user.target
UNIT
cat >"$dir/bbr-lock.timer" <<'UNIT'
[Unit]
Description=Check TCP BBR every minute

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
AccuracySec=1s

[Install]
WantedBy=timers.target
UNIT
install -m644 "$dir"/bbr-lock.* /etc/systemd/system/
systemctl daemon-reload
systemctl enable bbr-lock.service bbr-lock.timer
systemctl restart bbr-lock.service
systemctl restart bbr-lock.timer
systemctl is-active --quiet bbr-lock.timer
[[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]]
echo "BBR 已启用，开机恢复和每分钟检查已开启"
