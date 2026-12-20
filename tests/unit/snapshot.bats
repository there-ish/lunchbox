#!/usr/bin/env bats
# Per-app snapshot, restore and prune logic, with btrfs stubbed out: subvolumes are plain folders here.
# The real Btrfs commands are exercised by the VM tests.

load helpers

setup() {
  setup_box
  STUBS=$BATS_TEST_TMPDIR/stubs CALLS=$BATS_TEST_TMPDIR/calls
  export CALLS
  mkdir -p "$STUBS"
  cat > "$STUBS/btrfs" <<'STUB'
#!/bin/bash
echo "btrfs $*" >> "$CALLS"
case "$1 $2" in
  "subvolume create") mkdir "$3" ;;
  "subvolume snapshot")
    shift 2; ro=; [[ $1 == -r ]] && { ro=1; shift; }
    [[ -d $1 && ! -e $2 ]] || exit 1
    [[ -n ${BTRFS_FAIL_SNAPSHOT:-} ]] && exit 1
    cp -a "$1" "$2"; rm -f "$2/.readonly"; [[ -n $ro ]] && touch "$2/.readonly"; exit 0 ;;
  "subvolume delete") rm -rf "$3" ;;
  *) exit 2 ;;
esac
STUB
  chmod +x "$STUBS"/*
  PATH=$STUBS:$PATH
  source "$REPO/lib/snapshot.sh"
  for a in immich nextcloud; do snapshot_ensure_subvolume "$a"; echo "$a v1" > "$LUNCHBOX_STATE/apps/$a/db"; done
}

@test "each app's folder is made a subvolume, once" {
  grep -q "subvolume create $LUNCHBOX_STATE/apps/immich" "$CALLS"
  : > "$CALLS"
  snapshot_ensure_subvolume immich
  [[ ! -s $CALLS ]]
  refute snapshot_ensure_subvolume "../etc"
}

@test "snapshot names sort by time and end with the app" {
  [[ $(snapshot_name pre-7 immich) == 20270201T030000Z-pre-7-immich ]]
  refute snapshot_name "bad name" immich
  refute snapshot_name pre-7 "../escape"
}

@test "take a read-only snapshot of one app" {
  snapshot_take 20270201T030000Z-pre-7-immich immich
  [[ -f $LUNCHBOX_POOL/@snapshots/20270201T030000Z-pre-7-immich/.readonly ]]
  [[ $(cat "$LUNCHBOX_POOL/@snapshots/20270201T030000Z-pre-7-immich/db") == "immich v1" ]]
}

@test "a snapshot is never overwritten; odd names and unknown apps are refused" {
  snapshot_take 20270201T030000Z-pre-7-immich immich
  refute snapshot_take 20270201T030000Z-pre-7-immich immich
  refute snapshot_take ../../etc immich
  refute snapshot_take 20270201T030000Z-pre-7-jellyfin jellyfin
}

@test "restore puts one app back and leaves the others alone" {
  snapshot_take 20270201T030000Z-pre-7-immich immich
  echo "immich v2-migrated" > "$LUNCHBOX_STATE/apps/immich/db"
  echo "nextcloud new upload" > "$LUNCHBOX_STATE/apps/nextcloud/db"
  LUNCHBOX_NOW=2027-02-01T03:20:00Z snapshot_restore 20270201T030000Z-pre-7-immich immich
  [[ $(cat "$LUNCHBOX_STATE/apps/immich/db") == "immich v1" ]]
  [[ ! -e $LUNCHBOX_STATE/apps/immich/.readonly ]]   # the restored state is writable
  [[ $(cat "$LUNCHBOX_STATE/broken/20270201T032000Z-immich/db") == "immich v2-migrated" ]]
  [[ $(cat "$LUNCHBOX_STATE/apps/nextcloud/db") == "nextcloud new upload" ]]
}

@test "restore finishes the job if it was interrupted after setting the old state aside" {
  snapshot_take 20270201T030000Z-pre-7-immich immich
  mkdir -p "$LUNCHBOX_STATE/broken"
  mv "$LUNCHBOX_STATE/apps/immich" "$LUNCHBOX_STATE/broken/20270201T031000Z-immich"
  snapshot_restore 20270201T030000Z-pre-7-immich immich
  [[ $(cat "$LUNCHBOX_STATE/apps/immich/db") == "immich v1" ]]
}

@test "if the copy fails, the state is put back where it was" {
  snapshot_take 20270201T030000Z-pre-7-immich immich
  echo "immich v2" > "$LUNCHBOX_STATE/apps/immich/db"
  BTRFS_FAIL_SNAPSHOT=1 refute snapshot_restore 20270201T030000Z-pre-7-immich immich
  [[ $(cat "$LUNCHBOX_STATE/apps/immich/db") == "immich v2" ]]
}

@test "restore from a snapshot that doesn't exist does nothing" {
  : > "$CALLS"
  refute snapshot_restore 20270201T030000Z-pre-9-immich immich
  [[ $(cat "$LUNCHBOX_STATE/apps/immich/db") == "immich v1" ]]
  [[ ! -s $CALLS ]]
}

@test "prune keeps the newest five per app, oldest go first" {
  local i
  for i in 1 2 3 4 5 6 7; do
    snapshot_take "2027010${i}T020000Z-nightly-immich" immich
    snapshot_take "2027010${i}T020000Z-nightly-nextcloud" nextcloud
  done
  snapshot_prune
  [[ $(snapshot_list immich | head -1) == 20270103T020000Z-nightly-immich ]]
  [[ $(snapshot_list immich | wc -l) == 5 && $(snapshot_list nextcloud | wc -l) == 5 ]]
}

@test "prune never deletes a snapshot it's told to keep" {
  local i
  for i in 1 2 3 4 5 6 7; do snapshot_take "2027010${i}T020000Z-nightly-immich" immich; done
  snapshot_prune 20270101T020000Z-nightly-immich
  snapshot_exists 20270101T020000Z-nightly-immich
  [[ $(snapshot_list immich | wc -l) == 5 ]]
}

@test "prune keeps the two newest replaced states per app" {
  local t
  mkdir -p "$LUNCHBOX_STATE/broken"
  for t in 20270101T020000Z 20270102T020000Z 20270103T020000Z; do
    mkdir "$LUNCHBOX_STATE/broken/$t-immich"
  done
  mkdir "$LUNCHBOX_STATE/broken/20270101T020000Z-nextcloud"
  snapshot_prune
  [[ ! -e $LUNCHBOX_STATE/broken/20270101T020000Z-immich ]]
  [[ -d $LUNCHBOX_STATE/broken/20270103T020000Z-immich && -d $LUNCHBOX_STATE/broken/20270101T020000Z-nextcloud ]]
}
