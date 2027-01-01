#!/usr/bin/env perl
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use Test::Exception;
use Test::Deep;

use Genesis;
use_ok 'Service::Git';

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

sub make_git {
	my $root = workdir();
	mkdir_or_fail($root) unless -d $root;
	bless { root => $root, _branch_cache => {} }, 'Service::Git';
}

our @run_calls;
our @run_results;

sub install_run_stub {
	no warnings qw(redefine once);
	*Service::Git::run = sub {
		push @run_calls, [@_];
		my $r = shift @run_results;
		# A passfail caller is handed a verdict rather than output, so the
		# queue holds a plain 1 or 0 for those calls.  Answering them the
		# other way would hand back a three-element list, which is true
		# whatever it holds, and no row could then say that a ref is absent.
		return (($r // 1) ? 1 : 0)
			if ref($_[0]) eq 'HASH' && $_[0]{passfail};
		$r //= ['', 0, ''];
		return @$r;
	};
}

sub reset_stub { @run_calls = (); @run_results = (); }

# ======================================================================
# remote_branch_exists - check if a branch exists on the remote
# ======================================================================
#
# Uses `git ls-remote --heads <remote> refs/heads/<branch>` which returns
# one line per matching ref on stdout (or empty if not present).  Empty
# output AND rc=0 means the branch doesn't exist on the remote.
# Non-zero rc means the ls-remote call itself failed (auth, network,
# bad remote) and should bail.
#
# The query names the fully qualified ref, and the answer is filtered to
# the line whose ref is exactly that, because ls-remote matches the tail of
# a ref at slash boundaries and a bare name would be answered by a branch
# that merely ends with it.

subtest 'remote_branch_exists - true when ls-remote returns a matching ref' => sub {
	plan tests => 2;
	reset_stub();
	install_run_stub();
	push @run_results, [
		"abc1234567890\trefs/heads/pr/staging\n",
		0,
		''
	];

	my $git = make_git();
	ok $git->remote_branch_exists('pr/staging', 'origin'),
		'matching ref in ls-remote output => true';
	is $run_calls[0][5], 'refs/heads/pr/staging',
		'and the remote was asked for the fully qualified ref';
};

subtest 'remote_branch_exists - a ref that merely ends with the name is not it' => sub {
	plan tests => 1;
	reset_stub();
	install_run_stub();
	# What a remote carrying the pull request branch and no deployment
	# branch answers.  git matches a pattern against the tail of a ref at
	# slash boundaries, so this line comes back for a query the deployment
	# branch cannot answer.
	push @run_results, [
		"abc1234567890\trefs/heads/pr/qa/bosh\n",
		0,
		''
	];

	my $git = make_git();
	ok !$git->remote_branch_exists('qa/bosh', 'origin'),
		'pr/qa/bosh does not stand in for qa/bosh';
};

subtest 'remote_branch_exists - false when ls-remote returns empty' => sub {
	plan tests => 1;
	reset_stub();
	install_run_stub();
	push @run_results, ['', 0, ''];

	my $git = make_git();
	ok !$git->remote_branch_exists('pr/never-was', 'origin'),
		'empty ls-remote output => false';
};

# Which remote is the source-control block's answer, so a caller that
# names none is a defect rather than a remote to guess at.
subtest 'remote_branch_exists - a caller that names no remote is refused' => sub {
	plan tests => 2;
	reset_stub();
	install_run_stub();

	my $git = make_git();
	throws_ok {$git->remote_branch_exists('pr/staging')}
		qr/remote_branch_exists.*needs its remote by name/,
		'the query names the method that was not told its remote';
	is scalar @run_calls, 0, 'and git was never asked anything';
};

subtest 'remote_branch_exists - bails on ls-remote failure' => sub {
	plan tests => 1;
	reset_stub();
	install_run_stub();
	push @run_results, ['', 128, 'fatal: unable to access'];

	my $git = make_git();
	throws_ok {
		$git->remote_branch_exists('pr/staging', 'origin');
	} qr/ls-remote|remote/i,
		'ls-remote failure bails (auth/network surfaces vs "branch not found")';
};

# ======================================================================
# resolve_branch - how does this branch stand against the remote's?
# ======================================================================
#
# The query compares two refs that are already here, the local branch and
# its remote-tracking ref, and answers with a state, both counts, and the
# unverifiable flag.  It reads refs and nothing else.  The refresh is a step
# of its own, so an answer is about one moment and can be asked for twice.
#
# What this file proves is the shape of the git commands the query issues.
# Every row below has both refs in place, because that is the path a command
# shape can be read off.  The six states are
# driven through real repositories in t/unit-tests/service_git-divergence.t,
# which is also where the rows that need a ref to be missing live, since a
# ref that is missing is repository state and belongs in the harness.

subtest 'resolve_branch - two ref probes and one count, and nothing else' => sub {
	plan tests => 5;
	reset_stub(); install_run_stub();
	push @run_results, 1;                    # refs/heads/qa is here
	push @run_results, 1;                    # so is its tracking ref
	push @run_results, ["2\t1\n", 0, ''];    # and these are the counts

	my $git = make_git();
	cmp_deeply($git->resolve_branch('qa', remote => 'origin'),
		{state => 'diverged', ahead => 2, behind => 1, unverifiable => 0},
		'commits on both sides read diverged, carrying both counts');
	is scalar @run_calls, 3, 'three git commands answer the whole question';
	is $run_calls[0][2], 'show-ref', 'the local ref is asked for by name';
	is $run_calls[1][2], 'show-ref', 'and so is the tracking ref';
	is $run_calls[2][2], 'rev-list', 'and only then are the counts taken';
};

subtest 'resolve_branch - equal tips read in-sync' => sub {
	plan tests => 1;
	reset_stub(); install_run_stub();
	push @run_results, 1, 1, ["0\t0\n", 0, ''];

	my $git = make_git();
	# Two counts of zero are a state of their own rather than a fall-through,
	# so the row that reads them is worth having on its own.
	cmp_deeply($git->resolve_branch('qa', remote => 'origin'),
		{state => 'in-sync', ahead => 0, behind => 0, unverifiable => 0},
		'neither side holds anything the other lacks');
};

subtest 'resolve_branch - remote names the refs the branch is measured against' => sub {
	plan tests => 3;
	reset_stub(); install_run_stub();
	push @run_results, 1, 1, ["0\t3\n", 0, ''];

	my $git = make_git();
	cmp_deeply($git->resolve_branch('qa', remote => 'upstream'),
		{state => 'behind', ahead => 0, behind => 3, unverifiable => 0},
		'the named remote is the one the branch is measured against');
	is $run_calls[1][5], 'refs/remotes/upstream/qa',
		'its tracking ref is the one asked for';
	is $run_calls[2][5], 'refs/heads/qa...refs/remotes/upstream/qa',
		'and the one the counts are taken against';
};

subtest 'resolve_branch - a caller that names no remote is refused' => sub {
	plan tests => 2;
	reset_stub(); install_run_stub();

	my $git = make_git();
	throws_ok {$git->resolve_branch('qa')}
		qr/resolve_branch.*needs its remote by name/,
		'the query names the method that was not told its remote';
	is scalar @run_calls, 0, 'and git was never asked anything';
};

subtest 'resolve_branch - unverifiable rides on the answer' => sub {
	plan tests => 2;
	reset_stub(); install_run_stub();
	push @run_results, 1, 1, ["1\t0\n", 0, ''];

	my $git = make_git();
	# The flag is the caller's own admission that it did not refresh first,
	# so a report can say its counts rest on a tracking ref nobody moved.
	# It is not a state, and it changes neither the state nor either count.
	my $div = $git->resolve_branch('qa', remote => 'origin', unverifiable => 1);
	is $div->{state}, 'ahead', 'the state is still read and still reported';
	is $div->{unverifiable}, 1, 'and the flag comes back on the record';
};

done_testing;

# vim: ts=2 sw=2 sts=2 noet
