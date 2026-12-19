# Lunchbox: design

**Status:** draft, revised after Matt's first review (19 Dec 2026). Nothing is built yet. Decisions so far
and the remaining questions are in §12.

Lunchbox turns a bare mini PC into a **Family Cloud** box (Nextcloud and Immich, reached over Tailscale,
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
| Base | Proxmox host with an Ubuntu 24.04 unprivileged LXC (CT 100), Docker inside it | **Debian 13 on bare metal, Docker Compose** (§2) |
| Disks | Proxmox and the containers on the SSD; photos, files, dumps and backups on the HDD | Two disks, as now: system and app state on the SSD (Btrfs); photos, files and dumps on the HDD |
| Apps | Immich, Nextcloud with MariaDB, Redis and cron, Collabora, Homepage, extras | v1: Immich, Nextcloud (Calendar and Contacts), Collabora, Homepage. Extras later |
| Versions | Immich pinned by hand; Nextcloud pinned to its major; the rest `latest` | Every image pinned **by digest** in a signed manifest |
| Updates | Monthly, by hand, following *Maintenance* | Scheduled, automatic, from a signed manifest, with automatic rollback |
| Rollback point | `vzdump` snapshot of the whole container | Btrfs snapshot of the app-state volume plus logical DB dumps (§5) |
| Off-site backup | `b2-backup.sh` from host cron: rclone crypt, 30 days of versions in B2 | The same script and settings, run by a systemd timer, and it reports back |
| Remote access | Tailscale on the host and in the container, `tailscale serve` per port | Tailscale on the box, in the support tailnet, shared to the customer |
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
- **Mini PCs are small.** An N100/N150 with 16 GB doesn't have room to spare for a hypervisor, and a
  customer will never use one.
- **DIY users can follow it.** "Install Debian, run this" is easier to explain and support than Proxmox.

**What Proxmox gives that Debian doesn't, and the replacement:**

| Proxmox feature | Replacement on Debian |
|---|---|
| `vzdump` snapshot as a rollback point | Btrfs snapshot of `/srv/lunchbox/state` (all databases, configs and rendered compose files) plus `pg_dump`/`mariadb-dump`. Taken in a second, rolled back in a second (§5) |
| Rebuild the box from a backup | `lunchbox install` on fresh Debian, then `lunchbox restore` from B2 (§8, "Rebuild") |
| Web UI | Not needed. Support goes over Tailscale SSH |

**Matt's home server.** It stays on Proxmox. Lunchbox runs there inside a **Debian 13 VM** rather than an
LXC, so it's the same target as a sold box and Btrfs snapshots work. How to move CT 100's data across is
covered in §12.

**Why Debian and not Ubuntu (which CT 100 uses):** there are no snaps, it's smaller, the release cycle is
slow and predictable (security support for trixie until about 2028, LTS to about 2030), and the
`Debian-Security` origin is easy to give unattended-upgrades on its own.

**Docker packages:** Debian's own `docker.io` and `docker-compose` packages, so Docker's security fixes come
through `Debian-Security` and unattended-upgrades like everything else (requirement 7). The other option
is Docker's apt repo, which is newer but brings outside updates that restart the daemon. Either way, set
`"live-restore": true` in `daemon.json`, so containers keep running when the daemon restarts. **To check
in the first spike:** that Debian 13's Docker and Compose versions handle Immich's compose file
(`extends`, `healthcheck.start_interval`).

### Disk layout

| Volume | Filesystem | Holds |
|---|---|---|
| SSD: `/` | ext4 | Debian, `/opt/lunchbox` (the scripts, one folder per release) |
| SSD: `/srv/lunchbox/state` | **Btrfs**, subvolume `@state` | Postgres for Immich, MariaDB for Nextcloud, Redis, Nextcloud `html/` and config, rendered compose files and `.env`s |
| SSD: `/srv/lunchbox/snapshots` | Btrfs, same filesystem | Read-only snapshots of `@state` (pre-update and nightly; keep the last 5) |
| Data disk: `/srv/lunchbox/data` | ext4 (or Btrfs) | `photos/` (Immich uploads), `files/` (Nextcloud data), `dumps/` (logical DB dumps), `hostconfig/` |

**Decided: every sold box has two disks**, an SSD for the system and app state and a CMR hard drive for
data, the same split as the home server. The installer refuses to run without a second disk (DIY users
can override with `LUNCHBOX_SINGLE_DISK=1`, which puts `data` in a folder on the SSD).

**Hardware note:** most true mini PCs (NUC-style, N100/N150) only take 2.5" drives, and 2.5" hard drives
are mostly SMR and top out around 5 TB. So "SSD + HDD" points at one of:

| Option | Fits | Notes |
|---|---|---|
| **Small-form-factor desktop** (OptiPlex SFF, HP ProDesk SFF, ThinkCentre SFF), used | NVMe + **3.5" CMR HDD** | Recommended. Same family as the home server, cheap used, 4–20 TB drives, quiet enough. Bigger than a mini PC |
| Mini PC with a 2.5" bay | NVMe + 2.5" drive | Only with a 2.5" **SSD** for data (4 TB SATA SSDs are affordable now); avoid 2.5" SMR HDDs |
| Mini PC with two M.2 slots | NVMe + NVMe | Fastest and quietest, dearest per TB |

The software doesn't care which; the choice is price, size and capacity (question A in §12).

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
   Per-box settings come from `box.env` on a small second partition of the USB stick (Q7). Plug in, power
   on, walk away; when it's finished the box shows up in Healthchecks and in the tailnet.
2. **DIY, on an existing Debian 13:** download a release tarball and its `.minisig`, check it with
   `minisign -V`, then `sudo ./lunchbox install`. The README gives the commands.

### Every box identical

- Software versions come only from the signed manifest the installer carries, so they're identical down to
  image digests.
- The only per-box differences are in `/etc/lunchbox/box.env` (box ID, channel, Tailscale auth key, B2
  bucket and key, report URL, timezone) and `/etc/lunchbox/secrets/` (generated passwords).
- `lunchbox status --fingerprint` prints a hash of everything that should match (Lunchbox version,
  manifest serial, image digests, rendered config with secrets masked). The VM tests compare it between
  two installs.

### Accounts and handover (requirement 1)

| Account | Who | Created | Can see family files? |
|---|---|---|---|
| Linux `lunchbox` user, Tailscale SSH | Matt (support) | Install | **Yes, technically:** root can read disks. Stated plainly in the handover notes. Only while the customer's support switch is on (§7) |
| Immich admin `support@<box>` | Matt | Install, random password **that nobody keeps**. Matt resets it over SSH when he needs it (`lunchbox support-login`), so it's only usable while support is on | No. Immich's admin can't open other users' photos (it sees names, emails and storage use, and can reset passwords) |
| Nextcloud admin `support` | Matt | Install, same as above | Not in the app. A Nextcloud admin can reset a user's password, which would give access; the privacy note says so |
| Immich and Nextcloud users | Each family member | `lunchbox handover` | Their own |

`lunchbox handover` is run with the customer present (or over a call). It asks for each family member's
name and email, and the customer types their own passwords (entered twice, never shown or logged). It
creates the Immich and Nextcloud users, sets the Immich storage labels **before any upload** (the guides'
hard-won lesson), shares the box to their Tailscale account (§7), sets the support panel password, runs
`lunchbox backup setup` (§8), and prints a handover sheet: addresses, phone app setup, the support panel,
and the rclone recovery passwords. If the customer would rather choose passwords
later, Immich users get its "must change password at first login" flag, and Nextcloud users get a one-off
password-reset link.

---

## 4. Manifest format and signing

### Where manifests live

A separate public repo, `there-ish/lunchbox-channels` (Q2), with one file per channel:

```
canary.json   canary.json.minisig
pilot.json    pilot.json.minisig
stable.json   stable.json.minisig
```

Boxes fetch from `raw.githubusercontent.com`. GitHub is just a file server here: a box trusts only the
signature, so a compromised GitHub account can stop updates but can't push one. DIY users can point
`MANIFEST_URL` and `MANIFEST_PUBKEY` at their own fork and key.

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
      "nc_apps": { "calendar": "6.1.2", "contacts": "8.1.1" }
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
- **`nc_apps`**: Nextcloud's own apps (Calendar, Contacts) are pinned too. App-store auto-updates are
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

---

## 5. Update and rollback

### Schedule

- `lunchbox-update.timer` checks **daily**, at a random time in the box's maintenance window (02:00–05:00
  local by default). The quarterly cadence (requirement 7) is a publishing policy; the box applies
  whatever its channel has whenever it's newer. That way an urgent security release (or an Immich release
  the phone apps need, Q5) can go out off-cycle with no change on the boxes.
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
  2  rollback    logical dump to data/dumps/pre-update/<serial>/ (pg_dumpall, mariadb-dump)
     point       → btrfs snapshot -r @state → snapshots/pre-<serial>-<app>
                 → record the current rendered compose and .env (they're in @state, so the snapshot has them)
  3  apply       render the new template with the pinned digests → docker compose up -d
  4  migrate     app-specific hooks (below), with a time limit per app
  5  health      app-specific checks (below), repeated until healthy or the time limit
  6a ok          journal "ok", keep the snapshot (pruned later), move on to the next app
  6b failed      ROLLBACK: compose down → replace @state with the pre-update snapshot
                 → compose up with the old files → health check again
                 → report "failed, rolled back" (or "failed, ROLLBACK FAILED": stop the app and leave it for Matt)
                 → don't attempt the other apps, and don't retry this serial until a newer one comes
after     prune images that no manifest in the last two serials uses; keep 5 snapshots;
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
- **Postgres major or extension changes:** a hook that does dump → new empty cluster → restore, inside
  the transaction. The snapshot is the fallback.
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
  `maintenance:repair`, install the pinned `nc_apps` versions, and turn maintenance mode off.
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

### Recommendation: Healthchecks.io-style pings, the URL set per box

Each box has **two checks** in Matt's Healthchecks.io account (the free plan covers 20; a paid plan or a
self-hosted Healthchecks covers more, Q10):

