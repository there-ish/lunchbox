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
  # A Lunchbox that has just replaced itself (exec) already holds the lock.
  if [[ -n ${LUNCHBOX_LOCK_HELD:-} ]]; then "$@"; return; fi
  ensure_dir "$LUNCHBOX_VAR" 0755 || return 1
  (
    flock -w "${LUNCHBOX_LOCK_WAIT:-0}" 9 || { warn "another Lunchbox job is running"; exit 75; }
    LUNCHBOX_LOCK_HELD=1 "$@"
  ) 9>"$LUNCHBOX_VAR/lock"
}

# --- install helpers: each checks before it acts, and counts what it changed ------------------------

LUNCHBOX_CHANGES=0
changed() { LUNCHBOX_CHANGES=$((LUNCHBOX_CHANGES + 1)); log "$*"; }

# ensure_file <path> [mode] [owner:group] < content: writes the file only if its content, mode or owner
# differ. Don't call it inside $( ): the change count would be lost.
ensure_file() {
  local dest=$1 mode=${2:-0644} owner=${3:-} new
  new=$(mktemp) || return 1
  cat > "$new"
  if [[ -f $dest ]] && cmp -s "$new" "$dest"; then
    rm -f "$new"
  else
    write_atomic "$dest" "$mode" < "$new" || { rm -f "$new"; return 1; }
    rm -f "$new"
    changed "wrote $dest"
  fi
  if [[ $(stat -c %a "$dest") != "${mode#0}" ]]; then chmod "$mode" "$dest"; changed "chmod $mode $dest"; fi
  if [[ -n $owner && $(stat -c %u:%g "$dest") != "$(_numeric_owner "$owner")" ]]; then
    chown "$owner" "$dest"; changed "chown $owner $dest"
  fi
}
_numeric_owner() { # user:group (names or numbers) -> uid:gid
  local u=${1%%:*} g=${1#*:}
  [[ $u =~ ^[0-9]+$ ]] || u=$(id -u "$u")
  [[ $g =~ ^[0-9]+$ ]] || g=$(getent group "$g" | cut -d: -f3)
  echo "$u:$g"
}

# ensure_dir_owned <dir> <mode> <owner:group>
ensure_dir_owned() {
  local dir=$1 mode=$2 owner=$3
  [[ -d $dir ]] || { mkdir -p "$dir"; changed "created $dir"; }
  [[ $(stat -c %a "$dir") == "${mode#0}" ]] || { chmod "$mode" "$dir"; changed "chmod $mode $dir"; }
  [[ $(stat -c %u:%g "$dir") == "$(_numeric_owner "$owner")" ]] || { chown "$owner" "$dir"; changed "chown $owner $dir"; }
}

# ensure_packages <package>…: installs whichever aren't installed yet (refreshing the package lists
# once per run first), and shows apt's errors if it can't.
ensure_packages() {
  local p missing=() out
  for p; do
    dpkg-query -W -f '${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  (( ${#missing[@]} )) || return 0
  if [[ -z ${_LUNCHBOX_APT_UPDATED:-} ]]; then
    apt-get update -q >/dev/null 2>&1 || warn "apt-get update failed"
    _LUNCHBOX_APT_UPDATED=1
  fi
  out=$(DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${missing[@]}" 2>&1) ||
    { printf '%s\n' "$out" | tail -20 >&2; warn "couldn't install ${missing[*]}"; return 1; }
  changed "installed ${missing[*]}"
}

# random_secret [length]: letters and digits only, because some apps (Immich's database) break on symbols.
random_secret() {
  local n=${1:-32} s=
  while (( ${#s} < n )); do s+=$(head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9'); done
  echo "${s:0:n}"
}

# wait_for <seconds> <command…>: retries the command every 2 seconds until it succeeds or time runs out.
wait_for() {
  local limit=$1 start=$SECONDS
  shift
  until "$@" >/dev/null 2>&1; do
    (( SECONDS - start < limit )) || return 1
    sleep 2
  done
}
