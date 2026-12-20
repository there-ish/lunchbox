#!/usr/bin/env bats
# Family members (DESIGN.md §3): ordinary accounts in every app that has them, never a password kept.

load helpers

setup() {
  setup_box
  source "$REPO/lib/family.sh"
  CALLS=$BATS_TEST_TMPDIR/calls
  # Two apps with accounts and one without, as stand-ins for the real ones.
  enabled_apps() { echo immich; echo collabora; echo nextcloud; }
  immich_user_add()    { echo "immich add $*" >> "$CALLS"; }
  immich_user_remove() { echo "immich remove $*" >> "$CALLS"; }
  nextcloud_user_add()    { echo "nextcloud add $*" >> "$CALLS"; [[ -z ${NC_FAILS:-} ]]; }
  nextcloud_user_remove() { echo "nextcloud remove $*" >> "$CALLS"; }
}

@test "usernames, names and emails" {
  family_username_ok ana
  family_username_ok j.smith-2
  refute family_username_ok Ana
  refute family_username_ok 2ana
  refute family_username_ok support
  refute family_username_ok admin
  refute family_username_ok "ana smith"
  family_email_ok ana@example.invalid
  refute family_email_ok ana
  refute family_email_ok "ana @example.invalid"
  family_name_ok "Ana María"
  refute family_name_ok ""
  refute family_name_ok 'Ana "the boss"'
  [[ $(family_username_for "Ana María") == ana ]]
  [[ $(family_username_for "Zoë") == zoe ]]
}

@test "add: an account in every app that has accounts, and the list; the password isn't kept" {
  family_add ana "Ana Smith" ana@example.invalid 'correct-horse-1' 0
  grep -qx 'immich add ana Ana Smith ana@example.invalid correct-horse-1 0' "$CALLS"
  grep -q '^nextcloud add ana' "$CALLS"
  refute grep -q collabora "$CALLS"
  [[ $(family_active) == ana ]]
  refute grep -q 'correct-horse' "$(family_file)"
  [[ $(stat -c %a "$(family_file)") == 600 ]]
}

@test "add refuses short passwords, a reserved name, and someone else's email" {
  refute family_add ana "Ana" ana@example.invalid short
  refute family_add support "Support" s@example.invalid 'long-enough-1'
  family_add ana "Ana" ana@example.invalid 'long-enough-1'
  refute family_add bob "Bob" ana@example.invalid 'long-enough-1'
  [[ ! -s $CALLS || $(grep -c add "$CALLS") == 2 ]]
}

@test "an app that fails is named; the others keep their accounts; running it again retries" {
  NC_FAILS=1
  run family_add ana "Ana" ana@example.invalid 'long-enough-1'
  [[ $status == 1 && $output == *nextcloud* ]]
  [[ $(family_active) == ana ]]
  unset NC_FAILS
  family_add ana "Ana" ana@example.invalid 'long-enough-1'
  [[ $(family_json | jq '.members | length') == 1 ]]
}

@test "remove: no sign-in anywhere, kept in the list as removed; adding them again brings them back" {
  family_add ana "Ana" ana@example.invalid 'long-enough-1'
  family_remove ana
  grep -qx 'immich remove ana ana@example.invalid' "$CALLS"
  grep -q '^nextcloud remove ana' "$CALLS"
  [[ -z $(family_active) ]]
  family_list | grep -q 'removed 2027-02-01'
  refute family_remove bob
  family_add ana "Ana" ana@example.invalid 'long-enough-2'
  [[ $(family_active) == ana ]]
}
