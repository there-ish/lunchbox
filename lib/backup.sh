# shellcheck shell=bash
# Lunchbox: off-site backup with rclone crypt, restore onto a fresh box, and the monthly restore test
# (DESIGN.md §8).
#
# The data disk goes to the customer's own bucket, encrypted with two passwords that only the customer
# keeps (on the handover sheet). Nightly, before the upload:
#   dbdumps/nightly/      each app's database, dumped while it runs (<app>_backup_dump)
#   state-copy/<app>/     a copy of the app's state from tonight's snapshot, without the database files
#                         (the dumps cover those) or caches; <app>.owners keeps owners and modes, which
#                         the bucket can't
#   hostconfig/lunchbox/  /etc/lunchbox (secrets included: they are what the dumps' passwords match)
#                         and Lunchbox's records from /var/lib/lunchbox
#
# rclone.conf (in /etc/lunchbox, root only) has two remotes: "store", the bucket (B2, or any S3 service
# for DIY boxes and the tests), and "crypt", the encrypted folder in it that everything goes through.

[[ -n ${_LUNCHBOX_BACKUP:-} ]] && return 0
_LUNCHBOX_BACKUP=1
for _f in common config snapshot compose; do
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/$_f.sh"
done
unset _f

: "${LUNCHBOX_DATA:=$LUNCHBOX_ROOT/data}"
: "${B2_API:=https://api.backblazeb2.com}"
BACKUP_CONF=$LUNCHBOX_ETC/rclone.conf
BACKUP_STATUS=$LUNCHBOX_VAR/last-backup.json
BACKUP_VERIFY_STATUS=$LUNCHBOX_VAR/last-verify.json
BACKUP_LOG=/var/log/lunchbox/backup.log
# Never uploaded: the guides' staging folders, and the dumps an update takes (tonight's are newer).
BACKUP_EXCLUDES=("lost+found/**" "takeout/**" "media/_incoming/**" "dbdumps/pre-update/**")
# Uploads are capped at 2 MB/s from 7am to 11pm, so the family's internet stays usable (as the guides).
BACKUP_BWLIMIT="07:00,2M 23:00,off"

lb_rclone() { rclone --config "$BACKUP_CONF" "$@"; }
backup_configured() { [[ -s $BACKUP_CONF ]]; }

