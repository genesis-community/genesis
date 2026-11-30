#!/usr/bin/env perl
# run() cannot know what it is handed, so the method that builds a command
# declares what its output may expose: `reveal` or `conceal`, for the output
# of a command that succeeded (on_success) and for what one that failed
# printed (on_failure), or `output` for both at once.
#
#   reveal:  logged at TRACE; on failure, quoted in an onfailure message
#   conceal: logged at CONCEALED, which no log records unless
#            GENESIS_TRACE_SECRETS lowers it; on failure, the message gives
#            the kind of failure and not the words
#
# The caller receives both streams unchanged whatever is declared.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;

use Genesis;

my ($out_secret, $err_secret) = map {fake_secret($_)} qw/exposure-stdout exposure-stderr/;
# The values reach the command through its environment, which the trace
# never shows, so a marker in the trace can only have come from a stream.
my $speak = 'printf "%s\n" "$FAKE_OUT"; printf "%s: permission denied\n" "$FAKE_ERR" >&2';
my %speaking = (env => {FAKE_OUT => $out_secret, FAKE_ERR => $err_secret});
my $either = qr/\Q$out_secret\E|\Q$err_secret\E/;

sub traced_run {
	my ($opts, $cmd) = @_;
	my (@got, $died);
	my ($log, $stderr) = capture_trace {
		eval { @got = run({stderr => 0, %speaking, %$opts}, $cmd); 1 } or $died = "$@";
	};
	return {log => $log, stderr => $stderr, got => \@got, died => $died // ''};
}

subtest 'reveal on success puts the output in the trace' => sub {
	my $r = traced_run({on_success => 'reveal', on_failure => 'conceal'}, $speak);
	is($r->{got}[0], $out_secret, 'the caller gets the output');
	like($r->{log}, qr/\Q$out_secret\E/, 'the output is traced');
	like($r->{log}, qr/\Q$err_secret\E/, 'and so is what it wrote to stderr while succeeding');
};

subtest 'conceal on success keeps the output out of every log' => sub {
	my $r = traced_run({on_success => 'conceal', on_failure => 'reveal'}, $speak);
	is($r->{got}[0], $out_secret, 'the caller still gets the output');
	unlike($r->{log}.$r->{stderr}, $either, 'neither stream is in the trace');
	like($r->{log}, qr/\[\d+b of concealed output\]/, 'the trace says how much there was');
};

subtest 'reveal on failure traces the streams and quotes them' => sub {
	my $r = traced_run({on_success => 'conceal', on_failure => 'reveal', onfailure => 'Could not do the fake thing'}, "$speak; exit 3");
	like($r->{died}, qr/Could not do the fake thing/, 'the caller\'s message leads');
	like($r->{died}, qr/exited 3/, 'with the exit code');
	like($r->{died}, qr/STDERR:\n\Q$err_secret\E: permission denied/, 'what the command wrote to stderr is quoted');
	like($r->{died}, qr/STDOUT:\n\Q$out_secret\E/, 'and what it printed');
	like($r->{log}, qr/\Q$err_secret\E/, 'and the trace holds the streams of a command that failed');
};

subtest 'conceal on failure gives the kind and not the words' => sub {
	my $r = traced_run({on_success => 'reveal', on_failure => 'conceal', onfailure => 'Could not do the fake thing'}, "$speak; exit 3");
	like($r->{died}, qr/Could not do the fake thing/, 'the caller\'s message leads');
	like($r->{died}, qr/exited 3/, 'with the exit code');
	like($r->{died}, qr/permission denied/, 'and the kind of failure');
	unlike($r->{died}, $either, 'but nothing the command printed');
	unlike($r->{log}.$r->{stderr}, $either, 'and neither stream is in any log');

	$r = traced_run({on_success => 'reveal', on_failure => 'conceal'}, "$speak; exit 3");
	is($r->{got}[1], 3, 'without onfailure the caller gets the exit code');
	is($r->{got}[2], "$err_secret: permission denied\n", 'and the stderr, whole');
	unlike($r->{log}, $either, 'which no log holds');
};

subtest 'output declares both at once, and either can be said after it' => sub {
	my $r = traced_run({output => 'reveal'}, $speak);
	like($r->{log}, qr/\Q$out_secret\E/, 'reveal for both traces a success');
	$r = traced_run({output => 'reveal', onfailure => 'Could not'}, "$speak; exit 1");
	like($r->{died}, qr/STDERR:\n\Q$err_secret\E/, 'and quotes a failure');

	$r = traced_run({output => 'conceal'}, $speak);
	unlike($r->{log}, $either, 'conceal for both keeps a success out of the log');
	$r = traced_run({output => 'conceal', onfailure => 'Could not'}, "$speak; exit 1");
	unlike($r->{died}.$r->{log}, $either, 'and a failure out of the message and the log');

	$r = traced_run({output => 'conceal', on_failure => 'reveal', onfailure => 'Could not'}, "$speak; exit 1");
	like($r->{died}, qr/STDERR:\n\Q$err_secret\E/, 'on_failure said beside output wins for a failure');
};

subtest 'GENESIS_TRACE_SECRETS puts concealed output in the trace' => sub {
	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	my $r = traced_run({output => 'conceal'}, $speak);
	like($r->{log}, qr/\Q$out_secret\E/, 'a concealed success is recorded');
	$r = traced_run({output => 'conceal'}, "$speak; exit 2");
	like($r->{log}, qr/\Q$err_secret\E/, 'and so is a concealed failure');
};

subtest 'a value that is neither is a bug' => sub {
	for my $opts ({on_success => 'public'}, {on_failure => 'secret'}, {output => 1}) {
		my ($key) = keys %$opts;
		my $r = traced_run($opts, $speak);
		like($r->{died}, qr/\Q$key\E.*reveal.*conceal/s, "$key => '$opts->{$key}' is refused, naming the two values");
	}
};

# D205: a call that declares nothing is never refused, and is revealed, as
# every call was before there was a declaration to make.  That keeps a kit
# hook written before it working and its output in the trace.  Under lib/
# the sweep in t/sanity-tests/run-exposure-declared.t leaves no such call.
subtest 'a call that declares nothing is revealed' => sub {
	my $r = traced_run({}, $speak);
	is($r->{died}, '', 'it is not refused');
	like($r->{log}, qr/\Q$out_secret\E/, 'its output is traced');
	like($r->{log}, qr/\Q$err_secret\E/, 'and so is its stderr');
	$r = traced_run({onfailure => 'Could not'}, "$speak; exit 1");
	like($r->{died}, qr/STDERR:\n\Q$err_secret\E/, 'and a failure is quoted');
};

# The marks the declaration replaced are no longer read, so one left on a
# call changes nothing about what that call declares.
subtest 'the retired public marks are not read' => sub {
	for my $mark (qw/public public_output public_stderr/) {
		my $r = traced_run({output => 'conceal', $mark => 1}, $speak);
		unlike($r->{log}, $either, "$mark beside a conceal leaves the call concealed");
	}
};

done_testing;