| Check | Pinged by | Period / grace | Says |
|---|---|---|---|
| `<box>-alive` | Daily heartbeat timer | 1 day / 1 day | Still alive. A missed ping alerts Matt (box off, network down, tailnet gone) |
| `<box>-update` | The updater, when it applies a manifest | Manual, with `/start` and `/fail` | Updated OK, failed (rolled back), or failed and the rollback failed |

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

### Tailscale (the default)

- **Matt's support tailnet:** a tailnet for there-ish boxes only, separate from the family tailnet. Which
  login owns it is below ("Who owns the support tailnet"). The box joins with a **tagged, reusable
  pre-auth key** (`tag:lunchbox`) from `box.env`. Tagged devices don't expire, so the guides' "Disable key expiry" step isn't needed.
- **ACLs in the support tailnet:** `tag:support` (Matt's laptop) can SSH to `tag:lunchbox` boxes
  (Tailscale SSH, with a check period). Boxes can't reach each other or Matt's devices.
- **Sharing with the customer:** `lunchbox handover` creates a node-sharing invite for the box
  (Tailscale API, with an API token kept on Matt's laptop rather than on the box). The customer accepts it
  with their own free Tailscale account and sees the box in their tailnet. Their devices reach the box,
  and the box can't reach their devices, which is how sharing works.
- **Apps over HTTPS:** `tailscale serve` as in the guides (Nextcloud on 443, Immich on 8443).
- **Things for the first spike to confirm** (not yet sure about):
  1. that a **tagged** device can be shared to another tailnet;
  2. which **name and HTTPS certificate** a shared device has in the customer's tailnet (the cert is for
     `<box>.<support-tailnet>.ts.net`; the phone apps need a name that resolves and matches it);
  3. how the customer adds family members (each with their own Tailscale login, shared to each, or one
     shared device for the household).
  If (2) doesn't work cleanly, the fallback is for the customer's own tailnet to hold the box (the
  customer signs in during handover), with Matt's access through a second share in the other direction.
  That reverses who owns the device, so it's a design change to decide before building.

### Who owns the support tailnet

A tailnet is tied for good to the identity it was created with (the home notes already hit this: a
GitHub-login tailnet can't be moved to another login). So the support tailnet should belong to an identity
that **is the business**, not to Matt personally:

| Option | Works? | If the business is sold |
|---|---|---|
| **A GitHub organisation** (`there-ish`, once the personal account is renamed, per the home notes) as the tailnet's identity | Yes (to confirm at the spike: Tailscale's sign-up offers GitHub organisations) | The buyer is added to the org, made tailnet Owner, and Matt leaves. Nothing on the boxes changes. **Recommended** |
| A new GitHub *user* account just for this | Works technically | Messy: an account belongs to one person, and GitHub's terms limit people to one free personal account (plus a machine account). Selling it means handing over a login. Not recommended |
| A there-ish.com email (passkey or a Google Workspace / Microsoft 365 domain) | Yes | The domain goes with the business, so the identity does too. Fine if there-ish ever pays for Workspace; otherwise the org route is free |

Until the org exists, the spike and the VM tests use a throwaway test tailnet, so nothing waits on it.
The GitHub repos (`lunchbox`, `lunchbox-channels`) move into the same org; GitHub redirects old URLs, but
the manifest URL baked into boxes should be the org's from the first sold box.

### The customer's support switch (requirement: "customer-controlled on/off")

Not hard: roughly a day's work on top of the rest. It's a small **support panel**, a page on the box at
`https://<box>…:8001`, served the same way as the apps (`tailscale serve`, bound to `127.0.0.1`), written in
Python's standard library (Python is in Debian's base install), with a password set at handover. It shows:

