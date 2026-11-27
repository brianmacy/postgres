-- aio_bench write-path table (update workload).  psql -v scale=N: N million rows, same row count as t.
-- fillfactor 80 and an update of one fixed-width, unindexed column keep every update HOT: the table does not
-- grow and no index is touched, so each update dirties exactly one random heap page.  With the table larger than
-- shared_buffers, the dirty pages must be written by the background writer, the checkpointer or, when neither
-- keeps up, the client backend that needs a clean buffer.
\set ON_ERROR_STOP on
\set rows (:scale * 1000000)
SET maintenance_work_mem = '2GB';
CREATE TABLE u (id int8 NOT NULL, n int4 NOT NULL, pad text NOT NULL) WITH (fillfactor = 80);
INSERT INTO u SELECT g, 0, repeat(md5(g::text), 6) FROM generate_series(1, :rows) g;
ALTER TABLE u ADD PRIMARY KEY (id);
VACUUM (ANALYZE, FREEZE) u;
CHECKPOINT;
SELECT 'u', pg_size_pretty(pg_total_relation_size('u'));
