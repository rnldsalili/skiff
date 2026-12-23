import assert from "node:assert/strict";
import { request as httpRequest } from "node:http";
import { spawn } from "node:child_process";
import { createECDH, createHash, createHmac, createPrivateKey, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { rmSync } from "node:fs";
import { after, before, test } from "node:test";

const SETUP = "test-setup-secret";
const servers = { closed: { port: 8799, vars: [] }, open: { port: 8798, vars: ["--var", "SIGNUP:open", "--var", "SIGNUPS_PER_DAY:6", "--var", "OPERATOR:Tester"] } };
const site = (server) => `http://localhost:${servers[server].port}`;

before(async () => {
  rmSync(".wrangler/test", { recursive: true, force: true });
  for (const [name, { port, vars }] of Object.entries(servers)) {
    const args = ["dev", "--port", port, "--inspector-port", port + 1000, "--var", `SETUP:${SETUP}`, ...vars, "--persist-to", `.wrangler/test/${name}`];
    servers[name].process = spawn("node_modules/.bin/wrangler", args, { stdio: "ignore", detached: true });
  }
  for (const name in servers) {
    for (let i = 0; !(await fetch(`${site(name)}/v2/info`).catch(() => null)); i++) {
      if (i > 150) throw new Error("wrangler dev did not start");
      await new Promise((r) => setTimeout(r, 200));
    }
  }
});
after(() => Object.values(servers).forEach((server) => process.kill(-server.process.pid)));

const hex = (data) => createHash("sha256").update(data).digest("hex");
const randomHex = (bytes) => randomBytes(bytes).toString("hex");
const sentAway = [];
const tick = (ms = 100) => new Promise((r) => setTimeout(r, ms));

/** Every call comes from its own address, so the limits per address only matter where a test wants them. */
async function call(server, method, path, { token, body, address = `10.${[...randomBytes(3)].join(".")}` } = {}) {
  const headers = { "CF-Connecting-IP": address, ...(token && { Authorization: `Bearer ${token}` }) };
  const res = await fetch(site(server) + path, { method, headers, body: body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body) });
  const text = await res.text();
  return { status: res.status, headers: res.headers, ...(text.startsWith("{") ? JSON.parse(text) : { text }) };
}

class Device {
  constructor(name, group, server = "closed", secret = randomBytes(32)) {
    const pair = createECDH("prime256v1");
    pair.setPrivateKey(secret);
    const point = pair.getPublicKey(), part = (from, to) => point.subarray(from, to).toString("base64url");
    this.private = createPrivateKey({ format: "jwk", key: { kty: "EC", crv: "P-256", d: secret.toString("base64url"), x: part(1, 33), y: part(33, 65) } });
    this.key = point.toString("base64");
    this.id = hex(point).slice(0, 32);
    this.token = randomBytes(32).toString("base64url");
    Object.assign(this, { name, group, server });
  }

  get about() { return { id: this.id, key: this.key, name: this.name, kind: "android", token: hex(this.token) }; }
  sign(text) { return sign("sha256", Buffer.from(text), this.private).toString("base64"); }
  add(id) { return { id, sig: this.sign(`skiff2|add|${this.group}|${id}`) }; }
  create(options = { token: SETUP }) { return call(this.server, "POST", `/v2/groups/${this.group}`, { body: this.about, ...options }); }

  ask(secret) {
    const invite = hex(`skiff2|invite|${secret}`), proof = createHmac("sha256", secret).update(`skiff2|join|${this.group}|${this.id}`).digest("hex");
    return call(this.server, "POST", `/v2/groups/${this.group}/requests`, { body: { ...this.about, invite, proof } });
  }

  async connect(query = "v=2&host=0") {
    const ws = new WebSocket(`${site(this.server).replace("http", "ws")}/v2/groups/${this.group}/socket?${query}`, { headers: { Authorization: `Bearer ${this.token}` } });
    this.ws = ws;
    ws.seen = [];
    ws.closed = new Promise((r) => (ws.onclose = r));
    ws.onmessage = (e) => { ws.seen.push(e.data === "pong" ? { k: "pong" } : JSON.parse(e.data)); ws.check?.(); };
    await new Promise((ok, bad) => ((ws.onopen = ok), (ws.onerror = () => bad(new Error("refused")))));
    return this;
  }

