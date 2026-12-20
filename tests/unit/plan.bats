#!/usr/bin/env bats
# What an update would change, in what order, and when it has to refuse (DESIGN.md §4 upgrade_from).

load helpers

setup() {
  setup_box
  source "$REPO/lib/manifest.sh"
  M=$FIXTURES/manifest.json
  I=$BATS_TEST_TMPDIR/installed.json
}

installed() { echo "$1" > "$I"; }

@test "upgrade_from globs" {
  version_reachable v2.5.6 'v2.5.*' 'v2.6.*'
  version_reachable 32.0.11 '32.*'
  refute version_reachable v2.4.9 'v2.5.*' 'v2.6.*'
  refute version_reachable 31.0.0 '32.*' '33.*'
  refute version_reachable v2.5.6
}

@test "Lunchbox first, then apps in update order, Immich last" {
  installed '{"lunchbox": "1.1.0", "apps": {"immich": {"version": "v2.5.6"}, "nextcloud": {"version": "32.0.11"}}}'
  run manifest_plan "$M" "$I"
  [[ $status == 0 ]]
  [[ $output == $'lunchbox 1.1.0 1.2.0\nnextcloud 32.0.11 33.0.6\nimmich v2.5.6 v2.6.1' ]]
}

@test "apps already at the manifest's version are left out" {
  installed '{"lunchbox": "1.2.0", "apps": {"immich": {"version": "v2.6.1"}, "nextcloud": {"version": "32.0.11"}}}'
  run manifest_plan "$M" "$I"
  [[ $output == "nextcloud 32.0.11 33.0.6" ]]
}

@test "nothing to do prints nothing" {
  installed '{"lunchbox": "1.2.0", "apps": {"immich": {"version": "v2.6.1"}}}'
  run manifest_plan "$M" "$I"
  [[ $status == 0 && -z $output ]]
}

@test "an extra that isn't enabled stays off" {
  installed '{"lunchbox": "1.2.0", "apps": {"immich": {"version": "v2.6.1"}}}'
  run manifest_plan "$M" "$I"
  [[ $output != *navidrome* ]]
}

@test "an enabled extra is updated before Immich" {
  installed '{"lunchbox": "1.2.0", "apps": {"immich": {"version": "v2.5.6"}, "navidrome": {"version": "0.64.2"}}}'
  run manifest_plan "$M" "$I"
  [[ $output == $'navidrome 0.64.2 0.65.0\nimmich v2.5.6 v2.6.1' ]]
}

@test "an installed app the manifest doesn't mention is kept as it is" {
  installed '{"lunchbox": "1.2.0", "apps": {"jellyfin": {"version": "10.10.7"}}}'
  run manifest_plan "$M" "$I"
  [[ $status == 0 && $output == *"leaving it as it is"* ]]
}

@test "too big a jump needs a stepping-stone release, and nothing is planned" {
  installed '{"lunchbox": "1.1.0", "apps": {"immich": {"version": "v2.6.0"}, "nextcloud": {"version": "31.0.9"}}}'
  refute manifest_plan "$M" "$I" > "$BATS_TEST_TMPDIR/out"
  [[ $MANIFEST_REJECT_REASON == needs-stepping-stone ]]
  [[ ! -s $BATS_TEST_TMPDIR/out ]]
}

@test "a first install of Lunchbox shows as from none" {
  installed '{"apps": {}}'
  run manifest_plan "$M" "$I"
  [[ $output == "lunchbox none 1.2.0" ]]
}
