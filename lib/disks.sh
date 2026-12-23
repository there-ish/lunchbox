# shellcheck shell=bash
# Lunchbox: the two disks (DESIGN.md §2 "Disk layout").
#
#   STATE_DEVICE  a partition or disk on the SSD for the Btrfs pool (@state, @snapshots). Formatted only
#                 if it holds no filesystem; an existing Lunchbox pool (label lunchbox-state) is reused.
#   DATA_DEVICE   the data disk. Formatted (ext4, label lunchbox-data) only if it holds no filesystem;
#                 a disk that already has one is mounted as it is, so the guides' HDD keeps its data.
#                 A whole disk with one partition holding a filesystem means that partition.
# A device with some other filesystem is never formatted unless FORMAT_CONFIRM names it exactly.
# LUNCHBOX_SINGLE_DISK=1 (DIY only) allows no DATA_DEVICE: data goes in a folder on the system disk.

[[ -n ${_LUNCHBOX_DISKS:-} ]] && return 0
_LUNCHBOX_DISKS=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

: "${LUNCHBOX_DATA:=$LUNCHBOX_ROOT/data}"

# The folders on the data disk, with the guides' names so an existing B2 backup carries on.
# name:mode:owner. Nextcloud runs as www-data (33) inside its container.
DATA_FOLDERS=(photos:0755:root:root files:0750:33:33 dbdumps:0700:root:root hostconfig:0700:root:root)

_fs_type()  { blkid -o value -s TYPE "$1" 2>/dev/null || true; }
_fs_label() { blkid -o value -s LABEL "$1" 2>/dev/null || true; }
_fs_uuid()  { blkid -o value -s UUID "$1"; }

# _prepare_device <device> <wanted-type> <wanted-label>: formats a blank device; accepts one already
# formatted as Lunchbox would; refuses anything else unless confirmed. Prints the device's UUID.
_prepare_device() {
  local dev=$1 type=$2 label=$3 have
  [[ -b $dev ]] || { warn "$dev is not a block device"; return 1; }
  have=$(_fs_type "$dev")
  if [[ -z $have ]]; then
    if blkid -p "$dev" 2>/dev/null | grep -q PTTYPE; then
      warn "$dev has a partition table; give a partition, or wipe it yourself first"; return 1
    fi
    log "formatting $dev as $type ($label)"
    case $type in
      btrfs) mkfs.btrfs -q -L "$label" "$dev" ;;
      ext4)  mkfs.ext4 -q -L "$label" -m 1 "$dev" ;;
    esac || return 1
    changed "formatted $dev"
  elif [[ $have == "$type" && $(_fs_label "$dev") == "$label" ]]; then
    :
  elif [[ ${FORMAT_CONFIRM:-} == "$dev" ]]; then
    log "FORMAT_CONFIRM=$dev: reformatting it (it held $have)"
    case $type in
      btrfs) mkfs.btrfs -q -f -L "$label" "$dev" ;;
      ext4)  mkfs.ext4 -q -F -L "$label" -m 1 "$dev" ;;
    esac || return 1
    changed "reformatted $dev"
  else
    echo "$have"
    return 2
  fi
}

# _ensure_fstab <line>: adds the line for its mount point, replacing an older Lunchbox line for it.
_ensure_fstab() {
  local line=$1 mnt
  mnt=$(awk '{print $2}' <<<"$line")
  grep -qxF "$line" /etc/fstab && return 0
  sed -i "\\|^[^#][^ ]* $mnt |d" /etc/fstab
  printf '%s\n' "$line" >> /etc/fstab
  changed "fstab: $mnt"
}

_ensure_mounted() {
  local mnt=$1
  ensure_dir "$mnt" 0755
  mountpoint -q "$mnt" && return 0
  systemctl daemon-reload
  mount "$mnt" && changed "mounted $mnt"
}

