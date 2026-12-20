#!/bin/bash
# VM tests (DESIGN.md §10). Runs on the laptop; needs qemu-system-x86, qemu-utils, genisoimage, KVM,
# minisign, jq and an internet connection (the VMs pull the real images).
#
#   tests/vm/run.sh install          install on a fresh VM, check it, re-run, reboot, check again
#   tests/vm/run.sh install --twice  …then a second fresh VM must give the same fingerprint
#   tests/vm/run.sh tailscale        install joining a real tailnet; apps over HTTPS (manual: needs a key)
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
make_release() {
  rm -rf "$RUN"
  mkdir -p "$RUN"
  minisign -G -W -p "$RUN/test.pub" -s "$RUN/test.key" >/dev/null
  tools/make-manifest.sh tests/vm/release-1.spec.json > "$RUN/stable.json" 2>"$RUN/make-manifest.log"
  minisign -S -s "$RUN/test.key" -m "$RUN/stable.json" -x "$RUN/stable.json.minisig" >/dev/null
  tar -cf "$RUN/lunchbox.tar" --exclude-vcs --exclude=./spike --exclude=./tests -C "$REPO" .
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
    for a in calendar contacts richdocuments; do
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
  make_release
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
  make_release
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
  check "the apps answer over HTTPS on the tailnet, from the box" vm_ssh "$vm" "
    for i in \$(seq 30); do curl -fsS -m 20 -o /dev/null https://$name:8443/api/server/ping && break; sleep 5; done
    curl -fsS -m 20 https://$name:8443/api/server/ping | grep -q pong &&
    curl -fsS -m 20 https://$name/status.php | grep -q '\"installed\":true' &&
    curl -fsS -m 20 https://$name:9443/hosting/discovery | grep -q wopi-discovery &&
    curl -fsS -m 20 -o /dev/null https://$name:8000/"
  check "the re-run makes no changes" vm_ssh "$vm" 'sudo lunchbox install 2>&1 | grep -q "nothing to do"'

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

case ${1:-} in
  install) shift; scenario_install "$@" || true ;;
  tailscale) scenario_tailscale || true ;;
  check)   check_box "$2" ;;   # the checks alone, on a VM that's already installed (for development)
  *) sed -n '2,10s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
say "$PASS passed, $FAIL failed (logs in $RUN)"
(( FAIL == 0 ))
