#!/usr/bin/env perl
use strict;
use warnings;

# The network claims lock around the deploy path's cloud config check: a dry
# run reads the claims without taking the lock, and warns rather than stops
# when someone else holds it; a real deploy takes the lock and stops when
# someone else holds it; a stale lock is cleared only with --yes or a
# confirmed answer at a terminal; and the release helper clears only a lock
# this process holds.

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use Test::Exception;
use Test::Output;

use Genesis;
use_ok 'Genesis::Commands::Env';
use Service::BOSH::Director;

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 999;

my @calls;   # what the helpers asked the director to do
my $status;  # what check_network_lock reports
my $held;    # whether this process holds the lock
my @writes;  # what was written to the director's vault

sub make_env {
	my (%overrides) = @_;
	@calls = ();
	@writes = ();
	$held = 0;
	my $vault = mock "Mock::NetworkLock::Vault" => {
		get_path_strict => sub { return {} },
		set_path        => sub { my ($self, @args) = @_; push @calls, 'set_path'; push @writes, [@args]; 1 },
	};
	my $director = mock "Mock::NetworkLock::Director" => {
		alias => 'parent',
		exodus_path       => 'secret/exodus/parent/bosh',
		network_lock_path => 'secret/exodus/parent/bosh/network-claim-lock',
		vault             => sub { $vault },
		check_network_lock => sub {
			push @calls, 'check';
			return {status => $status, description => 'about 11 minutes ago by ubuntu@bastion (env: ocf, pid: 229665)'};
		},
		acquire_network_lock => sub { push @calls, 'acquire'; $held = 1; 1 },
		clear_network_lock   => sub { push @calls, 'clear';   my $was = $held; $held = 0; $was },
		network_locked_by_me => sub { push @calls, 'mine';    $held },
		# The real ones, which work through the calls above
		ensure_network_lock_held => \&Service::BOSH::Director::ensure_network_lock_held,
		# The check for an older Genesis's lock is tested with the director
		_refuse_legacy_network_lock => sub { push @calls, 'legacy'; 1 },
		release_network_lock     => \&Service::BOSH::Director::release_network_lock,
		%overrides,
	};
	return mock "Mock::NetworkLock::Env" => {
		name   => 'test-env',
		bosh   => $director,
		notify => sub { 1 },
		get_call_path_with_env => sub { 'genesis test-env' },
	};
}

sub lock_for {
	my ($env, %opts) = @_;
	my ($result, $out, $err);
	($out, $err) = output_from { $result = Genesis::Commands::Env::_deploy_network_claims_lock($env, %opts) };
	return ($result, $out.$err);
}

subtest 'dry run with the lock available takes no lock' => sub {
	plan tests => 3;
	$status = 'unlocked';
	my ($result, $text) = lock_for(make_env(), dryrun => 1, yes => 0);
	is($result, 0, 'reports that no lock is held');
	is_deeply(\@calls, ['check'], 'the director is only asked about the lock');
	like($text, qr/without taking the lock/, 'says the dry run reads without the lock');
};

subtest 'dry run with a stale lock leaves it in place' => sub {
	plan tests => 4;
	$status = 'stale';
	my ($result, $text) = lock_for(make_env(), dryrun => 1, yes => 0);
	is($result, 0, 'reports that no lock is held');
	is_deeply(\@calls, ['check'], 'the stale lock is neither cleared nor replaced');
	like($text, qr/locked \(stale\)/, 'the stale lock is reported');
	unlike($text, qr/\[y\|n\]/, 'nothing is asked');
};

subtest 'dry run with a live lock warns and carries on' => sub {
	plan tests => 5;
	$status = 'locked';
	my ($result, $text) = lock_for(make_env(), dryrun => 1, yes => 0);
	is($result, 0, 'reports that no lock is held');
	is_deeply(\@calls, ['check'], 'the live lock is neither cleared nor replaced');
	like($text, qr/Another deploy holds the network claims lock/, 'says another deploy holds the lock');
	like($text, qr/can change those claims while this dry run is reading them/, 'says the claims may change under the dry run');
	unlike($text, qr/cannot proceed with deployment/, 'the dry run is not stopped');
};

subtest 'real deploy with a live lock stops' => sub {
	plan tests => 2;
	$status = 'locked';
	throws_ok { lock_for(make_env(), dryrun => 0, yes => 1) } qr/currently locked/, 'a live lock stops a real deploy';
	is_deeply(\@calls, ['check'], 'nothing else is done to the lock');
};

