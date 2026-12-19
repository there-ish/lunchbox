#!/bin/bash
# Spike only: start, reach and remove a throwaway Debian 13 VM with QEMU/KVM, as the current user.
# Usage: spike/vm.sh up | ssh [cmd…] | copy <file> <dest> | down
# The VM has three disks, like a Lunchbox box: root (vda), "SSD" state (vdb), "HDD" data (vdc).
set -euo pipefail

WORK=${LUNCHBOX_SPIKE_DIR:-$HOME/.cache/lunchbox-spike}
BASE=$WORK/images/debian-13-generic-amd64.qcow2
VM=$WORK/vm
KEY=$WORK/key/id_ed25519
PORT=${SPIKE_SSH_PORT:-2222}
SSH=(ssh -q -i "$KEY" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
     -o ConnectTimeout=5 spike@127.0.0.1)

up() {
  if [[ -f $VM/qemu.pid ]] && kill -0 "$(cat "$VM/qemu.pid")" 2>/dev/null; then
    echo "already running (pid $(cat "$VM/qemu.pid"))"; return
  fi
  mkdir -p "$VM"
  [[ -f $VM/root.qcow2 ]]  || { qemu-img create -q -f qcow2 -b "$BASE" -F qcow2 "$VM/root.qcow2" 40G; }
  [[ -f $VM/state.qcow2 ]] || qemu-img create -q -f qcow2 "$VM/state.qcow2" 12G
  [[ -f $VM/data.qcow2 ]]  || qemu-img create -q -f qcow2 "$VM/data.qcow2" 20G
  cat > "$VM/user-data" <<EOF
#cloud-config
hostname: lunchbox-spike
users:
  - name: spike
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys: ["$(cat "$KEY.pub")"]
package_update: true
EOF
  printf 'instance-id: lunchbox-spike\nlocal-hostname: lunchbox-spike\n' > "$VM/meta-data"
  genisoimage -quiet -output "$VM/seed.iso" -volid cidata -joliet -rock "$VM/user-data" "$VM/meta-data"
  # -cpu host passes KVM nesting through, so the isolated-VM test can run a VM inside this one.
  qemu-system-x86_64 -enable-kvm -cpu host -smp 4 -m 7168 -name lunchbox-spike \
    -drive file="$VM/root.qcow2",if=virtio -drive file="$VM/state.qcow2",if=virtio \
    -drive file="$VM/data.qcow2",if=virtio -drive file="$VM/seed.iso",if=virtio,media=cdrom \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:"$PORT"-:22 \
    -display none -daemonize -pidfile "$VM/qemu.pid" -serial file:"$VM/console.log"
  echo -n "booting"
  for _ in $(seq 120); do
    if "${SSH[@]}" true 2>/dev/null; then echo " ready"; return; fi
    echo -n .; sleep 3
  done
  echo " timed out; see $VM/console.log"; exit 1
}

down() {
  if [[ -f $VM/qemu.pid ]]; then
    pid=$(cat "$VM/qemu.pid")
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 20); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -rf "$VM"
  echo "VM stopped and its disks removed"
}

case ${1:-} in
  up) up ;;
  down) down ;;
  ssh) shift; "${SSH[@]}" "$@" ;;
  copy) scp -q -i "$KEY" -P "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
          "$2" "spike@127.0.0.1:$3" ;;
  *) echo "usage: $0 up | ssh [cmd…] | copy <file> <dest> | down"; exit 2 ;;
esac