  /** The status that an upgrade is refused with, which a browser-like WebSocket does not tell. */
  async refusal(query = "v=2") {
    const { status } = await new Promise((done, bad) => import("node:http").then(({ get }) => get(`${site(this.server)}/v2/groups/${this.group}/socket?${query}`, {
      headers: { Authorization: `Bearer ${this.token}`, Connection: "Upgrade", Upgrade: "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": randomBytes(16).toString("base64") },
    }, (res) => { res.resume(); done({ status: res.statusCode }); }).on("upgrade", (res, socket) => { socket.destroy(); done({ status: 101 }); }).on("error", bad)));
    return status;
  }

  send(message) { this.ws.send(typeof message === "string" ? message : JSON.stringify(message)); }

  /** Waits for a message of this kind for which `isIt` holds, and takes it and everything before it. */
  async next(k, isIt = () => true) {
    const { ws } = this, find = () => ws.seen.findIndex((m) => m.k === k && isIt(m));
    if (find() < 0) {
      await new Promise((ok, bad) => {
        const timer = setTimeout(() => bad(new Error(`${this.name} never got ${k}, only ${JSON.stringify(ws.seen).slice(0, 2000)}`)), 5000);
        ws.check = () => { if (find() >= 0) { clearTimeout(timer); ok(); } };
      });
    }
    return ws.seen.splice(0, find() + 1).at(-1);
  }

  state(isIt) { return this.next("state", isIt); }

  /** Waits until the Worker sends this device away for good. The code is checked at the end, because local sockets take ten seconds to close fully. */
  async sentAway() {
    while (this.ws.readyState === WebSocket.OPEN) await tick(20);
    assert.equal(await this.refusal(), 401);
    sentAway.push(this.ws.closed);
  }
}

/** An account with a connected Mac and phone. */
async function account(server = "closed") {
  const group = randomHex(16), mac = new Device("MacBook", group, server), phone = new Device("Pixel", group, server);
  assert.equal((await mac.create()).status, 201);
  await mac.connect("v=2&host=1");
  await letIn(phone, mac);
  return { group, mac, phone };
}

async function letIn(device, by) {
  const secret = randomHex(16);
  by.send({ k: "invite", invite: hex(`skiff2|invite|${secret}`) });
  await tick();
  assert.equal((await device.ask(secret)).status, 202);
  await by.state((m) => m.requests.some((r) => r.id === device.id));
  by.send({ k: "approve", id: device.id, adds: [by.add(device.id), by.add(by.id)] });
  await device.connect();
  await device.state((m) => m.devices);
}

test("agrees with the values that the apps test", async () => {
  const group = "00112233445566778899aabbccddeeff", seed = (name) => createHash("sha256").update(`skiff test device ${name}`).digest();
  const a = new Device("A", group, "closed", seed("A")), b = new Device("B", group, "closed", seed("B"));
  assert.equal(a.id, "f2e579e7b14256fbdf2dce4d95c2e9d0");
  assert.equal(b.id, "a4827f67d51950384bdbbaf2f812aa2b");
  await a.create();
  await a.connect();
  a.send({ k: "invite", invite: "869a8cd7c30db73efa7f017fc99c92c2ef5fb4f1bf145ac615f4ddec2853464d" });
  await tick();
  assert.equal((await b.ask("0123456789abcdef0123456789abcdef")).status, 202);
  const { requests } = await a.state((m) => m.requests.length);
  assert.equal(requests[0].proof, "2ea3f1d090468775123f99b22b830dc868fe3e4ee240e5759171aeab4593d669");
  const sig = "MEYCIQDTd5OlcXI9WKX0g/izwfOKPctr+21mZHkCZAwGI+3iswIhAN2EC744sWJVk/OXSf8FO7Ar5PGFey7oLUCfkJkQMHri";
  a.send({ k: "approve", id: b.id, adds: [{ id: b.id, sig }] });
  assert.deepEqual((await a.state((m) => m.adds.length)).adds, [{ id: b.id, by: a.id, sig }]);
});

