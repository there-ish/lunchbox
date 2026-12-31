#!/usr/bin/env bats
# What the daily heartbeat reports, and where it sends it (DESIGN.md §6).

load helpers

setup() {
  setup_box
  mkdir -p "$LUNCHBOX_STATE" "$LUNCHBOX_ROOT/data"
  source "$REPO/lib/heartbeat.sh"
  # A healthy box: backed up last night, update checked today.
  echo conf > "$LUNCHBOX_ETC/rclone.conf"
  echo '{"result":"ok","last_ok":"2027-02-01T01:30:00Z"}' > "$LUNCHBOX_VAR/last-backup.json"
  echo '{"result":"up-to-date","serial":7,"detail":"","time":"2027-02-01T02:40:00Z"}' > "$LUNCHBOX_VAR/last-update.json"
  echo 2027-02-01T02:40:00Z > "$LUNCHBOX_VAR/last-update-check"
  # Tailscale, as a box in the family's tailnet with key expiry off.
  mkdir -p "$BATS_TEST_TMPDIR/stubs"
  cat > "$BATS_TEST_TMPDIR/stubs/tailscale" <<'EOF'
#!/bin/bash
if [[ -n ${TS_JSON:-} ]]; then echo "$TS_JSON"; else echo '{"Self": {}}'; fi
EOF
  chmod +x "$BATS_TEST_TMPDIR/stubs/tailscale"
  PATH=$BATS_TEST_TMPDIR/stubs:$PATH
}

@test "all well: no problems" {
  [[ -z $(heartbeat_problems 0) ]]
}

@test "an unhealthy app is a problem" {
  [[ $(heartbeat_problems 1) == "apps: not all healthy" ]]
}

@test "no backup set up is a problem" {
  rm "$LUNCHBOX_ETC/rclone.conf"
  [[ $(heartbeat_problems 0) == "backup: not configured" ]]
}

@test "a backup more than 3 days old is a problem" {
  LUNCHBOX_NOW=2027-02-04T08:00:00Z
  echo 2027-02-04T02:40:00Z > "$LUNCHBOX_VAR/last-update-check"
  [[ -z $(heartbeat_problems 0) ]]
  LUNCHBOX_NOW=2027-02-05T08:00:00Z
  echo 2027-02-05T02:40:00Z > "$LUNCHBOX_VAR/last-update-check"
  [[ $(heartbeat_problems 0) == "backup: last good one 4 days ago" ]]
}

@test "the first upload gets two weeks before it counts as late" {
  echo '{"result":"failed","detail":"upload"}' > "$LUNCHBOX_VAR/last-backup.json"
  echo 2027-01-25T10:00:00Z > "$LUNCHBOX_VAR/backup-setup"
  [[ -z $(heartbeat_problems 0) ]]
  echo 2027-01-10T10:00:00Z > "$LUNCHBOX_VAR/backup-setup"
  [[ $(heartbeat_problems 0) == "backup: the first upload hasn't finished" ]]
}

@test "a failed restore test is a problem" {
  echo '{"result":"failed","detail":"Immich dump unreadable"}' > "$LUNCHBOX_VAR/last-verify.json"
  [[ $(heartbeat_problems 0) == "backup: restore test failed (Immich dump unreadable)" ]]
}

@test "a failed update keeps failing; a waiting one doesn't" {
  echo '{"result":"failed-rolled-back","serial":8,"detail":"immich","time":"2027-02-01T02:40:00Z"}' > "$LUNCHBOX_VAR/last-update.json"
  [[ $(heartbeat_problems 0) == "update: failed-rolled-back, serial 8: immich" ]]
  echo '{"result":"waiting","serial":8,"detail":"","time":"2027-02-01T02:40:00Z"}' > "$LUNCHBOX_VAR/last-update.json"
  [[ -z $(heartbeat_problems 0) ]]
}

@test "a week without a successful update check is a problem" {
  LUNCHBOX_NOW=2027-02-09T08:00:00Z
  echo '{"result":"ok","last_ok":"2027-02-09T01:30:00Z"}' > "$LUNCHBOX_VAR/last-backup.json"
  echo '{"result":"fetch-failed","serial":null,"detail":"","time":"2027-02-09T02:40:00Z"}' > "$LUNCHBOX_VAR/last-update.json"
  [[ $(heartbeat_problems 0) == "update: no successful check for 8 days" ]]
}

