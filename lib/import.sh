# shellcheck shell=bash
# Lunchbox: `lunchbox import --from-guides`, moving a server built from the Family Cloud guides onto
# Lunchbox on the same HDD (DESIGN.md §12, "Matt's server: the move to plain Debian").
#
# The guides' HDD already has Lunchbox's folder names (photos, files, dbdumps, music, media, hostconfig),
# and the apps see the same paths inside their containers, so nothing is moved. What changes:
#   - owners: the guides' container was unprivileged, so its files belong to shifted IDs on the host
#     (root 0 is 100000, www-data 33 is 100033); they go back to the normal ones;
#   - the apps: Nextcloud's code, settings and apps come from CT 100's vzdump in dump/, with its database
#     from the nightly dump in dbdumps/; Immich's database from its own latest backup in photos/backups/;
#     Navidrome's and Jellyfin's settings from the vzdump, if they were there.
# Before changing anything it writes .lunchbox-import/undo.sh on the HDD: plain bash that puts the
# owners back as they were, to run from the old Proxmox after writing its SSD image back.

[[ -n ${_LUNCHBOX_IMPORT:-} ]] && return 0
_LUNCHBOX_IMPORT=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

: "${LUNCHBOX_DATA:=$LUNCHBOX_ROOT/data}"
GUIDES_SHIFT=100000
# The guides' folders whose owners were shifted (Build 6.7, Optional Extras D1).
GUIDES_SHIFTED=(photos files dbdumps music takeout media)

import_dir() { echo "$LUNCHBOX_DATA/.lunchbox-import"; }

# guides_disk: the data disk holds a guides server that hasn't been imported yet.
guides_disk() {
  [[ ! -f $(import_dir)/imported ]] || return 1
  [[ $(stat -c %u "$LUNCHBOX_DATA/photos" 2>/dev/null) == "$GUIDES_SHIFT" ||
     $(stat -c %u "$LUNCHBOX_DATA/files" 2>/dev/null) == $((GUIDES_SHIFT + 33)) ]]
}

# import_vzdump [ct]: the newest vzdump of the container (100 by default) in dump/.
import_vzdump() {
  find "$LUNCHBOX_DATA/dump" -maxdepth 1 -name "vzdump-lxc-${1:-100}-*.tar*" -printf '%T@ %p\n' 2>/dev/null |
    sort -n | tail -1 | cut -d' ' -f2-
}

# import_immich_dump: Immich's newest database backup, and the version that made it, from its name
# (immich-db-backup-<time>-v<version>-pg<n>.sql.gz).
import_immich_dump() {
  local f
  f=$(find "$LUNCHBOX_DATA/photos/backups" -maxdepth 1 -name 'immich-db-backup-*.sql.gz' -printf '%T@ %p\n' 2>/dev/null |
      sort -n | tail -1 | cut -d' ' -f2-)
  [[ -n $f ]] || return 1
  echo "$f $(basename "$f" | sed -nE 's/.*-(v[0-9]+\.[0-9]+\.[0-9]+)-pg[0-9.]+\.sql\.gz$/\1/p')"
}

# import_nc_version <config.php>: Nextcloud's version as config.php records it, as x.y.z.
import_nc_version() {
  sed -nE "s/^[[:space:]]*'version' => '([0-9]+\.[0-9]+\.[0-9]+)(\.[0-9]+)?',.*/\1/p" "$1"
}

