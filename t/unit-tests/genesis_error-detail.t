#!/usr/bin/env perl
# What a failed command printed can quote a secret, so where its error output
# was declared `conceal` the words do not go into the failure's message.
# They travel with the error as its detail.  The error as a string is its
# message alone, so nothing that interpolates it, stores it or sends it on
# receives the words.  When the failure is reported to the operator the
# detail follows the message on the console, scrubbed as any entry is, and a
# log file gets a note of its size; GENESIS_TRACE_SECRETS puts it there too.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;

use Genesis;
use Genesis::Error;

my $kept_from_log = qr/<\d+ bytes of output withheld from this log>/;

subtest 'an error carries its detail apart from its message' => sub {
	my $said = fake_secret('detail');
	my $error = Genesis::Error->new(msg => 'Could not write the secret', data => {detail => "refused: $said"});
	is($error->detail, "refused: $said", 'the detail is there to be asked for');
	is("$error", 'Could not write the secret', 'and the error as a string is its message alone');
	unlike($error->rendered, qr/\Q$said\E/, 'as is the block it renders');
	is($error->with_more(', twice')->detail, "refused: $said", 'saying more after it keeps the detail');
	is(Genesis::Error->new(msg => 'plain')->detail, undef, 'an error given none has none');
};

subtest 'bail takes the detail and raises it with the error' => sub {
	my $said = fake_secret('raised');
	# capture_trace runs its block in an eval of its own, so what the block
	# caught is kept inside it.
	my $error;
	my ($log, $stderr) = capture_trace {
		eval { bail({detail => "safe said: $said"}, "Could not write %s", 'secret/x'); 1 } or $error = $@;
	};
	ok(Genesis::raised($error), 'the failure is an error object');
	is($error->detail, "safe said: $said", 'which holds the detail');
	unlike("$error", qr/\Q$said\E/, 'and not in its string form');
	unlike($log.$stderr, qr/\Q$said\E/, 'raising it writes the detail to no log');
	like($log, qr/Fatal exception caught: Could not write secret\/x/, 'while the trace has the message');
};

subtest 'an error handed on to another bail keeps its detail' => sub {
	my $said = fake_secret('carried');
	my $outer;
	capture_trace {
		eval { bail({detail => "inner said: $said"}, "the read failed"); 1 };
		my $inner = $@;
		eval { bail("Could not deploy: %s", $inner); 1 } or $outer = $@;
	};
	like("$outer", qr/Could not deploy: the read failed/, 'the new message holds the first');
	is($outer->detail, "inner said: $said", 'and the detail came along');

	capture_trace {
		eval { bail({detail => "inner said: $said"}, "the read failed"); 1 };
		my $inner = $@;
		eval { bail("Could not deploy: $inner"); 1 } or $outer = $@;
	};
	is($outer->detail, undef, 'an error interpolated as a string hands on its message and nothing more');
};

subtest 'reporting an error shows its detail on the console and not in a log' => sub {
	my $said = fake_secret('shown');
	my $error = Genesis::Error->new(msg => 'Could not write', data => {detail => "safe said: $said\n"});
	my $shown;
	my ($log, $stderr) = capture_trace { $shown = Genesis::show_error_detail($error) };
	ok($shown, 'it says it showed something');
	like($stderr, qr/safe said: \Q$said\E/, 'the console gets the words, off a terminal too');
	unlike($log, qr/\Q$said\E/, 'the log file does not');
	like($log, $kept_from_log, 'and says how much it was not given');

	($log, $stderr) = capture_trace { $shown = Genesis::show_error_detail($error) } terminal_level => 'ERROR';
	like($stderr, qr/\Q$said\E/, 'it is shown under --quiet');

	($log, $stderr) = capture_trace {
		$shown = Genesis::show_error_detail(Genesis::Error->new(msg => 'plain'));
	};
	ok(!$shown, 'an error with no detail shows nothing');
	is($stderr, '', 'and prints nothing');
	ok(!Genesis::show_error_detail('a plain string'), 'nor does anything that is not an error');

	my $credential = fake_secret('registered');
	($log, $stderr) = capture_trace {
		Genesis::Log->register_secret($credential, 'a-test-credential');
		Genesis::show_error_detail(Genesis::Error->new(msg => 'm', data => {detail => "token $credential refused"}));
	};
	like($stderr, qr/token <redacted:a-test-credential> refused/, 'a registered credential is struck from the detail');

	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	($log, $stderr) = capture_trace { Genesis::show_error_detail($error) };
	like($log, qr/safe said: \Q$said\E/, 'GENESIS_TRACE_SECRETS puts the detail in the log file as well');
};

