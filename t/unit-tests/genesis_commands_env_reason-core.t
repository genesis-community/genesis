#!/usr/bin/env perl
use strict;
use warnings;

use lib 't';
use lib 'lib';

use Test::More;

use_ok 'Genesis::Commands::Env';

# Pure-function tests for _format_pipeline_reason.  The callbacks are
# stubs, with no git or vault involved.

my $short = sub { substr($_[0], 0, 7) };
my $subjects = {
	'a1b2c3d4e5f6' => 'Refactor bosh envs to hierarchical config',
	'b2c3d4e5f6a1' => 'Move cloud-config into bosh/ and declare as required_files',
	'c3d4e5f6a1b2' => 'Use GENESIS_CALLBACK_BIN for in-script genesis calls',
};
my $subject_of = sub { $subjects->{$_[0]} // '' };

subtest 'no propagation markers returns undef' => sub {
	is(
		Genesis::Commands::Env::_format_pipeline_reason(
			['h1 First commit', 'h2 Second commit'],
			$short, $subject_of,
		),
		undef,
	);
};

subtest 'empty input returns undef' => sub {
	is(
		Genesis::Commands::Env::_format_pipeline_reason([], $short, $subject_of),
		undef,
	);
	is(
		Genesis::Commands::Env::_format_pipeline_reason(undef, $short, $subject_of),
		undef,
	);
};

subtest 'single propagation marker: subject only, no SHA prefix' => sub {
	# git log is newest-first
	my @log = (
		'env_sha1 [pipeline] control@a1b2c3d4e5f6 -> acme-vsphere-west-1-mgmt',
	);
	my $got = Genesis::Commands::Env::_format_pipeline_reason(\@log, $short, $subject_of);
	is($got, 'Refactor bosh envs to hierarchical config');
};

subtest 'multi-commit: count header + bulleted subjects, oldest-first' => sub {
	# log is newest-first, and reason should reverse it to oldest-first
	my @log = (
		'env_sha3 [pipeline] control@c3d4e5f6a1b2 -> acme-vsphere-west-1-mgmt',
		'env_sha2 [pipeline] control@b2c3d4e5f6a1 -> acme-vsphere-west-1-mgmt',
		'env_sha1 [pipeline] control@a1b2c3d4e5f6 -> acme-vsphere-west-1-mgmt',
	);
	my $got = Genesis::Commands::Env::_format_pipeline_reason(\@log, $short, $subject_of);
	is($got, join("\n",
		'3 commits:',
		'  - Refactor bosh envs to hierarchical config',
		'  - Move cloud-config into bosh/ and declare as required_files',
		'  - Use GENESIS_CALLBACK_BIN for in-script genesis calls',
	));
};

subtest 'non-marker lines are skipped' => sub {
	my @log = (
		'env_sha2 [pipeline] control@b2c3d4e5f6a1 -> acme-vsphere-west-1-mgmt',
		'env_sha1b Hotfix on env branch',
		'env_sha1 [pipeline] control@a1b2c3d4e5f6 -> acme-vsphere-west-1-mgmt',
	);
	my $got = Genesis::Commands::Env::_format_pipeline_reason(\@log, $short, $subject_of);
	is($got, join("\n",
		'2 commits:',
		'  - Refactor bosh envs to hierarchical config',
		'  - Move cloud-config into bosh/ and declare as required_files',
	));
};

subtest 'a bare subject line still answers' => sub {
	# Every caller reads through log_subjects in its "%H %s" shape, so the
	# commit's own sha stands in front of the subject and has to come off
	# before the line-anchored reader sees the marker.  A caller that hands
	# over the subject alone should not go silent for it, and the reader is
	# anchored either way round, so the line is read as it arrived first and
	# with its leading field removed second.
	my @log = (
		'[pipeline] control@a1b2c3d4e5f6 -> acme-vsphere-west-1-mgmt',
	);
	my $got = Genesis::Commands::Env::_format_pipeline_reason(\@log, $short, $subject_of);
	is($got, 'Refactor bosh envs to hierarchical config',
		'the marker is found on a line carrying no sha in front of it');
};

# The lookup, against a repository as the pipeline leaves one: control, and a
# deployment branch named <env>/<type> whose commits are deliveries.  The
# branch had been looked up by the environment's name alone, which has named
# no branch since deployment branches took the type, so the reason came back
# empty and every pipeline deploy was recorded with the reason "unknown".
# Only the formatter above was under test, so nothing said so.
{
	package ReasonTest::Record;
	sub new    { bless {commit => $_[1]}, $_[0] }
	sub lookup { $_[1] eq 'git.commit' ? $_[0]{commit} : undef }

	package ReasonTest::Deployments;
	sub new               { bless {last => $_[1]}, $_[0] }
	sub latest_successful { defined $_[0]{last} ? ReasonTest::Record->new($_[0]{last}) : undef }

	package ReasonTest::Env;
	sub new               { my ($class, %o) = @_; bless {%o}, $class }
	sub name              { 'qa' }
	sub with_vault        { $_[0] }
	sub deployments       { ReasonTest::Deployments->new($_[0]{deployed}) }
	sub propagation_files { () }
}

subtest 'the reason is read from the commit the deploy stands on' => sub {
	require File::Temp;
	require Service::Git;
	require Genesis::CI::Marker;

	my $root = File::Temp::tempdir(CLEANUP => 1);
	my $git  = sub {
		my $out = qx(git -C "$root" @_ 2>&1);
		die "git @_ failed: $out" if $?;
		chomp $out;
		return $out;
	};
	$git->('init -q -b control');
	$git->('config user.email reason@example.com');
	$git->('config user.name Reason');
	$git->('config commit.gpgsign false');

	# Three changes on control, and a branch that takes each as a delivery.
	my (%control, %delivery);
	for my $subject ('Raise the worker count to five', 'Pin the stemcell', 'Open the audit port') {
		$git->(qq(commit -q --allow-empty -m "$subject"));
		$control{$subject} = $git->('rev-parse HEAD');
	}
	$git->('checkout -q --orphan qa/bosh');
	$git->(qq(commit -q --allow-empty -m "Initialize qa/bosh branch [ci skip]"));
	for my $subject ('Raise the worker count to five', 'Pin the stemcell', 'Open the audit port') {
		my $marker = Genesis::CI::Marker::build($control{$subject}, 'qa');
		$git->(qq(commit -q --allow-empty -m "$marker"));
		$delivery{$subject} = $git->('rev-parse HEAD');
	}
	my ($first, $second, $third) = @delivery{'Raise the worker count to five', 'Pin the stemcell', 'Open the audit port'};

	my $handle = Service::Git->new($root);
	my $reason = sub {
		my (%o) = @_;
		$git->("checkout -q $o{at}");
		return Genesis::Commands::Env::_derive_deploy_reason(
			ReasonTest::Env->new(deployed => $o{deployed}), $handle);
	};

	is($handle->sha('qa'), undef, 'the environment\'s name alone names no branch');

	is($reason->(at => 'qa/bosh', deployed => $second), 'Open the audit port',
		'one delivery since the last deploy: its control commit\'s subject');
	is($reason->(at => 'qa/bosh', deployed => $first),
		join("\n", '2 commits:', '  - Pin the stemcell', '  - Open the audit port'),
		'two since: both, oldest first');
	is($reason->(at => 'qa/bosh', deployed => undef),
		join("\n", '3 commits:', '  - Raise the worker count to five', '  - Pin the stemcell', '  - Open the audit port'),
		'no deploy recorded: everything the branch holds');

	# A pipeline task stands on the commit it was given, detached, and the
	# branch in its clone can be further on.  What it deploys is what it
	# stands on.
	is($reason->(at => $second, deployed => $first), 'Pin the stemcell',
		'detached behind the branch: only what the deploy stands on');

	like($reason->(at => 'qa/bosh', deployed => $third), qr/\ARedeploy of [0-9a-f]{7,}\z/,
		'standing on the commit last deployed: a redeploy, by its commit');

	# The reason is a courtesy to whoever reads the record, and no cause to
	# stop a deploy.  What cannot be read is said plainly or left underived.
	my $absent = 'deadbee' . ('0' x 33);
	$git->('checkout -q qa/bosh');
	$git->(sprintf('commit -q --allow-empty -m "%s"', Genesis::CI::Marker::build($absent, 'qa')));
	my $got = eval { $reason->(at => 'qa/bosh', deployed => $third) };
	is($@, '', 'a delivery whose control commit this clone lacks does not stop the read');
	is($got, 'control@deadbee', 'and is named by its commit, there being no subject to give');

	$got = eval { $reason->(at => 'qa/bosh', deployed => 'feedfac' . ('0' x 33)) };
	is($@, '', 'a last deployed commit this clone lacks does not stop it either');
	is($got, undef, 'and leaves the reason underived, for the deploy to record as it does with none');
};

done_testing;
