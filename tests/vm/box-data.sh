#!/bin/bash
# Runs inside a test VM as root: puts test data on an installed box, and checks it's all still there.
#   box-data.sh seed     a family user in Immich with 20 photos, one in Nextcloud with 5 files
#   box-data.sh verify   every photo and file is still there, byte for byte
# Test-only passwords; the VM is thrown away afterwards.
set -euo pipefail
API=http://127.0.0.1:2283/api
NC=http://127.0.0.1:8080
DIR=/root/test-data
PW=family-test-only-1
mkdir -p "$DIR"

json() { curl -fsS -m 60 -H 'Content-Type: application/json' "$@"; }

immich_admin_token() {
  local pw out email
  # The admin's password is kept by nobody; reset it, as `lunchbox support-login` will.
  # It asks two questions on a terminal: a new password (blank: make one) and whether to log others out.
  out=$( (sleep 3; printf '\r'; sleep 2; printf 'n\r'; sleep 5) |
         timeout 60 script -qec "docker exec -it immich_server immich-admin reset-admin-password" /dev/null 2>&1 |
         tr -d '\r' | sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g')
  pw=$(grep -A1 'password has been updated to' <<<"$out" | tail -1 | tr -d '[:space:]')
  email=$(sed -n 's/^- Email=//p' <<<"$out" | tr -d '[:space:]')
  [[ -n $pw && -n $email ]] || { echo "couldn't reset the Immich admin password: $out" >&2; return 1; }
  json "$API/auth/login" -d "$(jq -nc --arg e "$email" --arg p "$pw" '{email: $e, password: $p}')" | jq -er .accessToken
}

family_token() {
  json "$API/auth/login" -d "{\"email\": \"family@test.invalid\", \"password\": \"$PW\"}" | jq -er .accessToken
}

seed() {
  local admin tok i f id
  admin=$(immich_admin_token)
  json -H "Authorization: Bearer $admin" "$API/admin/users" \
    -d "{\"email\": \"family@test.invalid\", \"password\": \"$PW\", \"name\": \"Family\", \"storageLabel\": \"family\"}" >/dev/null
  tok=$(family_token)
  command -v convert >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q imagemagick >/dev/null
  : > "$DIR/photos"
  for i in $(seq 1 20); do
    f=$DIR/p$i.jpg
    convert -size 320x240 plasma:fractal -set comment "lunchbox test $i" "$f"
    id=$(curl -fsS -m 60 -H "Authorization: Bearer $tok" -F "assetData=@$f" -F "deviceAssetId=p$i" \
           -F deviceId=lunchbox-test -F fileCreatedAt=2026-12-01T00:00:00Z \
           -F fileModifiedAt=2026-12-01T00:00:00Z "$API/assets" | jq -er .id)
    echo "$id $(sha256sum "$f" | cut -d' ' -f1)" >> "$DIR/photos"
  done

  docker exec -e OC_PASS="$PW" -u www-data nextcloud php occ user:add --password-from-env family >/dev/null
  : > "$DIR/files"
  for i in $(seq 1 5); do
    f=$DIR/doc$i.txt
    head -c 4096 /dev/urandom | base64 > "$f"
    curl -fsS -m 60 -u "family:$PW" -H 'Host: 127.0.0.1' -T "$f" "$NC/remote.php/dav/files/family/doc$i.txt"
    echo "doc$i.txt $(sha256sum "$f" | cut -d' ' -f1)" >> "$DIR/files"
  done
  echo "seeded: $(wc -l < "$DIR/photos") photos, $(wc -l < "$DIR/files") files"
}

verify() {
  local tok id sum name bad=0 n=0
  tok=$(family_token)
  while read -r id sum; do
    if [[ $(curl -fsS -m 60 -H "Authorization: Bearer $tok" "$API/assets/$id/original" | sha256sum | cut -d' ' -f1) != "$sum" ]]; then
      echo "photo $id missing or changed"; bad=1
    fi
    n=$((n + 1))
  done < "$DIR/photos"
  while read -r name sum; do
    if [[ $(curl -fsS -m 60 -u "family:$PW" -H 'Host: 127.0.0.1' "$NC/remote.php/dav/files/family/$name" | sha256sum | cut -d' ' -f1) != "$sum" ]]; then
      echo "file $name missing or changed"; bad=1
    fi
    n=$((n + 1))
  done < "$DIR/files"
  (( bad == 0 )) && echo "all $n photos and files intact"
  return $bad
}

case ${1:-} in
  seed) seed ;;
  verify) verify ;;
  *) echo "usage: $0 seed | verify"; exit 2 ;;
esac
