#!/usr/bin/env perl
# The release text is built by ci/scripts/release-notes from the commits
# since the last release.  It collects, from each commit's body, the blocks
# shaped
#
#   [New Features]
#
#   * One bullet per item.
#
# and publishes them under their headings.
#
# A release that spans a long history collects whatever blocks that history
# happens to hold, written at different times to different standards, some
# under headings that were never meant to be published.  A commit that
# carries a line starting "Release-Summary:" speaks for all of it: the blocks
# of every commit before it are dropped, and its own, with those of any
# commit after it, are the release text.
#
# These rows run the script itself against a small repository built here.
use strict;
use warnings;

use Test::More;
use File::Temp qw/tempdir/;
use FindBin;

my $SCRIPT = "$FindBin::Bin/../../ci/scripts/release-notes";

plan skip_all => 'the generator needs git' unless system('git --version >/dev/null 2>&1') == 0;

my $work = tempdir(CLEANUP => 1);

# The pipeline's image has no YAML module, and the generator reads YAML only
# for a kit's software versions, which this pipeline turns off.  Every run
# here is made with a YAML that dies on loading, so a generator that loads
# one it has no use for fails them all.
my $NO_YAML = "$work/no-yaml";
mkdir $NO_YAML or die $!;
{
	open my $fh, '>', "$NO_YAML/YAML.pm" or die $!;
	print $fh q{die "the YAML module was loaded\n";}, "\n";
	close $fh;
}

sub git {
	my ($dir, @args) = @_;
	local %ENV = (%ENV,
		GIT_AUTHOR_NAME  => 'A Tester', GIT_AUTHOR_EMAIL    => 'tester@example.com',
		GIT_COMMITTER_NAME => 'A Tester', GIT_COMMITTER_EMAIL => 'tester@example.com',
		GIT_CONFIG_GLOBAL => '/dev/null', GIT_CONFIG_SYSTEM => '/dev/null',
	);
	system('git', '-C', $dir, @args) == 0 or die "git @args failed in $dir\n";
}

my $serial = 0;
sub commit {
	my ($dir, $subject, $body) = @_;
	open my $fh, '>>', "$dir/file" or die $!;
	print $fh ++$serial, "\n";
	close $fh;
	git($dir, 'add', 'file');
	git($dir, 'commit', '-q', '-m', $subject, (defined($body) ? ('-m', $body) : ()));
}

# notes_for - the release text the script writes for a history, less the raw
# commit messages it appends below its scissors line
sub notes_for {
	my (@history) = @_;
	my $n    = ++$serial;
	my $rc   = "$work/rc-$n";
	my $last = "$work/last-$n";
	mkdir $rc or die $!;
	git($rc, 'init', '-q', '-b', 'main');
	commit($rc, 'The last release');
	git($rc, 'tag', 'v1.0.0');
	git($work, 'clone', '-q', $rc, $last);
	git($rc, 'remote', 'add', 'origin', 'git@github.com:example/thing');
	commit($rc, @$_) for @history;

	my $out = "$work/notes-$n.md";
	local %ENV = (%ENV, GITHUB_ACCESS_TOKEN => 'unused', NO_RELEASE_VERSIONS => 1, NO_UPSTREAM_SYNC => 1,
		PERL5LIB => $NO_YAML);
	system("$^X '$SCRIPT' 2.0.0 '$rc' '$last' '$out' >/dev/null 2>&1") == 0
		or die "the generator failed\n";
	open my $fh, '<', $out or die $!;
	my $text = do {local $/; <$fh>};
	close $fh;
	my ($notes, $raw) = split(/^---8<---.*$/m, $text, 2);
	return wantarray ? ($notes, $raw) : $notes;
}

my @OLD = (
	['An old improvement',    "[Improvements]\n\n* an improvement from long ago"],
	['An old private heading', "Some prose first.\n\n[TICKET-123]\n\n* a block under a heading not meant for print"],
	['A commit with no notes', 'Only prose here.'],
);
my $SUMMARY = ['Summarize the release',
	"Release-Summary: v2.0.0\n\n[New Features]\n\n* the summary's feature\n\n[Breaking Changes]\n\n* the summary's break"];
my @LATER = (
	['A fix made afterwards', "[Bug Fixes]\n\n* a fix made after the summary"],
);

