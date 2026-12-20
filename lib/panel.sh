# shellcheck shell=bash
# Lunchbox: the support panel (DESIGN.md §7). A small web page on the box (panel/panel.py, Python's
# standard library only), on 127.0.0.1 and published on the tailnet over HTTPS like the apps. It shows
# how the box is doing, and lets the family turn support off and on, add and remove family members, and
# leave support for good. Its password is the family's, set at handover, kept only as a PBKDF2 hash.

[[ -n ${_LUNCHBOX_PANEL:-} ]] && return 0
_LUNCHBOX_PANEL=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# shellcheck disable=SC2034  # read by the handover sheet; lib/tailscale.sh publishes it
PANEL_SERVE=8001:8101   # tailnet HTTPS port : local port
PANEL_ITERATIONS=600000

panel_password_file() { echo "$LUNCHBOX_ETC/panel-password"; }
panel_password_set() { [[ -s $(panel_password_file) ]]; }

# panel_set_password < password: stores its hash ("pbkdf2_sha256$<n>$<salt>$<hash>", hex), root only.
panel_set_password() {
  local h
  h=$(PANEL_ITERATIONS=$PANEL_ITERATIONS python3 -c '
import hashlib, os, sys
p = sys.stdin.readline().rstrip("\n").encode()
if len(p) < 10:
    sys.exit("the password needs at least 10 characters")
n = int(os.environ["PANEL_ITERATIONS"])
s = os.urandom(16)
print("pbkdf2_sha256$%d$%s$%s" % (n, s.hex(), hashlib.pbkdf2_hmac("sha256", p, s, n).hex()))') || return 1
  ensure_dir "$LUNCHBOX_ETC" 0755
  write_atomic "$(panel_password_file)" 0600 <<<"$h"
}

# panel_check_password < password: whether it's the panel's (the same check panel.py makes).
panel_check_password() {
  [[ -s $(panel_password_file) ]] || return 1
  PANEL_HASH=$(cat "$(panel_password_file)") python3 -c '
import hashlib, hmac, os, sys
kind, n, salt, want = os.environ["PANEL_HASH"].strip().split("$")
p = sys.stdin.readline().rstrip("\n").encode()
got = hashlib.pbkdf2_hmac("sha256", p, bytes.fromhex(salt), int(n)).hex()
sys.exit(0 if kind == "pbkdf2_sha256" and hmac.compare_digest(got, want) else 1)'
}

