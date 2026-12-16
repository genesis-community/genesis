#!/usr/bin/env perl
# Proves T514 (D180): the help flags.  -h is counted, so -hh shows a command's
# help with the global options beside it, and --help-globals shows the global
# options alone.  --globals is gone, so the name is free for a command to use,
# and one given it is told so as it is for any option it does not take.
#
# --globals was a global option, read on every command before the command saw
# its own, so no command could carry an option of that name or one it
# abbreviates.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 120;

my $h = make_harness(envs => ['qa']);

# What the command printed, on both streams, and what it exited.
sub said {
	my (@args) = @_;
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, @args);
	return ("$out\n$err", $exit);
}

my $GLOBAL  = qr/Enable \[or disable\] color output/; # a global option's own description
my $PING    = qr/ping - Check if genesis binary is present/;
my $LISTING = qr/grouped by function areas/;         # the general help's own words

subtest '-h shows the command alone, and says how to see more' => sub {
	my ($text, $exit) = said('ping', '-h');
	is($exit, 0, 'exits 0');
	like($text, $PING, 'the command\'s help');
	unlike($text, $GLOBAL, 'without the global options');
	like($text, qr/-hh/, 'naming -hh for them');
	like($text, qr/--help-globals/, 'and --help-globals for the global options alone');
	unlike($text, qr/--globals\b/, 'and no longer --globals');
};

