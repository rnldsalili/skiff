// Introduces the devices of an account to each other. Their messages are signed, so this only passes them on.
import { bearer, hash, isHex, readDevice, same } from "./common.js";
import { readNewPasskey, readSignIn } from "./passkeys.js";

export { Directory } from "./directory.js";
export { Group } from "./group.js";

const HEADERS = { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Strict-Transport-Security": "max-age=31536000" };

class Refusal extends Error {
  constructor(status, reason) { super(reason); this.status = status; }
}

const reply = (status, body = {}) => new Response(status === 204 ? null : JSON.stringify(body), { status, headers: { ...HEADERS, "Content-Type": "application/json" } });
const check = (refused) => { if (refused) throw new Refusal(...refused); };

async function readBody(request) {
  const length = Number(request.headers.get("Content-Length") ?? NaN);
  if (!(length <= 16384)) throw new Refusal(413, "Something went wrong. Update Skiff and try again.");
  const body = await request.json().catch(() => null);
  if (!body || typeof body !== "object") throw new Refusal(400, "Something went wrong. Update Skiff and try again.");
  return body;
}

/** One home usually has a whole /64 of IPv6 addresses, so those count as one. */
function addressOf(request) {
  const address = request.headers.get("CF-Connecting-IP") ?? "";
  if (!address.includes(":")) return address;
  const [start, end = []] = address.split("::").map((part) => part.split(":").filter(Boolean));
  const zeros = Array(Math.max(0, 8 - start.length - end.length)).fill("0");
  return [...start, ...zeros, ...end].slice(0, 4).map((part) => parseInt(part, 16)).join(":");
}

async function deviceFrom(body) {
  return (await readDevice(body)) ?? check([400, "Something is wrong with this device. Update Skiff on it and try again."]);
}

async function answer(request, env) {
  const { method } = request, url = new URL(request.url);
  const [version, area, id, what] = url.pathname.split("/").slice(1);
  const directory = env.DIRECTORY.getByName("directory"), groupOf = (name) => env.GROUP.getByName(name);

  // Tells apps from before accounts to pair again.
  if (version === "mac" || version === "phone") return reply(401, { error: "Update Skiff on all your devices, then pair them again." });
  if (version !== "v2") return new Response("This page doesn’t exist.", { status: 404, headers: { ...HEADERS, "Content-Type": "text/plain; charset=utf-8" } });
  const address = addressOf(request);
  if (!(await env[method === "GET" ? "READS" : "LIMIT"].limit({ key: address })).success) throw new Refusal(429, "Too many tries. Wait a minute.");

  if (area === "groups" && isHex(id, 32)) {
    const group = groupOf(id);
    if (method === "GET" && what === "socket") return group.fetch(request);
    if (method === "DELETE" && !what) {
      if (!(await group.isMember(bearer(request)))) throw new Refusal(401, "This device was removed from your devices.");
      await group.destroy();
      return reply(204);
    }
    if (method === "POST" && !what) {
      const isOwner = !!env.SETUP && same(bearer(request), env.SETUP);
      if (!isOwner && env.SIGNUP !== "open") throw new Refusal(403, "This Skiff is private. Only its owner can create an account here.");
      const device = await deviceFrom(await readBody(request));
      if (!isOwner && !(await directory.mayCreate(address))) throw new Refusal(429, "Too many new accounts today. Try again tomorrow.");
      check(await group.create(id, device));
      return reply(201);
    }
    if (method === "POST" && what === "requests") {
      const body = await readBody(request), device = await deviceFrom(body);
      if (!isHex(body.invite, 64) || !isHex(body.proof, 64)) throw new Refusal(400, "The code is incomplete. Copy or scan it again.");
      check(await group.request(device, body.invite, body.proof));
      return reply(202);
    }
  }

  if (method === "GET" && area === "info") return reply(200, { open: env.SIGNUP === "open", operator: env.OPERATOR ?? "", contact: env.CONTACT ?? "" });
  if (method === "GET" && area === "joins") {
    const join = await directory.find("join", `${id}|${await hash(bearer(request))}`);
    return join ? reply(200, { group: join.group }) : reply(404, { error: "Not signed in yet" });
  }

  // From here on it is the account page that asks.
  const route = [method, area, ...(id === undefined ? [] : [id])].join(" ");
  const mine = async () => (await directory.find("session", bearer(request))) ?? check([401, "You were signed out. Sign in again."]);

  if (route === "POST session") {
    const link = await directory.take("link", String((await readBody(request)).code));
    if (!link) throw new Refusal(403, "This link was used already or is too old. Open the account page from Skiff again.");
    return reply(200, { session: await directory.issue("session", 15, link) });
  }
  if (route === "POST passkeys options") {
    const isNew = (await readBody(request)).purpose === "create", group = isNew ? (await mine()).group : "";
    const options = { challenge: await directory.issue("challenge", 5, { group }), rpId: url.hostname };
    return reply(200, isNew ? { ...options, user: (await hash(`skiff2|user|${group}`)).slice(0, 32), known: (await directory.passkeys(group)).map((p) => p.id) } : options);
  }
  if (route === "POST passkeys") {
    const { group, by } = await mine(), { challenge, passkey } = await readNewPasskey(await readBody(request), url).catch(refusePasskey);
    if ((await directory.take("challenge", challenge))?.group !== group) refusePasskey();
    if (!(await directory.addPasskey(group, by, passkey))) throw new Refusal(409, "This passkey can’t be added. Either it’s here already, or you have 10, which is the most.");
    await groupOf(group).setPasskeys((await directory.passkeys(group)).length);
    return reply(201);
  }
  if (route === "POST signin") {
    const body = await readBody(request), passkey = await directory.passkey(String(body.id));
    if (!passkey) throw new Refusal(403, "This passkey doesn’t work any more. Try another one, or pair this device with a code.");
    const { challenge, counter } = await readSignIn(body, passkey, url).catch(refusePasskey);
    if ((await directory.take("challenge", challenge))?.group !== "" || !(await directory.usePasskey(passkey.id, counter))) refusePasskey();
    return reply(200, { session: await directory.issue("session", 15, { group: passkey.group, by: passkey.by, passkey: passkey.id }) });
  }

  if (area === "account") {
    const { group } = await mine(), account = groupOf(group);
    if (route === "GET account") {
      const devices = (await account.account()) ?? check([401, "This account doesn’t exist any more."]);
      return reply(200, { devices, passkeys: await directory.passkeys(group) });
    }
    if (route === "DELETE account") return await account.destroy(), reply(204);
    if (route === "DELETE account devices") return await account.remove(String(what)), reply(204);
    if (route === "DELETE account passkeys") {
      await directory.removePasskey(group, String(what));
      await account.setPasskeys((await directory.passkeys(group)).length);
      return reply(204);
    }
    if (route === "POST account requests") {
      const device = await deviceFrom(await readBody(request));
      check(await account.request(device));
      await directory.issue("join", 60, { group }, `${device.id}|${device.token}`);
      return reply(202);
    }
  }
  throw new Refusal(404, "Not found");
}

function refusePasskey(error) {
  if (error) console.error(error);
  throw new Refusal(403, "This passkey was not accepted. Try again.");
}

export default {
  async fetch(request, env) {
    try {
      return await answer(request, env);
    } catch (error) {
      if (error instanceof Refusal) return reply(error.status, { error: error.message });
      console.error(error);
      return reply(500, { error: "Something went wrong on our side. Try again in a few minutes." });
    }
  },
};
