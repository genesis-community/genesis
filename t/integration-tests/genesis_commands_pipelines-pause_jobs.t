#!/usr/bin/env perl
# pipeline-pause and pipeline-resume, for the whole pipeline, for one
# environment, and for one kind of job.
#
# An environment has a deploy job and a redeploy job, and a notify job where
# the pipeline notifies, named deploy-<env>, redeploy-<env> and notify-<env>.
# pipeline-pause <env> handed fly the environment's name as the job's, and
# there is no job of that name, so the one-environment form paused nothing.
# It now pauses every job of the environment, and --deploy and --redeploy
# narrow it to one kind, for one environment or, with none named, for all.
#
# A stub fly logs every call; the harness names its Concourse
# https://ci.harness.example, team main, and ~/.flyrc holds the one target
# that matches.  Its pipeline has deploy and redeploy jobs for qa and prod,
# and no notify jobs, having nowhere to notify.
#
# fly names a job to pause-job and unpause-job as -j <pipeline>/<job>, and
# takes no -p there.  The jobs were named to it as -p <pipeline> -j <job>,
# which fly refuses with "unknown flag `p'", so no job was ever paused or
# resumed.  The stub took any arguments, and the rows here asserted the form
# the code used, so they passed.  The stub now refuses what fly refuses.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis qw/mkfile_or_fail mkdir_or_fail slurp/;
use Genesis::Exit;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

my $log  = "$ENV{HOME}/fly.log";
my $held = "$ENV{HOME}/bin/fly-pipelines.json";
mkdir_or_fail("$ENV{HOME}/bin");
$ENV{GENESIS_FLY_BIN} = "$ENV{HOME}/bin/fly";
mkfile_or_fail("$ENV{HOME}/.flyrc",
	"targets:\n  harness-main:\n    api: https://ci.harness.example\n    team: main\n");
mkfile_or_fail("$ENV{HOME}/bin/fly", 0755, join("\n",
	'#!/bin/sh',
	"echo \"\$*\" >> '$log'",
	'case "$*" in *--version*) echo 7.11.0; exit 0;; esac',
	# As fly 7.11 answers them: no -p, and a job named with its pipeline.
	'case "$*" in *pause-job*)',
	'  case " $* " in *" -p "*) echo "error: unknown flag \`p\'" >&2; exit 1;; esac',
	'  case "$*" in *"-j "*/*) ;; *) echo "error: invalid argument for flag \`-j, --job\' (expected flaghelpers.JobFlag): argument format should be <pipeline>/<job>" >&2; exit 1;; esac',
	';; esac',
	# The pipelines fly holds, or fly's own error where a row has none.
	"case \"\$*\" in *\"pipelines --json\"*) [ -f '$held' ] || { echo 'error: not authorized' >&2; exit 1; }; cat '$held'; exit 0;; esac",
	'exit 0', ''));

my $h = make_harness(envs => ['qa', 'prod'], provider => 'concourse');

# What fly was told to pause or unpause by one run: "<verb> <job>" for a job
# of the harness's pipeline, and the verb alone for the pipeline.
sub told {
	my (@args) = @_;
	unlink $log;
	my ($out, $err, $exit) = run_genesis($h, @args);
	my @calls = -f $log ? split /\n/, slurp($log) : ();
	my @told = map {
		  /\b(pause|unpause)-job\b.*?-j bosh\/(\S+)/ ? "$1 $2"
		: /\b(pause|unpause)-pipeline\b/            ? "$1 the pipeline"
		: ()
	} @calls;
	return (\@told, unfolded($out, $err), $exit, \@calls);
}

subtest 'with nothing named, the whole pipeline' => sub {
	my ($told, $said, $exit) = told('pipeline-pause');
	is($exit, 0, 'the pause succeeds') or diag($said);
	is_deeply($told, ['pause the pipeline'], 'the pipeline is paused, and no job by itself');

	($told, $said, $exit) = told('pipeline-resume');
	is($exit, 0, 'the resume succeeds') or diag($said);
	is_deeply($told, ['unpause the pipeline'], 'and the pipeline is unpaused');
};

