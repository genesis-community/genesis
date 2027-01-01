#!perl
use strict;
use warnings;
use utf8;

# The child has no terminal, so nothing stops a deploy to ask a
# propagation question and the publish never shows its confirmation.
# This is the half a whole run can show; the terminal half is in
# t/unit-tests/genesis_commands_env-child_stdin.t.
#
# The fixture stands a director, a bosh, and a kit up before the branches
# are cut.  A harness that stands none of them up deploys nothing, and a
# deploy that never succeeds hands off to no child at all, so every row
# below would read a silence it had built itself.  Every environment is
# delivered at the seeded tip as well, because the kit is a kind of the
# propagation set and a branch left at its init commit gives the walk a
# commit whose tree names a kit nothing carries.  The commit the child
# carries downstream is laid afterwards and delivered to qa alone, which is
# the cascade in miniature.
#
# Neither row asserts that the operator's branch was put back, and both run
# from control on purpose.  The hand-off we inherit checks control out after
# the session has already restored the operator, so a row that started there
# is standing where that checkout leaves it and cannot tell the two apart.
# The rows that do read a restoration start somewhere else, and they are in
# t/integration-tests/genesis_commands_env-post_deploy_child.t.

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;
use Test::More;

plan tests => 2;

subtest 'the child asks nothing and finishes' => sub {
	plan tests => 6;

	my $h = make_harness(envs => ['qa', 'prod'], provider => 'manual');
	fixture_vault($h);
	# The kit is committed on control rather than left untracked, so the
	# commits the walk routes carry the kit each environment file names.
	fixture_bosh($h, commit => 1, catch_up => 0);
	write_env_file($h, 'prod', genesis => {pipeline => {prior_env => 'qa'}});
	push_from($h, 'a', $h->control);
	my $seeded = $h->git('a')->sha('HEAD');
	fixture_applied($h, control => $seeded);
	fixture_pipeline_record($h, 'qa', dependencies => [], discovery => 'complete');
	fixture_pipeline_record($h, 'prod', dependencies => ['qa'], discovery => 'complete');
	init_branch($h, $_) for qw/qa prod/;
	deliver($h, $_, control => $seeded) for qw/qa prod/;
	# The dependencies each environment last read, so the deploy does not
	# open on a stale-pipeline warning about a shape nothing changed.
	certify($h, 'qa', control_commit => $seeded, dependencies_read => []);
	certify($h, 'prod', control_commit => $seeded, dependencies_read => ['qa']);

	# One control commit both environments are due, delivered to qa alone,
	# so the deploy under test certifies it and the child has exactly one
	# commit to carry to prod.
	due_on_control($h);

	child_recorder($h);
	stand_on($h, $h->control);
	# The row on the redirect below reads descriptor zero, so this process
	# must not already be reading the null device itself.  The wrapper the
	# suite runs under opens its own standard input there.  A spawn that
	# stopped redirecting would then hand the child that same null device by
	# accident, and the row would pass on it.  A pipe with nothing in it
	# reaches the deploy as the empty input /dev/null would have been, and
	# under -y nothing asks for any answer.
	set_stdin('');
	# No restoration row here, because this row starts on control and the
	# header says why that makes one prove nothing.
	my ($out, $err, $exit) = run_genesis($h, {restore => 0},
		'qa', 'deploy', '-y');
	reset_stdin;
	is($exit, 0, 'the deploy command succeeded');

	my ($child) = child_runs($h);
	ok(!$child->{stdin_is_tty}, 'the child had no terminal on standard input');
	# The row that reads the redirect rather than the absence of a terminal.
	# No command this suite spawns has a terminal whichever way it was
	# started, so the row above would stay green if the spawn handed its own
	# standard input down; this one would not.
	ok($child->{stdin_is_null}, 'the child read from /dev/null');
	is($child->{exit}, 0, 'the child proceeded and ran to completion');
	# The product's own wording, from lib/Genesis/CI/Publish.pm.
	unlike($out.$err, qr/Publish these branches\?/,
		'no confirmation was printed while the child ran');
	like($out.$err, qr/\bprod\b.*\bpropagated\b/,
		'the delta the operator would have been shown went to the log');
};

subtest 'the child publishes one branch at a time' => sub {
	plan tests => 8;

	# The fan-out, which is prod and stage both hanging off qa, so the one
	# commit below leaves the child two branches to carry it to.  The
	# harness builds it, since a fixture composed here is a fixture that can
	# fall out of step with the shape every other row of this kind asks for.
	my $h = fanned_harness(envs => ['qa', 'prod', 'stage'],
		provider => 'manual', bosh => {catch_up => 0});
	my $seeded = $h->git('a')->sha($h->control);

	# One control commit all three environments are due, so the deploy
	# leaves the child two branches to carry it to rather than one.
	write_env_file($h, 'qa', params => {n => 2}, commit => 0);
	write_env_file($h, $_, genesis => {pipeline => {prior_env => 'qa'}},
		params => {n => 2}, commit => 0) for qw/prod stage/;
	my $control = commit_on_control($h, push => 1,
		message => 'A change every environment is due',
		files   => {map {("$_.yml" => slurp($h->a . "/$_.yml"))}
			qw/qa prod stage/});
	deliver($h, 'qa', control => $control);
	refresh($h, 'a', $h->control, map {$h->slug($_)} qw/qa prod stage/);

	child_recorder($h);
	stand_on($h, $h->control);
	# No restoration row here, because this row starts on control and the
	# header says why that makes one prove nothing.
	my ($out, $err, $exit) = run_genesis($h, {restore => 0},
		'qa', 'deploy', '-y');
	is($exit, 0, 'the deploy command succeeded');

	# Service::Git::push runs _push_one for each ref it is handed, and the
	# publish prints one line per branch, so two lines is what one branch at
	# a time looks like from outside the process.
	my $report = $out.$err;
	for my $env (qw/prod stage/) {
		my $branch = $h->slug($env);
		like($report, qr/\Q$branch\E: published/,
			"$env was published with a push of its own");
	}
	unlike($report, qr/Publish these branches\?/,
		'and neither push was preceded by a question');

	refresh($h, 'a', $h->slug($_)) for qw/prod stage/;
	for my $env (qw/prod stage/) {
		is(harness_marker($h, 'origin/'.$h->slug($env)), $control,
			"$env carries the marker naming the certified commit");
		assert_snapshot_invariant($h, $env,
			name => "$env mirrors control over its propagation set");
	}
};
