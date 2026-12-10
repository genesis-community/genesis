#!/usr/bin/env perl
# A delivery made through a pull request is one commit that carries several
# control commits.  Its subject is the marker, which names the newest, and its
# body lists them all, each as a short hash and a subject.  carried_commits
# reads that list back, so that whatever wants every commit a delivery
# carried, a deploy's reason among them, need not make do with the newest.
#
# The messages here are written out as aggregate_message writes them.  That
# the two agree is asserted where the writer runs for real, in
# t/integration-tests/genesis_ci_pullrequest-aggregate.t.
use strict;
use warnings;

use lib 't';
use lib 'lib';

use Test::More;

use_ok 'Genesis::CI::PullRequest';

my $read = sub { [Genesis::CI::PullRequest::carried_commits(@_)] };

subtest 'the commits an aggregate carries, in the order written' => sub {
	my $message = join("\n",
		'[pipeline] control@c3d4e5f -> prod',
		'',
		'Carries 2 control commits:',
		'',
		'a1b2c3d Raise the instance count',
		' prod.yml | 2 +-',
		' 1 file changed, 1 insertion(+), 1 deletion(-)',
		'',
		'c3d4e5f Rotate the uaa signing key',
		' kit-overrides.yml | 2 ++',
		' 1 file changed, 2 insertions(+)',
		'');
	is_deeply($read->($message), [
		{sha => 'a1b2c3d', subject => 'Raise the instance count'},
		{sha => 'c3d4e5f', subject => 'Rotate the uaa signing key'},
	], 'each entry\'s hash and subject, oldest first as written');

	(my $body = $message) =~ s/\A[^\n]*\n\n//;
	is_deeply($read->($body), $read->($message), 'the body alone reads the same');
};

subtest 'what stands around the list is not taken for an entry' => sub {
	my $message = join("\n",
		'[pipeline] control@c3d4e5f -> prod',
		'',
		'Carries 1 control commit:',
		'',
		'c3d4e5f Add a decade of facade fixes, see deadbeef for why',
		' prod.yml | 2 +-',
		'',
		'Gate: accede to the freeze. Holding 2 later commits for prod until this deploys.',
		'',
		'Supersedes #12, closed without merging: decided otherwise',
		'',
		'Changes requested on #12 by a-reviewer:',
		'> deadbeef0 is the commit I meant',
		'');
	is_deeply($read->($message), [
		{sha => 'c3d4e5f', subject => 'Add a decade of facade fixes, see deadbeef for why'},
	], 'one entry: stat lines, the gate, what it supersedes and a quoted review are passed over');
};

subtest 'a first delivery names its tip, and how many it squashed' => sub {
	my $message = join("\n",
		'[pipeline] control@c3d4e5f -> prod',
		'',
		'Squashes 412 control commits into the first delivery, ending at:',
		'',
		'c3d4e5f Rotate the uaa signing key',
		'');
	is_deeply($read->($message), [
		{sha => 'c3d4e5f', subject => 'Rotate the uaa signing key', squashed => 412},
	], 'the tip, marked with the count');
};

# That sentence counted the control commits since the environment's own file
# was added, which says nothing of what is delivered: the files that apply to
# the environment, as control holds them at the commit.  It says that now,
# and a branch delivered to before still carries the sentence above.
subtest 'a first delivery says what it is, and names the commit' => sub {
	my $message = join("\n",
		'[pipeline] control@c3d4e5f -> prod',
		'',
		'First delivery: the 7 files that apply to prod, as control holds them at:',
		'',
		'c3d4e5f Rotate the uaa signing key',
		'');
	is_deeply($read->($message), [
		{sha => 'c3d4e5f', subject => 'Rotate the uaa signing key', first => 1},
	], 'the commit, marked as the first delivery');
};

subtest 'a message that carries no list' => sub {
	is_deeply($read->('[pipeline] control@c3d4e5f -> prod'), [],
		'a delivery made directly, whose message is the marker alone');
	is_deeply($read->("Raise the instance count\n\na1b2c3d was the commit before it\n"), [],
		'a hand commit that happens to begin a line with a hash');
	is_deeply($read->(undef), [], 'and nothing at all');
};

done_testing;
