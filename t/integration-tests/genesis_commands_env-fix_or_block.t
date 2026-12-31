#!/usr/bin/env perl
# Proves T450, T451 and T452's command half (D129): a pipeline deploy fixes
# what Genesis can fix and refuses what only an operator can supply, and the
# preview says which first.  The kit declares one secret Genesis generates
# and one an operator provides, and the manifest uses both.
#
# What the rows catch: a deploy that skips a missing user-provided secret off
# a terminal, writes the generated ones, and fails at the render; a preview
# that fails to render rather than naming what is missing; a preview that
# reports a block and exits 0, which lets the notify job pass and the deploy
# be offered; and a failed preview that leaves the notify job's Slack message
# with nothing to say.
#
# T574 (D237): a secret is known when the kit declares it, key by key.  A
# reference to anything else is an unknown path, or an invalid path where a
# known secret has the path and does not write the key; missing, it blocks
# the preview and stops the deploy under its own name, not as a user-provided
# secret, and held by the vault it is the operator's own and stops nothing.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;
use File::Temp ();

use Genesis;
use Genesis::Exit;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

my $KIT = <<'YAML';
credentials:
  base:
    harness/generated:
      password: random 16
provided:
  base:
    harness/provided:
      keys:
        token:
          prompt: The harness token
YAML

