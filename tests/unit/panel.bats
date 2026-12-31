#!/usr/bin/env bats
# The support panel (DESIGN.md §7): panel/panel.py run for real on a spare port, with a stand-in
# `lunchbox` that records how it was called, driven with curl.

load helpers

setup() {
  setup_box
  source "$REPO/lib/panel.sh"
  CALLS=$BATS_TEST_TMPDIR/calls
  FAKE=$BATS_TEST_TMPDIR/lunchbox
  # The stand-in: records its arguments and stdin, answers like the real one.
  cat > "$FAKE" <<EOF
#!/bin/bash
echo "ARGS \$*" >> "$CALLS"
[[ -t 0 ]] || { in=\$(cat); [[ -z \$in ]] || echo "STDIN \$in" >> "$CALLS"; }
case "\$1 \${2:-}" in
  "health ") printf 'immich ok\nnextcloud ok\n' ;;
  "support status") echo "support: \$(cat "$BATS_TEST_TMPDIR/state" 2>/dev/null || echo on)" ;;
  "support on"|"support off") echo "\$2" > "$BATS_TEST_TMPDIR/state"; echo "2027-02-01T03:00:00Z lunchbox: support is \$2" >&2 ;;
  "family list") printf 'ana\tAna Test\tana@example.invalid\tadded 2027-02-01\n' ;;
  "family add") [[ " \$* " == *" --later "* ]] && echo "One-off password for \$5: Abc123Def456" ;;
  "licence status") echo "\$(cat "$BATS_TEST_TMPDIR/licence" 2>/dev/null || echo 'updates: from https://example.invalid, which needs no licence')" ;;
  "licence set") echo "updates: active, renews 2027-06-30" ;;
  "exit-node status") echo "exit node: \$(cat "$BATS_TEST_TMPDIR/exit" 2>/dev/null || echo off)" ;;
  "exit-node on") echo "on, waiting for approval in the Tailscale console" > "$BATS_TEST_TMPDIR/exit" ;;
  "exit-node off") echo off > "$BATS_TEST_TMPDIR/exit" ;;
  "owner-key list") [[ -s "$BATS_TEST_TMPDIR/ownerkeys" ]] && printf '1\tssh-ed25519\tmatt@phone\tSHA256:abc\n' ;;
  "owner-key add") echo yes > "$BATS_TEST_TMPDIR/ownerkeys"; echo "owner key added" ;;
esac
exit 0
EOF
  chmod +x "$FAKE"
  echo 'panel-test-pw-1' | panel_set_password
  PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  PANEL_PORT=$PORT LUNCHBOX_BIN=$FAKE python3 -I "$REPO/panel/panel.py" &
  PANEL_PID=$!
  local i
  for i in $(seq 50); do curl -fs -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done
  URL=http://127.0.0.1:$PORT
  JAR=$BATS_TEST_TMPDIR/jar
}

teardown() { kill "$PANEL_PID" 2>/dev/null || true; }

sign_in() { # [password]
  curl -s -o /dev/null -w '%{http_code}' -c "$JAR" -d "password=${1:-panel-test-pw-1}" "$URL/login"
}
csrf() { curl -s -b "$JAR" "$URL/" | sed -nE 's/.*name="csrf" value="([^"]+)".*/\1/p' | head -1; }
post() { # <path> <field=value…>: as the signed-in family, with the form's token
  local path=$1 f args=()
  shift
  for f; do args+=(--data-urlencode "$f"); done
  curl -s -o /dev/null -w '%{http_code}' -b "$JAR" --data-urlencode "csrf=$(csrf)" "${args[@]}" "$URL$path"
}

@test "the password: stored as a PBKDF2 hash, root only; checked; short ones refused" {
  grep -q '^pbkdf2_sha256\$600000\$' "$(panel_password_file)"
  refute grep -q panel-test-pw-1 "$(panel_password_file)"
  [[ $(stat -c %a "$(panel_password_file)") == 600 ]]
  echo panel-test-pw-1 | panel_check_password
  refute panel_check_password <<<"wrong-password"
  refute panel_set_password <<<"short"
}

@test "signed out: only the sign-in page, nothing about the box" {
  run curl -s "$URL/"
  [[ $output == *'name="password"'* && $output != *immich* ]]
  [[ ! -s $CALLS ]]
}

@test "a wrong password is refused; five in a row lock sign-in for a minute" {
  [[ $(sign_in wrong-password) == 401 ]]
  local i
  for i in 2 3 4 5; do sign_in wrong-password >/dev/null; done
  [[ $(sign_in) == 429 ]]
}

@test "signed in: the apps, support's state and the family" {
  [[ $(sign_in) == 303 ]]
  run curl -s -b "$JAR" "$URL/"
  [[ $output == *"Everything is working"* && $output == *"Support access is on"* && $output == *"ana@example.invalid"* ]]
  # Security headers on every page.
  curl -s -D - -o /dev/null -b "$JAR" "$URL/" | grep -qi '^x-frame-options: deny'
  curl -s -D - -o /dev/null -b "$JAR" "$URL/" | grep -qi "^content-security-policy: default-src 'none'"
}

@test "a change without the form's token is refused, and nothing runs" {
  sign_in >/dev/null
  [[ $(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -d to=off "$URL/support") == 400 ]]
  [[ $(curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -d "to=off&csrf=forged" "$URL/support") == 400 ]]
  refute grep -q 'support off' "$CALLS"
}

