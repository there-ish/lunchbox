// Lunchbox's update gate (DESIGN.md §4, "Paid updates"): a Cloudflare Worker at
// https://updates.there-ish.com/channels/. The canary channel is passed through from the public repo; the
// pilot and stable manifests live in KV and are served only for a current licence key. The gate never
// signs anything: boxes verify every manifest themselves, so a compromised gate can stop updates but
// can't push one. It keeps no request log, and stores only key hashes and cached answers.
//
// Bindings: LUNCHBOX (KV), GUMROAD_PRODUCT_ID (a secret, so it stays out of the repo), CANARY_BASE.
//   KV  channel:<name>.json, channel:<name>.json.minisig   the published pilot and stable manifests
//       issued:<sha256 of key>                            {"expires": ISO, "note": "..."}: there-ish's own keys
//       gumroad:<sha256 of key>                           {"state", "checked", "ends"}: Gumroad's last answer

const GATED = new Set(["pilot", "stable"]);
const KEY_RE = /^[A-Za-z0-9-]{16,80}$/;
const HOUR = 3600 * 1000;
export const CACHE_FRESH = 6 * HOUR;          // ask Gumroad again after this
export const CACHE_STALE_OK = 7 * 24 * HOUR;  // if Gumroad can't be reached, trust the last answer this long
export const INVALID_FRESH = 1 * HOUR;        // an unknown key: don't ask again for this long
export const GRACE = 14 * 24 * HOUR;          // after a subscription ends or a payment fails
const GUMROAD_VERIFY = "https://api.gumroad.com/v2/licenses/verify";

export default {
  async fetch(request, env) {
    if (request.method !== "GET" && request.method !== "HEAD") return text(405, "GET only\n");
    const m = new URL(request.url).pathname.match(/^\/channels\/([a-z]+)\.json(\.minisig)?$/);
    if (!m) return text(404, "not found\n");
    const [, channel, sig = ""] = m;
    if (channel === "canary") return canary(env, `canary.json${sig}`);
    if (!GATED.has(channel)) return text(404, "no such channel\n");

    const lic = await licence(request, env);
    const headers = licenceHeaders(lic);
    if (lic.state === "none" || lic.state === "invalid") return text(401, `licence: ${lic.state}\n`, headers);
    if (lic.state === "ended") return text(402, "licence: ended\n", headers);
    if (lic.state === "unavailable") return text(503, "can't check the licence just now\n", { "Retry-After": "3600" });

    const body = await env.LUNCHBOX.get(`channel:${channel}.json${sig}`);
    if (body === null) return text(404, "nothing published on this channel yet\n", headers);
    return new Response(request.method === "HEAD" ? null : body, {
      status: 200,
      headers: { "Content-Type": sig ? "text/plain" : "application/json", "Cache-Control": "no-store", ...headers },
    });
  },
};

function text(status, body, headers = {}) {
  return new Response(body, { status, headers: { "Content-Type": "text/plain", "Cache-Control": "no-store", ...headers } });
}

function licenceHeaders(lic) {
  const h = {};
  if (lic.expires) h["X-Lunchbox-Licence-Expires"] = lic.expires;
  if (lic.renews !== undefined) h["X-Lunchbox-Licence-Renews"] = lic.renews ? "yes" : "no";
  return h;
}

async function canary(env, file) {
  const r = await fetch(`${env.CANARY_BASE}/${file}`, { cf: { cacheTtl: 300 } });
  if (!r.ok) return text(r.status === 404 ? 404 : 502, "canary unavailable\n");
  return new Response(r.body, { status: 200, headers: { "Content-Type": "text/plain", "Cache-Control": "max-age=300" } });
}

// Whole seconds, as the box reads them: 2027-03-01T00:00:00Z.
const iso = (t) => new Date(t).toISOString().replace(/\.\d{3}Z$/, "Z");

export async function sha256(s) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// licence(request, env) → {state: active|none|invalid|ended|unavailable, expires?, renews?}
export async function licence(request, env, now = Date.now()) {
  const auth = request.headers.get("Authorization") || "";
  const key = auth.startsWith("Bearer ") ? auth.slice(7).trim() : "";
  if (!key) return { state: "none" };
  if (!KEY_RE.test(key)) return { state: "invalid" };
  const hash = await sha256(key);

  // there-ish's own keys: a sold box's first year, pilot boxes, family.
  const issued = await env.LUNCHBOX.get(`issued:${hash}`, "json");
  if (issued) {
    const ends = Date.parse(issued.expires);
    return { state: ends > now ? "active" : "ended", expires: issued.expires, renews: false };
  }

  // Gumroad's, with the last answer cached.
  const cached = await env.LUNCHBOX.get(`gumroad:${hash}`, "json");
  const age = cached ? now - Date.parse(cached.checked) : Infinity;
  if (cached && age < (cached.state === "invalid" ? INVALID_FRESH : CACHE_FRESH)) return fromCache(cached, now);
  let answer;
  try {
    answer = await askGumroad(env, key);
  } catch {
    return cached && age < CACHE_STALE_OK ? fromCache(cached, now) : { state: "unavailable" };
  }
  const record = { ...answer, checked: iso(now) };
  await env.LUNCHBOX.put(`gumroad:${hash}`, JSON.stringify(record), { expirationTtl: 30 * 24 * 3600 });
  return fromCache(record, now);
}

// A cached Gumroad answer, read at time now: one that ended moves to "ended" once its grace is over.
function fromCache(c, now) {
  if (c.state === "active" && c.ends && Date.parse(c.ends) + GRACE <= now) {
    return { state: "ended", expires: c.ends, renews: false };
  }
  if (c.state === "active" && c.ends) return { state: "active", expires: c.ends, renews: false };
  if (c.state === "active") return { state: "active", renews: !c.cancelled };
  if (c.state === "ended") return c.ends ? { state: "ended", expires: c.ends, renews: false } : { state: "ended" };
  return { state: "invalid" };
}

async function askGumroad(env, key) {
  const r = await fetch(GUMROAD_VERIFY, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ product_id: String(env.GUMROAD_PRODUCT_ID || "").trim(), license_key: key, increment_uses_count: "false" }),
  });
  if (r.status >= 500) throw new Error(`gumroad ${r.status}`);
  let j;
  try { j = await r.json(); } catch { throw new Error("gumroad: not JSON"); }
  if (r.status === 404 || !j.success) return { state: "invalid" };
  return gumroadState(j.purchase || {});
}

// What a Gumroad purchase means for updates. Field names checked against a real test purchase (28 Dec 2026):
// refunded, disputed, dispute_won, and subscription_ended_at / _failed_at / _cancelled_at (null when unset).
//   refunded, or disputed and not won → ended now
//   ended or failed  → updates stop GRACE after that time (a late card gets a fortnight)
//   cancelled        → paid up until subscription_cancelled_at, which Gumroad sets to the end of the paid
//                      period (seen 28 Dec 2026), not the day of cancelling; renews: no. Treated like ended_at,
//                      so it stops GRACE after that even if Gumroad never fills in ended_at.
export function gumroadState(p) {
  if (p.refunded || (p.disputed && !p.dispute_won) || p.chargebacked) return { state: "ended" };
  const end = [p.subscription_ended_at, p.subscription_failed_at, p.subscription_cancelled_at].filter(Boolean).map(Date.parse).filter((t) => !isNaN(t));
  if (end.length) return { state: "active", ends: iso(Math.min(...end)) };
  if (p.subscription_cancelled_at) return { state: "active", cancelled: true };
  return { state: "active" };
}
