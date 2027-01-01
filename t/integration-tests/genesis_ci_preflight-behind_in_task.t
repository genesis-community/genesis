#!/usr/bin/env perl
# In a pipeline task, a control that is only behind its remote is the version
# Concourse had found when it made the build, so the run fast-forwards its
# clone's control to the remote's tip and delivers that, naming both commits;
# where the tip embeds a newer Genesis than the commit the build was given,
# the run replaces itself with it, once, and before it reads the tip's
# configuration.  Ahead still refuses there, and behind still refuses for an
# operator.
#
# What the rows catch: a build red for nothing but timing, which is what a
# live propagate showed after two quick pushes and after a prior
# environment's deploy started it before Concourse had found a push; an
# older Genesis reading a tip that embeds a newer one; and a pass that waved
# through an unpublished control, or an operator's stale clone, both of which
# are refused because control must be in sync with its remote before it is
# propagated.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;
use Genesis::Exit;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

# The labels the stand-ins below are branded with.  A candidate's number is
# the time of the commit it was built from, so the later build is the higher.
my ($OLDER, $NEWER) = ('3.2.0-rc20261201000000', '3.2.0-rc20261205000000');

# A stand-in for an embedded Genesis that records how it was run and
# succeeds: its arguments, the tip it was run for, what is left of the
# snapshot the run that handed over had taken, where git was told to find its
# ssh configuration, and the library it was told to load.  Given a label, it
# carries the line pack writes ahead of the code, which is where an embedded
# copy says which Genesis it is.
sub stub_genesis {
	my ($record, $label) = @_;
	return "#!/bin/sh\n" .
		(defined $label ? "\n# Genesis $label (0123456789) build 20261206.000000\n\n" : '') .
		"# a stand-in Genesis, recording its run\n" .
		"printf '%s\\n' \"\$*\" > '$record'\n" .
		"printf '%s\\n' \"\$GENESIS_PROPAGATE_TIP\" >> '$record'\n" .
		"git for-each-ref --format='%(refname)' refs/genesis/preflight | tr '\\n' ' ' >> '$record'\n" .
		"printf '\\n%s\\n' \"\$GIT_SSH_COMMAND\" >> '$record'\n" .
		"printf '%s\\n' \"\${GENESIS_LIB:-unset}\" >> '$record'\n" .
		"exit 0\n";
}

# The commit the build is given, embedding a Genesis of its own, executable
# as Top::embed writes it.  The task is run by the source tree's Genesis,
# which stands in for this one; what is compared is this copy and the tip's.
sub embed_at_given {
	my ($h, $label) = @_;
	my $body = stub_genesis("$h->{tmp}/given-genesis-ran", $label);
	helper::put_file($h->a . '/.genesis/bin/genesis', 0755, $body);
	return commit_on_control($h,
		files   => {'.genesis/bin/genesis' => $body},
		message => 'embed genesis', push => 1);
}

# The teammate's commit that changes the embedded Genesis, with whatever
# else the row has it change.
sub publish_new_genesis {
	my ($h, $record, %opts) = @_;
	run({dir => $h->b}, 'git', 'pull', '-q');
	my $body = stub_genesis($record, $opts{label});
	helper::put_file($h->b . '/.genesis/bin/genesis', 0755, $body);
	return publish_from_b($h,
		files   => {'.genesis/bin/genesis' => $body, %{$opts{files} || {}}},
		message => 'embed a newer genesis');
}

# Control's configuration with a key only a later Genesis knows, which the
# Genesis under test refuses as it reads the file.
sub config_from_a_later_genesis {
	my ($h) = @_;
	my $config = slurp($h->a . '/.genesis/config');
	$config =~ s/^pipeline:\n/pipeline:\n  not_yet_known: true\n/m
		or die "the harness's configuration has no pipeline section to add to";
	return $config;
}

