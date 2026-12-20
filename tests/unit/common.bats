#!/usr/bin/env bats
# Shared helpers: atomic writes, the lock, time.

load helpers

setup() {
  setup_box
  source "$REPO/lib/common.sh"
}

@test "write_atomic replaces a file whole, with the mode asked for" {
  echo old > "$LUNCHBOX_VAR/f"
  echo new | write_atomic "$LUNCHBOX_VAR/f" 0600
  [[ $(cat "$LUNCHBOX_VAR/f") == new ]]
  [[ $(stat -c %a "$LUNCHBOX_VAR/f") == 600 ]]
  [[ $(ls "$LUNCHBOX_VAR") == f ]]
}

@test "write_atomic leaves the old file alone if it can't write" {
  echo old > "$LUNCHBOX_VAR/f"
  echo x | refute write_atomic "$LUNCHBOX_VAR/missing-dir/f"
  [[ $(cat "$LUNCHBOX_VAR/f") == old ]]
}

@test "the lock lets one job run at a time" {
  with_lock true
  ( flock 9; sleep 3 ) 9>"$LUNCHBOX_VAR/lock" &
  sleep 0.5
  run with_lock echo ran
  [[ $status == 75 && $output != *ran* ]]
  wait
  run with_lock echo ran
  [[ $status == 0 && $output == ran ]]
}

@test "the lock passes the command's own exit code through" {
  run with_lock bash -c 'exit 3'
  [[ $status == 3 ]]
}

@test "time can be set for tests, and ISO times convert" {
  [[ $(now_iso) == 2027-02-01T03:00:00Z ]]
  [[ $(iso_to_epoch 2027-02-01T03:00:00Z) == "$(now_epoch)" ]]
  refute iso_to_epoch "soon"
  refute iso_to_epoch ""
}
