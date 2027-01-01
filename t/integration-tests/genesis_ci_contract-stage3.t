#!/usr/bin/env perl
# The pipeline `genesis pipeline-apply --dry-run` prints holds the deploy
# locks.  They are the legacy pipeline's two locks applied to the new
# structure: each environment is asked, from control, its deployment name, its
# director, and whether it is create-env.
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

sub lock_steps {
	my ($steps, $op) = @_;
	return map {"$_->{put}:$_->{params}{key}"}
		grep {($_->{params}{lock_op} // '') eq $op} grep {$_->{put}} @$steps;
}

subtest 'Stage 3 rows for an environment its own director deploys' => sub {
	my $h = contract_harness(genesis => {bosh_env => 'mgmt'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	my $own = pipeline_resource($p, "$DN-lock") || {};
	my $dir = pipeline_resource($p, 'mgmt-bosh-lock') || {};
	is($own->{type}, 'locker', 'a locker resource for its own pool');
	is($own->{source}{lock_name}, $DN, 'on the pool <dn>');
	is($dir->{source}{lock_name}, 'mgmt-bosh', "and one on its director's pool");
	ok(!exists $dir->{source}{bosh_lock} && !exists $own->{source}{bosh_lock}, 'never bosh_lock');
	is($own->{source}{skip_ssl_validation}, 1, 'skip_ssl_validation true by default, as v2 had it');
	is($dir->{source}{skip_ssl_validation}, 1, "on the director's pool too");
	is(scalar(grep {($_->{type} // '') eq 'locker'} @{$p->{resources} || []}), 2,
		'one resource per pool, and no other');

	my $jb   = pipeline_job($p, "deploy-$ENV_NAME") || {};
	my $plan = $jb->{plan}[0] || {};
	my @do   = plan_steps($plan->{do} || []);
	is_deeply([lock_steps(\@do, 'lock')],
		['mgmt-bosh-lock:dont-upgrade-bosh-on-me', "$DN-lock:i-need-to-deploy-myself"],
		"the director's lock, then its own");
	ok(@do >= 2 && !grep({$_->{get}} @do[0, 1]), 'both before any get');
	is_deeply([lock_steps([plan_steps($plan->{ensure} || {})], 'unlock')],
		["$DN-lock:i-need-to-deploy-myself", 'mgmt-bosh-lock:dont-upgrade-bosh-on-me'],
		'released in reverse in its ensure');
	is_deeply([map {$_->{params}{locked_by}} grep {$_->{put}} @do], [$DN, $DN], 'locked by <dn>');
	is_deeply($jb->{serial_groups}, [$DN], 'serial_groups [<dn>]');
};

# The default is v2's, since the kit gives the locker a certificate for a
# name no pipeline reaches it by.  The key stays, for a site that can verify.
subtest 'the locker verifies only where the repository says to' => sub {
	my $h = contract_harness(genesis => {bosh_env => 'mgmt'},
		config => {'pipeline.locker.skip_ssl_validation' => 'false',
		           'pipeline.locker.ca_cert'             => 'the-locker-ca'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'set false, the dry apply prints a pipeline') or return diag($why);
	my @lockers = grep {($_->{type} // '') eq 'locker'} @{$p->{resources} || []};
	is(scalar(@lockers), 2, 'both pools');
	is_deeply([map {$_->{source}{skip_ssl_validation} ? 1 : 0} @lockers], [0, 0],
		'set false, each locker resource verifies');
	is_deeply([map {$_->{source}{ca_cert}} @lockers], ['the-locker-ca', 'the-locker-ca'],
		'against the CA it was given');

	$h = contract_harness(genesis => {bosh_env => 'mgmt'},
		config => {'pipeline.locker.skip_ssl_validation' => 'true'});
	($p, $why) = dry_pipeline($h);
	ok($p, 'set true, the dry apply prints a pipeline') or return diag($why);
	is_deeply([map {$_->{source}{skip_ssl_validation} ? 1 : 0}
			grep {($_->{type} // '') eq 'locker'} @{$p->{resources} || []}], [1, 1],
		'set true, each skips verification, as with nothing said');
};

subtest 'a create-env environment takes no director lock' => sub {
	my $h = contract_harness(genesis => {use_create_env => 'true'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	is_deeply([sort map {$_->{name}} grep {($_->{type} // '') eq 'locker'} @{$p->{resources} || []}],
		["$DN-lock"], 'its own pool alone');
	my @do = plan_steps((pipeline_job($p, "deploy-$ENV_NAME") || {})->{plan}[0]{do} || []);
	is_deeply([lock_steps(\@do, 'lock')], ["$DN-lock:i-need-to-deploy-myself"], 'and only its own lock');
};

# Create-env is the kit's answer.  A proto director that never says
# use_create_env is create-env all the same, so it takes no director lock,
# and in particular not its own pool under a second key.
subtest 'a director its kit makes create-env holds its own pool alone' => sub {
	my $h = contract_harness(type => 'bosh', envs => ['mgmt'], kit => 't/src/kit-uce-allow',
		env_files => {mgmt => "---\nkit:\n  name: dev\n  version: latest\n  features: [proto]\n"
			. "genesis:\n  env: mgmt\n"});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	is_deeply([sort map {$_->{name}} grep {($_->{type} // '') eq 'locker'} @{$p->{resources} || []}],
		['mgmt-bosh-lock'], 'its own pool');
	is_deeply([lock_steps([plan_steps((pipeline_job($p, 'deploy-mgmt') || {})->{plan}[0]{do} || [])], 'lock')],
		['mgmt-bosh-lock:i-need-to-deploy-myself'], 'held once, as its own, and never as its director');
};

subtest 'a root whose kit cannot be loaded is refused at compile' => sub {
	my $h = contract_harness(kit => undef);
	my ($out, $err, $exit) = run_genesis($h, {dir => $Harness::Contract::ROOT},
		'pipeline-apply', '--dry-run', '--skip-vault');
	isnt($exit, 0, 'the dry apply refuses');
	like(unfolded($err), qr/\bdev\b.*\blatest\b|kit/i, 'naming the kit') or diag($err);
};

subtest "a director's pool is its own deploy's and its children's director lock" => sub {
	my $h = contract_harness(type => 'bosh', envs => ['mgmt', 'lab'], env_genesis => {
		mgmt => {use_create_env => 'true'},
		lab  => {bosh_env => 'mgmt'},
	});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);

	is_deeply([sort map {$_->{name}} grep {($_->{type} // '') eq 'locker'} @{$p->{resources} || []}],
		['lab-bosh-lock', 'mgmt-bosh-lock'], 'one resource per pool, mgmt-bosh shared');
	my $locks = sub {
		my ($env) = @_;
		lock_steps([plan_steps((pipeline_job($p, "deploy-$env") || {})->{plan}[0]{do} || [])], 'lock');
	};
	is_deeply([$locks->('mgmt')], ['mgmt-bosh-lock:i-need-to-deploy-myself'],
		"the director's deploy holds its own pool, being create-env");
	is_deeply([$locks->('lab')],
		['mgmt-bosh-lock:dont-upgrade-bosh-on-me', 'lab-bosh-lock:i-need-to-deploy-myself'],
		"and lab holds that pool as its director's, then its own");
};

done_testing;
