# shellcheck shell=bash
# VM helpers for the VM tests (DESIGN.md §10): throwaway Debian 13 VMs with plain QEMU/KVM, run as the
# current user, each with three disks like a box: root (vda), "SSD" state (vdb), "HDD" data (vdc).
# Every VM is removed by vm_down, which run.sh calls from a trap whether the tests pass or fail.

: "${LB_TEST_WORK:=$HOME/.cache/lunchbox-test}"
LB_TEST_IMAGE_URL=https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2
LB_TEST_IMAGE=$LB_TEST_WORK/images/debian-13-generic-amd64.qcow2
LB_TEST_KEY=$LB_TEST_WORK/key/id_ed25519

vm_prepare() {
  mkdir -p "$LB_TEST_WORK/images" "$LB_TEST_WORK/key"
  [[ -f $LB_TEST_IMAGE ]] || curl -fsSL -o "$LB_TEST_IMAGE" "$LB_TEST_IMAGE_URL"
  [[ -f $LB_TEST_KEY ]] || ssh-keygen -q -t ed25519 -N '' -f "$LB_TEST_KEY"
}

_vm_dir()  { echo "$LB_TEST_WORK/vms/$1"; }
_vm_port() { cat "$(_vm_dir "$1")/port"; }

vm_ssh() { # <name> <command…>
  local name=$1
  shift
  ssh -q -i "$LB_TEST_KEY" -p "$(_vm_port "$name")" -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o ServerAliveInterval=30 test@127.0.0.1 "$@"
}

vm_copy() { # <name> <local file> <remote path>
  scp -q -i "$LB_TEST_KEY" -P "$(_vm_port "$1")" -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null "$2" "test@127.0.0.1:$3"
}

vm_wait_ssh() { # <name> <seconds>
  local i
  for ((i = 0; i < $2; i += 3)); do
    vm_ssh "$1" true 2>/dev/null && return 0
    sleep 3
  done
  echo "VM $1: no SSH after $2 s; console log: $(_vm_dir "$1")/console.log" >&2
  return 1
}

# vm_up <name> <ssh port>: a fresh VM, booted and reachable over SSH. With LB_TEST_SHARE set, that
# folder on the laptop is shared into the VM as "offsite" (mount it with vm_mount_offsite). With
# LB_TEST_DATA_DISK set, that qcow2 is moved in as its data disk.
vm_up() {
  local name=$1 port=$2 dir
  dir=$(_vm_dir "$name")
  rm -rf "$dir"
  mkdir -p "$dir"
  echo "$port" > "$dir/port"
  qemu-img create -q -f qcow2 -b "$LB_TEST_IMAGE" -F qcow2 "$dir/root.qcow2" 40G
  qemu-img create -q -f qcow2 "$dir/state.qcow2" 20G
  if [[ -n ${LB_TEST_DATA_DISK:-} ]]; then mv "$LB_TEST_DATA_DISK" "$dir/data.qcow2"   # a disk from an earlier VM
  else qemu-img create -q -f qcow2 "$dir/data.qcow2" 30G; fi
  cat > "$dir/user-data" <<EOF
#cloud-config
hostname: $name
users:
  - name: test
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys: ["$(cat "$LB_TEST_KEY.pub")"]
EOF
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$name" "$name" > "$dir/meta-data"
  genisoimage -quiet -output "$dir/seed.iso" -volid cidata -joliet -rock "$dir/user-data" "$dir/meta-data"
  qemu-system-x86_64 -enable-kvm -cpu host -smp 4 -m "${LB_TEST_MEM:-7168}" -name "$name" \
    -drive file="$dir/root.qcow2",if=virtio -drive file="$dir/state.qcow2",if=virtio \
    -drive file="$dir/data.qcow2",if=virtio -drive file="$dir/seed.iso",if=virtio,media=cdrom \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:"$port"-:22 \
    ${LB_TEST_SHARE:+-virtfs "local,path=$LB_TEST_SHARE,mount_tag=offsite,security_model=mapped-xattr"} \
    -display none -daemonize -pidfile "$dir/qemu.pid" -serial file:"$dir/console.log"
  vm_wait_ssh "$name" 360 && vm_ssh "$name" 'sudo cloud-init status --wait >/dev/null'
}

