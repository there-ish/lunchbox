#!/usr/bin/env bats
# Isolated VMs (DESIGN.md §2 level 3): the guest's cloud-init.

load helpers

setup() {
  setup_box
  source "$REPO/lib/vm.sh"
}

@test "the guest: an admin for the console, a public resolver, security updates" {
  run vm_user_data demo PASSWORD-1
  [[ $output == *"hostname: demo"* && $output == *'{name: admin, password: "PASSWORD-1", type: text}'* ]]
  [[ $output == *"DNS=9.9.9.9"* && $output == *"unattended-upgrades"* && $output == *"ssh_pwauth: false"* ]]
  [[ $output != *"Merge-Type"* ]]
}

@test "the owner's own cloud-config is added, its lists appended to ours" {
  printf '#cloud-config\nruncmd:\n  - echo hello\n' > "$BATS_TEST_TMPDIR/extra.yaml"
  run vm_user_data demo PW "$BATS_TEST_TMPDIR/extra.yaml"
  [[ $output == *"Merge-Type: list(append)"* && $output == *"echo hello"* ]]
  [[ $(grep -c '^--lunchbox-' <<<"$output") == 3 ]]   # two parts and the end
}
