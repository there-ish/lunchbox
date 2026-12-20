# shellcheck shell=bash
# Lunchbox: the updater (DESIGN.md §5). One transaction per app:
#   stop → dump → snapshot → apply → migrate → health → ok, or roll back to the snapshot.
# Every step is written to the journal before it starts, so an interrupted update is rolled back by
# update_recover at the next start (lunchbox-recover.service runs it at boot).
#
# Needs the app functions from apps/<app>/app.sh: <app>_env, _prepare, _configure, _health, and
# optionally _stop (before the containers stop), _dump <dir>, _migrate, _after_rollback.

[[ -n ${_LUNCHBOX_UPDATE:-} ]] && return 0
_LUNCHBOX_UPDATE=1
for _f in common manifest journal snapshot compose; do
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/$_f.sh"
done
unset _f

: "${LUNCHBOX_DATA:=$LUNCHBOX_ROOT/data}"
UPDATE_RESULT_FILE=$LUNCHBOX_VAR/last-update.json

# update_result <result> <serial> [detail]: what the heartbeat reports (§6): ok, up-to-date, waiting,
# manifest-rejected, needs-stepping-stone, not-healthy, prepare-failed, failed-rolled-back,
# rollback-failed, interrupted-rolled-back.
update_result() {
  ensure_dir "$LUNCHBOX_VAR" 0755
  jq -n --arg r "$1" --arg s "${2:-}" --arg d "${3:-}" --arg t "$(now_iso)" \
    '{result: $r, serial: ($s | tonumber? // null), detail: $d, time: $t}' | write_atomic "$UPDATE_RESULT_FILE"
  case $1 in ok|up-to-date|waiting) now_iso | write_atomic "$LUNCHBOX_VAR/last-update-check" ;; esac
  log "update: $1${3:+ ($3)}"
}

_app_hook() { # <hook> <app> [args…]: runs <app>_<hook> if the app has one
  local hook=$1 app=$2
  shift 2
  if declare -F "${app}_$hook" >/dev/null; then "${app}_$hook" "$@"; fi
}

# installed_set <app> <version> <serial>: records what an app now runs.
installed_set() {
  local f=$LUNCHBOX_VAR/installed.json
  jq --arg a "$1" --arg v "$2" --argjson s "$3" '.apps[$a] = {version: $v, serial: $s}' "$f" | write_atomic "$f"
}

# manifest_keep <manifest> <sig>: archives a verified manifest under its serial.
manifest_keep() {
  local s
  s=$(jq -r .serial "$1")
  ensure_dir "$LUNCHBOX_VAR/manifests" 0755
  write_atomic "$LUNCHBOX_VAR/manifests/$s.json" < "$1"
  write_atomic "$LUNCHBOX_VAR/manifests/$s.json.minisig" < "$2"
  echo "$LUNCHBOX_VAR/manifests/$s.json"
}

# Stable boxes wait hash(box id) mod 7 days after first seeing a manifest, so a bad release reaches a
# few boxes first (§5). Prints the number of days still to wait.
update_wait_days() {
  local serial=$1 seen spread days_seen
  [[ $CHANNEL == stable ]] || { echo 0; return; }
  seen=$LUNCHBOX_VAR/seen/$serial
  ensure_dir "$LUNCHBOX_VAR/seen" 0755
  [[ -f $seen ]] || now_iso > "$seen"
  spread=$(( $(printf '%s' "${BOX_ID:-$(cat /etc/machine-id 2>/dev/null)}" | cksum | cut -d' ' -f1) % 7 ))
  days_seen=$(( ($(now_epoch) - $(iso_to_epoch "$(cat "$seen")")) / 86400 ))
  echo $(( spread > days_seen ? spread - days_seen : 0 ))
}

# Free space before an update: twice the state's size on the SSD, 5% of the data disk (§5).
update_space_ok() {
  local state_kb free_kb data_pct
  state_kb=$(du -sx --block-size=1K "$LUNCHBOX_STATE" 2>/dev/null | cut -f1)
  free_kb=$(df --output=avail -k "$LUNCHBOX_STATE" | tail -1)
  (( free_kb > 2 * state_kb )) || { warn "SSD: ${free_kb} KB free, need $((2 * state_kb))"; return 1; }
  data_pct=$(df --output=pcent "$LUNCHBOX_DATA" | tail -1 | tr -dc 0-9)
  (( data_pct <= 95 )) || { warn "data disk ${data_pct}% full"; return 1; }
}

# update_pull <manifest> <app>…: downloads every new image while the old ones keep running. Most of an
# update's time, and most of its failures, are here, before anything has changed.
update_pull() {
  local m=$1 app img try
  shift
  for app; do
    for img in $(jq -r --arg a "$app" '.apps[$a].images[]' "$m"); do
      docker image inspect "$img" >/dev/null 2>&1 && continue
      for try in 1 2 3 4 5; do
        docker pull -q "$img" >/dev/null 2>&1 && break
        (( try < 5 )) || { warn "couldn't download $img"; return 1; }
        sleep $((try * 20))
      done
    done
  done
}