test("only the owner can create an account on a private server", async () => {
  const mac = new Device("Mac", randomHex(16));
  assert.equal((await mac.create({})).status, 403);
  assert.equal((await mac.create({ token: "test-setup-secreT" })).status, 403);
  assert.equal((await mac.create()).status, 201);
  assert.equal((await mac.create()).status, 409);
  assert.deepEqual((({ open, operator, contact }) => ({ open, operator, contact }))(await call("closed", "GET", "/v2/info")), { open: false, operator: "", contact: "" });
});

test("anyone can sign up on an open server, up to a daily number", async () => {
  const create = (address) => new Device("Mac", randomHex(16), "open").create({ address });
  const home = (i) => ["2001:db8:0:7::1", "2001:0db8:0:0007:a:b:c:d", "2001:db8:0:7:ffff::"][i % 3];
  const seen = [];
  for (let i = 0; i < 6; i++) seen.push((await create(home(i))).status);
  assert.deepEqual(seen, [201, 201, 201, 201, 201, 429], "at most five from one address, or one home’s IPv6 network");
  assert.equal((await create("1.1.1.2")).status, 201);
  assert.equal((await create("1.1.1.3")).status, 429, "at most SIGNUPS_PER_DAY altogether");
  assert.equal((await new Device("Mac", randomHex(16), "open").create()).status, 201, "the owner always can");
  assert.deepEqual((await call("open", "GET", "/v2/info")).operator, "Tester");
});

test("refuses devices that are not what they say", async () => {
  const mac = new Device("Mac", randomHex(16)), other = new Device("Other", mac.group), about = mac.about;
  const post = async (body, path = `/v2/groups/${mac.group}`) => (await call("closed", "POST", path, { token: SETUP, body })).status;
  for (const wrong of [{ id: other.id }, { key: other.key }, { key: "x" }, { name: " \n\u202e " }, { name: 5 }, { kind: "toaster" }, { token: "short" }]) {
    assert.equal(await post({ ...about, ...wrong }), 400, JSON.stringify(wrong));
  }
  const offCurve = Buffer.concat([Buffer.from([4]), Buffer.alloc(64, 1)]);
  assert.equal(await post({ ...about, key: offCurve.toString("base64"), id: hex(offCurve).slice(0, 32) }), 400);
  assert.equal(await post("not json"), 400);
  assert.equal(await post(`{"name":"${"x".repeat(20000)}"}`), 413);
  assert.equal(await post(about, "/v2/groups/short"), 404);
  assert.equal(await post(about, "/v2/nothing"), 404);
  assert.equal(await post({ ...about, name: ` ${"n".repeat(50)}\u0000 ` }), 201);
  assert.equal((await (await mac.connect()).state()).devices[0].name, "n".repeat(40));
});

test("slows down an address that tries too often", async () => {
  const tries = await Promise.all(Array.from({ length: 70 }, () => call("closed", "POST", "/v2/session", { address: "9.9.9.9", body: { code: "guess" } })));
  assert.ok(tries.some((t) => t.status === 429));
});