# vm_reboot <name>: reboots and waits for SSH again.
vm_reboot() {
  vm_ssh "$1" 'sudo systemctl reboot' || true
  sleep 15
  vm_wait_ssh "$1" 360
}

# vm_down <name>: stops the VM and deletes its disks.
vm_down() {
  local dir pid
  dir=$(_vm_dir "$1")
  [[ -d $dir ]] || return 0
  if [[ -f $dir/qemu.pid ]]; then
    pid=$(cat "$dir/qemu.pid")
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 20); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -rf "$dir"
}

# vm_leftovers: names of any test VMs still running.
vm_leftovers() { pgrep -af 'qemu-system-x86_64.*-name lunchbox-test-' || true; }

# vm_mount_offsite <vm>: the laptop's shared folder at /mnt/offsite, standing in for the backup's B2
# bucket: it outlives the VM, so a second VM can restore from it.
vm_mount_offsite() {
  vm_ssh "$1" 'sudo mkdir -p /mnt/offsite && sudo mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144 offsite /mnt/offsite'
}

# ping_up <log> <port>: a stand-in for Healthchecks.io on the laptop (127.0.0.1; 10.0.2.2 from a VM).
ping_up() {
  python3 "$(dirname "${BASH_SOURCE[0]}")/ping-receiver.py" "$2" "$1" &
  echo $! > "$1.pid"
  sleep 1
}
ping_down() { [[ -f $1.pid ]] && kill "$(cat "$1.pid")" 2>/dev/null; rm -f "$1.pid"; }

# vm_up_stick <name> <ssh port> <iso>: a fresh, empty UEFI machine like a box (a 100 GB "SSD" and a 200 GB
# "HDD", no cloud image), booting the installer ISO. It installs itself; nothing waits for it here.
# Reached afterwards as the lunchbox user with the test key (the stick carries its public half).
vm_up_stick() {
  local name=$1 port=$2 iso=$3 dir
  dir=$(_vm_dir "$name")
  rm -rf "$dir"
  mkdir -p "$dir"
  echo "$port" > "$dir/port"
  # LB_TEST_SSD: a disk from an earlier VM as the SSD (an old Proxmox layout, say); else an empty one.
  if [[ -n ${LB_TEST_SSD:-} ]]; then mv "$LB_TEST_SSD" "$dir/ssd.qcow2"
  else qemu-img create -q -f qcow2 "$dir/ssd.qcow2" 100G; fi
  # Bigger than the SSD: QEMU's virtual disks all say they're rotational, so pick-disk.sh takes the
  # smaller one as the system disk.
  qemu-img create -q -f qcow2 "$dir/hdd.qcow2" 200G
  cp /usr/share/OVMF/OVMF_VARS_4M.fd "$dir/vars.fd"
  qemu-system-x86_64 -enable-kvm -cpu host -smp 4 -m "${LB_TEST_MEM:-7168}" -name "$name" \
    -machine q35 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$dir/vars.fd" \
    -drive file="$dir/ssd.qcow2",if=none,id=ssd -device virtio-blk-pci,drive=ssd,bootindex=1 \
    -drive file="$dir/hdd.qcow2",if=none,id=hdd -device virtio-blk-pci,drive=hdd \
    -drive file="$iso",if=none,id=cd,media=cdrom,readonly=on -device ide-cd,drive=cd,bootindex=2 \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:"$port"-:22 \
    -display none -daemonize -pidfile "$dir/qemu.pid" -serial file:"$dir/console.log"
}

# stick_ssh <name> <command…>: as the lunchbox user, with the test key.
stick_ssh() {
  local name=$1
  shift
  ssh -q -i "$LB_TEST_KEY" -p "$(_vm_port "$name")" -o StrictHostKeyChecking=no -o BatchMode=yes \
      -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o ServerAliveInterval=30 lunchbox@127.0.0.1 "$@"
}
