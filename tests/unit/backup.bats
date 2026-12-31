#!/usr/bin/env bats
# Backup bookkeeping: rclone.conf, the sheet's passwords, the B2 set-up calls (curl stubbed), owners
# and modes kept across the bucket, and the restore's version check. The uploads and the restore
# itself are tested in VMs: tests/vm/run.sh backup.

load helpers

setup() {
  setup_box
  STUBS=$BATS_TEST_TMPDIR/stubs CALLS=$BATS_TEST_TMPDIR/calls
  export CALLS
  mkdir -p "$STUBS"
  printf '#!/bin/bash\n[[ $1 == obscure ]] && echo "obscured($2)"\n' > "$STUBS/rclone"
  chmod +x "$STUBS/rclone"
  PATH=$STUBS:$PATH
  source "$REPO/lib/backup.sh"
}

@test "sheet passwords: six groups of five, nothing easily misread, different every time" {
  local a b
  a=$(sheet_secret) b=$(sheet_secret)
  [[ $a =~ ^([a-zA-Z2-9]{5}-){5}[a-zA-Z2-9]{5}$ ]]
  [[ ! $a =~ [01lIO] ]]
  [[ $a != "$b" ]]
}

@test "rclone.conf for B2: the bucket, then the encrypted folder in it, passwords obscured, root only" {
  backup_write_conf b2 lunchbox-abc KEYID KEY pass-one pass-two
  [[ $(stat -c %a "$BACKUP_CONF") == 600 ]]
  grep -qx 'type = b2' "$BACKUP_CONF"
  grep -qx 'account = KEYID' "$BACKUP_CONF"
  grep -qx 'remote = store:lunchbox-abc/lunchbox' "$BACKUP_CONF"
  grep -qx 'password = obscured(pass-one)' "$BACKUP_CONF"
  grep -qx 'password2 = obscured(pass-two)' "$BACKUP_CONF"
  grep -qx 'directory_name_encryption = true' "$BACKUP_CONF"
  refute grep -q 'pass-one$' "$BACKUP_CONF"
}

@test "rclone.conf for S3 (DIY boxes and the tests)" {
  backup_write_conf s3 family ID SECRET p1 p2 http://10.0.2.2:9000
  grep -qx 'endpoint = http://10.0.2.2:9000' "$BACKUP_CONF"
  grep -qx 'secret_access_key = SECRET' "$BACKUP_CONF"
  grep -qx 'force_path_style = true' "$BACKUP_CONF"
}

@test "rclone.conf for a folder on a mounted disk (DIY boxes and the tests)" {
  backup_write_conf folder /mnt/offsite '' '' p1 p2
  grep -qx 'type = local' "$BACKUP_CONF"
  grep -qx 'remote = store:/mnt/offsite/lunchbox' "$BACKUP_CONF"
  refute backup_write_conf folder relative/path '' '' p1 p2
  refute backup_write_conf folder /mnt/../etc '' '' p1 p2
}

@test "odd bucket names are refused" {
  refute backup_write_conf b2 '../x' ID KEY p1 p2
  refute backup_write_conf b2 'a b' ID KEY p1 p2
  [[ ! -e $BACKUP_CONF ]]
}

@test "B2 set-up: authorise with the master key, a private bucket with the 30-day rule, a key for it alone" {
  cat > "$STUBS/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$CALLS"
for a; do [[ $prev == --data ]] && echo "$a" >> "$CALLS.bodies"; prev=$a; done
case "$*" in
  *b2_authorize_account*) echo '{"accountId":"acc1","authorizationToken":"tok1","apiInfo":{"storageApi":{"apiUrl":"https://api005.example.invalid"}}}' ;;
  *b2_create_bucket*) echo '{"bucketId":"bkt1"}' ;;
  *b2_create_key*) echo '{"applicationKeyId":"newid","applicationKey":"newkey"}' ;;
  *) exit 22 ;;
