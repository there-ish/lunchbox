# shellcheck shell=bash
# Lunchbox: own apps, level 2 of DESIGN.md §2. Things the box's owner runs alongside the family apps
# (clown-car, small tools), each a Docker Compose project in /srv/apps/<name>/ with its own capped slice,
# apps-<name>.slice, nested in apps.slice (capped as a whole). Lunchbox never updates, snapshots or
# removes them; it backs one up only if asked.

[[ -n ${_LUNCHBOX_OWNAPPS:-} ]] && return 0
_LUNCHBOX_OWNAPPS=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

: "${LUNCHBOX_OWN_APPS:=/srv/apps}"
: "${LUNCHBOX_SYSTEMD:=/etc/systemd/system}"
# Ports the family apps and Tailscale's HTTPS use; an own app can't publish on them.
RESERVED_PORTS=(22 80 443 2283 3000 4533 8000 8080 8096 8443 8444 8447 9443 9980)
FAMILY_APP_NAMES=(collabora nextcloud immich homepage navidrome jellyfin lunchbox apps vms)

# size_mb <8G | 512M>: a size in MB.
size_mb() {
  [[ $1 =~ ^([0-9]+)([GgMm])$ ]] || return 1
  case ${BASH_REMATCH[2]} in G|g) echo $(( BASH_REMATCH[1] * 1024 )) ;; *) echo "${BASH_REMATCH[1]}" ;; esac
}

# cpu_list <n> [total]: the last n cores, such as 4-7 of 8: the family apps' work tends to land on the
# first ones, and an own app only gets the ones given.
cpu_list() {
  local n=$1 total=${2:-$(nproc)}
  (( n >= 1 && n <= total )) || return 1
  if (( n == total )); then echo "0-$((total - 1))"
  elif (( n == 1 )); then echo "$((total - 1))"
  else echo "$((total - n))-$((total - 1))"; fi
}

ownapp_name_ok() {
  [[ $1 =~ ^[a-z][a-z0-9-]{0,30}$ ]] && [[ " ${FAMILY_APP_NAMES[*]} " != *" $1 "* ]]
}

# ownapp_slice <name> <cpus> <memory MB>: the slice that caps it. Over its memory, the kernel stops it,
# never a family app; on its cores it still gives way to them (low CPU and disk weights).
ownapp_slice() {
  ensure_file "$LUNCHBOX_SYSTEMD/apps-$1.slice" 0644 <<EOF
# Lunchbox own app $1. Written by lunchbox apps add.
[Unit]
Description=Own app $1 (capped)

[Slice]
MemoryMax=${3}M
MemorySwapMax=0
AllowedCPUs=$(cpu_list "$2")
CPUWeight=20
IOWeight=20
EOF
}

# ownapp_starter <name> <port or empty>: a compose file to start from, already in its slice.
ownapp_starter() {
  local name=$1 port=$2
  cat <<EOF
# $name: an own app (lunchbox apps). Lunchbox never updates, snapshots or removes it.
# Every service keeps "<<: *own", which puts it in its slice (apps-$name.slice): capped memory and CPUs,
# and first to go if memory ever runs short. Bind ports to 127.0.0.1, then publish them with
# tailscale serve if you want them on the tailnet. Start it with: sudo docker compose -f $LUNCHBOX_OWN_APPS/$name/compose.yml up -d
name: $name

x-own: &own
  cgroup_parent: apps-$name.slice
  oom_score_adj: 1000
  restart: unless-stopped

services:
  web:
    <<: *own
    image: docker.io/library/nginx:stable-alpine   # an example: replace with your own
EOF
  [[ -z $port ]] || printf '    ports:\n      - "127.0.0.1:%s:80"\n' "$port"
}

