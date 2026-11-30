#!/usr/bin/env perl
# Validating a stored secret hands its value to openssl or ssh-keygen.  A
# private key handed over as an argument is shown in the trace beside the
# command unless the argument is wrapped, so each validator wraps the key
# it passes.  What the tool prints back is a modulus, a certificate's text
# or a fingerprint, none of them secret, and is revealed.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Secret::RSA;
use Genesis::Secret::X509;

package FakePlan {
	sub new { bless {}, shift }
	sub store { $_[0] }
	sub base { '/secret/fake/env/' }
	sub store_data { {} }
	sub secrets { () }
}

package main;

my $dir = tempdir(CLEANUP => 1);
local $ENV{GENESIS_SKIP_SECRET_DEFINITION_VALIDATION} = 1;

system("openssl genrsa -out '$dir/rsa.key' 2048 >/dev/null 2>&1") == 0
	or plan skip_all => 'openssl could not generate a key';
system("openssl rsa -in '$dir/rsa.key' -pubout -out '$dir/rsa.pub' >/dev/null 2>&1") == 0 or die;
system("openssl req -x509 -new -key '$dir/rsa.key' -subj '/CN=validation.test' -days 2 ".
	"-out '$dir/cert.pem' >/dev/null 2>&1") == 0 or die;

my $private = Genesis::slurp("$dir/rsa.key");
my $public  = Genesis::slurp("$dir/rsa.pub");
my $cert    = Genesis::slurp("$dir/cert.pem");

# A line from the middle of the key's body, which nothing but the key holds.
my ($body) = (split /\n/, $private)[5];
ok(length($body // '') >= 40, 'the generated key has a body line to look for');

subtest 'an RSA validation keeps the private key out of the trace' => sub {
	my $secret = Genesis::Secret::RSA->new('path:key', size => 2048);
	$secret->set_value({private => $private, public => $public}, in_sync => 1);
	my ($log, @results);
	$log = capture_trace { @results = eval { $secret->_validate_value } };
	unlike($log, qr/\Q$body\E/, 'the private key is absent from the trace');
	like($log, qr/openssl rsa -noout -modulus/, 'the command is still traced');
	like($log, qr/Modulus=[0-9A-F]{64}/, 'and the modulus openssl printed is revealed');
};

subtest 'an X509 validation keeps the private key out of the trace' => sub {
	my $secret = Genesis::Secret::X509->new('path/cert', names => ['validation.test'], valid_for => '1y');
	# The validation asks its plan's store where the secrets live; the
	# certificate here is self-signed, so it asks for nothing else.
	$secret->{plan} = FakePlan->new;
	$secret->set_value({key => $private, certificate => $cert, combined => $cert.$private}, in_sync => 1);
	my $log = capture_trace { eval { $secret->_validate_value } };
	unlike($log, qr/\Q$body\E/, 'the private key is absent from the trace');
	like($log, qr/openssl rsa -in/, 'the command is still traced');
	like($log, qr/Subject:.*validation\.test/, 'and the certificate text openssl printed is revealed');
};

done_testing;
