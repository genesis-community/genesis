#!perl
# `genesis version`, and `genesis -v`, read the repository's files and
# nothing in the vault.  Inside a deployment repository the version line is
# annotated with the repository's Genesis floor, or an environment's, which
# the repository's configuration and the environment's files hold.  The root
# was opened with the vault dialled all the same, so asking which Genesis is
# installed met the vault first.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

provide_rc();

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

# Nothing listens on the discard port, so a dial is refused at once.
my $UNREACHABLE = 'http://127.0.0.1:9';

my $h = make_harness(envs => ['qa'], vault => 0);
$h->set_repo_config('secrets_provider.url', $UNREACHABLE);
$h->set_repo_config('minimum_version', '3.1.0');

for my $argv (['version'], ['-v'], ['version', 'qa'], ['version', '--json'], ['version', 'semver']) {
	my ($out, $err, $exit) = run_genesis($h, @$argv);
	my $said = unfolded($out, $err);
	is($exit, 0, "`genesis @$argv` answers with the vault out of reach") or diag($said);
	unlike($said, qr/127\.0\.0\.1:9|vault|safe target/i, 'and never mentions the vault') or diag($said);
}

# The root's opening dialled the vault, and when that failed the annotation
# was quietly dropped, so the rows above passed while the floor went unsaid.
my ($out) = run_genesis($h, 'version');
like($out, qr/3\.1\.0.*repository/, 'the version line carries the repository\'s floor');

# A field with no value, here because the harness's environment has no kit
# to load and so no floor of its own, printed a Perl warning's dump in its
# place.
my ($err, $exit);
($out, $err, $exit) = run_genesis($h, 'version', 'qa', 'feature_compatibility');
is($exit, 0, 'a field with no value is asked for without error');
unlike("$out$err", qr/uninitialized|\$VAR1/, 'and is printed as nothing, not as a warning');

done_testing;
