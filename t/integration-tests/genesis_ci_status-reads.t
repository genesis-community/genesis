#!/usr/bin/env perl
# Proves a status beside a propagate in the same clone, which renders while
# the run stands on control and refuses naming the run while it delivers.
# Also the status half of a read that moves nothing it should not: genesis
# pipeline-status reads R once, brings T up to it for control and the
# deployment branches, and creates no branch; it leaves a pull request
# branch's T alone, since that is the tip the next publish leases against;
# where a live propagate holds the lock it leaves T alone and says so; and
# where R cannot be reached it fails naming the network.  Also the one
# control status reads pipeline keys from: each environment loaded from
# control's tree with a run's full load, never from the working tree, and the
# walk routed from the commit the shape was read at, never an unpushed one.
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
use JSON::PP qw/decode_json/;
use POSIX ();

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

# lab then qa, with qa moved on R by a teammate the clone has not seen.
sub moved_on_r {
	my $h  = ready_harness(
		envs    => ['lab', 'qa'],
		kit     => 'omega-v2.7.0',
		chained => 1,
	);
	hand_commit($h, $h->slug('qa'), copy => 'b', push => 1,
		message => 'qa moves on R');
	stand_on($h, $h->control);
	return $h;
}

sub heads_of {
	my ($h) = @_;
	my ($out) = run({dir => $h->a}, 'git', 'for-each-ref',
		'--format=%(refname) %(objectname)', 'refs/heads');
	return $out;
}