# sheet_secret: a password for the handover sheet: 6 groups of 5 from letters and digits that can't be
# mistaken for one another when copied by hand (no 0/O, 1/l/I). About 150 bits.
sheet_secret() {
  local a=abcdefghijkmnpqrstuvwxyzACDEFGHJKLMNPQRTUVWXY23456789 s='' g c
  for g in 1 2 3 4 5 6; do
    for _ in 1 2 3 4 5; do
      c=$(od -An -N2 -tu2 /dev/urandom | tr -d ' ')
      s+=${a:c % ${#a}:1}
    done
    (( g < 6 )) && s+=-
  done
  echo "$s"
}

# backup_write_conf <kind> <bucket or folder> <key id> <key> <password> <password2> [s3 endpoint]:
# rclone.conf for a B2 bucket ("b2"), an S3-compatible one ("s3"), or a folder on a disk or network share
# that's mounted on the box ("folder": DIY boxes, and the VM tests). Passwords are stored obscured, as
# rclone wants.
backup_write_conf() {
  local kind=$1 where=$2 id=$3 key=$4 p1 p2 endpoint=${7:-} remote
  if [[ $kind == folder ]]; then
    [[ $where == /* && $where != *..* ]] || { warn "not a full folder path: $where"; return 1; }
    remote=store:${where%/}/lunchbox
  else
    [[ $where =~ ^[A-Za-z0-9][A-Za-z0-9._-]{1,62}$ ]] || { warn "not a bucket name: $where"; return 1; }
    remote=store:$where/lunchbox
  fi
  p1=$(rclone obscure "$5") && p2=$(rclone obscure "$6") || return 1
  {
    echo "[store]"
    case $kind in
      b2) printf 'type = b2\naccount = %s\nkey = %s\n' "$id" "$key" ;;
      s3) printf 'type = s3\nprovider = Other\nendpoint = %s\naccess_key_id = %s\nsecret_access_key = %s\nforce_path_style = true\n' \
            "$endpoint" "$id" "$key" ;;
      folder) printf 'type = local\n' ;;
      *) warn "unknown storage $kind"; return 1 ;;
    esac
    printf '\n[crypt]\ntype = crypt\nremote = %s\nfilename_encryption = standard\n' "$remote"
    printf 'directory_name_encryption = true\npassword = %s\npassword2 = %s\n' "$p1" "$p2"
  } | write_atomic "$BACKUP_CONF" 0600
}

# _b2 <token> <api url> <call> <json>: one B2 native API call.
_b2() {
  curl -fsS -m 60 --proto '=https' -H "Authorization: $1" -H 'Content-Type: application/json' \
    --data "$4" "$2/b2api/v3/$3"
}

# backup_b2_bucket <master key id> <master key>: with the customer's master key, used once and never
# written down: a private bucket, a rule that deletes old versions 30 days after they're replaced, and
# a key that can reach only that bucket. Prints "<bucket> <key id> <key>".
backup_b2_bucket() {
  local auth api token account bucket bucket_id newkey
  auth=$(curl -fsS -m 60 --proto '=https' -u "$1:$2" "$B2_API/b2api/v3/b2_authorize_account") ||
    { warn "B2 didn't accept that key"; return 1; }
  if ! api=$(jq -er .apiInfo.storageApi.apiUrl <<<"$auth") || ! token=$(jq -er .authorizationToken <<<"$auth") ||
     ! account=$(jq -er .accountId <<<"$auth"); then
    warn "unexpected answer from B2"; return 1
  fi
  bucket=lunchbox-$(random_secret 12 | tr '[:upper:]' '[:lower:]')
  bucket_id=$(_b2 "$token" "$api" b2_create_bucket "$(jq -nc --arg a "$account" --arg b "$bucket" '{
      accountId: $a, bucketName: $b, bucketType: "allPrivate",
      lifecycleRules: [{fileNamePrefix: "", daysFromHidingToDeleting: 30, daysFromUploadingToHiding: null}]}')" |
    jq -er .bucketId) || { warn "couldn't create the bucket (is a card on the B2 account?)"; return 1; }
  newkey=$(_b2 "$token" "$api" b2_create_key "$(jq -nc --arg a "$account" --arg b "$bucket_id" --arg n "$bucket" '{
      accountId: $a, keyName: $n, bucketId: $b,
      capabilities: ["listBuckets", "readBuckets", "listFiles", "readFiles", "writeFiles", "deleteFiles"]}')") ||
    { warn "couldn't make the bucket's key"; return 1; }
  echo "$bucket $(jq -r .applicationKeyId <<<"$newkey") $(jq -r .applicationKey <<<"$newkey")"
}

# backup_sheet <storage> <bucket or folder> <key id> <key> <password> <password2>: what goes on the
# handover sheet.
backup_sheet() {
  echo
  echo "=============== Lunchbox backup: copy this onto the handover sheet ==============="
  printf '  Storage:            %s\n' "$1"
  if [[ $1 == folder ]]; then printf '  Folder:             %s\n' "$2"
  else printf '  Bucket:             %s\n  Key ID:             %s\n  Key:                %s\n' "$2" "$3" "$4"; fi
  printf '  Backup password 1:  %s\n  Backup password 2:  %s\n' "$5" "$6"
  echo "  Without both passwords the backup can't be read, by anyone. Lunchbox keeps"
  echo "  them on this box only; lose the box and this sheet together, and it's gone."
  echo "=================================================================================="
  echo
}

# backup_check_access: the key reaches the bucket and can write to it.
backup_check_access() {
  { lb_rclone mkdir crypt: && lb_rclone lsf --max-depth 1 crypt:; } >/dev/null 2>&1 ||
    { warn "can't reach the bucket with that key"; return 1; }
}

# --- nightly ----------------------------------------------------------------------------------------

backup_record() { # <result> [detail]
  local prev='{}' t
  [[ -f $BACKUP_STATUS ]] && prev=$(cat "$BACKUP_STATUS")
  t=$(now_iso)
  jq --arg r "$1" --arg d "${2:-}" --arg t "$t" --argjson skipped "$(backup_too_long_count)" \
    '.result = $r | .detail = $d | .time = $t | .skipped_too_long = $skipped
     | if $r == "ok" then .last_ok = $t else . end' <<<"$prev" |
    write_atomic "$BACKUP_STATUS"
  log "backup: $1${2:+ ($2)}"
}

# backup_hostconfig: Lunchbox's own settings and records onto the data disk, so they go off-site too.
backup_hostconfig() {
  local d=$LUNCHBOX_DATA/hostconfig/lunchbox
  mkdir -p "$d/etc" "$d/var"
  rsync -a --delete "$LUNCHBOX_ETC/" "$d/etc/"
  rsync -a --delete --include='installed.json' --include='manifest.json*' --include='applied-serial' \
    --include='manifests/***' --exclude='*' "$LUNCHBOX_VAR/" "$d/var/"
}

# backup_state <app>: tonight's snapshot of the app, copied into state-copy/ without the paths the app
# lists in <app>_backup_excludes (database files, caches), with a list of owners and modes.
backup_state() {
  local app=$1 snap out excl=() p
  snap=$(snapshot_name nightly "$app")
  snapshot_take "$snap" "$app" >/dev/null || return 1
  out=$LUNCHBOX_DATA/state-copy
  mkdir -p "$out/$app"
  chmod 0700 "$out"
  if declare -F "${app}_backup_excludes" >/dev/null; then
    for p in $("${app}_backup_excludes"); do excl+=(--exclude "/$p"); done
  fi
  rsync -a --delete --numeric-ids "${excl[@]}" "$LUNCHBOX_POOL/@snapshots/$snap/" "$out/$app/" || return 1
  (cd "$out/$app" && find . -printf '%U %G %m %p\0') > "$out/$app.owners.tmp" && mv "$out/$app.owners.tmp" "$out/$app.owners"
}

# backup_prepare <app>…: the dumps, state copies and host settings. Run under Lunchbox's lock (an update
# mustn't run under it); quick, unlike the upload.
backup_prepare() {
  local app dir=$LUNCHBOX_DATA/dbdumps/nightly
  mkdir -p "$dir"
  chmod 0700 "$LUNCHBOX_DATA/dbdumps"
  for app; do
    if declare -F "${app}_backup_dump" >/dev/null; then
      "${app}_backup_dump" "$dir" || { warn "$app: database dump failed"; return 1; }
    fi
    backup_state "$app" || { warn "$app: copying its state failed"; return 1; }
  done
  backup_hostconfig
  if declare -F ownapp_backup_copy >/dev/null; then ownapp_backup_copy "$LUNCHBOX_DATA" || return 1; fi
  snapshot_prune
}

# backup_upload: the data disk to the bucket. Files deleted on the box are kept in B2 for 30 days by
# the bucket's lifecycle rule. The first upload can take days: each night carries on where it stopped.
# Names too long to store once encrypted are skipped and listed (backup_too_long), not a failed night.
backup_upload() {
  local e marker=$LUNCHBOX_VAR/backup-upload-started filters=$LUNCHBOX_VAR/backup-filters
  mkdir -p "$(dirname "$BACKUP_LOG")"
  backup_find_too_long || return 1
  { for e in "${BACKUP_EXCLUDES[@]}"; do echo "- $e"; done; cat "$LUNCHBOX_VAR/backup-too-long.rules"; } > "$filters"
  touch "$marker"
  lb_rclone sync "$LUNCHBOX_DATA" crypt: --filter-from "$filters" --skip-links --fast-list --transfers 4 \
    --bwlimit "$BACKUP_BWLIMIT" --log-file "$BACKUP_LOG" --log-level INFO || return 1
  # Files no newer than this were in the upload that just finished: the restore test samples those.
  cp -p "$marker" "$LUNCHBOX_VAR/backup-uploaded"
}

# backup_find_too_long: lists in $LUNCHBOX_VAR/backup-too-long.txt the paths whose encrypted names the
# bucket can't take, and writes the rclone rules that skip them.
backup_find_too_long() {
  python3 -I "$(dirname "${BASH_SOURCE[0]}")/backup_names.py" "$LUNCHBOX_DATA" "$BACKUP_CONF" \
    "$LUNCHBOX_VAR/backup-too-long.rules" "${BACKUP_EXCLUDES[@]}" > "$LUNCHBOX_VAR/backup-too-long.txt.tmp" ||
    { warn "backup: checking name lengths failed"; return 1; }
  mv "$LUNCHBOX_VAR/backup-too-long.txt.tmp" "$LUNCHBOX_VAR/backup-too-long.txt"
  local n
  n=$(wc -l < "$LUNCHBOX_VAR/backup-too-long.txt")
  (( n == 0 )) || warn "backup: skipping $n name(s) too long to store; see lunchbox backup status"
}

backup_too_long_count() { wc -l < "$LUNCHBOX_VAR/backup-too-long.txt" 2>/dev/null || echo 0; }

# --- monthly restore test ---------------------------------------------------------------------------

# backup_verify [sample size]: downloads a sample of photos and files and compares them byte for byte,
# and checks the latest database dumps read back whole.
backup_verify() {
  local n=${1:-20} list bad=()
  backup_configured || { warn "backup isn't set up"; return 1; }
  [[ -f $LUNCHBOX_VAR/backup-uploaded ]] || { warn "no finished upload to check yet"; return 1; }
  list=$(mktemp)
  # The family's own photos and files (not thumbnails or caches) that haven't changed since the last
  # finished upload began. By change time: apps set a file's modification time to the photo's date, and
  # a file moved into place after the upload keeps it.
  (cd "$LUNCHBOX_DATA" && find photos/library photos/upload files/*/files -type f \
     ! -cnewer "$LUNCHBOX_VAR/backup-uploaded" 2>/dev/null | shuf -n "$n") > "$list"
  mkdir -p "$(dirname "$BACKUP_LOG")"
  # --files-from can't be combined with other filters; the sample only holds folders that are uploaded.
  if [[ -s $list ]] && ! lb_rclone check "$LUNCHBOX_DATA" crypt: --files-from-raw "$list" --download --one-way \
                          --log-file "$BACKUP_LOG" --log-level NOTICE; then
    bad+=("sample of $(wc -l < "$list") files differs")
  fi
  rm -f "$list"
  if [[ -f $LUNCHBOX_DATA/dbdumps/nightly/immich.sql.gz ]] &&
     ! lb_rclone cat crypt:dbdumps/nightly/immich.sql.gz 2>/dev/null | gzip -t 2>/dev/null; then
    bad+=("Immich dump unreadable")
  fi
  if [[ -f $LUNCHBOX_DATA/dbdumps/nightly/nextcloud.sql ]] &&
     ! lb_rclone cat crypt:dbdumps/nightly/nextcloud.sql 2>/dev/null | tail -c 300 | grep -q 'Dump completed'; then
    bad+=("Nextcloud dump unreadable")
  fi
  lb_rclone cat crypt:hostconfig/lunchbox/etc/box.env >/dev/null 2>&1 || bad+=("settings missing")
  local r=ok d=
  (( ${#bad[@]} == 0 )) || { r=failed; d=$(IFS=';'; echo "${bad[*]}"); }
  jq -n --arg r "$r" --arg d "$d" --arg t "$(now_iso)" '{result: $r, detail: $d, time: $t}' |
    write_atomic "$BACKUP_VERIFY_STATUS"
  log "backup restore test: $r${d:+ ($d)}"
  [[ $r == ok ]]
}

# --- restore ----------------------------------------------------------------------------------------

# restore_versions_match <backup installed.json> <this box's installed.json>: a database dump only loads
# into the app version that made it. Prints the differences and fails if there are any.
restore_versions_match() {
  local diff
  diff=$(jq -rn --slurpfile b "$1" --slurpfile h "$2" '
    ($b[0].apps | to_entries[]) as $e
    | select(($h[0].apps[$e.key].version // "none") != $e.value.version)
    | "\($e.key): backup \($e.value.version), this box \($h[0].apps[$e.key].version // "none")"')
  [[ -z $diff ]] && return 0
  echo "$diff"
  return 1
}

# restore_owners <dir> <owners file>: owners and modes back as backup_state listed them.
restore_owners() {
  local dir=$1 u g m p
  while IFS=' ' read -r -d '' u g m p; do
    [[ -e $dir/$p || -L $dir/$p ]] || continue
    if [[ -L $dir/$p ]]; then chown -h "$u:$g" "$dir/$p"
    else chown "$u:$g" "$dir/$p" && chmod "$m" "$dir/$p"; fi
  done < "$2"
}
