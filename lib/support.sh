# shellcheck shell=bash
# Lunchbox: the customer's support switch, and leaving support (DESIGN.md §7).
#
# Matt's SSH public keys are kept in $LUNCHBOX_ETC/support-keys (put there by the install stick). sshd
# takes the `lunchbox` user's keys only from $LUNCHBOX_SSH/authorized_keys, which Lunchbox writes: the
# support keys while support is on, nothing while it's off. So turning support off on the box cuts
# Matt's way in, and nothing Matt holds can turn it back on. Updates, backups and the heartbeat carry on
# either way.
#
# Owner keys ($LUNCHBOX_ETC/owner-keys, DESIGN.md §12) are the box owner's own way in as the same user:
# empty by default, always read by sshd alongside the support file, and never touched by the switch or by
# leaving support. The owner adds them in the panel or with `lunchbox owner-key`.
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
    AuthorizedKeysFile $LUNCHBOX_SSH/authorized_keys $(owner_keys_file)
EOF
  _support_apply
  if (( LUNCHBOX_CHANGES > before )) && command -v sshd >/dev/null; then
    if sshd -t; then systemctl reload ssh 2>/dev/null || true; fi
  fi
}

# --- owner keys ------------------------------------------------------------------------------------

owner_keys_file() { echo "$LUNCHBOX_ETC/owner-keys"; }

# owner_keys_count: how many owner keys there are (the heartbeat reports this, never the keys).
owner_keys_count() {
  local n
  n=$(grep -cE '^(ssh-|ecdsa-|sk-)' "$(owner_keys_file)" 2>/dev/null) || true
  echo "${n:-0}"
}

# owner_key_add <public key line>: adds one key (a key already there is left as it is).
owner_key_add() {
  local key=$1 f
  f=$(owner_keys_file)
  [[ $(support_state) != none ]] || { warn "a DIY box: add your key to the lunchbox user's ~/.ssh/authorized_keys as usual"; return 1; }
  key=$(tr -d '\r' <<<"$key" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')
  if [[ $key == *$'\n'* ]] || ! support_keys_valid <<<"$key"; then warn "that isn't an SSH public key (one line, such as ssh-ed25519 AAAA… name)"; return 1; fi
  if [[ -f $f ]] && cut -d' ' -f2 "$f" | grep -qxF "$(cut -d' ' -f2 <<<"$key")"; then
    log "that key is already an owner key"; return 0
  fi
  ensure_dir "$LUNCHBOX_ETC" 0755
  { [[ -f $f ]] && cat "$f"; printf '%s\n' "$key"; } | write_atomic "$f" 0644 || return 1
  log "owner key added: it can log in as $SUPPORT_USER whether support is on or off"
}

# owner_key_remove <number>: removes the key with that number in owner_key_list.
owner_key_remove() {
  local n=$1 f
  f=$(owner_keys_file)
  if [[ ! $n =~ ^[1-9][0-9]*$ ]] || (( n > $(owner_keys_count) )); then
    warn "no owner key $n (see lunchbox owner-key list)"; return 1
  fi
  grep -E '^(ssh-|ecdsa-|sk-)' "$f" | sed "${n}d" | write_atomic "$f" 0644 || return 1
  log "owner key $n removed"
}

# owner_key_list: one line a key: its number, type, name (the key's comment) and fingerprint.
owner_key_list() {
  local f n=0 line fp t c
  f=$(owner_keys_file)
  [[ -s $f ]] || return 0
  while IFS= read -r line; do
    [[ $line =~ ^(ssh-|ecdsa-|sk-) ]] || continue
    n=$((n + 1))
    fp=$(ssh-keygen -lf - <<<"$line" 2>/dev/null | awk '{print $2}') || true
    read -r t _ c <<<"$line"
    printf '%s\t%s\t%s\t%s\n' "$n" "$t" "${c:-(no name)}" "${fp:-?}"
  done < "$f"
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
