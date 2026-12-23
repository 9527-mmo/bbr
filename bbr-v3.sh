#!/bin/bash
# Debian amd64, systemd + GRUB. Install once as root. Automatically reboots once per new kernel after checks.
set -euo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
die(){ echo "$*" >&2; exit 1; }
nic(){ ip -4 route show default | awk '/^default/ && !n {for(i=1;i<NF;i++)if($i=="dev"){print $(i+1);n=1;break}}'; }
state=/var/lib/bbr-v3
confirm_boot(){
  if [[ -s $state/pending && $(<"$state/pending") == "$(uname -r)" ]]; then
    mv "$state/pending" "$state/confirmed"
  fi
}
activate(){
  local running
  running=$(uname -r)
  confirm_boot
  [[ ! -e $state/pending ]] || die "Previous reboot pending or failed. Inspect $state/pending and GRUB. No repeat reboot."
  if [[ $running == "$k" ]]; then echo "Target kernel active. No reboot."; return; fi
  [[ ! -s $state/confirmed || $(<"$state/confirmed") != "$k" ]] || die "Previously booted this kernel. Respecting rollback."
  [[ ! -e $state/attempted-$k ]] || die "Already attempted $k. No repeat reboot."
  grub-reboot 0
  grub-editenv /boot/grub/grubenv list | grep -Fx 'next_entry=0' >/dev/null || die "GRUB next_entry verification failed"
  printf '%s\n' "$k" >"$state/pending"
  touch "$state/attempted-$k"
  echo "Verified settings. Rebooting from $running into $k."
  sync
  systemctl reboot
}
apply(){
  local dev tree parent updated
  for name in tcp_bbr sch_fq; do modprobe "$name" 2>/dev/null || :; done
  sysctl -q -p /etc/sysctl.d/99-zz-bbr-lock.conf
  [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] || die "BBR unavailable"
  dev=$(nic)
  [[ -n $dev ]] || die "No default IPv4 route. Timer will retry."
  tree=$(tc qdisc show dev "$dev")
  if grep -q '^qdisc mq .* root' <<<"$tree"; then
    mapfile -t parents < <(awk '$4=="parent" && $5 ~ /^[0-9a-f]*:[0-9a-f]+$/ {print $5}' <<<"$tree")
    (( ${#parents[@]} )) || die "No mq leaves"
    for parent in "${parents[@]}"; do
      case $(awk -v p="$parent" '$4=="parent" && $5==p {print $2}' <<<"$tree") in
        fq) continue ;;
        fq_codel|pfifo_fast) tc qdisc replace dev "$dev" parent "$parent" fq ;;
        *) die "Preserving custom qdisc on $dev $parent" ;;
      esac
    done
    updated=$(tc qdisc show dev "$dev")
    for parent in "${parents[@]}"; do
      grep -Fq "fq " <<<"$updated" && awk -v p="$parent" '$2=="fq" && $4=="parent" && $5==p {ok=1} END{exit !ok}' <<<"$updated" || die "FQ verification failed"
    done
  elif grep -Eq '^qdisc (fq_codel|pfifo_fast) .* root' <<<"$tree"; then
    tc qdisc replace dev "$dev" root fq
    tc qdisc show dev "$dev" | grep -E '^qdisc fq .* root' >/dev/null
  elif ! grep -q '^qdisc fq .* root' <<<"$tree"; then
    die "Preserving unsupported root qdisc on $dev"
  fi
  for name in tcp_rmem tcp_wmem; do
    [[ $(sysctl -n "net.ipv4.$name" | awk '{print $3}') == 33554432 ]] || die "Buffer verification failed"
  done
  [[ $(sysctl -n net.core.default_qdisc) == fq ]] || die "FQ default verification failed"
  confirm_boot
}
status(){
  uname -r
  sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_rmem net.ipv4.tcp_wmem
  tc qdisc show dev "$(nic)"
  systemctl is-active bbr-lock.timer
  if [[ $(uname -r) == *xanmod* && $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]]; then
    echo "XanMod + bbr (BBRv3 inferred from XanMod build)"
  else echo "BBRv3 unconfirmed. Check boot kernel."; fi
}
case ${1:-install} in
  apply) apply; exit ;;
  status) status; exit ;;
  install) ;;
  *) die "Usage: bash bbr-v3.sh [install|status]" ;;
esac
[[ $EUID == 0 && -d /run/systemd/system ]] || die "Requires root and systemd"
exec 9>/run/bbr-v3-installer.lock
flock -n 9 || die "Installer already running"
install -d -m700 "$state"
if [[ -e $state/pending && $(<"$state/pending") != "$(uname -r)" ]]; then
  die "Previous boot not confirmed. No repeat reboot. Check $state/pending"
