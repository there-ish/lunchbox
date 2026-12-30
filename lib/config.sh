# shellcheck shell=bash
# Lunchbox: the box's own settings (/etc/lunchbox/box.env) and generated secrets (/etc/lunchbox/secrets/).
# box.env is read as KEY=value lines, never run as a script, and only the keys below are taken.

[[ -n ${_LUNCHBOX_CONFIG:-} ]] && return 0
_LUNCHBOX_CONFIG=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

BOX_ENV_KEYS=(BOX_ID CHANNEL TZ FAMILY_NAME PHONE_REGION DICTIONARIES EXTRAS REPORT_URL DOMAIN
              STATE_DEVICE DATA_DEVICE FORMAT_CONFIRM LUNCHBOX_SINGLE_DISK
              TAILSCALE TS_AUTHKEY_FILE TS_HOSTNAME EXIT_NODE MANIFEST_URL MANIFEST_PUBKEYS)

# config_load [file]: sets the box.env keys as shell variables, with defaults for the ones left out.
config_load() {
  local f=${1:-$LUNCHBOX_ETC/box.env} line key val
  if [[ -f $f ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
      [[ $line =~ ^([A-Z_]+)=(.*)$ ]] || { warn "box.env: ignoring '$line'"; continue; }
      key=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
      [[ " ${BOX_ENV_KEYS[*]} " == *" $key "* ]] || { warn "box.env: unknown setting $key"; continue; }
      [[ $val =~ ^\"(.*)\"$ || $val =~ ^\'(.*)\'$ ]] && val=${BASH_REMATCH[1]}
      printf -v "$key" '%s' "$val"
    done < "$f"
  fi
  : "${CHANNEL:=stable}" "${TZ:=Etc/UTC}" "${DICTIONARIES:=en_GB en_US}" "${TAILSCALE:=on}"
  : "${MANIFEST_URL:=https://raw.githubusercontent.com/there-ish/lunchbox/main/channels}"
  : "${EXTRAS:=}" "${FAMILY_NAME:=}" "${PHONE_REGION:=}" "${DOMAIN:=}" "${BOX_ID:=}" "${EXIT_NODE:=off}"
  [[ $CHANNEL =~ ^(canary|pilot|stable)$ ]] || { warn "box.env: CHANNEL must be canary, pilot or stable"; return 1; }
  [[ -e /usr/share/zoneinfo/$TZ ]] || { warn "box.env: unknown time zone $TZ"; return 1; }
  [[ -z $BOX_ID || $BOX_ID =~ ^[a-z0-9-]+$ ]] || { warn "box.env: BOX_ID may only have a-z, 0-9 and -"; return 1; }
  [[ $EXIT_NODE =~ ^(on|off)$ ]] || { warn "box.env: EXIT_NODE must be on or off"; return 1; }
}

# secret <name>: prints the named secret, generating it the first time. Never regenerated, so a
# re-run never changes a password an app already uses.
secret() {
  local name=$1 f
  [[ $name =~ ^[a-z0-9-]+$ ]] || return 1
  f=$LUNCHBOX_ETC/secrets/$name
  if [[ ! -s $f ]]; then
    ensure_dir "$LUNCHBOX_ETC/secrets" 0700
    random_secret 40 | write_atomic "$f" 0600
  fi
  cat "$f"
}

# secret_set <name> < value: stores a secret that an app gave us (an API key, say).
secret_set() {
  ensure_dir "$LUNCHBOX_ETC/secrets" 0700
  write_atomic "$LUNCHBOX_ETC/secrets/$1" 0600
}
secret_has() { [[ -s $LUNCHBOX_ETC/secrets/$1 ]]; }

# config_set <KEY> <value>: sets one box.env setting, keeping the rest of the file (and its comments)
# as it is. Only the known keys; the value is written as it is, on one line.
config_set() {
  local key=$1 val=$2 f=$LUNCHBOX_ETC/box.env
  [[ " ${BOX_ENV_KEYS[*]} " == *" $key "* ]] || { warn "unknown setting $key"; return 1; }
  [[ $val != *$'\n'* ]] || return 1
  ensure_dir "$LUNCHBOX_ETC" 0755
  {
    [[ -f $f ]] && grep -v -E "^[[:space:]]*$key=" "$f"
    printf '%s=%s\n' "$key" "$val"
  } | write_atomic "$f" 0600 || return 1
  printf -v "$key" '%s' "$val"
}
