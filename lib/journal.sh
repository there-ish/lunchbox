# shellcheck shell=bash
# Lunchbox: the update journal (DESIGN.md §5). It lives in $LUNCHBOX_VAR, outside the snapshotted @state,
# so rolling @state back never erases it. Every change is written atomically before the step it
# announces starts, so after a power cut the journal says what may be half done.
#
# {"serial": 7, "state": "running|ok|failed", "started": "…", "finished": "…",
#  "apps": [{"name": "immich", "from": "v2.5.6", "to": "v2.6.1", "step": "apply",
#            "snapshot": "20270114T020311Z-pre-7-immich", "updated": "…"}]}

[[ -n ${_LUNCHBOX_JOURNAL:-} ]] && return 0
_LUNCHBOX_JOURNAL=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# Steps in order. The last three end an app's transaction.
JOURNAL_STEPS=(stop dump snapshot apply migrate health rollback ok rolled-back rollback-failed)

journal_file() { echo "$LUNCHBOX_VAR/journal.json"; }

_journal_write() { # <jq filter> [jq args…]: applies the filter to the journal
  local filter=$1 f
  shift
  f=$(journal_file)
  jq "$@" "$filter" "$f" | write_atomic "$f" 0644
}

# Prints the journal's state: none, running, ok or failed.
journal_state() {
  local f
  f=$(journal_file)
  if [[ -f $f ]]; then jq -r '.state' "$f"; else echo none; fi
}

# journal_begin <serial>: starts a new update. Refuses while an earlier one is unfinished; run
# journal_recover first. The previous journal is kept as journal.prev.json.
journal_begin() {
  local serial=$1 f
  f=$(journal_file)
  [[ $(journal_state) != running ]] || { warn "an earlier update is unfinished"; return 1; }
  ensure_dir "$LUNCHBOX_VAR" || return 1
  [[ -f $f ]] && cp -p "$f" "$LUNCHBOX_VAR/journal.prev.json"
  jq -n --argjson s "$serial" --arg t "$(now_iso)" \
    '{serial: $s, state: "running", started: $t, apps: []}' | write_atomic "$f" 0644
}

# journal_app <name> <from> <to>: the named app's transaction starts (at "stop").
journal_app() {
  _journal_write '.apps += [{name: $n, from: $f, to: $to, step: "stop", snapshot: null, updated: $t}]' \
    --arg n "$1" --arg f "$2" --arg to "$3" --arg t "$(now_iso)"
}

# journal_step <name> <step>: the app moves on to <step>.
journal_step() {
  local app=$1 step=$2
  [[ " ${JOURNAL_STEPS[*]} " == *" $step "* ]] || { warn "unknown journal step $step"; return 1; }
  _journal_write '(.apps[] | select(.name == $n)) |= (.step = $s | .updated = $t)' \
    --arg n "$app" --arg s "$step" --arg t "$(now_iso)"
}

# journal_snapshot <name> <snapshot>: the app's rollback point exists. Record it only once the
# snapshot has been taken.
journal_snapshot() {
  _journal_write '(.apps[] | select(.name == $n)) |= (.snapshot = $s | .updated = $t)' \
    --arg n "$1" --arg s "$2" --arg t "$(now_iso)"
}

# journal_finish <ok|failed>
journal_finish() {
  [[ $1 == ok || $1 == failed ]] || return 1
  _journal_write '.state = $r | .finished = $t' --arg r "$1" --arg t "$(now_iso)"
}

# journal_recovery: what to do about an update that didn't finish (the box lost power, or the updater
# was killed). Prints one line:
#   none                      nothing unfinished
#   close                     no app was part-way through: just mark the update failed
#   restart <app>             the app was stopped but nothing had changed yet: start it again as it was
#   rollback <app> <snapshot> the app may be half updated: restore its snapshot
#   manual <app>              half updated with no snapshot recorded; can't happen if the updater
#                             follows the steps, so stop the app and leave it for Matt
# An update interrupted part-way always counts as failed, so the serial isn't retried (DESIGN.md §5).
journal_recovery() {
  local f
  f=$(journal_file)
  [[ $(journal_state) == running ]] || { echo none; return 0; }
  jq -r '.apps | last as $a
    | if $a == null then "close"
      elif ($a.step | IN("ok", "rolled-back", "rollback-failed")) then "close"
      elif $a.snapshot != null then "rollback \($a.name) \($a.snapshot)"
      elif ($a.step | IN("stop", "dump", "snapshot")) then "restart \($a.name)"
      else "manual \($a.name)" end' "$f"
}
