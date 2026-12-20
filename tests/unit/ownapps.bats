#!/usr/bin/env bats
# Own apps (DESIGN.md §2 level 2): names, sizes, cores, the slice and the starter compose file.

load helpers

setup() {
  setup_box
  export LUNCHBOX_OWN_APPS=$BATS_TEST_TMPDIR/apps LUNCHBOX_SYSTEMD=$BATS_TEST_TMPDIR/systemd
  mkdir -p "$LUNCHBOX_SYSTEMD" "$BATS_TEST_TMPDIR/stubs"
  printf '#!/bin/bash\nexit 0\n' > "$BATS_TEST_TMPDIR/stubs/systemctl"
  printf '#!/bin/bash\necho 8\n' > "$BATS_TEST_TMPDIR/stubs/nproc"
  chmod +x "$BATS_TEST_TMPDIR/stubs"/*
  PATH=$BATS_TEST_TMPDIR/stubs:$PATH
  source "$REPO/lib/ownapps.sh"
}

@test "sizes" {
  [[ $(size_mb 8G) == 8192 && $(size_mb 512M) == 512 && $(size_mb 2g) == 2048 ]]
  refute size_mb 8
  refute size_mb 8GB
}

@test "an own app gets the last cores" {
  [[ $(cpu_list 4 8) == 4-7 && $(cpu_list 1 8) == 7 && $(cpu_list 8 8) == 0-7 ]]
  refute cpu_list 0 8
  refute cpu_list 9 8
}

@test "names: not a family app's, nothing odd" {
  ownapp_name_ok clown-car
  refute ownapp_name_ok immich
  refute ownapp_name_ok apps
  refute ownapp_name_ok "../x"
  refute ownapp_name_ok Clown
}

@test "add: its folder, a starter compose file in its slice, and the slice's caps" {
  ownapp_add clown-car 4 8G 5000
  local c=$LUNCHBOX_OWN_APPS/clown-car/compose.yml s=$LUNCHBOX_SYSTEMD/apps-clown-car.slice
  grep -q 'cgroup_parent: apps-clown-car.slice' "$c"
  grep -q 'oom_score_adj: 1000' "$c"
  grep -q '"127.0.0.1:5000:80"' "$c"
  grep -qx 'MemoryMax=8192M' "$s"
  grep -qx 'AllowedCPUs=4-7' "$s"
  grep -qx 'CPUWeight=20' "$s"
  grep -qx 'MemorySwapMax=0' "$s"
  [[ $(ownapp_list_names) == clown-car ]]
}

@test "add refuses the family apps' ports, a second app of the same name, and bad sizes" {
  refute ownapp_add demo 2 2G 2283
  refute ownapp_add demo 2 2G 443
  refute ownapp_add demo 9 2G
  refute ownapp_add demo 2 lots
  ownapp_add demo 2 2G
  refute ownapp_add demo 2 2G
}

@test "backups: only own apps with backup on are copied, after their hook; others' copies go" {
  local data=$BATS_TEST_TMPDIR/data
  ownapp_add keep 1 1G && ownapp_add skip 1 1G
  touch "$LUNCHBOX_OWN_APPS/keep/.lunchbox-backup"
  printf '#!/bin/bash\necho dumped > dump.sql\n' > "$LUNCHBOX_OWN_APPS/keep/backup-hook.sh"
  chmod +x "$LUNCHBOX_OWN_APPS/keep/backup-hook.sh"
  mkdir -p "$data/own-apps/gone"
  ownapp_backup_copy "$data"
  [[ $(cat "$data/own-apps/keep/dump.sql") == dumped && -s $data/own-apps/keep.owners ]]
  [[ ! -e $data/own-apps/skip && ! -e $data/own-apps/gone ]]
}

@test "restore: backed-up own apps come back with their slices; one already there is left alone" {
  local data=$BATS_TEST_TMPDIR/data
  ownapp_add keep 4 2G && touch "$LUNCHBOX_OWN_APPS/keep/.lunchbox-backup" && echo hi > "$LUNCHBOX_OWN_APPS/keep/x"
  chmod 0600 "$LUNCHBOX_OWN_APPS/keep/x"
  ownapp_backup_copy "$data"
  rm -rf "$LUNCHBOX_OWN_APPS" "$LUNCHBOX_SYSTEMD"/*
  printf '#!/bin/bash\necho 2\n' > "$BATS_TEST_TMPDIR/stubs/nproc"   # a smaller box
  [[ $(ownapp_restore "$data") == keep ]]
  [[ $(cat "$LUNCHBOX_OWN_APPS/keep/x") == hi && $(stat -c %a "$LUNCHBOX_OWN_APPS/keep/x") == 600 ]]
  grep -qx 'MemoryMax=2048M' "$LUNCHBOX_SYSTEMD/apps-keep.slice"
  grep -qx 'AllowedCPUs=0-1' "$LUNCHBOX_SYSTEMD/apps-keep.slice"
  [[ -z $(ownapp_restore "$data") ]]
}
