#!/usr/bin/env perl
# The apply computes each environment's dependency
# set from the declared list and the manifest's exodus paths, warns and marks
# discovery incomplete where the blueprint will not render, and writes the
# result beside that environment's own exodus record.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;

use Test::More;

use Genesis;

$ENV{GENESIS_OUTPUT_COLUMNS} = 120;
$ENV{NOCOLOR} = 1;

subtest 'the set is the union of the declared and the discovered' => sub {
	# Three rows, and one more for the run's own restoration assertion, which
	# run_genesis makes unless a row turns it off.
	plan tests => 4;

	# The fixture kit takes bare deployment names and composes
	# secret/exodus/<name>/<this environment's type> for each of them, so the
	# manifest this row renders reads /secret/exodus/dev/bosh and
	# /secret/exodus/ops/bosh and the discovered half is those two slugs.
	# The declared list names this environment's own deployment type as well,
	# which normalises to its own slug and has to come back out again.  The
	# expected union is the same either way, so the row holds the exclusion
	# on the declared side, which nothing else in this file reaches.
	my $h = make_harness(envs => ['qa'], kit => 'exodus-reader');
	write_env_file($h, 'qa',
		genesis  => {reads_exodus       => ['dev', 'ops']},
		pipeline => {track_dependencies => ['vault', 'dev/bosh', 'bosh']},
	);
	push_from($h, 'a', $h->control);
	certify($h, 'dev', commit => 'abc123', type => 'bosh');
	certify($h, 'ops', commit => 'def456', type => 'bosh');

	my (undef, undef, $exit) = run_genesis($h, 'pipeline-apply');
	is($exit, 0, 'the apply exits 0');

	is(secret($h->env_path('qa') . '/pipeline:dependencies'),
		'dev/bosh,ops/bosh,qa/vault',
		'the union counts dev/bosh once and resolves the bare type to this env');
	is(secret($h->env_path('qa') . '/pipeline:discovery'), 'complete',
		'discovery ran, so the record says complete');
};

subtest 'the deployment excludes its own exodus path' => sub {
	# One row, and one more for the run's own restoration assertion.
	plan tests => 2;

	# The environment names itself in the list the kit reads, so its own
	# record is one of the paths the manifest carries and the set has to
	# drop it.
	my $h = make_harness(envs => ['qa'], kit => 'exodus-reader');
	write_env_file($h, 'qa', genesis => {reads_exodus => ['qa', 'dev']});
	push_from($h, 'a', $h->control);
	certify($h, 'dev', commit => 'abc123', type => 'bosh');

	run_genesis($h, 'pipeline-apply');
	is(secret($h->env_path('qa') . '/pipeline:dependencies'), 'dev/bosh',
		'the deployment does not depend on itself');
};

subtest 'an environment that will not render is warned about, not refused' => sub {
	# Five rows, and one more for the run's own restoration assertion.
	plan tests => 6;

	# The kit refuses to render at all for a deployment it was told to
	# require that has no exodus record, and the row seeds none, so the
	# blueprint exits non-zero and the discovered half is unavailable.  The
	# kit takes bare deployment names and composes the path it looks for,
	# so the name the row writes is the name the refusal carries.
	my $h = make_harness(envs => ['qa'], kit => 'exodus-reader');
	write_env_file($h, 'qa',
		genesis  => {requires_exodus    => ['prod']},
		pipeline => {track_dependencies => ['vault']},
	);
	push_from($h, 'a', $h->control);

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-apply');
	my $said = unfolded($out, $err);

	is($exit, 0, 'the apply carries on and needs no escape flag');
	# The two halves of what the operator is told arrive from two places.
	# The hook writes its own refusal to stderr and Genesis passes it
	# through, so that is where the prerequisite is named, and the warning
	# the render failure raises names the environment and what it fell back
	# to.  A row matching one alone would pass on the other.
	like($said, qr{qa requires prod},
		'the run names the prerequisite whose exodus record is absent');
	like($said, qr{Could not render qa, so only its declared dependencies},
		'and the warning says which environment fell back to its declared set');

	is(secret($h->env_path('qa') . '/pipeline:dependencies'), 'qa/vault',
		'the environment takes its declared set alone');
	is(secret($h->env_path('qa') . '/pipeline:discovery'), 'incomplete',
		'its discovery is marked incomplete');
};

subtest 'an environment that will not load keeps its declared set' => sub {
	# Four rows, and one more for the run's own restoration assertion.
	plan tests => 5;

	# The harness names no kit, so the dev kit the environment file points at
	# resolves to nothing and the environment will not load at all.  A load
	# failure costs the manifest and nothing else, which is the same loss the
	# render failure above takes, so the declared half is still read through a
	# bare environment that needs no kit and only the discovered half is gone.
	my $h = make_harness(envs => ['qa']);
	write_env_file($h, 'qa',
		pipeline => {track_dependencies => ['vault', 'lab/bosh']},
	);
	push_from($h, 'a', $h->control);

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-apply');
	my $said = unfolded($out, $err);

	is($exit, 0, 'the apply carries on past an environment it cannot load');
	like($said, qr{Could not load qa, so only its declared dependencies},
		'the warning names the environment and what it fell back to');

	is(secret($h->env_path('qa') . '/pipeline:dependencies'),
		'lab/bosh,qa/vault',
		'the declared half is wired anyway, bare type and pair alike');
	is(secret($h->env_path('qa') . '/pipeline:discovery'), 'incomplete',
		'and only the discovery it actually lost is marked incomplete');
};

subtest 'an operator in the call form refuses the apply before anything is written' => sub {
	# Six rows, and one more for the run's own restoration assertion.
	plan tests => 7;

	# Spruce accepts (( op(args) )) as well as (( op args )), but Genesis
	# supports only the second, and the configuration load refuses the first
	# before any environment is merged.  The broken environment stands between
	# two healthy ones, so the row shows that nothing at all was recorded.
	my $h = make_harness(envs => ['qa', 'rogue', 'zulu']);
	write_env_file($h, 'rogue', genesis => {notes => '(( static_ips(0) ))'});

	my ($out, $err, $exit) = run_genesis($h, 'pipeline-apply');
	my $said = unfolded($out, $err);

	is($exit, Genesis::Exit::CONFIG, 'the apply refuses at configuration load');
	like($said, qr{rogue\.yml line \d+: \(\( static_ips\(0\) \)\)},
		'naming the file, the line, and the operator as written');
	like($said, qr{write \(\( static_ips 0 \)\)}, 'and the form to write instead');

	no_secret($h->env_path($_) . '/pipeline:discovery',
		"$_ carries no record, since nothing was applied")
		for qw/qa rogue zulu/;
};

subtest 'an environment joins the set at the next apply and not before' => sub {
	# Three rows, and one more for each of the two runs' restoration
	# assertions.
	plan tests => 5;

	my $h = make_harness(envs => ['qa'], kit => 'exodus-reader');
	run_genesis($h, 'pipeline-apply');
	have_secret($h->env_path('qa') . '/pipeline:discovery',
		'the environment the apply reached has its subpath');

	# The membership test is the subpath's absence, so an environment added
	# after an apply carries none until an apply reaches it, and the two
	# halves of that statement are the two rows below.
	# Published, because the apply reads control as R holds it.
	write_env_file($h, 'staging');
	push_from($h, 'a', $h->control);
	no_secret($h->env_path('staging') . '/pipeline:discovery',
		'an environment added after the apply has none of its own yet');

	run_genesis($h, 'pipeline-apply');
	have_secret($h->env_path('staging') . '/pipeline:discovery',
		'and the next apply gives it one, which is how it joins the set');
};

done_testing;
