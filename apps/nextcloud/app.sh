# shellcheck shell=bash
# Lunchbox app: Nextcloud (files, calendars, contacts), with MariaDB, Redis and a cron container.
# Set up as in the guides (Build 10), by occ instead of by hand. Sourced by bin/lunchbox.

NC_ADMIN=support

occ() { docker exec -u www-data nextcloud php occ --no-interaction "$@"; }

nextcloud_env() {
  cat <<EOF
IMG_APP=$(manifest_image nextcloud app)
IMG_DB=$(manifest_image nextcloud db)
IMG_REDIS=$(manifest_image nextcloud redis)
MYSQL_ROOT_PASSWORD=$(secret nextcloud-db-root)
MYSQL_PASSWORD=$(secret nextcloud-db)
NC_ADMIN_USER=$NC_ADMIN
NC_ADMIN_PASSWORD=
DOMAIN=$LB_DOMAIN
DATA_DIR=$LUNCHBOX_DATA
TZ=$TZ
EOF
}

nextcloud_prepare() {
  local dir
  dir=$(app_dir nextcloud)
  disks_nocow "$dir/db"
  ensure_dir "$dir/html" 0755
  ensure_file "$dir/hsts.conf" 0644 <<'EOF'
<IfModule mod_headers.c>
  Header always set Strict-Transport-Security "max-age=15552000"
</IfModule>
EOF
}

nextcloud_installed() {
  occ status --output=json 2>/dev/null | jq -e '.installed == true' >/dev/null
}

# First start: Nextcloud installs itself from the environment. The admin password is passed only to
# that first start, never written down, and then the containers are started again without it
# (DESIGN.md §3: nobody keeps the admin passwords).
nextcloud_first_start() {
  local dir
  dir=$(app_dir nextcloud)
  [[ -f $dir/.lunchbox-installed ]] && return 0
  log "nextcloud: first start (installing; this takes a few minutes)"
  NC_ADMIN_PASSWORD=$(random_secret 40) compose_up nextcloud || return 1
  wait_for 900 nextcloud_installed || { warn "nextcloud didn't finish installing"; return 1; }
  compose_up nextcloud || return 1
  occ db:add-missing-indices >/dev/null
  occ maintenance:repair --include-expensive >/dev/null
  touch "$dir/.lunchbox-installed"
  changed "nextcloud: installed"
}

# _occ_set <key> <value> [type]: config:system:set, only if the value differs.
_occ_set() {
  local key=$1 val=$2 type=${3:-string} have
  have=$(occ config:system:get "$key" 2>/dev/null || true)
  [[ $have == "$val" ]] && return 0
  occ config:system:set "$key" --value="$val" --type="$type" >/dev/null && changed "nextcloud: $key = $val"
}
_occ_app_set() {
  local app=$1 key=$2 val=$3 have
  have=$(occ config:app:get "$app" "$key" 2>/dev/null || true)
  [[ $have == "$val" ]] && return 0
  occ config:app:set "$app" "$key" --value="$val" >/dev/null && changed "nextcloud: $app $key"
}

# Nextcloud's own apps, at the versions and checksums the manifest pins (the app store is turned off).
nextcloud_apps() {
  local id version url sha have tmp dir m
  dir=$(app_dir nextcloud)/html/custom_apps
  m=$(app_manifest nextcloud)
  have=$(occ app:list --output=json)
  for id in $(jq -r '.apps.nextcloud.nc_apps // {} | keys[]' "$m"); do
    version=$(jq -r --arg i "$id" '.apps.nextcloud.nc_apps[$i].version' "$m")
    if [[ $(jq -r --arg i "$id" '.enabled[$i] // empty' <<<"$have") == "$version" ]]; then continue; fi
    url=$(jq -r --arg i "$id" '.apps.nextcloud.nc_apps[$i].url' "$m")
    sha=$(jq -r --arg i "$id" '.apps.nextcloud.nc_apps[$i].sha256' "$m")
    tmp=$(mktemp -d)
    curl -fsSL --proto '=https' -o "$tmp/app.tar.gz" "$url" || { rm -rf "$tmp"; warn "couldn't download $id"; return 1; }
    [[ $(sha256sum "$tmp/app.tar.gz" | cut -d' ' -f1) == "$sha" ]] ||
      { rm -rf "$tmp"; warn "$id: the download doesn't match the manifest's checksum"; return 1; }
    tar -xzf "$tmp/app.tar.gz" -C "$tmp"
    [[ -d $tmp/$id ]] || { rm -rf "$tmp"; warn "$id: unexpected archive layout"; return 1; }
    rm -rf "${dir:?}/$id"
    mv "$tmp/$id" "$dir/$id"
    chown -R 33:33 "$dir/$id"
    rm -rf "$tmp"
    if jq -e --arg i "$id" '(.enabled[$i] // .disabled[$i]) != null' <<<"$have" >/dev/null; then
      occ upgrade >/dev/null
    fi
    occ app:enable "$id" >/dev/null || { warn "couldn't enable $id"; return 1; }
    changed "nextcloud: $id $version"
  done
}