subtest 'real deploy with the lock available takes it' => sub {
	plan tests => 2;
	$status = 'unlocked';
	my ($result) = lock_for(make_env(), dryrun => 0, yes => 0);
	is($result, 1, 'reports that the lock is held');
	is_deeply(\@calls, ['check', 'acquire'], 'the lock is acquired');
};

subtest 'real deploy with --yes clears a stale lock without asking' => sub {
	plan tests => 3;
	$status = 'stale';
	my ($result, $text) = lock_for(make_env(), dryrun => 0, yes => 1);
	is($result, 1, 'reports that the lock is held');
	is_deeply(\@calls, ['check', 'clear', 'acquire'], 'the stale lock is cleared, then the lock is acquired');
	unlike($text, qr/\[y\|n\]/, 'nothing is asked');
};

subtest 'real deploy without --yes and without a terminal fails fast' => sub {
	plan tests => 2;
	no warnings 'redefine';
	local *Genesis::Commands::Env::in_controlling_terminal = sub { 0 };
	$status = 'stale';
	throws_ok { lock_for(make_env(), dryrun => 0, yes => 0) } qr/Rerun with --yes/, 'explains how to clear the stale lock';
	is_deeply(\@calls, ['check'], 'the stale lock is left alone');
};

subtest 'real deploy at a terminal asks before clearing a stale lock' => sub {
	plan tests => 4;
	no warnings 'redefine';
	local *Genesis::Commands::Env::in_controlling_terminal = sub { 1 };
	$status = 'stale';

	set_stdin("y\n");
	my ($result, $text) = lock_for(make_env(), dryrun => 0, yes => 0);
	reset_stdin();
	is($result, 1, 'reports that the lock is held after a yes');
	is_deeply(\@calls, ['check', 'clear', 'acquire'], 'a yes clears the stale lock and acquires');

	set_stdin("n\n");
	throws_ok { lock_for(make_env(), dryrun => 0, yes => 0) } qr/Aborted by user/, 'a no aborts';
	reset_stdin();
	is_deeply(\@calls, ['check'], 'a no leaves the stale lock alone');
};

subtest 'release clears only a lock this process holds' => sub {
	plan tests => 4;
	$status = 'unlocked';
	my $env = make_env();
	$held = 1;
	my $result;
	my $path = 'secret/exodus/parent/bosh/network-claim-lock';
	output_from { $result = Genesis::Commands::Env::_deploy_release_network_claims_lock($env) };
	is_deeply($result, {cleared => [$path], not_held => [], failed => []}, 'a held lock is reported as cleared');
	is_deeply(\@calls, ['mine', 'clear'], 'the lock is cleared after confirming it is ours');

	$env = make_env();
	output_from { $result = Genesis::Commands::Env::_deploy_release_network_claims_lock($env) };
	is_deeply($result, {cleared => [], not_held => [$path], failed => []}, 'a lock that is not ours is reported as not held');
	is_deeply(\@calls, ['mine'], 'the director is only asked whose lock it is');
};

subtest 'release reports a lock it could not read or clear' => sub {
	$status = 'unlocked';
	my $env = make_env(clear_network_lock => sub { push @calls, 'clear'; die "Could not write the lock: Vault is sealed\n" });
	$held = 1;
	my $result;
	output_from { $result = Genesis::Commands::Env::_deploy_release_network_claims_lock($env) };
	is_deeply($result, {cleared => [], not_held => [], failed => ['secret/exodus/parent/bosh/network-claim-lock']},
		'a release that failed is reported as failed, naming the lock');
};

# ---------------------------------------------------------------------------
# the deploy's hold on the lock
# ---------------------------------------------------------------------------

sub under_lock {
	my ($env, $code, %opts) = @_;
	my ($out, $err) = output_from {
		Genesis::Commands::Env::_deploy_under_network_claims_lock($env, $code, dryrun => 0, yes => 0, %opts)
	};
	return $out.$err;
}

subtest 'a lock written by an acquire that then fails is still released' => sub {
	$status = 'unlocked';
	my $env = make_env(acquire_network_lock => sub { push @calls, 'acquire'; $held = 1; die "Hung up\n" });
	my $ran = 0;
	throws_ok { under_lock($env, sub { $ran = 1 }) } qr/^Hung up\b/, 'the failure is passed on as it came';
	ok(!$ran, 'the work under the lock never ran');
	ok(grep({$_ eq 'clear'} @calls), 'the lock the acquire wrote is released') or diag explain \@calls;
	ok(!$held, 'so none of ours is left on the director');
};

