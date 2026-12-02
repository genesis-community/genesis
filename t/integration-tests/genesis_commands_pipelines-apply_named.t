#!/usr/bin/env perl
# A pipeline whose name is not its deployment type.
#
# pipeline.name is the name Concourse knows the pipeline by, and it defaults
# to the deployment type.  Every fixture's pipeline took that default, so no
# row could tell a place that uses the name from one that uses the type: the
# two were the same word.  Here they differ, the type bosh and the name
# renamed, and the apply is asked where it puts things.
#
# Concourse reads a pipeline's own secrets under <prefix>/<team>/<name>, and
# calls its webhook at .../pipelines/<name>/..., so each of those has to
# carry the name.  The apply's heading names the pipeline as well, where the
# name says more than the type does.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis qw/mkfile_or_fail mkdir_or_fail/;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

# A fly that answers a version and a dry run, and says on stderr what else
# it was asked, so a row can read the name each call was given.
mkdir_or_fail("$ENV{HOME}/bin") unless -d "$ENV{HOME}/bin";
$ENV{GENESIS_FLY_BIN} = "$ENV{HOME}/bin/fly";
mkfile_or_fail("$ENV{HOME}/.flyrc",
	"targets:\n  harness-main:\n    api: https://ci.harness.example\n    team: main\n");
mkfile_or_fail("$ENV{HOME}/bin/fly", 0755, join("\n",
	'#!/bin/sh',
	'case "$*" in *--version*) echo 7.11.0; exit 0;; esac',
	'case "$*" in *--dry-run*) echo "jobs:"; exit 0;; esac',
	'case "$*" in *"pipelines --json"*) echo "[]"; exit 0;; esac',
	'echo "fly was asked: $*" >&2',
	'exit 0', ''));

# A Concourse repository with a push hook, and whatever name the row gives it.
# The name is committed and published on control unless the row says not.
sub harness {
	my (%opts) = @_;
	my $h = make_harness(envs => ['qa'], provider => 'concourse', github => 1);
	$h->set_repo_config('pipeline.provider.git.webhooks' => 'true');
	$h->set_repo_config('pipeline.name' => $opts{name}, commit => $opts{commit} // 1)
		if defined $opts{name};
	return $h;
}

sub apply {
	my ($h, @args) = @_;
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'pipeline-apply', @args);
	return ($exit, "$out\n$err");
}

subtest 'the apply puts a named pipeline\'s things under its name' => sub {
	my $h = harness(name => 'renamed');
	my ($exit, $said) = apply($h, '-y', '--missing-secrets-ok');
	is($exit, 0, 'the apply succeeds') or diag($said);

	like($said, qr/^Applying the "renamed" pipeline for bosh$/m,
		'the heading names the pipeline, and its deployment type');
	like($said, qr{^\s+generated\s+webhook\.token at /concourse/main/renamed\b}m,
		'the webhook token is kept under the name, where Concourse reads it');
	unlike($said, qr{/concourse/main/bosh\b},
		'and nothing is put under the deployment type');
	like($said, qr{the GitHub webhook calling \S+/teams/main/pipelines/renamed/resources/},
		'the push hook calls the pipeline by its name');
	like($said, qr/^fly was asked: .*\bset-pipeline\b.* -p renamed\b/m,
		'fly sets the pipeline by its name');
	unlike($said, qr/^fly was asked: .* -p bosh\b/m,
		'and no fly call names it by the deployment type');
	like($said, qr/^\s+paused renamed:/m, 'the pause state is reported by name');
};

# Every harness of this file shares one vault, so the preview takes a name
# of its own: a token the row above generated would be found, not pending.
subtest 'a preview of a name not yet committed uses it too' => sub {
	my $h = harness(name => 'previewed', commit => 0);
	my ($exit, $said) = apply($h, '--dry-run', '--missing-secrets-ok');
	is($exit, 0, 'the dry run succeeds') or diag($said);

	like($said, qr/^Applying the "previewed" pipeline for bosh$/m,
		'the heading names the pipeline as the working tree has it');
	like($said, qr{^\s+pending\s+webhook\.token at /concourse/main/previewed, which this apply would generate}m,
		'the token it would generate is placed under the name');
	like($said, qr{would create the GitHub webhook calling \S+/pipelines/previewed/resources/},
		'and so is the hook it would create');
};

subtest 'a pipeline named for its type is not named twice' => sub {
	my $h = harness();
	my ($exit, $said) = apply($h, '--dry-run', '--missing-secrets-ok');
	is($exit, 0, 'the dry run succeeds') or diag($said);
	like($said, qr/^Applying the pipeline for bosh$/m,
		'with no name of its own, the heading gives the type alone');

	$h = harness(name => 'bosh');
	($exit, $said) = apply($h, '--dry-run', '--missing-secrets-ok');
	like($said, qr/^Applying the pipeline for bosh$/m,
		'and the same where the name is set to the type');
};

done_testing;
