# shellcheck shell=bash
# Lunchbox: the licence key for paid updates (DESIGN.md §4, "Paid updates"). The pilot and stable
# channels are served by a gate that wants a current key; the box sends its key only to that gate, and
# records what the gate said, so status, the panel and the heartbeat can show it. A box without a key, or
# whose key has ended, keeps its versions: that's not a failure.

[[ -n ${_LUNCHBOX_LICENCE:-} ]] && return 0
_LUNCHBOX_LICENCE=1
for _f in common config; do
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/$_f.sh"
done
unset _f

# The gate's address. Only URLs under it are sent the key.
: "${LICENCE_GATE:=https://updates.there-ish.com/}"
LICENCE_SECRET=licence-key
LICENCE_WARN_DAYS=30   # warn this long before a key that doesn't renew itself ends

licence_file()  { echo "$LUNCHBOX_ETC/secrets/$LICENCE_SECRET"; }
licence_state_file() { echo "$LUNCHBOX_VAR/licence.json"; }
licence_has()   { secret_has "$LICENCE_SECRET"; }

# licence_valid <key>: Gumroad's keys (four groups of 8 hex digits) and there-ish's own both fit.
licence_valid() { [[ $1 =~ ^[A-Za-z0-9-]{16,80}$ ]]; }

# licence_for_url <url>: true if fetching <url> should carry the key (it's the gate's).
licence_for_url() { [[ $1 == "$LICENCE_GATE"* ]]; }

# licence_header_file: writes "Authorization: Bearer <key>" to a new root-only file and prints its path,
# for curl -H @file, so the key is never on a command line. Nothing (and false) without a key.
licence_header_file() {
  licence_has || return 1
  local f
  f=$(umask 077; mktemp) || return 1
  printf 'Authorization: Bearer %s\n' "$(cat "$(licence_file)")" > "$f"
  echo "$f"
}

# licence_record <active|none|invalid|ended> [<headers file>]: what the gate said, with the expiry date
# and whether the key renews itself, from its X-Lunchbox-Licence-* headers.
licence_record() {
  local state=$1 hdrs=${2:-} expires='' renews=''
  if [[ -n $hdrs && -f $hdrs ]]; then
    expires=$(tr -d '\r' < "$hdrs" | sed -nE 's/^[Xx]-[Ll]unchbox-[Ll]icence-[Ee]xpires: *([0-9TZ:+-]+) *$/\1/p' | tail -1)
    renews=$(tr -d '\r' < "$hdrs" | sed -nE 's/^[Xx]-[Ll]unchbox-[Ll]icence-[Rr]enews: *(yes|no) *$/\1/p' | tail -1)
  fi
  ensure_dir "$LUNCHBOX_VAR" 0755
  jq -n --arg s "$state" --arg e "$expires" --arg r "$renews" --arg t "$(now_iso)" \
    '{state: $s, expires: (if $e == "" then null else $e end),
      renews: (if $r == "" then null else ($r == "yes") end), checked: $t}' |
    write_atomic "$(licence_state_file)"
}

# licence_from_http <code> <headers file>: records the state an HTTP answer from the gate means, and
# prints it. 200 → active; 401 → none (no key sent) or invalid; 402 → ended. Anything else: nothing.
licence_from_http() {
  local code=$1 hdrs=$2 state
  case $code in
    200) state=active ;;
    401) if licence_has; then state=invalid; else state=none; fi ;;
    402) state=ended ;;
    *) return 1 ;;
  esac
  licence_record "$state" "$hdrs"
  echo "$state"
}

# licence_describe [channel base URL]: one line for people, or nothing when the box's updates don't come
# from the gate (canary, or a DIY box's own channel).
licence_describe() {
  local base=${1:-} f s e r
  [[ -z $base ]] || licence_for_url "$base" || return 0
  f=$(licence_state_file)
  if [[ ! -s $f ]]; then
    if licence_has; then echo "updates: licence key saved, not checked yet"
    else echo "updates: no licence key (lunchbox licence set)"; fi
    return 0
  fi
  s=$(jq -r .state "$f") e=$(jq -r '.expires // "" | .[0:10]' "$f") r=$(jq -r '.renews // ""' "$f")
  case $s in
    active)
      if [[ $r == true ]]; then echo "updates: active, renews ${e:-yearly}"
      elif [[ -n $e ]]; then echo "updates: active until $e"
      else echo "updates: active, won't renew"; fi ;;
    none) echo "updates: paused, no licence key (lunchbox licence set)" ;;
    invalid) echo "updates: paused, the licence key wasn't recognised (lunchbox licence set)" ;;
    ended) echo "updates: paused, the licence ended${e:+ $e} (renew it, then lunchbox licence set)" ;;
    *) echo "updates: licence state unknown" ;;
  esac
}

# licence_problem: a heartbeat line when updates are paused, or a key that won't renew itself ends within
# LICENCE_WARN_DAYS. Only for boxes on the gate.
licence_problem() {
  local base=$1 f s e r
  licence_for_url "$base" || return 0
  f=$(licence_state_file)
  [[ -s $f ]] || return 0
  s=$(jq -r .state "$f") e=$(jq -r '.expires // ""' "$f") r=$(jq -r '.renews // ""' "$f")
  case $s in
    none|invalid|ended) licence_describe "$base" ;;
    active)
      [[ $r != true && -n $e ]] || return 0
      if (( $(iso_to_epoch "$e" || echo 0) - $(now_epoch) < LICENCE_WARN_DAYS * 86400 )); then
        echo "updates: the licence ends ${e:0:10}; renew it"
      fi ;;
  esac
}
