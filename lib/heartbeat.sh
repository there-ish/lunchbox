# shellcheck shell=bash
# Lunchbox: the daily heartbeat (DESIGN.md §6). One HTTPS request to the box's REPORT_URL: "…/<id>" when
# all is well, "…/<id>/fail" when anything needs Matt, with a small JSON body that holds nothing about
# the family's content. The service at the other end (Healthchecks.io to start with) emails when a ping
# says fail, or doesn't come.

[[ -n ${_LUNCHBOX_HEARTBEAT:-} ]] && return 0
_LUNCHBOX_HEARTBEAT=1
for _f in common config support licence tailscale; do
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/$_f.sh"
done
unset _f

: "${LUNCHBOX_DATA:=$LUNCHBOX_ROOT/data}"
HEARTBEAT_BACKUP_MAX_DAYS=3     # a backup older than this is a failure
HEARTBEAT_FIRST_UPLOAD_DAYS=14  # how long the first upload may take before that applies
HEARTBEAT_CHECK_MAX_DAYS=7      # no successful update check for this long is a failure

# The exit node's state (off, waiting or ready); off on a box without Tailscale.
_hb_exit_node() {
  if [[ ${TAILSCALE:-on} != off ]] && command -v tailscale >/dev/null; then ts_exit_node_state; else echo off; fi
}

_days_since() { # <ISO time>: whole days since then (a large number if empty)
  [[ -n $1 && $1 != null ]] || { echo 99999; return; }
  echo $(( ($(now_epoch) - $(iso_to_epoch "$1")) / 86400 ))
}

# heartbeat_problems <apps health: 0 or 1>: one line per thing that needs Matt; none when all is well.
heartbeat_problems() {
  local health=$1 b u v age setup pct
  (( health == 0 )) || echo "apps: not all healthy"

  if [[ ! -s ${BACKUP_CONF:-$LUNCHBOX_ETC/rclone.conf} ]]; then
    echo "backup: not configured"
  else
    b=$(cat "$LUNCHBOX_VAR/last-backup.json" 2>/dev/null || echo '{}')
    age=$(_days_since "$(jq -r '.last_ok // empty' <<<"$b")")
    setup=$(_days_since "$(cat "$LUNCHBOX_VAR/backup-setup" 2>/dev/null || true)")
    if (( age > HEARTBEAT_BACKUP_MAX_DAYS )); then
      if [[ $(jq -r '.last_ok // empty' <<<"$b") == "" ]] && (( setup <= HEARTBEAT_FIRST_UPLOAD_DAYS )); then :
      elif [[ $(jq -r '.last_ok // empty' <<<"$b") == "" ]]; then echo "backup: the first upload hasn't finished"
      else echo "backup: last good one $age days ago"; fi
    fi
    v=$(cat "$LUNCHBOX_VAR/last-verify.json" 2>/dev/null || echo '{}')
    [[ $(jq -r '.result // "ok"' <<<"$v") == ok ]] || echo "backup: restore test failed ($(jq -r .detail <<<"$v"))"
  fi

  u=$(cat "$LUNCHBOX_VAR/last-update.json" 2>/dev/null || echo '{}')
  case $(jq -r '.result // "none"' <<<"$u") in
    ok|up-to-date|waiting|none|fetch-failed) ;;
    licence-*) ;;  # said by licence_problem, below
    *) echo "update: $(jq -r '"\(.result), serial \(.serial // "?")\(if .detail != "" then ": \(.detail)" else "" end)"' <<<"$u")" ;;
  esac
  # Paused for want of a licence (DESIGN.md §4): say that, not "no successful check".
  v=$(cat "$LUNCHBOX_VAR/manifest-url" 2>/dev/null || echo "${MANIFEST_URL:-}")
  licence_problem "$v"
  if [[ $(jq -r '.result // ""' <<<"$u") != licence-* ]]; then
    age=$(_days_since "$(cat "$LUNCHBOX_VAR/last-update-check" 2>/dev/null || true)")
    (( age <= HEARTBEAT_CHECK_MAX_DAYS )) || echo "update: no successful check for $age days"
  fi

  for d in "$LUNCHBOX_STATE" "$LUNCHBOX_DATA"; do
    pct=$(df --output=pcent "$d" 2>/dev/null | tail -1 | tr -dc 0-9)
    [[ -z $pct ]] || (( pct <= 90 )) || echo "disk: $d is ${pct}% full"
  done

  # The family apps short of memory: over the last five minutes, all their tasks stalled on memory
  # for more than 5% of the time (DESIGN.md §2).
  pct=$(sed -nE 's/^full avg10=[0-9.]+ avg60=[0-9.]+ avg300=([0-9]+).*/\1/p' "${HEARTBEAT_CGROUP:-/sys/fs/cgroup}/lunchbox.slice/memory.pressure" 2>/dev/null || true)
  [[ -z $pct ]] || (( pct <= 5 )) || echo "memory: the family apps are short of memory (stalled ${pct}% of the last 5 minutes)"
  if declare -F ownapp_uncapped >/dev/null; then
    u=$(ownapp_uncapped | paste -sd' ')
    [[ -z $u ]] || echo "own apps: containers outside every cap: $u"
  fi
  # A device the family added to their tailnet drops off after 180 days unless key expiry is turned off
  # (handover asks them to): warn 30 days ahead (DESIGN.md §7).
  if [[ ${TAILSCALE:-on} != off ]] && command -v tailscale >/dev/null; then
    u=$(tailscale status --json 2>/dev/null | jq -r '.Self.KeyExpiry // empty' || true)
    if [[ -n $u ]] && (( $(iso_to_epoch "$u" || echo 0) - $(now_epoch) < 30 * 86400 )); then
      echo "tailscale: the box's key expires ${u%%T*}: turn off key expiry in the Tailscale console"
    fi
  fi
  u=$(systemctl list-units --failed --plain --no-legend 'lunchbox-vm@*' 2>/dev/null | awk '{print $1}' | paste -sd' ')
  [[ -z $u ]] || echo "isolated VMs: failed: $u"
  return 0
}

