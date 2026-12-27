# shellcheck shell=bash
# Lunchbox: fetching and checking signed manifests (DESIGN.md §4), and working out what an update
# would change.

[[ -n ${_LUNCHBOX_MANIFEST:-} ]] && return 0
_LUNCHBOX_MANIFEST=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=lib/licence.sh
source "$(dirname "${BASH_SOURCE[0]}")/licence.sh"

MANIFEST_SCHEMAS=(1)
MANIFEST_MAX_BYTES=1048576
# Why the last manifest_verify or manifest_plan call refused, as a short code for the report.
# shellcheck disable=SC2034  # read by the callers
MANIFEST_REJECT_REASON=

_manifest_reject() {
  MANIFEST_REJECT_REASON=$1
  warn "manifest rejected: $1${2:+ ($2)}"
  return 1
}

# manifest_fetch <url> <dest>: downloads <url> and <url>.minisig to <dest> and <dest>.minisig.
# Only https, unless LUNCHBOX_FETCH_PROTO says otherwise (the VM tests serve over http). From the paid
# updates gate (DESIGN.md §4), the request carries the licence key, and a 401 or 402 sets
# MANIFEST_FETCH_LICENCE to the licence's state (none, invalid or ended) rather than being an error.
# shellcheck disable=SC2034  # MANIFEST_FETCH_LICENCE is read by the callers
manifest_fetch() {
  local url=$1 dest=$2 f code rc hdrs auth=() hfile=''
  MANIFEST_FETCH_LICENCE=''
  if licence_for_url "$url"; then
    hfile=$(licence_header_file) && auth=(-H "@$hfile")
  fi
  hdrs=$(mktemp)
  for f in "" .minisig; do
    rc=0
    code=$(curl -fsSL --max-time 60 --max-filesize "$MANIFEST_MAX_BYTES" \
      --proto "${LUNCHBOX_FETCH_PROTO:-=https}" "${auth[@]}" -D "$hdrs" -o "$dest$f" -w '%{http_code}' \
      "$url$f" 2>/dev/null) || rc=$?
    if licence_for_url "$url" && [[ -z $f ]]; then
      MANIFEST_FETCH_LICENCE=$(licence_from_http "$code" "$hdrs") || MANIFEST_FETCH_LICENCE=''
    fi
    if (( rc )); then
      rm -f "$hdrs" ${hfile:+"$hfile"} "$dest" "$dest.minisig"
      [[ $MANIFEST_FETCH_LICENCE =~ ^(none|invalid|ended)$ ]] ||
        { MANIFEST_FETCH_LICENCE=''; warn "could not fetch $url$f${code:+ (HTTP $code)}"; }
      return 1
    fi
  done
  rm -f "$hdrs" ${hfile:+"$hfile"}
}

