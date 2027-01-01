#!/usr/bin/env perl
# The pipeline `genesis pipeline-apply --dry-run` prints
# holds the plumbing contract's Stage 4 Pull rows, each deployment's events on
# the shuttle named for what wrote them, _deployed, which its deploy
# writes and the propagate job triggers on, and _redeployed, which only its
# redeploy writes and propagate never reads.  Each row names the contract row
# it asserts.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;
use Harness::Contract;

use Test::More;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

my $ENV_NAME = $Harness::Contract::ENV_NAME;
my $DN       = "$ENV_NAME-$Harness::Contract::TYPE";
my $RAN      = "${DN}_deployed";
my $REDONE   = "${DN}_redeployed";

sub ran_puts {
	my ($node, $ran) = @_;
	return grep {($_->{put} // '') eq ($ran // $RAN)} plan_steps($node || {});
}
sub ran_puts_of {
	my ($p, $env, $ran) = @_;
	return ran_puts(((pipeline_job($p, "deploy-$env") || {})->{plan}[0] || {})->{on_success}, $ran);
}

subtest 'Stage 4 rows over the default shuttle' => sub {
	my $h = contract_harness();
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	my $ran = pipeline_resource($p, $RAN) || {};
	is($ran->{type}, 'shuttle', 'a shuttle resource <dn>_deployed');
	is($ran->{source}{path}, "$DN/deployed", 'on the path <dn>/deployed');
	is($ran->{source}{seed_version}, 1, 'with seed_version');
	my $redone = pipeline_resource($p, $REDONE) || {};
	is($redone->{source}{path}, "$DN/redeployed", 'and <dn>_redeployed on <dn>/redeployed');
	is_deeply({%{$redone->{source} || {}}, path => undef}, {%{$ran->{source} || {}}, path => undef},
		'on the same source');
	ok(!grep({$_->{name} =~ /_ran$|^run_|^deploy_/} @{$p->{resources} || []}),
		'no _ran, run_ or deploy_ resource');
	is($ran->{source}{bucket}, 'pipes', "in the configured bucket");
	ok(!grep({exists $ran->{source}{$_}} qw/backend prefix json_key image image_tag auth/),
		'and none of the keys the resource ignores');
	ok(!$ran->{source}{tls_skip_verify}, 'and verifies TLS by default');

	my ($type) = grep {$_->{name} eq 'shuttle'} @{$p->{resource_types} || []};
	is_deeply($type && $type->{source}, {repository => 'klaue/shuttle-resource', tag => 'latest'},
		'the shuttle type on the default image');

	is_deeply([map {$_->{get}} grep {($_->{get} // '') =~ /_(?:re)?deployed$/} plan_steps(pipeline_job($p, 'propagate'))],
		[$RAN], "propagate gets qa's _deployed, a tail's included");

	my $plan = (pipeline_job($p, "deploy-$ENV_NAME") || {})->{plan}[0] || {};
	my @put = ran_puts($plan->{on_success});
	is(scalar(@put), 1, 'the deploy puts its _deployed on success');
	ok(!grep({($_->{put} // '') eq $REDONE} plan_steps($plan)), 'and never _redeployed');
	ok(@put && !exists $put[0]{params}, 'with no params');
	my $gp = @put ? $put[0]{get_params} || {} : {};
	ok($gp->{skip} && keys(%$gp) == 1, 'and get_params skip');
	is(scalar(map {ran_puts($plan->{$_})} qw/on_failure on_abort on_error ensure do/), 0,
		'and on no other outcome');
};

subtest 'propagate triggers on every deployment\'s _deployed' => sub {
	my $h = contract_harness(envs => [$ENV_NAME, 'prod'], chained => 1);
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	my $tail = "prod-$Harness::Contract::TYPE\_deployed";
	my %get = map {($_->{get} => $_)} grep {$_->{get}} plan_steps(pipeline_job($p, 'propagate'));
	is($get{$RAN} && $get{$RAN}{trigger}, 1, "qa's, which prod follows");
	# A tail's own deploy releases its own gate or hold, so its event
	# wakes propagation too.
	is($get{$tail} && $get{$tail}{trigger}, 1, "and prod's, the tail");
	ok(!$get{$tail}{passed}, 'with no passed, as c14 keeps for propagate');
	ok(!grep({/_redeployed$/} keys %get), 'and never a _redeployed, a redeploy delivering nothing');
	ok(pipeline_resource($p, $tail), "whose _deployed is still emitted (a8)");

	# A deploy reads its predecessor's event for the layout alone.
	my @prod = grep {($_->{get} // '') =~ /_(?:re)?deployed$/} plan_steps(pipeline_job($p, 'deploy-prod'));
	is_deeply([map {$_->{get}} @prod], [$RAN], "deploy-prod gets qa's _deployed");
	ok(@prod && !$prod[0]{trigger}, 'without triggering on it');
	is_deeply(@prod ? $prod[0]{passed} : undef, ["deploy-$ENV_NAME"],
		"passed through qa's deploy, which is what draws the line to it");
	ok($get{$RAN} && !exists $get{$RAN}{passed},
		'and propagate, which triggers on it, waits on no deploy');
	ok(!grep({($_->{get} // '') =~ /_(?:re)?deployed$/} plan_steps(pipeline_job($p, "deploy-$ENV_NAME"))),
		'and qa, which follows nothing, gets no event');
	is(scalar(ran_puts_of($p, 'prod', $tail)), 1, 'and put on its success (d2)');
};

subtest 'the configured shuttle source' => sub {
	my $h = contract_harness(config => {
		'pipeline.shuttle.region'   => 'us-west-2',
		'pipeline.shuttle.endpoint' => 'https://minio.example.com',
		'pipeline.shuttle.auth'     => 'secret/ci/shuttle',
		'pipeline.shuttle.image'    => 'example/shuttle',
		'pipeline.shuttle.image_tag' => 'v2',
		'pipeline.shuttle.tls_skip_verify' => 'true',
	});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	my $src = (pipeline_resource($p, $RAN) || {})->{source} || {};
	is_deeply([@$src{qw/region endpoint/}], ['us-west-2', 'https://minio.example.com'],
		'the region and endpoint as written');
	is($src->{access_key_id}, '((secret/ci/shuttle.access_key_id))', 'the key id as a reference');
	is($src->{secret_access_key}, '((secret/ci/shuttle.secret_access_key))', 'and the secret');
	ok($src->{tls_skip_verify}, 'tls_skip_verify as configured, for a store whose certificate cannot be verified');

	my ($type) = grep {$_->{name} eq 'shuttle'} @{$p->{resource_types} || []};
	is_deeply($type && $type->{source}, {repository => 'example/shuttle', tag => 'v2'},
		'the configured image');
};

# The credential is a path, or each key where it is held, so one
# stored under other names is used as it stands.
subtest 'the shuttle credential with each key where it is held' => sub {
	my $h = contract_harness(config => {
		'pipeline.shuttle.auth.access_key_id'     => 'management-bucket:aws_access_key_id',
		'pipeline.shuttle.auth.secret_access_key' => 'management-bucket:aws_secret_access_key',
	});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	my $src = (pipeline_resource($p, $RAN) || {})->{source} || {};
	is($src->{access_key_id}, '((management-bucket.aws_access_key_id))', 'the key id from the key it names');
	is($src->{secret_access_key}, '((management-bucket.aws_secret_access_key))', 'and the secret from its own');
	ok(!exists $src->{auth}, 'and no auth key reaches the resource');
};

done_testing;
