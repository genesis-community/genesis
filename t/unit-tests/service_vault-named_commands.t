#!/usr/bin/env perl
# The safe commands that code outside Service::Vault once handed to query()
# each have a method here, and that method is the one place the command's
# exposure is declared.  Each row runs the method against a stand-in safe,
# and checks the command safe was given and where its output went: a
# `reveal` stream is in the trace, a `conceal` one is there by size alone.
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

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
put_file("$dir/bin/safe", 0755, <<'EOS');
#!/bin/bash
printf '%s\n' "$@" > "$FAKE_ARGS"
[[ -n $FAKE_OUT ]] && printf '%s\n' "$FAKE_OUT"
[[ -n $FAKE_ERR ]] && printf '%s\n' "$FAKE_ERR" >&2
exit ${FAKE_RC:-0}
EOS
$ENV{PATH} = "$dir/bin:$ENV{PATH}";
$ENV{FAKE_ARGS} = "$dir/args";

my $vault = bless({url => 'https://10.0.0.5', name => 'fake'}, 'Service::Vault');

sub safe_args { [split /\n/, slurp("$dir/args")] }

# Runs $code against a safe that prints $out and $err and exits $rc, and
# gives back what the code returned, the error it raised, and the trace.
sub against_safe {
	my ($code, %said) = @_;
	local $ENV{FAKE_OUT} = $said{out} // '';
	local $ENV{FAKE_ERR} = $said{err} // '';
	local $ENV{FAKE_RC}  = $said{rc} // 0;
	unlink "$dir/args";
	my (@got, $error);
	my ($log) = capture_trace { @got = eval { $code->() }; $error = $@ };
	return (\@got, $error, $log);
}

subtest 'export reads paths, and conceals what safe prints either way' => sub {
	my $value = fake_secret('export');
	my ($got, $error, $log) = against_safe(
		sub { $vault->export('secret/a', 'secret/b') },
		out => qq({"secret/a":{"password":"$value"}}),
	);
	is_deeply(safe_args(), [qw(export secret/a secret/b)], 'safe export is run on every path');
	is_deeply($got, [{'secret/a' => {password => $value}}, 0, ''], 'and gives the export, the exit code, and no error');
	unlike($log, qr/\Q$value\E/, 'the trace holds none of the export');

	($got, $error, $log) = against_safe(
		sub { $vault->export('secret/a') }, err => "!! permission denied on $value", rc => 2,
	);
	is($got->[1], 2, 'a failed export gives its exit code');
	like($got->[2], qr/permission denied on \Q$value\E/, 'and what safe said, for the caller to hand on');
	unlike($log, qr/\Q$value\E/, 'which the trace does not hold');
};

subtest 'nodes gives the URLs safe status lists, and reveals what it prints' => sub {
	my ($got, $error, $log) = against_safe(
		sub { $vault->nodes },
		out => "  https://10.0.0.5:8200 is unsealed\n  https://10.0.0.6:8200 is sealed\nnothing here",
	);
	is_deeply(safe_args(), ['status'], 'safe status is run');
	is_deeply($got, ['https://10.0.0.5:8200', 'https://10.0.0.6:8200'], 'and each URL it names is given');
	like($log, qr/10\.0\.0\.6:8200 is sealed/, 'the trace holds what safe printed');

	($got) = against_safe(sub { $vault->nodes }, err => '!! no such target', rc => 1);
	is_deeply($got, [], 'a status that failed lists no nodes');
};

