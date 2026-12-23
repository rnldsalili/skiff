const bytes = (text) => new TextEncoder().encode(text);
const hex = (buffer) => [...new Uint8Array(buffer)].map((b) => b.toString(16).padStart(2, "0")).join("");

export const isHex = (value, length) => typeof value === "string" && value.length === length && /^[0-9a-f]+$/.test(value);
export const hash = async (data) => hex(await crypto.subtle.digest("SHA-256", typeof data === "string" ? bytes(data) : data));
export const random = () => crypto.getRandomValues(new Uint8Array(32)).toBase64({ alphabet: "base64url", omitPadding: true });
export const bearer = (request) => request.headers.get("Authorization")?.match(/^Bearer (.{1,200})$/)?.[1] ?? "";

export const same = (a, b) => {
  const [x, y] = [a, b].map(bytes);
  return x.byteLength === y.byteLength && crypto.subtle.timingSafeEqual(x, y);
};

export const SIGNED_OUT = [401, "You were signed out. Sign in again."];

/** Fits a name for showing, or returns "" when nothing readable is left. */
export const cleanName = (name) => (typeof name === "string" ? [...name.replace(/\p{C}/gu, "").trim()].slice(0, 40).join("").trim() : "");

const P256 = { name: "ECDSA", namedCurve: "P-256" };

/** Checks what a device says about itself. Returns null when something is wrong with it. */
export async function readDevice({ id, key, name, kind, token } = {}) {
  name = cleanName(name);
  if (!isHex(id, 32) || !isHex(token, 64) || !name || !["mac", "android"].includes(kind) || typeof key !== "string" || key.length !== 88) return null;
  try {
    const raw = Uint8Array.fromBase64(key);
    if (raw.length !== 65 || !(await hash(raw)).startsWith(id)) return null;
    await crypto.subtle.importKey("raw", raw, P256, false, ["verify"]);
  } catch {
    return null;
  }
  return { id, key, name, kind, token };
}

/** Whether a device signed this text with the key it is known by. */
export async function isSigned(text, signature, key) {
  try {
    const known = await crypto.subtle.importKey("raw", Uint8Array.fromBase64(key), P256, false, ["verify"]);
    return await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, known, rawSignature(Uint8Array.fromBase64(signature)), bytes(text));
  } catch {
    return false;
  }
}

/** Web Crypto wants both numbers of a signature at 32 bytes each, everyone else sends them as DER. Throws on anything else. */
export function rawSignature(der) {
  const raw = new Uint8Array(64);
  let at = 2;
  if (der[0] !== 0x30 || der[1] !== der.length - 2) throw new Error("Not a signature");
  for (const end of [32, 64]) {
    const length = der[at + 1];
    const number = der.subarray(at + 2, at + 2 + length);
    if (der[at] !== 0x02 || !length || number.length !== length) throw new Error("Not a signature");
    const digits = number.subarray(Math.max(0, length - 32));
    if (number.subarray(0, length - digits.length).some((b) => b)) throw new Error("Not a signature");
    raw.set(digits, end - digits.length);
    at += 2 + length;
  }
  if (at !== der.length) throw new Error("Not a signature");
  return raw;
}
