#!/usr/bin/env perl
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;

use Test::More;
use Cwd ();

use_ok 'Genesis';

subtest 'semantic versioning' => sub {
	for my $bad (qw(
		foo
		forty-two
		1.2.3.4.5.6.7.8
	)) {
		ok !semver($bad), "'$bad' should not be considered a valid semantic version";
	}

	for my $good (qw(
		1
		1.2
		1.2.3
		1.22.33
		1.2.3.rc4
		1.2.3.rc.4
		1.2.3-rc4
		1.2.3-rc-4
		0.0.0
		0.0.1
		0.999999.1

		1.2.3-RC4
		1.2.3-RC.4

		v1.2.3
		V1.2.3
	)) {
		ok semver($good), "'$good' should be considered a valid semantic version";
	}

	ok !new_enough('latest',     '1.0.0'), "non-semver versions are never good enough";
	ok  new_enough('1.0.0',      '1.0.0'), "1.0.0 is new enough to satisfy 1.0.0+";
	ok  new_enough('1.0',        '1.0.0'), "1.0 is new enough to satisfy 1.0.0+";
	ok  new_enough('1.1',        '1.0.0'), "1.1 is new enough to satisfy 1.0.0+";
	ok !new_enough('0.1',        '1.0.0'), "0.1 is not new enough to satisfy 1.0.0+";
	ok !new_enough('1.0.0-rc.1', '1.0.0'), '1.0.0-rc.1 is not new enough to satisfy 1.0.0+ (RCs come before point releases)';
	ok !new_enough('1.0.0-rc.0', '1.0.0'), '1.0.0-rc.0 is not new enough to satisfy 1.0.0+';
	ok  new_enough('1.0.0-rc.5', '1.0.0-rc.3'), '1.0.0-rc.5 is new enough to satisfy 1.0.0-rc.3+';
	ok !new_enough('1.0.0-rc.2', '1.0.0-rc.3'), '1.0.0-rc.2 is not new enough to satisfy 1.0.0-rc.3+';
	ok  new_enough('2.8.12',     '2.8.6'), '2.8.12 is new enough to satisfy 2.8.6+';
	ok !new_enough('2.8.12',     '2.11.1'), '2.8.12 is not new enough to satisfy 2.11.1+';
};

subtest 'build metadata' => sub {
	for my $good (qw(
		1.2.3+build
		1.2.3-rc.2+cpiazmap
		1.2.3-rc.4+build.5
		v1.2.3+21AF26D
	)) {
		ok semver($good), "'$good' should be a valid semantic version";
	}

	ok !semver('1.2.3+'), "'1.2.3+' (empty build metadata) is not valid";

	# build metadata must be ignored when determining precedence
	ok  new_enough('3.2.1+cpiazmap', '3.2.1'),
		'build metadata is ignored: 3.2.1+cpiazmap satisfies 3.2.1+';
	ok  new_enough('1.0.0-rc.2+x', '1.0.0-rc.2'),
		'build metadata is ignored on RCs: 1.0.0-rc.2+x equals 1.0.0-rc.2';
	ok  by_semver('1.0.0+x', '1.0.0') == 0,
		'build metadata does not change ordering';
	ok  by_semver('1.0.0+x', '1.0.0-rc.1') > 0,
		'release with build metadata still outranks an RC';
};

