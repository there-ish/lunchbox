#!/bin/bash
# Spike only, run as root inside the spike VM. DESIGN.md §2, level 3, second approach: the demo VM is a
# plain QEMU process run by a locked-down systemd service, with no bridge. Its network is QEMU's
# user-mode networking, so all its traffic leaves through the QEMU process, and systemd's per-service
# firewall (IPAddressDeny) blocks that process from the host, the LAN and Tailscale. The guest runs its
# reachability tests at boot (cloud-init) and prints them on its serial console, which we read here.
set -euo pipefail
LOG=/root/spike-results.txt
say() { echo "== $*" | tee -a "$LOG"; }
DIR=/var/lib/lunchbox-vm/demo
HOSTIP=$(ip -4 -o addr show dev "$(ip route show default | awk '{print $5}')" | awk '{print $4}' | cut -d/ -f1)

virsh destroy demo >/dev/null 2>&1 || true    # the earlier libvirt attempt, if still there
apt-get install -y -qq qemu-system-x86 qemu-utils genisoimage >/dev/null
systemctl stop lunchbox-vm@demo 2>/dev/null || true
rm -rf /var/lib/lunchbox-vm /var/lib/private/lunchbox-vm        # earlier runs
id lunchbox-vm >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin --groups kvm lunchbox-vm
mkdir -p "$DIR"
rm -f "$DIR/disk.qcow2" "$DIR/console.log"
cp /tmp/debian-13-generic-amd64.qcow2 "$DIR/base.qcow2"
qemu-img create -q -f qcow2 -b base.qcow2 -F qcow2 "$DIR/disk.qcow2" 8G

# What the guest tests at boot. 10.99.0.2 is QEMU's alias for "the host" in this guest's network; the
# host's own address and 10.0.2.2 (the laptop, standing in for the LAN) are reached through the QEMU
# process, as is a Tailscale-range address.
cat > "$DIR/user-data" <<EOF
#cloud-config
runcmd:
  - |
    # http code, then curl's exit code: 0 ok, 1/8 connected but not HTTP, 7 refused/blocked, 28 timed out
    t() { c=\$(curl -s -o /dev/null -m 6 -w '%{http_code}' "\$2"); printf 'SPIKE %s -> http %s, curl exit %s\n' "\$1" "\$c" "\$?"; }
    # A public resolver: DNS via the host would go to a private address, which the firewall blocks.
    rm -f /etc/resolv.conf; echo 'nameserver 9.9.9.9' > /etc/resolv.conf
    sleep 5
    {
    t internet https://deb.debian.org/
    t host-immich-via-alias http://10.99.0.2:2283/api/server/ping
    t host-immich-on-lan-ip http://$HOSTIP:2283/api/server/ping
    t laptop-ssh-as-lan http://10.0.2.2:22/
    t tailscale-range http://100.100.100.100/
    echo SPIKE done
    } | while read -r line; do echo "\$line" > /dev/kmsg; done   # the kernel log reaches the serial console
EOF
printf 'instance-id: demo\nlocal-hostname: demo\n' > "$DIR/meta-data"
genisoimage -quiet -output "$DIR/seed.iso" -volid cidata -joliet -rock "$DIR/user-data" "$DIR/meta-data"
chown -R lunchbox-vm:lunchbox-vm /var/lib/lunchbox-vm
chmod 700 /var/lib/lunchbox-vm

cat > /etc/systemd/system/lunchbox-vm@.service <<'EOF'
[Unit]
Description=Lunchbox isolated VM %i
[Service]
Slice=vms.slice
User=lunchbox-vm
Group=lunchbox-vm
SupplementaryGroups=kvm
ReadWritePaths=/var/lib/lunchbox-vm/%i
# Resources: fixed, and capped as a whole.
MemoryMax=1G
MemorySwapMax=0
AllowedCPUs=3
CPUWeight=20
IOWeight=20
# Network: the internet only. Applies to every socket the QEMU process opens, so to all guest traffic.
IPAddressDeny=localhost link-local multicast 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 fc00::/7
# Sandbox the QEMU process itself.
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
DeviceAllow=/dev/kvm rw
DevicePolicy=closed
ExecStart=/usr/bin/qemu-system-x86_64 -enable-kvm -cpu host -smp 1 -m 768 -name %i \
  -drive file=/var/lib/lunchbox-vm/%i/disk.qcow2,if=virtio \
  -drive file=/var/lib/lunchbox-vm/%i/seed.iso,if=virtio,media=cdrom \
  -nic user,model=virtio-net-pci,net=10.99.0.0/24 \
  -display none -serial file:/var/lib/lunchbox-vm/%i/console.log
EOF
cat > /etc/systemd/system/vms.slice <<'EOF'
[Slice]
MemoryMax=1536M
CPUWeight=20
EOF
mkdir -p /etc/systemd/system/lunchbox-vm@demo.service.d
if [[ ${1:-} == control ]]; then   # same VM with the network firewall off, to show what it blocks
  printf '[Service]\nIPAddressDeny=\n' > /etc/systemd/system/lunchbox-vm@demo.service.d/control.conf
  say "CONTROL RUN: firewall off"
else
  rm -f /etc/systemd/system/lunchbox-vm@demo.service.d/control.conf
fi
systemctl daemon-reload
systemctl restart lunchbox-vm@demo
say "demo VM service: $(systemctl is-active lunchbox-vm@demo), user $(ps -o user= -C qemu-system-x86_64 | head -1), slice $(systemctl show -p Slice --value lunchbox-vm@demo)"

for _ in $(seq 90); do grep -q 'SPIKE done' "$DIR/console.log" 2>/dev/null && break; sleep 2; done
{ grep -ao 'SPIKE .*' "$DIR/console.log" || true; } | tr -d '\r' | sed 's/^SPIKE /from the demo VM: /; ' | while read -r l; do say "$l"; done
say "memory now: $(( $(cat /sys/fs/cgroup/vms.slice/memory.current) / 1048576 )) MB in vms.slice (cap 1536)"
systemctl stop lunchbox-vm@demo
