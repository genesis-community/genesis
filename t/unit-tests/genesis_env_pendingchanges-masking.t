#!/usr/bin/env perl
# What pending-changes shows of a vault value when it compares a deployed
# manifest with the one the branch would deploy, under redaction.
#
# It knew which values came from the vault only for the branch's manifest,
# from the redacted copy spruce makes of it, and found them in the deployed
# manifest by their position.  A deployed value whose position had moved or
# gone, an instance group added ahead of it or a property removed, was shown
# in the clear, and so was every value when the redacted copy could not be
# made.  The notify job prints the report to its build log.
#
# Each side is now masked from its own redacted copy: the branch's, made as
# before, and the deployed one's, which the deploy now keeps in its record.
# A value is a vault value where the real and the redacted copies differ,
# which also finds one spruce could not mark, such as a base64 of it.  Where
# either side has no redacted copy, every value that changes is masked, and
# the report says why.  An entombed manifest names its vault values and holds
# none of them, so it needs no copy.
#
# Every diff here is spruce's, by the spruce on PATH.
use strict;
use warnings;
use utf8;

use lib 't';
use lib 'lib';
use helper;
use Test::More;

use Genesis;
use_ok 'Genesis::Config';
provide_rc();
use_ok 'Genesis::Env::PendingChanges';

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 120;

# The redacted copy spruce makes: each vault value replaced, here the ones
# whose text says SEKRIT, and an encoded one spruce cannot mark, as it is.
sub redacted {
	my ($d) = @_;
	return {map {($_ => redacted($d->{$_}))} keys %$d} if ref $d eq 'HASH';
	return [map {redacted($_)} @$d] if ref $d eq 'ARRAY';
	return $d unless defined $d;
	return 'UkVEQUNURUQ=' if $d =~ /^U0VLUklU/;   # base64 of a vault value
	return $d =~ /SEKRIT/ ? 'REDACTED' : $d;
}
sub ig {
	my ($name, $password) = @_;
	return {name => $name, jobs => [{name => "$name-job",
		properties => {(defined $password ? (password => $password) : ()), port => 1}}]};
}

# The report's diff of two manifests, each side masked from the redacted
# copy given for it, or as one with none where undef is given.
sub shown {
	my ($old, $new, %o) = @_;
	my $pc = Genesis::Env::PendingChanges->new(bless({}, 'FakeEnv'), redact => 1);
	my $old_red = exists $o{old_redacted} ? $o{old_redacted} : redacted($old);
	my $new_red = exists $o{new_redacted} ? $o{new_redacted} : redacted($new);
	my ($diff) = $pc->_diff($old, $new, 'director', 'branch', old => $old_red, new => $new_red);
	return ($diff // '') =~ s/\e\[[0-9;]*m//gr;
}
sub no_secret {
	my ($diff, $name) = @_;
	my @seen = $diff =~ /(SEKRIT-[\w-]+|U0VLUklU\S*)/g;
	is_deeply(\@seen, [], $name) or diag $diff;
}

my $OLD = {instance_groups => [ig('api', 'SEKRIT-api'), ig('db', 'SEKRIT-db')]};

subtest 'a vault value whose place moved or went is not shown' => sub {
	my $diff = shown($OLD, {instance_groups => [{name => 'gw', jobs => []}, ig('api', 'SEKRIT-api'), ig('db', 'SEKRIT-db')]});
	no_secret($diff, 'an instance group added ahead of the others');

	$diff = shown($OLD, {instance_groups => [ig('api', 'SEKRIT-api')]});
	no_secret($diff, 'an instance group removed');
	like($diff, qr/password: <redacted>/, 'its password said to be there, and masked');
	like($diff, qr/port: 1/, 'and what was not from the vault still shown');

	$diff = shown($OLD, {instance_groups => [ig('api'), ig('db', 'SEKRIT-db')]});
	no_secret($diff, 'a password property removed');

	$diff = shown($OLD, {instance_groups => [ig('api', '((api-password))'), ig('db', 'SEKRIT-db')]});
	no_secret($diff, 'a vault value given up for an entombed reference');
	like($diff, qr/\(\(api-password\)\)/, 'which reference is still shown');
};

subtest 'a changed value says so, and a vault value as it was' => sub {
	my $diff = shown($OLD, {instance_groups => [ig('api', 'SEKRIT-new'), ig('db', 'SEKRIT-db')]});
	no_secret($diff, 'a rotated password is not shown');
	like($diff, qr/<redacted: changed>/, 'and is said to have changed');

	$diff = shown({x => {pw => 'U0VLUklULW9sZA=='}}, {x => {pw => 'U0VLUklULW5ldw=='}});
	no_secret($diff, 'nor is one spruce cannot mark, found where the copies differ');

	$diff = shown({x => {pw => 'SEKRIT-a', size => 1}}, {x => {pw => 'SEKRIT-a', size => 2}});
	unlike($diff, qr/\bpw\b/, 'an unchanged vault value is no change at all');
	like($diff, qr/size/, 'beside one that is');
};

subtest 'a side with no redacted copy masks every value that changes' => sub {
	my $diff = shown($OLD, {instance_groups => [ig('api', 'SEKRIT-new')]}, old_redacted => undef);
	no_secret($diff, 'a deploy recorded with no redacted copy');
	like($diff, qr/<redacted/, 'masked');

	$diff = shown($OLD, {instance_groups => [ig('api', 'SEKRIT-new')]}, new_redacted => undef);
	no_secret($diff, 'a branch whose redacted copy could not be made');

	$diff = shown({a => {port => 1}}, {a => {port => 2}}, old_redacted => undef);
	like($diff, qr/<redacted/, 'which masks what was not from the vault too');
};

subtest 'an entombed manifest needs no copy' => sub {
	my $old = {instance_groups => [ig('api', '((api-password))')]};
	my $diff = shown($old, {instance_groups => [ig('api', '((api-password-2))')]}, old_redacted => 'entombed', new_redacted => 'entombed');
	like($diff, qr/\(\(api-password\)\).*\(\(api-password-2\)\)/s, 'its references are shown, old and new');
};

subtest 'what the report says when it masks everything' => sub {
	my $pc = Genesis::Env::PendingChanges->new(bless({}, 'FakeEnv'), redact => 1);
	my (undef, $why) = $pc->_diff({a => 1}, {a => 2}, 'exodus', 'branch', old => undef, new => {a => 2});
	like($why // '', qr/exodus/, 'it names the side with no redacted copy');
	my (undef, $none) = $pc->_diff({a => 1}, {a => 2}, 'exodus', 'branch', old => {a => 1}, new => {a => 2});
	is($none, undef, 'and says nothing where both have one');
};

subtest 'unredacted, nothing is masked' => sub {
	my $pc = Genesis::Env::PendingChanges->new(bless({}, 'FakeEnv'), redact => 0);
	my ($diff) = $pc->_diff($OLD, {instance_groups => [ig('api', 'SEKRIT-new')]}, 'director', 'branch',
		old => redacted($OLD), new => undef);
	like($diff, qr/SEKRIT-new/, 'the values are shown, as asked');
};

done_testing;
