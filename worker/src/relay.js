import { hash } from "./common.js";

const DIRECT = [{ urls: ["stun:stun.cloudflare.com:3478"] }];
const HOUR = 3_600_000;

/**
 * Logins for the relay, reused while they last, which saves a round trip on most connects.
 * With a cap each login lasts an hour, because Cloudflare cuts the relay off when a login ends.
 */
export async function iceServers(env, storage, group, mayRelay, now = Date.now()) {
  if (!env.TURN_KEY_ID || !env.TURN_KEY_TOKEN) return { ice: DIRECT, limited: false };
  const saved = storage.get("ice");
  if (saved?.key === env.TURN_KEY_ID && saved.until > now) return { ice: saved.servers, limited: false };
  const cap = env.RELAY_HOURS_PER_DAY ? Number(env.RELAY_HOURS_PER_DAY) : Infinity;
  const day = Math.floor(now / (24 * HOUR));
  const used = storage.get("relay");
  const count = used?.day === day ? used.count : 0;
  if (!(count < cap) || (cap !== Infinity && !(await mayRelay(day)))) return { ice: DIRECT, limited: true };
  storage.put("relay", { day, count: count + 1 });
  const [ttl, reuse] = cap === Infinity ? [24 * HOUR, 12 * HOUR] : [HOUR, HOUR - 60_000];
  try {
    const res = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate-ice-servers`, {
      method: "POST",
      headers: { Authorization: `Bearer ${env.TURN_KEY_TOKEN}`, "Content-Type": "application/json" },
      body: JSON.stringify({ ttl: ttl / 1000, customIdentifier: (await hash(`skiff2|relay|${group}`)).slice(0, 32) }),
      signal: AbortSignal.timeout(3000),
    });
    if (!res.ok) throw new Error(`TURN login failed: HTTP ${res.status}`);
    const servers = [(await res.json()).iceServers].flat();
    storage.put("ice", { key: env.TURN_KEY_ID, until: now + reuse, servers });
    return { ice: servers, limited: false };
  } catch (error) {
    console.error(error); // A direct connection may still work without the relay.
    return { ice: DIRECT, limited: false };
  }
}
