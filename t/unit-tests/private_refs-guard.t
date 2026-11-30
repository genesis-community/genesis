#!/usr/bin/env perl
# Genesis is public, so a commit must not name what only its authors can
# open: an issue-tracker key, an internal project, a private URL.  The
# sanity test no-private-refs.t reads the tracked files, and only where its
# patterns are supplied.  That left two gaps: a commit message is no tracked
# file, and a clone with no patterns in its environment checked nothing.
#
# t/bin/private-refs closes both.  It reads the same patterns, from the
# environment or from a file kept in the clone's git directory and never
# tracked, and the hooks in .githooks call it: on a commit's message, on
# the lines a commit adds, and on the messages of commits about to be
# pushed.  With no patterns it checks nothing and refuses nothing, since an
# outside contributor has no such names to leak.
#
# The patterns here are made up.  The real ones are never written in this
# repository.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use Test::More;
use File::Temp qw/tempdir/;
use Cwd qw/abs_path/;

use Genesis;

my $tool = abs_path('t/bin/private-refs');
my $top  = abs_path('.');
my $dir  = tempdir(CLEANUP => 1);
my $repo = "$dir/repo";

my $PATTERNS = "# made-up shapes\nHUSHPROJ-[0-9]+\n\n(?i)quietclient\n";

sub git {
	my $out = qx(cd '$repo' && git -c user.name=Test -c user.email=test\@example.com @_ 2>&1);
	die "git @_ failed: $out" if $?;
	return $out;
}

# guard - run the tool in the scratch repository; returns (exit code, output)
sub guard {
	my ($env, @args) = @_;
	local %ENV = %ENV;
	delete @ENV{qw/GENESIS_PRIVATE_REF_PATTERNS GENESIS_PRIVATE_REF_PATTERNS_FILE/};
	$ENV{$_} = $env->{$_} for keys %$env;
	my $out = qx(cd '$repo' && '$tool' @args 2>&1);
	return ($? >> 8, $out);
}

mkdir $repo;
git('init -q -b main');
put_file("$repo/README", "a public line\n");
git('add README');
git("commit -q -m 'Start the scratch repository'");

my %with = (GENESIS_PRIVATE_REF_PATTERNS => $PATTERNS);

subtest 'a commit message is refused for a private reference' => sub {
	put_file("$dir/clean", "Fix the widget\n\nIt was loose.\n");
	put_file("$dir/keyed", "Fix the widget\n\nThis closes HUSHPROJ-948 at last.\n");
	put_file("$dir/named", "Fix what the QuietClient trial met\n");
	put_file("$dir/commented", "Fix the widget\n\n# HUSHPROJ-948 is only in a comment git strips\n");

	my ($rc, $out) = guard(\%with, 'message', "'$dir/clean'");
	is($rc, 0, 'a clean message passes');
	is($out, '', 'and says nothing');

	($rc, $out) = guard(\%with, 'message', "'$dir/keyed'");
	is($rc, 1, 'a message with a tracker key is refused');
	like($out, qr/line 3: This closes HUSHPROJ-948 at last\./, 'naming the line');
	like($out, qr/public/, 'and saying why');
	unlike($out, qr/\Q[0-9]+\E|quietclient/, 'without printing the patterns');

	($rc, $out) = guard(\%with, 'message', "'$dir/named'");
	is($rc, 1, 'a message with a private name is refused, whatever its case');

	($rc) = guard(\%with, 'message', "'$dir/commented'");
	is($rc, 0, 'a comment line, which git strips from the message, is not read');
};

