#!perl
#
# Proves D205: every call under lib/ and bin/ that runs a command says what
# its output may expose.  The method that builds a command is the one that
# knows what it prints, so the declaration is written there, as `output`,
# `on_success` or `on_failure` in the options the call opens with.  A call
# that hands the terminal to its command with `interactive` captures nothing
# and needs none.
#
# The calls read are run(), spruce_diff(), and the three methods that run
# whatever they are handed: ->execute(), ->query() and ->fly().
#
# Nothing refuses an undeclared call when Genesis runs, so this sweep is what
# keeps one from being added.  It reads the source and does not load it:
#
#   - A call whose options are written out must name one of the three keys
#     or `interactive => 1`, or take its declaration from a secret type's
#     exposure_for or the director's _declared_by.
#   - A call whose options come from a variable, or that splats a hash into
#     them, or that has none because what it calls declares for itself, is
#     listed in %PASSES_ON by file and enclosing sub, with what it carries.
#     A listing that matches no call fails as stale.
#   - The marks the declaration replaced, `public`, `public_output` and
#     `public_stderr`, appear on no call.
#
# A method call ($git->run) is not Genesis::run and is left alone, and so is
# the bare name in a package that defines a run of its own, such as the git
# service, whose run reveals every git command; there only a call written
# Genesis::run is read.
#
use strict;
use warnings;
use Test::More;

use File::Find;

# Only `interactive => 1` hands over the terminal for certain; a call whose
# interactive is worked out when it runs can capture, and so declares.
my $DECLARES = qr/\b(?:output|on_success|on_failure)\s*=>|\binteractive\s*=>\s*1\b|->exposure_for\(|\b_declared_by\(/;
my $RETIRED  = qr/\b(public(?:_output|_stderr)?)\s*=>/;

# file:sub => what the call carries.
my %PASSES_ON = (
	'lib/Genesis.pm:spruce_diff'
		=> "the declaration of the caller that knows the two documents",
	'lib/Genesis/Env/ManifestProvider.pm:_adaptive_merge'
		=> "the manifest type's declaration, handed down by merge",
	'lib/Service/BOSH.pm:execute'
		=> "the declaration of the director method that built the bosh command",
	'lib/Service/BOSH.pm:dryrun_of'
		=> "the declaration of a caller that asks for the dry run to be executed",
	'lib/Service/Vault.pm:query'
		=> "the declaration of the vault method that built the safe command",
	'lib/Service/Vault.pm:_node_request'
		=> "its own options, built above the call, which reveal",
	'lib/Service/Vault/Remote.pm:start_token_renewer'
		=> "the renewer loop's declaration, through the query it is handed",
	'lib/Genesis/Commands/Bosh.pm:credhub'
		=> "nothing: the credhub service's execute conceals the operator's command itself",
	'lib/Genesis/CI/Provider/Concourse.pm:fly'
		=> "the declaration of the provider method that built the fly command",
);

my @files;
find({no_chdir => 1, wanted => sub { push @files, $_ if -f && /\.pm\z/ }}, 'lib');
push @files, 'bin/genesis';

my (@undeclared, @retired, %carried);
for my $file (sort @files) {
	my $src = _source($file);
	my @subs;
	push @subs, [$-[0], $1] while $src =~ /^[ \t]*sub[ \t]+(\w+)/mg;

	# A package with a run of its own calls that one by the bare name, and
	# in Genesis.pm that one is the run being swept for.
	my $bare_run = ($file ne 'lib/Genesis.pm' && grep {$_->[1] eq 'run'} @subs)
		? '' : q{(?<![\w:>\$\@%&'"\-])run|};
	my $call = qr/(?:${bare_run}\bGenesis::run|(?<![\w>\$\@%&'"\-])(?:Genesis::)?spruce_diff|->(?:execute|query|fly))\(\s*/;

	while ($src =~ /$call/g) {
		my $at = pos($src);
		my $line = 1 + (substr($src, 0, $at) =~ tr/\n//);
		my ($sub) = map {$_->[1]} grep {$_->[0] < $at} reverse @subs;
		my $where = sprintf("%s:%d (%s)", $file, $line, $sub // 'top level');
		my $key = sprintf("%s:%s", $file, $sub // '');

		my $first = substr($src, $at, 1);
		if ($first ne '{') {
			# Options in a variable belong to the caller; anything else is a
			# command with no options at all.
			if ($PASSES_ON{$key}) {
				$carried{$key}++;
			} elsif ($first =~ /[\$\\%]/ && substr($src, $at, 40) =~ /\A\\?[\$%]\w*opt/i) {
				push @undeclared, "$where: options from a variable, not listed";
			} else {
				push @undeclared, "$where: no options";
			}
			next;
		}

		my $literal = _braced($src, $at);
		push @retired, "$where: $1" if $literal =~ $RETIRED;
		next if $literal =~ $DECLARES;
		if ($literal =~ /(?:^|[\s,{])%\s*[\w\$\{]/) {
			$PASSES_ON{$key} ? $carried{$key}++ : push(@undeclared, "$where: options splat a hash, not listed");
			next;
		}
		push @undeclared, "$where: options name no exposure";
	}
}

ok(!@undeclared, "every call that runs a command under lib/ and bin/ declares what its output may expose")
	or diag(join("\n", sprintf("%d undeclared:", scalar(@undeclared)), map {"  $_"} @undeclared));

ok(!@retired, "no such call carries a retired public mark")
	or diag(join("\n", sprintf("%d retired marks:", scalar(@retired)), map {"  $_"} @retired));

my @stale = grep {!$carried{$_}} sort keys %PASSES_ON;
ok(!@stale, "every listed pass-through still matches a call")
	or diag(join("\n", "stale listings:", map {"  $_"} @stale));

done_testing;

# _source - a file's code, with comments, POD and the text after __END__
# blanked so that line numbers hold.
sub _source {
	my ($file) = @_;
	open my $fh, '<', $file or die "Cannot read $file: $!\n";
	my ($in_pod, $ended, @lines) = (0, 0);
	while (my $line = <$fh>) {
		$ended = 1 if $line =~ /^__(?:END|DATA)__\s*$/;
		$in_pod = 1 if $line =~ /^=[a-zA-Z]/;
		my $blank = $ended || $in_pod || $line =~ /^\s*#/;
		$in_pod = 0 if $line =~ /^=cut\b/;
		push @lines, $blank ? "\n" : $line;
	}
	close $fh;
	return join('', @lines);
}

# _braced - the text of the brace group that opens at $at, braces included.
sub _braced {
	my ($src, $at) = @_;
	my $depth = 0;
	for (my $i = $at; $i < length($src); $i++) {
		my $c = substr($src, $i, 1);
		$depth++ if $c eq '{';
		$depth-- if $c eq '}';
		return substr($src, $at, $i - $at + 1) if $depth == 0;
	}
	return substr($src, $at);
}