# Settings from the guides (Build 10.3, 10.5, 11.1), applied on every run so a changed domain (at
# handover) follows through.
nextcloud_configure() {
  local hour
  occ config:system:get trusted_domains 0 2>/dev/null | grep -qxF "$LB_DOMAIN" ||
    { occ config:system:set trusted_domains 0 --value="$LB_DOMAIN" >/dev/null; changed "nextcloud: domain $LB_DOMAIN"; }
  occ config:system:get trusted_domains 1 2>/dev/null | grep -qx nextcloud ||
    { occ config:system:set trusted_domains 1 --value=nextcloud >/dev/null; changed "nextcloud: trusted nextcloud"; }
  occ config:system:get trusted_domains 2 2>/dev/null | grep -qx 127.0.0.1 ||
    { occ config:system:set trusted_domains 2 --value=127.0.0.1 >/dev/null; changed "nextcloud: trusted 127.0.0.1"; }
  _occ_set overwrite.cli.url "https://$LB_DOMAIN"
  _occ_set overwriteprotocol https
  _occ_set overwritecondaddr '^100\.'
  _occ_set skeletondirectory ''
  _occ_set templatedirectory ''
  _occ_set serverid 1 integer
  _occ_set appstoreenabled false boolean
  [[ -z $PHONE_REGION ]] || _occ_set default_phone_region "$PHONE_REGION"
  # The maintenance window starts at 02:00 local time; Nextcloud wants it as a UTC hour.
  hour=$(TZ=UTC date -d "$(TZ=$TZ date +%F) 02:00 $(TZ=$TZ date +%z)" +%-H)
  _occ_set maintenance_window_start "$hour" integer
  [[ $(occ config:app:get core backgroundjobs_mode 2>/dev/null) == cron ]] ||
    { occ background:cron >/dev/null; changed "nextcloud: background jobs by cron"; }
  if occ app:list --output=json | jq -e '.enabled.app_api' >/dev/null; then
    occ app:disable app_api >/dev/null && changed "nextcloud: app_api off"
  fi

  nextcloud_apps || return 1

  # Nextcloud Office: Collabora inside the box, its public address on the tailnet.
  _occ_app_set richdocuments wopi_url http://collabora:9980
  _occ_app_set richdocuments public_wopi_url "https://$LB_DOMAIN:9443"
  _occ_app_set richdocuments wopi_callback_url http://nextcloud
  _occ_app_set richdocuments disable_certificate_verification yes

  # A read-only token for Homepage's tile.
  _occ_app_set serverinfo token "$(secret nextcloud-serverinfo)"
}

nextcloud_health() {
  local want
  want=$(manifest_app nextcloud version) || return 1
  occ status --output=json 2>/dev/null | jq -e --arg v "$want" \
    '.installed and (.maintenance | not) and (.needsDbUpgrade | not) and .versionstring == $v' >/dev/null &&
  curl -fsS -m 10 -o /dev/null -H 'Host: 127.0.0.1' http://127.0.0.1:8080/status.php
}

# --- updates (DESIGN.md §5 "Nextcloud") -------------------------------------------------------------

# Maintenance mode while the database is dumped, so nothing changes under the dump.
nextcloud_stop() { occ maintenance:mode --on >/dev/null 2>&1 || true; }

nextcloud_dump() { # <dir>
  local dir=$1
  compose nextcloud stop app cron >/dev/null 2>&1
  docker exec -e MYSQL_PWD="$(secret nextcloud-db-root)" nextcloud-db \
    mariadb-dump -u root --single-transaction --all-databases > "$dir/nextcloud.sql.tmp" &&
    mv "$dir/nextcloud.sql.tmp" "$dir/nextcloud.sql" || return 1
  # Back on before the snapshot, so a rollback never restores a box stuck in maintenance mode.
  compose nextcloud start app >/dev/null 2>&1
  wait_for 300 nextcloud_installed && occ maintenance:mode --off >/dev/null
}

# After the new image starts (its entrypoint upgrades the code), finish the upgrade and the repairs.
nextcloud_migrate() {
  wait_for 1800 nextcloud_installed || { warn "nextcloud didn't come up after the update"; return 1; }
  occ upgrade >/dev/null || true
  occ db:add-missing-indices >/dev/null
  occ db:add-missing-columns >/dev/null
  occ db:add-missing-primary-keys >/dev/null
  occ maintenance:repair >/dev/null
  occ maintenance:mode --off >/dev/null 2>&1 || true
}

