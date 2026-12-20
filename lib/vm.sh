# shellcheck shell=bash
# Lunchbox: isolated VMs, level 3 of DESIGN.md §2, for anything public-facing or untrusted (the public
# demo). A Debian VM run by plain QEMU/KVM in the locked-down service lunchbox-vm@<name>: fixed
# resources, the internet only, nothing shared. Not in the tailnet, Lunchbox's updates, snapshots or
# backup; the VM updates itself (unattended-upgrades).

[[ -n ${_LUNCHBOX_VM:-} ]] && return 0
_LUNCHBOX_VM=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=lib/ownapps.sh
source "$(dirname "${BASH_SOURCE[0]}")/ownapps.sh"

: "${LUNCHBOX_HOME:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

: "${LUNCHBOX_VMS:=/var/lib/lunchbox-vm}"
VM_IMAGE_BASE=https://cloud.debian.org/images/cloud/trixie/latest
VM_IMAGE=debian-13-genericcloud-amd64.qcow2
VM_PACKAGES=(qemu-system-x86 qemu-utils genisoimage socat)

vm_dir() { echo "$LUNCHBOX_VMS/$1"; }
vm_exists() { [[ -f $(vm_dir "$1")/vm.env ]]; }
vm_names() {
  local d
  for d in "$LUNCHBOX_VMS"/*/; do [[ -f ${d}vm.env ]] && basename "$d"; done
  return 0
}

# vm_base_image: Debian's cloud image, checked against Debian's published SHA512SUMS, refreshed when
# Debian publishes a newer one. A new VM starts from a copy, so existing VMs never depend on it.
vm_base_image() {
  local dir=$LUNCHBOX_VMS/images sums want
  ensure_dir "$dir" 0755
  sums=$(curl -fsSL --proto '=https' -m 60 "$VM_IMAGE_BASE/SHA512SUMS") || { warn "couldn't reach cloud.debian.org"; return 1; }
  want=$(awk -v f="$VM_IMAGE" '$2 == f {print $1}' <<<"$sums")
  [[ -n $want ]] || { warn "no checksum for $VM_IMAGE"; return 1; }
  if [[ ! -f $dir/$VM_IMAGE ]] || [[ $(cat "$dir/$VM_IMAGE.sha512" 2>/dev/null) != "$want" ]]; then
    log "downloading Debian's cloud image"
    curl -fsSL --proto '=https' -o "$dir/$VM_IMAGE.tmp" "$VM_IMAGE_BASE/$VM_IMAGE" || { warn "download failed"; return 1; }
    [[ $(sha512sum "$dir/$VM_IMAGE.tmp" | cut -d' ' -f1) == "$want" ]] ||
      { rm -f "$dir/$VM_IMAGE.tmp"; warn "the image doesn't match Debian's checksum"; return 1; }
    mv "$dir/$VM_IMAGE.tmp" "$dir/$VM_IMAGE"
    echo "$want" > "$dir/$VM_IMAGE.sha512"
  fi
  echo "$dir/$VM_IMAGE"
}

# vm_user_data <name> <password> [extra cloud-config]: cloud-init for the guest: an admin account for
# the console, a public DNS resolver (DNS through the host would go to a private address, which the
# firewall blocks), and automatic security updates. Extra cloud-config is appended (its lists add to
# these), for setting up what the VM runs, a Cloudflare Tunnel for instance.
vm_user_data() {
  local name=$1 pw=$2 extra=${3:-} b
  b=lunchbox-$(random_secret 16)
  cat <<EOF
Content-Type: multipart/mixed; boundary="$b"
MIME-Version: 1.0

--$b
Content-Type: text/cloud-config; charset="us-ascii"

#cloud-config
hostname: $name
users:
  - name: admin
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: false
chpasswd:
  expire: false
  users:
    - {name: admin, password: "$pw", type: text}
ssh_pwauth: false
bootcmd:
  - mkdir -p /etc/systemd/resolved.conf.d
  - printf '[Resolve]\\nDNS=9.9.9.9 149.112.112.112\\nDomains=~.\\n' > /etc/systemd/resolved.conf.d/lunchbox.conf
  - if [ -L /etc/resolv.conf ]; then systemctl restart systemd-resolved || true; else printf 'nameserver 9.9.9.9\\nnameserver 149.112.112.112\\n' > /etc/resolv.conf; fi
package_update: true
packages: [unattended-upgrades]
EOF
  if [[ -n $extra ]]; then
    printf -- '--%s\nContent-Type: text/cloud-config; charset="us-ascii"\nMerge-Type: list(append)+dict(recurse_array)+str()\n\n' "$b"
    cat "$extra"
    echo
  fi
  printf -- '--%s--\n' "$b"
}

# vm_add <name> <cpus> <memory> <disk> [cloud-config]
vm_add() {
  local name=$1 cpus=$2 mem disk=$4 extra=${5:-} dir base pw
  ownapp_name_ok "$name" || { warn "$name: use a-z, 0-9 and -, and not a family app's name"; return 1; }
  vm_exists "$name" && { warn "VM $name already exists"; return 1; }
  mem=$(size_mb "$3") || { warn "memory like 2G or 512M"; return 1; }
  size_mb "$disk" >/dev/null || { warn "disk like 20G"; return 1; }
  cpu_list "$cpus" >/dev/null || { warn "--cpus: 1 to $(nproc)"; return 1; }
  [[ -z $extra || -f $extra ]] || { warn "no file $extra"; return 1; }
  [[ -e /dev/kvm ]] || { warn "this machine has no KVM (turn on virtualisation in the BIOS)"; return 1; }
  ensure_packages "${VM_PACKAGES[@]}" || return 1
  id lunchbox-vm >/dev/null 2>&1 ||
    { useradd --system --no-create-home --shell /usr/sbin/nologin --groups kvm lunchbox-vm; changed "user lunchbox-vm"; }
  base=$(vm_base_image) || return 1
  dir=$(vm_dir "$name")
  ensure_dir "$LUNCHBOX_VMS" 0711
  mkdir -m 0700 "$dir"
  qemu-img convert -O qcow2 "$base" "$dir/disk.qcow2" && qemu-img resize -q "$dir/disk.qcow2" "$disk" || return 1
  pw=$(sheet_password)
  vm_user_data "$name" "$pw" "$extra" > "$dir/user-data"
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$name-$(random_secret 8)" "$name" > "$dir/meta-data"
  genisoimage -quiet -output "$dir/seed.iso" -volid cidata -joliet -rock "$dir/user-data" "$dir/meta-data"
  rm -f "$dir/user-data"   # it held the password
  printf 'VM_CPUS=%s\nVM_MEMORY_MB=%s\nVM_DISK=%s\n' "$cpus" "$mem" "$disk" > "$dir/vm.env"
  chown -R lunchbox-vm:lunchbox-vm "$dir"
  ensure_file "$LUNCHBOX_SYSTEMD/lunchbox-vm@.service" 0644 < "$LUNCHBOX_HOME/system/lunchbox-vm@.service"
  ensure_dir "$LUNCHBOX_SYSTEMD/lunchbox-vm@$name.service.d" 0755
  # QEMU itself needs a little memory over the guest's.
  ensure_file "$LUNCHBOX_SYSTEMD/lunchbox-vm@$name.service.d/limits.conf" 0644 <<EOF
[Service]
MemoryMax=$(( mem + 384 ))M
AllowedCPUs=$(cpu_list "$cpus")
EOF
  systemctl daemon-reload
  systemctl enable -q --now "lunchbox-vm@$name"
  changed "VM $name: $cpus CPUs, $3 memory, $disk disk"
  # shellcheck disable=SC2034  # shown once by bin/lunchbox
  VM_ADMIN_PASSWORD=$pw
}

sheet_password() {
  if declare -F sheet_secret >/dev/null; then sheet_secret; else random_secret 30; fi
}

vm_remove() { # <name> <delete-data: 0|1>
  local name=$1
  systemctl disable -q --now "lunchbox-vm@$name" 2>/dev/null || true
  rm -rf "$LUNCHBOX_SYSTEMD/lunchbox-vm@$name.service.d"
  systemctl daemon-reload
  if [[ $2 == 1 ]]; then rm -rf "$(vm_dir "$name")"; changed "VM $name deleted"
  else changed "VM $name stopped and won't start at boot; its disk is kept in $(vm_dir "$name")"; fi
}