# A clone as Concourse's git resource leaves one for a task: control alone,
# cloned at its tip, then the version the build was given checked out
# detached.  So the clone's own record of the remote already stands at the
# tip, ahead of the commit the task is standing on, which is not so of the
# harness's working copy and is what a check made before any refresh reads.
sub concourse_clone {
	my ($h, $given) = @_;
	my $dir = "$h->{tmp}/task-" . int(rand(1_000_000));
	run({dir => $h->{base}, onfailure => 'Failed to clone control as the git resource does'},
		'git', 'clone', '-q', '--single-branch', '-b', $h->control, "file://$h->{r}", $dir);
	run({dir => $dir}, 'git', 'config', 'user.email', 'task@genesis.example.com');
	run({dir => $dir}, 'git', 'config', 'user.name', 'A pipeline task');
	run({dir => $dir}, 'git', 'checkout', '-q', '--detach', $given);
	$h->{task} = $dir;
	return 'task';
}

# What a stand-in recorded: its arguments, the tip, the snapshot refs left,
# git's ssh command, and the library variable.
sub recorded {
	my ($record) = @_;
	return () unless -f $record;
	return split /\n/, slurp($record), -1;
}

subtest 'behind in a pipeline task delivers the tip' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	my $slug  = $h->slug('qa');
	my $given = ref_in($h->a, "refs/heads/@{[$h->control]}");
	my $before_q = remote_sha($h, $slug);
	my $newer = publish_from_b($h,
		files   => {'ops/shared.yml' => "---\nshared: 1\n"},
		message => 'a newer control commit');

	my ($out, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0}, 'propagate');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the run succeeds') or diag($said);
	like($said, qr/\Q@{[substr($given, 0, 8)]}\E/, 'naming the commit the build was given')
		or diag($said);
	like($said, qr/propagating from control\@\Q@{[substr($newer, 0, 8)]}\E/i,
		'and the tip it propagates') or diag($said);
	isnt(remote_sha($h, $slug), $before_q, 'the environment was delivered to');
	ok((grep {/control\@\Q$newer\E\b/} subjects_of($h, $slug, 3)),
		'with the tip') or diag(join("\n", subjects_of($h, $slug, 3)));
	is(remote_sha($h, $h->control), $newer, 'and control on the remote is where it was');
};

subtest 'a detached clone, as the git resource checks one out, delivers the tip' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	my $slug = $h->slug('qa');
	run({dir => $h->a}, 'git', 'checkout', '-q', '--detach', $h->control);
	my $newer = publish_from_b($h,
		files   => {'ops/shared.yml' => "---\nshared: 1\n"},
		message => 'a newer control commit');

	my ($out, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0}, 'propagate');
	is($exit, 0, 'the run succeeds') or diag(unfolded($out, $err));
	ok((grep {/control\@\Q$newer\E\b/} subjects_of($h, $slug, 3)),
		'delivering the tip') or diag(join("\n", subjects_of($h, $slug, 3)));
	is(tip_of($h, $h->control), $newer, 'with the clone\'s control moved forward to it');
};

