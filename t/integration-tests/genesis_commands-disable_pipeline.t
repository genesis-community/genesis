#!/usr/bin/env perl
# --disable-pipeline has one run act as though the repository had no pipeline
# (D207): no branch is switched to, the pipeline section of .genesis/config
# is not read, nothing is recorded for the pipeline, and the run says all of
# that once, at length.
#
# The repository here has a pipeline, one environment delivered to its
# deployment branch, and a marker that differs between control's copy of the
# environment and the branch's, so a row can tell which tree a command read.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis qw/run/;

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{GENESIS_NO_BOXES} = 1;   # the notice's box in ASCII, to be read here
delete $ENV{GENESIS_DISABLE_PIPELINE};

my $h   = make_harness(envs => ['qa'], type => 'bosh');
my $git = $h->git('a');

fixture_kit($h, hooks => {
	info      => "grep '^  marker:' \"\$GENESIS_ROOT/\$GENESIS_ENVIRONMENT.yml\"\n",
	blueprint => "echo manifest.yml\n",
});

write_env_file($h, 'qa', params => {marker => 'control'}, commit => 0);
my $on_control = helper::get_file($h->a . '/qa.yml');
my $control = commit_on_control($h,
	files => {'qa.yml' => $on_control}, message => 'Edit qa on control', push => 1);
(my $delivered = $on_control) =~ s/marker: control/marker: delivered/;
deliver($h, 'qa', control => $control, files => {'qa.yml' => $delivered});
refresh($h, 'a');
certify($h, 'qa', control_commit => $control, artifacts => {'qa.yml' => "x: y\n"});
stand_on($h, $h->control);

sub genesis {
	my (@args) = @_;
	my ($out, $err, $exit) = run_genesis($h, @args);
	return ("$out\n$err", $exit);
}

# How many times the run said the pipeline is off.
sub notices { my ($said) = @_; return scalar(() = $said =~ /The pipeline is off for this run/g) }

subtest 'left alone, the command reads the deployment branch' => sub {
	my ($said, $exit) = genesis('qa', 'info');
	is($exit, 0, 'the command succeeds');
	like($said, qr/marker:\s*delivered/, 'on what the deployment branch carries');
	is(notices($said), 0, 'and says nothing of the pipeline being off');
};

subtest 'asked for off, it runs where the operator stands' => sub {
	my ($said, $exit) = genesis('qa', '--disable-pipeline', 'info');
	is($exit, 0, 'the command succeeds');
	like($said, qr/marker:\s*control/, 'on the tree the operator stands on');
	unlike($said, qr/marker:\s*delivered/, 'and not on the deployment branch');
	is($git->current_branch, $h->control, 'no branch was switched to');

	is(notices($said), 1, 'it says once that the pipeline is off');
	like($said, qr/^\+-+ The pipeline is off for this run -+\+$/m,
		'in a box of its own, with that for a title');
	unlike($said, qr/WARNING/, 'and not as a labelled warning');
	like($said, qr/by #?C?\{?--disable-pipeline/, 'naming the option that asked');
	like($said, qr/pipeline.*section.*not read/is, 'that the section is not read');
	like($said, qr/tree you are standing on/i, 'that it runs where the operator stands');
	like($said, qr/not recorded|records nothing|nothing.*recorded/i,
		'that nothing is recorded for the pipeline');
	like($said, qr/genesis config/, 'and that genesis config is not affected');

	($said, $exit) = genesis('--disable-pipeline', 'qa', 'info');
	is($exit, 0, 'the option is taken ahead of the environment too');
	like($said, qr/marker:\s*control/, 'to the same effect');
};

# A box is printed as a command's ordinary output is, which --quiet holds
# back.  A run with the pipeline off is not one to make in silence, so it
# says so in one line, as a warning, which --quiet does not hold back.
subtest 'told to be quiet, it still says so, in a line' => sub {
	my ($said, $exit) = genesis('qa', '--disable-pipeline', '--quiet', 'info');
	is($exit, 0, 'the command succeeds');
	is(notices($said), 1, 'it says once that the pipeline is off');
	unlike($said, qr/^\+-+ The pipeline is off/m, 'with no box');
	like($said, qr/WARNING.*The pipeline is off for this run, by .*--disable-pipeline/s,
		'as a warning naming the option');
};

subtest 'the variable asks the same, and a callback does not repeat it' => sub {
	local $ENV{GENESIS_DISABLE_PIPELINE} = 1;
	my ($said, $exit) = genesis('qa', 'info');
	is($exit, 0, 'the command succeeds');
	like($said, qr/marker:\s*control/, 'on the tree the operator stands on');
	is(notices($said), 1, 'it says once that the pipeline is off');
	like($said, qr/GENESIS_DISABLE_PIPELINE/, 'naming the variable that asked');

	local $ENV{GENESIS_IS_HELPING_YOU} = 1;
	($said, $exit) = genesis('qa', 'info');
	like($said, qr/marker:\s*control/, 'a Genesis a hook calls back into acts the same way');
	is(notices($said), 0, 'and does not say it again');
};

subtest 'a pipeline section this Genesis would refuse is not read' => sub {
	my $path   = $h->a . '/.genesis/config';
	my $config = helper::get_file($path);
	(my $stale = $config) =~ s/^(  provider:\n)/$1    pause_after_set: true\n/m
		or die "no provider block to age:\n$config";
	helper::put_file($path, $stale);

	my ($said, $exit) = genesis({restore => 0}, 'qa', 'check-secrets');
	is($exit, 78, 'left alone, the section refuses a command that reads this tree');
	like($said, qr/pause_after_set: unknown configuration key/, 'over the retired key');

	($said, $exit) = genesis({restore => 0}, 'qa', '--disable-pipeline', 'info');
	is($exit, 0, 'asked for off, the command runs');
	like($said, qr/marker:\s*control/, 'on the tree the operator stands on');
	is(helper::get_file($path), $stale, 'and the file is as it was');

	helper::put_file($path, $config);
};

subtest 'genesis config reads the file as it is' => sub {
	my ($said, $exit) = genesis('config', '--disable-pipeline', 'pipeline.enabled');
	is($exit, 0, 'the read succeeds');
	like($said, qr/^true$/m, 'and answers with the file\'s own value');
	is(notices($said), 0, 'with no word of the pipeline being off');
};

subtest 'what needs a pipeline says there is none' => sub {
	my ($said, $exit) = genesis('--disable-pipeline', 'pipeline-apply');
	is($exit, 78, 'the apply refuses');
	like($said, qr/Refusing to apply\..*go without a pipeline.*--disable-pipeline/s,
		'for the reason it has: the run was asked to go without a pipeline');
	unlike($said, qr/is false or absent/, 'and not for a value the file does not have');
	is(notices($said), 1, 'after the one notice');

	($said, $exit) = genesis('--disable-pipeline', 'propagate');
	isnt($exit, 0, 'a propagate refuses too');

	($said, $exit) = genesis('qa', '--disable-pipeline', '--use-embed-branch', $h->control, 'info');
	isnt($exit, 0, 'an option that acts on a deployment branch is refused');
	like($said, qr/use-embed-branch.*no effect/s, 'as having no effect');
};

done_testing;
