# shellcheck shell=bash
# Lunchbox extra: Navidrome (music), as in the guides (Optional Extras A). Songs go in the data disk's
# music/ folder; Navidrome only reads it. Sourced by bin/lunchbox.

# shellcheck disable=SC2034  # read by ts_serve
NAVIDROME_SERVE=8444:4533   # tailnet HTTPS port : local port
NAVIDROME_URL=http://127.0.0.1:4533

navidrome_env() {
  cat <<EOF
IMG_NAVIDROME=$(manifest_image navidrome navidrome)
DATA_DIR=$LUNCHBOX_DATA
TZ=$TZ
EOF
}

navidrome_prepare() {
  ensure_dir "$(app_dir navidrome)/data" 0755
  ensure_dir_owned "$LUNCHBOX_DATA/music" 0755 root:root
}

navidrome_ping() { curl -fsS -m 5 -o /dev/null "$NAVIDROME_URL/ping"; }

# First start: the admin account, with a password nobody keeps (DESIGN.md §3). Family members get
# ordinary accounts.
navidrome_first_start() {
  local dir
  dir=$(app_dir navidrome)
  [[ -f $dir/.lunchbox-installed ]] && return 0
  compose_up navidrome || return 1
  wait_for 300 navidrome_ping || { warn "navidrome didn't answer"; return 1; }
  curl -fsS -m 30 -o /dev/null -H 'Content-Type: application/json' \
    --data "$(jq -nc --arg p "$(random_secret 40)" '{username: "support", password: $p}')" \
    "$NAVIDROME_URL/auth/createAdmin" || { warn "navidrome: couldn't create the admin account"; return 1; }
  touch "$dir/.lunchbox-installed"
  changed "navidrome: admin account"
}

navidrome_configure() { :; }

navidrome_health() {
  navidrome_ping && compose_image_is navidrome navidrome navidrome
}

# Its database is SQLite in data/, copied from the nightly snapshot; the artwork cache isn't needed.
navidrome_backup_excludes() { echo data/cache; }

# What disable --delete-data removes from the data disk.
navidrome_data_dirs() { echo music; }
