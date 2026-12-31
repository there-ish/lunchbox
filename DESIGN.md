# Lunchbox: design

**Status:** built through step 8; the canary is live (23 Dec 2026): Matt's family server runs Lunchbox,
moved from Proxmox with `lunchbox import --from-guides` (§11 step 9). Decisions so far and the remaining
questions are in §12.

Lunchbox turns a bare PC into a **Family Cloud** box (Nextcloud and Immich, reached over Tailscale,
with an encrypted off-site backup to Backblaze B2 through rclone crypt) in one unattended run, then keeps
it up to date. It's used three ways:

1. **Boxes there-ish sells.** Every box is the same, and they're updated together from signed manifests.
2. **Matt's own home server.**
3. **DIY users**, who run the published scripts on their own hardware, with their own manifest and key
   if they want them.

It automates the setup in the *Family Cloud* guides (`home-server-guides`), so the guides' lessons carry
over: pin versions, keep apps on `127.0.0.1` behind `tailscale serve`, use Quad9 DNS with retry options,
dump the databases before backing them up, take a rollback point before every update, and move Nextcloud
up one major version at a time.

---

## 1. What the home server does today, and what changes

| Area | Home server (from the guides) | Lunchbox |
|---|---|---|
| Base | Proxmox host with an Ubuntu 24.04 unprivileged LXC (CT 100), Docker inside it | **Debian 13 on bare metal, Docker Compose**, the same on every box including Matt's (§2) |
| Disks | Proxmox and the containers on the SSD; photos, files, dumps and backups on the HDD | Two disks, as now: system and app state on the SSD (Btrfs); photos, files and dumps on the HDD |
| Apps | Immich, Nextcloud with MariaDB, Redis and cron, Collabora, Homepage, extras | Immich, Nextcloud (Calendar and Contacts), Collabora, Homepage; Nextcloud Notes; Navidrome and Jellyfin as optional extras |
| Versions | Immich pinned by hand; Nextcloud pinned to its major; the rest `latest` | Every image pinned **by digest** in a signed manifest |
| Updates | Monthly, by hand, following *Maintenance* | Scheduled, automatic, from a signed manifest, with automatic rollback |
| Rollback point | `vzdump` snapshot of the whole container | Btrfs snapshot of the app-state volume plus logical DB dumps (§5) |
| Off-site backup | `b2-backup.sh` from host cron: rclone crypt, 30 days of versions in B2 | The same script and settings, run by a systemd timer, and it reports back |
| Remote access | Tailscale on the host and in the container, `tailscale serve` per port | Tailscale on the box, in the customer's own tailnet from handover, shared to Matt's support tailnet (§7) |
| Alerts | Proxmox emails through SMTP | Healthchecks-style pings (§6) |

---

## 2. Base OS and app runtime

### Recommendation: Debian 13 "trixie" on bare metal, apps in Docker Compose

**Why not Proxmox with LXCs, as on the home server:**

- **One layer fewer to break and support.** Proxmox runs the host, LXC sits on top of that, and Docker
  sits inside the LXC: three places for things to go wrong on a box Matt can't touch. The guides already
  needed several workarounds for this stack: `/dev/net/tun` bind lines, keyctl and nesting, the iGPU
  passthrough GID, the `.pve-ignore.resolv.conf` DNS fix, and Docker apps that can't resolve `ts.net`.
  On bare Debian none of them are needed.
- **Proxmox itself advises against Docker in LXCs**; it recommends a VM for Docker. Lunchbox's own
  updates would have to work around that.
- **unattended-upgrades is native to Debian.** Proxmox hosts are meant to be upgraded by hand
  (`apt full-upgrade`, PVE kernels, the no-subscription repo and its nag), which goes against
  requirement 7.
- **A customer never uses a hypervisor**, so its memory and upkeep buy them nothing.
- **DIY users can follow it.** "Install Debian, run this" is easier to explain and support than Proxmox.

**What Proxmox gives that Debian doesn't, and the replacement:**

| Proxmox feature | Replacement on Debian |
|---|---|
| `vzdump` snapshot as a rollback point | Btrfs snapshot of `/srv/lunchbox/state` (all databases, configs and rendered compose files) plus `pg_dump`/`mariadb-dump`. Taken in a second, rolled back in a second (§5) |
| Rebuild the box from a backup | `lunchbox install` on fresh Debian, then `lunchbox restore` from B2 (§8, "Rebuild") |
| Web UI | Not needed. Support goes over SSH through Tailscale |

**One target everywhere (decided at the sixth review).** Sold boxes, Matt's own server and DIY boxes all
run Debian 13 directly on the hardware, so Matt's server gets exactly the same automation as customers
and is a true canary. There's no Proxmox LXC target. DIY users who already run Proxmox put Lunchbox in a
**Debian VM**, which is the setup Proxmox itself recommends for Docker; `lunchbox import` brings their
data over from a guides-style container.

**One more reason against Docker in LXCs, from experience:** in November 2025 a Docker security fix
(CVE-2025-52881, in `containerd.io` 1.7.28-2) stopped Docker containers starting inside Proxmox LXCs. The
workarounds were holding back the security fix or turning off AppArmor for the container. Across many
customer boxes, that would have meant every family offline at once.

### Running your own things alongside: three levels of isolation

People increasingly self-host things they build, as Matt does (clown-car, a public demo). The box is for
the family cloud first, so the rule is: **Lunchbox manages the family apps, never touches anything else,
and nothing else can take what the family apps need.** There are three levels, from cheapest to strongest:

| Level | For | Runs as | Guarantee |
|---|---|---|---|
| **1. Family apps** | Immich, Nextcloud, Collabora, Homepage, extras | Docker, in `lunchbox.slice` | Protected memory and CPU priority (below) |
| **2. Own apps** | Trusted things you build or run yourself: clown-car, small tools | Docker Compose in `/srv/apps/<name>/`, each in its own slice with hard limits | Can't take the family apps' memory, CPU priority or disk priority |
| **3. Isolated VMs** | Anything **public-facing or untrusted**: the public demo, experiments | A KVM virtual machine (`lunchbox vm`) | Its own kernel, fixed resources, no way to reach the family apps, the LAN or the tailnet |

