#!/usr/bin/env python3
"""Lunchbox support panel (DESIGN.md §7). Python's standard library only.

Listens on 127.0.0.1 only; `tailscale serve` publishes it on the tailnet over HTTPS, as the apps are.
Shows how the box is doing, and lets the family turn support off and on, add and remove family members,
and leave support for good. Every change is made by running the `lunchbox` command, so the panel holds
no logic of its own about the box. The password is the family's (set at handover), checked against a
PBKDF2 hash; sessions live in memory only, so restarting the panel signs everyone out.
"""

import hashlib
import hmac
import html
import json
import os
import re
import secrets
import subprocess
import threading
import time
import urllib.parse
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PANEL_PORT", "8101"))
LUNCHBOX = os.environ.get("LUNCHBOX_BIN", "/usr/local/sbin/lunchbox")
ETC = os.environ.get("LUNCHBOX_ETC", "/etc/lunchbox")
VAR = os.environ.get("LUNCHBOX_VAR", "/var/lib/lunchbox")
SESSION_HOURS = 12
MAX_FAILURES, LOCKOUT_SECONDS = 5, 60
COOKIE = "lb_panel"

_lock = threading.Lock()
_sessions = {}  # token -> {"expires": t, "csrf": str, "flash": [(kind, text)]}
_failures = {"count": 0, "until": 0.0}


# --- the box -------------------------------------------------------------------------------------------

def run(args, stdin=None, timeout=900):
    """Runs lunchbox with these arguments. Returns (ok, output)."""
    try:
        p = subprocess.run([LUNCHBOX] + args, input=stdin, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, str(e)
    out = (p.stdout + p.stderr).strip()
    # Lunchbox's log lines start with a timestamp and "lunchbox:"; keep just the message.
    out = re.sub(r"^\S+Z lunchbox: ", "", out, flags=re.M)
    return p.returncode == 0, out


def read_json(name):
    try:
        with open(os.path.join(VAR, name)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def password_ok(given):
    try:
        with open(os.path.join(ETC, "panel-password")) as f:
            kind, n, salt, want = f.read().strip().split("$")
    except (OSError, ValueError):
        return False
    got = hashlib.pbkdf2_hmac("sha256", given.encode(), bytes.fromhex(salt), int(n)).hex()
    return kind == "pbkdf2_sha256" and hmac.compare_digest(got, want)


def password_set():
    return os.path.isfile(os.path.join(ETC, "panel-password"))


def support_state():
    ok, out = run(["support", "status"], timeout=30)
    m = re.match(r"support: (\w+)", out)
    return m.group(1) if m else "unknown"


def exit_node():
    """(state, words): state is off, waiting, ready or none (a box without Tailscale)."""
    ok, out = run(["exit-node", "status"], timeout=30)
    line = out.strip().splitlines()[-1] if out.strip() else ""
    if not ok or not line.startswith("exit node:"):
        return "none", ""
    words = line[len("exit node:"):].strip()
    state = "ready" if words.startswith("on and ready") else "waiting" if "waiting" in words else (
        "off" if words == "off" else "pending")
    return state, words


def owner_keys():
    ok, out = run(["owner-key", "list"], timeout=30)
    rows = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) == 4 and parts[0].isdigit():
            rows.append(dict(zip(("n", "type", "name", "fingerprint"), parts)))
    return rows


def family():
    ok, out = run(["family", "list"], timeout=30)
    rows = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) == 4:
            rows.append(dict(zip(("username", "name", "email", "status"), parts)))
    return rows


# --- pages ---------------------------------------------------------------------------------------------