- the box's health, last backup, last update and versions (useful to the customer on its own);
- **Support access: on / off**.

**Off** does this, all on the box, so Matt can't undo it from the Tailscale console:

- `tailscale set --ssh=false` and Matt's SSH keys moved out of `authorized_keys`;
- the app admin accounts' passwords stay unknown (nobody keeps them, see §3), so with SSH off there's no
  way in to reset them;
- the heartbeat says `support: off`, and Matt's tools refuse to open a session.

**Updates, backups and reporting carry on** while support is off: they're what keep the family's photos
safe, and they don't need anyone to log in. Turning it back **on** restores the keys and SSH.

**Honest limit, for the privacy note:** signed updates run as root, so whoever holds the signing key could
in principle ship code that reads files. The safeguards are transparency (the code is GPL and public, every
manifest is public and points at a tagged public release) and the next option.

### Leaving support entirely (`lunchbox release`)

Matt read "off" as "they no longer want support". I'd keep that as a separate, deliberate step, because a
customer may well want support off most of the time and on only when something breaks. Release is run
with the customer (or from the panel, with a typed confirmation) and:

1. moves the box out of the support tailnet into the customer's own (`tailscale logout`, then
   `tailscale up`, which shows a sign-in link on the panel for the customer to open); the app addresses
   change to their tailnet's name, so the phone apps need the new address (the panel shows them);
