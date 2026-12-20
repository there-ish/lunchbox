#!/usr/bin/env bats
# Snapshot, restore and prune logic, with btrfs and mount stubbed out: subvolumes are plain folders here.
# The real Btrfs commands were proven in the spike and are tested again in the VM tests.

load helpers

setup() {
  setup_box
  STUBS=$BATS_TEST_TMPDIR/stubs CALLS=$BATS_TEST_TMPDIR/calls
  export CALLS MOUNTED=$BATS_TEST_TMPDIR/mounted
  mkdir -p "$STUBS"
  cat > "$STUBS/btrfs" <<'EOF'
#!/bin/bash
echo "btrfs $*" >> "$CALLS"
case "$1 $2" in
  "subvolume snapshot")
    shift 2; ro=; [[ $1 == -r ]] && { ro=1; shift; }
    [[ -d $1 && ! -e $2 ]] || exit 1
    [[ -n ${BTRFS_FAIL_SNAPSHOT:-} ]] && exit 1
    cp -a "$1" "$2"; rm -f "$2/.readonly"; [[ -n $ro ]] && touch "$2/.readonly"; exit 0 ;;
  "subvolume delete") rm -rf "$3" ;;
  *) exit 2 ;;
esac
EOF
  cat > "$STUBS/mountpoint" <<'EOF'
#!/bin/bash
[[ -f $MOUNTED ]]
EOF
  cat > "$STUBS/umount" <<'EOF'
#!/bin/bash
echo "umount $*" >> "$CALLS"
[[ -z ${UMOUNT_BUSY:-} ]] || { echo "target is busy" >&2; exit 32; }
rm -f "$MOUNTED"
EOF
  cat > "$STUBS/mount" <<'EOF'
#!/bin/bash
echo "mount $*" >> "$CALLS"
touch "$MOUNTED"
EOF
  chmod +x "$STUBS"/*
  PATH=$STUBS:$PATH
  mkdir -p "$LUNCHBOX_POOL/@state"
  echo v1 > "$LUNCHBOX_POOL/@state/db"
  touch "$MOUNTED"
  source "$REPO/lib/snapshot.sh"
}

@test "snapshot names sort by time" {
  [[ $(snapshot_name pre-7-immich) == 20270201T030000Z-pre-7-immich ]]
  refute snapshot_name "bad name"
  refute snapshot_name "../escape"
}

@test "take a read-only snapshot" {
  snapshot_take 20270201T030000Z-pre-7-immich
  [[ -f $LUNCHBOX_POOL/@snapshots/20270201T030000Z-pre-7-immich/.readonly ]]
  [[ $(cat "$LUNCHBOX_POOL/@snapshots/20270201T030000Z-pre-7-immich/db") == v1 ]]
  snapshot_exists 20270201T030000Z-pre-7-immich
}

@test "a snapshot is never overwritten, and odd names are refused" {
  snapshot_take 20270201T030000Z-pre-7-immich
  refute snapshot_take 20270201T030000Z-pre-7-immich
  refute snapshot_take ../../etc
  refute snapshot_take pre-7-immich
}

@test "restore puts the old state back and keeps the replaced one" {
  snapshot_take 20270201T030000Z-pre-7-immich
  echo v2-migrated > "$LUNCHBOX_POOL/@state/db"
  LUNCHBOX_NOW=2027-02-01T03:20:00Z snapshot_restore 20270201T030000Z-pre-7-immich 7-immich
  [[ $(cat "$LUNCHBOX_POOL/@state/db") == v1 ]]
  [[ ! -e $LUNCHBOX_POOL/@state/.readonly ]]   # the restored state is writable
  [[ $(cat "$LUNCHBOX_POOL/@state.broken-20270201T032000Z-7-immich/db") == v2-migrated ]]
  [[ -f $MOUNTED ]]
  grep -q "^umount $LUNCHBOX_STATE$" "$CALLS"
  grep -q "^mount $LUNCHBOX_STATE$" "$CALLS"
}

@test "restore refuses if something still holds the state open" {
  snapshot_take 20270201T030000Z-pre-7-immich
  echo v2 > "$LUNCHBOX_POOL/@state/db"
  UMOUNT_BUSY=1 refute snapshot_restore 20270201T030000Z-pre-7-immich 7-immich
  [[ $(cat "$LUNCHBOX_POOL/@state/db") == v2 ]]
  [[ -z $(find "$LUNCHBOX_POOL" -maxdepth 1 -name '@state.broken-*') ]]
}

@test "restore finishes the job if it was interrupted after setting the old state aside" {
  snapshot_take 20270201T030000Z-pre-7-immich
  mv "$LUNCHBOX_POOL/@state" "$LUNCHBOX_POOL/@state.broken-20270201T031000Z-7-immich"
  rm -f "$MOUNTED"
  snapshot_restore 20270201T030000Z-pre-7-immich 7-immich
  [[ $(cat "$LUNCHBOX_POOL/@state/db") == v1 ]]
  [[ -f $MOUNTED ]]
}

@test "if the copy fails, the state is put back where it was" {
  snapshot_take 20270201T030000Z-pre-7-immich
  echo v2 > "$LUNCHBOX_POOL/@state/db"
  BTRFS_FAIL_SNAPSHOT=1 refute snapshot_restore 20270201T030000Z-pre-7-immich 7-immich
  [[ $(cat "$LUNCHBOX_POOL/@state/db") == v2 ]]
  [[ -f $MOUNTED ]]
}

@test "restore from a snapshot that doesn't exist does nothing" {
  refute snapshot_restore 20270201T030000Z-pre-9-immich 9-immich
  [[ $(cat "$LUNCHBOX_POOL/@state/db") == v1 ]]
  [[ ! -s $CALLS ]]
}

@test "prune keeps the newest five, oldest go first" {
  local i
  for i in 1 2 3 4 5 6 7; do snapshot_take "2027010${i}T020000Z-nightly"; done
  snapshot_prune
  [[ $(snapshot_list | tr '\n' ' ') == \
     "20270103T020000Z-nightly 20270104T020000Z-nightly 20270105T020000Z-nightly 20270106T020000Z-nightly 20270107T020000Z-nightly " ]]
}

@test "prune never deletes a snapshot it's told to keep" {
  local i
  for i in 1 2 3 4 5 6 7; do snapshot_take "2027010${i}T020000Z-nightly"; done
  snapshot_prune 20270101T020000Z-nightly
  snapshot_exists 20270101T020000Z-nightly
  [[ $(snapshot_list | wc -l) == 5 ]]
}

@test "prune keeps the two newest set-aside states" {
  local t
  for t in 20270101T020000Z 20270102T020000Z 20270103T020000Z; do
    mkdir "$LUNCHBOX_POOL/@state.broken-$t-7-immich"
  done
  snapshot_prune
  [[ ! -e $LUNCHBOX_POOL/@state.broken-20270101T020000Z-7-immich ]]
  [[ -d $LUNCHBOX_POOL/@state.broken-20270103T020000Z-7-immich ]]
  [[ $(find "$LUNCHBOX_POOL" -maxdepth 1 -name '@state.broken-*' | wc -l) == 2 ]]
}
