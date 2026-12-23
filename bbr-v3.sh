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
    local before filters
    if grep -Eq '^qdisc mq 0: root' <<<"$tree" &&
       grep -Eq '^qdisc (fq_codel|pfifo_fast) 0: parent ' <<<"$tree"; then
      # Only rebuild the anonymous, all-default mq tree. Never flatten mq.
      before=$(awk '
        $1=="qdisc" && $2=="mq" && $3=="0:" && $4=="root" {next}
        $1=="qdisc" && $2~/^(fq|fq_codel|pfifo_fast)$/ && $3=="0:" && $4=="parent" && $5~/^0?:[0-9a-f]+$/ {n++;next}
        NF {bad=1}
        END {if(bad || !n) exit 1; print n}' <<<"$tree") || die "Preserving mixed or custom mq tree"
      filters=$(tc filter show dev "$dev" root)
      [[ -z $filters ]] || die "Preserving root filters"
      echo "Rebuilding anonymous mq on $dev with handle 1: ($before queues)"
      tc qdisc replace dev "$dev" root handle 1: mq
      tree=$(tc qdisc show dev "$dev")
      grep -q '^qdisc mq 1: root' <<<"$tree" || die "mq handle verification failed"
      [[ $(awk '$4=="parent" && $5~/^1:[0-9a-f]+$/ {n++} END{print n+0}' <<<"$tree") == "$before" ]] || die "mq queue count changed"
    fi
    local major
    major=$(awk '$2=="mq" && $4=="root"{print $3}' <<<"$tree")
    [[ $major != 0: ]] || major=:
    mapfile -t parents < <(awk -v m="$major" '$4=="parent" && (index($5,m)==1 || (m==":" && index($5,"0:")==1)) {print $5}' <<<"$tree")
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
  apt-get -o DPkg::Lock::Timeout=180 install -y --no-remove --no-install-recommends ca-certificates iproute2 procps kmod
  echo "[XanMod] Checking bundled archive key"
  # https://dl.xanmod.org/archive.key  D38D7D1DA1349567ADED882D86F7D09EE734E623
  base64 -d >"$tmp/key.gpg" <<'XANMOD_KEY'
mQENBFhxW04BCAC61HuxBVf1XJiQjXu/DSAtVcnuK38geDoDjcqFtHskFy32NgJGX118EFNym6no
F+oibaSftI9yjHthWvMnYZ/+DPwd7YZhbAjBvxMIQCsP6cFVxrgcVV8g+uh4TCfbpalDBFoncRhQ
CgkmDN9Vd4kIWRh6BHJuzpKB/h2KxUHZVEKgWlK2dR1xUtbrc+kp8gLwPbxTgC3tZ4x2uMMMlnby
CMSRa5oJ/AvoW4W1XphKL9ivsFHMPSQkUBDvgv2RPw+0XBxPy8SYE0r0onx0ZIpjJRTODt3bSV6/
0owwlpNogV9bT8HYkl3+w3mTwax6S1akHZuJtLkZS0uUBz1BHt5bABEBAAG0IVhhbk1vZCBLZXJu
ZWwgPGtlcm5lbEB4YW5tb2Qub3JnPokBNwQTAQgAIQUCWHFbTgIbAwULCQgHAgYVCAkKCwIEFgID
AQIeAQIXgAAKCRCG99Ce5zTmIwTmB/9/S4rmwU6efDgEaBDwBDbOfLBAP2+kDpabjG4K+V4NSvDq
lPN49KrI7C21jHghAa2VuTPbSZVQ9ziUd5DjX9OuXov8CYVG+rrlG1UadHS8SBpgw0gNylEvo9/U
6u0hl8mrbVOlpzu+eE+e4cMTHax2y580fC2xmnM8wKgyRFEyVc6ilWU+UNTAeUFlg0YfU3cV1Ut4
DzVFfamtNYg0p7Q/9MSyVgFpt5C2U5prk4wi++51OgrtaNhMrUhzYXLINWVF6IrXhQ+mkI/FWXUZ
0oyVo55v+dQzuds/gos90q+tKyE514pYAmwQSftSjf+RmHOMpPQyMZZKSywrz4vlfveDuQENBFhx
W04BCACs5bXq73MDb2+AsvNL2XkkbnzmE4K3k0gejB9OxrO+puAZn3wWyYIkb0Op8qVUh+/FIiW/
uFfmdFD8BypC3YkCNfg6e74f5TT3qQciccpMGy62teo3jfhTT8E1OL1i76ALq7eNbByJKiKLBrTU
DM6BDIeRZBWXQMase4+aqUAP47Kd/ByPsmCh/pzb6yPdDPKwkspELssdPXYI7enddjQsCPoBko0j
8CTPgKqMTeCuKMXCtD2gtRBNeoVj4cbjZoZvBh8oJktzbYA8FX8eKdxIXhSP9MoVOPSWhxIQdwzk
zUPK+0vUV8jANBTnGOkrRJPOHGPJWFWnTUGrzvcwi7czABEBAAGJAR8EGAEIAAkFAlhxW04CGwwA
CgkQhvfQnuc05iMIswgAmzSpCHFGKdkFLdC673FidJcL8adKFTO5Mpyholc5N8vGROJbpso+Dpss
F14NKoBfBWqPRgHxYzHakxHiNf0R2+EEwXH3rblzpx3PXzB0OgNeT9T0UStrGgc9nZ8nZVURHZZ2
z5zakEWS+rB2TiSxz3YArR3wiTHQW49G09uZvfp65Mim2w+eUxbQ689eT0DlDI1d2eDP/j5lrv1e
lsg3kBE2Awzdvi8DdGUpMFrSsYJwWS85uZrwbeAs/nPO62wNIvAbbRsWnDg3AV3vc02eRvy52tTB
Y1W/67N02M4AxgPdukDDFZMifwa03yTHD/a57O4dFOnzsEVojBnbzQ7W7w==
XANMOD_KEY
  echo "58d4d6d3ce3a53b12037250a24b7ade62bbf9828c2346ff7ddc8ea1bc84388d6  $tmp/key.gpg" | sha256sum -c - || die "Invalid XanMod key"
  key=/etc/apt/keyrings/bbr-xanmod.gpg
  install -Dm644 "$tmp/key.gpg" "$key"
  echo "deb [signed-by=$key] https://deb.xanmod.org $VERSION_CODENAME main" >/etc/apt/sources.list.d/bbr-xanmod.list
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
systemctl restart bbr-lock.service || { journalctl -u bbr-lock.service -n 12 --no-pager; exit 1; }
status
systemctl is-enabled --quiet bbr-lock.service
systemctl is-enabled --quiet bbr-lock.timer
activate