2. removes Matt's SSH keys for good, deletes the Healthchecks checks (or points reporting at the
   customer's own URL, or turns it off), and turns the support switch off;
3. asks: **keep getting signed updates** from the stable channel (recommended: it needs no access to
   the box), or stop updates and manage the box themselves from then on, like a DIY box.

The box is then exactly a DIY box. Nothing the customer relies on (backups, their B2 account, their rclone
passwords) depended on Matt, which is why B2 is in the customer's name (§8).

### Cloudflare Tunnel (documented fallback, not installed by default)

`docs/cloudflare-tunnel.md` explains how to run `cloudflared` as one more Compose service, publish Nextcloud
and Immich on the customer's own domain, and put **Cloudflare Access** in front of them. Use it when a
family can't run Tailscale on a device (a smart TV, a work laptop), or wants public Immich share links.
Notes for the doc: Cloudflare's terms on serving lots of video through a tunnel (check the current terms),
the 100 MB upload limit on the free plan (Nextcloud chunks uploads, so it's fine; check Immich's phone
uploads), and that the apps are then on the internet, so 2FA in the apps becomes essential.

---

## 8. Backup (unchanged in spirit from the guides)

- **Nightly:** dump the databases to `data/dumps/` → take a Btrfs snapshot of `@state`, then copy it to
  `data/state-copy/` (so app config goes off-site too) → `rclone sync` the data disk to `b2crypt:`, with
  the guides' excludes, `--bwlimit "07:00,2M 23:00,off"`, and 30 days of versions in a B2 lifecycle rule.
