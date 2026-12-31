#!/usr/bin/env bats
# The support switch and leaving support (DESIGN.md §7), and changing one box.env setting.

load helpers

setup() {
  setup_box
  export LUNCHBOX_SSH=$BATS_TEST_TMPDIR/ssh LUNCHBOX_SSHD_CONF=$BATS_TEST_TMPDIR/sshd/lunchbox.conf
  mkdir -p "$BATS_TEST_TMPDIR/sshd" "$BATS_TEST_TMPDIR/stubs"
  local s
  for s in systemctl loginctl pkill sshd; do
    printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n' "$s" "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/stubs/$s"
  done
  chmod +x "$BATS_TEST_TMPDIR/stubs"/*
  PATH=$BATS_TEST_TMPDIR/stubs:$PATH
  source "$REPO/lib/support.sh"
  KEYS='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeFakeFakeFakeFakeFakeFakeFakeFakeFakeFake support@laptop'
}

with_keys() { echo "$KEYS" > "$LUNCHBOX_ETC/support-keys"; }

@test "a box without support keys is a DIY box: its SSH set-up is left alone" {
  [[ $(support_state) == none ]]
  support_sshd
  [[ ! -e $LUNCHBOX_SSHD_CONF && ! -e $LUNCHBOX_SSH/authorized_keys ]]
  refute support_set off
}

@test "support keys: only SSH public keys" {
  support_keys_valid <<<"$KEYS"
  printf '# Matt\n%s\n' "$KEYS" | support_keys_valid
  refute support_keys_valid <<<"not a key"
  refute support_keys_valid < /dev/null
  refute support_keys_valid <<<"-----BEGIN OPENSSH PRIVATE KEY-----"
}

@test "with keys, support starts on: sshd takes the support user's keys only from Lunchbox's file" {
  with_keys
  [[ $(support_state) == on ]]
  support_sshd
  grep -qx 'PasswordAuthentication no' "$LUNCHBOX_SSHD_CONF"
  grep -qx 'PermitRootLogin no' "$LUNCHBOX_SSHD_CONF"
  grep -qx "    AuthorizedKeysFile $LUNCHBOX_SSH/authorized_keys $LUNCHBOX_ETC/owner-keys" "$LUNCHBOX_SSHD_CONF"
  [[ $(cat "$LUNCHBOX_SSH/authorized_keys") == "$KEYS" ]]
}

@test "off empties the keys file and ends sessions; on puts the keys back; both are logged" {
  with_keys
  support_sshd
  support_set off panel
  [[ $(support_state) == off && ! -s $LUNCHBOX_SSH/authorized_keys ]]
  grep -q "off by panel" "$LUNCHBOX_VAR/support.log"
  # The keys are still on the box, for turning it back on.
  [[ -s $LUNCHBOX_ETC/support-keys ]]
  support_set on panel
  [[ $(support_state) == on && $(cat "$LUNCHBOX_SSH/authorized_keys") == "$KEYS" ]]
  grep -q "on by panel" "$LUNCHBOX_VAR/support.log"
  # A re-install doesn't undo the switch.
  support_set off panel
  support_sshd
  [[ ! -s $LUNCHBOX_SSH/authorized_keys ]]
}

@test "release: keys gone for good, the switch can't come back, reporting off, updates carry on" {
  with_keys
  printf '# my box\nCHANNEL=stable\nREPORT_URL=https://hc-ping.com/<UUID>\n' > "$LUNCHBOX_ETC/box.env"
  support_sshd
  support_release off keep customer
  [[ $(support_state) == released && ! -e $LUNCHBOX_ETC/support-keys && ! -s $LUNCHBOX_SSH/authorized_keys ]]
  refute support_set on
  refute grep -q 'hc-ping' "$LUNCHBOX_ETC/box.env"
  grep -qx 'REPORT_URL=' "$LUNCHBOX_ETC/box.env"
  grep -qx 'CHANNEL=stable' "$LUNCHBOX_ETC/box.env"
  grep -qx '# my box' "$LUNCHBOX_ETC/box.env"
  refute support_updates_off
}

@test "release can stop updates, or send reports to the customer's own URL" {
  with_keys
  support_release https://example.invalid/ping stop customer
  support_updates_off
  grep -qx 'REPORT_URL=https://example.invalid/ping' "$LUNCHBOX_ETC/box.env"
  grep -q 'systemctl disable -q --now lunchbox-update.timer' "$BATS_TEST_TMPDIR/calls"
}

@test "release refuses a plain http report URL and odd answers" {
  with_keys
  refute support_release http://example.invalid keep x
  refute support_release off maybe x
  [[ $(support_state) == on ]]
}

@test "config_set: one setting changed, the rest of the file kept; unknown settings refused" {
  printf '# comment\nCHANNEL=stable\nTZ=Etc/UTC\n' > "$LUNCHBOX_ETC/box.env"
  config_set CHANNEL pilot
  [[ $(grep -c CHANNEL "$LUNCHBOX_ETC/box.env") == 1 ]]
  grep -qx 'CHANNEL=pilot' "$LUNCHBOX_ETC/box.env"
  grep -qx 'TZ=Etc/UTC' "$LUNCHBOX_ETC/box.env"
  grep -qx '# comment' "$LUNCHBOX_ETC/box.env"
  [[ $(stat -c %a "$LUNCHBOX_ETC/box.env") == 600 ]]
  refute config_set NOT_A_SETTING x
  refute config_set CHANNEL $'a\nb'
}

# --- owner keys (DESIGN.md §12) ---

OWNER='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwnerOwnerOwnerOwnerOwnerOwnerOwnerOwnerOwn matt@phone'

@test "owner keys: sshd always reads them; the support switch and release never touch them" {
  with_keys
  support_sshd
  grep -qx "    AuthorizedKeysFile $LUNCHBOX_SSH/authorized_keys $LUNCHBOX_ETC/owner-keys" "$LUNCHBOX_SSHD_CONF"
  [[ $(owner_keys_count) == 0 ]]
  owner_key_add "$OWNER"
  [[ $(owner_keys_count) == 1 && $(cat "$LUNCHBOX_ETC/owner-keys") == "$OWNER" ]]
  [[ $(stat -c %a "$LUNCHBOX_ETC/owner-keys") == 644 ]]
  support_set off panel
  [[ $(cat "$LUNCHBOX_ETC/owner-keys") == "$OWNER" ]]
  support_release off keep customer
  [[ $(cat "$LUNCHBOX_ETC/owner-keys") == "$OWNER" ]]
}

@test "owner keys: only public keys, no duplicates, listed and removed by number" {
  with_keys
  refute owner_key_add "not a key"
  refute owner_key_add "$(printf '%s\n%s' "$OWNER" "$KEYS")"
  owner_key_add "  $OWNER  "
  owner_key_add "$OWNER"
  [[ $(owner_keys_count) == 1 ]]
  owner_key_add "$KEYS"
  [[ $(owner_keys_count) == 2 ]]
  owner_key_list | grep -q $'^1\tssh-ed25519\tmatt@phone\t'
  owner_key_list | grep -q $'^2\tssh-ed25519\tsupport@laptop\t'
  refute owner_key_remove 3
  refute owner_key_remove x
  owner_key_remove 1
  [[ $(owner_keys_count) == 1 ]] && grep -q support@laptop "$LUNCHBOX_ETC/owner-keys"
}

@test "owner keys: a DIY box keeps its own SSH set-up" {
  refute owner_key_add "$OWNER"
  [[ ! -e $LUNCHBOX_ETC/owner-keys ]]
}
