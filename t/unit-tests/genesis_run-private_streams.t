#!/usr/bin/env perl
# A child's stdout and stderr can carry any credential the command read.
# Where the method that built the command declares its output `conceal`,
# run() keeps both streams out of the trace and out of an onfailure
# message; the caller still receives both unchanged.  `redact` hides
# everything about a command, so it wins over a `reveal`.  What each
# declaration does is in genesis_run-exposure.t; these rows hold the
# concealed side against what upstream's privacy sweep first protected.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;

use Genesis;

my ($out_secret, $err_secret) = map {fake_secret($_)} qw/run-stdout run-stderr/;
# The values reach the command through its environment, which the trace
# never shows, so a marker in the trace can only have come from a stream.
my $speak = 'printf "%s\n" "$FAKE_OUT"; printf "%s\n" "$FAKE_ERR" >&2';
my %speaking = (FAKE_OUT => $out_secret, FAKE_ERR => $err_secret);
sub speaking { my %extra = @_; return (env => {%speaking, %extra}) }

sub first_line { (grep {/\S/} split /\n/, $_[0] // "")[0] // "" }

subtest 'a concealed command keeps both streams out of the trace' => sub {
	my ($out, $rc, $err);
	my ($log, $stderr) = capture_trace { ($out, $rc, $err) = run({stderr => 0, output => 'conceal', speaking}, $speak) };
	is($out, $out_secret, 'the caller gets the output');
	is($err, "$err_secret\n", 'and the stderr');
	unlike("$log$stderr", qr/\Q$out_secret\E/, 'the output is absent from the trace');
	unlike("$log$stderr", qr/\Q$err_secret\E/, 'the stderr is absent from the trace');
	like($log, qr/\[\d+b of concealed output\]/, 'the output is traced as its length');
	like($log, qr/\[\d+b of concealed stderr\]/, 'and so is the stderr');
};

subtest 'concealed merged streams stay out of the trace' => sub {
	my ($log, $stderr) = capture_trace { run({output => 'conceal', speaking}, $speak) };
	unlike("$log$stderr", qr/\Q$out_secret\E|\Q$err_secret\E/, 'neither stream is traced');
};

# The options that came before the declaration are not read: neither the
# opt-outs the privacy sweep retired nor the public marks the declaration
# replaced changes what a call declares.
subtest 'an option the declaration replaced does not undo a conceal' => sub {
	for my $old ({redact_output => 0, redact_stderr => 0}, {public => 1}, {public_output => 1}, {public_stderr => 1}) {
		my ($log, $stderr) = capture_trace {
			run({stderr => 0, output => 'conceal', %$old, speaking}, $speak)
		};
		unlike("$log$stderr", qr/\Q$out_secret\E|\Q$err_secret\E/,
			join(', ', sort keys %$old).': neither stream is traced');
	}
};

subtest 'redact wins over a reveal' => sub {
	my ($log, $stderr) = capture_trace { run({stderr => 0, redact => 1, output => 'reveal', speaking}, $speak) };
	unlike("$log$stderr", qr/\Q$out_secret\E|\Q$err_secret\E/, 'nothing is traced');
};

subtest 'a concealed onfailure message is built from metadata' => sub {
	my $fail = "$speak; exit 3";
	my ($died, $log, $stderr);
	($log, $stderr) = capture_trace {
		eval { run({stderr => 0, output => 'conceal', onfailure => 'Could not do the fake thing', speaking(FAKE_ERR => "$err_secret: permission denied")}, $fail); 1 }
			or $died = "$@";
	};
	ok(defined($died), 'the failure bails');
	$died = join("\n", grep {!/^\s+\S+::\S+\(|^\s+eval \{/} split /\n/, $died // '');
	like(first_line($died), qr/Could not do the fake thing/, 'with the caller\'s message');
	like($died, qr/exited 3/, 'it gives the exit code');
	like($died, qr/permission denied/, 'and the kind of failure');
	unlike($died, qr/\Q$out_secret\E|\Q$err_secret\E/, 'but no stream text');
	unlike("$log$stderr", qr/\Q$out_secret\E|\Q$err_secret\E/, 'nor does the trace');

	undef $died;
	capture_trace {
		eval { run({onfailure => 'Could not do the fake thing'}, 'exec /bin/kill -TERM $$'); 1 } or $died = "$@";
	};
	like($died // '', qr/killed by signal 15/, 'a killed command names its signal');
};

# What a concealed command printed when it failed travels with the error as
# its detail and is not in the message (see genesis_error-detail.t), so the
# console can be shown it and a log file not.  Setting GENESIS_TRACE_SECRETS
# is a deliberate act, and it is how the words get into the log as well.
subtest 'a failed command\'s words are the error\'s detail, which GENESIS_TRACE_SECRETS logs' => sub {
	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	my ($error, $died);
	capture_trace {
		eval { run({stderr => 0, output => 'conceal', onfailure => 'Could not do the fake thing', speaking}, "$speak; exit 3"); 1 }
			or $error = $@;
	};
	like("$error", qr/Could not do the fake thing/, 'the caller\'s message leads');
	unlike("$error", qr/\Q$err_secret\E|\Q$out_secret\E/, 'and quotes neither stream, switch or no switch');
	like($error->detail // '', qr/STDERR:\n\Q$err_secret\E/, 'the stderr is in the error\'s detail');
	like($error->detail // '', qr/STDOUT:\n\Q$out_secret\E/, 'and so is the output');
	my ($log) = capture_trace { Genesis::show_error_detail($error) };
	like($log, qr/\Q$err_secret\E/, 'which the switch has written to the log when the error is reported');

	capture_trace {
		eval { run({stderr => 0, redact => 1, onfailure => 'Could not do the fake thing', speaking}, "$speak; exit 3"); 1 }
			or $error = $@;
	};
	like($error->detail // '', qr/\Q$err_secret\E/, 'a redacted command\'s stderr is in its detail as well');

	capture_trace {
		eval { read_json_from(run({stderr => 0, speaking}, "$speak; exit 2")); 1 } or $died = $@;
	};
	like("$died", qr/exited 2/, 'read_json_from still gives the exit code');
	unlike("$died", qr/\Q$err_secret\E/, 'and does not quote the stderr, switch or no switch');
	like(ref($died) ? $died->detail // '' : '', qr/\Q$err_secret\E/, 'which is in its error\'s detail');
};

subtest 'read_json_from describes a failed command\'s stderr' => sub {
	my $died;
	capture_trace {
		eval { read_json_from(run({stderr => 0, speaking(FAKE_ERR => "$err_secret: connection refused")}, "$speak; exit 2")); 1 }
			or $died = "$@";
	};
	like(first_line($died), qr/exited 2 \(connection failed\)/, 'it names the exit code and kind of failure');
	unlike(first_line($died), qr/\Q$err_secret\E/, 'but not the stderr');
};

done_testing;
