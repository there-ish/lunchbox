#!/usr/bin/env bats
# The laptop's signing tools (DESIGN.md §4): sign.sh and promote.sh, with throwaway keys, never the real ones.

load helpers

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