subtest 'a signal that lands while the lock is being taken still releases it' => sub {
	$status = 'unlocked';
	for my $signal (qw/INT TERM HUP QUIT/) {
		my $env = make_env(acquire_network_lock => sub { push @calls, 'acquire'; $held = 1; kill $signal => $$; 1 });
		my $ran = 0;
		throws_ok { under_lock($env, sub { $ran = 1 }) } qr/^(?:Interrupted by user|Terminated|Hung up|Quit)\b/,
			"$signal stops the deploy";
		ok(!$ran, "$signal: the work under the lock never ran");
		ok(!$held, "$signal: and the lock is released");
	}
};

subtest 'a dry run takes no lock and so releases none' => sub {
	$status = 'unlocked';
	my $env = make_env();
	my $ran = 0;
	under_lock($env, sub { $ran = 1 }, dryrun => 1);
	ok($ran, 'the work runs');
	ok(!grep({$_ eq 'acquire' || $_ eq 'clear' || $_ eq 'mine'} @calls), 'with no lock taken, asked about, or released')
		or diag explain \@calls;
};

subtest 'a release that fails does not hide the error that stopped the deploy' => sub {
	$status = 'unlocked';
	my $env = make_env(clear_network_lock => sub { push @calls, 'clear'; die "Could not write the lock: Vault is sealed\n" });
	my $err;
	my ($out, $stderr) = output_from {
		eval {
			Genesis::Commands::Env::_deploy_under_network_claims_lock(
				$env, sub { die "the cloud config upload failed\n" }, dryrun => 0, yes => 0
			);
			1;
		} or $err = $@;
	};
	like($err // '', qr/^the cloud config upload failed\b/, 'the error that stopped the deploy is the one passed on');
	like($out.$stderr, qr/could not be released.*Vault is sealed/s, 'and the failed release is logged, with why');
	like($out.$stderr, qr/network-claim-lock/, 'naming where the lock is stored');
};

# deploy_after_lock - run the locked step, then the deploy that follows it
# in the deploy command, the way the command does: the deploy runs only when
# the locked step returned.
sub deploy_after_lock {
	my ($env, $code, %opts) = @_;
	my ($err, $deployed) = (undef, 0);
	my ($out, $stderr) = output_from {
		eval {
			Genesis::Commands::Env::_deploy_under_network_claims_lock(
				$env, $code, dryrun => 0, yes => 0, %opts
			);
			$deployed = 1; # where the command calls $env->deploy, which entombs
			1;
		} or $err = $@;
	};
	return ($err, $deployed, $out.$stderr);
}

subtest 'a release that fails after a successful locked step stops the deploy' => sub {
	$status = 'unlocked';
	my $env = make_env(release_network_lock => sub { push @calls, 'release'; return undef });
	my $ran = 0;
	my ($err, $deployed) = deploy_after_lock($env, sub { $ran = 1 },
		completed => 'the cloud config was uploaded');
	ok($ran, 'the locked step ran');
	ok(grep({$_ eq 'release'} @calls), 'the release was attempted') or diag explain \@calls;
	ok(!$deployed, 'the deploy does not go on to deploy and entomb');
	my $text = ($err // '') =~ s/\s+/ /gr;
	like($text, qr{secret/exodus/parent/bosh/network-claim-lock}, 'the error names the lock path');
	like($text, qr/may still be held/, 'and says the lock may still be held');
	# The message opens a sentence with it.  The lower-case words used to be
	# found in the stack trace Carp::Always put after a string die, where
	# they are the argument this row passed, and not in the message at all.
	like($text, qr/The cloud config was uploaded before the release failed/, 'and says what had already completed');
};

subtest 'a held signal outranks a release failure' => sub {
	$status = 'unlocked';
	for my $signal (qw/INT TERM HUP QUIT/) {
		my $env = make_env(release_network_lock => sub { push @calls, 'release'; kill $signal => $$; return undef });
		my ($err, $deployed) = deploy_after_lock($env, sub { 1 });
		like($err // '', qr/^(?:Interrupted by user|Terminated|Hung up|Quit)\b/,
			"$signal: the held signal is the error raised");
		unlike($err // '', qr/may still be held/, "$signal: not the release failure");
		ok(!$deployed, "$signal: and the deploy does not go on");
	}
};

subtest 'a release that finds the lock already gone lets the deploy continue' => sub {
	$status = 'unlocked';
	my $env = make_env(release_network_lock => sub { push @calls, 'release'; return 0 });
	my ($err, $deployed) = deploy_after_lock($env, sub { 1 });
	ok(!defined($err), 'nothing is raised') or diag $err;
	ok($deployed, 'and the deploy goes on');
	ok(grep({$_ eq 'release'} @calls), 'after the release was attempted');
};

# A signal that arrives once the work under the lock has ended, and before
# the release has finished, cannot be aimed at the gap between the two, so it
# is sent from inside the release itself: the handlers are the same ones the
# gap runs under, since they stay installed until the function returns.
subtest 'a signal that lands during the release is held back until the release has finished' => sub {
	$status = 'unlocked';
	for my $signal (qw/INT TERM HUP QUIT/) {
		my $finished = 0;
		my $env = make_env(clear_network_lock => sub {
			push @calls, 'clear';
			kill $signal => $$;
			# Work that follows the signal, as the vault calls in a real release do
			$held = 0;
			$finished = 1;
			return 1;
		});
		my $ran = 0;
		throws_ok { under_lock($env, sub { $ran = 1 }) } qr/^(?:Interrupted by user|Terminated|Hung up|Quit)\b/,
			"$signal: the deploy still stops with the signal once the release is done";
		ok($ran, "$signal: the work under the lock ran");
		ok($finished, "$signal: the release ran to its end");
		ok(!$held, "$signal: and the lock is not left on the director");
	}
};

subtest 'a signal that lands during the release does not replace the error that stopped the deploy' => sub {
	$status = 'unlocked';
	my $finished = 0;
	my $env = make_env(clear_network_lock => sub {
		push @calls, 'clear';
		kill TERM => $$;
		$held = 0;
		$finished = 1;
		return 1;
	});
	my $err;
	output_from {
		eval { Genesis::Commands::Env::_deploy_under_network_claims_lock(
			$env, sub { $held = 1; die "the cloud config upload failed\n" }, dryrun => 0, yes => 0
		); 1 } or $err = $@;
	};
	like($err // '', qr/^the cloud config upload failed\b/, 'the error that stopped the deploy is the one passed on');
	ok($finished, 'the release ran to its end');
	ok(!$held, 'and the lock is not left on the director');
};

# A terminal sends Ctrl-C (INT) or Ctrl-\\ (QUIT) to every process in the
# foreground group, and a release runs safe as a child in that group, so the
# signal reaches the child as well as Genesis.  The tests above send to this
# process alone, which cannot show that.  Here a forked helper sends to the
# whole group while the release's own child process is running, as a terminal
# does, and the child has to survive it for the release to read the lock and
# clear it.
subtest 'a terminal signal during the release does not kill the release\'s own child processes' => sub {
	$status = 'unlocked';
	# This process leads a group of its own, so the signal below reaches it
	# and what it forks, and not prove or the shell that started the tests.
	setpgrp(0, 0) or plan skip_all => "cannot make a process group: $!";
	for my $signal (qw/INT QUIT HUP TERM/) {
		my $child_ok;
		my $cleared = 0;
		my $env = make_env(
			network_locked_by_me => sub {
				push @calls, 'mine';
				# A real child, as the vault calls are, in this group, running
				# while the helper signals the group.
				my $helper = fork();
				die "fork failed: $!" unless defined $helper;
				if (!$helper) {
					select(undef, undef, undef, 0.3);
					kill $signal => -getpgrp();
					exit 0;
				}
				my $out = Genesis::run({stderr => 0}, 'sleep 1; echo survived');
				$child_ok = defined($out) && $out eq 'survived';
				waitpid($helper, 0);
				die "the vault call was killed by the signal\n" unless $child_ok;
				return $held;
			},
			clear_network_lock => sub { push @calls, 'clear'; $cleared = 1; $held = 0; 1 },
		);
		$held = 1;
		my $ran = 0;
		throws_ok { under_lock($env, sub { $ran = 1 }) }
			qr/^(?:Interrupted by user|Terminated|Hung up|Quit)\b/,
			"$signal: the signal is raised once the release has finished";
		ok($child_ok, "$signal: the release\'s child process survived it");
		ok($cleared && !$held, "$signal: and the lock was cleared");
	}
};

subtest 'a signal that follows one the work caught still stops the work' => sub {
	$status = 'unlocked';
	my $reached = 0;
	# The first signal is raised inside code that catches it
	my $env = make_env(acquire_network_lock => sub {
		push @calls, 'acquire'; $held = 1;
		eval { kill INT => $$; my $x = 0; $x++ for 1 .. 10; 1 };
		return 1;
	});
	throws_ok {
		under_lock($env, sub { kill TERM => $$; my $x = 0; $x++ for 1 .. 10; $reached = 1 })
	} qr/^Terminated\b/, 'the second signal is raised';
	ok(!$reached, 'and it stopped the work where it landed, instead of being held until the work ended');
	ok(!$held, 'and the lock is released');
};

subtest 'the signal handlers are put back when the deploy returns' => sub {
	$status = 'unlocked';
	my %before = map { $_ => $SIG{$_} } qw/INT TERM HUP QUIT/;
	my $env = make_env();
	under_lock($env, sub { 1 });
	is($SIG{$_}, $before{$_}, "\$SIG{$_} is as it was") for qw/INT TERM HUP QUIT/;
};

subtest 'the claims are written only after the older Genesis lock key was checked while this process holds its own lock' => sub {
	$status = 'locked';
	my $env = make_env();
	$held = 1;
	output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, {subnets => {}}) };
	my ($legacy, $write) = (0, 0);
	for my $i (0 .. $#calls) {
		$legacy = $i if $calls[$i] eq 'legacy' && !$legacy;
		$write  = $i if $calls[$i] eq 'set_path' && !$write;
	}
	ok($legacy && $write && $legacy < $write, 'the older key is checked before the claims are written')
		or diag explain \@calls;
};

subtest 'a deploy that lost its lock while it waited writes no claims' => sub {
	$status = 'locked';
	my $env = make_env();   # holds no lock: another process took it over
	throws_ok {
		output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, {subnets => {}}) }
	} qr/Cannot write the network claims.*parent.*no longer holds.*ubuntu\@bastion/s,
		'the write is refused, naming who holds the lock now';
	ok(!grep({$_ eq 'set_path'} @calls), 'and nothing is written') or diag explain \@calls;
	ok(!grep({$_ eq 'clear'} @calls), 'and the other process\'s lock is left alone');
};

