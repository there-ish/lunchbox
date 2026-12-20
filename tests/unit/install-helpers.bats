#!/usr/bin/env bats
# The ensure_* helpers write only what differs, and count it; reading Compose's status.

load helpers

setup() {
  setup_box
  source "$REPO/lib/compose.sh"
}

@test "ensure_file writes once, then reports no change" {
  ensure_file "$LUNCHBOX_VAR/f" 0640 <<<hello
  [[ $LUNCHBOX_CHANGES == 1 && $(cat "$LUNCHBOX_VAR/f") == hello && $(stat -c %a "$LUNCHBOX_VAR/f") == 640 ]]
  ensure_file "$LUNCHBOX_VAR/f" 0640 <<<hello
  [[ $LUNCHBOX_CHANGES == 1 ]]
  ensure_file "$LUNCHBOX_VAR/f" 0640 <<<changed
  [[ $LUNCHBOX_CHANGES == 2 ]]
}

@test "ensure_file fixes the mode on its own" {
  ensure_file "$LUNCHBOX_VAR/f" 0644 <<<x
  chmod 0666 "$LUNCHBOX_VAR/f"
  ensure_file "$LUNCHBOX_VAR/f" 0644 <<<x
  [[ $(stat -c %a "$LUNCHBOX_VAR/f") == 644 && $LUNCHBOX_CHANGES == 2 ]]
}

@test "random secrets are letters and digits, the length asked for" {
  local s
  s=$(random_secret 50)
  [[ ${#s} == 50 && $s =~ ^[A-Za-z0-9]+$ ]]
  [[ $(random_secret) != "$(random_secret)" ]]
}

@test "wait_for gives up after the time limit" {
  local start=$SECONDS
  refute wait_for 3 false
  (( SECONDS - start < 8 ))
  wait_for 3 true
}

# Compose 2.26 prints one JSON object per line; newer versions an array. Both are read.
fake_compose() { # <ps output>
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$(app_dir test)"
  printf '#!/bin/bash\ncat <<"EOF"\n%s\nEOF\n' "$1" > "$BATS_TEST_TMPDIR/bin/docker"
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH=$BATS_TEST_TMPDIR/bin:$PATH
}

@test "healthy: all running, healthy or without a health check" {
  fake_compose '{"Name":"a","State":"running","Health":"healthy"}
{"Name":"b","State":"running","Health":""}'
  compose_healthy test
  fake_compose '[{"Name":"a","State":"running","Health":"healthy"}]'
  compose_healthy test
}

@test "not healthy: starting, unhealthy, exited, or nothing at all" {
  fake_compose '{"Name":"a","State":"running","Health":"starting"}'
  refute compose_healthy test
  fake_compose '{"Name":"a","State":"running","Health":"unhealthy"}'
  refute compose_healthy test
  fake_compose '{"Name":"a","State":"exited","Health":""}'
  refute compose_healthy test
  fake_compose ''
  refute compose_healthy test
}