# ownapp_add <name> <cpus> <memory> [port]
ownapp_add() {
  local name=$1 cpus=$2 mem port=${4:-} dir
  ownapp_name_ok "$name" || { warn "$name: use a-z, 0-9 and -, and not a family app's name"; return 1; }
  dir=$LUNCHBOX_OWN_APPS/$name
  [[ ! -e $dir ]] || { warn "$dir already exists"; return 1; }
  mem=$(size_mb "$3") || { warn "memory like 8G or 512M"; return 1; }
  cpu_list "$cpus" >/dev/null || { warn "--cpus: 1 to $(nproc)"; return 1; }
  if [[ -n $port ]]; then
    if [[ ! $port =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then warn "not a port: $port"; return 1; fi
    [[ " ${RESERVED_PORTS[*]} " != *" $port "* ]] || { warn "port $port is the family apps'"; return 1; }
  fi
  ensure_dir "$LUNCHBOX_OWN_APPS" 0755
  ensure_dir "$dir" 0750
  printf 'CPUS=%s\nMEMORY=%s\n' "$cpus" "$3" | write_atomic "$dir/.lunchbox-app" 0644
  ownapp_starter "$name" "$port" | write_atomic "$dir/compose.yml" 0644
  ownapp_slice "$name" "$cpus" "$mem"
  systemctl daemon-reload
  changed "own app $name: $dir, up to $3 and CPUs $(cpu_list "$cpus")"
}

ownapp_list_names() {
  local d
  for d in "$LUNCHBOX_OWN_APPS"/*/; do [[ -f $d.lunchbox-app ]] && basename "$d"; done
  return 0
}

ownapp_memory_mb() {
  local f=/sys/fs/cgroup/apps.slice/apps-$1.slice/memory.current
  [[ -r $f ]] && echo $(( $(cat "$f") / 1048576 )) || echo 0
}

# ownapp_uncapped: containers outside a capped slice: neither a family app's (lunchbox.slice)
# nor an own app's (apps*.slice). Docker's default parent is apps.slice (daemon.json), so a container
# with no parent of its own is capped; only one started with --cgroup-parent elsewhere shows up here.
ownapp_uncapped() {
  local c parent
  for c in $(docker ps -q 2>/dev/null); do
    parent=$(docker inspect -f '{{.HostConfig.CgroupParent}}' "$c")
    [[ $parent == lunchbox.slice || $parent == apps.slice || $parent == apps-*.slice || -z $parent ]] && continue
    docker inspect -f '{{.Name}}' "$c" | sed 's|^/||'
  done
}

# ownapp_backup_copy <data dir>: own apps with backup on (lunchbox apps backup <name> on) are copied to
# <data dir>/own-apps/<name>/, with their owners and modes, after their backup-hook.sh (a database dump,
# say) if they have one. From there they go off-site with everything else.
ownapp_backup_copy() {
  local data=$1 name dir out
  for name in $(ownapp_list_names); do
    dir=$LUNCHBOX_OWN_APPS/$name
    [[ -f $dir/.lunchbox-backup ]] || continue
    if [[ -x $dir/backup-hook.sh ]]; then
      (cd "$dir" && timeout 3600 ./backup-hook.sh) || { warn "own app $name: backup-hook.sh failed"; return 1; }
    fi
    out=$data/own-apps
    mkdir -p "$out/$name" && chmod 0700 "$out"
    rsync -a --delete --numeric-ids "$dir/" "$out/$name/" || return 1
    (cd "$out/$name" && find . -printf '%U %G %m %p\0') > "$out/$name.owners"
  done
  # Own apps no longer backed up: their copies go (B2 keeps them for 30 days).
  for out in "$data"/own-apps/*/; do
    [[ -d $out ]] || continue
    name=$(basename "$out")
    [[ -f $LUNCHBOX_OWN_APPS/$name/.lunchbox-backup ]] || rm -rf "${out:?}" "$data/own-apps/$name.owners"
  done
  return 0
}

# ownapp_restore <data dir>: after a restore, the backed-up own apps back in /srv/apps with their owners
# and modes, and their slices. Not started: they're the owner's to start (sudo docker compose -f
# /srv/apps/<name>/compose.yml up -d). An own app already in /srv/apps is left alone. Prints the names restored.
ownapp_restore() {
  local data=$1 src name dir u g m p CPUS MEMORY
  for src in "$data"/own-apps/*/; do
    [[ -f ${src}.lunchbox-app ]] || continue
    name=$(basename "$src")
    dir=$LUNCHBOX_OWN_APPS/$name
    if ! ownapp_name_ok "$name" || [[ -e $dir ]]; then continue; fi
    ensure_dir "$LUNCHBOX_OWN_APPS" 0755
    rsync -a --numeric-ids "$src" "$dir/" || return 1
    if [[ -f $data/own-apps/$name.owners ]]; then
      while IFS=' ' read -r -d '' u g m p; do
        [[ $p == ./* || $p == . ]] || continue
        chown -h "$u:$g" "$dir/$p" 2>/dev/null || true
        [[ -L $dir/$p ]] || chmod "$m" "$dir/$p" 2>/dev/null || true
      done < "$data/own-apps/$name.owners"
    fi
    # shellcheck disable=SC1091
    ( source "$dir/.lunchbox-app"
      # A smaller box: no more cores than it has.
      (( CPUS <= $(nproc) )) || CPUS=$(nproc)
      ownapp_slice "$name" "$CPUS" "$(size_mb "$MEMORY")" )
    echo "$name"
  done
  systemctl daemon-reload
}
