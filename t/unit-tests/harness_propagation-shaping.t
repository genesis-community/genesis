#!/usr/bin/env perl
# The harness can amend a
# tip, make a branch R never had, take the control branch away entirely,
# rename the remotes, cut a branch no delivery made, write one config key,
# and arm a push to R for the middle of the next run.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

subtest 'an amended tip keeps the old message in the body' => sub {
	plan tests => 3;

	my $h = make_harness(envs => ['qa'], vault => 0);
	init_branch($h, 'qa');
	my $control = $h->git('a')->sha($h->control);
	my $first = deliver($h, 'qa', control => $control);

	my $amended = amend_tip($h, $h->slug('qa'),
		subject => 'Correct the instance count');

	isnt($amended, $first, 'the tip is a different commit');
	my ($subject) = run({dir => $h->r}, 'git', 'log', '-1', '--format=%s',
		$h->slug('qa'));
	chomp $subject;
	is($subject, 'Correct the instance count', 'with the new subject');
	is(harness_marker($h, $h->slug('qa')), $control,
		'and the marker pushed down into the body');
};

subtest 'a branch R never had, and a control branch that exists nowhere' => sub {
	plan tests => 4;

	my $h = make_harness(envs => ['qa'], vault => 0);
	local_branch_only($h, 'qa');

	ok(exists refs_in($h->a)->{'refs/heads/' . $h->slug('qa')},
		'copy A carries the deployment branch');
	is(remote_sha($h, $h->slug('qa')), undef, 'and R has never had it');

	my $g = make_harness(envs => ['qa'], vault => 0);
	unset_control($g);
	is(remote_sha($g, $g->control), undef, 'control is gone from R');
	isnt(branch_of($g->a), $g->control, 'and copy A stands somewhere else');
};

subtest 'the remotes can be renamed and the upstream cleared' => sub {
	plan tests => 3;

	my $h = make_harness(envs => ['qa'], vault => 0);
	set_remotes($h, copy => 'a',
		remotes  => {dev => $h->r, origin => $h->r},
		upstream => 0);

	my ($remotes) = run({dir => $h->a}, 'git', 'remote');
	chomp $remotes;
	is_deeply([sort split /\n/, $remotes], ['dev', 'origin'],
		'the copy carries both remotes');

	my $upstream = run({dir => $h->a, passfail => 1}, 'git', 'config',
		'--get', 'branch.' . $h->control . '.remote');
	ok(!$upstream, 'and the control branch has no upstream');

	my $git = set_remotes($h, copy => 'a', upstream => 'dev');
	isa_ok($git, 'Service::Git', 'set_remotes hands back the handle');
};

subtest 'a remote can be added without being talked to' => sub {
	plan tests => 2;

	# A row that hands the copy a url only so that something can read it,
	# such as the github url a derivation parses, wants the remote and not
	# the conversation.  The tracking refs are the evidence, because a
	# fetch that ran would have written them and a fetch that never ran
	# leaves the namespace empty.
	my $h = make_harness(envs => ['qa'], vault => 0);
	set_remotes($h, remotes => {origin => $h->r, mirror => $h->r}, fetch => 0);
	ok(!grep({m{^refs/remotes/mirror/}} keys %{refs_in($h->a)}),
		'fetch => 0 leaves the remote with no tracking refs');

	set_remotes($h, remotes => {origin => $h->r, mirror => $h->r});
	ok(scalar grep({m{^refs/remotes/mirror/}} keys %{refs_in($h->a)}),
		'and the default still fetches every remote it is given');
};

subtest 'one config key, a plain branch, and an armed push to R' => sub {
	plan tests => 4;

	my $h = make_harness(envs => ['qa'], vault => 0);
	my $path = set_repo_config($h, 'pipeline.source_control.control_requires_pr', 1);
	like($path, qr{\.genesis/config$}, 'the config file is named back');
	like(slurp($h->a . '/' . $path), qr/control_requires_pr/,
		'and it carries the key');

	my $sha = local_branch($h, 'rolling/qa', push => 1);
	is(remote_sha($h, 'rolling/qa'), $sha,
		'a branch no delivery made stands on R');

	init_branch($h, 'qa');
	refresh($h, 'a', $h->slug('qa'));
	my $armed = move_on_r_at($h, $h->slug('qa'), at => 'push');
	isnt(remote_sha($h, $h->slug('qa')), $armed,
		'the armed commit has not reached R yet');
};