subtest 'the release after the claims are written reports what it did' => sub {
	$status = 'locked';
	my $env = make_env();
	$held = 1;
	my ($out, $err) = output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, {subnets => {}}) };
	is(scalar(@writes), 1, 'the claims are written while the lock is held');
	like($out.$err, qr/\(lock removed\)/, 'and the release that removed the lock says so');

	$env = make_env(clear_network_lock => sub { push @calls, 'clear'; 0 });
	$held = 1;
	($out, $err) = output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, {subnets => {}}) };
	unlike($out.$err, qr/\(lock removed\)/, 'a release that removed nothing does not claim it did');
	like($out.$err, qr/lock was not removed/, 'and says the lock was not removed');
};

subtest 'the claims write says what changed, and says nothing when nothing did' => sub {
	$status = 'locked';
	my $map = {subnets => {'ocfp-2' => {claims => {cf => '10.0.0.1-10.0.0.4'}}}};
	my $env = make_env(); # the stored record is empty, so every claim is new
	$held = 1;
	my ($out, $err) = output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, $map) };
	like(($out.$err) =~ s/\s+/ /gr, qr/the network claims at secret\/exodus\/parent\/bosh\/network change: cf \(ocfp-2\): adds 10\.0\.0\.1-10\.0\.0\.4/,
		'a write that changes the record lists what it adds');

	my $same = mock "Mock::NetworkLock::SameVault" => {
		get_path_strict => sub { return $map },
		set_path        => sub { my ($self, @args) = @_; push @calls, 'set_path'; 1 },
	};
	$env = make_env(vault => sub { $same });
	$held = 1;
	($out, $err) = output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, $map) };
	unlike(($out.$err), qr/the network claims at|keep the same addresses/, 'a write that changes nothing prints no summary');
	ok(grep({$_ eq 'set_path'} @calls), 'and still writes the record');
};