subtest 'replace removes and writes in one run, and conceals a write' => sub {
	my $value = fake_secret('replace');
	my ($got, $error, $log) = against_safe(
		sub { $vault->replace('secret/exodus/a', {password => $value}, remove => 1) },
		out => "password: $value",
	);
	is_deeply(safe_args(), ['rm', 'secret/exodus/a', '-f', '--', 'set', 'secret/exodus/a', "password=$value"],
		'what is stored is removed and the pairs are written, in one safe run');
	unlike($log, qr/\Q$value\E/, 'the trace holds neither the pair nor safe\'s echo of it');

	against_safe(sub { $vault->replace('secret/exodus/a', {user => 'u', gone => undef}) });
	is_deeply(safe_args(), ['set', 'secret/exodus/a', 'user=u'], 'without remove only the defined pairs are written');

	($got, $error, $log) = against_safe(
		sub { $vault->replace('secret/exodus/a', {}, remove => 1) }, out => 'removed secret/exodus/a',
	);
	is_deeply(safe_args(), ['rm', 'secret/exodus/a', '-f'], 'with no pairs it is a removal alone');
	like($log, qr/removed secret\/exodus\/a/, 'which is handed no secret, so the trace has what safe printed');

	($got) = against_safe(sub { $vault->replace('secret/exodus/a', {}) });
	ok(!-f "$dir/args", 'with nothing to remove or write, safe is not run');
	is_deeply($got, [1], 'and it is done');

	($got, $error, $log) = against_safe(
		sub { $vault->replace('secret/exodus/a', {password => $value}, remove => 1) },
		err => "!! permission denied writing $value", rc => 2,
	);
	like("$error", qr/Could not replace secret\/exodus\/a in vault at https:\/\/10\.0\.0\.5: safe exited 2 \(permission denied\)/,
		'a failure raises with the exit code and the kind of failure');
	unlike("$error".$log, qr/\Q$value\E/, 'and neither the message nor the trace holds safe\'s words');
	like($error->detail, qr/permission denied writing \Q$value\E/, 'which are its detail');
	is($error->data_for('detail_exposure'), 'conceal', 'declared conceal');
};

subtest 'set_with_files writes pairs and files, and conceals both outcomes' => sub {
	my $value = fake_secret('with-files');
	my ($got, $error, $log) = against_safe(
		sub { $vault->set_with_files('secret/a', {note => $value}, {'artifacts[0]' => '/tmp/chunk0'}) },
		out => "note: $value",
	);
	is_deeply(safe_args(), ['set', 'secret/a', "note=$value", 'artifacts[0]@/tmp/chunk0'],
		'each pair is given as key=value and each file as key@file');
	unlike($log, qr/\Q$value\E/, 'the trace holds neither the pair nor safe\'s echo of it');

	($got, $error, $log) = against_safe(
		sub { $vault->set_with_files('secret/a', {note => $value}, {}) },
		err => "!! could not write $value", rc => 1,
	);
	like("$error", qr/Could not write secret\/a to vault at https:\/\/10\.0\.0\.5: safe exited 1/,
		'a failure raises with the exit code');
	unlike("$error".$log, qr/\Q$value\E/, 'and neither the message nor the trace holds safe\'s words');
	like($error->detail, qr/could not write \Q$value\E/, 'which are its detail');
	is($error->data_for('detail_exposure'), 'conceal', 'declared conceal');
};

subtest 'set_from_file writes one key from a file' => sub {
	my $value = fake_secret('from-file');
	my ($got, $error, $log) = against_safe(
		sub { $vault->set_from_file('secret/a', 'cert', '/tmp/param') }, out => "cert: $value",
	);
	is_deeply(safe_args(), ['set', 'secret/a', 'cert@/tmp/param'], 'the key is given as key@file');
	unlike($log, qr/\Q$value\E/, 'and the trace does not hold safe\'s echo of the value');

	($got, $error) = against_safe(
		sub { $vault->set_from_file('secret/a', 'cert', '/tmp/param') }, err => "!! $value", rc => 1,
	);
	like("$error", qr/Could not write secret\/a:cert to vault at https:\/\/10\.0\.0\.5: safe exited 1/,
		'a failure raises, naming the path and key');
	is($error->data_for('detail_exposure'), 'conceal', 'with safe\'s words as detail, declared conceal');
};

