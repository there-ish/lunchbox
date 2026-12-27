# Lunchbox

Lunchbox turns a spare PC into a **Family Cloud**: your own home server for photos, files, calendars and
contacts, in place of Google Photos, Google Drive, iCloud and OneDrive. It installs everything in one
unattended run, then keeps it up to date and backed up.

- **Photos:** [Immich](https://immich.app). **Files, calendars, contacts, notes:** [Nextcloud](https://nextcloud.com),
  with [Collabora](https://www.collaboraonline.com) for documents. **Start page:** Homepage.
  **Optional:** Navidrome (music) and Jellyfin (films).
- **Reached from anywhere** over [Tailscale](https://tailscale.com), with nothing opened to the internet.
- **Encrypted off-site backup** every night (Backblaze B2 or any S3-compatible storage, through rclone crypt).
- **Safe updates:** every app version comes from a signed manifest, a rollback point is taken before each
  update, and a failed update rolls itself back.

It's the automated version of the *Family Cloud* guides from [there(ish)](https://there-ish.com). The guides
walk you through building the same kind of server by hand, if you'd rather learn how it all fits together.

## Status: early

Lunchbox runs one family's home server so far (since December 2026). It's tested in VMs on every change, but
expect rough edges. Read [DESIGN.md](DESIGN.md) before trusting it with the only copy of your photos, and keep
your own backup while you try it.

## What you need

- A 64-bit PC (x86-64, UEFI) with **16 GB of RAM** (it warns with less), an **SSD of 60 GB or more** for the
  system, and ideally a **second disk** for photos and files.
- **Debian 13** ("trixie") installed on it, and someone comfortable with a Linux command line.
- A free Tailscale account, and (for the backup) a Backblaze B2 account or other S3-compatible storage.

## Install it yourself

1. Install Debian 13 on the PC, with SSH.
2. Get Lunchbox onto it:
   ```sh
   git clone https://github.com/there-ish/lunchbox.git
   cd lunchbox
   ```
3. Write your settings: copy `installer/box.env.example` to `/etc/lunchbox/box.env` (owned by root, mode 600)
   and fill it in. Each setting is explained in the file.
4. Set up updates (below), then run:
   ```sh
   sudo bin/lunchbox install
   ```
   It's safe to run again: it only changes what isn't set up yet.
5. Set up the backup: `sudo lunchbox backup setup`, then add your family with `sudo lunchbox family add`.

`sudo lunchbox` on its own lists every command.

### Updates

A box only installs app versions from a manifest signed by a key it trusts. there(ish) will offer tested,
signed updates as a yearly subscription (`sudo lunchbox licence set` takes the key); that isn't open yet.
Until then, or if you'd rather manage updates yourself, run your own: fork this repo, make your own signing key with
`tools/keygen.sh`, build and sign a manifest with `tools/make-manifest.sh` and `tools/sign.sh`
(`channels/canary.spec.json` is a starting point), and point `MANIFEST_URL` and `MANIFEST_PUBKEYS` in
`box.env` at your fork and key. [DESIGN.md §4](DESIGN.md) explains how manifests work.

## Licence

[GPL-3.0](LICENSE). You can use, change and share Lunchbox freely; if you distribute a changed version,
you share your changes under the same licence.
