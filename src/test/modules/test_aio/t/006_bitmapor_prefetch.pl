# Copyright (c) 2025-2026, PostgreSQL Global Development Group

# Test BitmapOr's prefetching of its bitmap index scans' leaf pages
# (index_prefetch_first) with pages that actually have to be read.

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use TestAio;


# The OR's arms look up keys 331 apart, so each arm needs its own leaf page
my $narms = 40;
my @keys = map { 1 + 331 * $_ } (0 .. $narms - 1);

# An OR of point lookups on (a, b), b's value given as $btype
sub or_query
{
	my ($btype, @k) = @_;

	return 'SELECT count(*), sum(a) FROM bo_tbl WHERE '
	  . join(' OR ', map { "(a = $_ AND b = " . ($_ % 20 + 1) . "::$btype)" } @k);
}

my $node = PostgreSQL::Test::Cluster->new('test');
$node->init();

TestAio::configure($node);

$node->append_conf(
	'postgresql.conf', qq(
max_connections=8
io_method=worker
shared_buffers=32MB
));

$node->start();
test_setup($node);
$node->stop();


foreach my $method (TestAio::supported_io_methods())
{
	$node->adjust_conf('postgresql.conf', 'io_method', $method);
	$node->start();
	test_prefetch_reads($method, $node);
	test_prefetch_params($method, $node);
	SKIP:
	{
		skip 'prefetch read errors need io_method other than sync', 5
		  if $method eq 'sync';
		skip 'injection points not supported by this build', 5
		  unless $ENV{enable_injection_points} eq 'yes';
		test_prefetch_read_errors($method, $node);
	}
	$node->stop();
}

done_testing();


sub test_setup
{
	my $node = shift;

	# A few hundred leaf pages and a root page above level 1.  Some NULLs, so
	# that NULLS FIRST changes where keys are.
	$node->safe_psql(
		'postgres', qq(
CREATE EXTENSION test_aio;
CREATE EXTENSION pageinspect;

CREATE TABLE bo_tbl(a int8, b int2, c int4);
INSERT INTO bo_tbl SELECT i, i % 20 + 1, i FROM generate_series(1, 50000) i;
INSERT INTO bo_tbl SELECT NULL, i % 20 + 1, NULL FROM generate_series(1, 500) i;
CREATE INDEX bo_idx ON bo_tbl(a, b) WITH (FILLFACTOR=10);
CREATE INDEX bo_c_idx ON bo_tbl(c);
VACUUM ANALYZE bo_tbl;
));
	ok(1, "setup");
}


# Set up a session for bitmap scans, with a helper to get EXPLAIN output
sub bitmap_psql
{
	my $node = shift;

	my $psql = $node->background_psql('postgres', on_error_stop => 0);

	$psql->query_safe(
		qq(
CREATE FUNCTION pg_temp.explain_json(q text) RETURNS jsonb LANGUAGE plpgsql AS \$\$
DECLARE plan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, IO, COSTS OFF, TIMING OFF, SUMMARY OFF, FORMAT JSON) ' || q INTO plan;
  RETURN plan;
END \$\$;
SET enable_seqscan = off;
SET enable_indexscan = off;
SET enable_indexonlyscan = off;
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET effective_io_concurrency = 16;
SET debug_btree_array_prefetch = on;
));
	return $psql;
}

# Read every page of an index into shared buffers, then evict its leaf pages,
# so that the pages above the leaf level are cached and the leaf pages aren't
sub evict_leaves
{
	my ($psql, $index) = @_;

	$psql->query_safe(qq(SELECT evict_rel('$index')));
	$psql->query_safe(
		qq(SELECT count(invalidate_rel_block('$index', blkno::int))
		   FROM generate_series(1, pg_relation_size('$index') / 8192 - 1) blkno
		   WHERE (bt_page_stats('$index', blkno::int)).btpo_level = 0));
}

# Sum a counter over all nodes of the query's EXPLAIN output
sub explain_counter
{
	my ($psql, $sql, $counter) = @_;

	return $psql->query_safe(
		qq(SELECT coalesce(sum(p::int8), 0) FROM
		     jsonb_path_query(pg_temp.explain_json(\$q\$$sql\$q\$),
		                      'strict \$.**."$counter"') p));
}

