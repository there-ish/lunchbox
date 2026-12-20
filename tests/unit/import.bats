#!/usr/bin/env bats
# Import from a guides-built server: what it reads, and carrying on the guides' backup.

load helpers

setup() {
  setup_box
  export LUNCHBOX_DATA=$BATS_TEST_TMPDIR/data
  mkdir -p "$LUNCHBOX_DATA/photos/backups" "$LUNCHBOX_DATA/dump" "$LUNCHBOX_DATA/files"
  source "$REPO/lib/backup.sh"
  source "$REPO/lib/import.sh"
}

@test "Nextcloud's version from config.php" {
  printf "<?php\n\$CONFIG = array (\n  'instanceid' => 'oc1x',\n  'version' => '35.0.4.1',\n);\n" > "$BATS_TEST_TMPDIR/config.php"
  [[ $(import_nc_version "$BATS_TEST_TMPDIR/config.php") == 35.0.4 ]]
}

@test "Immich's newest backup, and its version from the name" {
  touch -d '2 days ago' "$LUNCHBOX_DATA/photos/backups/immich-db-backup-20261218T020000-v3.4.3-pg14.sql.gz"
  touch "$LUNCHBOX_DATA/photos/backups/immich-db-backup-20261220T020000-v4.0.0-pg14.17.sql.gz"
  [[ $(import_immich_dump) == "$LUNCHBOX_DATA/photos/backups/immich-db-backup-20261220T020000-v4.0.0-pg14.17.sql.gz v4.0.0" ]]
}

@test "CT 100's newest vzdump" {
  touch -d '1 day ago' "$LUNCHBOX_DATA/dump/vzdump-lxc-100-2026_12_19-01_00_00.tar.zst"
  touch "$LUNCHBOX_DATA/dump/vzdump-lxc-100-2026_12_20-01_00_00.tar.zst" "$LUNCHBOX_DATA/dump/vzdump-lxc-101-2026_12_20-01_00_00.tar.zst"
  [[ $(import_vzdump) == "$LUNCHBOX_DATA/dump/vzdump-lxc-100-2026_12_20-01_00_00.tar.zst" ]]
}

@test "a disk that isn't a guides server isn't taken for one" {
  refute guides_disk
}

@test "undo.sh: plain bash that shifts the owners back, written before anything changes" {
  mkdir -p "$LUNCHBOX_DATA/music"
  import_write_undo
  local u=$LUNCHBOX_DATA/.lunchbox-import/undo.sh
  [[ -x $u ]]
  bash -n "$u"
  grep -q 'chown -R --from=0 100000 photos' "$u"
  grep -q 'chown -R --from=33 100033 files' "$u"
  grep -q 'chown -R --from=:0 :100000 music' "$u"
  refute grep -q ' media' "$u"   # not on this disk
}

@test "the guides' rclone.conf carried on: same bucket path and passwords, Lunchbox's remote names" {
  cat > "$BATS_TEST_TMPDIR/rclone.conf" <<'EOF'
[b2]
type = b2
account = KEYID
key = KEY

[b2crypt]
type = crypt
remote = b2:family-bucket/server
filename_encryption = standard
directory_name_encryption = true
password = OBSCURED1
password2 = OBSCURED2
EOF
  backup_import_conf "$BATS_TEST_TMPDIR/rclone.conf"
  [[ $(stat -c %a "$BACKUP_CONF") == 600 ]]
  grep -qx '\[store\]' "$BACKUP_CONF" && grep -qx 'account = KEYID' "$BACKUP_CONF"
  grep -qx '\[crypt\]' "$BACKUP_CONF"
  grep -qx 'remote = store:family-bucket/server' "$BACKUP_CONF"
  grep -qx 'password = OBSCURED1' "$BACKUP_CONF" && grep -qx 'password2 = OBSCURED2' "$BACKUP_CONF"
  refute grep -q 'b2crypt\|^\[b2\]' "$BACKUP_CONF"
}