test("an invite lets in one device, which waits for approval", async () => {
  const group = randomHex(16), mac = new Device("Mac", group), phone = new Device("Pixel", group), late = new Device("Late", group), secret = randomHex(16);
  assert.equal((await phone.ask(secret)).status, 403, "no such account");
  await mac.create();
  await mac.connect();
  assert.equal((await phone.ask(secret)).status, 403, "no such invite");
  mac.send({ k: "invite", invite: hex(`skiff2|invite|${secret}`) });
  await tick();
  assert.equal((await phone.ask(secret)).status, 202);
  assert.equal((await late.ask(secret)).status, 403, "used");
  const { requests } = await mac.state((m) => m.requests.length);
  assert.deepEqual(Object.keys(requests[0]).sort(), ["id", "invite", "key", "kind", "name", "proof"]);

  await phone.connect();
  assert.deepEqual(await phone.state(), { k: "state", pending: true });
  phone.send({ k: "to", to: mac.id, body: "{}", sig: phone.sign("x"), call: true });
  phone.send({ k: "rename", id: mac.id, name: "Mine" });
  phone.send({ k: "remove", id: mac.id });
  phone.send({ k: "approve", id: phone.id, adds: [phone.add(phone.id)] });
  phone.send("ping");
  await phone.next("pong");
  await tick();
  assert.ok(!mac.ws.seen.some((m) => m.k === "from"), "a waiting device reaches nobody");

  mac.send({ k: "approve", id: phone.id, adds: [{ id: phone.id, sig: phone.add(phone.id).sig }] });
  mac.send({ k: "approve", id: phone.id, adds: [mac.add(mac.id)] });
  await tick(200);
  assert.equal(phone.ws.seen.length, 0, "a wrong or missing signature lets nobody in");
  mac.send({ k: "approve", id: phone.id, adds: [mac.add(phone.id), mac.add(mac.id)] });
  const state = await phone.state((m) => !m.pending);
  assert.deepEqual([state.self, state.by, state.passkeys, state.requests], [phone.id, mac.id, 0, []]);
  assert.deepEqual(state.devices.map(({ id, key, name, kind, v, online, host, busy, seen }) => ({ id, key, name, kind, v, online, host, busy, seen })), [
    { id: mac.id, key: mac.key, name: "Mac", kind: "android", v: 2, online: true, host: false, busy: "", seen: 0 },
    { id: phone.id, key: phone.key, name: "Pixel", kind: "android", v: 2, online: true, host: false, busy: "", seen: 0 },
  ]);
  assert.ok(!JSON.stringify(state).includes(hex(mac.token)), "nobody learns the others' tokens");
  assert.equal(state.adds.length, 2);
  assert.equal((await phone.ask(secret)).status, 403);

  mac.send({ k: "invite", invite: hex(`skiff2|invite|${secret}`) });
  mac.send({ k: "invite", invite: "" });
  await tick();
  assert.equal((await late.ask(secret)).status, 403, "closed again");
});

test("a declined device is sent away", async () => {
  const { group, mac } = await account(), stranger = new Device("Stranger", group), secret = randomHex(16);
  mac.send({ k: "invite", invite: hex(`skiff2|invite|${secret}`) });
  await tick();
  await stranger.ask(secret);
  await stranger.connect();
  mac.send({ k: "decline", id: stranger.id });
  await stranger.sentAway();
});

test("passes signals on inside an account only, and brings the relay with a call", async () => {
  const { mac, phone } = await account(), { mac: foreign } = await account();
  phone.send({ k: "to", to: mac.id, body: '{"k":"hello"}', sig: "signed", call: true });
  const got = await mac.next("from");
  assert.deepEqual([got.from, got.body, got.sig], [phone.id, '{"k":"hello"}', "signed"]);
  assert.ok(got.ice[0].urls);
  assert.deepEqual(await phone.next("ice"), { k: "ice", ice: got.ice, limited: false });
  mac.send({ k: "to", to: phone.id, body: "b", sig: "s" });
  assert.deepEqual(await phone.next("from"), { k: "from", from: mac.id, body: "b", sig: "s" });

  foreign.ws.seen.length = 0;
  for (const { id } of [foreign, phone]) {
    phone.send({ k: "to", to: id, body: "b", sig: "s", call: true });
    assert.deepEqual(await phone.next("gone"), { k: "gone", to: id });
  }
  for (const odd of ["not json", "null", "[]", '{"k":"new thing"}', '{"k":"to"}', '{"k":"approve","adds":[null]}', '{"k":"busy","by":{}}']) phone.send(odd);
  phone.send("ping");
  await phone.next("pong");
  assert.equal(foreign.ws.seen.length, 0);

  mac.ws.close();
  await phone.state((m) => m.devices.some((d) => d.id === mac.id && !d.online && d.seen > 0));
  phone.send({ k: "to", to: mac.id, body: "b", sig: "s", call: true });
  assert.deepEqual(await phone.next("gone"), { k: "gone", to: mac.id });
  phone.send("x".repeat(65537));
  assert.equal((await phone.ws.closed).code, 1009);
});

