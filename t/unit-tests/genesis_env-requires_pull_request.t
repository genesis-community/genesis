#!/usr/bin/env perl
# Proves the reading behind the CODEOWNERS delivery.
# Genesis::Env::requires_pull_request answers whether deliveries to an
# environment arrive as pull requests, and answers as the pipeline's topology
# does for the same value.  The integration rows pass a YAML true and the
# string 'true' alone, so the ways of saying no are pinned here.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;

use Test::More;

use Genesis;
use Genesis::Env;
use Genesis::CI::Compiler::ASTBuilder;
use JSON::PP;

# An environment that answers one key, since the reading is all that is asked.
{
	package StubEnv;
	our @ISA = ('Genesis::Env');
	sub lookup {
		my ($self, $key, $default) = @_;
		die "asked for $key, not the key under test\n"
			unless $key eq 'genesis.pipeline.require_pr';
		return exists $self->{said} ? $self->{said} : $default;
	}
}

sub reads { bless({@_ ? (said => $_[0]) : ()}, 'StubEnv')->requires_pull_request }

# What a YAML file's own true and false load as.
my $loaded = load_yaml("yes_it_does: true\nno_it_does_not: false\n");

subtest 'the ways of saying no' => sub {
	is(reads(), 0, 'no key at all');
	is(reads(undef), 0, 'a key with no value');
	is(reads(''), 0, 'an empty value');
	is(reads($_), 0, "'$_'") for qw/false FALSE False no No NO 0/;
	is(reads($loaded->{no_it_does_not}), 0, 'a YAML false, as the file loads it');
	is(reads(JSON::PP::false), 0, 'a JSON false');
	is(reads({}), 0, 'a map, which says nothing');
	is(reads([]), 0, 'a list, which says nothing');
};

subtest 'the ways of saying yes' => sub {
	is(reads($_), 1, "'$_'") for qw/true TRUE yes 1 on/;
	is(reads($loaded->{yes_it_does}), 1, 'a YAML true, as the file loads it');
	is(reads(JSON::PP::true), 1, 'a JSON true');
};

# The topology decides which branches the apply protects and which deliveries
# go by pull request, so a value the two read differently would put the file
# on a branch that takes direct pushes, or leave it off one that does not.
subtest 'it answers as the topology does' => sub {
	for my $said (undef, '', qw/false FALSE no 0 true yes 1 on/,
			$loaded->{yes_it_does}, $loaded->{no_it_does_not}) {
		my $shown = defined($said) ? "'$said'" : 'undef';
		is(reads($said), Genesis::CI::Compiler::ASTBuilder::_truthy($said),
			"$shown reads alike in both");
	}
};

done_testing;
