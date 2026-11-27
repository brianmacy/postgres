# Copyright (c) 2025-2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use List::Util qw(shuffle);


my $node = PostgreSQL::Test::Cluster->new('worker');
$node->init();
$node->append_conf(
	'postgresql.conf', qq(
io_method=worker
io_worker_idle_timeout=0ms
io_worker_launch_interval=0ms
io_max_workers=32
));

$node->start();

# Test changing the number of I/O worker processes while also evaluating the
# handling of their termination.
test_number_of_io_workers_dynamic($node);

# Test executing I/O in the backend when no I/O worker is idle.
test_sync_fallback($node);

$node->stop();

done_testing();


sub test_number_of_io_workers_dynamic
{
	my $node = shift;

	my $prev_worker_count =
	  $node->safe_psql('postgres', 'SHOW io_min_workers');

	# Verify that worker count can't be set to 0
	change_number_of_io_workers($node, 0, $prev_worker_count, 1);

	# Verify that worker count can't be set to 33 (above the max)
	change_number_of_io_workers($node, 33, $prev_worker_count, 1);

	# Try changing IO workers to a random value and verify that the worker
	# count ends up as expected. Always test the min/max of workers.
	#
	# Valid range for io_workers is [1, 32]. 8 tests in total seems
	# reasonable.
	my @io_workers_range = shuffle(1 ... 32);
	foreach my $worker_count (1, 32, @io_workers_range[ 0, 6 ])
	{
		$prev_worker_count =
		  change_number_of_io_workers($node, $worker_count,
			$prev_worker_count, 0);
	}
}

sub test_sync_fallback
{
	my $node = shift;

  SKIP:
	{
		skip 'Injection points not supported by this build', 3
		  unless $ENV{enable_injection_points} eq 'yes';

		$node->safe_psql(
			'postgres', qq(
ALTER SYSTEM SET io_min_workers = 1;
ALTER SYSTEM SET io_max_workers = 1;
ALTER SYSTEM SET debug_io_worker_sync_fallback = on;
SELECT pg_reload_conf();
));
		check_io_worker_count($node, 1);

		$node->safe_psql(
			'postgres', qq(
CREATE EXTENSION injection_points;
CREATE EXTENSION test_aio;
CREATE TABLE tbl_fallback_a AS SELECT generate_series(1, 1000) AS i;
CREATE TABLE tbl_fallback_b AS SELECT generate_series(1, 1000) AS i;
CHECKPOINT;
SELECT evict_rel('tbl_fallback_a');
SELECT evict_rel('tbl_fallback_b');
SELECT injection_points_attach('aio-worker-after-reopen', 'wait');
));

		# Make the only I/O worker busy with a read for another backend.
		my $psql = $node->background_psql('postgres');
		$psql->query_until(
			qr/reading/, qq(
\\echo reading
SELECT count(*) FROM tbl_fallback_a;
));
		$node->wait_for_event('io worker', 'aio-worker-after-reopen');

		# This read can't be queued for the worker, so we execute it.  Without
		# the fallback it would wait for the worker, so give up after a while
		# and wake the worker up before checking, or the test would hang.
		my ($count, $timed_out);
		$node->psql(
			'postgres', 'SELECT count(*) FROM tbl_fallback_b',
			stdout => \$count,
			timeout => $PostgreSQL::Test::Utils::timeout_default,
			timed_out => \$timed_out);

		$node->safe_psql(
			'postgres', qq(
SELECT injection_points_detach('aio-worker-after-reopen');
SELECT injection_points_wakeup('aio-worker-after-reopen');
));
		$psql->quit;

		is($count, '1000',
			'read executed in the backend while no I/O worker is idle');

		is($node->safe_psql('postgres', 'SELECT count(*) FROM tbl_fallback_a'),
			'1000', 'read by the I/O worker completed after wakeup');
	}
}

sub change_number_of_io_workers
{
	my $node = shift;
	my $worker_count = shift;
	my $prev_worker_count = shift;
	my $expect_failure = shift;
	my ($result, $stdout, $stderr);

	($result, $stdout, $stderr) =
	  $node->psql('postgres',
		"ALTER SYSTEM SET io_min_workers = $worker_count");
	$node->safe_psql('postgres', 'SELECT pg_reload_conf()');

	if ($expect_failure)
	{
		like(
			$stderr,
			qr/$worker_count is outside the valid range for parameter "io_min_workers"/,
			"updating io_min_workers to $worker_count failed, as expected");

		return $prev_worker_count;
	}
	else
	{
		is( $node->safe_psql('postgres', 'SHOW io_min_workers'),
			$worker_count,
			"updating number of io_min_workers from $prev_worker_count to $worker_count"
		);

		check_io_worker_count($node, $worker_count);
		terminate_io_worker($node, $worker_count);
		check_io_worker_count($node, $worker_count);

		return $worker_count;
	}
}

sub terminate_io_worker
{
	my $node = shift;
	my $worker_count = shift;
	my ($pid, $ret);

	# Select a random io worker
	$pid = $node->safe_psql(
		'postgres',
		qq(SELECT pid FROM pg_stat_activity WHERE
			backend_type = 'io worker' ORDER BY RANDOM() LIMIT 1));

	# terminate IO worker with SIGINT
	is(PostgreSQL::Test::Utils::system_log('pg_ctl', 'kill', 'INT', $pid),
		0, "random io worker process signalled with INT");

	# Check that worker exits
	ok( $node->poll_query_until(
			'postgres',
			qq(SELECT COUNT(*) FROM pg_stat_activity WHERE pid = $pid), '0'),
		"random io worker process exited after signal");
}

sub check_io_worker_count
{
	my $node = shift;
	my $worker_count = shift;

	ok( $node->poll_query_until(
			'postgres',
			qq(SELECT COUNT(*) FROM pg_stat_activity WHERE backend_type = 'io worker'),
			$worker_count),
		"io worker count is $worker_count");
}