fi
. /etc/os-release
export LC_ALL=C
[[ $ID == debian && $VERSION_CODENAME =~ ^(bookworm|trixie)$ && $(uname -m) == x86_64 ]] || die "Requires Debian 12/13 amd64"
[[ -f /boot/grub/grub.cfg && -f /boot/vmlinuz-$(uname -r) ]] || die "Check GRUB and fallback kernel"
if [[ -d /sys/firmware/efi ]]; then
  sb=$(od -An -tu1 -j4 -N1 /sys/firmware/efi/efivars/SecureBoot-* 2>/dev/null || :)
  [[ $sb =~ ^[[:space:]]*0$ ]] || die "Secure Boot enabled or unknown"
fi
/lib64/ld-linux-x86-64.so.2 --help | grep -F 'x86-64-v3 (supported' >/dev/null || die "Requires CPU x86-64-v3"
[[ -f $0 ]] || die "Download script before running"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
pkg=linux-xanmod-lts-x64v3
if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || :) != 'install ok installed' ]]; then
  apt-get -o DPkg::Lock::Timeout=180 update
  apt-get -o DPkg::Lock::Timeout=180 install -y --no-remove --no-install-recommends ca-certificates curl wget gpg iproute2 procps kmod
  url=https://dl.xanmod.org/archive.key
  echo "[XanMod] $url"
  if ! wget --https-only --timeout=20 --tries=2 -nv -O "$tmp/key" "$url"; then
    echo "[XanMod] wget failed, trying IPv4 curl" >&2
    curl -4 --proto '=https' -fsSL --max-time 45 --retry 2 -w 'XanMod key HTTP %{http_code}\n' "$url" -o "$tmp/key" ||
      die "XanMod key download failed: $url. Kernel installation stopped."
  fi
  gpg --batch --show-keys "$tmp/key" >/dev/null || die "Invalid XanMod key"
  gpg --batch --dearmor -o "$tmp/key.gpg" "$tmp/key"
  key=/etc/apt/keyrings/bbr-xanmod.gpg
  install -Dm644 "$tmp/key.gpg" "$key"
  echo "deb [signed-by=$key] http://deb.xanmod.org $VERSION_CODENAME main" >/etc/apt/sources.list.d/bbr-xanmod.list
fi
apt-get -o APT::Update::Error-Mode=any update
apt-get -o DPkg::Lock::Timeout=180 install -y --no-remove --no-install-recommends "$pkg"
kernel=$(find /boot -maxdepth 1 -name 'vmlinuz-*xanmod*' -printf '%f\n' | sort -V | tail -1)
k=${kernel#vmlinuz-}
[[ -n $k && -s /boot/initrd.img-$k ]] || die "Missing XanMod image/initrd"
for option in ENA_ETHERNET BLK_DEV_NVME NET_SCH_FQ TCP_CONG_BBR; do
  grep -Eq "^CONFIG_$option=[ym]$" "/boot/config-$k" || die "Missing $option. Check boot configuration before reboot."
done
update-grub
grub-script-check /boot/grub/grub.cfg
first=$(awk '$1=="menuentry"{inentry=1} inentry && ($1=="linux" || $1=="linuxefi"){print $2;exit}' /boot/grub/grub.cfg)
[[ ${first##*/} == "$kernel" ]] || die "First GRUB kernel does not match $kernel. No automatic reboot."
lsinitramfs "/boot/initrd.img-$k" > "$tmp/initrd"
if grep -qx CONFIG_BLK_DEV_NVME=m "/boot/config-$k"; then
  grep -Eq '/nvme\.ko(\..*)?$' "$tmp/initrd" || die "NVMe missing in initramfs"
fi
if grep -qx CONFIG_ENA_ETHERNET=m "/boot/config-$k"; then
  modinfo -k "$k" ena >/dev/null || die "ENA driver missing"
fi
if [[ ! "$0" -ef /usr/local/sbin/bbr-v3 ]]; then install -Dm755 "$0" /usr/local/sbin/bbr-v3; fi
cat >/etc/sysctl.d/99-zz-bbr-lock.conf <<'CFG'
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
net.ipv4.tcp_rmem = 4096 131072 33554432
net.ipv4.tcp_wmem = 4096 16384 33554432
CFG
printf 'tcp_bbr\nsch_fq\n' >/etc/modules-load.d/bbr-lock.conf
cat >/etc/systemd/system/bbr-lock.service <<'UNIT'
[Unit]
Description=Apply BBR, FQ and TCP buffers
After=systemd-sysctl.service network.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bbr-v3 apply
[Install]
WantedBy=multi-user.target
UNIT
cat >/etc/systemd/system/bbr-lock.timer <<'UNIT'
[Unit]
Description=Recheck BBR and FQ
[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
AccuracySec=1s
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable bbr-lock.service bbr-lock.timer
systemctl restart bbr-lock.timer
systemctl restart bbr-lock.service
status
systemctl is-enabled --quiet bbr-lock.service
systemctl is-enabled --quiet bbr-lock.timer
activate
