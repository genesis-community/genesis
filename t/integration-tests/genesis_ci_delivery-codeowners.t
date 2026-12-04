#!/usr/bin/env perl
# Proves D217 and D218: a deployment branch that requires a pull request
# carries the repository's CODEOWNERS file, which GitHub reads from a pull
# request's base branch, and the apply requires a code owner's review where
# control holds one.  Each row reads the branch on the remote, or the rules
# that went over the wire, and never what a command said it did.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

my $OWNERS = "* \@example/platform\n";
my $AT     = '.github/CODEOWNERS';

# The owners named on control, and published.
sub name_owners {
	my ($h, %files) = @_;
	%files = ($AT => $OWNERS) unless %files;
	commit_on_control($h, files => \%files, message => 'Name the code owners', push => 1);
	$h->refresh('a');
	return $h;
}

# Something for an environment to be delivered.
sub make_due {
	my ($h, @envs) = @_;
	$h->write_env_file($_, params => {instances => 2}) for @envs;
	$h->push_from('a', $h->control);
	$h->refresh('a');
	return $h;
}

sub holds { blob_at($_[0]->r, $_[1], $_[2] // $AT) }

# The pull_request rule the run sent for one branch, or nothing.
sub review_rule {
	my ($gh, $branch) = @_;
	for my $call (reverse gh_calls($gh)) {
		next unless defined $call->{url} && $call->{url} =~ m{/rulesets} && defined $call->{body};
		my $body = eval {load_json($call->{body})} or next;
		next unless grep {$_ eq "refs/heads/$branch"} @{($body->{conditions}{ref_name}{include}) || []};
		my ($rule) = grep {($_->{type} // '') eq 'pull_request'} @{$body->{rules} || []};
		return $rule;
	}
	return undef;
}

subtest 'a gated environment\'s delivery carries the file, and the file alone delivers nothing' => sub {
	my $h    = ready(kit => 'omega-v2.7.0', envs => ['qa', 'prod']);
	my $pr   = $h->pr_branch('prod');
	my $prod = remote_sha($h, $h->slug('prod'));

	name_owners($h);
	my ($out, $err, $exit) = run_genesis($h, 'propagate', '-y');
	is($exit, 0, 'a run over the file alone exits 0') or diag("$out\n$err");
	is(remote_sha($h, $pr), undef, 'and opens no pull request branch for it');
	is(remote_sha($h, $h->slug('prod')), $prod, 'nor moves the deployment branch');
	is(scalar(@{$h->_gh_read->{prs} || []}), 0, 'nor opens a pull request');

	make_due($h, 'prod');
	($out, $err, $exit) = run_genesis($h, 'propagate', '-y');
	is($exit, 0, 'the next delivery exits 0') or diag("$out\n$err");
	is(holds($h, $pr), $OWNERS,
		'and its pull request branch holds the file, at the path it has on control (D217)');
};

subtest 'an environment that takes direct pushes does not get it' => sub {
	my $h = make_harness(envs => ['lab'], mode => 'direct', kit => 'omega-v2.7.0');
	fixture_vault($h);
	ready_envs($h);

	name_owners($h);
	make_due($h, 'lab');
	my ($out, $err, $exit) = run_genesis($h, {answers => ['y']}, 'propagate');
	is($exit, 0, 'the delivery exits 0') or diag("$out\n$err");
	isnt(holds($h, 'lab/bosh', 'lab.yml'), undef, 'the branch holds what was delivered');
	is(holds($h, 'lab/bosh'), undef, 'and not the file');
};

subtest 'the file is looked for where GitHub looks, in its order' => sub {
	my $h  = ready(kit => 'omega-v2.7.0', envs => ['prod']);
	my $pr = $h->pr_branch('prod');

	name_owners($h, 'CODEOWNERS' => $OWNERS, 'docs/CODEOWNERS' => "* \@example/docs\n");
	make_due($h, 'prod');
	my ($out, $err, $exit) = run_genesis($h, 'propagate', '-y');
	is($exit, 0, 'the delivery exits 0') or diag("$out\n$err");
	is(holds($h, $pr, 'CODEOWNERS'), $OWNERS, 'the one at the root is delivered');
	is(holds($h, $pr, 'docs/CODEOWNERS'), undef, 'and the one under docs/, which GitHub would not read, is not');
};

# The file belongs to the repository and not to a deployment root, so under a
# root that is a subdirectory it sits outside everything else the branch
# carries, and keeps the path GitHub reads it at.
subtest 'under a deployment root that is a subdirectory, it is still delivered from the top' => sub {
	my $h  = ready(kit => 'omega-v2.7.0', envs => ['prod'], root => 'bosh');
	my $pr = $h->pr_branch('prod');

	name_owners($h);
	make_due($h, 'prod');
	my ($out, $err, $exit) = run_genesis($h, {dir => 'bosh'}, 'propagate', '-y');
	is($exit, 0, 'the delivery exits 0') or diag("$out\n$err");
	isnt(holds($h, $pr, 'bosh/prod.yml'), undef, 'the branch holds the environment under its root');
	is(holds($h, $pr), $OWNERS, 'and the file at the top of the repository, where GitHub reads it');
	is(holds($h, $pr, "bosh/$AT"), undef, 'and not under the root');
};

subtest 'the apply starts a new gated branch with the file, and requires its owners\' review' => sub {
	my $h  = make_harness(envs => ['qa', 'prod'], github => 1);
	my $gh = $h->gh;
	write_env_file($h, 'prod', pipeline => {require_pr => 'true'});
	set_repo_config($h, 'pipeline.source_control.control_requires_pr' => 'true');
	name_owners($h);

	# The preview says both before either is done.
	my ($out, $err, $exit) = run_genesis($h, 'pipeline-apply', '--dry-run');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the preview exits 0') or diag($said);
	like($said, qr{would create prod/bosh, starting with \Q$AT\E},
		'the preview says the gated branch would start with the file');
	unlike($said, qr{would create qa/bosh, starting with},
		'and says no such thing of the direct one');
	like($said, qr{\Q$AT\E.*code owner's review is required on every branch that requires a pull request}s,
		'and that a code owner\'s review would be required');

	($out, $err, $exit) = run_genesis($h, 'pipeline-apply');
	is($exit, 0, 'the apply exits 0') or diag("$out\n$err");
	like(unfolded($out, $err), qr{created prod/bosh, starting with \Q$AT\E},
		'the apply says the gated branch starts with the file');

	is(holds($h, 'prod/bosh'), $OWNERS, 'the gated branch\'s first commit holds the file (D217)');
	is(holds($h, 'qa/bosh'), undef, 'and the direct one\'s does not');

	my $rule = review_rule($gh, 'prod/bosh');
	ok($rule && $rule->{parameters}{require_code_owner_review},
		'the gated branch\'s ruleset requires a code owner\'s review (D218)');
	$rule = review_rule($gh, $h->control);
	ok($rule && $rule->{parameters}{require_code_owner_review},
		'and so does control\'s, where control requires a pull request');
	is(review_rule($gh, 'qa/bosh'), undef, 'the direct branch has no pull request rule at all');
};

# The line a run writes for Slack about each pull request it opened.  GitHub
# reads the owners from the branch the pull request is against, so the notice
# speaks of them only once that branch holds the file.
subtest 'the pull request notice says when a code owner must review' => sub {
	my $h    = ready(kit => 'omega-v2.7.0', envs => ['prod']);
	my $gh   = $h->gh;
	my $file = "$h->{tmp}/summary/summary.txt";
	my $line = sub { (grep {length} split /\n/, (slurp($file) // ''))[0] // '' };

	name_owners($h);
	make_due($h, 'prod');
	my ($out, $err, $exit) = run_genesis($h, 'propagate', '-y', '--summary-file', $file);
	is($exit, 0, 'the first delivery exits 0') or diag(unfolded($out, $err));
	like($line->(), qr/^prod: opened <\S+\|#\d+>, 1 commit$/,
		'the delivery that brings the file to the branch says nothing of its owners');

	# Merged by rebase: the deployment branch takes the pull request branch's commits.
	my ($number) = $line->() =~ /\|#(\d+)>/;
	run({dir => $h->{a}, onfailure => 'Failed to merge the pull request branch'},
		'git', 'push', '-q', 'origin',
		'refs/remotes/origin/'.$h->pr_branch('prod').':refs/heads/'.$h->slug('prod'));
	gh_merge_pr($gh, $number);
	$h->refresh('a');
	is(holds($h, $h->slug('prod')), $OWNERS, 'merged, the deployment branch holds the file');

	$h->write_env_file('prod', params => {instances => 3});
	$h->push_from('a', $h->control);
	$h->refresh('a');
	($out, $err, $exit) = run_genesis($h, 'propagate', '-y', '--summary-file', $file);
	is($exit, 0, 'the next delivery exits 0') or diag(unfolded($out, $err));
	like($line->(), qr/^prod: opened <\S+\|#\d+>, 1 commit, needs a code owner's review$/,
		'and its notice says a code owner must review');
};

subtest 'with no file on control, nothing changes' => sub {
	my $h  = make_harness(envs => ['qa', 'prod'], github => 1);
	my $gh = $h->gh;
	write_env_file($h, 'prod', pipeline => {require_pr => 'true'});
	push_from($h, 'a', $h->control);

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-apply');
	is($exit, 0, 'the apply exits 0') or diag("$out\n$err");
	is_deeply([sort keys %{files_at($h, 'prod/bosh')}], ['init'], 'the gated branch starts with its init file alone');
	my $rule = review_rule($gh, 'prod/bosh');
	ok($rule && !$rule->{parameters}{require_code_owner_review},
		'and its ruleset asks for no code owner\'s review');
};

done_testing;
