#!/usr/bin/env perl
# Which files last_deployed_manifest hands a create-env deploy, read from the
# place exodus's base data names (D231): a record that started at dated, the
# .genesis/manifests copies whose SHA-1 is manifest_sha1, from the working
# tree or from control, or exodus's own manifest.  An older record is never
# taken for the last deploy, a deploy whose files are nowhere found refuses
# rather than build a second director, and a failed attempt from before the
# last deploy is not recovered.  The environment around the lookup is
# stubbed: its records, exodus base data, working tree, work directory and
# control's copies.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Mock;
use Test::More;
use Test::Exception;
use File::Temp qw/tempdir/;
use Time::Piece;
use Digest::SHA qw/sha1_hex/;

use Genesis;
use_ok 'Genesis::Env';
use_ok 'Genesis::Env::Deployment';
use_ok 'Genesis::Env::DeploymentManager';

my $workdir = tempdir(CLEANUP => 1);
my $n = 0;

my $DATED = '2026-03-04 05:06:07 +0000';
# A deploy's copy in .genesis/manifests, as a deploy writes it.
my $COPY  = "---\ngenesis:\n  env: lab\nname: lab\n";
my $OLDER = "---\ngenesis:\n  env: lab\nname: older\n";

# record - a deploy record in the shape Genesis writes one, artifacts on disk
sub record {
	my (%opts) = @_;
	my $dir = "$workdir/record-" . ++$n;
	mkdir_or_fail($dir);
	my %artifacts;
	for my $type (keys %{$opts{artifacts} // {}}) {
		my $file = $type eq 'manifest' ? "$dir/lab.yml" : "$dir/lab-$type." . ($type eq 'state' ? 'json' : 'yml');
		mkfile_or_fail($file, $opts{artifacts}{$type});
		$artifacts{$type} = $file;
	}
	return bless {
		env => Mock->new(name => 'lab'),
		timestamp => $opts{timestamp},
		data => {
			action  => 'deploy',
			result  => $opts{result} // 'success',
			started => Time::Piece->strptime($opts{started}, EXODUS_TIME_FORMAT),
			reason  => 'testing',
			user    => {shell => '/bin/bash'},
			manifest => {type => 'redacted', sha2 => 'abc123'},
		},
		artifacts => %artifacts ? {format => 'local-file-hash', data => \%artifacts} : undef,
	}, 'Genesis::Env::Deployment';
}

package StubTop {
	sub new {my ($class, %o) = @_; bless {%o}, $class}
	sub control_manifest_copies {
		my ($self) = @_;
		return {%{$self->{copies}}} if $self->{copies};
		return wantarray ? (undef, 'origin/control at 1234567890 holds no .genesis/manifests/lab.yml') : undef;
	}
}

# with_env - run $code against a stubbed environment
sub with_env {
	my ($opts, $code) = @_;
	my $root = "$workdir/env-" . ++$n;
	mkdir_or_fail("$root/repo/.genesis/manifests");
	mkdir_or_fail("$root/work");
	mkfile_or_fail("$root/repo/.genesis/manifests/$_", $opts->{tree}{$_}) for keys %{$opts->{tree} // {}};
	my $top = StubTop->new(copies => $opts->{control});
	my $env = bless {name => 'lab'}, 'Genesis::Env';
	my $records = $opts->{records} // [];

	no warnings qw/redefine once/;
	local *Genesis::Env::notify         = sub {};
	local *Genesis::Env::manifest_store = sub {'exodus'};
	local *Genesis::Env::use_create_env = sub {1};
	local *Genesis::Env::deployments    = sub {bless {__all_deployments => $records}, 'Genesis::Env::DeploymentManager'};
	local *Genesis::Env::exodus_lookup  = sub {$opts->{exodus}{$_[1]} // $_[2]};
	local *Genesis::Env::path           = sub {$_[1] ? "$root/repo/$_[1]" : "$root/repo"};
	local *Genesis::Env::workpath       = sub {$_[1] ? "$root/work/$_[1]" : "$root/work"};
	local *Genesis::Env::top            = sub {$top};
	return $code->($env, $root);
}

sub lookup {
	my (%opts) = @_;
	return with_env(\%opts, sub {
		my ($env, $root) = @_;
		my $found = $env->last_deployed_manifest(files => 1, contents => 1);
		return ($found, $root);
	});
}

my $older_record = sub {
	record(timestamp => '20260201100000', started => '2026-02-01 10:00:00 +0000',
		artifacts => {manifest => $OLDER, state => '{"vm":"i-older"}'});
};

subtest 'with no dated deploy in exodus, the newest record stands in, as before' => sub {
	plan tests => 2;
	my ($found) = lookup(records => [$older_record->()]);
	is($found->{manifest}{data}, $OLDER, "the newest record's manifest");
	is($found->{state}{data}, '{"vm":"i-older"}', 'and its state');
};

subtest "the last deploy's copies on control are used, not an older record" => sub {
	plan tests => 6;
	my ($found, $root) = lookup(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($COPY), manifest_type => 'redacted'},
		records => [$older_record->()],
		control => {manifest => $COPY, state => '{"vm":"i-last"}', store => "---\ns: 1\n",
		            commit => 'a' x 40, ref => 'origin/control'},
	);
	is($found->{errors}, undef, 'no error');
	is($found->{manifest}{data}, $COPY, "the manifest is control's copy");
	is($found->{state}{data}, '{"vm":"i-last"}', 'and so is the state');
	is($found->{store}{data}, "---\ns: 1\n", 'and the store');
	like($found->{state}{path}, qr{^\Q$root\E/work/}, 'written under the work directory');
	ok(!-e "$root/repo/.genesis/manifests/lab.yml", 'and the working tree is left alone');
};

subtest "the working tree's matching copies are used where they are" => sub {
	plan tests => 2;
	my ($found, $root) = lookup(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($COPY)},
		records => [$older_record->()],
		tree    => {'lab.yml' => $COPY, 'lab-state.json' => '{"vm":"i-tree"}'},
	);
	is($found->{state}{data}, '{"vm":"i-tree"}', "the working tree's state");
	is($found->{state}{path}, "$root/repo/.genesis/manifests/lab-state.json", 'read in place');
};

subtest 'the record that started at dated is used' => sub {
	plan tests => 2;
	my $last = record(timestamp => '20260304050607', started => $DATED,
		artifacts => {manifest => $COPY, state => '{"vm":"i-record"}'});
	my ($found) = lookup(
		exodus  => {dated => $DATED},
		records => [$last, $older_record->()],
	);
	is($found->{source}, 'exodus-deployments', 'from the deployment records');
	is($found->{state}{data}, '{"vm":"i-record"}', "that record's state");
};

subtest 'nothing matching gives no files, and says where it looked' => sub {
	plan tests => 4;
	my ($found) = lookup(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($COPY)},
		records => [$older_record->()],
		tree    => {'lab.yml' => "---\nname: stale\n", 'lab-state.json' => '{"vm":"i-stale"}'},
	);
	ok($found->{not_found}, 'no previous manifest');
	ok(!exists $found->{state}, "not the older record's state, and not the stale copy's");
	like(join("\n", @{$found->{unmatched}}), qr{origin/control}, 'it names control among where it looked');
	like(join("\n", @{$found->{errors}}), qr/not found/, 'and says so');
};