# The claims are read after the cloud config is uploaded, so a read that
# fails there cannot say "nothing was done".  The vault's own
# refusal is raised by the code that words it, so the row reads what an
# operator gets.
sub unreadable_claims_env {
	my ($reason) = @_;
	my $refusing = mock "Mock::NetworkLock::RefusingVault" => {
		get_path_strict => sub {
			Service::Vault::bail_read_failure(
				'https://v:8200', 'secret/exodus/parent/bosh/network',
				$reason // '!! Vault is sealed', 'export secret/exodus/parent/bosh/network'
			);
		},
		set_path => sub { push @calls, 'set_path'; 1 },
	};
	my $env = make_env(vault => sub { $refusing });
	$held = 1;
	return $env;
}

subtest 'claims that cannot be read after the upload stop the deploy, which says what was done' => sub {
	plan tests => 9;
	require Service::Vault;
	local $SIG{__DIE__} = 'DEFAULT';
	# Narrow, so the reader's message is wrapped before the deploy's is
	local $ENV{GENESIS_OUTPUT_COLUMNS} = 80;
	$status = 'locked';
	my $env = unreadable_claims_env();
	throws_ok {
		output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, {subnets => {}}, uploaded => 'test-env.bosh') }
	} qr/Could\s+not\s+read\s+secret\/exodus\/parent\/bosh\/network\s+from\s+vault/, 'the deploy stops, naming the path';
	# The block an operator is shown, which the caught error makes on request
	my $raw = $@->rendered;
	my @starts = ($raw =~ /\n[ \t]*\n( *)\S/g);
	is_deeply([map {length} @starts], [(length($starts[0])) x @starts],
		'every paragraph after the first starts at the same indent') or diag $raw;
	my $said = $raw =~ s/\s+/ /gr;
	like($said, qr/Vault is sealed/, 'and what the vault answered');
	like($said, qr/[Cc]loud config test-env\.bosh was uploaded to the parent BOSH director/, 'it says the upload was made');
	like($said, qr/claims .*were not written/, 'that the claims were not written');
	like($said, qr/[Nn]othing was deployed/, 'and that nothing was deployed');
	like($said, qr/genesis test-env deploy/, 'and the command that finishes the step');
	is(scalar(() = $said =~ /\[FATAL\]/g), 1, 'under one [FATAL] prefix');
	ok(!grep({$_ eq 'set_path'} @calls), 'and nothing is written') or diag explain \@calls;
};