sub blueprint {
	my (@extra) = @_;
	return
		qq{cat > manifest.yml <<'MANIFEST'\n}.
		qq{---\n}.
		qq{name: qa-bosh\n}.
		qq{generated: (( vault "secret/qa/bosh/harness/generated:password" ))\n}.
		qq{provided: (( vault "secret/qa/bosh/harness/provided:token" ))\n}.
		# No kit defines this one; only the manifest names it.
		qq{manual: (( vault "secret/qa/bosh/harness/manual:value" ))\n}.
		join('', map {"$_\n"} @extra).
		qq{releases:\n- name: harness\n  version: 1.2.3\n  url: https://releases.example/harness-1.2.3.tgz\n}.
		qq{stemcells:\n- alias: default\n  os: ubuntu-jammy\n  version: "1.1"\n}.
		qq{MANIFEST\n}.
		qq{echo manifest.yml\n};
}
my $BLUEPRINT = blueprint();

# Kit secrets that are not one vault key each: a certificate, an ssh or rsa
# key, and dhparams are a path whose keys Genesis writes together, and a
# formatted password keeps its formatted value under a key of its own, which
# is its key with the format after it unless the kit names one with `at`.
# The manifest reads each by a key, which is never what the kit names.
my $PATH_KIT = <<'YAML';
certificates:
  base:
    harness/tls:
      ca:
        valid_for: 1h
      server:
        valid_for: 1h
        names: [server.harness]
credentials:
  base:
    harness/generated:
      password: random 16
    harness/ssh: ssh 1024
    harness/rsa: rsa 1024
    harness/dh: dhparams 1024
    harness/hashed:
      password: random 16 fmt crypt-sha512
    harness/encoded:
      password: random 16 fmt base64 at wrapped
provided:
  base:
    harness/provided:
      keys:
        token:
          prompt: The harness token
YAML
# What the manifest reads of each, by a key the secret writes.  A CA's
# revocation list is one only a CA writes, and the server certificate is a
# leaf the CA signs.
my %PATH_READS = (
	tls       => 'tls/ca:certificate',
	tls_crl   => 'tls/ca:crl',
	server    => 'tls/server:key',
	ssh       => 'ssh:public',
	rsa       => 'rsa:private',
	dh        => 'dh:dhparam-pem',
	hashed    => 'hashed:password-crypt-sha512',
	encoded   => 'encoded:wrapped',
);
my @PATH_READS = map {$PATH_READS{$_}} sort keys %PATH_READS;
my $PATH_BLUEPRINT = blueprint(
	map {qq{$_: (( vault "secret/qa/bosh/harness/$PATH_READS{$_}" ))}} sort keys %PATH_READS
);

# A vaultified environment's manifest defines its own secrets as BOSH
# variables and reads them by the keys BOSH names, which Genesis turns into
# vault references to the keys it writes: a certificate's private_key is its
# key, and a password is read by its name alone.
my $VAULTIFIED_BLUEPRINT =
	qq{cat > manifest.yml <<'MANIFEST'\n}.
	qq{---\n}.
	qq{name: qa-bosh\n}.
	qq{provided: (( vault "secret/qa/bosh/harness/provided:token" ))\n}.
	qq{ca: ((harness_ca.certificate))\n}.
	qq{leaf: ((harness_leaf.private_key))\n}.
	qq{pw: ((harness_pw))\n}.
	qq{variables:\n}.
	qq{- name: harness_ca\n  type: certificate\n  options: {is_ca: true, common_name: harness}\n}.
	qq{- name: harness_leaf\n  type: certificate\n}.
	qq{  options: {ca: harness_ca, common_name: leaf.harness, alternative_names: [leaf.harness]}\n}.
	qq{- name: harness_pw\n  type: password\n}.
	qq{releases:\n- name: harness\n  version: 1.2.3\n  url: https://releases.example/harness-1.2.3.tgz\n}.
	qq{stemcells:\n- alias: default\n  os: ubuntu-jammy\n  version: "1.1"\n}.
	qq{MANIFEST\n}.
	qq{echo manifest.yml\n};

# qa delivered once and never deployed, with whichever secrets the row sets.
sub repository {
	my (%set) = @_;
	my $h = make_harness(envs => ['qa'], type => 'bosh');
	# The harness has no CredHub for a deploy to entomb into, so a row that
	# deploys turns entombing off.
	my $c = commit_on_control($h, files => {'qa.yml' => <<"YAML"}, message => 'qa', push => 1);
---
kit:
  name:     dev
  version:  latest
  features: []
genesis:
  env:      qa
@{[$set{no_entomb} ? "  entomb:   false\n" : '']}@{[$set{vaultify} ? "  vaultify: true\n" : '']}
YAML
	init_branch($h, 'qa');
	deliver($h, 'qa', control => $c);
	refresh($h, 'a');
	# The harness vault outlives each repository, so what a row does not set
	# is cleared of what an earlier row set.
	run({env => {SAFE_TARGET => $h->{vault_target}}}, 'safe', 'rm', '-f', "secret/qa/bosh/harness/$_")
		for qw/generated provided manual tls\/ca tls\/server ssh rsa dh hashed encoded/;
	# The manifest-only secret is set unless a row is about its absence.
	$h->_write_record('secret/qa/bosh/harness/manual', value => 'set-by-hand')
		unless $set{no_manual};
	$h->_write_record('secret/qa/bosh/harness/generated', password => 'already-generated')
		if $set{generated};
	$h->_write_record('secret/qa/bosh/harness/provided', token => 'already-provided')
		if $set{provided};

	fixture_bosh($h, hooks => {blueprint => $set{blueprint} // $BLUEPRINT}, metadata => $set{kit} // $KIT);
	bosh_answer($h, manifest => '');
	bosh_answer($h, '/deployment_configs?deployment=qa-bosh' => '[]');
	bosh_answer($h, '/configs?latest=true' => '[]');
	# The director holds the release and stemcell, so -F has no stemcell to
	# fix and the rows are about secrets alone.
	bosh_answer($h, releases =>
		'{"Tables":[{"Rows":[{"name":"harness","version":"1.2.3*"}]}]}');
	bosh_answer($h, stemcells =>
		'{"Tables":[{"Rows":[{"name":"bosh-harness","os":"ubuntu-jammy","version":"1.1*","cpi":""}]}]}');
	stand_on($h, $h->control);
	return $h;
}

sub vault_has {
	my ($h, $path) = @_;
	my ($out, $rc) = run({env => {SAFE_TARGET => $h->{vault_target}}}, 'safe', 'exists', $path);
	return $rc == 0;
}

# The rendered manifest's value for a top-level key, with its colors off.
sub rendered {
	my ($all, $key) = @_;
	(my $plain = $all) =~ s/\e\[[0-9;]*m//g;
	return $plain =~ /^\s*\Q$key\E:\s+"?([^"\n]*)"?\s*$/m ? $1 : undef;
}

sub preview {
	my ($h, @flags) = @_;
	my ($out, $err, $exit) = run_genesis($h, 'qa', 'pending-changes', @flags);
	return ("$out$err", $exit);
}

subtest 'T451: a secret the deploy would generate' => sub {
	my $h = repository(provided => 1);
	my ($all, $exit) = preview($h);
	is($exit, 0, 'the preview succeeds') or diag($all);
	like($all, qr/\nSecrets\n(?:.*\n)*?.*would generate.*harness\/generated:password/,
		'its Secrets section names the secret the deploy would generate') or diag($all);
	like($all, qr/Summary:.*\n(?:.*\n)*?.*generates 1 missing secret/,
		'the summary counts it') or diag($all);
	like($all, qr/<generated on deploy>/, 'the manifest renders with a placeholder in its place')
		or diag($all);
	ok(!vault_has($h, 'secret/qa/bosh/harness/generated:password'), 'and nothing was written');
};

subtest 'T451: a user-provided secret blocks the deploy' => sub {
	my $h = repository();
	my $tmp = File::Temp->newdir();
	my ($all, $exit) = preview($h, '--summary-file', "$tmp/summary.txt");
	is($exit, Genesis::Exit::CONFIG, 'the preview exits CONFIG') or diag($all);
	like($all, qr/\nSecrets\n(?:.*\n)*?.*must be provided.*harness\/provided:token.*The harness token/,
		'naming the user-provided secret and its prompt') or diag($all);
	like($all, qr/Deploying it is blocked: 1 user-provided secret must be set first/,
		'the verdict is blocked') or diag($all);
	like($all, qr/══ Deploying qa is blocked/, 'and so is the closing frame') or diag($all);
	like(-f "$tmp/summary.txt" ? helper::get_file("$tmp/summary.txt") : '', qr/blocked: 1 user-provided secret must be set first/,
		'the summary file says so');
	ok(!vault_has($h, 'secret/qa/bosh/harness/generated:password'), 'and nothing was written');
};

subtest 'T451: nothing missing' => sub {
	my $h = repository(generated => 1, provided => 1);
	my ($all, $exit) = preview($h);
	is($exit, 0, 'the preview succeeds') or diag($all);
	like($all, qr/\nSecrets\n\s+none\n/, 'its Secrets section says none') or diag($all);
};

subtest 'T450: -F refuses a missing user-provided secret before writing' => sub {
	my $h = repository();
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'deploy', '-F', '-y');
	my $all = "$out$err";
	is($exit, Genesis::Exit::CONFIG, 'the deploy exits CONFIG') or diag($all);
	like($all, qr/harness\/provided:token/, 'naming the user-provided secret') or diag($all);
	like($all, qr/The harness token/, 'its prompt');
	like($all, qr/add-secrets/, 'and how to set it');
	ok(!vault_has($h, 'secret/qa/bosh/harness/generated:password'),
		'the generated secret was not written');
	is(scalar(bosh_runs($h, command => 'deploy')), 0, 'and BOSH was never asked to deploy');
};

subtest 'T450: -F generates what Genesis can' => sub {
	my $h = repository(provided => 1, no_entomb => 1);
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'deploy', '-F', '-y');
	my $all = "$out$err";
	ok(vault_has($h, 'secret/qa/bosh/harness/generated:password'), 'the missing secret is generated')
		or diag($all);
	is(scalar(bosh_runs($h, command => 'deploy')), 1, 'and the deploy reaches BOSH') or diag($all);
};

# A vault path the manifest references that no known secret has is an unknown
# path (D237), whether or not the environment is vaultified.  It is not a
# user-provided secret: no kit declares it, so nothing can prompt for it.
subtest 'T574: an unknown path blocks the deploy' => sub {
	my $h = repository(generated => 1, provided => 1, no_manual => 1);
	my $tmp = File::Temp->newdir();
	my ($all, $exit) = preview($h, '--summary-file', "$tmp/summary.txt");
	is($exit, Genesis::Exit::CONFIG, 'the preview exits CONFIG') or diag($all);
	like($all, qr/\nSecrets\n(?:.*\n)*?.*unknown path.*harness\/manual:value.*no known secret has this path/,
		'naming it as an unknown path') or diag($all);
	unlike($all, qr/must be provided|user-provided/, 'and not as a user-provided secret') or diag($all);
	like($all, qr/Deploying it is blocked: 1 secret path the manifest references is unknown or invalid/,
		'the verdict is blocked') or diag($all);
	like(-f "$tmp/summary.txt" ? helper::get_file("$tmp/summary.txt") : '',
		qr/blocked: 1 secret path the manifest references is unknown or invalid/, 'the summary file says so');
	is(rendered($all, 'manual'), '<unknown path>', 'and the manifest renders it as one');
};

subtest 'T574: -F refuses an unknown path' => sub {
	my $h = repository(provided => 1, no_manual => 1);
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'deploy', '-F', '-y');
	my $all = "$out$err";
	is($exit, Genesis::Exit::CONFIG, 'the deploy exits CONFIG') or diag($all);
	like($all, qr/harness\/manual:value.*unknown path/, 'naming it as an unknown path') or diag($all);
	unlike($all, qr/user-provided/, 'not as a user-provided secret') or diag($all);
	unlike($all, qr/add-secrets/, 'and without sending the operator to add-secrets') or diag($all);
	ok(!vault_has($h, 'secret/qa/bosh/harness/generated:password'), 'the generated secret was not written');
};

