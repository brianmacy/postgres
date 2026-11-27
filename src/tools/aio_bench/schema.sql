-- aio_bench schema.  psql -v scale=N: N million rows per table.  Keys are uniform and scattered, so with the
-- data set larger than memory nearly every leaf and heap access of a query is a different, uncached page.
\set ON_ERROR_STOP on
\set rows (:scale * 1000000)
SET maintenance_work_mem = '2GB';
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

CREATE TABLE aio_bench_meta (scale int NOT NULL, nrows int8 NOT NULL, ngroups int8 NOT NULL);
INSERT INTO aio_bench_meta VALUES (:scale, :rows, :rows / 3);

-- t: int8 key lookups by IN list (saop_*, point*)
CREATE TABLE t (id int8 NOT NULL, pad text NOT NULL) WITH (fillfactor = 100);
INSERT INTO t SELECT g, repeat(md5(g::text), 6) FROM generate_series(1, :rows) g;
ALTER TABLE t ADD PRIMARY KEY (id);

-- pairs: lookups by (a, b) pairs against a 3-column unique index (rowin).  a = g * K mod p is a
-- permutation of g (p prime > nrows), so consecutive rows have unrelated keys.
CREATE TABLE pairs (id int8 NOT NULL, a int8 NOT NULL, b int4 NOT NULL, c int4 NOT NULL, pad text NOT NULL)
  WITH (fillfactor = 100);
INSERT INTO pairs SELECT g, (g * 2654435761) % 4294967311, (g % 20)::int4 + 1, 0, repeat(md5(g::text), 3)
  FROM generate_series(1, :rows) g;
CREATE UNIQUE INDEX pairs_a_b_c ON pairs (a, b, c);

-- j1 -> j2 -> j3: a three-table nested-loop existence check (chain).  Each group has 3 members spread
-- across the whole table (grp = g mod ngroups), so its rows share no pages.
CREATE TABLE j1 (grp int8 NOT NULL, id int8 NOT NULL) WITH (fillfactor = 100);
INSERT INTO j1 SELECT g % (:rows / 3) + 1, g FROM generate_series(1, :rows) g;
ALTER TABLE j1 ADD PRIMARY KEY (grp, id);
CREATE TABLE j2 (id int8 NOT NULL, src int4 NOT NULL, k int8 NOT NULL) WITH (fillfactor = 100);
INSERT INTO j2 SELECT g, (g % 10)::int4 + 1, g FROM generate_series(1, :rows) g;
ALTER TABLE j2 ADD PRIMARY KEY (id);
CREATE TABLE j3 (src int4 NOT NULL, k int8 NOT NULL, pad text NOT NULL) WITH (fillfactor = 100);
INSERT INTO j3 SELECT (g % 10)::int4 + 1, g, repeat(md5(g::text), 4) FROM generate_series(1, :rows) g;
CREATE UNIQUE INDEX j3_k_src ON j3 (k, src);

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
 WHERE relname IN ('t', 'pairs', 'j1', 'j2', 'j3', 'ins') ORDER BY relname;
SELECT pg_size_pretty(pg_database_size(current_database())) AS database_size;
