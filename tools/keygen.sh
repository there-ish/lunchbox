#!/bin/bash
# For the laptop, once: the manifest signing keys (DESIGN.md §4 "Keys"). Two key pairs, each secret key
# encrypted with a password minisign asks for (keep both in the password manager):
#   primary  its secret key in ~/.minisign/lunchbox-primary.key (never in any repo); signs every manifest
#   backup   its secret key on the offline stick (--backup-dir); used only to rotate keys
# Only the public keys go in the repo, in keys/, and every box trusts both.
#
#   tools/keygen.sh --backup-dir /media/<offline stick>
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "keygen: $*" >&2; exit 1; }

backup_dir=''
[[ ${1:-} == --backup-dir && -n ${2:-} ]] && backup_dir=$2
[[ -n $backup_dir && -d $backup_dir ]] || die "usage: $0 --backup-dir <folder on the offline stick>"
compgen -G 'keys/*.pub' >/dev/null && die "keys/ already has public keys: rotating keys is a release (DESIGN.md §4), not this"
primary=$HOME/.minisign/lunchbox-primary.key backup=$backup_dir/lunchbox-backup.key
[[ ! -e $primary && ! -e $backup ]] || die "a secret key is already at $primary or $backup"
mkdir -p keys "$HOME/.minisign"
chmod 700 "$HOME/.minisign"

echo "The primary key (choose its password; it goes in the password manager):"
minisign -G -p keys/primary.pub -s "$primary" -c "lunchbox primary"
echo "The backup key (a different password, also in the password manager):"
minisign -G -p keys/backup.pub -s "$backup" -c "lunchbox backup"
chmod 600 "$primary" "$backup"
echo "Done. Commit keys/primary.pub and keys/backup.pub. Print $backup too, and put the stick in a drawer."