# A pause of the whole pipeline, or of its propagate job, is the one to reach
# for when something must stop at once, and it needs only the pipeline's name
# and its Concourse, both in .genesis/config.  It compiled the pipeline all
# the same, loading every environment and its kit before fly was told.
subtest 'the whole pipeline, and its propagate job, without compiling it' => sub {
	my $compiled = qr/Parsing pipeline configuration|Building pipeline AST|Resolving pipeline/;
	for my $argv (['pipeline-pause'], ['pipeline-resume'],
	              ['pipeline-pause', '--propagate'], ['pipeline-resume', '--propagate']) {
		my ($told, $said, $exit, $calls) = told(@$argv);
		is($exit, 0, "`genesis @$argv` succeeds") or diag($said);
		unlike($said, $compiled, 'and compiles nothing') or diag($said);
		ok(grep({/-t harness-main\b.*(?:pause-pipeline -p bosh$|pause-job -j bosh\/propagate$)/} @$calls),
			'telling fly at the matched target, by the deployment type\'s name')
			or diag(join("\n", @$calls));
	}

	# The name it is set under is pipeline.name, where the configuration gives one.
	$h->set_repo_config('pipeline.name', 'deployments');
	my (undef, $said, $exit, $calls) = told('pipeline-pause');
	ok(grep({/pause-pipeline -p deployments$/} @$calls), 'pipeline.name names the pipeline')
		or diag(join("\n", @$calls), $said);
	(undef, $said, $exit, $calls) = told('pipeline-pause', '--propagate');
	ok(grep({/pause-job -j deployments\/propagate$/} @$calls), 'and the pipeline of its propagate job')
		or diag(join("\n", @$calls), $said);
	$h->set_repo_config('pipeline.name', 'bosh');
};

subtest 'an environment named: every job of that environment' => sub {
	my ($told, $said, $exit, $calls) = told('pipeline-pause', 'qa');
	is($exit, 0, 'the pause succeeds') or diag($said);
	is_deeply([sort @$told], ['pause deploy-qa', 'pause redeploy-qa'],
		'its deploy and its redeploy job, by the names the pipeline gives them')
		or diag(join("\n", @$calls));
	ok(!grep({m{ -j (?:bosh/)?qa$}} @$calls), 'and no job named for the environment alone, there being none');
	my @job_calls = grep {/pause-job/} @$calls;
	ok(@job_calls && !grep({!m{-t harness-main\b.* -j bosh/\S+$}} @job_calls),
		'each at the matched target, named with its pipeline as fly takes a job') or diag(join("\n", @$calls));
	ok(!grep({/ -p /} @job_calls), 'and with no -p, which fly does not take there') or diag(join("\n", @$calls));
	like($said, qr/Paused job deploy-qa/, 'it says each job it paused');

	($told, $said, $exit) = told('pipeline-resume', 'qa');
	is($exit, 0, 'the resume succeeds') or diag($said);
	is_deeply([sort @$told], ['unpause deploy-qa', 'unpause redeploy-qa'], 'and resume unpauses the same two');
};

subtest 'a kind named: that job of every environment' => sub {
	my ($told, $said, $exit) = told('pipeline-pause', '--redeploy');
	is($exit, 0, 'the pause succeeds') or diag($said);
	is_deeply([sort @$told], ['pause redeploy-prod', 'pause redeploy-qa'],
		'--redeploy: every environment\'s redeploy job, and no deploy job');

	($told, $said, $exit) = told('pipeline-pause', '--deploy');
	is_deeply([sort @$told], ['pause deploy-prod', 'pause deploy-qa'],
		'--deploy: every environment\'s deploy job, and no redeploy job');

	($told, $said, $exit) = told('pipeline-resume', '--deploy', '--redeploy');
	is_deeply([sort @$told],
		['unpause deploy-prod', 'unpause deploy-qa', 'unpause redeploy-prod', 'unpause redeploy-qa'],
		'both: both kinds, of every environment, and still not the pipeline');
};

