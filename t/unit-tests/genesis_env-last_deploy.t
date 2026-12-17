#!/usr/bin/env perl
# Proves D231's rule for which deploy was last.  Exodus's base data says so,
# whatever the manifest store is set to now: a deployment record is the last
# deploy's when it started at exodus's dated, and a .genesis/manifests copy is
# when its SHA-1 is exodus's manifest_sha1, read from the working tree where
# one there matches and otherwise from control as committed.  Exodus's own
# manifest stands in when neither does.  Nothing older and nothing empty is
# ever offered in their place.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use File::Temp qw/tempdir/;
use Time::Piece;
use Digest::SHA qw/sha1_hex/;

use Genesis;
use_ok 'Genesis::Env';
use_ok 'Genesis::Env::Deployment';
use_ok 'Genesis::Env::DeploymentManager';

my $workdir = tempdir(CLEANUP => 1);

my $DATED    = '2026-03-04 05:06:07 +0000';
my $MANIFEST = "---\nname: lab\n";

sub record {
	my (%opts) = @_;
	return bless {
		timestamp => $opts{timestamp},
		data => {
			action  => $opts{action} // 'deploy',
			result  => $opts{result} // 'success',
			started => Time::Piece->strptime($opts{started}, EXODUS_TIME_FORMAT),
			($opts{type} ? (manifest => {type => $opts{type}}) : ()),
		},
	}, 'Genesis::Env::Deployment';
}

sub manager {
	return bless {__all_deployments => [@_]}, 'Genesis::Env::DeploymentManager';
}

package StubTop {
	sub new {my ($class, %o) = @_; bless {%o, asked => 0}, $class}
	sub control_manifest_copies {
		my ($self) = @_;
		$self->{asked}++;
		return $self->{copies} if $self->{copies};
		return wantarray ? (undef, 'origin/control at 1234567890 holds no .genesis/manifests/lab.yml') : undef;
	}
}

# last_deploy_with - the answer, for records, exodus base data, copies on disk and on control
sub last_deploy_with {
	my (%opts) = @_;
	my $repo = "$workdir/repo-" . int(rand(1e9));
	mkdir_or_fail("$repo/.genesis/manifests") ;
	mkfile_or_fail("$repo/.genesis/manifests/$_", $opts{tree}{$_}) for keys %{$opts{tree} // {}};
	my $top = StubTop->new(copies => $opts{control});
	my $env = bless {name => 'lab'}, 'Genesis::Env';

	no warnings qw/redefine once/;
	local *Genesis::Env::deployments   = sub {manager(@{$opts{records} // []})};
	local *Genesis::Env::exodus_lookup = sub {$opts{exodus}{$_[1]} // $_[2]};
	local *Genesis::Env::path          = sub {$_[1] ? "$repo/$_[1]" : $repo};
	local *Genesis::Env::top           = sub {$top};
	my ($found, $why) = $env->last_deploy;
	# The type asks last_deploy again; the rows count control's reads of the first.
	my $asked = $top->{asked};
	my $type  = $env->last_deployed_manifest_type;
	$top->{asked} = $asked;
	return ($found, $why, $top, $type);
}

subtest 'exodus naming no deploy says nothing about which was last' => sub {
	plan tests => 2;
	my ($found, $why) = last_deploy_with(records => [record(timestamp => '20260304050607', started => $DATED)]);
	is($found, undef, 'no answer');
	like($why, qr/dated/, 'because exodus records no dated deploy');
};

subtest 'the record that started at dated is the last deploy' => sub {
	plan tests => 3;
	my $last = record(timestamp => '20260304050607', started => $DATED);
	my ($found) = last_deploy_with(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($MANIFEST)},
		records => [
			record(timestamp => '20260405060000', started => '2026-04-05 06:00:00 +0000', result => 'failed'),
			$last,
			record(timestamp => '20260201100000', started => '2026-02-01 10:00:00 +0000'),
		],
		tree => {'lab.yml' => $MANIFEST},
	);
	is($found->{source}, 'record', 'it comes from a record');
	is($found->{record}, $last, 'the one that started at dated, not a newer failure or an older success');
	is($found->{dated}, $DATED, 'and says when');
};

subtest "an older record is never the last deploy; control's matching copy is" => sub {
	plan tests => 5;
	my ($found, undef, $top) = last_deploy_with(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($MANIFEST)},
		records => [record(timestamp => '20260201100000', started => '2026-02-01 10:00:00 +0000')],
		control => {manifest => $MANIFEST, state => '{"vm":"i-1"}', commit => 'a' x 40, ref => 'origin/control'},
	);
	is($found->{source}, 'repository', 'it comes from the repository copies');
	is($found->{copies}{manifest}, $MANIFEST, 'the manifest copy');
	is($found->{copies}{state}, '{"vm":"i-1"}', 'with its state');
	like($found->{where}, qr{origin/control}, 'read from control');
	is($top->{asked}, 1, 'control was asked once');
};

subtest "a matching copy in the working tree is read without asking control" => sub {
	plan tests => 4;
	my ($found, undef, $top) = last_deploy_with(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($MANIFEST)},
		tree    => {'lab.yml' => $MANIFEST, 'lab-state.json' => '{"vm":"i-2"}', 'lab-store.yml' => "---\ns: 1\n"},
		control => {manifest => "---\nname: other\n", commit => 'b' x 40, ref => 'origin/control'},
	);
	is($found->{source}, 'repository', 'it comes from the repository copies');
	is($found->{copies}{state}, '{"vm":"i-2"}', "the working tree's state");
	like($found->{where}, qr/working tree/, 'read from the working tree');
	is($top->{asked}, 0, 'and control was not asked');
};

subtest "a stale copy in the working tree gives way to control's" => sub {
	plan tests => 2;
	my ($found) = last_deploy_with(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($MANIFEST)},
		tree    => {'lab.yml' => "---\nname: stale\n"},
		control => {manifest => $MANIFEST, commit => 'c' x 40, ref => 'origin/control'},
	);
	is($found->{source}, 'repository', 'it comes from the repository copies');
	like($found->{where}, qr{origin/control}, "control's, because only that one matches");
};

subtest "exodus's own manifest stands in when no record or copy matches" => sub {
	plan tests => 1;
	my ($found) = last_deploy_with(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($MANIFEST), manifest => 'H4sIAAAA'},
		tree    => {'lab.yml' => "---\nname: stale\n"},
	);
	is($found->{source}, 'exodus', "exodus's base manifest is the last deploy's");
};