- **The B2 account is the customer's own**, set up at handover by `lunchbox backup setup` (decided). It
  can be run again later, so a customer who isn't ready at handover can do it afterwards:
  1. Beforehand, the customer makes a Backblaze account and adds a card (the handover email walks them
     through it; the price of the box doesn't include B2).
  2. In the session they create one **master application key** in the B2 console and paste it into the
     prompt (not echoed, never written to disk).
  3. The script uses it once to create a private bucket (`lunchbox-<random>`), the 30-day lifecycle rule,
     raise the storage cap, and make a **bucket-only key**, which goes into `rclone.conf`. Then it forgets
     the master key and tells the customer to delete it in the console.
  4. It generates the two rclone crypt passwords, shows them once, puts them on the handover sheet, and
     runs the first small sync and a restore test while everyone's still there. The first full upload
     then carries on over the following nights.
- **Who keeps the crypt passwords:** the customer only (printed sheet, plus their password manager if
  they have one). Matt keeps no copy, so "can't see their files" holds for backups too. The flip side is
  stated on the sheet in bold: lose the sheet and the box together, and the backup can't be read.
- **Until backup is set up** the heartbeat reports `backup: not configured` as a failure, so a box can't
  quietly go weeks without an off-site copy.
- **Restore test:** `lunchbox backup --verify` monthly, a small `rclone check --download` sample plus
  reading back the latest dump. The result goes in the heartbeat.
- **Rebuild:** `lunchbox restore` on a freshly installed box: rclone conf from the handover sheet → pull
  `dumps/` and `state-copy/` → restore the databases → pull the photos and files → `occ files:scan`. This
  matches *Rebuild and Recovery* §5, with the steps scripted.

---

## 9. Repo layout

```
lunchbox/
├── README.md                What it is, DIY install, verify-then-run commands
├── DESIGN.md                This file
├── LICENSE                  GPL-3.0
├── CLAUDE.md                Working rules for this repo
├── bin/lunchbox             The one entry point (install, update, status, handover, backup, restore, rollback, report, selftest)
├── lib/                     common.sh (logging, ensure_*), manifest.sh (fetch, verify), snapshot.sh (btrfs),
│                            journal.sh, compose.sh (render templates), health.sh, report.sh, tailscale.sh,
│                            backup.sh, secrets.sh
├── apps/
│   ├── immich/
│   │   ├── compose/         v2.5.yml, v2.6.yml … (templates; digests filled in from the manifest)
│   │   ├── hooks/           one-off migrations, named after the template they lead to
│   │   ├── health.sh  dump.sh  restore.sh  init.sh (admin, settings, storage template)
│   ├── nextcloud/           the same, plus occ helpers and pinned app installs
│   ├── collabora/           compose template, health check (joined to Nextcloud on the `office` network)
│   └── homepage/            compose template and config (widgets use read-only keys, as in the guides)
├── panel/                   the support panel (Python standard library only): status, support on/off, release
├── system/                  systemd units and timers (update, heartbeat, backup, firstboot),
│                            unattended-upgrades config, daemon.json, sysctl, journald limits
├── keys/                    minisign public keys (primary and backup). Never secret keys
├── installer/               preseed.cfg, build-iso.sh, box.env.example
├── tools/                   For Matt's laptop: make-manifest.sh (resolve digests), sign.sh, promote.sh
│                            (canary → pilot → stable), new-box.sh (box ID, Healthchecks checks, auth key, box.env)
├── docs/                    cloudflare-tunnel.md, handover.md (printed sheet template), support.md, privacy.md
└── tests/
    ├── unit/                bats: manifest checks, version paths, journal and rollback logic with docker stubbed out
    ├── fixtures/            test key pair (test-only, clearly named), sample manifests (good, tampered, replayed, …)
    └── vm/                  run.sh, scenarios/*.sh, cloud-init and preseed for test VMs
```

The manifests are in the separate `lunchbox-channels` repo (§4). Secret signing keys, Tailscale and
Healthchecks API tokens, and per-box `box.env` files never go in either repo; `tools/` reads them from
`~/.config/lunchbox/` on Matt's laptop.

**Rollout (requirement 5):** `tools/promote.sh pilot` copies the manifest that was applied on canary,
changes `channel`, gives it a new serial, signs it and commits it. It **refuses** unless the canary box's
`-update` check shows success for that content and the canary heartbeat has been green for at least 3 days
since then. The same goes for stable, which needs pilot to have been green for at least 7 days. Both
checks use the Healthchecks API.

---

## 10. Test plan (VM-based)

This laptop has KVM. Tests use **QEMU/KVM through libvirt** (`virt-install`, `virsh`), one VM at a time
(8 cores and 16 GB here; a test VM gets 4 vCPU, 6 GB RAM, a 40 GB "SSD" disk and a 60 GB "data" disk,
UEFI). The packages needed (`qemu-system-x86`, `libvirt`, `virtinst`, `minisign`, `shellcheck`, `bats`) are
installed when building starts.

**Cleaning up:** `tests/vm/run.sh` destroys and undefines every VM and disk it created, from a `trap`,
whether the tests pass, fail or are interrupted. A final step lists any leftover `lunchbox-test-*`
domains and fails if there are any.

### Layers

| Layer | Runs | What |
|---|---|---|
| Static | Every commit (and GitHub Actions) | `shellcheck` on everything, `bats tests/unit` |
| Unit | Every commit | Manifest checks: good, unsigned, tampered body, signed by an unknown key, wrong channel, replayed serial, expired, an image without a digest, an unknown schema. `upgrade_from` and step-path logic. Journal resume. Rollback decisions with `docker`, `btrfs` and `occ` stubbed out |
| VM: install | Before each release | Bare install from the built ISO with a test `box.env` → everything healthy. **Re-run `lunchbox install`** → "nothing to do", fingerprint unchanged. Second VM from the same ISO → **same fingerprint** |
| VM: update | Before each release | Install at manifest N-1 (real older Immich and Nextcloud) and **seed data** (2 users, about 50 test photos and videos, Nextcloud files, a calendar), then apply N → healthy, versions match, asset and file counts the same, the test photos still open |
| VM: failure | Before each release | (a) an image digest that doesn't exist → fails in `prepare`, nothing touched. (b) a health check made to fail (a template that breaks the app) → rolled back, data intact, report says so. (c) **power off the VM mid-migration** → on boot, rolled back automatically. (d) a tampered or replayed manifest served → ignored. (e) the disk nearly full → refused in `check` |
| VM: majors | When a manifest crosses one | Nextcloud N → N+1; an Immich release with a template change or migration hook, run against the seeded data |
| VM: backup | Before each release | Backup to a **local S3 (MinIO) in a container** standing in for B2 (same rclone crypt setup), then `lunchbox restore` onto a second fresh VM → counts and checksums match |
| VM: reboot and OS updates | Before each release | Run unattended-upgrades by hand, reboot, everything comes back, the heartbeat shows the reboot |
| Tailscale | Manual, at the spike and when Tailscale changes | A test tailnet with an ephemeral tagged key: join, `serve`, share to a second test account |
| Hardware | Every sold box, before it ships | Install from USB on the real box, SMART checks on both disks, a 24-hour burn-in with the heartbeat green, restore test, handover sheet printed |

The canary box (Matt's) and the pilot box (his brother's) are the last layer: real data, real phones, a
real quarterly upgrade, before stable gets it.

Manifests in the tests are signed with a **test key** in `tests/fixtures/`, served from a local HTTP
server on the host. A test VM is given that public key, never the real one.

---

## 11. Build order (after review)

1. **Spike, about a day:** Debian 13 VM; Docker from Debian's packages with Immich's compose; Btrfs
   snapshot and rollback of a migrated Immich database; the three Tailscale sharing questions (§7).
   Findings go back into this document.
2. The `lib/` core with unit tests: manifest verification, journal, snapshot.
3. `lunchbox install` for Immich, Nextcloud, Collabora and Homepage on DIY Debian; VM install tests.
4. The updater with rollback; VM update and failure tests.
5. Backup (`backup setup`) and restore; heartbeat and reporting.
6. Installer ISO, handover, support panel and `release`, `tools/` (make, sign, promote, new-box).
7. `lunchbox import` (from a guides-style server) and the canary VM on Matt's server (§12); then pilot.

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

### Matt's home server (Q4): migrate, and how hard

**Is Proxmox with LXCs lighter?** On *your* server, yes, a bit, and LXC was the right call there:
containers share the host's kernel, reserve no memory, and get the HDD and iGPU by simple bind mounts. A VM
on the same box costs:

- **memory:** its own kernel and Debian, about 0.5–1 GB, and its RAM is set aside rather than shared
  (ballooning gets some back). On 16 GB with CT 100 already given 8 GB, that's affordable;
- **CPU and disk speed:** a few percent with KVM and virtio; you won't notice it for Immich or Nextcloud;
- **plumbing, which is the real cost:** the VM can't bind-mount host folders, so the data disk is
  passed to it whole (or shared with virtiofs), and the iGPU for Immich's video transcoding must be passed
  through too (doable on a 9th-gen Intel, but fiddly; without it Immich transcodes on the CPU, which the
  i7-9700 copes with, just slower).

On a **sold box** there's no hypervisor at all, so Debian with Docker is lighter than either.

**How hard is the move?** It's a backup-and-restore, but a well-understood one, and worth scripting as
`lunchbox import` because guide readers will want the same thing:

1. **Data:** dump Immich's Postgres and Nextcloud's MariaDB in CT 100 (the nightly jobs already do), then
   copy `photos/` and `files/` to the new box's data disk. Copying is the slow part: hours for a few
   hundred GB on the same machine, so overnight.
2. **The fiddly bits `import` must handle:** Nextcloud's `config.php` secrets (`instanceid`,
   `passwordsalt`, `secret`) carried over unchanged; file ownership (the LXC maps `www-data` to
   100033 on the host, a VM uses plain 33); Immich's upload paths, which are the same inside the
   container, so they should carry over as they are; Immich's and Nextcloud's versions must match
   Lunchbox's manifest at import time (upgrade first, then import).