subtest 'an environment and a kind: that one job' => sub {
	my ($told, $said, $exit) = told('pipeline-pause', 'qa', '--redeploy');
	is($exit, 0, 'the pause succeeds') or diag($said);
	is_deeply($told, ['pause redeploy-qa'], 'the environment\'s redeploy job alone');

	($told, $said, $exit) = told('pipeline-resume', 'prod', '--deploy');
	is_deeply($told, ['unpause deploy-prod'], 'and resume, the other environment\'s deploy job alone');
};

# The propagate job is the pipeline's own, one for every environment.
subtest 'the pipeline\'s own propagate job' => sub {
	my ($told, $said, $exit) = told('pipeline-pause', '--propagate');
	is($exit, 0, 'the pause succeeds') or diag($said);
	is_deeply($told, ['pause propagate'], 'it is paused alone, and no environment\'s job');

	($told, $said, $exit) = told('pipeline-resume', '--propagate');
	is_deeply($told, ['unpause propagate'], 'and resume unpauses it');

	($told, $said, $exit) = told('pipeline-pause', '--deploy', '--propagate');
	is_deeply([sort @$told], ['pause deploy-prod', 'pause deploy-qa', 'pause propagate'],
		'with a kind beside it, both');

	# Pausing it stops every environment's propagation, so one environment's
	# name beside it asks for something it cannot do.
	for my $command (qw/pipeline-pause pipeline-resume/) {
		($told, $said, $exit) = told($command, 'qa', '--propagate');
		isnt($exit, 0, "$command refuses it with an environment named") or diag($said);
		like($said, qr/no environment's/, 'saying it is no environment\'s job') or diag($said);
		like($said, qr/pipeline-hold/, 'and naming what stops propagation to one');
		is_deeply($told, [], 'and fly is told nothing');
	}
};

# Resuming a job of a paused pipeline starts nothing, and said only that the
# job was resumed.
subtest 'a job resumed while the pipeline is paused' => sub {
	my $warned = qr/pipeline bosh is itself paused/;

	put_file($held, '[{"name":"bosh","paused":true,"team_name":"main"}]');
	my ($told, $said, $exit) = told('pipeline-resume', 'qa', '--deploy');
	is($exit, 0, 'the resume succeeds') or diag($said);
	is_deeply($told, ['unpause deploy-qa'], 'the job is resumed, and the pipeline left as it is');
	like($said, $warned, 'and it warns that the pipeline is paused') or diag($said);
	like($said, qr/genesis pipeline-resume/, 'naming what resumes it');

	(undef, $said) = told('pipeline-pause', 'qa');
	unlike($said, $warned, 'a pause has nothing to warn of');
	(undef, $said) = told('pipeline-resume');
	unlike($said, $warned, 'nor has a resume of the pipeline itself');

	put_file($held, '[{"name":"bosh","paused":false,"team_name":"main"}]');
	(undef, $said) = told('pipeline-resume', 'qa');
	unlike($said, $warned, 'nor one under a pipeline that is not paused');

	unlink $held;
	($told, $said, $exit) = told('pipeline-resume', 'qa', '--deploy');
	is($exit, 0, 'where fly will not say, the resume still succeeds') or diag($said);
	is_deeply($told, ['unpause deploy-qa'], 'with the job resumed');
	unlike($said, $warned, 'and nothing is claimed of the pipeline');
	like($said, qr/Could not tell whether the pipeline bosh is paused: .*not authorized/s,
		'but it says the state is unknown, with fly\'s reason (D232)') or diag($said);
	like($said, qr/may not run/, 'and what that means for the job resumed');

	my $unknown = qr/Could not tell whether/;
	(undef, $said) = told('pipeline-pause', 'qa');
	unlike($said, $unknown, 'a pause has nothing to say of it');
	(undef, $said) = told('pipeline-resume');
	unlike($said, $unknown, 'nor has a resume of the pipeline itself');
};

