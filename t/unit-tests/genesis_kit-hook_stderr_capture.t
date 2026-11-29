#!/usr/bin/env perl
# The blueprint, features, cloud-config, and cpi-config hooks run with no
# terminal, and Genesis parses their stdout.  What they print on stderr can
# quote the values they handled, so it is kept in memory and shown as
# private detail when the hook ends: the console gets it as printed, whether
# it is a terminal or a pipeline's build log, and a log file does not.  A
# failed hook's stderr is shown at the error level, so --quiet keeps it.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Helpers;
use Genesis::Kit;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/kit";
mkdir "$dir/kit/hooks";
mkdir "$dir/work";
Genesis::Helpers->write("$dir/kit/.helper");

my @hooks = qw/blueprint features cloud-config cpi-config/;
for my $hook (@hooks) {
	put_file("$dir/kit/hooks/$hook", 0755, <<'EOF_HOOK');
#!/bin/bash
echo "manifests/base.yml"
echo "warning: using $FAKE_HOOK_VALUE" >&2
[[ "${FAKE_HOOK_END:-}" == "fail" ]] && exit 3
exit 0
EOF_HOOK
}

package FakeEnv {
	sub get_environment_variables { () }
	sub workpath { "$dir/work/$_[1]" }
	sub name { 'fake-env' }
}

# capture_trace sends stdout and stderr to files, so every run here is off a
# terminal.
sub run_fake_hook {
	my ($hook, $end, $level) = @_;
	my $value = fake_secret("hook-$hook");
	no warnings qw/redefine once/;
	local *Genesis::Kit::has_hook = sub { 1 };
	local *Genesis::Kit::id = sub { "fake/1.0.0" };
	local *Genesis::Kit::name = sub { "fake" };
	local *Genesis::Kit::version = sub { "1.0.0" };
	local *Genesis::Kit::path = sub { my $p = $_[1]; $p ? "$dir/kit/$p" : "$dir/kit" };
	local %ENV = (%ENV,
		GENESIS_LIB => "$ENV{GENESIS_TOPDIR}/lib",
		GENESIS_ROOT => "$dir/root",
		GENESIS_ENVIRONMENT => 'fake-env',
		GENESIS_NO_MODULE_HOOKS => 1,
		FAKE_HOOK_VALUE => $value,
		FAKE_HOOK_END => $end,
	);
	my %opts = $hook eq 'features' ? (features => ['base']) : ();
	my $error;
	my ($log, $stderr) = capture_trace {
		eval { bless({}, 'Genesis::Kit')->run_hook($hook, env => bless({}, 'FakeEnv'), %opts) };
		$error = $@;
	} terminal_level => ($level // 'INFO');
	return {value => $value, error => $error // '', log => $log, stderr => $stderr};
}

my $off_terminal = qr/withheld because this output is not a terminal/;
for my $hook (@hooks) {
	subtest "a $hook hook's stderr reaches the console off a terminal" => sub {
		my $r = run_fake_hook($hook, '');
		is($r->{error}, '', 'the hook succeeds');
		like($r->{stderr}, qr/warning: using \Q$r->{value}\E/, 'a redirected stderr gets what it printed');
		unlike($r->{stderr}, $off_terminal, 'with no note in its place');
		unlike($r->{log}, qr/\Q$r->{value}\E/, 'and the log does not hold it');
	};

	subtest "a failed $hook hook's stderr reaches the console off a terminal" => sub {
		my $r = run_fake_hook($hook, 'fail');
		isnt($r->{error}, '', 'the hook fails');
		like($r->{error}, qr/exited 3/, 'the error gives its exit code');
		like($r->{stderr}, qr/warning: using \Q$r->{value}\E/, 'a redirected stderr gets what the hook printed');
		unlike($r->{error}, qr/\Q$r->{value}\E/, 'the error as a string does not carry it');
		unlike($r->{log}, qr/\Q$r->{value}\E/, 'and the log does not hold it');
	};

	subtest "a failed $hook hook's stderr still reaches the console under --quiet" => sub {
		my $r = run_fake_hook($hook, 'fail', 'ERROR');
		like($r->{stderr}, qr/warning: using \Q$r->{value}\E/, 'the console shows what it printed');
		unlike($r->{log}, qr/\Q$r->{value}\E/, 'and the log still does not hold it');

		$r = run_fake_hook($hook, '', 'ERROR');
		unlike($r->{stderr}, qr/\Q$r->{value}\E/, 'a hook that succeeded says nothing under --quiet');
	};
}

done_testing;
