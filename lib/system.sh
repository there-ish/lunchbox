# shellcheck shell=bash
# Lunchbox: the operating system side of an install (DESIGN.md §2, §5 "OS updates"): packages, Docker's
# settings, the family apps' slice, security updates, log limits. Every step is an ensure_*.

[[ -n ${_LUNCHBOX_SYSTEM:-} ]] && return 0
_LUNCHBOX_SYSTEM=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

LUNCHBOX_PACKAGES=(docker.io docker-cli docker-compose btrfs-progs e2fsprogs jq curl ca-certificates minisign rclone rsync zstd
                   unattended-upgrades apt-listchanges needrestart fwupd python3 gnupg util-linux)

# Refuses to install on anything but what Lunchbox is tested on.
system_preflight() {
  local id ver mem_gb
  [[ $EUID -eq 0 ]] || { warn "run as root (sudo)"; return 1; }
  # shellcheck disable=SC1091
  id=$(. /etc/os-release && echo "$ID") ver=$(. /etc/os-release && echo "${VERSION_ID:-}")
  [[ $id == debian && $ver == 13 ]] || { warn "Lunchbox needs Debian 13 (this is $id $ver)"; return 1; }
  [[ $(uname -m) == x86_64 ]] || { warn "Lunchbox needs an x86-64 PC"; return 1; }
  mem_gb=$(( $(awk '/^MemTotal/ {print $2}' /proc/meminfo) / 1048576 ))
  (( mem_gb >= 15 )) || warn "this box has ${mem_gb} GB of memory; 16 GB or more is recommended"
}

system_packages() {
  ensure_packages "${LUNCHBOX_PACKAGES[@]}"
}

# Tailscale from its own Debian repository; its security updates come through unattended-upgrades.
system_tailscale_package() {
  local key
  key=$(mktemp)
  curl -fsSL -o "$key" https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg ||
    { rm -f "$key"; warn "couldn't download Tailscale's signing key"; return 1; }
  ensure_file /usr/share/keyrings/tailscale-archive-keyring.gpg 0644 < "$key"
  rm -f "$key"
  ensure_file /etc/apt/sources.list.d/tailscale.list 0644 <<'EOF'
deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/debian trixie main
EOF
  if ! dpkg-query -W -f '${Status}' tailscale 2>/dev/null | grep -q 'install ok installed'; then
    _LUNCHBOX_APT_UPDATED=   # the new repository's lists
    ensure_packages tailscale
  fi
}

# Docker: Quad9 for the containers (Tailscale's DNS times out inside Docker, as the guides found),
# containers keep running when the daemon restarts for a security update, and logs can't fill the disk.
system_docker() {
  local before=$LUNCHBOX_CHANGES
  ensure_dir /etc/docker 0755
  ensure_file /etc/docker/daemon.json 0644 <<'EOF'
{
  "dns": ["9.9.9.9", "149.112.112.112"],
  "live-restore": true,
  "cgroup-parent": "apps.slice",
  "log-driver": "local",
  "log-opts": {"max-size": "10m", "max-file": "3"}
}
EOF
  if (( LUNCHBOX_CHANGES > before )); then
    systemctl restart docker
  fi
  systemctl is-enabled -q docker || { systemctl enable -q --now docker; changed "enabled docker"; }
  docker network inspect lunchbox >/dev/null 2>&1 ||
    { docker network create lunchbox >/dev/null; changed "created the lunchbox Docker network"; }
}

# The family apps' slice (DESIGN.md §2, level 1): memory the kernel keeps for them, and first call on
# the CPU and disk. MemoryMin is 6 GB, or 40% of memory on a box with less than 15 GB.
system_slice() {
  local mem_mb min_mb cap_mb before=$LUNCHBOX_CHANGES
  mem_mb=$(( $(awk '/^MemTotal/ {print $2}' /proc/meminfo) / 1024 ))
  min_mb=$(( mem_mb * 40 / 100 ))
  (( min_mb > 6144 )) && min_mb=6144
  ensure_file /etc/systemd/system/lunchbox.slice 0644 <<EOF
# Lunchbox: the family apps. Written by lunchbox install.
[Unit]
Description=Lunchbox family apps

[Slice]
MemoryMin=${min_mb}M
CPUWeight=1000
IOWeight=1000
EOF
  # Everything else: own apps (and any container started without a slice of its own, Docker's default
  # parent) and isolated VMs, each group capped as a whole, with low weights (DESIGN.md §2).
  cap_mb=$(( mem_mb - min_mb - 1024 ))
  (( cap_mb >= 1024 )) || cap_mb=1024
  ensure_file /etc/systemd/system/apps.slice 0644 <<EOF
# Lunchbox: own apps, together. Written by lunchbox install.
[Unit]
Description=Own apps (capped)

[Slice]
MemoryMax=${cap_mb}M
MemorySwapMax=0
CPUWeight=20
IOWeight=20
EOF
  ensure_file /etc/systemd/system/vms.slice 0644 <<EOF
# Lunchbox: isolated VMs, together. Written by lunchbox install.
[Unit]
Description=Isolated VMs (capped)

[Slice]
MemoryMax=${cap_mb}M
MemorySwapMax=0
CPUWeight=20
IOWeight=20
EOF
  (( LUNCHBOX_CHANGES == before )) || systemctl daemon-reload
}

