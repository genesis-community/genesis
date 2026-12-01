#!/usr/bin/env perl
# Service::Github reads a user's public SSH keys from <host>/<user>.keys,
# which GitHub, GitLab and Gitea all serve, and keeps the lines that are
# public keys.
#
# These rows were once asked of the live services, by account name, in the
# integration tier, where a slow or refused answer failed a whole run that
# had nothing to do with them.  Here the request is answered by a stand-in
# for curl, so each row says what was asked and what came back.
use strict;
use warnings;

use lib 'lib';
use lib 't';

use Test::More;
use Test::Exception;

BEGIN {
	use_ok 'Service::Github';
}

# The stand-in for curl: it records each call and answers with the next
# response queued, as ($code, $message, $body).
my (@asked, @answers);
{
	no warnings 'redefine';
	*Service::Github::curl = sub {
		push @asked, [@_];
		my $answer = shift @answers
			or return (500, 'nothing was queued for this call', '');
		return @$answer;
	};
}
sub answer_with { @asked = (); @answers = ([@_]) }

# No credential of the developer's own is handed to the stand-in.
delete @ENV{qw/GITHUB_USER GITHUB_AUTH_TOKEN/};

my $RSA     = 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQC7example+key/material==';
my $ED25519 = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleKeyMaterial someone@laptop';

subtest 'the keys a host serves, less what is not a key' => sub {
	answer_with(200, 'OK', join("\n", $RSA, '', $ED25519, 'not a key at all', '   ', ''));
	my ($keys, $err) = Service::Github->new(domain => 'github.com')
		->get_user_ssh_keys('someone');

	is($err, undef, 'no error') or diag($err);
	is_deeply($keys, [$RSA, $ED25519], 'the two public keys, in order, and nothing else');
	is(scalar(@asked), 1, 'one request was made');
	is($asked[0][0], 'GET', 'a GET');
	is($asked[0][1], 'https://github.com/someone.keys', "of the user's .keys");
};

subtest 'the host is whichever one the client was made for' => sub {
	answer_with(200, 'OK', "$ED25519\n");
	my ($keys, $err) = Service::Github->new(domain => 'gitlab.example')
		->get_user_ssh_keys('someone');

	is($err, undef, 'no error') or diag($err);
	is_deeply($keys, [$ED25519], 'the key it served');
	is($asked[0][1], 'https://gitlab.example/someone.keys', 'asked of that host');
};

subtest 'a user with no keys has none, and that is no error' => sub {
	answer_with(200, 'OK', '');
	my ($keys, $err) = Service::Github->new->get_user_ssh_keys('someone');
	is($err, undef, 'no error') or diag($err);
	is_deeply($keys, [], 'an empty list');
};

subtest 'the tls setting chooses the scheme and the check' => sub {
	for my $row (
		['yes',  'https://github.com/someone.keys', 0],
		['skip', 'https://github.com/someone.keys', 1],
		['no',   'http://github.com/someone.keys',  0],
	) {
		my ($tls, $url, $unverified) = @$row;
		answer_with(200, 'OK', "$RSA\n");
		Service::Github->new(tls => $tls)->get_user_ssh_keys('someone');
		is($asked[0][1], $url, "tls $tls asks $url");
		is($asked[0][4] ? 1 : 0, $unverified,
			"tls $tls ".($unverified ? 'skips' : 'does not skip')." the certificate check");
	}
};

subtest 'what a host refuses comes back as words, not as keys' => sub {
	for my $row (
		[404, 'Not Found',   qr/^User 'someone' not found on github\.com$/],
		[403, 'Forbidden',   qr/^Rate limit exceeded \(HTTP 403\)/],
		[500, 'Server Error', qr/^HTTP Error 500: Server Error$/],
		[0,   'could not connect', qr/^HTTP Error 0: could not connect$/],
	) {
		my ($code, $message, $want) = @$row;
		answer_with($code, $message, '');
		my ($keys, $err) = Service::Github->new->get_user_ssh_keys('someone');
		is($keys, undef, "a $code gives no keys");
		like($err, $want, "and says why");
	}
};

subtest 'a name no host would have is refused before anything is asked' => sub {
	my $gh = Service::Github->new;
	for my $name ('invalid..username', '-leading', 'trailing-', 'double--hyphen',
			'has space', 'a' x 40) {
		answer_with(200, 'OK', "$RSA\n");
		throws_ok {$gh->get_user_ssh_keys($name)} qr/Invalid username format/,
			"'$name' is refused";
		is(scalar(@asked), 0, 'and no request was made');
	}
	for my $missing ('', undef) {
		answer_with(200, 'OK', "$RSA\n");
		throws_ok {$gh->get_user_ssh_keys($missing)} qr/Missing username/,
			(defined $missing ? 'an empty' : 'an undefined').' name is refused';
		is(scalar(@asked), 0, 'and no request was made');
	}

	answer_with(200, 'OK', "$RSA\n");
	lives_ok {$gh->get_user_ssh_keys('a' x 39)} 'a name of 39 characters is taken';
	lives_ok {
		answer_with(200, 'OK', "$RSA\n");
		$gh->get_user_ssh_keys('with-hyphens-1');
	} 'and one with single hyphens inside it';
};

subtest 'what counts as a public key' => sub {
	my $gh = Service::Github->new;
	my $body = 'AAAAB3NzaC1yc2EAAAADAQABAAABgQC7example+key/material';

	ok($gh->validate_ssh_key("$_ $body"), "a $_ key")
		for qw/ssh-rsa ssh-dss ssh-ed25519
		       ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521/;
	ok($gh->validate_ssh_key("ssh-rsa $body=="), 'one padded with =');
	ok($gh->validate_ssh_key("ssh-rsa $body someone\@laptop"), 'one with a comment after it');

	ok(!$gh->validate_ssh_key(undef), 'not an undefined value');
	ok(!$gh->validate_ssh_key(''), 'not an empty line');
	ok(!$gh->validate_ssh_key('ssh-rsa'), 'not a type with no key');
	ok(!$gh->validate_ssh_key("ssh-unknown $body"), 'not a type nobody knows');
	ok(!$gh->validate_ssh_key('ssh-rsa not*base64'), 'not a body that is not base64');
	ok(!$gh->validate_ssh_key("  ssh-rsa $body"), 'not one that starts with a space');
};

done_testing;
