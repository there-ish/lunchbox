#!/usr/bin/env bats
# Handover (DESIGN.md §3): the steps in order, carrying on after an interruption, and the sheet.

load helpers

setup() {
  setup_box
  source "$REPO/lib/handover.sh"
  CALLS=$BATS_TEST_TMPDIR/calls
  for s in family tailnet panel sheet; do
    eval "handover_$s() { echo $s >> \"\$CALLS\"; [[ \${FAIL_AT:-} != $s ]]; }"
  done
  handover_backup() { echo "backup${*:+ $*}" >> "$CALLS"; }
  install_domain() { LB_DOMAIN=$DOMAIN; }   # bin/lunchbox's
}

@test "every step, in order, each recorded" {
  handover_run
  [[ $(paste -sd' ' "$CALLS") == "family tailnet panel backup sheet" ]]
  for s in family tailnet panel backup sheet; do handover_done "$s"; done
}

@test "interrupted: the next run carries on from the step that didn't finish" {
  FAIL_AT=panel
  refute handover_run
  unset FAIL_AT
  : > "$CALLS"
  handover_run
  [[ $(paste -sd' ' "$CALLS") == "panel backup sheet" ]]
}

@test "--step redoes one step; the backup's options are passed through" {
  handover_run --folder /mnt/offsite
  grep -qx 'backup --folder /mnt/offsite' "$CALLS"
  : > "$CALLS"
  handover_run --step family
  [[ $(cat "$CALLS") == family ]]
  refute handover_run --step nonsense
}

@test "the sheet: addresses, the family, the panel; no passwords; kept on the box" {
  # The real sheet, not the stand-in.
  unset -f handover_sheet
  _LUNCHBOX_HANDOVER='' source "$REPO/lib/handover.sh"
  printf 'FAMILY_NAME=Test\nDOMAIN=box.example.invalid\nTAILSCALE=off\n' > "$LUNCHBOX_ETC/box.env"
  echo '{"members": [{"username": "ana", "name": "Ana Test", "email": "ana@example.invalid", "added": "x", "removed": null},
                     {"username": "old", "name": "Old Member", "email": "old@example.invalid", "added": "x", "removed": "y"}]}' \
    > "$LUNCHBOX_ETC/family.json"
  extras_enabled() { :; }
  run handover_sheet
  [[ $output == *"Test Family Cloud: handover sheet"* ]]
  [[ $output == *"https://box.example.invalid:8443"* && $output == *"https://box.example.invalid:8001"* ]]
  [[ $output == *"Ana Test: Photos ana@example.invalid, other apps ana"* && $output != *"Old Member"* ]]
  [[ $output == *"Nothing about your photos"* ]]
  [[ $(stat -c %a "$LUNCHBOX_ETC/handover-sheet.txt") == 600 ]]
  grep -q 'box.example.invalid' "$LUNCHBOX_ETC/handover-sheet.txt"
}

@test "questions: a default when the answer's empty, yes and no" {
  ask_line v "Name" family-cloud <<<""
  [[ $v == family-cloud ]]
  ask_line v "Name" family-cloud <<<"  box-2  "
  [[ $v == box-2 ]]
  ask_yes "OK?" y <<<""
  ask_yes "OK?" n <<<"yes"
  refute ask_yes "OK?" y <<<"n"
}
