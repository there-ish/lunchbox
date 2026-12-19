#!/bin/bash
# Spike only, run as root inside the spike VM after immich-rollback.sh. Tests DESIGN.md §2, level 2:
# the family apps in lunchbox.slice, an "own app" in a capped slice, then a memory hog and a CPU burner.
set -euo pipefail
APP=/srv/lunchbox/pool/@state/immich
API=http://127.0.0.1:2283/api
LOG=/root/spike-results.txt
CG=/sys/fs/cgroup/apps.slice/apps-hog.slice   # systemd nests apps-hog.slice under apps.slice
say() { echo "== $*" | tee -a "$LOG"; }

# 1. Slices. The VM has 7 GB and 4 CPUs; a 16 GB box would use bigger numbers.
cat > /etc/systemd/system/lunchbox.slice <<'EOF'
[Slice]
MemoryMin=2G
CPUWeight=1000
IOWeight=1000
EOF
cat > /etc/systemd/system/apps-hog.slice <<'EOF'
[Slice]
MemoryMax=1G
MemorySwapMax=0
AllowedCPUs=2-3
CPUWeight=20
IOWeight=20
EOF
systemctl daemon-reload
systemctl start lunchbox.slice apps-hog.slice

# 2. Put Immich in lunchbox.slice, with a low OOM score.
cat > "$APP/docker-compose.override.yml" <<'EOF'
services:
  immich-server: {cgroup_parent: lunchbox.slice, oom_score_adj: -500}
  database:      {cgroup_parent: lunchbox.slice, oom_score_adj: -500}
  redis:         {cgroup_parent: lunchbox.slice, oom_score_adj: -500}
EOF
(cd "$APP" && docker compose up -d immich-server database redis >/dev/null 2>&1)
for _ in $(seq 300); do curl -fs "$API/server/ping" >/dev/null 2>&1 && break; sleep 1; done
sleep 15
say "immich containers in: $(systemd-cgls --no-pager -u lunchbox.slice 2>/dev/null | grep -c docker-) docker scopes under lunchbox.slice"

latency() {   # median of 20 calls to an endpoint that hits the database, in ms
  local tok; tok=$(cat /root/immich-token)
  for _ in $(seq 20); do
    curl -fs -o /dev/null -w '%{time_total}\n' -H "Authorization: Bearer $tok" "$API/server/statistics"
  done | sort -n | sed -n 10p | awk '{printf "%.0f", $1*1000}'
}
say "baseline: statistics call median $(latency) ms"

docker pull -q alpine:3.22 >/dev/null
HOG=(docker run --rm --cgroup-parent apps-hog.slice --oom-score-adj 1000 alpine:3.22 sh -c)

# 3. Memory hog: three 800 MB workers (2.4 GB) inside a 1 GB cap.
set +e
"${HOG[@]}" 'apk add -q stress-ng >/dev/null && stress-ng --vm 3 --vm-bytes 800M --vm-keep --timeout 40s' \
  > /root/hog.log 2>&1 &
sleep 30
say "during memory hog: apps-hog.slice uses $(( $(cat $CG/memory.current) / 1048576 )) MB (cap 1024, peak $(( $(cat $CG/memory.peak) / 1048576 ))), oom kills there: $(grep oom_kill $CG/memory.events | cut -d' ' -f2); immich median $(latency) ms; ping $(curl -fs $API/server/ping | jq -r .res)"
wait
set -e
say "immich after memory hog: $(docker ps --filter name=immich_ --format '{{.Names}}={{.Status}}' | tr '\n' ' ')"

# 4. CPU burner: 4 workers, but only CPUs 2-3 allowed.
"${HOG[@]}" 'apk add -q stress-ng >/dev/null && stress-ng --cpu 4 --timeout 45s' > /root/cpu.log 2>&1 &
sleep 20
u0=$(awk '/usage_usec/{print $2}' $CG/cpu.stat); sleep 10
u1=$(awk '/usage_usec/{print $2}' $CG/cpu.stat)
say "during CPU burn: apps-hog.slice used $(( (u1 - u0) / 100000 ))% of one CPU (max 200% with 2 CPUs allowed); immich median $(latency) ms"
wait
say "isolation test done"
