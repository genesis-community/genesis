#!/usr/bin/env perl
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;

use Test::More;

use Genesis;
use_ok 'Genesis::CI::Status';

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 120;

# The tree puts an environment under the one it follows.
#
# The report's rows come in the order the pipeline is walked, which is level
# by level: every environment of one depth before any of the next.  The tree
# indents a row by its depth and printed the rows in that order, so where two
# environments of one level each had one after it, both of those were printed
# under the second: an environment read as following one it does not.  The
# words on its row named the right one, and the picture beside them did not.

sub row {
	my ($env, $depth, $prior) = @_;
	return {env => $env, depth => $depth, prior_env => $prior,
		reading => 'caught up', outcome => 'idempotent'};
}

sub record {
	return {
		pipeline => 'doomsday',
		provider => 'manual',
		control  => {branch => 'control', commit => '766a596aaaaaaaa', shape_commit => '766a596aaaaaaaa'},
		environments => [@_],
	};
}

# The environments as the table names them, top to bottom, each with the
# number of columns it is indented by.
sub drawn {
	my ($out) = @_;
	my %known = map {($_ => 1)} qw/hub east west east-prod west-prod east-dr/;
	my (@rows, $base);
	for my $line (split /\n/, $out) {
		my ($pad, $name) = $line =~ /^( +)([a-z][a-z-]*)\b/ or next;
		next unless $known{$name};
		$base //= length $pad;
		push @rows, [$name, length($pad) - $base];
	}
	return \@rows;
}

subtest 'each environment is drawn under the one it follows' => sub {
	# Level by level, as the walk gives them.
	my $out = Genesis::CI::Status::render_tree(record(
		row('hub',       0, undef),
		row('east',      1, 'hub'),
		row('west',      1, 'hub'),
		row('east-prod', 2, 'east'),
		row('west-prod', 2, 'west'),
	));

	is_deeply(drawn($out), [
		['hub',       0],
		['east',      2],
		['east-prod', 4],
		['west',      2],
		['west-prod', 4],
	], 'an environment is directly under the one it follows, not under the last of that level')
		or diag($out);
};

subtest 'the order among those that follow one environment is kept' => sub {
	my $out = Genesis::CI::Status::render_tree(record(
		row('hub',       0, undef),
		row('east',      1, 'hub'),
		row('west',      1, 'hub'),
		row('east-dr',   2, 'east'),
		row('east-prod', 2, 'east'),
		row('west-prod', 2, 'west'),
	));

	is_deeply([map {$_->[0]} @{drawn($out)}],
		[qw/hub east east-dr east-prod west west-prod/],
		'two that follow the same one stay in the order the walk gave them') or diag($out);
};

subtest 'a report narrowed to some environments still draws each of them' => sub {
	# An environment asked for on its own keeps its depth and names the one
	# it follows, which the report does not hold.
	my $out = Genesis::CI::Status::render_tree(record(
		row('west',      1, 'hub'),
		row('east-prod', 2, 'east'),
		row('west-prod', 2, 'west'),
	));

	# Indents are counted from the first row's.
	is_deeply(drawn($out), [
		['west',      0],
		['west-prod', 2],
		['east-prod', 2],
	], 'one whose own is not in the report is drawn where the walk put it, and the rest under theirs')
		or diag($out);
};

done_testing;
