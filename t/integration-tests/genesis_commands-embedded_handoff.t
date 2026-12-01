#!/usr/bin/env perl
# A deployed-state command is run by the Genesis embedded on the deployment
# branch (D206).
#
# The running Genesis answers for control's configuration.  What a deployment
# branch carries was delivered there by whatever Genesis was current then,
# and an updated Genesis refused such a branch over a key it no longer
# declares, which no operator could repair from where they stood.  So the
# command switches to the branch, runs the copy embedded there as a child,
# comes back, and exits as the child did.
#
# The stand-ins below are packed the way ./pack packs a Genesis: a stub with
# the identity line, and after __DATA__ a checksum and the runtime as a
# base64 tarball.  The runtime here is one small script that says it ran.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Fcntl qw/:flock/;
use MIME::Base64 ();
use Test::More;

use Genesis qw/mkfile_or_fail mkdir_or_fail/;

$ENV{NOCOLOR} = 1;

# A packed Genesis whose runtime prints what it was given and exits with a
# code of its own.  $knows_config is whether the copy has heard of
# --use-config-branch, which a copy says by carrying the variable's name.
sub packed_genesis {
	my ($name, $exit, $knows_config) = @_;
	my $build = workdir("stand-in-$name");
	mkdir_or_fail("$build/lib");
	mkfile_or_fail("$build/lib/.keep", '');
	mkfile_or_fail("$build/genesis", 0755, join("\n",
		'#!/bin/sh',
		"echo \"STAND-IN $name ran: \$*\"",
		"echo \"STAND-IN $name on: \$(git rev-parse --abbrev-ref HEAD)\"",
		"echo \"STAND-IN $name embedded: \${GENESIS_USING_EMBEDDED:-no} held: \${GENESIS_BRANCH_SESSION_HELD:-no}\"",
		($knows_config
			? "echo \"STAND-IN $name config from: \${GENESIS_USE_CONFIG_BRANCH:-its own branch}\""
			: ()),
		"exit $exit", ''));
	my $tarball = qx(tar -czf - -C "$build" ./genesis ./lib);
	return "#!/usr/bin/perl\n\n# Genesis 0.0.1-$name (abcdef1234) build 20260101.000000\n\n".
		"die qq{the stub itself is never run\\n};\n__DATA__\nchecksum-$name\n".
		MIME::Base64::encode_base64($tarball);
}

# The repository the rows below run in, and its clone.
my ($h, $git);

# A repository whose control is sound and carries a copy of its own, and
# whose deployment branch was delivered by an earlier Genesis: its config has
# a key since retired, and whatever else the row puts beside it.
sub scene {
	my (%on_branch) = @_;

	# A delivery carries control's copy to the branch with everything else,
	# so a branch with none wants a control with none.
	my $bare  = delete $on_branch{-no_copy_on_control};
	my $sound = delete $on_branch{-sound_config};

	$h   = make_harness(envs => ['qa'], type => 'bosh');
	$git = $h->git('a');

	fixture_kit($h, hooks => {
		info      => "grep '^  marker:' \"\$GENESIS_ROOT/\$GENESIS_ENVIRONMENT.yml\"\n",
		blueprint => "echo manifest.yml\n",
	});

	write_env_file($h, 'qa', params => {marker => 'control'}, commit => 0);
	my $env_file = helper::get_file($h->a . '/qa.yml');
	my $config   = helper::get_file($h->a . '/.genesis/config');
	(my $stale = $config) =~ s/^(  provider:\n)/$1    pause_after_set: true\n/m
		or die "no provider block to age:\n$config";

	my $control = commit_on_control($h,
		files => {
			'qa.yml' => $env_file,
			($bare ? () : ('.genesis/bin/genesis' => packed_genesis('control', 3, 1))),
		},
		message => 'Edit qa on control', push => 1);

	(my $delivered = $env_file) =~ s/marker: control/marker: delivered/;
	deliver($h, 'qa', control => $control,
		files => {'qa.yml' => $delivered,
			'.genesis/config' => $sound ? $config : $stale, %on_branch});
	refresh($h, 'a');
	certify($h, 'qa', control_commit => $control, artifacts => {'qa.yml' => "x: y\n"});
	stand_on($h, $h->control);
	return;
}

