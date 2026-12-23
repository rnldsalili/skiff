import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { iceServers } from "./src/relay.js";

const HOUR = 3_600_000, realFetch = globalThis.fetch;
afterEach(() => { globalThis.fetch = realFetch; });

/** Stands in for Cloudflare and for a group's storage. */
function start(env = {}, mayRelay = async () => assert.fail("only a server with a cap counts altogether")) {
  const asked = [], kept = new Map();
  globalThis.fetch = async (url, { body }) => {
    asked.push({ url, ...JSON.parse(body) });
    return Response.json({ iceServers: [{ urls: ["turn:relay"], username: `login ${asked.length}` }] }, { status: 201 });
  };
  const storage = { get: (key) => kept.get(key), put: (key, value) => kept.set(key, value) };
  return { asked, at: (hours) => iceServers({ TURN_KEY_ID: "key", TURN_KEY_TOKEN: "secret", ...env }, storage, "group", mayRelay, hours * HOUR) };
}

test("without a cap a login lasts a day and is reused for half of it", async () => {
  const { asked, at } = start();
  assert.deepEqual(await at(0), { ice: [{ urls: ["turn:relay"], username: "login 1" }], limited: false });
  assert.equal((await at(11.9)).ice[0].username, "login 1");
  assert.equal((await at(12.1)).ice[0].username, "login 2");
  assert.equal(asked[0].ttl, 86400);
  assert.match(asked[0].customIdentifier, /^[0-9a-f]{32}$/);
  assert.ok(!JSON.stringify(asked).includes("group"), "Cloudflare's statistics must not learn the account");
});

test("with a cap, logins last an hour and run out until the next day", async () => {
  const { asked, at } = start({ RELAY_HOURS_PER_DAY: "2" }, async () => true);
  assert.equal((await at(0)).ice[0].username, "login 1");
  assert.equal((await at(0.9)).ice[0].username, "login 1");
  assert.equal((await at(1)).ice[0].username, "login 2");
  const { ice, limited } = await at(2);
  assert.ok(limited);
  assert.match(ice[0].urls[0], /^stun:/);
  assert.equal(asked.length, 2);
  assert.deepEqual([(await at(24)).limited, asked.length], [false, 3]);
  assert.equal(asked[0].ttl, 3600);
  assert.ok((await start({ RELAY_HOURS_PER_DAY: "0" }).at(0)).limited);
});

test("a server with a cap also stops when all accounts together used too much", async () => {
  let left = 1;
  const { asked, at } = start({ RELAY_HOURS_PER_DAY: "24" }, async () => left-- > 0);
  assert.ok(!(await at(0)).limited);
  assert.ok((await at(1)).limited);
  assert.equal(asked.length, 1);
});

test("without a relay, or when it fails, direct connections still work", async () => {
  const { asked, at } = start({ TURN_KEY_ID: "" });
  assert.match((await at(0)).ice[0].urls[0], /^stun:/);
  assert.equal(asked.length, 0);
  const failing = start();
  globalThis.fetch = async () => new Response("", { status: 500 });
  assert.match((await failing.at(0)).ice[0].urls[0], /^stun:/);
});
