#!/bin/bash
# For the laptop: builds the Lunchbox installer stick (DESIGN.md §3 "Two ways in"): Debian 13's netinst
# ISO, checked against Debian's signed checksums, with the preseed answers, Lunchbox, support's SSH public
# keys and the stick's Tailscale key added, booting straight into an unattended install (UEFI).
#
#   installer/build-iso.sh --support-keys <file> --ts-key <file> [--channel stable]
#                          [--release <lunchbox-x.y.z.tar.gz>] [--out lunchbox-installer.iso]
#
# --support-keys   SSH public key(s) support logs in with (only while the family's switch is on).
# --ts-key         the stick's Tailscale auth key: reusable, pre-approved, tagged tag:lunchbox, 90 days.
#                  It's a secret: the ISO is written readable by you only. Keep the stick safe, and
#                  delete the key in the Tailscale console if a stick goes missing.
# --release        the Lunchbox release to install (default: this checkout's last commit).
# Test sticks (tests/vm/run.sh stick) also take --no-tailscale, --test-manifest <signed json>,
# --test-pubkey <file>, --box-env <file of extra box.env lines> and --serial (installer on the serial port).
#
# Needs xorriso, gpgv, curl and the debian-keyring package (Debian's CD signing key):
#   sudo apt install xorriso debian-keyring
# Then write it to a stick (all of the stick is replaced): sudo dd if=<iso> of=/dev/sdX bs=4M conv=fsync
set -euo pipefail
cd "$(dirname "$0")/.."

DEBIAN_CD=https://cdimage.debian.org/debian-cd/current/amd64/iso-cd
DEBIAN_KEYRING=/usr/share/keyrings/debian-role-keys.gpg
CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/lunchbox/debian

die() { echo "build-iso: $*" >&2; exit 1; }

support_keys='' ts_key='' channel=stable release='' out=lunchbox-installer.iso
no_ts='' test_manifest='' test_pubkey='' box_env='' serial=''
while (( $# )); do
  case $1 in
    --support-keys) support_keys=$2; shift 2 ;;
    --ts-key) ts_key=$2; shift 2 ;;
    --channel) channel=$2; shift 2 ;;
    --release) release=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --no-tailscale) no_ts=1; shift ;;
    --test-manifest) test_manifest=$2; shift 2 ;;
    --test-pubkey) test_pubkey=$2; shift 2 ;;
    --box-env) box_env=$2; shift 2 ;;
    --serial) serial=1; shift ;;
    *) die "unknown option $1 (see the top of this file)" ;;
  esac
done

for t in xorriso gpgv curl sha512sum; do command -v "$t" >/dev/null || die "needs $t (sudo apt install xorriso debian-keyring)"; done
[[ -f $DEBIAN_KEYRING ]] || die "needs Debian's CD signing key: sudo apt install debian-keyring"
[[ $channel =~ ^(canary|pilot|stable)$ ]] || die "--channel: canary, pilot or stable"
[[ -s $support_keys ]] || die "--support-keys <file of SSH public keys> is needed"
# (In a subshell: lib/ has its own die and log.)
# shellcheck source=lib/support.sh
( LUNCHBOX_ETC=/nonexistent LUNCHBOX_VAR=/nonexistent source lib/support.sh && support_keys_valid < "$support_keys" ) ||
  die "$support_keys: every line must be an SSH public key (never a private key)"
if [[ -z $no_ts ]]; then
  [[ -s $ts_key ]] || die "--ts-key <file> is needed (or --no-tailscale, for a test stick)"
  grep -qE '^tskey-auth-[A-Za-z0-9-]+$' "$ts_key" || die "$ts_key doesn't hold a Tailscale auth key (tskey-auth-…)"
fi
if [[ -n $test_manifest ]]; then
  [[ -f $test_manifest.minisig && -f $test_pubkey ]] || die "--test-manifest needs its .minisig and --test-pubkey"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
umask 077

# --- Debian's netinst, checked against its signed checksums ---------------------------------------------
mkdir -p "$CACHE"
curl -fsSL -o "$WORK/SHA512SUMS" "$DEBIAN_CD/SHA512SUMS"
curl -fsSL -o "$WORK/SHA512SUMS.sign" "$DEBIAN_CD/SHA512SUMS.sign"
gpgv --keyring "$DEBIAN_KEYRING" "$WORK/SHA512SUMS.sign" "$WORK/SHA512SUMS" 2>/dev/null ||
  die "Debian's SHA512SUMS isn't signed by Debian's CD key"
