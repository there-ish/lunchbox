#!/bin/bash
# Spike only, run as root inside the spike VM. Tests DESIGN.md §2/§5 on a real Immich upgrade:
#   Debian's docker.io + compose run Immich's compose file; the database lives in a Btrfs subvolume;
#   v3.4.2 (Postgres 14) → v4.0.0 (Postgres 19, converted in place) → roll back with a Btrfs snapshot.
# Usage: immich-rollback.sh setup | install | seed | upgrade | rollback | report
set -euo pipefail

POOL=/srv/lunchbox/pool          # Btrfs top level on the "SSD" (vdb)
STATE=$POOL/@state               # the subvolume that gets snapshotted
SNAPS=$POOL/snapshots
DATA=/srv/lunchbox/data          # ext4 on the "HDD" (vdc)
APP=$STATE/immich
API=http://127.0.0.1:2283/api
REL=https://github.com/immich-app/immich/releases/download
LOG=/root/spike-results.txt

say() { echo "== $*" | tee -a "$LOG"; }
token() { cat /root/immich-token; }

wait_ping() {   # wait for the server to answer, up to $1 seconds
  for _ in $(seq "$1"); do
    curl -fs "$API/server/ping" >/dev/null 2>&1 && return 0; sleep 1
  done
  return 1
}
version() { curl -fs "$API/server/version" | jq -r '"\(.major).\(.minor).\(.patch)"'; }
photos() { curl -fs -H "Authorization: Bearer $(token)" "$API/server/statistics" | jq -r .photos; }
pgver() { docker exec immich_postgres psql -U postgres -tAc 'show server_version' | cut -d' ' -f1; }

compose() { (cd "$APP" && docker compose "$@"); }
up() { compose up -d immich-server database redis; }   # machine learning left off to save RAM

setup() {
  apt-get install -y -qq docker.io docker-compose btrfs-progs jq imagemagick bc >/dev/null
  say "docker $(docker version -f '{{.Server.Version}}'), compose $(docker compose version --short)"
  mkdir -p "$POOL" "$DATA"
  blkid /dev/vdb >/dev/null || mkfs.btrfs -q /dev/vdb
  blkid /dev/vdc >/dev/null || mkfs.ext4 -q /dev/vdc
  mountpoint -q "$POOL" || mount /dev/vdb "$POOL"
  mountpoint -q "$DATA" || mount /dev/vdc "$DATA"
  [[ -d $STATE ]] || btrfs subvolume create "$STATE" >/dev/null
  mkdir -p "$SNAPS" "$DATA/photos" "$DATA/dbdumps"
  say "disks ready: $(findmnt -no FSTYPE "$POOL") state, $(findmnt -no FSTYPE "$DATA") data"
}

fetch_release() {   # $1 = version: the compose file and env as Immich ships them
  curl -fsSL -o "$APP/docker-compose.yml" "$REL/$1/docker-compose.yml"
  curl -fsSL -o "$APP/.env" "$REL/$1/example.env"
  sed -i -e "s|^UPLOAD_LOCATION=.*|UPLOAD_LOCATION=$DATA/photos|" \
         -e "s|^DB_DATA_LOCATION=.*|DB_DATA_LOCATION=$APP/postgres|" \
         -e "s|^IMMICH_VERSION=.*|IMMICH_VERSION=$1|" \
         -e "s|^DB_PASSWORD=.*|DB_PASSWORD=spikeonly123|" "$APP/.env"
}

install() {
  mkdir -p "$APP/postgres"
  chattr +C "$APP/postgres"   # no copy-on-write for Postgres's files; snapshots still work
  fetch_release v3.4.2
  up
  wait_ping 600 || { say "FAIL: v3.4.2 didn't start"; exit 1; }
  say "installed Immich $(version), Postgres $(pgver)"
}

upload() {   # $1 = file
  curl -fs -H "Authorization: Bearer $(token)" -F "assetData=@$1" \
    -F "deviceAssetId=$(basename "$1")" -F deviceId=spike \
    -F fileCreatedAt=2026-12-01T00:00:00Z -F fileModifiedAt=2026-12-01T00:00:00Z \
    "$API/assets" | jq -r .status
}

seed() {
  curl -fs -H 'Content-Type: application/json' "$API/auth/admin-sign-up" \
    -d '{"email":"admin@example.invalid","password":"spikeonly","name":"Admin"}' >/dev/null
  curl -fs -H 'Content-Type: application/json' "$API/auth/login" \
    -d '{"email":"admin@example.invalid","password":"spikeonly"}' | jq -r .accessToken > /root/immich-token
  mkdir -p /root/pics
  for i in $(seq 1 20); do
    convert -size 320x240 plasma:fractal -set comment "spike $i" "/root/pics/p$i.jpg"
    upload "/root/pics/p$i.jpg" >/dev/null
  done
  sleep 5
  say "seeded: $(photos) photos"
}

upgrade() {
  local before; before=$(photos)
  say "pre-update: dump, stop, snapshot (photos=$before)"
  docker exec immich_postgres pg_dumpall -U postgres | gzip > "$DATA/dbdumps/pre-v4.sql.gz"
  compose stop
  local t0; t0=$(date +%s.%N)
  btrfs subvolume snapshot -r "$STATE" "$SNAPS/pre-v4" >/dev/null
  say "snapshot took $(echo "$(date +%s.%N) - $t0" | bc)s; dump $(du -h "$DATA/dbdumps/pre-v4.sql.gz" | cut -f1)"
  # v4: the release's compose and env, plus the Postgres image that converts an existing 14 database
  fetch_release v4.0.0
  sed -i 's|image: ghcr.io/immich-app/postgres:19-vectorchord1.5.0$|image: ghcr.io/immich-app/postgres:19-vectorchord1.5.0-upgrade|' \
    "$APP/docker-compose.yml"
  compose pull -q immich-server database redis
  t0=$(date +%s)
  up
  wait_ping 1800 || { say "FAIL: v4 didn't start"; compose logs --tail 50; exit 1; }
  sleep 10
  say "upgraded in $(( $(date +%s) - t0 ))s: Immich $(version), Postgres $(pgver), photos=$(photos) (was $before)"
  convert -size 320x240 plasma:fractal -set comment "after v4" /root/pics/after.jpg
  say "uploaded one more photo on v4: $(upload /root/pics/after.jpg); photos=$(photos)"
}

rollback() {
  say "rollback: stop, swap the snapshot back, start the old files"
  compose down
  local t0; t0=$(date +%s.%N)
  mv "$STATE" "$POOL/@state.broken-v4"
  btrfs subvolume snapshot "$SNAPS/pre-v4" "$STATE" >/dev/null
  say "swap took $(echo "$(date +%s.%N) - $t0" | bc)s"
  up
  wait_ping 600 || { say "FAIL: v3.4.2 didn't come back"; compose logs --tail 50; exit 1; }
  sleep 10
  say "after rollback: Immich $(version), Postgres $(pgver), photos=$(photos)"
  say "files on the data disk: $(find "$DATA/photos/upload" -type f -name '*.jpg' | wc -l) jpgs (the v4-era upload is on disk, not in the old database)"
}

report() { cat "$LOG"; }

"${1:?usage: $0 setup|install|seed|upgrade|rollback|report}"
