#!/usr/bin/env perl
# The gate scan reads a run of control commits for the stage trailers that
# make a gate and for what releases one: a revert, or a release trailer.
# An environment that has certified nothing is scanned from the commit
# before its file was introduced, which in a repository that had a history
# before its pipeline is every commit since.
#
# The scan once started git three times for every commit, the body and the
# trailers to find the releases and the trailers again to find the gate, and
# began again for each environment.  A long history under several
# environments that had never deployed took hours, and every one of those
# calls was traced into the logger's memory.
#
# What these rows hold:
#   - the calls to git do not grow with the number of commits scanned;
#   - a second scan over commits already read asks git for none of them;
#   - the scan answers as it did: a gate holds, and a revert or a release
#     trailer that follows it releases it.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;
use Genesis::CI::Marker;
use Genesis::CI::Walk;
use Service::Git;

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

my $h   = make_harness(envs => ['lab'], root => '', kit => 'omega-v2.7.0');
my $git = Service::Git->new($h->a);
my $seed = $git->sha($h->control);

my $n = 0;
sub plain_commits {
	my ($count) = @_;
	my @shas;
	for (1 .. $count) {
		$n++;
		push @shas, commit_on_control($h,
			files   => {"notes/$n.txt" => "note $n\n"},
			message => "Note $n", push => 0);
	}
	return @shas;
}

# scan - the gate scan as plan makes it; returns (gate, released, git calls)
#
# The calls are counted at the two modules' own door to git.  cold forgets
# what earlier scans read, as a new process would have.
sub scan {
	my ($base, %opts) = @_;
	no warnings qw/redefine once/;
	%Genesis::CI::Marker::READ = () if $opts{cold};
	my $calls = 0;
	my ($walk_run, $marker_run) = (\&Genesis::CI::Walk::run, \&Genesis::CI::Marker::run);
	local *Genesis::CI::Walk::run   = sub { $calls++; $walk_run->(@_) };
	local *Genesis::CI::Marker::run = sub { $calls++; $marker_run->(@_) };
	use warnings qw/redefine once/;

	my @range    = Genesis::CI::Walk::control_commits($git, $h->control, $base);
	my $released = Genesis::CI::Walk::released_gates($git, @range);
	my $gate;
	for my $commit (@range) {
		$gate = Genesis::CI::Walk::gate_state(
			git => $git, commit => $commit->{sha}, certified => undef, released => $released);
		last if $gate;
	}
	return ($gate, $released, $calls, scalar(@range));
}

subtest 'the calls to git do not grow with the commits scanned' => sub {
	plain_commits(6);
	my (undef, undef, $few, $short) = scan($seed, cold => 1);
	is($short, 6, 'six commits are scanned');

	plain_commits(18);
	my (undef, undef, $many, $long) = scan($seed, cold => 1);
	is($long, 24, 'then twenty-four');
	is($many, $few, 'with the same number of calls to git')
		or diag("six commits took $few calls, twenty-four took $many");
	cmp_ok($many, '<=', 4, 'which is a handful, whatever the history');
};

subtest 'commits already read are not read again' => sub {
	scan($seed, cold => 1);
	my (undef, undef, $again) = scan($seed);
	is($again, 1, 'a second scan lists the range and asks git nothing more');

	# Another environment's range is a later stretch of the same history.
	my @range = Genesis::CI::Walk::control_commits($git, $h->control, $seed);
	my (undef, undef, $nested) = scan($range[9]{sha});
	is($nested, 1, 'and neither does a scan of a stretch inside it');
};

subtest 'the scan answers as it did' => sub {
	my $gate = commit_on_control($h,
		files   => {'notes/gate.txt' => "gated\n"},
		message => "Gate the canary\n\nGenesis-Stage: canary", push => 0);
	plain_commits(2);
	my ($found, $released) = scan($seed, cold => 1);
	is($found && $found->{gate}, $gate, 'a stage trailer is a gate');
	is($found->{gate_reason}, 'canary', 'with its reason');
	is_deeply($released, {}, 'and nothing has released it');

	commit_on_control($h,
		files   => {'notes/revert.txt' => "reverted\n"},
		message => "Revert \"Gate the canary\"\n\nThis reverts commit $gate.", push => 0);
	($found, $released) = scan($seed, cold => 1);
	ok($released->{$gate}, 'a later revert releases it');
	is($found, undef, 'and the scan finds no gate standing');

	my $second = commit_on_control($h,
		files   => {'notes/gate2.txt' => "gated again\n"},
		message => "Gate the rollout\n\nGenesis-Stage: hold: wait for sign-off", push => 0);
	commit_on_control($h,
		files   => {'notes/release.txt' => "released\n"},
		message => "Release the rollout\n\nGenesis-Release-Stage: ".substr($second, 0, 7), push => 0);
	($found, $released) = scan($seed, cold => 1);
	ok($released->{$second}, 'a release trailer naming a short hash releases its gate');
	is($found, undef, 'and no gate stands');

	# What one commit is read to carry is the same read alone or in a run.
	my $in_run = Genesis::CI::Marker::trailers($git, $second);
	%Genesis::CI::Marker::READ = ();
	my $alone = Genesis::CI::Marker::trailers($git, $second);
	is_deeply($alone, {stage => 'hold: wait for sign-off'}, 'a commit read alone answers its trailers');
	is_deeply($in_run, $alone, 'as it did when it was read in a run');
	is_deeply([Genesis::CI::Marker::reverts($git, $gate)], [], 'and a commit that reverts nothing names nothing');
};

done_testing;
