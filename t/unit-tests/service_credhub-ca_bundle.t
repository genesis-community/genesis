#!/usr/bin/env perl
# The CA bundle Genesis hands the credhub CLI is two values from a director's
# exodus record, ca_cert and credhub_ca_cert, one after the other.
#
# They were joined with nothing between them.  A ca_cert that did not end in
# a newline, as one edited by hand to add a chain can, left
#
#   -----END CERTIFICATE----------BEGIN CERTIFICATE-----
#
# on one line.  The credhub CLI reads past that without a word, takes neither
# certificate around it, and then refuses the server as signed by an unknown
# authority.  BOSH is given ca_cert alone, so only CredHub broke.
#
# These rows hold the bundle to one newline between its parts and no blank
# lines, however the parts end, at the function and at both places that
# build it.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Test::More;

use Genesis;
use_ok 'Service::Credhub';
use_ok 'Genesis::Env';

$ENV{NOCOLOR} = 1;

sub cert {"-----BEGIN CERTIFICATE-----\n$_[0]\n-----END CERTIFICATE-----"}
my ($BOSH, $CHAIN, $CREDHUB) = map {cert($_)} qw(bosh-ca added-chain credhub-ca);

subtest 'the bundle is its parts, one certificate line per line' => sub {
	plan tests => 9;
	my $bundle = \&Service::Credhub::ca_bundle;

	is($bundle->("$BOSH\n", "$CREDHUB\n"), "$BOSH\n$CREDHUB\n",
		'two parts that each end in a newline are joined as they are');
	is($bundle->($BOSH, $CREDHUB), "$BOSH\n$CREDHUB\n",
		'a part with no final newline is given one');
	is($bundle->("$BOSH\n\n$CHAIN", "$CREDHUB\n"), "$BOSH\n$CHAIN\n$CREDHUB\n",
		'and so is one edited to add a chain after a blank line');
	is($bundle->("$BOSH\n\n\n", "$CREDHUB\n\n"), "$BOSH\n$CREDHUB\n",
		'a part that ends in several newlines keeps one');
	is($bundle->("\n\n$BOSH\n \t\n$CHAIN\n", "$CREDHUB\n"), "$BOSH\n$CHAIN\n$CREDHUB\n",
		'blank and whitespace-only lines are left out, wherever they are');
	is($bundle->("$BOSH\r\n\r\n$CHAIN\r\n", "$CREDHUB\n"), "$BOSH\r\n$CHAIN\n$CREDHUB\n",
		'a blank line that ends in a carriage return is left out, and no other line is altered');
	is($bundle->(undef, "$CREDHUB\n"), "$CREDHUB\n", 'a missing part leaves the other alone');
	is($bundle->("$BOSH\n", ''), "$BOSH\n", 'and so does an empty one');
	is($bundle->(undef, " \n"), '', 'nothing at all is an empty bundle');
};

subtest 'a CredHub found through its director gets a sound bundle' => sub {
	plan tests => 3;
	my $found = sub {
		my ($ca_cert) = @_;
		my $exodus = {
			credhub_url      => 'https://10.0.0.10:8844',
			credhub_username => 'credhub-admin',
			credhub_password => 'exodus-password',
			credhub_ca_cert  => "$CREDHUB\n",
			(defined($ca_cert) ? (ca_cert => $ca_cert) : ()),
		};
		my $vault = Mock->new(name => 'test-vault', get => sub {$exodus});
		my $bosh  = Mock->new(alias => 'test-bosh', exodus_vault => $vault, exodus_path => 'secret/exodus/test/bosh');
		my @warned;
		local $SIG{__WARN__} = sub {push @warned, @_};
		my $credhub = Service::Credhub->from_bosh($bosh);
		return ($credhub->env->{CREDHUB_CA_CERT}, \@warned);
	};

	my ($ca) = $found->("$BOSH\n\n$CHAIN");
	is($ca, "$BOSH\n$CHAIN\n$CREDHUB\n",
		'a director CA with a blank line and no final newline is joined to CredHub\'s whole');

	($ca, my $warned) = $found->(undef);
	is($ca, "$CREDHUB\n", 'a record with no director CA gives CredHub\'s alone');
	is_deeply($warned, [], 'and warns of nothing');
};

# What credhub_connection_env asks of an environment, answering the director's
# exodus record with the CA it was built with.
{
	package BundleEnv;
	our @ISA = ('Genesis::Env');
	sub new { my ($class, %opts) = @_; return bless {%opts}, $class }
	sub name            { 'qa' }
	sub type            { 'doomsday' }
	sub deployment_slug { 'qa/doomsday' }
	sub exodus_mount    { '/secret/exodus/' }
	sub secrets_mount   { '/secret/' }
	sub lookup          { return $_[1][0] eq 'genesis.credhub_env' ? ('qa', 'genesis.env') : (undef, undef) }
	sub vault           { $_[0] }
	sub read_flattened_secret {
		return {
			credhub_url => 'https://credhub', credhub_username => 'u', credhub_password => 'p',
			%{$_[0]{record}},
		};
	}
}

subtest 'and so do an environment\'s own commands and its hooks' => sub {
	plan tests => 3;
	my $exported = sub {
		my %conn = BundleEnv->new(record => {@_})->credhub_connection_env;
		return $conn{CREDHUB_CA_CERT};
	};
	is($exported->(ca_cert => "$BOSH\n", credhub_ca_cert => "$CREDHUB\n"), "$BOSH\n$CREDHUB\n",
		'a pair that each end in a newline is exported as it always was');
	is($exported->(ca_cert => "$BOSH\n\n$CHAIN", credhub_ca_cert => "$CREDHUB\n"), "$BOSH\n$CHAIN\n$CREDHUB\n",
		'a director CA with a blank line and no final newline is joined to CredHub\'s whole');
	is($exported->(credhub_ca_cert => $CREDHUB), "$CREDHUB\n",
		'and a record with no director CA exports CredHub\'s alone');
};

done_testing;
