const $ = (id) => document.getElementById(id);
const to64 = (buffer) => btoa(String.fromCharCode(...new Uint8Array(buffer))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=/g, "");
const from64 = (text) => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

let session = ""; // only in memory, so closing the page signs you out
let joining = null;

async function ask(method, path, body) {
  const headers = { ...(session && { Authorization: `Bearer ${session}` }), ...(body && { "Content-Type": "application/json" }) };
  const res = await fetch(`/v2/${path}`, { method, headers, body: body && JSON.stringify(body) }).catch(() => { throw new Error("Skiff’s service can’t be reached. Check your internet connection."); });
  const answer = await res.json().catch(() => ({}));
  if (res.ok) return answer;
  if (res.status === 401) session = "";
  throw new Error(answer.error ?? "Something went wrong. Try again.");
}

function show(title, lead, ...parts) {
  $("title").textContent = title;
  $("lead").textContent = lead;
  for (const id of ["check", "signin", "devices", "passkeys", "delete"]) $(id).hidden = !parts.includes(id);
}

/** Runs what a button does, once at a time, and says what went wrong. */
async function run(button, action) {
  $("problem").hidden = true;
  button.disabled = true;
  try {
    await action();
  } catch (error) {
    $("problem").textContent = error.name === "NotAllowedError" ? "That was cancelled, or took too long. Try again." : error.message;
    $("problem").hidden = false;
    if (!session && !$("devices").hidden) start();
    $("problem").scrollIntoView({ block: "center" });
  }
  button.disabled = false;
}

function element(tag, text, className = "") {
  const made = document.createElement(tag);
  made.textContent = text;
  made.className = className;
  return made;
}

// MARK: signing in

function start() {
  if (!joining) return show("Your account", "See your devices, and remove one you lost.", "signin");
  $("name").textContent = joining.name;
  $("nopasskey").textContent = "No passkey? Then use a code instead: choose Pair a Device in Skiff on a device you already use.";
  show("Add this device", "Sign in to find your account. Then a device you already use has to approve this one.", "check", "signin");
}

async function signIn() {
  if (!window.PublicKeyCredential) throw new Error("This browser can’t use passkeys. Try Safari or Chrome.");
  const { challenge, rpId } = await ask("POST", "passkeys/options", { purpose: "get" });
  const { rawId, response } = await navigator.credentials.get({ publicKey: { challenge: from64(challenge), rpId, userVerification: "required" } });
  const answer = { id: to64(rawId), clientDataJSON: to64(response.clientDataJSON), authenticatorData: to64(response.authenticatorData), signature: to64(response.signature) };
  session = (await ask("POST", "signin", answer)).session;
  if (!joining) return manage();
  await ask("POST", "account/requests", joining);
  session = "";
  show("Almost done", `Skiff now asks about “${joining.name}” on the devices you already use. Approve it there if both devices show the same code. You can close this page.`);
  $("title").focus();
}

// MARK: managing

function row(title, detail, question, remove, isLast = false) {
  const item = document.createElement("li"), text = document.createElement("div"), buttons = element("span", "", "row");
  text.append(element("b", title), element("span", detail, "small"));
  const first = element("button", "Remove", "quiet"), yes = element("button", "Remove", "danger"), no = element("button", "Keep", "quiet");
  first.setAttribute("aria-label", `Remove ${title}`);
  yes.setAttribute("aria-label", `Yes, remove ${title}`);
  first.onclick = () => { text.lastChild.textContent = question; buttons.replaceChildren(yes, no); no.focus(); };
  no.onclick = () => { text.lastChild.textContent = detail; buttons.replaceChildren(first); first.focus(); };
  yes.onclick = () => run(yes, async () => { await remove(); await (isLast ? gone() : manage()); });
  buttons.append(first);
  item.append(text, buttons);
  return item;
}

const day = (time) => new Date(time).toLocaleDateString(undefined, { day: "numeric", month: "long", year: "numeric" });