subtest 'what cannot be paused is refused, and fly told nothing' => sub {
	my ($told, $said, $exit) = told('pipeline-pause', 'staging');
	is($exit, Genesis::Exit::CONFIG, 'an environment the pipeline has not is refused at CONFIG') or diag($said);
	like($said, qr/staging/, 'naming it');
	like($said, qr/\bprod\b.*\bqa\b|\bqa\b.*\bprod\b/s, 'and the environments the pipeline has');
	is_deeply($told, [], 'and nothing is paused');

	# Redeploy jobs are the repository's to turn off, and then there are none.
	$h->set_repo_config('pipeline.redeploy.enabled', 'false');
	($told, $said, $exit) = told('pipeline-pause', '--redeploy');
	is($exit, Genesis::Exit::CONFIG, 'a kind the pipeline has no job of is refused too') or diag($said);
	like($said, qr/no redeploy job/, 'saying there is no such job');
	is_deeply($told, [], 'and nothing is paused');

	($told, $said, $exit) = told('pipeline-pause', 'qa');
	is_deeply($told, ['pause deploy-qa'], 'while the environment alone pauses the jobs it does have');

	($told, $said, $exit) = told('pipeline-pause', '--notify');
	is($exit, Genesis::Exit::CONFIG, 'notify jobs too, where the pipeline has nowhere to notify') or diag($said);
	like($said, qr/no notify job/, 'saying there is no such job');
	is_deeply($told, [], 'and nothing is paused');

	($told, $said, $exit) = told('pipeline-pause', '--notify', '--propagate');
	is($exit, 0, 'a kind with no job, beside one that has one, is not refused') or diag($said);
	is_deeply($told, ['pause propagate'], 'and that one is paused');
};

# Last, since it gives the pipeline somewhere to notify, and so notify jobs.
subtest 'notify jobs, where the pipeline has them' => sub {
	$h->set_repo_config('pipeline.notifications.slack.webhook', 'ci/slack:webhook');
	$h->set_repo_config('pipeline.notifications.slack.channel', '#deploys');

	my ($told, $said, $exit) = told('pipeline-pause', '--notify');
	is($exit, 0, 'the pause succeeds') or diag($said);
	is_deeply([sort @$told], ['pause notify-prod', 'pause notify-qa'],
		'--notify: every environment\'s notify job');

	($told, $said, $exit) = told('pipeline-resume', 'qa', '--notify');
	is_deeply($told, ['unpause notify-qa'], 'and with an environment, that one\'s');
};

# Last, since it leaves the environments unable to compile.  A pipeline in
# trouble is the one to stop, and trouble in its environments did not let it.
subtest 'a pipeline whose environments cannot compile is still stopped' => sub {
	write_env_file($h, 'qa',   pipeline => {prior_env => 'prod'});
	write_env_file($h, 'prod', pipeline => {prior_env => 'qa'});

	my ($told, $said, $exit) = told('pipeline-pause');
	is($exit, 0, 'the pipeline is paused') or diag($said);
	is_deeply($told, ['pause the pipeline'], 'and nothing else');
	($told, $said, $exit) = told('pipeline-pause', '--propagate');
	is_deeply($told, ['pause propagate'], 'and so is its propagate job') or diag($said);

	($told, $said, $exit) = told('pipeline-pause', 'qa');
	isnt($exit, 0, 'while an environment\'s jobs, read off the compile, are refused') or diag($said);
	like($said, qr/cycle/i, 'saying why') or diag($said);
	is_deeply($told, [], 'with fly told nothing');
};

done_testing;
