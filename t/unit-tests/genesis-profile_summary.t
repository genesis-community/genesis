#!/usr/bin/env perl
# GENESIS_PROFILE asks a command to say, as it ends, where its time went:
# how long it ran, how many commands it started and how long they took, how
# much memory it held, how many log entries it kept, and the commands that
# cost the most.  It is for a machine that can run Genesis and nothing
# else, where the answer has to fit a screen and be read off it.
#
# Every command Genesis starts goes through run, so run keeps the count
# and the time by the tool and its subcommand.  Nothing else of a command
# line is kept: an argument can be a path, a value or a credential.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use Test::More;

use Genesis;

subtest 'a command is counted under its tool and subcommand, and nothing more' => sub {
	my @cases = (
		[['git', 'log', '--first-parent', 'control'],        'git log'],
		[['git log --format=%H "$1"', 'control'],            'git log'],
		[['/usr/local/bin/bosh', '-n', 'deployments'],       'bosh deployments'],
		[['safe', 'get', 'secret/path:key'],                 'safe get'],
		[['spruce', 'merge', '--skip-eval', 'a.yml'],        'spruce merge'],
		[['spruce json < "$1"', 'a.yml'],                    'spruce json'],
		[['tar', '-x', '-f', 'a.tar'],                       'tar'],
		[['cd "$1" && git status --porcelain', '/some/dir'], 'cd'],
		[['git', '-C', '/some/dir', 'status'],               'git'],
		[['safe', {redact => 'fake-credential'}],            'safe'],
	);
	for my $case (@cases) {
		my ($command, $key) = @$case;
		is(Genesis::_profile_key(@$command), $key, "'$command->[0]' is counted as $key");
	}
};

subtest 'run keeps the count and the time of what it starts' => sub {
	local %Genesis::RUN_PROFILE = ();
	my $secret = 'fake-argument-0b24b038040df060d98ec5b0';
	Genesis::run({output => 'conceal'}, 'true', $secret) for 1 .. 3;
	Genesis::run({output => 'conceal'}, 'git', 'version');
	is($Genesis::RUN_PROFILE{true}{count}, 3, 'three runs of one command are counted together');
	is($Genesis::RUN_PROFILE{'git version'}{count}, 1, 'and a tool is counted with its subcommand');
	cmp_ok($Genesis::RUN_PROFILE{true}{time}, '>', 0, 'with the time they took');

	my $summary = Genesis::profile_summary(wall => 12.5, command => 'pipeline-status');
	like($summary, qr/^Genesis profile/m, 'the summary is headed');
	like($summary, qr/command\s+genesis pipeline-status/, 'names the command');
	like($summary, qr/wall time\s+12\.5s/, 'gives the wall time');
	like($summary, qr/commands run\s+4 in \S+/, 'the number of commands run and their time');
	like($summary, qr/memory\s+[\d,]+ MB/, 'the memory held');
	like($summary, qr/log entries\s+[\d,]+ held in memory/, 'and the log entries kept');
	like($summary, qr/^\s+3\s+\S+\s+\S+\s+true$/m, 'each command has a line with its count');
	like($summary, qr/^\s+1\s+\S+\s+\S+\s+git version$/m, 'under the name it was counted by');
	unlike($summary, qr/\Q$secret\E/, 'and no argument of any command is in it');
	cmp_ok(scalar(split /\n/, $summary), '<=', 30, 'it fits a screen');
};

subtest 'the commands that cost the most come first, and the rest are summed' => sub {
	local %Genesis::RUN_PROFILE = (
		(map {("tool$_" => {count => $_, time => $_ * 1.0})} 1 .. 14),
		'git log' => {count => 58050, time => 4000},
	);
	my $summary = Genesis::profile_summary(wall => 4500, command => 'pipeline-status');
	my @lines = grep {/^\s+[\d,]+\s+\S+.*\s(?:tool\d+|git log|\(\d+ others\))$/} split /\n/, $summary;
	like($lines[0], qr/58,050\s+1h 6m 40s\s+69ms\s+git log$/, 'the costliest leads, with its count, total and mean');
	like($lines[1], qr/tool14$/, 'then the next costliest');
	is(scalar(@lines), 11, 'ten are listed, and one line for the rest');
	like($lines[-1], qr/^\s+15\s+15\.0s\s+\S+\s+\(5 others\)$/, 'which sums what the others ran and took');
	like($summary, qr/wall time\s+1h 15m 0s/, 'a long run is given in hours and minutes');
	like($summary, qr/commands run\s+58,155 in 1h 8m 25s \(91% of wall time\)/, 'with the share of it spent in commands');
};

subtest 'the summary is printed only where it is asked for' => sub {
	local %Genesis::RUN_PROFILE = (true => {count => 1, time => 0.01});
	my $printed = '';
	open(my $fh, '>', \$printed) or die;
	{
		local $ENV{GENESIS_PROFILE};
		Genesis::print_profile_summary($fh);
		is($printed, '', 'nothing is printed with GENESIS_PROFILE unset');
	}
	{
		local $ENV{GENESIS_PROFILE} = 1;
		Genesis::print_profile_summary($fh);
		like($printed, qr/^Genesis profile/m, 'and the block is printed with it set');
	}
	close $fh;
};

done_testing;
