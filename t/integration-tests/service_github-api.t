#!/usr/bin/env perl
# Service::Github against the live services, for whoever asks for it.
#
# Everything this file checks is checked without a network elsewhere: the
# key lookup in t/unit-tests/service_github-user_keys.t, and the API methods
# in t/unit-tests/service_github-mocked.t, each against a stand-in for curl.
# What is left here is the one thing a stand-in cannot say, which is whether
# the real services still answer the way the stand-ins do.
#
# It used to run on every full run, by account name, and a slow or refused
# answer from a service failed a run that had nothing to do with it.  So it
# runs only when asked:
#
#   GENESIS_TEST_LIVE_SERVICES=1 prove -l t/integration-tests/service_github-api.t
#
# and it names no account.  A key lookup is made for the user named in
# GENESIS_TEST_GITHUB_USER, and in GENESIS_TEST_GITLAB_USER for GitLab, and
# is skipped where neither is given.  A host that cannot be reached skips its
# rows and says so; it fails nothing.
use strict;
use warnings;

use lib 'lib';
use lib 't';

use Test::More;
use Test::Exception;

BEGIN {
	plan skip_all => 'live services are asked only with GENESIS_TEST_LIVE_SERVICES=1'
		unless $ENV{GENESIS_TEST_LIVE_SERVICES};
	use_ok 'Service::Github';
}

# Whether a host answers at all, so that one which does not skips its rows.
sub reachable {
	my ($host) = @_;
	return system('curl', '-s', '-o', '/dev/null', '--max-time', '10', "https://$host/") == 0;
}

# The keys a host serves for a user, with the error printed where there is one.
sub keys_served {
	my ($client, $user, $where) = @_;
	my ($keys, $err) = $client->get_user_ssh_keys($user);
	ok(!$err, "no error fetching the keys from $where") or diag("$where answered: $err");
	isa_ok($keys, 'ARRAY', 'what came back') or return;
	ok(scalar(@$keys) > 0, "found at least one key on $where");
	ok(!(grep {!$client->validate_ssh_key($_)} @$keys), 'and every one is a public key');
	return;
}

subtest 'a user\'s keys from GitHub' => sub {
	my $user = $ENV{GENESIS_TEST_GITHUB_USER}
		or plan skip_all => 'no user named in GENESIS_TEST_GITHUB_USER';
	plan skip_all => 'github.com cannot be reached' unless reachable('github.com');

	keys_served(Service::Github->new(domain => 'github.com'), $user, 'github.com');
};

subtest 'a user\'s keys from GitLab' => sub {
	my $user = $ENV{GENESIS_TEST_GITLAB_USER}
		or plan skip_all => 'no user named in GENESIS_TEST_GITLAB_USER';
	plan skip_all => 'gitlab.com cannot be reached' unless reachable('gitlab.com');

	# A GitHub token in the shell is GitHub's, and is not sent to GitLab.
	local @ENV{qw/GITHUB_USER GITHUB_AUTH_TOKEN/};
	keys_served(Service::Github->new(domain => 'gitlab.com'), $user, 'gitlab.com');
};

subtest 'a user GitHub does not have' => sub {
	plan skip_all => 'github.com cannot be reached' unless reachable('github.com');

	my ($keys, $err) = Service::Github->new(domain => 'github.com')
		->get_user_ssh_keys('no-such-user-'.join('', map {int rand 10} 1 .. 12));
	ok($err, 'an error comes back');
	ok(!$keys, 'and no keys');
	like($err // '', qr/not found/i, 'saying the user was not found') or diag("github.com answered: $err");
};

subtest 'the default organisation\'s repositories' => sub {
	plan skip_all => 'api.github.com cannot be reached' unless reachable('api.github.com');

	my $gh    = Service::Github->new;
	my $repos = eval {$gh->repos()};
	plan skip_all => "api.github.com would not list them: $@" unless $repos;

	isa_ok($repos, 'ARRAY', 'what repos() returns');
	ok(scalar(@$repos) > 0, 'at least one repository');
	ok(exists $repos->[0]{name}, 'each with a name');

	my $kits = $gh->repo_names(qr/-genesis-kit$/);
	ok(scalar(@$kits) > 0, 'some of them kits');
	ok(!(grep {$_ !~ /-genesis-kit$/} @$kits), 'and the filter kept only those');
};

subtest 'an organisation GitHub does not have' => sub {
	plan skip_all => 'api.github.com cannot be reached' unless reachable('api.github.com');

	my ($code, $status) = Service::Github
		->new(org => 'no-such-org-'.join('', map {int rand 10} 1 .. 12))->check();
	ok($code != 200, 'check() does not answer 200') or diag("api.github.com answered: $code");
	ok(defined($status), 'and says why');
};

done_testing;