function gone() {
  session = "";
  show("Your account is gone", "Its devices, passkeys and everything else about it were deleted.");
  $("title").focus();
}

async function manage() {
  const { devices, passkeys } = await ask("GET", "account");
  $("devicelist").replaceChildren(...devices.map(({ id, name, kind, online, seen }) => row(
    name,
    `${kind === "mac" ? "Mac" : "Android"} · ${online ? "Online" : seen ? `Last online ${day(seen)}` : "Not connected yet"}`,
    devices.length === 1 ? "This is your last device, so this deletes the whole account."
      : `It can’t connect any more until you pair it again.${passkeys.some((p) => p.by === id) ? " The passkeys that you added on it stop working too." : ""}`,
    () => ask("DELETE", `account/devices/${id}`),
    devices.length === 1,
  )));
  $("passkeylist").replaceChildren(...passkeys.map(({ id, at, by }) => row(`Added ${day(at)}`, `From ${devices.find((d) => d.id === by)?.name ?? "a removed device"}`, "You can’t sign in with it any more.", () => ask("DELETE", `account/passkeys/${id}`))));
  show("Your account", "See your devices, and remove one you lost.", "devices", "passkeys", "delete");
}

async function addPasskey() {
  if (!window.PublicKeyCredential) throw new Error("This browser can’t use passkeys. Try Safari or Chrome.");
  const { challenge, rpId, user, known } = await ask("POST", "passkeys/options", { purpose: "create" });
  const made = await navigator.credentials.create({
    publicKey: {
      challenge: from64(challenge),
      rp: { id: rpId, name: "Skiff" },
      user: { id: new TextEncoder().encode(user), name: "Skiff", displayName: "Skiff" },
      pubKeyCredParams: [{ type: "public-key", alg: -7 }, { type: "public-key", alg: -257 }],
      authenticatorSelection: { residentKey: "required", requireResidentKey: true, userVerification: "required" },
      excludeCredentials: known.map((id) => ({ type: "public-key", id: from64(id) })),
    },
  }).catch((error) => { throw error.name === "InvalidStateError" ? new Error("This device already has a passkey for your account.") : error; });
  const { response } = made, key = response.getPublicKey();
  if (!key) throw new Error("This kind of passkey doesn’t work here. Try another browser or device.");
  await ask("POST", "passkeys", {
    id: to64(made.rawId), alg: response.getPublicKeyAlgorithm(), publicKey: to64(key),
    clientDataJSON: to64(response.clientDataJSON), authenticatorData: to64(response.getAuthenticatorData()),
  });
  await manage();
}

const askToDelete = (on) => { $("confirm").hidden = !on; $("ask").hidden = on; $("word").value = ""; $("really").disabled = true; $(on ? "word" : "ask").focus(); };
$("use").onclick = () => run($("use"), signIn);
$("add").onclick = () => run($("add"), addPasskey);
$("ask").onclick = () => askToDelete(true);
$("keep").onclick = () => askToDelete(false);
$("word").oninput = () => { $("really").disabled = $("word").value.trim().toLowerCase() !== "delete"; };
$("confirm").onsubmit = (event) => {
  event.preventDefault();
  run($("really"), async () => { await ask("DELETE", "account"); gone(); });
};

// The apps open this page with what it needs behind the #, which browsers never send to a server.
const given = new URLSearchParams(location.hash.slice(1));
history.replaceState(null, "", location.pathname);
if (given.has("join")) {
  try {
    const { id, key, name, kind, token } = JSON.parse(new TextDecoder().decode(from64(given.get("join"))));
    if (!/^[0-9a-f]{32}$/.test(id) || typeof name !== "string") throw new Error();
    joining = { id, key, name: name.slice(0, 80), kind, token };
  } catch {
    $("problem").textContent = "This link is incomplete. Go back to Skiff and open it again.";
    $("problem").hidden = false;
  }
}
start();
if (given.has("link")) {
  run($("use"), async () => { session = (await ask("POST", "session", { code: given.get("link") })).session; await manage(); });
}
