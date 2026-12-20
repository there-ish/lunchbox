# shellcheck shell=bash
# Lunchbox extra: Jellyfin (films, TV and home videos), as in the guides (Optional Extras D). Films go
# in the data disk's media/ folder; Jellyfin only reads it. Also on the home network at port 8096, for
# TVs. Sourced by bin/lunchbox.

# shellcheck disable=SC2034  # read by ts_serve
JELLYFIN_SERVE=8447:8096    # tailnet HTTPS port : local port
JELLYFIN_URL=http://127.0.0.1:8096
JELLYFIN_AUTH='MediaBrowser Client="Lunchbox", Device="lunchbox", DeviceId="lunchbox", Version="1"'
JELLYFIN_LIBRARIES=("Movies:movies:Movies" "TV:tvshows:TV" "Home videos:homevideos:Home videos")

jellyfin_env() {
  cat <<EOF
IMG_JELLYFIN=$(manifest_image jellyfin jellyfin)
DATA_DIR=$LUNCHBOX_DATA
TZ=$TZ
EOF
}

jellyfin_prepare() {
  local dir d
  dir=$(app_dir jellyfin)
  ensure_dir "$dir/config" 0755
  ensure_dir "$dir/cache" 0755
  for d in media media/Movies media/TV "media/Home videos" media/_incoming media/_incoming/1-convert media/_incoming/2-done; do
    ensure_dir_owned "$LUNCHBOX_DATA/$d" 0755 root:root
  done
  if [[ -e /dev/dri/renderD128 ]]; then
    ensure_file "$dir/compose.override.yml" 0644 < "$LUNCHBOX_HOME/apps/jellyfin/compose/quicksync.yml"
  elif [[ -f $dir/compose.override.yml ]]; then
    rm -f "$dir/compose.override.yml"; changed "jellyfin: no iGPU, Quick Sync removed"
  fi
}

jellyfin_ready() { [[ $(curl -fsS -m 5 "$JELLYFIN_URL/health" 2>/dev/null) == Healthy ]]; }

_jf() { # <method> <path> [token] [json body]
  curl -fsS -m 60 -X "$1" -H "Authorization: $JELLYFIN_AUTH${3:+, Token=\"$3\"}" \
    -H 'Content-Type: application/json' ${4:+--data "$4"} "$JELLYFIN_URL$2"
}

# First start: Jellyfin's set-up wizard, done through its API: language and country, the admin account
# (its password kept only as a root-only secret on the box, as Collabora's is: Jellyfin has no supported
# way to reset it, and Lunchbox needs it to add family members, DESIGN.md §3), the three libraries of the
# guides, and Quick Sync when there's an iGPU (guides D3).
jellyfin_first_start() {
  local dir pw token lib name type folder enc
  dir=$(app_dir jellyfin)
  [[ -f $dir/.lunchbox-installed ]] && return 0
  compose_up jellyfin || return 1
  wait_for 300 jellyfin_ready || { warn "jellyfin didn't answer"; return 1; }
  if [[ $(_jf GET /System/Info/Public | jq -r .StartupWizardCompleted) != true ]]; then
    pw=$(secret jellyfin-admin)
    if ! _jf POST /Startup/Configuration "" "$(jq -nc --arg c "${PHONE_REGION:-US}" \
           '{UICulture: "en-US", MetadataCountryCode: $c, PreferredMetadataLanguage: "en"}')" >/dev/null ||
       ! _jf GET /Startup/User >/dev/null ||
       ! _jf POST /Startup/User "" "$(jq -nc --arg p "$pw" '{Name: "support", Password: $p}')" >/dev/null ||
       ! _jf POST /Startup/RemoteAccess "" '{"EnableRemoteAccess": true, "EnableAutomaticPortMapping": false}' >/dev/null ||
       ! _jf POST /Startup/Complete >/dev/null; then
      warn "jellyfin: the set-up wizard failed"; return 1
    fi
    token=$(_jf POST /Users/AuthenticateByName "" "$(jq -nc --arg p "$pw" '{Username: "support", Pw: $p}')" |
            jq -er .AccessToken) || { warn "jellyfin: couldn't sign in as the admin"; return 1; }
    for lib in "${JELLYFIN_LIBRARIES[@]}"; do
      IFS=: read -r name type folder <<<"$lib"
      _jf POST "/Library/VirtualFolders?name=$(jq -rn --arg s "$name" '$s|@uri')&collectionType=$type&refreshLibrary=false" \
        "$token" "$(jq -nc --arg p "/media/$folder" '{LibraryOptions: {PathInfos: [{Path: $p}]}}')" >/dev/null ||
        { warn "jellyfin: couldn't add the $name library"; return 1; }
    done
    if [[ -e /dev/dri/renderD128 ]]; then
      enc=$(_jf GET /System/Configuration/encoding "$token" | jq '.HardwareAccelerationType = "qsv"
        | .EnableHardwareEncoding = true | .HardwareDecodingCodecs = ["h264", "hevc", "mpeg2video", "vc1"]')
      _jf POST /System/Configuration/encoding "$token" "$enc" >/dev/null || warn "jellyfin: couldn't turn on Quick Sync"
    fi
    _jf POST /Sessions/Logout "$token" >/dev/null || true
  fi
  touch "$dir/.lunchbox-installed"
  changed "jellyfin: admin account and libraries"
}

jellyfin_configure() { :; }

jellyfin_health() {
  local want have
  want=$(manifest_app jellyfin version) || return 1
  jellyfin_ready || return 1
  have=$(_jf GET /System/Info/Public | jq -r .Version)
  [[ $have == "$want" || $have == "$want".* ]]
}

# Its database is SQLite in config/, copied from the nightly snapshot; the cache rebuilds itself.
jellyfin_backup_excludes() { echo cache; }

# The address TVs use on the home network.
jellyfin_lan_url() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -nE 's/.* src ([0-9.]+).*/\1/p')
  echo "http://${ip:-<box address>}:8096"
}