# A candidate's number can be large.  Dates were used as candidate numbers
# (rc20261205) so that builds made by different people kept a sequence, and
# pack can mint one from the commit's time, to the second (fourteen digits).
# Whatever its number, a candidate comes before the release it is a
# candidate for.  The test helper keeps a copy of the ordering, and the two
# must agree.
subtest 'a candidate ranks below its release, whatever its number' => sub {
	for my $package (qw(Genesis helper)) {
		my $by_semver  = $package->can('by_semver')  or return fail("$package has no by_semver");
		my $new_enough = $package->can('new_enough') or return fail("$package has no new_enough");

		for my $candidate (qw(3.2.0-rc20261205 3.2.0-rc20261205230359 3.2.0-rc.100000 3.2.0-rc99991231235959)) {
			cmp_ok $by_semver->($candidate, '3.2.0'), '<', 0,
				"$package: $candidate comes before 3.2.0";
			ok !$new_enough->($candidate, '3.2.0'),
				"$package: $candidate is not new enough to satisfy 3.2.0+";
			ok $new_enough->('3.2.0', $candidate),
				"$package: 3.2.0 is new enough to satisfy $candidate+";
			cmp_ok $by_semver->($candidate, '3.2.0-rc.24'), '>', 0,
				"$package: $candidate comes after 3.2.0-rc.24, the last counted candidate";
			cmp_ok $by_semver->($candidate, '3.1.9'), '>', 0,
				"$package: $candidate comes after the release before";
		}

		cmp_ok $by_semver->('3.2.0-rc20261205230359', '3.2.0-rc20261205230400'), '<', 0,
			"$package: two candidates a second apart are in order";
		cmp_ok $by_semver->('3.2.0-rc20261205', '3.2.0-rc20261205230359'), '<', 0,
			"$package: a date comes before a time to the second, so no dated build outranks a minted one";
		cmp_ok $by_semver->('3.2.0-rc20261205230359', '3.2.1-rc.1'), '<', 0,
			"$package: the patch still decides before the candidate number does";
		is_deeply [sort $by_semver qw(3.2.0 3.2.0-rc20261205230359 3.2.0-rc.24 3.2.0-rc20261205 3.1.0)],
			[qw(3.1.0 3.2.0-rc.24 3.2.0-rc20261205 3.2.0-rc20261205230359 3.2.0)],
			"$package: they sort with the release last";
	}
};

# semver gives a candidate's number less an offset, which only the module
# that owns the offset can undo.  build-kit numbers a kit's next candidate
# from it, and once undid a fixed 100000 by hand.
subtest 'the next candidate number is asked for, not worked out by hand' => sub {
	my $next = Genesis->can('next_rc') or return fail('Genesis has no next_rc');
	is $next->((semver('1.2.4'))[3]),      1,  'after a release comes candidate 1';
	is $next->((semver('1.2.4-rc1'))[3]),  2,  'after candidate 1 comes 2';
	is $next->((semver('1.2.4-rc.24'))[3]), 25, 'after candidate 24 comes 25';
	is $next->((semver('1.2.4-rc.0'))[3]), 1,  'after candidate 0 comes 1';
	is $next->((semver('3.2.0-rc20261205230359'))[3]), 20261205230360,
		'and a minted one is followed exactly, large as it is';

	my @by_hand;
	require File::Find;
	File::Find::find({no_chdir => 1, wanted => sub {
		return unless -f && (/\.pm\z/ || m{/bin/genesis\z});
		return if m{/lib/Genesis\.pm\z};
		my $source = slurp($_);
		push @by_hand, $_ =~ s{^.*?/(lib|bin)/}{$1/}r
			if $source =~ /-\s*100000\b|\bRC_OFFSET\b/;
	}}, Cwd::abs_path('lib'), Cwd::abs_path('bin'));
	is_deeply [sort @by_hand], [], 'no other module handles the offset itself';
};

subtest 'by_semver sorting' => sub {
	my @versions = qw(2.0.0 1.0.0 1.2.3 1.2.2 1.0.0-rc.1 0.9.0);
	my @sorted = sort by_semver @versions;

	is $sorted[0], '0.9.0', 'smallest version first';
	is $sorted[1], '1.0.0-rc.1', 'RC before release';
	is $sorted[2], '1.0.0', 'major.minor.patch';
	is $sorted[3], '1.2.2', 'patch increments';
	is $sorted[4], '1.2.3', 'higher patch';
	is $sorted[5], '2.0.0', 'largest version last';
};

subtest 'semver comparison edge cases' => sub {
	ok by_semver('1.0.0', '1.0.0') == 0, 'equal versions compare equal';
	ok by_semver('2.0.0', '1.0.0') > 0, 'higher major version is greater';
	ok by_semver('1.0.0', '2.0.0') < 0, 'lower major version is less';
	ok by_semver('1.2.0', '1.1.0') > 0, 'higher minor version is greater';
	ok by_semver('1.0.2', '1.0.1') > 0, 'higher patch version is greater';
};

done_testing;

# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