# Run the query with its index's leaf pages evicted.  Return the number of
# bitmap index scans that read pages themselves, and the number of their leaf
# pages that were prefetched.  The query runs once beforehand, so that the
# catalog pages it needs (for cross-type key comparisons, say) are cached and
# don't count as reads.
sub evicted_reads
{
	my ($psql, $sql) = @_;

	$psql->query_safe($sql);
	evict_leaves($psql, 'bo_idx');
	return split(
		/\|/,
		$psql->query_safe(
			qq(WITH p AS (SELECT pg_temp.explain_json(\$q\$$sql\$q\$) AS plan)
			   SELECT
			     (SELECT count(*) FROM jsonb_path_query((SELECT plan FROM p),
			        'strict \$.** ? (\@."Node Type" == "Bitmap Index Scan")') s
			      WHERE (s->>'Shared Read Blocks')::int8 > 0),
			     (SELECT coalesce(sum(r::int8), 0) FROM jsonb_path_query((SELECT plan FROM p),
			        'strict \$.**."Index Page Prefetch Reads"') r))));
}

sub test_prefetch_reads
{
	my $io_method = shift;
	my $node = shift;

	my $psql = bitmap_psql($node);

	# The index's key columns in different orders, and keys of the column's
	# type and of another type
	foreach my $variant (
		[ '(a, b)', 'int2' ],
		[ '(a, b)', 'int4' ],
		[ '(a DESC, b)', 'int2' ],
		[ '(a NULLS FIRST, b DESC)', 'int4' ])
	{
		my ($cols, $btype) = @$variant;
		my $name = "$io_method: $cols, $btype keys";
		my $sql = or_query($btype, @keys);

		$psql->query_safe(
			qq(DROP INDEX bo_idx;
			   CREATE INDEX bo_idx ON bo_tbl$cols WITH (FILLFACTOR=10)));

		$psql->query_safe(qq(SET debug_btree_array_prefetch = off));
		my $expected = $psql->query_safe($sql);
		like($expected, qr/^$narms\|/, "$name: expected rows");
		$psql->query_safe(qq(SET debug_btree_array_prefetch = on));

		# Trying the second scan before running the first one starts a read
		# of its leaf page, which starts prefetching.  Only the first scan
		# reads its leaf page itself, so a prefetch of the wrong leaf would
		# show up as a read in its scan.
		my ($readers, $pfreads) = evicted_reads($psql, $sql);
		if ($io_method eq 'sync')
		{
			is("$readers|$pfreads", "$narms|0",
				"$name: no prefetching with io_method=sync");
		}
		else
		{
			is("$readers|$pfreads", "1|" . ($narms - 1),
				"$name: leaf pages prefetched");
		}

		evict_leaves($psql, 'bo_idx');
		is($psql->query_safe($sql), $expected, "$name: evicted: same rows");

		# Once cached, trying the second scan finds its leaf page in shared
		# buffers, so there's no more prefetching
		is($psql->query_safe($sql), $expected, "$name: cached: same rows");
		is(explain_counter($psql, $sql, 'Index Page Prefetches'),
			$io_method eq 'sync' ? 0 : 1, "$name: cached: no prefetching");
	}

	# Arms that prefetching doesn't handle are skipped: a non-"=" key, and
	# an arm that can't match anything
	my $sql = or_query('int2', @keys);
	$sql =~ s/b = (\d+)::int2\)/b >= $1::int2)/g;
	my ($readers, $pfreads) = evicted_reads($psql, $sql);
	is("$readers|$pfreads", "$narms|0",
		"$io_method: non-equality keys: no prefetching");
	like($psql->query_safe($sql), qr/^$narms\|/,
		"$io_method: non-equality keys: expected rows");

	$sql = or_query('int2', @keys) . ' OR (a = 5 AND a = 6 AND b = 1::int2)';
	($readers, $pfreads) = evicted_reads($psql, $sql);
	is("$readers|$pfreads",
		$io_method eq 'sync' ? "$narms|0" : "1|" . ($narms - 1),
		"$io_method: contradictory arm: prefetched the others");
	like($psql->query_safe($sql), qr/^$narms\|/,
		"$io_method: contradictory arm: expected rows");

	# Inputs that aren't bitmap index scans, and scans with array keys, are
	# run without prefetching for them; the others are still prefetched for
	my @arms = map { "(a = $_ AND b = " . ($_ % 20 + 1) . "::int2)" } @keys;
	splice(@arms, 5, 0,
		'(c > 49990 AND a > 49990)',
		"(a = ANY ('{40001, 45001}') AND b = 2::int2)");
	$sql = 'SELECT count(*), sum(a) FROM bo_tbl WHERE ' . join(' OR ', @arms);
	like(
		$psql->query_safe(qq(EXPLAIN (COSTS OFF) $sql)),
		qr/BitmapOr.*BitmapAnd.*= ANY/s,
		"$io_method: mixed inputs: BitmapAnd and array key inputs");
	($readers, $pfreads) = evicted_reads($psql, $sql);
	is("$readers|$pfreads",
		$io_method eq 'sync' ? ($narms + 1) . "|0" : "2|" . ($narms - 1),
		"$io_method: mixed inputs: prefetched for the others");
	like($psql->query_safe($sql), qr/^52\|/,
		"$io_method: mixed inputs: expected rows");

	# No prefetching without IO concurrency
	$psql->query_safe(qq(SET effective_io_concurrency = 0));
	($readers, $pfreads) = evicted_reads($psql, or_query('int2', @keys));
	is("$readers|$pfreads", "$narms|0",
		"$io_method: effective_io_concurrency = 0: no prefetching");
	$psql->query_safe(qq(SET effective_io_concurrency = 16));

	$psql->quit();
}


