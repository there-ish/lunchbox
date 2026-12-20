#!/bin/bash
# Spike only, run inside the spike VM as root: the box's Tailscale life cycle.
#   install          Tailscale from its Debian 13 apt repository
#   join <keyfile>   join the support tailnet with a tagged auth key, then delete the key file
#   report           tags, key expiry, tailnet and addresses, as Tailscale sees them
#   handover         leave the support tailnet and start a sign-in into the customer's tailnet;
#                    prints the sign-in link and returns (the sign-in finishes in the background)
set -euo pipefail

install_ts() {
  apt-get install -y -q curl jq
  curl -fsSL https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg \
    -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  curl -fsSL https://pkgs.tailscale.com/stable/debian/trixie.tailscale-keyring.list \
    -o /etc/apt/sources.list.d/tailscale.list
  apt-get update -q && apt-get install -y -q tailscale
  tailscale version | head -1
}

join() {
  local keyfile=$1
  tailscale up --auth-key="file:$keyfile" --hostname=lunchbox-spike
  shred -u "$keyfile"
  report
}

report() {
  tailscale status --json | jq '{
    backend: .BackendState,
    tailnet: .CurrentTailnet.Name,
    hostname: .Self.HostName,
    tags: .Self.Tags,
    key_expiry: (.Self.KeyExpiry // "none"),
    ips: .Self.TailscaleIPs }'
}

handover() {
  tailscale logout
  # --reset drops the support settings (the tag); a person, not a key, signs the box in this time.
  nohup tailscale up --reset --hostname=lunchbox-spike --timeout=15m > /root/ts-login.log 2>&1 &
  for _ in $(seq 30); do
    grep -o 'https://login.tailscale.com/[^ ]*' /root/ts-login.log && return
    sleep 1
  done
  echo "no sign-in link yet; see /root/ts-login.log"; exit 1
}

case ${1:-} in
  install) install_ts ;;
  join) join "$2" ;;
  report) report ;;
  handover) handover ;;
  *) echo "usage: $0 install | join <keyfile> | report | handover"; exit 2 ;;
esac