# update_app <app> <from> <to> <serial> <manifest>: one app's transaction. Returns 0 when updated,
# 1 when it failed and was rolled back, 2 when even the rollback failed.
update_app() {
  local app=$1 from=$2 to=$3 serial=$4 m=$5 snap dumpdir
  log "update: $app $from → $to"
  journal_app "$app" "$from" "$to"
  _app_hook stop "$app" || true
  journal_step "$app" dump
  dumpdir=$LUNCHBOX_DATA/dbdumps/pre-update/$serial
  mkdir -p "$dumpdir" && chmod 0700 "$LUNCHBOX_DATA/dbdumps/pre-update"
  if ! _app_hook dump "$app" "$dumpdir"; then
    warn "$app: the database dump failed; not updating"
    journal_step "$app" rolled-back
    compose_up "$app" >/dev/null 2>&1; _app_hook after_rollback "$app" || true
    return 1
  fi
  compose "$app" stop >/dev/null 2>&1

  journal_step "$app" snapshot
  snap=$(snapshot_name "pre-$serial" "$app")
  snapshot_take "$snap" "$app" || { journal_step "$app" rolled-back; update_restart "$app"; return 1; }
  journal_snapshot "$app" "$snap"

  if (
    export LB_TARGET_APP=$app LB_TARGET_MANIFEST=$m
    journal_step "$app" apply &&
    "${app}_prepare" &&
    compose_render "$app" "$("${app}_env")" &&
    compose_up "$app" &&
    journal_step "$app" migrate &&
    _app_hook migrate "$app" &&
    journal_step "$app" health &&
    compose_wait "$app" "$(( $(jq -r --arg a "$app" '.apps[$a].migrate_timeout_min // 30' "$m") * 60 ))" &&
    "${app}_configure" &&
    wait_for 300 "${app}_health" &&
    update_counts_ok "$app"
  ); then
    journal_step "$app" ok
    installed_set "$app" "$to" "$serial"
    log "update: $app is now $to"
    return 0
  fi

  warn "update: $app failed; rolling back to $snap"
  update_rollback "$app" "$snap"
}

# update_rollback <app> <snapshot>: the app's state back to the snapshot, started with its old files.
# Only this app is touched; the others keep running. Returns 1 (rolled back) or 2 (the rollback failed
# too: the app is left stopped for Matt).
update_rollback() {
  local app=$1 snap=$2
  journal_step "$app" rollback
  compose "$app" down >/dev/null 2>&1 || true
  if snapshot_restore "$snap" "$app" && compose_up "$app" && compose_wait "$app" 900 &&
     _app_hook after_rollback "$app" && wait_for 300 "${app}_health"; then
    journal_step "$app" rolled-back
    return 1
  fi
  warn "update: rolling $app back failed too; stopping it"
  compose "$app" stop >/dev/null 2>&1 || true
  journal_step "$app" rollback-failed
  return 2
}

# update_restart <app>: the app was stopped but nothing had changed: start it as it was.
update_restart() {
  compose_up "$1" >/dev/null 2>&1 && compose_wait "$1" 900 && _app_hook after_rollback "$1"
}

# Photos or files vanishing from the database is a failure even when everything else looks fine (§5).
# Apps that can count say how many items they hold with <app>_count; the count mustn't go down.
UPDATE_COUNTS=()
update_counts_before() {
  local app n
  UPDATE_COUNTS=()
  for app; do
    n=$(_app_hook count "$app" 2>/dev/null || true)
    UPDATE_COUNTS+=("$app=${n:-}")
  done
}
update_counts_ok() {
  local app=$1 e before now
  for e in "${UPDATE_COUNTS[@]}"; do [[ ${e%%=*} == "$app" ]] && before=${e#*=}; done
  [[ -n ${before:-} ]] || return 0
  now=$(_app_hook count "$app" 2>/dev/null || true)
  if [[ -z $now ]] || (( now < before )); then
    warn "$app: $before items before the update, ${now:-?} after"; return 1
  fi
}

# update_recover: finishes off an update that was interrupted (power cut, killed): rolls back or
# restarts the app that was part-way through, as the journal says.
update_recover() {
  local action app snap serial
  read -r action app snap <<<"$(journal_recovery)"
  [[ $action != none ]] || return 0
  serial=$(jq -r .serial "$(journal_file)")
  warn "update: serial $serial was interrupted; recovering ($action${app:+ $app})"
  case $action in
    close) ;;
    restart) update_restart "$app" || warn "$app didn't come back" ; journal_step "$app" rolled-back ;;
    rollback)
      # A rollback re-runs safely if it was itself interrupted (snapshot_restore picks up where it was).
      update_rollback "$app" "$snap" || true ;;
    manual)
      compose "$app" stop >/dev/null 2>&1 || true
      journal_step "$app" rollback-failed ;;
  esac
  journal_finish failed
  echo "$serial" | write_atomic "$LUNCHBOX_VAR/failed-serial"
  update_result interrupted-rolled-back "$serial" "$action${app:+ $app}"
}

