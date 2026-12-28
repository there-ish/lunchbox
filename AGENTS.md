# Lunchbox: notes for Claude

Scripts that turn a bare PC into a Family Cloud box (Nextcloud, Immich, Collabora, Homepage; Tailscale;
encrypted B2 backup) and keep it updated from signed manifests. The agreed design is in `DESIGN.md`;
read it before changing anything structural.

## How to work

- **Design first.** Don't start building until Matt has answered the open questions in `DESIGN.md` §12
  and said to go ahead.
- **Never put private values in the repo:** real addresses, emails, tailnet names, keys, `box.env` files
  or the minisign secret key. Use `<PLACEHOLDER>` style. The repo is going to be public.
- **VMs:** destroy every test VM and disk you start, pass or fail.

## Committing, pushing, merging

- **Check every commit for personal information before pushing: the repo is public.** Look at the list
  of staged files (`git status --short`) for anything you didn't mean to add, such as caches, tool folders
  (`.wrangler/`, `node_modules/`) or files outside your change, and read the staged diff (`git diff
  --cached`) for emails, names, home or tailnet addresses, account or namespace IDs, tokens and keys. If
  something is there, unstage it, add it to `.gitignore` if a tool made it, and tell Matt. If it was
  already pushed, tell Matt straight away: removing it means rewriting history, which needs his OK.
  (28 Dec 2026: `git add -A` pushed wrangler's cache, with Matt's email in it.)

- After committing, push once the code builds and the tests you ran pass (`shellcheck` and `bats` once
  they exist). Don't push a commit that doesn't build, has failing tests, or holds changes not yet run:
  say so instead.
- When work is on a branch and its tests all pass, merge it into `main` and push, without waiting. Hold
  off only for a genuine concern, and say what it is. Never force-push.

## Docs index

Keep `docs/INDEX.md` current. It lists every markdown doc in the repo: path, one line on what it covers,
area, and status (current / behind / superseded / stale). When work adds, replaces or retires a doc,
update that doc's line in the same commit; touch only the affected entries.

## Overview page

At the end of each build, overwrite this project's page at `~/dev/overview/pages/lunchbox.md` (create the
folders if missing). Keep it short: status, next steps, what's waiting on Matt, and a link to this repo's
`docs/INDEX.md`. Overwrite, don't append. `~/dev/overview` is a file-based Logseq graph, so write plain
Logseq-style markdown bullets. It is not a git repo; don't commit it.
