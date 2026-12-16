// Latto poster lookup.
// GET /functions/v1/latto-posters?imdb=tt32321285            -> { imdb, poster, source }
// GET /functions/v1/latto-posters?imdb=tt32321285&width=300
// GET /functions/v1/latto-posters?diag=1                     -> which secret NAMES were found (never values)
//
// MoviePosterDB needs an API key and secret, which stay here on the server.
// They are read from this project's function secrets: any name containing
// MOVIEPOSTERDB / MOVIE_POSTER_DB / MPDB (…KEY and …SECRET). If MoviePosterDB has
// nothing, IMDb's own suggestion image is used so the app always gets a cover.
import { createHash } from "node:crypto";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
};

function findSecrets(): { keyName?: string; secretName?: string; key?: string; secret?: string } {
  const env = Deno.env.toObject();
  const names = Object.keys(env).filter((n) => /MOVIE_?POSTER_?DB|MPDB|POSTERDB/i.test(n));
  const keyName = names.find((n) => /KEY|TOKEN/i.test(n) && !/SECRET/i.test(n)) ?? names.find((n) => !/SECRET/i.test(n));
  const secretName = names.find((n) => /SECRET/i.test(n));
  return { keyName, secretName, key: keyName ? env[keyName] : undefined, secret: secretName ? env[secretName] : undefined };
}

async function fetchJSON(url: string, headers: Record<string, string> = {}, timeoutMs = 7000): Promise<{ status: number; body: any }> {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, { headers: { "User-Agent": "Latto/1.0", Accept: "application/json", ...headers }, signal: ctrl.signal });
    const text = await res.text();
    let body: any = null;
    try { body = JSON.parse(text); } catch { body = null; }
    return { status: res.status, body };
  } finally {
    clearTimeout(t);
  }
}

function firstPoster(body: any): string | undefined {
  if (!body) return;
  const list = body.posters ?? body.Posters ?? body.data ?? body.results ?? (Array.isArray(body) ? body : null);
  const pick = (p: any) => p?.image_location ?? p?.Url ?? p?.url ?? p?.imageurl ?? p?.image_url ?? p?.poster ?? p?.large ?? p?.original;
  if (Array.isArray(list)) for (const p of list) { const u = pick(p); if (typeof u === "string" && u.startsWith("http")) return u; }
  const direct = pick(body);
  return typeof direct === "string" && direct.startsWith("http") ? direct : undefined;
}

async function moviePosterDB(imdb: string, width: number, key: string, secret?: string): Promise<{ url?: string; status: number }> {
  const num = String(parseInt(imdb.replace(/^tt/, ""), 10));
  // Current API: bearer token. Older JSON API: api_key + 12-char md5 slice of secret+id.
  const attempts: [string, Record<string, string>][] = [
    [`https://api.movieposterdb.com/v1/imdb/${imdb}`, { Authorization: `Bearer ${key}` }],
    [`https://api.movieposterdb.com/v1/movies/imdb/${imdb}/posters`, { Authorization: `Bearer ${key}` }],
  ];
  if (secret) {
    const sig = createHash("md5").update(secret + num).digest("hex").substring(10, 22);
    attempts.push([`https://api.movieposterdb.com/json?imdb_code=${num}&api_key=${encodeURIComponent(key)}&secret=${sig}&width=${width}`, {}]);
  }
  let last = 0;
  for (const [url, headers] of attempts) {
    try {
      const r = await fetchJSON(url, headers, 3500);
      last = r.status;
      if (r.status === 200) { const u = firstPoster(r.body); if (u) return { url: u.replace(/^http:/, "https:"), status: 200 }; }
    } catch { /* try the next form */ }
  }
  return { status: last };
}

async function imdbImage(imdb: string): Promise<string | undefined> {
  try {
    const r = await fetchJSON(`https://v2.sg.media-imdb.com/suggestion/t/${imdb}.json`);
    const hit = (r.body?.d ?? []).find((x: any) => x?.id === imdb);
    const u: string | undefined = hit?.i?.imageUrl;
    // IMDb images take a size suffix: ._V1_SX600.jpg keeps them light on a phone.
    return u ? u.replace(/\._V1_.*\.jpg$/, "._V1_SX600.jpg") : undefined;
  } catch { return undefined; }
}

let mpdbDownUntil = 0;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  const url = new URL(req.url);
  const s = findSecrets();
  if (url.searchParams.get("diag") === "1") {
    return Response.json({ keyName: s.keyName ?? null, secretName: s.secretName ?? null, hasKey: !!s.key, hasSecret: !!s.secret }, { headers: cors });
  }
  const imdb = (url.searchParams.get("imdb") ?? "").trim();
  if (!/^tt\d{5,10}$/.test(imdb)) return Response.json({ error: "imdb must look like tt1234567" }, { status: 400, headers: cors });
  const width = Math.max(30, Math.min(300, Number(url.searchParams.get("width")) || 300));

  let poster: string | undefined;
  let source = "none";
  let mpdbStatus: number | null = null;
  if (s.key && Date.now() > mpdbDownUntil) {
    const r = await moviePosterDB(imdb, width, s.key, s.secret);
    mpdbStatus = r.status;
    // Its API host has been answering 521 (origin down); don't make every cover wait on it.
    if (!r.url && (r.status === 0 || r.status >= 500)) mpdbDownUntil = Date.now() + 10 * 60_000;
    if (r.url) { poster = r.url; source = "MoviePosterDB"; }
  }
  if (!poster) { poster = await imdbImage(imdb); if (poster) source = "IMDb"; }
  return Response.json({ imdb, poster: poster ?? null, source, mpdbStatus },
    { headers: { ...cors, "Cache-Control": "public, max-age=86400" } });
});