# update_prune <previous serial>: removes images from older Lunchbox manifests that neither the new
# manifest nor the previous one (the update's starting point, kept for a rollback by hand) uses. Only
# images from Lunchbox manifests are ever removed, never anything of the box owner's. Then snapshots
# beyond the last 5.
update_prune() {
  local prev=$1 keep old img f
  keep=$(for f in "$LUNCHBOX_MANIFEST" "$LUNCHBOX_VAR/manifests/$prev.json"; do
           [[ -f $f ]] && jq -r '.apps[].images[]' "$f"; done | sort -u)
  old=$(find "$LUNCHBOX_VAR/manifests" -name '[0-9]*.json' -exec jq -r '.apps[].images[]' {} + 2>/dev/null | sort -u)
  for img in $(comm -23 <(echo "$old") <(echo "$keep")); do
    docker image inspect "$img" >/dev/null 2>&1 || continue
    docker image rm "$img" >/dev/null 2>&1 && log "removed old image $img"
  done
  snapshot_prune
}

# update_run <manifest> <sig> [now]: the whole update. "now" skips the stable channel's spread.
update_run() {
  local m=$1 sig=$2 now=${3:-} serial wait plan app from to rc=0 kept failed_serial prev
  update_recover

  serial=$(jq -r '.serial // empty' "$m" 2>/dev/null || true)
  if (( ${serial:-0} > 0 )) && (( serial == $(manifest_last_serial) )); then
    update_result up-to-date "$serial"; return 0
  fi
  manifest_verify "$m" "$sig" "$CHANNEL" "$(manifest_last_serial)" ||
    { update_result manifest-rejected "$serial" "$MANIFEST_REJECT_REASON"; return 1; }
  failed_serial=$(cat "$LUNCHBOX_VAR/failed-serial" 2>/dev/null || echo 0)
  if (( serial <= failed_serial )); then
    update_result failed-rolled-back "$serial" "failed before; waiting for a newer serial"; return 1
  fi
  wait=$(update_wait_days "$serial")
  if [[ $now != now ]] && (( wait > 0 )); then
    update_result waiting "$serial" "$wait more day(s) on the stable channel"; return 0
  fi

  kept=$(manifest_keep "$m" "$sig")
  plan=$(manifest_plan "$kept" "$LUNCHBOX_VAR/installed.json") ||
    { update_result needs-stepping-stone "$serial" "$MANIFEST_REJECT_REASON"; return 1; }
  # Lunchbox's own release is updated by bin/lunchbox before this runs; here only the apps.
  plan=$(grep -v '^lunchbox ' <<<"$plan" || true)

  update_space_ok || { update_result prepare-failed "$serial" "not enough free space"; return 1; }
  if ! cmd_health >/dev/null 2>&1; then
    update_result not-healthy "$serial" "the box isn't healthy now; not updating"; return 1
  fi
  if [[ -n $plan ]]; then
    # shellcheck disable=SC2046
    update_pull "$kept" $(cut -d' ' -f1 <<<"$plan") ||
      { update_result prepare-failed "$serial" "image download failed"; return 1; }
  fi

  journal_begin "$serial"
  # shellcheck disable=SC2046
  update_counts_before $(cut -d' ' -f1 <<<"$plan")
  while read -r app from to; do
    [[ -n $app ]] || continue
    update_app "$app" "$from" "$to" "$serial" "$kept" || { rc=$?; break; }
  done <<<"$plan"

  if (( rc == 0 )); then
    prev=$(manifest_last_serial)
    journal_finish ok
    manifest_record_serial "$serial"
    write_atomic "$LUNCHBOX_MANIFEST.minisig" < "$sig"
    write_atomic "$LUNCHBOX_MANIFEST" < "$m"
    jq --argjson s "$serial" '.serial = $s' "$LUNCHBOX_VAR/installed.json" | write_atomic "$LUNCHBOX_VAR/installed.json"
    if jq -e '.manifest_url' "$m" >/dev/null; then
      jq -r .manifest_url "$m" | write_atomic "$LUNCHBOX_VAR/manifest-url"
    fi
    update_prune "$prev"
    update_result ok "$serial" "${plan:+$(cut -d' ' -f1,3 <<<"$plan" | paste -sd, -)}"
    return 0
  fi
  journal_finish failed
  echo "$serial" | write_atomic "$LUNCHBOX_VAR/failed-serial"
  if (( rc == 2 )); then update_result rollback-failed "$serial" "$app: stopped, needs Matt"
  else update_result failed-rolled-back "$serial" "$app"; fi
  return 1
}
