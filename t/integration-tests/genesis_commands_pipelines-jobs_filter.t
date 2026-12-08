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

done_testing;
