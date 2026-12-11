#!/usr/bin/env perl
# A deployment record no longer archives the pruned manifest.  The pruned
# manifest is the unpruned one with the Genesis-only top-level keys taken
# off, which can be done again whenever it is wanted, and the record keeps
# the unpruned one.  What cannot be done again after the fact is redacting a
# manifest, so a record keeps a redacted copy instead, where the manifest
# deployed was not entombed.
#
# These rows hold the reading side: a record with no pruned manifest still
# answers for one, pruned from its unpruned manifest by the environment's
# prunable keys, as the deploy prunes it; and a record that stores one, as
# every record written before this did, answers with what it stores.  The
# pruning is done by the spruce on PATH.
use strict;
use warnings;
use utf8;

use lib 't';
use lib 'lib';
use helper;
use Test::More;
use File::Temp qw/tempdir/;
use MIME::Base64 qw/encode_base64/;
use IO::Compress::Gzip;
use Archive::Tar;

use Genesis;
use Genesis::Env::Deployment;

$ENV{NOCOLOR} = 1;

my $dir = tempdir(CLEANUP => 1);

sub tarball {
	my (%files) = @_;
	my $tar = Archive::Tar->new;
	$tar->add_data($_, $files{$_}) for sort keys %files;
	my $compressed;
	open(my $fh, '>', \$compressed);
	$tar->write(IO::Compress::Gzip->new($fh, Level => 9, Append => 0, AutoClose => 1));
	return encode_base64($compressed);
}

# A record of an environment whose prunable keys are the ones given.
sub record {
	my (%o) = @_;
	my $env = Mock->new(
		name          => 'test-env',
		path          => sub { $dir },
		workpath      => sub { defined $_[1] ? "$dir/$_[1]" : $dir },
		prunable_keys => sub { @{$o{prunable} || [qw/meta params genesis kit exodus/]} },
	);
	return bless {
		env       => $env,
		timestamp => '20261211120000',
		data      => {action => 'deploy', result => 'success'},
		artifacts => {format => 'b64-gzipped', data => tarball(%{$o{files}})},
	}, 'Genesis::Env::Deployment';
}

my $UNPRUNED = <<'YAML';
---
genesis:
  env: test-env
kit:
  name: thing
meta:
  size: small
params:
  admin: operator
exodus:
  url: https://thing.example
name: test-env-thing
resource_pools:
- name: small
instance_groups:
- name: thing
  instances: 1
  jobs:
  - name: thing
    properties:
      password: in-the-clear
YAML

subtest 'a record with no pruned manifest answers for one' => sub {
	my $r = record(files => {
		'test-env-unpruned.yml' => $UNPRUNED,
		'test-env-output.log'   => "deployed\n",
	});
	ok($r->has_artifact('manifest'), 'it says it has the pruned manifest');
	ok((grep {$_ eq 'manifest'} $r->artifact_types), 'and lists it among its artifacts');

	my $manifest = load_yaml($r->artifact('manifest'));
	is_deeply([sort keys %$manifest], [qw/instance_groups name resource_pools/],
		'which is the unpruned manifest with the prunable keys taken off');
	is($manifest->{instance_groups}[0]{jobs}[0]{properties}{password}, 'in-the-clear',
		'and every other value as it was deployed');
	is(load_yaml($r->artifact('test-env.yml'))->{name}, 'test-env-thing',
		'by its file name as well as by its type');

	my $files = $r->extract_artifacts_to($dir, 'manifest', 'log');
	like($files->{manifest} // '', qr{/test-env\.yml\z}, 'it extracts under the name a stored one had');
	is_deeply(scalar(load_yaml(slurp($files->{manifest} // '/nonexistent'))), $manifest, 'with the same content');
	is(slurp($files->{log}), "deployed\n", 'beside the artifacts it does store');

	my ($details) = grep {$_->{type} eq 'manifest'} $r->details_for_artifacts;
	is($details->{filename}, 'test-env.yml', 'and describes it as one it holds');
	ok($details->{size}, 'with its size');
};

subtest 'it prunes by the environment\'s own keys' => sub {
	my $r = record(prunable => [qw/meta params genesis kit exodus resource_pools/],
		files => {'test-env-unpruned.yml' => $UNPRUNED});
	ok(!exists load_yaml($r->artifact('manifest'))->{resource_pools},
		'a director deployed by BOSH loses resource_pools');

	$r = record(files => {'test-env-unpruned.yml' => $UNPRUNED});
	ok(exists load_yaml($r->artifact('manifest'))->{resource_pools},
		'a create-env environment keeps them, as bosh create-env needs them');
};

subtest 'a record that stores a pruned manifest answers with it' => sub {
	my $stored = "---\nname: as-it-was-stored\n";
	my $r = record(files => {
		'test-env-unpruned.yml' => $UNPRUNED,
		'test-env.yml'          => $stored,
	});
	is($r->artifact('manifest'), $stored, 'what it stores, not a prune of the unpruned one');
};

subtest 'a record with neither has no pruned manifest' => sub {
	my $r = record(files => {'test-env-output.log' => "deployed\n"});
	ok(!$r->has_artifact('manifest'), 'it says so');
	ok(!(grep {$_ eq 'manifest'} $r->artifact_types), 'and does not list one');
};

done_testing;
