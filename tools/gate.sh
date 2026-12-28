#!/bin/bash
# For the laptop: the paid updates gate (DESIGN.md §4, "Paid updates"), a Cloudflare Worker in gate/.
# Its account-specific settings stay out of the repo, in ~/.config/lunchbox/:
#   gumroad-product-id   the Gumroad membership's product ID (stored in the Worker as a secret)
#   gate-kv-id           the Worker's KV namespace ID (written by setup)
#
#   tools/gate.sh setup                      once: make the KV namespace, store the product ID
#   tools/gate.sh deploy                     publish the Worker at https://updates.there-ish.com/
#   tools/gate.sh publish pilot|stable       put channels/<channel>.json and its .minisig in the gate
#   tools/gate.sh issue --days <n> --note <text>
#                                            a key of there-ish's own (a sold box's first year, a pilot
#                                            box): prints it once; only its hash is stored
#   tools/gate.sh revoke <key>               ends a key now (one of there-ish's own, or a Gumroad one)
#
# Needs wrangler (npx wrangler, after a one-off wrangler login) and minisign, jq, sha256sum.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "gate: $*" >&2; exit 1; }

CONF=${LUNCHBOX_CONFIG_DIR:-$HOME/.config/lunchbox}
WRANGLER=${WRANGLER:-npx --yes wrangler@4}
HOST=updates.there-ish.com
CH=${LUNCHBOX_CHANNELS_DIR:-channels}

kv_id() {
  [[ -s $CONF/gate-kv-id ]] || die "no $CONF/gate-kv-id: run tools/gate.sh setup first"
  cat "$CONF/gate-kv-id"
}

# The Worker's wrangler config, made fresh each time so the KV namespace ID never lands in the repo.
config() {
  local f id
  id=$(kv_id) || exit 1
  f=$(mktemp --suffix=.toml)
  cat > "$f" <<EOF
name = "lunchbox-gate"
main = "$PWD/gate/worker.js"
compatibility_date = "2026-12-01"
workers_dev = false
routes = [{ pattern = "$HOST", custom_domain = true }]
kv_namespaces = [{ binding = "LUNCHBOX", id = "$id" }]
[vars]
CANARY_BASE = "https://raw.githubusercontent.com/there-ish/lunchbox/main/channels"
[observability]
enabled = false
EOF
  echo "$f"
}

# shellcheck disable=SC2086  # WRANGLER is a command and its arguments
kv_put() { # <key> <value file>
  local id
  id=$(kv_id) || exit 1
  $WRANGLER kv key put "$1" --path "$2" --namespace-id "$id" --remote >/dev/null
}

case ${1:-} in
  setup)
    [[ -s $CONF/gumroad-product-id ]] || die "put the Gumroad product ID in $CONF/gumroad-product-id first"
    if [[ ! -s $CONF/gate-kv-id ]]; then
      id=$($WRANGLER kv namespace create lunchbox-gate | grep -oE '"?id"? *[=:] *"[0-9a-f]{32}"' | grep -oE '[0-9a-f]{32}' | head -1) ||
        die "couldn't read the new namespace's ID from wrangler; put it in $CONF/gate-kv-id yourself"
      mkdir -p "$CONF"
      ( umask 077; echo "$id" > "$CONF/gate-kv-id" )
      echo "KV namespace $id saved in $CONF/gate-kv-id"
    fi
    cfg=$(config)
    tr -d '[:space:]' < "$CONF/gumroad-product-id" | $WRANGLER secret put GUMROAD_PRODUCT_ID --config "$cfg"
    rm -f "$cfg"
    echo "set up. Next: tools/gate.sh deploy"
    ;;
  deploy)
    kv_id >/dev/null
    node --test gate/test/ >/dev/null || die "the gate's tests fail: not deploying"
    cfg=$(config)
    $WRANGLER deploy --config "$cfg"
    rm -f "$cfg"
    ;;
  publish)
    kv_id >/dev/null
    ch=${2:-}
    [[ $ch == pilot || $ch == stable ]] || die "usage: $0 publish pilot|stable"
    f=$CH/$ch.json
    [[ -f $f && -f $f.minisig ]] || die "no signed $f (tools/promote.sh makes it)"
    [[ $(jq -r .channel "$f") == "$ch" ]] || die "$f says it's for channel $(jq -r .channel "$f")"
    ok=''
    for pub in "${LUNCHBOX_PUBKEYS_DIR:-keys}"/*.pub; do
      [[ -f $pub ]] && minisign -Vq -p "$pub" -m "$f" -x "$f.minisig" 2>/dev/null && ok=1
    done
    [[ -n $ok ]] || die "$f's signature doesn't verify with keys/: not publishing it"
    # The signature first, so a box never sees a new manifest with the old signature for long.
    kv_put "channel:$ch.json.minisig" "$f.minisig"
    kv_put "channel:$ch.json" "$f"
    echo "published $ch (serial $(jq -r .serial "$f")) to https://$HOST/channels/$ch.json"
    ;;
  issue)
    kv_id >/dev/null
    shift
    days='' note=''
    while (( $# )); do
      case $1 in
        --days) days=$2; shift 2 ;;
        --note) note=$2; shift 2 ;;
        *) die "issue: unknown option $1" ;;
      esac
    done
    [[ $days =~ ^[1-9][0-9]*$ && -n $note ]] || die "usage: $0 issue --days <n> --note <which box, for whom>"
    # The same shape as Gumroad's keys: four groups of 8 hex digits.
    key=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | tr a-f A-F | sed -E 's/(.{8})(.{8})(.{8})(.{8})/\1-\2-\3-\4/')
    expires=$(date -u -d "+$days days" +%FT%TZ)
    tmp=$(mktemp)
    jq -n --arg e "$expires" --arg n "$note" '{expires: $e, note: $n}' > "$tmp"
    kv_put "issued:$(printf '%s' "$key" | sha256sum | cut -d' ' -f1)" "$tmp"
    rm -f "$tmp"
    echo "$key"
    echo "valid until $expires ($note). It's shown only now: give it to the box with lunchbox licence set." >&2
    ;;
  revoke)
    kv_id >/dev/null
    key=${2:-}
    [[ $key =~ ^[A-Za-z0-9-]{16,80}$ ]] || die "usage: $0 revoke <key>"
    tmp=$(mktemp)
    jq -n --arg e "$(date -u +%FT%TZ)" '{expires: $e, note: "revoked"}' > "$tmp"
    kv_put "issued:$(printf '%s' "$key" | sha256sum | cut -d' ' -f1)" "$tmp"
    rm -f "$tmp"
    echo "revoked: boxes using that key stop getting updates (a Gumroad key too: this overrides Gumroad)"
    ;;
  *) sed -n '2,16s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
