#!/usr/bin/env perl
# A deployment record notes the GitHub user the kit provider's token belongs
# to, as user.repo, and a lookup that fails leaves it out rather than failing
# the record (D229).
#
# The record asked GitHub inline, and the lookup bailed on any answer but
# 200, so with GitHub out of reach or a token expired a deploy or terminate
# that had succeeded stopped with its record unwritten.  The lookup now
# reports, undef and why, and the record writer, which can carry on, logs the
# omission at debug level and warns of nothing.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;

use Test::More;

use Genesis::Env::DeploymentManager;

# The chain the record reaches through: env -> top -> kit_provider -> remote.
{
	package Fake::Remote;
	sub new {my ($c, @answer) = @_; bless {answer => [@answer]}, $c}
	sub get_authorized_user {return @{$_[0]{answer}}}
	package Fake::Provider; sub new {bless {remote => $_[1]}, $_[0]} sub remote {$_[0]{remote}}
	package Fake::Top;      sub new {bless {kp => $_[1]}, $_[0]}     sub kit_provider {$_[0]{kp}}
	package Fake::Env;      sub new {bless {top => $_[1]}, $_[0]}    sub top {$_[0]{top}}
}
sub manager_answering {
	my $remote = Fake::Remote->new(@_);
	return Genesis::Env::DeploymentManager->new(
		Fake::Env->new(Fake::Top->new(Fake::Provider->new($remote))));
}

# What the record writer logged, by level, while it ran.
sub logged {
	my ($fn) = @_;
	my %said;
	no warnings 'redefine';
	local *Genesis::Env::DeploymentManager::debug   = sub {push @{$said{debug}},   sprintf(shift, @_)};
	local *Genesis::Env::DeploymentManager::warning = sub {push @{$said{warning}}, sprintf(shift, @_)};
	local *Genesis::Env::DeploymentManager::notice  = sub {push @{$said{notice}},  sprintf(shift, @_)};
	my $got = $fn->();
	return ($got, \%said);
}

subtest 'a lookup that answers gives the login' => sub {
	my ($repo, $said) = logged(sub {manager_answering('octocat')->_repo_user});
	is($repo, 'octocat', 'the login');
	is_deeply($said, {}, 'and nothing is logged');
};

subtest 'a lookup that fails leaves user.repo out, at debug level' => sub {
	my ($repo, $said);
	my $ok = eval {($repo, $said) = logged(sub {manager_answering(undef, 'GitHub answered 503 Service Unavailable for /user')->_repo_user}); 1};
	ok($ok, 'the record writer carries on') or diag $@;
	is($repo, undef, 'user.repo is null');
	like(join("\n", @{$said->{debug} || []}), qr/503/, 'the omission is logged at debug, with why');
	ok(!$said->{warning} && !$said->{notice}, 'and nothing is said to the operator');
};

subtest 'no credentials is no login and nothing to log' => sub {
	my ($repo, $said) = logged(sub {manager_answering()->_repo_user});
	is($repo, undef, 'user.repo is null');
	is_deeply($said, {}, 'and nothing is logged, there being nothing that failed');
};

done_testing;
