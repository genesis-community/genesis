#!/usr/bin/env perl
# Proves D191: where pipeline-apply has two GitHub tokens to hand, the one
# the configuration names in the store and GITHUB_AUTH_TOKEN in the shell,
# it makes the calls that need admin with one that has admin.
#
# Under D177 the store's token always stood in for the shell's.  Protecting
# a branch and managing the push hook need admin on the repository.  A
# site's stored token is its automation account's, which may have none, and
# an operator who does have it could not use theirs, the stored one winning:
# the apply warned that the settings were refused and left them unset.
#
# The rule:
#   - each token is asked about once, by the repository's own answer for
#     it, permissions.admin;
#   - the calls that need admin are the branch rulesets and the push hook,
#     and a token with admin makes them;
#   - where both have admin, or neither has, the store's makes them, as it
#     always did;
#   - everything else the apply asks of GitHub is asked with the store's
#     token whichever makes those calls;
#   - with one token to hand there is nothing to choose, and nothing is
#     asked that was not asked before;
#   - the apply says which token makes the admin calls and why, and prints
#     neither.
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

my $CHECK  = qr{/api/v1/teams/main/pipelines/[^/]+/resources/control-branch/check/webhook};
my $STORED = 'the-token-the-store-holds';
my @SCOPES = ('concourse/main/bosh/gh', 'concourse/main/gh', 'concourse/shared/gh');

# A Concourse pipeline with webhooks on, whose api_token names a token the
# store holds, and a repository that answers for each token as the row says.
sub harness {
	my (%admin) = @_;
	my $h = make_harness(envs => ['qa'], provider => 'concourse', github => 1);
	$h->set_repo_config('pipeline.provider.git.webhooks' => 'true');
	$h->set_repo_config('pipeline.source_control.api_token' => 'gh:pipeline_admin');
	my $safe = Harness::Propagation::_real_safe();
	run({env => {SAFE_TARGET => $h->fixture_vault}, passfail => 1, stderr => 0},
		$safe, 'rm', '-f', $_) for @SCOPES;
	$h->_write_record('concourse/main/gh', pipeline_admin => $STORED) unless $admin{no_stored};
	gh_protection($h->{gh}, admin_by_token => {
		$STORED          => $admin{stored} // 0,
		$h->{gh}{token}  => $admin{shell}  // 0,
	});
	return $h;
}

sub apply {
	my ($h, $how, @args) = @_;
	my ($out, $err, $exit) = run_genesis($h, {restore => 0, %$how}, 'pipeline-apply', @args);
	return ($exit, "$out\n$err");
}

