#!/usr/bin/env bats
# box.env is read as data, never run, and bad values are refused; secrets are made once.

load helpers

setup() {
  setup_box
  source "$REPO/lib/config.sh"
  unset BOX_ID CHANNEL TZ FAMILY_NAME DOMAIN EXTRAS TAILSCALE STATE_DEVICE
  E=$LUNCHBOX_ETC/box.env
}

@test "defaults when box.env is missing" {
  config_load
  [[ $CHANNEL == stable && $TZ == Etc/UTC && $TAILSCALE == on ]]
  [[ $MANIFEST_URL == https://raw.githubusercontent.com/there-ish/lunchbox/main/channels ]]
}

@test "settings, comments, blank lines and quotes" {
  cat > "$E" <<'EOF'
# a comment
CHANNEL=canary

TZ="Australia/Perth"
FAMILY_NAME='The Testers'
STATE_DEVICE=/dev/vdb
EOF
  config_load
  [[ $CHANNEL == canary && $TZ == Australia/Perth && $FAMILY_NAME == "The Testers" && $STATE_DEVICE == /dev/vdb ]]
}

@test "box.env is never run as a script" {
  cat > "$E" <<EOF
FAMILY_NAME=\$(touch $BATS_TEST_TMPDIR/pwned)
\$(touch $BATS_TEST_TMPDIR/pwned2)
EOF
  config_load 2>/dev/null
  [[ ! -e $BATS_TEST_TMPDIR/pwned && ! -e $BATS_TEST_TMPDIR/pwned2 ]]
  [[ $FAMILY_NAME == "\$(touch $BATS_TEST_TMPDIR/pwned)" ]]
}

@test "unknown settings are ignored, not set" {
  printf 'PATH=/evil\nLD_PRELOAD=/evil.so\n' > "$E"
  run config_load
  [[ $output == *"unknown setting PATH"* && $output == *"unknown setting LD_PRELOAD"* ]]
  config_load 2>/dev/null
  [[ $PATH != /evil ]]
}

@test "bad channel, time zone or box ID is refused" {
  echo CHANNEL=beta > "$E"
  refute config_load
  echo TZ=Mars/Olympus > "$E"
  refute config_load
  echo 'BOX_ID=../etc' > "$E"
  refute config_load
}

@test "a secret is made once and kept" {
  local a b
  a=$(secret immich-db)
  b=$(secret immich-db)
  [[ ${#a} == 40 && $a == "$b" && $a =~ ^[A-Za-z0-9]+$ ]]
  [[ $(stat -c %a "$LUNCHBOX_ETC/secrets/immich-db") == 600 ]]
  [[ $(stat -c %a "$LUNCHBOX_ETC/secrets") == 700 ]]
  refute secret "../escape"
}
