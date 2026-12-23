#!/bin/bash
# Runs inside a throwaway test VM as root: builds a server the way the Family Cloud guides do, on the data
# disk /dev/vdc, for `tests/vm/run.sh import`. The apps run as the guides' container did (Nextcloud with
# MariaDB and Redis in /opt/nextcloud, Immich in /opt/immich, Navidrome in /opt/navidrome), with the HDD's
# folders bind-mounted in, then box-data.sh seeds test data. Afterwards it leaves what a guides server
# leaves on its HDD: the nightly Nextcloud dump, Immich's own database backup, a vzdump of CT 100, and
# owners shifted as an unprivileged container's are.
#
# Images come from the environment (the test release's manifest): NC_APP NC_DB NC_REDIS IM_SERVER IM_PG
# IM_REDIS ND. Test-only passwords; the VM is thrown away afterwards.
set -euo pipefail
: "${NC_APP:?}" "${NC_DB:?}" "${NC_REDIS:?}" "${IM_SERVER:?}" "${IM_PG:?}" "${IM_REDIS:?}" "${ND:?}"
D=/mnt/data
PW=guides-test-only-1
API=http://127.0.0.1:2283/api

# up: docker compose up, with the pulls retried (registries rate-limit now and then).
up() {
  local i
  for i in 1 2 3 4 5; do docker compose pull -q && break; sleep $((i * 20)); done
  docker compose up -d
}

wait_for() { # <seconds> <command…>
  local end=$((SECONDS + $1))
  shift
  until "$@" >/dev/null 2>&1; do (( SECONDS < end )) || return 1; sleep 3; done
}

echo "== packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null
apt-get install -y -q docker.io docker-compose zstd curl jq imagemagick >/dev/null

echo "== the HDD, partitioned as Proxmox's disk tool does it (GPT, one ext4 partition)"
printf 'label: gpt\n,,L\n' | sfdisk -q /dev/vdc
udevadm settle
mkfs.ext4 -q -L data /dev/vdc1
mkdir -p "$D" && mount /dev/vdc1 "$D"
mkdir -p "$D"/{photos,files,dbdumps,music,media,dump}
chown 33:33 "$D/files" && chmod 750 "$D/files"

echo "== Nextcloud, as in Build 7"
mkdir -p /opt/nextcloud && cd /opt/nextcloud
cat > docker-compose.yml <<EOF
services:
  db:
    image: $NC_DB
    container_name: nextcloud-db
    command: --transaction-isolation=READ-COMMITTED --log-bin=binlog --binlog-format=ROW
    volumes: [./db:/var/lib/mysql]
    environment: [MYSQL_ROOT_PASSWORD=$PW-root, MYSQL_PASSWORD=$PW, MYSQL_DATABASE=nextcloud, MYSQL_USER=nextcloud]
  redis:
    image: $NC_REDIS
    container_name: nextcloud-redis
  app:
    image: $NC_APP
    container_name: nextcloud
    ports: ["127.0.0.1:8080:80"]
    depends_on: [db, redis]
    volumes: [./html:/var/www/html, $D/files:/var/www/html/data]
    environment:
      - MYSQL_HOST=db
      - MYSQL_DATABASE=nextcloud
      - MYSQL_USER=nextcloud
      - MYSQL_PASSWORD=$PW
      - REDIS_HOST=redis
      - NEXTCLOUD_ADMIN_USER=guides-admin
      - NEXTCLOUD_ADMIN_PASSWORD=$PW
      - NEXTCLOUD_TRUSTED_DOMAINS=127.0.0.1 localhost
EOF
up
wait_for 900 sh -c 'docker exec -u www-data nextcloud php occ status --output=json | jq -e .installed'

echo "== Immich, as in Build 8 (machine learning left out: the test doesn't need it)"
mkdir -p /opt/immich && cd /opt/immich
cat > docker-compose.yml <<EOF
services:
  immich-server:
    container_name: immich_server
    image: $IM_SERVER
    volumes: [$D/photos:/data, /etc/localtime:/etc/localtime:ro]
    env_file: [.env]
    ports: ["127.0.0.1:2283:2283"]
    depends_on: [redis, database]
  redis:
    container_name: immich_redis
    image: $IM_REDIS
  database:
    container_name: immich_postgres
    image: $IM_PG
    environment: {POSTGRES_PASSWORD: $PW, POSTGRES_USER: postgres, POSTGRES_DB: immich, POSTGRES_INITDB_ARGS: --data-checksums}
    volumes: [./postgres:/var/lib/postgresql/data]
    shm_size: 128mb
