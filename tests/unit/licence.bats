#!/usr/bin/env bats
# Paid updates (DESIGN.md §4): the box sends its licence key only to the gate, and a gate that says "no
# licence" or "ended" pauses updates without failing. A stand-in gate runs on a spare port.

load helpers
bats_require_minimum_version 1.5.0

setup_file() { make_test_keys; }

setup() {
  setup_box
  source "$REPO/lib/manifest.sh"
  manifest '.channel = "stable"'
  SEEN=$BATS_TEST_TMPDIR/seen
  # The stand-in gate: GOOD… renews yearly, ISSUED… is one of there-ish's own (no renewal), ENDED… has
  # ended; anything else is unknown. It records the Authorization header of every request.
  cat > "$BATS_TEST_TMPDIR/gate.py" <<'EOF'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
manifest, seen = sys.argv[1], sys.argv[2]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        with open(seen, "a") as f: f.write(f"{self.path} {auth or '-'}\n")
        key = auth[len("Bearer "):] if auth.startswith("Bearer ") else ""
        if key.startswith("GOOD"): code, hdrs = 200, [("X-Lunchbox-Licence-Expires", "2027-06-30T00:00:00Z"), ("X-Lunchbox-Licence-Renews", "yes")]
        elif key.startswith("ISSUED"): code, hdrs = 200, [("X-Lunchbox-Licence-Expires", "2027-02-20T00:00:00Z"), ("X-Lunchbox-Licence-Renews", "no")]
        elif key.startswith("ENDED"): code, hdrs = 402, [("X-Lunchbox-Licence-Expires", "2027-01-10T00:00:00Z")]
        else: code, hdrs = 401, []
        body = b'{"error": "licence"}'
        if code == 200:
            with open(manifest + (".minisig" if self.path.endswith(".minisig") else ""), "rb") as f: body = f.read()
        self.send_response(code)
        for k, v in hdrs: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
s = HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
  python3 -I "$BATS_TEST_TMPDIR/gate.py" "$M" "$SEEN" > "$BATS_TEST_TMPDIR/port" 2>/dev/null 3>&- &
  GATE_PID=$!
  local i
  for i in $(seq 50); do [[ -s $BATS_TEST_TMPDIR/port ]] && break; sleep 0.1; done
  PORT=$(cat "$BATS_TEST_TMPDIR/port")
  export LICENCE_GATE=http://127.0.0.1:$PORT/ LUNCHBOX_FETCH_PROTO==http
  BASE=${LICENCE_GATE}channels
  export TMPDIR=$BATS_TEST_TMPDIR/tmp
  mkdir -p "$TMPDIR"
}

teardown() { kill "$GATE_PID" 2>/dev/null || true; }

key() { printf '%s' "$1" | secret_set licence-key; }
state() { jq -r ".$1" "$LUNCHBOX_VAR/licence.json"; }

@test "no key: the fetch stops with licence 'none', no warning, and nothing left behind" {
  run --separate-stderr manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json"
  [[ $status -ne 0 && -z $stderr ]]
  manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json" || true
  [[ $MANIFEST_FETCH_LICENCE == none && $(state state) == none ]]
  [[ ! -e $BATS_TEST_TMPDIR/f.json && -z $(ls -A "$TMPDIR") ]]
  grep -qx "/channels/stable.json -" "$SEEN"
}

@test "a current key: the manifest and signature come down, and the expiry is recorded" {
  key GOOD-1234-5678-9ABC
  manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json"
  cmp "$M" "$BATS_TEST_TMPDIR/f.json"
  cmp "$M.minisig" "$BATS_TEST_TMPDIR/f.json.minisig"
  [[ $(state state) == active && $(state expires) == 2027-06-30T00:00:00Z && $(state renews) == true ]]
  grep -qx "/channels/stable.json Bearer GOOD-1234-5678-9ABC" "$SEEN"
  [[ -z $(ls -A "$TMPDIR") ]]   # the header file holding the key is gone
}

@test "an ended key and an unknown one: paused, each with its own state" {
  key ENDED-1234-5678-9ABC
  refute manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json"
  [[ $MANIFEST_FETCH_LICENCE == ended && $(state expires) == 2027-01-10T00:00:00Z ]]
  key WHO-KNOWS-1234-5678
  refute manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json"
  [[ $MANIFEST_FETCH_LICENCE == invalid ]]
}

@test "the key goes only to the gate, never to another address" {
  key GOOD-1234-5678-9ABC
  LICENCE_GATE=https://updates.example.invalid/ manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json" || true
  grep -qx "/channels/stable.json -" "$SEEN"
  refute grep -q Bearer "$SEEN"
}

@test "an outage isn't a licence state: a plain fetch failure, with a warning" {
  kill "$GATE_PID"; wait "$GATE_PID" 2>/dev/null || true
  key GOOD-1234-5678-9ABC
  run --separate-stderr manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json"
  [[ $status -ne 0 && $stderr == *"could not fetch"* ]]
  [[ ! -e $LUNCHBOX_VAR/licence.json ]]
}