subtest 'the armed push moves R in the middle of the run' => sub {
	plan tests => 4;

	my $h      = make_harness(envs => ['qa'], vault => 0);
	my $branch = $h->slug('qa');
	my $base   = init_branch($h, 'qa');
	refresh($h, 'a', $branch);

	# Copy A needs work of its own, so the push the child makes is a real one
	# that has to reach R rather than a no-op git answers on its own.
	my $mine = commit_on_control($h, branch => $branch,
		files => {'mine.yml' => "---\nmine: true\n"}, push => 0);

	my $armed = move_on_r_at($h, $branch, at => 'push');
	is(remote_sha($h, $branch), $base, 'R still stands where the run expects');

	my ($out) = _push_in_child($h, $branch);

	is(remote_sha($h, $branch), $armed,
		'the armed action moved R at the push step');
	like($out, qr/result:0/,
		"copy A's own push still ran and found R moved");
	isnt(remote_sha($h, $branch), $mine, 'so its commit never reached R');
};

# _push_in_child - push one branch from a child perl, under the environment a
# spawned command runs in.  It is machinery the rows around it need rather
# than repository state, so it sits beside them.  The child prints the result
# rather than exiting on it, because a wrapper that ran the armed action and
# then failed to delegate would answer undef and exit just as a rejected push
# does.
#
# The environment comes from the harness it was handed, which reads the plan
# and the log off that harness rather than off the environment, so a file
# holding two harnesses pushes under the plan the one it names armed and not
# under whichever armed last.
sub _push_in_child {
	my ($h, $branch) = @_;
	return $h->run_in_child(
		'use Service::Git;
		 my $r = Service::Git->new($ARGV[0])->push(
		 	remote => "origin", refs => [{branch => $ARGV[1]}]);
		 print "result:", (ref($r) eq "ARRAY" && @$r ? $r->[0]{ok} : "none"), "\n";',
		$h->a, $branch);
}