subtest 'a status brings T up to R and creates no branch' => sub {
	# Five rows, and the run's own restoration assertion.
	plan tests => 6;

	my $h   = moved_on_r();
	my $qa  = $h->slug('qa');
	my $lab = $h->slug('lab');
	my $pr  = $h->pr_branch('qa');
	delete_local($h, 'a', $lab);
	run({dir => $h->b, onfailure => 'Failed to publish a pull request branch'},
		'git', 'push', '-q', 'origin', "refs/heads/$qa:refs/heads/$pr");
	my $heads = heads_of($h);

	my (undef, $err, $exit) = run_genesis($h, 'pipeline-status');

	is($exit, 0, 'the status renders') or diag($err);
	is(ref_in($h->a, "refs/remotes/origin/$qa"), ref_in($h->r, "refs/heads/$qa"),
		'T holds what R holds for a deployment branch');
	is(heads_of($h), $heads, 'no local branch moved, and none was created');
	ok(!defined ref_in($h->a, "refs/remotes/origin/$pr"),
		"a pull request branch's T is left as it was");
	my ($left) = run({dir => $h->a}, 'git', 'for-each-ref', 'refs/genesis');
	is($left // '', '', 'and nothing is left under refs/genesis');
};

subtest 'a status reads R once' => sub {
	# One row, and the run's own restoration assertion.
	plan tests => 2;

	# The remote is severed from its second call onward, so a status that
	# read R a second time would meet it.
	my $h = moved_on_r();
	sever_remote($h, after => 2);
	my (undef, $err, $exit) = run_genesis($h, 'pipeline-status');
	restore_remote($h);

	is($exit, 0, 'one read of R is all it makes') or diag($err);
};

subtest 'a status leaves T alone while a propagate holds the lock' => sub {
	# Three rows, and the run's own restoration assertion.
	plan tests => 4;

	my $h  = moved_on_r();
	my $qa = $h->slug('qa');
	my $t  = ref_in($h->a, "refs/remotes/origin/$qa");

	my $holder = hold_session_lock($h);
	my (undef, $err, $exit) = run_genesis($h, 'pipeline-status');
	release_session_lock($h, $holder);
	my $said = unfolded($err);

	is($exit, 0, 'the status renders') or diag($err);
	is(ref_in($h->a, "refs/remotes/origin/$qa"), $t,
		'and leaves T where the running propagate left it');
	like($said, qr/genesis propagate.*\b$holder\b.*in progress|in progress.*\b$holder\b/,
		'naming the propagate in progress');
};

subtest 'a status loads each environment from control, not the working tree' => sub {
	# Two rows, and the run's own restoration assertion.
	plan tests => 3;

	# The operator stands on a feature branch whose qa.yml names a kit the
	# repository does not hold.  Control's qa.yml is sound, and control is
	# what status reports, so qa loads, with the same full load a run makes.
	my $h = moved_on_r();
	run({dir => $h->a}, 'git', 'checkout', '-q', '-b', 'feature/broken', $h->control);
	put_file($h->a . '/qa.yml', join("\n",
		'---', 'kit:', '  name:    ghost', '  version: 9.9.9', '  features: []',
		'genesis:', '  env: qa', '  pipeline:', '    prior_env: lab', ''));
	run({dir => $h->a}, 'git', 'commit', '-qam', 'break qa on a feature branch');

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-status', '--json');

	is($exit, 0, 'the status renders') or diag($err);
	ok(!env_row(decode_json($out), 'qa')->{error},
		"qa loads from control's file, not the feature branch's");
};

subtest 'a status walks the control R holds, not an unpushed one' => sub {
	# Two rows, and the run's own restoration assertion.
	plan tests => 3;

	# An unpublished change to control is not in effect, so the walk
	# routes from the commit the shape was read at, and the unpushed commit is
	# pending for nobody.
	my $h = ready_harness(envs => ['lab', 'qa'], kit => 'omega-v2.7.0',
		chained => 1, tracked => ['ops/shared.yml']);
	stand_on($h, $h->control);
	my $unpushed = commit_on_control($h,
		files => {'ops/shared.yml' => "---\nshared: unpushed\n"},
		message => 'an unpushed change', push => 0);

	my ($out, $err) = run_genesis($h, 'pipeline-status', '--json');
	my $record  = decode_json($out);
	my @pending = map {@{$_->{pending} || []}} @{$record->{environments}};

	is($record->{control}{commit}, $record->{control}{shape_commit},
		'the walk routes from the commit the shape was read at') or diag($err);
	is(scalar(grep {($_->{control_commit} // '') eq $unpushed} @pending), 0,
		'and the unpushed commit is pending for no environment');
};

subtest 'a status reads a branch the clone lacks at T' => sub {
	# Four rows, and the run's own restoration assertion.
	plan tests => 5;

	# Status creates no branch, so a deployment branch R has and the clone
	# lacks is read where the status brought it, at T, and the record names
	# the clone's want of it in its divergence.  A guard: a later change
	# that read the branch from L would read nothing at all.
	my $h = ready_harness(envs => ['lab', 'qa'], kit => 'omega-v2.7.0',
		chained => 1, tracked => ['ops/shared.yml']);
	commit_on_control($h, files => {'ops/shared.yml' => "---\nshared: 1\n"},
		message => 'Bump shared ops', push => 1);
	stand_on($h, $h->control);
	my $lab = $h->slug('lab');
	delete_local($h, 'a', $lab);

	my ($out, $err) = run_genesis($h, 'pipeline-status', '--json');
	my $row = env_row(decode_json($out), 'lab');

	is($row->{reading}, 'deployed', 'lab reads as R has it') or diag($err);
	is(scalar @{$row->{pending} || []}, 1, 'with the commit due to it pending');
	is($row->{divergence}{state}, 'no-local', 'its want in the clone recorded');
	ok(!defined ref_in($h->a, "refs/heads/$lab"), 'and no local branch created');
};

subtest 'a status sweeps what a killed status left, and no more' => sub {
	# Two rows, and the run's own restoration assertion.
	plan tests => 3;

	# A status killed between its read and its promotion leaves its
	# namespace behind.  A later status removes it once its process is gone,
	# and leaves alone the namespace of a status still running.
	#   The dead pid is a child that has exited;
	# the live one is this test's own.
	my $h = moved_on_r();
	my $dead = fork() // die "cannot fork: $!\n";
	POSIX::_exit(0) unless $dead;
	waitpid($dead, 0);
	my $sha = ref_in($h->a, 'refs/heads/' . $h->control);
	for my $pid ($dead, $$) {
		run({dir => $h->a, onfailure => 'Failed to plant a namespace'}, 'git',
			'update-ref', "refs/genesis/preflight/status-$pid/origin/control", $sha);
	}

	run_genesis($h, 'pipeline-status');

	ok(!defined ref_in($h->a, "refs/genesis/preflight/status-$dead/origin/control"),
		'a dead status\'s namespace is swept');
	ok(defined ref_in($h->a, "refs/genesis/preflight/status-$$/origin/control"),
		'a live one is left alone');
	run({dir => $h->a}, 'git', 'update-ref', '-d',
		"refs/genesis/preflight/status-$$/origin/control");
};

subtest 'a status refuses a pipeline R disowns, though T has not seen it' => sub {
	# Two rows, and the run's own restoration assertion.
	plan tests => 3;

	# The pipeline stands applied, and a teammate disables it on R, which
	# the clone has not fetched.  Whether it is enabled is the shape's to
	# say, read from control as R holds it, so the status refuses the
	# disowned pipeline, and not the stale T's answer.
	my $h       = moved_on_r();
	my $control = $h->control;
	my ($config) = run({dir => $h->r}, 'git', 'show',
		"refs/heads/$control:.genesis/config");
	$config =~ s/^(\s+enabled:\s*)\S+/${1}0/m;
	commit_from_b($h, branch => $control,
		files => {'.genesis/config' => $config}, message => 'disable the pipeline');
	push_from($h, 'b', $control);

	my (undef, $err, $exit) = run_genesis($h, 'pipeline-status');

	is($exit, Genesis::Exit::CONFIG, 'the status refuses at CONFIG');
	like(unfolded($err), qr/disowns a pipeline that is still live/,
		'naming the disowned pipeline');
};

subtest 'a status beside a propagate in the same clone' => sub {
	# Ten rows, and the restoration assertion of each of the two runs.
	plan tests => 12;

	my $h  = moved_on_r();
	my $qa = $h->slug('qa');
	my $t  = ref_in($h->a, "refs/remotes/origin/$qa");
	my $holder = hold_session_lock($h);

	# Between its deliveries the run stands on control, and so does the
	# status: it renders, names the run, and leaves T to it.
	my (undef, $err, $exit) = run_genesis($h, 'pipeline-status');
	my $said = unfolded($err);
	is($exit, 0, 'on control the status renders') or diag($err);
	like($said, qr/propagate is in progress.*\b$holder\b/, 'naming the propagate');
	is(ref_in($h->a, "refs/remotes/origin/$qa"), $t,
		'and leaving T where the run left it, though R has moved');

	# While it delivers, the run stands on a deployment branch, which holds
	# no .genesis/config and is a branch a pre-deploy command refuses, so the
	# status refuses, naming the run.
	run({dir => $h->a, onfailure => 'Failed to stand on qa/bosh'},
		'git', 'checkout', '-q', $qa);
	my ($heads) = run({dir => $h->a}, 'git', 'for-each-ref',
		'--format=%(refname) %(objectname)', 'refs/heads', 'refs/remotes');
	my $on_r = ref_in($h->r, "refs/heads/$qa");

	(undef, $err, $exit) = run_genesis($h, 'pipeline-status');
	$said = unfolded($err);
	release_session_lock($h, $holder);

	is($exit, Genesis::Exit::TEMPFAIL, 'on a deployment branch it refuses at TEMPFAIL');
	like($said, qr/propagate is in progress/, 'saying a propagate is in progress');
	like($said, qr/\b$holder\b.*genesis propagate|genesis propagate.*\b$holder\b/,
		'naming its process and command');
	like($said, qr/once it finishes/, 'saying to run the status again once it finishes');
	like($said, qr/another clone/, 'or from another clone');
	my ($after) = run({dir => $h->a}, 'git', 'for-each-ref',
		'--format=%(refname) %(objectname)', 'refs/heads', 'refs/remotes');
	is($after, $heads, 'and no local branch or tracking ref moved');
	is(ref_in($h->r, "refs/heads/$qa"), $on_r, 'nor anything on R');
	run({dir => $h->a}, 'git', 'checkout', '-q', $h->control);
};

subtest 'a status that cannot reach R fails naming the network' => sub {
	# Two rows, and the run's own restoration assertion.
	plan tests => 3;

	my $h = moved_on_r();
	sever_remote($h);
	my (undef, $err, $exit) = run_genesis($h, 'pipeline-status');
	restore_remote($h);

	is($exit, Genesis::Exit::TEMPFAIL, 'it exits TEMPFAIL');
	like(unfolded($err), qr/Failed to reach/, 'naming the remote it could not reach');
};

done_testing;
