#!/usr/bin/env perl
# Proves T574's terminal rule (D237): before a deploy fixes any secret, it
# refuses what fixing cannot supply.  A missing reference that no known
# secret writes is refused at a terminal and off one, since nothing defines
# it and so no one can be asked for it; a missing user-provided secret is
# refused only off a terminal, where no one can be asked.
#
# A spawned command never has a terminal, so the integration rows cannot
# reach the terminal half; here the terminal is answered for.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;

use Test::More;

use Genesis;
use Genesis::Exit;
require Genesis::Commands::Env;

{
	package Local::Env;
	sub new          {bless {fixes => $_[1]}, $_[0]}
	sub name         {'qa'}
	sub secret_fixes {$_[0]{fixes}}
}

my %UNKNOWN  = (path => 'harness/manual:value', kind => 'unknown', why => 'missing',
	prompt => 'no known secret has this path');
my %INVALID  = (path => 'harness/tls/ca:certficate', kind => 'invalid', why => 'missing',
	prompt => 'the kit secret at its path writes no such key');
my %PROVIDED = (path => 'harness/provided:token', why => 'missing', prompt => 'The harness token');

# The refusal's text and exit code, or nothing where the deploy goes on.
sub refusal {
	my ($terminal, %fixes) = @_;
	my @raised;
	no warnings 'redefine';
	local *Genesis::Commands::Env::in_controlling_terminal = sub {$terminal};
	local *Genesis::Commands::Env::bail = sub {push @raised, [@_]; die "refused\n"};
	eval {
		Genesis::Commands::Env::_refuse_unfixable_secrets(Local::Env->new({
			generate => [], rotate => [], provide => [], unknown => [], %fixes,
		}));
		1;
	};
	return unless @raised;
	my @args = @{$raised[0]};
	my $opts = ref($args[0]) eq 'HASH' ? shift(@args) : {};
	my ($format, @rest) = @args;
	return (sprintf($format, @rest), $opts->{exitcode});
}

for my $terminal (1, 0) {
	my $where = $terminal ? 'at a terminal' : 'off a terminal';

	subtest "an unknown and an invalid path are refused $where" => sub {
		my ($said, $exit) = refusal($terminal, unknown => [\%UNKNOWN, \%INVALID]);
		is($exit, Genesis::Exit::CONFIG, 'at CONFIG');
		like($said, qr/harness\/manual:value.*unknown path/, 'naming the unknown path as one');
		like($said, qr/harness\/tls\/ca:certficate.*invalid path.*writes no such key/,
			'and the invalid path as one, with why');
		unlike($said, qr/user-provided/, 'calling neither user-provided');
		unlike($said, qr/add-secrets/, 'and not sending the operator to add-secrets');
		like($said, qr/Nothing was changed/, 'and saying nothing was changed');
	};

	subtest "nothing unfixable is not refused $where" => sub {
		my ($said) = refusal($terminal, generate => [{path => 'harness/generated:password', why => 'missing'}]);
		is($said, undef, 'the deploy goes on to generate what it can');
	};
}

subtest 'a user-provided secret is refused off a terminal' => sub {
	my ($said, $exit) = refusal(0, provide => [\%PROVIDED]);
	is($exit, Genesis::Exit::CONFIG, 'at CONFIG');
	like($said, qr/1 user-provided secret is missing or invalid/, 'counted as user-provided');
	like($said, qr/harness\/provided:token.*The harness token/, 'named with its prompt');
	like($said, qr/add-secrets/, 'with the command that sets it');
};

subtest 'a user-provided secret is asked for at a terminal' => sub {
	my ($said) = refusal(1, provide => [\%PROVIDED]);
	is($said, undef, 'the deploy goes on, to prompt for it');
};

subtest 'an unknown path is refused first, apart from a user-provided secret' => sub {
	my ($said) = refusal(0, unknown => [\%UNKNOWN], provide => [\%PROVIDED]);
	like($said, qr/harness\/manual:value.*unknown path/, 'the unknown path is named');
	unlike($said, qr/1 user-provided secret is missing/, 'in a refusal of its own');
};

done_testing;
