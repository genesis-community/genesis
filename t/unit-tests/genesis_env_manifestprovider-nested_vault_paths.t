#!/usr/bin/env perl
# A manifest may read a secret whose vault path is itself built from another
# secret's value: a kit reads the base path another deployment keeps its
# clients under from that deployment's exodus, then reads a client's secret
# beneath it.
#
# spruce lists a manifest's vault paths without asking vault for anything, so
# it has no value to build such a path from.  spruce puts the word REDACTED
# where the value belongs, and graft puts the inner secret's own path in angle
# brackets.  Neither is a path vault holds, and a deploy's record, which reads
# every listed path, stopped on one after the deploy itself had passed.
#
# vault_paths() now reads the inner secret and lists the path it gives.  Every
# manifest here is walked by whichever spruce is first on PATH; the rows hold
# under both.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Env::ManifestProvider;

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 999;

my $spruce = do { chomp(my $s = `which spruce 2>/dev/null`); $s };
plan skip_all => 'spruce not found in PATH' unless $spruce && -x $spruce;

my $dir = tempdir(CLEANUP => 1);

# A vault that holds what it is given, remembers what it was asked for, and
# can be told to fail on a path as a vault that cannot be reached does.
package FakeVault {
	sub new { my ($c, %o) = @_; bless {held => {}, asked => [], %o}, $c }
	sub get {
		my ($self, $path) = @_;
		push @{$self->{asked}}, $path;
		die "Could not read $path from vault: connection refused\n"
			if $self->{unreachable} && $path =~ $self->{unreachable};
		return $self->{held}{$path};
	}
}