# After a rollback: files uploaded during the update are on the data disk but not in the restored
# database; a scan brings them back (Rebuild and Recovery §1).
nextcloud_after_rollback() {
  wait_for 600 nextcloud_installed || return 1
  occ maintenance:mode --off >/dev/null 2>&1 || true
  occ files:scan --all >/dev/null 2>&1 || warn "nextcloud: the file scan after the rollback failed"
}

# Items Nextcloud knows about; mustn't go down across an update.
nextcloud_count() {
  docker exec -e MYSQL_PWD="$(secret nextcloud-db-root)" nextcloud-db \
    mariadb -u root -N -B -e 'select count(*) from nextcloud.oc_filecache'
}

# --- backup and restore (DESIGN.md §8) --------------------------------------------------------------

# Nightly, while Nextcloud runs: a consistent dump of its database (the guides' command).
nextcloud_backup_dump() { # <dir>
  docker exec -e MYSQL_PWD="$(secret nextcloud-db-root)" nextcloud-db \
    mariadb-dump -u root --single-transaction --default-character-set=utf8mb4 nextcloud > "$1/nextcloud.sql.tmp" &&
    tail -c 300 "$1/nextcloud.sql.tmp" | grep -q 'Dump completed' && mv "$1/nextcloud.sql.tmp" "$1/nextcloud.sql"
}
nextcloud_backup_excludes() { echo db; }

_nc_db_ready() { docker exec -e MYSQL_PWD="$(secret nextcloud-db-root)" nextcloud-db mariadb -u root -e 'select 1' nextcloud; }

# nextcloud_restore_db <dumps dir>: a new, empty database loaded from the dump. Only the database
# container runs; the rest starts afterwards.
nextcloud_restore_db() {
  local dir
  dir=$(app_dir nextcloud)
  [[ -s $1/nextcloud.sql ]] || { warn "nextcloud: no database dump in the backup"; return 1; }
  rm -rf "$dir/db"
  disks_nocow "$dir/db"
  # Pulled first, with retries: on a fresh box (a restore, an import) nothing is downloaded yet.
  compose_pull nextcloud || { warn "nextcloud: couldn't download its images"; return 1; }
  compose nextcloud up -d db >/dev/null || { warn "nextcloud: its database container didn't start"; return 1; }
  wait_for 300 _nc_db_ready || { warn "nextcloud: the new database didn't start"; return 1; }
  docker exec -i -e MYSQL_PWD="$(secret nextcloud-db-root)" nextcloud-db mariadb -u root nextcloud < "$1/nextcloud.sql"
}

# After a restore: the files on the data disk and the database agree again (Rebuild and Recovery §5).
nextcloud_after_restore() {
  chown -R 33:33 "$LUNCHBOX_DATA/files"
  wait_for 900 nextcloud_installed || return 1
  occ maintenance:mode --off >/dev/null 2>&1 || true
  occ maintenance:data-fingerprint >/dev/null 2>&1 || true
  occ files:scan --all >/dev/null 2>&1 || warn "nextcloud: the file scan after the restore failed"
}

# --- family members and the admin (DESIGN.md §3) -------------------------------------------------------

# _occ_pw <password> <occ args…>: occ with OC_PASS set, so the password is never on a command line.
_occ_pw() {
  local pw=$1
  shift
  OC_PASS=$pw docker exec -e OC_PASS -u www-data nextcloud php occ --no-interaction "$@"
}

# nextcloud_admin_password: a one-off password for the admin account (lunchbox admin-login).
nextcloud_admin_password() {
  local pw
  pw=$(random_secret 24)
  _occ_pw "$pw" user:resetpassword --password-from-env "$NC_ADMIN" >/dev/null ||
    { warn "nextcloud: couldn't reset the admin password"; return 1; }
  printf '%s %s\n' "$NC_ADMIN" "$pw"
}

# nextcloud_user_add <username> <name> <email> <password> <must change: 0|1>: a new account, or a
# disabled one turned back on with the new password. (Nextcloud can't force a change at first sign-in;
# the handover sheet asks them to.)
nextcloud_user_add() {
  local u=$1 name=$2 email=$3 pw=$4
  if occ user:info "$u" >/dev/null 2>&1; then
    occ user:enable "$u" >/dev/null || return 1
    _occ_pw "$pw" user:resetpassword --password-from-env "$u" >/dev/null || return 1
  else
    _occ_pw "$pw" user:add --password-from-env --display-name "$name" "$u" >/dev/null || return 1
  fi
  occ user:setting "$u" settings email "$email" >/dev/null
}

# nextcloud_user_remove <username>: disabled, so they can't sign in; their files stay.
nextcloud_user_remove() {
  occ user:info "$1" >/dev/null 2>&1 || return 0
  occ user:disable "$1" >/dev/null
}