subtest 'a tip embedding a newer Genesis runs it, with the same arguments' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	embed_at_given($h, $OLDER);
	my $record = "$h->{tmp}/tip-genesis-ran";
	my $newer  = publish_new_genesis($h, $record, label => $NEWER);

	# A key that is no key, so that the run provisions git's credentials as
	# a task does; the remote is a path, so nothing ever reads it.
	local $ENV{GIT_PRIVATE_KEY} = 'not a key';
	my ($out, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0},
		'propagate', '--no-color');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the run succeeds, as the tip\'s Genesis did') or diag($said);
	ok(-f $record, 'the tip\'s Genesis ran') or diag($said);
	my ($args, $guard, $snapshot, $ssh, $lib) = recorded($record);
	is($args, 'propagate --no-color', 'with the run\'s own arguments');
	is($guard, $newer, 'told which tip it was run for');
	like($said, qr/embeds a newer Genesis \(\Q$NEWER\E.*\Q$OLDER\E.*handing over.*\Q@{[substr($newer, 0, 8)]}\E/i,
		'and the run says it handed over to the tip\'s Genesis, naming both') or diag($said);
	is(tip_of($h, $h->control), $newer, 'the clone\'s control stands on the tip it runs for');

	# The run that hands over ends there, so it is the one that clears up.
	is($snapshot // '', '', 'the snapshot the first run took is gone, not left for the second');
	my ($ssh_config) = ($ssh // '') =~ /^ssh -F (\S+)/;
	ok($ssh_config, 'the first run had provisioned git\'s credentials') or diag($said);
	ok(!-e ($ssh_config // '.'), 'and the directory that held the key is gone');
	is($lib, 'unset', 'and the tip\'s Genesis is not told to load the first one\'s library');
};

# The failure this exists for.  A commit that bumped the embedded Genesis
# also set a key only the new one knows, a build was given the commit before
# it, and the older Genesis refused the tip's configuration before it had
# looked at which Genesis the tip embeds.
subtest 'a tip only its own newer Genesis can read is handed to it, in the clone Concourse leaves' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	my $given  = embed_at_given($h, $OLDER);
	my $record = "$h->{tmp}/tip-genesis-ran";
	my $newer  = publish_new_genesis($h, $record, label => $NEWER,
		files => {'.genesis/config' => config_from_a_later_genesis($h)});
	my $copy = concourse_clone($h, $given);
	is(ref_in($h->{task}, "refs/remotes/origin/@{[$h->control]}"), $newer,
		'the clone already records the remote at the tip');
	is(ref_in($h->{task}, 'HEAD'), $given, 'and stands, detached, on the commit it was given');

	my ($out, $err, $exit) = run_genesis_in($h, $copy,
		{pipeline_task => 'propagate', restore => 0}, 'propagate', '--no-color');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the run succeeds, as the tip\'s Genesis did') or diag($said);
	unlike($said, qr/fails the configuration checks/,
		'the tip\'s configuration is not judged by a Genesis older than the one it embeds');
	my ($args, $guard) = recorded($record);
	is($args, 'propagate --no-color', 'the tip\'s Genesis ran, with the run\'s own arguments') or diag($said);
	is($guard, $newer, 'told which tip it was run for');
	is(ref_in($h->{task}, 'HEAD'), $newer, 'in a tree that stands on that tip');
};

subtest 'and in a clone whose record of the remote is the commit it was given' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	embed_at_given($h, $OLDER);
	my $record = "$h->{tmp}/tip-genesis-ran";
	my $newer  = publish_new_genesis($h, $record, label => $NEWER,
		files => {'.genesis/config' => config_from_a_later_genesis($h)});

	my ($out, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0}, 'propagate');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the run succeeds, as the tip\'s Genesis did') or diag($said);
	unlike($said, qr/fails the configuration checks/,
		'the tip\'s configuration, once fetched, is not judged before the hand-over either');
	is((recorded($record))[1], $newer, 'the tip\'s Genesis ran, for that tip') or diag($said);
};

