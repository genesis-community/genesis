#!/usr/bin/env perl
# The harness says so when a file it wrote did not reach the index.
#
# A row builds its repository by writing files and committing them.  The
# write and the `git add` went unchecked, so where either failed, the row went
# on to the commit and died there with git's "nothing to commit, working tree
# clean", which names neither the file nor what happened to it.  That was seen
# once in a full run and could not be traced, since the failure had left no
# word of its own.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;
use POSIX ();

use Genesis;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

# What the code died saying, or undef where it did not die.
sub died_saying(&) {
	my ($code) = @_;
	my $lived = eval { $code->(); 1 };
	return $lived ? undef : "$@";
}

subtest 'put_file dies where what it wrote did not reach the file' => sub {
	# A pipe whose reader leaves without reading: the open succeeds, and
	# the write cannot finish.
	my $fifo = "$ENV{HOME}/reader-gone";
	POSIX::mkfifo($fifo, 0600) or die "cannot make $fifo: $!\n";

	my $reader = fork() // die "cannot fork: $!\n";
	if (!$reader) {
		open my $in, '<', $fifo or POSIX::_exit(1);
		POSIX::_exit(0);
	}

	local $SIG{PIPE} = 'IGNORE';
	local $SIG{ALRM} = sub { die "put_file did not return\n" };
	alarm 30;
	my $said = died_saying { put_file($fifo, 'x' x (4 * 1024 * 1024)) };
	alarm 0;
	waitpid($reader, 0);

	ok(defined $said, 'it dies');
	like($said // '', qr/\Q$fifo\E/, 'naming the file');
	unlike($said // '', qr/did not return/, 'and does not wait on it');

	my $plain = "$ENV{HOME}/plain.yml";
	is(died_saying { put_file($plain, "---\nplain: 1\n") }, undef, 'a write that lands does not');
	is(-s $plain, 13, 'and the file holds it');
};

subtest 'a file git will not stage stops the row where it was written' => sub {
	my $h = make_harness(envs => ['qa'], vault => 0);
	commit_on_control($h, files => {'ops/shared.yml' => "---\nshared: 0\n"}, message => 'seed a shared file');

	# Another git holds the index: the add fails, and said so to nobody.
	put_file($h->a . '/.git/index.lock', '');
	my $said = died_saying {
		commit_on_control($h, files => {'ops/shared.yml' => "---\nshared: 1\n"}, message => 'bump it');
	};
	unlink $h->a . '/.git/index.lock';

	ok(defined $said, 'the row dies');
	like($said // '', qr/Failed to stage ops\/shared\.yml/, 'at the add, naming the file');
	unlike($said // '', qr/Failed to commit/, 'and not at the commit after it');
};

subtest 'a file git staged as it was stops the row, saying what the index holds' => sub {
	my $h = make_harness(envs => ['qa'], vault => 0);
	commit_on_control($h, files => {'ops/shared.yml' => "---\nshared: 0\n"}, message => 'seed a shared file');

	# git is told not to look at the file, which is what its stat cache
	# does of its own accord where it takes a rewritten file for unchanged:
	# the add exits 0 and stages nothing.
	run({dir => $h->a, onfailure => 'Failed to flag the shared file'},
		'git', 'update-index', '--assume-unchanged', 'ops/shared.yml');
	my $said = died_saying {
		commit_on_control($h, files => {'ops/shared.yml' => "---\nshared: 1\n"}, message => 'bump it');
	};

	ok(defined $said, 'the row dies');
	like($said // '', qr/ops\/shared\.yml/, 'naming the file');
	like($said // '', qr/the index does not hold what the file does/, 'and what is wrong with it');
	like($said // '', qr/file:\s+14 bytes/, 'with the file as it stands');
	like($said // '', qr/index:\s+[0-9a-f]{7,}/, 'what the index has for it');
	like($said // '', qr/flag:\s+h\b/, 'and the flag git lists it under');
	unlike($said // '', qr/nothing to commit/, 'not git\'s word that there is nothing to commit');

	# The same check stands behind an environment file's write.
	run({dir => $h->a, onfailure => 'Failed to flag the environment file'},
		'git', 'update-index', '--assume-unchanged', 'qa.yml');
	$said = died_saying { write_env_file($h, 'qa', params => {moved => 1}) };
	like($said // '', qr/qa\.yml.*the index does not hold what the file does/s,
		'an environment file git passed over is named the same way');
};

subtest 'a file that reaches the index is not questioned' => sub {
	my $h = make_harness(envs => ['qa'], vault => 0);
	commit_on_control($h, files => {'ops/shared.yml' => "---\nshared: 0\n"}, message => 'seed a shared file');

	is(died_saying {
		commit_on_control($h, files => {'ops/shared.yml' => "---\nshared: 1\n"}, message => 'bump it');
	}, undef, 'a rewrite of the same size is committed');

	# A file written as it already stands has no delta, and is staged as
	# it is: the commit is made for the file beside it.
	is(died_saying {
		commit_on_control($h, files => {
			'ops/shared.yml' => "---\nshared: 1\n",
			'ops/other.yml'  => "---\nother: 1\n",
		}, message => 'add another');
	}, undef, 'and so is a file written as it stood, beside one that changed');

	is(died_saying {
		commit_on_control($h, files => {'ops/other.yml' => undef}, message => 'remove it');
	}, undef, 'and a removal');
	is_deeply([grep {m{^ops/}} @{tree_of($h->a, 'HEAD')}], ['ops/shared.yml'],
		'leaving the tree the rows asked for');
};

done_testing;
