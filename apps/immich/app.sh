# shellcheck shell=bash
# Lunchbox app: Immich (photos). Set up as in the guides (Build 9.4), through Immich's API instead of by
# hand. Sourced by bin/lunchbox.

IMMICH_API=http://127.0.0.1:2283/api

immich_env() {
  cat <<EOF
IMG_SERVER=$(manifest_image immich server)
IMG_ML=$(manifest_image immich ml)
IMG_REDIS=$(manifest_image immich redis)
IMG_POSTGRES=$(manifest_image immich postgres)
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
