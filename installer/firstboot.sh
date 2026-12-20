#!/bin/bash
# Lunchbox installer, first boot: lunchbox install, once, as soon as the network is up (DESIGN.md §3).
# Run by lunchbox-firstboot.service while /var/lib/lunchbox-firstboot/pending exists. If the install
# fails (no network yet, a registry down), it's tried again: three times now, then at every boot until
# it works. Everything goes to /var/log/lunchbox-firstboot.log and the console.
set -uo pipefail
D=/var/lib/lunchbox-firstboot
exec > >(tee -a /var/log/lunchbox-firstboot.log) 2>&1

args=()
# A test stick carries its own manifest (its public key is named in box.env).
[[ -f /etc/lunchbox/manifest.json ]] && args=(--manifest /etc/lunchbox/manifest.json)

for try in 1 2 3; do
  for _ in $(seq 120); do curl -fsS -m 5 -o /dev/null https://deb.debian.org/ && break; sleep 5; done
  echo "Lunchbox first boot: installing (try $try of 3)"
  if /root/lunchbox-src/bin/lunchbox install "${args[@]}"; then
    rm -f "$D/pending"
    echo "Lunchbox first boot: done. This box is waiting for tools/new-box.sh."
    exit 0
  fi
  sleep $((try * 300))
done
echo "Lunchbox first boot: the install didn't finish; it's tried again at the next boot"
exit 1
