# shellcheck shell=bash
# Lunchbox: handing a box over to its family (DESIGN.md §3 "Accounts and handover", §7). Run with the
# customer there (or on a call). Five steps, in order, each recorded when it's done so an interrupted
# handover carries on where it stopped:
#   family   their family members' accounts, passwords typed by them (or one-off ones to change later)
#   tailnet  the box leaves the set-up tailnet for the family's own; they share it back to support
#   panel    the support panel's password, chosen by them
#   backup   lunchbox backup setup, into their own B2 account
#   sheet    the handover sheet: addresses, phone set-up, the panel, what's reported, and privacy
# Every question reads a line from stdin when it isn't a terminal, so the VM tests can answer them.

[[ -n ${_LUNCHBOX_HANDOVER:-} ]] && return 0
_LUNCHBOX_HANDOVER=1
for _f in common config family support panel; do
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/$_f.sh"
done
unset _f

HANDOVER_STEPS=(family tailnet panel backup sheet)

handover_done()  { [[ -f $LUNCHBOX_VAR/handover/$1 ]]; }
handover_mark()  { ensure_dir "$LUNCHBOX_VAR/handover" 0755; now_iso | write_atomic "$LUNCHBOX_VAR/handover/$1"; }

# ask_line <var> <prompt> [default]: one line, trimmed; the default if it's left empty.
ask_line() {
  local _v
  if [[ -t 0 ]]; then printf '%s%s: ' "$2" "${3:+ [$3]}" >&2; fi
  IFS= read -r _v || true
  _v=${_v#"${_v%%[![:space:]]*}"}; _v=${_v%"${_v##*[![:space:]]}"}
  [[ -n $_v ]] || _v=${3:-}
  printf -v "$1" '%s' "$_v"
}

# ask_yes <prompt> <default y|n>
ask_yes() {
  local a
  ask_line a "$1 (y/n)" "$2"
  [[ ${a,,} == y || ${a,,} == yes ]]
}

say_block() { printf '\n%s\n' "$*" >&2; }

# --- family ------------------------------------------------------------------------------------------

handover_family() {
  local fam name email u how pw failed
  config_load >/dev/null 2>&1 || true
  if [[ -z ${FAMILY_NAME:-} ]]; then
    ask_line fam "The family's name, for the start page (\"<name> Family Cloud\")"
    [[ -z $fam ]] || config_set FAMILY_NAME "$fam"
  fi
  say_block "Family members. Each one gets an ordinary account in every app; nobody is an admin.
Their password is theirs: they type it (twice, it isn't shown), or take a one-off one now and
change it when they first sign in."
  while ask_yes "Add a family member?" "$( [[ -n $(family_active) ]] && echo n || echo y )"; do
    ask_line name "Their name"
    family_name_ok "$name" || { warn "a name, up to 64 characters, no quotes"; continue; }
    ask_line email "Their email (they sign in to Photos with it)"
    family_email_ok "$email" || { warn "that doesn't look like an email address"; continue; }
    ask_line u "Their username for the other apps" "$(family_username_for "$name")"
    family_username_ok "$u" || { warn "usernames: a-z first, then a-z, 0-9, . _ or -"; continue; }
    ask_line how "Password: type one now (now), or a one-off one to change later (later)" now
    if [[ $how == later ]]; then
      pw=$(random_secret 12)
    else
      pw=$(read_new_password "$name's password (at least 10 characters)") || { warn "no password; try again"; continue; }
      family_password_ok "$pw" || { warn "at least 10 characters, please; try again"; continue; }
    fi
    if failed=$(family_add "$u" "$name" "$email" "$pw" "$([[ $how == later ]] && echo 1 || echo 0)"); then
      log "$name is set up"
    else
      warn "$name is set up except in: ${failed:-?}. Carry on; lunchbox handover --step family tries again."
    fi
    if [[ $how == later ]]; then
      printf '\n  One-off password for %s: %s\n  (Write it on the sheet; they change it when they first sign in.)\n\n' "$name" "$pw"
    fi
  done
}

# --- tailnet -----------------------------------------------------------------------------------------

handover_tailnet() {
  local host
  config_load >/dev/null 2>&1 || true
  if [[ ${TAILSCALE:-on} == off ]]; then log "this box doesn't use Tailscale: nothing to move"; return 0; fi
  if ts_running && [[ $(tailscale status --json | jq -r '.Self.Tags // [] | join(",")') != *tag:lunchbox* ]]; then
    log "the box is already in the family's tailnet ($(ts_dnsname))"
  else
    say_block "Now the box leaves the set-up tailnet and joins the family's own Tailscale account, which it
keeps for good: every phone and laptop is set up with its address there, and it never changes.
The family signs in to their Tailscale account on the next screen (a free personal account is fine)."
    ask_line host "The box's name in their tailnet" "${TS_HOSTNAME:-family-cloud}"
    [[ $host =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || { warn "a name of a-z, 0-9 and -"; return 1; }
    config_set TS_HOSTNAME "$host"
    tailscale logout 2>/dev/null || true
    say_block "Scan the code with a phone, or open the link, and sign in with the family's account:"
    # --reset: `tailscale up` refuses fixed flags once other settings (such as the exit node) are on;
    # ts_exit_node puts the box's own settings back afterwards.
    tailscale up --reset --hostname="$host" --accept-dns=false --qr --timeout=30m || { warn "the sign-in didn't finish; run lunchbox handover again"; return 1; }
    log "the box is in the family's tailnet as $(ts_dnsname)"
    log "setting the apps up for the new address"
    cmd_install || return 1
  fi
  say_block "Two things in the family's Tailscale console (login.tailscale.com → Machines → $(hostname -s)):
  1. ⋯ → Disable key expiry. Otherwise the box drops off their tailnet after 180 days.
  2. ⋯ → Share… → share it with support. That's how support reaches the box; the support panel
     turns it off and on, and they can remove the share at any time.
(The daily report warns 30 days ahead if key expiry is still on.)"
  ask_yes "Both done?" y || { warn "do them, then run lunchbox handover again"; return 1; }
}

# --- panel -------------------------------------------------------------------------------------------

handover_panel() {
  local pw
  say_block "The support panel shows how the box is doing, and turns support access off and on. The family
chooses its password (at least 10 characters; it isn't shown)."
  pw=$(read_new_password "Support panel password") || { warn "no password"; return 1; }
  family_password_ok "$pw" || { warn "at least 10 characters, please"; return 1; }
  panel_set_password <<<"$pw" || return 1
  log "the support panel's password is set"
}

# --- backup ------------------------------------------------------------------------------------------

handover_backup() { # [backup setup options…]
  if backup_configured; then log "the off-site backup is already set up"; return 0; fi
  say_block "The off-site backup goes into the family's own Backblaze B2 account, encrypted with two
passwords only they keep (on the sheet). Have their Backblaze sign-in ready."
  cmd_backup_setup "$@"
}

# --- the sheet ---------------------------------------------------------------------------------------

# handover_sheet: what the family keeps. Printed, and kept on the box (it holds no passwords) so
# `lunchbox handover --step sheet` prints it again.
handover_sheet() {
  local d n e sheet
  config_load >/dev/null 2>&1 || true
  install_domain 2>/dev/null
  d=$LB_DOMAIN
  sheet=$(
    printf '%s Family Cloud: handover sheet (%s)\n\n' "${FAMILY_NAME:-Your}" "$(date -d "$(now_iso)" '+%-d %B %Y')"
    echo "YOUR APPS (from any phone or computer signed in to the family's Tailscale)"
    printf '  Start page                           https://%s:8000\n' "$d"
    printf '  Photos (Immich)                      https://%s:8443\n' "$d"
    printf '  Files, calendars, contacts           https://%s\n' "$d"
    for e in $(extras_enabled); do
      case $e in
        navidrome) printf '  Music (Navidrome)                    https://%s:%s\n' "$d" "${NAVIDROME_SERVE%%:*}" ;;
        jellyfin)  printf '  Films (Jellyfin)                     https://%s:%s\n' "$d" "${JELLYFIN_SERVE%%:*}"
                   printf '    TVs at home                        %s\n' "$(jellyfin_lan_url)" ;;
      esac
    done
    printf '  Support panel                        https://%s:%s\n\n' "$d" "${PANEL_SERVE%%:*}"
    echo "FAMILY MEMBERS (Photos: sign in with the email; everything else: the username)"
    n=$(family_json | jq -r '.members[] | select(.removed == null) | "  \(.name): Photos \(.email), other apps \(.username)"')
    printf '%s\n\n' "${n:-  (none yet: the support panel adds them)}"
    echo "SETTING UP A PHONE"
    echo "  1. Install Tailscale and sign in with the family's account."
    printf '  2. Immich app: server https://%s:8443, sign in with your email.\n' "$d"
    printf '  3. Nextcloud app: server https://%s, your username.\n' "$d"
    printf '  4. Calendars and contacts: DAVx5 on Android, or on an iPhone Settings → Calendar/Contacts →\n'
    printf '     Accounts → Other → CalDAV and CardDAV, server %s, your username.\n\n' "$d"
    echo "SUPPORT"
    echo "  The support panel shows how the box is doing, and turns support access off and on. With it"
    echo "  off, nobody else can log in to the box. Updates and backups carry on either way. Leaving"
    echo "  support for good is in the panel too: the box carries on as your own."
    echo
    echo "WHAT THE BOX REPORTS, ONCE A DAY"
    echo "  Whether it's working: app versions and health, when the last backup and update ran, free disk"
    echo "  space, pending security updates, and whether support is on. Nothing about your photos, files,"
    echo "  calendars or contacts, and no names."
    echo
    echo "PRIVACY, PLAINLY"
    echo "  While support is on, support can log in to the box, and as its administrator could in principle"
    echo "  read anything on it. The app admin accounts have passwords nobody keeps, and nobody in the family"
    echo "  is an admin. Turn support off in the panel whenever you like. Updates are signed, and the code"
    echo "  and every release are public."
    echo
    echo "BACKUP"
    echo "  Every night, encrypted, to your own Backblaze B2 account. The bucket, key and two backup"
    echo "  passwords were printed when the backup was set up: keep them with this sheet, somewhere safe"
    echo "  away from the box. Without both passwords nobody can read the backup, support included."
  )
  ensure_dir "$LUNCHBOX_ETC" 0755
  write_atomic "$LUNCHBOX_ETC/handover-sheet.txt" 0600 <<<"$sheet"
  printf '\n%s\n\n' "$sheet"
}

# handover_run [--step <name>] [backup setup options…]: every step not done yet, or the one named.
handover_run() {
  local only='' s backup_args=()
  while (( $# )); do
    case $1 in
      --step) only=$2; shift 2 ;;
      *) backup_args+=("$1"); shift ;;
    esac
  done
  [[ -z $only || " ${HANDOVER_STEPS[*]} " == *" $only "* ]] || { warn "steps: ${HANDOVER_STEPS[*]}"; return 1; }
  for s in "${HANDOVER_STEPS[@]}"; do
    if [[ -n $only ]]; then [[ $s == "$only" ]] || continue
    elif handover_done "$s"; then log "handover: $s done already"; continue; fi
    log "handover: $s"
    if [[ $s == backup ]]; then handover_backup "${backup_args[@]}" || return 1
    else "handover_$s" || return 1; fi
    handover_mark "$s"
  done
  [[ -n $only ]] || log "handover: done. Keep the sheet and the backup passwords together, away from the box."
}