# The kit defines a certificate, an ssh or rsa key, or dhparams by its path,
# and a formatted password's formatted value by a key the kit never names,
# yet the manifest reads each by a key.  None is the manifest's alone, so a
# fresh environment has them generated, not refused as only an operator's to
# set.
subtest 'T451: secrets a kit defines by path are generated, not provided' => sub {
	my $h = repository(provided => 1, kit => $PATH_KIT, blueprint => $PATH_BLUEPRINT);
	my ($all, $exit) = preview($h);
	is($exit, 0, 'the preview succeeds') or diag($all);
	unlike($all, qr/must be provided.*harness\/\Q$_\E/, "not counting $_ as the operator's") or diag($all)
		for @PATH_READS;
	like($all, qr/\nSecrets\n(?:.*\n)*?.*would generate.*harness\/\Q$_\E(?![\w\/:-])/, "it would generate $_")
		or diag($all)
		for qw{tls/ca tls/server ssh rsa dh hashed:password encoded:password};
	is(rendered($all, $_), '<generated on deploy>', "the manifest renders $_ as one the deploy generates")
		for sort keys %PATH_READS;
};

subtest 'T450: -F generates secrets a kit defines by path' => sub {
	my $h = repository(provided => 1, no_entomb => 1, kit => $PATH_KIT, blueprint => $PATH_BLUEPRINT);
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'deploy', '-F', '-y');
	my $all = "$out$err";
	unlike($all, qr/Refusing to deploy/, 'the deploy does not refuse') or diag($all);
	ok(vault_has($h, "secret/qa/bosh/harness/$_"), "it generates $_") or diag($all)
		for @PATH_READS;
	is(scalar(bosh_runs($h, command => 'deploy')), 1, 'and the deploy reaches BOSH') or diag($all);
};