subtest 'nothing matching says where it looked, and offers nothing in its place' => sub {
	plan tests => 5;
	my ($found) = last_deploy_with(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($MANIFEST)},
		records => [record(timestamp => '20260201100000', started => '2026-02-01 10:00:00 +0000')],
		tree    => {'lab.yml' => "---\nname: stale\n"},
	);
	is($found->{source}, 'none', 'no source');
	my $looked = join("\n", @{$found->{looked}});
	like($looked, qr/record/i,        'it says no record started at dated');
	like($looked, qr/working tree/,   'that the working tree copy does not match');
	like($looked, qr{origin/control}, 'what control holds');
	ok(!exists $found->{copies} && !exists $found->{record}, 'and offers nothing older or empty');
};

subtest 'an exodus-store deploy names no copy, so copies are not considered' => sub {
	plan tests => 2;
	my ($found, undef, $top) = last_deploy_with(
		exodus  => {dated => $DATED},
		tree    => {'lab.yml' => $MANIFEST},
	);
	is($found->{source}, 'none', 'a copy on disk is not taken for the last deploy');
	is($top->{asked}, 0, 'and control is not read');
};

subtest "the last deployed manifest's type is its record's, and unknown otherwise (D233)" => sub {
	plan tests => 5;
	my $type = sub {(last_deploy_with(@_))[3]};
	is($type->(
		exodus  => {dated => $DATED},
		records => [
			record(timestamp => '20260405060000', started => '2026-04-05 06:00:00 +0000', result => 'failed', type => 'unredacted'),
			record(timestamp => '20260304050607', started => $DATED, type => 'entombed'),
		],
	), 'entombed', "the type the last deploy's record holds, not a newer failure's");
	is($type->(
		exodus  => {dated => $DATED, manifest_sha1 => sha1_hex($MANIFEST), manifest_type => 'entombed'},
		tree    => {'lab.yml' => $MANIFEST},
	), undef, "a deploy known from the repository's copies has no record to say");
	is($type->(
		exodus  => {dated => $DATED},
		records => [record(timestamp => '20260201100000', started => '2026-02-01 10:00:00 +0000', type => 'entombed')],
	), undef, "an older record's type is not the last deploy's");
	is($type->(records => [record(timestamp => '20260304050607', started => $DATED, type => 'entombed')]),
		undef, 'exodus naming no deploy, none is known');

	my $env = bless {name => 'lab'}, 'Genesis::Env';
	no warnings qw/redefine once/;
	local *Genesis::Env::last_deploy = sub {die "Could not read the history from vault\n"};
	is($env->last_deployed_manifest_type, undef, 'a history that cannot be read is a type not known');
};

done_testing;