test("ends a connection that sends far too much", async () => {
  const { mac, phone } = await account();
  for (let i = 0; i < 101; i++) phone.send({ k: "to", to: mac.id, body: String(i), sig: "s" });
  assert.equal((await phone.ws.closed).code, 1008);
  assert.equal((await mac.next("from", (m) => m.body === "98")).from, phone.id);
  await phone.connect();
  await phone.state();
});

test("tells who can be controlled and who is busy, and renames", async () => {
  const { mac, phone } = await account();
  const macIs = (isIt) => phone.state((m) => m.devices.some((d) => d.id === mac.id && isIt(d)));
  mac.send({ k: "busy", by: phone.id });
  await macIs((d) => d.host && d.busy === phone.id);
  mac.send({ k: "busy", by: "" });
  await macIs((d) => d.busy === "");
  mac.send({ k: "host", on: false });
  await macIs((d) => !d.host && d.online);
  phone.send({ k: "rename", id: mac.id, name: "  Studio " });
  await macIs((d) => d.name === "Studio");
  phone.send({ k: "rename", id: mac.id, name: " " });
  phone.send({ k: "rename", id: phone.id, name: "Phone" });
  await macIs((d) => d.name === "Studio");
});

test("a newer connection replaces the old one without looking offline", async () => {
  const { mac, phone } = await account(), old = mac.ws;
  phone.ws.seen.length = 0;
  await mac.connect("v=3&host=1");
  assert.equal((await old.closed).code, 4000);
  await tick();
  const states = phone.ws.seen.filter((m) => m.k === "state");
  assert.ok(states.length && states.every((m) => m.devices.find((d) => d.id === mac.id).online));
  assert.equal(states.at(-1).devices.find((d) => d.id === mac.id).v, 3);
  phone.send({ k: "to", to: mac.id, body: "b", sig: "s" });
  assert.equal((await mac.next("from")).body, "b");
});

test("a removed device is sent away for good", async () => {
  const { mac, phone } = await account();
  phone.send({ k: "link" });
  const { code } = await phone.next("link");
  mac.send({ k: "remove", id: phone.id });
  await phone.sentAway();
  const { devices, adds } = await mac.state((m) => m.devices.length === 1);
  assert.equal(devices[0].id, mac.id);
  assert.ok(!adds.some((add) => add.id === phone.id));
  assert.equal((await call("closed", "DELETE", `/v2/groups/${phone.group}`, { token: phone.token })).status, 401);
  assert.equal((await call("closed", "POST", "/v2/session", { body: { code } })).status, 403, "its links stop working too");
});

test("refuses strangers, old versions and plain requests", async () => {
  const { mac } = await account(), stranger = new Device("Stranger", mac.group), nowhere = new Device("Nowhere", randomHex(16));
  assert.equal(await stranger.refusal(), 401);
  assert.equal(await nowhere.refusal(), 401);
  assert.equal(await mac.refusal("v=1"), 410);
  assert.equal(await mac.refusal("host=1"), 410);
  assert.equal((await call("closed", "GET", `/v2/groups/${mac.group}/socket?v=2`, { token: mac.token })).status, 426);
  assert.equal((await call("closed", "GET", "/phone")).status, 401, "apps from before accounts say to pair again");
});

test("holds at most 20 devices and 5 requests", async () => {
  const { mac, group } = await account(), ask = async () => {
    const device = new Device("Extra", group), secret = randomHex(16);
    mac.send({ k: "invite", invite: hex(`skiff2|invite|${secret}`) });
    await tick(30);
    return { device, status: (await device.ask(secret)).status };
  };
  const waiting = [];
  for (let i = 0; i < 5; i++) waiting.push(await ask());
  assert.deepEqual(waiting.map((w) => w.status), Array(5).fill(202));
  assert.equal((await ask()).status, 429);
  for (let i = 0; i < 18; i++) {
    const { device } = waiting[i] ?? (await ask());
    mac.send({ k: "approve", id: device.id, adds: [mac.add(device.id)] });
    await mac.state((m) => m.devices.some((d) => d.id === device.id));
  }
  assert.equal((await ask()).status, 409);
});