# bail outside an eval reports and exits, and an error nothing caught leaves
# through the die handler, so each is asked of a process of its own.
subtest 'a failure reported to the operator ends with its detail' => sub {
	my $child = sub {
		my ($code) = @_;
		local $ENV{GENESIS_TRACE_SECRETS};
		local $ENV{GENESIS_DEV_MODE};
		delete @ENV{qw/GENESIS_TRACE_SECRETS GENESIS_DEV_MODE/};
		my $out = `$^X -Ilib -MGenesis -e '$code' 2>&1 </dev/null`;
		return ($out, $? >> 8);
	};
	my ($out, $rc) = $child->('Genesis::bail({detail => "safe said: no such mount"}, "Could not write the secret")');
	is($rc, 1, 'bail outside an eval exits 1');
	like($out, qr/Could not write the secret.*safe said: no such mount/s, 'its message comes first, and then the detail');

	($out, $rc) = $child->(
		'$SIG{__DIE__} = \&Genesis::uncaught; '.
		'eval { Genesis::bail({exitcode => 69, detail => "safe said: sealed"}, "Could not read") }; die $@'
	);
	is($rc, 69, 'an error nothing caught leaves with its own code');
	like($out, qr/Could not read.*safe said: sealed/s, 'and its detail follows its message');
};

subtest 'run raises a concealed failure with what the command printed' => sub {
	my ($out_secret, $err_secret) = map {fake_secret($_)} qw/run-out run-err/;
	my %speaking = (env => {FAKE_OUT => $out_secret, FAKE_ERR => $err_secret});
	my $speak = 'printf "%s\n" "$FAKE_OUT"; printf "%s: permission denied\n" "$FAKE_ERR" >&2; exit 3';
	my $error;
	my ($log, $stderr) = capture_trace {
		eval { run({stderr => 0, output => 'conceal', onfailure => 'Could not do the fake thing', %speaking}, $speak); 1 }
			or $error = $@;
	};
	like("$error", qr/Could not do the fake thing \(command exited 3: permission denied\)/, 'the message gives the exit code and the kind');
	unlike("$error", qr/\Q$out_secret\E|\Q$err_secret\E/, 'and none of the words');
	like($error->detail, qr/STDERR:\n\Q$err_secret\E: permission denied/, 'the detail holds what it wrote to stderr');
	like($error->detail, qr/STDOUT:\n\Q$out_secret\E/, 'and what it printed');
	unlike($log.$stderr, qr/\Q$out_secret\E|\Q$err_secret\E/, 'and raising it wrote neither to a log');

	capture_trace {
		eval { run({stderr => 0, output => 'reveal', onfailure => 'Could not do the fake thing', %speaking}, $speak); 1 }
			or $error = $@;
	};
	like("$error", qr/STDERR:\n\Q$err_secret\E/, 'a revealed failure has its words in the message');
	is($error->detail, undef, 'and needs no detail');

	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	capture_trace {
		eval { run({stderr => 0, output => 'conceal', onfailure => 'Could not do the fake thing', %speaking}, $speak); 1 }
			or $error = $@;
	};
	unlike("$error", qr/\Q$err_secret\E/, 'GENESIS_TRACE_SECRETS leaves the message as it is');
	like($error->detail, qr/\Q$err_secret\E/, 'the words being in the detail, which that switch sends to the log');
};

done_testing;
