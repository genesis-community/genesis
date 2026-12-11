#!/usr/bin/env perl
# Proves T225, the recorded dependency set being what the deploy actually
# read, which shrinks when a prerequisite goes; T330, the two timestamp forms
# staying apart; and T327, the failed exodus write after BOSH deployed
# exiting UNAVAILABLE.
#
# Every run passes --no-propagate, for the reason the due-commits and drifted
# files give, because the auto-cascade hands off to a child genesis propagate
# that fails today, and a row about what the deploy recorded should not be
# reading the child's failure as the deploy's.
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
use Digest::SHA ();

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

# The environment file as the tracked tree writes it, with the prerequisite
# list the row wants.  A row that drops a prerequisite has to put the whole
# file back on the deployment branch, because that branch is what the deploy
# reads, and this keeps the two writes saying the same thing but for the list.
# The name says what the body carries, because the harness exports an
# env_body of its own and two bodies under one name in one file is a body a
# reader picks at random.
sub tracking_body {
	my ($h, @prereqs) = @_;
	return "---\nkit:\n  name:    dev\n  version: latest\n  features: []\n"
	     . "genesis:\n  env: qa\n  pipeline:\n    track_dependencies:\n"
	     . join('', map {"      - " . $h->slug($_) . "\n"} @prereqs);
}

