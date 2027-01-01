#!/usr/bin/env perl
# The session's verbs are the only branch changers left, so
# track_branch and Service::Git's own restore_branch have no callers, DESTROY
# restores nothing, and checkout is reached through the session alone.  The
# session's own restore_branch is a verb of the session and is allowed.  The
# three writers that force a ref, delete one, or discard a tree refuse at
# SOFTWARE outside a session verb or a begun, unfinished session, and are
# called only where they are admitted.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;
use File::Find;
use Genesis;
use_ok 'Service::Git';

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

# The sources under lib/ and bin/, read once, with the session itself set
# aside: it is the one file allowed to call these.
sub sources {
	my @files;
	find(sub {push @files, $File::Find::name if /\.(pm|pod)$/}, 'lib');
	push @files, 'bin/genesis';
	return sort grep {$_ ne 'lib/Service/Git/Session.pm'
		&& $_ ne 'lib/Service/Git/Session.pod'
		&& $_ ne 'lib/Service/Git.pm'
		&& $_ ne 'lib/Service/Git.pod'} @files;
}

subtest 'track_branch is gone and nothing asks for it' => sub {
	plan tests => 3;

	my $git_pm = get_file('lib/Service/Git.pm');
	unlike($git_pm, qr/_track_branch/, 'the tracking field is gone');
	unlike($git_pm, qr/_original_branch/,
		'and so is the field one caller stamped for everybody');

	my @callers = grep {get_file($_) =~ /track_branch/} sources();
	is_deeply(\@callers, [], 'and nothing under lib/ or bin/ asks for it');
};

subtest 'the two subs the session replaces are gone' => sub {
	plan tests => 4;

	my $git_pm = get_file('lib/Service/Git.pm');
	unlike($git_pm, qr/sub restore_branch/, 'restore_branch is removed');

	# The session gained a verb of this name, and it is not the method this
	# row is about.  Service::Git's own put a branch back at its tracking
	# ref with no session to promise anything, where the session's puts a
	# branch back where this run found it and takes off one the run cut
	# itself.  So what is still forbidden is a call on a git handle, and a
	# call on a session is read as the verb rather than as a leftover.
	my @callers = grep {
		grep {!/session/i} (get_file($_) =~ /(\$\w+)->restore_branch/g)
	} sources();
	is_deeply(\@callers, [], 'and it has no callers left');

	# Discarding a working tree is what abort does now, and it does more
	# than this method could: it names the files first, it reaches the
	# index as well as the tree, and it puts back every branch the session
	# moved.  Leaving the method behind would leave a second way to throw
	# work away that no session verb opens the door for.
	unlike($git_pm, qr/sub reset_working_tree/, 'reset_working_tree is removed');

	my @resetters = grep {get_file($_) =~ /reset_working_tree/} sources();
	is_deeply(\@resetters, [], 'and nothing under lib/ or bin/ names it');
};

subtest 'DESTROY no longer restores a branch' => sub {
	plan tests => 3;

	my $git_pm = get_file('lib/Service/Git.pm');
	my ($destroy) = $git_pm =~ /sub DESTROY \{(.*?)\n\}/s;
	ok($destroy, 'DESTROY is still there for the flyweight');
	unlike($destroy, qr/checkout/, 'and checks nothing out');
	unlike($destroy, qr/passfail/,
		'so there is no silent restore left to swallow anything');
};

subtest 'a branch change outside a session dies naming the session' => sub {
	plan tests => 4;

	my $h   = make_harness(envs => ['qa'], vault => 0);
	init_branch($h, 'qa');
	my $git = $h->git('a');

	my $err = exception(sub { $git->checkout($h->slug('qa')) });
	like($err, qr/session/i, 'a bare checkout names the session');
	is($git->current_branch, $h->control, 'and nothing switched');

	my $detached = exception(sub { $git->checkout_detached($git->sha('HEAD')) });
	like($detached, qr/session/i, 'and so does a bare detached checkout');

	my $session = $git->session(control => $h->control, remote => 'origin');
	$session->begin;
	ok(eval { $session->switch($h->slug('qa')); 1 },
		'while the session reaches the same checkout');
	$session->finish;
};

