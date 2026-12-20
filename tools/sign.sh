#!/bin/bash
# For the laptop: signs a channel manifest with the primary key (DESIGN.md §4), then checks the
# signature with the public keys in keys/, as a box would.
#
#   tools/sign.sh channels/canary.json            (writes channels/canary.json.minisig)
#
# The secret key: LUNCHBOX_SIGNING_KEY, by default ~/.minisign/lunchbox-primary.key (minisign asks for
# its password). The trusted comment names the channel and serial, so a signature can't be mistaken
# for another manifest's.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "sign: $*" >&2; exit 1; }

m=${1:-}
[[ -f $m ]] || die "usage: $0 <manifest.json>"
key=${LUNCHBOX_SIGNING_KEY:-$HOME/.minisign/lunchbox-primary.key}
[[ -f $key ]] || die "no secret key at $key"
jq -e '.schema == 1 and (.channel | test("^(canary|pilot|stable)$")) and (.serial | type == "number")' "$m" >/dev/null ||
  die "$m isn't a schema 1 manifest with a channel and serial"
# Every image pinned by digest (a box refuses the manifest otherwise).
jq -e '[.apps[].images[]] | all(test("@sha256:[0-9a-f]{64}$"))' "$m" >/dev/null || die "$m has an image without a digest"
minisign -S -s "$key" -m "$m" -x "$m.minisig" -t "lunchbox $(jq -r .channel "$m") serial $(jq -r .serial "$m")"
ok=''
for pub in "${LUNCHBOX_PUBKEYS_DIR:-keys}"/*.pub; do
  [[ -f $pub ]] && minisign -Vq -p "$pub" -m "$m" -x "$m.minisig" 2>/dev/null && ok=1
done
[[ -n $ok ]] || die "signed, but no key in keys/ verifies it: is the secret key the primary one?"
echo "signed $m ($(jq -r '"\(.channel), serial \(.serial)"' "$m"))"
