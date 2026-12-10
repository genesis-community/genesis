#!/usr/bin/env perl
# A first delivery whose tip is held is made at the commit the environment
# ahead of it has deployed.
#
# The first delivery to a branch with no marker is one squash at control's
# tip, and the holds were asked of the tip alone.  So an environment that had
# never been delivered to got nothing for as long as the tip touched a file
# the environment ahead had not deployed, though that environment had
# deployed every commit before it.  A branch with a marker is given each
# commit up to the first one held; a branch without one was given none.  On
# a control branch that keeps moving, with deploys started by hand, the first
# delivery could wait without end.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis qw/run/;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

sub commits_on {
	my ($h, $ref) = @_;
	my ($log) = run({dir => $h->a}, 'git', 'log', '--format=%H', $ref);
	return grep {/\S/} split /\n/, $log // '';
}

sub shared_on {
	my ($h, $ref) = @_;
	my ($text) = run({dir => $h->a}, 'git', 'show', "$ref:ops/shared.yml");
	return $text // '';
}

# lab, then qa after it, both reading ops/shared.yml.  lab has been delivered
# and has deployed control as far as one bump of that file; qa's branch has
# been cut and holds nothing.  Control then bumps the file again.
sub lab_ahead_of_an_unseeded_qa {
	my $h = make_harness(envs => ['lab', 'qa'], chained => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	fixture_applied($h, control => $h->git('a')->sha($h->control));
	fixture_pipeline_record($h, $_) for qw/lab qa/;
	init_branch($h, $_) for qw/lab qa/;

	my $deployed = commit_on_control($h,
		files => {'ops/shared.yml' => "---\nshared: 1\n"},
		message => 'Bump shared ops', push => 1);
	deliver($h, 'lab', control => $deployed);
	certify($h, 'lab', control_commit => $deployed);

	my $tip = commit_on_control($h,
		files => {'ops/shared.yml' => "---\nshared: 2\n"},
		message => 'Bump shared ops again', push => 1);
	refresh($h, 'a');
	return ($h, $deployed, $tip);
}

subtest 'the first delivery is made at the commit the environment ahead has deployed' => sub {
	my ($h, $deployed, $tip) = lab_ahead_of_an_unseeded_qa();
	my $ref   = 'refs/remotes/origin/'.$h->slug('qa');
	my $short = substr($deployed, 0, 7);

	my ($dry) = unfolded(run_genesis($h, 'propagate', '--dry-run'));
	like($dry, qr{qa: would propagate control\@\Q$short\E "Bump shared ops" first delivery:},
		'the preview would deliver the commit lab has deployed, as qa\'s first delivery');
	is(scalar(commits_on($h, $ref)), 1, 'and delivers nothing');

	my ($out, $err, $exit) = run_genesis($h, {answers => ['y']}, 'propagate');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the run succeeded') or diag($said);

	is(harness_marker($h, $h->slug('qa')), $deployed,
		'qa\'s first delivery is made, at the commit lab has deployed') or diag($said);
	refresh($h, 'a');
	is(scalar(commits_on($h, $ref)), 2, 'as one commit on the commit its branch was cut with');
	like(shared_on($h, $ref), qr/^shared: 1$/m,
		'which mirrors the set as control held it there, and not at the tip');
	my $held = scalar(@{tree_of($h->a, $ref)});
	like($said, qr{first delivery: the $held files that apply to it, as control holds them here},
		'the report says it is a first delivery, of as many files as the branch now holds');
	unlike($said, qr{squashing}, 'and does not call it a squash');
	like($said, qr{control\@\Q@{[substr($tip, 0, 7)]}\E "Bump shared ops again"\s+held},
		'and that the commit after it is held');
	like($said, qr{held by .?lab.? \(.?ops/shared\.yml.?\), lab awaiting deployment},
		'by lab, which has not deployed the file it touches');
};

subtest 'what was held is walked from the marker, as on any branch' => sub {
	my ($h, $deployed, $tip) = lab_ahead_of_an_unseeded_qa();
	my $ref = 'refs/remotes/origin/'.$h->slug('qa');
	run_genesis($h, {answers => ['y']}, 'propagate');

	# Nothing has changed: the first delivery is not made a second time.
	my ($out, $err, $exit) = run_genesis($h, {answers => ['y']}, 'propagate');
	my $said = unfolded($out, $err);
	is($exit, 0, 'a second run succeeds') or diag($said);
	is(harness_marker($h, $h->slug('qa')), $deployed, 'and leaves qa where the first delivery put it');
	unlike($said, qr{qa:.*first delivery:}s, 'with no first delivery to speak of');
	like($said, qr{held by .?lab.? \(.?ops/shared\.yml.?\)}, 'and the tip still held by lab');

	# lab deploys the tip, which the first run delivered to it.
	certify($h, 'lab', control_commit => $tip);
	($out, $err, $exit) = run_genesis($h, {answers => ['y']}, 'propagate');
	$said = unfolded($out, $err);
	is($exit, 0, 'the run after lab deploys succeeds') or diag($said);
	is(harness_marker($h, $h->slug('qa')), $tip, 'and delivers the tip to qa') or diag($said);
	refresh($h, 'a');
	is(scalar(commits_on($h, $ref)), 3, 'as a delivery of its own, on the first');
	like(shared_on($h, $ref), qr/^shared: 2$/m, 'carrying the file as the tip holds it');
};

subtest 'a tip that is not held is still where the first delivery is made' => sub {
	my ($h, $deployed, $tip) = lab_ahead_of_an_unseeded_qa();
	certify($h, 'lab', control_commit => $tip);

	my ($out, $err, $exit) = run_genesis($h, {answers => ['y']}, 'propagate');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the run succeeded') or diag($said);
	is(harness_marker($h, $h->slug('qa')), $tip, 'the first delivery is at the tip') or diag($said);
	refresh($h, 'a');
	is(scalar(commits_on($h, 'refs/remotes/origin/'.$h->slug('qa'))), 2, 'and is one commit');
};

done_testing;