subtest 'with no summary commit, every block in the range is collected as before' => sub {
	plan tests => 7;
	my ($notes, $raw) = notes_for(@OLD, @LATER);
	like($notes, qr/^# Improvements\n\n\* an improvement from long ago/m, 'an old block is under its heading');
	like($notes, qr/^# TICKET-123$/m,                                      'whatever its heading is');
	like($notes, qr/^# Bug Fixes\n\n\* a fix made after the summary/m,     'and so is the newest');
	unlike($notes, qr/Only prose here/,                                    'prose outside a block is not');
	like($raw, qr/Raw commit messages since v1\.0\.0/, 'the raw messages are those since the last release');
	like($raw, qr/an improvement from long ago/,        'the oldest commit\'s among them');
	like($raw, qr/Only prose here/,                     'and one that held no notes');
};

subtest 'a summary commit speaks for every commit before it' => sub {
	plan tests => 7;
	my ($notes, $raw) = notes_for(@OLD, $SUMMARY, @LATER);
	like($notes, qr/^# New Features\n\n\* the summary's feature/m,     'the summary\'s first block is collected');
	like($notes, qr/^# Breaking Changes\n\n\* the summary's break/m,   'and its second');
	like($notes, qr/^# Bug Fixes\n\n\* a fix made after the summary/m, 'a block from a commit after it is kept');
	unlike($notes, qr/# Improvements/,                'an earlier heading is gone');
	unlike($notes, qr/an improvement from long ago/,  'with its text');
	unlike($notes, qr/TICKET-123/,                    'and so is the heading not meant for print');
	unlike($notes, qr/Release-Summary/,               'the tag itself is not part of the text');
};

# The raw messages are kept below the scissors for whoever edits the release
# text.  A long history's messages were written at different times to
# different standards, and can name what the release text must not, so the
# commits a summary speaks for are left out of them as well.
subtest 'the raw messages start at the summary commit' => sub {
	plan tests => 7;
	my (undef, $raw) = notes_for(@OLD, $SUMMARY, @LATER);
	unlike($raw, qr/an improvement from long ago/, 'an earlier commit\'s message is not written');
	unlike($raw, qr/TICKET-123/,                   'nor is what it named');
	unlike($raw, qr/An old improvement|A commit with no notes/, 'nor its subject');
	like($raw, qr/#### Summarize the release/,     'the summary commit\'s own message is');
	like($raw, qr/Release-Summary: v2\.0\.0/,      'whole, tag and all');
	like($raw, qr/#### A fix made afterwards/,     'and so is a later commit\'s');
	like($raw, qr/Raw commit messages since the release summary/,
		'under a heading that says where they start');
};

subtest 'the tag is read wherever it stands in the body' => sub {
	plan tests => 4;
	my $notes = notes_for(@OLD,
		['Summarize, tag last', "[New Features]\n\n* tagged at the end\n\nRelease-Summary: v2.0.0"]);
	like($notes, qr/^# New Features\n\n\* tagged at the end\s*\z/m, 'a tag after the last block leaves that block as it was');
	unlike($notes, qr/# Improvements|Release-Summary/,              'and the earlier blocks are dropped');

	$notes = notes_for(@OLD,
		['Not a summary', "This mentions Release-Summary: in passing.\n\n[Improvements]\n\n* a later improvement"]);
	like($notes, qr/an improvement from long ago/, 'the words in the middle of a line are not a tag');
	like($notes, qr/a later improvement/,          'and nothing is dropped for them');
};

subtest 'of two summaries the later one stands' => sub {
	plan tests => 5;
	my ($notes, $raw) = notes_for(@OLD, $SUMMARY,
		['Summarize again', "Release-Summary: v2.0.0, second draft\n\n[New Features]\n\n* the second summary's feature"]);
	like($notes, qr/the second summary's feature/, 'the later summary is collected');
	unlike($notes, qr/the summary's feature/,      'the earlier one is dropped with everything before it');
	unlike($notes, qr/# Breaking Changes/,         'heading and all');
	like($raw, qr/#### Summarize again/,           'the raw messages start at the later one');
	unlike($raw, qr/#### Summarize the release/,   'and leave the earlier one out');
};

done_testing;
