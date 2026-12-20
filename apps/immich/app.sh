# shellcheck shell=bash
# Lunchbox app: Immich (photos). Set up as in the guides (Build 9.4), through Immich's API instead of by
# hand. Sourced by bin/lunchbox.

IMMICH_API=http://127.0.0.1:2283/api

# The Postgres image: the manifest's, unless the database on disk is an older major version and the
# manifest names a "postgres-upgrade" image that converts it in place (Immich v4's pg14 → pg19 path).
# Once converted, the next render goes back to the plain image, so every box ends up the same.
immich_pg_image() {
  local img up want pg
  img=$(manifest_image immich postgres) || return 1
  up=$(manifest_image immich postgres-upgrade 2>/dev/null) || { echo "$img"; return; }
  # Immich's Postgres 19 images keep the cluster in postgres/19/; older ones in postgres/ itself. The
  # upgrade image converts the old layout into postgres/19/ and keeps the old one as postgres/14.bak/.
  pg=$(app_dir immich)/postgres
  want=$(sed -nE 's|.*/postgres:([0-9]+)-.*|\1|p' <<<"$img")
  if [[ -n $want && ! -f $pg/$want/PG_VERSION && -f $pg/PG_VERSION ]]; then echo "$up"; else echo "$img"; fi
}

immich_env() {
  cat <<EOF
IMG_SERVER=$(manifest_image immich server)
IMG_ML=$(manifest_image immich ml)
IMG_REDIS=$(manifest_image immich redis)
IMG_POSTGRES=$(immich_pg_image)
UPLOAD_LOCATION=$LUNCHBOX_DATA/photos
DB_DATA_LOCATION=./postgres
TZ=$TZ
DB_PASSWORD=$(secret immich-db)
DB_USERNAME=postgres
DB_DATABASE_NAME=immich
EOF
}

immich_prepare() {
  local dir
  dir=$(app_dir immich)
  disks_nocow "$dir/postgres"
  # Quick Sync video transcoding when the box has an Intel iGPU. Hardware-specific, so it isn't part of
  # the fingerprint (lunchbox status --fingerprint).
  if [[ -e /dev/dri/renderD128 ]]; then
    ensure_file "$dir/compose.override.yml" 0644 < "$LUNCHBOX_HOME/apps/immich/compose/quicksync.yml"
  elif [[ -f $dir/compose.override.yml ]]; then
    rm -f "$dir/compose.override.yml"; changed "immich: no iGPU, Quick Sync removed"
  fi
}

_immich_json() { # <method> <path> [token] [body]
  curl -fsS -m 30 -X "$1" -H 'Content-Type: application/json' ${3:+-H "Authorization: Bearer $3"} \
    ${4:+--data "$4"} "$IMMICH_API$2"
}

immich_ping() { [[ $(curl -fsS -m 5 "$IMMICH_API/server/ping" 2>/dev/null | jq -r .res) == pong ]]; }