esac
STUB
  chmod +x "$STUBS/curl"
  run backup_b2_bucket MASTERID MASTERKEY
  [[ $status == 0 ]]
  [[ $output =~ ^lunchbox-[a-z0-9]{12}\ newid\ newkey$ ]]
  grep -q -- '-u MASTERID:MASTERKEY https://api.backblazeb2.com/b2api/v3/b2_authorize_account' "$CALLS"
  grep -q 'Authorization: tok1 .*https://api005.example.invalid/b2api/v3/b2_create_bucket' "$CALLS"
  sed -n 1p "$CALLS.bodies" | jq -e '.bucketType == "allPrivate" and .lifecycleRules[0].daysFromHidingToDeleting == 30' >/dev/null
  sed -n 2p "$CALLS.bodies" | jq -e '.bucketId == "bkt1" and (.capabilities | index("deleteFiles")) and (.capabilities | index("writeKeys") | not)' >/dev/null
  # The master key is never written anywhere.
  refute grep -rq MASTERKEY "$LUNCHBOX_ETC" "$LUNCHBOX_VAR"
}

@test "B2 set-up stops if the master key is refused" {
  printf '#!/bin/bash\nexit 22\n' > "$STUBS/curl"; chmod +x "$STUBS/curl"
  run backup_b2_bucket BAD BAD
  [[ $status == 1 && $output == *"didn't accept"* ]]
}

@test "owners and modes survive the trip through the bucket" {
  local src=$BATS_TEST_TMPDIR/src dst=$BATS_TEST_TMPDIR/dst
  mkdir -p "$src/html/config" && echo x > "$src/html/config/config.php" && echo y > "$src/a file"
  chmod 0640 "$src/html/config/config.php"; chmod 0700 "$src/html/config"
  ln -s html "$src/link"
  (cd "$src" && find . -printf '%U %G %m %p\0') > "$BATS_TEST_TMPDIR/owners"
  cp -r "$src" "$dst"
  chmod -R a+rwX "$dst"   # as rclone leaves them
  restore_owners "$dst" "$BATS_TEST_TMPDIR/owners"
  [[ $(stat -c %a "$dst/html/config/config.php") == 640 && $(stat -c %a "$dst/html/config") == 700 ]]
  [[ $(stat -c %a "$dst/a file") == "$(stat -c %a "$src/a file")" ]]
}

@test "a restore needs the same app versions as the backup" {
  echo '{"apps":{"immich":{"version":"v4.0.0"},"nextcloud":{"version":"35.0.4"}}}' > "$BATS_TEST_TMPDIR/b.json"
  echo '{"apps":{"immich":{"version":"v4.0.0"},"nextcloud":{"version":"35.0.4"}}}' > "$BATS_TEST_TMPDIR/h.json"
  restore_versions_match "$BATS_TEST_TMPDIR/b.json" "$BATS_TEST_TMPDIR/h.json"
  echo '{"apps":{"immich":{"version":"v3.4.3"},"nextcloud":{"version":"35.0.4"}}}' > "$BATS_TEST_TMPDIR/h.json"
  run restore_versions_match "$BATS_TEST_TMPDIR/b.json" "$BATS_TEST_TMPDIR/h.json"
  [[ $status == 1 && $output == "immich: backup v4.0.0, this box v3.4.3" ]]
}

@test "the backup result keeps the time of the last good one" {
  backup_record ok
  LUNCHBOX_NOW=2027-02-02T03:00:00Z backup_record failed upload
  jq -e '.result == "failed" and .detail == "upload" and .last_ok == "2027-02-01T03:00:00Z"' "$BACKUP_STATUS" >/dev/null
}

# --- names too long to store once encrypted (DESIGN.md §8) ---

