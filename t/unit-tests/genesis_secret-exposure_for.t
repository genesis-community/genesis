#!/usr/bin/env perl
# Each secret type assembles the safe command that adds, rotates, or removes
# its secret, so each type says what that command may expose, and the plan
# hands both to the vault.  A command that has safe generate the secret, or
# remove it, is handed no secret and prints none.  One that is handed the
# value prints it back, and one that issues a certificate can quote it when
# it fails.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use Test::More;

use Genesis;
require Genesis::Secret;
require "Genesis/Secret/$_.pm" for qw(Random SSH RSA DHParams X509 UUID UserProvided);

my %reveal  = (output => 'reveal');
my %conceal = (output => 'conceal');
my %issue   = (on_success => 'reveal', on_failure => 'conceal');

my @rows = (
	# type           add        rotate     remove
	['Random',       \%reveal,  \%reveal,  \%reveal],
	['SSH',          \%reveal,  \%reveal,  \%reveal],
	['RSA',          \%reveal,  \%reveal,  \%reveal],
	['DHParams',     \%reveal,  \%reveal,  \%reveal],
	['X509',         \%issue,   \%issue,   \%reveal],
	['UUID',         \%conceal, \%conceal, \%reveal],
	['UserProvided', \%conceal, \%conceal, \%reveal],
);

for my $row (@rows) {
	my ($type, @want) = @$row;
	my $secret = bless({}, "Genesis::Secret::$type");
	for my $action (qw/add rotate remove/) {
		my $want = shift @want;
		is_deeply({$secret->exposure_for($action)}, $want,
			sprintf("%s %s: %s", $type, $action, join(', ', map {"$_ $want->{$_}"} sort keys %$want)));
	}
}

done_testing;