STYLE = """
:root { --bg: #fafaf7; --fg: #1d1d1b; --muted: #6b6b66; --card: #ffffff; --line: #e2e1da;
        --ok: #1f7a3d; --bad: #b3261e; --accent: #2b5fab; }
@media (prefers-color-scheme: dark) {
  :root { --bg: #161615; --fg: #ecebe6; --muted: #a3a29b; --card: #20201e; --line: #3a3a36;
          --ok: #5cc27e; --bad: #f2867d; --accent: #8ab4f8; } }
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 16px/1.5 system-ui, sans-serif; }
main { max-width: 760px; margin: 0 auto; padding: 24px 16px 64px; }
h1 { font-size: 1.5rem; margin: 0 0 4px; } h2 { font-size: 1.1rem; margin: 0 0 12px; }
.sub { color: var(--muted); margin: 0 0 24px; }
section { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 16px; margin: 0 0 16px; }
table { width: 100%; border-collapse: collapse; } td, th { text-align: left; padding: 6px 4px; border-bottom: 1px solid var(--line); vertical-align: top; }
th { color: var(--muted); font-weight: 500; }
.ok { color: var(--ok); } .bad { color: var(--bad); } .muted { color: var(--muted); }
.flash { border-radius: 8px; padding: 12px; margin: 0 0 16px; border: 1px solid var(--line); white-space: pre-wrap; }
.flash.ok { border-color: var(--ok); } .flash.bad { border-color: var(--bad); }
label { display: block; margin: 8px 0 4px; }
input[type=text], input[type=email], input[type=password], input[type=url], select {
  width: 100%; padding: 8px; border: 1px solid var(--line); border-radius: 6px; background: var(--bg); color: var(--fg); font: inherit; }
button { font: inherit; padding: 8px 14px; border-radius: 6px; border: 1px solid var(--accent);
         background: var(--accent); color: #fff; cursor: pointer; margin-top: 12px; }
button.quiet { background: transparent; color: var(--accent); }
button.danger { background: var(--bad); border-color: var(--bad); }
details summary { cursor: pointer; color: var(--accent); }
.big { font-size: 1.25rem; font-weight: 600; }
"""


def page(title, body):
    return f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><title>{html.escape(title)}</title>
<style>{STYLE}</style></head><body><main>{body}</main></body></html>"""


def e(s):
    return html.escape(str(s if s is not None else ""))


def when(iso):
    return e(iso.replace("T", " ").replace("Z", " UTC")) if iso else "never"


def login_page(message=""):
    if not password_set():
        body = """<h1>Support panel</h1><section><p>This panel hasn't been set up yet: its password is chosen at
handover (<code>lunchbox handover</code>), or on a box of your own with <code>lunchbox panel-password</code>.</p></section>"""
        return page("Support panel", body)
    msg = f'<div class="flash bad">{e(message)}</div>' if message else ""
    body = f"""<h1>Support panel</h1><p class="sub">Your Family Cloud box</p>{msg}
<section><form method="post" action="/login"><label for="pw">Password</label>
<input type="password" id="pw" name="password" autocomplete="current-password" autofocus required>
<button type="submit">Sign in</button></form></section>"""
    return page("Support panel", body)


def home_page(sess):
    inst, upd, bak, ver = read_json("installed.json"), read_json("last-update.json"), read_json("last-backup.json"), read_json("last-verify.json")
    ok, health = run(["health"], timeout=120)
    state = support_state()
    csrf = e(sess["csrf"])
    flashes = "".join(f'<div class="flash {e(k)}">{e(t)}</div>' for k, t in sess.pop("flash", []))
    sess["flash"] = []

    rows = []
    for line in health.splitlines():
        parts = line.split()
        if len(parts) == 2:
            app, st = parts
            version = (inst.get("apps", {}).get(app) or {}).get("version", "")
            cls, word = ("ok", "working") if st == "ok" else ("bad", "not working")
            rows.append(f"<tr><td>{e(app)}</td><td>{e(version)}</td><td class='{cls}'>{word}</td></tr>")
    overall = '<span class="ok big">Everything is working</span>' if ok else '<span class="bad big">Something needs attention</span>'

    backup_line = when(bak.get("last_ok")) if bak.get("last_ok") else (
        "not set up yet" if bak.get("result") in (None, "not-configured") else "no good backup yet")
    restore = ver.get("result")
    restore_line = "" if not restore else (
        f"<tr><th>Restore test</th><td class='{'ok' if restore == 'ok' else 'bad'}'>{e(restore)} ({when(ver.get('time'))})</td></tr>")

    skipped = bak.get("skipped_too_long") or 0
    skipped_line = "" if not skipped else (
        f"<tr><th>Not backed up</th><td class='bad'>{skipped} file{'s' if skipped != 1 else ''} or folder"
        f"{'s' if skipped != 1 else ''} with names too long to store. "
        f"<span class='muted'>Support can list them (lunchbox backup status); shorter names fix it.</span></td></tr>")

    # Paid updates (DESIGN.md §4): only for boxes whose updates come from the licence gate.
    _, lic = run(["licence", "status"], timeout=30)
    lic = lic.strip().splitlines()[0] if lic.strip() else ""
    licence = ""
    if lic.startswith("updates:") and "needs no licence" not in lic:
        lic = lic[len("updates:"):].strip()
        good = lic.startswith("active")
        licence = f"""<tr><th>Updates</th><td class='{"ok" if good else "bad"}'>{e(lic)}</td></tr>"""
        licence_form = f"""<details><summary>{"Enter a new licence key" if good else "Enter your licence key"}</summary>
