#!/usr/bin/env bats
# The laptop's signing tools (DESIGN.md §4): sign.sh and promote.sh, with throwaway keys, never the real ones.

load helpers
bats_require_minimum_version 1.5.0

setup_file() { make_test_keys; }

setup() {
  setup_box
  export LUNCHBOX_SIGNING_KEY=$BATS_FILE_TMPDIR/primary.key LUNCHBOX_PUBKEYS_DIR=$BATS_TEST_TMPDIR/keys
  export LUNCHBOX_CHANNELS_DIR=$BATS_TEST_TMPDIR/channels
  mkdir -p "$LUNCHBOX_PUBKEYS_DIR" "$LUNCHBOX_CHANNELS_DIR"
  cp "$BATS_FILE_TMPDIR/primary.pub" "$BATS_FILE_TMPDIR/backup.pub" "$LUNCHBOX_PUBKEYS_DIR/"
  jq --arg e "$(date -u -d '+150 days' +%FT%TZ)" '.channel = "canary" | .serial = 7 | .expires = $e' \
    "$FIXTURES/manifest.json" > "$LUNCHBOX_CHANNELS_DIR/canary.json"
}

@test "sign: a signature every box verifies, its trusted comment naming channel and serial" {
  "$REPO/tools/sign.sh" "$LUNCHBOX_CHANNELS_DIR/canary.json"
  source "$REPO/lib/manifest.sh"
  cp "$LUNCHBOX_PUBKEYS_DIR"/*.pub "$LUNCHBOX_ETC/keys/"
  manifest_signature_ok "$LUNCHBOX_CHANNELS_DIR/canary.json" "$LUNCHBOX_CHANNELS_DIR/canary.json.minisig"
  grep -q 'trusted comment: lunchbox canary serial 7' "$LUNCHBOX_CHANNELS_DIR/canary.json.minisig"
}

@test "sign refuses an image without a digest, and a key the boxes don't trust" {
  jq '.apps.immich.images.server = "ghcr.io/immich-app/immich-server:v2"' "$LUNCHBOX_CHANNELS_DIR/canary.json" > "$BATS_TEST_TMPDIR/bad.json"
  refute "$REPO/tools/sign.sh" "$BATS_TEST_TMPDIR/bad.json"
  LUNCHBOX_SIGNING_KEY=$BATS_FILE_TMPDIR/stranger.key run "$REPO/tools/sign.sh" "$LUNCHBOX_CHANNELS_DIR/canary.json"
  [[ $status != 0 && $output == *"no key in keys/ verifies it"* ]]
}

@test "promote: the next channel, a serial above every channel's, signed" {
  echo '{"serial": 9}' > "$LUNCHBOX_CHANNELS_DIR/stable.json"
  "$REPO/tools/sign.sh" "$LUNCHBOX_CHANNELS_DIR/canary.json"
  "$REPO/tools/promote.sh" canary pilot
  local p=$LUNCHBOX_CHANNELS_DIR/pilot.json
  [[ $(jq -r .channel "$p") == pilot && $(jq -r .serial "$p") == 10 ]]
  # The rest of the release is unchanged.
  [[ $(jq -S 'del(.channel, .serial, .released)' "$p") == "$(jq -S 'del(.channel, .serial, .released)' "$LUNCHBOX_CHANNELS_DIR/canary.json")" ]]
  minisign -Vq -p "$LUNCHBOX_PUBKEYS_DIR/primary.pub" -m "$p" -x "$p.minisig"
}

@test "promote refuses an unsigned or tampered source, a manifest about to expire, and odd channels" {
  refute "$REPO/tools/promote.sh" canary pilot
  "$REPO/tools/sign.sh" "$LUNCHBOX_CHANNELS_DIR/canary.json"
  jq '.notes = "changed"' "$LUNCHBOX_CHANNELS_DIR/canary.json" > "$BATS_TEST_TMPDIR/x" && mv "$BATS_TEST_TMPDIR/x" "$LUNCHBOX_CHANNELS_DIR/canary.json"
  refute "$REPO/tools/promote.sh" canary pilot
  jq --arg e "$(date -u -d '+10 days' +%FT%TZ)" '.expires = $e | .notes = "x"' "$LUNCHBOX_CHANNELS_DIR/canary.json" > "$BATS_TEST_TMPDIR/x"
  mv "$BATS_TEST_TMPDIR/x" "$LUNCHBOX_CHANNELS_DIR/canary.json"
  "$REPO/tools/sign.sh" "$LUNCHBOX_CHANNELS_DIR/canary.json"
  refute "$REPO/tools/promote.sh" canary pilot
  refute "$REPO/tools/promote.sh" stable canary
  [[ ! -e $LUNCHBOX_CHANNELS_DIR/pilot.json ]]
}

# --- the paid updates gate (tools/gate.sh), with a stand-in wrangler ----------------------------------

gate_setup() {
  export LUNCHBOX_CONFIG_DIR=$BATS_TEST_TMPDIR/conf KV=$BATS_TEST_TMPDIR/kv
  mkdir -p "$LUNCHBOX_CONFIG_DIR" "$KV"
  echo 0123456789abcdef0123456789abcdef > "$LUNCHBOX_CONFIG_DIR/gate-kv-id"
  # The stand-in: "kv key put <key> --path <file> …" copies the file into $KV/<key>; anything else is logged.
  cat > "$BATS_TEST_TMPDIR/wrangler" <<'EOS'
#!/bin/bash
echo "$*" >> "$KV.log"
if [[ "$1$2$3" == kvkeyput ]]; then
  k=$4; shift 4
  while (( $# )); do [[ $1 == --path ]] && cp "$2" "$KV/$k"; shift; done
fi
EOS
  chmod +x "$BATS_TEST_TMPDIR/wrangler"
  export WRANGLER=$BATS_TEST_TMPDIR/wrangler
  "$REPO/tools/sign.sh" "$LUNCHBOX_CHANNELS_DIR/canary.json" >/dev/null 2>&1
}

@test "gate publish: a signed pilot or stable manifest goes to the gate's KV, signature first" {
  gate_setup
  "$REPO/tools/promote.sh" canary stable >/dev/null
  run "$REPO/tools/gate.sh" publish stable
  [[ $status -eq 0 && $output == *"published stable (serial 8)"* ]]
  cmp "$LUNCHBOX_CHANNELS_DIR/stable.json" "$KV/channel:stable.json"
  cmp "$LUNCHBOX_CHANNELS_DIR/stable.json.minisig" "$KV/channel:stable.json.minisig"
  [[ $(head -1 "$KV.log") == *"channel:stable.json.minisig"* && $(cat "$KV.log") == *"--remote"* ]]
}

@test "gate publish refuses a tampered manifest, the wrong channel, and canary" {
  gate_setup
  "$REPO/tools/promote.sh" canary stable >/dev/null
  jq '.serial = 99' "$LUNCHBOX_CHANNELS_DIR/stable.json" > "$BATS_TEST_TMPDIR/t" && mv "$BATS_TEST_TMPDIR/t" "$LUNCHBOX_CHANNELS_DIR/stable.json"
  refute "$REPO/tools/gate.sh" publish stable
  cp "$LUNCHBOX_CHANNELS_DIR/canary.json" "$LUNCHBOX_CHANNELS_DIR/pilot.json"
  "$REPO/tools/sign.sh" "$LUNCHBOX_CHANNELS_DIR/pilot.json" >/dev/null 2>&1 || true
  refute "$REPO/tools/gate.sh" publish pilot
  refute "$REPO/tools/gate.sh" publish canary
  [[ -z $(ls -A "$KV") ]]
}

@test "gate issue: a key shaped like Gumroad's, printed once; only its hash and expiry are stored" {
  gate_setup
  run --separate-stderr "$REPO/tools/gate.sh" issue --days 365 --note "box lb-0002"
  [[ $status -eq 0 && $output =~ ^[0-9A-F]{8}-[0-9A-F]{8}-[0-9A-F]{8}-[0-9A-F]{8}$ ]]
  key=$output
  stored=$KV/issued:$(printf '%s' "$key" | sha256sum | cut -d' ' -f1)
  [[ -f $stored && $(jq -r .note "$stored") == "box lb-0002" ]]
  (( $(date -d "$(jq -r .expires "$stored")" +%s) - $(date +%s) > 364 * 86400 ))
  refute grep -rq "$key" "$KV" "$KV.log"
  refute "$REPO/tools/gate.sh" issue --days 365
}

@test "gate revoke: the key's record ends now" {
  gate_setup
  "$REPO/tools/gate.sh" revoke ABCDEF01-23456789-ABCDEF01-23456789 >/dev/null
  stored=$KV/issued:$(printf '%s' ABCDEF01-23456789-ABCDEF01-23456789 | sha256sum | cut -d' ' -f1)
  (( $(date -d "$(jq -r .expires "$stored")" +%s) <= $(date +%s) ))
}

@test "gate: no KV namespace yet means a clear message, before anything is sent" {
  gate_setup
  rm "$LUNCHBOX_CONFIG_DIR/gate-kv-id"
  run "$REPO/tools/gate.sh" publish stable
  [[ $status -ne 0 ]]
  "$REPO/tools/promote.sh" canary stable >/dev/null
  run "$REPO/tools/gate.sh" publish stable
  [[ $status -ne 0 && $output == *"tools/gate.sh setup"* ]]
  [[ ! -e $KV.log ]]
}
