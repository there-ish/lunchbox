#!/bin/sh
# Lunchbox installer, before partitioning (busybox sh, inside Debian's installer). Picks the disks
# (DESIGN.md §2 "Disk layout"): the system disk is the SSD (the smallest disk that isn't rotational, or
# the smallest of all if none says so), the data disk is the largest of the others. The stick itself
# never counts. Refuses a machine without UEFI, or with only one disk. The data disk's name goes to
# /tmp/lunchbox-data-disk for late.sh; it isn't touched until lunchbox install, which never formats a
# disk that holds a filesystem.

fail() {
  echo "lunchbox: $*" >&2
  logger -t lunchbox "$*" 2>/dev/null
  # The installer then stops with "a preseeded command failed"; the reason is in its log (Alt-F4).
  exit 1
}

[ -d /sys/firmware/efi ] || fail "this machine started without UEFI: turn on UEFI boot in its firmware settings, and try again"

# The stick (or CD) the installer runs from.
media=$(awk '$2 == "/cdrom" {print $1}' /proc/mounts | sed -E 's#^/dev/##; s#p?[0-9]+$##')

# One line per candidate disk: <rotational> <size in 512-byte sectors> <name>
list=""
for d in /sys/block/*; do
  n=${d##*/}
  case $n in sd*|nvme*n*|vd*|hd*) ;; *) continue ;; esac
  [ "$n" = "$media" ] && continue
  [ "$(cat "$d/removable" 2>/dev/null)" = 1 ] && continue
  size=$(cat "$d/size")
  [ "$size" -gt 20000000 ] || continue          # under ~10 GB: not a disk for this
  list="$list$(cat "$d/queue/rotational") $size $n
"
done

count=$(printf '%s' "$list" | grep -c .)
[ "$count" -ge 2 ] || fail "found $count disk(s); a Lunchbox box needs two: an SSD for the system and a hard drive for photos and files"

# The SSD: smallest non-rotational; else the smallest.
ssd=$(printf '%s' "$list" | awk '$1 == 0' | sort -k2,2n | head -1 | awk '{print $3}')
[ -n "$ssd" ] || ssd=$(printf '%s' "$list" | sort -k2,2n | head -1 | awk '{print $3}')
data=$(printf '%s' "$list" | awk -v s="$ssd" '$3 != s' | sort -k2,2n | tail -1 | awk '{print $3}')
# 40 GB root, 4 GB swap, and room for app state (preseed.cfg).
[ "$(cat "/sys/block/$ssd/size")" -ge 117000000 ] || fail "the system disk (/dev/$ssd) is under 60 GB: Lunchbox needs a bigger SSD"

# A stable name for the data disk, for box.env.
data_id=""
for l in /dev/disk/by-id/*; do
  [ -L "$l" ] || continue
  case ${l##*/} in *-part*|wwn-*|nvme-eui.*) continue ;; esac
  [ "$(readlink -f "$l")" = "/dev/$data" ] && { data_id=$l; break; }
done
echo "${data_id:-/dev/$data}" > /tmp/lunchbox-data-disk
echo "/dev/$ssd" > /tmp/lunchbox-system-disk

logger -t lunchbox "system disk /dev/$ssd, data disk ${data_id:-/dev/$data}" 2>/dev/null

# Old LVM on the system disk (Proxmox lays out its SSD as an LVM thin pool): partman can't delete thin
# volumes and stops to ask, with nobody there to answer (the canary's install, 23 Dec 2026). The SSD is
# about to be wiped anyway, so clear it first: switch off every volume group (which changes nothing on
# disk), then zero the start of each of the SSD's partitions (the LVM label lives there), and the
# partition tables at the disk's start and end. Nothing on the data disk is written.
if command -v lvm >/dev/null 2>&1; then
  lvm vgchange -an >/dev/null 2>&1 || logger -t lunchbox "vgchange -an failed" 2>/dev/null
fi
for p in /sys/block/"$ssd"/"$ssd"*; do
  [ -e "$p/partition" ] || continue
  dd if=/dev/zero of="/dev/${p##*/}" bs=1M count=1 2>/dev/null
done
sectors=$(cat "/sys/block/$ssd/size")
dd if=/dev/zero of="/dev/$ssd" bs=512 count=2048 2>/dev/null
dd if=/dev/zero of="/dev/$ssd" bs=512 count=2048 seek=$((sectors - 2048)) 2>/dev/null
sync
logger -t lunchbox "cleared old partitions and LVM labels from /dev/$ssd" 2>/dev/null
debconf-set partman-auto/disk "/dev/$ssd"
debconf-set grub-installer/bootdev "/dev/$ssd"
