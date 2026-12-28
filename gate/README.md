# The paid updates gate

A Cloudflare Worker at `https://updates.there-ish.com/channels/` (DESIGN.md §4, "Paid updates"). It serves
the canary channel from this repo to anyone, and the pilot and stable channels only to boxes with a current
licence key: a Gumroad membership's key, or one there-ish issued itself (`tools/gate.sh issue`). It never
signs anything; boxes check every manifest's signature themselves.

- `worker.js`: the Worker. No dependencies.
- `test/`: its tests, with a stand-in KV store and a fake Gumroad: `node --test gate/test/`.
- `tools/gate.sh`: everything done from the laptop (setup, deploy, publish, issue, revoke). Account-specific
  values stay in `~/.config/lunchbox/`, never in the repo.

## Going live

1. **Log in once:** `npx wrangler@4 login` (opens the browser for the Cloudflare account that holds
   there-ish.com). Without a browser on the laptop (over SSH, say), use an API token instead: the
   "Edit Cloudflare Workers" template, cut down to Workers KV Storage, Scripts and Observability (edit),
   Account Settings and Workers Tail (read), Workers Routes on there-ish.com (edit), and User Details and
   Memberships (read); no DNS needed. Keep it in a 0600 file outside the repo and run the tools with
   `CLOUDFLARE_API_TOKEN="$(tr -d '[:space:]' < that-file)"`.
2. **Set up:** `tools/gate.sh setup` makes the KV namespace and stores the Gumroad product ID (from
   `~/.config/lunchbox/gumroad-product-id`) as a Worker secret.
3. **Deploy:** `tools/gate.sh deploy` runs the tests, then publishes the Worker with `updates.there-ish.com`
   as its custom domain.
4. **Check Gumroad's real answer** before anyone pays. Buy the membership yourself with a 100% discount
   code, then:
   ```sh
   curl -s https://api.gumroad.com/v2/licenses/verify -d product_id="$(cat ~/.config/lunchbox/gumroad-product-id)" \
     -d license_key=<the key> -d increment_uses_count=false | jq .
   ```
   Compare the `purchase` fields with `gumroadState()` in `worker.js` (refunded, disputed, dispute_won,
   `subscription_ended_at`, `subscription_failed_at`, `subscription_cancelled_at`), and fix the Worker if
   they differ. Then cancel the test membership and check again: the answer should show it cancelled.
   Done 28 Dec 2026: the names matched (Gumroad also sends `dispute_won`, now honoured; a 100%-forever
   code gives `price: 0`, `recurrence: yearly`). Cancelling sets `subscription_cancelled_at` to the end of the
   paid year, not the day of cancelling, and leaves `subscription_ended_at` empty: the gate uses it as the
   end date. Gumroad won't sell an unpublished product, so publish it
   for the minute of the test purchase, and use the discount's own link (there may be no code box).
5. **Try it end to end:** promote canary to pilot (`tools/promote.sh canary pilot`, then `tools/gate.sh
   publish pilot`), and fetch it with and without the test key:
   ```sh
   curl -si https://updates.there-ish.com/channels/pilot.json | head -1                       # 401
   curl -si -H "Authorization: Bearer <the key>" https://updates.there-ish.com/channels/pilot.json | head -5
   ```
6. **Point boxes at it:** change `MANIFEST_URL`'s default in `lib/config.sh` to
   `https://updates.there-ish.com/channels`, and have the next pilot and stable manifests carry
   `"manifest_url"` with the same address, so boxes move over.

## Keys there-ish issues itself

```sh
tools/gate.sh issue --days 365 --note "lb-0002, first year"   # prints the key once
tools/gate.sh revoke <key>                                     # ends any key now, Gumroad's too
```

The gate stores only a SHA-256 of each key, its expiry and the note.