subtest 'claims that cannot be read when nothing was uploaded do not claim an upload' => sub {
	plan tests => 3;
	local $SIG{__DIE__} = 'DEFAULT';
	$status = 'locked';
	my $env = unreadable_claims_env();
	throws_ok {
		output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, {subnets => {}}) }
	} qr/claims\s.*were\s+not\s+written/s, 'the deploy stops, saying the claims were not written';
	my $said = $@ =~ s/\s+/ /gr;
	unlike($said, qr/[Cc]loud config \S+ was uploaded to/, 'without saying a cloud config was uploaded');
	like($said, qr/already up to date.*nothing was uploaded/, 'and says the director\'s cloud config was left as it was');
};

# The reason is an argument to the message that carries it, not part of its
# format, so a percent sign in it is the vault's and is shown once.
subtest 'a reason holding a percent sign is shown as the vault gave it' => sub {
	plan tests => 2;
	local $SIG{__DIE__} = 'DEFAULT';
	$status = 'locked';
	my $env = unreadable_claims_env('!! disk 100% full, Vault is sealed');
	throws_ok {
		output_from { Genesis::Commands::Env::_deploy_submit_network_claims($env, {subnets => {}}) }
	} qr/disk 100% full/, 'the claims stop shows the percent sign once';
	throws_ok {
		output_from { Genesis::Commands::Env::_deploy_stop_unread("[FATAL] Could not read a from vault at b: disk 100% full") }
	} qr/disk 100% full/, 'and so does the pre-flight stop';
};

# ---------------------------------------------------------------------------
# every acquire sits under the same signal coverage
# ---------------------------------------------------------------------------
# The deploy path holds the lock across an eval whose release runs on every
# exit, and the signals that would otherwise kill the process mid-hold are
# turned into errors so they unwind through that release.  The coverage is
# only as good as the next lock site that gets written, so this reads the
# tree rather than one function: a file that takes the lock and does not
# localize all four signals is the defect this catches.

