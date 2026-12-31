#!/usr/bin/env bats
# The box as a Tailscale exit node (DESIGN.md §12), against a stand-in tailscale that keeps its
# settings in a file.

load helpers

setup() {
  setup_box
  export LUNCHBOX_SYSCTL_DIR=$BATS_TEST_TMPDIR/sysctl.d TS=$BATS_TEST_TMPDIR/ts
  mkdir -p "$BATS_TEST_TMPDIR/stubs" "$TS"
  echo false > "$TS/advertised"; echo false > "$TS/approved"
  cat > "$BATS_TEST_TMPDIR/stubs/tailscale" <<'STUB'
#!/bin/bash
echo "tailscale $*" >> "$TS/calls"
case "$1 $2" in
  "status --json")
    routes='[]'; [[ $(cat "$TS/approved") == true ]] && routes='["100.64.0.1/32","0.0.0.0/0","::/0"]'
    echo "{\"BackendState\":\"Running\",\"Self\":{\"AllowedIPs\":$routes}}" ;;
  "debug prefs")
    routes='[]'; [[ $(cat "$TS/advertised") == true ]] && routes='["0.0.0.0/0","::/0"]'
    echo "{\"AdvertiseRoutes\":$routes}" ;;
  "set --advertise-exit-node=true") echo true > "$TS/advertised" ;;
  "set --advertise-exit-node=false") echo false > "$TS/advertised" ;;
esac
STUB
  printf '#!/bin/bash\necho "sysctl $*" >> "%s/calls"\n' "$TS" > "$BATS_TEST_TMPDIR/stubs/sysctl"
  chmod +x "$BATS_TEST_TMPDIR/stubs"/*
  PATH=$BATS_TEST_TMPDIR/stubs:$PATH
  source "$REPO/lib/config.sh"
  source "$REPO/lib/tailscale.sh"
}

@test "off by default: nothing written, nothing advertised" {
  config_load
  [[ $EXIT_NODE == off ]]
  ts_exit_node
  [[ ! -e $LUNCHBOX_SYSCTL_DIR/60-lunchbox-exit-node.conf ]]
  refute grep -q 'tailscale set' "$TS/calls"
  [[ $(ts_exit_node_state) == off ]]
}

@test "box.env takes on or off only" {
  echo EXIT_NODE=maybe > "$LUNCHBOX_ETC/box.env"
  refute config_load
}

@test "on: forwarding on, keeps the home IPv6 address, advertised, waits for approval, then ready" {
  EXIT_NODE=on
  ts_exit_node
  f=$LUNCHBOX_SYSCTL_DIR/60-lunchbox-exit-node.conf
  grep -qx 'net.ipv4.ip_forward = 1' "$f"
  grep -qx 'net.ipv6.conf.all.forwarding = 1' "$f"
  grep -qx 'net.ipv6.conf.all.accept_ra = 2' "$f"
  grep -q "sysctl -q -p $f" "$TS/calls"
  [[ $(ts_exit_node_state) == waiting ]]
  ts_exit_node_describe | grep -q 'waiting for approval'
  echo true > "$TS/approved"
  [[ $(ts_exit_node_state) == ready ]]
  # Running it again changes nothing.
  : > "$TS/calls"
  LUNCHBOX_CHANGES=0
  ts_exit_node
  (( LUNCHBOX_CHANGES == 0 ))
  refute grep -q 'tailscale set\|sysctl' "$TS/calls"
}

@test "off again: the file goes, IPv6 forwarding off, IPv4 left for Docker, no longer advertised" {
  EXIT_NODE=on; ts_exit_node
  EXIT_NODE=off; ts_exit_node
  [[ ! -e $LUNCHBOX_SYSCTL_DIR/60-lunchbox-exit-node.conf ]]
  grep -q 'sysctl -q -w net.ipv6.conf.all.forwarding=0' "$TS/calls"
  refute grep -q 'ip_forward=0' "$TS/calls"
  grep -q 'tailscale set --advertise-exit-node=false' "$TS/calls"
  [[ $(ts_exit_node_state) == off ]]
}
