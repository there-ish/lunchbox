#!/bin/bash
# SUPERSEDED: this libvirt version boot-looped in the spike; vm-isolation2.sh is the approach that works (DESIGN.md §13).
# Spike only, run as root inside the spike VM. Tests DESIGN.md §2, level 3: an isolated KVM VM (the
# "public demo") that can reach the internet but not the LAN, the host, Tailscale or the family apps.
# Expects /tmp/debian-13-generic-amd64.qcow2 (copied in from the laptop).
set -euo pipefail
LOG=/root/spike-results.txt
say() { echo "== $*" | tee -a "$LOG"; }
KEY=/root/.ssh/demo
NET=192.168.122

apt-get install -y -qq qemu-system-x86 qemu-utils libvirt-daemon-system virtinst genisoimage nftables >/dev/null
systemctl enable --now libvirtd >/dev/null 2>&1 || true
virsh net-start default >/dev/null 2>&1 || true
say "nested KVM: $([[ -e /dev/kvm ]] && echo yes || echo NO)"

# 1. Cap all VMs together: libvirt puts them in machine.slice.
mkdir -p /etc/systemd/system/machine.slice.d
cat > /etc/systemd/system/machine.slice.d/lunchbox.conf <<'EOF'
[Slice]
MemoryMax=1536M
AllowedCPUs=3
CPUWeight=20
IOWeight=20
EOF
systemctl daemon-reload

# 2. The firewall: from the VM network, only the internet. Runs before libvirt's own rules.
cat > /etc/nftables.d-lunchbox-vm.nft <<EOF
table inet lunchbox_vm {
  chain forward {
    type filter hook forward priority -10; policy accept;
    ip saddr $NET.0/24 ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } counter drop
    iifname "virbr0" ip6 daddr { fc00::/7, fe80::/10 } counter drop
  }
  chain input {
    type filter hook input priority -10; policy accept;
    iifname "virbr0" ct state established,related accept   # replies to the host's own connections
    iifname "virbr0" udp dport { 53, 67 } accept
    iifname "virbr0" tcp dport 53 accept
    iifname "virbr0" counter drop
  }
}
EOF
nft delete table inet lunchbox_vm 2>/dev/null || true
nft -f /etc/nftables.d-lunchbox-vm.nft

# 3. The demo VM: 1 vCPU, 768 MB, its own disk, no shared folders.
[[ -f $KEY ]] || ssh-keygen -q -t ed25519 -N '' -f "$KEY"
mkdir -p /var/lib/libvirt/images/demo
cd /var/lib/libvirt/images/demo
[[ -f disk.qcow2 ]] || qemu-img create -q -f qcow2 -b /tmp/debian-13-generic-amd64.qcow2 -F qcow2 disk.qcow2 8G
cat > user-data <<EOF
#cloud-config
users:
  - name: demo
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys: ["$(cat "$KEY.pub")"]
EOF
virsh dominfo demo >/dev/null 2>&1 || virt-install -q --name demo --memory 768 --vcpus 1 --cpuset 3 --cpu host-model \
  --import --disk path=disk.qcow2,format=qcow2 --cloud-init user-data=user-data \
  --network network=default --osinfo debian13 --graphics none --noautoconsole
# virt-install's cloud-init first boot can leave the VM shut off afterwards; start it if so.
virsh domstate demo | grep -q running || virsh start demo >/dev/null
for _ in $(seq 60); do
  IP=$(virsh domifaddr demo 2>/dev/null | awk '/ipv4/{print $4}' | cut -d/ -f1 || true)
  [[ -n ${IP:-} ]] && ssh -q -i "$KEY" -o StrictHostKeyChecking=no -o ConnectTimeout=3 demo@"$IP" true 2>/dev/null && break
  sleep 5
done
say "demo VM up at $IP, in $(systemd-cgls --no-pager -u machine.slice | grep -c qemu) qemu process(es) under machine.slice"

# 4. What can it reach? ($NET.1 is this host; 10.0.2.2 is the laptop, standing in for the LAN.)
HOSTIP=$(ip -4 -o addr show dev "$(ip route show default | awk '{print $5}')" | awk '{print $4}' | cut -d/ -f1)
try() { ssh -q -i "$KEY" -o StrictHostKeyChecking=no demo@"$IP" "curl -s -o /dev/null -m 5 -w '%{http_code}' $1" 2>/dev/null || true; }
say "from the demo VM: internet (deb.debian.org) → $(try https://deb.debian.org/)"
say "from the demo VM: host's Immich on the bridge ($NET.1:2283) → $(try http://$NET.1:2283/api/server/ping) (000 = blocked)"
say "from the demo VM: host's Immich on its LAN address ($HOSTIP:2283) → $(try http://$HOSTIP:2283/api/server/ping)"
say "from the demo VM: laptop / LAN (10.0.2.2:22) → $(try http://10.0.2.2:22/)"
say "from the demo VM: host SSH ($NET.1:22) → $(try http://$NET.1:22/)"
say "firewall drop counters: $(nft list table inet lunchbox_vm | grep -o 'packets [0-9]*' | tr '\n' ' ')"
say "machine.slice cap: memory.max=$(( $(cat /sys/fs/cgroup/machine.slice/memory.max) / 1048576 )) MB, cpus=$(cat /sys/fs/cgroup/machine.slice/cpuset.cpus.effective)"
