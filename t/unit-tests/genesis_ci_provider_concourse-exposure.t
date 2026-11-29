#!/usr/bin/env perl
# fly() runs whatever fly command it is handed, so each provider method that
# assembles one declares what it may expose.  fly's listings and its own
# answers are handed no secret and are revealed.  Pipeline content is
# concealed: what set-pipeline's dry run and get-pipeline print, and what
# fly says when it fails a command it was handed the pipeline file for
# (D198).  Each row runs a method against a stand-in fly and checks the
# command fly was given and whether the trace holds what it printed.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Exit qw/CONFIG/;
use Genesis::CI::Provider::Concourse;

my $dir = tempdir(CLEANUP => 1);
put_file("$dir/fly", 0755, <<'SH');
#!/bin/bash
printf '%s\n' "$@" > "$FAKE_ARGS"
echo "${FAKE_OUT}"
exit "${FAKE_RC:-0}"
SH
$ENV{FAKE_ARGS} = "$dir/args";
$ENV{GENESIS_FLY_BIN} = "$dir/fly";

my $provider = Genesis::CI::Provider::Concourse->new(target => 'lab', team => 'main');
my %at = (target => 'lab');
sub fly_args { [split /\n/, slurp("$dir/args")] }

sub against_fly {
	my ($code, %opts) = @_;
	my $said = $opts{out} // fake_secret('fly-out');
	local $ENV{FAKE_OUT} = $said;
	local $ENV{FAKE_RC}  = $opts{rc} // 0;
	unlink "$dir/args";
	my (@got, $error);
	my ($log) = capture_trace { @got = eval { $code->() }; $error = $@ };
	return {got => \@got, error => $error, log => $log, said => $said};
}
sub revealed  { my ($r, $what) = @_; like($r->{log}, qr/\Q$r->{said}\E/, "$what: the trace holds what fly printed") }
sub concealed { my ($r, $what) = @_; unlike($r->{log}, qr/\Q$r->{said}\E/, "$what: the trace holds none of what fly printed") }

subtest 'fly\'s own answers and its listings are revealed' => sub {
	my $r = against_fly(sub { $provider->fly_version });
	is_deeply(fly_args(), ['--version'], 'fly_version asks fly its version, with no target');
	revealed($r, 'fly_version');

	$r = against_fly(sub { $provider->fly_targets });
	is_deeply(fly_args(), [qw(targets --print-table-headers)], 'fly_targets lists the targets');
	revealed($r, 'fly_targets');

	$r = against_fly(sub { $provider->pipelines(\%at) });
	is_deeply(fly_args(), [qw(-t lab pipelines --json)], 'pipelines lists the pipelines');
	revealed($r, 'pipelines');

	$r = against_fly(sub { $provider->jobs(\%at, 'deployments') });
	is_deeply(fly_args(), [qw(-t lab jobs -p deployments --json)], 'jobs lists a pipeline\'s jobs');
	revealed($r, 'jobs');

	$r = against_fly(sub { $provider->pause_pipeline(\%at, 'deployments') });
	is_deeply(fly_args(), [qw(-t lab pause-pipeline -p deployments)], 'pause_pipeline pauses the pipeline');
	revealed($r, 'pause_pipeline');
};

subtest 'pipeline content is concealed' => sub {
	my $r = against_fly(sub { $provider->get_pipeline(\%at, 'deployments') });
	is_deeply(fly_args(), [qw(-t lab get-pipeline -p deployments)], 'get_pipeline reads the live pipeline');
	is($r->{got}[0], $r->{said}, 'and gives it to its caller');
	concealed($r, 'get_pipeline');
	$r = against_fly(sub { $provider->get_pipeline(\%at, 'deployments') }, rc => 1);
	revealed($r, 'a get-pipeline that failed, which was handed no pipeline');

	$r = against_fly(sub { $provider->pipeline_diff(\%at, 'deployments', "$dir/pipeline.yml", team => 'main') });
	is_deeply(fly_args(), ['-t', 'lab', 'set-pipeline', '--team', 'main', '-p', 'deployments', '-c', "$dir/pipeline.yml", '--dry-run'],
		'pipeline_diff asks fly what setting the pipeline would change');
	is($r->{got}[0], $r->{said}, 'and gives the diff to its caller');
	concealed($r, 'pipeline_diff');

	$r = against_fly(sub { $provider->pipeline_diff(\%at, 'deployments', "$dir/pipeline.yml") }, rc => 1, out => 'error: unknown flag `dry-run\'');
	is_deeply($r->{got}, [undef], 'a fly with no dry run gives no diff, and that is not a failure');

	$r = against_fly(sub { $provider->pipeline_diff(\%at, 'deployments', "$dir/pipeline.yml") }, rc => 2);
	like("$r->{error}", qr/Could not compare pipeline deployments through fly: fly exited 2/, 'any other failure raises with the exit code');
	unlike("$r->{error}".$r->{log}, qr/\Q$r->{said}\E/, 'and neither its message nor the trace holds what fly said');
	like(eval { $r->{error}->detail } // '', qr/\Q$r->{said}\E/, 'which is the error\'s detail');
	is(eval { $r->{error}->data_for('detail_exposure') }, 'conceal', 'declared conceal');
};

subtest 'a pipeline Concourse would refuse stops, with fly\'s reason concealed' => sub {
	my $r = against_fly(sub { $provider->validate_pipeline(\%at, "$dir/pipeline.yml") });
	is_deeply(fly_args(), ['-t', 'lab', 'validate-pipeline', '-c', "$dir/pipeline.yml"], 'validate_pipeline asks fly whether it would take the pipeline');
	is_deeply($r->{got}, [1], 'and a pipeline it would take passes');

	$r = against_fly(sub { $provider->validate_pipeline(\%at, "$dir/pipeline.yml") }, rc => 1);
	like("$r->{error}", qr/The compiled pipeline is not one Concourse would accept/, 'one it would refuse raises');
	is(eval { $r->{error}->exitcode }, CONFIG, 'at the configuration exit code');
	unlike("$r->{error}".$r->{log}, qr/\Q$r->{said}\E/, 'and neither its message nor the trace holds fly\'s reason');
	like(eval { $r->{error}->detail } // '', qr/\Q$r->{said}\E/, 'which is the error\'s detail');
	is(eval { $r->{error}->data_for('detail_exposure') }, 'conceal', 'declared conceal, fly having been handed the pipeline');
};

done_testing;
