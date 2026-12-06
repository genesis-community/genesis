#!/usr/bin/env perl
# Proves D214, D215 and D216: `genesis pipeline-commit` sends a change to
# control for review in one command.  It commits on the branch the operator
# stands on, pushes that to control-pr/<dashed-summary>, and opens a pull
# request against control, with the operator's own token where they have one.
# Each row asserts what the clone, the remote and GitHub hold afterwards, not
# what the command said it did.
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

my $SUMMARY = 'Raise the qa instance count';
my $BRANCH  = 'control-pr/raise-the-qa-instance-count';

sub edited {
	my (%opts) = @_;
	my $h = make_harness(envs => ['qa', 'prod'], github => 1, %opts);
	write_env_file($h, 'qa', params => {instances => 3}, commit => 0);
	return ($h, $h->gh);
}

# What the clone holds that is not committed, as git names it.
sub dirty { sort map {substr($_, 3)} grep {length} split /\n/, (git_in($_[0]->{a}, 'status', '--porcelain') // '') }

sub pulls   { @{$_[0]->_gh_read->{prs} || []} }
sub creates { grep {($_->{method} // '') eq 'POST' && ($_->{url} // '') =~ m{/pulls$}} gh_calls($_[0]) }
sub commit  { my ($h, @args) = @_; run_genesis($h, {restore => 0, ref($args[0]) eq 'HASH' ? %{shift @args} : ()}, 'pipeline-commit', @args) }

# A gh first on the path for the run, which records what it was asked and
# answers with a token, or as one that is not logged in does.  Every row that
# runs with no token in the shell has one, so the gh of whoever runs this is
# never the one that answers.  Returns a reader of what it was asked.
sub gh_cli {
	my ($h, $token) = @_;
	my $asked = "$h->{tmp}/gh-cli-asked";
	helper::put_file($h->gh->{bin} . '/gh', 0755,
		"#!/bin/sh\nprintf '%s\\n' \"\$*\" >> '$asked'\n" . (defined $token
			? "printf '%s\\n' '$token'\n"
			: "echo 'no oauth token found' >&2\nexit 1\n"));
	return sub { -f $asked ? [split /\n/, slurp($asked)] : [] };
}

subtest 'one command sends a change to control for review' => sub {
	my ($h, $gh) = edited();
	my $was      = tip_of($h, $h->control);
	my $on_r     = remote_sha($h, $h->control);

	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	is($exit, 0, 'it exits 0') or diag("$out\n$err");

	is((subjects_of($h, $h->control, 1, local => 1))[0], $SUMMARY,
		'the change is committed on local control under the summary');
	is(git_in($h->{a}, 'rev-parse', 'HEAD~1'), $was, 'as one commit on what was there');
	is_deeply([dirty($h)], [], 'and the working tree is clean');

	is(remote_sha($h, $BRANCH), tip_of($h, $h->control),
		'the remote holds it on control-pr/<dashed-summary>');
	is(remote_sha($h, $h->control), $on_r, 'and control on the remote has not moved');

	my @prs = pulls($h);
	is(scalar(@prs), 1, 'one pull request is opened');
	is($prs[0]{head}{ref}, $BRANCH, 'from the branch it pushed');
	is($prs[0]{base}{ref}, $h->control, 'against control');
	is($prs[0]{title}, $SUMMARY, 'titled with the summary');
	like($prs[0]{body}, qr/qa\.yml/, 'its description names the file that changed');
	like($prs[0]{body}, qr/^#+ .*\bqa\b/m, 'under the environment it belongs to');
	unlike($prs[0]{body}, qr/instances/, 'and carries none of the file\'s content');
	like($out.$err, qr{\Q$prs[0]{html_url}\E}, 'and the command prints its URL');
};

subtest 'what is staged is exactly what is committed' => sub {
	my $h = make_harness(envs => ['qa', 'prod'], github => 1);
	my $staged = $h->_stage_env_file('qa', params => {instances => 3});
	my $left   = write_env_file($h, 'prod', params => {instances => 5}, commit => 0);

	# No -y: with something staged there is nothing to ask.
	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY);
	is($exit, 0, 'it exits 0 without asking') or diag("$out\n$err");
	is_deeply([split /\n/, git_in($h->{a}, 'show', '--name-only', '--format=', 'HEAD')], [$staged],
		'the commit holds the staged file alone');
	is_deeply([dirty($h)], [$left], 'and the unstaged edit is left as it was');
};

subtest 'with nothing staged it takes everything, lists it, and asks' => sub {
	my ($h, $gh) = edited();
	helper::put_file("$h->{a}/notes.yml", "---\nnew: true\n");
	my $was = tip_of($h, $h->control);

	my ($out, $err, $exit) = commit($h, {answers => ['n']}, '-m', $SUMMARY);
	isnt($exit, 0, 'declined, it exits non-zero');
	like($out.$err, qr/qa\.yml/, 'having listed the changed file');
	like($out.$err, qr/notes\.yml/, 'and the new one');
	is(tip_of($h, $h->control), $was, 'and committed nothing');
	is(scalar(pulls($h)), 0, 'and opened nothing');

	($out, $err, $exit) = commit($h, {answers => ['y']}, '-m', $SUMMARY);
	is($exit, 0, 'accepted, it exits 0') or diag("$out\n$err");
	is_deeply([sort split /\n/, git_in($h->{a}, 'show', '--name-only', '--format=', 'HEAD')],
		['notes.yml', 'qa.yml'], 'and commits the changed file and the new one');
};

subtest 'without -m it asks for the summary' => sub {
	my ($h, $gh) = edited();
	my ($out, $err, $exit) = commit($h, {answers => [$SUMMARY]}, '-y');
	is($exit, 0, 'it exits 0') or diag("$out\n$err");
	is((subjects_of($h, $h->control, 1, local => 1))[0], $SUMMARY, 'and commits under what it was told');
	is((pulls($h))[0]{title}, $SUMMARY, 'and titles the pull request with it');
};

subtest 'commits already on local control go with it' => sub {
	my $h = make_harness(envs => ['qa', 'prod'], github => 1);
	local_only_commit($h, $h->control, message => 'Add a note for the reviewers',
		files => {'notes.yml' => "---\nnew: true\n"});
	my $tip = tip_of($h, $h->control);

	# Nothing left to commit and no -m: the commit's own subject is the summary.
	my ($out, $err, $exit) = commit($h, '-y');
	is($exit, 0, 'it exits 0') or diag("$out\n$err");
	is(tip_of($h, $h->control), $tip, 'it makes no commit of its own');
	is(remote_sha($h, 'control-pr/add-a-note-for-the-reviewers'), $tip,
		'and pushes what was there, named for its subject');
	my ($pr) = pulls($h);
	is($pr->{title}, 'Add a note for the reviewers', 'the pull request is titled with it');
	like($pr->{body}, qr/notes\.yml/, 'and describes what it changes');
};

# The pull request's author is whoever's token opened it, and GitHub stops
# only the author approving.  So it is opened as the operator and as nobody
# else: by GITHUB_AUTH_TOKEN, or by the token their own gh holds.  The
# pipeline's token is never used, though it is in the store and the
# configuration names it: opened by the pipeline's account, the operator who
# wrote the change could approve it.
subtest 'the operator\'s own token opens the pull request, and never the pipeline\'s' => sub {
	my $stored = 'the-token-the-store-holds';
	my $named  = sub {
		my $h = ready(provider => 'concourse', kit => 'omega-v2.7.0',
			source_control => {api_token => 'gh:pipeline_admin'});
		$h->_write_record('concourse/main/bosh/gh', pipeline_admin => $stored);
		write_env_file($h, 'qa', params => {instances => 3}, commit => 0);
		return $h;
	};
	my $by = sub { my %seen = map {(($_->{token} // '(none)') => 1)} creates($_[0]->gh); join(',', sort keys %seen) };

	my $h     = $named->();
	my $asked = gh_cli($h, 'the-token-gh-holds');
	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	is($exit, 0, 'with GITHUB_AUTH_TOKEN, it exits 0') or diag("$out\n$err");
	is($by->($h), $h->gh->{token}, 'and the pull request is opened by GITHUB_AUTH_TOKEN');
	is_deeply($asked->(), [], 'gh not being asked for one');
	like($out.$err, qr/opened with GITHUB_AUTH_TOKEN/, 'and it says whose it used');

	$h     = $named->();
	$asked = gh_cli($h, 'the-token-gh-holds');
	($out, $err, $exit) = commit($h, {no_token => 1}, '-m', $SUMMARY, '-y');
	is($exit, 0, 'with none in the shell and a gh that is logged in, it exits 0') or diag("$out\n$err");
	is($by->($h), 'the-token-gh-holds', 'and the pull request is opened by the token gh holds');
	is(scalar(@{$asked->()}), 1, 'gh being asked once');
	like($asked->()[0] // '', qr/\Aauth token --hostname \S+\z/, 'for the token of the repository\'s host');
	like($out.$err, qr/opened with the token gh holds for \S+/, 'and it says whose it used');
	unlike($out.$err, qr/the-token-gh-holds/, 'without printing it');

	$h     = $named->();
	$asked = gh_cli($h, undef);
	my $was = tip_of($h, $h->control);
	($out, $err, $exit) = commit($h, {no_token => 1}, '-m', $SUMMARY, '-y');
	isnt($exit, 0, 'with neither, it refuses, though the pipeline has a token in the store');
	is($by->($h), '', 'no pull request being opened, by the pipeline\'s token or any other');
	like($out.$err, qr/GITHUB_AUTH_TOKEN/, 'it names the variable it wants');
	like($out.$err, qr/gh auth login/, 'and the other way to give it one');
	like(unfolded($out, $err), qr/gh holds no token for \S+/, 'saying the gh it found is not logged in');
	unlike($out.$err, qr/install/, 'and not to install what is already there');
	unlike($out.$err, qr/api_token|\Q$stored\E/, 'and says nothing of the pipeline\'s');
	is(tip_of($h, $h->control), $was, 'having committed nothing');
	is(remote_sha($h, $BRANCH), undef, 'and pushed nothing');
	is_deeply([grep {m{/gh\b}} @{vault_read_log($h)}], [],
		'and the pipeline\'s token was not read from the store');

	($h)   = edited();
	$asked = gh_cli($h, undef);
	($out, $err, $exit) = commit($h, {no_token => 1}, '-n', '-m', $SUMMARY);
	is($exit, 0, 'a dry run with neither still exits 0') or diag("$out\n$err");
	like($out.$err, qr/a real run would refuse/, 'and says a real run would refuse');
	like($out.$err, qr/gh auth login/, 'saying how to give it a token');
};

# A token gh hands over is used as it is given, and GitHub may not take it.
# The repository is asked about before anything is written, and what is
# refused there is said of the token that was used, not of a variable the
# operator never set.
subtest 'a token GitHub will not take is refused, naming whose it was' => sub {
	for my $case (
		{name    => 'a token GitHub does not accept',
		 answers => {unauthorized => 1},
		 says    => qr/answered 401 when asked about the repository/,
		 advice  => qr/Check that the token gh holds for \S+ is valid for that host/},
		{name    => 'a token that cannot see the repository',
		 answers => {missing => 1},
		 says    => qr/does not exist, or this token cannot see it/,
		 advice  => qr/that the token gh holds for \S+ can read the repository/},
		{name    => 'a token that cannot push',
		 answers => {push => 0},
		 says    => qr/can read \S+ but cannot push to it/,
		 advice  => qr/Give the token gh holds for \S+ write access to the repository/},
	) {
		my ($h) = edited();
		gh_cli($h, 'the-token-gh-holds');
		gh_repository($h->gh, %{$case->{answers}});
		my $was = tip_of($h, $h->control);

		my ($out, $err, $exit) = commit($h, {no_token => 1}, '-m', $SUMMARY, '-y');
		my $said = unfolded($out, $err);
		is($exit, 78, "$case->{name}: it refuses, at the configuration's exit code") or diag($said);
		like($said, $case->{says}, "$case->{name}: saying what GitHub answered");
		like($said, $case->{advice}, "$case->{name}: of the token gh gave");
		unlike($said, qr/GITHUB_AUTH_TOKEN/, "$case->{name}: and not of a variable that was never set");
		unlike($said, qr/the-token-gh-holds/, "$case->{name}: without printing the token");
		is(tip_of($h, $h->control), $was, "$case->{name}: having committed nothing");
		is(remote_sha($h, $BRANCH), undef, "$case->{name}: and pushed nothing");
	}

	my ($h) = edited();
	gh_cli($h, 'the-token-gh-holds');
	gh_repository($h->gh, unauthorized => 1);
	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	my $said = unfolded($out, $err);
	is($exit, 78, 'with the shell\'s token refused, it refuses the same way') or diag($said);
	like($said, qr/Check that GITHUB_AUTH_TOKEN is valid for that host/, 'and names the variable, which is what was used');
	unlike($said, qr/gh holds/, 'saying nothing of gh, which was not asked');
};

subtest 'it refuses, having written nothing, where the change could not be reviewed' => sub {
	my $untouched = sub {
		my ($h, $was, $what) = @_;
		is(tip_of($h, $h->control), $was, "$what: nothing is committed");
		is_deeply([@{branches_on_r($h)}], [grep {!m{^control-pr/}} @{branches_on_r($h)}], "$what: nothing is pushed");
		is(scalar(pulls($h)), 0, "$what: no pull request is opened");
	};

	# Local control lacks what the remote's holds.
	my ($h) = edited();
	publish_from_b($h, branch => $h->control, message => 'Land something else',
		files => {'elsewhere.yml' => "---\nelse: true\n"});
	my $was = tip_of($h, $h->control);
	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	isnt($exit, 0, 'behind the remote, it refuses');
	like($out.$err, qr/git pull/, 'and says to pull');
	$untouched->($h, $was, 'behind the remote');

	# The working tree's configuration fails the checks.
	($h) = edited();
	set_repo_config($h, 'pipeline.no_such_key' => 'true', commit => 0);
	$was = tip_of($h, $h->control);
	($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	isnt($exit, 0, 'with a configuration that fails the checks, it refuses');
	like($out.$err, qr/no_such_key/, 'and names what failed');
	$untouched->($h, $was, 'a failing configuration');

	# Nothing to send.
	$h = make_harness(envs => ['qa', 'prod'], github => 1);
	$was = tip_of($h, $h->control);
	($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	isnt($exit, 0, 'with nothing changed, it refuses');
	like($out.$err, qr/nothing to send/i, 'and says there is nothing to send');
	$untouched->($h, $was, 'nothing changed');
};

subtest 'run again while its pull request is open, it refuses (D216)' => sub {
	my ($h, $gh) = edited();
	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	is($exit, 0, 'the first run exits 0') or diag("$out\n$err");
	my ($pr) = pulls($h);
	my $tip  = tip_of($h, $h->control);

	write_env_file($h, 'prod', params => {instances => 5}, commit => 0);
	($out, $err, $exit) = commit($h, '-m', 'Raise prod as well', '-y');
	isnt($exit, 0, 'the second refuses');
	like($out.$err, qr{\Q$pr->{html_url}\E}, 'naming the pull request that is open');
	like($out.$err, qr/merge/i, 'and saying to merge it and pull first');
	is(tip_of($h, $h->control), $tip, 'having committed nothing');
	is(scalar(pulls($h)), 1, 'and opened no second pull request');
	is(remote_sha($h, 'control-pr/raise-prod-as-well'), undef, 'nor pushed a second branch');
};

subtest '--dry-run says what it would do and writes nothing' => sub {
	my ($h, $gh) = edited();
	my $was = tip_of($h, $h->control);

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-commit', '-m', $SUMMARY, '--dry-run');
	is($exit, 0, 'it exits 0') or diag("$out\n$err");
	like($out.$err, qr/qa\.yml/, 'it lists the file');
	like($out.$err, qr/\Q$SUMMARY\E/, 'the commit message');
	like($out.$err, qr/\Q$BRANCH\E/, 'the branch it would push');
	is(tip_of($h, $h->control), $was, 'and commits nothing');
	is(remote_sha($h, $BRANCH), undef, 'pushes nothing');
	is(scalar(creates($gh)), 0, 'and opens nothing');
};

subtest 'from a feature branch cut from control, that branch is what it sends' => sub {
	my $h = make_harness(envs => ['qa', 'prod'], github => 1);
	run({dir => $h->{a}}, 'git', 'checkout', '-q', '-b', 'more-instances');
	write_env_file($h, 'qa', params => {instances => 3}, commit => 0);
	my $control = tip_of($h, $h->control);

	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	is($exit, 0, 'it exits 0') or diag("$out\n$err");
	is(tip_of($h, $h->control), $control, 'local control is left where it was');
	is(remote_sha($h, $BRANCH), tip_of($h, 'more-instances'), 'and the feature branch is pushed to the pull request branch');
	is((pulls($h))[0]{base}{ref}, $h->control, 'for a pull request against control');
};

done_testing;
