#!/usr/bin/env perl
# A failed command's stdout and stderr can quote whatever credential it
# was handling, so the message of an error Genesis raises from a failed
# safe, credhub, or bosh call names the exit code and the kinds of failure
# the streams matched, never the streams themselves.  The fake commands
# below print a marker on both streams and fail.  The marker must not reach
# the message, and it is the error's detail, declared by the method that
# built the command.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Service::Vault;
use Service::Vault::Admin;
use Service::Vault::Admin::AppRole;
use Service::Credhub;
use Genesis::Env::Secrets::Plan;
use Genesis::Secret::UUID;

my $dir = tempdir(CLEANUP => 1);
for my $cmd (qw/safe credhub/) {
	put_file("$dir/$cmd", 0755, <<'SH');
#!/bin/bash
echo "out: $FAKE_VALUE"
echo "err: $FAKE_VALUE: permission denied" >&2
exit 2
SH
}
$ENV{PATH} = "$dir:$ENV{PATH}";
my $marker = fake_secret('failing-command');
$ENV{FAKE_VALUE} = $marker;

sub vault { bless({url => 'https://10.0.0.5', name => 'fake'}, 'Service::Vault') }

# The listing is handed no secret, so its error output is declared reveal
# (D198).  The message keeps to the exit code and the kind, and what safe
# said is the error's detail, logged as any entry is.
subtest 'listing vault auth methods' => sub {
	my $error;
	capture_trace {
		eval { Service::Vault::Admin::AppRole->new(Service::Vault::Admin->new(vault))->enabled; 1 } or $error = $@;
	};
	my ($msg) = grep {/\S/} split /\n/, "$error";
	like($msg, qr/Failed to list auth methods: safe exited 2 \(permission denied\)/, 'names the exit code and kind');
	unlike($msg, qr/\Q$marker\E/, 'and its message holds nothing the command printed');
	like($error->detail, qr/err: \Q$marker\E/, 'which is its detail');
	is($error->data_for('detail_exposure'), 'reveal', 'declared reveal, the listing being handed no secret');
};

# A listing of names is handed no credential either, and is declared reveal.
subtest 'listing credhub paths' => sub {
	my $credhub = Service::Credhub->new('fake', '/fake/', 'https://10.0.0.6:8844', 'admin', 'not-under-test-here', 'ca');
	my $error;
	capture_trace { eval { $credhub->paths; 1 } or $error = $@ };
	my ($msg) = grep {/\S/} split /\n/, "$error";
	like($msg, qr/Could not list CredHub paths under .*credhub exited 2 \(permission denied\)/, 'names the exit code and kind');
	unlike($msg, qr/\Q$marker\E/, 'and its message holds nothing the command printed');
	like($error->detail, qr/err: \Q$marker\E/, 'which is its detail');
	is($error->data_for('detail_exposure'), 'reveal', 'declared reveal, the listing being handed no credential');
};

subtest 'a failed secret command' => sub {
	my $msg = Genesis::Env::Secrets::Plan::_command_failure("out: $marker", 2, "err: $marker: forbidden");
	is($msg, 'command exited 2 (permission denied)', 'names the exit code and kind');
	$msg = Genesis::Env::Secrets::Plan::_command_failure("password: $marker", 0, '');
	like($msg, qr/printed \d+ bytes of unexpected output/, 'unexpected output is described by its size');
	unlike($msg, qr/\Q$marker\E/, 'and never quoted');
};

subtest 'a rotated UUID is not reported' => sub {
	my $uuid = 'c0ffee00-0000-4000-8000-00000000beef';
	my $secret = bless({path => 'fake/path:id'}, 'Genesis::Secret::UUID');
	my ($out) = $secret->process_command_output('rotate', "id: $uuid", 0, '');
	unlike($out, qr/\Q$uuid\E/, 'the new value is filtered out');
};

done_testing;
