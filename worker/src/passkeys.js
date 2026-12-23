// Checks what a browser says about a passkey, as in https://www.w3.org/TR/webauthn-3/#sctn-rp-operations
import { hash, rawSignature } from "./common.js";

const ALGORITHMS = {
  "-7": { name: "ECDSA", namedCurve: "P-256", hash: "SHA-256" },
  "-257": { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, // Windows Hello on older computers
};
const PRESENT = 0x01, VERIFIED = 0x04, HAS_KEY = 0x40;
const url64 = { alphabet: "base64url" };
const from64 = (text) => Uint8Array.fromBase64(text, url64);
const importKey = (key, alg) => crypto.subtle.importKey("spki", from64(key), ALGORITHMS[alg], false, ["verify"]);

/** Returns the challenge and the signed facts, or throws. `site` is the URL of the page, seen from here. */
async function read({ clientDataJSON, authenticatorData }, type, site) {
  const client = JSON.parse(new TextDecoder().decode(from64(clientDataJSON)));
  const data = from64(authenticatorData);
  if (client.type !== type || client.origin !== site.origin || client.crossOrigin === true) throw new Error("Made for another page");
  if (data.length < 37 || data.subarray(0, 32).toHex() !== (await hash(site.hostname))) throw new Error("Made for another site");
  if (!(data[32] & PRESENT) || !(data[32] & VERIFIED)) throw new Error("The person was not verified");
  return { challenge: String(client.challenge), data, counter: new DataView(data.buffer, data.byteOffset).getUint32(33) };
}

/** A new passkey. Throws when something about it is wrong. */
export async function readNewPasskey(answer, site) {
  const { challenge, data, counter } = await read(answer, "webauthn.create", site);
  const { id, publicKey, alg } = answer;
  if (!(data[32] & HAS_KEY) || data.length < 55) throw new Error("No key");
  const known = data.subarray(55, 55 + ((data[53] << 8) | data[54])).toBase64({ ...url64, omitPadding: true });
  if (known !== id || !ALGORITHMS[alg]) throw new Error("Not the key that was made");
  await importKey(publicKey, alg);
  return { challenge, passkey: { id, key: publicKey, alg, counter } };
}

/** A sign-in with a passkey we know. Throws when something about it is wrong. */
export async function readSignIn(answer, passkey, site) {
  const { challenge, data, counter } = await read(answer, "webauthn.get", site);
  const signed = new Uint8Array([...data, ...new Uint8Array(await crypto.subtle.digest("SHA-256", from64(answer.clientDataJSON)))]);
  const signature = from64(answer.signature);
  const isRight = await crypto.subtle.verify(ALGORITHMS[passkey.alg], await importKey(passkey.key, passkey.alg), passkey.alg === -7 ? rawSignature(signature) : signature, signed);
  if (!isRight) throw new Error("Wrong signature");
  return { challenge, counter };
}
