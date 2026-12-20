# shellcheck shell=bash
# Lunchbox: the customer's support switch, and leaving support (DESIGN.md §7).
#
# Matt's SSH public keys are kept in $LUNCHBOX_ETC/support-keys (put there by the install stick). sshd
# takes the `lunchbox` user's keys only from $LUNCHBOX_SSH/authorized_keys, which Lunchbox writes: the
# support keys while support is on, nothing while it's off. So turning support off on the box cuts
# Matt's way in, and nothing Matt holds can turn it back on. Updates, backups and the heartbeat carry on
# either way.
#
# States ($LUNCHBOX_VAR/support): on, off, released (support left for good), none (a DIY box: no keys).

[[ -n ${_LUNCHBOX_SUPPORT:-} ]] && return 0
_LUNCHBOX_SUPPORT=1
for _f in common config; do
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/$_f.sh"
done
unset _f

: "${LUNCHBOX_SSH:=/etc/ssh/lunchbox}"
: "${LUNCHBOX_SSHD_CONF:=/etc/ssh/sshd_config.d/lunchbox.conf}"
SUPPORT_USER=lunchbox

support_state() {
  local s
  s=$(cat "$LUNCHBOX_VAR/support" 2>/dev/null || true)
  case $s in
    on|off|released) echo "$s" ;;
    *) if [[ -s $LUNCHBOX_ETC/support-keys ]]; then echo on; else echo none; fi ;;
  esac
}

_support_record() { # <state> <who>
  ensure_dir "$LUNCHBOX_VAR" 0755
  write_atomic "$LUNCHBOX_VAR/support" <<<"$1"
  printf '%s %s by %s\n' "$(now_iso)" "$1" "$2" >> "$LUNCHBOX_VAR/support.log"
}

# support_keys_valid < keys: every non-comment line is an SSH public key.
support_keys_valid() {
  local line n=0
  while IFS= read -r line; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || return 1
    n=$((n + 1))
  done
  (( n > 0 ))
}

# support_sshd: the drop-in that makes sshd read the lunchbox user's keys from Lunchbox's file only, and
# never take passwords. Written at every install; the keys file itself follows the switch.
support_sshd() {
  local before=$LUNCHBOX_CHANGES
  # A DIY box has no support: its owner's own SSH set-up is left exactly as it is.
  [[ $(support_state) != none ]] || return 0
  ensure_dir "$LUNCHBOX_SSH" 0755
  ensure_file "$LUNCHBOX_SSHD_CONF" 0644 <<EOF
# Lunchbox (DESIGN.md §7): keys only, no root logins, and the support user's keys only from the file
# the support switch writes. Written by lunchbox install.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
Match User $SUPPORT_USER
    AuthorizedKeysFile $LUNCHBOX_SSH/authorized_keys
EOF
  _support_apply
  if (( LUNCHBOX_CHANGES > before )) && command -v sshd >/dev/null; then
    if sshd -t; then systemctl reload ssh 2>/dev/null || true; fi
  fi
}

# Writes the authorized_keys file the switch calls for.
_support_apply() {
  local f=$LUNCHBOX_SSH/authorized_keys
  ensure_dir "$LUNCHBOX_SSH" 0755
  if [[ $(support_state) == on ]]; then
    ensure_file "$f" 0644 < "$LUNCHBOX_ETC/support-keys"
  else
    ensure_file "$f" 0644 < /dev/null
  fi
}

# support_set <on|off> <who>: the switch. Off also ends any session Matt has open.
support_set() {
  local want=$1 who=${2:-the box}
  case $(support_state) in
    released) warn "support was left for good (lunchbox release); it can't be turned on or off"; return 1 ;;
    none) warn "this box has no support keys: there's no support to turn on or off"; return 1 ;;
  esac
  [[ $want == on || $want == off ]] || return 1
  if [[ $(support_state) == "$want" ]]; then log "support is already $want"; return 0; fi
  _support_record "$want" "$who"
  _support_apply
  if [[ $want == off ]]; then
    _support_end_sessions
    log "support is off: Matt can't log in. Updates, backups and the daily report carry on."
  else
    log "support is on: Matt can log in over the tailnet with his SSH key."
  fi
}

_support_end_sessions() {
  if id "$SUPPORT_USER" >/dev/null 2>&1; then
    loginctl terminate-user "$SUPPORT_USER" 2>/dev/null || pkill -KILL -u "$SUPPORT_USER" 2>/dev/null || true
  fi
}

# support_release <report: off|keep|<url>> <updates: keep|stop> <who>: leaves support for good. Matt's
# keys are removed from the box, the switch is off for good, reporting goes where the customer says, and
# signed updates carry on unless they're stopped. The box is then a DIY box.
support_release() {
  local report=$1 updates=$2 who=${3:-the box}
  [[ $(support_state) != released ]] || { log "support was already left"; return 0; }
  [[ $updates == keep || $updates == stop ]] || { warn "updates: keep or stop"; return 1; }
  case $report in
    off) config_set REPORT_URL "" ;;
    keep) ;;
    https://*) config_set REPORT_URL "$report" ;;
    *) warn "report: off, keep, or an https:// URL"; return 1 ;;
  esac
  _support_record released "$who"
  _support_apply
  _support_end_sessions
  if [[ -f $LUNCHBOX_ETC/support-keys ]]; then
    shred -u "$LUNCHBOX_ETC/support-keys" 2>/dev/null || rm -f "$LUNCHBOX_ETC/support-keys"
  fi
  if [[ $updates == stop ]]; then
    touch "$LUNCHBOX_VAR/updates-off"
    systemctl disable -q --now lunchbox-update.timer 2>/dev/null || true
  fi
}

# Whether signed updates were stopped at release (system_units then leaves the update timer off).
support_updates_off() { [[ -f $LUNCHBOX_VAR/updates-off ]]; }