sub our_hooks { grep {($_->{config}{url} // '') =~ $CHECK} @{gh_hooks($_[0]->{gh})} }

# The tokens the calls of one kind carried: 'settings' for the rulesets and
# the hooks, 'repository' for a read of the repository itself, and 'other'
# for the rest.
sub tokens_for {
	my ($h, $kind) = @_;
	my %seen;
	for my $call (gh_calls($h->{gh})) {
		my $url = $call->{url} // '';
		my $is = $url =~ m{/(?:rulesets|hooks)(?:/\d+)?$} ? 'settings'
		       : $url =~ m{/repos/[^/]+/[^/?]+$}          ? 'repository'
		       :                                            'other';
		$seen{$call->{token} // '(none)'}++ if $is eq $kind;
	}
	return [sort keys %seen];
}
sub repository_reads { scalar grep {($_->{url} // '') =~ m{/repos/[^/]+/[^/?]+$}} gh_calls($_[0]->{gh}) }

subtest "the shell's token makes the admin calls where it alone has admin" => sub {
	my $h = harness(stored => 0, shell => 1);
	my ($exit, $said) = apply($h, {}, '-y');
	is($exit, 0, 'the apply succeeds') or diag($said);
	is_deeply(tokens_for($h, 'settings'), [$h->{gh}{token}],
		'the rulesets and the hook are set with the shell\'s token');
	is(scalar(our_hooks($h)), 1, 'and the hook is made, where the store\'s token would have been refused');
	unlike($said, qr/Resource not accessible|could not be protected|was refused/i,
		'with no setting reported as refused');
	like($said, qr{GITHUB_AUTH_TOKEN for the branch protection and the push hook.*has admin.*the token at /concourse/main/gh:pipeline_admin does not}s,
		'the apply says which token makes the admin calls, and why');
	unlike($said, qr/\Q$STORED\E|\Q$h->{gh}{token}\E/, 'and prints neither token');
};

subtest "everything else is still asked with the store's token" => sub {
	my $h = harness(stored => 0, shell => 1);
	my ($exit, $said) = apply($h, {}, '-y');
	is($exit, 0, 'the apply succeeds') or diag($said);
	# The check of the repository before anything is cut is the first call
	# the apply makes, and it is made before any choice between the two.
	my ($first) = gh_calls($h->{gh});
	like($first->{url} // '', qr{/repos/[^/]+/[^/?]+$}, 'the apply first asks about the repository');
	is($first->{token}, $STORED, 'with the store\'s token');
	is_deeply(tokens_for($h, 'other'), [grep {$_ eq $STORED} @{tokens_for($h, 'other')}],
		'and no call that is neither a setting nor the repository carried the shell\'s');
	like($said, qr{GitHub token at /concourse/main/gh:pipeline_admin}, 'and the apply still says where that token came from');
};

subtest "the store's token makes the admin calls where it has admin" => sub {
	for my $case ([1, 1, 'both have admin'], [1, 0, 'the store\'s alone has admin']) {
		my ($stored, $shell, $when) = @$case;
		my $h = harness(stored => $stored, shell => $shell);
		my ($exit, $said) = apply($h, {}, '-y');
		is($exit, 0, "$when: the apply succeeds") or diag($said);
		is_deeply(tokens_for($h, 'settings'), [$STORED], "$when: the settings are made with the store's token");
		unlike($said, qr/GITHUB_AUTH_TOKEN for the branch protection/, "$when: and nothing is said of the shell's making them");
	}
};

subtest "the store's token makes them where neither has admin, and the refusals are reported" => sub {
	my $h = harness(stored => 0, shell => 0);
	my ($exit, $said) = apply($h, {}, '-y');
	is($exit, 0, 'the apply still succeeds, as it does today') or diag($said);
	is_deeply(tokens_for($h, 'settings'), [$STORED], 'the settings are tried with the store\'s token');
	is(scalar(our_hooks($h)), 0, 'and no hook is made');
	like($said, qr/neither.*has admin/s, 'the apply says neither token has admin');
};

subtest 'each token is asked about once' => sub {
	my $h = harness(stored => 0, shell => 1);
	apply($h, {}, '-y');
	my %asked;
	$asked{$_->{token} // '(none)'}++ for grep {($_->{url} // '') =~ m{/repos/[^/]+/[^/?]+$}} gh_calls($h->{gh});
	is($asked{$h->{gh}{token}}, 1, 'the repository is read once with the shell\'s token');
	cmp_ok($asked{$STORED}, '<=', 2, 'and with the store\'s no more than the check before the apply and the one for admin');
};

subtest 'with one token to hand, nothing more is asked' => sub {
	# Only the store's: the shell gives none.
	my $h = harness(stored => 0, shell => 1);
	my ($exit, $said) = apply($h, {no_token => 1}, '-y');
	is($exit, 0, 'with the store\'s alone the apply succeeds') or diag($said);
	my $with_store = repository_reads($h);
	unlike($said, qr/has admin/, 'and says nothing of admin');

	# Only the shell's: the store holds none.
	$h = harness(no_stored => 1, shell => 1);
	($exit, $said) = apply($h, {}, '-y', '--missing-secrets-ok');
	is($exit, 0, 'with the shell\'s alone the apply succeeds') or diag($said);
	is(repository_reads($h), $with_store, 'reading the repository as often as with the store\'s alone');
	unlike($said, qr/has admin/, 'and saying nothing of admin');
};

subtest 'a dry run chooses the same way and sets nothing' => sub {
	my $h = harness(stored => 0, shell => 1);
	my ($exit, $said) = apply($h, {}, '--dry-run');
	is($exit, 0, 'the dry run succeeds') or diag($said);
	is_deeply(tokens_for($h, 'settings'), [$h->{gh}{token}], 'what stands is read with the token that has admin');
	is(scalar(our_hooks($h)), 0, 'and no hook is made');
};

done_testing;
