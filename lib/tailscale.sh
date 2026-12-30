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
  tailscale up --reset --auth-key="file:$key" --hostname="$name" --accept-dns=false || return 1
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

# --- exit node (DESIGN.md §12) -----------------------------------------------------------------------
# With EXIT_NODE=on the family's phones and laptops can send everything through the box at home (guest
# Wi-Fi). Off by default. The owner still approves it in their Tailscale console.

: "${LUNCHBOX_SYSCTL_DIR:=/etc/sysctl.d}"
exit_node_sysctl_file() { echo "$LUNCHBOX_SYSCTL_DIR/60-lunchbox-exit-node.conf"; }

# Whether this box advertises itself as an exit node.
ts_exit_node_advertised() {
  tailscale debug prefs 2>/dev/null | jq -e '(.AdvertiseRoutes // []) | index("0.0.0.0/0")' >/dev/null
}

# ts_exit_node_state: off, waiting (advertised but not approved in the console yet), or ready.
ts_exit_node_state() {
  if ! ts_running || ! ts_exit_node_advertised; then echo off; return 0; fi
  if tailscale status --json 2>/dev/null | jq -e '(.Self.AllowedIPs // []) | index("0.0.0.0/0")' >/dev/null; then
    echo ready
  else
    echo waiting
  fi
}

# ts_exit_node: makes the box match EXIT_NODE. Forwarding is needed for traffic to pass through, and
# accept_ra=2 keeps the box's own home IPv6 address once it forwards. Turning it off leaves IPv4
# forwarding alone, because Docker needs it.
ts_exit_node() {
  local f
  f=$(exit_node_sysctl_file)
  ts_running || { [[ ${EXIT_NODE:-off} == off ]] || warn "not in a tailnet: the exit node waits until it is"; return 0; }
  if [[ ${EXIT_NODE:-off} == on ]]; then
    ensure_dir "$LUNCHBOX_SYSCTL_DIR" 0755
    local before=$LUNCHBOX_CHANGES
    ensure_file "$f" 0644 <<'CONF'
# Lunchbox: the box as a Tailscale exit node (lunchbox exit-node on|off).
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv6.conf.all.accept_ra = 2
CONF
    (( LUNCHBOX_CHANGES == before )) || sysctl -q -p "$f" >/dev/null || { warn "couldn't turn forwarding on"; return 1; }
    if ! ts_exit_node_advertised; then
      tailscale set --advertise-exit-node=true || { warn "tailscale wouldn't advertise the exit node"; return 1; }
      changed "the box offers itself as an exit node"
    fi
  else
    if [[ -f $f ]]; then
      rm -f "$f"
      sysctl -q -w net.ipv6.conf.all.forwarding=0 >/dev/null || true
      changed "removed $f"
    fi
    if ts_exit_node_advertised; then
      tailscale set --advertise-exit-node=false || { warn "tailscale wouldn't stop advertising the exit node"; return 1; }
      changed "the box no longer offers itself as an exit node"
    fi
  fi
}

# Plain words for the panel and lunchbox exit-node status.
ts_exit_node_describe() {
  case $(ts_exit_node_state) in
    ready) echo "exit node: on and ready" ;;
    waiting) echo "exit node: on, waiting for approval in the Tailscale console (Machines → $(hostname -s) → ⋯ → Edit route settings → Use as exit node)" ;;
    *) if [[ ${EXIT_NODE:-off} == on ]]; then echo "exit node: on, but not in a tailnet yet"; else echo "exit node: off"; fi ;;
  esac
}