subtest 'a create-env deploy refuses when the last deploy is nowhere found' => sub {
	plan tests => 3;
	my $state_file = "$workdir/given-state.json";
	mkfile_or_fail($state_file, '{}');
	my $deploy = sub {
		my (%opts) = @_;
		my $env = bless {name => 'lab', deployment_state => {}}, 'Genesis::Env';
		no warnings qw/redefine once/;
		local *Genesis::Env::last_deployed_manifest = sub {
			{not_found => 1, unmatched => ['no deployment record started at then', 'origin/control holds no copy']}
		};
		local *Genesis::Env::_recovered_create_env_state = sub {$opts{recovered} // {}};
		local *Genesis::Env::_cleanup_and_bail = sub {shift; die sprintf(shift, @_)."\n"};
		local *Genesis::Env::_last_manifest_integrity_issue = sub {die "past the refusal\n"};
		$env->_deploy_create_env(%{$opts{args} // {}});
	};
	throws_ok {$deploy->()} qr/second director.*origin\/control holds no copy/s,
		'it refuses, naming where it looked';
	throws_ok {$deploy->(args => {'STATE-FILE-PATH' => $state_file})} qr/past the refusal/,
		'a state file given by hand goes on';
	throws_ok {$deploy->(recovered => {state => $state_file})} qr/past the refusal/,
		"a failed attempt's recovered state goes on";
};

subtest 'a failed attempt from before the last deploy is not recovered' => sub {
	plan tests => 2;
	my $failed = record(timestamp => '20260201100000', started => '2026-02-01 10:00:00 +0000',
		result => 'failed', artifacts => {state => '{"vm":"i-failed"}'});
	my $recovered = with_env({exodus => {dated => $DATED}, records => [$failed]}, sub {
		local *Genesis::Env::manifest_store = sub {'exodus'};
		$_[0]->_recovered_create_env_state;
	});
	is_deeply($recovered, {}, 'its state is older than the last deploy, so it is passed over');

	my $newer = record(timestamp => '20260405060000', started => '2026-04-05 06:00:00 +0000',
		result => 'failed', artifacts => {state => '{"vm":"i-newer"}'});
	$recovered = with_env({exodus => {dated => $DATED}, records => [$newer]}, sub {
		$_[0]->_recovered_create_env_state;
	});
	is(slurp($recovered->{state}), '{"vm":"i-newer"}', 'one after it is recovered');
};

done_testing;
