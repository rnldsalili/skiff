import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { after, before, test } from "node:test";

const PORT = 8799;
const headers = { Authorization: "Bearer test-room" };
let server;

before(async () => {
  const args = ["dev", "--port", PORT, "--var", "ROOM:test-room", "--persist-to", ".wrangler/test"];
  server = spawn("node_modules/.bin/wrangler", args, { stdio: "ignore", detached: true });
  for (let i = 0; i < 100; i++) {
    if (await fetch(`http://127.0.0.1:${PORT}/`).catch(() => null)) return;
    await new Promise((r) => setTimeout(r, 200));
  }
  throw new Error("wrangler dev did not start");
});
after(() => process.kill(-server.pid));

const connect = async (role) => {
  const ws = new WebSocket(`ws://127.0.0.1:${PORT}/${role}`, { headers });
  const inbox = [], waiting = [];
  ws.onmessage = (e) => (waiting.length ? waiting.shift()(e.data) : inbox.push(e.data));
  ws.next = () => (inbox.length ? inbox.shift() : new Promise((r) => waiting.push(r)));
  ws.closed = new Promise((r) => (ws.onclose = r));
  await new Promise((ok, bad) => ((ws.onopen = ok), (ws.onerror = bad)));
  return ws;
};

test("rejects a wrong or missing room token and unknown paths", async () => {
  const get = (path, h) => fetch(`http://127.0.0.1:${PORT}${path}`, { headers: h }).then((r) => r.status);
  assert.equal(await get("/mac", {}), 401);
  assert.equal(await get("/mac", { Authorization: "Bearer test-rooM" }), 401);
  assert.equal(await get("/other", headers), 404);
  assert.equal(await get("/mac", headers), 426);
});

test("introduces the phone and Mac, relays, and reports the Mac leaving", async () => {
  const phone = await connect("phone");
  assert.ok(JSON.parse(await phone.next()).ice[0].urls);
  assert.deepEqual(JSON.parse(await phone.next()), { mac: false });

  const mac = await connect("mac");
  assert.ok(JSON.parse(await mac.next()).ice[0].urls);
  assert.deepEqual(JSON.parse(await phone.next()), { mac: true });

  phone.send("to-mac");
  assert.equal(await mac.next(), "to-mac");
  mac.send("to-phone");
  assert.equal(await phone.next(), "to-phone");
  mac.send("ping");
  assert.equal(await mac.next(), "pong");

  const newer = await connect("mac");
  assert.equal((await mac.closed).code, 4000);
  newer.send("still works");
  let message = await phone.next();
  while (message !== "still works") {
    assert.notDeepEqual(JSON.parse(message), { mac: false }, "a replaced Mac must not look offline");
    message = await phone.next();
  }
  newer.close();
  assert.deepEqual(JSON.parse(await phone.next()), { mac: false });
  phone.close();
});