# A certificate, key pair, or dhparams owns only the keys its type writes, so
# a key the manifest reads under its path that it never writes, such as a
# misspelling or a revocation list under a certificate that is not a CA, has
# nothing to generate it.  It is an invalid path (D237), and is refused before
# any secret is written rather than failing at the render after they all are.
my $UNWRITTEN_BLUEPRINT = blueprint(
	q{tls: (( vault "secret/qa/bosh/harness/tls/ca:certficate" ))},
	q{crl: (( vault "secret/qa/bosh/harness/tls/server:crl" ))},
);

subtest 'T574: an invalid path blocks the deploy' => sub {
	my $h = repository(provided => 1, kit => $PATH_KIT, blueprint => $UNWRITTEN_BLUEPRINT);
	my ($all, $exit) = preview($h);
	is($exit, Genesis::Exit::CONFIG, 'the preview exits CONFIG') or diag($all);
	like($all, qr/\nSecrets\n(?:.*\n)*?.*invalid path.*harness\/\Q$_\E.*writes no such key/,
		"naming $_ as a key the kit secret does not write") or diag($all)
		for qw{tls/ca:certficate tls/server:crl};
	unlike($all, qr/must be provided|user-provided/, 'and neither as a user-provided secret') or diag($all);
	like($all, qr/Deploying it is blocked: 2 secret paths the manifest references are unknown or invalid/,
		'the verdict is blocked') or diag($all);
};

subtest 'T574: -F refuses an invalid path' => sub {
	my $h = repository(provided => 1, kit => $PATH_KIT, blueprint => $UNWRITTEN_BLUEPRINT);
	my ($out, $err, $exit) = run_genesis($h, {restore => 0}, 'qa', 'deploy', '-F', '-y');
	my $all = "$out$err";
	is($exit, Genesis::Exit::CONFIG, 'the deploy exits CONFIG') or diag($all);
	like($all, qr/harness\/\Q$_\E.*invalid path/, "naming $_ as an invalid path") or diag($all)
		for qw{tls/ca:certficate tls/server:crl};
	unlike($all, qr/user-provided|add-secrets/, 'not as user-provided, and with no add-secrets advice')
		or diag($all);
	ok(!vault_has($h, "secret/qa/bosh/harness/$_"), "$_ was not written")
		for qw{tls/ca:certificate generated:password};
	is(scalar(bosh_runs($h, command => 'deploy')), 0, 'and BOSH was never asked to deploy');
};