package FakeEnv {
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub name { 'fake-env' }
	sub path { $_[0]{root} }
	sub workpath { $_[0]{root} }
	sub get_environment_variables { () }
	sub vault { $_[0]{vault} // die "this environment's vault was not expected to be asked\n" }
}

package main;

sub provider {
	my (%held) = @_;
	my $vault = FakeVault->new(held => {%held});
	my $env = FakeEnv->new(root => $dir, vault => $vault);
	return (bless({env => $env}, 'Genesis::Env::ManifestProvider'), $vault);
}

my $n = 0;
sub manifest {
	my ($yaml) = @_;
	my $file = sprintf('%s/manifest-%d.yml', $dir, ++$n);
	put_file($file, 0644, $yaml);
	return $file;
}

# No row may leave a path vault could not hold in what is listed.
sub no_placeholder {
	my ($paths, $name) = @_;
	my @left = grep {/REDACTED|[<>]|__genesis/} keys %$paths;
	is_deeply(\@left, [], $name) or diag explain $paths;
}

my $BASE  = '/secret/exodus/lab/bosh:vault_base';
my $WHOLE = '/secret/exodus/lab/bosh:vaulted_uaa_clients';

subtest 'a path built from another secret is listed as the path it is' => sub {
	my ($provider, $vault) = provider(
		$BASE  => 'secret/lab/bosh',
		$WHOLE => 'secret/lab/bosh/uaa/clients/nozzle:secret',
	);
	my $paths = $provider->vault_paths(file => manifest(<<'YAML'));
meta:
  src:   "secret/exodus/lab/bosh:"
  base:  (( vault meta.src "vault_base" ))
  whole: (( vault meta.src "vaulted_uaa_clients" ))
  via:   (( grab meta.base ))
  admin: (( vault "secret/lab/monitor/admin:password" ))
instance_groups:
- name: monitor
  jobs:
  - name: exporter
    properties:
      under:   (( vault meta.base "/uaa/clients/monitor:secret" ))
      whole:   (( vault meta.whole ))
      grabbed: (( vault meta.via "/uaa/clients/other:secret" ))
      admin:   (( grab meta.admin ))
YAML

	is_deeply(
		$paths->{'/secret/lab/bosh/uaa/clients/monitor:secret'},
		['instance_groups.monitor.jobs.exporter.properties.under'],
		'a path under a base another secret holds is listed under that base, with where it is read'
	) or diag explain $paths;
	is_deeply(
		$paths->{'/secret/lab/bosh/uaa/clients/nozzle:secret'},
		['instance_groups.monitor.jobs.exporter.properties.whole'],
		'a path that is another secret\'s whole value is listed as that value'
	) or diag explain $paths;
	is_deeply(
		$paths->{'/secret/lab/bosh/uaa/clients/other:secret'},
		['instance_groups.monitor.jobs.exporter.properties.grabbed'],
		'a base that reaches the lookup through a grab is followed'
	) or diag explain $paths;
	no_placeholder($paths, 'nothing listed holds the place of a value');

	is_deeply(
		[sort keys %$paths],
		[sort $BASE, $WHOLE, '/secret/lab/monitor/admin:password',
			'/secret/lab/bosh/uaa/clients/monitor:secret',
			'/secret/lab/bosh/uaa/clients/nozzle:secret',
			'/secret/lab/bosh/uaa/clients/other:secret'],
		'the paths read directly are listed as before, beside the three that were built'
	);
	is_deeply(
		[sort @{$vault->{asked}}], [sort $BASE, $WHOLE],
		'vault is asked for the secrets a path is built from, once each, and for no other'
	) or diag explain $vault->{asked};

	done_testing;
};

subtest 'a secret a path is built from is found inside a named list' => sub {
	my ($provider, $vault) = provider('/secret/exodus/lab/cf:vault_base' => '/secret/lab/cf');
	my $paths = $provider->vault_paths(file => manifest(<<'YAML'));
instance_groups:
- name: monitor
  jobs:
  - name: exporter
    properties:
      base:   (( vault "secret/exodus/lab/cf:vault_base" ))
      client: (( vault instance_groups.monitor.jobs.exporter.properties.base "/uaa/clients/nozzle:secret" ))
YAML

	ok(
		exists $paths->{'/secret/lab/cf/uaa/clients/nozzle:secret'},
		'the path is built from a secret read in a job of a named instance group'
	) or diag explain $paths;
	no_placeholder($paths, 'nothing listed holds the place of a value');

	done_testing;
};

subtest 'a path built from a secret whose own path is built is followed down' => sub {
	my ($provider, $vault) = provider(
		'/secret/exodus/lab/bosh:vault_base' => 'secret/lab/bosh',
		'/secret/lab/bosh/pointers:clients'  => 'secret/lab/elsewhere/clients',
	);
	my $paths = $provider->vault_paths(file => manifest(<<'YAML'));
meta:
  base:    (( vault "secret/exodus/lab/bosh:vault_base" ))
  clients: (( vault meta.base "/pointers:clients" ))
properties:
  secret: (( vault meta.clients "/monitor:secret" ))
YAML

	is_deeply(
		[sort keys %$paths],
		[sort '/secret/exodus/lab/bosh:vault_base', '/secret/lab/bosh/pointers:clients',
			'/secret/lab/elsewhere/clients/monitor:secret'],
		'each path is listed as the one before it gives it'
	) or diag explain $paths;

	done_testing;
};

subtest 'a path that cannot be built is left out, and said' => sub {
	my ($provider, $vault) = provider();   # the vault holds nothing
	my $file = manifest(<<'YAML');
meta:
  base: (( vault "secret/exodus/lab/bosh:vault_base" ))
properties:
  secret: (( vault meta.base "/uaa/clients/monitor:secret" ))
YAML

	my $paths;
	my (undef, $stderr) = capture_trace { $paths = $provider->vault_paths(file => $file) };
	is_deeply(
		[sort keys %$paths], ['/secret/exodus/lab/bosh:vault_base'],
		'only the secret the path would be built from is listed'
	) or diag explain $paths;
	like(
		$stderr, qr{properties\.secret.*/secret/exodus/lab/bosh:vault_base}s,
		'what is said names where the secret is read and the secret its path waits on'
	);

	(undef, $stderr) = capture_trace { $paths = $provider->vault_paths(file => $file, notify => 0) };
	is_deeply([sort keys %$paths], ['/secret/exodus/lab/bosh:vault_base'], 'the same is listed for a quiet caller');
	unlike($stderr, qr/properties\.secret/, 'and nothing is said to the terminal');

	done_testing;
};

subtest 'a vault that cannot be read is not taken for one that holds nothing' => sub {
	my ($provider, $vault) = provider();
	$vault->{unreachable} = qr/vault_base/;
	my $paths = eval { $provider->vault_paths(file => manifest(<<'YAML')) };
meta:
  base: (( vault "secret/exodus/lab/bosh:vault_base" ))
properties:
  secret: (( vault meta.base "/uaa/clients/monitor:secret" ))
YAML

	is($paths, undef, 'no list is returned');
	like($@, qr{Could not read /secret/exodus/lab/bosh:vault_base}, 'the failed read is raised, naming a path vault could hold');

	done_testing;
};

subtest 'a manifest with no built path asks vault for nothing' => sub {
	my $env = FakeEnv->new(root => $dir);   # asking it for a vault dies
	my $provider = bless({env => $env}, 'Genesis::Env::ManifestProvider');
	my $paths = eval { $provider->vault_paths(file => manifest(<<'YAML')) };
meta:
  base: secret/lab/monitor
properties:
  password: (( vault meta.base "/admin:password" ))
YAML

	is($@, '', 'the list is made without a vault');
	is_deeply([sort keys %{$paths || {}}], ['/secret/lab/monitor/admin:password'], 'and holds the one path');

	done_testing;
};

done_testing;
