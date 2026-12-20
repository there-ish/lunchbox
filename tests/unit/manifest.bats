#!/usr/bin/env bats
# Manifest checks (DESIGN.md §4): every way a manifest can be wrong is refused, for the right reason.

load helpers

setup_file() { make_test_keys; }

setup() {
  setup_box
  source "$REPO/lib/manifest.sh"
}

verify() { manifest_verify "$M" "$M.minisig" "${CHANNEL:-stable}" "${LAST:-6}"; }

expect_reject() { # <reason>
  if verify; then echo "accepted, expected $1"; return 1; fi
  [[ $MANIFEST_REJECT_REASON == "$1" ]] || { echo "rejected as $MANIFEST_REJECT_REASON, expected $1"; return 1; }
}

# --- accepted ---------------------------------------------------------------------------------------

@test "a good manifest signed with the primary key is accepted" {
  manifest
  verify
  [[ -z $MANIFEST_REJECT_REASON ]]
}

@test "a manifest signed with the backup key is accepted" {
  manifest
  sign "$M" backup
  verify
}

@test "manifest_url and a missing lunchbox field are allowed" {
  manifest '.manifest_url = "https://example.invalid/stable.json" | del(.lunchbox)'
  verify
}

# --- signature --------------------------------------------------------------------------------------

@test "unsigned: no signature file" {
  manifest
  rm "$M.minisig"
  expect_reject missing
}

@test "tampered: the body changed after signing" {
  manifest
  sed -i 's/v2.6.1/v2.6.2/g' "$M"
  expect_reject bad-signature
}

@test "signed by a key the box doesn't have" {
  manifest
  sign "$M" stranger
  expect_reject bad-signature
}

@test "a valid signature from a different file" {
  manifest
  cp "$M.minisig" "$BATS_TEST_TMPDIR/other.minisig"
  manifest '.serial = 8'
  cp "$BATS_TEST_TMPDIR/other.minisig" "$M.minisig"
  expect_reject bad-signature
}

@test "no keys on the box: nothing verifies" {
  manifest
  rm "$LUNCHBOX_ETC"/keys/*.pub
  expect_reject bad-signature
}

@test "the signature is checked before the content is read" {
  printf 'not json' > "$BATS_TEST_TMPDIR/stable.json"
  M=$BATS_TEST_TMPDIR/stable.json
  echo junk > "$M.minisig"
  expect_reject bad-signature
}

@test "signed, but not JSON" {
  M=$BATS_TEST_TMPDIR/stable.json
  printf 'not json' > "$M"
  sign "$M"
  expect_reject bad-json
}

@test "too big to be a manifest" {
  M=$BATS_TEST_TMPDIR/stable.json
  head -c 1048577 /dev/zero > "$M"
  sign "$M"
  expect_reject too-big
}

# --- content ----------------------------------------------------------------------------------------

@test "unknown schema" {
  manifest '.schema = 2'
  expect_reject unknown-schema
}

@test "wrong channel: a canary manifest served to a stable box" {
  manifest '.channel = "canary"'
  expect_reject wrong-channel
}

@test "replayed: the same serial as the last one applied" {
  manifest
  LAST=7 expect_reject replayed-serial
}

@test "replayed: an older serial" {
  manifest
  LAST=12 expect_reject replayed-serial
}

@test "serial must be a whole number above zero" {
  local s
  for s in '"8"' 7.5 0 -1 null; do
    manifest ".serial = $s"
    expect_reject bad-field
  done
}

@test "expired" {
  manifest
  LUNCHBOX_NOW=2027-06-14T00:00:00Z expect_reject expired
}

@test "missing or unreadable expiry" {
  manifest 'del(.expires)'
  expect_reject bad-field
  manifest '.expires = "soon"'
  expect_reject bad-field
}

@test "an image with a tag but no digest" {
  manifest '.apps.nextcloud.images.db = "docker.io/library/mariadb:11.4.9"'
  expect_reject unpinned-image
  [[ $(verify 2>&1) == *nextcloud.db* ]]
}

@test "an image tagged latest, without a digest" {
  manifest '.apps.immich.images.redis = "docker.io/valkey/valkey:latest"'
  expect_reject unpinned-image
}

@test "a digest that's too short" {
  manifest '.apps.immich.images.redis = "docker.io/valkey/valkey:8@sha256:abc123"'
  expect_reject unpinned-image
}

@test "an app with no images, and a manifest with no apps" {
  manifest '.apps.navidrome.images = {}'
  expect_reject unpinned-image
  manifest '.apps = {}'
  expect_reject unpinned-image
}

@test "a template that tries to leave the templates folder" {
  manifest '.apps.immich.template = "../../etc/passwd"'
  expect_reject bad-field
}

@test "an upgrade_from that's empty or has odd characters" {
  manifest '.apps.immich.upgrade_from = []'
  expect_reject bad-field
  manifest '.apps.immich.upgrade_from = ["v2.5.*; rm -rf /"]'
  expect_reject bad-field
}

@test "a Lunchbox release not over https, or with a bad checksum" {
  manifest '.lunchbox.url = "http://example.invalid/x.tar.gz"'
  expect_reject bad-field
  manifest '.lunchbox.sha256 = "1234"'
  expect_reject bad-field
}

@test "a Nextcloud app without a checksum, or not over https" {
  manifest 'del(.apps.nextcloud.nc_apps.calendar.sha256)'
  expect_reject bad-field
  manifest '.apps.nextcloud.nc_apps.calendar.url = "http://example.invalid/c.tar.gz"'
  expect_reject bad-field
  manifest '.apps.nextcloud.nc_apps.calendar = "6.1.2"'
  expect_reject bad-field
  manifest '.apps.nextcloud.nc_apps["../x"] = .apps.nextcloud.nc_apps.calendar'
  expect_reject bad-field
}

@test "a manifest_url not over https" {
  manifest '.manifest_url = "http://example.invalid/stable.json"'
  expect_reject bad-field
}

# --- release download, serial record, fetch ----------------------------------------------------------

@test "the downloaded release must match the signed sha256" {
  manifest
  printf 'test release\n' > "$BATS_TEST_TMPDIR/release.tar.gz"
  manifest_release_ok "$M" "$BATS_TEST_TMPDIR/release.tar.gz"
  printf 'something else\n' > "$BATS_TEST_TMPDIR/release.tar.gz"
  refute manifest_release_ok "$M" "$BATS_TEST_TMPDIR/release.tar.gz"
  [[ $MANIFEST_REJECT_REASON == release-checksum ]]
}

@test "the applied serial starts at 0 and only goes up" {
  [[ $(manifest_last_serial) == 0 ]]
  manifest_record_serial 7
  [[ $(manifest_last_serial) == 7 ]]
  refute manifest_record_serial 7
  refute manifest_record_serial 3
  refute manifest_record_serial abc
  manifest_record_serial 8
  [[ $(manifest_last_serial) == 8 ]]
}

@test "fetch gets the manifest and its signature" {
  manifest
  LUNCHBOX_FETCH_PROTO==file manifest_fetch "file://$M" "$BATS_TEST_TMPDIR/fetched.json"
  cmp "$M" "$BATS_TEST_TMPDIR/fetched.json"
  cmp "$M.minisig" "$BATS_TEST_TMPDIR/fetched.json.minisig"
}

@test "fetch refuses anything but https by default" {
  manifest
  refute manifest_fetch "file://$M" "$BATS_TEST_TMPDIR/fetched.json"
  [[ ! -s $BATS_TEST_TMPDIR/fetched.json ]]
}
