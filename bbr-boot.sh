#!/bin/bash
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
key=net.ipv4.tcp_congestion_control
current=$(sysctl -n "$key")
echo "当前 TCP 算法: $current"
if [[ $current == bbr ]]; then exit 0; fi
if ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
  modprobe tcp_bbr || echo "模块加载失败，尝试直接启用" >&2
fi
sysctl -w "$key=bbr" || { echo "启用失败，请检查内核支持和宿主机权限" >&2; exit 1; }
[[ $(sysctl -n "$key") == bbr ]] || { echo "BBR 回读验证失败" >&2; exit 1; }
echo "BBR 已生效"
