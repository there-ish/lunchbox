# shellcheck shell=bash
# Lunchbox: optional extras (DESIGN.md §3 "Optional extras"): Navidrome (music) and Jellyfin (films).
# Off unless asked for. Which are on is kept in $LUNCHBOX_VAR/extras, one name per line. The first
# install takes it from EXTRAS in box.env; after that `lunchbox enable` and `disable` change it, so a
# re-run of install never turns back on an extra that was turned off.

[[ -n ${_LUNCHBOX_EXTRAS:-} ]] && return 0
_LUNCHBOX_EXTRAS=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

EXTRA_APPS=(navidrome jellyfin)
# shellcheck disable=SC2034  # used by bin/lunchbox
CORE_APPS=(collabora nextcloud immich homepage)
EXTRAS_FILE=$LUNCHBOX_VAR/extras

is_extra() { [[ " ${EXTRA_APPS[*]} " == *" $1 "* ]]; }

# extras_enabled: the extras that are on, in EXTRA_APPS order.
extras_enabled() {
  local e
  [[ -f $EXTRAS_FILE ]] || return 0
  for e in "${EXTRA_APPS[@]}"; do grep -qx "$e" "$EXTRAS_FILE" && echo "$e"; done
  return 0
}
extra_enabled() { [[ -f $EXTRAS_FILE ]] && grep -qx "$1" "$EXTRAS_FILE"; }

# extras_init <EXTRAS from box.env>: the first install's list. Unknown names are refused.
extras_init() {
  local e
  [[ -f $EXTRAS_FILE ]] && return 0
  for e in $1; do is_extra "$e" || { warn "box.env: EXTRAS: unknown extra $e (there are: ${EXTRA_APPS[*]})"; return 1; }; done
  ensure_dir "$LUNCHBOX_VAR" 0755
  # shellcheck disable=SC2086
  { [[ -z $1 ]] || printf '%s\n' $1; } | write_atomic "$EXTRAS_FILE"
}

extras_add() {
  extra_enabled "$1" && return 0
  { cat "$EXTRAS_FILE" 2>/dev/null; echo "$1"; } | sort -u | write_atomic "$EXTRAS_FILE"
}
extras_remove() {
  { grep -vx "$1" "$EXTRAS_FILE" 2>/dev/null || true; } | write_atomic "$EXTRAS_FILE"
}

# enabled_apps: every app the box runs, in install order: the core apps, then the extras, with
# Homepage last (its tiles show what's there).
enabled_apps() {
  echo collabora nextcloud immich
  extras_enabled
  echo homepage
}
