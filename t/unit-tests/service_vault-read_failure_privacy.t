#!/usr/bin/env perl
# What safe prints when a read, a write, or a request fails can quote any
# value in vault, and so can a YAML parser that could not read what safe
# printed.  The message of each of these failures gives how safe ended, the
# kind of failure it reported, and the HTTP status, never the text.  The
# text travels with the error as its detail, concealed or revealed as the
# method that built the command declares.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Service::Vault;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
put_file("$dir/bin/safe", 0755, <<'EOS');
#!/bin/bash
[[ -n $FAKE_OUT ]] && printf '%s\n' "$FAKE_OUT"
[[ -n $FAKE_ERR ]] && printf '%s\n' "$FAKE_ERR" >&2
exit ${FAKE_RC:-0}
EOS
$ENV{PATH} = "$dir/bin:$ENV{PATH}";

my $vault = bless({url => 'https://10.0.0.5', name => 'fake'}, 'Service::Vault');

sub first_line { (grep {/\S/} split /\n/, $_[0] // '')[0] // '' }

for my $case (
	['a refused read', "Error making API request.\nCode: 403. Errors:\n* permission denied: %s", 2,
		qr/safe exited 2 \(permission denied; HTTP status 403\)/],
	['an unreachable vault', "!! dial tcp 10.0.0.5:8200: connect: connection refused %s", 1,
		qr/safe exited 1 \(connection failed\)/],
) {
	my ($name, $stderr, $rc, $want) = @$case;
	subtest "$name is described without what safe said" => sub {
		my $secret = fake_secret('read-failure');
		local $ENV{FAKE_ERR} = sprintf($stderr, $secret);
		local $ENV{FAKE_RC} = $rc;
		my $error;
		my ($log, $err) = capture_trace { eval { $vault->read_flattened_secret('secret/fake') }; $error = $@ };
		like(first_line($error), $want, 'the error gives the exit code and the kind of failure');
		unlike($error.$log.$err, qr/\Q$secret\E/, 'and nothing safe printed');
		like($error->detail, qr/\Q$secret\E/, 'which is its detail');
		is($error->data_for('detail_exposure'), 'conceal', 'declared conceal, a read being able to quote a value');
	};
}

subtest 'a refused export is described without what safe said' => sub {
	my $secret = fake_secret('export-failure');
	local $ENV{FAKE_ERR} = "Error making API request.\nCode: 403. Errors:\n* permission denied: $secret";
	local $ENV{FAKE_RC} = 2;
	my $error;
	my ($log, $err) = capture_trace { eval { $vault->get_path('secret/fake') }; $error = $@ };
	like(first_line($error), qr/safe exited 2 \(permission denied; HTTP status 403\)/,
		'the error gives the exit code and the kind of failure');
	unlike($error.$log.$err, qr/\Q$secret\E/, 'and nothing safe printed');
	like($error->detail, qr/\Q$secret\E/, 'which is its detail');
	is($error->data_for('detail_exposure'), 'conceal', 'declared conceal');
};

# safe has exited 0 on a failure it reported only on stderr.  What it said
# there is no more fit for the message than what a failed safe says.
subtest 'a safe that printed nothing is described without what it said' => sub {
	my $secret = fake_secret('silent-read');
	local $ENV{FAKE_ERR} = "!! permission denied reading $secret";
	my $error;
	my ($log, $err) = capture_trace { eval { $vault->read_flattened_secret('secret/fake') }; $error = $@ };
	like(first_line($error), qr/safe printed nothing \(permission denied\)/,
		'the error says safe printed nothing, and the kind of failure it named');
	unlike($error.$log.$err, qr/\Q$secret\E/, 'and none of its words');
	like($error->detail, qr/\Q$secret\E/, 'which are its detail');
	is($error->data_for('detail_exposure'), 'conceal', 'declared conceal');
	is($error->state, 'refused', 'and the kind still decides the state');

	my $got = 'unset';
	($log, $err) = capture_trace { $got = $vault->read_flattened_secret('secret/fake', lenient => 1) };
	is($got, undef, 'a lenient read takes it as nothing stored');
	unlike($log.$err, qr/\Q$secret\E/, 'and logs none of its words either');
};

subtest 'output that is not YAML is described without quoting it' => sub {
	my $secret = fake_secret('bad-yaml');
	local $ENV{FAKE_OUT} = "password: [\"$secret\"\n  bad: {";
	my $error;
	my ($log, $err) = capture_trace { eval { $vault->read_flattened_secret('secret/fake') }; $error = $@ };
	like(first_line($error), qr/its output could not be parsed as YAML/, 'the error says the output was not YAML');
	unlike($error.$log.$err, qr/\Q$secret\E/, 'and quotes none of it');
};

subtest 'a lenient read logs no part of what safe said' => sub {
	my $secret = fake_secret('lenient-read');
	local $ENV{FAKE_ERR} = "!! permission denied $secret";
	local $ENV{FAKE_RC} = 2;
	my $got = 'unset';
	my ($log, $err) = capture_trace { $got = $vault->read_flattened_secret('secret/fake', lenient => 1) };
	is($got, undef, 'the read is taken as nothing stored');
	like($log, qr/safe exited 2 \(permission denied\)/, 'and the log says why');
	unlike($log.$err, qr/\Q$secret\E/, 'without anything safe printed');
};

# A clear and a change of target hand safe no secret: a path, a name.  The
# method that builds each declares its error output `reveal`, so what safe
# said travels with the error as its detail and is logged as any entry is.
# The message itself still gives the exit code and the kind alone.
subtest 'a failed clear carries what safe said as its detail' => sub {
	my $said = fake_secret('clear');
	local $ENV{FAKE_OUT} = "removing $said";
	local $ENV{FAKE_ERR} = "!! permission denied $said";
	local $ENV{FAKE_RC} = 2;
	my $error;
	my ($log, $err) = capture_trace { eval { $vault->clear('secret/fake', 1) }; $error = $@ };
	like(first_line($error), qr/Could not clear secret\/fake in vault at https:\/\/10\.0\.0\.5: safe exited 2 \(permission denied\)/,
		'the error gives the exit code and the kind of failure');
	unlike("$error", qr/\Q$said\E/, 'and its message holds none of safe\'s words');
	like($error->detail, qr/permission denied \Q$said\E/, 'which are its detail');
	is($error->data_for('detail_exposure'), 'reveal', 'declared reveal, safe having been handed no secret');
	like($log, qr/\Q$said\E/, 'so the trace has what safe printed');
};

subtest 'a failed default target carries what safe said as its detail' => sub {
	my $said = fake_secret('target');
	local $ENV{FAKE_ERR} = "!! could not find target $said";
	local $ENV{FAKE_RC} = 1;
	my $error;
	my ($log, $err) = capture_trace { eval { Service::Vault->set_default($vault) }; $error = $@ };
	like(first_line($error), qr/Could not set default vault to fake: safe exited 1/, 'the error gives the exit code');
	unlike("$error", qr/\Q$said\E/, 'and its message holds none of safe\'s words');
	like($error->detail, qr/could not find target \Q$said\E/, 'which are its detail');
	is($error->data_for('detail_exposure'), 'reveal', 'declared reveal');
};

# A write hands safe the values, and safe echoes them when it succeeds and
# can quote them when it fails, so both are concealed: the words are the
# error's detail, the console's alone, and no log holds them.
subtest 'a failed write conceals what safe said' => sub {
	my $said = fake_secret('write');
	local $ENV{FAKE_OUT} = "password: $said";
	local $ENV{FAKE_ERR} = "!! permission denied writing $said";
	local $ENV{FAKE_RC} = 2;
	my $error;
	my ($log, $err) = capture_trace { eval { $vault->_write_batch('secret/fake', ["password=$said"], {}) }; $error = $@ };
	like(first_line($error), qr/Could not write secret\/fake to vault at https:\/\/10\.0\.0\.5: safe exited 2 \(permission denied\)/,
		'the error gives the exit code and the kind of failure');
	unlike("$error".$log.$err, qr/\Q$said\E/, 'and neither the message nor any log holds safe\'s words');
	like($error->detail, qr/permission denied writing \Q$said\E/, 'which are its detail');
	is($error->data_for('detail_exposure'), 'conceal', 'declared conceal');
};

# Upstream's two rows on _kv_curl are not here: the direct KV requests went
# with the network lock's rework, which writes through safe set.

done_testing;