conf_for() { # <filename_encoding> <remote>
  printf '[store]\ntype = b2\n\n[crypt]\ntype = crypt\nremote = %s\nfilename_encryption = standard\nfilename_encoding = %s\ndirectory_name_encryption = true\n' "$2" "$1" > "$BATS_TEST_TMPDIR/rc.conf"
}
long() { python3 -c "print('$1' * $2)"; }

@test "too-long names: 143 characters fit, 144 don't (base32); folders skipped whole; excludes not checked" {
  conf_for base32 store:bucket/lunchbox
  d=$BATS_TEST_TMPDIR/data
  mkdir -p "$d/files/ana/files" "$d/takeout"
  touch "$d/files/ana/files/$(long a 143)" "$d/files/ana/files/$(long b 144)" "$d/takeout/$(long c 200)"
  mkdir -p "$d/files/$(long d 150)/inner"
  touch "$d/files/$(long d 150)/inner/x.jpg"
  out=$(python3 -I "$REPO/lib/backup_names.py" "$d" "$BATS_TEST_TMPDIR/rc.conf" "$BATS_TEST_TMPDIR/rules" "takeout/**")
  [[ $(wc -l <<<"$out") == 2 ]]
  grep -qx "files/ana/files/$(long b 144)" <<<"$out"
  grep -qx "files/$(long d 150)/" <<<"$out"
  grep -qx -- "- /files/ana/files/$(long b 144)" "$BATS_TEST_TMPDIR/rules"
  grep -qx -- "- /files/$(long d 150)/\*\*" "$BATS_TEST_TMPDIR/rules"
}

@test "too-long names: a deep path over B2's 1024 bytes is skipped from where it gets too long" {
  conf_for base32 store:bucket/lunchbox
  d=$BATS_TEST_TMPDIR/data p=$BATS_TEST_TMPDIR/data
  # Ten folders of 60 characters: 103 bytes each once encrypted, so the tenth goes past 1024.
  for i in $(seq 10); do p=$p/$(long $i 60); done
  mkdir -p "$p" && touch "$p/f"
  out=$(python3 -I "$REPO/lib/backup_names.py" "$d" "$BATS_TEST_TMPDIR/rc.conf" "$BATS_TEST_TMPDIR/rules")
  [[ $(wc -l <<<"$out") == 1 && $(tr -cd / <<<"$out" | wc -c) == 10 ]]
}

@test "too-long names: glob characters in a name are escaped in the rule; nothing too long, no rules" {
  conf_for base32 store:bucket/lunchbox
  d=$BATS_TEST_TMPDIR/data
  mkdir -p "$d"
  touch "$d/ok [1].jpg"
  python3 -I "$REPO/lib/backup_names.py" "$d" "$BATS_TEST_TMPDIR/rc.conf" "$BATS_TEST_TMPDIR/rules" >/dev/null
  [[ ! -s $BATS_TEST_TMPDIR/rules ]]
  touch "$d/$(long x 150)[*].jpg"
  python3 -I "$REPO/lib/backup_names.py" "$d" "$BATS_TEST_TMPDIR/rc.conf" "$BATS_TEST_TMPDIR/rules" >/dev/null
  grep -qxF -- "- /$(long x 150)\[\*\].jpg" "$BATS_TEST_TMPDIR/rules"
}

@test "too-long names: base32768 names are shorter, so a 150-character name fits a bucket (not a disk)" {
  conf_for base32768 store:bucket/lunchbox
  d=$BATS_TEST_TMPDIR/data
  mkdir -p "$d"
  touch "$d/$(long a 120)"
  [[ -z $(python3 -I "$REPO/lib/backup_names.py" "$d" "$BATS_TEST_TMPDIR/rc.conf" "$BATS_TEST_TMPDIR/rules") ]]
}

@test "the backup record counts what was skipped" {
  printf 'a/b\nc/d\n' > "$LUNCHBOX_VAR/backup-too-long.txt"
  backup_record ok
  jq -e '.result == "ok" and .skipped_too_long == 2' "$BACKUP_STATUS" >/dev/null
}