# import_write_undo: undo.sh, recording the owners and modes of the folders as they are now.
import_write_undo() {
  local d f u g m
  d=$(import_dir)
  mkdir -p "$d"
  {
    echo '#!/bin/bash'
    echo "# Written by lunchbox import on $(now_iso). Puts this HDD's folders back as the guides' server had them:"
    echo '# owners shifted for the unprivileged container. Run as root, with the disk mounted, from the folder'
    echo '# that holds photos/ and files/ (on Proxmox: cd /mnt/pve/data && bash .lunchbox-import/undo.sh).'
    echo 'set -euo pipefail'
    echo 'cd "$(dirname "$0")/.."'
    echo '[[ -d photos && -d files ]] || { echo "run it from the data disk: photos/ and files/ not found"; exit 1; }'
    for f in "${GUIDES_SHIFTED[@]}"; do
      [[ -d $LUNCHBOX_DATA/$f ]] || continue
      read -r u g m < <(stat -c '%u %g %a' "$LUNCHBOX_DATA/$f")
      echo "echo 'shifting owners back in $f'"
      echo "chown -R --from=0 $GUIDES_SHIFT $f; chown -R --from=:0 :$GUIDES_SHIFT $f"
      echo "chown -R --from=33 $((GUIDES_SHIFT + 33)) $f; chown -R --from=:33 :$((GUIDES_SHIFT + 33)) $f"
      echo "chown $u:$g $f; chmod $m $f"
    done
    echo 'rm -f .lunchbox-import/imported'
    echo 'echo "done: the folders are as the guides had them. Lunchbox'"'"'s own folders (state-copy, own-apps, dbdumps/nightly) are left; delete them if you like."'
  } > "$d/undo.sh.tmp"
  chmod 0700 "$d/undo.sh.tmp"
  mv "$d/undo.sh.tmp" "$d/undo.sh"
}

# import_shift_owners: the shifted owners back to the normal ones (root 0 and www-data 33, the only
# users the guides' folders hold).
import_shift_owners() {
  local f
  for f in "${GUIDES_SHIFTED[@]}"; do
    [[ -d $LUNCHBOX_DATA/$f ]] || continue
    log "import: owners in $f"
    chown -R --from="$GUIDES_SHIFT" 0 "$LUNCHBOX_DATA/$f"
    chown -R --from=":$GUIDES_SHIFT" :0 "$LUNCHBOX_DATA/$f"
    chown -R --from="$((GUIDES_SHIFT + 33))" 33 "$LUNCHBOX_DATA/$f"
    chown -R --from=":$((GUIDES_SHIFT + 33))" :33 "$LUNCHBOX_DATA/$f"
  done
}

# import_extract <vzdump> <dir> <path>…: paths from the container's backup (as ./opt/…), those present.
import_extract() {
  local dump=$1 out=$2 p
  shift 2
  mkdir -p "$out"
  for p; do
    tar -xf "$dump" -C "$out" --numeric-owner --wildcards "./$p" 2>/dev/null ||
      tar -xf "$dump" -C "$out" --numeric-owner --wildcards "$p" 2>/dev/null || true
  done
}

# backup_import_conf <guides rclone.conf>: the guides' B2 backup carried on as it is (DESIGN.md §12,
# step 5): the same bucket, folder and passwords, so nothing is uploaded again. The guides' remotes are
# "b2" (the bucket) and "b2crypt" (crypt over b2:<bucket>/<path>); Lunchbox calls them store and crypt.
backup_import_conf() {
  local src=$1 crypt store remote
  crypt=$(awk '/^\[/{s=$0; gsub(/[][]/,"",s)} /^type *= *crypt/{print s; exit}' "$src")
  [[ -n $crypt ]] || { warn "no crypt remote in $src"; return 1; }
  remote=$(awk -v s="[$crypt]" '$0==s{f=1; next} /^\[/{f=0} f && /^remote *=/{sub(/^remote *= */,""); print}' "$src")
  store=${remote%%:*}
  [[ -n $store && $remote == *:* ]] || { warn "the crypt remote's remote= isn't <remote>:<path>"; return 1; }
  {
    awk -v s="[$store]" '$0==s{f=1; print "[store]"; next} /^\[/{f=0} f' "$src"
    echo
    awk -v s="[$crypt]" -v r="store:${remote#*:}" '$0==s{f=1; print "[crypt]"; next} /^\[/{f=0}
      f && /^remote *=/{print "remote = " r; next} f' "$src"
  } | write_atomic "$BACKUP_CONF" 0600
}