sub lock_is_free {
	my ($name) = @_;
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my $lock_path = $git->git_dir . '/genesis-session.lock';
	open(my $fh, '+>>', $lock_path) or return fail("$name (cannot open the lock)");
	my $free = flock($fh, LOCK_EX | LOCK_NB) ? 1 : 0;
	flock($fh, LOCK_UN) if $free;
	close $fh;
	return ok($free, $name);
}

sub genesis {
	my (@args) = @_;
	my ($out, $err, $exit) = run_genesis($h, @args);
	return ("$out\n$err", $exit);
}

scene('.genesis/bin/genesis' => packed_genesis('branch', 7, 1));

subtest 'the branch\'s copy runs the command, and the run comes back' => sub {
	my ($said, $exit) = genesis('qa', 'info');

	like($said, qr/^STAND-IN branch ran: .*\bqa\b.*\binfo\b/m,
		'the copy embedded on the deployment branch ran the command');
	like($said, qr{^STAND-IN branch on: qa/bosh$}m, 'on the deployment branch');
	like($said, qr{^STAND-IN branch embedded: 1 held: qa/bosh$}m,
		'told that it is the embedded copy and which branch\'s session is held');
	is($exit, 7, 'and its exit code is the command\'s');
	unlike($said, qr/Configuration validation failed/,
		'the running Genesis does not judge the branch\'s configuration');
	is($git->current_branch, $h->control, 'the run is back on control');
	lock_is_free('and the session lock is released');
};

subtest 'the same from the deployment branch itself' => sub {
	stand_on($h, 'qa/bosh');
	my ($said, $exit) = genesis('qa', 'info');
	stand_on($h, $h->control);

	like($said, qr/^STAND-IN branch ran: /m, 'the branch\'s copy ran the command');
	is($exit, 7, 'and its exit code is the command\'s');
	unlike($said, qr/Configuration validation failed/,
		'the tree the command started on is not judged either');
};

subtest '--use-embed-branch names another branch\'s copy, or none' => sub {
	my ($said, $exit) = genesis('qa', '--use-embed-branch', $h->control, 'info');
	like($said, qr/^STAND-IN control ran: /m, 'control\'s copy ran the command');
	like($said, qr{^STAND-IN control on: qa/bosh$}m, 'on the deployment branch');
	unlike($said, qr/^STAND-IN control ran: .*use-embed-branch/m,
		'and was not handed the option');
	is($exit, 3, 'its exit code is the command\'s');

	($said, $exit) = genesis('qa', '--use-embed-branch', 'none', 'info');
	unlike($said, qr/STAND-IN/, 'with none, no copy runs');
	like($said, qr/Configuration validation failed/,
		'and the running Genesis judges the branch\'s configuration itself');
	is($exit, 78, 'refusing it as a configuration error');

	($said, $exit) = genesis('qa', '--use-embed-branch', 'no-such-branch', 'info');
	isnt($exit, 0, 'a branch that is not there is refused');
	like($said, qr/no-such-branch/, 'by name');
	is($git->current_branch, $h->control, 'and the run is back on control');
};

subtest '--use-config-branch alone has the running Genesis do the work' => sub {
	my ($said, $exit) = genesis('qa', '--use-config-branch', $h->control, 'info');

	unlike($said, qr/STAND-IN/, 'no copy runs');
	unlike($said, qr/Configuration validation failed/,
		'the configuration read is control\'s, which is sound');
	like($said, qr/marker:\s*delivered/, 'the environment read is still the branch\'s');
	is($exit, 0, 'and the command succeeds');
};

subtest 'both options: that copy runs with that configuration' => sub {
	my ($said, $exit) = genesis('qa',
		'--use-config-branch', $h->control, '--use-embed-branch', $h->control, 'info');

	like($said, qr/^STAND-IN control ran: /m, 'control\'s copy ran the command');
	like($said, qr/^STAND-IN control config from: \Q${\$h->control}\E$/m,
		'and was told whose configuration to read');
	unlike($said, qr/^STAND-IN control ran: .*use-config-branch/m,
		'without the option on its command line');
	is($exit, 3, 'its exit code is the command\'s');
};

