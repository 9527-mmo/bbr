#!/usr/bin/env bash
# BBR 小助手 1.1 | Debian / Ubuntu
set -euo pipefail
key=net.ipv4.tcp_congestion_control
file=/etc/sysctl.d/99-zz-bbr-helper.conf
current(){ sysctl -n "$key"; }
available(){ sysctl -n net.ipv4.tcp_available_congestion_control; }
die(){ echo "错误：$*" >&2; exit 1; }
config(){ printf '# bbr-helper v1 previous=%s\n%s = bbr\n' "$1" "$key"; }
inspect(){
  previous=
  if [[ -e $file || -L $file ]]; then
    [[ -f $file && ! -L $file ]] || die "异常路径 $file"
    previous=$(sed -n '1s/^# bbr-helper v1 previous=//p' "$file")
    [[ $previous =~ ^[a-zA-Z0-9_-]+$ ]] && config "$previous" | cmp -s - "$file" || die "配置已被修改，保留原文件 $file"
  fi
}
status(){
  echo "内核 $(uname -r)    默认队列 $(sysctl -n net.core.default_qdisc 2>/dev/null || echo 未知)"
  echo "当前 TCP 默认算法 $(current)    已注册 $(available)"
  if [[ -f $file ]]; then
    echo "存在助手配置 $file"
    [[ $(current) == bbr ]] || echo "注意：当前算法与预期 BBR 不符，请检查下方配置。"
  fi
  if sockets=$(ss -tinH state established 2>/dev/null); then
    echo "已建立 TCP 连接（全机，按算法计数）"
    printf "%s\n" "$sockets" | awk '/^[[:space:]]+[a-zA-Z0-9_-]+[[:space:]]/ {n[$1]++; c++} END{for(i in n) print i,n[i]; if(!c) print "暂无可识别连接"}' || echo "无法读取连接"
  else echo "无法读取连接，请检查 ss 和权限"
  fi
  echo "相关配置（后加载的设置可能覆盖前面的值）"
  grep -HsE '^[[:space:]]*-?net[./]ipv4[./]tcp_congestion_control[[:space:]]*=' /{usr/lib,usr/local/lib,run,etc}/sysctl.d/*.conf /etc/sysctl.conf || :
}
apply(){
  sysctl -q -w "$key=$1" && [[ $(current) == "$1" ]]
}
action=${1:-on}
if [[ $action == menu ]]; then
  status
  printf '\n1) 开启 BBR 并保存\n2) 临时开启 BBR\n3) 还原助手修改\n4) 查看状态\n0) 退出\n'
  read -rp '请选择 [0] ' action
fi
case "$action" in
  0|'') exit 0;;
  4|status) status; exit 0;;
  1|on|2|try|3|undo) ;;
  *) die "用法：bash bbr.sh [menu|status|try|on|undo]";;
esac
((EUID==0)) || die "请使用 sudo bash bbr.sh $action"
exec 9>/run/bbr-helper.lock
flock -n 9 || die "另一个操作正在执行"
state=/run/bbr-helper.previous
inspect
old=$(current)
[[ $old =~ ^[a-zA-Z0-9_-]+$ ]] || die "无法读取原算法"
if [[ -f $state && -z $previous ]]; then
  previous=$(cat "$state")
  [[ $previous =~ ^[a-zA-Z0-9_-]+$ ]] || die "临时记录异常"
fi
if [[ $action == 3 || $action == undo ]]; then
  [[ -n $previous ]] || die "没有助手记录，未改动系统"
  apply "$previous" || die "恢复失败，已保留记录"
  rm -f -- "$file" "$state"
  echo "已恢复 $previous，其他配置保持原样。"
  exit
fi
if [[ " $(available) " != *" bbr "* ]]; then
  modprobe tcp_bbr || die "无法加载 tcp_bbr，请检查当前内核模块"
fi
[[ " $(available) " == *" bbr "* ]] || die "内核未注册 BBR"
previous=${previous:-$old}
if [[ ! -f $file ]]; then
  printf '%s\n' "$previous" > "$state"
fi
apply bbr || die "未能启用 BBR，请检查权限及当前状态"
if [[ $action == 1 || $action == on ]]; then
  if [[ ! -f $file ]]; then
    trap 'rm -f -- "${tmp:-}"; apply "$old" || echo "请手动检查当前算法" >&2' EXIT
    tmp=$(mktemp "$file.XXXXXX")
    config "$previous" > "$tmp"
    chmod 644 "$tmp"
    mv -T "$tmp" "$file"
    trap - EXIT
  fi
  rm -f -- "$state"
  echo "已保存，重启后请运行 status 核对。"
else
  echo "本次仅设置运行时参数，已有启动配置不变。"
fi
echo "BBR 已设为默认。重新连接后检查实际算法，旧连接可能继续使用原算法。"
status
