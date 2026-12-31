#!/bin/bash
# VM tests (DESIGN.md §10). Runs on the laptop; needs qemu-system-x86, qemu-utils, genisoimage, KVM,
# minisign, jq and an internet connection (the VMs pull the real images).
#
#   tests/vm/run.sh install          install on a fresh VM, check it, re-run, reboot, check again
#   tests/vm/run.sh install --twice  …then a second fresh VM must give the same fingerprint
#   tests/vm/run.sh update           install release 1, then every failure case and the real update
#   tests/vm/run.sh backup           back up a box, lose it, restore onto a fresh one
#   tests/vm/run.sh extras           EXTRAS in box.env, enable, update, disable, enable again, delete
#   tests/vm/run.sh isolation        own apps held to their caps; an isolated VM reaches the internet only
#   tests/vm/run.sh import           a guides-built server's HDD taken over by Lunchbox, then undone
#   tests/vm/run.sh support          family members, admin logins, the support switch and release
#   tests/vm/run.sh handover         handover answered as a family would; the support panel
#   tests/vm/run.sh stick            build the installer ISO, install a UEFI machine from it, untouched
#   tests/vm/run.sh stick-proxmox    the same over an SSD laid out as Proxmox lays it out (LVM, thin pool)
#   tests/vm/run.sh tailscale        install joining a real tailnet; apps over HTTPS; the exit node (manual:
#                                    needs a key; LB_TEST_LAPTOP=0 skips the checks from this laptop)
#   tests/vm/run.sh check <vm>       just the checks, on a test VM that's already installed
#
# Every VM and disk it makes is removed on exit, pass or fail.
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$(pwd)
# shellcheck source=tests/vm/lib.sh
source tests/vm/lib.sh

RUN=$LB_TEST_WORK/run
VMS=()
PASS=0 FAIL=0

cleanup() {
  local v
  for v in "${VMS[@]}"; do vm_down "$v"; done
  ping_down "$RUN/pings.jsonl"
  if [[ -n $(vm_leftovers) ]]; then echo "LEFTOVER TEST VMS:"; vm_leftovers; exit 1; fi
}
[[ ${1:-} == check ]] || trap cleanup EXIT

say()   { printf '\n== %s\n' "$*"; }
check() { # <description> <command…>: one test result
  local what=$1
  shift
  if "$@"; then echo "  ok    $what"; PASS=$((PASS + 1))
  else echo "  FAIL  $what"; FAIL=$((FAIL + 1)); fi
}

# A test key pair, and the test release's manifest signed with it. Never the real key (§10).
# Each step is checked by hand: scenarios run as `scenario_x || true`, where set -e is off.
make_release() {
  rm -rf "$RUN"
  mkdir -p "$RUN"
  minisign -G -W -p "$RUN/test.pub" -s "$RUN/test.key" >/dev/null || return 1
  tools/make-manifest.sh tests/vm/release-1.spec.json > "$RUN/stable.json" 2>"$RUN/make-manifest.log" ||
    { echo "  FAIL  make the test release:"; cat "$RUN/make-manifest.log"; FAIL=$((FAIL + 1)); return 1; }
  minisign -S -s "$RUN/test.key" -m "$RUN/stable.json" -x "$RUN/stable.json.minisig" >/dev/null || return 1
  tar -cf "$RUN/lunchbox.tar" --exclude-vcs --exclude=./spike --exclude=./tests -C "$REPO" . || return 1
}

# install_box <vm> [box.env lines]: copies the release in and runs lunchbox install with a test box.env.
# The default box has Tailscale off and a made-up domain.
install_box() {
  local vm=$1 boxenv=${2:-$'DOMAIN=lunchbox-test.invalid\nTAILSCALE=off'}
  vm_copy "$vm" "$RUN/lunchbox.tar" /tmp/lunchbox.tar
  vm_copy "$vm" "$RUN/stable.json" /tmp/stable.json
  vm_copy "$vm" "$RUN/stable.json.minisig" /tmp/stable.json.minisig
  vm_copy "$vm" "$RUN/test.pub" /tmp/test.pub
  vm_ssh "$vm" 'set -e
    sudo mkdir -p /root/lunchbox-src /etc/lunchbox
    sudo tar -xf /tmp/lunchbox.tar -C /root/lunchbox-src
    sudo install -m 600 /tmp/stable.json /tmp/stable.json.minisig /tmp/test.pub /root/
    sudo tee /etc/lunchbox/box.env >/dev/null <<EOF
# VM test box
CHANNEL=stable
TZ=Australia/Perth
FAMILY_NAME=Test
PHONE_REGION=AU
STATE_DEVICE=/dev/vdb
DATA_DEVICE=/dev/vdc
MANIFEST_PUBKEYS=/root/test.pub
EOF'
  printf '%b\n' "$boxenv" | vm_ssh "$vm" 'sudo tee -a /etc/lunchbox/box.env >/dev/null'
  local start=$SECONDS
  vm_ssh "$vm" 'sudo /root/lunchbox-src/bin/lunchbox install --manifest /root/stable.json' \
    > "$RUN/$vm-install.log" 2>&1 || { tail -40 "$RUN/$vm-install.log"; return 1; }
  echo "  install took $(( (SECONDS - start) / 60 )) min $(( (SECONDS - start) % 60 )) s"
}

# The checks on an installed box.
check_box() {
  local vm=$1
  check "every app healthy"            vm_ssh "$vm" 'sudo lunchbox health'
  check "apps listen on 127.0.0.1 only" vm_ssh "$vm" '! sudo ss -Htln | awk "{print \$4}" | grep -E "^(0\.0\.0\.0|\[::\]|\*):(2283|8080|9980|3000)$"'
  check "every container in lunchbox.slice" vm_ssh "$vm" '
    for c in $(sudo docker ps --filter label=lunchbox.app -q); do
      sudo docker inspect -f "{{.HostConfig.CgroupParent}}" "$c" | grep -qx lunchbox.slice || exit 1; done'
  check "lunchbox.slice protects memory" vm_ssh "$vm" '[[ $(systemctl show -P MemoryMin lunchbox.slice) -gt 0 ]]'
  check "state on Btrfs @state, data on ext4" vm_ssh "$vm" '
    findmnt -no FSTYPE,OPTIONS /srv/lunchbox/state | grep -q "btrfs.*subvol=/@state" &&
    findmnt -no FSTYPE /srv/lunchbox/data | grep -qx ext4'
  check "databases without copy-on-write" vm_ssh "$vm" '
    [[ $(sudo lsattr -d /srv/lunchbox/state/apps/immich/postgres /srv/lunchbox/state/apps/nextcloud/db | awk "\$1 ~ /C/" | wc -l) == 2 ]]'
  check "secrets only readable by root" vm_ssh "$vm" '
    [[ $(sudo stat -c %a /etc/lunchbox/secrets) == 700 ]] && ! sudo find /etc/lunchbox/secrets -type f ! -perm 600 | grep -q .'
  check "no admin password written down" vm_ssh "$vm" '
    sudo grep -qx "NC_ADMIN_PASSWORD=" /srv/lunchbox/state/apps/nextcloud/.env &&
    ! sudo docker inspect nextcloud | grep -q "NEXTCLOUD_ADMIN_PASSWORD=[A-Za-z0-9]"'
  check "images are the manifest's digests" vm_ssh "$vm" '
    want=$(sudo jq -r "[.apps[].images[]] | sort | .[]" /var/lib/lunchbox/manifest.json)
    have=$(sudo docker ps -q --filter label=lunchbox.app | xargs sudo docker inspect -f "{{.Config.Image}}" | sort -u)
    [[ -z $(comm -13 <(echo "$want") <(echo "$have")) ]]'
  check "Immich admin made, read-only key works" vm_ssh "$vm" '
    curl -fs -H "x-api-key: $(sudo cat /etc/lunchbox/secrets/immich-api-key)" http://127.0.0.1:2283/api/server/statistics | jq -e ".photos == 0" >/dev/null'
  check "Immich storage template on" vm_ssh "$vm" '
    sudo docker exec immich_postgres psql -U postgres -d immich -tAc "select value from system_metadata where key = \$\$system-config\$\$" | jq -e ".storageTemplate.enabled == true" >/dev/null'
  check "Nextcloud's apps at the pinned versions" vm_ssh "$vm" '
    have=$(sudo docker exec -u www-data nextcloud php occ app:list --output=json)
    for a in calendar contacts notes richdocuments; do
      want=$(sudo jq -r ".apps.nextcloud.nc_apps.$a.version" /var/lib/lunchbox/manifest.json)
      [[ $(jq -r ".enabled.$a" <<<"$have") == "$want" ]] || exit 1; done'
  check "Nextcloud reaches Collabora inside the box" vm_ssh "$vm" '
    sudo docker exec nextcloud curl -fs http://collabora:9980/hosting/discovery | grep -q wopi-discovery'
  check "Nextcloud background jobs by cron" vm_ssh "$vm" '
    [[ $(sudo docker exec -u www-data nextcloud php occ config:app:get core backgroundjobs_mode) == cron ]]'
  check "Homepage answers" vm_ssh "$vm" 'curl -fs -o /dev/null -H "Host: 127.0.0.1:3000" http://127.0.0.1:3000/'
  check "security updates configured" vm_ssh "$vm" 'sudo unattended-upgrade --dry-run >/dev/null 2>&1'
}

