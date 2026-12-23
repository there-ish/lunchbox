# Moving the home server onto Lunchbox

A checklist for moving a server built from the Family Cloud guides (Proxmox, CT 100 with Docker inside)
onto Lunchbox, on the same machine. Photos and files stay where they are on the HDD; only the SSD is
wiped. The plan behind it is in `DESIGN.md` §12, "Matt's server: the move to plain Debian".

Work through it in order and tick each box. **Where it says STOP, don't go on until that check
passes.** Anything in `<ANGLE_BRACKETS>` is yours to fill in; none of it goes in this repo.

**Time:** an evening for Parts A and B, then about half a day for Parts C to F. Plan a weekend, so
there's time to check everything. The apps are down from Part C, step 1, until Part E is done (about
2 to 3 hours). Tell the family the night before: phones keep their photos and upload them afterwards.

**The safety net:** before anything is changed, Part C makes a complete image of the SSD on a portable
HDD. Until Part E, going back is: write that image back (Part G). Nothing on the data HDD changes
until Part E, step 2, and that step writes its own undo script first.

---

## Part A: on the laptop, the week before (no downtime)

What Lunchbox needs before it can install anything: your signing keys and a signed manifest pinned to
the versions your server runs now.

- [ ] **1. Your versions.** In Immich: the version at the bottom of the side bar (for example
      `v3.4.3`). In Nextcloud: your avatar → *Administration settings* → *Overview* (for example
      `35.0.4`). Write both down.
      **STOP if** Nextcloud isn't 35.x, or Immich isn't v3.x or v4.x: those are the versions Lunchbox
      knows. Update the old server first, following the guides' *Maintenance* page, and check again.
- [ ] **2. The signing keys** (once, ever). Plug in the stick that will live in a drawer, then:
      ```
      tools/keygen.sh --backup-dir <OFFLINE_STICK_FOLDER>
      ```
      It asks for two passwords: put both in the password manager. Commit `keys/primary.pub` and
      `keys/backup.pub` and push.
- [ ] **3. The canary manifest.** Ask Claude to write `channels/canary.spec.json` with exactly the
      versions from step 1 (and your extras, Navidrome or Jellyfin, if you run them). Then:
      ```
      tools/make-manifest.sh channels/canary.spec.json > channels/canary.json
      tools/sign.sh channels/canary.json
      ```
      Commit `channels/canary.json` and `channels/canary.json.minisig` and push to `main`.
      **STOP if** `sign.sh` doesn't end with `signed channels/canary.json (canary, serial …)`.
- [ ] **4. The settings for your box**, in a file outside the repo, for example `~/box-settings.env`:
      ```
      TZ=<YOUR_TIME_ZONE>          (for example Australia/Perth)
      FAMILY_NAME=<YOUR_FAMILY_NAME>
      PHONE_REGION=<COUNTRY_CODE>  (for example AU)
      EXTRAS=<navidrome jellyfin, or leave empty>
      ```
- [ ] **5. The stick.** Without a Tailscale key (your box joins your own tailnet in Part D, by
      signing in), with your laptop's SSH key as support's:
      ```
      sudo apt install xorriso debian-keyring   (once)
      installer/build-iso.sh --channel canary --no-tailscale \
        --support-keys ~/.ssh/<YOUR_KEY>.pub --box-env ~/box-settings.env --out ~/lunchbox.iso
      ```
      Write it to a USB stick with the *USB Image Writer* (right-click the ISO), or `dd`.
- [ ] **6. A Clonezilla stick.** Download Clonezilla live (stable, amd64, ISO) from clonezilla.org and
      write it to a second USB stick the same way.
- [ ] **7. The repo is public.** The box installs from the manifest on the stick, but every night it
      looks for updates at `raw.githubusercontent.com/<OWNER>/lunchbox/main/channels/canary.json`,
      which a private repo answers with *not found*. Ask Claude to scan the history for private
      values first, then GitHub → the repo → *Settings* → *General* → *Change visibility*.
      **STOP if** `curl -sI https://raw.githubusercontent.com/<OWNER>/lunchbox/main/channels/canary.json`
      doesn't answer `HTTP/2 200`.

## Part B: on the old server, checks (no downtime)

Run these on the Proxmox host (its web console or SSH as root).

- [ ] **1. It starts with UEFI.** `ls /sys/firmware/efi` shows files.
      **STOP if** it says *No such file*: turn on UEFI boot in the firmware settings later (Part C,
      before step 7), or ask Claude.
- [ ] **2. Two disks, and which is which.** `lsblk -d -o NAME,SIZE,ROTA,MODEL`: the SSD shows
      `ROTA 0` and is the smaller; the HDD is the bigger. Note both models.
      **STOP if** there are more than two disks inside: Lunchbox's installer has to choose, so ask
      Claude first.