@test "what people are told, for each state" {
  [[ $(licence_describe "$BASE") == "updates: no licence key (lunchbox licence set)" ]]
  [[ -z $(licence_describe https://raw.githubusercontent.com/there-ish/lunchbox/main/channels) ]]
  licence_record active; jq '.expires = "2027-06-30T00:00:00Z" | .renews = true' "$LUNCHBOX_VAR/licence.json" > "$TMPDIR/l"
  mv "$TMPDIR/l" "$LUNCHBOX_VAR/licence.json"
  [[ $(licence_describe "$BASE") == "updates: active, renews 2027-06-30" ]]
  jq '.expires = null | .renews = false' "$LUNCHBOX_VAR/licence.json" > "$TMPDIR/l"
  mv "$TMPDIR/l" "$LUNCHBOX_VAR/licence.json"
  [[ $(licence_describe "$BASE") == "updates: active, won't renew" ]]
  licence_record ended
  [[ $(licence_describe "$BASE") == "updates: paused, the licence ended (renew it, then lunchbox licence set)" ]]
}

@test "the heartbeat warns 30 days before a key that doesn't renew itself ends, and not for one that does" {
  key ISSUED-1234-5678-9ABC
  manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json"
  [[ $(licence_problem "$BASE") == "updates: the licence ends 2027-02-20; renew it" ]]
  key GOOD-1234-5678-9ABC
  manifest_fetch "$BASE/stable.json" "$BATS_TEST_TMPDIR/f.json"
  [[ -z $(licence_problem "$BASE") ]]
}

@test "the heartbeat: paused updates are reported once, without 'no successful check'" {
  source "$REPO/lib/heartbeat.sh"
  mkdir -p "$LUNCHBOX_STATE" "$LUNCHBOX_ROOT/data"
  echo conf > "$LUNCHBOX_ETC/rclone.conf"
  echo '{"result":"ok","last_ok":"2027-02-01T01:30:00Z"}' > "$LUNCHBOX_VAR/last-backup.json"
  echo '{"result":"licence-ended","serial":null,"detail":"","time":"2027-02-01T02:40:00Z"}' > "$LUNCHBOX_VAR/last-update.json"
  licence_record ended
  MANIFEST_URL=$BASE TAILSCALE=off
  run heartbeat_problems 0
  [[ $output == "updates: paused, the licence ended (renew it, then lunchbox licence set)" ]]
  [[ $(heartbeat_body "$output" | jq -r .licence.state) == ended ]]
}

@test "lunchbox licence set: saved root-only, checked at once; remove deletes it" {
  printf 'CHANNEL=stable\nMANIFEST_URL=%s\n' "$BASE" > "$LUNCHBOX_ETC/box.env"
  run "$REPO/bin/lunchbox" licence set GOOD-1234-5678-9ABC
  [[ $status -eq 0 && $output == *"updates: active, renews 2027-06-30"* ]]
  [[ $(stat -c %a "$LUNCHBOX_ETC/secrets/licence-key") == 600 ]]
  run "$REPO/bin/lunchbox" licence
  [[ $output == "updates: active, renews 2027-06-30" ]]
  run "$REPO/bin/lunchbox" licence set ENDED-1234-5678-9ABC
  [[ $status -ne 0 && $output == *"paused, the licence ended 2027-01-10"* ]]
  echo ' not a key! ' | { run "$REPO/bin/lunchbox" licence set; [[ $status -ne 0 ]]; }
  run "$REPO/bin/lunchbox" licence remove
  [[ ! -e $LUNCHBOX_ETC/secrets/licence-key && ! -e $LUNCHBOX_VAR/licence.json ]]
}

@test "lunchbox licence set reads the key from stdin, so it's never on a command line" {
  printf 'CHANNEL=stable\nMANIFEST_URL=%s\n' "$BASE" > "$LUNCHBOX_ETC/box.env"
  echo 'GOOD-1234-5678-9ABC' | "$REPO/bin/lunchbox" licence set
  [[ $(cat "$LUNCHBOX_ETC/secrets/licence-key") == GOOD-1234-5678-9ABC ]]
}

@test "a box whose updates don't come from the gate: no licence needed, a key is kept for later" {
  printf 'CHANNEL=canary\n' > "$LUNCHBOX_ETC/box.env"
  run "$REPO/bin/lunchbox" licence set GOOD-1234-5678-9ABC
  [[ $status -eq 0 && $output == *"needs no licence; the key is kept for later"* ]]
  [[ ! -s $SEEN ]]
}

@test "lunchbox update without a licence: paused, recorded, and not a failure" {
  printf 'CHANNEL=stable\nMANIFEST_URL=%s\n' "$BASE" > "$LUNCHBOX_ETC/box.env"
  run "$REPO/bin/lunchbox" update
  [[ $status -eq 0 ]]
  [[ $(jq -r .result "$LUNCHBOX_VAR/last-update.json") == licence-none ]]
}
