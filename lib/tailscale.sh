# shellcheck shell=bash
# Lunchbox: Tailscale on the box (DESIGN.md §3, §7). Before handover the box joins the support tailnet
# with the install stick's tagged key; the apps are published over HTTPS with tailscale serve.

[[ -n ${_LUNCHBOX_TAILSCALE:-} ]] && return 0
_LUNCHBOX_TAILSCALE=1
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# HTTPS port on the tailnet -> the app's port on 127.0.0.1 (the guides' ports).
# 8001 is the support panel (lib/panel.sh).
TS_SERVE=(443:8080 8443:2283 9443:9980 8000:3000 8001:8101)

ts_running() { [[ $(tailscale status --json 2>/dev/null | jq -r '.BackendState') == Running ]]; }

# The box's name in its tailnet, such as box.tailnet-name.ts.net.
ts_dnsname() { tailscale status --json 2>/dev/null | jq -er '.Self.DNSName | rtrimstr(".") | select(. != "")'; }

# ts_join: joins with the key file if the box isn't in a tailnet yet. The key on the box is deleted
# once it has been used; the install stick keeps its own copy.
ts_join() {
  local key=${TS_AUTHKEY_FILE:-$LUNCHBOX_ETC/tailscale-authkey} name tags
  systemctl is-active -q tailscaled || systemctl enable -q --now tailscaled
  ts_running && return 0
  [[ -s $key ]] || { warn "not in a tailnet yet and no key at $key: join with 'tailscale up' later"; return 0; }
  name=${TS_HOSTNAME:-lunchbox-new-$(tr -dc 'A-Za-z0-9' < /sys/class/dmi/id/product_serial 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)}
  [[ $name != lunchbox-new- ]] || name=lunchbox-new-$(random_secret 6 | tr '[:upper:]' '[:lower:]')
  tailscale up --auth-key="file:$key" --hostname="$name" --accept-dns=false || return 1
  tags=$(tailscale status --json | jq -r '.Self.Tags // [] | join(",")')
  if [[ $tags != *tag:lunchbox* ]]; then
    warn "joined the tailnet but without tag:lunchbox: the key wasn't made with the tag. Logging out."
    tailscale logout
    return 1
  fi
  [[ $key == "$LUNCHBOX_ETC/tailscale-authkey" ]] && shred -u "$key"
  changed "joined the tailnet as $name"
}

# ts_serve [extra…]: publishes the apps, and the extras named (each sets <NAME>_SERVE), on the tailnet
# over HTTPS. Needs MagicDNS and HTTPS certificates on in the tailnet's settings.
ts_serve() {
  local before after map e v maps=("${TS_SERVE[@]}")
  ts_running || { warn "not in a tailnet: apps not published yet"; return 0; }
  for e; do v=${e^^}_SERVE; maps+=("${!v}"); done
  before=$(tailscale serve status --json 2>/dev/null)
  for map in "${maps[@]}"; do
    timeout 60 tailscale serve --bg --https="${map%%:*}" "http://127.0.0.1:${map#*:}" >/dev/null ||
      { warn "tailscale serve failed for port ${map%%:*}: are HTTPS certificates on in the tailnet?"; return 1; }
  done
  after=$(tailscale serve status --json 2>/dev/null)
  [[ $before == "$after" ]] || changed "published the apps with tailscale serve"
}

# ts_unserve <https port>: stops publishing a port (an extra that's turned off).
ts_unserve() {
  ts_running || return 0
  tailscale serve status --json 2>/dev/null | jq -e --arg p "$1" '.TCP[$p]' >/dev/null || return 0
  timeout 60 tailscale serve --https="$1" off >/dev/null && changed "stopped publishing port $1"
}