subtest 'the recorded dependency set is what the deploy actually read' => sub {
	plan tests => 6;

	my $h = tracked_harness(qw/lab ops/);
	# This environment's director is named for the environment, so the
	# director fixture and the environment's own exodus record share one
	# path and a deploy's record write replaces the credentials.  They are
	# read here and written back below, so the second deploy can still find
	# the director the first one deployed to.
	my $director = record_at($h, $h->env_path('qa'));
	my ($err, $exit);
	(undef, $err, $exit) = run_genesis($h,
		'qa', 'deploy', '--no-propagate', '-y', 'r');
	is($exit, 0, 'the first deploy succeeded')
		or diag("what the deploy said:\n$err");

	# The set lives on the flat record at the environment's exodus base,
	# which is what last_read_dependencies reads and what the staleness
	# query compares the compiled set against.
	my $flat = record_at($h, $h->env_path('qa'));
	is_deeply([sort split(/\s*,\s*/, $flat->{dependencies_read} // '')],
		[sort ($h->slug('lab'), $h->slug('ops'))],
		'it recorded both prerequisites it read, as deployment slugs');

	# The file goes on the deployment branch by hand, because that branch is
	# what the deploy reads and a rewrite on control alone would not reach
	# it until a propagate had routed it there.
	hand_commit($h, $h->slug('qa'),
		files   => {edited_file($h, 'qa') => tracking_body($h, 'lab')},
		message => 'stop tracking a prerequisite');
	refresh($h, 'a', $h->control, $h->slug('qa'));
	fixture_director($h, 'qa', url => $director->{url});
	(undef, $err, $exit) = run_genesis($h,
		'qa', 'deploy', '--no-propagate', '-y', 'r');
	# Green when it was written, because this deploy already succeeded
	# unasserted.  It stays as a guard against a later change breaking the
	# second deploy, which the row below would otherwise report as a wrong
	# dependency set rather than as a deploy that never ran.
	is($exit, 0, 'the second deploy succeeded')
		or diag("what the deploy said:\n$err");

	$flat = record_at($h, $h->env_path('qa'));
	is_deeply([split(/\s*,\s*/, $flat->{dependencies_read} // '')],
		[$h->slug('lab')],
		'and the second deploy recorded the smaller set');
};

subtest 'the two timestamp forms stay apart' => sub {
	# Every row here was green when it was written, and the subtest stays as
	# a guard rather than as a proof of anything these rows wrote.  What it
	# catches is a later change writing a time held as a value in the path's
	# short numeric form, or an entry name in the value's form, or an ISO
	# form anywhere, and the whole point is to keep the two forms apart.
	#
	# The plan is six rather than four, because the record and the times it
	# holds are now asserted before their form is judged.  A record that
	# carried neither time would otherwise pass the two form rows having
	# read nothing, and a missing record would die in the map rather than
	# fail.
	plan tests => 6;

	my $h = tracked_harness();
	run_genesis($h, 'qa', 'deploy', '--no-propagate', '-y', 'r');

	my $set    = $h->env_path('qa').'/deployments';
	my $record = newest_record($h, $set);
	isnt($record, undef, 'the deploy wrote a record to read');
	my @times = grep {defined} map {$record->{$_}} qw/started completed/;
	ok(scalar(@times), 'and the record holds at least one time as a value');

	my ($dated) = reverse sort @{record_keys($h, $set)};
	like($dated, qr/^\d{14}$/,
		'the timestamp in the path is the short numeric UTC form');

	my @bad = grep {
		$_ !~ /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [-+]\d{4}$/
	} @times;
	is_deeply(\@bad, [], 'every time held as a value is in EXODUS_TIME_FORMAT');

	my @iso = grep {$_ =~ /T\d{2}:\d{2}:\d{2}/} @times;
	is_deeply(\@iso, [], 'and no value carries an ISO form');
};

# A record kept the pruned manifest beside the unpruned one, the one being
# the other less its Genesis keys, and no redacted copy, which cannot be made
# again after the fact.  It now keeps the unpruned manifest, answers for the
# pruned one from it, and keeps a redacted copy where the manifest deployed
# was not entombed.
subtest 'the record keeps a redacted manifest, and answers for the pruned one' => sub {
	my $h = tracked_harness();
	# The newest record's artifacts, fetched to files, by type: the bytes as
	# the record holds them, which printing one to the terminal does not keep.
	my %file = (manifest => 'qa.yml', unpruned => 'qa-unpruned.yml',
		redacted => 'qa-redacted.yml', redacted_vars => 'qa-redacted.vars');
	my $fetched = 0;
	my $artifact;
	my $fetch = sub {
		my $dir = workdir('fetched-'.++$fetched);
		run_genesis($h, {restore => 0}, 'qa', 'info', '--fetch-artifacts-to', $dir);
		$artifact = sub {-f "$dir/$file{$_[0]}" ? slurp("$dir/$file{$_[0]}") : undef};
	};
	# The director is named for the environment, so a record write replaces
	# its credentials; they are put back before the second deploy, as the
	# first subtest does.
	my $director = record_at($h, $h->env_path('qa'));

	my ($out, $err, $exit) = run_genesis($h, 'qa', 'deploy', '--no-propagate', '-y', 'r');
	is($exit, 0, 'the environment deploys') or diag($err);
	my $record = newest_record($h, $h->env_path('qa').'/deployments');
	like(($record->{manifest} || {})->{type} // '', qr/entombed/, 'with an entombed manifest');
	$fetch->();
	my $pruned = $artifact->('manifest');
	ok(defined $pruned && length $pruned, 'its record answers for the pruned manifest');
	is(Digest::SHA::sha256_hex($pruned // ''), ($record->{manifest} || {})->{sha2},
		'byte for byte the one the deploy sent BOSH, by the checksum the record took of it');
	ok(defined $artifact->('unpruned'), 'it keeps the unpruned manifest');
	ok(!defined $artifact->('redacted'), 'and no redacted copy of a manifest that is entombed');

	hand_commit($h, $h->slug('qa'),
		# A BOSH variable too, without which a deploy writes no variables
		# file to keep, redacted or not.
		files   => {edited_file($h, 'qa') => tracking_body($h, 'lab')."  entomb: false\n"
			."bosh-variables:\n  greeting: hello\n"},
		message => 'stop entombing');
	refresh($h, 'a', $h->control, $h->slug('qa'));
	fixture_director($h, 'qa', url => $director->{url});
	($out, $err, $exit) = run_genesis($h, 'qa', 'deploy', '--no-propagate', '-y', 'r');
	is($exit, 0, 'the environment, no longer entombed, deploys') or diag($err);
	$record = newest_record($h, $h->env_path('qa').'/deployments');
	unlike(($record->{manifest} || {})->{type} // '', qr/entombed/, 'with a manifest that is not entombed');
	$fetch->();
	my $redacted = $artifact->('redacted');
	ok(defined $redacted && length $redacted, 'and its record keeps the redacted manifest');
	like($redacted // '', qr/^genesis:/m, 'unpruned, so every value it hides can be found');
	# What is in it is the stand-in director's: it answers an interpolation
	# with a word of its own.
	ok(defined $artifact->('redacted_vars'), 'and the redacted BOSH variables');
	is(Digest::SHA::sha256_hex($artifact->('manifest') // ''), ($record->{manifest} || {})->{sha2},
		'and answers for its pruned manifest as before');
};

subtest 'a failed exodus write after BOSH deployed names its own code' => sub {
	plan tests => 5;

	my $h = tracked_harness();
	# The writes are refused and the reads go on answering, because a deploy
	# whose vault stopped reading refuses long before BOSH, and this row is
	# about the write that fails once BOSH has deployed.
	break_vault_writes($h, $h->env_path('qa'));

	# restore => 0 and no assertion, because the deploy leaves through a
	# refusal and its cache stays in the tree behind it, so there is nothing
	# to assert back.
	my ($out, $err, $exit) = run_genesis($h, {restore => 0},
		'qa', 'deploy', '--no-propagate', '-y', 'r');

	is($exit, Genesis::Exit::UNAVAILABLE, 'it exits UNAVAILABLE')
		or diag("what the deploy said:\n$err");
	# The row below and the last row of this subtest were green when they
	# were written, because the message they replaced already said
	# "deployed" and already named the vault.  They stay as guards against a
	# later change dropping either half from a message whose whole job is to
	# carry both facts at once.  The row between them is the one carrying
	# the message's own words, and it was red.
	like(unfolded($out.$err), qr/deployed/i,
		'it reports the deployment as done');
	like(unfolded($err), qr/record was not written/i,
		'it says the record was not written');
	like(unfolded($err), qr/vault/i, 'and what to do about it');
	# The remedy names the path as well as the vault.  The errors quoted
	# above it already name the path, because vault said so, but the
	# sentence that says what to do about it named the whole vault alone,
	# and an operator whose token cannot write one path went looking for a
	# vault that is fine.  The sentence is read on its own rather than the
	# whole message, so the errors above cannot answer for it.
	my ($remedy) = unfolded($err) =~ /The environment is running\.(.*)/s;
	like($remedy // '', qr/\Q@{[$h->env_path('qa')]}\E/,
		'and the remedy names the path the write was refused at');
	restore_vault($h);
};

subtest 'a failed deploy records the options it ran with' => sub {
	plan tests => 3;

	# The successful arm composes the flags out of the options the operator
	# gave and writes them beside the record.  The failing arm wrote an
	# empty string, so an audit trail could say what a deploy that worked
	# was asked to do and never what a deploy that failed was asked to do,
	# which is the one an operator goes back to read.
	my $h = tracked_harness();
	local $ENV{GENESIS_HARNESS_BOSH_FAILS} = 1;

	my ($out, $err, $exit) = run_genesis($h, {restore => 0},
		'qa', 'deploy', '--no-propagate', '--recreate', '-y', 'r');
	isnt($exit, 0, 'the deploy failed');

	my $record = newest_record($h, $h->env_path('qa').'/deployments');
	isnt($record, undef, 'and it still wrote a record to read');
	like($record->{flags} // '', qr/--recreate/,
		'which names the options the run was given');
};

subtest 'a short answer from BOSH is read without reading past its end' => sub {
	plan tests => 2;

	# The failure arm reads the last five lines of what BOSH said, to tell
	# an operator who cancelled from a deployment that fell over, and it
	# took the slice without asking how many lines there were.  A director
	# that says less than five then hands Perl a read past the end of the
	# list, once for every line that is not there.
	my $h = tracked_harness();
	local $ENV{GENESIS_HARNESS_BOSH_FAILS} = 1;

	my ($out, $err, $exit) = run_genesis($h, {restore => 0},
		'qa', 'deploy', '--no-propagate', '-y', 'r');
	isnt($exit, 0, 'the deploy failed');
	unlike($err, qr/uninitialized value/,
		'and nothing was read past the end of what BOSH said');
};

done_testing;

# vim: ts=2 sw=2 sts=2 noet
