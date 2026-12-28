#!/bin/bash
# For the laptop: moves a release on to the next channel (DESIGN.md §4, §10): canary → pilot → stable.
# The manifest is copied with its channel changed and a serial higher than every channel's (serials only
# ever go up, across all channels), released now, and signed. Pilot and stable aren't committed: they're
# served by the paid updates gate, so publish the result with tools/gate.sh publish <channel>.
#
#   tools/promote.sh canary pilot
#   tools/promote.sh pilot stable
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "promote: $*" >&2; exit 1; }

from=${1:-} to=${2:-}
case "$from $to" in "canary pilot"|"pilot stable"|"canary stable") ;; *) die "usage: $0 canary pilot | pilot stable" ;; esac
CH=${LUNCHBOX_CHANNELS_DIR:-channels}
src=$CH/$from.json dest=$CH/$to.json
[[ -f $src && -f $src.minisig ]] || die "no signed $src"
ok=''
for pub in "${LUNCHBOX_PUBKEYS_DIR:-keys}"/*.pub; do
  [[ -f $pub ]] && minisign -Vq -p "$pub" -m "$src" -x "$src.minisig" 2>/dev/null && ok=1
done
[[ -n $ok ]] || die "$src's signature doesn't verify with keys/: not promoting it"
(( $(date -u -d "$(jq -r .expires "$src")" +%s) - $(date -u +%s) > 30 * 86400 )) ||
  die "$src expires within 30 days: make a new release with tools/make-manifest.sh instead"

serial=0
for f in "$CH"/*.json; do
  [[ -f $f ]] && (( $(jq -r '.serial // 0' "$f") > serial )) && serial=$(jq -r .serial "$f")
done
serial=$((serial + 1))
jq --arg c "$to" --argjson s "$serial" --arg r "$(date -u +%FT%TZ)" '.channel = $c | .serial = $s | .released = $r' "$src" > "$dest.new"
mv "$dest.new" "$dest"
tools/sign.sh "$dest"
echo "promoted $from (serial $(jq -r .serial "$src")) to $to as serial $serial. Publish it: tools/gate.sh publish $to"
