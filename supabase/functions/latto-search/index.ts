// Latto search aggregator.
// GET /functions/v1/latto-search?q=<query>
// Fans out to API-friendly torrent indexes, normalises the results, de-duplicates
// by info-hash, sorts by seeders, and caches each query for 10 minutes in
// public.latto_search_cache. ext.to is scraped on-device (Cloudflare blocks
// server-side fetches), so it is not queried here.
import { createClient } from "npm:@supabase/supabase-js@2";

type Result = {
  infoHash: string;
  name: string;
  sizeBytes: number;
  seeders: number;
  leechers: number;
  source: string;
  addedUnix: number | null;
  magnet: string;
};

const TRACKERS = [
  "udp://tracker.opentrackr.org:1337/announce",
  "udp://open.stealth.si:80/announce",
  "udp://tracker.torrent.eu.org:451/announce",
  "udp://exodus.desync.com:6969/announce",
  "udp://explodie.org:6969/announce",
  "udp://tracker.openbittorrent.com:6969/announce",
  "https://tracker.opentrackr.org:443/announce",
];

const CACHE_TTL_MS = 10 * 60 * 1000;
const CACHE_VERSION = "v2:"; // bump when filtering changes so old cached lists aren't served
const UA = "Mozilla/5.0 (Latto search; +https://github.com)";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
};

export function magnetFor(hash: string, name: string): string {
  const tr = TRACKERS.map((t) => "&tr=" + encodeURIComponent(t)).join("");
  return `magnet:?xt=urn:btih:${hash.toLowerCase()}&dn=${encodeURIComponent(name)}${tr}`;
}

async function fetchText(url: string, timeoutMs = 8000): Promise<string> {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, { headers: { "User-Agent": UA }, signal: ctrl.signal });
    if (!res.ok) throw new Error(`${url} -> ${res.status}`);
    return await res.text();
  } finally {
    clearTimeout(t);
  }
}

async function torrentsCsv(q: string): Promise<Result[]> {
  const txt = await fetchText(`https://torrents-csv.com/service/search?q=${encodeURIComponent(q)}&size=60`);
  const json = JSON.parse(txt);
  return (json.torrents ?? []).map((t: any) => ({
    infoHash: String(t.infohash).toLowerCase(),
    name: String(t.name),
    sizeBytes: Number(t.size_bytes) || 0,
    seeders: Number(t.seeders) || 0,
    leechers: Number(t.leechers) || 0,
    source: "Torrents-CSV",
    addedUnix: Number(t.created_unix) || null,
    magnet: magnetFor(t.infohash, t.name),
  }));
}

async function apibay(q: string): Promise<Result[]> {
  const txt = await fetchText(`https://apibay.org/q.php?q=${encodeURIComponent(q)}`);
  const json = JSON.parse(txt);
  if (!Array.isArray(json)) return [];
  return json
    .filter((t: any) => t.info_hash && !/^0+$/.test(t.info_hash))
    .map((t: any) => ({
      infoHash: String(t.info_hash).toLowerCase(),
      name: String(t.name),
      sizeBytes: Number(t.size) || 0,
      seeders: Number(t.seeders) || 0,
      leechers: Number(t.leechers) || 0,
      source: "TPB",
      addedUnix: Number(t.added) || null,
      magnet: magnetFor(t.info_hash, t.name),
    }));
}

function decodeXml(s: string): string {
  return s
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(Number(n)))
    .replace(/&quot;/g, '"').replace(/&apos;/g, "'")
    .replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
}

function parseSize(s: string): number {
  const m = /([\d.]+)\s*(B|KiB|MiB|GiB|TiB|KB|MB|GB|TB)/i.exec(s);
  if (!m) return 0;
  const units: Record<string, number> = { b: 1, kib: 1024, mib: 1024 ** 2, gib: 1024 ** 3, tib: 1024 ** 4, kb: 1e3, mb: 1e6, gb: 1e9, tb: 1e12 };
  return Math.round(parseFloat(m[1]) * (units[m[2].toLowerCase()] ?? 1));
}

async function nyaa(q: string): Promise<Result[]> {
  const xml = await fetchText(`https://nyaa.si/?page=rss&q=${encodeURIComponent(q)}`);
  const items = xml.split("<item>").slice(1);
  return items.map((it) => {
    const tag = (n: string) => {
      const m = new RegExp(`<${n}>([\\s\\S]*?)</${n}>`).exec(it);
      return m ? decodeXml(m[1].trim()) : "";
    };
    const name = tag("title");
    const hash = tag("nyaa:infoHash").toLowerCase();
    const date = Date.parse(tag("pubDate"));
    return {
      infoHash: hash,
      name,
      sizeBytes: parseSize(tag("nyaa:size")),
      seeders: Number(tag("nyaa:seeders")) || 0,
      leechers: Number(tag("nyaa:leechers")) || 0,
      source: "Nyaa",
      addedUnix: Number.isFinite(date) ? Math.floor(date / 1000) : null,
      magnet: magnetFor(hash, name),
    };
  }).filter((r) => /^[0-9a-f]{40}$/.test(r.infoHash));
}

// Never streamable, and in torrent search usually malware bait ("Show S01E08 1080p.exe").
const JUNK = /\.(exe|scr|bat|cmd|msi|lnk|apk|dmg|pkg|zip|rar|7z|iso|js|vbs)\s*$|password|keygen|crack/i;

export function merge(lists: Result[][]): Result[] {
  const byHash = new Map<string, Result>();
  for (const list of lists) {
    for (const r of list) {
      if (JUNK.test(r.name)) continue;
      const prev = byHash.get(r.infoHash);
      if (!prev) byHash.set(r.infoHash, r);
      else if (r.seeders > prev.seeders) byHash.set(r.infoHash, { ...r, source: `${prev.source}, ${r.source}` });
      else prev.source = prev.source.includes(r.source) ? prev.source : `${prev.source}, ${r.source}`;
    }
  }
  return [...byHash.values()].sort((a, b) => b.seeders - a.seeders).slice(0, 100);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  const url = new URL(req.url);
  const q = (url.searchParams.get("q") ?? "").trim().slice(0, 120);
  if (q.length < 2) {
    return Response.json({ error: "Query must be at least 2 characters." }, { status: 400, headers: cors });
  }
  const key = CACHE_VERSION + q.toLowerCase().replace(/\s+/g, " ");
  const supabase = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

  const { data: cached } = await supabase
    .from("latto_search_cache").select("results, fetched_at").eq("query_key", key).maybeSingle();
  if (cached && Date.now() - Date.parse(cached.fetched_at) < CACHE_TTL_MS) {
    return Response.json({ query: q, cached: true, results: cached.results, errors: [] }, { headers: cors });
  }

  const sources: [string, (q: string) => Promise<Result[]>][] = [
    ["Torrents-CSV", torrentsCsv], ["TPB", apibay], ["Nyaa", nyaa],
  ];
  const settled = await Promise.allSettled(sources.map(([, f]) => f(q)));
  const errors: string[] = [];
  const lists: Result[][] = [];
  settled.forEach((s, i) => {
    if (s.status === "fulfilled") lists.push(s.value);
    else errors.push(`${sources[i][0]}: ${String(s.reason).slice(0, 120)}`);
  });
  const results = merge(lists);
  if (lists.length > 0) {
    await supabase.from("latto_search_cache").upsert({ query_key: key, results, fetched_at: new Date().toISOString() });
  }
  return Response.json({ query: q, cached: false, results, errors }, { headers: cors });
});
