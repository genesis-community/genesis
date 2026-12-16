#!/usr/bin/env perl
# Proves the first half of D231: the copies a repository- or hybrid-store
# deploy left in .genesis/manifests are read from control as committed,
# because deployment branches never carry them and a pipeline commits
# nothing back.  The tree in front of the command is not consulted, and a
# control that holds no copy says so rather than answering an empty one.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;

# commit_copies - write .genesis/manifests files where copy A stands, and commit
sub commit_copies {
	my ($h, %files) = @_;
	my $prefix = $h->{root} ? "$h->{root}/" : '';
	for my $name (sort keys %files) {
		put_file($h->a . "/$prefix.genesis/manifests/$name", $files{$name});
	}
	run({dir => $h->a}, 'git', 'add', '-f', '.');
	run({dir => $h->a}, 'git', 'commit', '-q', '-m', 'deploy copies');
}

sub top_in {
	my ($h, $dir) = @_;
	require Genesis::Top;
	local %ENV = %ENV;
	return Genesis::Top->new($h->a . ($dir ? "/$dir" : ''), no_vault => 1);
}

my %COPIES = (
	'lab.yml'        => "---\nname: lab\n",
	'lab.vars'       => "---\nvar: 1\n",
	'lab-state.json' => "{\"current_vm_cid\":\"i-1\"}\n",
	'lab-store.yml'  => "---\nstore: 1\n",
);

subtest "control's copies are read on a branch that does not carry them" => sub {
	plan tests => 6;

	my $h = make_harness(envs => ['lab'], vault => 0);
	stand_on($h, $h->control);
	commit_copies($h, %COPIES);
	push_from($h, 'a', $h->control);
	local_branch($h, 'deploy/lab', at => $h->control);
	stand_on($h, 'deploy/lab');
	run({dir => $h->a}, 'git', 'rm', '-q', '-r', '.genesis/manifests');
	run({dir => $h->a}, 'git', 'commit', '-q', '-m', 'not shipped');

	my ($copies, $why) = top_in($h)->control_manifest_copies('lab');
	is($why, undef, 'it gives no reason, because it found them');
	is($copies->{manifest}, $COPIES{'lab.yml'},        'the manifest copy');
	is($copies->{vars},     $COPIES{'lab.vars'},       'the vars copy');
	is($copies->{state},    $COPIES{'lab-state.json'}, 'the state copy');
	is($copies->{store},    $COPIES{'lab-store.yml'},  'the store copy');
	like($copies->{commit}, qr/^[0-9a-f]{40}$/, "and the control commit it read");
};

subtest 'a deployment root under a directory is read at its prefix' => sub {
	plan tests => 2;

	my $h = make_harness(envs => ['lab'], root => 'bosh', vault => 0);
	stand_on($h, $h->control);
	commit_copies($h, 'lab.yml' => $COPIES{'lab.yml'});
	push_from($h, 'a', $h->control);

	my ($copies, $why) = top_in($h, 'bosh')->control_manifest_copies('lab');
	is($why, undef, 'it finds the copy under bosh/');
	is($copies->{manifest}, $COPIES{'lab.yml'}, 'and reads it');
};

subtest "a state file under its older -state.yml name is the state" => sub {
	plan tests => 2;

	my $h = make_harness(envs => ['lab'], vault => 0);
	stand_on($h, $h->control);
	commit_copies($h, 'lab.yml' => $COPIES{'lab.yml'}, 'lab-state.yml' => "{\"old\":1}\n");
	push_from($h, 'a', $h->control);
	is(top_in($h)->control_manifest_copies('lab')->{state}, "{\"old\":1}\n",
		'the -state.yml copy is read when there is no -state.json');

	commit_copies($h, 'lab-state.json' => "{\"new\":1}\n");
	push_from($h, 'a', $h->control);
	is(top_in($h)->control_manifest_copies('lab')->{state}, "{\"new\":1}\n",
		'and -state.json wins where both are committed');
};

subtest 'control holding no copy says so, and nothing is made up' => sub {
	plan tests => 4;

	my $h = make_harness(envs => ['lab'], vault => 0);
	stand_on($h, $h->control);
	# In the working tree only: the reader is control's, not the tree's.
	put_file($h->a . '/.genesis/manifests/lab.yml', $COPIES{'lab.yml'});

	my $top = top_in($h);
	my ($copies, $why) = $top->control_manifest_copies('lab');
	is($copies, undef, 'no copies');
	like($why, qr{\.genesis/manifests/lab\.yml}, 'the reason names the file looked for');
	like($why, qr{\Q@{[$h->control]}\E}, 'and the control it looked on');
	is(scalar($top->control_manifest_copies('lab')), undef,
		'asked for one value, it answers undef');
};

subtest "control's unpublished copy is not read" => sub {
	plan tests => 1;

	my $h = make_harness(envs => ['lab'], vault => 0);
	stand_on($h, $h->control);
	commit_copies($h, 'lab.yml' => $COPIES{'lab.yml'});

	my (undef, $why) = top_in($h)->control_manifest_copies('lab');
	like($why, qr{lab\.yml}, 'a copy committed and never pushed is not control as committed');
};

subtest 'a deployment root under no git control has no control to read' => sub {
	plan tests => 2;

	my $dir = helper::workdir('copies-not-under-git');
	put_file("$dir/.genesis/config", join("\n",
		'---', 'deployment_type: thing', 'version: "3"',
		'creator_version: 3.2.0', ''));
	put_file("$dir/.genesis/manifests/lab.yml", $COPIES{'lab.yml'});
	require Genesis::Top;
	my $top = do {local %ENV = %ENV; Genesis::Top->new($dir, no_vault => 1)};

	my ($copies, $why) = $top->control_manifest_copies('lab');
	is($copies, undef, 'no copies');
	like($why, qr/no control branch/i, 'the reason says there is no control to read');
};

done_testing;
