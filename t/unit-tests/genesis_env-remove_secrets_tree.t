#!/usr/bin/env perl
# Removing every secret under an environment's base goes through the vault's
# clear, where the command is assembled and its exposure declared.  The
# result is the pair remove_secrets hands back: what happened, and a message.
# A removal is handed no secret, so what safe said of one that failed is
# shown, and the message gives how safe ended.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Env;
use Service::Vault;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
put_file("$dir/bin/safe", 0755, <<'EOS');
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_CALLS"
[[ -n $FAKE_ERR ]] && printf '%s\n' "$FAKE_ERR" >&2
exit ${FAKE_RC:-0}
EOS
$ENV{PATH} = "$dir/bin:$ENV{PATH}";
$ENV{FAKE_CALLS} = "$dir/calls";

{
	package Test::Store;
	sub new { bless {service => $_[1]}, $_[0] }
	sub service { $_[0]{service} }
	sub base { 'secret/lab/bosh/' }
}

my $vault = bless({url => 'https://10.0.0.5', name => 'fake'}, 'Service::Vault');
no warnings 'redefine';
local *Service::Vault::needs_write_confirmation = sub { 0 };
use warnings 'redefine';
my $env = bless({name => 'lab'}, 'Genesis::Env');
my $store = Test::Store->new($vault);

subtest 'the tree under the base is removed in one safe run' => sub {
	unlink "$dir/calls";
	my @got;
	capture_trace { @got = $env->_remove_secrets_tree($store) };
	is(slurp("$dir/calls"), "rm -rf secret/lab/bosh/\n", 'safe rm -rf is run on the base');
	is_deeply($got[0], {success => 1}, 'and the removal is a success');
	like($got[1], qr/All applicable secrets removed/, 'with the message that says so');
};

subtest 'a failed removal is an error that says how safe ended' => sub {
	my $said = fake_secret('remove-tree');
	local $ENV{FAKE_ERR} = "!! permission denied on $said";
	local $ENV{FAKE_RC} = 2;
	my @got;
	my ($log, $stderr) = capture_trace { @got = $env->_remove_secrets_tree($store) };
	is_deeply($got[0], {error => 1}, 'the removal is an error');
	# The message is handed back with its colour markup, as the success is.
	like($got[1], qr{Could not clear #C\{secret/lab/bosh/\} in vault at #M\{https://10\.0\.0\.5\}: safe exited 2 \(permission denied\)},
		'whose message gives the path, the exit code, and the kind of failure');
	unlike($got[1], qr/\Q$said\E/, 'and none of safe\'s words');
	like($stderr, qr/permission denied on \Q$said\E/, 'which the operator is shown, safe having been handed no secret');
};

done_testing;