- [ ] **3. The HDD is plain ext4, mounted as Proxmox storage.** `lsblk -f` shows `ext4` on the HDD,
      and `ls /mnt/pve/<STORAGE_NAME>` shows `photos files dbdumps dump`.
      `stat -c %u /mnt/pve/<STORAGE_NAME>/photos` prints `100000`.
- [ ] **4. Last night's B2 backup finished.** Look at the end of the backup script's log (the guides'
      *Backups* page says where).
- [ ] **5. Copy the backup settings off the server**: the SSD gets wiped. `rclone config file` shows
      where `rclone.conf` is. Copy it to the laptop **and** to the HDD
      (`cp <PATH>/rclone.conf /mnt/pve/<STORAGE_NAME>/rclone.conf.saved`). Check the crypt
      passwords in it are also in the password manager.
- [ ] **6. Anything else that lives only on the SSD?** Other containers' data, scripts in `/root`,
      notes. Copy what you want to keep to the HDD. (The image in Part C has everything too, but it's
      slow to get one file back from.)

## Part C: the move starts (downtime from here)

- [ ] **1. Last database dumps.** Inside CT 100 (`pct enter 100`):
      - Nextcloud into maintenance mode, so nothing changes from here:
        `docker exec -u www-data <NEXTCLOUD_CONTAINER> php occ maintenance:mode --on`
      - The guides' nightly database dump, run by hand now (the command in its cron job).
        Check: `tail -c 100 /mnt/hdd/dbdumps/nextcloud.sql` (or wherever the guides mount it) ends
        in `Dump completed on <TODAY>`.
      - Immich: start a database backup by hand. In recent versions it's under *Administration* →
        *Job Queues* → *Create job* → *Create Database Backup*; if your version has it elsewhere, look
        under *Administration*. Check: the newest file in `photos/backups/` has today's time and your
        Immich version in its name (`immich-db-backup-…-v<VERSION>-pg….sql.gz`).
- [ ] **2. Shut down CT 100** (Proxmox: CT 100 → *Shutdown*).
- [ ] **3. Back up CT 100 to the HDD.** Proxmox: CT 100 → *Backup* → *Backup now*, storage: the HDD,
      mode: *Stop*. Wait for *TASK OK*. Check `ls -lh /mnt/pve/<STORAGE_NAME>/dump/` shows a new
      `vzdump-lxc-100-<TODAY>…` file.
      **STOP if** there's no new file, or the task didn't end with *TASK OK*.
- [ ] **4. Shut down the server.** Plug in the portable HDD and the Clonezilla stick.
      (No screen or keyboard on the server? Steps 4 and 5 can run by themselves, and can be done
      ahead of time: see *No screen or keyboard on the server*, after Part G.)
- [ ] **5. Image the SSD with Clonezilla.** Boot from the Clonezilla stick (the boot menu key: often
      F12, F11 or Esc). Choose: *device-image* → *local_dev* → the **portable** HDD as where images go
      → *Beginner* → *savedisk* → a name like `server-ssd-<DATE>` → **the SSD** (check the model from
      Part B, step 2) → compression default → *Yes, check the saved image*. About half an hour.
      **STOP if** Clonezilla doesn't end with the image checked and *restorable*. Don't go on
      without this image: it's your way back.
- [ ] **6. Unplug the portable HDD and the Clonezilla stick.** Put the portable HDD somewhere safe.
      Only the server's own two disks may be connected now: the installer picks disks by size.
- [ ] **7. Install Lunchbox.** (No screen? See *Installing without a screen*, after Part G.)
      Plug in the Lunchbox stick, a network cable, a screen. Boot from the
      stick. Its menu starts the install by itself after 5 seconds; nothing to type. About 5 minutes,
      then it restarts, then first boot sets the system up (about 10 more minutes) and stops before
      the apps, because it finds your guides data.
      **This wipes the SSD.** It doesn't format the HDD: a disk that holds a filesystem is never
      formatted.

## Part D: the box comes up, joins your tailnet

From the laptop, on the same network as the server.

