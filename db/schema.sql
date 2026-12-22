-- NexPanel schema (PostgreSQL 17). Idempotent.
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE TABLE IF NOT EXISTS users (
  id bigserial PRIMARY KEY,
  username text NOT NULL UNIQUE,
  password_hash text NOT NULL,
  role text NOT NULL CHECK (role IN ('admin','reseller')),
  credits numeric(12,2) NOT NULL DEFAULT 0 CHECK (credits >= 0),
  max_trials_per_day int NOT NULL DEFAULT 5,
  enabled boolean NOT NULL DEFAULT true,
  email text NOT NULL DEFAULT '',
  notes text NOT NULL DEFAULT '',
  last_login timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS categories (
  id bigserial PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('live','movie','series')),
  name text NOT NULL,
  sort int NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS source_proxies (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  url text NOT NULL,
  enabled boolean NOT NULL DEFAULT true,
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS streams (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  category_id bigint REFERENCES categories(id) ON DELETE SET NULL,
  sources text[] NOT NULL DEFAULT '{}',
  proxy_id bigint REFERENCES source_proxies(id) ON DELETE SET NULL,
  user_agent text NOT NULL DEFAULT '',
  headers text NOT NULL DEFAULT '',
  epg_channel_id text NOT NULL DEFAULT '',
  logo text NOT NULL DEFAULT '',
  always_on boolean NOT NULL DEFAULT true,
  enabled boolean NOT NULL DEFAULT true,
  sort int NOT NULL DEFAULT 0,
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS movies (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  category_id bigint REFERENCES categories(id) ON DELETE SET NULL,
  source text NOT NULL,
  container text NOT NULL DEFAULT 'mp4',
  proxy_id bigint REFERENCES source_proxies(id) ON DELETE SET NULL,
  user_agent text NOT NULL DEFAULT '',
  headers text NOT NULL DEFAULT '',
  poster text NOT NULL DEFAULT '',
  plot text NOT NULL DEFAULT '',
  year int,
  rating numeric(3,1),
  duration_min int,
  enabled boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS series (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  category_id bigint REFERENCES categories(id) ON DELETE SET NULL,
  poster text NOT NULL DEFAULT '',
  plot text NOT NULL DEFAULT '',
  year int,
  rating numeric(3,1),
  genre text NOT NULL DEFAULT '',
  enabled boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS episodes (
  id bigserial PRIMARY KEY,
  series_id bigint NOT NULL REFERENCES series(id) ON DELETE CASCADE,
  season int NOT NULL DEFAULT 1,
  episode int NOT NULL DEFAULT 1,
  title text NOT NULL DEFAULT '',
  source text NOT NULL,
  container text NOT NULL DEFAULT 'mp4',
  proxy_id bigint REFERENCES source_proxies(id) ON DELETE SET NULL,
  plot text NOT NULL DEFAULT '',
  duration_min int,
  enabled boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (series_id, season, episode)
);

CREATE TABLE IF NOT EXISTS bouquets (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  live_ids bigint[] NOT NULL DEFAULT '{}',
  movie_ids bigint[] NOT NULL DEFAULT '{}',
  series_ids bigint[] NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS packages (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  is_trial boolean NOT NULL DEFAULT false,
  duration_days int NOT NULL DEFAULT 30,
  trial_hours int NOT NULL DEFAULT 24,
  max_connections int NOT NULL DEFAULT 1,
  bouquet_ids bigint[] NOT NULL DEFAULT '{}',
  allowed_formats text[] NOT NULL DEFAULT '{ts,m3u8}',
  credit_cost numeric(10,2) NOT NULL DEFAULT 1,
  enabled boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS lines (
  id bigserial PRIMARY KEY,
  username text NOT NULL UNIQUE,
  password text NOT NULL,
  owner_id bigint REFERENCES users(id) ON DELETE SET NULL,
  package_id bigint REFERENCES packages(id) ON DELETE SET NULL,
  expires_at timestamptz,
  max_connections int NOT NULL DEFAULT 1,
  bouquet_ids bigint[] NOT NULL DEFAULT '{}',
  allowed_formats text[] NOT NULL DEFAULT '{ts,m3u8}',
  is_trial boolean NOT NULL DEFAULT false,
  enabled boolean NOT NULL DEFAULT true,
  lock_ip text NOT NULL DEFAULT '',
  lock_ua text NOT NULL DEFAULT '',
  notes text NOT NULL DEFAULT '',
  last_seen timestamptz,
  last_ip text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS lines_owner_idx ON lines(owner_id);
CREATE INDEX IF NOT EXISTS lines_expires_idx ON lines(expires_at);
CREATE INDEX IF NOT EXISTS lines_username_trgm ON lines USING gin (username gin_trgm_ops);

CREATE TABLE IF NOT EXISTS credit_ledger (
  id bigserial PRIMARY KEY,
  reseller_id bigint NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  delta numeric(12,2) NOT NULL,
  balance_after numeric(12,2) NOT NULL,
  reason text NOT NULL DEFAULT '',
  line_id bigint,
  actor_id bigint,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS credit_ledger_reseller_idx ON credit_ledger(reseller_id, created_at DESC);

CREATE TABLE IF NOT EXISTS activity_log (
  id bigserial PRIMARY KEY,
  actor_id bigint,
  actor_name text NOT NULL DEFAULT '',
  role text NOT NULL DEFAULT '',
  action text NOT NULL,
  target_type text NOT NULL DEFAULT '',
  target_id bigint,
  details jsonb NOT NULL DEFAULT '{}',
  ip text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS activity_log_actor_idx ON activity_log(actor_id, created_at DESC);
CREATE INDEX IF NOT EXISTS activity_log_time_idx ON activity_log(created_at DESC);

CREATE TABLE IF NOT EXISTS stream_log (
  id bigserial PRIMARY KEY,
  stream_id bigint,
  level text NOT NULL DEFAULT 'error',
  message text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS stream_log_time_idx ON stream_log(created_at DESC);

CREATE TABLE IF NOT EXISTS watch_stats (
  kind text NOT NULL,
  content_id bigint NOT NULL,
  day date NOT NULL DEFAULT current_date,
  views int NOT NULL DEFAULT 0,
  PRIMARY KEY (kind, content_id, day)
);

CREATE TABLE IF NOT EXISTS epg_sources (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  url text NOT NULL,
  enabled boolean NOT NULL DEFAULT true,
  last_import timestamptz,
  last_status text NOT NULL DEFAULT '',
  programme_count int NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS epg_channels (
  source_id bigint NOT NULL REFERENCES epg_sources(id) ON DELETE CASCADE,
  channel_id text NOT NULL,
  display_name text NOT NULL DEFAULT '',
  icon text NOT NULL DEFAULT '',
  PRIMARY KEY (source_id, channel_id)
);

CREATE TABLE IF NOT EXISTS epg_programmes (
  source_id bigint NOT NULL REFERENCES epg_sources(id) ON DELETE CASCADE,
  channel_id text NOT NULL,
  start_at timestamptz NOT NULL,
  stop_at timestamptz NOT NULL,
  title text NOT NULL DEFAULT '',
  descr text NOT NULL DEFAULT '',
  lang text NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS epg_programmes_ch_idx ON epg_programmes(channel_id, start_at);

CREATE TABLE IF NOT EXISTS settings (
  key text PRIMARY KEY,
  value jsonb NOT NULL
);

-- 1.6.3: a new installation (no setting yet) shows cards instead of the status videos, with these words; the admin edits
-- them in Settings > Status videos. An update keeps the videos (below) until the admin chooses the cards.
INSERT INTO settings(key, value) SELECT 'status_cards', '{"offline": {"on": true, "title": "This channel is unavailable right now", "body": "It will be back soon. Try another channel or come back in a few minutes.", "style": "night"}, "banned": {"on": true, "title": "This account is disabled", "body": "Contact your provider to get your access back.", "style": "alert"}, "expired": {"on": true, "title": "Your subscription has expired", "body": "Contact your provider to renew it and watch again.", "style": "alert"}, "expiring": {"on": true, "title": "Your subscription ends soon", "body": "Contact your provider to renew it and keep watching without a break.", "style": "light"}, "connections": {"on": true, "title": "This account is already in use", "body": "This subscription is already playing on another device. Stop it there, then try again.", "style": "alert"}}' WHERE NOT EXISTS (SELECT 1 FROM settings);

INSERT INTO settings(key, value) VALUES
  ('service_name', '"NexPanel"'),
  ('timezone', '"America/Toronto"'),
  ('public_host', '""'),
  ('edge_port', '25461'),
  ('idle_timeout_s', '60'),
  ('reconnect_delay_s', '3'),
  ('reconnect_attempts', '3'),
  ('stall_timeout_s', '15'),
  ('default_user_agent', '"VLC/3.0.21 LibVLC/3.0.21"'),
  ('new_line_max_connections', '1'),
  ('new_line_formats', '["ts","m3u8"]'),
  ('epg_update_hour', '4'),
  ('hls_segment_s', '4')
ON CONFLICT (key) DO NOTHING;

ALTER TABLE streams ALTER COLUMN always_on SET DEFAULT true;

-- v1.0.0: settings catalogue (grouped in the UI), servers / load balancers, connection history
INSERT INTO settings(key, value) VALUES
  ('message_of_day', '""'),
  ('maintenance_mode', 'false'),
  ('maintenance_message', '"The panel is under maintenance, please come back later."'),
  ('keep_protocol', 'true'),
  ('https_port', '25463'),
  ('api_container', '"ts"'),
  ('movie_year_append', 'false'),
  ('vod_sort_newest', 'true'),
  ('disable_player_api', 'false'),
  ('disable_playlist', 'false'),
  ('disable_xmltv', 'false'),
  ('case_sensitive_line', 'true'),
  ('disallow_empty_user_agents', 'false'),
  ('disallow_2nd_ip_con', 'false'),
  ('flood_limit', '0'),
  ('flood_seconds', '2'),
  ('auth_flood_limit', '10'),
  ('auth_flood_seconds', '60'),
  ('ban_minutes', '5'),
  ('flood_ips_exclude', '""'),
  ('allowed_ips_admin', '""'),
  ('disable_ts', 'false'),
  ('disable_hls', 'false'),
  ('client_prebuffer_s', '10'),
  ('on_demand_wait_s', '20'),
  ('hls_list_size', '6'),
  ('priority_backup', 'true'),
  ('user_auto_kick_hours', '0'),
  ('disable_trial', 'false'),
  ('tmdb_api_key', '""'),
  ('tmdb_language', '"en-US"'),
  ('cloudflare', 'false'),
  ('keep_activity_days', '90'),
  ('keep_stream_logs_days', '30'),
  ('save_closed_connections', 'true'),
  ('keep_connections_days', '30'),
  ('cache_enabled', 'true'),
  ('redis_enabled', 'true'),
  ('cache_ttl_s', '300'),
  ('archive_stop_disk_pct', '90'),
  ('channel_order', '"manual"')
ON CONFLICT (key) DO NOTHING;

CREATE TABLE IF NOT EXISTS servers (
  id           bigserial PRIMARY KEY,
  name         text NOT NULL,
  role         text NOT NULL DEFAULT 'lb' CHECK (role IN ('main', 'lb')),
  ip           text NOT NULL DEFAULT '',
  ssh_port     int NOT NULL DEFAULT 22,
  http_port    int NOT NULL DEFAULT 25461,
  domain       text NOT NULL DEFAULT '',
  https_port   int NOT NULL DEFAULT 25463,
  ssl_status   text NOT NULL DEFAULT '',
  ssl_expires  timestamptz,
  max_clients  int NOT NULL DEFAULT 0,
  enabled      boolean NOT NULL DEFAULT true,
  status       text NOT NULL DEFAULT 'pending',
  install_log  text NOT NULL DEFAULT '',
  api_key      text NOT NULL DEFAULT '',
  ssh_hostkey  text NOT NULL DEFAULT '',
  last_seen    timestamptz,
  stats        jsonb NOT NULL DEFAULT '{}',
  notes        text NOT NULL DEFAULT '',
  created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS servers_ip_port_key ON servers(ip, http_port) WHERE ip <> '';

ALTER TABLE streams ADD COLUMN IF NOT EXISTS server_ids bigint[] NOT NULL DEFAULT '{1}';

CREATE TABLE IF NOT EXISTS connection_log (
  id           bigserial PRIMARY KEY,
  line_id      bigint,
  node_id      bigint NOT NULL DEFAULT 1,
  kind         text NOT NULL DEFAULT '',
  content_id   bigint,
  content_name text NOT NULL DEFAULT '',
  ip           text NOT NULL DEFAULT '',
  ua           text NOT NULL DEFAULT '',
  fmt          text NOT NULL DEFAULT '',
  started_at   timestamptz,
  ended_at     timestamptz NOT NULL DEFAULT now(),
  reason       text NOT NULL DEFAULT 'closed'
);
CREATE INDEX IF NOT EXISTS connection_log_time_idx ON connection_log(ended_at);
CREATE INDEX IF NOT EXISTS connection_log_line_idx ON connection_log(line_id, id DESC);

-- fallback store used when Redis (Valkey) is disabled in Settings
CREATE UNLOGGED TABLE IF NOT EXISTS kv_store (
  k          text PRIMARY KEY,
  v          text NOT NULL,
  expires_at timestamptz
);
CREATE UNLOGGED TABLE IF NOT EXISTS live_conns (
  conn_id      text PRIMARY KEY,
  line_id      bigint NOT NULL,
  owner_id     bigint,
  type         text NOT NULL DEFAULT '',
  content_id   bigint,
  node         bigint NOT NULL DEFAULT 1,
  content_name text NOT NULL DEFAULT '',
  ip           text NOT NULL DEFAULT '',
  ua           text NOT NULL DEFAULT '',
  fmt          text NOT NULL DEFAULT '',
  started      bigint NOT NULL,
  last_seen    bigint NOT NULL
);
CREATE INDEX IF NOT EXISTS live_conns_line_idx ON live_conns(line_id, last_seen);
CREATE UNLOGGED TABLE IF NOT EXISTS live_kills (
  node    bigint NOT NULL,
  conn_id text NOT NULL,
  PRIMARY KEY (node, conn_id)
);


-- v1.0.0: watch folders, providers (Xtream accounts), EPG per category
CREATE TABLE IF NOT EXISTS providers (
  id              bigserial PRIMARY KEY,
  name            text NOT NULL,
  url             text NOT NULL,
  username        text NOT NULL,
  password        text NOT NULL,
  proxy_id        bigint REFERENCES source_proxies(id) ON DELETE SET NULL,
  user_agent      text NOT NULL DEFAULT '',
  output          text NOT NULL DEFAULT 'ts' CHECK (output IN ('ts', 'm3u8')),
  enabled         boolean NOT NULL DEFAULT true,
  status          text NOT NULL DEFAULT '',
  max_connections int,
  active_cons     int,
  expires_at      timestamptz,
  last_check      timestamptz,
  notes           text NOT NULL DEFAULT '',
  created_at      timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE streams ADD COLUMN IF NOT EXISTS provider_id bigint REFERENCES providers(id) ON DELETE SET NULL;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS provider_ref text NOT NULL DEFAULT '';
ALTER TABLE movies ADD COLUMN IF NOT EXISTS provider_id bigint REFERENCES providers(id) ON DELETE SET NULL;
ALTER TABLE movies ADD COLUMN IF NOT EXISTS provider_ref text NOT NULL DEFAULT '';
ALTER TABLE series ADD COLUMN IF NOT EXISTS provider_id bigint REFERENCES providers(id) ON DELETE SET NULL;
ALTER TABLE series ADD COLUMN IF NOT EXISTS provider_ref text NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS streams_provider_idx ON streams(provider_id, provider_ref);
CREATE INDEX IF NOT EXISTS movies_provider_idx ON movies(provider_id, provider_ref);
CREATE INDEX IF NOT EXISTS series_provider_idx ON series(provider_id, provider_ref);

CREATE TABLE IF NOT EXISTS watch_folders (
  id           bigserial PRIMARY KEY,
  name         text NOT NULL,
  server_id    bigint NOT NULL DEFAULT 1 REFERENCES servers(id) ON DELETE CASCADE,
  path         text NOT NULL,
  kind         text NOT NULL DEFAULT 'movie' CHECK (kind IN ('movie', 'series')),
  category_id  bigint REFERENCES categories(id) ON DELETE SET NULL,
  bouquet_ids  bigint[] NOT NULL DEFAULT '{}',
  use_tmdb     boolean NOT NULL DEFAULT true,
  scan_minutes int NOT NULL DEFAULT 60,
  enabled      boolean NOT NULL DEFAULT true,
  last_scan    timestamptz,
  last_status  text NOT NULL DEFAULT '',
  files_added  int NOT NULL DEFAULT 0,
  created_at   timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE movies ADD COLUMN IF NOT EXISTS server_id bigint REFERENCES servers(id) ON DELETE SET NULL;
ALTER TABLE movies ADD COLUMN IF NOT EXISTS watch_folder_id bigint REFERENCES watch_folders(id) ON DELETE SET NULL;
ALTER TABLE movies ADD COLUMN IF NOT EXISTS tmdb_id int;
ALTER TABLE movies ADD COLUMN IF NOT EXISTS genre text NOT NULL DEFAULT '';
ALTER TABLE series ADD COLUMN IF NOT EXISTS tmdb_id int;
ALTER TABLE series ADD COLUMN IF NOT EXISTS watch_folder_id bigint REFERENCES watch_folders(id) ON DELETE SET NULL;
ALTER TABLE series ADD COLUMN IF NOT EXISTS folder_name text NOT NULL DEFAULT '';
ALTER TABLE episodes ADD COLUMN IF NOT EXISTS server_id bigint REFERENCES servers(id) ON DELETE SET NULL;
ALTER TABLE episodes ADD COLUMN IF NOT EXISTS watch_folder_id bigint REFERENCES watch_folders(id) ON DELETE SET NULL;
CREATE UNIQUE INDEX IF NOT EXISTS movies_local_file_key ON movies(server_id, source) WHERE server_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS episodes_local_file_key ON episodes(server_id, source) WHERE server_id IS NOT NULL;
-- a link already added (the list imports): found without reading the whole table (hash: a link of any length)
CREATE INDEX IF NOT EXISTS movies_source_hash ON movies USING hash (source);
CREATE INDEX IF NOT EXISTS episodes_source_hash ON episodes USING hash (source);

ALTER TABLE categories ADD COLUMN IF NOT EXISTS epg_source_id bigint REFERENCES epg_sources(id) ON DELETE SET NULL;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS epg_auto text NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS epg_channels_name_trgm ON epg_channels USING gin (lower(display_name) gin_trgm_ops);

-- hot-path indexes
CREATE INDEX IF NOT EXISTS lines_username_lower_idx ON lines(lower(username));
CREATE INDEX IF NOT EXISTS streams_category_idx ON streams(category_id, sort, id);
CREATE INDEX IF NOT EXISTS streams_epg_idx ON streams(epg_channel_id) WHERE epg_channel_id <> '';
CREATE INDEX IF NOT EXISTS streams_servers_gin ON streams USING gin (server_ids);
CREATE INDEX IF NOT EXISTS movies_category_idx ON movies(category_id, id DESC);
CREATE INDEX IF NOT EXISTS series_category_idx ON series(category_id, name);
CREATE INDEX IF NOT EXISTS stream_log_stream_idx ON stream_log(stream_id, id DESC);
CREATE INDEX IF NOT EXISTS epg_programmes_stop_idx ON epg_programmes(stop_at);

-- Atomic credit movement: refuses to go under 0.
CREATE OR REPLACE FUNCTION np_credit(p_reseller bigint, p_delta numeric, p_reason text, p_actor bigint, p_line bigint)
RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE nb numeric;
BEGIN
  UPDATE users SET credits = credits + p_delta WHERE id = p_reseller AND role = 'reseller' AND credits + p_delta >= 0
    RETURNING credits INTO nb;
  IF nb IS NULL THEN RAISE EXCEPTION 'insufficient_credits'; END IF;
  INSERT INTO credit_ledger(reseller_id, delta, balance_after, reason, line_id, actor_id)
    VALUES (p_reseller, p_delta, nb, p_reason, p_line, p_actor);
  RETURN nb;
END $$;

-- server tree (child server id -> parent server id, 0 = source) and timeshift
ALTER TABLE streams ADD COLUMN IF NOT EXISTS server_tree jsonb NOT NULL DEFAULT '{}';
ALTER TABLE streams ADD COLUMN IF NOT EXISTS tree_fallback boolean NOT NULL DEFAULT false;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS tv_archive boolean NOT NULL DEFAULT false;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS tv_archive_days int NOT NULL DEFAULT 0;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS archive_server_id bigint REFERENCES servers(id) ON DELETE SET NULL;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS drm_keys text NOT NULL DEFAULT '';
-- v1.2.78: quality / audio / subtitles sent to clients (empty = best quality, first audio, no subtitles)
ALTER TABLE streams ADD COLUMN IF NOT EXISTS tracks jsonb NOT NULL DEFAULT '{}';

-- member groups (like XC_VM): admin groups with page permissions, reseller groups with permissions, packages and sub-reseller groups
CREATE TABLE IF NOT EXISTS member_groups (
  id bigserial PRIMARY KEY,
  name text NOT NULL UNIQUE,
  is_admin boolean NOT NULL DEFAULT false,
  permissions text[] NOT NULL DEFAULT '{}',
  package_ids bigint[] NOT NULL DEFAULT '{}',
  subgroup_ids bigint[] NOT NULL DEFAULT '{}',
  trials_allowed int NOT NULL DEFAULT 5 CHECK (trials_allowed >= 0),
  trials_period text NOT NULL DEFAULT 'day' CHECK (trials_period IN ('day','week','month')),
  min_trial_credits numeric(12,2) NOT NULL DEFAULT 0 CHECK (min_trial_credits >= 0),
  subreseller_price numeric(12,2) NOT NULL DEFAULT 0 CHECK (subreseller_price >= 0),
  min_username_length int NOT NULL DEFAULT 6 CHECK (min_username_length BETWEEN 4 AND 32),
  min_password_length int NOT NULL DEFAULT 6 CHECK (min_password_length BETWEEN 4 AND 32),
  notice text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO member_groups(id, name, is_admin, permissions) VALUES (1, 'Administrators', true, '{*}') ON CONFLICT (id) DO NOTHING;
INSERT INTO member_groups(id, name, is_admin, permissions, package_ids)
  SELECT 2, 'Resellers', false, '{delete_lines,view_connections,change_passwords,line_restrictions}', coalesce((SELECT array_agg(id ORDER BY id) FROM packages), '{}')
  ON CONFLICT (id) DO NOTHING;
SELECT setval(pg_get_serial_sequence('member_groups', 'id'), greatest((SELECT max(id) FROM member_groups), 2));
ALTER TABLE users ADD COLUMN IF NOT EXISTS group_id bigint REFERENCES member_groups(id);
ALTER TABLE users ADD COLUMN IF NOT EXISTS parent_id bigint REFERENCES users(id) ON DELETE SET NULL;
UPDATE users SET group_id = CASE WHEN role = 'admin' THEN 1 ELSE 2 END WHERE group_id IS NULL;
CREATE INDEX IF NOT EXISTS users_parent_idx ON users(parent_id);

-- a reseller and every sub-reseller below it
CREATE OR REPLACE FUNCTION np_tree(p bigint) RETURNS TABLE(id bigint) LANGUAGE sql STABLE AS $$
  WITH RECURSIVE t(id, depth) AS (SELECT p, 0 UNION ALL SELECT u.id, t.depth + 1 FROM users u JOIN t ON u.parent_id = t.id WHERE t.depth < 64)
  SELECT id FROM t $$;

-- access codes: secret panel address per kind (admin / reseller), optional groups and IP whitelist
CREATE TABLE IF NOT EXISTS access_codes (
  id bigserial PRIMARY KEY,
  code text NOT NULL UNIQUE CHECK (code ~ '^[A-Za-z0-9]{4,32}$'),
  kind text NOT NULL CHECK (kind IN ('admin','reseller','mag')),
  group_ids bigint[] NOT NULL DEFAULT '{}',
  whitelist text NOT NULL DEFAULT '',
  enabled boolean NOT NULL DEFAULT true,
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
-- a "mag" code: the MAG / Ministra portal at http://host:port/<code>/ (like XC VM)
ALTER TABLE access_codes DROP CONSTRAINT IF EXISTS access_codes_kind_check;
ALTER TABLE access_codes ADD CONSTRAINT access_codes_kind_check CHECK (kind IN ('admin','reseller','mag'));

-- secrets never stay in the activity log (rows written before the redaction)
UPDATE activity_log SET details = details - 'drm_keys' - 'password' WHERE details ?| array['drm_keys','password'];

-- radio stations and created channels (VOD items looped as a live channel), stream info from the engines
ALTER TABLE streams ADD COLUMN IF NOT EXISTS stream_type text NOT NULL DEFAULT 'live';
ALTER TABLE streams ADD COLUMN IF NOT EXISTS playlist jsonb NOT NULL DEFAULT '[]';
-- 1.2.117: Stop never disables; a stopped 24/7 channel stays off until Start (on demand just goes back to idle)
ALTER TABLE streams ADD COLUMN IF NOT EXISTS stopped boolean NOT NULL DEFAULT false;
-- VOD subtitles: [{lang, label, path}]
ALTER TABLE movies ADD COLUMN IF NOT EXISTS subtitles jsonb NOT NULL DEFAULT '[]';
ALTER TABLE episodes ADD COLUMN IF NOT EXISTS subtitles jsonb NOT NULL DEFAULT '[]';

-- EPG recordings: written by the engine of server_id, then added as a movie
CREATE TABLE IF NOT EXISTS recordings (
  id bigserial PRIMARY KEY,
  stream_id bigint NOT NULL REFERENCES streams(id) ON DELETE CASCADE,
  server_id bigint REFERENCES servers(id) ON DELETE SET NULL,
  title text NOT NULL DEFAULT '',
  description text NOT NULL DEFAULT '',
  start_at timestamptz NOT NULL,
  end_at timestamptz NOT NULL,
  category_id bigint REFERENCES categories(id) ON DELETE SET NULL,
  bouquet_ids bigint[] NOT NULL DEFAULT '{}',
  status text NOT NULL DEFAULT 'scheduled',
  movie_id bigint REFERENCES movies(id) ON DELETE SET NULL,
  bytes bigint NOT NULL DEFAULT 0,
  error text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS recordings_due_idx ON recordings(status, start_at);

-- import from another panel (XC_VM / XUI.one): import_ref = source key + source id, so a new run updates instead of duplicating
ALTER TABLE source_proxies ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE epg_sources ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE providers ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE categories ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE movies ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE series ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE episodes ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE bouquets ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE packages ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE member_groups ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE users ADD COLUMN IF NOT EXISTS import_ref text;
ALTER TABLE lines ADD COLUMN IF NOT EXISTS import_ref text;
CREATE UNIQUE INDEX IF NOT EXISTS source_proxies_import_ref_key ON source_proxies(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS epg_sources_import_ref_key ON epg_sources(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS providers_import_ref_key ON providers(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS categories_import_ref_key ON categories(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS streams_import_ref_key ON streams(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS movies_import_ref_key ON movies(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS series_import_ref_key ON series(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS episodes_import_ref_key ON episodes(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS bouquets_import_ref_key ON bouquets(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS packages_import_ref_key ON packages(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS member_groups_import_ref_key ON member_groups(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS users_import_ref_key ON users(import_ref);
CREATE UNIQUE INDEX IF NOT EXISTS lines_import_ref_key ON lines(import_ref);

CREATE TABLE IF NOT EXISTS import_jobs (
  id bigserial PRIMARY KEY,
  source text NOT NULL,
  kinds text[] NOT NULL DEFAULT '{}',
  status text NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'done', 'failed')),
  stage text NOT NULL DEFAULT '',
  counts jsonb NOT NULL DEFAULT '{}',
  log text NOT NULL DEFAULT '',
  started_by bigint REFERENCES users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz
);
ALTER TABLE import_jobs ADD COLUMN IF NOT EXISTS mode text NOT NULL DEFAULT 'merge';

-- v1.1: change log feeding the load balancers' local copy (lines, bouquets, channels, VOD); read by np_sync
CREATE TABLE IF NOT EXISTS sync_log (
  seq    bigserial PRIMARY KEY,
  tbl    text NOT NULL,
  row_id bigint NOT NULL,
  at     timestamptz NOT NULL DEFAULT now()
);
CREATE OR REPLACE FUNCTION np_sync_set() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN INSERT INTO sync_log(tbl, row_id) SELECT TG_TABLE_NAME, id FROM o;
  ELSE INSERT INTO sync_log(tbl, row_id) SELECT TG_TABLE_NAME, id FROM n; END IF;
  RETURN NULL;
END $$;
CREATE OR REPLACE FUNCTION np_sync_row() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO sync_log(tbl, row_id) VALUES (TG_TABLE_NAME, NEW.id); RETURN NULL; END $$;
CREATE OR REPLACE FUNCTION np_sync_settings() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO sync_log(tbl, row_id) VALUES ('settings', 0); RETURN NULL; END $$;
DO $$
DECLARE t text; c text; o text; nw text;
BEGIN
  FOR t, c IN VALUES
    ('lines', 'username, password, owner_id, expires_at, max_connections, bouquet_ids, allowed_formats, enabled, lock_ip, lock_ua'),
    ('bouquets', 'live_ids, movie_ids, series_ids'),
    ('streams', 'name, sources, proxy_id, user_agent, headers, enabled, always_on, stopped, server_ids, server_tree, tree_fallback, tv_archive, tv_archive_days, archive_server_id, drm_keys, stream_type, playlist, tracks'),
    ('movies', 'name, source, container, proxy_id, user_agent, headers, enabled, server_id, subtitles'),
    ('series', 'name, enabled'),
    ('episodes', 'series_id, season, episode, source, container, proxy_id, enabled, server_id, subtitles'),
    ('source_proxies', 'url, enabled'),
    ('servers', 'ip, http_port, enabled, api_key, role')
  LOOP
    SELECT string_agg('OLD.' || trim(x), ', '), string_agg('NEW.' || trim(x), ', ') INTO o, nw FROM unnest(string_to_array(c, ',')) x;
    EXECUTE format('DROP TRIGGER IF EXISTS np_sync_i ON %I', t);
    EXECUTE format('CREATE TRIGGER np_sync_i AFTER INSERT ON %I REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_sync_set()', t);
    EXECUTE format('DROP TRIGGER IF EXISTS np_sync_d ON %I', t);
    EXECUTE format('CREATE TRIGGER np_sync_d AFTER DELETE ON %I REFERENCING OLD TABLE AS o FOR EACH STATEMENT EXECUTE FUNCTION np_sync_set()', t);
    EXECUTE format('DROP TRIGGER IF EXISTS np_sync_u ON %I', t);
    EXECUTE format('CREATE TRIGGER np_sync_u AFTER UPDATE OF %s ON %I FOR EACH ROW WHEN (ROW(%s) IS DISTINCT FROM ROW(%s)) EXECUTE FUNCTION np_sync_row()', c, t, o, nw);
  END LOOP;
END $$;
DROP TRIGGER IF EXISTS np_sync_s ON settings;
CREATE TRIGGER np_sync_s AFTER INSERT OR UPDATE OR DELETE ON settings FOR EACH STATEMENT EXECUTE FUNCTION np_sync_settings();
-- v1.1b: commit-safe cursor (a change is sent once its transaction is finished, never skipped by a later commit)
ALTER TABLE sync_log ADD COLUMN IF NOT EXISTS xid xid8 NOT NULL DEFAULT pg_current_xact_id();
CREATE INDEX IF NOT EXISTS sync_log_xid ON sync_log(xid);
CREATE TABLE IF NOT EXISTS sync_meta (k text PRIMARY KEY, v bigint NOT NULL);
-- v1.2.77: tickets, blocks, anti-resale alerts, MAG / Enigma2 boxes, status videos, refunds
CREATE TABLE IF NOT EXISTS tickets (
  id bigserial PRIMARY KEY,
  reseller_id bigint NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  subject text NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','answered','closed')),
  admin_unread boolean NOT NULL DEFAULT true,
  reseller_unread boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tickets_reseller_idx ON tickets(reseller_id, updated_at DESC);
CREATE TABLE IF NOT EXISTS ticket_messages (
  id bigserial PRIMARY KEY,
  ticket_id bigint NOT NULL REFERENCES tickets(id) ON DELETE CASCADE,
  author_id bigint REFERENCES users(id) ON DELETE SET NULL,
  author_name text NOT NULL DEFAULT '',
  from_admin boolean NOT NULL DEFAULT false,
  body text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS ticket_messages_ticket_idx ON ticket_messages(ticket_id, id);
CREATE TABLE IF NOT EXISTS blocks (
  id bigserial PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('ip','ua','asn','country')),
  value text NOT NULL,
  note text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (kind, value)
);
CREATE TABLE IF NOT EXISTS resale_alerts (
  id bigserial PRIMARY KEY,
  line_id bigint REFERENCES lines(id) ON DELETE CASCADE,
  username text NOT NULL DEFAULT '',
  owner_id bigint REFERENCES users(id) ON DELETE SET NULL,
  reason text NOT NULL DEFAULT '',
  ips text[] NOT NULL DEFAULT '{}',
  countries text[] NOT NULL DEFAULT '{}',
  handled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS resale_alerts_line_idx ON resale_alerts(line_id, created_at DESC);
CREATE TABLE IF NOT EXISTS devices (
  id bigserial PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('mag','enigma2')),
  line_id bigint NOT NULL UNIQUE REFERENCES lines(id) ON DELETE CASCADE,
  mac text NOT NULL,
  lock_device boolean NOT NULL DEFAULT false,
  sn text NOT NULL DEFAULT '',
  device_id text NOT NULL DEFAULT '',
  device_id2 text NOT NULL DEFAULT '',
  hw_version text NOT NULL DEFAULT '',
  modem_mac text NOT NULL DEFAULT '',
  token text NOT NULL DEFAULT '',
  ip text NOT NULL DEFAULT '',
  ua text NOT NULL DEFAULT '',
  info jsonb NOT NULL DEFAULT '{}',
  fav jsonb NOT NULL DEFAULT '{}',
  last_itv bigint NOT NULL DEFAULT 0,
  last_seen timestamptz,
  import_ref text,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (kind, mac)
);
INSERT INTO settings(key, value) VALUES
  ('status_videos', '{"offline": true, "banned": true, "expired": true, "expiring": true, "connections": true}'),
  ('status_video_ver', '{}'),
  ('refund_days', '30'),
  ('resale_alerts', 'true'),
  ('resale_window_min', '60'),
  ('resale_max_countries', '1'),
  ('resale_extra_ips', '2'),
  ('mag_player', '"ffmpeg"'),
  ('mag_message', '""'),
  ('disable_ministra', 'false'),
  ('disable_enigma2', 'false'),
  ('down_retry_s', '0'),
  ('fast_reconnect', 'true'),
  ('primary_check_s', '60')
ON CONFLICT (key) DO NOTHING;

-- v1.2.78: TV guide per channel like XUI (guide source + language per stream)
ALTER TABLE streams ADD COLUMN IF NOT EXISTS epg_source_id bigint REFERENCES epg_sources(id) ON DELETE SET NULL;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS epg_lang text NOT NULL DEFAULT '';
-- scheduled restart (like XUI): {"days": ["Monday", ...], "at": "04:00"} in the panel's time zone, {} = none
ALTER TABLE streams ADD COLUMN IF NOT EXISTS auto_restart jsonb NOT NULL DEFAULT '{}';
CREATE INDEX IF NOT EXISTS epg_programmes_src_ch_idx ON epg_programmes(source_id, channel_id, start_at);

-- v1.2.78: server of each stream error (XUI "Stream errors" server filter); older rows read their "[server N]" prefix once
ALTER TABLE stream_log ADD COLUMN IF NOT EXISTS node_id bigint;
UPDATE stream_log SET node_id = coalesce(substring(message from '^\[server (\d+)\]')::bigint, 1) WHERE node_id IS NULL;

-- v1.2.79: watch folders like XC_VM: TMDB genre -> category / bouquets per type (shared by every folder), fallback category / bouquets, forced TMDB language
CREATE OR REPLACE FUNCTION np_norm(t text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT regexp_replace(translate(lower(t), 'àáâäãåéèêëíìîïóòôöõúùûüçñÿ', 'aaaaaaeeeeiiiiooooouuuucny'), '[^a-z0-9]+', '', 'g') $$;
CREATE TABLE IF NOT EXISTS genre_map (
  kind text NOT NULL CHECK (kind IN ('movie', 'series')),
  genre_id int NOT NULL,
  names text[] NOT NULL,
  category_id bigint REFERENCES categories(id) ON DELETE SET NULL,
  bouquet_ids bigint[] NOT NULL DEFAULT '{}',
  PRIMARY KEY (kind, genre_id)
);
INSERT INTO genre_map(kind, genre_id, names) VALUES
  ('movie', 28, ARRAY['Action']), ('movie', 12, ARRAY['Adventure', 'Aventure']), ('movie', 16, ARRAY['Animation']),
  ('movie', 35, ARRAY['Comedy', 'Comédie']), ('movie', 80, ARRAY['Crime']), ('movie', 99, ARRAY['Documentary', 'Documentaire']),
  ('movie', 18, ARRAY['Drama', 'Drame']), ('movie', 10751, ARRAY['Family', 'Familial', 'Famille']), ('movie', 14, ARRAY['Fantasy', 'Fantastique', 'Fantaisie']),
  ('movie', 36, ARRAY['History', 'Histoire']), ('movie', 27, ARRAY['Horror', 'Horreur']), ('movie', 10402, ARRAY['Music', 'Musique']),
  ('movie', 9648, ARRAY['Mystery', 'Mystère']), ('movie', 10749, ARRAY['Romance']), ('movie', 878, ARRAY['Science Fiction', 'Science-Fiction']),
  ('movie', 10770, ARRAY['TV Movie', 'Téléfilm']), ('movie', 53, ARRAY['Thriller']), ('movie', 10752, ARRAY['War', 'Guerre']),
  ('movie', 37, ARRAY['Western']),
  ('series', 10759, ARRAY['Action & Adventure', 'Action & Aventure']), ('series', 16, ARRAY['Animation']), ('series', 35, ARRAY['Comedy', 'Comédie']),
  ('series', 80, ARRAY['Crime']), ('series', 99, ARRAY['Documentary', 'Documentaire']), ('series', 18, ARRAY['Drama', 'Drame']),
  ('series', 10751, ARRAY['Family', 'Familial', 'Famille']), ('series', 10762, ARRAY['Kids', 'Enfants', 'Jeunesse']), ('series', 9648, ARRAY['Mystery', 'Mystère']),
  ('series', 10763, ARRAY['News', 'Actualités']), ('series', 10764, ARRAY['Reality', 'Téléréalité']), ('series', 10765, ARRAY['Sci-Fi & Fantasy', 'Science-Fiction & Fantastique']),
  ('series', 10766, ARRAY['Soap', 'Feuilleton']), ('series', 10767, ARRAY['Talk', 'Talk-show']), ('series', 10768, ARRAY['War & Politics', 'Guerre & Politique']),
  ('series', 37, ARRAY['Western'])
ON CONFLICT DO NOTHING;
-- existing category of the same kind named like the genre (exact name first, then a name ending with it, e.g. "FR | Comédie")
CREATE OR REPLACE FUNCTION np_genre_cat(p_kind text, p_names text[]) RETURNS bigint LANGUAGE sql STABLE AS $$
  SELECT s.id FROM categories s, LATERAL (SELECT np_norm(s.name) AS n) x
  WHERE s.kind = p_kind AND EXISTS (SELECT 1 FROM unnest(p_names) g WHERE np_norm(g) <> '' AND (x.n = np_norm(g) OR x.n LIKE '%' || np_norm(g)))
  ORDER BY (x.n IN (SELECT np_norm(g) FROM unnest(p_names) g)) DESC, s.sort, s.id LIMIT 1 $$;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS fb_category_id bigint REFERENCES categories(id) ON DELETE SET NULL;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS fb_bouquet_ids bigint[] NOT NULL DEFAULT '{}';
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS language text NOT NULL DEFAULT '';

-- v1.2.79: XMLTV guides like XC_VM: days to keep (past programmes for catch-up, 0 = forever) and minute offset per guide
ALTER TABLE epg_sources ADD COLUMN IF NOT EXISTS days_keep int NOT NULL DEFAULT 7;
ALTER TABLE epg_sources ADD COLUMN IF NOT EXISTS offset_min int NOT NULL DEFAULT 0;

-- v1.2.80: watch folders like XC_VM (allowed extensions, file check, delete missing, no-match / duplicate / upgrade rules, subtitles, results)
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS extensions text[] NOT NULL DEFAULT '{}';
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS check_files boolean NOT NULL DEFAULT true;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS delete_missing boolean NOT NULL DEFAULT false;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS ignore_no_match boolean NOT NULL DEFAULT false;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS fallback_title boolean NOT NULL DEFAULT true;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS duplicate_tmdb boolean NOT NULL DEFAULT false;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS auto_upgrade boolean NOT NULL DEFAULT true;
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS auto_subtitles boolean NOT NULL DEFAULT true;
CREATE TABLE IF NOT EXISTS watch_logs (
  id         bigserial PRIMARY KEY,
  folder_id  bigint NOT NULL REFERENCES watch_folders(id) ON DELETE CASCADE,
  kind       text NOT NULL DEFAULT 'movie',
  path       text NOT NULL,
  status     text NOT NULL,
  title      text NOT NULL DEFAULT '',
  detail     text NOT NULL DEFAULT '',
  item_id    bigint,
  container  text NOT NULL DEFAULT '',
  size       bigint NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (folder_id, path)
);
CREATE INDEX IF NOT EXISTS watch_logs_status ON watch_logs(status, updated_at DESC);
INSERT INTO settings(key, value) VALUES ('watch_max_items', '0') ON CONFLICT (key) DO NOTHING;

-- 1.2.146: live channels in several categories too, like XUI (before the follow trigger below, which reads it)
ALTER TABLE streams ADD COLUMN IF NOT EXISTS category_ids bigint[] NOT NULL DEFAULT '{}';
CREATE INDEX IF NOT EXISTS streams_category_ids ON streams USING gin (category_ids);
-- bouquets follow whole categories: content added later to a followed category joins the bouquet by itself
ALTER TABLE bouquets ADD COLUMN IF NOT EXISTS live_cats bigint[] NOT NULL DEFAULT '{}';
ALTER TABLE bouquets ADD COLUMN IF NOT EXISTS movie_cats bigint[] NOT NULL DEFAULT '{}';
ALTER TABLE bouquets ADD COLUMN IF NOT EXISTS series_cats bigint[] NOT NULL DEFAULT '{}';
CREATE OR REPLACE FUNCTION np_bouquet_follow() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE k text := CASE TG_TABLE_NAME WHEN 'streams' THEN 'live' WHEN 'movies' THEN 'movie' ELSE 'series' END;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM bouquets WHERE cardinality(live_cats) + cardinality(movie_cats) + cardinality(series_cats) > 0) THEN RETURN NULL; END IF;
  -- extra categories are followed too (category_ids: movies / series 1.2.128, live channels 1.2.146)
  EXECUTE format('UPDATE bouquets b SET %1$I = b.%1$I || x.ids FROM (SELECT b2.id, array_agg(n.id ORDER BY n.id) AS ids FROM bouquets b2 '
                 'JOIN n ON (n.category_id = ANY(b2.%2$I) OR n.category_ids && b2.%2$I) AND NOT n.id = ANY(b2.%1$I) %3$s GROUP BY b2.id) x WHERE b.id = x.id',
                 k || '_ids', k || '_cats',
                 CASE TG_OP WHEN 'UPDATE' THEN 'JOIN o ON o.id = n.id AND (o.category_id IS DISTINCT FROM n.category_id OR o.category_ids IS DISTINCT FROM n.category_ids)' ELSE '' END);
  RETURN NULL;
END $$;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['streams', 'movies', 'series'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS np_bq_follow_i ON %I', t);
    EXECUTE format('CREATE TRIGGER np_bq_follow_i AFTER INSERT ON %I REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_bouquet_follow()', t);
    EXECUTE format('DROP TRIGGER IF EXISTS np_bq_follow_u ON %I', t);
    EXECUTE format('CREATE TRIGGER np_bq_follow_u AFTER UPDATE ON %I REFERENCING OLD TABLE AS o NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_bouquet_follow()', t);
  END LOOP;
END $$;

-- proxy servers (like XUI / XC_VM): a VPS in front of the main server or load balancers; viewers of a server with
-- "enable proxy" are sent through one of its proxies, so the server's own address is never handed out
ALTER TABLE servers DROP CONSTRAINT IF EXISTS servers_role_check;
ALTER TABLE servers ADD CONSTRAINT servers_role_check CHECK (role IN ('main', 'lb', 'proxy'));
ALTER TABLE servers ADD COLUMN IF NOT EXISTS enable_proxy boolean NOT NULL DEFAULT false;
ALTER TABLE servers ADD COLUMN IF NOT EXISTS parent_ids bigint[] NOT NULL DEFAULT '{}';

-- one-click updates (Updates page): main server first, then the load balancers and proxies one by one
CREATE TABLE IF NOT EXISTS update_jobs (
  id bigserial PRIMARY KEY,
  tag text NOT NULL,
  version text NOT NULL,
  status text NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'done', 'failed')),
  stage text NOT NULL DEFAULT 'main' CHECK (stage IN ('main', 'servers', 'done')),
  servers jsonb NOT NULL DEFAULT '[]',
  log text NOT NULL DEFAULT '',
  created_by text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS update_jobs_one_running ON update_jobs ((true)) WHERE status = 'running';

-- Mass edit undo: the previous values of the changed columns (and bouquets) of each mass edit, kept 2 days
CREATE TABLE IF NOT EXISTS mass_undo (
  id bigserial PRIMARY KEY,
  res text NOT NULL,
  actor_id bigint,
  actor_name text NOT NULL DEFAULT '',
  count int NOT NULL DEFAULT 0,
  cols text[] NOT NULL DEFAULT '{}',
  rows jsonb NOT NULL DEFAULT '[]',
  bouquets jsonb NOT NULL DEFAULT '{}',
  undone boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS mass_undo_res ON mass_undo (res, id DESC);

-- Telegram Bot alerts: settings (the bot token stays in the panel) and the messages sent
CREATE TABLE IF NOT EXISTS telegram_config (
  id int PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  config jsonb NOT NULL DEFAULT '{}',
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS telegram_log (
  id bigserial PRIMARY KEY,
  created_at timestamptz NOT NULL DEFAULT now(),
  kind text NOT NULL DEFAULT 'alert',
  text text NOT NULL DEFAULT '',
  ok boolean NOT NULL DEFAULT true,
  error text NOT NULL DEFAULT ''
);

-- restreamer lines (set by an admin only): exempt from the checks chosen in Settings > Restreamers
ALTER TABLE lines ADD COLUMN IF NOT EXISTS is_restreamer boolean NOT NULL DEFAULT false;
INSERT INTO settings(key, value) VALUES
  ('restreamer_no_resale', 'true'), ('restreamer_no_kick', 'true'), ('restreamer_multi_ip', 'true'), ('restreamer_no_flood', 'true'),
  ('restreamer_own_prebuffer', 'false'), ('restreamer_prebuffer_s', '10'), ('disable_ts_allow_restream', 'true'),
  ('disable_hls_allow_restream', 'true'), ('disable_playlist_restreamer', 'false'), ('disable_xmltv_restreamer', 'false'),
  ('restreamer_bypass_proxy', 'false')
ON CONFLICT (key) DO NOTHING;

ALTER TABLE lines ADD COLUMN IF NOT EXISTS force_server_id bigint REFERENCES servers(id) ON DELETE SET NULL;
ALTER TABLE lines ADD COLUMN IF NOT EXISTS isp_lock boolean NOT NULL DEFAULT false;
ALTER TABLE lines ADD COLUMN IF NOT EXISTS isp_asn bigint;
ALTER TABLE lines ADD COLUMN IF NOT EXISTS isp_name text NOT NULL DEFAULT '';
-- last internet provider seen on this line's connections (display only; recorded on every connection, not just when locked)
ALTER TABLE lines ADD COLUMN IF NOT EXISTS last_isp text NOT NULL DEFAULT '';
ALTER TABLE lines ADD COLUMN IF NOT EXISTS last_asn bigint;
ALTER TABLE lines ADD COLUMN IF NOT EXISTS admin_notes text NOT NULL DEFAULT '';
ALTER TABLE lines ADD COLUMN IF NOT EXISTS contact text NOT NULL DEFAULT '';
ALTER TABLE lines ADD COLUMN IF NOT EXISTS admin_locked boolean NOT NULL DEFAULT false;
ALTER TABLE users ADD COLUMN IF NOT EXISTS dns text NOT NULL DEFAULT '';
ALTER TABLE users ADD COLUMN IF NOT EXISTS package_prices jsonb NOT NULL DEFAULT '{}';
INSERT INTO settings(key, value) VALUES
  ('detect_restream', 'true'), ('restream_deny', 'false'), ('detect_restream_disable_line', 'false'), ('detect_restream_block_ip', 'false'),
  ('detect_restream_ports', '"80,8080,8000,8880,25461,2082,2086"'), ('expiring_video_days', '7'), ('max_vod_conns', '0')
ON CONFLICT (key) DO NOTHING;
-- 1.2.96: "Refuse hidden restreamers" is off by default (1.2.95 turned it on): set it off once on servers that installed 1.2.95
WITH m AS (INSERT INTO settings(key, value) VALUES ('restream_deny_default_off', 'true') ON CONFLICT (key) DO NOTHING RETURNING key)
UPDATE settings SET value = 'false' WHERE key = 'restream_deny' AND EXISTS (SELECT 1 FROM m);

-- 1.2.97: XC VM settings parity (every new restriction is off by default)
ALTER TABLE connection_log ADD COLUMN IF NOT EXISTS cc text NOT NULL DEFAULT '';
ALTER TABLE connection_log ADD COLUMN IF NOT EXISTS isp text NOT NULL DEFAULT '';
ALTER TABLE live_conns ADD COLUMN IF NOT EXISTS cc text NOT NULL DEFAULT '';
ALTER TABLE live_conns ADD COLUMN IF NOT EXISTS isp text NOT NULL DEFAULT '';
INSERT INTO settings(key, value) VALUES
  ('maintenance_until', 'null'), ('maintenance_apps', 'false'), ('api_message', '""'),
  ('reminders_days', '"7,3,1"'), ('reminders_hour', '10'), ('reminders_mag', 'false'), ('reminders_telegram', 'false'), ('reminders_webhook', '""'),
  ('reminders_message', '"Your subscription ends on {date} ({days} days left). Contact your provider to renew."'),
  ('reseller_ssl_domain', 'false'), ('ip_subnet_match', 'false'), ('disallow_2nd_ip_max', '0'), ('enable_isp_lock', 'true'),
  ('allow_countries', '""'), ('block_streaming_servers', 'false'), ('block_proxies', 'false'), ('restrict_playlists', 'false'),
  ('max_simultaneous_downloads', '0'), ('disable_playlist_ministra', 'false'),
  ('bruteforce_mac_attempts', '0'), ('bruteforce_username_attempts', '0'), ('bruteforce_frequency', '300'),
  ('login_flood', '10'), ('ip_logout', 'false'), ('show_isps', 'true'), ('split_by', '"conn"'),
  ('show_all_category_mag', 'true'), ('mag_container', '"ts"'), ('always_enabled_subtitles', 'false'),
  ('enable_connection_problem_indication', 'true'), ('show_tv_channel_logo', 'true'), ('show_channel_logo_in_preview', 'true'),
  ('playback_limit', '0'), ('tv_channel_default_aspect', '"fit"'), ('allowed_stb_types', '""'),
  ('allowed_stb_types_for_local_recording', '""'), ('test_download_url', '""'), ('mag_disable_ssl', 'false'), ('backup_hour', '4'), ('backup_per_day', '1'), ('backup_keep_days', '7'),
  ('ministra_theme', '"default"')
ON CONFLICT (key) DO NOTHING;

-- 1.2.100: SSL per server (off by default; servers that already have a domain keep it on) and XC VM load balancing
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = 'servers' AND column_name = 'ssl_enabled') THEN
    ALTER TABLE servers ADD COLUMN ssl_enabled boolean NOT NULL DEFAULT false;
    UPDATE servers SET ssl_enabled = true WHERE domain <> '' OR ssl_status = 'active';
  END IF;
END $$;
ALTER TABLE servers ADD COLUMN IF NOT EXISTS net_speed_mbps int NOT NULL DEFAULT 0;
ALTER TABLE servers ADD COLUMN IF NOT EXISTS timeshift_only boolean NOT NULL DEFAULT false;
ALTER TABLE servers ADD COLUMN IF NOT EXISTS geoip_enabled boolean NOT NULL DEFAULT false;
ALTER TABLE servers ADD COLUMN IF NOT EXISTS geoip_countries text[] NOT NULL DEFAULT '{}';
ALTER TABLE servers ADD COLUMN IF NOT EXISTS geoip_mode text NOT NULL DEFAULT 'high_priority';
ALTER TABLE servers ADD COLUMN IF NOT EXISTS private_ip text NOT NULL DEFAULT '';
-- 1.2.104: encrypted link main <-> load balancer (SHA-256 of the load balancer's certificate, unix time it was set up)
ALTER TABLE servers ADD COLUMN IF NOT EXISTS link_fp text NOT NULL DEFAULT '';
ALTER TABLE servers ADD COLUMN IF NOT EXISTS link_since bigint NOT NULL DEFAULT 0;
INSERT INTO settings(key, value) VALUES ('ondemand_balance_equal', 'true'), ('lb_offline_after_s', '30'), ('lb_heartbeat_s', '10'),
  ('lb_orphan_conn_ttl_s', '45'), ('lb_offline_admission', '"local"'), ('lb_partition_tolerance_h', '0'), ('auto_update_lbs', 'true')
ON CONFLICT (key) DO NOTHING;

-- 1.2.101: prebuffer 10 s by default; servers still on the old default (4 s) move to 10 s once
WITH m AS (INSERT INTO settings(key, value) VALUES ('prebuffer_default_10', 'true') ON CONFLICT (key) DO NOTHING RETURNING key)
UPDATE settings SET value = '10' WHERE key = 'client_prebuffer_s' AND value = '4' AND EXISTS (SELECT 1 FROM m);

-- 1.3.6: a proxy that fails (cannot reach the source) gives way to the others of its group; slowness does not
INSERT INTO settings(key, value) VALUES ('dash_proxy_failover', 'true') ON CONFLICT (key) DO NOTHING;
-- 1.3.6: the DASH buffer (dash_buffer_s, 30 s) replaces the DASH live delay: downloaded ahead, played as far behind live
INSERT INTO settings(key, value) VALUES ('dash_buffer_s', '30') ON CONFLICT (key) DO NOTHING;
DELETE FROM settings WHERE key = 'dash_live_delay_s';
-- 1.2.124: ClearKey channels download each segment once (the duplicate download is an option: twice the bandwidth)
INSERT INTO settings(key, value) VALUES ('dash_hedge_clearkey', 'false') ON CONFLICT (key) DO NOTHING;
-- 1.2.144: the duplicate download is back on ClearKey channels, only for a segment at risk of coming too late (about 10 % of
-- the bytes at most, one at a time per channel); turned on once, Settings can turn it off
WITH m AS (INSERT INTO settings(key, value) VALUES ('dash_hedge_smart', 'true') ON CONFLICT (key) DO NOTHING RETURNING key)
UPDATE settings SET value = 'true' WHERE key = 'dash_hedge_clearkey' AND EXISTS (SELECT 1 FROM m);

-- 1.2.118: security center (attack blocking on every public request of every server + security log)
CREATE TABLE IF NOT EXISTS security_events (
  id bigserial PRIMARY KEY,
  created_at timestamptz NOT NULL DEFAULT now(),
  last_at timestamptz NOT NULL DEFAULT now(),
  ip text NOT NULL,
  server_id bigint,
  kind text NOT NULL,
  rule text NOT NULL DEFAULT '',
  action text NOT NULL DEFAULT 'logged',
  method text NOT NULL DEFAULT '',
  path text NOT NULL DEFAULT '',
  detail text NOT NULL DEFAULT '',
  ua text NOT NULL DEFAULT '',
  country text NOT NULL DEFAULT '',
  hits integer NOT NULL DEFAULT 1
);
CREATE INDEX IF NOT EXISTS security_events_last ON security_events(last_at DESC);
CREATE INDEX IF NOT EXISTS security_events_ip ON security_events(ip, last_at DESC);
-- XUI.one /probe/<base64 stream path> calls logged before 1.2.140 held the line's password in clear base64: hidden
UPDATE security_events SET path = '/probe/***' WHERE path LIKE '/probe/%' AND path NOT LIKE '/probe/[%' AND path <> '/probe/***';
INSERT INTO settings(key, value) VALUES ('waf_enabled', 'true'), ('waf_mode', '"block"'), ('waf_ban_minutes', '5'), ('waf_sqli', 'true'),
  ('waf_xss', 'true'), ('waf_traversal', 'true'), ('waf_cmd', 'true'), ('waf_scanners', 'true'), ('waf_probes', 'true'),
  ('waf_404_limit', '40'), ('waf_denied_limit', '30'), ('waf_whitelist', '""'), ('keep_security_days', '30')
ON CONFLICT (key) DO NOTHING;
-- 1.2.120: block 5 min first, permanent if it keeps going; brute force tuned for real viewers (a typo is never blocked).
-- Applied once (before waf_perm_logins exists), only over the old defaults: values an admin changed are kept.
UPDATE settings s SET value = v.new::jsonb FROM (VALUES ('waf_ban_minutes', '60', '5'), ('ban_minutes', '15', '5'), ('auth_flood_limit', '10', '20'),
  ('bruteforce_username_attempts', '0', '10'), ('bruteforce_mac_attempts', '0', '10'), ('bruteforce_frequency', '300', '600')) v(key, old, new)
WHERE s.key = v.key AND s.value = v.old::jsonb AND NOT EXISTS (SELECT 1 FROM settings WHERE key = 'waf_perm_logins');
INSERT INTO settings(key, value) VALUES ('waf_perm_attacks', '1'), ('waf_perm_logins', '5'), ('waf_ssh', 'true'), ('ssh_bf_users', '4'),
  ('ssh_bf_fails', '10'), ('ssh_bf_fast', '5'), ('ssh_bf_window', '600'), ('ssh_perm_tries', '5') ON CONFLICT (key) DO NOTHING;
-- 1.2.121: while blocked only wrong logins count, 5 within 30 s (1.2.120 had 3). Once, only over the 1.2.120 default.
UPDATE settings SET value = '5'::jsonb WHERE key = 'waf_perm_logins' AND value = '3'::jsonb
  AND NOT EXISTS (SELECT 1 FROM settings WHERE key = 'waf_tuned_121');
INSERT INTO settings(key, value) VALUES ('waf_tuned_121', 'true') ON CONFLICT (key) DO NOTHING;

-- 1.2.123: API key of an account (trial API / line API, XC VM compatible)
ALTER TABLE users ADD COLUMN IF NOT EXISTS api_key text NOT NULL DEFAULT '';
CREATE UNIQUE INDEX IF NOT EXISTS users_api_key ON users(api_key) WHERE api_key <> '';

-- 1.2.128: full TMDB info like XC VM / XUI (original title, backdrop, trailer, cast, director, release date, country, age rating),
-- TMDB language per title, extra categories, direct source, seasons (name / summary / poster / air date), episode image / rating / date
ALTER TABLE movies ADD COLUMN IF NOT EXISTS original_name text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS backdrop text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS trailer text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS cast_names text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS director text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS release_date text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS country text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS age_rating text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS tmdb_language text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS category_ids bigint[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS direct_source boolean NOT NULL DEFAULT false;
ALTER TABLE series ADD COLUMN IF NOT EXISTS original_name text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS backdrop text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS trailer text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS cast_names text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS director text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS release_date text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS country text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS age_rating text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS episode_run_time int, ADD COLUMN IF NOT EXISTS tmdb_language text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS category_ids bigint[] NOT NULL DEFAULT '{}';
ALTER TABLE episodes ADD COLUMN IF NOT EXISTS image text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS rating numeric(3,1),
  ADD COLUMN IF NOT EXISTS release_date text NOT NULL DEFAULT '', ADD COLUMN IF NOT EXISTS direct_source boolean NOT NULL DEFAULT false;
CREATE INDEX IF NOT EXISTS movies_category_ids ON movies USING gin (category_ids);
CREATE INDEX IF NOT EXISTS series_category_ids ON series USING gin (category_ids);
CREATE TABLE IF NOT EXISTS seasons (
  series_id bigint NOT NULL REFERENCES series(id) ON DELETE CASCADE,
  season int NOT NULL,
  name text NOT NULL DEFAULT '',
  overview text NOT NULL DEFAULT '',
  poster text NOT NULL DEFAULT '',
  air_date text NOT NULL DEFAULT '',
  PRIMARY KEY (series_id, season)
);
-- a deleted category leaves the extra categories of the titles
CREATE OR REPLACE FUNCTION np_category_gone() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  UPDATE streams SET category_ids = array_remove(category_ids, OLD.id) WHERE OLD.id = ANY(category_ids);
  UPDATE movies SET category_ids = array_remove(category_ids, OLD.id) WHERE OLD.id = ANY(category_ids);
  UPDATE series SET category_ids = array_remove(category_ids, OLD.id) WHERE OLD.id = ANY(category_ids);
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS np_category_gone ON categories;
CREATE TRIGGER np_category_gone AFTER DELETE ON categories FOR EACH ROW EXECUTE FUNCTION np_category_gone();

-- 1.2.130: a watch folder can import once (switched off after its scan)
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS once boolean NOT NULL DEFAULT false;
-- 1.2.130: a Sonarr "[tvdbid-N]" series TMDB does not have is built from TVDB (XC VM TvdbFallback)
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS tvdb_fallback boolean NOT NULL DEFAULT true;
-- 1.2.130: watch folders imported from XC VM / XUI
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS import_ref text;
-- 1.2.131: XC VM server tree for movies / episodes played from a link (the least loaded of these servers delivers it)
ALTER TABLE movies ADD COLUMN IF NOT EXISTS server_ids bigint[] NOT NULL DEFAULT '{}';
ALTER TABLE episodes ADD COLUMN IF NOT EXISTS server_ids bigint[] NOT NULL DEFAULT '{}';
-- 1.2.131: XC VM "scan recursively" (folder import / watch folder)
ALTER TABLE watch_folders ADD COLUMN IF NOT EXISTS recursive boolean NOT NULL DEFAULT true;
-- 1.2.132: XC VM "adult content" per category (parental control: MAG / Ministra lock it behind the parental PIN, apps get is_adult);
-- added once from the names the panel used to detect (adult, xxx, 18+, porn), then the admin's choice
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = 'categories' AND column_name = 'is_adult') THEN
    ALTER TABLE categories ADD COLUMN is_adult boolean NOT NULL DEFAULT false;
    UPDATE categories SET is_adult = true WHERE name ~* '(adult|xxx|18\+|porn)';
  END IF;
END $$;
-- a new category named like adult content starts ticked (imports, inline creation, watch folders)
CREATE OR REPLACE FUNCTION np_category_adult() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT NEW.is_adult AND NEW.name ~* '(adult|xxx|18\+|porn)' THEN NEW.is_adult := true; END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS np_category_adult ON categories;
CREATE TRIGGER np_category_adult BEFORE INSERT ON categories FOR EACH ROW EXECUTE FUNCTION np_category_adult();
-- 1.2.132: movies and series by year (newest first) in apps and playlists
INSERT INTO settings(key, value) VALUES ('vod_sort_year', 'false') ON CONFLICT (key) DO NOTHING;

-- 1.2.134: Live streams > Restarts. Kind of each engine event: restart (the source dropped, the engine reconnected), fail (a connection attempt failed), switch (another source)
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'stream_log' AND column_name = 'kind') THEN
    ALTER TABLE stream_log ADD COLUMN kind text NOT NULL DEFAULT '';
    UPDATE stream_log SET kind = CASE WHEN message LIKE '% dropped after %' THEN 'restart' WHEN message LIKE '% failed: %' THEN 'fail' ELSE 'switch' END
      WHERE message LIKE '% dropped after %' OR message LIKE '% failed: %' OR message LIKE '%switching to %';
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS stream_log_kind_idx ON stream_log(stream_id, kind, created_at) WHERE kind <> '';
INSERT INTO settings(key, value) VALUES ('restart_window', '"24h"'), ('restart_warn', '10') ON CONFLICT (key) DO NOTHING;
INSERT INTO settings(key, value) VALUES ('online_colour_hours', '3'), ('online_yellow', '2'), ('online_orange', '5') ON CONFLICT (key) DO NOTHING;

-- 1.2.134: modules (like XC VM, with their own tables), from a .zip or a GitHub repository; full database access accepted at install
CREATE TABLE IF NOT EXISTS modules (
  id text PRIMARY KEY,
  name text NOT NULL,
  version text NOT NULL DEFAULT '',
  description text NOT NULL DEFAULT '',
  author text NOT NULL DEFAULT '',
  source text NOT NULL DEFAULT 'zip',
  repo text NOT NULL DEFAULT '',
  latest text NOT NULL DEFAULT '',
  enabled boolean NOT NULL DEFAULT true,
  manifest jsonb NOT NULL DEFAULT '{}',
  settings jsonb NOT NULL DEFAULT '{}',
  status text NOT NULL DEFAULT '',
  installed_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS module_migrations (
  module_id text NOT NULL REFERENCES modules(id) ON DELETE CASCADE,
  name text NOT NULL,
  applied_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (module_id, name)
);
-- 1.2.134: modules are checked before install (report kept), creator link
ALTER TABLE modules ADD COLUMN IF NOT EXISTS author_url text NOT NULL DEFAULT '';
ALTER TABLE modules ADD COLUMN IF NOT EXISTS scan jsonb NOT NULL DEFAULT '{}';
-- 1.2.134: deleting a channel, movie or series removes it from the bouquets too (any way it is deleted); files are never deleted
CREATE OR REPLACE FUNCTION np_bouquet_forget() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE c text := CASE TG_TABLE_NAME WHEN 'streams' THEN 'live_ids' WHEN 'movies' THEN 'movie_ids' ELSE 'series_ids' END;
BEGIN
  EXECUTE format('UPDATE bouquets b SET %1$I = ARRAY(SELECT u.x FROM unnest(b.%1$I) WITH ORDINALITY u(x, i) WHERE NOT EXISTS (SELECT 1 FROM o WHERE o.id = u.x) ORDER BY u.i) '
                 'WHERE b.%1$I && (SELECT array_agg(id) FROM o)', c);
  RETURN NULL;
END $$;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['streams', 'movies', 'series'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS np_bq_forget ON %I', t);
    EXECUTE format('CREATE TRIGGER np_bq_forget AFTER DELETE ON %I REFERENCING OLD TABLE AS o FOR EACH STATEMENT EXECUTE FUNCTION np_bouquet_forget()', t);
  END LOOP;
END $$;
UPDATE bouquets b SET live_ids = ARRAY(SELECT u.x FROM unnest(b.live_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM streams s WHERE s.id = u.x) ORDER BY u.i),
  movie_ids = ARRAY(SELECT u.x FROM unnest(b.movie_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM movies m WHERE m.id = u.x) ORDER BY u.i),
  series_ids = ARRAY(SELECT u.x FROM unnest(b.series_ids) WITH ORDINALITY u(x, i) WHERE EXISTS (SELECT 1 FROM series s WHERE s.id = u.x) ORDER BY u.i)
WHERE NOT (live_ids <@ ARRAY(SELECT id FROM streams) AND movie_ids <@ ARRAY(SELECT id FROM movies) AND series_ids <@ ARRAY(SELECT id FROM series));
-- 1.2.141: a module keeps its local port from one start / update to the next (channels made by a module may point to it)
ALTER TABLE modules ADD COLUMN IF NOT EXISTS port int;
-- 1.2.142: module API 2. A message per line shown in the apps (XC "message"; empty = Settings > Message in apps)
ALTER TABLE lines ADD COLUMN IF NOT EXISTS app_message text NOT NULL DEFAULT '';
-- events "line" and "content" for the modules that asked for them ("events": [...] in module.json): written only then,
-- sent by the panel every 2 s and removed
CREATE TABLE IF NOT EXISTS module_events (
  id bigserial PRIMARY KEY,
  type text NOT NULL,
  data jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE OR REPLACE FUNCTION np_mod_wants(k text) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM modules WHERE enabled AND jsonb_typeof(manifest->'events') = 'array' AND manifest->'events' ? k)
$$;
CREATE OR REPLACE FUNCTION np_mod_line_ev() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT np_mod_wants('line') THEN RETURN NULL; END IF;
  IF TG_OP = 'INSERT' THEN
    INSERT INTO module_events(type, data)
    SELECT 'line', jsonb_build_object('action', 'created', 'line_id', n.id, 'username', n.username, 'owner_id', n.owner_id, 'package_id', n.package_id,
                                      'expires_at', n.expires_at, 'max_connections', n.max_connections, 'is_trial', n.is_trial, 'enabled', n.enabled)
    FROM n ORDER BY n.id;
  ELSIF TG_OP = 'DELETE' THEN
    INSERT INTO module_events(type, data)
    SELECT 'line', jsonb_build_object('action', 'deleted', 'line_id', o.id, 'username', o.username, 'owner_id', o.owner_id) FROM o ORDER BY o.id;
  ELSE
    INSERT INTO module_events(type, data)
    SELECT 'line', jsonb_build_object(
      'action', CASE WHEN n.expires_at IS DISTINCT FROM o.expires_at AND (n.expires_at IS NULL OR n.expires_at > coalesce(o.expires_at, '-infinity')) THEN 'renewed'
                     WHEN n.enabled IS DISTINCT FROM o.enabled THEN CASE WHEN n.enabled THEN 'enabled' ELSE 'disabled' END
                     ELSE 'updated' END,
      'line_id', n.id, 'username', n.username, 'owner_id', n.owner_id, 'package_id', n.package_id, 'expires_at', n.expires_at,
      'max_connections', n.max_connections, 'is_trial', n.is_trial, 'enabled', n.enabled,
      'changed', to_jsonb(array_remove(ARRAY[
        CASE WHEN n.username IS DISTINCT FROM o.username THEN 'username' END, CASE WHEN n.password IS DISTINCT FROM o.password THEN 'password' END,
        CASE WHEN n.expires_at IS DISTINCT FROM o.expires_at THEN 'expires_at' END, CASE WHEN n.enabled IS DISTINCT FROM o.enabled THEN 'enabled' END,
        CASE WHEN n.max_connections IS DISTINCT FROM o.max_connections THEN 'max_connections' END,
        CASE WHEN n.package_id IS DISTINCT FROM o.package_id THEN 'package_id' END, CASE WHEN n.owner_id IS DISTINCT FROM o.owner_id THEN 'owner_id' END,
        CASE WHEN n.bouquet_ids IS DISTINCT FROM o.bouquet_ids THEN 'bouquet_ids' END, CASE WHEN n.is_trial IS DISTINCT FROM o.is_trial THEN 'is_trial' END,
        CASE WHEN n.app_message IS DISTINCT FROM o.app_message THEN 'app_message' END], NULL)))
    FROM n JOIN o ON o.id = n.id
    WHERE (n.username, n.password, n.expires_at, n.enabled, n.max_connections, n.package_id, n.owner_id, n.bouquet_ids, n.is_trial, n.app_message)
          IS DISTINCT FROM (o.username, o.password, o.expires_at, o.enabled, o.max_connections, o.package_id, o.owner_id, o.bouquet_ids, o.is_trial, o.app_message)
    ORDER BY n.id;
  END IF;
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS np_mod_line_i ON lines;
CREATE TRIGGER np_mod_line_i AFTER INSERT ON lines REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_mod_line_ev();
DROP TRIGGER IF EXISTS np_mod_line_d ON lines;
CREATE TRIGGER np_mod_line_d AFTER DELETE ON lines REFERENCING OLD TABLE AS o FOR EACH STATEMENT EXECUTE FUNCTION np_mod_line_ev();
DROP TRIGGER IF EXISTS np_mod_line_u ON lines;
CREATE TRIGGER np_mod_line_u AFTER UPDATE ON lines REFERENCING OLD TABLE AS o NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_mod_line_ev();
CREATE OR REPLACE FUNCTION np_mod_content_ev() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT np_mod_wants('content') THEN RETURN NULL; END IF;
  INSERT INTO module_events(type, data)
  SELECT 'content', jsonb_strip_nulls(jsonb_build_object('action', 'added', 'kind', TG_ARGV[0], 'id', (j->>'id')::bigint, 'name', j->>'name', 'title', j->>'title',
                                                         'category_id', j->'category_id', 'series_id', j->'series_id', 'season', j->'season', 'episode', j->'episode',
                                                         'year', j->'year'))
  FROM (SELECT to_jsonb(n) AS j FROM n) x ORDER BY (j->>'id')::bigint;
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS np_mod_content_i ON streams;
CREATE TRIGGER np_mod_content_i AFTER INSERT ON streams REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_mod_content_ev('channel');
DROP TRIGGER IF EXISTS np_mod_content_i ON movies;
CREATE TRIGGER np_mod_content_i AFTER INSERT ON movies REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_mod_content_ev('movie');
DROP TRIGGER IF EXISTS np_mod_content_i ON series;
CREATE TRIGGER np_mod_content_i AFTER INSERT ON series REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_mod_content_ev('series');
DROP TRIGGER IF EXISTS np_mod_content_i ON episodes;
CREATE TRIGGER np_mod_content_i AFTER INSERT ON episodes REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION np_mod_content_ev('episode');
-- 1.2.143: anti-block regions (like Xtream Masters). A region = countries + an on/off switch + its proxies: VPS proxies (they
-- reach every server) and HTTP(S) relays (Nginx / CDN in front of one server). Viewers of a region turned on go through its
-- proxies, shared out equally; a proxy or relay may belong to several regions. A line can be forced through a proxy (Force proxy)
-- 1.2.144: a channel can follow the name and / or the logo of its provider channel (XC VM / XUI "Sync Title"), checked
-- every 15 minutes; provider_id + provider_ref link it (set by an import, found in its source address, or chosen)
ALTER TABLE streams ADD COLUMN IF NOT EXISTS sync_name boolean NOT NULL DEFAULT false;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS sync_logo boolean NOT NULL DEFAULT false;
ALTER TABLE streams ADD COLUMN IF NOT EXISTS synced_at timestamptz;
ALTER TABLE servers DROP COLUMN IF EXISTS proxy_countries;
ALTER TABLE servers DROP COLUMN IF EXISTS proxy_paused;
-- a VPS proxy can reach the servers through one of your SOCKS5 / HTTP proxies (Proxies > Channel sources)
ALTER TABLE servers ADD COLUMN IF NOT EXISTS exit_proxy_id bigint REFERENCES source_proxies(id) ON DELETE SET NULL;
CREATE TABLE IF NOT EXISTS proxy_relays (
  id bigserial PRIMARY KEY,
  name text NOT NULL DEFAULT '',
  url text NOT NULL,
  server_id bigint NOT NULL REFERENCES servers(id) ON DELETE CASCADE,
  enabled boolean NOT NULL DEFAULT true,
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
-- relays without a server to choose (1.2.144): kind https (Nginx / CDN, /np-r/<server>/...) or socks5 (BIND)
ALTER TABLE proxy_relays ADD COLUMN IF NOT EXISTS kind text NOT NULL DEFAULT 'https';
ALTER TABLE proxy_relays ADD COLUMN IF NOT EXISTS check_msg text NOT NULL DEFAULT '';
ALTER TABLE proxy_relays ALTER COLUMN server_id DROP NOT NULL;
CREATE TABLE IF NOT EXISTS proxy_regions (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  countries text[] NOT NULL DEFAULT '{}',
  enabled boolean NOT NULL DEFAULT false,
  proxy_ids bigint[] NOT NULL DEFAULT '{}',
  relay_ids bigint[] NOT NULL DEFAULT '{}',
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE lines ADD COLUMN IF NOT EXISTS force_proxy boolean NOT NULL DEFAULT false;
-- the load balancers' copy of the lines follows every column it uses (restreamer, trial, server, ISP lock, Force proxy)
DROP TRIGGER IF EXISTS np_sync_u ON lines;
CREATE TRIGGER np_sync_u AFTER UPDATE OF username, password, owner_id, expires_at, max_connections, bouquet_ids, allowed_formats, enabled, lock_ip, lock_ua,
  is_restreamer, is_trial, force_server_id, isp_lock, isp_asn, force_proxy ON lines FOR EACH ROW
  WHEN (ROW(OLD.username, OLD.password, OLD.owner_id, OLD.expires_at, OLD.max_connections, OLD.bouquet_ids, OLD.allowed_formats, OLD.enabled, OLD.lock_ip,
            OLD.lock_ua, OLD.is_restreamer, OLD.is_trial, OLD.force_server_id, OLD.isp_lock, OLD.isp_asn, OLD.force_proxy)
        IS DISTINCT FROM ROW(NEW.username, NEW.password, NEW.owner_id, NEW.expires_at, NEW.max_connections, NEW.bouquet_ids, NEW.allowed_formats, NEW.enabled,
            NEW.lock_ip, NEW.lock_ua, NEW.is_restreamer, NEW.is_trial, NEW.force_server_id, NEW.isp_lock, NEW.isp_asn, NEW.force_proxy))
  EXECUTE FUNCTION np_sync_row();

-- NexStream phase 2: latency profile ("custom" = dash_buffer_s / client_prebuffer_s as set), buffer health measured
-- and shown only, memory manager accounting only (no limit, no standby) until turned on
INSERT INTO settings(key, value) VALUES ('latency_profile', '"custom"'), ('dash_buffer_health', '"observe"'), ('stream_mem_limit_mb', '0'),
  ('mem_adaptive', 'false') ON CONFLICT (key) DO NOTHING;
-- proxy switching inside a proxy group (1.2.145) off: each ClearKey / DASH channel stays on its own proxy, like 1.2.144
INSERT INTO settings(key, value) VALUES ('dash_proxy_switch', 'false') ON CONFLICT (key) DO NOTHING;

-- 1.2.150: API keys in Settings > API keys (np_apikeys); an account's API is turned off without losing its key
ALTER TABLE users ADD COLUMN IF NOT EXISTS api_enabled boolean NOT NULL DEFAULT true;

-- 1.2.150: API addresses (like XC VM's Admin API / Reseller API access codes): the Trial and Line APIs also answer at
-- /CODE/trial_api and /CODE/line_api for the keys of their kind; their own list (API page), turned off, never deleted
CREATE TABLE IF NOT EXISTS api_codes (
  id bigserial PRIMARY KEY,
  code text NOT NULL UNIQUE CHECK (code ~ '^[A-Za-z0-9]{4,32}$'),
  kind text NOT NULL CHECK (kind IN ('admin','reseller')),
  whitelist text NOT NULL DEFAULT '',
  enabled boolean NOT NULL DEFAULT true,
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
-- the XC VM API codes that were recreated as sign-in codes at the switch (notes "XC VM admin API code #7") move there
WITH m AS (DELETE FROM access_codes c WHERE notes ~ '^XC VM (admin|reseller) API code' AND NOT EXISTS (SELECT 1 FROM api_codes a WHERE a.code = c.code) RETURNING code, kind, whitelist, enabled, notes, created_at)
INSERT INTO api_codes(code, kind, whitelist, enabled, notes, created_at) SELECT code, kind, whitelist, enabled, notes, created_at FROM m ON CONFLICT (code) DO NOTHING;

-- 1.2.151: O11 API: a channel added or edited by an O11 script keeps its O11 id and its other O11 fields (event start / end...)
ALTER TABLE streams ADD COLUMN IF NOT EXISTS o11 jsonb NOT NULL DEFAULT '{}';

-- 1.2.162: a package can pre-check a subset of its bouquets by default on new lines (admin + resellers); the rest stay available.
-- Must be a subset of bouquet_ids; empty = pre-check all of the package's bouquets (previous behaviour).
ALTER TABLE packages ADD COLUMN IF NOT EXISTS default_bouquet_ids bigint[] NOT NULL DEFAULT '{}';

-- 1.2.163: logo drawn on a channel's picture by the engine (pure Go, no ffmpeg): {"url", "pos": tl|tr|bl|br, "size": % of
-- the height, "opacity": %}; empty = off. CPU guards for every server in the settings.
ALTER TABLE streams ADD COLUMN IF NOT EXISTS overlay jsonb NOT NULL DEFAULT '{}';
-- 1.2.167: logo library of the transcode (stream editor > Transcode), reused by any channel; streams.overlay->>'logo_id'
CREATE TABLE IF NOT EXISTS transcode_logos (
  id         bigserial PRIMARY KEY,
  name       text NOT NULL,
  mime       text NOT NULL,
  data       bytea NOT NULL,
  sha256     text NOT NULL UNIQUE,
  width      int NOT NULL,
  height     int NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO settings(key, value) VALUES ('logo_max_cores', '2'), ('logo_max_height', '576'), ('logo_cpu_stop_pct', '85') ON CONFLICT (key) DO NOTHING;

-- 1.2.171: the last test of each source of a channel (stream editor > Sources), shown under the source at the next opening
CREATE TABLE IF NOT EXISTS stream_source_tests (
  stream_id bigint NOT NULL REFERENCES streams(id) ON DELETE CASCADE,
  source    text NOT NULL,
  at        timestamptz NOT NULL DEFAULT now(),
  result    jsonb NOT NULL,
  PRIMARY KEY (stream_id, source)
);

-- 1.2.177: source 1 back while a backup plays: switch only once nobody watches (Settings > Streaming)
INSERT INTO settings(key, value) VALUES ('backup_stay_watched', 'true') ON CONFLICT (key) DO NOTHING;

-- 1.2.179: Categories > edit > Channel order: a channel added to (or moved into) a category goes at its end, also
-- after the admin ordered it (Sort order, then ID inside the category)
CREATE OR REPLACE FUNCTION np_stream_sort_end() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.category_id IS NOT NULL AND ((TG_OP = 'INSERT' AND NEW.sort = 0)
      OR (TG_OP = 'UPDATE' AND NEW.category_id IS DISTINCT FROM OLD.category_id AND NEW.sort = OLD.sort)) THEN
    NEW.sort := coalesce((SELECT max(sort) FROM streams WHERE category_id = NEW.category_id AND id <> NEW.id), 0) + 1;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS np_stream_sort_end ON streams;
CREATE TRIGGER np_stream_sort_end BEFORE INSERT OR UPDATE OF category_id ON streams FOR EACH ROW EXECUTE FUNCTION np_stream_sort_end();

-- 1.2.183: Settings > Playlists & API > Domains (like XC VM): every address viewers use, pointed to the server, behind
-- Cloudflare or a reverse proxy, no check required (the check is indicative). The default one stays the setting
-- public_host; a request on another listed domain keeps it in its links.
CREATE TABLE IF NOT EXISTS domains (
  id           bigserial PRIMARY KEY,
  address      text NOT NULL UNIQUE,
  check_status text NOT NULL DEFAULT '',
  check_detail text NOT NULL DEFAULT '',
  checked_at   timestamptz,
  created_at   timestamptz NOT NULL DEFAULT now()
);
UPDATE settings SET value = to_jsonb(lower(trim(value #>> '{}'))) WHERE key = 'public_host' AND value #>> '{}' <> lower(trim(value #>> '{}'));
INSERT INTO domains(address) SELECT lower(trim(value #>> '{}')) FROM settings
  WHERE key = 'public_host' AND coalesce(trim(value #>> '{}'), '') <> '' ON CONFLICT (address) DO NOTHING;

-- 1.2.184: the domains move to Servers > Edit server > Domains, like XC VM's "Domains & IPs": an ordered list per server
-- (main and load balancers). Main server: the first one goes in playlists and apps (the old default comes first).
-- Load balancer: the first one is the address its viewers are sent to.
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'domains' AND column_name = 'position') THEN
    ALTER TABLE domains ADD COLUMN position int NOT NULL DEFAULT 0;
    UPDATE domains d SET position = r.n FROM (
      SELECT id, row_number() OVER (ORDER BY (address = (SELECT lower(trim(value #>> '{}')) FROM settings WHERE key = 'public_host')) DESC, id) - 1 AS n
      FROM domains) r WHERE r.id = d.id;
  END IF;
END $$;
ALTER TABLE domains ADD COLUMN IF NOT EXISTS server_id bigint NOT NULL DEFAULT 1;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'domains_server_fk') THEN
    ALTER TABLE domains ADD CONSTRAINT domains_server_fk FOREIGN KEY (server_id) REFERENCES servers(id) ON DELETE CASCADE NOT VALID;
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS domains_server_idx ON domains(server_id, position);

-- 1.2.185: Edit server > Domains & IPs (main server): the domains offered when a line's playlist is downloaded (the
-- first one always), and a Let's Encrypt certificate of its own per domain if wanted (served by name, renewed 30 days
-- before it expires with the server's certificate)
ALTER TABLE domains ADD COLUMN IF NOT EXISTS playlist boolean NOT NULL DEFAULT true;
ALTER TABLE domains ADD COLUMN IF NOT EXISTS ssl_status text NOT NULL DEFAULT '';
ALTER TABLE domains ADD COLUMN IF NOT EXISTS ssl_expires timestamptz;

-- 1.2.185: modules: the libraries installed with them (requirements.txt, package.json, system packages), the result
-- shown on their row
ALTER TABLE modules ADD COLUMN IF NOT EXISTS libraries jsonb NOT NULL DEFAULT '{}';

-- 1.2.186: Country lock like XC VM: the Forced country of a line (viewers from another country are refused, the line no
-- longer follows Settings > Security > Allowed countries), the one of a package given to its lines, and Settings >
-- Security > "Override country with first connection" (a line with 1 connection and no country gets the country of its
-- first connection)
ALTER TABLE lines ADD COLUMN IF NOT EXISTS forced_country text NOT NULL DEFAULT '';
ALTER TABLE packages ADD COLUMN IF NOT EXISTS forced_country text NOT NULL DEFAULT '';
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'lines_forced_country_ck') THEN
    ALTER TABLE lines ADD CONSTRAINT lines_forced_country_ck CHECK (forced_country ~ '^([A-Z0-9]{2}|ALL)?$');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'packages_forced_country_ck') THEN
    ALTER TABLE packages ADD CONSTRAINT packages_forced_country_ck CHECK (forced_country ~ '^([A-Z0-9]{2}|ALL)?$');
  END IF;
END $$;
INSERT INTO settings(key, value) VALUES ('county_override_1st', 'false') ON CONFLICT (key) DO NOTHING;
-- the load balancers' copy of the lines also follows the forced country
DROP TRIGGER IF EXISTS np_sync_u ON lines;
CREATE TRIGGER np_sync_u AFTER UPDATE OF username, password, owner_id, expires_at, max_connections, bouquet_ids, allowed_formats, enabled, lock_ip, lock_ua,
  is_restreamer, is_trial, force_server_id, isp_lock, isp_asn, force_proxy, forced_country ON lines FOR EACH ROW
  WHEN (ROW(OLD.username, OLD.password, OLD.owner_id, OLD.expires_at, OLD.max_connections, OLD.bouquet_ids, OLD.allowed_formats, OLD.enabled, OLD.lock_ip,
            OLD.lock_ua, OLD.is_restreamer, OLD.is_trial, OLD.force_server_id, OLD.isp_lock, OLD.isp_asn, OLD.force_proxy, OLD.forced_country)
        IS DISTINCT FROM ROW(NEW.username, NEW.password, NEW.owner_id, NEW.expires_at, NEW.max_connections, NEW.bouquet_ids, NEW.allowed_formats, NEW.enabled,
            NEW.lock_ip, NEW.lock_ua, NEW.is_restreamer, NEW.is_trial, NEW.force_server_id, NEW.isp_lock, NEW.isp_asn, NEW.force_proxy, NEW.forced_country))
  EXECUTE FUNCTION np_sync_row();
-- Resellers > Edit > "Can set forced country" (XC VM): the reseller chooses the country of its lines when the package does not
ALTER TABLE users ADD COLUMN IF NOT EXISTS can_set_forced_country boolean NOT NULL DEFAULT false;
-- Reseller API: a reseller's key works from any IP, or only from the IPs it sets in My account
ALTER TABLE users ADD COLUMN IF NOT EXISTS api_ips text NOT NULL DEFAULT '';
-- group notices imported from XC VM as escaped HTML (e.g. "&lt;p&gt;&lt;br&gt;&lt;/p&gt;" = empty): plain text
UPDATE member_groups SET notice = btrim(regexp_replace(replace(replace(replace(replace(regexp_replace(regexp_replace(
    replace(replace(replace(replace(replace(replace(replace(notice, '&lt;', '<'), '&gt;', '>'), '&quot;', '"'), '&#039;', ''''), '&#39;', ''''), '&nbsp;', ' '), '&amp;', '&'),
    '<br\s*/?>|</p>|</div>|</li>', E'\n', 'gi'), '<[^>]*>', '', 'g'), '&lt;', '<'), '&gt;', '>'), '&nbsp;', ' '), '&amp;', '&'), E'\n\\s*\n(\\s*\n)+', E'\n\n', 'g'), E' \n\r\t')
  WHERE import_ref IS NOT NULL AND notice ~ '(&lt;|<)/?[a-zA-Z]';
-- Announcement cards (admin): a picture made from the admin's text, shown a few seconds to chosen viewers in place of the
-- channel's picture (MAG boxes watching films / series: the text), with who it was for and what became of it
CREATE TABLE IF NOT EXISTS announcement_cards (
  id bigserial PRIMARY KEY,
  title text NOT NULL DEFAULT '',
  body text NOT NULL DEFAULT '',
  secs int NOT NULL DEFAULT 15 CHECK (secs BETWEEN 5 AND 60),
  image bytea NOT NULL,
  target jsonb NOT NULL DEFAULT '{}',
  result jsonb NOT NULL DEFAULT '{}',
  created_by bigint REFERENCES users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Renewal cards: each reseller's own card for his clients whose subscription ends soon (owner_id 0: the admin's card for
-- the lines without a reseller). With the admin's approval on, a change waits for it: the approved copy is the one shown
-- (np_rcards, renewal.go)
CREATE TABLE IF NOT EXISTS reseller_cards (
  owner_id bigint PRIMARY KEY,
  enabled boolean NOT NULL DEFAULT false,
  admin_off boolean NOT NULL DEFAULT false,
  title text NOT NULL DEFAULT '',
  body text NOT NULL DEFAULT '',
  contacts jsonb NOT NULL DEFAULT '[]',
  qr int NOT NULL DEFAULT -1,
  style text NOT NULL DEFAULT 'night',
  secs int NOT NULL DEFAULT 15 CHECK (secs BETWEEN 5 AND 60),
  days_lang text NOT NULL DEFAULT 'en',
  logo bytea,
  pending boolean NOT NULL DEFAULT false,
  rejected boolean NOT NULL DEFAULT false,
  reject_reason text NOT NULL DEFAULT '',
  approved jsonb,
  approved_logo bytea,
  approved_ver bigint NOT NULL DEFAULT 0,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- proxy groups (1.5.0): a channel keeps its proxy; when it fails, the other proxies of its group take over (Settings >
-- dash_proxy_failover / dash_proxy_switch). A proxy is in one group at most; a proxy in no group has no backup
CREATE TABLE IF NOT EXISTS proxy_groups (
  id bigserial PRIMARY KEY,
  name text NOT NULL,
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS proxy_groups_name ON proxy_groups (lower(name));
ALTER TABLE source_proxies ADD COLUMN IF NOT EXISTS group_id bigint REFERENCES proxy_groups(id) ON DELETE SET NULL;
-- the load balancers' copy follows a proxy's group too (the backups of its channels)
DROP TRIGGER IF EXISTS np_sync_u ON source_proxies;
CREATE TRIGGER np_sync_u AFTER UPDATE OF url, enabled, group_id ON source_proxies FOR EACH ROW
  WHEN (ROW(OLD.url, OLD.enabled, OLD.group_id) IS DISTINCT FROM ROW(NEW.url, NEW.enabled, NEW.group_id)) EXECUTE FUNCTION np_sync_row();

-- per-source proxy (1.5.0, Edit stream > Sources): one entry per source, same order. '' = the channel's Source proxy,
-- 'direct' = never by a proxy, 'p:<id>' = that proxy (its group as backups), 'g:<id>' = a proxy group (the channels are
-- shared out among its proxies, the others as backups). Used only while that source is the one played
ALTER TABLE streams ADD COLUMN IF NOT EXISTS source_proxy text[] NOT NULL DEFAULT '{}';
CREATE OR REPLACE FUNCTION np_src_path(sid bigint, m text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE u text; gid bigint; pid bigint; urls text[];
BEGIN
  IF m IS NULL OR m = '' THEN RETURN 'null'::jsonb; END IF;
  IF m ~ '^p:[0-9]+$' THEN
    pid := substr(m, 3)::bigint;
    SELECT url, group_id INTO u, gid FROM source_proxies WHERE id = pid AND enabled;
    IF u IS NOT NULL THEN
      RETURN jsonb_build_object('proxy', u, 'alts', coalesce((SELECT jsonb_agg(url ORDER BY id) FROM source_proxies WHERE enabled AND id <> pid AND group_id = gid), '[]'));
    END IF;
  ELSIF m ~ '^g:[0-9]+$' THEN
    -- rendezvous hashing: each channel gets its own proxy of the group; a proxy added or removed moves few channels
    SELECT array_agg(url ORDER BY md5(sid::text || ':' || id::text)) INTO urls FROM source_proxies WHERE enabled AND group_id = substr(m, 3)::bigint;
    IF cardinality(urls) > 0 THEN
      RETURN jsonb_build_object('proxy', urls[1], 'alts', to_jsonb(coalesce(urls[2:], '{}')));
    END IF;
  END IF;
  RETURN jsonb_build_object('proxy', '', 'alts', '[]'::jsonb);
END $$;
CREATE OR REPLACE FUNCTION np_src_paths(sid bigint, modes text[]) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM unnest(modes) m WHERE coalesce(m, '') <> '') THEN '[]'::jsonb
         ELSE (SELECT jsonb_agg(np_src_path(sid, m) ORDER BY i) FROM unnest(modes) WITH ORDINALITY AS t(m, i)) END
$$;
DROP TRIGGER IF EXISTS np_sync_u ON streams;
CREATE TRIGGER np_sync_u AFTER UPDATE OF name, sources, proxy_id, user_agent, headers, enabled, always_on, stopped, server_ids, server_tree, tree_fallback,
  tv_archive, tv_archive_days, archive_server_id, drm_keys, stream_type, playlist, tracks, source_proxy ON streams FOR EACH ROW
  WHEN (ROW(OLD.name, OLD.sources, OLD.proxy_id, OLD.user_agent, OLD.headers, OLD.enabled, OLD.always_on, OLD.stopped, OLD.server_ids, OLD.server_tree,
            OLD.tree_fallback, OLD.tv_archive, OLD.tv_archive_days, OLD.archive_server_id, OLD.drm_keys, OLD.stream_type, OLD.playlist, OLD.tracks, OLD.source_proxy)
        IS DISTINCT FROM ROW(NEW.name, NEW.sources, NEW.proxy_id, NEW.user_agent, NEW.headers, NEW.enabled, NEW.always_on, NEW.stopped, NEW.server_ids,
            NEW.server_tree, NEW.tree_fallback, NEW.tv_archive, NEW.tv_archive_days, NEW.archive_server_id, NEW.drm_keys, NEW.stream_type, NEW.playlist, NEW.tracks, NEW.source_proxy))
  EXECUTE FUNCTION np_sync_row();

-- 1.6.2: logos and posters saved on this server (own files, like XC VM / XUI images): a file of the logo folders by its
-- path or its name, or XC VM / XUI "s:1:/images/x.png" (its file name); apps get <this server>/images/<name>: np_img
-- gives '@np-img@' || name, the panel puts the address the app used in its place (np_logos:imgs/2, same rules: rel/1)
INSERT INTO settings(key, value) VALUES ('logo_dirs', '"/var/lib/nexpanel/logos"') ON CONFLICT (key) DO NOTHING;
CREATE OR REPLACE FUNCTION np_img(t text) RETURNS text LANGUAGE sql STABLE PARALLEL SAFE AS $$
  SELECT CASE
    WHEN t IS NULL OR t = '' THEN t
    WHEN t ~ '^s:[0-9]+:' THEN coalesce('@np-img@' || nullif(regexp_replace(t, '^s:[0-9]+:(.*/)?', ''), ''), t)
    WHEN t ~ '^[a-zA-Z][a-zA-Z0-9+.-]*:' OR t LIKE '//%' THEN t
    WHEN left(t, 1) = '/' THEN coalesce((SELECT '@np-img@' || substr(t, length(z.d) + 2)
        FROM settings s, LATERAL (SELECT rtrim(btrim(x), '/') AS d FROM regexp_split_to_table(s.value #>> '{}', '[\n,]') AS x) z
        WHERE s.key = 'logo_dirs' AND left(z.d, 1) = '/' AND length(t) > length(z.d) + 1 AND left(t, length(z.d) + 1) = z.d || '/' LIMIT 1), t)
    ELSE coalesce('@np-img@' || nullif(regexp_replace(t, '^(\./)+', ''), ''), t)
  END $$;

-- 1.6.3: an update keeps the status videos (cards off, default words ready), the Too many connections card of 1.6.2 as the
-- admin wrote it
INSERT INTO settings(key, value) SELECT 'status_cards', '{"offline": {"on": false, "title": "This channel is unavailable right now", "body": "It will be back soon. Try another channel or come back in a few minutes.", "style": "night"}, "banned": {"on": false, "title": "This account is disabled", "body": "Contact your provider to get your access back.", "style": "alert"}, "expired": {"on": false, "title": "Your subscription has expired", "body": "Contact your provider to renew it and watch again.", "style": "alert"}, "expiring": {"on": false, "title": "Your subscription ends soon", "body": "Contact your provider to renew it and keep watching without a break.", "style": "light"}}'::jsonb || jsonb_build_object('connections',
    coalesce((SELECT value FROM settings WHERE key = 'conn_card'), '{"on": false, "title": "This account is already in use", "body": "This subscription is already playing on another device. Stop it there, then try again.", "style": "alert"}'::jsonb))
ON CONFLICT (key) DO NOTHING;
DELETE FROM settings WHERE key = 'conn_card';

-- 1.6.4: Logs > Client logs (like XC VM): each refused connection attempt of a line, with what was tried
CREATE TABLE IF NOT EXISTS client_logs (
  id bigserial PRIMARY KEY,
  created_at timestamptz NOT NULL DEFAULT now(),
  last_at timestamptz NOT NULL DEFAULT now(),
  hits integer NOT NULL DEFAULT 1,
  reason text NOT NULL,
  message text NOT NULL DEFAULT '',
  line_id bigint,
  username text NOT NULL DEFAULT '',
  password text NOT NULL DEFAULT '',
  kind text NOT NULL DEFAULT '',
  content_id bigint,
  url text NOT NULL DEFAULT '',
  ip text NOT NULL DEFAULT '',
  country text NOT NULL DEFAULT '',
  ua text NOT NULL DEFAULT '',
  server_id bigint
);
CREATE INDEX IF NOT EXISTS client_logs_last ON client_logs(last_at DESC);
CREATE INDEX IF NOT EXISTS client_logs_ip ON client_logs(ip, id DESC);
CREATE INDEX IF NOT EXISTS client_logs_line ON client_logs(line_id, id DESC);
CREATE INDEX IF NOT EXISTS client_logs_reason ON client_logs(reason, id DESC);
INSERT INTO settings(key, value) VALUES ('keep_client_logs_days', '30') ON CONFLICT (key) DO NOTHING;
-- 1.6.5: apps (a part of their user agent, one per line) getting every quality on the channels giving apps every quality
INSERT INTO settings(key, value) VALUES ('abr_apps', '""') ON CONFLICT (key) DO NOTHING;
-- 1.6.7 (GitHub #15): extra HTTP / HTTPS ports per server, and the ports of the main server the admin & reseller panel answers on (empty = every port)
ALTER TABLE servers ADD COLUMN IF NOT EXISTS extra_http_ports int[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS extra_https_ports int[] NOT NULL DEFAULT '{}', ADD COLUMN IF NOT EXISTS panel_ports int[] NOT NULL DEFAULT '{}';
-- 1.6.9 (#18): player API "Duplicate streams in legacy apps" (live, movies, series), off like XC_VM; replaces 1.6.8's vod_extra_categories
INSERT INTO settings(key, value) VALUES ('category_duplicates', 'false') ON CONFLICT (key) DO NOTHING;
DELETE FROM settings WHERE key = 'vod_extra_categories';
-- 1.6.15: Settings > Integrations > Trusted proxies (reverse proxies in front of the servers, like Nginx set_real_ip_from / real_ip_header)
INSERT INTO settings(key, value) VALUES ('trusted_proxies', '""'), ('real_ip_header', '"auto"') ON CONFLICT (key) DO NOTHING;
-- 1.6.16: every reconnect of a channel is a restart (Live streams > Restarts), not only "dropped after": the ones of the window
UPDATE stream_log SET kind = 'restart' WHERE kind = '' AND created_at > now() - interval '7 days' AND message LIKE '%, reconnecting';
-- 1.6.17: Logs > Panel errors (GitHub #19): the panel's own warnings and errors, kept 14 days
CREATE TABLE IF NOT EXISTS panel_log (
  id bigserial PRIMARY KEY,
  level text NOT NULL DEFAULT 'error',
  source text NOT NULL DEFAULT '',
  message text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS panel_log_created_idx ON panel_log(created_at DESC);
DELETE FROM panel_log WHERE created_at < now() - interval '14 days';
-- 1.6.25: HLS sources read at the pace they play (XC VM "Force Read Native on for all HLS streams"), on by default
INSERT INTO settings(key, value) VALUES ('hls_read_native', 'true') ON CONFLICT (key) DO NOTHING;
-- 1.6.26: Backups > Keep a copy on every server (the panel backups also sent to the other servers), off by default
INSERT INTO settings(key, value) VALUES ('backup_copy_servers', 'false') ON CONFLICT (key) DO NOTHING;