# Security updates only, from Debian-Security and Tailscale; reboot at 05:30 if the kernel needs it,
# after the update window and the backup (DESIGN.md §5).
system_updates() {
  ensure_file /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  ensure_file /etc/apt/apt.conf.d/52lunchbox-unattended-upgrades 0644 <<'EOF'
// Lunchbox: OS security updates (DESIGN.md §5). The apps are updated by Lunchbox's manifests instead.
Unattended-Upgrade::Origins-Pattern {
        "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
        "origin=Tailscale";
};
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "05:30";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
EOF
  ensure_dir /etc/needrestart/conf.d 0755
  ensure_file /etc/needrestart/conf.d/lunchbox.conf 0644 <<'EOF'
# Lunchbox: restart services after library updates without asking.
$nrconf{restart} = 'a';
EOF
}

system_tuning() {
  local before=$LUNCHBOX_CHANGES
  ensure_dir /etc/systemd/journald.conf.d 0755
  ensure_file /etc/systemd/journald.conf.d/lunchbox.conf 0644 <<'EOF'
[Journal]
SystemMaxUse=500M
EOF
  (( LUNCHBOX_CHANGES == before )) || systemctl restart systemd-journald
  before=$LUNCHBOX_CHANGES
  # Redis and Valkey need overcommit to save their data safely.
  ensure_file /etc/sysctl.d/60-lunchbox.conf 0644 <<'EOF'
vm.overcommit_memory = 1
EOF
  (( LUNCHBOX_CHANGES == before )) || sysctl -q -p /etc/sysctl.d/60-lunchbox.conf
}

# The box's time zone (the maintenance window is in local time) and Lunchbox's own units.
system_timezone() {
  [[ $(timedatectl show -p Timezone --value 2>/dev/null) == "$TZ" ]] && return 0
  timedatectl set-timezone "$TZ" && changed "time zone $TZ"
}

system_units() {
  local u f before=$LUNCHBOX_CHANGES
  for f in "$LUNCHBOX_HOME"/system/lunchbox-*; do
    ensure_file "/etc/systemd/system/${f##*/}" 0644 < "$f"
  done
  (( LUNCHBOX_CHANGES == before )) || systemctl daemon-reload
  systemctl is-enabled -q lunchbox-recover.service || { systemctl enable -q lunchbox-recover.service; changed "enabled update recovery at boot"; }
  # The support panel, restarted when a new Lunchbox release is current.
  if [[ -f /etc/systemd/system/lunchbox-panel.service ]]; then
    systemctl is-enabled -q lunchbox-panel.service || { systemctl enable -q lunchbox-panel.service; changed "enabled the support panel"; }
    if [[ $(cat "$LUNCHBOX_VAR/panel-version" 2>/dev/null) != "${LUNCHBOX_VERSION:-}" ]] || ! systemctl is-active -q lunchbox-panel.service; then
      systemctl restart lunchbox-panel.service && echo "${LUNCHBOX_VERSION:-}" | write_atomic "$LUNCHBOX_VAR/panel-version"
    fi
  fi
  for f in "$LUNCHBOX_HOME"/system/lunchbox-*.timer; do
    u=${f##*/}
    # Signed updates stopped when support was left (lunchbox release, DESIGN.md §7).
    [[ $u == lunchbox-update.timer && -f $LUNCHBOX_VAR/updates-off ]] && continue
    systemctl is-enabled -q "$u" || { systemctl enable -q --now "$u"; changed "enabled $u"; }
  done
}