# True if any public key in $LUNCHBOX_ETC/keys signed <file> with <sig>.
manifest_signature_ok() {
  local file=$1 sig=$2 key
  for key in "$LUNCHBOX_ETC"/keys/*.pub; do
    [[ -f $key ]] || continue
    minisign -V -q -p "$key" -m "$file" -x "$sig" >/dev/null 2>&1 && return 0
  done
  return 1
}

# manifest_verify <manifest> <sig> <channel> <last-applied-serial>
# The checks of DESIGN.md §4, in order. Returns 0 if the box may use the manifest; otherwise 1, with the
# reason in MANIFEST_REJECT_REASON. The release download's sha256 is checked later, by
# manifest_release_ok, once it has been downloaded.
# shellcheck disable=SC2034  # MANIFEST_REJECT_REASON is read by the callers
manifest_verify() {
  local m=$1 sig=$2 channel=$3 last=${4:-0} v expires bad
  MANIFEST_REJECT_REASON=""

  [[ -f $m && -f $sig ]] || { _manifest_reject missing; return 1; }
  (( $(stat -c %s "$m") <= MANIFEST_MAX_BYTES )) || { _manifest_reject too-big; return 1; }
  manifest_signature_ok "$m" "$sig" || { _manifest_reject bad-signature; return 1; }
  jq -e 'type == "object"' "$m" >/dev/null 2>&1 || { _manifest_reject bad-json; return 1; }

  v=$(jq -r '.schema' "$m")
  [[ " ${MANIFEST_SCHEMAS[*]} " == *" $v "* ]] || { _manifest_reject unknown-schema "$v"; return 1; }

  v=$(jq -r '.channel' "$m")
  [[ $v == "$channel" ]] || { _manifest_reject wrong-channel "$v, box is on $channel"; return 1; }

  v=$(jq -r '.serial | if type == "number" and . == floor and . > 0 then . else "bad" end' "$m")
  [[ $v != bad ]] || { _manifest_reject bad-field serial; return 1; }
  (( v > last )) || { _manifest_reject replayed-serial "$v, last applied $last"; return 1; }

  expires=$(iso_to_epoch "$(jq -r '.expires // empty' "$m")") || { _manifest_reject bad-field expires; return 1; }
  (( $(now_epoch) < expires )) || { _manifest_reject expired; return 1; }

  # Every image pinned by digest. The tag is for people; the digest is what Docker pulls.
  bad=$(jq -r '.apps | if type != "object" or length == 0 then "apps" else
      [to_entries[] | .key as $a | .value.images
       | if type != "object" or length == 0 then "\($a): no images"
         else to_entries[] | select((.value | type) != "string"
              or (.value | test("^[^@\\s]+@sha256:[0-9a-f]{64}$") | not)) | "\($a).\(.key)" end]
      | first // empty end' "$m" 2>/dev/null) || bad="apps"
  [[ -z $bad ]] || { _manifest_reject unpinned-image "$bad"; return 1; }

  # The rest of each app's fields, and the optional ones at the top.
  bad=$(jq -r '[(.apps | to_entries[] | .key as $a | .value
        | (if (.version | type) != "string" or (.version | test("^[A-Za-z0-9._+-]+$") | not)
             then "\($a).version" else empty end),
          (if (.template | type) != "string" or (.template | test("^[a-z0-9-]+/[A-Za-z0-9._-]+$") | not)
             then "\($a).template" else empty end),
          (if (.upgrade_from | type) != "array" or (.upgrade_from | length) == 0
              or any(.upgrade_from[]; type != "string" or (test("^[A-Za-z0-9._*+-]+$") | not))
             then "\($a).upgrade_from" else empty end),
          (if has("nc_apps") then .nc_apps
             | if type != "object" then "\($a).nc_apps" else to_entries[]
               | select((.key | test("^[a-z0-9_]+$") | not)
                   or (.value | type) != "object"
                   or (.value.version | type) != "string"
                   or (.value.version | test("^[A-Za-z0-9._+-]+$") | not)
                   or (.value.url | type) != "string" or (.value.url | test("^https://") | not)
                   or (.value.sha256 | type) != "string" or (.value.sha256 | test("^[0-9a-f]{64}$") | not))
               | "\($a).nc_apps.\(.key)" end
           else empty end)),
       (if has("lunchbox") then .lunchbox
          | (if (.version | type) != "string" or (.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+$") | not)
               then "lunchbox.version" else empty end),
            (if (.url | type) != "string" or (.url | test("^https://") | not)
               then "lunchbox.url" else empty end),
            (if (.sha256 | type) != "string" or (.sha256 | test("^[0-9a-f]{64}$") | not)
               then "lunchbox.sha256" else empty end)
        else empty end),
       (if has("manifest_url") and ((.manifest_url | type) != "string"
              or (.manifest_url | test("^https://") | not)) then "manifest_url" else empty end)]
      | first // empty' "$m" 2>/dev/null) || bad="apps"
  [[ -z $bad ]] || { _manifest_reject bad-field "$bad"; return 1; }
}

# manifest_release_ok <manifest> <tarball>: the downloaded Lunchbox release matches the signed sha256.
manifest_release_ok() {
  local want got
  want=$(jq -r '.lunchbox.sha256 // empty' "$1")
  got=$(sha256sum "$2" | cut -d' ' -f1)
  [[ -n $want && $got == "$want" ]] || { _manifest_reject release-checksum; return 1; }
}

# The serial of the last manifest this box applied (0 if none). Never goes down.
manifest_last_serial() {
  local f=$LUNCHBOX_VAR/applied-serial
  if [[ -f $f ]]; then cat "$f"; else echo 0; fi
}
manifest_record_serial() {
  local serial=$1
  [[ $serial =~ ^[0-9]+$ ]] || return 1
  (( serial > $(manifest_last_serial) )) || { warn "serial $serial is not above the last applied"; return 1; }
  ensure_dir "$LUNCHBOX_VAR" && printf '%s\n' "$serial" | write_atomic "$LUNCHBOX_VAR/applied-serial"
}

# version_reachable <from> <pattern>...: <from> matches one of the upgrade_from globs.
version_reachable() {
  local from=$1 pat
  shift
  for pat; do
    # shellcheck disable=SC2053  # the pattern is a glob on purpose
    [[ $from == $pat ]] && return 0
  done
  return 1
}

# manifest_plan <manifest> <installed.json>
# Prints one line per thing that changes, in update order: "<name> <from> <to>", Lunchbox itself first.
# Only installed apps are updated (an extra that isn't enabled stays off). Fails, printing nothing, with
# reason needs-stepping-stone if any installed app can't reach its new version in one step.
# installed.json: {"lunchbox": "1.0.0", "apps": {"immich": {"version": "v2.5.6"}, …}}
manifest_plan() {
  local m=$1 inst=$2 app from to lines=() pats
  from=$(jq -r '.lunchbox // empty' "$inst")
  to=$(jq -r '.lunchbox.version // empty' "$m")
  [[ -n $to && $to != "$from" ]] && lines+=("lunchbox ${from:-none} $to")

  for app in "${LUNCHBOX_APP_ORDER[@]}"; do
    from=$(jq -r --arg a "$app" '.apps[$a].version // empty' "$inst")
    [[ -n $from ]] || continue
    to=$(jq -r --arg a "$app" '.apps[$a].version // empty' "$m")
    if [[ -z $to ]]; then warn "$app is installed but not in the manifest; leaving it as it is"; continue; fi
    [[ $to == "$from" ]] && continue
    mapfile -t pats < <(jq -r --arg a "$app" '.apps[$a].upgrade_from[]' "$m")
    version_reachable "$from" "${pats[@]}" ||
      { _manifest_reject needs-stepping-stone "$app $from -> $to"; return 1; }
    lines+=("$app $from $to")
  done
  (( ${#lines[@]} == 0 )) || printf '%s\n' "${lines[@]}"
}
