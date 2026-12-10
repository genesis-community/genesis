#!perl
# An environment can say which CPI its workloads run under.
#
# The stemcell check asks for a stemcell under each CPI the environment's
# availability zones use, and it learns an AZ's CPI from the cloud config as
# the manifest carries it, or from what an OCFP director advertises.  Where
# neither says, the AZ was put under the director's default CPI, and only a
# stemcell uploaded with no CPI name answers for that.  A director whose one
# CPI is named, with its stemcells uploaded under that name, then failed the
# check for every environment whose AZs Genesis could not map, and nothing in
# an environment file could say otherwise.  bosh-configs.cpi.name says it.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;

use Test::More;
use JSON::PP;

use Genesis;
use_ok 'Genesis::Config';
provide_rc();
use_ok 'Genesis::Top';
use_ok 'Genesis::Env';
require Service::BOSH::Director;
require Service::BOSH::Stemcell;

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

my $top = make_top(name => 'cpi-stated', no_vault => 1);
$top->link_dev_kit('t/src/simple');

sub make_env {
	my ($name, $extra) = @_;
	put_file($top->path("$name.yml"), <<"EOF2");
---
kit:
  name:    dev
  version: latest
  features: []
genesis:
  env: $name
@{[$extra // '']}
EOF2
	return $top->load_env($name);
}

# Runs $code with what the environment's workloads use stubbed: the AZs its
# instance groups name, the cloud config's AZs as the manifest carries them,
# the stemcells its manifest asks for and the rows the director lists.
sub with_workloads {
	my ($env, %given) = @_;
	no warnings qw(redefine once);
	local *Genesis::Env::instance_group_azs = sub { @{$given{azs} || []} };
	local *Genesis::Env::manifest_lookup = sub {
		my ($self, $key, $default) = @_;
		return $given{cloud_azs} // [] if $key eq 'azs';
		return $default;
	};
	# What the director advertises as its own default CPI, where a row has
	# it advertise one.
	local *Genesis::Env::director_exodus_lookup = sub {
		my ($self, $key) = @_;
		return $key eq 'default_cpi_config' ? $given{director_default} : undef;
	};
	local *Genesis::Env::use_create_env = sub { 0 };
	local *Genesis::Env::iaas = sub { 'openstack' };
	local *Genesis::Env::partial_manifest_lookup = sub {
		my ($self, $key, $default) = @_;
		return $given{stemcells} if $key eq 'stemcells';
		return $default;
	};
	my $json = JSON::PP->new->encode({Tables => [{Rows => $given{rows} || []}]});
	local *Service::BOSH::Director::execute = sub { ($json, 0, '') };
	local *Genesis::Env::bosh = sub { bless {}, 'Service::BOSH::Director' };
	local *Service::BOSH::Stemcell::find = sub { undef };
	return $given{code}->();
}

my $stated = "bosh-configs:\n  cpi:\n    name: lab-openstack\n";

subtest 'the name an environment states' => sub {
	is(make_env('says-nothing')->stated_cpi_name, undef, 'an environment that states none has none');
	is(make_env('says-one', $stated)->stated_cpi_name, 'lab-openstack', 'one that states a name has it');
	is(make_env('says-blank', "bosh-configs:\n  cpi:\n    name: ''\n")->stated_cpi_name, undef,
		'an empty name is none');
	is(make_env('says-list', "bosh-configs:\n  cpi:\n    name: [a, b]\n")->stated_cpi_name, undef,
		'and so is anything that is not a name');

	# With CPIs turned on for the environment and no name given, the name
	# is the environment's own.
	is(make_env('on-unnamed', "bosh-configs:\n  cpi:\n    enabled: true\n")->stated_cpi_name, 'on-unnamed',
		'one that turns CPIs on and gives no name is taken to mean its own');
	is(make_env('on-named', "bosh-configs:\n  cpi:\n    enabled: true\n    name: lab-openstack\n")->stated_cpi_name,
		'lab-openstack', 'a name given beside it is the name');
	is(make_env('off-unnamed', "bosh-configs:\n  cpi:\n    enabled: false\n")->stated_cpi_name, undef,
		'and one that turns them off states none');
};

subtest 'which CPI an AZ is put under' => sub {
	my $silent = make_env('map-silent');
	my $named  = make_env('map-named', $stated);
	my @cloud  = ({name => 'z1'}, {name => 'z2', cpi => 'other-cpi'});

	is_deeply(with_workloads($silent, azs => ['z1'], cloud_azs => \@cloud, code => sub { $silent->cpi_az_map }),
		{'<default>' => ['z1']},
		'with no name stated, an AZ the cloud config gives no CPI is the director\'s default, as before');
	is_deeply(with_workloads($named, azs => ['z1'], cloud_azs => \@cloud, code => sub { $named->cpi_az_map }),
		{'lab-openstack' => ['z1']},
		'with a name stated, it is under that name');
	is_deeply(with_workloads($named, azs => ['z1', 'z2'], cloud_azs => \@cloud, code => sub { $named->cpi_az_map }),
		{'lab-openstack' => ['z1'], 'other-cpi' => ['z2']},
		'an AZ the cloud config does give a CPI keeps the one it was given');
	is_deeply(with_workloads($named, azs => ['z9'], cloud_azs => [], code => sub { $named->cpi_az_map }),
		{'lab-openstack' => ['z9']},
		'and an AZ no cloud config Genesis can see declares is under the stated name too');

	my $on = make_env('map-on', "bosh-configs:\n  cpi:\n    enabled: true\n");
	is_deeply(with_workloads($on, azs => ['z1', 'z2'], cloud_azs => \@cloud, code => sub { $on->cpi_az_map }),
		{'map-on' => ['z1'], 'other-cpi' => ['z2']},
		'with CPIs turned on and no name given, such an AZ is under the environment\'s own name');
};

# The report: a director with one CPI, named, and its stemcell uploaded under
# that name, the only way bosh uploads one there.
subtest 'the stemcell check asks under the stated name' => sub {
	my @asked = ({alias => 'default', os => 'ubuntu-jammy', version => '1.517'});
	my @rows  = ({name => 'bosh-openstack-kvm-ubuntu-jammy-go_agent', os => 'ubuntu-jammy',
		version => '1.517*', cpi => 'lab-openstack'});

	my $silent = make_env('check-silent');
	my @status = with_workloads($silent, azs => ['z1'], cloud_azs => [], stemcells => \@asked, rows => \@rows,
		code => sub { $silent->_get_stemcell_status(1) });
	is($status[0]{cpi}, '<default>', 'with no name stated the stemcell is asked for under the default CPI');
	ok(!$status[0]{found}, 'and is missing, being uploaded under a name');

	my $named = make_env('check-named', $stated);
	@status = with_workloads($named, azs => ['z1'], cloud_azs => [], stemcells => \@asked, rows => \@rows,
		code => sub { $named->_get_stemcell_status(1) });
	is($status[0]{cpi}, 'lab-openstack', 'with the name stated it is asked for under that name');
	ok($status[0]{found}, 'and found');

	# An environment whose manifest names no AZ at all.
	@status = with_workloads($named, azs => [], cloud_azs => [], stemcells => \@asked, rows => \@rows,
		code => sub { $named->_get_stemcell_status(1) });
	is($status[0]{cpi}, 'lab-openstack', 'with no AZ in the manifest, the stated name is still the one asked under');
	ok($status[0]{found}, 'and the stemcell is found');

	@status = with_workloads($named, azs => ['z1'], cloud_azs => [], stemcells => \@asked,
		rows => [{%{$rows[0]}, cpi => ''}],
		code => sub { $named->_get_stemcell_status(1) });
	ok(!$status[0]{found}, 'a stemcell uploaded with no CPI name does not answer for a stated one');

	# CPIs turned on, no name given, no AZ in the manifest: the director's
	# advertised default is what was asked under, and still is.  The
	# environment's own name is asked under where the director advertises
	# none, which was a check under no name at all.
	my $on = make_env('check-on', "bosh-configs:\n  cpi:\n    enabled: true\n");
	@status = with_workloads($on, azs => [], cloud_azs => [], stemcells => \@asked, rows => \@rows,
		director_default => 'lab-openstack',
		code => sub { $on->_get_stemcell_status(1) });
	is($status[0]{cpi}, 'lab-openstack',
		'with no AZ and no name given, the CPI the director advertises is still the one asked under');
	@status = with_workloads($on, azs => [], cloud_azs => [], stemcells => \@asked, rows => \@rows,
		code => sub { $on->_get_stemcell_status(1) });
	is($status[0]{cpi}, 'check-on', 'and the environment\'s own name where the director advertises none');
};

done_testing;
