# Copyright (c) 2025-2026, PostgreSQL Global Development Group

# Test nbtree's prefetching of leaf pages for upcoming array keys
# (debug_btree_array_prefetch) with pages that actually have to be read.

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

use FindBin;
use lib $FindBin::RealBin;

use TestAio;


# The array's elements are spread over many leaf pages; IOS needs no heap
# access (the table is all-visible).
my $pf_query = qq(SELECT count(*), sum(a) FROM pf_tbl
  WHERE a = ANY (ARRAY(SELECT i FROM generate_series(1, 50000, 331) i)));
my $pf_expected = '152|3798708';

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
	SKIP:
	{
		skip 'prefetch read errors need io_method other than sync', 11
		  if $method eq 'sync';
		skip 'injection points not supported by this build', 11
		  unless $ENV{enable_injection_points} eq 'yes';
		test_prefetch_read_errors($method, $node);
	}
	$node->stop();
}

done_testing();


sub test_setup
{
	my $node = shift;

	# A few hundred leaf pages, so that keys 331 apart are on different leaf
	# pages, and a root page above level 1
	$node->safe_psql(
		'postgres', qq(
CREATE EXTENSION test_aio;
CREATE EXTENSION pageinspect;

CREATE TABLE pf_tbl(a int4 NOT NULL);
INSERT INTO pf_tbl SELECT generate_series(1, 50000);
CREATE INDEX pf_idx ON pf_tbl(a) WITH (FILLFACTOR=10);
VACUUM ANALYZE pf_tbl;
));
	ok(1, "setup");
}


# Sum the counters of all nodes in an EXPLAIN (ANALYZE, IO, FORMAT JSON) output
sub explain_counter
{
	my ($psql, $sql, $counter) = @_;

	return $psql->query_safe(
		qq(SELECT coalesce(sum(p::int8), 0) FROM
		     jsonb_path_query(pg_temp.explain_json(\$q\$$sql\$q\$),
		                      'strict \$.**."$counter"') p));
}

sub test_prefetch_reads
{
	my $io_method = shift;
	my $node = shift;

	my $psql = $node->background_psql('postgres', on_error_stop => 0);

	$psql->query_safe(
		qq(
CREATE FUNCTION pg_temp.explain_json(q text) RETURNS jsonb LANGUAGE plpgsql AS \$\$
DECLARE plan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (ANALYZE, IO, COSTS OFF, TIMING OFF, SUMMARY OFF, FORMAT JSON) ' || q INTO plan;
  RETURN plan;
END \$\$;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
));

	is($psql->query_safe($pf_query),
		$pf_expected, "$io_method: cached: expected result");

	foreach my $mode ('on', 'always')
	{
		$psql->query_safe(qq(SET debug_btree_array_prefetch = $mode));

		# Leaf pages need to be read
		$psql->query_safe(qq(SELECT evict_rel('pf_idx')));
		my $reads =
		  explain_counter($psql, $pf_query, 'Index Page Prefetch Reads');
		if ($io_method eq 'sync')
		{
			is($reads, 0, "$io_method: $mode: no prefetching with io_method=sync");
		}
		else
		{
			cmp_ok($reads, '>', 0, "$io_method: $mode: prefetched leaf pages were read");
		}

		$psql->query_safe(qq(SELECT evict_rel('pf_idx')));
		is($psql->query_safe($pf_query),
			$pf_expected, "$io_method: $mode: evicted: expected result");

		# Second run finds every leaf page in shared buffers
		is($psql->query_safe($pf_query),
			$pf_expected, "$io_method: $mode: cached again: expected result");
		is(explain_counter($psql, $pf_query, 'Index Page Prefetch Reads'),
			0, "$io_method: $mode: no reads once cached");

		# Without a leaf page read by a descent, "on" doesn't start at all
		if ($mode eq 'on')
		{
			is(explain_counter($psql, $pf_query, 'Index Page Prefetches'),
				0, "$io_method: $mode: no prefetching once cached");
		}
	}

	$psql->quit();
}


# A prefetched page whose read fails must only cause an error for a backend
# that needs the page: the prefetching backend abandoned its read.  That
# includes the pages above the leaf level on the way to the prefetched leaf
# pages, which prefetching must not read synchronously.
sub test_prefetch_read_errors
{
	my $io_method = shift;
	my $node = shift;

	my $psql = $node->background_psql('postgres', on_error_stop => 0);

	$psql->query_safe(
		qq(
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SET debug_disable_indexscan_prefetch = on;
SET debug_btree_array_prefetch = always;
));

	# Cache the pages needed for key 1, then make every other read of the
	# index fail.  The scan stops after the first element (LIMIT 1), so it
	# never needs the pages for the other elements (their level 1 and leaf
	# pages), whose prefetch reads fail.  Those failures are only logged.
	$psql->query_safe(qq(SELECT evict_rel('pf_idx')));
	$psql->query_safe(qq(SELECT a FROM pf_tbl WHERE a = 1));
	$psql->query_safe(
		qq(SELECT inj_io_short_read_attach(-errno_from_string('EIO'),
		   relfilenode=>pg_relation_filenode('pf_idx'))));
	psql_like(
		$io_method, $psql,
		"failed prefetch reads of unneeded pages",
		qq(SELECT a FROM pf_tbl WHERE a = ANY ('{1, 20000, 40000}') LIMIT 1),
		qr/^1$/, qr/^$/);

	# A scan that needs one of those pages gets the error
	psql_like(
		$io_method, $psql,
		"failed read of a needed page",
		qq(SELECT a FROM pf_tbl WHERE a = ANY ('{1, 20000, 40000}')),
		qr/^$/, qr/ERROR:.*could not read blocks? .* in file/);

	# Now only fail reads of leaf pages: cache all of the index's other pages
	# (bt_page_stats reads each page), and evict every leaf page but the one
	# for key 1
	$psql->query_safe(qq(SELECT inj_io_short_read_detach()));
	$psql->query_safe(
		qq(SELECT count(invalidate_rel_block('pf_idx', blkno::int))
		   FROM generate_series(1, pg_relation_size('pf_idx') / 8192 - 1) blkno
		   WHERE (bt_page_stats('pf_idx', blkno::int)).btpo_level = 0));
	$psql->query_safe(qq(SELECT a FROM pf_tbl WHERE a = 1));
	$psql->query_safe(
		qq(SELECT inj_io_short_read_attach(-errno_from_string('EIO'),
		   relfilenode=>pg_relation_filenode('pf_idx'))));
	psql_like(
		$io_method, $psql,
		"failed prefetch reads of unneeded leaf pages",
		qq(SELECT a FROM pf_tbl WHERE a = ANY ('{1, 20000, 40000}') LIMIT 1),
		qr/^1$/, qr/^$/);
	psql_like(
		$io_method, $psql,
		"failed read of a needed leaf page",
		qq(SELECT a FROM pf_tbl WHERE a = ANY ('{1, 20000, 40000}')),
		qr/^$/, qr/ERROR:.*could not read blocks? .* in file/);

	# Once reads succeed again, the pages are read and the scan works
	$psql->query_safe(qq(SELECT inj_io_short_read_detach()));
	psql_like(
		$io_method, $psql,
		"reads work again",
		qq(SELECT string_agg(a::text, ',' ORDER BY a) FROM pf_tbl
		   WHERE a = ANY ('{1, 20000, 40000}')),
		qr/^1,20000,40000$/, qr/^$/);
	is($psql->query_safe($pf_query),
		$pf_expected, "$io_method: after read errors: expected result");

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