3. **Phones keep working** if the new box takes the old Tailscale name: rename CT 100's node first, then
   the new box takes `family-cloud`, and the HTTPS addresses don't change. (Your box stays on your family
   tailnet, not the support tailnet; Lunchbox's `box.env` allows that, which DIY users need anyway.)
4. **Fallback:** CT 100 stays, stopped, for a month. Undoing the move means starting it again and swapping
   the names back.

Hands-on time about an evening, plus the overnight copy.

**Recommendation, in two steps:**

1. **Now (the canary):** a fresh Debian 13 VM on the Proxmox host, with its own small virtual disks,
   **imported from a copy** of your real databases and a sample of the photos. It exercises `import` and
   every update against real data, and the family isn't touched.
2. **After Lunchbox has come through one real update cycle (about a quarter later), move the family:**
   fit the second 4 TB drive already on your list, pass it whole to the VM as its data disk, and run
   `import` for real. The current HDD keeps the Proxmox backups and CT 101, and later holds the local
   backup copy you were planning to make with that second drive.

### Still open

- **A. Which hardware for sold boxes?** A used small-form-factor desktop with a 3.5" CMR drive
  (recommended), a mini PC with a 2.5" SSD for data, or a mini PC with two NVMe drives (§2). And how much
  storage in the standard box (4 TB?) and how much RAM (16 GB recommended with Collabora and Immich's
  machine learning)?
- **B. Is the home server plan above OK?** Canary VM with a copy of your data now, family moved over
  about a quarter later.
- **C. Support "off" versus "release":** are you happy for these to be two steps (off = pause your access,
  still updated; release = leave there-ish support, optionally still updated), rather than off meaning
  "leave"?
- **Q2. Manifest repo:** a separate public `lunchbox-channels` repo (recommended), or a `manifests/`
  folder in this repo?
- **Q5. Cadence versus Immich's phone app:** the box applies any newer manifest on its channel, with
  "quarterly" as your publishing habit and off-cycle releases when security or Immich's phone app need
  one. OK?
- **Q7. Per-box settings:** `box.env` on the installer USB, made by `tools/new-box.sh` (recommended)?
- **Q10. Report-back service:** Healthchecks.io (free for 10 boxes at two checks each, then about US$20 a
  month, or self-hosted)?
- **Q13. Customer as app admin:** should one family member also be an Immich and Nextcloud admin (so they
  can add people themselves), or does adding people go through the support panel or you?
- **Q14. Docker packages:** Debian's `docker.io` (recommended) or Docker's own repo? Checked at the spike
  either way.