subtest 'a copy that predates --use-config-branch is not handed one' => sub {
	scene('.genesis/bin/genesis' => packed_genesis('old', 5, 0));

	my ($said, $exit) = genesis('qa',
		'--use-config-branch', $h->control, '--use-embed-branch', 'qa/bosh', 'info');
	unlike($said, qr/STAND-IN old ran/, 'the copy does not run');
	isnt($exit, 0, 'the run is refused');
	like($said, qr/use-config-branch/, 'naming the option the copy does not know');
	is($git->current_branch, $h->control, 'and the run is back on control');
};

subtest 'with no copy to hand to, the running Genesis runs and judges' => sub {
	# Not a packed Genesis: the script alone, as a checkout embeds it.
	scene('.genesis/bin/genesis' => "#!/bin/sh\necho STAND-IN script ran\n");
	my ($said, $exit) = genesis('qa', 'info');
	unlike($said, qr/STAND-IN/, 'a file that is not a packed Genesis is not run');
	like($said, qr/Configuration validation failed/,
		'and the running Genesis judges the branch\'s configuration in full');
	is($exit, 78, 'refusing it as a configuration error');

	($said, $exit) = genesis('qa', '--use-embed-branch', 'qa/bosh', 'info');
	isnt($exit, 0, 'named outright, such a file is refused');
	like($said, qr/not a packed Genesis/, 'for what it is');

	# No copy at all.
	scene(-no_copy_on_control => 1);
	($said, $exit) = genesis('qa', 'info');
	like($said, qr/Configuration validation failed/,
		'with none embedded, the running Genesis judges the configuration too');
	is($exit, 78, 'and refuses it');
};

# The stand-ins above only say they ran.  This copy is a Genesis: packed, a
# different build by its label, and running the code under test.  It is
# handed the command while the Genesis that called it holds the session, so
# it has to run the command where it stands and open no session of its own.
subtest 'a Genesis handed the command runs it in place' => sub {
	my $build = workdir('stand-in-real');
	mkdir_or_fail("$build/lib");
	mkfile_or_fail("$build/lib/.keep", '');
	mkfile_or_fail("$build/genesis", 0755, join("\n",
		'#!/bin/sh',
		'echo "REAL COPY held: $GENESIS_BRANCH_SESSION_HELD"',
		'unset GENESIS_CALLBACK_BIN',
		'export GENESIS_LIB="$GENESIS_TOPDIR/lib"',
		'exec "$GENESIS_TOPDIR/bin/genesis" "$@"', ''));
	my $tarball = qx(tar -czf - -C "$build" ./genesis ./lib);
	my $copy = "#!/usr/bin/perl\n\n# Genesis 0.0.1-real (abcdef1234) build 20260101.000000\n\n".
		"die qq{the stub itself is never run\\n};\n__DATA__\nchecksum-real\n".
		MIME::Base64::encode_base64($tarball);

	scene(-sound_config => 1, '.genesis/bin/genesis' => $copy);
	my ($said, $exit) = genesis('qa', 'info');

	like($said, qr{^REAL COPY held: qa/bosh$}m, 'the copy was handed the command');
	like($said, qr/marker:\s*delivered/, 'and ran it on the deployment branch');
	is($exit, 0, 'to the end');
	unlike($said, qr/session|lock/i, 'with no word of a second session or its lock');
	is(() = $said =~ /REAL COPY held/g, 1, 'and it did not hand the command on again');
	is($git->current_branch, $h->control, 'the run is back on control');
	lock_is_free('and the session lock is released');
};

subtest 'the options belong to deployed-state commands' => sub {
	my ($said, $exit) = genesis('qa', '--use-embed-branch', $h->control, 'check');
	isnt($exit, 0, 'a command that is not one refuses the option');
	like($said, qr/use-embed-branch/, 'by name');

	# A deployed-state command with no deployment branch to read yet runs
	# where it stands, so there is nothing for the option to act on either.
	$h   = make_harness(envs => ['qa'], type => 'bosh');
	$git = $h->git('a');
	($said, $exit) = genesis('qa', '--use-config-branch', $h->control, 'info');
	isnt($exit, 0, 'nor is it taken where the environment has no deployment branch yet');
	like($said, qr/use-config-branch.*no effect/s, 'and the refusal says it would have none');
};

done_testing;