# Newer, and not merely different: a build is never handed back to an older
# Genesis, and one that cannot be told apart is left to the Genesis running.
subtest 'a tip whose Genesis is not newer is not handed to' => sub {
	for my $case (
		{name => 'an older one',                  given => $NEWER, tip => $OLDER},
		{name => 'another build of the same one', given => $NEWER, tip => $NEWER},
		{name => 'one that does not say which it is', given => $OLDER, tip => undef,
			says => qr/at the tip does not say which Genesis it is/},
		{name => 'one where the given commit\'s does not say', given => undef, tip => $NEWER,
			says => qr/at control\@[0-9a-f]{8} does not say which Genesis it is/},
		{name => 'one where the given commit embeds none', given => 'none', tip => $NEWER,
			says => qr/control\@[0-9a-f]{8} embeds none/},
	) {
		my $h = make_harness(envs => ['qa'], applied => 1,
			kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
		init_branch($h, 'qa');
		my $slug = $h->slug('qa');
		embed_at_given($h, $case->{given}) unless ($case->{given} // '') eq 'none';
		my $record = "$h->{tmp}/tip-genesis-ran";
		my $newer  = publish_new_genesis($h, $record, label => $case->{tip},
			files => {'ops/shared.yml' => "---\nshared: 1\n"});

		my ($out, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0}, 'propagate');
		my $said = unfolded($out, $err);
		is($exit, 0, "$case->{name}: the run succeeds") or diag($said);
		ok(!-f $record, "$case->{name}: the tip's Genesis is never run");
		unlike($said, qr/handing over/, "$case->{name}: and nothing says it was");
		ok((grep {/control\@\Q$newer\E\b/} subjects_of($h, $slug, 3)),
			"$case->{name}: the Genesis running delivers the tip itself")
			or diag(join("\n", subjects_of($h, $slug, 3)));
		like($said, $case->{says}, "$case->{name}: and says why it did not hand over")
			if $case->{says};
	}
};

# A task that has a problem of its own is told of that, and of every other
# at once, as any run is.  It is not handed over, and it does not go on to
# judge a configuration it was never going to use.
subtest 'a task with a problem of its own is refused for that, and judges nothing more' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	my $given  = embed_at_given($h, $OLDER);
	my $record = "$h->{tmp}/tip-genesis-ran";
	publish_new_genesis($h, $record, label => $NEWER,
		files => {'.genesis/config' => config_from_a_later_genesis($h)});
	my $copy = concourse_clone($h, $given);
	helper::put_file("$h->{task}/qa.yml", slurp("$h->{task}/qa.yml") . "# an edit nobody committed\n");

	my ($out, $err, $exit) = run_genesis_in($h, $copy,
		{pipeline_task => 'propagate', restore => 0}, 'propagate');
	my $said = unfolded($out, $err);
	isnt($exit, 0, 'the run is refused') or diag($said);
	like($said, qr/uncommitted/i, 'for what is wrong with its own tree') or diag($said);
	unlike($said, qr/fails the configuration checks/,
		'and not for a configuration it had not yet any reason to read') or diag($said);
	ok(!-f $record, 'and the tip\'s Genesis is not run over a tree in that state');
	is(ref_in($h->{task}, 'HEAD'), $given, 'which is left on the commit it was given');
};

subtest 'the replacement does not replace itself again' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	embed_at_given($h, $OLDER);
	my $record = "$h->{tmp}/tip-genesis-ran";
	my $newer  = publish_new_genesis($h, $record, label => $NEWER);

	local $ENV{GENESIS_PROPAGATE_TIP} = $newer;
	my ($out, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0}, 'propagate');
	is($exit, 0, 'the run succeeds') or diag(unfolded($out, $err));
	ok(!-f $record, 'as itself, the tip\'s Genesis never run');
};

subtest 'an unchanged Genesis goes on as itself' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	publish_from_b($h, files   => {'ops/shared.yml' => "---\nshared: 1\n"},
		message => 'a newer control commit');
	my ($out, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0}, 'propagate');
	my $said = unfolded($out, $err);
	is($exit, 0, 'the run succeeds') or diag($said);
	unlike($said, qr/\.genesis\/bin\/genesis/, 'without handing over') or diag($said);
};

subtest 'ahead in a pipeline task still refuses' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	commit_on_control($h, files => {'qa.yml' => "---\nkit:\n  name: dev\n"},
		message => 'an unpushed control commit', push => 0);
	my (undef, $err, $exit) = run_genesis($h, {pipeline_task => 'propagate', restore => 0}, 'propagate');
	is($exit, Genesis::Exit::DATAERR, 'the run exits DATAERR') or diag($err);
	like(unfolded($err), qr/\bahead\b/, 'naming the state');
};

subtest 'behind for an operator still refuses' => sub {
	my $h = make_harness(envs => ['qa'], applied => 1,
		kit => 'omega-v2.7.0', tracked => ['ops/shared.yml']);
	init_branch($h, 'qa');
	my $before_q = remote_sha($h, $h->slug('qa'));
	publish_from_b($h, files   => {'ops/shared.yml' => "---\nshared: 1\n"},
		message => 'a newer control commit');
	my (undef, $err, $exit) = run_genesis($h, 'propagate');
	is($exit, Genesis::Exit::DATAERR, 'the run exits DATAERR') or diag($err);
	like(unfolded($err), qr/\bbehind\b/, 'naming the state');
	is(remote_sha($h, $h->slug('qa')), $before_q, 'and nothing was delivered');
};

done_testing;
