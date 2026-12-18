#!/usr/bin/env perl
# The gate that decides whether a deploy touches its own secrets vault.
#
# _pre_deploy fetches the unseal keys and records the vault's nodes only when
# this returns true, so a gate that misses a self-hosted vault switches off
# every unseal step after the deploy, and one that dies aborts the deploy
# before BOSH runs.  It used to pass every address through IPv4->address,
# which died on a hostname or IPv6 target and compared a range as its first
# address only.  These cases go through the gate itself.
use strict;
use warnings;
no warnings 'once';

use lib 't';
use lib 'lib';
use helper;

use Test::More;
use Test::Exception;

use_ok 'Genesis::Env';
use Genesis;

{
	package Test::GateVault;
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub url { $_[0]->{url} }
	sub initialized { 1 }
	sub query { return ($_[0]->{status_out} // '', 0, '') }
	# The env asks the vault for its nodes, and the real method reads them
	# from the status this stand-in gives.
	sub nodes { require Service::Vault; Service::Vault::nodes(@_) }
}
{
	package Test::GateKit;
	sub new { my ($c, @s) = @_; bless {services => {map {$_ => 1} @s}}, $c }
	sub provides_service { $_[0]->{services}{$_[1]} }
}

our $VARIABLE_LOOKUPS;

sub gate_for {
	my (%opts) = @_;
	my $env = bless {
		__vault => Test::GateVault->new(%{$opts{vault}}),
		__kit   => Test::GateKit->new(@{$opts{services} // ['vault']}),
		__igs   => $opts{instance_groups},
	}, 'Genesis::Env';
	my %dns = %{$opts{dns} // {}};
	no warnings 'redefine';
	local *Genesis::Env::vault  = sub { $_[0]->{__vault} };
	local *Genesis::Env::kit    = sub { $_[0]->{__kit} };
	local *Genesis::Env::lookup = sub { $opts{explicit} };
	$VARIABLE_LOOKUPS = 0;
	local *Genesis::Env::manifest_lookup = sub {
		my ($self, $key, $default) = @_;
		return $self->{__igs} unless $key =~ /^bosh-variables\.(.+)$/;
		$VARIABLE_LOOKUPS++;
		return exists $opts{bosh_vars}{$1} ? $opts{bosh_vars}{$1} : $default;
	};
	return $env->_secrets_vault_cluster_nodes if $opts{nodes};
	my $real_resolve = \&Genesis::Env::_resolve_host_addresses;
	local *Genesis::Env::_resolve_host_addresses = sub {
		my ($self, $host) = @_;
		return @{$dns{$host}} if $dns{$host};
		return $real_resolve->($self, $host) if defined(Genesis::Env::_canonical_ip($host));
		return ();
	};
	return $env->_deployment_may_affect_secrets_vault;
}

sub openbao { return [{name => 'openbao', instances => 3, networks => [{name => 'default', static_ips => [@_]}]}] }

is gate_for(
	vault => {url => 'https://10.0.0.5', status_out => "https://10.0.0.5 is unsealed\n"},
	instance_groups => openbao(qw/10.0.0.5 10.0.0.6 10.0.0.7/),
), 1, 'an IP target on one of the static IPs: the deploy touches its own vault';

my $rc;
lives_ok {
	$rc = gate_for(
		vault => {url => 'https://openbao.bosh', status_out => "https://openbao.bosh is unsealed\n"},
		dns => {'openbao.bosh' => ['10.0.0.6']},
		instance_groups => openbao(qw/10.0.0.5 10.0.0.6 10.0.0.7/),
	);
} 'a hostname target does not abort the deploy';
is $rc, 1, 'and is matched through the addresses it resolves to';

lives_ok {
	$rc = gate_for(
		vault => {url => 'https://[fd00::5]:8200', status_out => "https://[fd00::5]:8200 is unsealed\n"},
		instance_groups => openbao(qw/fd00:0::5 fd00::6 fd00::7/),
	);
} 'an IPv6 target does not abort the deploy';
is $rc, 1, 'and matches a static IP spelled differently';

is gate_for(
	vault => {url => 'https://10.0.0.6', status_out => "https://10.0.0.6 is unsealed\n"},
	instance_groups => openbao('10.0.0.5 - 10.0.0.7'),
), 1, 'a target in the middle of a static IP range is matched';

is gate_for(
	vault => {url => 'https://10.1.0.5', status_out => "https://10.1.0.5 is unsealed\n"},
	instance_groups => openbao(qw/10.0.0.5 10.0.0.6 10.0.0.7/),
), 0, 'a vault kit deploying some other vault: not self-hosted';

lives_ok {
	$rc = gate_for(
		vault => {url => 'https://nowhere.invalid', status_out => ''},
		instance_groups => openbao(qw/10.0.0.5 10.0.0.6 10.0.0.7/),
	);
} 'a hostname that does not resolve does not abort the deploy';
is $rc, 0, 'and is not taken for the deployment';

is gate_for(
	explicit => 0,
	vault => {url => 'https://10.0.0.5', status_out => "https://10.0.0.5 is unsealed\n"},
	instance_groups => openbao(qw/10.0.0.5 10.0.0.6 10.0.0.7/),
), 0, 'genesis.unseal_vault_after_deploy still overrides the check';

# A kit may write a static IP as a BOSH variable, as the bosh kit writes its
# director's, ((internal_ip)).  The gate compared the vault's address with
# that text, so a director hosting its own vault was never matched (D235).
my $director = [{name => 'bosh', instances => 1, networks => [{name => 'default', static_ips => ['((internal_ip))']}]}];
my @self_hosted = (vault => {url => 'https://10.0.0.6:8200', status_out => "https://10.0.0.6:8200 is unsealed\n"});

is gate_for(@self_hosted, instance_groups => $director, bosh_vars => {internal_ip => '10.0.0.6'}),
	1, 'a static IP given as a BOSH variable is matched by the value the variable holds';

is gate_for(@self_hosted, instance_groups => $director, bosh_vars => {internal_ip => '10.9.9.9'}),
	0, 'a variable holding another address is not the vault';

lives_ok {
	$rc = gate_for(@self_hosted, instance_groups => $director, bosh_vars => {other => '10.0.0.6'});
} 'a variable the environment does not define does not abort the deploy';
is $rc, 0, 'and matches nothing';

lives_ok {
	$rc = gate_for(@self_hosted, instance_groups => $director, bosh_vars => {internal_ip => {not => 'an address'}});
} 'nor does a variable that holds something other than a value';
is $rc, 0, 'which matches nothing';

is gate_for(@self_hosted, instance_groups => $director, bosh_vars => {internal_ip => '((static))', static => '10.0.0.6'}),
	1, 'a variable that holds another variable is followed';

lives_ok {
	$rc = gate_for(@self_hosted, instance_groups => $director, bosh_vars => {internal_ip => '((internal_ip))'});
} 'a variable that holds itself does not hang the deploy';
is $rc, 0, 'and matches nothing';

is gate_for(@self_hosted, bosh_vars => {first => '10.0.0.5', last => '10.0.0.7'},
	instance_groups => [{name => 'openbao', instances => 3, networks => [{name => 'default', static_ips => ['((first)) - ((last))']}]}]),
	1, 'a range whose ends are variables is matched';

is gate_for(@self_hosted, instance_groups => openbao(qw/10.0.0.5 10.0.0.6/), bosh_vars => {internal_ip => '10.0.0.6'}),
	1, 'static IPs given as addresses are matched as before';
is $VARIABLE_LOOKUPS, 0, 'without looking any variable up';

is_deeply [gate_for(@self_hosted, nodes => 1, instance_groups => $director, bosh_vars => {internal_ip => '10.0.0.6'})],
	['10.0.0.6:8200'], "and the vault's nodes are found by the same values after the deploy";

done_testing;