**How level 1 is protected.** The family apps' slice gets `MemoryMin` (memory the kernel won't take back
from it for anyone else: 6 GB on a 16 GB box by default) and a high `CPUWeight` and `IOWeight`, so under
contention they get the CPU and disk first. Every other container and VM must sit in a capped slice;
`lunchbox status` reports anything that isn't, and the heartbeat reports memory pressure on the family
apps (Linux's pressure stall figures), so Matt hears if something squeezes them.

**Level 2: own apps (clown-car).** `lunchbox apps add clown-car --cpus 4 --memory 8G` creates
`/srv/apps/clown-car/` with a starter `compose.yml` already in its own slice, `apps-clown-car.slice`:

- `MemoryMax` (hard cap: if clown-car goes over, the kernel kills clown-car, never a family app) and a
  high OOM score, so it's first to go if memory ever runs short;
- `AllowedCPUs` (only the cores given) and a low `CPUWeight`, so even on its own cores it gives way to the
  family apps;
- a low `IOWeight`, so loading a large model doesn't stall the databases.

Lunchbox only ever stops, prunes or removes things labelled `lunchbox.app=…`, reserves the family apps'
ports (`apps add` refuses them), and backs own apps up only if asked (`lunchbox apps backup <name> on`,
with an optional `backup-hook.sh` for a database dump). Own apps aren't in Lunchbox's rollback snapshots
or updates. On a sold box, Matt supports the family apps; own apps are the customer's own.

As built (step 7): Docker's default `cgroup-parent` is `apps.slice` (`daemon.json`), so even a plain
`docker run` lands under a cap: `apps.slice` holds every own app and `vms.slice` every VM, each capped
at the box's memory less the family apps' `MemoryMin` and 1 GB for the system. `apps add` takes the
**last** cores (the family apps' busiest work lands on the first), writes `apps-<name>.slice` with
`MemoryMax`, `MemorySwapMax=0`, `AllowedCPUs`, `CPUWeight=20` and `IOWeight=20`, and a starter
`compose.yml` whose services share an `x-own` block (`cgroup_parent`, `oom_score_adj: 1000`). Only a
container started with some other `--cgroup-parent` escapes, and `lunchbox status` and the heartbeat
name it. Backed-up own apps are copied nightly to `data/own-apps/<name>/` (after `backup-hook.sh`) and go
off-site with the rest.

**The honest limit of level 2: memory bandwidth.** An LLM generating text uses all the memory bandwidth it
can get, and desktop Intel chips like the i7-9700 can't cap that per app (only server chips can). Limiting
clown-car to some cores reduces it, but while it's generating, the family apps can be somewhat slower;
they can't be starved or crashed. If that ever matters, run clown-car's heavy jobs at night, like Immich's.
Also, on 16 GB there isn't much room for a useful model next to the family apps; clown-car's planned
upgrade to 64 GB fixes that.

**Level 3: isolated VMs (the public demo).** `lunchbox vm add demo --cpus 2 --memory 2G --disk 20G` creates
a Debian VM run by **plain QEMU/KVM inside a locked-down systemd service** (`lunchbox-vm@demo`), not
libvirt (changed after the spike, §13). It's set up so that:

- **Resources are fixed:** the VM's memory is set up front, and the service has a memory cap, its own
  cores (`AllowedCPUs`), and low CPU and disk weights. All VMs sit in `vms.slice`, which is capped as a
  whole.
- **The network is walled off:** there's no bridge on the host. The VM uses QEMU's user-mode networking,
  so every packet it sends leaves through the QEMU process, and systemd's per-service firewall
  (`IPAddressDeny`) blocks that process from localhost, the LAN's private ranges, Tailscale's range and
  link-local addresses. The VM reaches the internet only, and uses a public DNS resolver. Nothing from
  outside reaches it except through a **Cloudflare Tunnel running inside the VM**, so no router ports are
  opened and the host never takes public traffic.
- **The QEMU process is sandboxed too:** it runs as its own system user (`lunchbox-vm`) with read-only
  system files, no home folders, a private `/tmp`, no new privileges, and access to `/dev/kvm` only. It
  can write nothing but its own VM's folder.
- **Nothing is shared:** no shared folders, no Docker socket, no access to the HDD. Its disk is a file on
  the SSD, away from the family data.
- **Managing it:** the host can't reach the VM over the network either (localhost is blocked both ways).
  `lunchbox vm console demo` uses the serial console over a Unix socket, and the VM's own software
  updates come from inside it (Debian's unattended-upgrades).
- **It's not in the family's tailnet** and not in Lunchbox's updates, snapshots or B2 backup.

As built (step 7): `vm add` downloads Debian's current cloud image once, checked against Debian's
published SHA512SUMS, and copies it for each VM. The guest is set up by cloud-init from a seed ISO: an
`admin` account with a sheet-style password shown once and not kept on the box, Quad9 as its resolver,
unattended-upgrades, SSH passwords off; `--cloud-init <file>` adds the owner's own cloud-config (its lists
are appended to these), for setting up a Cloudflare Tunnel, say. Its size is in
`/var/lib/lunchbox-vm/<name>/vm.env`, its caps (memory plus 384 MB for QEMU, its cores) in a drop-in.
`vm stop` presses the guest's power button and waits, so the guest shuts down cleanly. The heartbeat
reports a VM whose service has failed.

**The honest limit of level 3:** a VM shares the physical machine, so the guarantee is as strong as KVM's
own isolation. That's what cloud providers rely on to separate customers, and escapes are rare and
quickly patched (the host's kernel gets security updates automatically, §5). It's the strongest isolation
short of a **separate machine**, which is the only absolute guarantee. For a public demo of your own code,
a VM is a sensible line; if a demo ever handles anything sensitive or draws real traffic, move it to a
cheap separate box or a small cloud VPS.

**Why Debian and not Ubuntu (which CT 100 uses):** there are no snaps, it's smaller, the release cycle is
slow and predictable (security support for trixie until about 2028, LTS to about 2030), and the
`Debian-Security` origin is easy to give unattended-upgrades on its own.

**Docker packages (decided): Debian's own `docker.io` and `docker-compose`.** Speed and memory use are the
same either way: it's the same Docker engine, and Docker's repo only gets you a newer version of it.
Debian's packages win on upkeep: Docker's security fixes arrive through `Debian-Security` with everything
else (requirement 7), without Docker's repo's more frequent upgrades that restart the daemon. Set
`"live-restore": true` in `daemon.json` so containers keep running when the daemon restarts. **To check in
the first spike:** that Debian 13's Docker and Compose handle Immich's compose file (`extends`,
`healthcheck.start_interval`). If a future Immich compose file needs a newer Compose than Debian has, only
the Compose plugin comes from Docker's repo.

### Disk layout

| Volume | Filesystem | Holds |
|---|---|---|
| SSD: `/` | ext4 | Debian, `/opt/lunchbox` (the scripts, one folder per release) |
| SSD: `/srv/lunchbox/state` | **Btrfs**, subvolume `@state` | `apps/<app>/`, **one subvolume per app**: Postgres for Immich, MariaDB for Nextcloud, Redis, Nextcloud `html/` and config, the rendered compose file and `.env`. Also `broken/` (app states replaced by a rollback; keep the last 2 per app) |
| SSD: `/srv/lunchbox/pool` | Btrfs top level, same filesystem | `@state` and `@snapshots`: read-only snapshots of each app's subvolume, named `<UTC time>-<kind>-<app>` (pre-update and nightly; keep the last 5 per app). Rolling an app back renames its folder into `broken/` and makes a writable copy of its snapshot in its place, with the app stopped and the others running (changed while building step 4: a whole-`@state` rollback would also have undone the other apps' changes since the snapshot) |
| Data disk: `/srv/lunchbox/data` | ext4 (or Btrfs) | `photos/` (Immich uploads), `files/` (Nextcloud data), `dbdumps/` (logical DB dumps), `hostconfig/`, plus `music/`, `media/` for extras. The same folder names as the guides, so a guides-style server's B2 backup carries on without re-uploading |

**Decided: every sold box has two disks**, an SSD for the system and app state and a CMR hard drive for
data, the same split as the home server. The installer refuses to run without a second disk (DIY users
can override with `LUNCHBOX_SINGLE_DISK=1`, which puts `data` in a folder on the SSD).

**Decided: refurbished business desktops** (Dell OptiPlex towers or similar, such as HP ProDesk or Lenovo
ThinkCentre towers), the same kind as the home server. Better value than mini PCs at this spec, they take a
3.5" CMR drive (and the tower has room for a second), and Intel 8th–10th gen chips have Quick Sync for
Immich's video. What that means for Lunchbox:

- **Not tied to one model.** The installer checks for: UEFI, x86-64, at least 16 GB RAM (warn under 16),
  one SSD (NVMe or SATA) and one rotational drive. The system disk is the SSD, the data disk is the largest
  hard drive; `box.env` can name them explicitly instead.
- **Intel iGPU:** if `/dev/dri/renderD128` exists, Immich gets Quick Sync; if not, it transcodes on the CPU.
- **Firmware:** `fwupd` is installed, because Dell, HP and Lenovo publish BIOS updates through it. They're
  reported in the heartbeat but not installed automatically.
- **BIOS settings** that matter (from the guides, 4.2): power on after a power cut, SATA in AHCI mode,
  boot order. They go on the build checklist for each box; on Dells, `cctk` (Dell Command | Configure) can
  set them from Linux, which the installer can use where it's present.
- **Data drive size:** 4 TB as standard, 2 TB for a smaller household (decided). The installer accepts
  anything from 1 TB. The heartbeat warns at 80% full and fails at 90%, so Matt hears well before a
  family runs out. The tower's second bay leaves room for a bigger drive later; moving to it
  (`lunchbox data move`) is a later feature.
- **Used hard drives:** check before use as in the guides (1.3), plus the burn-in's long SMART test (§10).
  New CMR drives are the safer default for customers' photos.

App databases stay on the SSD, as they do now. Postgres on Btrfs gets `chattr +C` (no copy-on-write) on
its data folder: snapshots still work, and write performance is like ext4's.

---

## 3. Install tooling

### Recommendation: plain Bash, written as idempotent "ensure" steps; a Debian preseed for the bare-metal part

**Why not Ansible:**

- Ansible wants a control machine, or `ansible-pull` with Python and collections on the box. A box that
  installs itself from a USB stick, and a DIY user with nothing but Debian, have neither.
- Most of the work is Docker Compose and app commands (`occ`, Immich's API) wrapped in shell anyway.
  Ansible's idempotency only covers its own modules, and `shell:` tasks are where it breaks down.
- The guides are already shell, so the DIY audience can read Bash.
- The updater has to be on the box regardless (§5), so one language covers install, update and backup.

**How Bash stays tidy and idempotent:**

- One entry point, `lunchbox` (`install`, `update`, `status`, `handover`, `backup`, `restore`,
  `rollback`, `report`), and small libraries in `lib/`. `set -euo pipefail`, and `shellcheck` must be clean.
- Each step is an `ensure_*` function that checks before it acts: `ensure_package`, `ensure_file`
  (writes only if the content differs, and says so), `ensure_user`, `ensure_app_installed`. Running it again
  makes no changes and prints "nothing to do".
- Secrets are generated **once** into `/etc/lunchbox/secrets/` (mode 0600) and never regenerated. Apps are
  initialised only when their database is empty, so a re-run never resets anything.
- Unit tests use `bats`; integration tests run in VMs (§9).
- **When to change course:** if the updater's state machine (§5) grows past roughly 800 lines of Bash,
  rewrite just the updater in Python, which is in Debian's base install. The decision stays open until
  it's built.

### Two ways in

1. **Sold boxes, from bare hardware:** a Lunchbox installer USB. It's the Debian 13 netinst ISO with a
   `preseed.cfg` and the Lunchbox release tarball added, built by `installer/build-iso.sh`. Partitioning,
   user, SSH keys, locale and timezone are preseeded. `late_command` copies Lunchbox in and enables a
   one-time `lunchbox-firstboot.service`, which runs `lunchbox install` on first boot with network.
   (As built: the SSD gets EFI, a 40 GB root, 4 GB swap and the rest as the `lunchbox-state` partition,
   so it must be 60 GB or more; support's SSH keys work from the first boot, before `lunchbox install`
   has run, so a box whose first boot fails can still be reached.)
   **The USB stick is the same for every box** (decided): nothing on it is per-box. Plug in, power on,
   walk away. The box installs, joins the support tailnet with the stick's key (below) as
   `lunchbox-new-<serial number>`, and waits. Then, from the laptop, `tools/new-box.sh <that name>` gives
   it its box ID and channel and creates its Healthchecks check, over SSH through the tailnet, and the box finishes
   setting itself up and starts reporting. The customer-specific parts (family members, Tailscale
   sharing, B2) come at handover.

   The stick's Tailscale key is **reusable, pre-approved, tagged `tag:lunchbox`, and expires after
   90 days** (make a new stick then). The support tailnet's ACLs give `tag:lunchbox` no access to
   anything, so a lost stick only lets someone add a box that can't reach anything; delete the key in the
   Tailscale console if a stick goes missing. This is less work than a `box.env` file per box on the stick,
   and it means one stick for every box.
2. **DIY, on an existing Debian 13:** download a release tarball and its `.minisig`, check it with
   `minisign -V`, write a `box.env` (from `box.env.example`), then `sudo ./lunchbox install`. The README
   gives the commands.

### Every box identical

- Software versions come only from the signed manifest the installer carries, so they're identical down to
  image digests.
- The only per-box differences are in `/etc/lunchbox/box.env` (box ID, channel, report URL, timezone,
  enabled extras), `/etc/lunchbox/rclone.conf` (the customer's B2) and `/etc/lunchbox/secrets/` (generated passwords).
- `lunchbox status --fingerprint` prints a hash of everything that should match (Lunchbox version,
  manifest serial, image digests, rendered config with secrets masked). The VM tests compare it between
  two installs.

### Accounts and handover (requirement 1)

| Account | Who | Created | Can see family files? |
|---|---|---|---|
| Linux `lunchbox` user, SSH with Matt's key over Tailscale | Matt (support) | Install | **Yes, technically:** root can read disks. Stated plainly in the handover notes. Only while the customer's support switch is on (§7) |
| Immich admin `support@<box>` | Matt | Install, random password **that nobody keeps**. Matt resets it over SSH when he needs it (`lunchbox support-login`), so it's only usable while support is on | No. Immich's admin can't open other users' photos (it sees names, emails and storage use, and can reset passwords) |
| Nextcloud admin `support` | Matt | Install, same as above | Not in the app. A Nextcloud admin can reset a user's password, which would give access; the privacy note says so |
| Immich and Nextcloud users | Each family member | `lunchbox handover`, or later the support panel's **Add family member** | Their own |

**Rule (decided): admin accounts are never used as everyday accounts, in every app.** Each app (Immich,
Nextcloud, Collabora's admin console, Navidrome, Jellyfin) has one admin account, created at install
with a random password nobody keeps, and no family member is ever made an admin. That keeps settings out
of reach of accidental changes. Family members only ever get ordinary accounts.

So adding someone later doesn't need anyone to be an admin: the support panel (§7) has **Add family
member** and **Remove family member**, which create or disable the ordinary accounts in every enabled app
through each app's admin API or `occ`, on the box itself. Matt can do the same over SSH while support is on.
DIY boxes follow the same rule; a DIY owner who wants to change app settings uses
`lunchbox admin-login <app>`, which sets a one-off admin password and prints it.

`lunchbox handover` is run with the customer present (or over a call). It asks for each family member's
name and email, and the customer types their own passwords (entered twice, never shown or logged). It
creates the Immich and Nextcloud users, sets the Immich storage labels **before any upload** (the guides'
hard-won lesson), moves the box into their Tailscale account and has them share it back to Matt (§7), sets the support panel password, runs
`lunchbox backup setup` (§8), and prints a handover sheet: addresses, phone app setup, the support panel,
and the rclone recovery passwords. If the customer would rather choose passwords
later, Immich users get its "must change password at first login" flag, and Nextcloud users get a one-off
password-reset link.

As built (step 8): `lunchbox family add|remove|list` (the panel's Add and Remove run it) makes the ordinary
accounts in Immich (storage label = username, set at creation), Nextcloud, Navidrome and Jellyfin;
family members sign in to Immich with their email and to the rest with their username, and the list is
kept in `/etc/lunchbox/family.json` (no passwords). "Later" gives a one-off password, shown once, with
Immich's must-change flag; Nextcloud has no such flag and boxes send no email, so the sheet asks them to
change it (changed from the reset link). Removing someone: Nextcloud and Jellyfin disable the account,
Navidrome gets a password nobody knows, and Immich, which has no "disabled", gets its gentle delete,
which `family add` undoes, after Lunchbox sets its delete delay to ten years so the photos stay. Neither
Navidrome nor Jellyfin can have its admin password reset, so theirs are kept as root-only secrets on the
box, as Collabora's already was (changed from "nobody keeps": with support off Matt has no root, so it
keeps nothing from him). `lunchbox admin-login <app>` makes a one-off admin login (Immich and Nextcloud by
resetting the password); `support-login` is the same, refused unless support is on. `lunchbox handover`
runs five steps (family, tailnet, panel, backup, sheet), each recorded, so an interrupted handover carries
on where it stopped and `--step` redoes one. The sheet is printed and kept as
`/etc/lunchbox/handover-sheet.txt`, without any passwords.

### Optional extras (decided)

Navidrome (music) and Jellyfin (films), as in the guides' *Optional Extras* A and D. They're off unless
asked for, and can be turned on or off at any time:

- **At install:** `EXTRAS="navidrome"` in `box.env`.
- **Later:** `lunchbox enable jellyfin`, `lunchbox disable navidrome` (run by Matt with support on, or by a DIY
  user). A switch for them in the support panel can come later.

`enable` creates the app's folders on the HDD (`music/`, `media/`), installs the version the
box's current manifest pins, publishes its port with `tailscale serve` (8444, 8447, as in the
guides), adds its Homepage tile, and adds it to the nightly dumps, backup, health checks and heartbeat
(Jellyfin's `media/_incoming` stays out of the backup, as in the guides). It's idempotent like
`install`. `disable` stops it and removes its port and tile, but **keeps its data**; deleting the data
needs `--delete-data` and a typed confirmation.

As built (step 6): which extras are on is kept in `/var/lib/lunchbox/extras`, seeded once from
`box.env`'s `EXTRAS` at the first install; after that `enable` and `disable` change it, and `box.env` is
only the starting point (so a later `install` doesn't turn a disabled extra back on). Both set
themselves up as the guides do, with an admin account whose password nobody keeps (§3): Navidrome's
through its first-run API, Jellyfin's through its start-up wizard API, which also creates the Films, TV
and Home videos libraries and turns on Quick Sync transcoding when the box has an Intel iGPU. **Jellyfin
is the one app that listens on the home network** (port 8096 on every address, as in the guides), because
TV apps find it there and can't use the tailnet; `enable jellyfin` prints the address to type into a
TV. Everything else stays on 127.0.0.1 behind `tailscale serve`.

Every manifest pins **every** extra, enabled anywhere or not, so a box can turn one on at any time and
get the same tested version as everyone else. The updater only updates the apps a box has enabled, using
the same transaction as the core apps (§5). "Every box identical" becomes "identical for the same set of
extras": the fingerprint includes the list.

**Notes are Nextcloud Notes, not an extra** (changed 20 Dec 2026, following the guides, which replaced
Memos with it). No container of its own: the `notes` app is one of Nextcloud's pinned `nc_apps` on every
box, the notes are plain files in each person's Nextcloud, and they're backed up with everything else.
Phones use Quillpad (Android) or Nextcloud Notes (iPhone). Memos is no longer offered.

---

## 4. Manifest format and signing

### Where manifests live

In this repo (decided), in `channels/`, one file per channel:

```
channels/canary.json   channels/canary.json.minisig
channels/pilot.json    channels/pilot.json.minisig
channels/stable.json   channels/stable.json.minisig
```

The repo is public by the time the first box fetches from it. Boxes fetch from `raw.githubusercontent.com`
on `main`. GitHub is just a file server here: a box trusts only the signature, so a compromised GitHub
account can stop updates but can't push one, and code merged to `main` doesn't reach a box until a signed
manifest points at a release of it. DIY users can point `MANIFEST_URL` and `MANIFEST_PUBKEY` at their own
fork and key.

**If the URL ever has to change** (the planned rename of the `there-ish` account, if the repo doesn't end
up at the same address, or a move off GitHub), a signed manifest can carry `"manifest_url"`, and boxes
switch to it after applying that manifest. A day or two of failed fetches during a move does no harm:
boxes just keep their current versions.

### Format (schema 1)

```json
{
  "schema": 1,
  "channel": "stable",
  "serial": 7,
  "released": "2027-01-14T00:00:00Z",
  "expires": "2027-06-14T00:00:00Z",
  "notes": "Q1 2027: Immich v2.6.1, Nextcloud 33.0.6",
  "lunchbox": {
    "version": "1.2.0",
    "url": "https://github.com/there-ish/lunchbox/releases/download/v1.2.0/lunchbox-1.2.0.tar.gz",
    "sha256": "…"
  },
  "apps": {
    "immich": {
      "version": "v2.6.1",
      "template": "immich/v2.6",
      "images": {
        "server":   "ghcr.io/immich-app/immich-server:v2.6.1@sha256:…",
        "ml":       "ghcr.io/immich-app/immich-machine-learning:v2.6.1@sha256:…",
        "postgres": "ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:…",
        "redis":    "docker.io/valkey/valkey:8-bookworm@sha256:…"
      },
      "upgrade_from": ["v2.5.*", "v2.6.*"],
      "migrate_timeout_min": 45
    },
    "nextcloud": {
      "version": "33.0.6",
      "major": 33,
      "template": "nextcloud/v33",
      "images": {
        "app":   "docker.io/library/nextcloud:33.0.6-apache@sha256:…",
        "db":    "docker.io/library/mariadb:11.4.9@sha256:…",
        "redis": "docker.io/library/redis:7.4.6-alpine@sha256:…"
      },
      "upgrade_from": ["32.*", "33.*"],
      "nc_apps": { "calendar": { "version": "6.1.2", "url": "https://github.com/nextcloud-releases/calendar/releases/download/v6.1.2/calendar-v6.1.2.tar.gz", "sha256": "…" } }
    }
  }
}
```

(Version numbers are made up.)

- **Exact versions, never `latest`** (requirement 2): every image has a tag *and* a digest. The digest is
  what Docker uses, so a re-pushed tag changes nothing. `tools/make-manifest.sh` resolves the digests
  (`docker buildx imagetools inspect`) and refuses tags like `latest` and `stable`.
- **`serial`** only ever goes up, across all channels. A box applies a manifest only if its serial is higher
  than the last one it applied. That blocks replaying an old, validly signed manifest to downgrade a box.
- **`expires`**: once it's passed, the box keeps its current versions and reports "manifest expired". An
  attacker or a broken mirror can't quietly freeze a box on old versions. The next quarterly release
  pushes the date forward.
- **`channel`** inside the signed content must match the box's channel. A signed canary manifest can't be
  served to a stable box.
- **`lunchbox`** pins the scripts as well. The box downloads that exact release asset and checks its
  sha256 (which is covered by the signature) before running any of it. Release assets are used rather
  than GitHub's automatic source archives, whose checksums have changed before.
- **`template`** names a compose template in the Lunchbox release (`apps/immich/compose/v2.6.yml`). When
  upstream changes its compose file (Immich has done this, for example the Postgres image change), that
  becomes a new template with its own migration hook (§5).
- **`upgrade_from`** lists the versions this one can be reached from. If a box is on something else, the
  updater won't jump: it reports "needs stepping-stone release", and the fix is to publish the
  intermediate version. That covers Nextcloud's one-major-at-a-time rule and Immich's "you must pass
  through vX" releases.
- **`nc_apps`**: Nextcloud's own apps (Calendar, Contacts, Notes, Nextcloud Office) are pinned too, each by version, download URL and sha256 (filled in by `tools/make-manifest.sh` from the app store). App-store auto-updates are
  turned off, and the updater installs these exact versions inside the same transaction.

### Signing: minisign (recommended), not cosign

| | minisign | cosign |
|---|---|---|
| On the box | Debian package `minisign`, one binary, `minisign -Vm file -p key.pub` | Large Go binary; verifying a signed blob is simple, but the tool is built for containers and OCI |
| Key kept off GitHub | One secret key file, encrypted with a password, on the signing machine | Key-pair mode works too; keyless mode relies on Sigstore and an OIDC identity (GitHub), which is what we want to avoid |
| Signed metadata | Trusted comment, covered by the signature | Annotations |
| DIY-friendly | Very | Less so |

**Keys:**

- The **primary key** is on Matt's laptop, encrypted with a password, and never in any repo. Its
  password is in the password manager.
- The **backup key** is generated at the same time and kept offline (a USB stick in a drawer, plus a
  printed copy). It's used only to rotate keys.
- Both public keys are baked into every box at install (`/etc/lunchbox/keys/`). A manifest is accepted if
  either key signed it.
- **Rotation:** release a Lunchbox version that ships the new key set, sign that manifest with the
  still-good key, and the boxes pick up the new keys with the update. If the primary key is lost or
  leaked, use the backup key the same way.

**What the box checks, in order** (any failure means do nothing and report `manifest-rejected`):
the signature is valid with a baked-in key → `schema` is known → `channel` matches → `serial` is higher
than the last applied → `expires` hasn't passed → every image is pinned by digest → the `lunchbox` sha256
matches the download. Unsigned, tampered, wrongly signed and replayed manifests are all ignored (they
appear in the report, but nothing changes on the box).

### Paid updates: pilot and stable behind a licence key (decided 28 Dec 2026)

Lunchbox's code is GPL-3.0 and stays free. What there-ish sells is the **service**: the tested, signed
pilot and stable channels, whose versions ran on the canary first. It works like Proxmox's subscription
repo, and it's deliberately not DRM: a subscriber could copy a manifest and pass it on, and nothing tries
to stop that. Anyone can still run their own channel with their own key (above).

- **Price:** AUD 30 a year, sold as a Gumroad subscription in the shop that sells the guides, with "a
  unique licence key per sale" turned on. A box sold by there-ish includes its **first year**; after that
  the family buys the same subscription.
- **The gate:** a Cloudflare Worker at `https://updates.there-ish.com/channels/` (code in `gate/`, GPL like
  the rest). Boxes fetch `<channel>.json` and `.minisig` from it as they do from GitHub now.
  - `canary` is passed through from this repo's `channels/` with no key needed.
  - `pilot` and `stable` live only in the Worker's KV store, put there by `tools/gate.sh publish` after
    `tools/promote.sh`, and are no longer committed to `channels/` (`.gitignore`). The Worker returns them only for a request with a current key in
    `Authorization: Bearer <key>`: 401 with no key or an unknown one, 402 for one that has ended.
  - **Keys there-ish issues itself** (a sold box's first year, pilot boxes, family): `tools/gate.sh issue
    --days 365 --note <box>` prints a new random key and stores only its SHA-256, expiry and note in KV.
  - **Gumroad keys:** the Worker asks Gumroad's licence API (`/v2/licenses/verify`, without counting a
    use). A key is current unless it's refunded, disputed or charged back, or its subscription has ended
    or failed more than **14 days** ago (a grace period for a late card). Answers are cached for 6 hours,
    and if Gumroad can't be reached the last answer stands for up to 7 days.
  - **What it keeps:** nothing but the cache and its own keys' hashes. No logging of requests; boxes send no
    box ID, name or email (Gumroad holds the buyer's email, as for the guides).
- **The signature still decides.** The gate only chooses who may download a manifest; boxes verify every
  manifest exactly as before. A compromised Worker or Gumroad account can stop updates but can't push one.
- **On the box (built, 28 Dec 2026, `lib/licence.sh`):** `lunchbox licence set` asks for the key (or takes
  it as an argument), stores it in `/etc/lunchbox/secrets/licence-key` (0600) and checks it against the
  gate at once; `lunchbox licence` shows its state, `lunchbox licence remove` deletes it. The support
  panel has the same as a form, passing the key on stdin. The updater sends the key only to URLs under
  the gate's address, from a root-only header file, so it's never on a command line. A 401 or 402 is not a
  failure: the box keeps its versions, records `licence-none`, `licence-invalid` or `licence-ended` as the
  update result, and `lunchbox status`, the panel and the heartbeat say "updates: paused, …". Expiry dates
  come back in `X-Lunchbox-Licence-Expires` (and `X-Lunchbox-Licence-Renews: yes|no`), so status can say
  "active until <date>" and the heartbeat warns 30 days before a key that doesn't renew itself ends.
- **Switching boxes to the gate:** `MANIFEST_URL`'s default stays this repo's `channels/` until the gate is
  live. Then the default changes, and the pilot and stable manifests carry `"manifest_url"` so existing
  boxes move over (above, "If the URL ever has to change").
- **Not in v1:** binding a key to one box. One key per household is the rule in the terms; if keys are
  shared widely, the Worker can start counting distinct boxes per key.
- **Dependencies:** Cloudflare and Gumroad, both already used. If either is down, boxes don't update that
  day and nothing else changes.

---

## 5. Update and rollback

### Schedule

- `lunchbox-update.timer` checks **daily**, at a random time in the box's maintenance window (02:00–05:00
  local by default). **Decided:** the quarterly cadence (requirement 7) is Matt's publishing habit; the box applies
  whatever its channel has whenever it's newer. That way an urgent security release (or an Immich release
  the phone apps need) can go out off-cycle with no change on the boxes.
- **Stable boxes spread out:** each stable box waits `hash(box_id) mod 7` days after it first sees a new
  manifest, so if a release is bad, a few boxes fail first instead of all at once.
- Updates and the nightly backup share a lock, so they never run together.

### The transaction for one app

The updater keeps a **journal** (`/var/lib/lunchbox/journal.json`, deliberately *outside* the
snapshotted `@state` subvolume so a rollback doesn't erase it) recording each step as it goes. If the power goes off part-way, the next boot sees an unfinished update
and rolls back before anything else starts.

```
check     verify the manifest (§4) → work out what changes → check upgrade_from
          → enough free space (SSD: 2× the state size; data disk: 5%)
          → the box is healthy NOW (don't "update" a box that's already broken; report instead)
prepare   download the new Lunchbox release if it's pinned, verify, unpack to /opt/lunchbox/releases/<v>
          → docker pull every new image while the old ones keep running
            (most of the time spent, and most failures, happen here, before anything changes)
for each app that changes (Lunchbox itself first, then Nextcloud, Collabora, Homepage, then Immich):
  1  stop        put Nextcloud in maintenance mode / pause Immich's jobs, then docker compose stop
  2  rollback    logical dump to data/dbdumps/pre-update/<serial>/ (pg_dumpall, mariadb-dump)
     point       → btrfs snapshot -r of the app's subvolume → @snapshots/<UTC time>-pre-<serial>-<app>
                 (its rendered compose file and .env are in it, so the snapshot has them)
  3  apply       render the new template with the pinned digests → docker compose up -d
  4  migrate     app-specific hooks (below), with a time limit per app
  5  health      app-specific checks (below), repeated until healthy or the time limit
  6a ok          journal "ok", keep the snapshot (pruned later), move on to the next app
  6b failed      ROLLBACK: compose down → replace the app's subvolume with its pre-update snapshot
                 → compose up with the old files → health check again
                 → report "failed, rolled back" (or "failed, ROLLBACK FAILED": stop the app and leave it for Matt)
                 → don't attempt the other apps, and don't retry this serial until a newer one comes
after     prune images that neither the new manifest nor the update's starting point uses; keep 5 snapshots per app;
          report the result (§6)
```

**Why both a snapshot and a dump:** the snapshot is the fast, exact rollback, because it holds the
databases, configs and compose files together. The dump is the backup if the SSD or Btrfs itself is the
problem, and it goes off-site with the nightly B2 sync. Rolling back restores the snapshot, never the dump,
unless the snapshot is missing.

**What the snapshot doesn't cover:** photos and files on the data disk. Updates don't usually rewrite them,
but anything uploaded during the update window is on disk while the rolled-back database doesn't know
about it. After a rollback the updater runs `occ files:scan --all` for Nextcloud. Immich's phone apps
re-upload anything the server is missing. These are the same steps as *Rebuild and Recovery* §1.
**Immich's storage template migration** does move files, so Lunchbox never starts that job during an
update.

**Lunchbox updating itself:** releases go in `/opt/lunchbox/releases/<version>` with a `current` symlink.
The updater switches the symlink, then runs the *new* updater to do the app steps. If the new release
fails its self-test (`lunchbox selftest`), the symlink switches back.

### Immich, carefully

Immich's migrations only go forward. Running an older image against a migrated database doesn't work, so
**rolling back Immich always means restoring the database snapshot**, never just changing the image.

- **Pre-flight:** the `upgrade_from` check, plus the release notes for every version in between, read by
  Matt when he writes the manifest. That's the human step the guides already require; the canary box
  tests it.
- **Compose changes** (new services, renamed images, a different Postgres image): a new `template`, plus a
  `migrate` hook in `apps/immich/hooks/<template>.sh` that runs once, between stop and up.
- **Postgres major or extension changes:** where Immich ships a converter image, as v4 does for
  Postgres 14 → 19 (`19-vectorchord1.5.0-upgrade`), the manifest names it as `postgres-upgrade`. Lunchbox
  starts an existing database with it (the cluster is converted into `postgres/19/`, the old one kept as
  `postgres/14.bak/`), then switches to the plain image, so an upgraded box ends up like a fresh install.
  Otherwise a hook does dump → new empty cluster → restore. The snapshot is the fallback either way.
- **Migration time:** the database migrates when the server starts; with a big library that can take a
  long time. The health check waits up to `migrate_timeout_min` (default 30) and watches the server log
  for a migration error, which fails it immediately.
- **Health:** `GET /api/server/ping` returns `pong`, `GET /api/server/version` matches the manifest, all
  containers are `healthy`, and the asset count from `/api/server/statistics` (admin key) is ≥ the count
  before the update. Photos vanishing from the database means a failure, even if everything looks up.
- **Jobs** are paused before the update and resumed after it's healthy, so thumbnail and ML work don't
  slow the migration.

### Nextcloud

- **Majors:** one at a time, enforced by `upgrade_from`. Minors are just a new pinned digest.
- **Migrate:** after `up`, run `occ upgrade`, then `occ db:add-missing-indices`, `db:add-missing-columns`,
  `maintenance:repair`, install the pinned `nc_apps` versions, and turn maintenance mode off. Maintenance
  mode is on only while the database is dumped, and off again before the snapshot, so a rollback never
  brings back a Nextcloud stuck in it.
- **Health:** `occ status --output=json` shows `installed:true`, `maintenance:false`,
  `needsDbUpgrade:false`, and the expected version. `status.php` over `127.0.0.1` returns 200. A WebDAV
  `PROPFIND` as the support user succeeds. `occ app:list` shows the pinned apps enabled.

### OS updates (requirement 7), kept separate

- `unattended-upgrades` with the `Debian-Security` origin (and Debian's `docker.io` comes with it, §2),
  plus Tailscale's repo. Nothing from the Lunchbox manifest.
- `Automatic-Reboot` at 05:30 when the kernel needs it, after both the update window and the backup.
  After the reboot the heartbeat reports the uptime, so a box that doesn't come back is noticed.
- The heartbeat (§6) includes "security updates pending" and "reboot needed", so a box that's stopped
  patching itself shows up.

---

## 6. Report-back

### Decided: Healthchecks.io now, with a protocol that doesn't tie us to it

Two things that are easy to mix up:

- **The protocol:** a box makes a plain HTTPS request to its own URL: `…/<id>` for OK, `…/<id>/fail` for a
  failure, with a small JSON body. Lunchbox only ever speaks this.
- **The service** that receives the pings and emails Matt when one says "fail" **or doesn't arrive**. That
  second part (noticing silence) is the bit that's work to build yourself.

**Start with Healthchecks.io** (hosted, free for 20 checks): nothing to build or run. If it ever stops
suiting (more boxes than the free plan, or wanting it all on there-ish's own setup), any of these takes
the same pings, so moving is just a new URL per box (`lunchbox set report-url`, or in a signed manifest):

| Later option | Work | Runs on |
|---|---|---|
| Healthchecks.io paid plan | None | Their servers |
| Self-hosted Healthchecks (open source) | An evening; then keeping it updated | A small server that isn't one of the boxes or the home server, or a cheap VPS |
| A Cloudflare Worker on there-ish.com that takes the same URLs, stores the last ping, runs a schedule to spot missing ones, and emails | A day or two to build | Cloudflare's free plan, where there-ish's sites already are |

**One check per box** (not two, so the free plan covers 20 boxes). The daily heartbeat reports the worst
of: the box is up, the backup is recent, and the last update worked. A failed update keeps the check
failing every day until it's fixed, rather than one alert that the next heartbeat clears. Update
results also go in the body.

Each ping includes a small JSON body (Healthchecks keeps it with the ping), and it holds **nothing about
the family's content**:

```json
{"box":"lb-0007","lunchbox":"1.2.0","serial":7,"channel":"stable",
 "result":"ok","apps":{"immich":"v2.6.1","nextcloud":"33.0.6"},
 "backup":{"last_ok":"2027-01-15T03:41:00Z"},"disk":{"ssd_free_pct":71,"data_free_pct":58},
 "security_updates_pending":0,"reboot_required":false,"uptime_days":12}
```

- **A failing backup is a failure.** If the last successful B2 sync is more than 3 days old, the
  heartbeat pings `/fail`. A box that's on but not backing up is the most dangerous kind.
- **What else fails the heartbeat:** an app that isn't healthy; backup not set up, or a failed restore
  test; the last update failed (until a newer serial succeeds); no successful update check for 7 days;
  a disk more than 90% full. The body lists them under `problems`. The heartbeat runs daily at 07:00
  plus up to an hour (`lunchbox-heartbeat.timer`), after the night's backup and update.
- **Why Healthchecks rather than a home-made endpoint:** it's free to start with, alerting by email or
  ntfy is already built, "the ping didn't come" is handled for us (which a push endpoint would have to
  build), and it's open source, so it can be self-hosted later with the same URLs. A Cloudflare Worker
  with D1 would also work, but means more to build and look after.
- **Why not over the tailnet to the home server:** report-back would then depend on Matt's house being
  online, and DIY users have no such server.
- **DIY users** set `REPORT_URL` to their own Healthchecks check, or leave it empty to turn reporting off.
- The customer is told what's sent, in the handover notes, the privacy note and the support panel.

---

## 7. Remote access

### Tailscale (the default): the box lives in the customer's tailnet

**Changed at the fifth review.** The first design kept every box in Matt's support tailnet and shared it
*to* the customer. That makes leaving support painful: the box would have to move tailnets, every app
address would change (`<box>.<support-tailnet>.ts.net` → `<box>.<their-tailnet>.ts.net`), and every phone
and laptop would need setting up again (Immich, the Nextcloud app, DAVx⁵, music apps). So it's reversed:

- **Before handover** (install, burn-in, `new-box.sh`): the box is in Matt's support tailnet, via the USB
  stick's tagged key (§3). No family devices are set up yet, so nothing depends on its address.
- **At handover, once:** `lunchbox handover` moves the box into **the customer's own tailnet**: it runs
  `tailscale logout`, then `tailscale up`, and shows the sign-in link as a QR code; the customer signs in
  with their own free Tailscale account. Every family device is then set up with the box's address in
  *their* tailnet, which never changes again.
- **Key expiry:** a device the customer adds expires after 180 days unless key expiry is turned off.
  Handover walks the customer through **Disable key expiry** in their console, and the heartbeat warns
  30 days ahead if it's still on (`tailscale status --json` shows the expiry).
- **Matt's access is a share the other way:** the customer **shares the box to Matt's support tailnet**
  (Machines → the box → Share, handover walks them through it). Matt's laptop can then reach the box;
  the box still can't reach anything of Matt's. Matt logs in with ordinary SSH and his own key, which the
  box only accepts while the support switch is on.
- **Family members** join the customer's tailnet as users (their Tailscale plan allows several), or use
  the customer's login on their devices. That's the customer's tailnet and their choice, as with any
  Tailscale setup.
- **Apps over HTTPS:** `tailscale serve` as in the guides (Nextcloud on 443, Immich on 8443), with the
  certificate for the box's name in the customer's tailnet.
- **Things for the first spike to confirm:**
  1. that Matt can SSH to a box shared into his tailnet (plain OpenSSH over the share; Tailscale SSH is
     not needed);
  2. that the support tailnet's policy lets Matt's laptop reach shared-in boxes and nothing else;
  3. moving a box from the support tailnet to another tailnet with `logout` / `up`, unattended apart from
     the customer's sign-in.

**What this gives:** leaving support is just removing a share (below), the box's address belongs to the
customer from the start, and the first design's open question about certificate names on shared devices
goes away.

### Who owns the support tailnet

A tailnet is tied for good to the identity it was created with (the home notes already hit this: a
GitHub-login tailnet can't be moved to another login, and renaming that login locks the admin console
until Tailscale support fixes it). So the support tailnet shouldn't belong to Matt's personal account.

**Decided: a new GitHub organisation, `lunch-lady`, used only as the support tailnet's identity.** The `there-ish` account owns
it, with a second owner so a lost sign-in can't lock Matt out; it holds no repos. The Lunchbox repo stays with there-ish, like the other there-ish repos.

- **Why a separate org rather than the `there-ish` one:** it can be made today, without waiting for the
  personal account's rename, and the tailnet never depends on what happens to the `there-ish` name.
- **Pick the name once.** The tailnet follows the org's name, so renaming the org later would cause the
  same lock-out as renaming a personal account. Check the name is free on GitHub first.
- **Not a second personal GitHub account:** an account is meant for one person, GitHub's terms limit
  people to one free personal account (plus a machine account), and handing it on means handing over a
  login.
- **To confirm at the spike:** that Tailscale's sign-up offers a GitHub organisation as the tailnet's
  identity. If it doesn't, the fallback is a passkey sign-up with a dedicated email address.

Until then, the spike and the VM tests use a throwaway test tailnet, so nothing waits on it.

### The customer's support switch (requirement: "customer-controlled on/off")

Not hard: roughly a day's work on top of the rest. It's a small **support panel**, a page on the box at
`https://<box>…:8001`, served the same way as the apps (`tailscale serve`, bound to `127.0.0.1`), written in
Python's standard library (Python is in Debian's base install), with a password set at handover. It shows:

- the box's health, last backup, last update and versions (useful to the customer on its own);
- **Support access: on / off**.

**Off** does this, all on the box, so Matt can't undo it:

- Matt's SSH keys are moved out of `authorized_keys`, so nothing Matt has can log in;
- the app admin accounts' passwords stay unknown (nobody keeps them, see §3), so there's no way in to
  reset them either;
- the heartbeat says `support: off`, and Matt's tools refuse to open a session.

The customer can also remove the share in their Tailscale console at any time, which cuts Matt off at the
network as well; the panel says so.

**Updates, backups and reporting carry on** while support is off: they're what keep the family's photos
safe, and they don't need anyone to log in. Turning it back **on** restores the keys and SSH.

**Honest limit, for the privacy note:** signed updates run as root, so whoever holds the signing key could
in principle ship code that reads files. The safeguards are transparency (the code is GPL and public, every
manifest is public and points at a tagged public release) and the next option.

### Leaving support entirely (`lunchbox release`)

A separate, deliberate step from "off" (decided), because a customer may want support off most of the time
and on only when something breaks. Because the box already lives in the customer's tailnet, **nothing
changes for the family's devices**. Release is run from the panel (with a typed confirmation) or by Matt
at the customer's request, and:

1. removes Matt's SSH keys for good and turns the support switch off permanently;
2. asks the customer to **remove the share** to Matt's tailnet (the panel links to the right page), and
   Matt removes it from his side too;
3. deletes the box's Healthchecks check (or points reporting at the customer's own URL, or turns it off);
4. asks: **keep getting signed updates** from the stable channel (recommended: it needs no access to the
   box), or stop updates and manage the box themselves from then on, like a DIY box.

The box is then exactly a DIY box. Nothing the customer relies on (their tailnet, their B2 account, their
rclone passwords) depended on Matt.

As built (step 8): Matt's SSH public keys sit in `/etc/lunchbox/support-keys` (from the install stick), and
an sshd drop-in makes sshd take the `lunchbox` user's keys only from `/etc/ssh/lunchbox/authorized_keys`,
which `lunchbox support on|off` fills or empties; off also ends open sessions, and a re-install keeps the
switch where it is. The drop-in also turns off password and root logins, and is only written on a box
with support keys, so a DIY box's own SSH set-up is never touched. The heartbeat reports `support`
(`on`, `off`, `released` or `none`) and fails 30 days before the box's Tailscale key would expire. The
panel is `panel/panel.py` (`lunchbox-panel.service`) on `127.0.0.1:8101`, published on 8001: a PBKDF2
hash of the family's password, five wrong passwords lock sign-in for a minute, sessions in memory only,
`SameSite=Strict` cookies and a per-session token on every form, and every change made by running
`lunchbox`, with a new member's password passed on stdin. `lunchbox release` (or the panel, with
`release` typed) removes the keys file for good, sets `REPORT_URL` to empty or the customer's own
`https://` URL, and with `--updates stop` turns the update timer off for good.

### Cloudflare Tunnel (documented fallback, not installed by default)

`docs/cloudflare-tunnel.md` explains how to run `cloudflared` as one more Compose service, publish Nextcloud
and Immich on the customer's own domain, and put **Cloudflare Access** in front of them. Use it when a
family can't run Tailscale on a device (a smart TV, a work laptop), or wants public Immich share links.
Notes for the doc: Cloudflare's terms on serving lots of video through a tunnel (check the current terms),
the 100 MB upload limit on the free plan (Nextcloud chunks uploads, so it's fine; check Immich's phone
uploads), and that the apps are then on the internet, so 2FA in the apps becomes essential.

---

## 8. Backup (unchanged in spirit from the guides)

- **Nightly** (`lunchbox-backup.timer`, 01:00 plus up to 30 min, before the 02:00 update window):
  1. Under Lunchbox's lock: dump each database while its app runs (`dbdumps/nightly/`: Nextcloud's with
     `mariadb-dump --single-transaction`, as the guides do; Immich's with `pg_dumpall`, as Immich's own
     backups do), take a read-only snapshot of each app, and copy it to `data/state-copy/<app>/` without
     the database files (the dumps cover them) or caches, plus `<app>.owners`, a list of owners and modes,
     which a bucket can't keep. `/etc/lunchbox` (secrets included: they're what the dumps' passwords
     match) and Lunchbox's records go to `data/hostconfig/lunchbox/`.
  2. Without the lock, so an update isn't held up: `rclone sync` the data disk to `crypt:`, with the
     guides' excludes plus `dbdumps/pre-update/`, and `--bwlimit "07:00,2M 23:00,off"`. B2 keeps replaced
     and deleted files for 30 days by the bucket's lifecycle rule. If last night's upload is still going
     (the first one takes days), tonight's is skipped.
- **Storage:** the customer's own B2 bucket (below). DIY boxes can instead use any S3-compatible service
  (`backup setup --s3 <url> --bucket <name>`) or a folder on a mounted USB disk or network share
  (`--folder <dir>`); the encryption is the same. The VM tests use a folder shared in from the laptop.
- **The B2 account is the customer's own**, set up at handover by `lunchbox backup setup` (decided). It
  can be run again later, so a customer who isn't ready at handover can do it afterwards (`--replace`
  starts again with a new bucket and passwords, leaving the old backup where it is):
  1. Beforehand, the customer makes a Backblaze account and adds a card (the handover email walks them
     through it; the price of the box doesn't include B2).
  2. In the session they create one **master application key** in the B2 console and paste it into the
     prompt (not echoed, never written to disk).
  3. The script uses it once to create a private bucket (`lunchbox-<random>`) with the 30-day lifecycle
     rule, and a **key for that bucket only** (list, read, write and delete files), which goes into
     `rclone.conf`. Then it forgets the master key and tells the customer to delete it in the console.
     The storage cap can only be raised in the B2 console, so the handover checklist does that.
  4. It generates the two rclone crypt passwords (6 groups of 5 letters and digits, none that are easily
     misread), shows them once with the bucket and its key for the handover sheet, and runs the first
     small upload (settings, dumps and state copies) and reads it back while everyone's still there.
     The photos and files then go up over the following nights.
- **Who keeps the crypt passwords:** the customer only (printed sheet, plus their password manager if
  they have one). Matt keeps no copy, so "can't see their files" holds for backups too. The flip side is
  stated on the sheet in bold: lose the sheet and the box together, and the backup can't be read.
- **Until backup is set up** the heartbeat reports `backup: not configured` as a failure, so a box can't
  quietly go weeks without an off-site copy. The first upload gets 14 days before it counts as late.
- **Restore test:** `lunchbox backup --verify` monthly (`lunchbox-verify.timer`): downloads a random
  sample of 20 photos and files from the last finished upload and compares them byte for byte, and
  checks both dumps read back whole. The result goes in the heartbeat.
- **Rebuild:** `lunchbox restore` on a freshly installed box: the bucket, its key and the two passwords
  from the handover sheet → download everything → put back the secrets and each app's state → load each
  database from its dump into a new, empty one → start the apps → `occ files:scan`. This matches
  *Rebuild and Recovery* §5, with the steps scripted. The new box must run the same app versions as the
  backup (a dump only loads into the version that made it); restore checks and says which serial to
  install first. A box that already has photos is only overwritten with `--overwrite`. Afterwards the
  nightly backups carry on into the same bucket.
- **Names too long to store (0.1.1).** Encryption makes every part of a path longer (a 144-character
  name comes out at 256), and B2 refuses paths over 1024 bytes. Before each upload `lib/backup_names.py`
  works out each path's encrypted length from rclone.conf's settings; anything too long is skipped (a
  folder whole) and listed, instead of failing the night. `last-backup.json` and the heartbeat count
  them, the panel says how many, and `lunchbox backup status` lists them. (On the first box, 977 build
  files did this on 23 Dec 2026.)

---

## 9. Repo layout

```
lunchbox/
├── README.md                What it is, DIY install, verify-then-run commands
├── DESIGN.md                This file
├── LICENSE                  GPL-3.0
├── AGENTS.md                Working rules for this repo (for any coding agent)
├── CLAUDE.md                One line, @AGENTS.md, for Claude Code
├── bin/lunchbox             The one entry point (install, update, status, handover, backup, restore, rollback, report, selftest)
├── VERSION                  this release's version
├── lib/                     common.sh (logging, ensure_*), config.sh (box.env, secrets), manifest.sh (fetch,
│                            verify, plan), snapshot.sh (btrfs), journal.sh, system.sh (packages, Docker, slice,
│                            OS updates), disks.sh, compose.sh (render, pull, up, health), tailscale.sh,
│                            update.sh, backup.sh, heartbeat.sh, extras.sh, ownapps.sh (`lunchbox apps`),
│                            vm.sh (`lunchbox vm`), import.sh (`lunchbox import`)
├── apps/
│   ├── immich/
│   │   ├── compose/         v2.5.yml, v2.6.yml … (templates; digests filled in from the manifest)
│   │   ├── hooks/           one-off migrations, named after the template they lead to
│   │   ├── app.sh           .env values, first start (admin, API key, settings), configure, health
│   │   ├── dump.sh  restore.sh   (later builds)
│   ├── nextcloud/           the same, plus occ helpers and pinned app installs
│   ├── collabora/           compose template, health check (joined to Nextcloud on the `office` network)
│   ├── homepage/            compose template and config (widgets use read-only keys, as in the guides)
│   ├── navidrome/  jellyfin/   optional extras: the same shape (enable and disable are in lib/extras.sh)
├── panel/                   the support panel (Python standard library only): status, support on/off, release
├── system/                  systemd units and timers (update, heartbeat, backup, the panel), and
│                            lunchbox-vm@.service, the locked-down QEMU service for isolated VMs,
│                            unattended-upgrades config, daemon.json, sysctl, journald limits
├── channels/                the signed canary manifest and its .minisig (pilot and stable live in the gate, §4)
├── gate/                    the Cloudflare Worker in front of pilot and stable (§4, "Paid updates"), and its tests
├── keys/                    minisign public keys (primary and backup). Never secret keys
├── installer/               build-iso.sh, preseed.cfg, pick-disk.sh (which disk is which), late.sh, the
│                            first-boot service and script, box.env.example
├── tools/                   For Matt's laptop: keygen.sh (signing keys, once), make-manifest.sh (resolve
│                            digests), make-release.sh (tarball, tag, GitHub release), sign.sh, promote.sh
│                            (canary → pilot → stable), new-box.sh (box ID, channel, Healthchecks check, over SSH),
│                            gate.sh (the paid updates gate: setup, deploy, publish, issue and revoke keys)
├── docs/                    cloudflare-tunnel.md, handover.md (printed sheet template), support.md, privacy.md
└── tests/
    ├── unit/                bats: manifest checks, version paths, journal and rollback logic with docker stubbed out
    ├── fixtures/            test key pair (test-only, clearly named), sample manifests (good, tampered, replayed, …)
    └── vm/                  run.sh, scenarios/*.sh, cloud-init and preseed for test VMs
```

The manifests are in `channels/` (§4). Secret signing keys, Tailscale and
Healthchecks API tokens, and per-box `box.env` files never go in either repo; `tools/` reads them from
`~/.config/lunchbox/` on Matt's laptop.

**Rollout (requirement 5):** `tools/promote.sh pilot` copies the manifest that was applied on canary into
`channels/pilot.json`, changes `channel`, gives it a new serial and signs it; `tools/gate.sh publish pilot` puts it in the paid
updates gate (§4; pilot and stable aren't committed). It's meant to **refuse**
unless the canary box's latest heartbeat reports that manifest applied OK and its check has stayed green
for at least 3 days since. The same goes for stable, which needs pilot to have been green for at least 7
days. Both checks use the Healthchecks API.

---

## 10. Test plan (VM-based)

This laptop has KVM. Tests use **plain QEMU/KVM** (as the spike did, after libvirt's VM boot-looped), one VM at a time
(8 cores and 16 GB here; a test VM gets 4 vCPU, 6 GB RAM, a 40 GB "SSD" disk (100 GB for the stick test) and a 60 GB "data" disk (200 GB there),
UEFI). The packages needed (`qemu-system-x86`, `qemu-utils`, `genisoimage`, `minisign`, `shellcheck`, `bats`,
`jq`) are installed when building starts.

**Cleaning up:** `tests/vm/run.sh` stops every VM and deletes every disk it created, from a `trap`,
whether the tests pass, fail or are interrupted. A final step lists any leftover `lunchbox-test-*`
QEMU processes and fails if there are any.

### Layers

| Layer | Runs | What |
|---|---|---|
| Static | Every commit (and GitHub Actions) | `shellcheck` on everything, `bats tests/unit` |
| Unit | Every commit | Manifest checks: good, unsigned, tampered body, signed by an unknown key, wrong channel, replayed serial, expired, an image without a digest, an unknown schema. `upgrade_from` and step-path logic. Journal resume. Rollback decisions with `docker`, `btrfs` and `occ` stubbed out |
| VM: install | Before each release | Bare install from the built ISO with a test `box.env` → everything healthy. **Re-run `lunchbox install`** → "nothing to do", fingerprint unchanged. Second VM from the same ISO → **same fingerprint** |
| VM: update | Before each release | Install at manifest N-1 (real older Immich and Nextcloud) and **seed data** (2 users, about 50 test photos and videos, Nextcloud files, a calendar), then apply N → healthy, versions match, asset and file counts the same, the test photos still open |
| VM: failure | Before each release | (a) an image digest that doesn't exist → fails in `prepare`, nothing touched. (b) a health check made to fail (a template that breaks the app) → rolled back, data intact, report says so. (c) **power off the VM mid-migration** → on boot, rolled back automatically. (d) a tampered or replayed manifest served → ignored. (e) the disk nearly full → refused in `check` |
| VM: majors | When a manifest crosses one | Nextcloud N → N+1; an Immich release with a template change or migration hook, run against the seeded data |
| VM: backup | Before each release | Backup to a **folder on the laptop shared into the VM** (QEMU virtfs) standing in for B2 (the same rclone crypt setup; only the storage line of `rclone.conf` differs), with a stand-in for Healthchecks on the laptop catching the heartbeats. Then the VM is destroyed and `lunchbox restore` runs on a second fresh VM → every photo and file matches byte for byte, logins work, counts match (changed while building step 5: no MinIO container needed) |
| VM: isolation | Before each release | (a) A memory hog and a CPU burner as own apps → they're capped or killed, the family apps stay healthy and keep their memory. (b) An isolated VM tries to reach the LAN, the host, the host's Tailscale address and the family apps' ports → all blocked; the internet works. (c) A plain `docker run` lands under `apps.slice`; one started outside every cap is reported. (An own app's images are safe from the update's prune by construction: it only removes images named in Lunchbox's own manifests, and never one in use) |
| VM: import | Before each release | A guides-style server is built in one VM (Nextcloud, Immich and Navidrome as the guides run them, seeded with test data, the nightly dump, Immich's own backup, a `vzdump` of CT 100, shifted owners); its data disk goes into a second VM, where `install` stops before the apps and `lunchbox import --from-guides` brings everything across → healthy, every photo and file byte for byte, the old users and logins kept; then `--undo` puts the owners back |
| VM: extras | Before each release | Enable each extra on an installed box, update with all of them enabled, disable one and check its data is still there, enable it again |
| VM: reboot and OS updates | Before each release | Run unattended-upgrades by hand, reboot, everything comes back, the heartbeat shows the reboot |
| Tailscale | Manual, at the spike and when Tailscale changes | A test tailnet with an ephemeral tagged key: join, `serve`, move the box to a second test tailnet with `logout` / `up`, share it back, SSH over the share |
| Hardware | Every sold box, before it ships | Install from USB on the real box, SMART checks on both disks, a 24-hour burn-in with the heartbeat green, restore test, handover sheet printed |

The canary (Matt's family server) and the pilot (his brother's box) are the last layer: real data, real
phones, a real quarterly upgrade, before stable gets it. The brother's box spends its burn-in weeks at
Matt's house on the canary channel, so the `debian` target gets real canary time before it's handed over.

Manifests in the tests are signed with a **test key** in `tests/fixtures/`, served from a local HTTP
server on the host. A test VM is given that public key, never the real one.

---

## 11. Build order (after review)

1. **Spike, about a day** (done 20 Dec 2026; findings in §13): Debian 13 VM; Docker from Debian's packages with Immich's compose; Btrfs
   snapshot and rollback of a migrated Immich database; slice limits under load; an isolated libvirt VM; the
   Tailscale questions (§7, and the GitHub-org sign-up). Findings go back into this document.
2. The `lib/` core with unit tests: manifest verification, journal, snapshot (done 20 Dec 2026:
   `lib/common.sh`, `manifest.sh`, `journal.sh`, `snapshot.sh`; 69 bats tests in `tests/unit`, run by
   `tests/run.sh` and GitHub Actions).
3. `lunchbox install` for Immich, Nextcloud, Collabora and Homepage on the `debian` target; VM install tests
   (built 20 Dec 2026: `bin/lunchbox install|status|health`, `lib/` config, system, disks, compose and
   tailscale, `apps/<app>/app.sh` and compose templates, `tools/make-manifest.sh`, `tests/vm/run.sh install`.
   `tests/vm/run.sh tailscale` (manual, needs a tagged key) installs joining the `lunch-lady` tailnet:
   tagged, no key expiry, key file deleted, tailnet DNS ignored, apps over HTTPS with `tailscale serve`
   from the box and from Matt's laptop; 10 passed on 20 Dec 2026. The tailnet needs MagicDNS and HTTPS
   certificates on, and the first request on each port waits for its certificate).
4. The updater with rollback; VM update and failure tests (built 20 Dec 2026: `lib/update.sh`, `lunchbox
   update|recover`, the daily timer and boot-time recovery in `system/`, per-app Btrfs subvolumes and
   snapshots, the apps' stop/dump/migrate hooks; `tests/vm/run.sh update` installs release 1, seeds 20
   photos and 5 files, then: tampered and replayed manifests ignored, a missing image and a nearly full
   disk refused before anything changes, a broken Immich rolled back while Homepage keeps its update, a
   power cut during Immich's migration rolled back at boot, then the real update to Immich v4.0.0 with
   Postgres 14 → 19; every photo and file checked byte for byte after each. All 35 checks passed on
   20 Dec 2026 (the reinstall check's log naming was fixed after the run; both reinstalls had reported
   nothing to do). Not yet VM-tested: Lunchbox updating itself, and a fresh install straight onto
   Immich v4).
5. Backup (`backup setup`) and restore; heartbeat and reporting (built 20 Dec 2026: `lib/backup.sh`,
   `lib/heartbeat.sh`, `lunchbox backup [setup|--verify|status]`, `restore`, `heartbeat`, their timers in
   `system/`, the apps' backup dump and restore hooks. `tests/vm/run.sh backup`: a box reports
   `backup: not configured`, is set up (sheet passwords, first upload read back), backs up nightly with
   nothing readable in the bucket, passes the restore test and reports ok; it's destroyed, a fresh box
   refuses wrong passwords and restores: every photo and file byte for byte, logins, counts, then backs
   up into the same bucket; a damaged backup fails the restore test and the heartbeat. 25 checks passed
   on 20 Dec 2026. Not yet tested against real B2: `backup setup`'s bucket and key creation is unit
   tested against a stand-in, so the first real run is at the pilot's handover or on Matt's own account).
6. Optional extras (`enable` / `disable`): Navidrome, Jellyfin. Nextcloud Notes added to every box's `nc_apps`
   (built 20 Dec 2026: `lib/extras.sh`, `apps/navidrome`, `apps/jellyfin`, `lunchbox enable|disable`.
   `tests/vm/run.sh extras`: a box installed with `EXTRAS=navidrome` (healthy, 127.0.0.1 only, its admin
   made, a Music tile); `enable jellyfin` (wizard done, libraries made, reachable from the LAN for TVs, a
   Films tile, the TVs' address printed); an update moving both extras on (Navidrome 0.64.2 → 0.65.0,
   Jellyfin 12.3 → 12.4); `disable navidrome` keeps its music and settings and a later `install` leaves it
   off; enabling it again keeps its admin; `disable jellyfin --delete-data` deletes nothing on a wrong
   answer and everything on its name. All 28 checks passed on 20 Dec 2026).
7. Own apps (`lunchbox apps`), isolated VMs (`lunchbox vm`) and `lunchbox import` from a guides-style server (including the extras' data)
   (built 21 Dec 2026: `lib/ownapps.sh`, `lib/vm.sh`, `lib/import.sh`, `lunchbox apps|vm|import`,
   `backup setup --existing`. VM tests: `isolation` 23 checks, `import` 16, and `backup` again 26, all
   passed on 21 Dec 2026. The import test found that Immich's own backups dump the one database, so they're
   loaded into `immich`, not `postgres`).
8. Installer ISO, handover, support panel and `release`, `tools/` (make, sign, promote, new-box).
   **Built** (21 Dec 2026): family members, `admin-login`, the support switch, `release`, `handover`, the
   panel, `lunchbox set`; the stick (`installer/build-iso.sh`, `preseed.cfg`, `pick-disk.sh`, `late.sh`,
   the first-boot service); `tools/keygen.sh`, `sign.sh`, `promote.sh`, `make-release.sh` and
   `new-box.sh`. Unit tests (165) pass; VM scenarios `support` (41 checks), `handover` (16) and `stick`
   (13: an empty UEFI machine installs itself from the built ISO, untouched, in about 16 minutes) pass.
   Not yet run for real: `make-release.sh` publishing, `new-box.sh` against a real tailnet and
   Healthchecks. The real signing keys were made on 21 Dec 2026 (`keys/`).
9. **Rollout:** move Matt's server onto Lunchbox (the canary; §12); build the brother's OptiPlex and burn
   it in at Matt's on the canary channel; hand it over as the pilot.
   **Canary live** (23 Dec 2026): Matt's server (a Dell OptiPlex 7070, no screen or keyboard) moved
   following `docs/move-home-server.md`, box `lb-0001` on canary serial 1; the guides' B2 backup carried
   on, reporting to Healthchecks. Two bugs found on the real hardware and fixed with VM tests: a data
   disk with a partition (as Proxmox makes it) was refused, and the import kept Nextcloud in maintenance
   mode. Next: the brother's OptiPlex.
10. **Once the first release is public:** add a note to the start of the Family Cloud guides recommending
    Lunchbox for an automatic install, and saying the guides still apply for a hands-on build (§12).

---

## 12. Decisions and open questions

### Decided at the first review (19 Dec 2026)

| # | Question | Decision |
|---|---|---|
| Q11 | Licence | **GPL-3.0** (`LICENSE`), as for Tin Can, without Tin Can's Google Play exception, which Lunchbox doesn't need. Selling boxes is fine under it; anyone who ships boxes with a modified Lunchbox has to publish their changes |
| Q1 | Support tailnet | A tailnet owned by a **GitHub organisation** for the business, not a second personal GitHub account (§7, "Who owns the support tailnet"). To confirm at the spike that Tailscale's sign-up offers an org; the test tailnet is used until then |
| Q3, Q8 | Whose B2, who keeps the crypt passwords | **The customer's own B2 account**, set up by `lunchbox backup setup` at handover or after it (§8). The crypt passwords stay with the customer only |
| Q9 | Support access | A **customer-controlled switch** in a small support panel on the box (§7). Off stops Matt's access; updates, backups and reporting carry on. Leaving support entirely is a separate `lunchbox release` |
| Q12 | Apps in v1 | Immich, Nextcloud (Calendar, Contacts), **Collabora and Homepage** |
| Q6 | Disks | **Two disks: an SSD for the system and app state, a CMR hard drive for data** (§2). Which box takes them is question A |

### Decided at the second review (19 Dec 2026)

| # | Question | Decision |
|---|---|---|
| Q1 | Support tailnet | A **new GitHub organisation just for Lunchbox** owns the tailnet and the repos (§7). Replaces the first review's "GitHub organisation for the business" |
| A | Hardware | **Refurbished OptiPlex towers or similar**: SSD + 3.5" CMR HDD, 16 GB+ (§2) |
| Q4 | Matt's home server | Stays on Proxmox with a `proxmox-lxc` target. **Superseded at the sixth review:** plain Debian everywhere |

### Matt's server: the move to plain Debian (decided at the sixth review)

CT 101 is retired and CT 102 was never set up, so only CT 100 moves. The photos and files stay where they
are on the HDD; only the SSD changes.

1. **Before:** update CT 100's Immich and Nextcloud to the versions in the first manifest; check last
   night's B2 sync finished; take fresh database dumps and a `vzdump` of CT 100 onto the HDD.
2. **The fallback, so you can go back to the server exactly as it was, Proxmox and all.** Either:
   - **a new SSD, with the current one kept in a drawer, untouched** (the quickest way back: swap it in).
     Lunchbox needs little: 128 GB is plenty (Debian, the images, the databases and their snapshots), so
     it needn't be a 512 GB one; or
   - **no new SSD (decided 20 Dec 2026: Matt has no spare, and will use a portable HDD):** before
     installing, with the server off and booted from a Clonezilla USB, save a compressed image of the
     whole SSD onto a portable HDD (not the data HDD the import changes; it only copies used space, so
     30–60 GB, about half an hour), and verify it. Proxmox's own snapshots don't count: they live on the
     SSD the install wipes.
     Going back is then: boot a live USB, write the image back to the SSD, then from the old Proxmox
     run the undo script the import left on the HDD (`bash .lunchbox-import/undo.sh`, below). Slower
     (an hour or two), but just as complete.
3. **Install from the Lunchbox USB stick** like any box. The installer finds the HDD already has data and
   **never formats a disk that holds a filesystem** unless told to with a typed confirmation, so it mounts
   it as the data disk as it is.
4. **`lunchbox import --from-guides`** (reversible: before changing anything it writes
   `.lunchbox-import/undo.sh` on the HDD, plain bash that puts the owners back as the guides had them;
   `lunchbox import --undo` runs it from the box, and the old Proxmox can run it too). The guides' folders
   already have Lunchbox's names and the same paths inside the containers, so nothing moves. It checks
   that CT 100's Nextcloud (from `config.php` in the newest `vzdump` in `dump/`) and the newest Immich
   database backup in `photos/backups/` (its version is in its name) match the box's manifest, and stops
   if not. Then it changes ownership from the LXC's shifted IDs (100000, 100033) to the normal ones,
   takes Nextcloud's code, settings and apps from the `vzdump` with only the database password replaced
   (so `instanceid`, `passwordsalt` and `secret` carry over and every phone stays signed in), loads
   `dbdumps/nextcloud.sql` and Immich's backup, resets Immich's admin password (the supported way in, as `support-login` will) to make Lunchbox's
   read-only key, and shows the new password once on the terminal, since on Matt's server the admin is a
   person (phones stay signed in; sign in with it and change it), brings Navidrome's and Jellyfin's settings
   across from the `vzdump` if they were there, and finishes as a normal install, with a Nextcloud file
   scan. `install` on a guides disk sets up the system and stops before the apps, saying to run the
   import. Notes are already Nextcloud files, so they need nothing of their own.
5. **Same B2 backup, no re-upload:** `lunchbox backup setup --existing <rclone.conf>` takes the current
   `rclone.conf` (its B2 remote and the crypt remote over it, renamed to Lunchbox's `store` and `crypt`),
   keeping its bucket path and passwords as they are (the guides use `b2:<bucket>/<path>`, where a new Lunchbox box uses
   `<bucket>/lunchbox`).
   Lunchbox's data folders keep the guides' names (`photos`, `files`, `music`, `dbdumps`), so the
   nightly sync carries on where it left off instead of uploading everything again.
6. **Tailscale:** handover moves the box into your family tailnet (as for a customer) and you share it to
   the support tailnet. Remove the old `svr` and `family-cloud` machines, and the box takes the name
   `family-cloud`, so every phone's addresses stay the same.
7. **Afterwards:** Proxmox's email alerts are replaced by the heartbeat; the old `vzdump` files on the HDD
   can go after a month.

About a day of hands-on work; plan a weekend so there's time to check everything. If anything goes wrong,
swap the old SSD back (or write its image back). Anything uploaded since the move is on the HDD, and the phones re-upload what the
old databases don't know about.

**clown-car** gets re-planned around this when its next stage starts: an own app with its own cores and
memory cap (§2, level 2), instead of CT 102. **The public demo** goes in an isolated VM (level 3).

### Decided at the third review (19 Dec 2026)

| # | Question | Decision |
|---|---|---|
| A2 | Storage | **4 TB standard, 2 TB for a smaller household** (§2) |
| B1, B3 | Canary and pilot | **Canary: Matt's family server**, as in the original requirement. **Pilot: the brother's box**, the first OptiPlex bought, on the `debian` target. It burns in at Matt's on the canary channel before handover (§10). No separate canary OptiPlex |
| B2 | Extras | **Navidrome and Jellyfin are optional extras** in Lunchbox, chosen at install or turned on and off later (§3). Memos was dropped on 20 Dec 2026 for Nextcloud Notes, part of every box |
| C | Support off / release | **Two separate functions**: off pauses Matt's access (still updated); release leaves support (§7) |

### Decided at the fourth review (19 Dec 2026)

| # | Question | Decision |
|---|---|---|
| Q1 | Support tailnet | The new GitHub org is **only the tailnet's identity**; the Lunchbox repo stays with there-ish (§7). Replaces the second review's "repos move into it" |
| Q2 | Manifest repo | **One repo:** the signed manifests live in `channels/` in this repo, which is public before the first box fetches from it (§4) |
| Q5 | Cadence | Boxes apply any newer manifest on their channel; quarterly is Matt's publishing habit, with off-cycle releases for security fixes or when Immich's phone app needs a newer server (§5) |
| Q7 | Per-box settings | **One identical USB stick for every box**; the box joins the support tailnet and Matt gives it its ID and channel from the laptop with `tools/new-box.sh` (§3). DIY users write a `box.env` |
| Q10 | Report-back | **Healthchecks.io**, one check per box. Boxes speak the plain ping protocol, so a self-hosted Healthchecks or a Cloudflare Worker can replace it later by changing URLs (§6) |
| Q13 | Admins | **App admin accounts are never everyday accounts, in any app**, and no family member is an admin. Family members are added and removed through the support panel (§3) |
| Q14 | Docker | **Debian's `docker.io`**: same engine and speed, less upkeep (§2) |

### Fifth review (19 Dec 2026)

| # | Question | Outcome |
|---|---|---|
| Own apps | People running their own apps alongside | Supported. Since the sixth review: three isolation levels on plain Debian (§2, "Running your own things alongside") |
| Leaving support | Doesn't moving tailnets mean reconfiguring every device? | Yes, so the design is **reversed**: the box lives in the customer's tailnet from handover and is shared *to* Matt. Leaving support is removing the share; no device changes (§7) |


### Decided at the sixth review (19 Dec 2026)

| # | Question | Decision |
|---|---|---|
| D, E | Proxmox | **Plain Debian on every box, Matt's server included**, so Matt gets the same automation as customers and his server is a true canary. No Proxmox target; DIY Proxmox users run Lunchbox in a Debian VM (§2) |
| | Isolation | **Three levels** (§2): family apps protected; own apps (clown-car) in capped slices that can't take what the family apps need; anything public-facing (the demo) in an isolated KVM VM with no route to the family apps, the LAN or the tailnet |
| | The move | CT 100 moves to plain Debian on a new SSD, with the old SSD kept as the fallback; data stays on the HDD, the B2 backup carries on (above) |
| | Guides | **Kept as they are**, with a note at the start recommending Lunchbox for an automatic install and saying the guides still apply for a hands-on build. Added once Lunchbox's first release is public, since pushing the guides publishes the website (§11, step 10) |

### Decided at the seventh review (28 Dec 2026)

| # | Question | Decision |
|---|---|---|
| | Paid updates | **A licence-key gate** in front of the pilot and stable channels (§4, "Paid updates"): **AUD 30 a year** through the existing Gumroad shop; boxes there-ish sells include the **first year**. Lapsed boxes keep running, without updates. The code stays GPL and free |
| | Defaults Matt can change | 14 days' grace after a subscription ends; no binding of a key to one box in v1; pilot boxes get free keys there-ish issues itself |

### Still open

- **Paid updates (§4), waiting on Matt:** the gate is deployed and checked against a real Gumroad test
  purchase, including cancelling (28 Dec 2026). Left: an end-to-end update through the gate on pilot
  (Matt signs), switching `MANIFEST_URL`'s default, and the website's price, terms, refund policy and
  privacy note before the product is published.
- **The box as a Tailscale exit node (raised 29 Dec 2026).** Matt's own box does this by hand so the
  family can use guest Wi-Fi (caravan parks, hotels) safely: their phones and laptops send everything
  through the box at home. **Decided 29 Dec 2026: on every box (not tied to the update subscription),
  off by default. Decided 30 Dec 2026; built for 0.1.1 (owner guide: `docs/guest-wifi.md`):**
  - `EXIT_NODE=on|off` in `box.env` (default off), so it survives a rebuild. `lunchbox exit-node on|off`
    and a panel switch both set it. On, Lunchbox writes the sysctl file (`net.ipv4.ip_forward`,
    `net.ipv6.conf.all.forwarding`, and `net.ipv6.conf.all.accept_ra = 2`, or the box loses its home
    IPv6 address) and runs `tailscale set --advertise-exit-node`; off undoes both.
  - Approval stays with the owner, in their Tailscale console. The panel shows "on, waiting for approval"
    with a link to the console until Tailscale reports it approved, then "on and ready".
  - Handover and joining switch from `tailscale up` to `tailscale set` where the box is already in a
    tailnet, since Tailscale refuses `up` with fixed flags once other settings are on.
  - A one-page owner guide: log in to the guest Wi-Fi first, then pick the box as exit node; turn off
    "Allow local network access"; it's limited by the home upload speed and shares it with the nightly
    backup (02:00–05:00); turn it off at home.
  - Still to check, not build: a box shared into the support tailnet shouldn't be usable as an exit node
    from there.
- **An owner's own SSH keys, apart from support (decided 30 Dec 2026, built for 0.1.1).** Turning
  support off cuts the support keys, which on Matt's box were also Matt the owner's only way in. Every
  box gets a second key list, `/etc/lunchbox/owner-keys`, empty by default, that the sshd drop-in always
  includes and that the support switch and `lunchbox release` never touch. Owners add or remove keys in
  the panel (behind the family password) or with `lunchbox owner-key add|remove|list` on the box. Support
  doesn't add owner keys: support has sudo, so this is a rule Matt keeps, not something the box can
  enforce, and the panel is the owner's own way. The heartbeat reports how many owner keys there are,
  never the keys. Matt's box gets Matt's key when 0.1.1 goes on.
- **Before the first paid customer:** the support tailnet's Tailscale plan (§13). The support tailnet's
  GitHub org is `lunch-lady`.

---

## 13. Spike findings (19 Dec 2026)

Run on this laptop in a throwaway Debian 13 VM (QEMU/KVM, 4 vCPU, 7 GB, three disks like a box), with the
scripts in `spike/`. The VM was deleted afterwards. The Tailscale part is still to do (below).

### Confirmed

| Question | Result |
|---|---|
| Debian's Docker runs Immich's compose files | **Yes.** Debian 13.8 ships Docker 26.1.5 and Compose 2.26.1; Immich v3.4.2's and v4.0.0's compose files (with `healthcheck.start_interval`) ran unchanged. Q14 stands: Debian's `docker.io` |
| Btrfs snapshot as the rollback point | **Yes, and fast.** Stop, then a read-only snapshot of `@state`: 0.01 s. `chattr +C` on Postgres's folder works and survives snapshots |
| A real breaking upgrade | Immich **v3.4.2 → v4.0.0**, released the day before, with Postgres **14 → 19 converted in place**: started and healthy in 23 s, all 20 test photos there |
| Rolling it back | Stop, swap the snapshot back in (0.03 s), start the old files: **Immich 3.4.2 on Postgres 14 again, 20 photos**. The compose files and `.env` live in `@state`, so they rolled back with the database, with no separate step |
| The upload gap after a rollback | As expected: a photo uploaded on v4 stayed on the data disk but wasn't in the restored database. The phone apps re-upload what the server doesn't know about; Lunchbox should report how many files are on disk but not in the database after a rollback |
| Level 2 isolation (own apps) | A memory hog asking for 2.4 GB in a 1 GB slice peaked at 895 MB; a 4-worker CPU burner was held to exactly its 2 allowed CPUs. **Immich's database call stayed at 3–4 ms throughout** (3 ms at rest) and all its containers stayed healthy |
| Level 3 isolation (the demo VM) | A Debian VM run by QEMU in a locked-down systemd service, with `IPAddressDeny`. **Control run, firewall off:** it reached the host's Immich two ways, the laptop's SSH and a Tailscale-range address. **Firewall on:** all of those timed out; the internet still worked |

### What changed in the design

- **Level 3 uses plain QEMU in a systemd service, not libvirt** (§2). The libvirt VM got stuck in a boot
  loop in the spike; plain QEMU on the same machine type and CPU booted every time. I didn't find the
  cause, and it may only happen when one VM runs inside another, but the systemd approach turned out
  simpler and stronger anyway: no bridge, no dnsmasq and no nftables rules to keep in step with libvirt's,
  one per-service firewall that covers everything the VM sends, and the sandbox options systemd gives any
  service.
- **The VM needs a public DNS resolver** (Quad9, as in the guides): DNS through the host goes to a private
  address, which the firewall rightly blocks.
- **Own apps' slices nest under `apps.slice`** (systemd treats the dash in `apps-clown-car.slice` as
  nesting). That gives a cap for all own apps together, as well as each one's own cap.
- **Immich templates need two paths.** Immich's v4 compose file pins Postgres 19 by tag only, not digest,
  and existing installs must use a different image (`19-vectorchord1.5.0-upgrade`) from new ones. So
  `tools/make-manifest.sh` adds digests itself, and an Immich template can name a different image for
  upgrades than for new installs. v4 also adds a `cache` mount.
- **Immich's own compose publishes port 2283 on every interface.** Lunchbox's templates bind it to
  `127.0.0.1`, as the guides do; the spike's level-3 control run showed why it matters.

### Tailscale (done, 20 Dec 2026)

Script: `spike/tailscale.sh` (Tailscale 1.106.6 from its trixie apt repository).

1. **Passed.** Tailscale's GitHub sign-up offers the `lunch-lady` organisation once GitHub has granted
   Tailscale access to it (GitHub → Authorized OAuth Apps → Tailscale → Grant). Only an org owner can create
   the tailnet.
2. **Passed.** A key generated with the tag switched on joins the box as `tag:lunchbox` with no key expiry.
   A key made without the tag joins as Matt's user with a 180-day expiry, so `install` must check
   `Self.Tags` after joining and stop if the tag is missing. The tag's owner is `autogroup:admin`.
3. **Passed.** Handover: `tailscale logout`, then `tailscale up --reset` prints a sign-in link; signing in
   as the customer put the box in the customer's tailnet, untagged, with a 180-day key expiry. The customer
   must disable key expiry, as §7 says.
4. **Passed.** The customer shares the box (Machines → ⋯ → Share…); Matt accepts the invite into the support
   tailnet. Matt's laptop, on the support tailnet profile, reached the box with plain SSH over the share.
   The laptop needs its own profile in the support tailnet (`tailscale login`, then `tailscale switch`).

**Tailscale plan for the support tailnet.** A GitHub-organisation tailnet starts on a 14-day Enterprise
trial; Matt chose the free Personal plan for now. The Personal plan is for non-commercial use, so before the
first paid customer, move to a paid plan for one user (tagged boxes aren't users) or confirm with Tailscale
that the free open-source GitHub plan covers it.
