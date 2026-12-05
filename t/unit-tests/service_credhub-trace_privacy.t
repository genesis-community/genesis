#!/usr/bin/env perl
# What credhub prints is credential data, so it never reaches a log:
# not on success, not with the retired CredHub switch set, and not when
# the command fails.  GENESIS_TRACE_SECRETS is the one exception, set on
# purpose.  Each test uses a fake credhub that prints a made-up
# value on stdout and stderr, and checks that the caller still gets what
# it needs while the logs get neither stream.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Service::Credhub;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
put_file("$dir/bin/credhub", 0755, <<"EOS");
#!/bin/bash
for a in "\$@"; do printf '%s\\n' "\$a"; done >> "$dir/argv"
[[ -n \$FAKE_OUT ]] && printf '%s\\n' "\$FAKE_OUT"
[[ -n \$FAKE_ERR ]] && printf '%s\\n' "\$FAKE_ERR" >&2
exit \${FAKE_RC:-0}
EOS
$ENV{PATH} = "$dir/bin:$ENV{PATH}";

sub received { my $got = -f "$dir/argv" ? Genesis::slurp("$dir/argv") : ''; unlink "$dir/argv"; $got }
sub credhub {
	bless({
		name => 'fake', base => '/fake/', url => 'https://10.0.0.6:8844',
		username => 'credhub-admin', password => 'not-under-test', ca_cert => 'ca',
	}, 'Service::Credhub');
}

subtest 'GENESIS_SHOW_CREDHUB_SECRETS no longer puts values in the trace' => sub {
	my $value = fake_secret('credhub-shown');
	local $ENV{GENESIS_SHOW_CREDHUB_SECRETS} = 1;
	my $ch = credhub();
	for my $case (
		[get     => sub { local $ENV{FAKE_OUT} = qq({"value":"$value"}); $ch->get('x') }],
		[export  => sub { local $ENV{FAKE_OUT} = qq({"Credentials":[{"Name":"/fake/x","Value":"$value"}]}); $ch->preload; $ch->get('x') }],
		[set     => sub { local $ENV{FAKE_OUT} = qq({"value":"$value"}); my @r = $ch->set('x', {password => $value}, 'password'); $r[0] }],
	) {
		my ($what, $code) = @$case;
		my $got;
		my $log = capture_trace { $got = $code->() };
		like($got // '', qr/\Q$value\E/, "$what: the caller still gets the value");
		unlike($log, qr/\Q$value\E/, "$what: the value is absent from the trace");
	}
	received();
};

# The one switch that shows a secret is GENESIS_TRACE_SECRETS, which is set
# for one debugging run and says so in the log; it stands in for the
# CredHub switch that was retired.
subtest 'GENESIS_TRACE_SECRETS puts values in the trace, on purpose' => sub {
	my $value = fake_secret('credhub-traced');
	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	my $ch = credhub();
	for my $case (
		[get     => sub { local $ENV{FAKE_OUT} = qq({"value":"$value"}); $ch->get('x') }],
		[export  => sub { local $ENV{FAKE_OUT} = qq({"Credentials":[{"Name":"/fake/x","Value":"$value"}]}); $ch->preload; $ch->get('x') }],
		[set     => sub { local $ENV{FAKE_OUT} = qq({"value":"$value"}); my @r = $ch->set('x', {password => $value}, 'password'); $r[0] }],
	) {
		my ($what, $code) = @$case;
		my $got;
		my $log = capture_trace { $got = $code->() };
		like($got // '', qr/\Q$value\E/, "$what: the caller gets the value");
		like($log, qr/\Q$value\E/, "$what: the value is in the trace");
	}
	my ($error, $said);
	my $log = capture_trace {
		local $ENV{FAKE_ERR} = "refused: $value";
		local $ENV{FAKE_RC} = 1;
		(undef, $error, $said) = $ch->get('y');
	};
	like($error // '', qr/credhub get exited 1/, 'a failed read still gives the exit code');
	unlike($error // '', qr/\Q$value\E/, 'and does not quote what credhub said, switch or no switch');
	like($said // '', qr/refused: \Q$value\E/, 'which comes back beside it for the caller that reports the failure');
	received();
};

done_testing;
