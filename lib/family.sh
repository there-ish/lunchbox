# shellcheck shell=bash
# Lunchbox: family members (DESIGN.md §3, "Accounts and handover"). Each one gets an ordinary account in
# every enabled app that has accounts (Immich, Nextcloud, and the extras); nobody in the family is ever
# an admin. Removing someone stops them signing in everywhere and keeps their photos and files.
# The list is kept in $LUNCHBOX_ETC/family.json (root only): username, name, email, when added and
# removed. Passwords are never written down.

[[ -n ${_LUNCHBOX_FAMILY:-} ]] && return 0
_LUNCHBOX_FAMILY=1
for _f in common config; do
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/$_f.sh"
done
unset _f

FAMILY_RESERVED=(support admin root lunchbox administrator guest)

family_file() { echo "$LUNCHBOX_ETC/family.json"; }
family_json() { cat "$(family_file)" 2>/dev/null || echo '{"members": []}'; }

# Usernames: what they sign in to Nextcloud and the extras with, and Immich's folder name for them.
family_username_ok() {
  [[ $1 =~ ^[a-z][a-z0-9._-]{0,31}$ ]] || return 1
  [[ " ${FAMILY_RESERVED[*]} " != *" $1 "* ]]
}
family_email_ok() { [[ $1 =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; }
family_name_ok() { [[ -n $1 && ${#1} -le 64 && $1 != *[$'\n\t"\\']* ]]; }
# At least 10 characters: Nextcloud's own minimum, and the guides' advice.
family_password_ok() { (( ${#1} >= 10 )); }

# family_username_for <name>: a username from a first name ("Ana María" -> ana), for the prompts.
family_username_for() {
  local u
  u=$(iconv -f utf-8 -t ascii//TRANSLIT <<<"${1%% *}" 2>/dev/null || echo "${1%% *}")
  u=$(tr '[:upper:]' '[:lower:]' <<<"$u" | tr -cd 'a-z0-9._-')
  [[ $u =~ ^[a-z] ]] || u=m$u
  echo "${u:0:32}"
}

# The apps a family member gets an account in: the enabled ones that have accounts.
family_apps() {
  local app
  for app in $(enabled_apps); do
    declare -F "${app}_user_add" >/dev/null && echo "$app"
  done
}

family_member() { family_json | jq -c --arg u "$1" '.members[] | select(.username == $u)'; }
family_active() { family_json | jq -r '.members[] | select(.removed == null) | .username'; }

_family_save() { # < new JSON
  ensure_dir "$LUNCHBOX_ETC" 0755
  write_atomic "$(family_file)" 0600
}

# family_add <username> <name> <email> <password> [must change: 0|1]: the accounts, in every app. Prints
# the apps it failed in, if any, and returns 1 then (the ones that worked are kept; run it again).
family_add() {
  local u=$1 name=$2 email=$3 pw=$4 change=${5:-0} app failed=() other
  family_username_ok "$u" || { warn "username: a-z first, then a-z, 0-9, . _ or -, and not ${FAMILY_RESERVED[*]}"; return 1; }
  family_name_ok "$name" || { warn "name: up to 64 characters, no quotes or backslashes"; return 1; }
  family_email_ok "$email" || { warn "that doesn't look like an email address"; return 1; }
  family_password_ok "$pw" || { warn "the password needs at least 10 characters"; return 1; }
  other=$(family_json | jq -r --arg u "$u" --arg e "$email" '.members[] | select(.username != $u and .email == $e) | .username')
  [[ -z $other ]] || { warn "$email is already $other's email"; return 1; }
  for app in $(family_apps); do
    if "${app}_user_add" "$u" "$name" "$email" "$pw" "$change"; then log "$app: $u can sign in"
    else failed+=("$app"); warn "$app: couldn't set up $u's account"; fi
  done
  family_json | jq --arg u "$u" --arg n "$name" --arg e "$email" --arg t "$(now_iso)" '
    .members = ([.members[] | select(.username != $u)] + [{username: $u, name: $n, email: $e, added: $t, removed: null}])' |
    _family_save
  (( ${#failed[@]} == 0 )) || { echo "${failed[*]}"; return 1; }
}

# family_remove <username>: they can't sign in to any app any more; everything of theirs stays.
family_remove() {
  local u=$1 m app failed=()
  m=$(family_member "$u")
  [[ -n $m ]] || { warn "$u isn't a family member on this box"; return 1; }
  for app in $(family_apps); do
    if "${app}_user_remove" "$u" "$(jq -r .email <<<"$m")"; then log "$app: $u can't sign in any more"
    else failed+=("$app"); warn "$app: couldn't remove $u's access"; fi
  done
  (( ${#failed[@]} == 0 )) || { echo "${failed[*]}"; return 1; }
  family_json | jq --arg u "$u" --arg t "$(now_iso)" '.members |= map(if .username == $u then .removed = $t else . end)' |
    _family_save
}

family_list() {
  family_json | jq -r '.members[] | "\(.username)\t\(.name)\t\(.email)\t\(if .removed then "removed \(.removed[:10])" else "added \(.added[:10])" end)"'
}
