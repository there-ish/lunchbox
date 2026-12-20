# shellcheck shell=bash
# Lunchbox: shared settings and helpers. Sourced by bin/lunchbox and the other lib/ files.
# Every path can be overridden from the environment, which is how the unit tests run without root.

[[ -n ${_LUNCHBOX_COMMON:-} ]] && return 0
_LUNCHBOX_COMMON=1

: "${LUNCHBOX_ETC:=/etc/lunchbox}"          # box.env, keys/ (minisign public keys)
: "${LUNCHBOX_VAR:=/var/lib/lunchbox}"      # journal, applied serial, installed versions, lock (outside @state)
: "${LUNCHBOX_ROOT:=/srv/lunchbox}"
: "${LUNCHBOX_POOL:=$LUNCHBOX_ROOT/pool}"   # the SSD's Btrfs top level: @state and @snapshots
: "${LUNCHBOX_STATE:=$LUNCHBOX_ROOT/state}" # where @state is mounted

# The order apps are updated in (DESIGN.md §5): Immich last, because its migrations take longest.
# shellcheck disable=SC2034  # used by the files that source this one
LUNCHBOX_APP_ORDER=(nextcloud collabora homepage navidrome memos jellyfin immich)

log()  { printf '%s lunchbox: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
warn() { log "warning: $*"; }
die()  { log "error: $*"; exit 1; }

# Time, overridable for tests: LUNCHBOX_NOW is any date(1) can read.
now_epoch() { date -u -d "${LUNCHBOX_NOW:-now}" +%s; }
now_iso()   { date -u -d "${LUNCHBOX_NOW:-now}" +%FT%TZ; }
# Prints seconds since 1970 for an ISO-8601 time, or fails.
iso_to_epoch() { [[ -n ${1:-} ]] && date -u -d "$1" +%s 2>/dev/null; }

# Writes stdin to a file so that it is either the old or the new content, never half of each, even
# if the power goes off: temp file in the same folder, flushed, then renamed over the old one.
write_atomic() {
  local dest=$1 mode=${2:-0644} tmp
  tmp=$(mktemp "$dest.XXXXXX") || return 1
  if ! cat > "$tmp" || ! chmod "$mode" "$tmp" || ! sync "$tmp"; then
    rm -f "$tmp"; return 1
  fi
  mv -f "$tmp" "$dest"
}

ensure_dir() {
  local dir=$1 mode=${2:-0755}
  [[ -d $dir ]] || mkdir -p "$dir" || return 1
  chmod "$mode" "$dir"
}

# Runs a command holding the Lunchbox lock, which the updater and the backup share (DESIGN.md §5).
# Returns 75 (EX_TEMPFAIL) if another job holds it for longer than LUNCHBOX_LOCK_WAIT seconds.
with_lock() {
  ensure_dir "$LUNCHBOX_VAR" 0755 || return 1
  (
    flock -w "${LUNCHBOX_LOCK_WAIT:-0}" 9 || { warn "another Lunchbox job is running"; exit 75; }
    "$@"
  ) 9>"$LUNCHBOX_VAR/lock"
}
