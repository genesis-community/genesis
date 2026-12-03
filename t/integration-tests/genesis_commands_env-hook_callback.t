#!/usr/bin/env perl
# A kit's Bash hook calls back into Genesis: the helper's bosh function runs
# `genesis <env> bosh`, and a hook may run any other command the same way.
#
# Under a pipeline that callback is a deployed-state command of its own.  It
# asked for the deployed commit, opened a session to stand on it, and was
# refused the switch lock, which the deploy that was running the hook
# already held:
#
#   Another Genesis process is using this working tree.
#     process 8 is running: genesis deploy
#
# The callback printed nothing the hook could use, so a post-deploy hook that
# read addresses from `bosh vms` failed the deploy after it had succeeded.
#
# A command a hook starts runs inside the command that is running the hook.
# It stands where that command stands: on the same branch, at the same
# commit, with no session of its own and no switch.  These rows hold a
# callback to that from a deploy that switched, and from one that was already
# standing on its branch.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;

plan tests => 4;

$ENV{GENESIS_OUTPUT_COLUMNS} = 120;
$ENV{NOCOLOR} = 1;

my $SCRATCH = tempdir(CLEANUP => 1);

# A post-deploy hook that calls back twice, by the helper's bosh function
# and by naming a command outright, and records for each how it ended, what
# it said, and whether the working tree's HEAD was moved while it ran.
sub recording_kit {
	my ($h, $tag) = @_;
	my $record = "$SCRATCH/$tag";
	fixture_kit($h, hooks => {'post-deploy' => <<"HOOK"});
moved() { git -C "\$GENESIS_ROOT" reflog 2>/dev/null | wc -l | tr -d ' '; }
before="\$(moved)"
said="\$(bosh env 2>&1)" && rc=0 || rc=\$?
printf '%s\\n%s\\n' "\$rc" "\$said" > "$record.helper"
said="\$("\$GENESIS_CALLBACK_BIN" "\$GENESIS_ROOT/\$GENESIS_ENVIRONMENT.yml" info 2>&1)" && rc=0 || rc=\$?
printf '%s\\n%s\\n' "\$rc" "\$said" > "$record.named"
printf '%s %s\\n' "\$before" "\$(moved)" > "$record.moves"
HOOK
	return $record;
}

sub recorded {
	my ($file) = @_;
	open my $fh, '<', $file or return (undef, "no record at $file: the hook did not get that far");
	my ($rc, @said) = <$fh>;
	close $fh;
	chomp $rc if defined $rc;
	return ($rc, join('', @said));
}

sub callbacks_stayed_put {
	my ($record, $exit, $err) = @_;
	plan tests => 7;

	is($exit, 0, 'the deploy succeeded') or diag("what the deploy said:\n$err");

	# The fixture has no director the bosh command can reach by name, so the
	# helper's call ends in that, whatever the gate does.  What is asked of
	# it is that it was let that far: neither refused, nor never run.
	my ($rc, $said) = recorded("$record.helper");
	ok(defined $rc, 'the helper\'s bosh function was run') or diag($said);
	unlike($said // '', qr/Another Genesis process is using this working tree/,
		'and was not refused the lock its own deploy holds');

	($rc, $said) = recorded("$record.named");
	is($rc, 0, 'a command the hook named outright ran to completion') or diag($said);
	unlike($said // '', qr/Another Genesis process is using this working tree/,
		'and was not refused the lock either');

	my ($before, $after) = split ' ', (recorded("$record.moves"))[0] // '';
	ok(defined $before && length $before, 'the hook counted the moves of HEAD around its callbacks');
	is($after, $before, 'and neither callback moved the working tree');
}

subtest 'a callback from a deploy that switched to its branch' => sub {
	my $h = ready_harness(envs => ['qa'], bosh => 1);
	my $record = recording_kit($h, 'switched');
	stand_on($h, $h->control);
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'deploy', '-y');
	callbacks_stayed_put($record, $exit, "$out\n$err");
};

subtest 'the same from the pipeline\'s own deploy job' => sub {
	my $h = ready_harness(envs => ['qa'], bosh => 1, provider => 'concourse');
	my $record = recording_kit($h, 'task');
	stand_on($h, $h->control);
	my ($out, $err, $exit) = run_genesis($h, {restore => 0, pipeline_task => 'deploy-qa'},
		'qa', 'deploy', '-y');
	callbacks_stayed_put($record, $exit, "$out\n$err");
};

# An addon acts on the deployment as it was deployed, so `genesis <env> do`
# is a deployed-state command like bosh and info: run from control, it stands
# on the environment's deployment branch while the addon runs, and what the
# addon calls back with stands there too.
subtest 'an addon run from control stands on the deployment branch, and its callbacks with it' => sub {
	plan tests => 8;

	my $h = ready_harness(envs => ['qa'], bosh => 1);
	my $record = "$SCRATCH/addon";
	fixture_kit($h, hooks => {addon => <<"HOOK"});
case "\$GENESIS_ADDON_SCRIPT" in
probe)
	git -C "\$GENESIS_ROOT" rev-parse HEAD > "$record.head"
	before="\$(git -C "\$GENESIS_ROOT" reflog | wc -l | tr -d ' ')"
	said="\$("\$GENESIS_CALLBACK_BIN" "\$GENESIS_ROOT/\$GENESIS_ENVIRONMENT.yml" info 2>&1)" && rc=0 || rc=\$?
	printf '%s\\n%s\\n' "\$rc" "\$said" > "$record.named"
	printf '%s %s\\n' "\$before" "\$(git -C "\$GENESIS_ROOT" reflog | wc -l | tr -d ' ')" > "$record.moves"
	;;
*)
	echo "no such addon" >&2
	exit 1
	;;
esac
HOOK

	stand_on($h, $h->control);
	my ($control_tip) = run({dir => $h->a}, 'git', 'rev-parse', 'HEAD');
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'do', 'probe');
	is($exit, 0, 'the addon ran') or diag("what it said:\n$out\n$err");

	my ($stood) = recorded("$record.head");
	ok(defined $stood && length $stood, 'the addon recorded where it stood');
	isnt($stood, $control_tip, 'which was not control, where it was run from');
	my (undef, $off_branch) = run({dir => $h->a},
		'git', 'merge-base', '--is-ancestor', $stood // 'none', $h->slug('qa'));
	is($off_branch, 0, 'but a commit of the environment\'s deployment branch');

	my ($rc, $said) = recorded("$record.named");
	is($rc, 0, 'a command the addon called back with ran to completion') or diag($said);
	my ($before, $after) = split ' ', (recorded("$record.moves"))[0] // '';
	is($after, $before, 'and did not move the working tree');

	my ($now) = run({dir => $h->a}, 'git', 'rev-parse', '--abbrev-ref', 'HEAD');
	is($now, $h->control, 'and the operator stands on control again afterwards');
};

subtest 'a callback from a deploy already standing on its branch' => sub {
	my $h = ready_harness(envs => ['qa'], bosh => 1);
	my $record = recording_kit($h, 'standing');
	run({dir => $h->a}, 'git', 'checkout', '-q', $h->slug('qa'));
	stand_on($h, $h->slug('qa'));
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'deploy', '-y', '--force');
	callbacks_stayed_put($record, $exit, "$out\n$err");
};