/** A passkey kept in software, which signs what a real one would. */
class Passkey {
  constructor(alg = -7, from = site("closed")) {
    const { publicKey, privateKey } = alg === -7 ? generateKeyPairSync("ec", { namedCurve: "P-256" }) : generateKeyPairSync("rsa", { modulusLength: 2048 });
    Object.assign(this, { alg, from, private: privateKey, public: publicKey.export({ format: "der", type: "spki" }), id: randomBytes(16), counter: 0, flags: 0x05 });
  }

  answer(type, challenge) {
    const counter = Buffer.alloc(4);
    counter.writeUInt32BE(this.counter);
    const isNew = type === "webauthn.create", host = Buffer.from(hex(new URL(this.from).hostname), "hex");
    const key = isNew ? [Buffer.alloc(16), Buffer.from([0, this.id.length]), this.id] : [];
    const data = Buffer.concat([host, Buffer.from([this.flags | (isNew ? 0x40 : 0)]), counter, ...key]);
    const client = Buffer.from(JSON.stringify({ type, challenge, origin: this.from, crossOrigin: false }));
    return { id: this.id.toString("base64url"), clientDataJSON: client.toString("base64url"), authenticatorData: data.toString("base64url"), raw: Buffer.concat([data, createHash("sha256").update(client).digest()]) };
  }

  created(challenge) { return { ...this.answer("webauthn.create", challenge), publicKey: this.public.toString("base64url"), alg: this.alg }; }
  signedIn(challenge) { const answer = this.answer("webauthn.get", challenge); return { ...answer, signature: sign("sha256", answer.raw, this.private).toString("base64url") }; }
}

const challenge = async (purpose, token) => (await call("closed", "POST", "/v2/passkeys/options", { token, body: { purpose } })).challenge;
const signIn = async (passkey, body) => call("closed", "POST", "/v2/signin", { body: body ?? passkey.signedIn(await challenge("get")) });

async function webSession(device) {
  device.send({ k: "link" });
  const { code } = await device.next("link");
  const { status, session } = await call("closed", "POST", "/v2/session", { body: { code } });
  assert.equal(status, 200);
  assert.equal((await call("closed", "POST", "/v2/session", { body: { code } })).status, 403, "a link works once");
  return session;
}

test("adds a passkey from a linked page and signs in with it", async () => {
  const { mac, phone } = await account(), session = await webSession(phone);
  assert.equal((await call("closed", "POST", "/v2/passkeys/options", { body: { purpose: "create" } })).status, 401);
  for (const alg of [-7, -257]) {
    const passkey = new Passkey(alg);
    const add = async (body) => (await call("closed", "POST", "/v2/passkeys", { token: session, body })).status;
    assert.equal(await add(passkey.created(await challenge("get"))), 403, "a challenge for something else");
    assert.equal(await add({ ...passkey.created(await challenge("create", session)), id: "AAAA" }), 403);
    assert.equal(await add({ ...passkey.created(await challenge("create", session)), alg: 5 }), 403);
    const created = passkey.created(await challenge("create", session));
    assert.equal((await call("closed", "POST", "/v2/passkeys", { body: created })).status, 401);
    assert.equal(await add(created), 201);
    assert.equal(await add(passkey.created(await challenge("create", session))), 409, "already there");

    const first = await signIn(passkey);
    assert.equal(first.status, 200);
    const { devices, passkeys } = await call("closed", "GET", "/v2/account", { token: first.session });
    assert.deepEqual(devices.map((d) => d.id), [mac.id, phone.id]);
    assert.ok(!JSON.stringify(devices).includes("key"));
    assert.ok(passkeys.some((p) => p.id === passkey.id.toString("base64url") && p.at > 0));
  }
  assert.equal((await mac.state((m) => m.passkeys === 2)).passkeys, 2);
  const { passkeys: [oldest] } = await call("closed", "GET", "/v2/account", { token: session });
  assert.equal((await call("closed", "DELETE", `/v2/account/passkeys/${oldest.id}`, { token: session })).status, 204);
  await mac.state((m) => m.passkeys === 1);
});