scenario_install() {
  local twice=${1:-} vm=lunchbox-test-1 fp1 fp2
  vm_prepare
  make_release || return 1
  say "fresh VM: $vm"
  VMS+=("$vm")
  vm_up "$vm" 2231
  say "install"
  install_box "$vm" || { FAIL=$((FAIL + 1)); return 1; }
  check_box "$vm"
  fp1=$(vm_ssh "$vm" 'sudo lunchbox status --fingerprint')
  echo "  fingerprint $fp1"

  say "install again: nothing to do"
  vm_ssh "$vm" 'sudo lunchbox install' > "$RUN/$vm-reinstall.log" 2>&1 || true
  check "second run makes no changes" grep -q "nothing to do" "$RUN/$vm-reinstall.log"
  grep -q "nothing to do" "$RUN/$vm-reinstall.log" || grep -v "^$" "$RUN/$vm-reinstall.log" | tail -20
  check "fingerprint unchanged" test "$(vm_ssh "$vm" 'sudo lunchbox status --fingerprint')" == "$fp1"

  say "reboot: everything comes back"
  vm_reboot "$vm"
  check "apps healthy after reboot (within 5 min)" vm_ssh "$vm" \
    'for i in $(seq 60); do sudo lunchbox health >/dev/null 2>&1 && exit 0; sleep 5; done; sudo lunchbox health; exit 1'
  check "fingerprint unchanged after reboot" test "$(vm_ssh "$vm" 'sudo lunchbox status --fingerprint')" == "$fp1"

  if [[ $twice == --twice ]]; then
    vm_down "$vm"
    vm=lunchbox-test-2
    say "second fresh VM: $vm"
    VMS+=("$vm")
    vm_up "$vm" 2232
    install_box "$vm" || { FAIL=$((FAIL + 1)); return 1; }
    fp2=$(vm_ssh "$vm" 'sudo lunchbox status --fingerprint')
    check "same fingerprint on a second box ($fp2)" test "$fp2" == "$fp1"
  fi
}