# What safe set prints is concealed, since it echoes the values.  The names
# of the keys are no secret, so each method that writes says in the trace
# which keys the write was for and whether it went through.  One safe set
# is one write, so how safe ended answers for all of them.
subtest 'a write traces the keys it wrote, or failed to write, and no value' => sub {
	my $value = fake_secret('key-trace');
	my %writes = (
		replace        => [sub { $vault->replace('secret/a', {password => $value, user => 'u'}, remove => 1) }, 'password, user'],
		set_with_files => [sub { $vault->set_with_files('secret/a', {note => $value}, {'artifacts[0]' => '/tmp/chunk0'}) }, 'artifacts\[0\], note'],
		set_from_file  => [sub { $vault->set_from_file('secret/a', 'cert', '/tmp/param') }, 'cert'],
		_write_batch   => [sub {
			no warnings 'redefine';
			local *Service::Vault::needs_write_confirmation = sub { 0 };
			$vault->_write_batch('secret/a', ["password=$value", 'user=u'], {});
		}, 'password, user'],
	);
	for my $method (sort keys %writes) {
		my ($code, $keys) = @{$writes{$method}};
		my $count = () = $keys =~ /,/g;
		my $noun = $count ? ($count + 1).' keys' : '1 key';
		my ($got, $error, $log) = against_safe($code, out => "password: $value");
		like($log, qr/Wrote $noun at secret\/a in vault at https:\/\/10\.0\.0\.5: $keys/, "$method: the trace names the keys it wrote");
		unlike($log, qr/\Q$value\E/, "$method: and no value");

		($got, $error, $log) = against_safe($code, err => "!! permission denied on $value", rc => 2);
		like($log, qr/Failed to write $noun at secret\/a in vault at https:\/\/10\.0\.0\.5: $keys/, "$method: the trace names the keys it failed to write");
		unlike($log, qr/\Q$value\E/, "$method: and no value then either");
	}
};

subtest 'remove_key and delete_path reveal what safe prints' => sub {
	my ($got, $error, $log) = against_safe(sub { $vault->remove_key('secret/a', 'old') }, out => 'removed secret/a:old');
	is_deeply(safe_args(), ['rm', 'secret/a:old'], 'remove_key removes the one key');
	is_deeply($got, ['removed secret/a:old', 0, ''], 'and gives what safe printed and how it ended');
	like($log, qr/removed secret\/a:old/, 'which the trace holds');

	($got, $error, $log) = against_safe(sub { $vault->delete_path('secret/a') }, err => '!! permission denied on secret/a', rc => 2);
	is_deeply(safe_args(), ['delete', 'secret/a'], 'delete_path deletes the path');
	is($got->[1], 2, 'and gives the exit code of a failure');
	like($log, qr/permission denied on secret\/a/, 'whose words the trace holds, safe having been handed no secret');
};

subtest 'x509_validate checks a certificate, and reveals what safe prints' => sub {
	my ($got, $error, $log) = against_safe(
		sub { $vault->x509_validate('secret/ca', ca => 1) }, out => 'secret/ca checks out.',
	);
	is_deeply(safe_args(), [qw(x509 validate -A secret/ca)], 'ca asks for a certificate authority');
	is_deeply($got, ['secret/ca checks out.', 0, ''], 'and what safe printed and how it ended are given');
	like($log, qr/secret\/ca checks out/, 'which the trace holds');

	against_safe(sub { $vault->x509_validate('secret/cert', signed_by => 'secret/ca') });
	is_deeply(safe_args(), [qw(x509 validate --signed-by secret/ca secret/cert)], 'signed_by names the signer');

	my $ok = 'unset';
	against_safe(sub { $ok = $vault->x509_validate('secret/ca', ca => 1) }, err => '!! secret/ca is not a CA', rc => 1);
	ok(!$ok, 'asked for one answer, a failed check is false');
	against_safe(sub { $ok = $vault->x509_validate('secret/ca', ca => 1) }, out => 'secret/ca checks out.');
	ok($ok, 'and one that passed is true');
};

subtest 'x509_renew reveals a renewal and conceals a failure' => sub {
	my $value = fake_secret('renew');
	my ($got, $error, $log) = against_safe(
		sub { $vault->x509_renew('secret/cert', signed_by => 'secret/ca') }, out => 'Renewed x509 certificate at secret/cert',
	);
	is_deeply(safe_args(), [qw(x509 renew secret/cert --signed-by secret/ca)], 'the certificate is renewed under its signer');
	like($log, qr/Renewed x509 certificate at secret\/cert/, 'and the trace holds what safe printed');

	($got, $error, $log) = against_safe(sub { $vault->x509_renew('secret/cert') }, err => "!! bad key $value", rc => 1);
	is_deeply(safe_args(), [qw(x509 renew secret/cert)], 'with no signer it renews the certificate as it stands');
	is($got->[1], 1, 'a failure gives its exit code');
	unlike($log, qr/\Q$value\E/, 'and the trace holds none of what safe said, which can quote the certificate');
};

done_testing;
