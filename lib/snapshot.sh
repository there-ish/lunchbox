# shellcheck shell=bash
# Lunchbox: Btrfs snapshots of each app's state (DESIGN.md §2 disk layout, §5).
#
# The SSD's Btrfs pool: @state is mounted at $LUNCHBOX_STATE, and each app's folder in it,
# $LUNCHBOX_STATE/apps/<app>, is a subvolume of its own (databases, configs, compose file, .env).
# Read-only snapshots go in @snapshots (the pool's top level is mounted at $LUNCHBOX_POOL), named
# <UTC time>-<kind>-<app>, so they sort oldest first. Each app is snapshotted and rolled back on its
# own: rolling Immich back never touches Nextcloud, which keeps running throughout.
# The caller stops the app's containers before a restore.

[[ -n ${_LUNCHBOX_SNAPSHOT:-} ]] && return 0
_LUNCHBOX_SNAPSHOT=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

: "${LUNCHBOX_SNAPSHOT_KEEP:=5}"   # snapshots kept per app by snapshot_prune
: "${LUNCHBOX_BROKEN_KEEP:=2}"     # replaced states kept per app by snapshot_prune

_snap_dir()   { echo "$LUNCHBOX_POOL/@snapshots"; }
_broken_dir() { echo "$LUNCHBOX_STATE/broken"; }   # inside @state: a rename can't cross mounts
_snap_name_ok() { [[ $1 =~ ^[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9._-]+$ ]]; }
_app_ok() { [[ $1 =~ ^[a-z0-9-]+$ ]]; }
_stamp() { date -u -d "${LUNCHBOX_NOW:-now}" +%Y%m%dT%H%M%SZ; }

# snapshot_ensure_subvolume <app>: makes the app's folder a subvolume (when it doesn't exist yet).
snapshot_ensure_subvolume() {
  local dir=$LUNCHBOX_STATE/apps/$1
  _app_ok "$1" || return 1
  [[ -e $dir ]] && return 0
  ensure_dir "$LUNCHBOX_STATE/apps" 0755
  btrfs subvolume create "$dir" >/dev/null && chmod 0750 "$dir" && changed "created subvolume apps/$1"
}

# snapshot_name <kind> <app>: a new snapshot's name, such as 20270114T020311Z-pre-7-immich.
snapshot_name() {
  [[ $1 =~ ^[A-Za-z0-9._-]+$ ]] && _app_ok "$2" || return 1
  printf '%s-%s-%s\n' "$(_stamp)" "$1" "$2"
}

snapshot_exists() { _snap_name_ok "$1" && [[ -d $(_snap_dir)/$1 ]]; }

# snapshot_list [app]: snapshot names, oldest first; only the app's if one is named.
snapshot_list() {
  local d n
  d=$(_snap_dir)
  [[ -d $d ]] || return 0
  for n in "$d"/*; do
    n=${n##*/}
    _snap_name_ok "$n" || continue
    [[ -z ${1:-} || $n == *-"$1" ]] && echo "$n"
  done | sort
}

# snapshot_take <name> <app>: a read-only snapshot of the app's state. Refuses to overwrite one.
snapshot_take() {
  local name=$1 app=$2 d
  d=$(_snap_dir)
  _snap_name_ok "$name" || { warn "bad snapshot name: $name"; return 1; }
  if ! _app_ok "$app" || [[ ! -d $LUNCHBOX_STATE/apps/$app ]]; then warn "no app state for $app"; return 1; fi
  [[ ! -e $d/$name ]] || { warn "snapshot $name already exists"; return 1; }
  ensure_dir "$d" 0700 || return 1
  btrfs subvolume snapshot -r "$LUNCHBOX_STATE/apps/$app" "$d/$name" >/dev/null || return 1
  log "snapshot $name taken"
}

# snapshot_restore <name> <app>: puts the app's state back as it was in the snapshot. The state being
# replaced is kept in $LUNCHBOX_STATE/broken/<UTC time>-<app> for a post-mortem. Safe to run again if
# it was interrupted.
snapshot_restore() {
  local name=$1 app=$2 dir broken
  snapshot_exists "$name" || { warn "no snapshot $name"; return 1; }
  _app_ok "$app" || return 1
  dir=$LUNCHBOX_STATE/apps/$app
  broken=$(_broken_dir)/$(_stamp)-$app
  if [[ -e $dir ]]; then
    ensure_dir "$(_broken_dir)" 0700 || return 1
    [[ ! -e $broken ]] || { warn "$broken already exists"; return 1; }
    mv "$dir" "$broken" || return 1
  fi
  if ! btrfs subvolume snapshot "$(_snap_dir)/$name" "$dir" >/dev/null; then
    warn "couldn't restore $name"
    [[ -e $dir || ! -e $broken ]] || mv "$broken" "$dir"
    return 1
  fi
  log "$app restored from $name; the replaced state is kept as broken/${broken##*/}"
}

# snapshot_prune [keep…]: per app, keeps the newest LUNCHBOX_SNAPSHOT_KEEP snapshots and
# LUNCHBOX_BROKEN_KEEP replaced states, deleting older ones. Snapshots named in the arguments are kept
# regardless (an update in progress passes its own).
snapshot_prune() {
  local keep=("$@") names n count app apps
  mapfile -t apps < <(snapshot_list | sed -E 's/^[0-9]{8}T[0-9]{6}Z-.*-([a-z0-9]+)$/\1/' | sort -u)
  for app in "${apps[@]}"; do
    mapfile -t names < <(snapshot_list "$app")
    count=${#names[@]}
    for n in "${names[@]}"; do
      (( count > LUNCHBOX_SNAPSHOT_KEEP )) || break
      [[ " ${keep[*]} " == *" $n "* ]] && continue
      btrfs subvolume delete "$(_snap_dir)/$n" >/dev/null && count=$((count - 1))
    done
  done
  [[ -d $(_broken_dir) ]] || return 0
  mapfile -t apps < <(find "$(_broken_dir)" -mindepth 1 -maxdepth 1 -printf '%f\n' | sed -E 's/^[0-9]{8}T[0-9]{6}Z-//' | sort -u)
  for app in "${apps[@]}"; do
    mapfile -t names < <(find "$(_broken_dir)" -mindepth 1 -maxdepth 1 -name "*Z-$app" -printf '%f\n' | sort)
    count=${#names[@]}
    for n in "${names[@]}"; do
      (( count > LUNCHBOX_BROKEN_KEEP )) || break
      btrfs subvolume delete "$(_broken_dir)/$n" >/dev/null && count=$((count - 1))
    done
  done
}
