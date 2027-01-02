#!/usr/bin/env perl
# Service::Github->cli_token: the token the gh command line holds for a host,
# for a command an operator runs by hand and which must act as that operator.
#
# gh is whatever is first on the path, so each row puts a stand-in there that
# records what it was asked and answers as the row needs.  Where no gh is on
# the path nothing is run at all.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use TraceCapture;

use Test::More;

use Genesis;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

use_ok 'Service::Github' or BAIL_OUT('Service::Github does not load');

my $dir   = workdir('gh-cli');
my $asked = "$dir/asked";
mkdir "$dir/$_" for qw(bin empty);

# A gh that records its arguments and then runs the body it is given.
sub gh_that {
	my ($body) = @_;
	unlink $asked;
	put_file("$dir/bin/gh", 0755, "#!/bin/sh\nprintf '%s\\n' \"\$*\" >> '$asked'\n$body\n");
}
sub was_asked { -f $asked ? [split /\n/, get_file($asked)] : [] }

local $ENV{PATH} = "$dir/bin:/usr/bin:/bin";

subtest 'the token gh holds for the host' => sub {
	gh_that("printf '%s\\n' 'gho_theOperatorsOwn'");
	is(Service::Github->cli_token('github.example.com'), 'gho_theOperatorsOwn',
		'what gh prints is the token, less its newline');
	is_deeply(was_asked(), ['auth token --hostname github.example.com'],
		'and gh was asked once, for that host');

	gh_that("printf '%s\\n' 'gho_theDefaultHosts'");
	is(Service::Github->cli_token(), 'gho_theDefaultHosts', 'with no host, the one gh takes by default');
	is_deeply(was_asked(), ['auth token'], 'asked with no host');
};

subtest 'a gh with no token to give has none' => sub {
	gh_that("echo 'no oauth token found for github.example.com' >&2\nexit 1");
	is(Service::Github->cli_token('github.example.com'), undef, 'a gh that is not logged in answers none');

	gh_that("exit 0");
	is(Service::Github->cli_token('github.example.com'), undef, 'nor does one that succeeds and prints nothing');
};

subtest 'where there is no gh, nothing is run' => sub {
	unlink $asked;
	{
		local $ENV{PATH} = "$dir/empty";
		is(Service::Github->cli_token('github.example.com'), undef, 'with no gh on the path there is no token');
	}
	# With this gh passed over, the search goes on along the path, and a host
	# that has a gh of its own in /usr/bin would have it found and run.  The
	# path is this test's directory alone while its gh is one to pass over.
	local $ENV{PATH} = "$dir/bin";
	chmod 0644, "$dir/bin/gh";
	is(Service::Github->cli_token('github.example.com'), undef, 'a gh that cannot be executed is no gh');
	unlink "$dir/bin/gh";
	mkdir "$dir/bin/gh";
	is(Service::Github->cli_token('github.example.com'), undef, 'nor is a directory of that name');
	rmdir "$dir/bin/gh";
	is_deeply(was_asked(), [], 'and nothing was asked of anything');
};

# Whether there is a gh at all is asked apart from what it holds, so a caller
# can tell an operator to install it from telling them to log in.
subtest 'whether there is a gh to ask' => sub {
	gh_that("exit 1");
	is(Service::Github->cli_path, "$dir/bin/gh", 'the first gh on the path, whatever it would answer');
	is_deeply(was_asked(), [], 'found without being run');
	{
		local $ENV{PATH} = "$dir/empty:$dir/bin";
		is(Service::Github->cli_path, "$dir/bin/gh", 'looked for along the whole path');
		local $ENV{PATH} = "$dir/empty";
		is(Service::Github->cli_path, undef, 'none where no directory on the path holds one');
		local $ENV{PATH} = '';
		is(Service::Github->cli_path, undef, 'and none on an empty path');
	}
	# As above: nothing beyond this test's directory, or the host's own gh
	# is the answer.
	local $ENV{PATH} = "$dir/bin";
	chmod 0644, "$dir/bin/gh";
	is(Service::Github->cli_path, undef, 'a gh that cannot be executed is no gh');
	unlink "$dir/bin/gh";
};

subtest 'the token is kept out of the trace' => sub {
	my $token = fake_secret('gh-token');
	gh_that("printf '%s\\n' '$token'");
	my $got;
	my ($log, $stderr, $stdout) = capture_trace { $got = Service::Github->cli_token('github.example.com') };
	is($got, $token, 'the token is handed back');
	unlike("$log$stderr$stdout", qr/\Q$token\E/, 'and is in neither the trace nor on the terminal');
	# The trace lists a command's arguments one to a line.
	like($log, qr{/gh\b.*'auth'.*'token'}s, 'though the trace says gh was asked');
};

done_testing;