name=$(awk '$2 ~ /^debian-13\.[0-9.]+-amd64-netinst\.iso$/ {print $2}' "$WORK/SHA512SUMS" | head -1)
[[ -n $name ]] || die "no Debian 13 netinst in $DEBIAN_CD"
iso=$CACHE/$name
if [[ ! -f $iso ]] || ! (cd "$CACHE" && grep " $name\$" "$WORK/SHA512SUMS" | sha512sum -c --quiet); then
  echo "downloading $name"
  curl -fL --progress-bar -o "$iso.part" "$DEBIAN_CD/$name"
  mv "$iso.part" "$iso"
  (cd "$CACHE" && grep " $name\$" "$WORK/SHA512SUMS" | sha512sum -c --quiet) || { rm -f "$iso"; die "$name doesn't match Debian's checksum"; }
fi
echo "Debian: $name (checksum and signature good)"

# --- what goes on the stick ---------------------------------------------------------------------------
S=$WORK/lunchbox
mkdir -p "$S"
if [[ -n $release ]]; then
  [[ -f $release ]] || die "no file $release"
  cp "$release" "$S/lunchbox.tar.gz"
else
  [[ -z $(git status --porcelain -- bin lib apps system panel keys channels VERSION) ]] ||
    echo "build-iso: note: uncommitted changes aren't on the stick (it takes the last commit)" >&2
  git archive --format=tar.gz --prefix=lunchbox/ HEAD > "$S/lunchbox.tar.gz"
fi
mkdir "$WORK/check"
tar -xzf "$S/lunchbox.tar.gz" -C "$WORK/check" --wildcards '*/bin/lunchbox' 2>/dev/null || true
compgen -G "$WORK/check/*/bin/lunchbox" >/dev/null || die "the release has no bin/lunchbox"
cp installer/pick-disk.sh installer/late.sh installer/firstboot.sh installer/lunchbox-firstboot.service "$S/"
cp installer/preseed.cfg "$WORK/preseed.cfg"
echo "$channel" > "$S/channel"
cp "$support_keys" "$S/support-keys"
[[ -n $no_ts ]] || cp "$ts_key" "$S/tailscale-authkey"
if [[ -n $test_manifest ]]; then
  cp "$test_manifest" "$S/manifest.json"
  cp "$test_manifest.minisig" "$S/manifest.json.minisig"
  cp "$test_pubkey" "$S/test.pub"
fi
[[ -z $box_env ]] || cp "$box_env" "$S/box.env.extra"
chmod -R a+rX "$S" "$WORK/preseed.cfg"

# --- boot straight into the unattended install ----------------------------------------------------------
xorriso -osirrox on -indev "$iso" -extract /boot/grub/grub.cfg "$WORK/grub.orig.cfg" >/dev/null 2>&1
console='quiet'
[[ -z $serial ]] || console='console=ttyS0,115200n8'
{
  echo "# Lunchbox: the unattended install starts after 5 seconds."
  echo "set default=0"
  echo "set timeout=5"
  echo "menuentry 'Install Lunchbox (replaces everything on the SSD; the data disk is kept)' {"
  echo "    linux /install.amd/vmlinuz auto=true priority=critical preseed/file=/cdrom/preseed.cfg locale=en_US.UTF-8 keymap=us --- $console"
  echo "    initrd /install.amd/initrd.gz"
  echo "}"
  grep -vE '^[[:space:]]*set (default|timeout)=' "$WORK/grub.orig.cfg"
} > "$WORK/grub.cfg"
chmod a+r "$WORK/grub.cfg"

rm -f "$out"
xorriso -indev "$iso" -outdev "$out" -boot_image any replay \
  -map "$WORK/grub.cfg" /boot/grub/grub.cfg \
  -map "$WORK/preseed.cfg" /preseed.cfg \
  -map "$S" /lunchbox >/dev/null 2>&1 || die "xorriso couldn't write $out"
chmod 600 "$out"
echo "built $out ($(du -h "$out" | cut -f1)), channel $channel$([[ -n $no_ts ]] && echo ', no Tailscale key (test stick)')"
[[ -n $no_ts ]] || echo "It holds the stick's Tailscale key: keep it safe, and delete the key in the Tailscale console if it goes missing."
