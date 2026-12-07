#!/usr/bin/env perl
# A clone that has not fetched since the pipeline delivered and deployed holds
# the deployed commit on neither copy of the deployment branch: its own branch
# and the remote's, as it last saw them, both stand where pipeline-apply cut
# them.  A run that reads the deployed commit took that for a commit deployed
# from another branch, before the pipeline, and read control in its place.
# A pull put it right, so the run now looks before it says so: it fetches the
# one branch, and asks again.
#
# It fetches only where the commit is not found, so a clone that is current
# reaches for no remote.  Where the remote cannot be reached it says that, and
# reads as it did.  Where the commit is not on the branch after the fetch, the
# sentence about another branch is true and stands.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;
use Genesis::Exit;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

# An environment delivered to and deployed by another clone, which is what a
# pipeline is to the operator's own: the delivery is on the remote, and this
# clone has seen none of it.
sub delivered_elsewhere {
	my $h = make_harness(envs => ['qa'], type => 'bosh');
	my $prefix = $h->{root} ? "$h->{root}/" : '';

	my $body = sub {
		my ($marker) = @_;
		return <<YAML;
---
kit:
  name:     dev
  version:  latest
  features: []
genesis:
  env:      qa
params:
  marker: $marker
YAML
	};

	my $delivered = commit_on_control($h,
		files   => {"${prefix}qa.yml" => $body->('the-delivered-version')},
		message => 'the content the pipeline delivered',
		push    => 1,
	);
	init_branch($h, 'qa');
	my $delivery = deliver($h, 'qa', control => $delivered);
	certify($h, 'qa', commit => $delivery, control_commit => $delivered);

	# Control has moved on since, so reading it is plainly not reading what
	# was deployed.
	commit_on_control($h,
		files   => {"${prefix}qa.yml" => $body->('the-control-version')},
		message => 'a later change, not yet delivered',
		push    => 1,
	);
	fixture_bosh($h, hooks => {
		info => qq{grep '^  marker:' "\$GENESIS_ROOT/\$GENESIS_ENVIRONMENT.yml"\n},
	});
	stand_on($h, $h->control);
	return ($h, $delivery);
}

subtest 'a clone that has not fetched the delivery looks before it concludes' => sub {
	my ($h, $delivery) = delivered_elsewhere();
	my $short = substr($delivery, 0, 7);

	isnt($h->git('a')->sha('refs/remotes/origin/qa/bosh'), $delivery,
		'this clone has not seen the delivery');

	my ($out, $err, $exit) = run_genesis($h, 'qa', 'info');
	my $said = unfolded($out, $err);

	is($exit, 0, 'info runs');
	unlike($said, qr/deployed from another branch|before this pipeline/,
		'it does not say the commit was deployed from another branch');
	unlike($said, qr/carries no repository/,
		'nor that the deployment branch carries no repository');
	like($said, qr{Fetched \Qqa/bosh\E from origin.*\Q$short\E}s,
		'it says that it fetched the branch, and for which commit');
	like($said, qr/marker:\s*the-delivered-version/,
		'and reads what was deployed');
	is($h->git('a')->sha('refs/remotes/origin/qa/bosh'), $delivery,
		'the remote\'s copy of the branch is now current in this clone');
};

subtest 'a clone that is current reaches for no remote' => sub {
	my ($h, $delivery) = delivered_elsewhere();
	refresh($h, 'a');
	stand_on($h, $h->control);

	# With the remote cut off, a run that fetched would say so or fail.
	sever_remote($h);
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'info');
	my $said = unfolded($out, $err);
	restore_remote($h);

	is($exit, 0, 'info runs with the remote out of reach');
	unlike($said, qr/Fetched|could not be reached/, 'saying nothing of a fetch');
	like($said, qr/marker:\s*the-delivered-version/, 'and reads what was deployed');
};

subtest 'where the remote cannot be reached, it says so and reads as it did' => sub {
	my ($h, $delivery) = delivered_elsewhere();
	my $short = substr($delivery, 0, 7);

	sever_remote($h);
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'info');
	my $said = unfolded($out, $err);

	is($exit, 0, 'info still runs: it is a read, and is not failed for being offline');
	like($said, qr{deployed commit \Q$short\E\S* is not on \Qqa/bosh\E as this clone holds it},
		'it says the commit is not on the branch as this clone holds it');
	like($said, qr/origin could not be reached/, 'and that the remote could not be reached to look');
	unlike($said, qr/deployed from another branch/, 'without guessing that it came from another branch');

	($out, $err, $exit) = run_genesis($h, 'qa', 'info', '--as-deployed');
	$said = unfolded($out, $err);
	restore_remote($h);

	is($exit, Genesis::Exit::TEMPFAIL, 'asked for by flag, it is refused as a failure to retry');
	like($said, qr/origin could not be reached/, 'for the same reason');
	like($said, qr/\Q$short\E/, 'naming the commit');
};

done_testing;
