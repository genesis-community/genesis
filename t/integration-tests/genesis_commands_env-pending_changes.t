#!/usr/bin/env perl
# Proves T421: `genesis <env> pending-changes` answers what deploying the
# environment's branch would change, and changes nothing (D123).  It lists the
# commits since the deployed one, propagated or manual, diffs the manifest
# against the director and the exodus copy, lists the director configs that
# moved since the deployment last ran, and the releases and stemcells the
# deploy would upload, never in clear for a vault value, and without one bosh
# command that writes.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

my $SECRET = 'hunter2-never-in-clear';

sub env_file {
	my ($marker) = @_;
	return <<"YAML";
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
}

# The blueprint names one release and one stemcell, carries the marker, and
# takes one value from the vault, so every section has something to say.
my $BLUEPRINT =
	qq{cat > manifest.yml <<'MANIFEST'\n}.
	qq{---\n}.
	qq{name: qa-bosh\n}.
	qq{harness: (( grab params.marker ))\n}.
	qq{password: (( vault "secret/harness/pending:password" ))\n}.
	qq{releases:\n- name: harness\n  version: 1.2.3\n  url: https://releases.example/harness-1.2.3.tgz\n}.
	qq{stemcells:\n- alias: default\n  os: ubuntu-jammy\n  version: "1.1"\n}.
	qq{MANIFEST\n}.
	qq{echo manifest.yml\n};

# What an entombed deploy names the harness's one vault value by, which is
# what the director and exodus hold for it.
sub entombed_ref {
	my ($value) = @_;
	require Genesis::Env::Secrets::Entombment;
	return '(('.Genesis::Env::Secrets::Entombment::credhub_var_name(
		'_/secret/harness/pending', 'password', $value, 'genesis-entombed/').'))';
}

sub deployed_manifest {
	my ($marker, $password) = @_;
	$password = entombed_ref($password);
	return "---\nname: qa-bosh\nharness: $marker\npassword: \"$password\"\n".
		"releases:\n- name: harness\n  version: 1.2.3\n  url: https://releases.example/harness-1.2.3.tgz\n".
		"stemcells:\n- alias: default\n  os: ubuntu-jammy\n  version: \"1.1\"\n";
}

# A qa deployed at the first control commit, with a second delivered since
# and one hand commit on top, against a director whose configs moved.
sub pending_harness {
	my (%opts) = @_;
	my $h = make_harness(envs => ['qa'], type => 'bosh');
	$h->_write_record('secret/harness/pending', password => $SECRET);

	my $first = commit_on_control($h, files => {'qa.yml' => env_file('the-deployed-version')},
		message => 'the deployed content', push => 1);
	init_branch($h, 'qa');
	my $deployed = deliver($h, 'qa', control => $first);
	my %c = (first => $first, deployed => $deployed);
	unless ($opts{never_deployed}) {
		# Entombed, as deployed_manifest is, unless a row gives the deploy's
		# manifest and its kind itself.
		certify($h, 'qa', commit => $deployed, control_commit => $first,
			manifest_type => $opts{manifest_type} // 'entombed',
			artifacts => $opts{artifacts} // {'qa.yml' => deployed_manifest('the-deployed-version', $SECRET)});
	}
	$c{second} = commit_on_control($h, files => {'qa.yml' => env_file('the-coming-version')},
		message => 'the coming content', push => 1);
	deliver($h, 'qa', control => $c{second});
	hand_commit($h, $h->slug('qa'), files => {'qa-notes.txt' => "a hand edit\n"},
		message => 'a hand edit on the branch');
	refresh($h, 'a');

	fixture_bosh($h, hooks => {blueprint => $BLUEPRINT});
	# A deployment never deployed is on no director either.
	bosh_answer($h, manifest => $opts{never_deployed} ? '' : $opts{director_manifest}
		// deployed_manifest('the-deployed-version', $SECRET));
	bosh_answer($h, '/deployment_configs?deployment=qa-bosh' => $opts{never_deployed} ? '[]' :
		'[{"config":{"id":"1","type":"cloud","name":"default"}}]');
	bosh_answer($h, '/configs?latest=true' =>
		'[{"id":"2","type":"cloud","name":"default","content":"azs: [{name: z2}]\n"},'.
		' {"id":"5","type":"runtime","name":"dns","content":"addons: []\n"}]');
	bosh_answer($h, '/configs/1' =>
		'{"id":"1","type":"cloud","name":"default","content":"azs: [{name: z1}]\n"}');

	stand_on($h, $h->control);
	return ($h, \%c);
}

my @WRITES = qw/deploy upload-release upload-stemcell update-config update-cloud-config
	update-runtime-config update-cpi-config delete-config/;

subtest 'T421: what deploying the branch would change, read-only' => sub {
	my ($h, $c) = pending_harness();
	my $before = snapshot_w($h);
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'pending-changes');
	my $all = "$out$err";
	is($exit, 0, 'it succeeds with changes pending') or diag($all);

	# The order D123's note of 2026-10-29 lays out; the four sections were
	# all there was before it.
	# Headings are matched as whole lines, since the summary's own words
	# ("2 BOSH configs") would otherwise be found first.
	my @order = map {index($all, $_)} ('Summary:', "\nFiles changed since", "\nCommits, oldest first\n",
		'What the deploy would change on the director', "\nManifest\n", "\nBOSH configs\n", "\nUploads\n");
	ok(!grep({$_ < 0} @order) && "@order" eq join(' ', sort {$a <=> $b} @order),
		'the sections, in order') or diag($all);

	like($all, qr/propagated.*\Q@{[substr($c->{second}, 0, 8)]}\E/,
		'the delivered commit, labelled propagated with its control commit');
	like($all, qr/manual commit .*\n.*"a hand edit on the branch"/,
		'the hand commit, labelled manual, its subject beneath');
	like($all, qr/qa-notes\.txt/, 'with the files it changes');
	unlike($all, qr/\Q@{[substr($c->{deployed}, 0, 8)]}\E.*the deployed content/,
		'and not the deployed commit');

	like($all, qr/director.*\n(?:.*\n)*?.*the-coming-version/, 'the manifest against the director');
	unlike($all, qr/drift/i, 'no drift where the director and exodus agree');

	like($all, qr/cloud config default.*changed on the director/,
		'a director config newer than the deployment');
	like($all, qr/runtime config dns.*new on the director/, 'and one the deployment never ran with');

	like($all, qr/release harness\/1\.2\.3/, 'the release the director lacks');
	like($all, qr/stemcell ubuntu-jammy\/1\.1/, 'and the stemcell');

	unlike($all, qr/\Q$SECRET\E/, 'a vault value never in clear');
	# Spruce heads each difference with its path on a line of its own;
	# entombing's own progress line names the reference it computed.
	unlike($all, qr/^\s*password\s*$/m, 'and an unchanged one, entombed, shows no difference');

	my %wrote = map {($_->{command} => 1)} grep {my $c = $_->{command}; grep {$_ eq $c} @WRITES} bosh_runs($h);
	is_deeply([sort keys %wrote], [], 'no bosh command that writes');
	assert_w_restored($before, 'the working state as it was');
};

subtest 'T421: a changed vault value shows as its entombed reference changing' => sub {
	my ($h) = pending_harness();
	my $rotated = 'rotated-and-never-in-clear';
	$h->_write_record('secret/harness/pending', password => $rotated);
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes');
	my $all = "$out$err";
	is($exit, 0, 'it succeeds, with no CredHub to write to') or diag($all);
	like($all, qr/\Q@{[entombed_ref($SECRET)]}\E/, "the deployed value's reference");
	like($all, qr/\Q@{[entombed_ref($rotated)]}\E/, 'and the one the deploy would send');
	unlike($all, qr/\Q$SECRET\E|\Q$rotated\E/, 'neither value in clear');
};

subtest 'T421: a director that differs from exodus is drift' => sub {
	my ($h) = pending_harness(director_manifest =>
		deployed_manifest('a-version-deployed-by-hand', $SECRET));
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes');
	is($exit, 0, 'it succeeds') or diag("$out$err");
	like("$out$err", qr/drift/i, 'the difference is reported as drift');
	unlike("$out$err", qr/\Q$SECRET\E/, 'still never in clear');
};

# Proves T447: under redaction a config diff shows the paths it changes and
# never their values, since the director returns a config as uploaded; with
# --no-redact both values show.  The director's config moved since the
# deployment last ran, a password in clear changing with it.
subtest 'T447: a config diff is masked under redaction' => sub {
	my ($h) = pending_harness();
	bosh_answer($h, '/configs?latest=true' =>
		'[{"id":"2","type":"cloud","name":"default","content":"azs: [{name: z1}]\nvm_types: [{name: small, cloud_properties: {password: the-new-config-secret}}]\n"}]');
	bosh_answer($h, '/configs/1' =>
		'{"id":"1","type":"cloud","name":"default","content":"azs: [{name: z1}]\nvm_types: [{name: small, cloud_properties: {password: the-old-config-secret}}]\n"}');

	my ($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes');
	my $all = "$out$err";
	is($exit, 0, 'it succeeds') or diag($all);
	like($all, qr/cloud config default changed on the director/, 'the moved config is listed');
	like($all, qr/password/, 'with the path that changed');
	like($all, qr/<redacted: changed>/, 'its new value masked');
	unlike($all, qr/the-old-config-secret|the-new-config-secret/, 'and neither value in clear');

	($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes', '--no-redact');
	$all = "$out$err";
	is($exit, 0, 'the unredacted run succeeds') or diag($all);
	like($all, qr/the-old-config-secret/, '--no-redact shows the old value');
	like($all, qr/the-new-config-secret/, 'and the new');
};

# A deploy whose manifest was not entombed sent its vault values in clear,
# and the director and the record hold them so.  The report knew which of a
# deployed manifest's values came from the vault only by where the branch's
# manifest kept its own, so one whose place had changed was shown, and here,
# where the branch now entombs it, the deployed password was shown beside the
# reference that replaces it.  The deploy now keeps a redacted copy, by which
# the deployed side is masked; a record with none has every value that
# changes masked, and the report says why.
subtest 'a deployed manifest that was not entombed shows none of its vault values' => sub {
	# It also held a vault value the branch's manifest no longer has, so
	# nothing in the branch's redacted copy marks its place.
	my $retired = 'retired-and-never-in-clear';
	(my $clear = deployed_manifest('the-deployed-version', $SECRET))
		=~ s/password: "[^"]*"/password: "$SECRET"\nretired_token: "$retired"/;
	(my $redacted = $clear) =~ s/\Q$SECRET\E|\Q$retired\E/REDACTED/g;
	my $diff_shows = sub {
		my ($all) = @_;
		unlike($all, qr/\Q$SECRET\E/, 'the deployed password is not shown');
		unlike($all, qr/\Q$retired\E/, 'nor the vault value the branch no longer has');
		like($all, qr/retired_token/, 'which is said to be going');
		like($all, qr/the-coming-version/, 'while a change that is not from the vault is shown');
	};

	my ($h) = pending_harness(manifest_type => 'unredacted', director_manifest => $clear,
		artifacts => {'qa.yml' => $clear, 'qa-unpruned.yml' => $clear, 'qa-redacted.yml' => $redacted});
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes');
	my $all = "$out$err";
	is($exit, 0, 'with the redacted copy the deploy kept, it succeeds') or diag($all);
	$diff_shows->($all);
	like($all, qr/\Q@{[entombed_ref($SECRET)]}\E/, 'and the reference the branch sends in its place is');
	unlike($all, qr/every value that changes is masked/, 'nothing more is masked than the vault values');

	($h) = pending_harness(manifest_type => 'unredacted', director_manifest => $clear,
		artifacts => {'qa.yml' => $clear, 'qa-unpruned.yml' => $clear});
	($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes');
	$all = "$out$err";
	is($exit, 0, 'with a record that kept no redacted copy, it succeeds') or diag($all);
	unlike($all, qr/\Q$SECRET\E|\Q$retired\E/, 'no deployed vault value is shown');
	like($all, qr/every value that changes is masked: the \w+ manifest's deploy kept no redacted copy/,
		'every changed value is masked, and the report says why');
};

subtest 'T421: an environment never deployed says so' => sub {
	my ($h) = pending_harness(never_deployed => 1);
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes');
	is($exit, 0, 'it succeeds') or diag("$out$err");
	my $all = "$out$err";
	like($all, qr/never been deployed/, 'it says so');
	like($all, qr/manual commit .*\n.*"a hand edit on the branch"/, 'and lists the branch');
	# The seed is the range's base since D123's note of 2026-10-29, which
	# withdrew its label: never listed, and named by the stat's heading.
	like($all, qr/Files changed since the branch was cut/, "the apply's seed commit as the base");
	unlike($all, qr/Initialize \S+ branch \[ci skip\]/, 'and never listed');
	like($all, qr/first deploy.*\n(?:.*\n)*?.*the-coming-version/,
		'the whole manifest, as additions against nothing deployed');
	like($all, qr/\Q@{[entombed_ref($SECRET)]}\E/, 'its vault value as the reference the deploy would send');
	unlike($all, qr/since the last deploy:/, 'and no director config said to have moved since a deploy there was none of');
	unlike($all, qr/\Q$SECRET\E/, 'never in clear');
};

done_testing;
