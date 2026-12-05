#!/usr/bin/env perl
# CONCEALED is a log level above TRACE.  It is where a command's output goes
# when the method that built the command declared that it may hold a secret,
# so no log records it: a log is set to TRACE at most, and CONCEALED is past
# that.  Setting GENESIS_TRACE_SECRETS, which is a deliberate act, lowers it
# to TRACE, where every log at trace level records it; GENESIS_DEV_MODE does
# the same, being that switch and more.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;

use Genesis;
use Genesis::Log;

subtest 'CONCEALED is a level above TRACE that no log can be set to' => sub {
	is(Genesis::Log::level_ord('CONCEALED'), Genesis::Log::level_ord('TRACE') + 1, 'it is one past TRACE');
	ok(!(grep {$_ eq 'CONCEALED'} Genesis::Log::log_levels()), 'and is not among the levels a log is given');
	ok(!Genesis::Log::meets_level('TRACE', 'CONCEALED'), 'a log at TRACE does not reach it');
	ok(!eval { Genesis::Log::find_log_level('CONCEALED'); 1 }, 'and asking for a log at CONCEALED is refused');
	like($@, qr/Not a valid log level 'CONCEALED'/, 'as any name that is no log level is');
	is(Genesis::Log::find_log_level('trace'), 'TRACE', 'while TRACE is still found');
};

# The terminal is put at TRACE here, so a row that finds nothing on it is
# not passing only because the terminal was quiet.
subtest 'a concealed entry reaches no log' => sub {
	my $value = fake_secret('concealed');
	my ($log, $stderr) = capture_trace {
		Genesis::logger->concealed("the command printed %s", $value);
		Genesis::trace("and then went on");
	} terminal_level => 'TRACE';
	unlike($log, qr/\Q$value\E/, 'the log file at TRACE does not hold it');
	unlike($stderr, qr/\Q$value\E/, 'nor does a terminal at TRACE');
	like($log, qr/and then went on/, 'while what was traced beside it is there');
};

subtest 'a dumped value can be concealed too' => sub {
	my $value = fake_secret('dumped');
	my ($log, $stderr) = capture_trace {
		Genesis::logger->dump_var({level => 'CONCEALED'}, run_output => $value);
	} terminal_level => 'TRACE';
	unlike($log.$stderr, qr/\Q$value\E/, 'it reaches no log either');
};

for my $switch (qw/GENESIS_TRACE_SECRETS GENESIS_DEV_MODE/) {
	subtest "$switch lowers CONCEALED to TRACE" => sub {
		my $value = fake_secret('lowered');
		local $ENV{GENESIS_TRACE_SECRETS};
		local $ENV{GENESIS_DEV_MODE};
		local $ENV{$switch} = 1;
		my ($log, $stderr) = capture_trace {
			Genesis::logger->concealed("the command printed %s", $value);
		} terminal_level => 'TRACE';
		like($log, qr/the command printed \Q$value\E/, 'the log file at TRACE holds it');
		like($stderr, qr/the command printed \Q$value\E/, 'and so does a terminal at TRACE');

		# The label says the entry is one that is kept quiet, in a word no
		# longer than the other labels, so the column of them stays narrow.
		# It is not SECRET: what a command printed can hold a secret and
		# does not always.
		like($log, qr/\[HUSHED\]\s+the command printed \Q$value\E/, 'the log labels it HUSHED');
		like($stderr, qr/HUSHED\W+the command printed/, 'and so does the terminal');
		unlike($log.$stderr, qr/CONCEALED/, 'neither names the level, which is the longer word');
		cmp_ok(length('HUSHED'), '<=', length('NOTICE'), 'a label no longer than NOTICE');

		($log, $stderr) = capture_trace {
			Genesis::logger->concealed("the command printed %s", $value);
		};
		like($log, qr/\Q$value\E/, 'a log file at TRACE holds it whatever the terminal is set to');
		unlike($stderr, qr/\Q$value\E/, 'and a terminal below TRACE still does not show it');

		($log) = capture_trace { Genesis::logger->dump_var({level => 'CONCEALED'}, run_output => $value) };
		like($log, qr/\Q$value\E/, 'a concealed dump is recorded as well');
		like($log, qr/\[HUSHED\]/, 'under the same label');
		unlike($log, qr/CONCEALED/, 'and not the level\'s name');

		($log) = capture_trace { Genesis::logger->concealed({label => 'CUSTOM'}, "the command printed %s", $value) };
		like($log, qr/\[CUSTOM\]\s+the command printed/, 'a label a caller gives is kept');
	};
}

done_testing;
