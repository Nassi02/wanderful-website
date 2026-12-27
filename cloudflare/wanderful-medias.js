// Wanderful médias : fichiers des posts (bucket R2 privé), servis et déposés ici.
// Lecture publique d'un fichier dont on connaît l'adresse ; dépôt réservé aux comptes de l'espace client.
const SUPA = "https://gafikuyoczmwdhztgckj.supabase.co";
const PUB = "sb_publishable_VGmuYmoeTAoR53GjOxQPpA_PGxmgoeG"; // clé publique du site, pas un secret
const PRE = "/storage/v1/object/public/content/";
const MAX_FILE = 52428800;            // 50 Mo par fichier
const MAX_TOTAL = 9000000000;         // on s'arrête avant les 10 Go gratuits
const WARN_TOTAL = 8000000000;        // alerte Telegram à partir d'ici
const TYPES = /^(video|image)\/[\w.+-]+$|^application\/(pdf|octet-stream)$/;
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Methods": "GET, HEAD, PUT, POST, OPTIONS", "Access-Control-Allow-Headers": "authorization, content-type, range, x-cache-control", "Access-Control-Expose-Headers": "content-length, content-range, etag", "Access-Control-Max-Age": "86400" };
const json = (o, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" } });

function key(p) {
  let k; try { k = decodeURIComponent(p); } catch { return null; }
  return /^[0-9a-f-]{36}\/[^\\\x00-\x1f]{1,400}$/i.test(k) && !k.split("/").some(x => x === "" || x === "." || x === "..") ? k : null;
}
async function rpc(fn, req, args) {
  const r = await fetch(SUPA + "/rest/v1/rpc/" + fn, { method: "POST", headers: { Authorization: req.headers.get("Authorization") || "", apikey: PUB, "Content-Type": "application/json" }, body: JSON.stringify(args || {}) });
  return r.ok ? r.json().catch(() => null) : null;
}
const signed = req => /^Bearer ey/.test(req.headers.get("Authorization") || "");
const agency = async req => signed(req) && await rpc("is_agency", req) === true;
// Effacement demandé par la base de données, avec un ticket à usage unique (table media_trash)
async function ticket(k, t, fini) {
  const r = await fetch(SUPA + "/rest/v1/rpc/media_ticket", { method: "POST", headers: { apikey: PUB, "Content-Type": "application/json" }, body: JSON.stringify({ p_path: k, p_ticket: t, p_fini: fini }) });
  return r.ok && await r.json().catch(() => false) === true;
}
async function usage(env) {
  let bytes = 0, files = 0, cursor;
  do { const l = await env.MEDIAS.list({ limit: 1000, cursor }); for (const o of l.objects) { bytes += o.size; files++; } cursor = l.truncated ? l.cursor : null; } while (cursor);
  return { bytes, files, max: MAX_TOTAL };
}
function heads(o) {
  const h = new Headers(CORS); o.writeHttpMetadata(h);
  if (!h.get("Content-Type")) h.set("Content-Type", "application/octet-stream");
  if (!h.get("Cache-Control")) h.set("Cache-Control", "public, max-age=3600");
  h.set("ETag", o.httpEtag); h.set("Last-Modified", o.uploaded.toUTCString()); h.set("Accept-Ranges", "bytes");
  h.set("X-Content-Type-Options", "nosniff"); h.set("X-Robots-Tag", "noindex");
  return h;
}
async function read(req, env, k) {
  if (req.method === "HEAD") {
    const o = await env.MEDIAS.head(k); if (!o) return new Response(null, { status: 404, headers: CORS });
    const h = heads(o); h.set("Content-Length", String(o.size)); return new Response(null, { headers: h });
  }
  const rg = /^bytes=(\d*)-(\d*)$/.exec(req.headers.get("Range") || ""); let range;
  if (rg && (rg[1] || rg[2])) range = rg[1] === "" ? { suffix: +rg[2] } : rg[2] === "" ? { offset: +rg[1] } : { offset: +rg[1], length: +rg[2] - +rg[1] + 1 };
  let o;
  try { o = await env.MEDIAS.get(k, { range, onlyIf: { etagDoesNotMatch: (req.headers.get("If-None-Match") || "").replace(/^W\/|"/g, "") || undefined } }); }
  catch (e) { if (!range) throw e; return new Response(null, { status: 416, headers: CORS }); }
  if (!o) return json({ error: "Fichier introuvable" }, 404);
  const h = heads(o);
  if (!o.body) return new Response(null, { status: 304, headers: h });
  if (!range) { h.set("Content-Length", String(o.size)); return new Response(o.body, { headers: h }); }
  const a = range.suffix != null ? Math.max(0, o.size - range.suffix) : range.offset;
  const n = Math.min(range.length ?? o.size, o.size - a);
  h.set("Content-Range", `bytes ${a}-${a + n - 1}/${o.size}`); h.set("Content-Length", String(n));
  return new Response(o.body, { status: 206, headers: h });
}
async function room(req, env, k, size) {
  const [u, old] = await Promise.all([usage(env), env.MEDIAS.head(k)]);
  const total = u.bytes - (old ? old.size : 0) + size;
  if (total > WARN_TOTAL) await rpc("tg_alerte_medias", req).catch(() => {});
  return total <= MAX_TOTAL;
}
export default {
  async fetch(req, env) {
    try {
      const url = new URL(req.url);
      if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
      if (url.pathname === "/usage" && req.method === "GET") {
        return await agency(req) ? json(await usage(env)) : json({ error: "Refusé" }, 403);
      }
      if (!url.pathname.startsWith(PRE)) return json({ error: "Introuvable" }, 404);
      const k = key(url.pathname.slice(PRE.length)); if (!k) return json({ error: "Adresse invalide" }, 400);
      if (req.method === "GET" || req.method === "HEAD") return await read(req, env, k);
      if (req.method === "DELETE") {
        const t = req.headers.get("x-ticket") || "";
        if (!/^[0-9a-f-]{36}$/.test(t) || !await ticket(k, t, false)) return json({ error: "Refusé" }, 403);
        await env.MEDIAS.delete([k, k + ".thumb.jpg"]);
        await ticket(k, t, true);
        return json({ ok: true });
      }
      if (req.method !== "PUT" && req.method !== "POST") return json({ error: "Méthode refusée" }, 405);

      if (!signed(req)) return json({ error: "Session expirée" }, 401);
      const droit = await rpc("media_put_ok", req, { p_path: k });
      if (droit === null) return json({ error: "Session expirée" }, 401);
      if (droit !== true) return json({ error: "Refusé" }, 403);

      let body = req.body, size = Number(req.headers.get("Content-Length")), type = req.headers.get("Content-Type") || "application/octet-stream", cc = req.headers.get("x-cache-control") || "public, max-age=3600";
      if (req.method === "POST") {       // copie depuis l'ancien rangement : agence seulement
        if (!await agency(req)) return json({ error: "Refusé" }, 403);
        const src = await fetch(SUPA + PRE + k.split("/").map(encodeURIComponent).join("/"), { headers: { "Accept-Encoding": "identity" } });
        if (!src.ok) return json({ error: "Source " + src.status }, 502);
        body = src.body; size = Number(src.headers.get("Content-Length")); type = src.headers.get("Content-Type") || type;
      }
      type = type.split(";")[0].trim().toLowerCase();
      if (!TYPES.test(type) || type === "image/svg+xml") return json({ error: "Type de fichier refusé" }, 415);
      if (!Number.isFinite(size) || !body) return json({ error: "Fichier vide" }, 411);
      if (size > MAX_FILE) return json({ error: "Fichier trop lourd" }, 413);
      if (!await room(req, env, k, size)) return json({ error: "Espace plein" }, 507);
      const o = await env.MEDIAS.put(k, body, { httpMetadata: { contentType: type, cacheControl: /^[\w=, -]{1,80}$/.test(cc) ? cc : "public, max-age=3600" } });
      return json({ ok: true, size: o.size, etag: o.etag });
    } catch (e) { return json({ error: "Erreur du serveur" }, 500); }
  }
};
