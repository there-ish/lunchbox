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

# First start: the admin account. Its password is kept only as a root-only secret on the box (as
# Collabora's is): Navidrome has no supported way to reset it, and Lunchbox needs it to add family
# members, who get ordinary accounts (DESIGN.md §3).
navidrome_first_start() {
  local dir
  dir=$(app_dir navidrome)
  [[ -f $dir/.lunchbox-installed ]] && return 0
  compose_up navidrome || return 1
  wait_for 300 navidrome_ping || { warn "navidrome didn't answer"; return 1; }
  curl -fsS -m 30 -o /dev/null -H 'Content-Type: application/json' \
    --data "$(jq -nc --arg p "$(secret navidrome-admin)" '{username: "support", password: $p}')" \
    "$NAVIDROME_URL/auth/createAdmin" || { warn "navidrome: couldn't create the admin account"; return 1; }
  touch "$dir/.lunchbox-installed"
  changed "navidrome: admin account"
}

navidrome_configure() { :; }

# navidrome_stats: "<songs> <people> <bytes>" for the Homepage tile: songs Navidrome knows about, family
# members with an account (not support's admin), and the music folder's size. Read-only.
navidrome_stats() {
  local db songs people bytes
  db=$(app_dir navidrome)/data/navidrome.db
  [[ -s $db ]] || return 1
  read -r songs people < <(NAVIDROME_DB=$db python3 -I -c '
import os, sqlite3
c = sqlite3.connect("file:%s?mode=ro" % os.environ["NAVIDROME_DB"], uri=True, timeout=10)
cols = [r[1] for r in c.execute("pragma table_info(media_file)")]
songs = c.execute("select count(*) from media_file" + (" where missing = 0" if "missing" in cols else "")).fetchone()[0]
people = c.execute("select count(*) from user where user_name != ?", ("support",)).fetchone()[0]
print(songs, people)') || return 1
  bytes=$(du -sb "$LUNCHBOX_DATA/music" 2>/dev/null | cut -f1) || return 1
  echo "$songs $people ${bytes:-0}"
}

navidrome_health() {
  navidrome_ping && compose_image_is navidrome navidrome navidrome
}

# Its database is SQLite in data/, copied from the nightly snapshot; the artwork cache isn't needed.
navidrome_backup_excludes() { echo data/cache; }

# What disable --delete-data removes from the data disk.
navidrome_data_dirs() { echo music; }

# --- family members and the admin (DESIGN.md §3) -------------------------------------------------------

_nd_token() { # signs in as the admin; prints a session token
  curl -fsS -m 30 -H 'Content-Type: application/json' \
    --data "$(jq -nc --arg p "$(secret navidrome-admin)" '{username: "support", password: $p}')" \
    "$NAVIDROME_URL/auth/login" | jq -er .token
}
_nd() { # <method> <path> <token> [json body]: Navidrome's own API
  curl -fsS -m 30 -X "$1" -H "X-ND-Authorization: Bearer $3" -H 'Content-Type: application/json' \
    ${4:+--data "$4"} "$NAVIDROME_URL/api$2"
}
_nd_user() { _nd GET /user "$1" | jq -c --arg u "$2" '[.[] | select(.userName == $u)][0] // empty'; }

# navidrome_user_add <username> <name> <email> <password> <must change>: a new account, or a removed one
# given the new password.
navidrome_user_add() {
  local token user
  token=$(_nd_token) || { warn "navidrome: couldn't sign in as the admin"; return 1; }
  user=$(_nd_user "$token" "$1")
  if [[ -z $user ]]; then
    _nd POST /user "$token" "$(jq -nc --arg u "$1" --arg n "$2" --arg e "$3" --arg p "$4" \
      '{userName: $u, name: $n, email: $e, password: $p, isAdmin: false}')" >/dev/null
  else
    _nd PUT "/user/$(jq -r .id <<<"$user")" "$token" "$(jq -c --arg n "$2" --arg e "$3" --arg p "$4" \
      '.name = $n | .email = $e | .password = $p' <<<"$user")" >/dev/null
  fi
}

# navidrome_user_remove <username>: Navidrome has no "disabled", so their password is replaced with one
# nobody knows. Their playlists stay.
navidrome_user_remove() {
  local token user
  token=$(_nd_token) || { warn "navidrome: couldn't sign in as the admin"; return 1; }
  user=$(_nd_user "$token" "$1")
  [[ -n $user ]] || return 0
  _nd PUT "/user/$(jq -r .id <<<"$user")" "$token" \
    "$(jq -c --arg p "$(random_secret 40)" '.password = $p' <<<"$user")" >/dev/null
}

# navidrome_admin_password: prints the admin's login and password (lunchbox admin-login).
navidrome_admin_password() { printf 'support %s\n' "$(secret navidrome-admin)"; }