# The two sentences at the foot of a command's help were printed as one line
# each whatever the terminal's width, so at 80 columns the first ran past the
# edge of nearly every command's help.
subtest 'the help\'s closing sentences keep to the terminal\'s width' => sub {
	for my $width (40, 60, 80) {
		local $ENV{GENESIS_OUTPUT_COLUMNS} = $width;
		my ($text) = said('pipeline-describe', '-h');
		my ($foot) = $text =~ /^(To see all options.*)\z/ms;
		ok(defined $foot, "the sentences are there at $width columns") or diag($text);
		$foot =~ s/\n\n.*//s; # what follows the help is not its
		is_deeply([grep {length > $width} split /\n/, $foot], [], "and no line passes $width columns");
		my $joined = join(' ', split ' ', $foot);
		like($joined, qr/^To see all options including global ones, use \S+ pipeline-describe -hh or --help-full To see only global options, use \S+ --help-globals\b/,
			"and they say what they said, at $width columns");
		unlike($foot, qr/#\w*\{|\}/, 'with no colour markup left in them');
	}
};

subtest '-h given twice adds the global options' => sub {
	for my $args (['-hh'], ['-h', '-h'], ['--help', '--help'], ['-h', '--help']) {
		my ($text, $exit) = said('ping', @$args);
		is($exit, 0, "@$args exits 0");
		like($text, $PING, "@$args shows the command's help");
		like($text, $GLOBAL, "@$args with the global options");
	}
};

subtest 'the long forms still show both' => sub {
	for my $flag (qw/--help-full --helpful/) {
		my ($text, $exit) = said('ping', $flag);
		is($exit, 0, "$flag exits 0");
		like($text, $PING, "$flag shows the command's help");
		like($text, $GLOBAL, "$flag with the global options");
	}
};

subtest '--help-globals shows the global options alone' => sub {
	my ($text, $exit) = said('ping', '--help-globals');
	is($exit, 0, 'exits 0');
	like($text, $GLOBAL, 'the global options');
	unlike($text, $PING, 'and not the command\'s help');
	like($text, qr/--help-globals/, 'which list the flag itself');
	unlike($text, qr/--globals\b/, 'and no --globals');
};

# The screen and the code, not the line naming the option: command_usage
# prints that line only when the process is not under test.
subtest '--globals is no longer taken from a command' => sub {
	for my $cmd (qw/ping secrets-provider/) {
		my ($text, $exit) = said($cmd, '--globals');
		is($exit, 2, "$cmd --globals is a usage error");
		like($text, qr/^Usage: \S* ?\Q$cmd\E\b/m, 'answered with the command\'s own usage');
		unlike($text, $GLOBAL, 'and the global options are not listed in its place');
	}

	# config is the command that now carries the name, for the user-level
	# configuration (D181).
	my ($text, $exit) = said('config', '--globals');
	is($exit, 0, 'config --globals is the command\'s own option');
	like($text, qr/^output_style:/m, 'and prints the user-level configuration');
	unlike($text, $GLOBAL, 'not the global options');
};

subtest 'with no command' => sub {
	my ($text, $exit) = said('-h');
	is($exit, 0, '-h exits 0');
	like($text, $LISTING, '-h lists the commands');
	unlike($text, $GLOBAL, 'without the global options');

	($text, $exit) = said('-hh');
	is($exit, 0, '-hh exits 0');
	like($text, $LISTING, '-hh lists the commands');
	like($text, $GLOBAL, 'and the global options after them');

	($text, $exit) = said('--help-globals');
	is($exit, 0, '--help-globals exits 0');
	like($text, $GLOBAL, '--help-globals shows the global options');
	unlike($text, $LISTING, 'and no command listing');

	($text, $exit) = said('help', '--help-globals');
	is($exit, 0, 'help --help-globals exits 0');
	like($text, $GLOBAL, 'and shows the same');
};

# The list is wrapped to the terminal, and it is written in colour markup.
# Where a command's aliases wrapped, the next line's leading markup and the
# branch marker came out as written: "#-k{     }" and "#Ci{[control]}".  How
# many lines wrap, and where, follows the width, so it is read at three.
subtest 'the list of all commands leaves no markup behind where it wraps' => sub {
	for my $columns (80, 100, 120) {
		local $ENV{GENESIS_OUTPUT_COLUMNS} = $columns;
		my ($text, $exit) = said('help', '--all');
		is($exit, 0, "at $columns columns, help --all exits 0");
		like($text, qr/^\s+\S[^\n]*\)$/m, 'some command\'s aliases go on to a second line');
		unlike($text, qr/#[-A-Za-z*]{0,4}\@?\{/, 'and nothing of the markup is printed as it was written');
	}
};

# `genesis pipeline <subcommand>`: the pipeline's commands under one name.
# The list of all commands has one line for them, the collection's own help
# lists them under their headings, and each still answers to the name it
# always had.  Run as a command line, since the subcommand is put in the
# command's own name before anything else reads the arguments.
# D230: pending-changes reads deployment branches and propagated commits, so
# it is listed with the pipeline commands; env-shell is outdated, so it is
# listed only with the development tools, under --all.
subtest 'pending-changes with the pipeline commands, env-shell with the development tools' => sub {
	# Each group's block, from its heading to the next.
	my $block = sub {
		my ($text, $heading) = @_;
		return $text =~ /^\Q$heading\E\s*\n(.*?)(?:\n\s*\n|\z)/ms ? $1 : '';
	};
	my ($text, $exit) = said('help');
	is($exit, 0, 'help exits 0');
	like($block->($text, 'Pipeline Management'), qr/\bpending-changes\b/,
		'pending-changes is under Pipeline Management') or diag($text);
	unlike($block->($text, 'Environment Management'), qr/\bpending-changes\b/,
		'and no longer under Environment Management');
	unlike($text, qr/\benv-shell\b/, 'env-shell is left out of the help');

	($text, $exit) = said('help', '--all');
	like($block->($text, 'Development'), qr/\benv-shell\b/,
		'and --all lists it under Development, with hack') or diag($text);
	like($block->($text, 'Development'), qr/\bhack\b/, 'where hack is');
};

subtest 'the pipeline subcommands' => sub {
	# Help is headed by the name the command was called by, which for the
	# hyphenated alias is the alias.
	my $APPLY = qr/pipeline-(?:apply|push) - Apply the pipeline on the configured provider\./;
	my $entry = sub {my ($name) = @_; qr/^[A-Z ]*\Q$name\E\s{2,}\S/m};

	my ($text, $exit) = said('help');
	is($exit, 0, 'genesis help exits 0');
	like($text, qr/^[A-Z ]*pipeline \.\.\.\s{2,}Apply, inspect and operate the repository's pipeline\./m,
		'and has one line for the pipeline, its name followed by the dots a collection\'s has');
	# The fifth mark, P, was for commands run in a pipeline task, which are
	# retired: the key has the four a command runs in.
	unlike($text, qr/Concourse worker|^\s*P\s+Can only be run/m, 'its key has no mark for a pipeline task');
	like($text, qr/^   N Cannot be run in an existing Genesis Environment or Kit/m, 'and ends at N, four marks wide');
	unlike($text, qr/^[A-Z ]*pipeline-[a-z]+\s{2,}/m, 'and none for the commands named for it');
	like($text, $entry->($_), "$_ keeps its own line")
		for qw/embed propagate pending-changes/;

	($text, $exit) = said('help', '--all');
	like($text, $entry->("pipeline-$_"), "--all shows pipeline-$_")
		for qw/apply commit describe diff graph hold jobs pause release resume status/;

	($text, $exit) = said('pipeline', '-h');
	is($exit, 0, 'genesis pipeline -h exits 0');
	my @headed = $text =~ /^(Setup|Job control|Workflow)\s*$/mg;
	is_deeply(\@headed, ['Setup', 'Job control', 'Workflow'], 'its three headings, in order');

	# Its subcommands carry the marks the list of all commands does, and the
	# key to them was drawn in that list alone.
	like($text, qr/^Context:\s*\n(?:.+\n)+\s*\nSetup\s*$/m, 'the key to their marks is above them');
	like($text, qr/^E    Targets a Genesis environment file/m, 'with E, for the ones that take an environment');
	like($text, qr/^ R   Must be run in a Genesis Environment repository/m, 'and R, for the repository\'s');
	unlike($text, qr/Genesis Kit repository\./, 'and no mark none of them carries');

	my %under = $text =~ /^(Setup|Job control|Workflow)\s*\n((?:.+\n)+)/mg;
	my %listed = (
		'Setup'       => [qw/embed apply diff describe graph/],
		'Job control' => [qw/jobs pause resume/],
		'Workflow'    => [qw/commit propagate status pending-changes hold release/],
	);
	for my $heading (sort keys %listed) {
		my @words = ($under{$heading} // '') =~ /^[A-Z ]* ([a-z-]+)\s{2,}\S/mg;
		is_deeply(\@words, $listed{$heading}, "$heading lists its subcommands, in order");
	}
	like($text, qr/^[A-Z ]*apply\s{2,}Apply the pipeline on the configured provider\. \(alias: push\) \[control\]$/m,
		'a subcommand is listed by its word, with its alias word and its marker');
	like($text, qr/^[A-Z ]*pending-changes\s{2,}[^\n]*\[env branch\]$/m,
		'whichever marker its command carries');
	unlike($text, qr/^[A-Z ]*pipeline-[a-z]+\s{2,}/m, 'and not by the name it is hidden under');
	my $flat = $text =~ s/\s+/ /gr; # wherever the lines happened to break
	like($flat, qr/Run \S*genesis pipeline <subcommand> -h for a subcommand's options\./,
		'it says how to see one subcommand\'s options');
	like($flat, qr/Each also runs on its own: as \S*genesis pipeline-<subcommand>, or, for embed, propagate and pending-changes, under that name\./,
		'and that each also runs on its own');

	for my $form (['pipeline', 'apply', '-h'], ['pipeline', 'push', '-h'],
	              ['help', 'pipeline', 'apply'], ['pipeline-apply', '-h'], ['pipeline-push', '-h']) {
		($text, $exit) = said(@$form);
		is($exit, 0, "genesis @$form exits 0");
		like($text, $APPLY, "and shows pipeline-apply's help");
	}

	($text, $exit) = said('qa', 'pipeline', 'hold', '-h');
	is($exit, 0, 'an environment goes before the collection, as before any command');
	like($text, qr/pipeline-hold - Hold propagation to an environment/, 'and the subcommand\'s help is shown');

	# With no subcommand it reports where the pipeline stands: its default
	# subcommand is status.  Whatever status does here, the collection alone
	# does the same, and so it does with status's own options after it.
	for my $with ([], ['--json']) {
		my ($status, $status_exit) = said('pipeline-status', @$with);
		($text, $exit) = said('pipeline', @$with);
		my $given = @$with ? "with @$with" : 'alone';
		is($exit, $status_exit, "$given, the collection exits as pipeline-status does");
		is($text, $status, "$given, it prints what pipeline-status prints");
		unlike($text, qr/^Workflow\s*$/m, "$given, it does not list its subcommands");
	}
	($text, $exit) = said('pipeline', '-h');
	like($text =~ s/\s+/ /gr, qr/With no subcommand, \S*genesis pipeline runs status\./,
		'its help says which subcommand runs where none is given');

	# p, for short.
	($text, $exit) = said('help');
	like($text, qr/^[A-Z ]*pipeline \.\.\.\s{2,}Apply, inspect and operate the repository's pipeline\. \(alias: p\)/m,
		'the list of commands names p as the pipeline\'s alias');
	($text, $exit) = said('p', '-h');
	is($exit, 0, 'genesis p -h exits 0');
	is_deeply([$text =~ /^(Setup|Job control|Workflow)\s*$/mg], ['Setup', 'Job control', 'Workflow'],
		'and lists the pipeline\'s subcommands under their headings');
	($text, $exit) = said('p', 'apply', '-h');
	is($exit, 0, 'genesis p apply -h exits 0');
	like($text, $APPLY, 'and shows pipeline-apply\'s help');
	{
		my ($status, $status_exit) = said('pipeline-status');
		($text, $exit) = said('p');
		is($exit, $status_exit, 'genesis p alone exits as pipeline-status does');
		is($text, $status, 'and prints what it prints');
	}

	($text, $exit) = said('pipeline', 'frobnicate');
	is($exit, 2, 'a word that is no subcommand exits 2');
	like($text, qr/frobnicate is not a subcommand of pipeline, whose subcommands are embed, apply,.*hold and\s+release\./s,
		'naming the ones there are');

	($text, $exit) = said('pipeline', '-n', 'apply');
	is($exit, 2, 'a subcommand that is not straight after the collection exits 2');
	like($text, qr/The subcommand goes directly after pipeline, with its options after it:\s+\S*genesis pipeline apply -n/,
		'showing where it goes');
};

done_testing;
