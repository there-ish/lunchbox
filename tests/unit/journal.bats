#!/usr/bin/env bats
# The update journal, and what to do after an update is interrupted at each step (DESIGN.md §5).

load helpers

setup() {
  setup_box
  source "$REPO/lib/journal.sh"
  J=$LUNCHBOX_VAR/journal.json
}

@test "no journal: state none, nothing to recover" {
  [[ $(journal_state) == none ]]
  [[ $(journal_recovery) == none ]]
}

@test "a whole update is recorded" {
  journal_begin 7
  journal_app immich v2.5.6 v2.6.1
  journal_step immich dump
  journal_step immich snapshot
  journal_snapshot immich 20270201T030000Z-pre-7-immich
  journal_step immich apply
  journal_step immich ok
  journal_finish ok
  [[ $(journal_state) == ok ]]
  [[ $(jq -r '.serial' "$J") == 7 ]]
  [[ $(jq -r '.apps[0] | "\(.name) \(.from) \(.to) \(.step) \(.snapshot)"' "$J") == \
     "immich v2.5.6 v2.6.1 ok 20270201T030000Z-pre-7-immich" ]]
  [[ $(jq -r '.finished' "$J") == 2027-02-01T03:00:00Z ]]
  [[ $(journal_recovery) == none ]]
}

@test "a new update can't start while one is unfinished" {
  journal_begin 7
  refute journal_begin 8
  [[ $(jq -r '.serial' "$J") == 7 ]]
}

@test "the previous journal is kept when a new update starts" {
  journal_begin 7
  journal_finish failed
  journal_begin 8
  [[ $(jq -r '.serial' "$LUNCHBOX_VAR/journal.prev.json") == 7 ]]
  [[ $(jq -r '.serial' "$J") == 8 ]]
}

@test "unknown steps and results are refused" {
  journal_begin 7
  journal_app immich v2.5.6 v2.6.1
  refute journal_step immich dance
  refute journal_finish maybe
  [[ $(jq -r '.apps[0].step' "$J") == stop ]]
}

@test "steps only change the named app" {
  journal_begin 7
  journal_app nextcloud 32.0.11 33.0.6
  journal_step nextcloud ok
  journal_app immich v2.5.6 v2.6.1
  journal_step immich dump
  [[ $(jq -r '[.apps[].step] | join(" ")' "$J") == "ok dump" ]]
}

@test "writes leave no temporary files behind" {
  journal_begin 7
  journal_app immich v2.5.6 v2.6.1
  [[ $(find "$LUNCHBOX_VAR" -name 'journal.json.*' | wc -l) == 0 ]]
}

# --- recovery after an interruption -------------------------------------------------------------------

@test "interrupted before any app started: close" {
  journal_begin 7
  [[ $(journal_recovery) == close ]]
}

@test "interrupted while stopping or dumping: restart the app as it was" {
  journal_begin 7
  journal_app immich v2.5.6 v2.6.1
  [[ $(journal_recovery) == "restart immich" ]]
  journal_step immich dump
  [[ $(journal_recovery) == "restart immich" ]]
}

@test "interrupted while taking the snapshot, before it was recorded: restart" {
  journal_begin 7
  journal_app immich v2.5.6 v2.6.1
  journal_step immich snapshot
  [[ $(journal_recovery) == "restart immich" ]]
}

@test "interrupted after the snapshot, at any later step: roll back to it" {
  local step
  for step in snapshot apply migrate health rollback; do
    rm -f "$J"
    journal_begin 7
    journal_app immich v2.5.6 v2.6.1
    journal_step immich snapshot
    journal_snapshot immich 20270201T030000Z-pre-7-immich
    journal_step immich "$step"
    [[ $(journal_recovery) == "rollback immich 20270201T030000Z-pre-7-immich" ]]
  done
}

@test "only the app part-way through is rolled back, not earlier ones that finished" {
  journal_begin 7
  journal_app nextcloud 32.0.11 33.0.6
  journal_snapshot nextcloud 20270201T030000Z-pre-7-nextcloud
  journal_step nextcloud ok
  journal_app immich v2.5.6 v2.6.1
  journal_snapshot immich 20270201T031500Z-pre-7-immich
  journal_step immich migrate
  [[ $(journal_recovery) == "rollback immich 20270201T031500Z-pre-7-immich" ]]
}

@test "interrupted between apps, or after the last one: close" {
  local end
  for end in ok rolled-back rollback-failed; do
    rm -f "$J"
    journal_begin 7
    journal_app nextcloud 32.0.11 33.0.6
    journal_step nextcloud "$end"
    [[ $(journal_recovery) == close ]]
  done
}

@test "half updated with no snapshot recorded: leave it for Matt" {
  journal_begin 7
  journal_app immich v2.5.6 v2.6.1
  journal_step immich apply
  [[ $(journal_recovery) == "manual immich" ]]
}
