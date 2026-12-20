# shellcheck shell=bash
# Shared set-up for the unit tests. Each test gets its own empty LUNCHBOX_* folders, so nothing touches
# the real system. Test keys are made fresh for each test file, so no secret key is ever in the repo.

REPO=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
FIXTURES=$REPO/tests/fixtures

# Call from setup_file: a primary, a backup and a stranger's key pair, all without passwords.
make_test_keys() {
  local k
  for k in primary backup stranger; do
    minisign -G -W -p "$BATS_FILE_TMPDIR/$k.pub" -s "$BATS_FILE_TMPDIR/$k.key" >/dev/null
  done
}

setup_box() {
  export LUNCHBOX_ETC=$BATS_TEST_TMPDIR/etc LUNCHBOX_VAR=$BATS_TEST_TMPDIR/var
  export LUNCHBOX_ROOT=$BATS_TEST_TMPDIR/srv
  export LUNCHBOX_POOL=$LUNCHBOX_ROOT/pool LUNCHBOX_STATE=$LUNCHBOX_ROOT/state
  export LUNCHBOX_NOW=2027-02-01T03:00:00Z
  mkdir -p "$LUNCHBOX_ETC/keys" "$LUNCHBOX_VAR"
  if [[ -f $BATS_FILE_TMPDIR/primary.pub ]]; then
    cp "$BATS_FILE_TMPDIR/primary.pub" "$BATS_FILE_TMPDIR/backup.pub" "$LUNCHBOX_ETC/keys/"
  fi
}

# sign <file> [key]: signs with a test key (primary by default), writing <file>.minisig.
sign() {
  minisign -S -s "$BATS_FILE_TMPDIR/${2:-primary}.key" -m "$1" -x "$1.minisig" >/dev/null
}

# manifest [jq filter]: writes the sample manifest, changed by the filter, to $M and signs it.
manifest() {
  M=$BATS_TEST_TMPDIR/stable.json
  jq "${1:-.}" "$FIXTURES/manifest.json" > "$M"
  sign "$M"
}

# refute <command…>: fails the test if the command succeeds. (A plain "! command" never fails a test,
# because bash's errexit ignores negated commands.)
refute() {
  if "$@"; then echo "expected to fail, but succeeded: $*" >&2; return 1; fi
}
