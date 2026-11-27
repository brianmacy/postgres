-- aio_bench schema.  psql -v scale=N: N million rows per table.  Keys are uniform and scattered, so with the
-- data set larger than memory nearly every leaf and heap access of a query is a different, uncached page.
\set ON_ERROR_STOP on
\set rows (:scale * 1000000)
SET maintenance_work_mem = '2GB';
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

CREATE TABLE aio_bench_meta (scale int NOT NULL, nrows int8 NOT NULL, ents int8 NOT NULL);
INSERT INTO aio_bench_meta VALUES (:scale, :rows, :rows / 3);

-- t: int8 key lookups by IN list (saop_*, point*)
CREATE TABLE t (id int8 NOT NULL, pad text NOT NULL) WITH (fillfactor = 100);
INSERT INTO t SELECT g, repeat(md5(g::text), 6) FROM generate_series(1, :rows) g;
ALTER TABLE t ADD PRIMARY KEY (id);

-- lf: lookups by (hash, ftype) pairs against a 3-column unique index (rowin).  hash = g * K mod p is a
-- permutation of g (p prime > nrows), so consecutive rows have unrelated keys.
CREATE TABLE lf (id int8 NOT NULL, hash int8 NOT NULL, ftype int4 NOT NULL, anon int4 NOT NULL, pad text NOT NULL)
  WITH (fillfactor = 100);
INSERT INTO lf SELECT g, (g * 2654435761) % 4294967311, (g % 20)::int4 + 1, 0, repeat(md5(g::text), 3)
  FROM generate_series(1, :rows) g;
CREATE UNIQUE INDEX lf_sk ON lf (hash, ftype, anon);

-- okey -> obs -> rec: a three-table nested-loop existence check (chain).  Each entity has 3 members spread
-- across the whole table (ent = g mod ents), so its rows share no pages.
CREATE TABLE okey (ent_id int8 NOT NULL, obs_id int8 NOT NULL) WITH (fillfactor = 100);
INSERT INTO okey SELECT g % (:rows / 3) + 1, g FROM generate_series(1, :rows) g;
ALTER TABLE okey ADD PRIMARY KEY (ent_id, obs_id);
CREATE TABLE obs (obs_id int8 NOT NULL, src int4 NOT NULL, k int8 NOT NULL) WITH (fillfactor = 100);
INSERT INTO obs SELECT g, (g % 10)::int4 + 1, g FROM generate_series(1, :rows) g;
ALTER TABLE obs ADD PRIMARY KEY (obs_id);
CREATE TABLE rec (src int4 NOT NULL, k int8 NOT NULL, pad text NOT NULL) WITH (fillfactor = 100);
INSERT INTO rec SELECT (g % 10)::int4 + 1, g, repeat(md5(g::text), 4) FROM generate_series(1, :rows) g;
CREATE UNIQUE INDEX rec_sk ON rec (k, src);

-- ins: multi-row inserts (insert).  Each statement adds rows for one new e and random f, so the primary key
-- takes one leaf and ins_f takes one random leaf per row.
CREATE TABLE ins (e int8 NOT NULL, f int8 NOT NULL, t int4 NOT NULL, pad text NOT NULL);
INSERT INTO ins SELECT (g * 2654435761) % 4294967311, g, (g % 20)::int4 + 1, md5(g::text)
  FROM generate_series(1, :rows) g;
ALTER TABLE ins ADD PRIMARY KEY (e, f);
CREATE INDEX ins_f ON ins (f);

VACUUM (ANALYZE, FREEZE);
CHECKPOINT;
SELECT relname, pg_size_pretty(pg_total_relation_size(oid)) FROM pg_class
 WHERE relname IN ('t', 'lf', 'okey', 'obs', 'rec', 'ins') ORDER BY relname;
SELECT pg_size_pretty(pg_database_size(current_database())) AS database_size;