EOF
printf 'DB_PASSWORD=%s\nDB_USERNAME=postgres\nDB_DATABASE_NAME=immich\nIMMICH_MACHINE_LEARNING_ENABLED=false\n' "$PW" > .env
up
wait_for 600 sh -c "curl -fs $API/server/ping | grep -q pong"
curl -fsS -H 'Content-Type: application/json' "$API/auth/admin-sign-up" \
  -d "{\"email\": \"guides-admin@test.invalid\", \"password\": \"$PW\", \"name\": \"Admin\"}" >/dev/null
# Signed in now: seeding resets the admin's password (keeping sessions), and the backup job below needs it.
tok=$(curl -fsS -H 'Content-Type: application/json' "$API/auth/login" \
  -d "{\"email\": \"guides-admin@test.invalid\", \"password\": \"$PW\"}" | jq -r .accessToken)

echo "== Navidrome, as in Optional Extras"
mkdir -p /opt/navidrome/data && cd /opt/navidrome
for i in 1 2 3 4 5; do docker pull -q "$ND" >/dev/null && break; sleep $((i * 20)); done
docker run -d -q --name navidrome -p 127.0.0.1:4533:4533 -v /opt/navidrome/data:/data -v "$D/music:/music:ro" "$ND" >/dev/null
wait_for 300 curl -fs http://127.0.0.1:4533/ping
curl -fsS -H 'Content-Type: application/json' http://127.0.0.1:4533/auth/createAdmin \
  -d "{\"username\": \"guides-admin\", \"password\": \"$PW\"}" >/dev/null

echo "== test data"
/root/box-data.sh seed

echo "== maintenance mode on, then the Nextcloud dump, as the move checklist's Part C step 1 does it"
docker exec -u www-data nextcloud php occ maintenance:mode --on >/dev/null
docker exec nextcloud-db sh -c 'mariadb-dump --single-transaction -uroot -p"$MYSQL_ROOT_PASSWORD" nextcloud' > "$D/dbdumps/nextcloud.sql"

echo "== Immich's own database backup"
curl -fsS -o /dev/null -H 'Content-Type: application/json' -H "Authorization: Bearer $tok" "$API/jobs" -d '{"name": "backup-database"}' ||
  echo "(Immich refused the backup job)"
if ! wait_for 180 sh -c "ls $D/photos/backups/immich-db-backup-*.sql.gz"; then
  # Made as Immich makes it, if this Immich's API differs.
  echo "(no backup from Immich's job: making one as Immich does)"
  mkdir -p "$D/photos/backups"
  docker exec immich_postgres pg_dumpall --clean --if-exists -U postgres |
    gzip > "$D/photos/backups/immich-db-backup-$(date -u +%Y%m%dT%H%M%S)-$(curl -fsS "$API/server/version" | jq -r '"v\(.major).\(.minor).\(.patch)"')-pg14.17.sql.gz"
fi
ls -l "$D/photos/backups"

echo "== stop everything, then CT 100's vzdump"
(cd /opt/immich && docker compose down)
(cd /opt/nextcloud && docker compose down)
docker rm -f navidrome >/dev/null
tar -C / --numeric-owner --zstd -cf "$D/dump/vzdump-lxc-100-2026_12_20-01_00_00.tar.zst" ./opt/nextcloud/html ./opt/navidrome

echo "== owners shifted, as an unprivileged container leaves them"
for f in photos files dbdumps music media; do
  chown -R --from=0 100000 "$D/$f"; chown -R --from=:0 :100000 "$D/$f"
  chown -R --from=33 100033 "$D/$f"; chown -R --from=:33 :100033 "$D/$f"
done
stat -c '%n %u:%g %a' "$D"/*
umount "$D"
echo "guides server built"
