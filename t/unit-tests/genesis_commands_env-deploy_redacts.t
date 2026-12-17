#!perl
# Proves deploy_redacts, the deploy's default for --redact.
#
# An operator's deploy redacts off a terminal and not at one.
#
# A pipeline's deploy cannot go by the terminal: Concourse gives a task one,
# and the task's log is not the operator's screen.  Genesis knows a task by
# GENESIS_PIPELINE_TASK, which every emitted task sets, and there the deploy
# redacts where all three hold:
#
#   - it runs in a pipeline's task;
#   - the manifest it deploys, or the last one deployed, is not entombed
#     (D233).  Entombment is what puts a manifest's secrets in the director's
#     CredHub and leaves references in their place, so the diff of two
#     entombed manifests, or of vaultified ones that are entombed as well, is
#     left in the clear.  bosh's diff shows both sides, so one side holding
#     values is enough to redact it: an unredacted manifest, one that is
#     vaultified and not entombed, or a last deploy whose type is not known;
#   - pipeline.unredacted is not true, which the task carries as CI_NO_REDACT
#     (plumbing contract f9).
#
# The manifest's type is the environment's to say, so until it is loaded the
# answer in a task is undecided, and is asked again with the type.
#
# prove runs a row with STDOUT off a terminal, so the terminal's answer is
# handed in where a row needs one.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Test::More;

use Genesis;
use Genesis::Commands;
use Genesis::Commands::Env qw/deploy_redacts/;

$ENV{NOCOLOR} = 1;

plan skip_all => 'STDOUT is a terminal' if -t STDOUT;

delete $ENV{GENESIS_PIPELINE_TASK};

{
	local $ENV{CI_NO_REDACT};
	ok(deploy_redacts(), 'off a terminal the deploy redacts');
}
for my $off (qw/0 false/, '') {
	local $ENV{CI_NO_REDACT} = $off;
	ok(deploy_redacts(), "and still does with CI_NO_REDACT '$off'");
}
for my $on (qw/1 true/) {
	local $ENV{CI_NO_REDACT} = $on;
	ok(!deploy_redacts(), "but not with CI_NO_REDACT '$on'");
}

subtest 'an operator, by the terminal' => sub {
	local $ENV{CI_NO_REDACT};
	is(deploy_redacts(terminal => 1), 0, 'at a terminal the deploy does not redact');
	is(deploy_redacts(terminal => 0), 1, 'off one it does');
	is(deploy_redacts(terminal => 1, manifest => 'unredacted'), 0,
		'and the manifest\'s type changes nothing for an operator');
	is(deploy_redacts(terminal => 1, manifest => 'entombed', deployed => sub {die "asked\n"}), 0,
		'nor does what was last deployed, which is not asked');
	{
		local $ENV{GENESIS_PIPELINE_TASK} = 0;
		is(deploy_redacts(terminal => 1, manifest => 'unredacted'), 0,
			'a GENESIS_PIPELINE_TASK of 0 is no pipeline task');
	}
	done_testing;
};

subtest 'a pipeline task, by the manifest it deploys' => sub {
	# As the emitter writes a task: both set, CI_NO_REDACT to 0.
	local $ENV{GENESIS_PIPELINE_TASK} = 1;
	local $ENV{CI_NO_REDACT} = 0;

	for my $terminal (1, 0) {
		my $where = $terminal ? 'with a terminal' : 'with none';
		is(deploy_redacts(terminal => $terminal), undef,
			"$where, it is undecided until the manifest's type is known");
		for my $type (qw/unredacted vaultified/) {
			is(deploy_redacts(terminal => $terminal, manifest => $type), 1,
				"$where, a manifest of type $type is redacted");
		}
		for my $type (qw/entombed vaultified_entombed/) {
			is(deploy_redacts(terminal => $terminal, manifest => $type), 1,
				"$where, a manifest of type $type is redacted too, the last deploy's type unknown");
		}
	}

	# bosh's diff shows the deployed manifest and the new one, so both have
	# to be entombed for it to hold no value (D233).
	my @sides = (
		# last deployed,        being deployed,        redacts, why
		['entombed',            'entombed',            0, 'both entombed'],
		['vaultified_entombed', 'entombed',            0, 'both entombed, one vaultified'],
		['entombed',            'vaultified_entombed', 0, 'both entombed, the other vaultified'],
		['unredacted',          'entombed',            1, 'the first entombed deploy after one that was not'],
		['vaultified',          'vaultified_entombed', 1, 'the same, vaultified'],
		['redacted',            'entombed',            1, 'a last deploy recorded as anything else'],
		['entombed',            'unredacted',          1, 'entombment turned off after a deploy with it on'],
		['entombed',            'vaultified',          1, 'the same, vaultified'],
		['unredacted',          'unredacted',          1, 'neither entombed'],
		[undef,                 'entombed',            1, 'no last deploy known'],
		[undef,                 'unredacted',          1, 'none known, and the new one not entombed'],
	);
	for my $row (@sides) {
		my ($was, $now, $redacts, $why) = @$row;
		is(deploy_redacts(terminal => 1, manifest => $now, deployed => $was), $redacts,
			sprintf('%s: %s, then %s, is %s', $why, $was // 'unknown', $now, $redacts ? 'redacted' : 'shown'));
	}

	# The last deploy's type costs a read of the deployment history, so it
	# is asked for only where the answer turns on it.
	my $asked = 0;
	my $deployed = sub {$asked++; 'entombed'};
	is(deploy_redacts(terminal => 1, manifest => 'unredacted', deployed => $deployed), 1,
		'a manifest that is not entombed is redacted');
	is($asked, 0, 'without asking what was deployed');
	is(deploy_redacts(terminal => 1, manifest => 'entombed', deployed => $deployed), 0,
		'an entombed one asks');
	is($asked, 1, 'once');
	{
		local $ENV{CI_NO_REDACT} = 1;
		is(deploy_redacts(terminal => 1, manifest => 'entombed', deployed => $deployed), 0,
			'pipeline.unredacted decides before either is asked');
		is($asked, 1, 'and asks nothing');
	}

	{
		local $ENV{CI_NO_REDACT};
		is(deploy_redacts(terminal => 1, manifest => 'unredacted'), 1,
			'CI_NO_REDACT unset redacts as 0 does');
	}
	for my $on (qw/1 true/) {
		local $ENV{CI_NO_REDACT} = $on;
		is(deploy_redacts(terminal => 1, manifest => 'unredacted'), 0,
			"with CI_NO_REDACT '$on', pipeline.unredacted being true, nothing is redacted");
		is(deploy_redacts(terminal => 1), 0, 'and that is decided before the manifest is known');
	}
	done_testing;
};

done_testing;