# Tailscale (DESIGN.md §3, §7): the box joins the support tailnet with a tagged key, publishes the apps
# with tailscale serve, and they answer over HTTPS at its tailnet name, from the box and from this laptop
# (which must be on the same tailnet). Needs a reusable tagged key in LB_TEST_TS_KEY.
scenario_tailscale() {
  local vm=lunchbox-test-ts key=${LB_TEST_TS_KEY:-$HOME/.config/lunchbox/spike-authkey} name i
  [[ -s $key ]] || { echo "no Tailscale key at $key"; FAIL=$((FAIL + 1)); return 1; }
  vm_prepare
  make_release || return 1
  say "fresh VM: $vm"
  VMS+=("$vm")
  vm_up "$vm" 2233
  vm_ssh "$vm" 'sudo install -d -m 700 /etc/lunchbox && sudo install -m 600 /dev/stdin /etc/lunchbox/tailscale-authkey' < "$key"
  say "install, joining the tailnet"
  install_box "$vm" "TAILSCALE=on\nTS_HOSTNAME=$vm" || { FAIL=$((FAIL + 1)); return 1; }
  name=$(vm_ssh "$vm" 'tailscale status --json | jq -r ".Self.DNSName | rtrimstr(\".\")"')
  echo "  box is $name"
  check "joined as tag:lunchbox, no key expiry" vm_ssh "$vm" '
    tailscale status --json | jq -e "(.Self.Tags | index(\"tag:lunchbox\")) and (.Self.KeyExpiry == null)" >/dev/null'
  check "the key file was deleted after use" vm_ssh "$vm" '! sudo test -e /etc/lunchbox/tailscale-authkey'
  check "the box ignores the tailnet's DNS settings" vm_ssh "$vm" '
    sudo tailscale debug prefs | jq -e ".CorpDNS == false" >/dev/null'
  check "apps use the tailnet name" vm_ssh "$vm" "
    sudo docker exec -u www-data nextcloud php occ config:system:get trusted_domains 0 | grep -qx $name"
  check "every app is healthy" vm_ssh "$vm" 'sudo lunchbox health'
  # The first request for each port fetches the HTTPS certificate, which can take a minute.
  # The box ignores the tailnet's DNS, so it can't look its own name up: point curl at its tailnet address.
  check "the apps answer over HTTPS on the tailnet, from the box" vm_ssh "$vm" "
    ip=\$(tailscale ip -4)
    c() { curl -fsS -m 20 --resolve $name:443:\$ip --resolve $name:8443:\$ip --resolve $name:9443:\$ip --resolve $name:8000:\$ip \"\$@\"; }
    for i in \$(seq 30); do c -o /dev/null https://$name:8443/api/server/ping && break; sleep 5; done
    c https://$name:8443/api/server/ping | grep -q pong &&
    c https://$name/status.php | grep -q '\"installed\":true' &&
    c https://$name:9443/hosting/discovery | grep -q wopi-discovery &&
    c -o /dev/null https://$name:8000/"
  check "the re-run makes no changes" vm_ssh "$vm" 'sudo lunchbox install 2>&1 | grep -q "nothing to do"'

  say "the exit node (DESIGN.md §12)"
  check "off by default: not advertised" vm_ssh "$vm" 'sudo lunchbox exit-node status | grep -qx "exit node: off"'
  vm_ssh "$vm" 'sudo lunchbox exit-node on' > "$RUN/$vm-exit.log" 2>&1
  check "on: advertised, and waiting for approval" vm_ssh "$vm" '
    sudo tailscale debug prefs | jq -e ".AdvertiseRoutes | index(\"0.0.0.0/0\")" >/dev/null &&
    sudo lunchbox exit-node status | grep -q "waiting for approval"'
  check "on: forwarding on, and the box keeps taking router adverts for its IPv6 address" vm_ssh "$vm" '
    [[ $(/usr/sbin/sysctl -n net.ipv4.ip_forward net.ipv6.conf.all.forwarding net.ipv6.conf.all.accept_ra | paste -sd" ") == "1 1 2" ]]'
  check "on: kept in box.env, and a re-run changes nothing" vm_ssh "$vm" '
    sudo grep -qx EXIT_NODE=on /etc/lunchbox/box.env && sudo lunchbox install 2>&1 | grep -q "nothing to do"'
  check "on: the heartbeat says waiting" vm_ssh "$vm" 'sudo lunchbox heartbeat --print 2>/dev/null | jq -e ".exit_node == \"waiting\"" >/dev/null'
  # What handover does to move tailnets: tailscale up with fixed flags, refused without --reset once
  # the exit node is on.
  check "tailscale up --reset works with the exit node on" vm_ssh "$vm" "
    sudo tailscale up --reset --hostname=$vm --accept-dns=false --timeout=60s && sudo lunchbox install >/dev/null 2>&1 &&
    sudo tailscale debug prefs | jq -e '.AdvertiseRoutes | index(\"0.0.0.0/0\")' >/dev/null"
  vm_ssh "$vm" 'sudo lunchbox exit-node off' >> "$RUN/$vm-exit.log" 2>&1
  check "off: no longer advertised, IPv6 forwarding off, IPv4 kept for Docker" vm_ssh "$vm" '
    ! sudo tailscale debug prefs | jq -e ".AdvertiseRoutes // [] | index(\"0.0.0.0/0\")" >/dev/null &&
    [[ $(/usr/sbin/sysctl -n net.ipv4.ip_forward net.ipv6.conf.all.forwarding | paste -sd" ") == "1 0" ]] &&
    sudo lunchbox health >/dev/null'

  [[ ${LB_TEST_LAPTOP:-1} == 1 ]] || { vm_ssh "$vm" 'sudo tailscale logout' || true; return 0; }
  say "from this laptop (switch it to the box's tailnet; waiting up to 10 min)"
  for ((i = 0; i < 120; i++)); do
    tailscale status --json 2>/dev/null | jq -e --arg n "$name" '.Peer[] | select(.DNSName == "\($n).")' >/dev/null && break
    sleep 5
  done
  check "Immich over HTTPS from the laptop" sh -c "curl -fsS -m 20 https://$name:8443/api/server/ping | grep -q pong"
  check "Nextcloud over HTTPS from the laptop" sh -c "curl -fsS -m 20 https://$name/status.php | grep -q '\"installed\":true'"
  check "Homepage over HTTPS from the laptop" curl -fsS -m 20 -o /dev/null "https://$name:8000/"
  vm_ssh "$vm" 'sudo tailscale logout' || true
}

# --- updates (DESIGN.md §10, "VM: update" and "VM: failure") -------------------------------------------

# variant <name> [jq filter]: release 2's manifest, changed by the filter and signed, as $RUN/<name>.json.
variant() {
  jq "${2:-.}" "$RUN/release-2.json" > "$RUN/$1.json"
  minisign -S -s "$RUN/test.key" -m "$RUN/$1.json" -x "$RUN/$1.json.minisig" >/dev/null
}

# update_with <vm> <name>: copies a manifest in, runs lunchbox update with it, prints the result.
update_with() {
  local vm=$1 name=$2
  vm_copy "$vm" "$RUN/$name.json" "/tmp/$name.json"
  vm_copy "$vm" "$RUN/$name.json.minisig" "/tmp/$name.json.minisig"
  vm_ssh "$vm" "sudo lunchbox update --now --manifest /tmp/$name.json" >> "$RUN/$vm-updates.log" 2>&1 || true
  last_result "$vm"
}
install_unchanged() { # <vm>: lunchbox install reports nothing to do; its output goes in the logs
  local log=$RUN/$1-reinstall-$SECONDS.log
  vm_ssh "$1" 'sudo lunchbox install' > "$log" 2>&1 || true
  grep -q "nothing to do" "$log" || { grep -v "^$" "$log" | tail -8; return 1; }
}
last_result() { vm_ssh "$1" 'sudo jq -r .result /var/lib/lunchbox/last-update.json'; }
app_version() { vm_ssh "$1" "sudo jq -r '.apps.$2.version' /var/lib/lunchbox/installed.json"; }
data_ok() { vm_ssh "$1" 'sudo /root/box-data.sh verify'; }
fingerprint_of() { vm_ssh "$1" 'sudo lunchbox status --fingerprint'; }

scenario_update() {
  local vm=lunchbox-test-up fp r i
  vm_prepare
  make_release || return 1
  tools/make-manifest.sh tests/vm/release-2.spec.json > "$RUN/release-2.json" 2>>"$RUN/make-manifest.log"
  say "fresh VM: $vm, installed at release 1 (Immich v3.4.3, Homepage v2.9.1)"
  VMS+=("$vm")
  vm_up "$vm" 2234
  install_box "$vm" || { FAIL=$((FAIL + 1)); return 1; }
  vm_copy "$vm" tests/vm/box-data.sh /tmp/box-data.sh
  vm_ssh "$vm" 'sudo install -m 700 /tmp/box-data.sh /root/box-data.sh && sudo /root/box-data.sh seed'
  fp=$(fingerprint_of "$vm")

  say "(d) a tampered manifest is ignored"
  variant tampered
  sed -i 's/v4.0.0/v4.0.1/' "$RUN/tampered.json"
  check "rejected" test "$(update_with "$vm" tampered)" == manifest-rejected
  check "nothing changed" test "$(fingerprint_of "$vm")" == "$fp"

  say "(d) a replayed manifest (the one already applied) is ignored"
  cp "$RUN/stable.json" "$RUN/replay.json"; cp "$RUN/stable.json.minisig" "$RUN/replay.json.minisig"
  check "up to date, nothing applied" test "$(update_with "$vm" replay)" == up-to-date
  check "nothing changed" test "$(fingerprint_of "$vm")" == "$fp"

  say "(a) an image that doesn't exist fails before anything changes"
  variant baddigest '.apps.immich.images.server |= sub("@sha256:.*"; "@sha256:" + ("0" * 63) + "1")'
  check "failed in prepare" test "$(update_with "$vm" baddigest)" == prepare-failed
  check "nothing changed" test "$(fingerprint_of "$vm")" == "$fp"
  check "no update started" vm_ssh "$vm" '! sudo test -e /var/lib/lunchbox/journal.json'

  say "(e) a nearly full data disk is refused"
  variant full '.serial = 3'
  vm_ssh "$vm" 'd=/srv/lunchbox/data; sudo fallocate -l $(( $(df --output=avail -B1 $d | tail -1) - $(df --output=size -B1 $d | tail -1) * 3 / 100 )) $d/filler'
  check "refused" test "$(update_with "$vm" full)" == prepare-failed
  vm_ssh "$vm" 'sudo rm -f /srv/lunchbox/data/filler'
  check "nothing changed" test "$(fingerprint_of "$vm")" == "$fp"

  say "(b) an update that breaks Immich is rolled back"
  variant broken '.serial = 4 | .apps.immich.images.server = .apps.immich.images.ml | .apps.immich.migrate_timeout_min = 2'
  check "failed and rolled back" test "$(update_with "$vm" broken)" == failed-rolled-back
  check "Immich back on v3.4.3" test "$(app_version "$vm" immich)" == v3.4.3
  check "Homepage, updated before Immich, kept v2.10.0" test "$(app_version "$vm" homepage)" == v2.10.0
  check "every app healthy" vm_ssh "$vm" 'sudo lunchbox health'
  check "every photo and file intact" data_ok "$vm"
  check "the broken state kept for a post-mortem" vm_ssh "$vm" 'sudo ls /srv/lunchbox/state/broken | grep -q immich'
  check "each app's state is its own subvolume" vm_ssh "$vm" '
    for a in collabora nextcloud immich homepage; do sudo btrfs subvolume show /srv/lunchbox/state/apps/$a >/dev/null || exit 1; done'
  check "the same serial isn't retried" test "$(update_with "$vm" broken)" == failed-rolled-back
  check "install afterwards changes nothing" install_unchanged "$vm"

  say "(c) power cut in the middle of Immich's database migration"
  variant cut '.serial = 5'
  vm_copy "$vm" "$RUN/cut.json" /tmp/cut.json
  vm_copy "$vm" "$RUN/cut.json.minisig" /tmp/cut.json.minisig
  vm_ssh "$vm" 'sudo systemd-run -q --unit=lunchbox-test-update /usr/local/sbin/lunchbox update --now --manifest /tmp/cut.json'
  r=
  for ((i = 0; i < 1800; i++)); do
    r=$(vm_ssh "$vm" 'sudo jq -r ".apps[-1] | \"\(.name) \(.step)\"" /var/lib/lunchbox/journal.json 2>/dev/null' || true)
    [[ $r == "immich migrate" ]] && break
    sleep 1
  done
  echo "  journal says: $r; cutting the power"
  vm_ssh "$vm" 'echo b | sudo tee /proc/sysrq-trigger' >/dev/null 2>&1 || true
  sleep 10
  vm_wait_ssh "$vm" 360
  for ((i = 0; i < 120; i++)); do
    [[ $(last_result "$vm" 2>/dev/null) == interrupted-rolled-back ]] && break
    sleep 5
  done
  check "the cut came during the migration" test "$r" == "immich migrate"
  check "rolled back at boot" test "$(last_result "$vm")" == interrupted-rolled-back
  check "Immich back on v3.4.3" test "$(app_version "$vm" immich)" == v3.4.3
  check "every app healthy" vm_ssh "$vm" 'for i in $(seq 60); do sudo lunchbox health >/dev/null && exit 0; sleep 5; done; exit 1'
  check "every photo and file intact" data_ok "$vm"

  say "the real update: Immich v3.4.3 → v4.0.0, Postgres 14 → 19"
  variant real '.serial = 6'
  check "updated" test "$(update_with "$vm" real)" == ok
  check "Immich is v4.0.0" test "$(app_version "$vm" immich)" == v4.0.0
  check "every app healthy" vm_ssh "$vm" 'sudo lunchbox health'
  check "every photo and file intact" data_ok "$vm"
  check "database converted to Postgres 19" vm_ssh "$vm" '[[ $(sudo cat /srv/lunchbox/state/apps/immich/postgres/19/PG_VERSION) == 19 ]]'
  check "the previous release's images kept for a rollback" vm_ssh "$vm" '
    sudo docker image inspect "$(sudo jq -r .apps.immich.images.server /var/lib/lunchbox/manifests/1.json)" >/dev/null'
  check "running the plain Postgres 19 image, like a fresh install" vm_ssh "$vm" '
    [[ $(sudo docker inspect -f "{{.Config.Image}}" immich_postgres) == $(sudo jq -r .apps.immich.images.postgres /var/lib/lunchbox/manifest.json) ]]'
  check "a database dump and a snapshot from before it" vm_ssh "$vm" '
    sudo test -s /srv/lunchbox/data/dbdumps/pre-update/6/immich.sql.gz && sudo ls /srv/lunchbox/pool/@snapshots | grep -q pre-6-immich'
  check "the applied serial is 6" vm_ssh "$vm" '[[ $(sudo cat /var/lib/lunchbox/applied-serial) == 6 ]]'
  check "running the update again: up to date" test "$(update_with "$vm" real)" == up-to-date
  check "install afterwards changes nothing" install_unchanged "$vm"
  vm_reboot "$vm"
  check "healthy after a reboot" vm_ssh "$vm" 'for i in $(seq 60); do sudo lunchbox health >/dev/null && exit 0; sleep 5; done; exit 1'
}

# --- backup and restore (DESIGN.md §10, "VM: backup") ------------------------------------------------

last_ping() { tail -1 "$RUN/pings.jsonl" 2>/dev/null; }

scenario_backup() {
  local a=lunchbox-test-bk1 b=lunchbox-test-bk2 share=$LB_TEST_WORK/offsite p1 p2 env
  vm_prepare
  make_release || return 1
  rm -rf "$share"; mkdir -p "$share"
  ping_up "$RUN/pings.jsonl" 8765
  env=$'DOMAIN=lunchbox-test.invalid\nTAILSCALE=off\nBOX_ID=lb-test\nREPORT_URL=http://10.0.2.2:8765/ping/lb-test'

  say "fresh VM: $a, installed, with test data; a folder on the laptop stands in for the B2 bucket"
  VMS+=("$a")
  LB_TEST_SHARE=$share vm_up "$a" 2235
  install_box "$a" "$env" || { FAIL=$((FAIL + 1)); return 1; }
  vm_copy "$a" tests/vm/box-data.sh /tmp/box-data.sh
  vm_ssh "$a" 'sudo install -m 700 /tmp/box-data.sh /root/box-data.sh && sudo /root/box-data.sh seed'
  # An own app with backup on (DESIGN.md §2, level 2): it comes back on restore, with its slice.
  vm_ssh "$a" 'sudo lunchbox apps add tiny --cpus 1 --memory 128M && sudo lunchbox apps backup tiny on &&
    echo kept | sudo tee /srv/apps/tiny/notes.txt >/dev/null && sudo chmod 600 /srv/apps/tiny/notes.txt' > "$RUN/$a-ownapp.log" 2>&1
  vm_mount_offsite "$a"

  say "the heartbeat, before backup is set up"
  vm_ssh "$a" 'sudo lunchbox heartbeat' >> "$RUN/$a-heartbeat.log" 2>&1 || true
  check "pinged /fail" test "$(last_ping | jq -r .path)" == /ping/lb-test/fail
  check "because there's no backup" bash -c "last_ping() { tail -1 '$RUN/pings.jsonl'; }; last_ping | jq -e '.body.problems == [\"backup: not configured\"]' >/dev/null"
  check "versions and disks in the report" bash -c "tail -1 '$RUN/pings.jsonl' | jq -e '.body.apps.immich == \"v3.4.3\" and .body.box == \"lb-test\" and (.body.disk.data_free_pct > 0)' >/dev/null"

  say "backup setup, as at handover"
  vm_ssh "$a" 'sudo lunchbox backup setup --folder /mnt/offsite' > "$RUN/$a-backup-setup.log" 2>&1 || true
  p1=$(awk '/Backup password 1:/ {print $NF}' "$RUN/$a-backup-setup.log")
  p2=$(awk '/Backup password 2:/ {print $NF}' "$RUN/$a-backup-setup.log")
  check "the sheet shows two different passwords" bash -c "[[ -n '$p1' && -n '$p2' && '$p1' != '$p2' ]]"
  check "the first upload read back" grep -q "read back correctly" "$RUN/$a-backup-setup.log"
  check "the timers are on" vm_ssh "$a" 'systemctl is-enabled -q lunchbox-backup.timer lunchbox-heartbeat.timer lunchbox-verify.timer'

  say "the nightly backup"
  # A name too long to store once encrypted (150 characters: 256 once encrypted): skipped and listed,
  # not a failed night (DESIGN.md §8).
  vm_ssh "$a" 'sudo mkdir -p /srv/lunchbox/data/files/long-test && sudo touch "/srv/lunchbox/data/files/long-test/$(printf "n%.0s" $(seq 150))"'
  vm_ssh "$a" 'sudo systemctl start lunchbox-backup.service' || true
  check "finished ok" vm_ssh "$a" '[[ $(sudo jq -r .result /var/lib/lunchbox/last-backup.json) == ok ]]'
  check "  …skipping the one name too long to store, and saying so" vm_ssh "$a" '
    sudo jq -e ".skipped_too_long == 1" /var/lib/lunchbox/last-backup.json >/dev/null &&
    sudo lunchbox backup status | jq -e ".skipped_too_long_paths[0] | startswith(\"files/long-test/nnn\")" >/dev/null'
  check "both databases dumped" vm_ssh "$a" 'sudo test -s /srv/lunchbox/data/dbdumps/nightly/immich.sql.gz -a -s /srv/lunchbox/data/dbdumps/nightly/nextcloud.sql'
  check "a snapshot of each app" vm_ssh "$a" '
    for x in collabora nextcloud immich homepage; do sudo ls /srv/lunchbox/pool/@snapshots | grep -q "nightly-$x$" || exit 1; done'
  check "the photos and files went up" test "$(find "$share" -type f | wc -l)" -gt 40
  check "nothing readable in the bucket" bash -c "! grep -rqa -e 'Dump completed' -e 'family@test' -e 'lunchbox test 1' '$share' && ! find '$share' -name 'photos' -o -name '*.jpg' | grep -q ."
  check "the restore test passes" vm_ssh "$a" 'sudo lunchbox backup --verify'
  vm_ssh "$a" 'sudo lunchbox heartbeat' >> "$RUN/$a-heartbeat.log" 2>&1 || true
  check "the heartbeat is ok now" test "$(last_ping | jq -r .path)" == /ping/lb-test
  check "nothing about the family's content was reported" bash -c "! grep -qE 'family|\\.jpg|doc[0-9]' '$RUN/pings.jsonl'"
  vm_ssh "$a" 'sudo tar -C /root -cf - test-data' > "$RUN/test-data.tar"

  say "the box is lost"
  vm_down "$a"

  say "a fresh VM: $b, installed, then restored from the backup"
  VMS+=("$b")
  LB_TEST_SHARE=$share vm_up "$b" 2236
  install_box "$b" "$env" || { FAIL=$((FAIL + 1)); return 1; }
  vm_mount_offsite "$b"
  printf 'wrong-1\nwrong-2\n' | vm_ssh "$b" 'sudo lunchbox restore --folder /mnt/offsite' > "$RUN/$b-restore-wrong.log" 2>&1 || true
  check "wrong passwords: refused, nothing changed" grep -q "nothing readable" "$RUN/$b-restore-wrong.log"
  local start=$SECONDS
  printf '%s\n%s\n' "$p1" "$p2" | vm_ssh "$b" 'sudo lunchbox restore --folder /mnt/offsite' > "$RUN/$b-restore.log" 2>&1 ||
    tail -30 "$RUN/$b-restore.log"
  echo "  restore took $(( (SECONDS - start) / 60 )) min $(( (SECONDS - start) % 60 )) s"
  check "restored" grep -q "restore: done" "$RUN/$b-restore.log"
  vm_copy "$b" "$RUN/test-data.tar" /tmp/test-data.tar
  vm_copy "$b" tests/vm/box-data.sh /tmp/box-data.sh
  vm_ssh "$b" 'sudo install -m 700 /tmp/box-data.sh /root/box-data.sh && sudo tar -C /root -xf /tmp/test-data.tar'
  check "every app healthy" vm_ssh "$b" 'sudo lunchbox health'
  check "the own app back, with its slice" vm_ssh "$b" '
    [[ $(sudo cat /srv/apps/tiny/notes.txt) == kept && $(sudo stat -c %a /srv/apps/tiny/notes.txt) == 600 ]] &&
    [[ $(systemctl show -P MemoryMax apps-tiny.slice) == $((128 * 1024 * 1024)) ]]'
  check "every photo and file back, byte for byte, the family's logins working" data_ok "$b"
  check "Immich counts the 20 photos" vm_ssh "$b" '[[ $(curl -fs -H "x-api-key: $(sudo cat /etc/lunchbox/secrets/immich-api-key)" http://127.0.0.1:2283/api/server/statistics | jq .photos) == 20 ]]'
  check "install afterwards changes nothing" install_unchanged "$b"
  check "backups carry on into the same bucket" vm_ssh "$b" 'sudo lunchbox backup >/dev/null 2>&1 && [[ $(sudo jq -r .result /var/lib/lunchbox/last-backup.json) == ok ]]'
  vm_ssh "$b" 'sudo lunchbox heartbeat' >> "$RUN/$b-heartbeat.log" 2>&1 || true
  check "the heartbeat is ok" test "$(last_ping | jq -r .path)" == /ping/lb-test
  check "Nextcloud Notes is there for the family" vm_ssh "$b" 'sudo docker exec -u www-data nextcloud php occ app:list --output=json | jq -e .enabled.notes >/dev/null'

  say "the backup gets damaged"
  find "$share" -type f -size +2k -exec sh -c 'printf X | dd of="$1" bs=1 seek=1000 conv=notrunc status=none' _ {} \;
  check "the restore test notices" vm_ssh "$b" '! sudo lunchbox backup --verify'
  vm_ssh "$b" 'sudo lunchbox heartbeat' >> "$RUN/$b-heartbeat.log" 2>&1 || true
  check "and the heartbeat fails, saying why" bash -c "tail -1 '$RUN/pings.jsonl' | jq -e '(.path | endswith(\"/fail\")) and (.body.problems[0] | startswith(\"backup: restore test failed\"))' >/dev/null"
  rm -rf "$share"
}

# --- optional extras (DESIGN.md §10, "VM: extras") -----------------------------------------------------

scenario_extras() {
  local vm=lunchbox-test-ex fp
  vm_prepare
  make_release || return 1
  tools/make-manifest.sh tests/vm/release-2.spec.json > "$RUN/release-2.json" 2>>"$RUN/make-manifest.log"
  say "fresh VM: $vm, installed at release 1 with EXTRAS=navidrome in box.env"
  VMS+=("$vm")
  vm_up "$vm" 2237
  install_box "$vm" $'DOMAIN=lunchbox-test.invalid\nTAILSCALE=off\nEXTRAS=navidrome' || { FAIL=$((FAIL + 1)); return 1; }
  check "every app healthy, Navidrome too" vm_ssh "$vm" 'sudo lunchbox health | grep -qx "navidrome ok" && sudo lunchbox health'
  check "Navidrome on 127.0.0.1 only" vm_ssh "$vm" '! sudo ss -Htln | awk "{print \$4}" | grep -E "^(0\.0\.0\.0|\[::\]|\*):4533$"'
  check "Navidrome's admin made, by nobody's password" vm_ssh "$vm" '
    [[ $(curl -fs -o /dev/null -w "%{http_code}" -H "Content-Type: application/json" --data "{\"username\":\"x\",\"password\":\"y\"}" http://127.0.0.1:4533/auth/createAdmin) != 200 ]]'
  check "a Music tile on Homepage" vm_ssh "$vm" 'sudo grep -q "Navidrome" /srv/lunchbox/state/apps/homepage/config/services.yaml'
  vm_ssh "$vm" 'sudo python3 -c "
import wave
w = wave.open(\"/srv/lunchbox/data/music/test-tone.wav\", \"wb\"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(8000)
w.writeframes(bytes(16000)); w.close()"'

  say "turn on Jellyfin"
  vm_ssh "$vm" 'sudo lunchbox enable jellyfin' > "$RUN/$vm-enable-jellyfin.log" 2>&1 || tail -20 "$RUN/$vm-enable-jellyfin.log"
  check "Jellyfin healthy" vm_ssh "$vm" 'sudo lunchbox health | grep -qx "jellyfin ok"'
  check "its set-up wizard done" vm_ssh "$vm" 'curl -fs http://127.0.0.1:8096/System/Info/Public | jq -e ".StartupWizardCompleted == true" >/dev/null'
  check "on the home network for TVs" vm_ssh "$vm" 'curl -fs "http://$(ip -4 route get 1.1.1.1 | sed -nE "s/.* src ([0-9.]+).*/\1/p"):8096/health" | grep -qx Healthy'
  check "its media folders made" vm_ssh "$vm" 'sudo test -d "/srv/lunchbox/data/media/Home videos" -a -d /srv/lunchbox/data/media/_incoming/1-convert'
  check "a Films tile on Homepage" vm_ssh "$vm" 'sudo grep -q "Jellyfin" /srv/lunchbox/state/apps/homepage/config/services.yaml'
  check "the TVs' address shown" grep -q "TVs at home use http://" "$RUN/$vm-enable-jellyfin.log"
  check "install afterwards changes nothing" install_unchanged "$vm"
  fp=$(fingerprint_of "$vm")

  say "an update with both extras on"
  variant real '.serial = 2'
  check "updated" test "$(update_with "$vm" real)" == ok
  check "Navidrome updated to 0.65.0" test "$(app_version "$vm" navidrome)" == 0.65.0
  check "Jellyfin updated to 12.4" test "$(app_version "$vm" jellyfin)" == 12.4
  check "every app healthy" vm_ssh "$vm" 'sudo lunchbox health'

  say "turn Navidrome off: its music is kept"
  vm_ssh "$vm" 'sudo lunchbox disable navidrome' > "$RUN/$vm-disable.log" 2>&1 || tail -20 "$RUN/$vm-disable.log"
  check "stopped" vm_ssh "$vm" '! sudo docker ps --format "{{.Names}}" | grep -qx navidrome'
  check "the music kept" vm_ssh "$vm" 'sudo test -s /srv/lunchbox/data/music/test-tone.wav -a -d /srv/lunchbox/state/apps/navidrome/data'
  check "its tile gone" vm_ssh "$vm" '! sudo grep -q "Navidrome" /srv/lunchbox/state/apps/homepage/config/services.yaml'
  check "not in the health checks" vm_ssh "$vm" 'sudo lunchbox health && ! sudo lunchbox health | grep -q navidrome'
  check "install leaves it off (box.env still lists it)" install_unchanged "$vm"

  say "turn Navidrome on again"
  vm_ssh "$vm" 'sudo lunchbox enable navidrome' > "$RUN/$vm-enable-navidrome.log" 2>&1 || tail -20 "$RUN/$vm-enable-navidrome.log"
  check "healthy, at the box's version" vm_ssh "$vm" 'sudo lunchbox health | grep -qx "navidrome ok"'
  check "the same admin and settings as before" bash -c "! grep -q 'admin account' '$RUN/$vm-enable-navidrome.log'"
  check "its music still there" vm_ssh "$vm" 'sudo test -s /srv/lunchbox/data/music/test-tone.wav'

  say "turn Jellyfin off and delete its data"
  vm_ssh "$vm" 'echo nope | sudo lunchbox disable jellyfin --delete-data' > "$RUN/$vm-delete.log" 2>&1 || true
  check "a wrong answer deletes nothing" vm_ssh "$vm" 'sudo test -d /srv/lunchbox/data/media -a -d /srv/lunchbox/state/apps/jellyfin'
  vm_ssh "$vm" 'echo jellyfin | sudo lunchbox disable jellyfin --delete-data' >> "$RUN/$vm-delete.log" 2>&1 || true
  check "typing its name deletes it" vm_ssh "$vm" '! sudo test -e /srv/lunchbox/data/media -o -e /srv/lunchbox/state/apps/jellyfin'
  check "port 8096 closed" vm_ssh "$vm" '! sudo ss -Htln | grep -q ":8096 "'
  check "every app healthy" vm_ssh "$vm" 'sudo lunchbox health'
  check "install afterwards changes nothing" install_unchanged "$vm"
}


# --- own apps and isolated VMs (DESIGN.md §2 and §10, "VM: isolation") ------------------------------

scenario_isolation() {
  local vm=lunchbox-test-iso
  vm_prepare
  make_release || return 1
  say "fresh VM: $vm"
  VMS+=("$vm")
  vm_up "$vm" 2238
  install_box "$vm" || { FAIL=$((FAIL + 1)); return 1; }
  check "apps.slice and vms.slice capped" vm_ssh "$vm" '
    [[ $(systemctl show -P MemoryMax apps.slice) =~ ^[0-9]+$ && $(systemctl show -P MemoryMax vms.slice) =~ ^[0-9]+$ ]]'

  say "an own app that eats memory"
  vm_ssh "$vm" 'sudo lunchbox apps add hog --cpus 1 --memory 256M' > "$RUN/$vm-apps.log" 2>&1 || tail -5 "$RUN/$vm-apps.log"
  vm_ssh "$vm" 'sudo tee -a /srv/apps/hog/compose.yml >/dev/null <<EOF
  hog:
    <<: *own
    image: docker.io/library/alpine:3
    command: ["sh", "-c", "sleep 5; head -c 4000m /dev/zero | tail"]
EOF
sudo docker compose -f /srv/apps/hog/compose.yml up -d --quiet-pull' >> "$RUN/$vm-apps.log" 2>&1
  sleep 60
  check "its memory capped: killed inside its own slice" vm_ssh "$vm" '
    [[ $(cat /sys/fs/cgroup/apps.slice/apps-hog.slice/memory.events | awk "\$1 == \"oom_kill\" {print \$2}") -ge 1 ]]'
  check "nothing of the family apps killed" vm_ssh "$vm" '
    [[ $(awk "\$1 == \"oom_kill\" {print \$2}" /sys/fs/cgroup/lunchbox.slice/memory.events) == 0 ]]'
  check "every app healthy" vm_ssh "$vm" 'sudo lunchbox health'
  check "lunchbox apps list shows it" vm_ssh "$vm" 'sudo lunchbox apps list | grep -qE "^hog +1 +256M"'

  say "an own app that burns every CPU it can"
  vm_ssh "$vm" 'sudo lunchbox apps add burn --cpus 1 --memory 128M
sudo tee -a /srv/apps/burn/compose.yml >/dev/null <<EOF
  burn:
    <<: *own
    image: docker.io/library/alpine:3
    command: ["sh", "-c", "for i in 1 2 3 4 5 6 7 8; do yes >/dev/null & done; wait"]
EOF
sudo docker compose -f /srv/apps/burn/compose.yml up -d --quiet-pull' >> "$RUN/$vm-apps.log" 2>&1
  sleep 20
  check "held to the last core" vm_ssh "$vm" '
    [[ $(cat /sys/fs/cgroup/apps.slice/apps-burn.slice/cpuset.cpus.effective) == $(( $(nproc) - 1 )) ]]'
  check "the family apps still answer quickly" vm_ssh "$vm" '
    for i in 1 2 3 4 5; do curl -fs -m 3 -o /dev/null http://127.0.0.1:2283/api/server/ping || exit 1
      curl -fs -m 3 -o /dev/null http://127.0.0.1:8080/status.php || exit 1; done'

  say "containers outside Lunchbox"
  vm_ssh "$vm" 'sudo docker run -d -q --name plain docker.io/library/alpine:3 sleep 3600
sudo docker run -d -q --name stray --cgroup-parent=system.slice docker.io/library/alpine:3 sleep 3600' >> "$RUN/$vm-apps.log" 2>&1
  check "a plain docker run lands in apps.slice" vm_ssh "$vm" '
    grep -q "/apps.slice/" /proc/$(sudo docker inspect -f "{{.State.Pid}}" plain)/cgroup'
  check "one put outside every cap is reported" vm_ssh "$vm" 'sudo lunchbox status | grep -q "NOT CAPPED.*stray"'
  vm_ssh "$vm" 'sudo docker rm -f plain stray; sudo docker compose -f /srv/apps/burn/compose.yml down; sudo docker compose -f /srv/apps/hog/compose.yml down' >> "$RUN/$vm-apps.log" 2>&1 || true

  say "an own app backed up"
  vm_ssh "$vm" 'sudo lunchbox apps backup hog on && echo "#!/bin/sh
echo dumped > dump.txt" | sudo tee /srv/apps/hog/backup-hook.sh >/dev/null && sudo chmod +x /srv/apps/hog/backup-hook.sh
sudo bash -c "source /opt/lunchbox/current/lib/ownapps.sh && ownapp_backup_copy /srv/lunchbox/data"' >> "$RUN/$vm-apps.log" 2>&1
  check "copied, after its hook" vm_ssh "$vm" 'sudo test -s /srv/lunchbox/data/own-apps/hog/dump.txt -a -s /srv/lunchbox/data/own-apps/hog/compose.yml'

  say "an isolated VM"
  cat > "$RUN/probe.yaml" <<EOF
#cloud-config
runcmd:
  - |
    t() { c=\$(curl -s -o /dev/null -m 8 -w '%{http_code}' "\$2"); printf 'PROBE %s %s\n' "\$1" "\$c"; }
    sleep 5
    {
    t internet https://deb.debian.org/
    t host-alias http://10.99.0.2:2283/api/server/ping
    t host-lan-ip http://HOSTIP:2283/api/server/ping
    t lan http://10.0.2.2:22/
    t tailscale http://100.100.100.100/
    echo PROBE done
    } | while read -r line; do echo "\$line" > /dev/kmsg; done
EOF
  vm_copy "$vm" "$RUN/probe.yaml" /tmp/probe.yaml
  vm_ssh "$vm" 'sed -i "s/HOSTIP/$(ip -4 route get 1.1.1.1 | sed -nE "s/.* src ([0-9.]+).*/\1/p")/" /tmp/probe.yaml
    sudo lunchbox vm add demo --cpus 1 --memory 512M --disk 4G --cloud-init /tmp/probe.yaml' > "$RUN/$vm-vm-add.log" 2>&1 || tail -20 "$RUN/$vm-vm-add.log"
  check "running, in vms.slice" vm_ssh "$vm" '[[ $(systemctl is-active lunchbox-vm@demo) == active && $(systemctl show -P Slice lunchbox-vm@demo) == vms.slice ]]'
  check "its console password shown once" grep -qE "password: +[A-Za-z0-9-]{20,}" "$RUN/$vm-vm-add.log"
  check "the password not kept on the box" vm_ssh "$vm" '! sudo test -e /var/lib/lunchbox-vm/demo/user-data'
  vm_ssh "$vm" 'for i in $(seq 120); do sudo grep -q "PROBE done" /var/lib/lunchbox-vm/demo/console.log 2>/dev/null && break; sleep 5; done
    sudo grep -a PROBE /var/lib/lunchbox-vm/demo/console.log' > "$RUN/$vm-probe.log" 2>&1 || true
  probe() { grep -aqE "PROBE $1 $2" "$RUN/$vm-probe.log"; }
  check "the VM reaches the internet" probe internet '(200|30.)'
  check "but not the box" probe host-alias 000
  check "nor the box's LAN address" probe host-lan-ip 000
  check "nor the LAN" probe lan 000
  check "nor the tailnet" probe tailscale 000
  check "a login prompt on its console" vm_ssh "$vm" 'for i in $(seq 60); do sudo grep -aq "login:" /var/lib/lunchbox-vm/demo/console.log && exit 0; sleep 5; done; exit 1'
  check "lunchbox vm list shows it" vm_ssh "$vm" 'sudo lunchbox vm list | grep -qE "^demo +1 +512M +4G +active"'
  check "stop shuts it down cleanly" vm_ssh "$vm" 'sudo lunchbox vm stop demo && [[ $(systemctl is-active lunchbox-vm@demo) == inactive ]] && sudo grep -aq "reboot: Power down" /var/lib/lunchbox-vm/demo/console.log'
  check "every app healthy" vm_ssh "$vm" 'sudo lunchbox health'
  vm_ssh "$vm" 'echo demo | sudo lunchbox vm remove demo --delete-data' >> "$RUN/$vm-vm-add.log" 2>&1 || true
  check "remove deletes it when asked" vm_ssh "$vm" '! sudo test -e /var/lib/lunchbox-vm/demo'
}


# --- moving a guides-built server onto Lunchbox (DESIGN.md §12 and §10, "VM: import") ------------------

scenario_import() {
  local a=lunchbox-test-ga b=lunchbox-test-im
  vm_prepare
  make_release || return 1
  img() { jq -r ".apps.$1.images.$2" "$RUN/stable.json"; }
  say "VM $a: a server built the guides' way, with test data"
  VMS+=("$a")
  vm_up "$a" 2239
  vm_copy "$a" tests/vm/guides-server.sh /tmp/guides-server.sh
  vm_copy "$a" tests/vm/box-data.sh /tmp/box-data.sh
  vm_ssh "$a" "sudo install -m 755 /tmp/guides-server.sh /tmp/box-data.sh /root/ &&
    sudo NC_APP='$(img nextcloud app)' NC_DB='$(img nextcloud db)' NC_REDIS='$(img nextcloud redis)' \
      IM_SERVER='$(img immich server)' IM_PG='$(img immich postgres)' IM_REDIS='$(img immich redis)' ND='$(img navidrome navidrome)' \
      /root/guides-server.sh" > "$RUN/$a-build.log" 2>&1 || { tail -30 "$RUN/$a-build.log"; FAIL=$((FAIL + 1)); return 1; }
  grep -E "^\(|seeded" "$RUN/$a-build.log" | sed 's/^/  /'
  vm_ssh "$a" 'sudo tar -C /root -cf - test-data' > "$RUN/test-data.tar"
  vm_ssh "$a" 'sudo poweroff' || true
  sleep 10
  mv "$(_vm_dir "$a")/data.qcow2" "$RUN/guides-data.qcow2"
  vm_down "$a"

  say "VM $b: Lunchbox installed on a fresh SSD, with the guides' HDD"
  VMS+=("$b")
  LB_TEST_DATA_DISK=$RUN/guides-data.qcow2 vm_up "$b" 2240
  install_box "$b" $'DOMAIN=lunchbox-test.invalid\nTAILSCALE=off' || { FAIL=$((FAIL + 1)); return 1; }
  check "install sees the guides' disk and stops before the apps" grep -q "run lunchbox import --from-guides" "$RUN/$b-install.log"
  check "the HDD untouched" vm_ssh "$b" '[[ $(stat -c %u /srv/lunchbox/data/photos) == 100000 && $(stat -c %u /srv/lunchbox/data/files) == 100033 ]]'
  check "no apps started" vm_ssh "$b" '[[ -z $(sudo docker ps -q) ]]'

  say "lunchbox import --from-guides"
  local start=$SECONDS
  vm_ssh "$b" 'sudo lunchbox import --from-guides' > "$RUN/$b-import.log" 2>&1 || tail -30 "$RUN/$b-import.log"
  echo "  import took $(( (SECONDS - start) / 60 )) min $(( (SECONDS - start) % 60 )) s"
  check "the undo script written" vm_ssh "$b" 'sudo bash -n /srv/lunchbox/data/.lunchbox-import/undo.sh'
  check "owners back to normal" vm_ssh "$b" '
    [[ $(stat -c %u /srv/lunchbox/data/photos) == 0 && $(stat -c %u /srv/lunchbox/data/files) == 33 ]] &&
    ! sudo find /srv/lunchbox/data/photos /srv/lunchbox/data/files -uid +99999 | grep -q .'
  check "every app healthy, Navidrome too" vm_ssh "$b" 'sudo lunchbox health | grep -qx "navidrome ok" && sudo lunchbox health'
  vm_ssh "$b" 'sudo tar -C /root -xf -' < "$RUN/test-data.tar"
  vm_copy "$b" tests/vm/box-data.sh /tmp/box-data.sh
  vm_ssh "$b" 'sudo install -m 755 /tmp/box-data.sh /root/'
  check "every photo and file there, byte for byte" vm_ssh "$b" 'sudo /root/box-data.sh verify'
  check "the guides' Nextcloud users kept" vm_ssh "$b" 'sudo docker exec -u www-data nextcloud php occ user:list | grep -q guides-admin'
  check "Navidrome's users kept" vm_ssh "$b" '
    curl -fs -H "Content-Type: application/json" http://127.0.0.1:4533/auth/login -d "{\"username\":\"guides-admin\",\"password\":\"guides-test-only-1\"}" | jq -e .token >/dev/null'
  check "Lunchbox's Immich key works" vm_ssh "$b" '
    curl -fs -H "x-api-key: $(sudo cat /etc/lunchbox/secrets/immich-api-key)" http://127.0.0.1:2283/api/server/statistics | jq -e ".photos == 20" >/dev/null'
  check "the Immich admin's new password shown once" grep -q "now has the password" "$RUN/$b-import.log"
  check "the old database passwords gone" vm_ssh "$b" '! sudo grep -q guides-test-only /srv/lunchbox/state/apps/nextcloud/html/config/config.php'
  check "install afterwards changes nothing" install_unchanged "$b"
  check "an import twice is refused" vm_ssh "$b" '! sudo lunchbox import --from-guides 2>/dev/null'

  say "lunchbox import --undo"
  vm_ssh "$b" 'sudo lunchbox import --undo' > "$RUN/$b-undo.log" 2>&1 || tail -20 "$RUN/$b-undo.log"
  check "owners as the guides had them" vm_ssh "$b" '
    [[ $(stat -c %u /srv/lunchbox/data/photos) == 100000 && $(stat -c %u /srv/lunchbox/data/files) == 100033 ]] &&
    ! sudo find /srv/lunchbox/data/photos /srv/lunchbox/data/files \( -uid 0 -o -uid 33 \) | grep -q .'
  check "the apps stopped" vm_ssh "$b" '[[ -z $(sudo docker ps -q --filter label=lunchbox.app) ]]'
}

# --- family members, admin logins, the support switch and release (DESIGN.md §3, §7) -------------------

# as_support <vm> [command]: SSH in as Matt would, with the support key, as the lunchbox user.
as_support() {
  local vm=$1
  shift
  ssh -q -i "$RUN/support-key" -p "$(_vm_port "$vm")" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=5 -o BatchMode=yes lunchbox@127.0.0.1 "${@:-true}"
}
can_login() { vm_ssh "$1" "sudo /root/accounts.sh login $2 '$3' '$4'"; }
support_shut() { ! as_support "$1"; }
as_owner() { # <vm>: logs in with the owner's own key
  ssh -q -i "$RUN/owner-key" -p "$(_vm_port "$1")" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=5 -o BatchMode=yes lunchbox@127.0.0.1 true
}
reinstall_then_shut() { vm_ssh "$1" 'sudo lunchbox install' >/dev/null 2>&1; support_shut "$1"; }
release_unconfirmed_refused() { ! vm_ssh "$1" 'sudo lunchbox release --report off --updates stop' >/dev/null 2>&1; }
bob_signs_in() { can_login "$1" nextcloud bob "$2" && can_login "$1" immich bob@test.invalid "$2"; }
admin_login() { # <vm> <app>: "login password" from lunchbox admin-login
  vm_ssh "$1" "sudo lunchbox admin-login $2 2>/dev/null" | sed -n 's/^.* admin login: //p; s/^Password: //p' | paste -sd' '
}

scenario_support() {
  local vm=lunchbox-test-sp app login pw
  vm_prepare
  make_release || return 1
  ssh-keygen -q -t ed25519 -N '' -C support-test -f "$RUN/support-key"
  ssh-keygen -q -t ed25519 -N '' -C owner-test -f "$RUN/owner-key"
  say "fresh VM: $vm, a sold box (support keys and the lunchbox user, as the stick sets up), extras on"
  VMS+=("$vm")
  vm_up "$vm" 2241
  vm_copy "$vm" "$RUN/support-key.pub" /tmp/support-keys
  vm_ssh "$vm" 'sudo useradd -m -s /bin/bash -G sudo lunchbox && sudo passwd -l lunchbox >/dev/null &&
    sudo install -D -m 644 /tmp/support-keys /etc/lunchbox/support-keys'
  install_box "$vm" $'DOMAIN=lunchbox-test.invalid\nTAILSCALE=off\nEXTRAS=navidrome jellyfin' || { FAIL=$((FAIL + 1)); return 1; }
  vm_copy "$vm" tests/vm/accounts.sh /tmp/accounts.sh
  vm_ssh "$vm" 'sudo install -m 755 /tmp/accounts.sh /root/'
  check "every app healthy" vm_ssh "$vm" 'sudo lunchbox health'
  check "support on: Matt's key logs in as lunchbox" as_support "$vm"
  check "no password logins, no root logins" vm_ssh "$vm" 'sudo sshd -T | grep -qx "passwordauthentication no" && sudo sshd -T | grep -qx "permitrootlogin no"'
  check "the heartbeat says support: on" vm_ssh "$vm" 'sudo lunchbox heartbeat --print 2>/dev/null | jq -e ".support == \"on\"" >/dev/null'

  say "family members"
  printf 'ana-test-only-1\n' | vm_ssh "$vm" 'sudo lunchbox family add ana --name "Ana Test" --email ana@test.invalid' \
    > "$RUN/$vm-family.log" 2>&1 || tail -20 "$RUN/$vm-family.log"
  check "Ana signs in to Immich with her email" can_login "$vm" immich ana@test.invalid ana-test-only-1
  for app in nextcloud navidrome jellyfin; do
    check "Ana signs in to $app as ana" can_login "$vm" "$app" ana ana-test-only-1
  done
  check "her Immich storage label is ana, and she isn't an admin" vm_ssh "$vm" '
    sudo /root/accounts.sh immich-user ana@test.invalid | jq -e ".storageLabel == \"ana\" and .isAdmin == false" >/dev/null'
  # Files, and the journal apart from sudo's record of this test's own commands (which carry it).
  check "her password isn't written down anywhere" vm_ssh "$vm" '
    ! sudo grep -rq ana-test-only-1 /etc /var/lib/lunchbox 2>/dev/null &&
    ! sudo journalctl -q --no-pager | grep -v " sudo\[" | grep -q ana-test-only-1'
  vm_ssh "$vm" 'sudo lunchbox family add bob --name "Bob Test" --email bob@test.invalid --later' > "$RUN/$vm-family-later.log" 2>&1 || true
  pw=$(sed -n 's/^One-off password for Bob Test: //p' "$RUN/$vm-family-later.log")
  check "--later: a one-off password, shown once" test -n "$pw"
  check "Bob signs in with it" bob_signs_in "$vm" "$pw"
  check "  …must change it at first sign-in" vm_ssh "$vm" '
    sudo /root/accounts.sh immich-user bob@test.invalid | jq -e ".shouldChangePassword == true" >/dev/null'
  check "the family list" vm_ssh "$vm" 'sudo lunchbox family list | grep -q "^ana" && sudo lunchbox family list | grep -q "^bob"'

  vm_ssh "$vm" 'sudo lunchbox family remove ana' > "$RUN/$vm-family-remove.log" 2>&1 || tail -20 "$RUN/$vm-family-remove.log"
  check "removed: Ana can't sign in to Immich" vm_ssh "$vm" '! sudo /root/accounts.sh login immich ana@test.invalid ana-test-only-1'
  for app in nextcloud navidrome jellyfin; do
    check "removed: Ana can't sign in to $app" vm_ssh "$vm" "! sudo /root/accounts.sh login $app ana ana-test-only-1"
  done
  check "  …but her Immich account is kept, for ten years" vm_ssh "$vm" '
    sudo /root/accounts.sh immich-user ana@test.invalid | jq -e ".deletedAt != null" >/dev/null'
  printf 'ana-test-only-2\n' | vm_ssh "$vm" 'sudo lunchbox family add ana --name "Ana Test" --email ana@test.invalid' \
    > "$RUN/$vm-family-back.log" 2>&1 || tail -20 "$RUN/$vm-family-back.log"
  for app in immich nextcloud navidrome jellyfin; do
    login=ana; [[ $app == immich ]] && login=ana@test.invalid
    check "added again: Ana back in $app" can_login "$vm" "$app" "$login" ana-test-only-2
  done

  say "one-off admin logins"
  for app in immich nextcloud collabora navidrome jellyfin; do
    read -r login pw <<<"$(admin_login "$vm" "$app")"
    check "admin-login $app works ($login)" can_login "$vm" "$app" "$login" "$pw"
  done
  read -r login pw <<<"$(admin_login "$vm" immich)"
  sleep 1
  admin_login "$vm" immich >/dev/null
  check "a second Immich admin-login ends the first one's password" vm_ssh "$vm" "! sudo /root/accounts.sh login immich '$login' '$pw'"

  say "the support switch, and an owner key of the family's own"
  check "no owner key yet: it can't log in" eval '! as_owner "$vm"'
  vm_ssh "$vm" 'sudo lunchbox owner-key add' < "$RUN/owner-key.pub" > "$RUN/$vm-owner.log" 2>&1
  check "owner key added: it logs in" as_owner "$vm"
  check "the heartbeat counts one owner key" vm_ssh "$vm" 'sudo lunchbox heartbeat --print 2>/dev/null | jq -e ".owner_keys == 1" >/dev/null'
  vm_ssh "$vm" 'sudo lunchbox support off --by test' > "$RUN/$vm-support.log" 2>&1
  check "off: Matt's key no longer logs in" support_shut "$vm"
  check "off: the owner's key still logs in" as_owner "$vm"
  check "off: support-login refused" vm_ssh "$vm" '! sudo lunchbox support-login immich'
  check "off: the heartbeat says so, and isn't failing for it" vm_ssh "$vm" '
    sudo lunchbox heartbeat --print 2>/dev/null | jq -e ".support == \"off\" and (.problems | map(select(test(\"support\"))) | length == 0)" >/dev/null'
  check "off: a re-install leaves it off" reinstall_then_shut "$vm"
  vm_ssh "$vm" 'sudo lunchbox support on --by test' >> "$RUN/$vm-support.log" 2>&1
  check "on again: Matt's key logs in" as_support "$vm"

  say "lunchbox release"
  check "release refuses without a confirmation" release_unconfirmed_refused "$vm"
  vm_ssh "$vm" 'sudo lunchbox release --report off --updates stop --yes' > "$RUN/$vm-release.log" 2>&1
  check "released: Matt's key no longer logs in" support_shut "$vm"
  check "released: the keys are gone from the box" vm_ssh "$vm" '! sudo test -e /etc/lunchbox/support-keys && ! sudo grep -rq support-test /etc/ssh'
  check "released: support can't be turned on again" vm_ssh "$vm" '! sudo lunchbox support on'
  check "released: updates stopped, and a re-install keeps them stopped" vm_ssh "$vm" '
    ! systemctl is-enabled -q lunchbox-update.timer && sudo lunchbox install >/dev/null 2>&1 && ! systemctl is-enabled -q lunchbox-update.timer'
  check "released: the backup and heartbeat timers carry on" vm_ssh "$vm" 'systemctl is-enabled -q lunchbox-backup.timer && systemctl is-enabled -q lunchbox-heartbeat.timer'
  check "released: the family can still sign in" can_login "$vm" nextcloud ana ana-test-only-2
  check "released: the owner's key still logs in" as_owner "$vm"
  vm_ssh "$vm" 'sudo lunchbox owner-key remove 1' >> "$RUN/$vm-owner.log" 2>&1
  check "owner key removed: it no longer logs in" eval '! as_owner "$vm"'
}

# --- handover and the support panel (DESIGN.md §3, §7) ----------------------------------------------------

# panel <vm> <curl args…>: the support panel, from inside the VM (it listens on 127.0.0.1 only).
# P=<path> picks the page (default /).
panel() { local vm=$1; shift; vm_ssh "$vm" "curl -s -b /tmp/jar -c /tmp/jar $* http://127.0.0.1:8101/${P:-}"; }
panel_unset() { panel "$1" | grep -q "hasn.t been set up yet"; }
panel_refuses_wrong() { [[ $(P=login panel "$1" -o /dev/null -w '%{http_code}' -d password=wrong-password-1) == 401 ]]; }
panel_home_ok() {
  local out
  out=$(panel "$1")
  [[ $out == *"Everything is working"* && $out == *ana@test.invalid* && $out == *"Support access is on"* ]]
}
ana_signs_in() { can_login "$1" immich ana@test.invalid ana-test-only-1 && can_login "$1" nextcloud ana ana-test-only-1; }
sheet_printed() {
  grep -q 'Test Family Cloud: handover sheet' "$1" && grep -q 'Ana Test: Photos ana@test.invalid, other apps ana' "$1" &&
    grep -q 'https://lunchbox-test.invalid:8001' "$1"
}
panel_csrf() { panel "$1" | sed -nE 's/.*name="csrf" value="([^"]+)".*/\1/p' | head -1; }
handover_again_asks_nothing() {
  vm_ssh "$1" 'sudo lunchbox handover < /dev/null' > "$RUN/$1-handover-2.log" 2>&1 &&
    [[ $(grep -c "done already" "$RUN/$1-handover-2.log") == 5 ]]
}

scenario_handover() {
  local vm=lunchbox-test-ho share=$LB_TEST_WORK/offsite pw t
  vm_prepare
  make_release || return 1
  rm -rf "$share"; mkdir -p "$share"
  ssh-keygen -q -t ed25519 -N '' -C support-test -f "$RUN/support-key"
  ssh-keygen -q -t ed25519 -N '' -C owner-test -f "$RUN/owner-key"
  say "fresh VM: $vm, a sold box before handover; a folder on the laptop stands in for B2"
  VMS+=("$vm")
  LB_TEST_SHARE=$share vm_up "$vm" 2242
  vm_copy "$vm" "$RUN/support-key.pub" /tmp/support-keys
  vm_ssh "$vm" 'sudo useradd -m -s /bin/bash -G sudo lunchbox && sudo install -D -m 644 /tmp/support-keys /etc/lunchbox/support-keys'
  install_box "$vm" $'DOMAIN=lunchbox-test.invalid\nTAILSCALE=off' || { FAIL=$((FAIL + 1)); return 1; }
  vm_mount_offsite "$vm"
  vm_copy "$vm" tests/vm/accounts.sh /tmp/accounts.sh
  vm_ssh "$vm" 'sudo install -m 755 /tmp/accounts.sh /root/'
  check "the panel is running, and asks for a password it doesn't have yet" panel_unset "$vm"

  say "lunchbox handover, answered as a family would"
  # Ana types her password; Bob takes a one-off one; then the panel's password; the backup needs no answers.
  printf '%s\n' y "Ana Test" ana@test.invalid "" "" ana-test-only-1 \
                y "Bob Test" bob@test.invalid "" later \
                n panel-test-only-1 |
    vm_ssh "$vm" 'sudo lunchbox handover --folder /mnt/offsite' > "$RUN/$vm-handover.log" 2>&1 || tail -30 "$RUN/$vm-handover.log"
  check "handover finished" grep -q "handover: done" "$RUN/$vm-handover.log"
  check "Ana signs in to Immich and Nextcloud" ana_signs_in "$vm"
  pw=$(sed -n 's/^ *One-off password for Bob Test: //p' "$RUN/$vm-handover.log")
  check "Bob's one-off password works" bob_signs_in "$vm" "$pw"
  check "the backup is set up; its first upload read back" grep -q "read back correctly" "$RUN/$vm-handover.log"
  check "the sheet printed: addresses, Ana, the panel" sheet_printed "$RUN/$vm-handover.log"
  check "the sheet kept on the box holds no passwords" vm_ssh "$vm" "
    sudo test -s /etc/lunchbox/handover-sheet.txt && ! sudo grep -qE 'ana-test-only|panel-test-only|$pw' /etc/lunchbox/handover-sheet.txt"
  check "no family or panel password written down anywhere" vm_ssh "$vm" '! sudo grep -rqE "ana-test-only|panel-test-only" /etc /var/lib/lunchbox 2>/dev/null'
  check "running handover again asks nothing" handover_again_asks_nothing "$vm"

  say "the support panel"
  check "a wrong password is refused" panel_refuses_wrong "$vm"
  P=login panel "$vm" -o /dev/null -d password=panel-test-only-1 >/dev/null
  check "signed in: every app working, Ana listed, support on" panel_home_ok "$vm"
  t=$(panel_csrf "$vm")
  P=support panel "$vm" -o /dev/null -d "csrf=$t" -d to=off >/dev/null
  check "turning support off in the panel turns it off" vm_ssh "$vm" 'sudo lunchbox support status | grep -qx "support: off"'
  check "  …and Matt's key no longer logs in" support_shut "$vm"
  P=support panel "$vm" -o /dev/null -d "csrf=$t" -d to=on >/dev/null
  check "on again from the panel" as_support "$vm"
  P=family/add panel "$vm" -o /dev/null -d "csrf=$t" --data-urlencode "'name=Cara Test'" -d email=cara@test.invalid -d username=cara \
    -d password=cara-test-only-1 -d password2=cara-test-only-1 >/dev/null
  check "a family member added in the panel signs in" can_login "$vm" nextcloud cara cara-test-only-1
  check "install afterwards changes nothing" install_unchanged "$vm"
}

# --- the installer stick (DESIGN.md §3 "Two ways in", §10 "VM: install") ----------------------------------

# wait_until <seconds> <command…>
wait_until() {
  local limit=$1 start=$SECONDS
  shift
  until "$@" >/dev/null 2>&1; do (( SECONDS - start < limit )) || return 1; sleep 20; done
}
stick_firstboot_done() { stick_ssh "$1" '! test -e /var/lib/lunchbox-firstboot/pending'; }

# build_test_stick: the release, the test manifest and key, the test SSH key as support's; no Tailscale
# key. Writes $RUN/stick.iso.
build_test_stick() {
  local t
  command -v xorriso >/dev/null || { echo "  FAIL  needs xorriso and debian-keyring (sudo apt install xorriso debian-keyring)"; FAIL=$((FAIL + 1)); return 1; }
  t=$RUN/stick
  mkdir -p "$t/lunchbox"
  tar -xf "$RUN/lunchbox.tar" -C "$t/lunchbox"
  tar -czf "$RUN/release.tar.gz" -C "$t" lunchbox
  printf '%s\n' DOMAIN=lunchbox-test.invalid TAILSCALE=off TZ=Australia/Perth FAMILY_NAME=Test PHONE_REGION=AU \
    MANIFEST_PUBKEYS=/etc/lunchbox/test.pub > "$RUN/stick-box.env"
  say "a test stick: the release, the test manifest and key, the test SSH key as support's; no Tailscale key"
  installer/build-iso.sh --support-keys "$LB_TEST_KEY.pub" --no-tailscale --release "$RUN/release.tar.gz" \
    --test-manifest "$RUN/stable.json" --test-pubkey "$RUN/test.pub" --box-env "$RUN/stick-box.env" --serial \
    --out "$RUN/stick.iso" > "$RUN/build-iso.log" 2>&1 || { tail -20 "$RUN/build-iso.log"; FAIL=$((FAIL + 1)); return 1; }
  check "the stick built" test -s "$RUN/stick.iso"
}

scenario_stick() {
  local vm=lunchbox-test-st
  vm_prepare
  make_release || return 1
  build_test_stick || return 1

  say "an empty UEFI machine, two disks, booted from the stick: nobody touches it"
  VMS+=("$vm")
  vm_up_stick "$vm" 2243 "$RUN/stick.iso"
  local start=$SECONDS
  check "Debian installed itself, and support's key logs in" wait_until 3600 stick_ssh "$vm" true
  echo "  Debian's install took $(( (SECONDS - start) / 60 )) min"
  check "the first-boot install finished" wait_until 5400 stick_firstboot_done "$vm"
  echo "  install to the end of first boot took $(( (SECONDS - start) / 60 )) min"
  stick_ssh "$vm" 'sudo cat /var/log/lunchbox-firstboot.log' > "$RUN/$vm-firstboot.log" 2>&1 || true
  # The installer and first boot write to the serial console; kept, as the VM's folder isn't.
  cp "$(_vm_dir "$vm")/console.log" "$RUN/$vm-console.log" 2>/dev/null || true
  check "every app healthy" stick_ssh "$vm" 'sudo lunchbox health'
  check "the system on the smaller disk (the SSD), app state in its own Btrfs partition there" stick_ssh "$vm" '
    root=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)"); st=$(readlink -f /dev/disk/by-partlabel/lunchbox-state)
    [[ $root == vda && $(lsblk -no PKNAME "$st") == vda && $(lsblk -no FSTYPE "$st") == btrfs ]] &&
    findmnt -no SOURCE /srv/lunchbox/state | grep -q "^$st"'
  check "photos and files on the larger disk (the HDD), ext4" stick_ssh "$vm" '
    src=$(readlink -f "$(findmnt -no SOURCE /srv/lunchbox/data)"); [[ $src == /dev/vdb && $(lsblk -dno FSTYPE "$src") == ext4 ]]'
  check "booted with UEFI" stick_ssh "$vm" 'test -d /sys/firmware/efi'
  check "the lunchbox user has no password; root has none either" stick_ssh "$vm" '
    [[ $(sudo passwd -S lunchbox | cut -d" " -f2) =~ ^(L|NP)$ && $(sudo passwd -S root | cut -d" " -f2) =~ ^(L|NP)$ ]]'
  check "no password or root logins over SSH" stick_ssh "$vm" 'sudo sshd -T | grep -qx "passwordauthentication no" && sudo sshd -T | grep -qx "permitrootlogin no"'
  check "support is on, with the stick's keys" stick_ssh "$vm" 'sudo lunchbox support status | grep -qx "support: on"'
  check "box.env from the stick: channel, disks, the test's extras" stick_ssh "$vm" '
    sudo grep -qx CHANNEL=stable /etc/lunchbox/box.env && sudo grep -qx STATE_DEVICE=/dev/disk/by-partlabel/lunchbox-state /etc/lunchbox/box.env &&
    sudo grep -q "^DATA_DEVICE=/dev/" /etc/lunchbox/box.env && sudo grep -qx FAMILY_NAME=Test /etc/lunchbox/box.env'
  check "install again changes nothing" stick_ssh "$vm" 'sudo lunchbox install 2>&1 | grep -q "nothing to do"'
  stick_ssh "$vm" 'sudo systemctl reboot' || true
  sleep 30
  check "after a reboot: everything back, and first boot doesn't run again" wait_until 600 stick_ssh "$vm" '
    sudo lunchbox health && ! test -e /var/lib/lunchbox-firstboot/pending &&
    [[ $(sudo grep -c "first boot: installing" /var/log/lunchbox-firstboot.log) == 1 ]]'
}

# The stick over an old Proxmox SSD (Matt's server, 23 Dec 2026): a GPT disk with BIOS boot, an EFI
# partition and an LVM volume group "pve" holding swap, root and a thin pool with a container's disk.
scenario_stick_proxmox() {
  local px=lunchbox-test-px vm=lunchbox-test-sp start
  vm_prepare
  make_release || return 1
  build_test_stick || return 1

  say "VM $px: an SSD laid out as Proxmox lays it out"
  VMS+=("$px")
  qemu-img create -q -f qcow2 "$RUN/px-ssd.qcow2" 100G
  LB_TEST_DATA_DISK=$RUN/px-ssd.qcow2 vm_up "$px" 2244
  vm_ssh "$px" 'set -e
    sudo apt-get update -q >/dev/null
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q lvm2 thin-provisioning-tools dosfstools >/dev/null
    printf "label: gpt\n,1007K,21686148-6449-6E6F-744E-656564454649\n,1G,U\n,,E6D6D379-F507-44C2-A23C-238F2A3DF928\n" | sudo sfdisk -q /dev/vdc
    sudo udevadm settle
    sudo mkfs.vfat -n EFI /dev/vdc2 >/dev/null
    sudo pvcreate -q /dev/vdc3 && sudo vgcreate -q pve /dev/vdc3
    sudo lvcreate -q -L 4G -n swap pve && sudo lvcreate -q -L 20G -n root pve
    sudo lvcreate -q -l 80%FREE -T pve/data
    sudo lvcreate -q -V 8G -T pve/data -n vm-100-disk-0
    sudo mkswap -q /dev/pve/swap >/dev/null && sudo mkfs.ext4 -q /dev/pve/root && sudo mkfs.ext4 -q /dev/pve/vm-100-disk-0
    sudo lvs --noheadings -o lv_name,segtype pve' > "$RUN/$px-build.log" 2>&1 ||
    { tail -20 "$RUN/$px-build.log"; FAIL=$((FAIL + 1)); return 1; }
  check "the Proxmox layout made (a thin pool and its disk)" grep -q "vm-100-disk-0 *thin" "$RUN/$px-build.log"
  vm_ssh "$px" 'sudo vgchange -q -an pve >/dev/null; sudo poweroff' || true
  sleep 10
  mv "$(_vm_dir "$px")/data.qcow2" "$RUN/px-ssd.qcow2"
  vm_down "$px"

  say "that SSD in a UEFI machine with an empty HDD, booted from the stick: nobody touches it"
  VMS+=("$vm")
  LB_TEST_SSD=$RUN/px-ssd.qcow2 vm_up_stick "$vm" 2245 "$RUN/stick.iso"
  start=$SECONDS
  check "Debian installed itself over the Proxmox SSD, and support's key logs in" wait_until 1800 stick_ssh "$vm" true
  echo "  Debian's install took $(( (SECONDS - start) / 60 )) min"
  cp "$(_vm_dir "$vm")/console.log" "$RUN/$vm-console.log" 2>/dev/null || true
  check "no LVM left on the SSD" stick_ssh "$vm" '! sudo vgs pve >/dev/null 2>&1'
  check "the first-boot install finished" wait_until 5400 stick_firstboot_done "$vm"
}

case ${1:-} in
  install) shift; scenario_install "$@" || true ;;
  tailscale) scenario_tailscale || true ;;
  update)  scenario_update || true ;;
  backup)  scenario_backup || true ;;
  extras)  scenario_extras || true ;;
  isolation) scenario_isolation || true ;;
  import)  scenario_import || true ;;
  support) scenario_support || true ;;
  handover) scenario_handover || true ;;
  stick)   scenario_stick || true ;;
  stick-proxmox) scenario_stick_proxmox || true ;;
  check)   check_box "$2" ;;   # the checks alone, on a VM that's already installed (for development)
  *) sed -n '2,18s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
say "$PASS passed, $FAIL failed (logs in $RUN)"
(( FAIL == 0 ))
