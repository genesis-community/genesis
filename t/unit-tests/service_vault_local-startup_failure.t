#!/usr/bin/env perl
# A local vault is started with safe local, whose output goes to a file of
# its own.  That output can hold the new vault's keys and token, and the
# vault holds copies of an environment's secrets while a manifest is
# built.  When the vault does not start, the error says so, and what safe
# wrote is the error's concealed detail: the console shows it, and no log
# file holds it.  The same output is kept out of the trace when a vault is
# shut down.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Service::Vault::Local;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
put_file("$dir/bin/safe", 0755, <<'EOS');
#!/bin/bash
printf 'Initial Root Token: %s\n' "$FAKE_SAID"
touch "$FAKE_SAID_IT"
exit 1
EOS

subtest 'a vault that does not start is reported without what safe wrote' => sub {
	my $said = fake_secret('local-vault');
	local $ENV{FAKE_SAID} = $said;
	local $ENV{FAKE_SAID_IT} = "$dir/said-it";
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	no warnings qw/redefine once/;
	# No safe process is ever found.  The stand-in runs in the background,
	# so the second look, which comes after the start, waits until it has
	# written its output; a fixed pause was too short on a loaded host.
	my $looks = 0;
	local *Service::Vault::Local::_get_safe_process = sub {
		return undef unless $looks++;
		for (1..100) {
			last if -e "$dir/said-it";
			select(undef, undef, undef, 0.1);
		}
		return undef;
	};
	local *Service::Vault::Local::_lock_local_vault_startup = sub { undef };
	local *Service::Vault::Local::_find_free_port = sub { 8201 };
	local *Service::Vault::default = sub { undef };
	use warnings qw/redefine once/;

	my $error;
	my ($log) = capture_trace { eval { Service::Vault::Local->create('startup-failure') }; $error = $@ };
	like("$error", qr/Could not start local memory-backed vault/, 'the error says the vault did not start');
	unlike("$error".$log, qr/\Q$said\E/, 'and neither its message nor the log holds what safe wrote');
	like(eval { $error->detail } // '', qr/Initial Root Token: \Q$said\E/, 'which is the error\'s detail');
	is(eval { $error->data_for('detail_exposure') }, 'conceal', 'declared conceal');
};

subtest 'shutting a vault down keeps its output out of the trace' => sub {
	my $said = fake_secret('local-vault-shutdown');
	put_file("$dir/vault.out", "Initial Root Token: $said\n");
	# A vault this process owns, by the pid its name ends in, whose own
	# processes have already gone, so nothing is signalled.
	my $vault = bless(
		{name => "local_vault_shutdown_$$", logfile => "$dir/vault.out", safe_pid => 1, vault_pid => 1},
		'Service::Vault::Local'
	);
	no warnings qw/redefine once/;
	local *Service::Vault::Local::_process_running = sub { 0 };
	use warnings qw/redefine once/;
	my ($log) = capture_trace { $vault->shutdown };
	like($log, qr/Shut down local vault local_vault_shutdown_$$/, 'the trace notes the shutdown');
	unlike($log, qr/\Q$said\E/, 'without what the vault wrote');
};

done_testing;