test("refuses a sign-in that was not made here, now and by the owner", async () => {
  const { phone } = await account(), session = await webSession(phone), passkey = new Passkey();
  await call("closed", "POST", "/v2/passkeys", { token: session, body: passkey.created(await challenge("create", session)) });
  const once = passkey.signedIn(await challenge("get"));
  assert.equal((await signIn(passkey, once)).status, 200);
  assert.equal((await signIn(passkey, once)).status, 403, "reused");
  assert.equal((await signIn(passkey, passkey.signedIn(randomBytes(32).toString("base64url")))).status, 403, "made up");
  assert.equal((await signIn(passkey, passkey.signedIn(await challenge("create", session)))).status, 403, "a challenge for something else");

  const signed = async (change) => signIn(passkey, passkey.signedIn(await change()));
  const other = new Passkey();
  assert.equal((await signIn(passkey, { ...other.signedIn(await challenge("get")), id: passkey.id.toString("base64url") })).status, 403, "another key");
  assert.equal((await signIn(other)).status, 403, "unknown passkey");
  const answer = passkey.signedIn(await challenge("get"));
  assert.equal((await signIn(passkey, { ...answer, signature: answer.signature.slice(0, -6) })).status, 403);
  assert.equal((await signIn(passkey, { id: answer.id })).status, 403);
  for (const from of ["http://localhost:1", "https://localhost:8799", "https://evil.example"]) {
    passkey.from = from;
    assert.equal((await signed(() => challenge("get"))).status, 403, from);
  }
  passkey.from = site("closed");
  for (const flags of [0x01, 0x04, 0]) {
    passkey.flags = flags;
    assert.equal((await signed(() => challenge("get"))).status, 403, "touch and fingerprint are both needed");
  }
  passkey.flags = 0x05;
  passkey.counter = 5;
  assert.equal((await signIn(passkey)).status, 200);
  assert.equal((await signIn(passkey)).status, 403, "a copy of the passkey counts the same again");
  passkey.counter = 6;
  assert.equal((await signIn(passkey)).status, 200);
  passkey.counter = 0;
  assert.equal((await signIn(passkey)).status, 403);
});

test("signing in on a new device still needs approval on a trusted one", async () => {
  const { mac, phone, group } = await account(), session = await webSession(mac), tablet = new Device("Tablet", group);
  const join = (token = tablet.token) => call("closed", "GET", `/v2/joins/${tablet.id}`, { token });
  assert.equal((await join()).status, 404);
  assert.equal((await call("closed", "POST", "/v2/account/requests", { body: tablet.about })).status, 401);
  assert.equal((await call("closed", "POST", "/v2/account/requests", { token: session, body: tablet.about })).status, 202);
  assert.equal((await join("someone-else")).status, 404);
  assert.equal((await join()).group, group);
  await tablet.connect();
  assert.equal((await tablet.state()).pending, true);
  const { requests } = await phone.state((m) => m.requests.length);
  assert.deepEqual([requests[0].name, requests[0].invite, requests[0].proof], ["Tablet", "", ""]);
  phone.send({ k: "approve", id: tablet.id, adds: [phone.add(tablet.id), phone.add(mac.id)] });
  assert.equal((await tablet.state((m) => m.devices)).by, phone.id);
  await mac.state((m) => m.adds.some((add) => add.id === tablet.id && add.by === phone.id));
});

test("the account page removes devices and deletes everything", async () => {
  const { mac, phone, group } = await account(), session = await webSession(mac), passkey = new Passkey();
  await call("closed", "POST", "/v2/passkeys", { token: session, body: passkey.created(await challenge("create", session)) });
  assert.equal((await call("closed", "DELETE", `/v2/account/devices/${phone.id}`, { token: session })).status, 204);
  await phone.sentAway();
  assert.equal((await call("closed", "DELETE", "/v2/account", { token: "wrong" })).status, 401);
  assert.equal((await call("closed", "DELETE", "/v2/account", { token: session })).status, 204);
  await mac.sentAway();
  assert.equal((await call("closed", "GET", "/v2/account", { token: session })).status, 401);
  assert.equal((await signIn(passkey)).status, 403);
  const newer = new Device("New", group);
  assert.equal((await newer.create()).status, 201, "nothing is left of the old account");
  const { devices, adds, passkeys } = await (await newer.connect()).state();
  assert.deepEqual([devices.length, adds.length, passkeys], [1, 0, 0]);
});

