-- Latto backend (Supabase project "kazaa"). Tables are prefixed latto_ because the
-- project is shared with other apps.
create table if not exists public.latto_featured (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  subtitle text not null default '',
  magnet text not null,
  poster_url text,
  size_bytes bigint,
  sort int not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.latto_featured enable row level security;
create policy "latto_featured public read" on public.latto_featured for select to anon, authenticated using (active);

create table if not exists public.latto_search_cache (
  query_key text primary key,
  results jsonb not null,
  fetched_at timestamptz not null default now()
);
alter table public.latto_search_cache enable row level security;
-- No policies: only the latto-search edge function (service role) touches the cache.

-- Seed rows (Blender open movies, the WebTorrent demo set) were inserted with this migration;
-- see the live table for the exact magnets.
