#!/usr/bin/env perl
# pipeline-jobs, for every environment and for one.
#
# An environment's jobs are named deploy-<env>, redeploy-<env> and
# notify-<env>.  pipeline-jobs <env> kept the jobs whose name was the
# environment's, and there is none, so the one-environment form listed
# nothing.  It also meant to list the jobs in the pipeline's own order and,
# matching none by that name, listed them by the alphabet instead.  It now
# lists an environment's jobs together, in the pipeline's order, and with an
# environment named lists that environment's alone.
#
# A stub fly answers `jobs --json` for the harness's pipeline, which has
# deploy and redeploy jobs for qa and prod and the propagate job.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis qw/mkfile_or_fail mkdir_or_fail/;
use Genesis::Exit;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

mkdir_or_fail("$ENV{HOME}/bin");
$ENV{GENESIS_FLY_BIN} = "$ENV{HOME}/bin/fly";
mkfile_or_fail("$ENV{HOME}/.flyrc",
	"targets:\n  harness-main:\n    api: https://ci.harness.example\n    team: main\n");

my $held = "$ENV{HOME}/bin/fly-pipelines.json";
my $jobs = "$ENV{HOME}/bin/fly-jobs.json";
mkfile_or_fail($jobs, '['.join(',',
	'{"name":"propagate","finished_build":{"status":"succeeded"}}',
	'{"name":"deploy-prod","finished_build":{"status":"succeeded"}}',
	'{"name":"redeploy-prod","paused":true,"finished_build":{"status":"errored"}}',
	'{"name":"deploy-qa","finished_build":{"status":"failed"}}',
	'{"name":"redeploy-qa"}',
).']');
mkfile_or_fail("$ENV{HOME}/bin/fly", 0755, join("\n",
	'#!/bin/sh',
	'case "$*" in *--version*) echo 7.11.0; exit 0;; esac',
	"case \"\$*\" in *\"jobs -p \"*) cat '$jobs'; exit 0;; esac",
	# The pipelines fly holds, or fly's own error where a row has none.
	"case \"\$*\" in *\"pipelines --json\"*) [ -f '$held' ] || { echo 'error: not authorized' >&2; exit 1; }; cat '$held'; exit 0;; esac",
	'exit 0', ''));

my $h = make_harness(envs => ['qa', 'prod'], provider => 'concourse');

