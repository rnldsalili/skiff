const $ = (id) => document.getElementById(id);
const read = async (path) => { const res = await fetch(path).catch(() => null); return res?.ok ? res.json().catch(() => null) : null; };

const [info, releases] = await Promise.all([read("/v2/info"), $("downloads") && read("/releases.json")]);
if (info?.operator && $("who")) $("who").textContent = `${info.operator}.${info.contact ? ` Contact: ${info.contact}` : ""}`;
if ($("private")) $("private").hidden = info?.open !== false;

if (releases) {
  const versions = [];
  for (const [id, name] of [["mac", "Mac"], ["android", "Android"]]) {
    const release = releases[id];
    if (!release) continue;
    $(id).href = release.url;
    $(id).hidden = false;
    versions.push(`${name} ${release.version}`);
  }
  $("versions").textContent = `${versions.join(" · ")}. Needs macOS 15 or Android 11, or newer.`;
  $("downloads").hidden = false;
}
