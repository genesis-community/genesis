#!/usr/bin/env perl
# A kit may declare a service it provides only when a feature is on (D234).
#
# An entry of kit.yml's services list is a name, provided always, or a map
# from a feature to one service or a list of them:
#
#   services:
#   - director
#   - {openbao: vault}
#   - {something_else: [service1, service2]}
#
# The environment answers whether it provides a service, since the kit alone
# does not know the features.  A service declared by name is answered without
# resolving the features, so a kit that declares only names behaves as it
# always has, and one that declares nothing is still judged by its name.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use Test::Deep;

use Genesis;
use_ok 'Genesis::Kit';
use_ok 'Genesis::Env';

# A kit with the metadata it is given, and no files behind it.
package TestKit {
	our @ISA = ('Genesis::Kit');
	sub new {my ($class, %o) = @_; bless {%o}, $class}
	sub metadata {$_[0]{meta}}
	sub name {$_[0]{name} // 'test'}
	sub id {$_[0]{id} // 'test/1.0.0'}
}
package main;

my @DECLARED = ('director', {openbao => 'vault'}, {something_else => ['service1', 'service2']});

subtest 'what a kit provides, with the features that are on' => sub {
	my $kit = TestKit->new(meta => {services => [@DECLARED]});
	cmp_deeply([$kit->services], ['director'], 'with no feature named, the services declared by name');
	cmp_deeply([$kit->services('openbao')], ['director', 'vault'], 'with a feature on, its service too');
	cmp_deeply([$kit->services('something_else')], ['director', 'service1', 'service2'],
		'a feature may bring a list of services');
	cmp_deeply([$kit->services('other', 'openbao', 'something_else')],
		['director', 'vault', 'service1', 'service2'], 'each in the order declared');

	my $twice = TestKit->new(meta => {services => ['vault', {ha => 'vault'}, {ha => ['vault', 'consul']}]});
	cmp_deeply([$twice->services('ha')], ['vault', 'consul'], 'and a service named twice is listed once');

	my $asked = 0;
	cmp_deeply([$kit->services(sub {$asked++; ('openbao')})], ['director', 'vault'],
		'the features may be given as code');
	is($asked, 1, 'run once');
	cmp_deeply([TestKit->new(meta => {services => ['director', 'vault']})->services(sub {die "features resolved\n"})],
		['director', 'vault'], 'and not run at all for a kit that declares only names');

	cmp_deeply([TestKit->new(meta => {services => 'vault'})->services], ['vault'],
		'a single name in place of a list is still read');
	cmp_deeply([TestKit->new(meta => {})->services('openbao')], [], 'and a kit that declares none provides none');
};

subtest 'whether a kit provides one service' => sub {
	my $kit = TestKit->new(meta => {services => [@DECLARED]});
	ok($kit->provides_service('director'), 'one declared by name');
	ok($kit->provides_service('director', sub {die "features resolved\n"}),
		'without asking for the features');
	ok(!$kit->provides_service('vault'), 'not one behind a feature, with no features given');
	ok(!$kit->provides_service('vault', ['bosh-init']), 'nor with the feature off');
	ok($kit->provides_service('vault', ['bosh-init', 'openbao']), 'but with it on');
	ok($kit->provides_service('service2', ['something_else']), 'and one from a list');

	my $asked = 0;
	ok($kit->provides_service('vault', sub {$asked++; ('openbao')}), 'the features may be given as code');
	is($asked, 1, 'run once');
	ok(!$kit->provides_service('nothing-declares-this', sub {$asked++; ('openbao')}), 'a service no entry names');
	is($asked, 1, 'is answered without asking for the features');
};

subtest "a kit that declares services is taken at its word" => sub {
	my $kit = TestKit->new(name => 'vault', meta => {name => 'vault', services => [{ha => 'vault'}]});
	ok(!$kit->provides_service('vault', []), "a kit named vault whose vault is behind a feature that is off");
	ok($kit->provides_service('vault', ['ha']), 'provides it with the feature on');

	my $bosh = TestKit->new(id => 'bosh/5.0.0', meta => {services => [{openbao => 'vault'}]});
	ok(!$bosh->provides_service('director', []), "nor is a bosh kit a director where it declares services and not that one");
};

subtest 'a kit that declares none is judged by its name, as before' => sub {
	ok(TestKit->new(name => 'vault', meta => {name => 'vault'})->provides_service('vault'), 'a kit named vault');
	ok(TestKit->new(id => 'bosh/5.0.0', meta => {})->provides_service('director'), 'a bosh kit');
	ok(TestKit->new(meta => {is_bosh_director => 1})->provides_service('director'), 'one flagged a director');
	ok(!TestKit->new(meta => {})->provides_service('vault'), 'and no other');
};

subtest 'the environment answers with its own features' => sub {
	my $kit = TestKit->new(meta => {services => [@DECLARED]});
	my $env = bless {name => 'lab'}, 'Genesis::Env';
	my @features = ('aws');
	my $resolved = 0;
	no warnings qw/redefine once/;
	local *Genesis::Env::kit      = sub {$kit};
	local *Genesis::Env::features = sub {$resolved++; @features};

	ok($env->is_bosh_director, 'a director by name');
	is($resolved, 0, 'known without resolving the features');
	ok(!$env->provides_service('vault'), 'no vault with the feature off');
	@features = ('aws', 'openbao');
	ok($env->provides_service('vault'), 'a vault with it on');
	ok($resolved >= 2, 'by the features the environment resolves');
};

subtest 'the exodus data names the services provided with the features on' => sub {
	my $workdir = helper::workdir('services-by-feature');
	my $kit = TestKit->new(meta => {name => 'bosh', version => '5.0.0', services => [@DECLARED]});
	my $env = bless {name => 'lab'}, 'Genesis::Env';
	my @features = ('aws');
	no warnings qw/redefine once/;
	local *Genesis::Kit::is_dev = sub {0};
	local *Genesis::Env::kit = sub {$kit};
	local *Genesis::Env::features = sub {@features};
	local *Genesis::Env::type = sub {'bosh'};
	local *Genesis::Env::workpath = sub {"$workdir/$_[1]"};
	local *Genesis::Env::use_create_env = sub {1};
	local *Genesis::Env::lookup = sub {'lab'};
	local *Genesis::Env::is_ocfp = sub {0};
	local *Genesis::Env::is_bosh_director = sub {1};
	local *Genesis::Env::env_vault_slug = sub {'x'};
	local *Genesis::Env::secrets_mount = sub {'x'};
	local *Genesis::Env::secrets_slug = sub {'x'};
	local *Genesis::Env::secrets_base = sub {'x'};
	local *Genesis::Env::exodus_mount = sub {'x'};
	local *Genesis::Env::exodus_slug = sub {'x'};
	local *Genesis::Env::exodus_base = sub {'x'};
	local *Genesis::Env::ci_mount = sub {'x'};
	local *Genesis::Env::iaas = sub {'x'};
	local *Genesis::Env::scale = sub {'x'};

	like(slurp($env->_cap_yaml_file), qr/^  services:\s+director$/m, 'the service declared by name alone, with the feature off');
	@features = ('aws', 'openbao');
	like(slurp($env->_cap_yaml_file), qr/^  services:\s+director,vault$/m, 'and the feature\'s service with it on');
};

done_testing;