# The deploy uploads the cloud config in two places: over one that is on the
# director and differs, and when the director has none.  Either follows the
# whole synthesis, and the first follows a prompt too, so each has to see
# that this deploy still holds the lock.
sub upload_env {
	my ($uploads, %overrides) = @_;
	return make_env(
		upload_config_from_file => sub { my ($self, @args) = @_; push @calls, 'upload'; push @$uploads, [@args]; 1 },
		%overrides,
	);
}

subtest 'the cloud config is uploaded only after this deploy is seen to still hold the lock' => sub {
	$status = 'locked';
	my @uploads;
	my $env = upload_env(\@uploads);
	$held = 1;
	my $result;
	output_from { $result = Genesis::Commands::Env::_deploy_upload_cloud_config($env, '/work/test-env.bosh.yml', 'test-env.bosh') };
	is($result, 1, 'the upload reports that it was made');
	is_deeply(\@uploads, [['/work/test-env.bosh.yml', 'cloud', 'test-env.bosh']], 'with the file, as a cloud config of that name');
	my ($mine) = grep { $calls[$_] eq 'mine' } 0 .. $#calls;
	my ($upload) = grep { $calls[$_] eq 'upload' } 0 .. $#calls;
	ok(defined($mine) && $mine < $upload, 'after the lock was checked') or diag explain \@calls;
};

subtest 'a deploy that lost its lock uploads no cloud config' => sub {
	$status = 'locked';
	my @uploads;
	my $env = upload_env(\@uploads);   # holds no lock: another process has it
	throws_ok {
		output_from { Genesis::Commands::Env::_deploy_upload_cloud_config($env, '/work/test-env.bosh.yml', 'test-env.bosh') }
	} qr/Cannot upload the cloud config.*parent.*no longer holds.*ubuntu\@bastion/s,
		'the upload is refused, naming who holds the lock now';
	is(scalar(@uploads), 0, 'and nothing is uploaded');
};

subtest 'an upload the director refuses names the config and shows what was sent' => sub {
	$status = 'locked';
	my $file = workdir().'/test-env.bosh.yml';
	put_file($file, "networks: []\n");
	my $env = upload_env([], upload_config_from_file => sub { die "director said no\n" });
	$held = 1;
	throws_ok {
		output_from { Genesis::Commands::Env::_deploy_upload_cloud_config($env, $file, 'test-env.bosh') }
	} qr/Failed to upload cloud config test-env\.bosh to BOSH director: director said no.*Content:\s+networks: \[\]/s,
		'the failure carries the director\'s reason and the config';
};

subtest 'every cloud config upload in the deploy goes through that check' => sub {
	open my $fh, '<', 'lib/Genesis/Commands/Env.pm' or die "cannot read lib/Genesis/Commands/Env.pm: $!";
	my $src = do {local $/; <$fh>};
	close $fh;
	my ($helper) = $src =~ /^(sub _deploy_upload_cloud_config \{.*?^\})/ms;
	ok($helper, 'the deploy has one sub that uploads its cloud config') or return;
	like($helper, qr/ensure_network_lock_held\(.*?\).*upload_config_from_file\(/s, 'which checks the lock before it uploads');
	my $rest = $src =~ s/\Q$helper\E//r;
	unlike($rest, qr/->upload_config(?:_from_file)?\(/, 'and nothing else in the deploy uploads a config to the director');
};

#
# HUP and QUIT are in the list for the bastion.  Genesis deploys are run over
# ssh, a dropped session hangs up every process in it, and a lock left on the
# director then outlives the process that took it -- which is exactly the
# stale lock an operator finds and cannot safely clear.
subtest 'every file that takes the network claims lock covers INT, TERM, HUP, and QUIT' => sub {
	my @takers;
	for my $pm (sort glob('lib/Genesis/Commands/*.pm')) {
		open my $fh, '<', $pm or die "cannot read $pm: $!";
		my $src = do {local $/; <$fh>};
		close $fh;
		push @takers, [$pm, $src] if $src =~ /->acquire_network_lock\b/;
	}

	plan tests => 1 + 5 * scalar(@takers);
	ok(scalar(@takers), 'at least one command takes the network claims lock');

	for my $taker (@takers) {
		my ($pm, $src) = @$taker;
		for my $signal (qw/INT TERM HUP QUIT/) {
			like($src, qr/local \$SIG\{\Q$signal\E\}/,
				"$pm localizes \$SIG{$signal} around the lock");
		}
		like($src, qr/->clear_network_lock\b/,
			"$pm releases the lock it takes");
	}
};

done_testing;
