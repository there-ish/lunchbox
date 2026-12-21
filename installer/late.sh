#!/bin/sh
# Lunchbox installer, at the end of Debian's install (busybox sh; the new system is mounted at /target).
# Makes the Btrfs partition for app state in the SSD's free space, puts Lunchbox and the stick's keys on
# the box, and turns on the one-time first-boot install (DESIGN.md §3 "Two ways in").
set -e
S=/cdrom/lunchbox
T=/target
log() { echo "lunchbox: $*"; logger -t lunchbox "$*" 2>/dev/null || true; }

ssd=$(cat /tmp/lunchbox-system-disk)
data=$(cat /tmp/lunchbox-data-disk)

# App state: the last partition of the recipe (the rest of the SSD, unformatted), named lunchbox-state.
# lunchbox install formats it (Btrfs). It's the highest-numbered partition on the SSD, and nothing is
# mounted from it; if partman didn't make it, it's made in the free space. (chroot, not in-target:
# in-target sends output to the installer's log.)
n=$(chroot $T sgdisk -p "$ssd" | awk '$1 ~ /^[0-9]+$/ {n = $1} END {print n}')
case $ssd in *nvme*|*mmcblk*) last=${ssd}p$n ;; *) last=$ssd$n ;; esac
if [ -n "$n" ] && ! grep -q "^$last " /proc/mounts && ! grep -q "^$last " /proc/swaps; then
  in-target sgdisk -t "$n:8300" -c "$n:lunchbox-state" "$ssd"
else
  in-target sgdisk -n 0:0:0 -t 0:8300 -c 0:lunchbox-state "$ssd"
fi
in-target partx -u "$ssd" 2>/dev/null || true
# It may hold an old filesystem or LVM signature (a disk used before, such as a Proxmox SSD), which
# lunchbox install would refuse to format over. Only this partition is wiped.
n=$(chroot $T sgdisk -p "$ssd" | awk '$NF == "lunchbox-state" {print $1}')
case $ssd in *nvme*|*mmcblk*) part=${ssd}p$n ;; *) part=$ssd$n ;; esac
if [ -b "$part" ]; then in-target wipefs -a -q "$part" || true; fi
log "state partition $part made on $ssd"

# Lunchbox itself, unpacked where first boot runs it from; install copies it to /opt/lunchbox.
mkdir -p $T/root/lunchbox-src
cp $S/lunchbox.tar.gz $T/root/lunchbox.tar.gz
in-target tar -xzf /root/lunchbox.tar.gz -C /root/lunchbox-src --strip-components=1
rm -f $T/root/lunchbox.tar.gz

mkdir -p $T/etc/lunchbox
chmod 755 $T/etc/lunchbox
# The stick's Tailscale key (tagged, reusable, expiring; the box deletes its copy once joined) and
# support's SSH public keys.
if [ -s $S/tailscale-authkey ]; then
  cp $S/tailscale-authkey $T/etc/lunchbox/tailscale-authkey
  chmod 600 $T/etc/lunchbox/tailscale-authkey
fi
cp $S/support-keys $T/etc/lunchbox/support-keys
chmod 644 $T/etc/lunchbox/support-keys
# Support's keys work from the first boot, with Lunchbox's own SSH settings (keys only, no root), so a
# box whose first-boot install fails can still be reached and fixed.
chroot $T bash -c 'source /root/lunchbox-src/lib/support.sh && support_sshd'
# A test stick carries its own manifest and public key (never the real ones' secret halves).
for f in manifest.json manifest.json.minisig test.pub; do
  [ -f $S/$f ] && cp $S/$f $T/etc/lunchbox/$f
done

{
  echo "# Written by the Lunchbox installer. BOX_ID, CHANNEL and REPORT_URL come from tools/new-box.sh;"
  echo "# TZ, FAMILY_NAME and PHONE_REGION at handover."
  echo "CHANNEL=$(cat $S/channel)"
  echo "STATE_DEVICE=/dev/disk/by-partlabel/lunchbox-state"
  echo "DATA_DEVICE=$data"
  [ -f $S/box.env.extra ] && cat $S/box.env.extra
} > $T/etc/lunchbox/box.env
chmod 600 $T/etc/lunchbox/box.env

# The support user: sudo without a password (it has none), as SSH is its only way in.
echo 'lunchbox ALL=(ALL) NOPASSWD:ALL' > $T/etc/sudoers.d/lunchbox
chmod 440 $T/etc/sudoers.d/lunchbox

# First boot: lunchbox install, once, with the network up.
mkdir -p $T/var/lib/lunchbox-firstboot
cp $S/firstboot.sh $T/var/lib/lunchbox-firstboot/firstboot.sh
chmod 755 $T/var/lib/lunchbox-firstboot/firstboot.sh
touch $T/var/lib/lunchbox-firstboot/pending
cp $S/lunchbox-firstboot.service $T/etc/systemd/system/lunchbox-firstboot.service
in-target systemctl enable lunchbox-firstboot.service
log "first-boot install enabled; data disk $data"
