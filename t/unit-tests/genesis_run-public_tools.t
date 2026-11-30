#!/usr/bin/env perl
# run() keeps a child's output out of the trace and out of a failure's
# message unless the caller marks it public.  Git and fly print what an
# operator needs to act on and are handed no credential on their command
# lines, so every call to either is marked public where it is made: the git
# service, the branch session, and the Concourse provider's fly.  A caller
# can still mark one call private.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;

# Explicit import: Genesis also exports workdir(), which would shadow the
# helper's.
use Genesis qw/mkfile_or_fail mkdir_or_fail run/;
use_ok 'Genesis::Config';
provide_rc();
use_ok 'Service::Git';
use_ok 'Service::Git::Session';
use_ok 'Genesis::CI::Provider::Concourse';

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

my $home = workdir('public-tools-home');
local $ENV{HOME} = $home;
mkfile_or_fail("$home/.gitconfig", "[user]\n\tname = Test\n\temail = test\@example.com\n");

sub clone {
	my ($name) = @_;
	scrub_git_env();
	my $dir = workdir($name);
	run({dir => $dir}, 'git', 'init', '-q', '-b', 'main');
	run({dir => $dir}, 'git', 'commit', '-q', '--allow-empty', '-m', 'first');
	return Service::Git->new($dir);
}

subtest 'a failed git command is reported in git\'s own words' => sub {
	my $git = clone('public-git-failure');
	my $died;
	capture_trace { eval { $git->create_branch('bad..name'); 1 } or $died = "$@" };
	like($died // '', qr/Failed to create branch 'bad\.\.name'/, 'the caller\'s message leads');
	like($died // '', qr/not a valid branch name/, 'and what git said follows');
};

subtest 'what git prints reaches the trace' => sub {
	my $git = clone('public-git-trace');
	my $marker = fake_secret('branch');
	$git->create_branch($marker);
	my ($log) = capture_trace { $git->_ref_names('refs/heads') };
	like($log, qr/\Q$marker\E/, 'a listing git printed is in the trace');
};

subtest 'the git service and the branch session reveal every command' => sub {
	# The marker reaches the command through its environment, which the
	# trace never shows, so one in the trace came from the output.
	my $marker = fake_secret('said');
	my %said = (env => {SAID => $marker});
	for my $package (qw/Service::Git Service::Git::Session/) {
		my $run = $package->can('run');
		my ($log) = capture_trace { $run->({%said}, 'printf "%s\n" "$SAID"') };
		like($log, qr/\Q$marker\E/, "$package traces what its command printed");
		($log) = capture_trace { $run->({%said, output => 'conceal'}, 'printf "%s\n" "$SAID"') };
		unlike($log, qr/\Q$marker\E/, "$package conceals one call when its caller declares that");
	}
};

# fly() itself says nothing of what a command prints: the provider method
# that assembles the command declares it.  A listing is revealed, and
# pipeline content is concealed.  genesis_ci_provider_concourse-exposure.t
# has a row for each method.
subtest 'what fly prints reaches the trace where its method declares it' => sub {
	my $marker = fake_secret('fly');
	mkdir_or_fail("$home/bin");
	mkfile_or_fail("$home/bin/fly", 0755,
		"#!/bin/sh\nprintf '%s\\n' \"\$FLY_SAYS\"\ncase \" \$* \" in *' fail '*) echo 'not authorized' >&2; exit 1;; esac\nexit 0\n");
	local $ENV{GENESIS_FLY_BIN} = "$home/bin/fly";
	local $ENV{FLY_SAYS} = $marker;
	my $provider = Genesis::CI::Provider::Concourse->new(
		type => 'concourse', url => 'https://ci.example.com/', team => 'main', target => 'ci');

	my ($out, $rc);
	my ($log) = capture_trace { ($out, $rc) = $provider->pipelines({}) };
	is($out, $marker, 'the caller of a listing gets the output');
	like($log, qr/\Q$marker\E/, 'and it is in the trace');

	my $died;
	capture_trace {
		eval { $provider->fly({output => 'reveal', stderr => 0, onfailure => 'Could not ask Concourse'}, 'fail'); 1 } or $died = "$@";
	};
	like($died // '', qr/Could not ask Concourse/, 'a failure declared reveal leads with the caller\'s message');
	like($died // '', qr/not authorized/, 'and quotes what fly said');

	($log) = capture_trace { ($out) = $provider->get_pipeline({}, 'deployments') };
	is($out, $marker, 'the caller of get-pipeline gets the pipeline');
	unlike($log, qr/\Q$marker\E/, 'which stays out of the trace');

	# D205: nothing refuses a call that declares nothing, and it is revealed.
	($log) = capture_trace { $provider->fly({stderr => 0}, 'pipelines') };
	like($log, qr/\Q$marker\E/, 'and a call that declares nothing is revealed, as run reveals it');
};

done_testing;
