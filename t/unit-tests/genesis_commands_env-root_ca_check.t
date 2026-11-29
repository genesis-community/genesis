#!/usr/bin/env perl
# genesis create --root-ca-path names where the root CA is kept, and the
# command checks that a certificate authority is there before it makes
# anything.  The check is safe x509 validate -A, and it is how safe ended
# that answers it: safe reports a failed check on standard error, which is
# not an answer of yes.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Commands::Env;
use Service::Vault;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
put_file("$dir/bin/safe", 0755, <<'EOS');
#!/bin/bash
printf '%s\n' "$*" > "$FAKE_CALL"
[[ -n $FAKE_OUT ]] && printf '%s\n' "$FAKE_OUT"
[[ -n $FAKE_ERR ]] && printf '%s\n' "$FAKE_ERR" >&2
exit ${FAKE_RC:-0}
EOS
$ENV{PATH} = "$dir/bin:$ENV{PATH}";
$ENV{FAKE_CALL} = "$dir/call";

my $vault = bless({url => 'https://10.0.0.5', name => 'fake'}, 'Service::Vault');

sub check {
	my (%said) = @_;
	local $ENV{FAKE_OUT} = $said{out} // '';
	local $ENV{FAKE_ERR} = $said{err} // '';
	local $ENV{FAKE_RC}  = $said{rc} // 0;
	my ($ok, $error);
	capture_trace { $ok = eval { Genesis::Commands::Env::_require_root_ca($vault, 'secret/root-ca') }; $error = $@ };
	return ($ok, $error);
}

subtest 'a certificate authority at the path passes' => sub {
	my ($ok, $error) = check(out => 'secret/root-ca checks out.');
	ok($ok, 'the check passes') or diag $error;
	is(slurp("$dir/call"), "x509 validate -A secret/root-ca\n", 'having asked safe to validate the path as an authority');
};

subtest 'a check that safe fails stops the command' => sub {
	my %failures = (
		'a certificate that is no authority' => ['!! secret/root-ca is not a certificate authority', 1],
		'a path with nothing stored'         => ['!! no secret exists at path `secret/root-ca`', 1],
		'a refused read'                     => ["Error making API request.\nCode: 403. Errors:\n* permission denied", 2],
	);
	for my $case (sort keys %failures) {
		my ($err, $rc) = @{$failures{$case}};
		my ($ok, $error) = check(err => $err, rc => $rc);
		ok(!$ok, "$case: the check does not pass");
		like("$error", qr{No CA certificate found in vault under 'secret/root-ca': safe exited $rc \(},
			"$case: and the error names the path and how safe ended");
	}
	my ($ok, $error) = check(rc => 1);
	ok(!$ok, 'a failure with nothing said does not pass either');
};

done_testing;