# Keys from parameters: a parameterized BitmapOr on the inner side of a
# nested loop, rescanned for each outer row, and a generic plan whose keys
# are parameters, one of them NULL
sub test_prefetch_params
{
	my $io_method = shift;
	my $node = shift;

	my $psql = bitmap_psql($node);

	# The third scan's key on b is NULL for the first outer row only
	my @arms =
	  map { "(a = o.k * 10000 + $_ AND b = ((o.k * 10000 + $_) % 20 + 1)::int2)" }
	  @keys[ 0 .. 19 ];
	$arms[2] =~ s/::int2\)$/::int2 + 0 * NULLIF(o.k, 0))/;
	my $sql =
	    'SELECT count(*), sum(s.a) FROM (VALUES (0), (1), (2), (3)) o(k), '
	  . 'LATERAL (SELECT a FROM bo_tbl WHERE '
	  . join(' OR ', @arms) . ') s';
	my $plan = $psql->query_safe(qq(EXPLAIN (COSTS OFF) $sql));
	like($plan, qr/Nested Loop.*BitmapOr/s,
		"$io_method: nested loop: inner BitmapOr");

	$psql->query_safe(qq(SET debug_btree_array_prefetch = off));
	my $expected = $psql->query_safe($sql);
	like($expected, qr/^79\|/, "$io_method: nested loop: expected rows");
	$psql->query_safe(qq(SET debug_btree_array_prefetch = on));

	my ($readers, $pfreads) = evicted_reads($psql, $sql);
	if ($io_method eq 'sync')
	{
		is($pfreads, 0, "$io_method: nested loop: no prefetching");
	}
	else
	{
		# Every loop prefetches from its second scan on; the first loop has
		# nothing to read for the NULL key in its third scan
		is($pfreads, 18 + 3 * 19,
			"$io_method: nested loop: prefetched in every loop");
	}
	evict_leaves($psql, 'bo_idx');
	is($psql->query_safe($sql), $expected,
		"$io_method: nested loop: evicted: same rows");

	# An error while evaluating a later scan's keys, with prefetch reads in
	# progress.  Each loop's last scan needs 1 / (o.k - 3).
	my $errsql = $sql;
	$errsql =~ s/\) s$/ OR (a = 1 \/ (o.k - 3) AND b = 1::int2)) s/;
	evict_leaves($psql, 'bo_idx');
	psql_like($io_method, $psql, "nested loop: error in a scan's keys",
		$errsql, qr/^$/, qr/ERROR:  division by zero/);
	is( $psql->query_safe(
			qq(SELECT count(*) FROM pg_aios WHERE pid = pg_backend_pid())),
		0,
		"$io_method: nested loop: no IO left after error");
	is($psql->query_safe($sql), $expected,
		"$io_method: nested loop: after error: same rows");

	# Generic plan with parameters as keys, one pair NULL
	my @pk = @keys[ 0 .. 19 ];
	$psql->query_safe(
		'PREPARE bo_p('
		  . join(', ', map { 'int8, int2' } @pk)
		  . ') AS SELECT count(*), sum(a) FROM bo_tbl WHERE '
		  . join(' OR ',
			map { '(a = $' . (2 * $_ + 1) . ' AND b = $' . (2 * $_ + 2) . ')' }
			  (0 .. $#pk)));
	$psql->query_safe(qq(SET plan_cache_mode = force_generic_plan));
	my $exec = 'EXECUTE bo_p('
	  . join(', ', map { "$_, " . ($_ % 20 + 1) } @pk[ 0 .. 18 ])
	  . ', NULL, NULL)';
	like($psql->query_safe(qq(EXPLAIN (COSTS OFF) $exec)),
		qr/BitmapOr/, "$io_method: generic plan: BitmapOr");
	($readers, $pfreads) = evicted_reads($psql, $exec);
	is("$readers|$pfreads",
		$io_method eq 'sync' ? "19|0" : "1|18",
		"$io_method: generic plan: prefetched, NULL arm skipped");
	is($psql->query_safe($exec),
		$psql->query_safe(or_query('int2', @pk[ 0 .. 18 ])),
		"$io_method: generic plan: expected rows");

	$psql->quit();
}


# A failed prefetch read is only reported by the scan that needs the page,
# after the prefetching scan abandoned it, and leaves nothing behind
sub test_prefetch_read_errors
{
	my $io_method = shift;
	my $node = shift;

	my $psql = bitmap_psql($node);

	# The first arm uses another index, whose leaf page read starts
	# prefetching for the arms after the next one.  The next arm's leaf page
	# is cached, the others' reads fail.
	my $sql = 'SELECT count(*), sum(a) FROM bo_tbl WHERE (c = 77) OR '
	  . substr(or_query('int2', @keys), length('SELECT count(*), sum(a) FROM bo_tbl WHERE '));
	like($psql->query_safe(qq(EXPLAIN (COSTS OFF) $sql)),
		qr/BitmapOr\n.*\n.*Index Cond: \(c = 77\)/,
		"$io_method: read errors: other index first");
	my $expected = $psql->query_safe($sql);

	evict_leaves($psql, 'bo_idx');
	$psql->query_safe(qq(SELECT evict_rel('bo_c_idx')));
	my $b0 = $keys[0] % 20 + 1;
	$psql->query_safe(qq(SELECT a FROM bo_tbl WHERE a = $keys[0] AND b = ${b0}::int2));
	$psql->query_safe(
		qq(SELECT inj_io_short_read_attach(-errno_from_string('EIO'),
		   relfilenode=>pg_relation_filenode('bo_idx'))));
	psql_like($io_method, $psql, "failed prefetch read of a needed page",
		$sql, qr/^$/, qr/ERROR:.*could not read blocks? .* in file/);
	$psql->query_safe(qq(SELECT inj_io_short_read_detach()));

	is( $psql->query_safe(
			qq(SELECT count(*) FROM pg_aios WHERE pid = pg_backend_pid())),
		0,
		"$io_method: read errors: no IO left after error");
	is($psql->query_safe($sql), $expected,
		"$io_method: read errors: reads work again");

	$psql->quit();
}


sub psql_like
{
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my $io_method = shift;
	my $psql = shift;
	my $name = shift;
	my $sql = shift;
	my $expected_stdout = shift;
	my $expected_stderr = shift;
	my ($cmdret, $output);

	($output, $cmdret) = $psql->query($sql);

	like($output, $expected_stdout, "$io_method: $name: expected stdout");
	like($psql->{stderr}, $expected_stderr,
		"$io_method: $name: expected stderr");
	$psql->{stderr} = '';

	return $output;
}