# The SSD's Btrfs pool, its two subvolumes, and @state mounted at $LUNCHBOX_STATE.
disks_state() {
  local dev=${STATE_DEVICE:-} uuid rc=0 have
  if mountpoint -q "$LUNCHBOX_POOL" && mountpoint -q "$LUNCHBOX_STATE"; then
    : # already set up
  else
    [[ -n $dev ]] || { warn "set STATE_DEVICE in box.env: a partition on the SSD for app state"; return 1; }
    have=$(_prepare_device "$dev" btrfs lunchbox-state) || rc=$?
    if (( rc == 2 )); then
      warn "$dev already holds a $have filesystem. To format it, set FORMAT_CONFIRM=$dev"; return 1
    elif (( rc )); then return 1; fi
    uuid=$(_fs_uuid "$dev")
    _ensure_fstab "UUID=$uuid $LUNCHBOX_POOL btrfs subvolid=5,noatime 0 0"
    _ensure_mounted "$LUNCHBOX_POOL" || return 1
    local sv
    for sv in @state @snapshots; do
      [[ -d $LUNCHBOX_POOL/$sv ]] || { btrfs subvolume create "$LUNCHBOX_POOL/$sv" >/dev/null; changed "created subvolume $sv"; }
    done
    chmod 0700 "$LUNCHBOX_POOL/@snapshots"
    _ensure_fstab "UUID=$uuid $LUNCHBOX_STATE btrfs subvol=@state,noatime 0 0"
    _ensure_mounted "$LUNCHBOX_STATE" || return 1
  fi
  ensure_dir "$LUNCHBOX_STATE/apps" 0755
}

# _nocow <dir>: a database folder on Btrfs without copy-on-write (DESIGN.md §2). Only takes effect on an
# empty folder, so it's set before the database's first start.
disks_nocow() {
  local dir=$1
  [[ -d $dir ]] || { mkdir -p "$dir"; changed "created $dir"; }
  if ! lsattr -d "$dir" 2>/dev/null | awk '{print $1}' | grep -q C && [[ -z $(ls -A "$dir") ]]; then
    chattr +C "$dir" && changed "no copy-on-write for $dir"
  fi
}

# _data_partition <disk>: a data disk with a partition table and exactly one partition holding a
# filesystem (as Proxmox, the guides' setup or a desktop's disk tool make it) means that partition.
# Prints its path, the disk's by-id name with -partN when there is one; nothing otherwise.
_data_partition() {
  local dev=$1 real p l with_fs=()
  [[ -z $(_fs_type "$dev") ]] || return 0
  blkid -p "$dev" 2>/dev/null | grep -q PTTYPE || return 0
  real=$(readlink -f "$dev")
  while read -r p; do
    [[ -n $(_fs_type "$p") ]] && with_fs+=("$p")
  done < <(lsblk -nrpo NAME,TYPE "$real" | awk '$2 == "part" {print $1}')
  (( ${#with_fs[@]} == 1 )) || return 0
  p=${with_fs[0]}
  for l in "$dev"-part*; do
    [[ -e $l && $(readlink -f "$l") == "$p" ]] && { echo "$l"; return 0; }
  done
  echo "$p"
}

disks_data() {
  local dev=${DATA_DEVICE:-} uuid type rc=0 have f name mode owner part
  if [[ -z $dev ]]; then
    [[ ${LUNCHBOX_SINGLE_DISK:-0} == 1 ]] ||
      { warn "set DATA_DEVICE in box.env (or LUNCHBOX_SINGLE_DISK=1 for a one-disk DIY box)"; return 1; }
    ensure_dir "$LUNCHBOX_DATA" 0755
  elif ! mountpoint -q "$LUNCHBOX_DATA"; then
    part=$(_data_partition "$dev")
    if [[ -n $part ]]; then
      log "$dev has one partition with a filesystem: using $part"
      dev=$part
    fi
    have=$(_prepare_device "$dev" ext4 lunchbox-data) || rc=$?
    if (( rc == 2 )); then
      # A disk that already has data (the guides' HDD): mounted as it is, never formatted.
      [[ $have == ext4 || $have == btrfs || $have == xfs ]] ||
        { warn "$dev holds a $have filesystem, which Lunchbox doesn't use. To format it, set FORMAT_CONFIRM=$dev"; return 1; }
      log "$dev already holds a $have filesystem: using it as it is"
      rc=0
    elif (( rc )); then return 1; fi
    uuid=$(_fs_uuid "$dev") type=$(_fs_type "$dev")
    _ensure_fstab "UUID=$uuid $LUNCHBOX_DATA $type defaults,noatime,nofail 0 2"
    _ensure_mounted "$LUNCHBOX_DATA" || return 1
  fi
  # A guides server's disk keeps its owners until lunchbox import has written its undo script.
  if declare -F guides_disk >/dev/null && guides_disk; then
    log "$LUNCHBOX_DATA holds a server built from the guides: its folders are left as they are for lunchbox import"
    return 0
  fi
  for f in "${DATA_FOLDERS[@]}"; do
    IFS=: read -r name mode owner <<<"$f"
    ensure_dir_owned "$LUNCHBOX_DATA/$name" "$mode" "$owner"
  done
}