# What disable --delete-data removes from the data disk.
jellyfin_data_dirs() { echo media; }

# --- family members and the admin (DESIGN.md §3) -------------------------------------------------------

_jf_token() {
  _jf POST /Users/AuthenticateByName "" "$(jq -nc --arg p "$(secret jellyfin-admin)" '{Username: "support", Pw: $p}')" |
    jq -er .AccessToken
}
_jf_user_id() { _jf GET /Users "$1" | jq -r --arg u "$2" '[.[] | select(.Name == $u)][0].Id // empty'; }

# jellyfin_user_add <username> <name> <email> <password> <must change>: a new account, or a disabled one
# turned back on with the new password.
jellyfin_user_add() {
  local token id policy rc=0
  token=$(_jf_token) || { warn "jellyfin: couldn't sign in as the admin"; return 1; }
  id=$(_jf_user_id "$token" "$1")
  if [[ -z $id ]]; then
    _jf POST /Users/New "$token" "$(jq -nc --arg u "$1" --arg p "$4" '{Name: $u, Password: $p}')" >/dev/null || rc=1
  else
    policy=$(_jf GET "/Users/$id" "$token" | jq -c '.Policy | .IsDisabled = false') &&
      _jf POST "/Users/$id/Policy" "$token" "$policy" >/dev/null &&
      _jf POST "/Users/$id/Password" "$token" "$(jq -nc --arg p "$4" '{NewPw: $p}')" >/dev/null || rc=1
  fi
  _jf POST /Sessions/Logout "$token" >/dev/null || true
  return $rc
}

# jellyfin_user_remove <username>: disabled, so they can't sign in.
jellyfin_user_remove() {
  local token id policy rc=0
  token=$(_jf_token) || { warn "jellyfin: couldn't sign in as the admin"; return 1; }
  id=$(_jf_user_id "$token" "$1")
  if [[ -n $id ]]; then
    policy=$(_jf GET "/Users/$id" "$token" | jq -c '.Policy | .IsDisabled = true') &&
      _jf POST "/Users/$id/Policy" "$token" "$policy" >/dev/null || rc=1
  fi
  _jf POST /Sessions/Logout "$token" >/dev/null || true
  return $rc
}

# jellyfin_admin_password: prints the admin's login and password (lunchbox admin-login).
jellyfin_admin_password() { printf 'support %s\n' "$(secret jellyfin-admin)"; }