# heartbeat_body <problems>: the JSON sent (§6).
heartbeat_body() {
  local problems=$1 free_ssd free_data
  free_ssd=$(( 100 - $(df --output=pcent "$LUNCHBOX_STATE" 2>/dev/null | tail -1 | tr -dc 0-9 || echo 100) ))
  free_data=$(( 100 - $(df --output=pcent "$LUNCHBOX_DATA" 2>/dev/null | tail -1 | tr -dc 0-9 || echo 100) ))
  jq -nc \
    --arg box "${BOX_ID:-}" --arg lb "${LUNCHBOX_VERSION:-}" --arg ch "${CHANNEL:-}" \
    --argjson inst "$(cat "$LUNCHBOX_VAR/installed.json" 2>/dev/null || echo '{}')" \
    --argjson upd "$(cat "$LUNCHBOX_VAR/last-update.json" 2>/dev/null || echo '{}')" \
    --argjson bak "$(cat "$LUNCHBOX_VAR/last-backup.json" 2>/dev/null || echo '{}')" \
    --argjson ver "$(cat "$LUNCHBOX_VAR/last-verify.json" 2>/dev/null || echo '{}')" \
    --argjson lic "$(cat "$LUNCHBOX_VAR/licence.json" 2>/dev/null || echo '{}')" \
    --arg problems "$problems" --argjson ssd "$free_ssd" --argjson data "$free_data" \
    --argjson sec "$(apt-get -s upgrade 2>/dev/null | grep -c '^Inst .*-security' || true)" \
    --argjson reboot "$([[ -f /run/reboot-required ]] && echo true || echo false)" \
    --argjson up "$(( $(cut -d. -f1 /proc/uptime) / 86400 ))" --arg support "$(support_state)" \
    --argjson owner_keys "$(owner_keys_count)" --arg exit_node "$(_hb_exit_node)" '
    {box: $box, lunchbox: $lb, serial: ($inst.serial // null), channel: $ch,
     result: (if $problems == "" then "ok" else "fail" end),
     problems: ($problems | split("\n") | map(select(. != ""))),
     apps: (($inst.apps // {}) | map_values(.version)),
     update: {result: ($upd.result // null), serial: ($upd.serial // null), time: ($upd.time // null)},
     backup: {last_ok: ($bak.last_ok // null), last_result: ($bak.result // null),
              skipped_too_long: ($bak.skipped_too_long // 0),
              restore_test: ($ver.result // null), restore_test_time: ($ver.time // null)},
     licence: {state: ($lic.state // null), expires: ($lic.expires // null)},
     disk: {ssd_free_pct: $ssd, data_free_pct: $data},
     support: $support, owner_keys: $owner_keys, exit_node: $exit_node, security_updates_pending: $sec, reboot_required: $reboot, uptime_days: $up}'
}

# heartbeat_send <body> <ok|fail>: pings REPORT_URL (nothing to send if it's empty: reporting off).
heartbeat_send() {
  local body=$1 result=$2 url=${REPORT_URL:-}
  [[ -n $url ]] || return 0
  url=${url%/}
  [[ $result == ok ]] || url+=/fail
  curl -fsS -m 30 --retry 3 --retry-delay 10 -o /dev/null --data-binary "$body" "$url" ||
    { warn "heartbeat: couldn't reach the report URL"; return 1; }
}