@test "support off and on run lunchbox support, marked as the panel's" {
  sign_in >/dev/null
  [[ $(post /support to=off) == 303 ]]
  grep -qx 'ARGS support off --by panel' "$CALLS"
  curl -s -b "$JAR" "$URL/" | grep -q "Support access is off"
  post /support to=on >/dev/null
  grep -qx 'ARGS support on --by panel' "$CALLS"
  post /support to=sideways >/dev/null
  [[ $(grep -c '^ARGS support o' "$CALLS") == 2 ]]
}

@test "adding someone: the password goes on stdin, never as an argument" {
  sign_in >/dev/null
  post /family/add name="Bob Test" email=bob@example.invalid username=bob password=bob-secret-pw-1 password2=bob-secret-pw-1 >/dev/null
  grep -qx 'ARGS family add bob --name Bob Test --email bob@example.invalid' "$CALLS"
  grep -qx 'STDIN bob-secret-pw-1' "$CALLS"
  refute grep -q '^ARGS.*bob-secret' "$CALLS"
}

@test "adding someone: mismatched or short passwords refused; --later shows the one-off password once" {
  sign_in >/dev/null
  post /family/add name=Bob email=bob@example.invalid username=bob password=bob-secret-pw-1 password2=other-pw-123 >/dev/null
  post /family/add name=Bob email=bob@example.invalid username=bob password=short password2=short >/dev/null
  refute grep -q 'family add' "$CALLS"
  post /family/add name=Bob email=bob@example.invalid username=bob later=1 >/dev/null
  grep -qx 'ARGS family add bob --name Bob --email bob@example.invalid --later' "$CALLS"
  curl -s -b "$JAR" "$URL/" | grep -q 'Abc123Def456'
  refute bash -c "curl -s -b '$JAR' '$URL/' | grep -q Abc123Def456"
}

@test "removing someone" {
  sign_in >/dev/null
  post /family/remove username=ana >/dev/null
  grep -qx 'ARGS family remove ana' "$CALLS"
}

@test "leaving support needs release typed, and a choice for updates and the report" {
  sign_in >/dev/null
  post /release confirm=yes updates=keep report=off >/dev/null
  post /release confirm=release updates=keep report=url url=http://example.invalid >/dev/null
  post /release confirm=release updates=maybe report=off >/dev/null
  refute grep -q 'ARGS release' "$CALLS"
  post /release confirm=release updates=stop report=url url=https://example.invalid/ping >/dev/null
  grep -qx 'ARGS release --report https://example.invalid/ping --updates stop --yes --by panel' "$CALLS"
}

@test "signing out ends the session" {
  sign_in >/dev/null
  post /logout >/dev/null
  run curl -s -b "$JAR" "$URL/"
  [[ $output == *'name="password"'* ]]
}

@test "paid updates: the licence and a key form only for boxes on the gate; the key goes on stdin" {
  sign_in >/dev/null
  refute grep -q 'action="/licence"' <(curl -s -b "$JAR" "$URL/")
  echo 'updates: paused, no licence key (lunchbox licence set)' > "$BATS_TEST_TMPDIR/licence"
  page=$(curl -s -b "$JAR" "$URL/")
  [[ $page == *"paused, no licence key"* && $page == *'action="/licence"'* ]]
  [[ $(post /licence "key=not a key!") == 303 ]]
  refute grep -q "ARGS licence set" "$CALLS"
  [[ $(post /licence "key= GOOD-1234-5678-9ABC ") == 303 ]]
  grep -qx "ARGS licence set" "$CALLS"
  grep -qx "STDIN GOOD-1234-5678-9ABC" "$CALLS"
}

@test "exit node: off with an explanation; on runs lunchbox exit-node and shows the approval step" {
  sign_in >/dev/null
  curl -s -b "$JAR" "$URL/" | grep -q "Private connection when you're away"
  [[ $(post /exitnode to=on) == 303 ]]
  grep -qx 'ARGS exit-node on' "$CALLS"
  curl -s -b "$JAR" "$URL/" | grep -q 'Use as exit node'
  [[ $(post /exitnode to=sideways) == 303 ]]
  refute grep -q 'exit-node sideways' "$CALLS"
  post /exitnode to=off >/dev/null
  grep -qx 'ARGS exit-node off' "$CALLS"
}

@test "owner keys: the key goes on stdin; anything that isn't a public key never reaches lunchbox" {
  sign_in >/dev/null
  curl -s -b "$JAR" "$URL/" | grep -q 'Your own SSH keys'
  post /ownerkey/add 'key=-----BEGIN OPENSSH PRIVATE KEY-----' >/dev/null
  refute grep -q 'owner-key add' "$CALLS"
  post /ownerkey/add 'key=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwner matt@phone' >/dev/null
  grep -qx 'ARGS owner-key add' "$CALLS"
  grep -qx 'STDIN ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwner matt@phone' "$CALLS"
  curl -s -b "$JAR" "$URL/" | grep -q 'matt@phone'
  post /ownerkey/remove 'n=1; rm -rf /' >/dev/null
  refute grep -q 'owner-key remove' "$CALLS"
  post /ownerkey/remove n=1 >/dev/null
  grep -qx 'ARGS owner-key remove 1' "$CALLS"
}

@test "backup: names skipped for being too long are shown, and only when there are some" {
  sign_in >/dev/null
  echo '{"result":"ok","last_ok":"2027-02-01T03:00:00Z","skipped_too_long":0}' > "$LUNCHBOX_VAR/last-backup.json"
  refute grep -q 'Not backed up' <(curl -s -b "$JAR" "$URL/")
  echo '{"result":"ok","last_ok":"2027-02-01T03:00:00Z","skipped_too_long":3}' > "$LUNCHBOX_VAR/last-backup.json"
  curl -s -b "$JAR" "$URL/" | grep -q '3 files or folders with names too long'
}