- [ ] **1. Find the box** in your router's DHCP list (its name is `lunchbox`), then:
      `ssh lunchbox@<BOX_LAN_IP>` (your SSH key; there's no password).
- [ ] **2. First boot finished, and found the data.**
      `sudo tail -5 /var/log/lunchbox-firstboot.log` ends with
      *the data disk holds a server built from the guides: run lunchbox import --from-guides*.
      `ls /srv/lunchbox/data` shows `photos files dbdumps dump`.
      **STOP if** not: don't run anything else. Ask Claude, with that log.
- [ ] **3. Free the name.** In the Tailscale console (login.tailscale.com → *Machines*), remove the
      old `svr` and `family-cloud` machines (they're offline now). The box takes the name
      `family-cloud`, so every phone's addresses stay the same.
- [ ] **4. Join your tailnet:** `sudo lunchbox handover --step tailnet`. Name: `family-cloud`. Sign in
      with the QR code or link, as yourself. Then, in the console: *Disable key expiry* on the box.
      (It asks about sharing with support: on your own box, there's nothing to share; answer `y`.)
- [ ] **5. The box ID and channel:**
      `sudo lunchbox set BOX_ID <BOX_ID>` (for example `lb-0001`) and `sudo lunchbox set CHANNEL canary`.

## Part E: bring the apps across

- [ ] **1. Check before changing anything.** `sudo lunchbox import --from-guides` checks the versions
      and the dumps first, and stops with a reason if anything doesn't match; nothing has changed
      on the HDD at that point. If it stops, fix what it says (usually: take a new dump, Part C step 1)
      and run it again.
- [ ] **2. The import.** When the checks pass it carries on by itself: it writes the undo script to
      `/srv/lunchbox/data/.lunchbox-import/undo.sh` first, then sets the owners, brings Nextcloud,
      Immich and the extras across, and finishes as a normal install. About an hour, most of it the
      Nextcloud file scan.
      **It shows Immich's new admin password once.** Put it in the password manager straight away.
- [ ] **3. Healthy:** `sudo lunchbox health` reports every app working.
- [ ] **4. Check from the laptop** (signed in to your tailnet):
      - Nextcloud at its usual address: sign in, open a file, open a document (Collabora), the
        calendar.
      - Immich at its usual address: sign in with the new admin password (change it), look at
        today's photos, and an old album.
      - Homepage shows every app.
      **STOP if** any of these fails: ask Claude before going further. Part G still works from
      here.
- [ ] **5. A phone.** Open the Nextcloud and Immich apps on one phone: both should still be signed in
      and sync without asking anything. Then tell the family it's back.

## Part F: backup, reporting, tidying up

- [ ] **1. The same B2 backup, carried on:**
      `sudo lunchbox backup setup --existing /srv/lunchbox/data/rclone.conf.saved`.
      Then `sudo lunchbox backup` (the first run only sends what's new, so it's quick; check
      `sudo lunchbox backup status` afterwards).
      Then delete `rclone.conf.saved` from the HDD (the box has its own copy now).
- [ ] **2. Reporting.** Make a check on healthchecks.io (daily, 2 hours' grace), then
      `sudo lunchbox set REPORT_URL <PING_URL>` and `sudo lunchbox heartbeat`. The check turns green.
- [ ] **3. The panel password:** `sudo lunchbox handover --step panel`.
- [ ] **4. Update `DESIGN.md`'s status** with Claude: the canary is live.
- [ ] **5. After a month** with no problems: delete the old `vzdump-lxc-*` files in `dump/`, and the
      Clonezilla image on the portable HDD.

## Part G: going back (only if you need to)

The old server, exactly as it was. About an hour or two.

1. Shut the box down (`sudo poweroff`). Plug in the portable HDD and the Clonezilla stick. (No
   screen? See *Going back without a screen*, after this part.)
2. Clonezilla: *device-image* → *local_dev* → the portable HDD → *Beginner* → **restoredisk** →
   `server-ssd-<DATE>` → the SSD. It asks twice before writing; check the model both times.
3. Unplug them and start the server: it's Proxmox again.
4. **If you'd reached Part E, step 2**, the HDD's owners changed. On the Proxmox host, before
   starting CT 100:
   ```
   cd /mnt/pve/<STORAGE_NAME> && bash .lunchbox-import/undo.sh
   ```
5. Start CT 100, turn Nextcloud's maintenance mode off, and check the apps.
6. In the Tailscale console, remove the box's `family-cloud` machine if it's there, so the old one can
   have its name back.

Photos taken since the move are on the HDD: the phones upload what the old server doesn't know about.

---

## No screen or keyboard on the server

For a server that lives somewhere with no room for a screen. Everything here runs over SSH, from the
laptop or a phone; the only hands-on parts are plugging sticks in and out. Do each step with Claude.

### The one-time boot

From Proxmox (as root), or later from the box (with `sudo`), with the stick plugged in:

```
lsblk -o NAME,SIZE,FSTYPE,LABEL
efibootmgr | head -4
efibootmgr -c -d /dev/<STICK> -p <PART> -L <NAME> -l '\EFI\boot\bootx64.efi'
efibootmgr -o <BOOT_ORDER_AS_IT_WAS>
efibootmgr -n <NEW_NUMBER>
efibootmgr | head -3
```

- `<STICK>` is the stick's disk (`sdb`, say) and `<PART>` its small `vfat` partition, both from `lsblk`.
- `-c` adds the stick and also puts it **first** in the boot order: `-o` puts the order back as the
  second line showed it. Then `-n` boots from it next time only.
- **STOP if** the last command doesn't show `BootNext: <NEW_NUMBER>` and the old boot order.
- Some firmware adds its own entry for a stick that was plugged in at power-on (`UEFI: <MAKER>`,
  after the internal disk). If it's there, use its number with `-n` and skip `-c` and `-o`.
- Afterwards, remove your entry: `efibootmgr -b <NEW_NUMBER> -B`.

### Clonezilla by itself (Part C, steps 4 and 5)

1. **A self-running Clonezilla stick.** Instead of writing the Clonezilla ISO to the stick as is, copy
   its files onto a FAT32 stick, and in `boot/grub/grub.cfg` set `timeout` to `5` and add this entry
   before the first `menuentry`. Its `linux` line is the default entry's, with these values changed:

   ```
   locales=en_AU.UTF-8 keyboard-layouts=us ocs_prerun1="sleep 15"
   ocs_prerun2="mount /dev/disk/by-label/<TARGET_LABEL> /home/partimag"
   ocs_live_run="ocs-sr -q2 -batch -j2 -z9p -i 0 -sfsck -senc -p true savedisk <IMAGE_NAME> <SSD>"
   ocs_postrun1="cp -r /var/log /home/partimag/<IMAGE_NAME>/live-logs" ocs_postrun2="sync"
   ocs_postrun3="reboot" ocs_live_batch="yes"
   ```

   `<TARGET_LABEL>` is the portable HDD's filesystem label, and `<SSD>` the SSD's name, which must
   not be confused with any other disk (`nvme0n1`, if it's the only NVMe disk). It saves the SSD, checks
   the image, copies its logs next to the image (the check result isn't saved otherwise) and restarts.
   **Have Claude test it in a virtual machine first** (a pretend NVMe disk and a pretend target with
   the same label: about a minute).
2. **Run it.** Plug the stick and the portable HDD into the server, do the one-time boot, then
   `pct shutdown 100 && reboot`. When SSH answers again (30 to 60 minutes), it's done: the boot
   order brings Proxmox back.
3. **Check it:**
   ```
   mount /dev/disk/by-label/<TARGET_LABEL> /mnt
   grep -h "checked and are restorable" /mnt/<IMAGE_NAME>/live-logs/clonezilla/clonezilla.log
   umount /mnt
   ```
   **STOP if** that line isn't there.

### Taking the image ahead of time

The image can be taken a day or so before the move, as long as nothing changes on the Proxmox host
in between (no updates, no settings). On the day, do Part C, steps 1 to 3 as usual, then go straight
to step 6. Going back then also needs step 3's backup: after writing the image back (Part G, step 2),
and before Part G, step 4, restore CT 100 from it on the Proxmox host:

```
pct restore 100 /mnt/pve/<STORAGE_NAME>/dump/vzdump-lxc-100-<MOVE_DAY>-<TIME>.tar.zst --force
```

### Installing without a screen (Part C, step 7)

1. **Before anything else, check the boot order** (`efibootmgr | head -4`): the internal disk must come
   before any USB entry. Otherwise the server may boot the stick again after the install, and
   install again.
2. Plug in the Lunchbox stick; only the server's own two disks may be connected. Do the one-time boot
   (the Lunchbox stick's boot files are on its small `vfat` partition), then `reboot`. The stick's menu
   starts the install by itself after 5 seconds.
3. There's nothing to see: in 15 to 20 minutes the box shows in the router's DHCP list as `lunchbox`
   (Part D, step 1). Then unplug the stick.
4. **If it isn't there after 45 minutes**, the installer has stopped with a message on the screen.
   Ask Claude; seeing it may need a screen after all. If it stopped before the disks were written,
   switching the server off and on starts Proxmox again.

### Going back without a screen (Part G)

The same idea as the self-running stick, with `restoredisk` instead of `savedisk`:
`ocs_live_run="ocs-sr -g auto -e1 auto -e2 -r -j2 -k0 -batch -p true restoredisk <IMAGE_NAME> <SSD>"`.
**Not tested yet: have Claude test it in a virtual machine before using it.** It writes over the SSD
with no questions, so make it only when it's needed, and wipe the stick straight after. From the box,
do the one-time boot (`sudo efibootmgr …`) and `sudo reboot`; if the box doesn't start at all, a
stick plugged in at power-on is usually tried next.
