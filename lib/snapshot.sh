# shellcheck shell=bash
# Lunchbox: Btrfs snapshots of the app state (DESIGN.md §2 disk layout, §5).
#
# The SSD's Btrfs top level is mounted at $LUNCHBOX_POOL and holds two subvolumes:
#   @state      mounted at $LUNCHBOX_STATE (fstab: subvol=@state): databases, configs, compose files
#   @snapshots  read-only snapshots of @state, named <UTC time>-<kind>, so they sort oldest first
# Rolling back renames @state aside and makes a writable copy of the snapshot in its place. The callers
# stop the apps first: nothing may hold files open in $LUNCHBOX_STATE.

[[ -n ${_LUNCHBOX_SNAPSHOT:-} ]] && return 0
_LUNCHBOX_SNAPSHOT=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

: "${LUNCHBOX_SNAPSHOT_KEEP:=5}"   # snapshots kept by snapshot_prune
: "${LUNCHBOX_BROKEN_KEEP:=2}"     # set-aside states (@state.broken-*) kept by snapshot_prune

_snap_dir() { echo "$LUNCHBOX_POOL/@snapshots"; }
_snap_name_ok() { [[ $1 =~ ^[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9._-]+$ ]]; }

# snapshot_name <kind>: a new snapshot's name, such as 20270114T020311Z-pre-7-immich.
snapshot_name() {
  [[ $1 =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  printf '%s-%s\n' "$(date -u -d "${LUNCHBOX_NOW:-now}" +%Y%m%dT%H%M%SZ)" "$1"
}

snapshot_exists() { _snap_name_ok "$1" && [[ -d $(_snap_dir)/$1 ]]; }

# snapshot_list: snapshot names, oldest first.
snapshot_list() {
  local d n
  d=$(_snap_dir)
  [[ -d $d ]] || return 0
  for n in "$d"/*; do
    n=${n##*/}
    _snap_name_ok "$n" && echo "$n"
  done | sort
}

# snapshot_take <name>: a read-only snapshot of @state. Refuses to overwrite one.
snapshot_take() {
  local name=$1 d
  d=$(_snap_dir)
  _snap_name_ok "$name" || { warn "bad snapshot name: $name"; return 1; }
  [[ ! -e $d/$name ]] || { warn "snapshot $name already exists"; return 1; }
  ensure_dir "$d" 0700 || return 1
  btrfs subvolume snapshot -r "$LUNCHBOX_POOL/@state" "$d/$name" >/dev/null || return 1
  log "snapshot $name taken"
}

# snapshot_restore <name> <tag>: puts @state back as it was in snapshot <name>. The state being
# replaced is kept as @state.broken-<UTC time>-<tag> for a post-mortem. Safe to run again if it was
# interrupted.
snapshot_restore() {
  local name=$1 tag=$2 pool=$LUNCHBOX_POOL broken
  snapshot_exists "$name" || { warn "no snapshot $name"; return 1; }
  [[ $tag =~ ^[A-Za-z0-9._-]+$ ]] || { warn "bad tag: $tag"; return 1; }
  broken=$pool/@state.broken-$(date -u -d "${LUNCHBOX_NOW:-now}" +%Y%m%dT%H%M%SZ)-$tag

  if mountpoint -q "$LUNCHBOX_STATE"; then
    umount "$LUNCHBOX_STATE" || { warn "can't unmount $LUNCHBOX_STATE: is something still using it?"; return 1; }
  fi
  if [[ -e $pool/@state ]]; then
    [[ ! -e $broken ]] || { warn "$broken already exists"; return 1; }
    mv "$pool/@state" "$broken" || return 1
  fi
  if ! btrfs subvolume snapshot "$(_snap_dir)/$name" "$pool/@state" >/dev/null; then
    warn "couldn't restore $name"
    [[ -e $pool/@state || ! -e $broken ]] || mv "$broken" "$pool/@state"
    mount "$LUNCHBOX_STATE" || true
    return 1
  fi
  mount "$LUNCHBOX_STATE" || { warn "restored $name but can't mount $LUNCHBOX_STATE"; return 1; }
  log "state restored from $name; the replaced state is kept as ${broken##*/}"
}

# snapshot_prune: keeps the newest LUNCHBOX_SNAPSHOT_KEEP snapshots and LUNCHBOX_BROKEN_KEEP set-aside
# states, deleting older ones. Snapshots named in the arguments are kept regardless (an update in
# progress passes its own).
snapshot_prune() {
  local keep=("$@") names n count
  mapfile -t names < <(snapshot_list)
  count=${#names[@]}
  for n in "${names[@]}"; do
    (( count > LUNCHBOX_SNAPSHOT_KEEP )) || break
    [[ " ${keep[*]} " == *" $n "* ]] && continue
    btrfs subvolume delete "$(_snap_dir)/$n" >/dev/null && count=$((count - 1))
  done

  mapfile -t names < <(find "$LUNCHBOX_POOL" -mindepth 1 -maxdepth 1 -name '@state.broken-*' \
                         -printf '%f\n' | sort)
  count=${#names[@]}
  for n in "${names[@]}"; do
    (( count > LUNCHBOX_BROKEN_KEEP )) || break
    btrfs subvolume delete "$LUNCHBOX_POOL/$n" >/dev/null && count=$((count - 1))
  done
}
