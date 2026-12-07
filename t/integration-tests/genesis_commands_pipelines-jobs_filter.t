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
	'{"name":"redeploy-prod","paused":true}',
	'{"name":"deploy-qa","finished_build":{"status":"failed"}}',
	'{"name":"redeploy-qa"}',
).']');
mkfile_or_fail("$ENV{HOME}/bin/fly", 0755, join("\n",
	'#!/bin/sh',
	'case "$*" in *--version*) echo 7.11.0; exit 0;; esac',
	"case \"\$*\" in *\"jobs -p \"*) cat '$jobs'; exit 0;; esac",
	'exit 0', ''));

my $h = make_harness(envs => ['qa', 'prod'], provider => 'concourse');

# The job names a run lists, in the order it lists them.
sub listed {
	my (@args) = @_;
	my ($out, $err, $exit) = run_genesis($h, 'pipeline-jobs', @args);
	my @names = map {/^\s+((?:deploy|redeploy|notify)-\S+|propagate)\s/ ? $1 : ()} split /\n/, $out // '';
	return (\@names, unfolded($out, $err), $exit);
}

subtest 'every job, an environment\'s together' => sub {
	my ($names, $said, $exit) = listed();
	is($exit, 0, 'the listing succeeds') or diag($said);
	is_deeply([sort @$names], [qw/deploy-prod deploy-qa propagate redeploy-prod redeploy-qa/],
		'every job the pipeline has');

	my %at = map {($names->[$_] => $_)} 0 .. $#$names;
	is($at{'redeploy-qa'}, $at{'deploy-qa'} + 1, 'qa\'s redeploy job straight after its deploy job');
	is($at{'redeploy-prod'}, $at{'deploy-prod'} + 1, 'and prod\'s after prod\'s');
	is($names->[-1], 'propagate', 'with the job that is no environment\'s after them all');

	like($said, qr/redeploy-prod\s+paused/, 'a paused job is said to be');
	like($said, qr/deploy-qa\s+failed/, 'and a job that last failed, to have');
};

subtest 'an environment named: its jobs alone' => sub {
	my ($names, $said, $exit) = listed('qa');
	is($exit, 0, 'the listing succeeds') or diag($said);
	is_deeply($names, [qw/deploy-qa redeploy-qa/], 'its deploy and its redeploy job, and no other');

	($names, $said, $exit) = listed('prod');
	is_deeply($names, [qw/deploy-prod redeploy-prod/], 'and the other environment\'s for the other');
};

subtest 'an environment the pipeline has not' => sub {
	my ($names, $said, $exit) = listed('staging');
	is($exit, Genesis::Exit::CONFIG, 'is refused at CONFIG, where it had listed nothing') or diag($said);
	like($said, qr/staging/, 'naming it');
	like($said, qr/\bprod\b.*\bqa\b|\bqa\b.*\bprod\b/s, 'and the environments the pipeline has');
	is_deeply($names, [], 'and no job is listed');
};

done_testing;