# The same holds where the manifest defines the secrets as BOSH variables.
subtest 'T451: a vaultified manifest\'s own secrets are generated, not provided' => sub {
	my $h = repository(provided => 1, vaultify => 1, blueprint => $VAULTIFIED_BLUEPRINT);
	my ($all, $exit) = preview($h);
	is($exit, 0, 'the preview succeeds') or diag($all);
	unlike($all, qr/must be provided/, 'counting none of them as the operator\'s') or diag($all);
	like($all, qr/\nSecrets\n(?:.*\n)*?.*would generate.*\b\Q$_\E(?![\w\/:-])/, "it would generate $_")
		or diag($all)
		for qw{harness_ca harness_leaf harness_pw:password};
	is(rendered($all, $_), '<generated on deploy>', "the manifest renders $_ as one the deploy generates")
		for qw{ca leaf pw};
};

# A password is known by its own key alone.  Another key the manifest reads
# at its path is one the kit secret there does not write: an invalid path.
my $BESIDE_BLUEPRINT = blueprint(q{beside: (( vault "secret/qa/bosh/harness/generated:beside" ))});
subtest 'T574: another key beside a kit password is an invalid path' => sub {
	my $h = repository(generated => 1, provided => 1, blueprint => $BESIDE_BLUEPRINT);
	my ($all, $exit) = preview($h);
	is($exit, Genesis::Exit::CONFIG, 'the preview exits CONFIG') or diag($all);
	like($all, qr/\nSecrets\n(?:.*\n)*?.*invalid path.*harness\/generated:beside.*writes no such key/,
		'naming it as a key the kit secret does not write') or diag($all);
};

# What the vault holds is the operator's own, put there for a need the kit
# does not have, so neither an unknown path nor an invalid one stops anything.
subtest 'T574: an unknown and an invalid path the vault holds block nothing' => sub {
	my $h = repository(provided => 1, blueprint => $BESIDE_BLUEPRINT);
	$h->_write_record('secret/qa/bosh/harness/generated', password => 'already-generated', beside => 'set-by-hand');
	my ($all, $exit) = preview($h);
	is($exit, 0, 'the preview succeeds') or diag($all);
	like($all, qr/\nSecrets\n\s+none\n/, 'its Secrets section says none') or diag($all);
	unlike($all, qr/unknown path|invalid path/, 'naming neither') or diag($all);
};

# A reference written with a doubled slash names the same secret.
subtest 'T574: a known secret written with a doubled slash is still known' => sub {
	my $h = repository(provided => 1, kit => $PATH_KIT, blueprint => blueprint(
		q{tls: (( vault "secret/qa/bosh//harness/tls/ca:certificate" ))},
		q{again: (( vault "secret/qa/bosh/harness//generated:password" ))},
	));
	my ($all, $exit) = preview($h);
	is($exit, 0, 'the preview succeeds') or diag($all);
	unlike($all, qr/unknown path|invalid path|must be provided/, 'counting neither as unknown') or diag($all);
	is(rendered($all, $_), '<generated on deploy>', "the manifest renders $_ as one the deploy generates")
		for qw{tls again};
};

subtest 'T452: a failed preview still writes why' => sub {
	my $h = repository(generated => 1, provided => 1);
	fixture_bosh($h, hooks => {blueprint => "echo 'the blueprint cannot be read' >&2\nexit 1\n"},
		metadata => $KIT);
	my $tmp = File::Temp->newdir();
	my ($all, $exit) = preview($h, '--summary-file', "$tmp/summary.txt");
	isnt($exit, 0, 'the preview fails') or diag($all);
	my $text = -f "$tmp/summary.txt" ? helper::get_file("$tmp/summary.txt") : '';
	like($text, qr/^The changes could not be determined: /, 'the summary file says it could not determine them')
		or diag($all);
	unlike($text, qr/\e\[|#[A-Za-z]\{/, 'plain');
};

done_testing;
