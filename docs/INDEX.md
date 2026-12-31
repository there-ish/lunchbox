# Docs index

Every markdown doc in the repo. Status: **current** (matches the code), **behind** (needs updating), **superseded** (replaced; kept for history) or **stale** (out of date, nothing replaces it).

| Path | Covers | Area | Status |
|---|---|---|---|
| `DESIGN.md` | The design: base OS and runtime (plain Debian on every box), hardware, isolation (own apps, isolated VMs), the home server move, spike findings, optional extras (as built), admin rule, install tooling, signed manifests and paid updates (the licence gate), update and rollback, report-back, remote access and the support switch, backup, repo layout, test plan, decisions and open questions | Design | current (build steps 1–8 of §11 done; step 9: canary live 23 Dec 2026, pilot next) |
| `README.md` | What Lunchbox is, its early status, what you need, a self-managed install on Debian 13, and running your own update channel | Project | current |
| `AGENTS.md` | Standing rules for coding agents: design first, no private values, VMs, committing and pushing, docs index, overview page | Project | current |
| `CLAUDE.md` | One line, `@AGENTS.md`, so Claude Code reads `AGENTS.md` | Project | current |
| `docs/move-home-server.md` | Step-by-step checklist for moving the home server (Proxmox, CT 100) onto Lunchbox: keys and manifest, checks, Clonezilla image, install, import, backup, and going back; also a route for a server with no screen or keyboard | Rollout | current |
| `gate/README.md` | The paid updates gate (Cloudflare Worker): what it does, its tests, and the steps to go live (login, setup, deploy, checking Gumroad's real answer, pointing boxes at it) | Paid updates | current (built, not yet deployed) |
| `docs/guest-wifi.md` | For owners: turning on the box as a Tailscale exit node in the panel, approving it, and using it on guest Wi-Fi | Owners | current |
| `docs/INDEX.md` | This map of every doc | Docs | current |