subtest 'a pushing child runs under its own harness plan' => sub {
	plan tests => 3;

	my $one    = make_harness(envs => ['qa'], vault => 0);
	my $branch = $one->slug('qa');
	init_branch($one, 'qa');
	refresh($one, 'a', $branch);
	commit_on_control($one, branch => $branch,
		files => {'mine.yml' => "---\nmine: true\n"}, push => 0);
	my $armed = move_on_r_at($one, $branch, at => 'push');

	# A second harness arms after the first, so the environment every child
	# would read names the second harness's plan and its log.
	my $two = make_harness(envs => ['dev'], vault => 0);
	init_branch($two, 'dev');
	refresh($two, 'a', $two->slug('dev'));
	move_on_r_at($two, $two->slug('dev'), at => 'push');

	my ($out) = _push_in_child($one, $branch);

	is(remote_sha($one, $branch), $armed,
		"the action the first harness armed fired in the first harness's child");
	like($out, qr/result:0/, "so copy A's own push found R moved");
	like(slurp($one->{fault}{log}), qr/\["push"/,
		"and the call landed in the first harness's own step log");
};

subtest 'a second harness arms its own plan, not the first harness plan' => sub {
	plan tests => 4;

	my $one = make_harness(envs => ['qa'], vault => 0);
	init_branch($one, 'qa');
	refresh($one, 'a', $one->slug('qa'));
	move_on_r_at($one, $one->slug('qa'), at => 'push');
	my $first = $ENV{GENESIS_HARNESS_GIT_PLAN};

	my $two = make_harness(envs => ['dev'], vault => 0);
	init_branch($two, 'dev');
	refresh($two, 'a', $two->slug('dev'));
	move_on_r_at($two, $two->slug('dev'), at => 'push');
	my $second = $ENV{GENESIS_HARNESS_GIT_PLAN};

	isnt($second, $first, 'the second harness armed a plan file of its own');
	my ($b_one, $b_two) = ($one->b, $two->b);
	like(slurp($second), qr/\Q$b_two\E/,
		'whose armed push runs in its own copy B');
	like(slurp($first), qr/\Q$b_one\E/, 'and the first harness keeps its own');
	unlike(slurp($first), qr/\Q$b_two\E/,
		'which the second one never wrote into');
};

subtest 'the two shapes an environment file refuses are named' => sub {
	plan tests => 6;

	my $h = make_harness(envs => ['qa'], vault => 0);

	ok(!eval {write_env_file($h, 'qa',
			genesis  => {pipeline => 'a scalar'},
			pipeline => {manual_gate => 1}); 1},
		'a scalar under genesis beside a pipeline block is refused');
	like($@, qr/genesis\.pipeline is not a hash/,
		'and the refusal names the key that cannot fold');

	ok(!eval {write_env_file($h, 'qa',
			genesis => {pipeline => {track_additional_files => [[]]}}); 1},
		'a list holding a reference is refused');
	like($@, qr/the list pipeline\.track_additional_files/,
		'and the refusal names the whole path, not the leaf alone');

	ok(!eval {write_env_file($h, 'qa',
			pipeline => {track_additional_files => [[]]}); 1},
		'the same list handed in through the pipeline option is refused too');
	like($@, qr/the list pipeline\.track_additional_files/,
		'and both routes into the writer name the one path');
};

subtest 'a whole configuration can be staged without a commit' => sub {
	plan tests => 2;

	my $h = make_harness(envs => ['qa'], vault => 0);
	my $before = ref_in($h->a, $h->control);
	Harness::Propagation::_write_whole_config($h,
		{deployment_type => 'bosh', version => '3'}, commit => 0);

	is(ref_in($h->a, $h->control), $before,
		'the control branch has not moved');
	my ($staged) = run({dir => $h->a}, 'git', 'diff', '--cached',
		'--name-only');
	like($staged, qr{\.genesis/config}, 'and the file is waiting in the index');
};

subtest 'a kit lands its contents at dev, not a directory below it' => sub {
	plan tests => 2;

	my $h = make_harness(envs => ['qa'], vault => 0, kit => 'exodus-reader');
	# The second install meets a dev directory that is already there, which
	# is the shape a copy of the directory itself gets wrong.
	Harness::Propagation::_install_kit($h, $h->a);

	ok(-f $h->a . '/dev/kit.yml', 'the kit file is at dev');
	ok(!-d $h->a . '/dev/exodus-reader',
		'and the kit has no directory of its own below it');
};

subtest 'a root creation that dies leaves no scratch root named' => sub {
	plan tests => 2;

	require Genesis::Top;
	local $ENV{GENESIS_ROOT} = 'the-root-this-row-set';

	# The create below is replaced, which the fixture cache cannot see, so
	# the build is made afresh rather than restored.
	local $ENV{GENESIS_HARNESS_NO_CACHE} = 1;

	# The create points GENESIS_ROOT at the scratch directory it is building
	# in, and the harness points it at the real root only once the move is
	# done, so a create that dies leaves the scratch name standing.
	no warnings 'redefine', 'once';
	local *Genesis::Top::create = sub {
		$ENV{GENESIS_ROOT} = 'the-scratch-the-create-was-building-in';
		die "the create refused\n";
	};

	ok(!eval {make_harness(envs => ['qa'], vault => 0); 1},
		'the create that died took the harness build down with it');
	is($ENV{GENESIS_ROOT}, 'the-root-this-row-set',
		'and the scratch root it named is not left standing');
};

subtest 'a root creation that dies puts the vault names back' => sub {
	plan tests => 2;

	my $h = make_harness(envs => ['qa'], vault => 0);
	require Genesis::Top;
	local $ENV{SAFE_TARGET} = 'the-target-this-row-set';

	# The create below is replaced, which the fixture cache cannot see, so
	# the build is made afresh rather than restored.
	local $ENV{GENESIS_HARNESS_NO_CACHE} = 1;

	# A create that dies after it has pointed the two names at the root it
	# was building, which is the path a save and a restore written either
	# side of the call never reaches.
	no warnings 'redefine', 'once';
	local *Genesis::Top::create = sub {
		$ENV{SAFE_TARGET}          = 'the-target-the-create-set';
		$ENV{GENESIS_TARGET_VAULT} = 'the-vault-the-create-set';
		die "the create refused
";
	};

	ok(!eval {add_deployment_root($h, type => 'vault', envs => []); 1},
		'the create that died took the caller down with it');
	is($ENV{SAFE_TARGET}, 'the-target-this-row-set',
		'and the name it set is back as the row left it');
};

subtest 'the seeded pipeline section takes the shapes the option names' => sub {
	plan tests => 9;

	my $on = make_harness(envs => ['qa'], vault => 0, pipeline => 1,
		source_control => {control_requires_pr => 'true'});
	my ($enabled, $rc) = load_yaml_file($on->a . '/.genesis/config');
	is($rc, 0, 'the seeded configuration parses');
	is($enabled->{pipeline}{enabled}, 1, 'one is an enabled pipeline');
	is($enabled->{pipeline}{provider}{type}, 'manual', 'carrying the provider');
	is($enabled->{pipeline}{source_control}{control_requires_pr}, 'true',
		'with the source_control keys the harness was declared with');

	my ($off) = load_yaml_file(make_harness(envs => ['qa'], vault => 0,
		pipeline => 0)->a . '/.genesis/config');
	ok(!$off->{pipeline}{enabled}, 'zero is a section whose enabled is false');
	ok(exists $off->{pipeline}{provider}, 'and the section is written anyway');

	my ($none) = load_yaml_file(make_harness(envs => ['qa'], vault => 0,
		pipeline => 'none')->a . '/.genesis/config');
	ok(!exists $none->{pipeline}, 'the string none writes no section at all');

	my ($keys) = load_yaml_file(make_harness(envs => ['qa'], vault => 0,
		pipeline => {track_dependencies => 1})->a . '/.genesis/config');
	is($keys->{pipeline}{track_dependencies}, 1,
		'and a hashref sets the repository-wide keys');

	my $pr = make_harness(envs => ['qa'], vault => 0, mode => 'pr');
	my ($env) = load_yaml_file($pr->a . '/qa.yml');
	ok($env->{genesis}{pipeline}{require_pr},
		'pr mode lands on the environment file rather than the section');
};

subtest 'an arrayref renders as a YAML list at either depth' => sub {
	plan tests => 7;

	my $h = make_harness(envs => ['qa'], vault => 0);
	my $path = write_env_file($h, 'qa',
		genesis  => {min_version => '3.2.0', features => ['a', 'b']},
		pipeline => {track_dependencies => ['x', 'y'], auto => 1},
		commit   => 0);

	my $body = slurp($h->a . '/' . $path);
	like($body, qr/^  features:\n    - a\n    - b$/m,
		'a list under genesis is written as a list');
	like($body, qr/^    track_dependencies:\n      - x\n      - y$/m,
		'and so is one a level deeper');
	like($body, qr/^  min_version: 3\.2\.0$/m, 'a scalar is still a scalar');

	my ($env, $rc) = load_yaml_file($h->a . '/' . $path);
	is($rc, 0, 'the file parses');
	is_deeply($env->{genesis}{pipeline}{track_dependencies}, ['x', 'y'],
		'and the list reads back as the list it was given');

	# A site file used to carry nested entries with no genesis key above them,
	# which is a file no YAML reader will load at all.
	my $site = write_env_file($h, 'qa', site => 'ops',
		pipeline => {auto => 1}, commit => 0);
	my ($merged, $src) = load_yaml_file($h->a . '/' . $site);
	is($src, 0, 'a site file carrying nested entries parses too');
	is($merged->{genesis}{pipeline}{auto}, 1, 'with the genesis key above them');
};

# params is the block a kit's own values live in, and it is where a row that
# wants a commit the walk routes as a delta changes a value, so the writer has
# to put it at the top level of the file rather than under genesis.
subtest 'params is written as a top-level block' => sub {
	plan tests => 4;

	my $h = make_harness(envs => ['qa'], vault => 0);
	my $path = write_env_file($h, 'qa',
		params => {tuned => 3, label => 'first'}, commit => 0);

	my $body = slurp($h->a . '/' . $path);
	like($body, qr/^params:\n/m, 'the block sits at the top level');
	like($body, qr/^  tuned: 3$/m, 'and carries the value it was given');

	my ($env, $rc) = load_yaml_file($h->a . '/' . $path);
	is($rc, 0, 'the file parses');
	is_deeply($env->{params}, {tuned => 3, label => 'first'},
		'and params reads back as the hash it was given');
};

# A delivery can be left carrying a path that
# has since fallen out of the tracked set.
subtest 'a delivery whose tracked set has since shrunk' => sub {
	plan tests => 3;

	my $h = make_harness(envs => ['qa'], root => 'bosh');
	my $source = stale_set_delivery($h);

	ok($source, 'the control commit whose delivery must remove a path');
	my $delivered = files_at($h, $h->slug('qa'));
	ok(exists $delivered->{'bosh/ops/extra.yml'},
		'the branch still holds the path that fell out of the set');
	my @now = propagation_set($h, 'qa', at => $source);
	ok(!(grep {$_ eq 'bosh/ops/extra.yml'} @now),
		'and the set at the new control commit no longer names it');
};

# The tracked list is what narrows the set, so the reader has to answer for a
# path the environment file names and for one under the same kind that it
# leaves out.
subtest 'a declared tracked list decides which ops paths are in' => sub {
	plan tests => 3;

	my $h = make_harness(envs => ['qa'], vault => 0);
	my $path = write_env_file($h, 'qa',
		genesis => {pipeline => {track_additional_files => ['ops/named.yml']}});
	my $control = commit_on_control($h,
		files   => {
			'ops/named.yml' => "---\nnamed: true\n",
			'ops/other.yml' => "---\nother: true\n",
		},
		message => 'Add two ops files',
		push    => 1,
	);

	like(slurp($h->a . '/' . $path),
		qr{^  pipeline:\n    track_additional_files:\n      - ops/named\.yml$}m,
		'the list is written under genesis.pipeline');
	my @set = propagation_set($h, 'qa', at => $control);
	ok(scalar(grep {$_ eq 'ops/named.yml'} @set),
		'the path the list names is in the set');
	is_deeply([grep {$_ eq 'ops/other.yml'} @set], [],
		'and the one under the same kind that it leaves out is not');
};

# The product reads the list from genesis.pipeline, so a list written at the
# old top-level spelling is a key the reader never looks at and the kind it
# used to narrow stands whole.
subtest 'a tracked list at the old spelling narrows nothing' => sub {
	plan tests => 2;

	my $h = make_harness(envs => ['qa'], vault => 0);
	write_env_file($h, 'qa',
		genesis => {track_additional_files => ['ops/named.yml']});
	my $control = commit_on_control($h,
		files   => {
			'ops/named.yml' => "---\nnamed: true\n",
			'ops/other.yml' => "---\nother: true\n",
		},
		message => 'Add two ops files',
		push    => 1,
	);

	my @set = propagation_set($h, 'qa', at => $control);
	ok(scalar(grep {$_ eq 'ops/named.yml'} @set),
		'the path the old spelling names is in the set anyway');
	ok(scalar(grep {$_ eq 'ops/other.yml'} @set),
		'and so is the one it leaves out, because nothing narrowed the kind');
};

# A file can be put in copy A's index
# or edited in its working tree with its path handed back.
subtest 'a staged path and an edited path each hand their path back' => sub {
	plan tests => 4;

	my $h = make_harness(envs => ['qa'], vault => 0);

	my $staged = stage_unrelated($h, 'notes.txt');
	is($staged, 'notes.txt', 'the staged path is handed back');
	my ($index) = run({dir => $h->a}, 'git', 'diff', '--cached', '--name-only');
	chomp $index;
	like($index, qr/\bnotes\.txt\b/, 'and it is in the index');

	my $edited = modify_unrelated($h, 'qa.yml');
	is($edited, 'qa.yml', 'the edited path is handed back');
	my ($tree) = run({dir => $h->a}, 'git', 'diff', '--name-only');
	chomp $tree;
	like($tree, qr/\bqa\.yml\b/, 'and it is modified and not staged');
};


# Proves the setup half of the propagation set's eighth kind: a kit can be
# named by a path as well as by a bare name, and the embedded genesis the set
# now carries can be seeded on the control branch.
subtest 'a kit is named by a bare name or by a path under the checkout' => sub {
	plan tests => 2;

	my $bare = make_harness(envs => ['qa'], vault => 0, kit => 'exodus-reader');
	my ($named) = run({dir => $bare->a}, 'git', 'show', 'HEAD:dev/kit.yml');
	like($named, qr/name:\s+exodus-reader/,
		'a bare name resolves under t/kits/');

	my $path = make_harness(envs => ['qa'], vault => 0,
		kit => 't/src/ops-blueprint');
	my ($by_path) = run({dir => $path->a}, 'git', 'show', 'HEAD:dev/kit.yml');
	like($by_path, qr/name:\s+ops-blueprint/,
		'and a value carrying a slash is a path under the checkout root');
};

subtest 'the embedded genesis is seeded where a row asks for it' => sub {
	plan tests => 3;

	my $h = make_harness(envs => ['qa'], vault => 0, embed => 1);
	ok(scalar(grep {$_ eq '.genesis/bin/genesis'} @{tree_of($h->a, $h->control)}),
		'the stub is committed on the control branch');
	ok(-x $h->a . '/.genesis/bin/genesis',
		'and it is executable, the way the embedded genesis has to be');

	my $without = make_harness(envs => ['qa'], vault => 0);
	ok(!scalar(grep {$_ eq '.genesis/bin/genesis'}
		@{tree_of($without->a, $without->control)}),
		'a harness that did not ask for one has no such file');
};

done_testing;
