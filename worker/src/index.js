// Introduces one Mac to the device that controls it, called "phone" here even when it is another Mac. Messages between them are sealed end to end, so this only passes them on.
import { DurableObject } from "cloudflare:workers";

const same = (a, b) => {
  const [x, y] = [a, b].map((s) => new TextEncoder().encode(s));
  return x.byteLength === y.byteLength && crypto.subtle.timingSafeEqual(x, y);
};

export default {
  fetch(request, env) {
    const role = new URL(request.url).pathname.slice(1);
    if (role !== "mac" && role !== "phone") return new Response("Not found", { status: 404 });
    if (!env.ROOM || !same(request.headers.get("Authorization") ?? "", `Bearer ${env.ROOM}`)) {
      return new Response("Unauthorized", { status: 401 });
    }
    if (request.headers.get("Upgrade") !== "websocket") return new Response("Expected a WebSocket", { status: 426 });
    return env.SIGNAL.getByName("room").fetch(request);
  },
};

export class Signal extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    // Answers keepalives without waking the object, so an idle Mac costs nothing.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request) {
    const role = new URL(request.url).pathname.slice(1);
    const ice = role === "phone" ? await this.iceServers() : null;
    const { 0: client, 1: server } = new WebSocketPair();
    for (const old of this.ctx.getWebSockets(role)) old.close(4000, "Replaced by a newer connection");
    this.ctx.acceptWebSocket(server, [role]);
    if (role === "phone") {
      const macs = this.open("mac");
      for (const ws of [server, ...macs]) ws.send(JSON.stringify({ ice }));
      server.send(JSON.stringify({ mac: macs.length > 0 }));
    } else {
      const phones = this.open("phone");
      if (phones.length) server.send(JSON.stringify({ ice: await this.iceServers() }));
      for (const ws of phones) ws.send(JSON.stringify({ mac: true }));
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  webSocketMessage(ws, message) {
    if (typeof message !== "string" || message.length > 65536) return ws.close(1009, "Message too large");
    const to = this.ctx.getTags(ws)[0] === "mac" ? "phone" : "mac";
    for (const peer of this.open(to)) peer.send(message);
  }

  webSocketClose(ws) {
    if (this.ctx.getTags(ws)[0] !== "mac" || this.open("mac").some((other) => other !== ws)) return;
    for (const phone of this.open("phone")) phone.send(JSON.stringify({ mac: false }));
  }

  open(role) {
    return this.ctx.getWebSockets(role).filter((ws) => ws.readyState === WebSocket.OPEN);
  }

  // Relay logins last 24 h and are reused for 12 h, which saves a round trip on most connects.
  async iceServers() {
    const direct = [{ urls: ["stun:stun.cloudflare.com:3478"] }];
    if (!this.env.TURN_KEY_ID || !this.env.TURN_KEY_TOKEN) return direct;
    const saved = await this.ctx.storage.get("ice");
    if (saved?.key === this.env.TURN_KEY_ID && saved.until > Date.now()) return saved.servers;
    const url = `https://rtc.live.cloudflare.com/v1/turn/keys/${this.env.TURN_KEY_ID}/credentials/generate-ice-servers`;
    try {
      const res = await fetch(url, {
        method: "POST",
        headers: { Authorization: `Bearer ${this.env.TURN_KEY_TOKEN}`, "Content-Type": "application/json" },
        body: JSON.stringify({ ttl: 86400 }),
        signal: AbortSignal.timeout(3000),
      });
      if (!res.ok) throw new Error(`TURN login failed: HTTP ${res.status}`);
      const servers = [(await res.json()).iceServers].flat();
      await this.ctx.storage.put("ice", { key: this.env.TURN_KEY_ID, until: Date.now() + 43_200_000, servers });
      return servers;
    } catch (error) {
      console.error(error); // A direct connection may still work without the relay.
      return direct;
    }
  }
}
