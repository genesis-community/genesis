#!/usr/bin/env perl
# pipeline-apply does several things in turn and reports each as a run of
# short lines.  The check of the secrets has always opened with a heading.
# The deployment branches and the branch protection did not, so the three
# ran together: a column of secrets, then a column of branches under the
# secrets' heading, then the protection, with nothing to say where one
# ended and the next began.
#
# Each of the two now opens with a heading of its own, after a blank line:
# one where the apply turns to the deployment branches, and one where it
# turns to the branch protection and the push hook.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis qw/mkfile_or_fail mkdir_or_fail run/;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

# A fly that answers a version and a dry run, so a real apply reaches the end.
mkdir_or_fail("$ENV{HOME}/bin") unless -d "$ENV{HOME}/bin";
$ENV{GENESIS_FLY_BIN} = "$ENV{HOME}/bin/fly";
mkfile_or_fail("$ENV{HOME}/.flyrc",
	"targets:\n  harness-main:\n    api: https://ci.harness.example\n    team: main\n");
mkfile_or_fail("$ENV{HOME}/bin/fly", 0755, join("\n",
	'#!/bin/sh',
	'case "$*" in *--version*) echo 7.11.0; exit 0;; esac',
	'case "$*" in *--dry-run*) echo "jobs:"; exit 0;; esac',
	'case "$*" in *"pipelines --json"*) echo "[]"; exit 0;; esac',
	'exit 0', ''));

sub harness {
	my $h = make_harness(envs => ['qa'], provider => 'concourse', github => 1);
	$h->set_repo_config('pipeline.provider.git.webhooks' => 'true');
	return $h;
}

sub apply {
	my ($h, $how, @args) = @_;
	my ($out, $err, $exit) = run_genesis($h, {restore => 0, %$how}, 'pipeline-apply', @args);
	return ($exit, "$out\n$err");
}

# The two headings, each naming the repository the harness stands in for.
my $BRANCHES   = qr{^Deployment branches, one for each environment, on genesis/bosh-deployments$};
my $PROTECTION = qr{^Branch protection and the push hook, on genesis/bosh-deployments$};

# The line a pattern first matches on, counted from one, or 0.
sub line_of {
	my ($said, $pattern) = @_;
	my @lines = split /\n/, $said;
	for my $n (0 .. $#lines) { return $n + 1 if $lines[$n] =~ $pattern }
	return 0;
}

subtest 'each part of the apply opens with its own heading' => sub {
	my $h = harness();
	my ($exit, $said) = apply($h, {}, '-y', '--missing-secrets-ok');
	is($exit, 0, 'the apply succeeds') or diag($said);

	my $secrets    = line_of($said, qr/^Checking the pipeline's secrets/);
	my $branches   = line_of($said, $BRANCHES);
	my $created    = line_of($said, qr/^\s+(?:created|published|already present)\s+\S+/);
	my $protection = line_of($said, $PROTECTION);
	my $protected  = line_of($said, qr/^\s+(?:protected|updated|unchanged)\b.*control/i);

	ok($secrets,    'the secrets have their heading, as before');
	ok($branches,   'the deployment branches have one');
	ok($protection, 'and so does the branch protection');
	cmp_ok($secrets,    '<', $branches,   'the branches\' heading comes after the secrets');
	cmp_ok($branches,   '<', $created,    'and ahead of the first branch');
	cmp_ok($created,    '<', $protection, 'the protection\'s heading comes after the branches');
	cmp_ok($protection, '<', $protected,  'and ahead of the first protection') if $protected;

	my @lines = split /\n/, $said;
	is($lines[$branches - 2] // 'missing', '', 'a blank line stands before the branches\' heading');
	is($lines[$protection - 2] // 'missing', '', 'and before the protection\'s');
};

subtest 'the heading stands where the protection is skipped, and in a dry run' => sub {
	my $h = harness();
	my ($exit, $said) = apply($h, {no_token => 1}, '-y', '--missing-secrets-ok');
	is($exit, 0, 'with no token the apply goes on') or diag($said);
	my $protection = line_of($said, $PROTECTION);
	my $skipped   = line_of($said, qr/^\s+skipped\s+the branch protection/);
	ok($protection, 'the protection still has its heading');
	cmp_ok($protection, '<', $skipped, 'ahead of the line saying it was skipped');

	$h = harness();
	($exit, $said) = apply($h, {}, '--dry-run', '--missing-secrets-ok');
	is($exit, 0, 'a dry run succeeds') or diag($said);
	my $branches = line_of($said, $BRANCHES);
	my $would    = line_of($said, qr/^\s+would (?:create|publish)\s+\S+/);
	ok($branches, 'a dry run has the branches\' heading');
	cmp_ok($branches, '<', $would, 'ahead of what it would create');
	ok(line_of($said, $PROTECTION), 'and the protection\'s');
};

done_testing;
