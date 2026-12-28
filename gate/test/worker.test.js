// The update gate (DESIGN.md §4, "Paid updates"), with a stand-in KV store and a fake Gumroad.
// Run: node --test gate/test/
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import worker, { licence, gumroadState, sha256, GRACE, CACHE_FRESH, CACHE_STALE_OK } from "../worker.js";

class KV {
  constructor() { this.m = new Map(); }
  async get(k, type) { const v = this.m.get(k); return v === undefined ? null : type === "json" ? JSON.parse(v) : v; }
  async put(k, v) { this.m.set(k, v); }
}

let env, gumroad, calls;
const realFetch = globalThis.fetch;
beforeEach(() => {
  env = { LUNCHBOX: new KV(), GUMROAD_PRODUCT_ID: "test-product", CANARY_BASE: "https://raw.example.invalid/channels" };
  env.LUNCHBOX.m.set("channel:stable.json", '{"channel":"stable","serial":9}');
  env.LUNCHBOX.m.set("channel:stable.json.minisig", "sig-stable");
  calls = [];
  // Gumroad: GOOD… is a live subscription; anything else is unknown. Set gumroad to change that.
  gumroad = (form) => form.get("license_key").startsWith("GOOD")
    ? { status: 200, body: { success: true, purchase: { refunded: false, subscription_ended_at: null } } }
    : { status: 404, body: { success: false, message: "That license does not exist for the provided product." } };
  globalThis.fetch = async (url, init = {}) => {
    calls.push({ url: String(url), init });
    if (String(url).startsWith("https://api.gumroad.com/")) {
      const r = gumroad(init.body);
      if (r === "down") throw new TypeError("network down");
      return new Response(JSON.stringify(r.body), { status: r.status });
    }
    if (String(url) === "https://raw.example.invalid/channels/canary.json") return new Response('{"channel":"canary"}');
    return new Response("nope", { status: 404 });
  };
});
process.on("exit", () => { globalThis.fetch = realFetch; });

const get = (path, key) => worker.fetch(
  new Request(`https://updates.there-ish.com${path}`, key ? { headers: { Authorization: `Bearer ${key}` } } : {}), env);
const req = (key) => new Request("https://updates.there-ish.com/channels/stable.json", { headers: { Authorization: `Bearer ${key}` } });

test("canary is passed through from the repo, with no key", async () => {
  const r = await get("/channels/canary.json");
  assert.equal(r.status, 200);
  assert.equal(await r.text(), '{"channel":"canary"}');
});

test("stable without a key: 401, and Gumroad isn't asked", async () => {
  const r = await get("/channels/stable.json");
  assert.equal(r.status, 401);
  assert.equal(calls.length, 0);
});

test("a live Gumroad subscription: the manifest and its signature, marked as renewing", async () => {
  const r = await get("/channels/stable.json", "GOOD-0000-1111-2222");
  assert.equal(r.status, 200);
  assert.equal(await r.text(), '{"channel":"stable","serial":9}');
  assert.equal(r.headers.get("X-Lunchbox-Licence-Renews"), "yes");
  assert.equal(r.headers.get("Cache-Control"), "no-store");
  const s = await get("/channels/stable.json.minisig", "GOOD-0000-1111-2222");
  assert.equal(await s.text(), "sig-stable");
  const form = calls[0].init.body;
  assert.equal(form.get("product_id"), "test-product");
  assert.equal(form.get("increment_uses_count"), "false");
});

test("a product ID stored with a trailing newline is sent without it", async () => {
  env.GUMROAD_PRODUCT_ID = "test-product\n";
  await get("/channels/stable.json", "GOOD-0000-1111-2222");
  assert.equal(calls[0].init.body.get("product_id"), "test-product");
});

test("Gumroad's answer is cached: asked once for both files, again after 6 hours", async () => {
  const t0 = Date.parse("2027-03-01T00:00:00Z");
  await licence(req("GOOD-0000-1111-2222"), env, t0);
  await licence(req("GOOD-0000-1111-2222"), env, t0 + 60_000);
  assert.equal(calls.length, 1);
  await licence(req("GOOD-0000-1111-2222"), env, t0 + CACHE_FRESH + 1);
  assert.equal(calls.length, 2);
});

test("only a hash of the key is stored, never the key", async () => {
  await get("/channels/stable.json", "GOOD-0000-1111-2222");
  const keys = [...env.LUNCHBOX.m.keys()].join(" ");
  assert.ok(!keys.includes("GOOD-0000-1111-2222"));
  assert.ok(keys.includes(`gumroad:${await sha256("GOOD-0000-1111-2222")}`));
  assert.ok(![...env.LUNCHBOX.m.values()].join(" ").includes("GOOD-0000-1111-2222"));
});

