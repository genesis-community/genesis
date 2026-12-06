#!perl
#
# pack's argument handling.
#
# A user reading "[<version> [<output path/file>]]" typed
#
#     ./pack v3.2.0 output ~/bin/g32
#
# taking "output" for a literal keyword.  pack accepted it, used "output"
# as the filename, and discarded the path they meant.  These cover the
# rejections that turn that into an error, and the forms that must keep
# working.
#
# Only argument handling is exercised -- nothing here builds an archive,
# so the tests stay fast.  The rows on a candidate's number need a commit
# to read, and make a repository of their own for it.

use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Test::More;

my $PACK = 'pack';

# Runs pack and returns (stdout+stderr, exit code).  Nothing reaches the
# packaging stage: every case here is rejected during argument parsing, or
# is --help.
sub pack_with {
	my (@args) = @_;
	my $out = qx(./$PACK @args 2>&1);
	return ($out, $? >> 8);
}

subtest 'the reported mistake is refused' => sub {
	my ($out, $rc) = pack_with(qw(v3.2.0 output ~/bin/g32));
	isnt $rc, 0, 'a third argument is an error, not silently dropped';
	like $out, qr/at most 2 arguments/, 'says how many are allowed';
	like $out, qr/\bgot 3\b/,           'and how many it got';
	like $out, qr/usage:/,              'and shows the usage';
};

subtest 'version is validated' => sub {
	my ($out, $rc) = pack_with('notaversion');
	isnt $rc, 0, 'a non-version is refused';
	like $out, qr/is not a version/, 'says what was wrong with it';
	like $out, qr/usage:/,           'and shows the usage';
};

subtest 'unknown options are refused' => sub {
	# Without this, an unrecognised flag becomes the version and fails
	# the semver check, which reports the wrong problem.
	my ($out, $rc) = pack_with('--strip-pod', '3.2.0');
	isnt $rc, 0, 'refused';
	like $out, qr/unrecognised option '--strip-pod'/,
		'names the option rather than complaining about the version';
};

subtest 'accepted version forms' => sub {
	# Whatever Genesis::semver accepts, pack must accept: a version it
	# rejects here is one genesis would have been happy with later.
	#
	# Checked by way of a deliberately over-long argument list, so the run
	# always stops at the count and can never reach the packaging stage.
	# Asking with a valid-looking invocation instead would build a real
	# executable into the repository the moment a guard changed.
	for my $v (qw(3 3.2 3.2.0 v3.2.0 V3.2.0 3.2.0-rc1 3.2.0-rc.1 3.2.0+build7)) {
		my ($out, $rc) = pack_with($v, 'a', 'b');
		like   $out, qr/at most 2 arguments/, "$v reaches the argument-count check";
		unlike $out, qr/is not a version/,    "$v is accepted as a version";
	}
};

# A release candidate's number.  Candidates were numbered by hand, and where
# several people made them without knowing from which commit, a date was
# used to keep them in sequence.  --rc has pack take the number from the
# commit being built: its time, in UTC, to the second.  Nobody chooses it,
# two people building one commit get one label, and a later commit gets a
# higher one.
#
# --print-version says what a build would be branded and builds nothing, so
# these rows can run pack in a repository of their own.
use Cwd ();
use File::Temp ();
my $PACK_PATH = Cwd::abs_path($PACK);

# A git repository with one commit made at $when (any form git takes), and
# the two paths pack looks at for uncommitted changes.
sub repository_committed_at {
	my ($when) = @_;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	my $run = sub {
		my ($command) = @_;
		system("cd '$dir' && $command >/dev/null 2>&1") == 0 or die "failed in $dir: $command";
	};
	mkdir "$dir/$_" for qw(bin lib);
	put_file("$dir/bin/genesis", 0755, "#!/usr/bin/perl\n1;\n");
	put_file("$dir/lib/Genesis.pm", 0644, "package Genesis;\n1;\n");
	$run->('git init -q .');
	$run->('git add -A');
	$run->("GIT_COMMITTER_DATE='$when' GIT_AUTHOR_DATE='$when' git -c user.name=t -c user.email=t\@example.com commit -q -m one");
	return ($dir, $run);
}

# Runs pack in $dir and returns (stdout, stderr, exit code).
sub pack_in {
	my ($dir, @args) = @_;
	my $err = File::Temp->new;
	my $out = qx(cd '$dir' && '$PACK_PATH' @args 2>$err);
	my $rc  = $? >> 8;
	return ($out, get_file("$err"), $rc);
}