test("a removed device or passkey takes everything it opened along", async () => {
  const { mac, phone } = await account(), macPage = await webSession(mac), phonePage = await webSession(phone);
  const add = async (session) => {
    const passkey = new Passkey();
    assert.equal((await call("closed", "POST", "/v2/passkeys", { token: session, body: passkey.created(await challenge("create", session)) })).status, 201);
    return { passkey, session: (await signIn(passkey)).session };
  };
  const status = async (token) => (await call("closed", "GET", "/v2/account", { token })).status;
  const kept = await add(macPage), byPhone = await add(phonePage), later = await add(byPhone.session);
  const { passkeys } = await call("closed", "GET", "/v2/account", { token: macPage });
  assert.deepEqual(passkeys.map((p) => p.by), [mac.id, phone.id, phone.id]);

  const removed = later.passkey.id.toString("base64url");
  assert.equal((await call("closed", "DELETE", `/v2/account/passkeys/${removed}`, { token: later.session })).status, 204);
  assert.deepEqual([await status(later.session), await status(byPhone.session)], [401, 200]);

  mac.send({ k: "remove", id: phone.id });
  await mac.state((m) => m.devices.length === 1 && m.passkeys === 1);
  assert.deepEqual([await status(phonePage), await status(byPhone.session), (await signIn(byPhone.passkey)).status], [401, 401, 403]);
  assert.deepEqual([await status(macPage), await status(kept.session)], [200, 200]);
});

test("a device removed while it adds a passkey ends up with none", async () => {
  const { mac, phone } = await account(), session = await webSession(phone), passkey = new Passkey();
  const body = JSON.stringify(passkey.created(await challenge("create", session)));
  const slow = httpRequest(`${site("closed")}/v2/passkeys`, { method: "POST", headers: { Authorization: `Bearer ${session}`, "Content-Length": body.length, "CF-Connecting-IP": "10.9.9.9" } });
  const answered = new Promise((resolve, reject) => slow.on("response", (res) => resolve(res.resume().statusCode)).on("error", reject));
  slow.write(body.slice(0, 10));
  await tick(300);
  mac.send({ k: "remove", id: phone.id });
  await phone.sentAway();
  await tick();
  slow.end(body.slice(10));
  assert.equal(await answered, 401);
  assert.equal((await signIn(passkey)).status, 403);
});

test("a device deletes the account, and the last one to leave does too", async () => {
  const one = await account();
  assert.equal((await call("closed", "DELETE", `/v2/groups/${one.group}`, { token: "wrong" })).status, 401);
  assert.equal((await call("closed", "DELETE", `/v2/groups/${one.group}`, { token: one.phone.token })).status, 204);
  await one.mac.sentAway();
  await one.phone.sentAway();

  const two = await account(), passkey = new Passkey(), session = await webSession(two.phone);
  await call("closed", "POST", "/v2/passkeys", { token: session, body: passkey.created(await challenge("create", session)) });
  two.phone.send({ k: "remove", id: two.phone.id });
  await two.phone.sentAway();
  two.mac.send({ k: "remove", id: two.mac.id });
  await two.mac.sentAway();
  assert.equal((await signIn(passkey)).status, 403, "its passkey is gone too");
});

test("whoever was sent away was told why", async () => {
  const codes = (await Promise.all(sentAway)).map((closed) => closed.code);
  assert.deepEqual(codes, Array(9).fill(4001));
});

test("pages come with strict headers", async () => {
  for (const path of ["/", "/account", "/privacy"]) {
    const { status, headers, text } = await call("closed", "GET", path);
    assert.equal(status, 200, path);
    assert.match(headers.get("Content-Security-Policy"), /default-src 'none'.*frame-ancestors 'none'/);
    assert.equal(headers.get("Referrer-Policy"), "no-referrer");
    assert.equal(headers.get("X-Content-Type-Options"), "nosniff");
    assert.match(headers.get("Strict-Transport-Security"), /max-age/);
    assert.doesNotMatch(text, /<script(?! src=)|<style| style=| on[a-z]+=/, "the policy blocks anything inline");
  }
  assert.equal((await call("closed", "GET", "/releases.json")).status, 404);
});
