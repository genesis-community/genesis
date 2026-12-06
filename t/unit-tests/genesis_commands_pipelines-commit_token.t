#!/usr/bin/env perl
# The token pipeline-commit opens its pull request with, and what it says
# where it has none.
#
# The whole command is in t/integration-tests/genesis_commands_pipelines-commit.t.
# These rows are the three ways of having no token, which a run of the whole
# command cannot tell apart on a machine that has a gh of its own: here the
# path is this file's, so there is a gh only where a row puts one.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;

use Test::More;

use Genesis;
use Genesis::Term qw/decolorize csprintf/;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

use_ok 'Genesis::Commands::Pipelines' or BAIL_OUT('Genesis::Commands::Pipelines does not load');

my $dir = workdir('commit-token');
mkdir "$dir/$_" for qw(bin empty);

# The one thing asked of the repository: which host it is on.
{
	package Local::Top;
	sub new {bless {host => $_[1]}, $_[0]}
	sub source_control_identity {{host => $_[0]{host}}}
}
my $top = Local::Top->new('github.example.com');

sub gh_that { put_file("$dir/bin/gh", 0755, "#!/bin/sh\n$_[0]\n") }

# What _commit_token answers with no token in the shell, its phrases in plain
# words as an operator reads them.
sub answer {
	my ($for) = @_;
	local $ENV{GITHUB_AUTH_TOKEN};
	delete $ENV{GITHUB_AUTH_TOKEN};
	my $by = Genesis::Commands::Pipelines::_commit_token($for // $top);
	$by->{$_} = decolorize(csprintf('%s', $by->{$_})) for grep {defined $by->{$_}} qw(why said);
	return $by;
}

subtest 'the shell\'s token is taken first, and gh is not asked' => sub {
	local $ENV{PATH} = "$dir/bin:/usr/bin:/bin";
	gh_that("touch '$dir/asked'; printf '%s\\n' 'the-token-gh-holds'");
	local $ENV{GITHUB_AUTH_TOKEN} = 'the-shells-own';
	my $by = Genesis::Commands::Pipelines::_commit_token($top);
	is($by->{token}, 'the-shells-own', 'GITHUB_AUTH_TOKEN is the token');
	like($by->{said}, qr/GITHUB_AUTH_TOKEN/, 'and is what it is called');
	ok(!-e "$dir/asked", 'gh was not run');
};

subtest 'with none in the shell, gh\'s token for the repository\'s host' => sub {
	local $ENV{PATH} = "$dir/bin:/usr/bin:/bin";
	gh_that("printf '%s\\n' \"\$*\" > '$dir/asked'; printf '%s\\n' 'the-token-gh-holds'");
	my $by = answer();
	is($by->{token}, 'the-token-gh-holds', 'gh\'s token is the token');
	is($by->{said}, 'the token gh holds for github.example.com', 'called what it is, with its host');
	is(get_file("$dir/asked"), "auth token --hostname github.example.com\n", 'gh having been asked for that host');
	is($by->{why}, undef, 'and there is nothing to explain');
};

subtest 'a gh that is not logged in: log in' => sub {
	local $ENV{PATH} = "$dir/bin:/usr/bin:/bin";
	gh_that("echo 'no oauth token found for github.example.com' >&2; exit 1");
	my $by = answer();
	is($by->{token}, undef, 'there is no token');
	like($by->{why}, qr/GITHUB_AUTH_TOKEN is not set/, 'it says the variable is not set');
	like($by->{why}, qr/gh holds no token for github\.example\.com/, 'and that gh holds none for the host');
	like($by->{why}, qr/log in with gh auth login --hostname github\.example\.com\z/,
		'and to log in, to that host');
	unlike($by->{why}, qr/install/, 'not to install what is already there');
};

subtest 'no gh at all: install it, or set the variable' => sub {
	local $ENV{PATH} = "$dir/empty";
	my $by = answer();
	is($by->{token}, undef, 'there is no token');
	like($by->{why}, qr/GITHUB_AUTH_TOKEN is not set/, 'it says the variable is not set');
	like($by->{why}, qr/there is no gh on the path/, 'and that there is no gh to ask');
	like($by->{why}, qr/install gh and log in with gh auth login --hostname github\.example\.com\z/,
		'and that gh would have to be installed before it can be logged in to');
	unlike($by->{why}, qr/holds no token/, 'not that a gh it does not have holds nothing');
};

subtest 'a repository whose host is not known is asked about with none' => sub {
	local $ENV{PATH} = "$dir/bin:/usr/bin:/bin";
	gh_that("printf '%s\\n' \"\$*\" > '$dir/asked'; exit 1");
	my $by = answer(Local::Top->new(undef));
	is(get_file("$dir/asked"), "auth token\n", 'gh is asked for the token of its default host');
	like($by->{why}, qr/gh holds no token\.  .*log in with gh auth login\z/, 'and the advice names no host');
};

done_testing;