subtest '--rc is an option, and needs a plain version' => sub {
	my ($out, $rc) = pack_with(qw(--rc 3.2.0 a b));
	like   $out, qr/at most 2 arguments/,  '--rc with a version reaches the argument-count check';
	unlike $out, qr/unrecognised option/,  'so it is an option pack knows';

	($out, $rc) = pack_with('--rc');
	isnt $rc, 0, '--rc with no version is refused';
	like $out, qr/--rc needs the version/, 'saying it needs the version the candidate is for';

	for my $numbered (qw(3.2.0-rc.5 3.2.0-rc20261205 v3.2.0-rc1)) {
		($out, $rc) = pack_with('--rc', $numbered);
		isnt $rc, 0, "--rc $numbered is refused";
		like $out, qr/already has a candidate number/, 'saying the version already has a candidate number';
	}

	my ($help) = pack_with('--help');
	like $help, qr/--rc\s+Build a release candidate of VERSION/, 'the usage describes --rc';
	like $help, qr{\./pack --rc 3\.2\.0\s+-> \./genesis-3\.2\.0-rc\d{14}}, 'with an example of what it builds';
	like $help, qr/--print-version\s+Print the version/, 'and describes --print-version';
};

subtest '--rc takes the number from the commit\'s time' => sub {
	my ($dir, $run) = repository_committed_at('2026-12-05T23:03:59Z');

	my ($out, $err, $rc) = pack_in($dir, qw(--rc 3.2.0 --print-version));
	is $rc, 0, '--print-version exits 0';
	is $out, "3.2.0-rc20261205230359\n", 'the label is the version, rc, and the commit\'s time to the second';
	is $err, '', 'and a clean tree says nothing more';

	my ($again) = pack_in($dir, qw(--print-version --rc v3.2.0));
	is $again, $out, 'asked again, in the other order and with a leading v, it is the same label';

	# By the over-long argument list, as above: it is taken for a version.
	my ($taken) = pack_with($out =~ s/\n//r, 'a', 'b');
	unlike $taken, qr/is not a version/, 'the label is itself a version pack accepts';

	my ($offset_dir) = repository_committed_at('2026-12-05T16:03:59-07:00');
	my ($offset_out) = pack_in($offset_dir, qw(--rc 3.2.0 --print-version));
	is $offset_out, $out, 'a commit made at that moment in another time zone gets the same label';

	put_file("$dir/lib/Later.pm", 0644, "1;\n");
	$run->('git add -A');
	$run->("GIT_COMMITTER_DATE='2026-12-05T23:04:00Z' git -c user.name=t -c user.email=t\@example.com commit -q -m two");
	my ($later) = pack_in($dir, qw(--rc 3.2.0 --print-version));
	is $later, "3.2.0-rc20261205230400\n", 'the next commit, a second later, gets the next label';

	ok !-e "$dir/pkg" && !glob("$dir/genesis-*"), 'and nothing was built';
};

subtest '--rc on a tree with uncommitted changes says so' => sub {
	my ($dir) = repository_committed_at('2026-12-05T23:03:59Z');
	put_file("$dir/lib/Genesis.pm", 0644, "package Genesis;\n# changed\n1;\n");

	my ($out, $err, $rc) = pack_in($dir, qw(--rc 3.2.0 --print-version));
	is $rc, 0, 'it still answers';
	is $out, "3.2.0-rc20261205230359\n", 'with the last commit\'s number, there being no other';
	like $err, qr/uncommitted changes/, 'and warns that there are uncommitted changes';
	like $err, qr/older than what is being built/, 'so the number is older than what is being built';
};

subtest '--print-version without --rc' => sub {
	my ($dir) = repository_committed_at('2026-12-05T23:03:59Z');
	my ($out, $err, $rc) = pack_in($dir, qw(--print-version v3.2.0));
	is $out, "3.2.0\n", 'a version given is the version, less its leading v';
	($out) = pack_in($dir, '--print-version');
	is $out, "2.x.x-dev\n", 'and none given is a dev snapshot, as it is when built';
	ok !-e "$dir/pkg" && !glob("$dir/genesis-*"), 'nothing was built';
};

subtest '--rc outside a repository is refused' => sub {
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	my ($out, $err, $rc) = pack_in($dir, qw(--rc 3.2.0 --print-version));
	isnt $rc, 0, 'refused';
	like $err, qr/no commit to take the candidate number from/, 'saying there is no commit to take the number from';
};

subtest 'help is available and exits clean' => sub {
	for my $flag (qw(-h --help)) {
		my ($out, $rc) = pack_with($flag);
		is $rc, 0, "$flag exits 0";
		like $out, qr/usage:.*VERSION.*OUTFILE/s, "$flag shows the argument names";
		like $out, qr/Examples:/,                 "$flag shows worked examples";
	}
};

subtest 'usage names the arguments unambiguously' => sub {
	# The original text read as though "output" were a word to type.
	my ($out) = pack_with('--help');
	unlike $out, qr/<output path\/file>/,
		'the phrasing that was misread is gone';
	like $out, qr{\./pack v3\.2\.0 ~/bin/g32},
		'and an example shows the exact two-argument form';
};

subtest 'nothing was built into the repository' => sub {
	# Every case above is refused during argument parsing, so no archive
	# should exist.  Proving it here means a future change that lets one
	# through is caught by this test rather than by a stray executable
	# turning up in git status days later.
	my @built = grep {-f $_ && !-l $_} qw(a b output 3.2.0 --help notaversion);
	is_deeply \@built, [], 'no pack output left behind'
		or diag("stray: @built");
};

done_testing;