<p>Updates need a licence: a year of tested updates for AUD 30, from <a href="https://there-ish.com">there-ish.com</a>.
Without one the box keeps working as it is; it just doesn't get new versions.</p>
<form method="post" action="/licence"><input type="hidden" name="csrf" value="{csrf}">
<label for="key">Licence key</label><input type="text" id="key" name="key" required autocomplete="off" spellcheck="false" maxlength="80">
<button type="submit">Save and check</button></form></details>"""
    else:
        licence_form = ""

    if state == "on":
        support = f"""<p class="big ok">Support access is on</p>
<p>Support can log in to the box to look after it. Turn it off whenever you like; turning it back on lets them in again.</p>
<form method="post" action="/support"><input type="hidden" name="csrf" value="{csrf}"><input type="hidden" name="to" value="off">
<button type="submit">Turn support off</button></form>"""
    elif state == "off":
        support = f"""<p class="big">Support access is off</p>
<p>Nobody else can log in to the box. Updates, backups and the daily report carry on.</p>
<form method="post" action="/support"><input type="hidden" name="csrf" value="{csrf}"><input type="hidden" name="to" value="on">
<button type="submit">Turn support on</button></form>"""
    elif state == "released":
        support = "<p class='big'>You've left support</p><p>The box is yours alone. Signed updates carry on unless you stopped them.</p>"
    else:
        support = "<p>This box has no support access to turn on or off.</p>"
    support += ('<p class="muted">You can also cut support off at the network: in your Tailscale console, '
                '<a href="https://login.tailscale.com/admin/machines">Machines</a> → this box → Share, remove the share.</p>'
                if state in ("on", "off") else "")

    xstate, xwords = exit_node()
    if xstate == "none":
        exitnode = ""
    else:
        if xstate == "off":
            xbody = f"""<p class="big">Off</p>
<p>Turn this on to use the box as your own private connection when you're away: on guest Wi-Fi (caravan
parks, hotels, cafés), your phone or laptop sends everything through the box at home, so the Wi-Fi's owner
sees nothing but a connection to Tailscale.</p>
<form method="post" action="/exitnode"><input type="hidden" name="csrf" value="{csrf}"><input type="hidden" name="to" value="on">
<button type="submit">Turn on</button></form>"""
        else:
            cls = "ok" if xstate == "ready" else "bad"
            xbody = f"""<p class="big {cls}">{e(xwords[0].upper() + xwords[1:])}</p>"""
            if xstate == "waiting":
                xbody += """<p>One more step: in your <a href="https://login.tailscale.com/admin/machines">Tailscale console</a>,
open this box → ⋯ → Edit route settings, and tick <b>Use as exit node</b>.</p>"""
            xbody += f"""<p>Away from home: sign in to the guest Wi-Fi first, then in the Tailscale app choose this box as the
exit node. Turn it off again when you're home. It's as fast as your home internet's upload speed.</p>
<form method="post" action="/exitnode"><input type="hidden" name="csrf" value="{csrf}"><input type="hidden" name="to" value="off">
<button class="quiet" type="submit">Turn off</button></form>"""
        exitnode = f"<section><h2>Private connection when you're away</h2>{xbody}</section>"

    owner = ""
    if state in ("on", "off", "released"):
        krows = []
        for k in owner_keys():
            krows.append(f"""<tr><td>{e(k['name'])}<br><span class='muted'>{e(k['type'])} {e(k['fingerprint'])}</span></td><td>
