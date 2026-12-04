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

subtest 'the operator\'s token opens the pull request, and the pipeline\'s where there is none' => sub {
	my $stored = 'the-token-the-store-holds';
	my $named  = sub {
		my $h = ready(provider => 'concourse', kit => 'omega-v2.7.0',
			source_control => {api_token => 'gh:pipeline_admin'});
		$h->_write_record('concourse/main/bosh/gh', pipeline_admin => $stored);
		write_env_file($h, 'qa', params => {instances => 3}, commit => 0);
		return $h;
	};
	my $by = sub { my %seen = map {(($_->{token} // '(none)') => 1)} creates($_[0]->gh); join(',', sort keys %seen) };

	my $h = $named->();
	my ($out, $err, $exit) = commit($h, '-m', $SUMMARY, '-y');
	is($exit, 0, 'with both, it exits 0') or diag("$out\n$err");
	is($by->($h), $h->gh->{token}, 'and the pull request is opened by GITHUB_AUTH_TOKEN (D215)');

	$h = $named->();
	($out, $err, $exit) = commit($h, {no_token => 1}, '-m', $SUMMARY, '-y');
	is($exit, 0, 'with none in the shell, it exits 0') or diag("$out\n$err");
	is($by->($h), $stored, 'and the pull request is opened by the token the configuration names');

	($h) = edited();
	my $was = tip_of($h, $h->control);
	($out, $err, $exit) = commit($h, {no_token => 1}, '-m', $SUMMARY, '-y');
	isnt($exit, 0, 'with neither, it refuses');
	like($out.$err, qr/GITHUB_AUTH_TOKEN/, 'naming the token it wants');
	is(tip_of($h, $h->control), $was, 'having committed nothing');
	is(remote_sha($h, $BRANCH), undef, 'and pushed nothing');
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
