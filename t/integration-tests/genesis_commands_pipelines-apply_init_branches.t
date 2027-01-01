#!/usr/bin/env perl
# The apply creates each missing deployment branch as an
# orphan root commit adding one init file under the [ci skip] subject, names it
# from the deployment slug, and leaves the operator's working state alone.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;
use Genesis::Exit;
use Genesis::Commands::Pipelines;

$ENV{GENESIS_OUTPUT_COLUMNS} = 120;
$ENV{NOCOLOR} = 1;

subtest 'an environment with no branch gets an orphan init branch' => sub {
	# Seven rows, and one more for the run's own restoration assertion, which
	# run_genesis makes unless a row turns it off.  The creation is plumbing,
	# so a working state that moved would be a defect this row should catch.
	plan tests => 8;

	my $h = make_harness(envs => ['qa']);
	my (undef, undef, $exit) = run_genesis($h, 'pipeline-apply');
	is($exit, 0, 'the apply exits 0');

	my $sha = ref_in($h->r, 'qa/bosh');
	ok($sha, 'R carries qa/bosh');

	is_deeply(tree_of($h->r, 'qa/bosh'), ['init'],
		'the init branch holds the init file alone');

	# The bytes and not the shape.  An init file written empty, or written
	# with the commit message in it, passes every other row in this file,
	# and the body is the whole reason the file is there, since an operator
	# who meets the branch in a fresh clone has nothing else to read.
	is(blob_at($h->r, 'qa/bosh', 'init'),
		Genesis::Commands::Pipelines::INIT_FILE_BODY(),
		'the init file carries the body the command writes, byte for byte');

	is(git_in($h->r, 'log', '-1', '--format=%s', 'qa/bosh'),
		'Initialize qa/bosh branch [ci skip]',
		'the root commit carries the subject and the [ci skip] marker');

	is(git_in($h->r, 'log', '-1', '--format=%P', 'qa/bosh'), '',
		'the init commit is an orphan root');

	my $shared = run({dir => $h->r, passfail => 1},
		'git', 'merge-base', '--is-ancestor', $h->control, 'qa/bosh');
	ok(!$shared, 'it shares no history with control');
};

subtest 'a branch the clone alone holds is published' => sub {
	# Four rows, and one for the run's own restoration assertion.
	plan tests => 5;

	my $h = make_harness(envs => ['qa']);
	my $local = init_branch($h, 'qa', push => 0);
	is(remote_sha($h, 'qa/bosh'), undef, 'R does not carry the branch yet');

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-apply');
	is($exit, 0, 'the apply exits 0');

	is(remote_sha($h, 'qa/bosh'), $local,
		'R now holds the branch at the tip the clone already had');
	like(unfolded($out, $err), qr{published qa/bosh},
		'and the run reports it as published rather than created');
};

subtest 'the publish goes to the remote the clone pins' => sub {
	# Three rows, and one for the run's own restoration assertion.
	plan tests => 4;

	# git lists remotes alphabetically, so dev stands ahead of origin, and a
	# stage that published to the first remote it found would publish there
	# rather than to the remote the clone's own genesis.remote names.  Both
	# are paths, which name no repository, so the pin is what decides.
	my $h = make_harness(envs => ['qa']);
	my $other = second_remote($h, name => 'dev');
	run({dir => $h->a}, 'git', 'config', 'genesis.remote', 'origin');

	my (undef, undef, $exit) = run_genesis($h, 'pipeline-apply');
	is($exit, 0, 'the apply exits 0');

	ok(remote_sha($h, 'qa/bosh'),
		'the branch landed on the remote the clone pins');
	is_deeply([sort keys %{refs_in($other, prefix => 'refs/heads')}], [],
		'and nothing was pushed to the remote git happens to list first');
};

subtest 'a committed remote name is refused before anything is cut' => sub {
	# Three rows, and one for the run's own restoration assertion.
	plan tests => 4;

	# The configuration still names its remote, which is no longer
	# committed, so the load refuses it for every command, and the apply never
	# reaches the stage that cuts a branch.  A clone with no remote that names
	# the repository is refused too, where the remote is first used, as
	# genesis_ci_source_control-configured_remote.t shows.
	my $h = make_harness(envs => ['qa'], source_control => {remote => 'origin'});

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-apply');
	my $said = unfolded($out, $err);

	is($exit, Genesis::Exit::CONFIG,
		'the refusal exits Genesis::Exit::CONFIG, because the key is configuration');
	like($said, qr/pipeline\.source_control\.remote/,
		'the refusal names the retired key');
	is(ref_in($h->a, 'refs/heads/qa/bosh'), undef,
		'no orphan is left standing behind the refusal');
};

subtest 'a standing branch is left where it is' => sub {
	plan tests => 3;

	my $h = make_harness(envs => ['qa']);
	my $before = init_branch($h, 'qa');

	my (undef, undef, $exit) = run_genesis($h, 'pipeline-apply');
	is($exit, 0, 'the apply exits 0 with the branch already standing');

	is(ref_in($h->r, 'qa/bosh'), $before,
		'the standing branch was not recreated');
};

subtest 'two roots serving one environment get two branches' => sub {
	# Four rows, and one restoration assertion for each of the two runs.
	plan tests => 6;

	my $h = make_harness(envs => ['qa']);
	add_deployment_root($h, type => 'doomsday', envs => ['qa'], path => 'doomsday');

	my (undef, undef, $first)  = run_genesis($h, 'pipeline-apply');
	my (undef, undef, $second) = run_genesis($h, {dir => 'doomsday'}, 'pipeline-apply');
	is($first,  0, 'the apply in the bosh root exits 0');
	is($second, 0, 'the apply in the doomsday root exits 0');

	my @branches = @{branches_on_r($h)};

	is_deeply([grep {$_ ne $h->control} @branches], ['qa/bosh', 'qa/doomsday'],
		'each deployment has its own branch, composed from its own type');
	ok(!(grep {$_ eq 'qa'} @branches),
		'nothing cut the bare environment name the baseline would have used');
};

done_testing;