@test "the body: versions, results, disks; nothing about the family's content" {
  echo '{"serial":7,"apps":{"immich":{"version":"v4.0.0","serial":7}}}' > "$LUNCHBOX_VAR/installed.json"
  BOX_ID=lb-0007 CHANNEL=stable LUNCHBOX_VERSION=0.1.0
  run heartbeat_body ""
  jq -e '.box == "lb-0007" and .result == "ok" and .serial == 7 and .apps.immich == "v4.0.0"
         and .backup.last_ok == "2027-02-01T01:30:00Z" and (.disk.data_free_pct | type) == "number"
         and .problems == []' <<<"$output" >/dev/null
  run heartbeat_body $'backup: not configured\napps: not all healthy'
  jq -e '.result == "fail" and (.problems | length) == 2' <<<"$output" >/dev/null
}

@test "ok pings the URL; a failure pings /fail; no URL sends nothing" {
  mkdir -p "$BATS_TEST_TMPDIR/stubs"
  printf '#!/bin/bash\necho "$*" >> %s\n' "$BATS_TEST_TMPDIR/sent" > "$BATS_TEST_TMPDIR/stubs/curl"
  chmod +x "$BATS_TEST_TMPDIR/stubs/curl"
  PATH=$BATS_TEST_TMPDIR/stubs:$PATH
  REPORT_URL=https://hc-ping.example.invalid/abc/ heartbeat_send '{}' ok
  REPORT_URL=https://hc-ping.example.invalid/abc heartbeat_send '{}' fail
  REPORT_URL= heartbeat_send '{}' fail
  [[ $(wc -l < "$BATS_TEST_TMPDIR/sent") == 2 ]]
  sed -n 1p "$BATS_TEST_TMPDIR/sent" | grep -q ' https://hc-ping.example.invalid/abc$'
  sed -n 2p "$BATS_TEST_TMPDIR/sent" | grep -q ' https://hc-ping.example.invalid/abc/fail$'
}

@test "the family apps short of memory is a problem; a brief squeeze isn't" {
  export HEARTBEAT_CGROUP=$BATS_TEST_TMPDIR/cg
  mkdir -p "$HEARTBEAT_CGROUP/lunchbox.slice"
  printf 'some avg10=40.00 avg60=20.00 avg300=9.00 total=1\nfull avg10=30.00 avg60=10.00 avg300=4.00 total=1\n' > "$HEARTBEAT_CGROUP/lunchbox.slice/memory.pressure"
  [[ -z $(heartbeat_problems 0) ]]
  printf 'some avg10=40.00 avg60=20.00 avg300=19.00 total=1\nfull avg10=30.00 avg60=10.00 avg300=12.50 total=1\n' > "$HEARTBEAT_CGROUP/lunchbox.slice/memory.pressure"
  [[ $(heartbeat_problems 0) == "memory: the family apps are short of memory (stalled 12% of the last 5 minutes)" ]]
}

@test "the box's Tailscale key expiring within 30 days is a problem; later, or off, isn't" {
  TS_JSON='{"Self": {"KeyExpiry": "2027-02-20T00:00:00Z"}}' run heartbeat_problems 0
  [[ $output == "tailscale: the box's key expires 2027-02-20: turn off key expiry in the Tailscale console" ]]
  TS_JSON='{"Self": {"KeyExpiry": "2027-06-01T00:00:00Z"}}' run heartbeat_problems 0
  [[ -z $output ]]
  TAILSCALE=off TS_JSON='{"Self": {"KeyExpiry": "2027-02-02T00:00:00Z"}}' run heartbeat_problems 0
  [[ -z $output ]]
}

@test "the report says whether support is on" {
  [[ $(heartbeat_body "" | jq -r .support) == none ]]
  echo 'ssh-ed25519 AAAA test' > "$LUNCHBOX_ETC/support-keys"
  [[ $(heartbeat_body "" | jq -r .support) == on ]]
}

@test "the report counts owner keys (never the keys) and gives the exit node's state" {
  [[ $(heartbeat_body "" | jq -r '.owner_keys, .exit_node' | paste -sd' ') == "0 off" ]]
  echo 'ssh-ed25519 AAAA test' > "$LUNCHBOX_ETC/support-keys"
  echo 'ssh-ed25519 AAAAOWNER matt@phone' > "$LUNCHBOX_ETC/owner-keys"
  [[ $(heartbeat_body "" | jq -r .owner_keys) == 1 ]]
  refute grep -q AAAAOWNER <(heartbeat_body "")
}