<form method="post" action="/ownerkey/remove" style="margin:0"><input type="hidden" name="csrf" value="{csrf}">
<input type="hidden" name="n" value="{e(k['n'])}"><button class="quiet" type="submit" style="margin:0">Remove</button></form></td></tr>""")
        ktable = "<table>" + "".join(krows) + "</table>" if krows else "<p class='muted'>None. Most families never need one.</p>"
        owner = f"""<section><h2>Your own SSH keys</h2>
<p>For owners who look after the box themselves: these keys can log in to the box whether support access is on or off.</p>
{ktable}<details><summary>Add a key</summary>
<form method="post" action="/ownerkey/add"><input type="hidden" name="csrf" value="{csrf}">
<label for="sshkey">SSH public key (one line, starting ssh-ed25519 or similar)</label>
<input type="text" id="sshkey" name="key" required autocomplete="off" spellcheck="false" maxlength="4096">
<button type="submit">Add</button></form></details></section>"""

    fam_rows = []
    for m in family():
        removed = m["status"].startswith("removed")
        action = "" if removed else f"""<form method="post" action="/family/remove" style="margin:0">
<input type="hidden" name="csrf" value="{csrf}"><input type="hidden" name="username" value="{e(m['username'])}">
<button class="quiet" type="submit" style="margin:0">Remove</button></form>"""
        fam_rows.append(f"<tr><td>{e(m['name'])}</td><td>{e(m['email'])}<br><span class='muted'>{e(m['username'])}</span></td>"
                        f"<td class='muted'>{e(m['status'])}</td><td>{action}</td></tr>")
    fam_table = ("<table><tr><th>Name</th><th>Signs in as</th><th></th><th></th></tr>" + "".join(fam_rows) + "</table>"
                 if fam_rows else "<p class='muted'>Nobody yet.</p>")

    release = "" if state not in ("on", "off") else f"""<section><h2>Leave support for good</h2>