subtest 'the patterns come from the environment, a named file, or the git directory' => sub {
	put_file("$dir/keyed", "Close HUSHPROJ-12\n");
	my ($rc) = guard({}, 'message', "'$dir/keyed'");
	is($rc, 0, 'with no patterns anywhere, nothing is checked and nothing refused');

	put_file("$dir/patterns", $PATTERNS);
	($rc) = guard({GENESIS_PRIVATE_REF_PATTERNS_FILE => "$dir/patterns"}, 'message', "'$dir/keyed'");
	is($rc, 1, 'a file named in the environment supplies them');

	put_file("$repo/.git/private-ref-patterns", $PATTERNS);
	($rc) = guard({}, 'message', "'$dir/keyed'");
	is($rc, 1, 'and so does private-ref-patterns in the git directory, which is never tracked');
	my ($prc, $listed) = guard({}, 'patterns');
	is($prc, 0, 'the patterns in use can be printed, for the sanity test to read');
	like($listed, qr/^HUSHPROJ-\[0-9\]\+$/m, 'one to a line');
	unlink "$repo/.git/private-ref-patterns";

	my ($brc, $bout) = guard({GENESIS_PRIVATE_REF_PATTERNS => "HUSH(PROJ\n"}, 'message', "'$dir/keyed'");
	is($brc, 2, 'a pattern that does not compile stops the check, and so the commit');
	like($bout, qr/does not compile/, 'saying so');
};

subtest 'the lines a commit adds are refused for a private reference' => sub {
	put_file("$repo/notes.md", "one\ntwo\n");
	git('add notes.md');
	my ($rc) = guard(\%with, 'staged');
	is($rc, 0, 'clean staged lines pass');

	put_file("$repo/notes.md", "one\ntwo\nsee HUSHPROJ-7 for why\n");
	git('add notes.md');
	my $out;
	($rc, $out) = guard(\%with, 'staged');
	is($rc, 1, 'a staged line with a tracker key is refused');
	like($out, qr/notes\.md:3: see HUSHPROJ-7 for why/, 'naming the file and line');
	git("commit -q -m 'Keep a note'");

	# Taking such a line out is the remedy, so it must not be refused.
	put_file("$repo/notes.md", "one\ntwo\nsee the note on widgets for why\n");
	git('add notes.md');
	($rc) = guard(\%with, 'staged');
	is($rc, 0, 'a commit that removes the reference passes');
	git("commit -q -m 'Say what the note stood for'");
};

subtest 'commits about to be pushed are refused for a private reference in a message' => sub {
	chomp(my $base = git('rev-parse HEAD'));
	put_file("$repo/a", "a\n");
	git('add a');
	git("commit -q -m 'Add a' -m 'Nothing private here.'");
	chomp(my $clean = git('rev-parse HEAD'));
	put_file("$repo/b", "b\n");
	git('add b');
	git("commit -q -m 'Add b' -m 'Met by the quietclient trial.'");
	chomp(my $named = git('rev-parse HEAD'));

	my ($rc) = guard(\%with, 'commits', $base, $clean);
	is($rc, 0, 'a range of clean commits passes');

	my $out;
	($rc, $out) = guard(\%with, 'commits', $base, $named);
	is($rc, 1, 'a range holding one such commit is refused');
	my $short = substr($named, 0, 8);
	like($out, qr/\Q$short\E.*Add b/, 'naming the commit');
	like($out, qr/Met by the quietclient trial\./, 'and the line');
	unlike($out, qr/Add a\b/, 'and not the clean one');
};

subtest 'the tracked hooks call the guard' => sub {
	for my $hook (qw/commit-msg pre-commit pre-push/) {
		ok(-x "$top/.githooks/$hook", "$hook is there and can be run");
		like(Genesis::slurp("$top/.githooks/$hook"), qr{t/bin/private-refs}, "and $hook calls the guard");
	}

	# The commit-msg hook is handed the message file, and refuses as the
	# guard does.
	put_file("$dir/keyed", "Close HUSHPROJ-12\n");
	local %ENV = (%ENV, %with);
	my $out = qx(cd '$top' && .githooks/commit-msg '$dir/keyed' 2>&1);
	is($? >> 8, 1, 'the commit-msg hook refuses a message the guard refuses');
	like($out, qr/HUSHPROJ-12/, 'and shows the line');
};

done_testing;
