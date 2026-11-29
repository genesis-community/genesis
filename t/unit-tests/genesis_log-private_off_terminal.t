#!/usr/bin/env perl
# A private entry is detail an operator asked to see, such as a config
# diff, that can carry a credential.  What is private is decided where
# Genesis logs and nowhere else: the console, which is Genesis's own stdout
# and stderr, gets the detail whether or not it is a terminal, so a pipeline's
# build log or a pipe to tee shows what a terminal would; a log file gets a
# note of its size in its place.  GENESIS_TRACE_SECRETS puts it in the log
# file too.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;

use Genesis;

my $off_terminal = qr/withheld because this output is not a terminal/;
my $kept_from_log = qr/<\d+ bytes of output withheld from this log>/;

# capture_trace sends stdout and stderr to files, so every row here is off a
# terminal.
subtest 'off a terminal, the console still gets private detail' => sub {
	my $value = fake_secret('private-info');
	my ($log, $stderr) = capture_trace { Genesis::info({private => 1}, "diff: %s", $value) };
	like($stderr, qr/diff: \Q$value\E/, 'a redirected stderr gets the detail');
	unlike($stderr, $off_terminal, 'with no note in its place');
	unlike($log, qr/\Q$value\E/, 'and the log file does not get it');
	like($log, $kept_from_log, 'which says how much it was not given');

	$value = fake_secret('private-output');
	my $stdout;
	($log, $stderr, $stdout) = capture_trace { Genesis::output({raw => 1, private => 1}, $value) };
	like($stdout, qr/\Q$value\E/, 'a redirected stdout gets private output');
	unlike($stdout, $off_terminal, 'with no note');
	unlike($log, qr/\Q$value\E/, 'and the log file does not get that either');
};

subtest 'nothing asks whether a stream is a terminal' => sub {
	ok(!Genesis::Log->can('_is_terminal'), 'the logger has no test for one');
};

# Setting GENESIS_TRACE_SECRETS is a deliberate act, and it is how a secret is
# put in the log on purpose, where the evidence has to be kept.
subtest 'GENESIS_TRACE_SECRETS puts private detail in the log as well' => sub {
	plan tests => 4;

	my $value = fake_secret('private-traced');
	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	my ($log, $stderr) = capture_trace { Genesis::info({private => 1}, "diff: %s", $value) };
	like($stderr, qr/diff: \Q$value\E/, 'the console gets the detail, as it does without the switch');
	like($log, qr/\Q$value\E/, 'and the log file gets it');

	# A registered credential is scrubbed from every log, and is not here.
	# It is registered inside the capture, which starts each with none.
	my $secret = fake_secret('registered-traced');
	my $traced = sub {
		Genesis::Log->register_secret($secret, 'a-test-credential');
		Genesis::trace("the value is %s", $secret);
	};
	($log) = capture_trace { $traced->() };
	like($log, qr/the value is \Q$secret\E/, 'a registered credential is written whole');

	local $ENV{GENESIS_TRACE_SECRETS} = 0;
	($log) = capture_trace { $traced->() };
	unlike($log, qr/\Q$secret\E/, 'and scrubbed again once the switch is off');
};

# A private entry on the console is still scrubbed of what Genesis knows to
# be a credential, at every level but the two a command prints its answer at.
subtest 'a registered credential is scrubbed from private detail on the console' => sub {
	my $secret = fake_secret('registered-private');
	my ($log, $stderr) = capture_trace {
		Genesis::Log->register_secret($secret, 'a-test-credential');
		Genesis::warning({private => 1}, "the hook said %s", $secret);
	};
	like($stderr, qr/the hook said <redacted:a-test-credential>/, 'the console shows the entry with the credential struck out');
	unlike($stderr, qr/\Q$secret\E/, 'and not the credential');
};

done_testing;
