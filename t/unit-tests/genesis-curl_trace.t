#!perl
# Genesis::curl hands curl the credential and the request body, and keeps both
# out of the trace.  The trace was written for debugging before tokens and
# webhook URLs went through it, and nothing looked at what it recorded, so a
# GitHub token reached a world-readable trace log on every call that sent one.
use strict;
use warnings;
use lib 't';
use helper;
use File::Temp qw/tempfile tempdir/;
use Test::More;

use Genesis;
use Genesis::Log;

my $SECRET_TOKEN = 'ghp_harnesstokenvalue0123456789';
my $SECRET_PASS  = 'harness-password-value';
my $SECRET_BODY  = 'webhook_token=harness-body-secret';

# A curl that records what it was handed and answers as GitHub would: 200
# and an empty object, unless a row asks for another status, a body, a
# cookie, or a curl that fails without an answer.
my $bin = tempdir(CLEANUP => 1);
my $handed = "$bin/handed";
helper::put_file("$bin/curl", 0755, join("\n",
	'#!/bin/sh',
	"printf '%s\\n' \"\$@\" > '$handed'",
	'if [ -n "$FAKE_CURL_ERR" ]; then echo "$FAKE_CURL_ERR" >&2; exit 6; fi',
	'status="$FAKE_STATUS"; [ -n "$status" ] || status="200 OK"',
	'body="$FAKE_BODY"; [ -n "$body" ] || body="{}"',
	'printf \'HTTP/1.1 %s\r\n\' "$status" >&2',
	'[ -n "$FAKE_COOKIE" ] && printf \'Set-Cookie: %s\r\n\' "$FAKE_COOKIE" >&2',
	'printf \'\r\n\' >&2',
	'echo "$body"', ''));
local $ENV{PATH} = "$bin:$ENV{PATH}";

sub traced {
	my (@args) = @_;
	$Genesis::Log::Logger = undef;
	my $logger = Genesis::Log->new();
	my (undef, $file) = tempfile(UNLINK => 1, SUFFIX => '.log');
	$logger->configure_log($file, level => 'TRACE');
	$Genesis::Log::Logger = $logger;
	my ($code) = Genesis::curl(@args);
	return ($code, Genesis::slurp($file), Genesis::slurp($handed));
}

subtest 'a bearer token and a body are handed to curl and kept out of the trace' => sub {
	my ($code, $trace, $sent) = traced('POST', 'https://api.example.test/repos/o/r/hooks', {},
		qq({"config":{"url":"https://ci.example.test/check?$SECRET_BODY"}}), 0, "Bearer $SECRET_TOKEN");
	is($code, 200, 'the call is answered');
	like($sent, qr/\Q$SECRET_TOKEN\E/, 'curl is handed the token');
	like($sent, qr/\Q$SECRET_BODY\E/, 'and the body');
	ok(length $trace, 'the call is traced');
	unlike($trace, qr/\Q$SECRET_TOKEN\E/, 'but the trace carries no token');
	unlike($trace, qr/\Q$SECRET_BODY\E/, 'and no body');
};

subtest 'GENESIS_TRACE_SECRETS traces them on purpose, and says so' => sub {
	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	my ($code, $trace) = traced('POST', 'https://api.example.test/repos/o/r/hooks', {},
		qq({"config":{"url":"https://ci.example.test/check?$SECRET_BODY"}}), 0, "Bearer $SECRET_TOKEN");
	like($trace, qr/\Q$SECRET_TOKEN\E/, 'the token is traced');
	like($trace, qr/\Q$SECRET_BODY\E/, 'and the body');
	like($trace, qr/GENESIS_TRACE_SECRETS.*secrets/is, 'with a warning that secrets are being traced');
};

subtest 'GENESIS_DEV_MODE, a superset of GENESIS_TRACE_SECRETS, traces them too' => sub {
	local $ENV{GENESIS_TRACE_SECRETS};
	local $ENV{GENESIS_DEV_MODE} = 1;
	my ($code, $trace) = traced('POST', 'https://api.example.test/repos/o/r/hooks', {},
		undef, 0, "Bearer $SECRET_TOKEN");
	like($trace, qr/\Q$SECRET_TOKEN\E/, 'the token is traced');
};

subtest 'user and password credentials are kept out of the trace' => sub {
	my ($code, $trace, $sent) = traced('GET', 'https://api.example.test/user', {},
		undef, 0, "someone:$SECRET_PASS");
	like($sent, qr/\Q$SECRET_PASS\E/, 'curl is handed the password');
	unlike($trace, qr/\Q$SECRET_PASS\E/, 'and the trace carries none of it');
};

# curl() builds the command, so curl() says what of the answer is traced.
# What curl printed is concealed in run(), and curl() then traces what is
# safe: the status, each header by name, and the size of the body.  A body
# that answers a request that worked stays out, since it can be large and
# can carry a token.  The body of a refusal is where the API says why, so
# that is traced, and so is curl's own word when no answer came at all.
subtest 'the body of a request that worked stays out of the trace' => sub {
	local $ENV{FAKE_BODY} = '{"config":{"url":"marker-in-a-good-answer"}}';
	local $ENV{FAKE_COOKIE} = 'session=marker-in-a-cookie';
	my ($code, $trace) = traced('GET', 'https://api.example.test/repos/o/r/hooks');
	is($code, 200, 'the call is answered');
	unlike($trace, qr/marker-in-a-good-answer/, 'the trace holds none of the body');
	like($trace, qr/response body: 44 bytes/, 'and says how large it was');
	unlike($trace, qr/marker-in-a-cookie/, 'a header outside the visible few is traced by name alone');
	like($trace, qr/Set-Cookie: <redacted:\d+ bytes>/, 'with its size');
};

subtest 'the body of a refusal is traced, since it says why' => sub {
	local $ENV{FAKE_STATUS} = '422 Unprocessable Entity';
	local $ENV{FAKE_BODY} = '{"message":"Validation Failed","errors":[{"field":"head","code":"invalid"}],"see":"https://someone:'.$SECRET_PASS.'@docs.example.test/x"}';
	my ($code, $trace) = traced('POST', 'https://api.example.test/repos/o/r/pulls', {}, '{"head":"x"}');
	is($code, 422, 'the refusal is answered with its status');
	like($trace, qr/"message":"Validation Failed"/, 'the trace holds what the API said');
	like($trace, qr/"field":"head","code":"invalid"/, 'down to the field it refused');
	unlike($trace, qr/\Q$SECRET_PASS\E/, 'scrubbed, as every entry is, of a credential in a URL');
};

subtest 'a curl that got no answer has its own word in the trace' => sub {
	local $ENV{FAKE_CURL_ERR} = 'curl: (6) Could not resolve host: api.example.test';
	my ($code, $trace) = traced('GET', 'https://api.example.test/user');
	is($code, 599, 'the call is reported as not answered');
	like($trace, qr/curl: \(6\) Could not resolve host: api\.example\.test/, 'and the trace says why, in curl\'s words');
};

done_testing;