test("an unknown key: 401 invalid; junk isn't sent to Gumroad at all", async () => {
  assert.equal((await get("/channels/stable.json", "NOPE-0000-1111-2222")).status, 401);
  assert.equal(calls.length, 1);
  assert.equal((await get("/channels/stable.json", "x; rm -rf /")).status, 401);
  assert.equal(calls.length, 1);
});

test("refunded, disputed or charged back: 402 ended", async () => {
  for (const f of ["refunded", "disputed", "chargebacked"]) {
    env.LUNCHBOX = new KV();
    gumroad = () => ({ status: 200, body: { success: true, purchase: { [f]: true } } });
    assert.equal((await licence(req("GOOD-0000-1111-2222"), env)).state, "ended", f);
  }
});

test("an ended or failed subscription keeps working for 14 days' grace, then 402", async () => {
  const ended = "2027-03-01T00:00:00Z", t = Date.parse(ended);
  gumroad = () => ({ status: 200, body: { success: true, purchase: { subscription_failed_at: ended } } });
  const during = await licence(req("GOOD-0000-1111-2222"), env, t + GRACE - 1000);
  assert.deepEqual(during, { state: "active", expires: ended, renews: false });
  const after = await licence(req("GOOD-0000-1111-2222"), env, t + GRACE + 1000);
  assert.equal(after.state, "ended");
});

test("a cancelled subscription is paid up for now, but won't renew", async () => {
  // Gumroad sets subscription_cancelled_at to the end of the paid year, not the day of cancelling.
  gumroad = () => ({ status: 200, body: { success: true, purchase: { subscription_cancelled_at: "2027-03-01T00:00:00Z", subscription_ended_at: null } } });
  const t0 = Date.parse("2026-12-28T00:00:00Z");
  assert.deepEqual(await licence(req("GOOD-0000-1111-2222"), env, t0),
    { state: "active", expires: "2027-03-01T00:00:00Z", renews: false });
  // Even if Gumroad never fills in subscription_ended_at, it stops after the paid year and the grace.
  const after = Date.parse("2027-03-16T00:00:00Z");
  assert.equal((await licence(req("GOOD-0000-1111-2222"), env, after)).state, "ended");
});

test("Gumroad down: the last answer stands for 7 days, then 503 (not 'ended')", async () => {
  const t0 = Date.parse("2027-03-01T00:00:00Z");
  await licence(req("GOOD-0000-1111-2222"), env, t0);
  gumroad = () => "down";
  assert.equal((await licence(req("GOOD-0000-1111-2222"), env, t0 + CACHE_FRESH + 1)).state, "active");
  assert.equal((await licence(req("GOOD-0000-1111-2222"), env, t0 + CACHE_STALE_OK + 1)).state, "unavailable");
  const r = await (async () => { env.LUNCHBOX.m.delete(`gumroad:${await sha256("GOOD-0000-1111-2222")}`); return get("/channels/stable.json", "GOOD-0000-1111-2222"); })();
  assert.equal(r.status, 503);
});

test("there-ish's own keys: by hash, with their expiry; never sent to Gumroad", async () => {
  env.LUNCHBOX.m.set(`issued:${await sha256("ISSUED-0000-1111-2222")}`, JSON.stringify({ expires: "2099-01-01T00:00:00Z", note: "box lb-0002" }));
  const r = await get("/channels/stable.json", "ISSUED-0000-1111-2222");
  assert.equal(r.status, 200);
  assert.equal(r.headers.get("X-Lunchbox-Licence-Expires"), "2099-01-01T00:00:00Z");
  assert.equal(r.headers.get("X-Lunchbox-Licence-Renews"), "no");
  env.LUNCHBOX.m.set(`issued:${await sha256("ISSUED-0000-1111-2222")}`, JSON.stringify({ expires: "2020-01-01T00:00:00Z" }));
  assert.equal((await get("/channels/stable.json", "ISSUED-0000-1111-2222")).status, 402);
  assert.equal(calls.length, 0);
});

test("pilot nothing published yet: 404; unknown channels and paths: 404; POST: 405", async () => {
  assert.equal((await get("/channels/pilot.json", "GOOD-0000-1111-2222")).status, 404);
  assert.equal((await get("/channels/nightly.json", "GOOD-0000-1111-2222")).status, 404);
  assert.equal((await get("/", "GOOD-0000-1111-2222")).status, 404);
  const r = await worker.fetch(new Request("https://updates.there-ish.com/channels/stable.json", { method: "POST" }), env);
  assert.equal(r.status, 405);
});

test("gumroadState: a plain live subscription", () => {
  assert.deepEqual(gumroadState({ subscription_ended_at: null, subscription_failed_at: null, subscription_cancelled_at: null }), { state: "active" });
});

test("gumroadState: a dispute you won keeps the licence; one you lost ends it", () => {
  assert.deepEqual(gumroadState({ refunded: false, disputed: true, dispute_won: true, subscription_ended_at: null }), { state: "active" });
  assert.deepEqual(gumroadState({ refunded: false, disputed: true, dispute_won: false }), { state: "ended" });
});
