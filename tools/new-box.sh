#!/bin/bash
# For the laptop: gives a newly installed box its identity (DESIGN.md §3 "Two ways in"). The box has
# installed itself from the stick and joined the support tailnet as lunchbox-new-<serial>; this, over SSH
# through the tailnet, gives it its box ID and channel, creates its Healthchecks check and points its
# daily report there, renames it in the tailnet to its box ID, and has it report straight away.
#
#   tools/new-box.sh lunchbox-new-<serial> --id lb-0007 [--channel stable] [--report-url <url> | --healthchecks]
#
# --healthchecks makes the check with the Healthchecks.io API (one check per box: a daily ping, two
# hours' grace). Its API key is read from HEALTHCHECKS_API_KEY_FILE (by default
# ~/.config/lunchbox/healthchecks-api-key), never from the repo or the command line.
# Refused if the box's support switch is off: Matt's tools don't open a session then (DESIGN.md §7).
set -euo pipefail
die() { echo "new-box: $*" >&2; exit 1; }

host=${1:-}
shift || true
id='' channel=stable report='' hc=''
while (( $# )); do
  case $1 in
    --id) id=$2; shift 2 ;;
    --channel) channel=$2; shift 2 ;;
    --report-url) report=$2; shift 2 ;;
    --healthchecks) hc=1; shift ;;
    *) die "unknown option $1" ;;
  esac
done
[[ -n $host && $id =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "usage: $0 <box's tailnet name> --id <lb-NNNN> [--channel …] [--report-url <url> | --healthchecks]"
[[ $channel =~ ^(canary|pilot|stable)$ ]] || die "--channel: canary, pilot or stable"
[[ -z $report || $report == https://* ]] || die "--report-url must be https://"
[[ -z $report || -z $hc ]] || die "--report-url or --healthchecks, not both"

box() { ssh -o BatchMode=yes -o ConnectTimeout=10 "lunchbox@$host" "$@"; }

state=$(box 'sudo lunchbox support status' | sed -n 's/^support: //p') || die "can't reach lunchbox@$host over SSH"
[[ $state == on ]] || die "$host's support switch is $state: not opening a session"
box 'test ! -e /var/lib/lunchbox-firstboot/pending' || die "$host's first-boot install hasn't finished (sudo tail /var/log/lunchbox-firstboot.log)"

if [[ -n $hc ]]; then
  keyfile=${HEALTHCHECKS_API_KEY_FILE:-$HOME/.config/lunchbox/healthchecks-api-key}
  [[ -s $keyfile ]] || die "no Healthchecks API key in $keyfile"
  report=$(curl -fsS -m 30 -H "X-Api-Key: $(cat "$keyfile")" -H 'Content-Type: application/json' \
    -d "$(jq -nc --arg n "$id" '{name: $n, tags: "lunchbox", timeout: 86400, grace: 7200, unique: ["name"]}')" \
    https://healthchecks.io/api/v3/checks/ | jq -er .ping_url) || die "couldn't create the Healthchecks check"
  echo "Healthchecks check $id: $report"
fi

box "sudo lunchbox set BOX_ID '$id' && sudo lunchbox set CHANNEL '$channel'"
[[ -z $report ]] || box "sudo lunchbox set REPORT_URL '$report'"
echo "applying (lunchbox install)…"
box 'sudo lunchbox install' >/dev/null 2>&1 || die "lunchbox install failed on the box: ssh lunchbox@$host 'sudo lunchbox install' shows why"
box 'sudo lunchbox heartbeat' 2>&1 | tail -1
# Last: its name in the tailnet changes, so this session's address stops working.
box "sudo tailscale set --hostname='$id'"
echo "$host is now $id on the $channel channel. In the support tailnet it's $id from here on."
