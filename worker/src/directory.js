// What belongs to no single account, or leads to one: passkeys, one-time codes and today's sign-ups.
import { DurableObject } from "cloudflare:workers";
import { hash, random, SIGNED_OUT } from "./common.js";

const SIGNUPS_PER_ADDRESS = 5;

export class Directory extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql('CREATE TABLE IF NOT EXISTS passkeys (id TEXT PRIMARY KEY, "group" TEXT, key TEXT, alg INTEGER, counter INTEGER, at INTEGER, by TEXT)');
    // Codes are stored as hashes. "by" is the device that a code or passkey goes back to, "passkey" the one that opened a session.
    this.sql('CREATE TABLE IF NOT EXISTS codes (kind TEXT, code TEXT, "group" TEXT, by TEXT, passkey TEXT, until INTEGER, PRIMARY KEY (kind, code))');
    this.sql("CREATE INDEX IF NOT EXISTS codes_until ON codes (until)");
    this.sql("CREATE TABLE IF NOT EXISTS signups (day INTEGER, address TEXT)");
    this.sql("CREATE TABLE IF NOT EXISTS relays (day INTEGER PRIMARY KEY, count INTEGER)");
  }

  sql(query, ...values) { return this.ctx.storage.sql.exec(query, ...values).toArray(); }

  /** Counts a new account. Returns false once there were too many today. */
  mayCreate(address) {
    const day = Math.floor(Date.now() / 86_400_000);
    this.sql("DELETE FROM signups WHERE day != ?", day);
    const [{ all, mine }] = this.sql('SELECT count(*) AS "all", coalesce(sum(address = ?), 0) AS mine FROM signups', address);
    if (all >= Number(this.env.SIGNUPS_PER_DAY || 100) || mine >= SIGNUPS_PER_ADDRESS) return false;
    this.sql("INSERT INTO signups VALUES (?, ?)", day, address);
    return true;
  }

  /** Counts a relay login for the whole server. Returns false once there were too many today. */
  mayRelay(day) {
    this.sql("DELETE FROM relays WHERE day != ?", day);
    const [{ count }] = this.sql("INSERT INTO relays VALUES (?, 1) ON CONFLICT (day) DO UPDATE SET count = count + 1 RETURNING count", day);
    return count <= Number(this.env.RELAY_HOURS_IN_TOTAL || 50);
  }

  // MARK: codes that work for a while

  async issue(kind, minutes, { group = "", by = "", passkey = "" } = {}, code = random()) {
    const hashed = await hash(code);
    this.sql("DELETE FROM codes WHERE until < ?", Date.now());
    this.sql("INSERT OR REPLACE INTO codes VALUES (?, ?, ?, ?, ?, ?)", kind, hashed, group, by, passkey, Date.now() + minutes * 60_000);
    return code;
  }

  async find(kind, code) {
    return this.sql('SELECT "group", by, passkey FROM codes WHERE kind = ? AND code = ? AND until > ?', kind, await hash(code), Date.now())[0];
  }

  /** Like find, but the code stops working. */
  async take(kind, code) {
    return this.sql('DELETE FROM codes WHERE kind = ? AND code = ? AND until > ? RETURNING "group", by', kind, await hash(code), Date.now())[0];
  }

  // MARK: passkeys

  passkey(id) { return this.sql("SELECT * FROM passkeys WHERE id = ?", id)[0]; }
  passkeys(group) { return this.sql('SELECT id, at, by FROM passkeys WHERE "group" = ? ORDER BY at', group); }

  /** Checks the session here, because the device can be removed while its browser is still answering. Returns [status, reason] if it refuses. */
  async addPasskey(code, { id, key, alg, counter }) {
    const session = await this.find("session", code);
    if (!session) return SIGNED_OUT;
    const { group, by } = session;
    if (this.passkey(id) || this.passkeys(group).length >= 10) return [409, "This passkey can’t be added. Either it’s here already, or you have 10, which is the most."];
    this.sql("INSERT INTO passkeys VALUES (?, ?, ?, ?, ?, ?, ?)", id, group, key, alg, counter, Date.now(), by);
  }

  /** A counter that does not go up means that somebody copied the passkey. */
  usePasskey(id, counter) {
    return this.sql("UPDATE passkeys SET counter = ?1 WHERE id = ?2 AND (counter < ?1 OR (counter = 0 AND ?1 = 0)) RETURNING id", counter, id).length > 0;
  }

  /** Also ends the sessions that it opened. */
  removePasskey(group, id) {
    this.sql('DELETE FROM passkeys WHERE "group" = ? AND id = ?', group, id);
    this.sql('DELETE FROM codes WHERE "group" = ? AND passkey = ?', group, id);
  }

  /** Forgets a whole account, or everything that goes back to one of its devices. Returns how many passkeys are left. */
  forget(group, by) {
    for (const table of ["passkeys", "codes"]) this.sql(`DELETE FROM ${table} WHERE "group" = ?1 AND (?2 IS NULL OR by = ?2)`, group, by ?? null);
    return this.passkeys(group).length;
  }
}