<details><summary>What this does</summary>
<p>Support's keys are removed from the box and support can't be turned on again. The box carries on as your own:
your apps, addresses, Tailscale and backup don't change. Afterwards, remove the share in your Tailscale console.</p>
<form method="post" action="/release"><input type="hidden" name="csrf" value="{csrf}">
<label for="updates">Signed updates</label><select id="updates" name="updates">
<option value="keep">Keep getting them (recommended: they need no access to the box)</option>
<option value="stop">Stop them; I'll look after updates myself</option></select>
<label for="report">The daily report</label><select id="report" name="report">
<option value="off">Stop sending it</option><option value="url">Send it to my own address (below)</option></select>
<label for="url">My own report address (https://…)</label><input type="url" id="url" name="url">
<label for="confirm">Type <b>release</b> to confirm</label><input type="text" id="confirm" name="confirm" autocomplete="off">
<button class="danger" type="submit">Leave support</button></form></details></section>"""

    body = f"""<h1>Support panel</h1><p class="sub">{overall}</p>{flashes}
<section><h2>The apps</h2><table><tr><th>App</th><th>Version</th><th></th></tr>{''.join(rows)}</table></section>
<section><h2>Backup and updates</h2><table>
<tr><th>Last good backup</th><td>{backup_line}</td></tr>{restore_line}{skipped_line}
<tr><th>Last update</th><td>{e(upd.get('result', 'none yet'))} ({when(upd.get('time'))})</td></tr>
<tr><th>Lunchbox</th><td>{e(inst.get('lunchbox', '?'))}, release {e(inst.get('serial', '?'))}</td></tr>{licence}</table>{licence_form}</section>
<section><h2>Support access</h2>{support}</section>
{exitnode}
<section><h2>Family members</h2>{fam_table}
<details><summary>Add someone</summary>
<form method="post" action="/family/add"><input type="hidden" name="csrf" value="{csrf}">
<label for="name">Their name</label><input type="text" id="name" name="name" required maxlength="64">
<label for="email">Their email (they sign in to Photos with it)</label><input type="email" id="email" name="email" required>
<label for="username">Their username for the other apps (a-z, 0-9)</label><input type="text" id="username" name="username" required pattern="[a-z][a-z0-9._-]{{0,31}}">
<label for="p1">Their password (at least 10 characters)</label><input type="password" id="p1" name="password" autocomplete="new-password" minlength="10">
<label for="p2">The same again</label><input type="password" id="p2" name="password2" autocomplete="new-password">
<label><input type="checkbox" name="later" value="1"> Or make a one-off password they change when they first sign in</label>
<button type="submit">Add</button></form></details>
<p class="muted">Removing someone stops them signing in. Their photos and files stay on the box.</p></section>
{owner}
{release}
<section><h2>What the box reports</h2><p>Once a day: app versions and whether they're working, when the last backup and
update ran, whether updates are paid up, free disk space, pending security updates, whether support is on,
whether the box is offered as an exit node, and how many SSH keys of your own it has (never the keys). Nothing about your photos, files,
calendars or contacts.</p></section>
<form method="post" action="/logout"><input type="hidden" name="csrf" value="{csrf}"><button class="quiet" type="submit">Sign out</button></form>"""
    return page("Support panel", body)


# --- the server ----------------------------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    server_version = "lunchbox-panel"
    sys_version = ""

    def log_message(self, fmt, *args):  # no request log: nothing worth keeping
        pass

    def session(self):
        c = cookies.SimpleCookie(self.headers.get("Cookie", ""))
        token = c[COOKIE].value if COOKIE in c else ""
        with _lock:
            s = _sessions.get(token)
            if s and s["expires"] > time.time():
                return token, s
            _sessions.pop(token, None)
        return None, None

    def send(self, code, body="", headers=()):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'")
        self.send_header("Referrer-Policy", "no-referrer")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def redirect(self, where="/", headers=()):
        self.send(303, "", [("Location", where)] + list(headers))

    def form(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 65536:
            return None
        return {k: v[0] for k, v in urllib.parse.parse_qs(self.rfile.read(n).decode(), keep_blank_values=True).items()}

    def do_GET(self):
        if self.path.split("?")[0] != "/":
            return self.send(404, page("Not found", "<p>Not found.</p>"))
        token, s = self.session()
        self.send(200, home_page(s) if s else login_page())

    def do_POST(self):
        path = self.path.split("?")[0]
        f = self.form()
        # Cross-site requests are stopped by the SameSite=Strict cookie and the per-session form token.
        if f is None:
            return self.send(400, page("Refused", "<p>Refused.</p>"))
        if path == "/login":
            return self.login(f)
        token, s = self.session()
        if not s:
            return self.redirect()
        if not hmac.compare_digest(f.get("csrf", ""), s["csrf"]):
            return self.send(400, page("Refused", "<p>That form had expired. <a href='/'>Back</a></p>"))
        handlers = {"/logout": self.logout, "/support": self.support, "/family/add": self.family_add,
                    "/family/remove": self.family_remove, "/release": self.release,
                    "/licence": self.licence, "/exitnode": self.exitnode,
                    "/ownerkey/add": self.ownerkey_add, "/ownerkey/remove": self.ownerkey_remove}
        if path not in handlers:
            return self.send(404, page("Not found", "<p>Not found.</p>"))
        handlers[path](token, s, f)

    def login(self, f):
        with _lock:
            locked = _failures["until"] > time.time()
        if locked:
            return self.send(429, login_page("Too many wrong passwords. Wait a minute and try again."))
        if not password_ok(f.get("password", "")):
            with _lock:
                _failures["count"] += 1
                if _failures["count"] >= MAX_FAILURES:
                    _failures.update(count=0, until=time.time() + LOCKOUT_SECONDS)
            return self.send(401, login_page("That's not the password."))
        token = secrets.token_urlsafe(32)
        with _lock:
            _failures["count"] = 0
            now = time.time()
            for t in [t for t, v in _sessions.items() if v["expires"] < now]:
                del _sessions[t]
            _sessions[token] = {"expires": now + SESSION_HOURS * 3600, "csrf": secrets.token_urlsafe(32), "flash": []}
        secure = "; Secure" if self.headers.get("X-Forwarded-Proto", "") == "https" else ""
        self.redirect("/", [("Set-Cookie", f"{COOKIE}={token}; HttpOnly; SameSite=Strict; Path=/; Max-Age={SESSION_HOURS * 3600}{secure}")])

    def logout(self, token, s, f):
        with _lock:
            _sessions.pop(token, None)
        self.redirect("/", [("Set-Cookie", f"{COOKIE}=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0")])

    def done(self, s, ok, text):
        s.setdefault("flash", []).append(("ok" if ok else "bad", text))
        self.redirect()

    def support(self, token, s, f):
        to = f.get("to")
        if to not in ("on", "off"):
            return self.done(s, False, "Refused.")
        ok, out = run(["support", to, "--by", "panel"], timeout=60)
        self.done(s, ok, out or f"Support is {to}.")

    def family_add(self, token, s, f):
        name, email, user = f.get("name", "").strip(), f.get("email", "").strip(), f.get("username", "").strip()
        later = f.get("later") == "1"
        if not later and f.get("password", "") != f.get("password2", ""):
            return self.done(s, False, "The two passwords didn't match.")
        if not later and len(f.get("password", "")) < 10:
            return self.done(s, False, "The password needs at least 10 characters.")
        args = ["family", "add", user, "--name", name, "--email", email] + (["--later"] if later else [])
        ok, out = run(args, stdin=None if later else f["password"] + "\n")
        self.done(s, ok, out or ("Added." if ok else "That didn't work."))

    def family_remove(self, token, s, f):
        ok, out = run(["family", "remove", f.get("username", "")])
        self.done(s, ok, out)

    def licence(self, token, s, f):
        key = "".join(f.get("key", "").split())
        if not re.fullmatch(r"[A-Za-z0-9-]{16,80}", key):
            return self.done(s, False, "That doesn't look like a licence key: letters, digits and dashes.")
        ok, out = run(["licence", "set"], stdin=key + "\n", timeout=120)
        out = "\n".join(l[len("updates:"):].strip().capitalize() if l.startswith("updates:") else l
                        for l in out.splitlines() if l != "licence key saved")
        self.done(s, ok, out or ("Saved." if ok else "That didn't work."))

    def exitnode(self, token, s, f):
        to = f.get("to")
        if to not in ("on", "off"):
            return self.done(s, False, "Refused.")
        ok, out = run(["exit-node", to], timeout=120)
        self.done(s, ok, out or f"Turned {to}.")

    def ownerkey_add(self, token, s, f):
        key = " ".join(f.get("key", "").split())
        if not re.fullmatch(r"(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com) [A-Za-z0-9+/=]+( [^\x00-\x1f]*)?", key):
            return self.done(s, False, "That isn't an SSH public key. It's one line starting ssh-ed25519, ssh-rsa or similar.")
        ok, out = run(["owner-key", "add"], stdin=key + "\n", timeout=30)
        self.done(s, ok, out or ("Added." if ok else "That didn't work."))

    def ownerkey_remove(self, token, s, f):
        n = f.get("n", "")
        if not n.isdigit():
            return self.done(s, False, "Refused.")
        ok, out = run(["owner-key", "remove", n], timeout=30)
        self.done(s, ok, out)

    def release(self, token, s, f):
        if f.get("confirm", "").strip() != "release":
            return self.done(s, False, "Not released: type release to confirm.")
        updates = f.get("updates") if f.get("updates") in ("keep", "stop") else None
        report = "off" if f.get("report") == "off" else f.get("url", "").strip()
        if not updates or not (report == "off" or report.startswith("https://")):
            return self.done(s, False, "Not released: choose what happens to updates, and give an https:// report address or stop the report.")
        ok, out = run(["release", "--report", report, "--updates", updates, "--yes", "--by", "panel"], timeout=120)
        self.done(s, ok, out)


def main():
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
