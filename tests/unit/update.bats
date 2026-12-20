#!/usr/bin/env bats
# The updater's bookkeeping: the stable channel's spread, results, per-app records, item counts.
# The transaction itself (stop, dump, snapshot, apply, rollback) is tested in VMs: tests/vm/run.sh update.

load helpers

setup() {
  setup_box
  source "$REPO/lib/update.sh"
  CHANNEL=stable BOX_ID=lb-0007
}

@test "canary and pilot boxes don't wait" {
  CHANNEL=canary
  [[ $(update_wait_days 7) == 0 ]]
  CHANNEL=pilot
  [[ $(update_wait_days 7) == 0 ]]
}

@test "a stable box waits hash(box id) mod 7 days from first seeing a manifest, then not at all" {
  local spread
  spread=$(( $(printf '%s' lb-0007 | cksum | cut -d' ' -f1) % 7 ))
  [[ $(update_wait_days 7) == "$spread" ]]
  LUNCHBOX_NOW=2027-02-04T03:00:00Z
  (( $(update_wait_days 7) == (spread > 3 ? spread - 3 : 0) ))
  LUNCHBOX_NOW=2027-02-09T03:00:00Z
  [[ $(update_wait_days 7) == 0 ]]
}

@test "boxes spread over the week" {
  local i d seen=" "
  for i in $(seq -w 1 60); do
    BOX_ID=lb-00$i
    rm -rf "$LUNCHBOX_VAR/seen"
    d=$(update_wait_days 9)
    [[ $seen == *" $d "* ]] || seen+="$d "
  done
  [[ $(wc -w <<<"$seen") == 7 ]]
}

@test "the result is recorded for the heartbeat" {
  update_result failed-rolled-back 7 immich
  [[ $(jq -r '"\(.result) \(.serial) \(.detail) \(.time)"' "$LUNCHBOX_VAR/last-update.json") == \
     "failed-rolled-back 7 immich 2027-02-01T03:00:00Z" ]]
  update_result fetch-failed "" "https://example.invalid"
  [[ $(jq -r .serial "$LUNCHBOX_VAR/last-update.json") == null ]]
}

@test "each app records its own version and manifest serial" {
  echo '{"lunchbox": "0.1.0", "serial": 1, "apps": {"immich": {"version": "v3.4.3", "serial": 1}, "homepage": {"version": "v2.9.1", "serial": 1}}}' \
    > "$LUNCHBOX_VAR/installed.json"
  installed_set homepage v2.10.0 4
  [[ $(jq -c .apps "$LUNCHBOX_VAR/installed.json") == \
     '{"immich":{"version":"v3.4.3","serial":1},"homepage":{"version":"v2.10.0","serial":4}}' ]]
}

@test "an app uses its own manifest, or the new one while it's being updated" {
  mkdir -p "$LUNCHBOX_VAR/manifests"
  echo '{"serial": 1}' > "$LUNCHBOX_VAR/manifests/1.json"
  echo '{"serial": 4}' > "$LUNCHBOX_VAR/manifests/4.json"
  echo '{"apps": {"immich": {"serial": 1}, "homepage": {"serial": 4}}}' > "$LUNCHBOX_VAR/installed.json"
  [[ $(app_manifest immich) == "$LUNCHBOX_VAR/manifests/1.json" ]]
  [[ $(app_manifest homepage) == "$LUNCHBOX_VAR/manifests/4.json" ]]
  [[ $(LB_TARGET_APP=immich LB_TARGET_MANIFEST=/x.json app_manifest immich) == /x.json ]]
  [[ $(LB_TARGET_APP=immich LB_TARGET_MANIFEST=/x.json app_manifest homepage) == "$LUNCHBOX_VAR/manifests/4.json" ]]
}

@test "item counts must not go down" {
  immich_count() { echo "$IMMICH_N"; }
  IMMICH_N=20 update_counts_before immich
  IMMICH_N=20 update_counts_ok immich
  IMMICH_N=21 update_counts_ok immich
  IMMICH_N=19 refute update_counts_ok immich
  IMMICH_N= refute update_counts_ok immich
}

@test "apps that can't count aren't held up" {
  update_counts_before homepage
  update_counts_ok homepage
}