# The table a run prints, as rows of environment, job, status and notes, cut
# at the columns its own headings stand at.  The headings come back too.
#
# The table had one column for the job, headed "Environment", so it named
# deploy-qa an environment, and propagate, which is no environment's.  It has
# a column for each: the environment once, with its jobs under it by what
# they do.
sub listed {
	my (@args) = @_;
	my ($out, $err, $exit) = run_genesis($h, 'pipeline-jobs', @args);
	my @lines = split /\n/, $out // '';
	my ($head) = grep {/^\s+Environment\s/} @lines;
	return ([], [], unfolded($out, $err), $exit) unless defined $head;

	my @at = map {index($head, $_)} qw/Environment Job Status Notes/;
	my $cell = sub {
		my ($line, $n) = @_;
		return '' if length($line) <= $at[$n];
		my $text = $n < $#at ? substr($line, $at[$n], $at[$n + 1] - $at[$n]) : substr($line, $at[$n]);
		return $text =~ s/^\s+|\s+$//gr;
	};
	my $seen_rule;
	my @rows = map {my $l = $_; [map {$cell->($l, $_)} 0 .. $#at]}
		grep {$seen_rule && /\S/ or ($seen_rule ||= /^\s+-{3,}/, 0)[1]} @lines;
	return (\@rows, [split ' ', $head], unfolded($out, $err), $exit);
}

subtest 'every job, under its environment' => sub {
	my ($rows, $head, $said, $exit) = listed();
	is($exit, 0, 'the listing succeeds') or diag($said);
	is_deeply($head, [qw/Environment Job Status Notes/],
		'a column for the environment and one for the job');
	is_deeply($rows, [
		['qa',         'deploy',    'failed',    ''],
		['',           'redeploy',  'never run', ''],
		['prod',       'deploy',    'succeeded', ''],
		['',           'redeploy',  'paused',    'last build errored'],
		['(pipeline)', 'propagate', 'succeeded', ''],
	], 'each environment once, in the pipeline\'s order, its jobs under it by what they do, '.
	   'and the job that is no environment\'s after them all') or diag($said);
	unlike($said, qr/paused\s+paused/, 'a paused job is said to be paused once');
};

subtest 'an environment named: its jobs alone' => sub {
	my ($rows, undef, $said, $exit) = listed('qa');
	is($exit, 0, 'the listing succeeds') or diag($said);
	is_deeply($rows, [
		['qa', 'deploy',   'failed',  ''],
		['',   'redeploy', 'never run', ''],
	], 'its deploy and its redeploy job, and no other') or diag($said);

	($rows, undef, $said, $exit) = listed('prod');
	is_deeply([map {$_->[1]} @$rows], [qw/deploy redeploy/], 'and the other environment\'s for the other');
	is($rows->[0][0], 'prod', 'under its name');
};

subtest 'an environment the pipeline has not' => sub {
	my ($rows, undef, $said, $exit) = listed('staging');
	is($exit, Genesis::Exit::CONFIG, 'is refused at CONFIG, where it had listed nothing') or diag($said);
	like($said, qr/staging/, 'naming it');
	like($said, qr/\bprod\b.*\bqa\b|\bqa\b.*\bprod\b/s, 'and the environments the pipeline has');
	is_deeply($rows, [], 'and no job is listed');
};

# The listing is narrowed by kind of job with the words pause and resume
# take, --deploy and --redeploy, and two more: --notify, and --propagate for
# the pipeline's own job.  Named together they are each of them.
subtest 'a kind named: jobs of that kind alone' => sub {
	my ($rows, undef, $said, $exit) = listed('--deploy');
	is($exit, 0, '--deploy succeeds') or diag($said);
	is_deeply($rows, [
		['qa',   'deploy', 'failed',    ''],
		['prod', 'deploy', 'succeeded', ''],
	], 'every environment\'s deploy job, and no other job') or diag($said);

	($rows, undef, $said) = listed('--redeploy');
	is_deeply($rows, [
		['qa',   'redeploy', 'never run', ''],
		['prod', 'redeploy', 'paused',    'last build errored'],
	], '--redeploy: every environment\'s redeploy job') or diag($said);

	($rows, undef, $said) = listed('--propagate');
	is_deeply($rows, [['(pipeline)', 'propagate', 'succeeded', '']],
		'--propagate: the pipeline\'s own job, and no environment\'s') or diag($said);

	($rows, undef, $said) = listed('--deploy', '--propagate');
	is_deeply($rows, [
		['qa',         'deploy',    'failed',    ''],
		['prod',       'deploy',    'succeeded', ''],
		['(pipeline)', 'propagate', 'succeeded', ''],
	], 'two kinds named: both') or diag($said);

	($rows, undef, $said) = listed('qa', '--redeploy');
	is_deeply($rows, [['qa', 'redeploy', 'never run', '']],
		'with an environment: that kind of its jobs') or diag($said);

	($rows, undef, $said) = listed('qa', '--deploy', '--propagate');
	is_deeply($rows, [
		['qa',         'deploy',    'failed',    ''],
		['(pipeline)', 'propagate', 'succeeded', ''],
	], 'and the pipeline\'s own beside it where that is asked for') or diag($said);

	# The harness's pipeline has nowhere to notify, so no notify jobs.
	($rows, undef, $said, $exit) = listed('--notify');
	is($exit, Genesis::Exit::CONFIG, 'a kind the pipeline has no job of is refused at CONFIG') or diag($said);
	like($said, qr/no notify job/, 'saying there is no such job');
	is_deeply($rows, [], 'and nothing is listed');

	($rows, undef, $said, $exit) = listed('qa', '--notify');
	is($exit, Genesis::Exit::CONFIG, 'for one environment too') or diag($said);
	like($said, qr/no notify job for qa/, 'which is named');

	($rows, undef, $said, $exit) = listed('--notify', '--deploy');
	is($exit, 0, 'where one of the kinds named has jobs, those are listed') or diag($said);
	is_deeply([map {$_->[1]} @$rows], [qw/deploy deploy/], 'and the other kind is simply not there');
};

# A pipeline is paused apart from its jobs, and while it is none of them
# runs, whatever each one's own state.  The table told of the jobs alone, so
# a paused pipeline read as one whose jobs were ready to go.
subtest 'the pipeline itself paused' => sub {
	my $paused = qr/The pipeline is paused/;

	put_file($held, '[{"name":"other","paused":false,"team_name":"main"},'.
		'{"name":"bosh","paused":true,"team_name":"main"}]');
	my ($rows, undef, $said, $exit) = listed();
	is($exit, 0, 'the listing succeeds') or diag($said);
	like($said, $paused, 'it says the pipeline is paused') or diag($said);
	like($said, qr/genesis pipeline-resume/, 'and what resumes it');
	like($said, qr/$paused.*Environment\s+Job\s+Status/s, 'ahead of the table');
	like($said, qr/Pipeline: bosh\s+\(target: \S+, paused\)/, 'and the header names the state (D232)') or diag($said);
	is(scalar(@$rows), 5, 'which lists every job as it does otherwise') or diag($said);

	(undef, undef, $said) = listed('qa', '--deploy');
	like($said, $paused, 'a narrowed listing says so too');

	put_file($held, '[{"name":"bosh","paused":false,"team_name":"main"}]');
	(undef, undef, $said) = listed();
	unlike($said, $paused, 'nothing is said of a pipeline that is not paused');
	like($said, qr/Pipeline: bosh\s+\(target: \S+, unpaused\)/, 'beyond the header saying it is unpaused (D232)') or diag($said);

	put_file($held, '[{"name":"bosh","paused":true,"team_name":"elsewhere"},'.
		'{"name":"bosh","paused":false,"team_name":"main"}]');
	(undef, undef, $said) = listed();
	unlike($said, $paused, 'nor of another team\'s pipeline of the same name');
	like($said, qr/\(target: \S+, unpaused\)/, 'whose state is not this one\'s');

	# fly answers, and holds no pipeline of this name.
	put_file($held, '[{"name":"other","paused":true,"team_name":"main"}]');
	(undef, undef, $said) = listed();
	like($said, qr/\(target: \S+, pause state unknown\)/, 'a pipeline fly does not list is of unknown state (D232)') or diag($said);
	like($said, qr/Could not tell whether the pipeline is paused: .*lists no pipeline/s, 'and that is the reason given') or diag($said);

	unlink $held;
	($rows, undef, $said, $exit) = listed();
	is($exit, 0, 'where fly will not say, the listing still succeeds') or diag($said);
	is(scalar(@$rows), 5, 'with every job') or diag($said);
	unlike($said, $paused, 'and claims nothing of the pipeline');
	like($said, qr/\(target: \S+, pause state unknown\)/, 'but says its state is unknown (D232)') or diag($said);
	like($said, qr/Could not tell whether the pipeline is paused: .*not authorized/s, 'with fly\'s reason') or diag($said);
	like($said, qr/Could not tell.*Environment\s+Job\s+Status/s, 'ahead of the table');
};

# Last, since it changes what the stub fly answers.  The status was the
# job's last finished build alone, so a job that was building read as it had
# ended the time before.  fly gives a job's build in flight as next_build.
subtest 'a build running or queued' => sub {
	put_file($jobs, '['.join(',',
		'{"name":"propagate","paused":true,"next_build":{"status":"pending"}}',
		'{"name":"deploy-prod","next_build":{"status":"pending"},"finished_build":{"status":"failed"}}',
		'{"name":"redeploy-prod","paused":true,"next_build":{"status":"started"},"finished_build":{"status":"errored"}}',
		'{"name":"deploy-qa","next_build":{"status":"started"},"finished_build":{"status":"succeeded"}}',
		'{"name":"redeploy-qa","next_build":{"status":"started"}}',
	).']');

	my ($rows, undef, $said, $exit) = listed();
	is($exit, 0, 'the listing succeeds') or diag($said);
	is_deeply($rows, [
		['qa',         'deploy',    'running', 'last build succeeded'],
		['',           'redeploy',  'running', 'first build'],
		['prod',       'deploy',    'queued',  'last build failed'],
		['',           'redeploy',  'paused',  'build running, last build errored'],
		['(pipeline)', 'propagate', 'paused',  'first build queued'],
	], 'the status is what the job is doing now, and the note is how its last build ended; '.
	   'a paused job stays paused, with its build in flight in the note') or diag($said);
};

# After the rest, since it changes the pipeline: an environment that waits
# for a person has a notify job where the pipeline has somewhere to notify.
subtest 'a notify job, where the pipeline has one' => sub {
	$h->set_repo_config('pipeline.notifications.slack.webhook', 'ci/slack:webhook');
	$h->set_repo_config('pipeline.notifications.slack.channel', '#deploys');
	# The pipeline as fly holds it has qa's notify job and not yet prod's,
	# as one that was applied before prod was told to wait would.
	put_file($jobs, '['.join(',',
		'{"name":"propagate","finished_build":{"status":"succeeded"}}',
		'{"name":"notify-qa","finished_build":{"status":"succeeded"}}',
		'{"name":"deploy-qa","finished_build":{"status":"failed"}}',
		'{"name":"redeploy-qa"}',
		'{"name":"deploy-prod","finished_build":{"status":"succeeded"}}',
		'{"name":"redeploy-prod","finished_build":{"status":"succeeded"}}',
	).']');

	my ($rows, undef, $said, $exit) = listed('--notify');
	is($exit, 0, '--notify succeeds') or diag($said);
	is_deeply($rows, [['qa', 'notify', 'succeeded', '']],
		'the one notify job there is, under its environment') or diag($said);

	($rows, undef, $said) = listed('qa');
	is_deeply([map {$_->[1]} @$rows], [qw/notify deploy redeploy/],
		'and it leads its environment\'s jobs where no kind is named') or diag($said);

	# A job the pipeline would have and fly does not hold is no row, and
	# a listing with no rows says so in place of an empty table.
	($rows, undef, $said, $exit) = listed('prod', '--notify');
	is($exit, 0, 'a job fly does not hold is not an error') or diag($said);
	is_deeply($rows, [], 'and is not listed');
	like($said, qr/fly lists none of the jobs asked for/, 'which the listing says') or diag($said);
	unlike($said, qr/Environment\s+Job\s+Status/, 'with no table drawn for it');
};

done_testing;