# First start: create the admin account (a password nobody keeps, DESIGN.md §3), a read-only API key
# for Homepage and the health checks, and the settings the guides set by hand.
immich_first_start() {
  local dir email pw token key cfg accel=disabled
  dir=$(app_dir immich)
  [[ -f $dir/.lunchbox-installed ]] && return 0
  compose_up immich || return 1
  wait_for 600 immich_ping || { warn "immich didn't answer"; return 1; }
  if [[ $(_immich_json GET /server/config | jq -r .isInitialized) != true ]]; then
    email="support@${BOX_ID:-lunchbox}.invalid"
    pw=$(random_secret 40)
    _immich_json POST /auth/admin-sign-up "" \
      "$(jq -nc --arg e "$email" --arg p "$pw" '{email: $e, password: $p, name: "Support"}')" >/dev/null ||
      { warn "immich: couldn't create the admin account"; return 1; }
    token=$(_immich_json POST /auth/login "" \
      "$(jq -nc --arg e "$email" --arg p "$pw" '{email: $e, password: $p}')" | jq -r .accessToken)
    key=$(_immich_json POST /api-keys "$token" '{"name": "lunchbox", "permissions": ["server.statistics"]}' |
          jq -r .secret)
    [[ -n $key && $key != null ]] || { warn "immich: couldn't create the API key"; return 1; }
    secret_set immich-api-key <<<"$key"

    [[ -e /dev/dri/renderD128 ]] && accel=qsv
    cfg=$(_immich_json GET /system-config "$token" | jq --arg accel "$accel" '
      .storageTemplate.enabled = true
      | .storageTemplate.template = "{{y}}/{{MM}}/{{filename}}"
      | .newVersionCheck.enabled = false
      | .ffmpeg.accel = $accel')
    _immich_json PUT /system-config "$token" "$cfg" >/dev/null || { warn "immich: couldn't save settings"; return 1; }
    _immich_json POST /system-metadata/admin-onboarding "$token" '{"isOnboarded": true}' >/dev/null || true
    _immich_json POST /auth/logout "$token" >/dev/null || true
  fi
  touch "$dir/.lunchbox-installed"
  changed "immich: admin account, API key and settings"
}

immich_configure() { :; }

immich_health() {
  local want have
  want=$(manifest_app immich version) || return 1
  immich_ping || return 1
  have=$(curl -fsS -m 5 "$IMMICH_API/server/version" | jq -r '"v\(.major).\(.minor).\(.patch)"')
  [[ $have == "$want" ]]
}

# --- updates (DESIGN.md §5 "Immich, carefully") -----------------------------------------------------

immich_dump() { # <dir>
  local dir=$1
  compose immich stop immich-server immich-machine-learning >/dev/null 2>&1
  docker exec immich_postgres pg_dumpall -U postgres --clean --if-exists | gzip > "$dir/immich.sql.gz.tmp" &&
    [[ $(gzip -dc "$dir/immich.sql.gz.tmp" | head -c 100 | wc -c) -gt 0 ]] &&
    mv "$dir/immich.sql.gz.tmp" "$dir/immich.sql.gz"
}

# Immich migrates its database when the server starts; with a big library that takes a while. A
# migration error in the server's log fails the update at once instead of waiting out the time limit.
# If the database was converted by the upgrade image, switch to the plain one.
immich_migrate() {
  local limit start=$SECONDS m
  m=$(app_manifest immich)
  limit=$(( $(jq -r '.apps.immich.migrate_timeout_min // 30' "$m") * 60 ))
  until immich_ping; do
    if docker logs --since 10m immich_server 2>&1 | grep -qiE 'migration(s)? failed|error running migration'; then
      warn "immich: a database migration failed"; return 1
    fi
    (( SECONDS - start < limit )) || { warn "immich didn't come up within $((limit / 60)) min"; return 1; }
    sleep 5
  done
  if [[ $(grep '^IMG_POSTGRES=' "$(app_dir immich)/.env" | cut -d= -f2-) != "$(immich_pg_image)" ]]; then
    log "immich: database converted; switching to the plain Postgres image"
    compose_render immich "$(immich_env)" && compose_up immich && compose_wait immich 600 &&
      wait_for 600 immich_ping || return 1
  fi
}

# Photos and videos Immich knows about; mustn't go down across an update.
immich_count() {
  curl -fsS -m 30 -H "x-api-key: $(cat "$LUNCHBOX_ETC/secrets/immich-api-key")" "$IMMICH_API/server/statistics" |
    jq -er '.photos + .videos'
}

# --- backup and restore (DESIGN.md §8) --------------------------------------------------------------

# Nightly, while Immich runs (as Immich's own backups do).
immich_backup_dump() { # <dir>
  docker exec immich_postgres pg_dumpall -U postgres --clean --if-exists | gzip > "$1/immich.sql.gz.tmp" &&
    [[ $(gzip -dc "$1/immich.sql.gz.tmp" | head -c 100 | wc -c) -gt 0 ]] &&
    mv "$1/immich.sql.gz.tmp" "$1/immich.sql.gz"
}
immich_backup_excludes() { echo postgres cache; }

_immich_db_ready() { docker exec immich_postgres pg_isready -U postgres -d postgres; }

# immich_restore_db <dumps dir>: a new, empty database loaded from the dump, as Immich's restore
# instructions do, before the server first starts.
immich_restore_db() {
  local dir
  dir=$(app_dir immich)
  [[ -s $1/immich.sql.gz ]] || { warn "immich: no database dump in the backup"; return 1; }
  rm -rf "$dir/postgres"
  disks_nocow "$dir/postgres"
  compose immich up -d database >/dev/null 2>&1 || return 1
  # pg_isready answers during the image's first-start set-up too; wait for that to finish.
  if ! wait_for 300 _immich_db_ready || ! sleep 10 || ! wait_for 120 _immich_db_ready; then
    warn "immich: the new database didn't start"; return 1
  fi
  gzip -dc "$1/immich.sql.gz" |
    sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" |
    docker exec -i immich_postgres psql -q -U postgres -d postgres >/dev/null
}