subtest 'nothing outside the session checks a branch out' => sub {
	plan tests => 2;

	# Every call site that used to switch now goes through the session,
	# which is what makes the guard above something other than decoration.
	my @callers = grep {get_file($_) =~ /->checkout\(/} sources();
	is_deeply(\@callers, [],
		'no caller under lib/ or bin/ reaches the checkout directly');

	# The allowance is empty, and the method that held it open has been
	# retired along with it.  Three sites once stayed on the branch they
	# moved to, and every one of them has gone.  The deploy's own switch
	# went when it declared a branch class and began switching inside the
	# session the gate opens, the one before that was the deploy's --pull,
	# which went with the flag, and the last was the post-deploy hand-off,
	# which moved onto control so that the child it spawned would find it
	# there.  The hand-off now runs after the deploy's session has finished
	# and the child takes the switch lock and moves the tree itself, so
	# there is nothing left for a one-way checkout to mean.
	#
	# The row therefore guards two things at once, a call coming back and
	# the method coming back to be called.  The count is pinned per file and
	# not just the set of files, because a second one-way checkout added
	# inside a file that already held one would otherwise join the allowance
	# without turning anything red.
	my %allowed;
	for my $file (sources()) {
		my $calls = () = get_file($file) =~ /->checkout_one_way\(/g;
		$allowed{$file} = $calls if $calls;
	}
	is_deeply(\%allowed, {},
		'and the one-way allowance has no member left in the tree');
};

# The three writers that force a ref, delete one, or discard a tree are behind
# the session's door too.  Each is asked with its
# refusal captured, because inside an eval bail dies with a wrapped sentence
# and the exit code it named is only in the arguments it was handed.
sub writer_refusals {
	my ($git, $branch, $target) = @_;
	my %raised;
	no warnings qw/once redefine/;
	local *Service::Git::bail = sub {
		my $how = ref $_[0] eq 'HASH' ? shift : {};
		my ($format, @args) = @_;
		die {code => $how->{exitcode}, said => sprintf($format, @args)};
	};
	for my $call (
		[reset_hard     => sub {$git->reset_hard('HEAD')}],
		[set_branch_ref => sub {$git->set_branch_ref($branch, $target)}],
		[delete_branch  => sub {$git->delete_branch($branch)}],
	) {
		my ($name, $code) = @$call;
		$raised{$name} = eval {$code->(); 1} ? undef : $@;
	}
	return \%raised;
}

subtest 'the three writers refuse outside a session' => sub {
	plan tests => 11;

	my $h   = make_harness(envs => ['qa'], vault => 0);
	init_branch($h, 'qa');
	my $git = $h->git('a');
	my $qa  = $h->slug('qa');
	my $was = $git->sha($qa);
	my $to  = $git->sha("$qa~1") // $git->sha($h->control);

	my $raised = writer_refusals($git, $qa, $to);
	for my $name (qw/reset_hard set_branch_ref delete_branch/) {
		my $r = $raised->{$name};
		is((ref $r eq 'HASH' ? $r->{code} : undef), Genesis::Exit::SOFTWARE,
			"$name refuses at SOFTWARE") or diag(explain $r);
		like((ref $r eq 'HASH' ? $r->{said} : "$r"), qr/session/i,
			'naming the session');
	}
	is($git->sha($qa), $was, 'and the branch was neither moved nor deleted');
	ok($git->is_clean, 'and the tree was not touched');

	# A session that has finished has closed its door, so a call after it
	# meets the same refusal as a call with no session at all.
	my $session = $git->session(control => $h->control, remote => 'origin');
	$session->begin;
	$session->finish;
	my $after = writer_refusals($git, $qa, $to);
	is(scalar(grep {ref $after->{$_} eq 'HASH'
			&& ($after->{$_}{code} // 0) == Genesis::Exit::SOFTWARE}
		qw/reset_hard set_branch_ref delete_branch/), 3,
		'a finished session opens the door for none of them');
	is($git->sha($qa), $was, 'and still nothing moved');
	ok($git->branch_exists($qa), 'and nothing was deleted');
};

subtest 'inside a begun session the writers go through' => sub {
	plan tests => 4;

	my $h   = make_harness(envs => ['qa'], vault => 0);
	init_branch($h, 'qa');
	my $git = $h->git('a');
	my $qa  = $h->slug('qa');
	my $was = $git->sha($qa);

	my $session = $git->session(control => $h->control, remote => 'origin');
	$session->begin;
	ok(eval {$git->set_branch_ref($qa, $git->sha($h->control)); 1},
		'set_branch_ref goes through inside the session') or diag($@);
	ok(eval {$git->reset_hard('HEAD'); 1},
		'and so does reset_hard') or diag($@);
	$session->finish;

	# The session's own reset after it has finished is the publish's, for a
	# branch the remote refused, and it goes through the session's verb.
	ok(eval {$session->reset_branch($qa); 1},
		'the session resets a branch after it has finished, through its own verb')
		or diag($@);
	is($git->sha($qa), $was, 'putting the branch back where the remote has it');
};

subtest 'the writers are called only where they are admitted' => sub {
	plan tests => 2;

	# The session's own files are set aside by sources(), and the three
	# callers admitted inside an open session are pinned by file and count,
	# so a new caller, or a second call inside an admitted file, turns this
	# red rather than joining the allowance unseen.
	my %calls;
	for my $file (sources()) {
		my $text = get_file($file);
		for my $writer (qw/reset_hard set_branch_ref delete_branch/) {
			my $n = () = $text =~ /->\Q$writer\E\(/g;
			$calls{$file}{$writer} = $n if $n;
		}
	}
	is_deeply(\%calls, {
		'lib/Genesis/CI/PullRequest.pm' => {reset_hard => 3, delete_branch => 1},
		'lib/Genesis/CI/Preflight.pm'   => {set_branch_ref => 2},
		'lib/Genesis/Commands.pm'       => {set_branch_ref => 1},
	}, 'the pull request arm, the initial state and the branch gate, and no other')
		or diag(explain \%calls);

	my @detached = grep {get_file($_) =~ /->checkout_detached\(/} sources();
	is_deeply(\@detached, [],
		'and nothing outside the session stands on a commit directly');
};

subtest 'the propagate run drives a session end to end' => sub {
	plan tests => 5;

	# The branch is cut by the deployment slug, because that is what
	# propagation looks for, and the kit is a real one because the run loads
	# every environment in scope before it computes a single diff.  The
	# branch is cut here rather than by the run: propagate creates no
	# branch, and an environment that has none is reported as awaiting
	# genesis pipeline-apply and delivered nothing.
	my $h  = make_harness(envs => ['qa'], kit => 'omega-v2.7.0');
	# A pipeline never applied refuses the run, so this one stands applied.
	fixture_applied($h, control => $h->git('a')->sha($h->control));
	my $qa = $h->slug('qa');
	Harness::Propagation::run(
		{dir => $h->a, onfailure => "Failed to cut the $qa branch"},
		'git', 'branch', $qa, $h->control);
	# Published, because a deployment branch this clone holds and the
	# remote has never had is one the pre-flight refuses before the walk
	# is reached, on the grounds that nothing but pipeline-apply cuts one.
	push_from($h, 'a', $qa);

	# The run sources whatever control's tip holds, so the change to
	# propagate is simply made and published there.  Naming a commit is not
	# open to a caller any more: --commit went with the cascade it fed,
	# because a caller-chosen source is the one thing that let the
	# pipeline's run and the operator's run differ.
	commit_on_control($h,
		files   => {'qa.yml' => slurp($h->a . '/qa.yml') . "\n# a change\n"},
		message => 'change qa',
		push    => 1,
	);

	# run_genesis asserts for itself that the run left the working state as
	# it found it, which is the fourth row of this plan.
	my ($out, $err, $exit) = run_genesis($h, 'propagate');

	is($exit, 0, 'the run delivered and came back');

	# Read on the branch that was written to rather than in the run's own
	# report, because a run that decided there was nothing to propagate
	# also exits nought, on control, with a clean tree, and would pass
	# every other row here having driven no session at all.
	my ($subject) = $h->git('a')->log_subjects($qa, limit => 1);
	like($subject, qr/\[pipeline\] control\@/,
		'and the target branch carries the commit it delivered');

	is($h->git('a')->current_branch, $h->control,
		'on the branch we started on');
	ok($h->git('a')->is_clean, 'with a clean tree');
};

sub exception {
	my ($code) = @_;
	local $ENV{GENESIS_IGNORE_EVAL} = '';
	eval { $code->(); 1 } and return '';
	return $@;
}

done_testing;

# vim: ts=2 sw=2 sts=2 noet
