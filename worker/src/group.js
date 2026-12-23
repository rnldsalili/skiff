// One account: its devices, who vouched for whom, and the sockets that carry their signed messages to each other.
import { DurableObject } from "cloudflare:workers";
import { cleanName, hash, bearer, isHex, isSigned, random } from "./common.js";
import { iceServers } from "./relay.js";

const OLDEST_VERSION = 2, MAX_DEVICES = 20, MAX_REQUESTS = 5;
const REQUEST_LIFE = 3_600_000, INVITE_LIFE = 600_000;
const MOST_MESSAGES = 100, WINDOW = 10_000;
const REMOVED = [4001, "Removed from the account"];

export class Group extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    // Answers keepalives without waking the object, so an idle Mac costs nothing.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
    this.exists = this.sql("SELECT 1 FROM sqlite_master WHERE name = 'devices'").length > 0;
    this.counts = new WeakMap();
  }

  sql(query, ...values) { return this.ctx.storage.sql.exec(query, ...values).toArray(); }
  one(query, ...values) { return this.sql(query, ...values)[0]; }
  member(id) { return this.one("SELECT * FROM devices WHERE id = ?", id); }
  directory() { return this.env.DIRECTORY.getByName("directory"); }
  get group() { return this.ctx.storage.kv.get("group"); }
  sockets(id) { return this.ctx.getWebSockets(id).filter((ws) => ws.readyState === WebSocket.OPEN); }

  // MARK: called by the Worker. Those that can refuse return [status, reason].

  create(group, device) {
    if (this.exists) return [409, "This account already exists."];
    this.sql("CREATE TABLE devices (id TEXT PRIMARY KEY, key TEXT, name TEXT, kind TEXT, token TEXT UNIQUE, v INTEGER DEFAULT 0, seen INTEGER DEFAULT 0, by TEXT)");
    this.sql("CREATE TABLE adds (id TEXT, by TEXT, sig TEXT, PRIMARY KEY (id, by))");
    this.sql("CREATE TABLE requests (id TEXT PRIMARY KEY, key TEXT, name TEXT, kind TEXT, token TEXT UNIQUE, invite TEXT, proof TEXT, at INTEGER)");
    this.sql("CREATE TABLE invites (invite TEXT PRIMARY KEY, by TEXT, until INTEGER)");
    this.ctx.storage.kv.put("group", group);
    this.exists = true;
    this.join(device, "");
  }

  /** With an invite the inviting device checks the proof. Without one, somebody signed in on the web page and a trusted device has to agree. */
  request(device, invite = "", proof = "") {
    if (!this.exists) return [403, "This account doesn’t exist any more."];
    this.expire();
    if (invite && !this.one("SELECT 1 FROM invites WHERE invite = ?", invite)) return [403, "This code was used already or is too old. Make a new one on the other device."];
    if (this.one("SELECT 1 FROM devices WHERE id = ? OR token = ?", device.id, device.token)) return [409, "This is already one of your devices."];
    if (this.one("SELECT count(*) AS n FROM devices").n >= MAX_DEVICES) return [409, `You can have at most ${MAX_DEVICES} devices. Remove one first.`];
    this.sql("DELETE FROM requests WHERE id = ? OR token = ?", device.id, device.token);
    if (this.one("SELECT count(*) AS n FROM requests").n >= MAX_REQUESTS) return [429, "Too many devices are waiting for your approval. Approve or decline them first."];
    this.sql("DELETE FROM invites WHERE invite = ?", invite);
    const { id, key, name, kind, token } = device;
    this.sql("INSERT INTO requests VALUES (?, ?, ?, ?, ?, ?, ?, ?)", id, key, name, kind, token, invite, proof, Date.now());
    this.changed();
  }

  async isMember(token) {
    const hashed = await hash(token);
    return this.exists && !!this.one("SELECT 1 FROM devices WHERE token = ?", hashed);
  }

  account() {
    return this.exists ? this.devices().map(({ id, name, kind, online, seen }) => ({ id, name, kind, online, seen })) : null;
  }

  setPasskeys(count) {
    if (!this.exists) return;
    this.ctx.storage.kv.put("passkeys", count);
    this.changed();
  }

  async remove(id) {
    if (!this.exists || !this.member(id)) return;
    if (this.one("SELECT count(*) AS n FROM devices").n === 1) return this.destroy(); // nobody would be left to let a device in
    this.sql("DELETE FROM devices WHERE id = ?", id);
    this.sql("DELETE FROM adds WHERE id = ?", id);
    this.sql("DELETE FROM invites WHERE by = ?", id);
    this.changed();
    this.setPasskeys(await this.directory().forget(this.group, id));
  }

  async destroy() {
    if (!this.exists) return;
    await this.directory().forget(this.group);
    this.exists = false;
    for (const ws of this.ctx.getWebSockets()) ws.close(...REMOVED);
    await this.ctx.storage.deleteAll();
  }

  // MARK: sockets

  async fetch(request) {
    if (request.headers.get("Upgrade") !== "websocket") return new Response("Expected a WebSocket", { status: 426 });
    const { searchParams } = new URL(request.url), v = Number(searchParams.get("v"));
    const token = await hash(bearer(request));
    if (this.exists) this.expire();
    const id = this.exists && this.one("SELECT id FROM devices WHERE token = ?1 UNION SELECT id FROM requests WHERE token = ?1", token)?.id;
    if (!id) return new Response("Not a device of this account", { status: 401 });
    if (!(v >= OLDEST_VERSION)) return new Response("Update Skiff", { status: 410 });
    const { 0: client, 1: server } = new WebSocketPair();
    for (const old of this.sockets(id)) old.close(4000, "Replaced by a newer connection");
    this.ctx.acceptWebSocket(server, [id]);
    server.serializeAttachment({ v: Math.trunc(v), host: searchParams.get("host") === "1", busy: "" });
    this.changed();
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws, message) {
    if (typeof message !== "string" || message.length > 65536) return ws.close(1009, "Message too large");
    if (this.isFlooding(ws)) return ws.close(1008, "Too many messages");
    let m;
    try { m = JSON.parse(message); } catch { return; }
    const me = this.exists && this.member(this.ctx.getTags(ws)[0]);
    if (!me || !m || ws.readyState !== WebSocket.OPEN) return;
    switch (m.k) {
      case "host": return this.mark(ws, { host: m.on === true });
      case "busy": return this.mark(ws, { busy: this.member(String(m.by))?.id ?? "" });
      case "invite":
        this.sql("DELETE FROM invites WHERE by = ?", me.id);
        if (isHex(m.invite, 64)) this.sql("INSERT OR IGNORE INTO invites VALUES (?, ?, ?)", m.invite, me.id, Date.now() + INVITE_LIFE);
        return;
      case "approve": return this.approve(me, m);
      case "decline":
        this.sql("DELETE FROM requests WHERE id = ?", String(m.id));
        return this.changed();
      case "rename":
        if (!cleanName(m.name)) return;
        this.sql("UPDATE devices SET name = ? WHERE id = ?", cleanName(m.name), String(m.id));
        return this.changed();
      case "remove": return this.remove(String(m.id));
      case "link": return this.tell(ws, { k: "link", code: await this.directory().issue("link", 10, { group: this.group, by: me.id }) });
      case "to": return this.pass(ws, me, m);
    }
  }

  webSocketClose(ws) {
    const id = this.ctx.getTags(ws)[0];
    if (!this.exists || this.sockets(id).some((other) => other !== ws)) return;
    this.sql("UPDATE devices SET v = ?, seen = ? WHERE id = ?", ws.deserializeAttachment().v, Date.now(), id);
    this.changed(ws);
  }

  webSocketError(ws) { this.webSocketClose(ws); }

  // MARK: inside

  /** Every message costs the owner of the server a little. */
  isFlooding(ws) {
    const now = Date.now(), last = this.counts.get(ws);
    const count = last && now - last.since < WINDOW ? last : { since: now, n: 0 };
    this.counts.set(ws, count);
    return ++count.n > MOST_MESSAGES;
  }

  mark(ws, change) {
    ws.serializeAttachment({ ...ws.deserializeAttachment(), ...change });
    this.changed();
  }

  join({ id, key, name, kind, token }, by) {
    this.sql("INSERT INTO devices (id, key, name, kind, token, by) VALUES (?, ?, ?, ?, ?, ?)", id, key, name, kind, token, by);
  }

  /** The other devices check these signatures themselves. Checking here too keeps a stolen token from letting anyone in. */
  async approve(me, { id, adds }) {
    if (!Array.isArray(adds) || adds.length > MAX_DEVICES + 1 || !adds.some((add) => add?.id === id)) return;
    const group = this.group;
    for (const add of adds) if (!isHex(add?.id, 32) || !(await isSigned(`skiff2|add|${group}|${add.id}`, add.sig, me.key))) return;
    if (!this.exists || !this.member(me.id)) return; // removed while we checked
    this.expire();
    const waiting = this.one("SELECT * FROM requests WHERE id = ?", id);
    if (waiting && this.one("SELECT count(*) AS n FROM devices").n < MAX_DEVICES) {
      this.sql("DELETE FROM requests WHERE id = ?", id);
      this.join(waiting, me.id);
    }
    for (const add of adds) if (this.member(add.id)) this.sql("INSERT OR REPLACE INTO adds VALUES (?, ?, ?)", add.id, me.id, add.sig);
    this.changed();
  }

  async pass(ws, me, { to, body, sig, call }) {
    if (typeof body !== "string" || typeof sig !== "string" || to === me.id || !this.member(String(to))) return this.tell(ws, { k: "gone", to: String(to) });
    if (!this.sockets(to).length) return this.tell(ws, { k: "gone", to });
    const relay = call === true ? await this.relay() : null;
    if (relay) this.tell(ws, { k: "ice", ...relay });
    for (const peer of this.exists && this.member(me.id) ? this.sockets(to) : []) this.tell(peer, { k: "from", from: me.id, body, sig, ice: relay?.ice });
  }

  /** Calls that come at once share one login. */
  relay() {
    this.login ??= iceServers(this.env, this.ctx.storage.kv, this.group, (day) => this.directory().mayRelay(day)).finally(() => { this.login = null; });
    return this.login;
  }

  tell(ws, message) { if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(message)); }

  expire() {
    this.sql("DELETE FROM invites WHERE until < ?", Date.now());
    this.sql("DELETE FROM requests WHERE at < ?", Date.now() - REQUEST_LIFE);
  }

  devices(leaving) {
    return this.sql("SELECT id, key, name, kind, v, seen FROM devices ORDER BY rowid").map((device) => {
      const socket = this.sockets(device.id).find((ws) => ws !== leaving);
      return { ...device, host: false, busy: "", ...socket?.deserializeAttachment(), online: !!socket };
    });
  }

  /** Gives everyone the new state, and sends those away who no longer belong here. */
  changed(leaving) {
    if (!this.exists) return;
    this.expire();
    const devices = this.devices(leaving), adds = this.sql("SELECT * FROM adds");
    const requests = this.sql("SELECT id, key, name, kind, invite, proof FROM requests ORDER BY at");
    const passkeys = this.ctx.storage.kv.get("passkeys") ?? 0;
    for (const ws of this.ctx.getWebSockets()) {
      if (ws === leaving) continue;
      const id = this.ctx.getTags(ws)[0], me = this.member(id);
      if (me) this.tell(ws, { k: "state", self: id, by: me.by, devices, adds, requests, passkeys });
      else if (requests.some((request) => request.id === id)) this.tell(ws, { k: "state", pending: true });
      else ws.close(...REMOVED);
    }
  }
}
