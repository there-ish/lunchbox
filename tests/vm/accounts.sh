#!/bin/bash
# Runs inside a test VM as root: can this login sign in to this app? For the support and handover tests.
#   accounts.sh login <immich|nextcloud|navidrome|jellyfin|collabora> <login> <password>
#   accounts.sh immich-user <email>        the account as Immich's admin API shows it (JSON), deleted too
# The password comes as an argument here: test-only passwords, on a VM that's thrown away.
set -euo pipefail

json() { curl -fsS -m 30 -H 'Content-Type: application/json' "$@"; }

login() {
  local app=$1 u=$2 pw=$3
  case $app in
    immich)
      json http://127.0.0.1:2283/api/auth/login -d "$(jq -nc --arg e "$u" --arg p "$pw" '{email: $e, password: $p}')" |
        jq -e '.accessToken | length > 0' >/dev/null ;;
    nextcloud)
      [[ $(curl -s -m 30 -o /dev/null -w '%{http_code}' -u "$u:$pw" -H 'Host: 127.0.0.1' -H 'OCS-APIRequest: true' \
            http://127.0.0.1:8080/ocs/v1.php/cloud/user) == 200 ]] ;;
    navidrome)
      json http://127.0.0.1:4533/auth/login -d "$(jq -nc --arg u "$u" --arg p "$pw" '{username: $u, password: $p}')" |
        jq -e '.token | length > 0' >/dev/null ;;
    jellyfin)
      json -H 'Authorization: MediaBrowser Client="test", Device="test", DeviceId="test", Version="1"' \
        http://127.0.0.1:8096/Users/AuthenticateByName -d "$(jq -nc --arg u "$u" --arg p "$pw" '{Username: $u, Pw: $p}')" |
        jq -e '.AccessToken | length > 0' >/dev/null ;;
    collabora)
      [[ $(curl -s -m 30 -o /dev/null -w '%{http_code}' -u "$u:$pw" \
            http://127.0.0.1:9980/browser/dist/admin/admin.html) == 200 ]] ;;
    *) echo "unknown app $app" >&2; return 2 ;;
  esac
}

# The Immich admin's view of an account, through a one-off admin login (as lunchbox admin-login makes).
immich_user() {
  local out email pw token
  out=$(lunchbox admin-login immich 2>/dev/null)
  email=$(sed -n 's/^immich admin login: //p' <<<"$out") pw=$(sed -n 's/^Password: //p' <<<"$out")
  token=$(json http://127.0.0.1:2283/api/auth/login -d "$(jq -nc --arg e "$email" --arg p "$pw" '{email: $e, password: $p}')" | jq -r .accessToken)
  json -H "Authorization: Bearer $token" "http://127.0.0.1:2283/api/admin/users?withDeleted=true" |
    jq -c --arg e "$1" '.[] | select(.email == $e)'
}

case ${1:-} in
  login) shift; login "$@" ;;
  immich-user) immich_user "$2" ;;
  *) sed -n '2,5p' "$0"; exit 2 ;;
esac
