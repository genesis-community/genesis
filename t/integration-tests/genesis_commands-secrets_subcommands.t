#!/usr/bin/env perl
# `genesis <env> secrets <subcommand>`: the secrets commands under one name,
# as command lines.
#
# Each command is registered as secrets-<subcommand> and keeps the name it
# had as an alias.  What a row here is after is that all three ways of
# calling one are the same command: the subcommand, the new name, and the
# name it has always had.  What each command does is the business of its own
# tests, which call it by the old name and are left as they are.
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

my $h = make_harness(envs => ['qa'], kit => 'omega-v2.7.0');

# What the command printed, on both streams, and what it exited.
sub said {
	my (@args) = @_;
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, @args);
	return ("$out\n$err", $exit);
}
my $entry = sub {my ($name) = @_; qr/^[A-Z ]*\Q$name\E\s{2,}\S/m};

subtest 'the list of all commands has one line for the family' => sub {
	my ($text, $exit) = said('help');
	is($exit, 0, 'genesis help exits 0');
	like($text, qr/^[A-Z ]*secrets \.\.\.\s{2,}List, check and change the secrets of an environment\. \(alias: s\)/m,
		'with one line for secrets, its name followed by the dots a collection\'s has, and its alias');
	like($text, qr/^ER   \s*secrets \.\.\.\s{2,}/m,
		'marked for the contexts its subcommands run in, an environment and a repository');
	unlike($text, qr/^[A-Z ]*secrets-[a-z]+\s{2,}/m, 'and none for the commands named for it');
	unlike($text, qr/^[A-Z ]*(?:check|add|rotate|remove)-secrets\s{2,}/m, 'under either name');

	($text) = said('help', '--all');
	like($text, $entry->("secrets-$_"), "--all shows secrets-$_")
		for qw(list check add rotate remove provider);
};

subtest 'the collection\'s own help' => sub {
	my ($text, $exit) = said('qa', 'secrets', '-h');
	is($exit, 0, 'genesis <env> secrets -h exits 0');
	my @headed = $text =~ /^(Inspect|Change|Repository)\s*$/mg;
	is_deeply(\@headed, ['Inspect', 'Change', 'Repository'], 'its three headings, in order');

	my %under = $text =~ /^(Inspect|Change|Repository)\s*\n((?:.+\n)+)/mg;
	my %listed = (Inspect => [qw/list check/], Change => [qw/add rotate remove/], Repository => [qw/provider/]);
	for my $heading (qw/Inspect Change Repository/) {
		my @words = ($under{$heading} // '') =~ /^[A-Z ]* ([a-z-]+)\s{2,}\S/mg;
		is_deeply(\@words, $listed{$heading}, "$heading lists its subcommands, in order");
	}
	like($text, qr/^[A-Z ]*check\s{2,}Check for missing certificates[^\n]*\[control\]$/m,
		'a subcommand is listed by its word, with its marker');
	unlike($text, qr/^[A-Z ]*provider\s{2,}[^\n]*\[(?:control|env branch)\]/m,
		'and provider, which has no marker, carries none');
	my $flat = $text =~ s/\s+/ /gr;
	like($flat, qr/With no subcommand, \S*genesis secrets runs list\./, 'it says that list runs where none is given');
	like($flat, qr/Each also runs on its own: as \S*genesis secrets-<subcommand>\./,
		'and that each runs under its own name');

	($text, $exit) = said('secrets', '-h');
	is($exit, 0, 'with no environment it is the same help');
	like($text, qr/^Repository\s*$/m, 'listing the subcommands');
};

subtest 'three ways of calling one command' => sub {
	my $HELP = sub {my ($name) = @_; qr/^\Q$name\E - /m};

	# Help is headed by the name the command was called by.
	for my $form (['qa', 'secrets', 'check', '-h'], ['qa', 'secrets-check', '-h'], ['help', 'secrets', 'check']) {
		my ($text, $exit) = said(@$form);
		is($exit, 0, "genesis @$form exits 0");
		like($text, $HELP->('secrets-check'), 'and shows the help of secrets-check');
		like($text, qr/--exists\b/, 'with its own options');
	}
	my ($text, $exit) = said('qa', 'check-secrets', '-h');
	is($exit, 0, 'genesis <env> check-secrets -h exits 0, as it always has');
	like($text, $HELP->('check-secrets'), 'headed by the name it was called by');
	like($text, qr/check-secrets is an alias to the secrets-check command/, 'and saying which command that is');

	for my $old (['cs', 'secrets-check'], ['as', 'secrets-add'], ['rs', 'secrets-rotate'],
	             ['rms', 'secrets-remove'], ['sp', 'secrets-provider']) {
		($text, $exit) = said($old->[0] eq 'sp' ? () : 'qa', $old->[0], '-h');
		like($text, qr/\Q$old->[0]\E is an alias to the \Q$old->[1]\E command/, "$old->[0] is still $old->[1]");
	}
};

subtest 'alone, it lists, as it always has' => sub {
	my ($listed, $listed_exit) = said('qa', 'secrets-list');
	for my $form (['qa', 'secrets'], ['qa', 'secrets', 'list'], ['qa', 's']) {
		my ($text, $exit) = said(@$form);
		is($exit, $listed_exit, "genesis @$form exits as secrets-list does");
		is($text, $listed, 'and prints what it prints');
	}
	unlike($listed, qr/^Inspect\s*$/m, 'which is no list of subcommands');

	# What follows that is no subcommand is list's own.
	my ($json, $json_exit) = said('qa', 'secrets-list', '--json');
	my ($text, $exit) = said('qa', 'secrets', '--json');
	is($exit, $json_exit, 'with one of list\'s options it exits as secrets-list does with it');
	is($text, $json, 'and prints the same');

	my ($filtered, $filtered_exit) = said('qa', 'secrets-list', 'no/such/path');
	($text, $exit) = said('qa', 'secrets', 'no/such/path');
	is($exit, $filtered_exit, 'with a filter it exits as secrets-list does with it');
	is($text, $filtered, 'and prints the same');
};

subtest 'a subcommand does what its command does' => sub {
	# Run for real, by all three names.  Whatever the check finds in this
	# fixture, the three find the same.
	my ($by_old, $old_exit) = said('qa', 'check-secrets');
	for my $form (['qa', 'secrets', 'check'], ['qa', 'secrets-check']) {
		my ($text, $exit) = said(@$form);
		is($exit, $old_exit, "genesis @$form exits as genesis qa check-secrets does");
		is($text, $by_old, 'and prints what it prints');
	}

	# provider is the repository's, so it takes no environment.
	my ($provider, $provider_exit) = said('secrets-provider');
	my ($text, $exit) = said('secrets', 'provider');
	is($exit, $provider_exit, 'genesis secrets provider exits as genesis secrets-provider does');
	is($text, $provider, 'and prints what it prints');
};

done_testing;
