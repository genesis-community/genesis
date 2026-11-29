#!/usr/bin/env perl
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;

use Test::More;
use Test::Deep;
use Test::Exception;

use Genesis;
use_ok 'Genesis::Config';
# Initialize $Genesis::RC for tests that consult global config
provide_rc();

use_ok 'Genesis::Top';
use_ok 'Genesis::Env';
use_ok 'Genesis::Kit';

$ENV{GENESIS_OUTPUT_COLUMNS}=80;

subtest 'basic accessors' => sub {
	plan tests => 9;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('test-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
  features: []

genesis:
  env: test-env
EOF

	my $env = $top->load_env('test-env');

	# Test name accessor
	is($env->name, 'test-env', 'name() returns environment name');

	# Test file accessor
	is($env->file, 'test-env.yml', 'file() returns environment file name');

	# Test top accessor
	isa_ok($env->top, 'Genesis::Top', 'top() returns Genesis::Top object');
	is($env->top, $top, 'top() returns the same Top object used to create env');

	# Test type accessor (delegation to top)
	is($env->type, 'thing', 'type() returns deployment type from Top');

	# Test path accessor (delegation to top)
	is($env->path, $top->path, 'path() with no args returns top path');
	is($env->path('subdir/file.yml'), $top->path('subdir/file.yml'),
		'path() delegates to top->path()');

	# Test kit accessor
	isa_ok($env->kit, 'Genesis::Kit', 'kit() returns Genesis::Kit object');
	is($env->kit->name, 'dev', 'kit has correct name');
};

subtest 'signature generation' => sub {
	plan tests => 4;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('env-a.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: env-a
EOF

	put_file($top->path('env-b.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: env-b
EOF

	my $env_a = $top->load_env('env-a');
	my $env_b = $top->load_env('env-b');

	# Test signature format
	my $sig_a = $env_a->signature;
	like($sig_a, qr/^[a-f0-9]{12}$/, 'signature is 12 hex characters');

	# Test signature uniqueness
	my $sig_b = $env_b->signature;
	isnt($sig_a, $sig_b, 'different environments have different signatures');

	# Test signature stability
	is($env_a->signature, $sig_a, 'signature is stable across multiple calls');

	# Test signature changes with file changes
	my $top2 = make_top(name => 'other-type', no_vault => 1);
	$top2->link_dev_kit('t/src/simple');
	put_file($top2->path('env-a.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: env-a
EOF

	my $env_a2 = $top2->load_env('env-a');
	isnt($env_a->signature, $env_a2->signature,
		'same env name in different types has different signature');
};

subtest 'the signature covers every environment file the merge reads' => sub {
	plan tests => 3;

	# A cached manifest is found by its file name, and the name carries the
	# signature, so the signature has to change whenever the merge would read
	# something different and stay put whenever it would read the same.
	my $site = sub {
		my (%files) = @_;
		my $top = make_top(name => 'thing', no_vault => 1);
		cp_kit('t/src/simple', $top);
		put_file($top->path($_), $files{$_}) for keys %files;
		return $top;
	};
	my %files = (
		'us.yml'      => "---\nparams:\n  region: one\n",
		'us-west.yml' => "---\nkit:\n  name: dev\n  version: latest\n"
		               . "genesis:\n  env: us-west\n",
	);
	my $sig = sub {Genesis::Top->new($_[0]->path, no_vault => 1)
		->load_env('us-west')->signature};

	my $top   = $site->(%files);
	my $first = $sig->($top);
	is($sig->($site->(%files)), $first,
		'the same files in another checkout give the same signature');

	put_file($top->path('us.yml'), "---\nparams:\n  region: two\n");
	isnt($sig->($top), $first,
		'a changed parent file changes it, though the leaf is untouched');

	# Compared in one checkout before and after, so the path the checkout
	# sits at cannot be what tells the two apart.  The kit is signed by the
	# manifest types that merge it, in genesis_env_manifest-signature.t.
	my $leaf_top    = $site->(%files);
	my $leaf_before = $sig->($leaf_top);
	put_file($leaf_top->path('us-west.yml'),
		$files{'us-west.yml'}."params:\n  extra: yes\n");
	isnt($sig->($leaf_top), $leaf_before, 'as a changed leaf always did');
};

subtest 'deployment_name' => sub {
	plan tests => 2;

	my $top = make_top(name => 'bosh', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('prod.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: prod
EOF

	my $env = $top->load_env('prod');
	is($env->deployment_name, 'prod-bosh',
		'deployment_name combines env name and type');

	# Test with hyphenated environment name
	put_file($top->path('us-west-1-prod.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: us-west-1-prod
EOF

	my $env2 = $top->load_env('us-west-1-prod');
	is($env2->deployment_name, 'us-west-1-prod-bosh',
		'deployment_name handles hyphenated env names');
};

subtest 'manifest_store' => sub {
	plan tests => 2;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	# Test default manifest store (from config)
	put_file($top->path('default.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: default
EOF

	my $env = $top->load_env('default');
	# Default is set in config, test that it returns a valid value
	ok(defined($env->manifest_store), 'manifest_store returns a defined value');
	ok($env->manifest_store =~ /^(exodus|hybrid|repository)$/,
		'manifest_store returns valid type');
};

subtest 'is_bosh_director' => sub {
	plan tests => 2;

	# Test with non-director kit
	my $top = make_top(name => 'cf', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('regular.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: regular
EOF

	my $env = $top->load_env('regular');
	ok(!$env->is_bosh_director, 'environment with non-director kit is not a BOSH director');

	# Test with director kit (custom-bosh has is_bosh_director: true in kit.yml)
	my $top2 = make_top(name => 'bosh', no_vault => 1);
	$top2->link_dev_kit('t/src/custom-bosh');

	put_file($top2->path('director.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: director
EOF

	my $director = $top2->load_env('director');
	ok($director->is_bosh_director, 'environment with director kit (is_bosh_director metadata) is a BOSH director');
};

subtest 'use_create_env - basic behavior' => sub {
	plan tests => 7;

	# Basic tests with simple kit (no metadata) to verify accessor works
	my $top = make_top(name => 'bosh', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	# Test 1: Explicit genesis.use_create_env: true
	put_file($top->path('explicit-true.yml'), <<EOF);
---
kit:
  name:     dev
  version:  latest
genesis:
  env:            explicit-true
  use_create_env: true
EOF

	my $env = $top->load_env('explicit-true');
	ok($env->use_create_env, 'environment with genesis.use_create_env: true uses create-env');

	# Test 2: Explicit genesis.use_create_env: false
	put_file($top->path('explicit-false.yml'), <<EOF);
---
kit:
  name:     dev
  version:  latest
genesis:
  env:            explicit-false
  use_create_env: false
  bosh_env:       parent-bosh
EOF

	$env = $top->load_env('explicit-false');
	ok(!$env->use_create_env, 'environment with genesis.use_create_env: false does not use create-env');

	# Test 3: Environment with bosh_env specified (no explicit use_create_env)
	put_file($top->path('with-bosh-env.yml'), <<EOF);
---
kit:
  name:     dev
  version:  latest
genesis:
  env:      with-bosh-env
  bosh_env: parent-bosh
EOF

	$env = $top->load_env('with-bosh-env');
	ok(!$env->use_create_env, 'environment with bosh_env does not use create-env by default');

	# Test 4: Environment with 'proto' feature
	put_file($top->path('proto-feature.yml'), <<EOF);
---
kit:
  name:     dev
  version:  latest
  features:
    - proto
genesis:
  env: proto-feature
EOF

	$env = $top->load_env('proto-feature');
	ok($env->use_create_env, 'environment with proto feature uses create-env');

	# Test 5: BOSH director without bosh_env and without use_create_env
	# Should default to false with simple kit
	put_file($top->path('no-explicit.yml'), <<EOF);
---
kit:
  name:     dev
  version:  latest
genesis:
  env: no-explicit
EOF

	$env = $top->load_env('no-explicit');
	ok(!$env->use_create_env, 'environment without explicit use_create_env or proto defaults to false');

	# Test 6: Boolean-like strings for use_create_env
	put_file($top->path('string-true.yml'), <<EOF);
---
kit:
  name:     dev
  version:  latest
genesis:
  env:            string-true
  use_create_env: 'yes'
EOF

	$env = $top->load_env('string-true');
	ok($env->use_create_env, 'environment with genesis.use_create_env: "yes" uses create-env');

	# Test 7: YAML boolean no (unquoted)
	put_file($top->path('yaml-false.yml'), <<EOF);
---
kit:
  name:     dev
  version:  latest
genesis:
  env:            yaml-false
  use_create_env: no
  bosh_env:       parent-bosh
EOF

	$env = $top->load_env('yaml-false');
	ok(!$env->use_create_env, 'environment with genesis.use_create_env: no (YAML boolean false) does not use create-env');
};

subtest 'accessor error handling' => sub {
	plan tests => 4;

	# Test that accessors fail appropriately with incomplete objects

	# Create incomplete env object (bypassing normal constructors)
	my $incomplete = bless({name => 'test'}, 'Genesis::Env');

	is($incomplete->name, 'test', 'name() works with minimal object');
	is($incomplete->file, undef, 'file() returns undef when not set');

	throws_ok { $incomplete->kit }
		qr/Incompletely initialized environment.*no kit specified/,
		'kit() throws error on incomplete object';

	throws_ok { $incomplete->top }
		qr/Incompletely initialized environment.*no top specified/,
		'top() throws error on incomplete object';
};

subtest 'accessor immutability' => sub {
	plan tests => 3;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('test.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: test
EOF

	my $env = $top->load_env('test');

	# Verify accessors return consistent values
	my $name1 = $env->name;
	my $name2 = $env->name;
	is($name1, $name2, 'name() returns consistent value');

	my $file1 = $env->file;
	my $file2 = $env->file;
	is($file1, $file2, 'file() returns consistent value');

	my $type1 = $env->type;
	my $type2 = $env->type;
	is($type1, $type2, 'type() returns consistent value');
};

subtest 'deployment_change_reason_required_size_policy' => sub {
	plan tests => 3;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('policy-test.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: policy-test
EOF

	my $env = $top->load_env('policy-test');

	# Test default value (no config set)
	is($env->deployment_change_reason_required_size_policy, 0,
		'deployment_change_reason_required_size_policy defaults to 0');

	# Modify top config and test updated value
	$top->config->set('deployment_change_reason_required_size', 50);
	# Clear memoization cache to pick up new config value
	$env->_clear_memo("__$_") for qw(deployment_change_reason_required_size_policy ocfp_config);

	is($env->deployment_change_reason_required_size_policy, 50,
		'deployment_change_reason_required_size_policy reads from top config');

	# Test different value
	$top->config->set('deployment_change_reason_required_size', 100);
	$env->_clear_memo("__$_") for qw(deployment_change_reason_required_size_policy ocfp_config);

	is($env->deployment_change_reason_required_size_policy, 100,
		'policy can be set to custom values via top config');
};

subtest 'user_provided_bosh_creds_policy' => sub {
	plan tests => 5;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('creds-test.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: creds-test
EOF

	my $env = $top->load_env('creds-test');

	# Test default value (no config set)
	is($env->user_provided_bosh_creds_policy, 'ignore',
		'user_provided_bosh_creds_policy defaults to "ignore"');

	# Test 'allow' value
	$top->config->set('user_provided_bosh_creds', 'allow');
	$env->_clear_memo("__$_") for qw(user_provided_bosh_creds_policy ocfp_config);

	is($env->user_provided_bosh_creds_policy, 'allow',
		'user_provided_bosh_creds_policy reads "allow" from top config');

	# Test 'require' value
	$top->config->set('user_provided_bosh_creds', 'require');
	$env->_clear_memo("__$_") for qw(user_provided_bosh_creds_policy ocfp_config);

	is($env->user_provided_bosh_creds_policy, 'require',
		'user_provided_bosh_creds_policy reads "require" from top config');

	# Test invalid value validation
	$top->config->set('user_provided_bosh_creds', 'invalid');
	$env->_clear_memo("__$_") for qw(user_provided_bosh_creds_policy ocfp_config);

	throws_ok {
		$env->user_provided_bosh_creds_policy;
	} qr/Invalid\s+value.*user_provided_bosh_creds.*policy.*invalid.*Valid\s+values.*ignore.*allow.*require/is,
		'user_provided_bosh_creds_policy validates values';

	# Test explicit 'ignore' value
	$top->config->set('user_provided_bosh_creds', 'ignore');
	$env->_clear_memo("__$_") for qw(user_provided_bosh_creds_policy ocfp_config);

	is($env->user_provided_bosh_creds_policy, 'ignore',
		'user_provided_bosh_creds_policy accepts explicit "ignore" from top config');
};

subtest 'user_provided_bosh_creds_policy reads a config whose blobstore has a boolean path_style' => sub {
	plan tests => 7;

	# The ocfp config holds a blobstore whose path_style is stored as a
	# boolean and whose port as a number.  safe exports each as text, which is
	# how the config is read.  Only safe 1.26.0 exported them with their JSON
	# types, in a form Genesis refuses.
	my $base = 'secret/config/ocfp-lab-wayneeseguin/mgmt';
	my %export = (
		plain => qq({"$base/bosh/blobstores/bosh":{"bucket":"bosh","endpoint":"https://s3.lab:9000","host":"s3.lab","path_style":"true","port":"9000","region":"us-east-1"},"$base/policies":{"user_provided_bosh_creds":"allow"}}),
		typed => qq([{"export_version":3,"data":{"$base/bosh/blobstores/bosh":{"first":2,"versions":[{"value":{"bucket":"bosh","endpoint":"https://s3.lab:9000","host":"s3.lab","path_style":true,"port":9000,"region":"us-east-1"}}]},"$base/policies":{"versions":[{"value":{"user_provided_bosh_creds":"allow"}}]}},"requires_versioning":{}}]),
	);

	require Service::Vault;
	my $vault = Service::Vault->new('https://vault.example.com:8200', 'test-vault', 1, '', undef, '/secret/');
	no warnings 'redefine';
	local *Genesis::Env::vault = sub { $vault };
	use warnings 'redefine';

	# A fresh environment for each export, since it remembers its config.
	my $env_reading = sub {
		my ($form) = @_;
		my $top = make_top(name => "thing-$form", no_vault => 1);
		$top->link_dev_kit('t/src/simple');
		put_file($top->path('lab-mgmt.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
  features: [ocfp]
genesis:
  env: lab-mgmt
ocfp:
  bloc: ocfp-lab-wayneeseguin
EOF
		my $dir = workdir("ocfp-config-$form");
		put_file("$dir/export.json", $export{$form});
		my $path = fake_safe_path(join("\n",
			qq{echo "\$*" >> '$dir/calls'},
			qq{[ "\$1" = export ] && [ "\$2" = '$base' ] && exec cat '$dir/export.json'},
			'exit 1',
		));
		return ($top->load_env('lab-mgmt'), $dir, $path);
	};

	{
		my ($env, $dir, $path) = $env_reading->('plain');
		local $ENV{PATH} = $path;
		ok($env->is_ocfp, 'the env is an ocfp env');
		is($env->user_provided_bosh_creds_policy, 'allow', 'the policy beside the blobstore reads as allow');
		is($env->ocfp_config_lookup('bosh.blobstores.bosh.path_style'), 'true',
			'and the boolean path_style comes back as the text safe exports for it');
		is($env->ocfp_config_lookup('bosh.blobstores.bosh.port'), '9000', 'as does the numeric port');
		is(get_file("$dir/calls"), "export $base\n", 'after the one config export, and nothing else');
	}

	{
		my ($env, $dir, $path) = $env_reading->('typed');
		local $ENV{PATH} = $path;
		throws_ok { $env->user_provided_bosh_creds_policy }
			qr{Cannot\s+use\s+the\s+safe\s+export\s+of\s+\Q$base\E.*safe\s+1\.26\.0.*safe\s+1\.26\.1\s+or\s+later}s,
			'the export safe 1.26.0 writes for it is refused, naming the config path, that safe, and the remedy';
		is(get_file("$dir/calls"), "export $base\n", 'and the blobstore is not read again another way');
	}
};

subtest 'minimum_genesis_version' => sub {
	plan tests => 9;

	# Test 1: No minimum specified (default)
	my $top1 = make_top(name => 'thing', minimum_version => undef, no_vault => 1);
	$top1->link_dev_kit('t/src/simple');

	put_file($top1->path('no-min.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: no-min
EOF

	my $env = $top1->load_env('no-min');
	is($env->minimum_genesis_version, '0.0.0',
		'minimum_genesis_version returns 0.0.0 when no minimum specified');

	# Test 2: Minimum from repository config only
	my $top2 = make_top(name => 'repo-min', minimum_version => '2.8.0', no_vault => 1);
	$top2->link_dev_kit('t/src/simple');

	put_file($top2->path('no-env-min.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: no-env-min
EOF

	$env = $top2->load_env('no-env-min');
	is($env->minimum_genesis_version, '2.8.0',
		'minimum_genesis_version reads from repository config');

	# Test 3: Minimum from environment file only (genesis.min_version)
	my $top3 = make_top(name => 'env-min', minimum_version => undef, no_vault => 1);
	$top3->link_dev_kit('t/src/simple');

	put_file($top3->path('env-min.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: env-min
  min_version: 2.9.0
EOF

	$env = $top3->load_env('env-min');
	is($env->minimum_genesis_version, '2.9.0',
		'minimum_genesis_version reads from genesis.min_version in env file');

	# Test 4: Minimum from environment file (genesis.minimum_version - alternate key)
	my $top4 = make_top(name => 'env-min-alt', minimum_version => undef, no_vault => 1);
	$top4->link_dev_kit('t/src/simple');

	put_file($top4->path('env-min-alt.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: env-min-alt
  minimum_version: 3.0.0
EOF

	$env = $top4->load_env('env-min-alt');
	is($env->minimum_genesis_version, '3.0.0',
		'minimum_genesis_version reads from genesis.minimum_version in env file');

	# Test 5: Both specified - environment takes precedence
	my $top5 = make_top(name => 'both-min', minimum_version => '2.8.0', no_vault => 1);
	$top5->link_dev_kit('t/src/simple');

	put_file($top5->path('both-min.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: both-min
  min_version: 3.0.0
EOF

	$env = $top5->load_env('both-min');
	is($env->minimum_genesis_version, '3.0.0',
		'environment minimum takes precedence over repository minimum');

	# Test 6: Version with 'v' prefix is stripped
	my $top6 = make_top(name => 'v-prefix', minimum_version => undef, no_vault => 1);
	$top6->link_dev_kit('t/src/simple');

	put_file($top6->path('v-prefix.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: v-prefix
  min_version: v2.7.5
EOF

	$env = $top6->load_env('v-prefix');
	is($env->minimum_genesis_version, '2.7.5',
		'minimum_genesis_version strips leading v from version string');

	# Test 7: Repository version with 'v' prefix is stripped
	my $top7 = make_top(name => 'repo-v', minimum_version => 'v2.6.0', no_vault => 1);
	$top7->link_dev_kit('t/src/simple');

	put_file($top7->path('repo-v-test.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: repo-v-test
EOF

	$env = $top7->load_env('repo-v-test');
	is($env->minimum_genesis_version, '2.6.0',
		'minimum_genesis_version strips leading v from repository config');

	# Test 8: Memoization works
	my $version1 = $env->minimum_genesis_version;
	my $version2 = $env->minimum_genesis_version;
	is($version1, $version2,
		'minimum_genesis_version returns consistent memoized value');

	# Test 9: Empty string treated as no minimum
	my $top8 = make_top(name => 'empty-min', minimum_version => undef, no_vault => 1);
	$top8->link_dev_kit('t/src/simple');

	put_file($top8->path('empty-min.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: empty-min
  min_version: ''
EOF

	$env = $top8->load_env('empty-min');
	is($env->minimum_genesis_version, '0.0.0',
		'minimum_genesis_version treats empty string as no minimum');
};

subtest 'feature_compatibility' => sub {
	plan tests => 4;

	my $top = make_top(name => 'feat-compat', minimum_version => undef, no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	# Test 1: Environment version meets requirement
	put_file($top->path('meets-req.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: meets-req
  min_version: 2.8.0
EOF

	my $env = $top->load_env('meets-req');
	ok($env->feature_compatibility('2.7.0'),
		'feature_compatibility returns true when env minimum exceeds requirement');

	# Test 2: Environment version exactly meets requirement
	ok($env->feature_compatibility('2.8.0'),
		'feature_compatibility returns true when env minimum equals requirement');

	# Test 3: Environment version doesn't meet requirement
	ok(!$env->feature_compatibility('2.9.0'),
		'feature_compatibility returns false when env minimum is less than requirement');

	# Test 4: No minimum specified (0.0.0 allows any 0.0.0 feature)
	my $top2 = make_top(name => 'no-min-feat', minimum_version => undef, no_vault => 1);
	$top2->link_dev_kit('t/src/simple');

	put_file($top2->path('no-min-feat.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: no-min-feat
EOF

	$env = $top2->load_env('no-min-feat');
	ok($env->feature_compatibility('0.0.0'),
		'feature_compatibility returns true with no minimum specified (0.0.0)');
};

subtest 'validate_genesis_version_requirements' => sub {
	plan tests => 14;

	# Test 1: Development version (skip checks)
	local $Genesis::VERSION = '(development)';
	my $top1 = make_top(name => 'dev-mode', minimum_version => undef, no_vault => 1);
	$top1->link_dev_kit('t/src/simple');

	put_file($top1->path('dev-mode.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: dev-mode
  min_version: 999.0.0
EOF

	my $env = $top1->load_env('dev-mode');
	my $result = $env->validate_genesis_version_requirements();

	is(scalar(@{$result->{errors}}), 0,
		'development mode has no errors despite high minimum');
	is(scalar(@{$result->{warnings}}), 1,
		'development mode generates warning');
	like($result->{warnings}[0], qr/development mode/i,
		'warning mentions development mode');

	# Test 2: Running version meets minimum
	local $Genesis::VERSION = '2.8.5';
	my $top2 = make_top(name => 'meets-min', minimum_version => undef, no_vault => 1);
	$top2->link_dev_kit('t/src/simple');

	put_file($top2->path('meets-min.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: meets-min
  min_version: 2.8.0
EOF

	$env = $top2->load_env('meets-min');
	$result = $env->validate_genesis_version_requirements();

	is(scalar(@{$result->{errors}}), 0,
		'no errors when running version meets minimum');
	is($result->{effective_minimum}, '2.8.0',
		'effective_minimum is correctly set');
	is($result->{source}, 'environment',
		'source correctly identifies environment as the floor');

	# Test 3: Running version doesn't meet minimum
	# Load with compatible version first, then test with lower version
	my $top3 = make_top(name => 'below-min', minimum_version => undef, no_vault => 1);
	$top3->link_dev_kit('t/src/simple');

	put_file($top3->path('below-min.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: below-min
  min_version: 2.8.0
EOF

	local $Genesis::VERSION = '2.8.5';  # Load with compatible version
	$env = $top3->load_env('below-min');

	local $Genesis::VERSION = '2.7.0';  # Test with incompatible version
	$result = $env->validate_genesis_version_requirements();

	is(scalar(@{$result->{errors}}), 1,
		'error generated when running version below minimum');
	like($result->{errors}[0], qr/does not meet.*minimum required version/i,
		'error message describes version requirement failure');

	# Test 4: Environment requires newer than repository (warning)
	local $Genesis::VERSION = '3.0.0';
	my $top4 = make_top(name => 'env-newer', minimum_version => '2.7.0', no_vault => 1);
	$top4->link_dev_kit('t/src/simple');

	put_file($top4->path('env-newer.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: env-newer
  min_version: 2.9.0
EOF

	$env = $top4->load_env('env-newer');
	$result = $env->validate_genesis_version_requirements();

	# Env-vs-repo mismatch is informational only (debug, not warning) --
	# the running-version check below is the real safety net.
	is(scalar(@{$result->{warnings}}), 0,
		'no warning when env minimum newer than repo minimum (debug only)');
	is($result->{effective_minimum}, '2.9.0',
		'effective_minimum picks the greater of env (2.9.0) and repo (2.7.0)');
	is($result->{source}, 'environment',
		'source identifies environment as the floor when env > repo');

	# Test 5: Environment allows older than repository requires (error)
	# Load without conflict first, then set repo minimum to trigger error
	my $top5 = make_top(name => 'env-older', minimum_version => undef, no_vault => 1);
	$top5->link_dev_kit('t/src/simple');

	put_file($top5->path('env-older.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: env-older
  min_version: 2.6.0
EOF

	$env = $top5->load_env('env-older');

	# Set repo minimum higher than env's.  Running version satisfies both,
	# so the mismatch is informational only (debug) and the validator
	# returns no errors or warnings.
	$top5->config->set('minimum_version', '2.7.0');
	$result = $env->validate_genesis_version_requirements();

	is(scalar(@{$result->{errors}}), 0,
		'no error when env minimum older than repo minimum but running version satisfies both');
	is($result->{effective_minimum}, '2.7.0',
		'effective_minimum picks the greater of env (2.6.0) and repo (2.7.0)');
	is($result->{source}, 'repository',
		'source identifies repository as the floor when repo > env');
};

subtest 'path' => sub {
	plan tests => 3;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('path-test.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: path-test
EOF

	my $env = $top->load_env('path-test');

	# Test delegation to top->path()
	is($env->path(), $top->path(),
		'path() with no arguments returns top path');

	is($env->path('test-file.yml'), $top->path('test-file.yml'),
		'path() with filename argument delegates to top->path()');

	is($env->path('dir', 'subdir', 'file.txt'), $top->path('dir', 'subdir', 'file.txt'),
		'path() with multiple arguments delegates to top->path()');
};

subtest 'workpath' => sub {
	plan tests => 5;

	my $top = make_top(name => 'thing', no_vault => 1);
	$top->link_dev_kit('t/src/simple');

	put_file($top->path('workpath-test.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: workpath-test
EOF

	my $env = $top->load_env('workpath-test');

	# Test workpath() returns a path
	my $work1 = $env->workpath();
	ok(defined($work1), 'workpath() returns a defined value');
	ok(length($work1) > 0, 'workpath() returns a non-empty string');

	# Test workpath() with arguments
	my $work2 = $env->workpath('subdir');
	ok(defined($work2), 'workpath() with argument returns a defined value');
	like($work2, qr/subdir$/, 'workpath() with argument appends to base path');

	# Test workpath() is memoized
	my $work3 = $env->workpath();
	is($work1, $work3, 'workpath() returns consistent memoized base path');

	# NOTE: Testing automatic cleanup on script exit would require process-level
	# testing and belongs in integration or E2E tests
};

subtest 'relate - environment file relationships' => sub {
	plan tests => 8;

	# Test relate() logic using blessed objects (no file I/O needed)
	my $a = bless({ name => "us-west-1-preprod-a" }, 'Genesis::Env');
	my $b = bless({ name => "us-west-1-prod"      }, 'Genesis::Env');

	cmp_deeply([$a->relate($b)], [qw[
			./us.yml
			./us-west.yml
			./us-west-1.yml
			./us-west-1-preprod.yml
			./us-west-1-preprod-a.yml
		]], "(us-west-1-preprod-a)->relate(us-west-1-prod) returns correct hierarchy");

	cmp_deeply([$a->relate($b, ".cache")], [qw[
			.cache/us.yml
			.cache/us-west.yml
			.cache/us-west-1.yml
			./us-west-1-preprod.yml
			./us-west-1-preprod-a.yml
		]], "relate() handles cache prefix for common files");

	cmp_deeply([$a->relate($b, ".cache", "TOP/LEVEL")], [qw[
			.cache/us.yml
			.cache/us-west.yml
			.cache/us-west-1.yml
			TOP/LEVEL/us-west-1-preprod.yml
			TOP/LEVEL/us-west-1-preprod-a.yml
		]], "relate() handles both cache and top prefixes");

	cmp_deeply([$a->relate("us-east-sandbox", ".cache", "TOP/LEVEL")], [qw[
			.cache/us.yml
			TOP/LEVEL/us-west.yml
			TOP/LEVEL/us-west-1.yml
			TOP/LEVEL/us-west-1-preprod.yml
			TOP/LEVEL/us-west-1-preprod-a.yml
		]], "relate() accepts environment name string instead of object");

	cmp_deeply([$a->relate($a, ".cache", "TOP/LEVEL")], [qw[
			.cache/us.yml
			.cache/us-west.yml
			.cache/us-west-1.yml
			.cache/us-west-1-preprod.yml
			.cache/us-west-1-preprod-a.yml
		]], "relate() to self returns all files as common");

	cmp_deeply([$a->relate(undef, ".cache", "TOP/LEVEL")], [qw[
			TOP/LEVEL/us.yml
			TOP/LEVEL/us-west.yml
			TOP/LEVEL/us-west-1.yml
			TOP/LEVEL/us-west-1-preprod.yml
			TOP/LEVEL/us-west-1-preprod-a.yml
		]], "relate() to undef treats all files as unique");

	cmp_deeply(scalar $a->relate($b, ".cache", "TOP/LEVEL"), {
			common => [qw[
				.cache/us.yml
				.cache/us-west.yml
				.cache/us-west-1.yml
			]],
			unique => [qw[
				TOP/LEVEL/us-west-1-preprod.yml
				TOP/LEVEL/us-west-1-preprod-a.yml
			]],
		}, "relate() in scalar context returns hashref with common/unique");

	# Test potential_environment_files() integration with PREVIOUS_ENV cache
	{
		local $ENV{PREVIOUS_ENV} = 'us-west-1-sandbox';
		cmp_deeply([$a->potential_environment_files()], [qw[
				.genesis/cached/us-west-1-sandbox/us.yml
				.genesis/cached/us-west-1-sandbox/us-west.yml
				.genesis/cached/us-west-1-sandbox/us-west-1.yml
				./us-west-1-preprod.yml
				./us-west-1-preprod-a.yml
			]], "potential_environment_files() with PREVIOUS_ENV uses Genesis cache");
	}
};

subtest 'manifest_store - manifest storage strategy with version compatibility' => sub {
	plan tests => 9;

	# Test 1: Default value with modern Genesis version (>= 3.1.0)
	my $top1 = make_top(name => 'modern', manifest_store => undef, minimum_version => undef, creator_version => '3.1.0', no_vault => 1);
	$top1->link_dev_kit('t/src/simple');

	put_file($top1->path('modern-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: modern-env
  min_version: 3.1.0
EOF

	my $env = $top1->load_env('modern-env');
	is($env->manifest_store, 'exodus',
		'manifest_store defaults to "exodus" for Genesis 3.1.0+');

	# Test 2: Config value 'exodus' with modern Genesis version
	my $top2 = make_top(name => 'modern2', manifest_store => 'exodus', minimum_version => undef, creator_version => '3.1.0', no_vault => 1);
	$top2->link_dev_kit('t/src/simple');

	put_file($top2->path('exodus-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: exodus-env
  min_version: 3.1.0
EOF

	$env = $top2->load_env('exodus-env');
	is($env->manifest_store, 'exodus',
		'manifest_store reads "exodus" from top config for Genesis 3.1.0+');

	# Test 3: Config value 'repository' with modern Genesis version
	my $top3 = make_top(name => 'modern3', manifest_store => 'repository', minimum_version => undef, creator_version => '3.1.0', no_vault => 1);
	$top3->link_dev_kit('t/src/simple');

	put_file($top3->path('repo-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: repo-env
  min_version: 3.1.0
EOF

	$env = $top3->load_env('repo-env');
	is($env->manifest_store, 'repository',
		'manifest_store reads "repository" from top config for Genesis 3.1.0+');

	# Test 4: Legacy Genesis version (< 3.1.0) always returns 'repository'
	my $top4 = make_top(name => 'legacy', manifest_store => undef, minimum_version => undef, creator_version => '3.0.0', no_vault => 1);
	$top4->link_dev_kit('t/src/simple');

	put_file($top4->path('legacy-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: legacy-env
  min_version: 3.0.0
EOF

	$env = $top4->load_env('legacy-env');
	is($env->manifest_store, 'repository',
		'manifest_store returns "repository" for Genesis < 3.1.0');

	# Test 5: Legacy version ignores config setting
	my $top5 = make_top(name => 'legacy2', manifest_store => 'exodus', minimum_version => undef, creator_version => '3.0.0', no_vault => 1);
	$top5->link_dev_kit('t/src/simple');

	put_file($top5->path('legacy-exodus.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: legacy-exodus
  min_version: 3.0.0
EOF

	$env = $top5->load_env('legacy-exodus');
	is($env->manifest_store, 'repository',
		'manifest_store returns "repository" for Genesis < 3.1.0 even when config is "exodus"');

	# Test 6: No minimum version specified (defaults to 0.0.0, legacy behavior)
	my $top6 = make_top(name => 'no-min', manifest_store => undef, minimum_version => undef, creator_version => '3.0.0', no_vault => 1);
	$top6->link_dev_kit('t/src/simple');

	put_file($top6->path('no-min-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: no-min-env
EOF

	$env = $top6->load_env('no-min-env');
	is($env->manifest_store, 'repository',
		'manifest_store returns "repository" when no minimum version specified');

	# Test 7: Config setting honored when repo minimum_version >= 3.1.0
	my $top7 = make_top(name => 'repo-min', minimum_version => '3.1.0', manifest_store => undef, creator_version => '3.1.0', no_vault => 1);
	$top7->link_dev_kit('t/src/simple');

	put_file($top7->path('repo-min-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: repo-min-env
EOF

	$env = $top7->load_env('repo-min-env');
	is($env->manifest_store, 'exodus',
		'manifest_store defaults to "exodus" when repo minimum_version >= 3.1.0');

	# Test 8: Config changes are reflected immediately
	my $top8 = make_top(name => 'memo-test', minimum_version => '3.1.0', manifest_store => 'exodus', creator_version => '3.1.0', no_vault => 1);
	$top8->link_dev_kit('t/src/simple');

	put_file($top8->path('memo-env.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: memo-env
EOF

	$env = $top8->load_env('memo-env');
	my $result1 = $env->manifest_store;
	is($result1, 'exodus', 'manifest_store reads initial config value');

	# Change config value after loading - should reflect the new value
	$top8->config->set('manifest_store', 'repository');
	my $result2 = $env->manifest_store;

	is($result2, 'repository',
		'manifest_store() reflects config changes (not memoized)');
};

subtest '_remove_repository_manifest_copies - only a store somebody chose' => sub {
	plan tests => 6;

	# The five files a deploy leaves under .genesis/manifests, laid down so
	# the removal has something to find.
	my @suffixes = ('.yml', '.vars', '-state.yml', '-state.json', '-store.yml');
	my $lay_down = sub {
		my ($top, $name) = @_;
		mkdir_or_fail($top->path('.genesis/manifests'));
		put_file($top->path(".genesis/manifests/$name$_"), "placeholder\n")
			for @suffixes;
		return map {$top->path(".genesis/manifests/$name$_")} @suffixes;
	};
	# env_min is the minimum version the environment file declares, and
	# leaving it undefined writes an environment file that declares none.
	my $build = sub {
		my ($name, %opts) = @_;
		my $env_min = exists $opts{env_min} ? delete $opts{env_min} : '3.1.0';
		my $top = make_top(name => $name, minimum_version => '3.1.0',
			creator_version => '3.1.0', no_vault => 1, %opts);
		$top->link_dev_kit('t/src/simple');
		my $declares = defined($env_min) ? "\n  min_version: $env_min" : '';
		put_file($top->path("$name-env.yml"), <<EOF);
---
kit:
  name:    dev
  version: latest
genesis:
  env: $name-env$declares
EOF
		return ($top, $top->load_env("$name-env"));
	};

	# A repository written before the key existed, or upgraded from a
	# version 1 configuration, carries no manifest_store at all.  It reads
	# exodus from the schema default, and its kept copies stay put, because
	# nobody chose that store.
	my ($keyless_top, $keyless) = $build->('keyless', manifest_store => undef);
	my @kept = $lay_down->($keyless_top, 'keyless-env');
	is($keyless->_remove_repository_manifest_copies, 0,
		'a repository with no manifest_store key removes nothing');
	is(scalar(grep {-f $_} @kept), 5,
		'and every copy it was keeping is still there');

	# The same store, written down, is somebody's choice, and the copies go.
	my ($chosen_top, $chosen) = $build->('chosen', manifest_store => 'exodus');
	my @doomed = $lay_down->($chosen_top, 'chosen-env');
	is($chosen->_remove_repository_manifest_copies, 5,
		'an explicit exodus removes all five copies');
	is(scalar(grep {-f $_} @doomed), 0,
		'and none of them survives');

	# An environment below the 3.1.0 floor is served out of the repository
	# whatever the key says, because an older Genesis cannot write the
	# exodus deployment record.  Declaring no minimum version puts an
	# environment there, since the effective floor resolves to 0.0.0.  The
	# copies are the only manifest such an environment has, and terminate
	# and the create-env delete path both come back for them, so a deploy
	# must leave them alone.
	my ($below_top, $below) = $build->('below',
		manifest_store => 'exodus', minimum_version => undef, env_min => undef);
	is($below->manifest_store, 'repository',
		'an environment declaring no minimum version is served from the repository');
	my @needed = $lay_down->($below_top, 'below-env');
	$below->_remove_repository_manifest_copies;
	is(scalar(grep {-f $_} @needed), 5,
		'and a deploy leaves every copy it still needs in place');
};

# ---------------------------------------------------------------------------
# exodus_lookup against a safe that cannot finish the read
# ---------------------------------------------------------------------------

# A stand-in for the safe binary, so exodus_lookup runs its real vault calls,
# has() included, against a child process that answers as safe would.
my $FAKE_SAFE = 0;
sub fake_safe_path {
	my ($body) = @_;
	my $dir = workdir('fake-safe-'.++$FAKE_SAFE);
	put_file("$dir/safe", "#!/bin/bash\n$body\n");
	chmod(0755, "$dir/safe");
	return "$dir:$ENV{PATH}";
}

sub exodus_env {
	my $top = make_top(name => 'bosh', no_vault => 1);
	$top->link_dev_kit('t/src/simple');
	put_file($top->path('lab-mgmt.yml'), <<EOF);
---
kit:
  name:    dev
  version: latest
  features: []

genesis:
  env: lab-mgmt
EOF
	return $top->load_env('lab-mgmt');
}

subtest 'exodus_lookup bails when the exodus secret cannot be read' => sub {
	plan tests => 6;
	my $env = exodus_env();
	require Service::Vault;
	my $vault = Service::Vault->new('https://vault.example.com:8200', 'test-vault', 1, '', undef, '/secret/');
	no warnings 'redefine';
	local *Genesis::Env::vault = sub { $vault };
	use warnings 'redefine';
	my $root = ($env->exodus_mount.$env->exodus_slug) =~ s{^/}{}r;

	{
		local $ENV{PATH} = fake_safe_path(q{printf 'Error making API request.\n\nCode: 403. Errors:\n\n* 1 error occurred:\n\t* permission denied\n' >&2; exit 1});
		throws_ok { $env->exodus_lookup('dated', 'never') }
			qr{Could\s+not\s+get\s+\S+\s+exodus\s+data\s+from\s+the\s+Vault:.*Could\s+not\s+read\s+/?\Q$root\E\s+from\s+vault.*permission\s+denied;\s+HTTP\s+status\s+403\)}s,
			'a refused read of a plain key bails naming the path, rather than returning the default';
		throws_ok { $env->exodus_lookup('/deployments:x', 'never') }
			qr{Could\s+not\s+get\s+\S+\s+exodus\s+data\s+from\s+the\s+Vault:.*Could\s+not\s+read\s+/?\Q$root\E/deployments\s+from\s+vault.*permission\s+denied;\s+HTTP\s+status\s+403\)}s,
			'and so does a refused read of an extended key';
		throws_ok { $env->exodus_lookup('dated', 'never') }
			qr{^(?!.*(?:Error\s+making|Code:\s+403))}s,
			'without repeating what safe printed';
	}
	{
		local $ENV{PATH} = fake_safe_path(q{printf '!! dial tcp 10.0.0.1:8200: connect: connection refused\n' >&2; exit 1});
		throws_ok { $env->exodus_lookup('dated', 'never') }
			qr{Could\s+not\s+read\s+/?\Q$root\E\s+from\s+vault.*\(connection\s+failed\)}s,
			'an unreachable vault bails for a plain key';
		throws_ok { $env->exodus_lookup('/deployments:x', 'never') }
			qr{Could\s+not\s+read\s+/?\Q$root\E/deployments\s+from\s+vault.*\(connection\s+failed\)}s,
			'and for an extended key';
		throws_ok { $env->exodus_lookup('dated', 'never') }
			qr{^(?!.*(?:dial\s+tcp|10\.0\.0\.1))}s,
			'without repeating what safe printed';
	}
};

subtest 'exodus_lookup returns the default when nothing is stored, for a plain and an extended key' => sub {
	plan tests => 4;
	my $env = exodus_env();
	require Service::Vault;
	my $vault = Service::Vault->new('https://vault.example.com:8200', 'test-vault', 1, '', undef, '/secret/');
	no warnings 'redefine';
	local *Genesis::Env::vault = sub { $vault };
	use warnings 'redefine';

	# safe exists says nothing and exits 1; get and export name the path.
	local $ENV{PATH} = fake_safe_path(join("\n",
		'[ "$1" = exists ] && exit 1',
		'p="${@: -1}"; p="${p#/}"; p="${p%/}"',
		'printf "!! no secret exists at path \`%s\`\n" "$p" >&2',
		'exit 1',
	));
	is($env->exodus_lookup('dated', 'never'), 'never', 'a plain key reads as the default');
	is($env->exodus_lookup('dated'), undef, 'or undef when no default is given');
	is($env->exodus_lookup('/deployments:x', 'never'), 'never', 'an extended key reads as the default');
	is_deeply($env->exodus_lookup('.', {}), {}, 'and the whole record reads as the default');
};

subtest 'a successful terminate stops when the exodus secret cannot be read' => sub {
	plan tests => 6;
	my $env = exodus_env();
	require Service::Vault;
	my $vault = Service::Vault->new('https://vault.example.com:8200', 'test-vault', 1, '', undef, '/secret/');
	no warnings 'redefine';
	local *Genesis::Env::vault = sub { $vault };
	local *Service::Vault::authenticated = sub { 1 };
	local *Service::Vault::authenticate = sub { $_[0] };
	use warnings 'redefine';
	my $root = ($env->exodus_mount.$env->exodus_slug) =~ s{^/}{}r;

	# Left in place, the old exodus data reads later as a director that
	# still exists, so a read that can't say whether it is there must stop.
	my $calls = workdir('exodus-calls').'/calls';
	local $ENV{PATH} = fake_safe_path(join("\n",
		"echo \"\$*\" >> '$calls'",
		q{printf 'Error making API request.\n\nCode: 403. Errors:\n\n* 1 error occurred:\n\t* permission denied\n' >&2; exit 1},
	));
	throws_ok { quietly { $env->update_deployment_exodus('terminate', 'success', quiet => 1) } }
		qr{Could\s+not\s+read\s+/?\Q$root\E\s+from\s+vault.*permission\s+denied;\s+HTTP\s+status\s+403\)}s,
		'the refused read is raised, naming the exodus path';
	# The read comes after the termination, so the stop says what was done
	# and what was not (D156, T486)
	my $said = $@ =~ s/\s+/ /gr;
	like($said, qr/The termination of lab-mgmt went through, but its exodus record .* was not updated/,
		'it says the termination went through and the record was not updated');
	like($said, qr/still reads as a deployment that exists/, 'what that leaves behind');
	like($said, qr/run the terminate again/, 'and how to finish');
	my @calls = -f $calls ? split("\n", get_file($calls)) : ();
	ok(scalar(@calls), 'after safe was asked for the exodus secret');
	ok(!grep({/^(?:rm|set)\b/ || /\s--\s/} @calls), 'and nothing was removed or written');
};

subtest 'a successful deploy stops when the exodus secret cannot be read, and says the deployment is up' => sub {
	plan tests => 8;
	my $env = exodus_env();
	require Service::Vault;
	my $vault = Service::Vault->new('https://vault.example.com:8200', 'test-vault', 1, '', undef, '/secret/');
	no warnings 'redefine';
	local *Genesis::Env::vault = sub { $vault };
	local *Service::Vault::authenticated = sub { 1 };
	local *Service::Vault::authenticate = sub { $_[0] };
	use warnings 'redefine';
	my $root = ($env->exodus_mount.$env->exodus_slug) =~ s{^/}{}r;
	# Narrow, so the reader's message is wrapped before this one is
	local $ENV{GENESIS_OUTPUT_COLUMNS} = 80;
	local $SIG{__DIE__} = 'DEFAULT';

	# The BOSH deploy has succeeded by the time exodus is read, so "nothing
	# was done" would be false (D156, T486).
	my $calls = workdir('exodus-deploy-calls').'/calls';
	local $ENV{PATH} = fake_safe_path(join("\n",
		"echo \"\$*\" >> '$calls'",
		q{printf '!! Vault is sealed\n' >&2; exit 1},
	));
	throws_ok { quietly { $env->update_deployment_exodus('deploy', 'success', quiet => 1) } }
		qr{Could\s+not\s+read\s+/?\Q$root\E\s+from\s+vault.*vault is sealed}s,
		'the failed read is raised, naming the exodus path and what the vault said';
	# The block an operator is shown, which the caught error makes on request
	my $raw = $@->rendered;
	my $said = $raw =~ s/\s+/ /gr;
	like($said, qr/The deployment of lab-mgmt succeeded and is running, but its exodus record .* was not written/,
		'it says the deployment is up and the record was not written');
	like($said, qr/post-deploy steps were not run/, 'that the post-deploy steps were not run');
	like($said, qr/run the deploy again: the deployment is already up, and the re-run completes the exodus update/,
		'and how to finish');
	is(scalar(() = $raw =~ /\[FATAL\]/g), 1, 'under one [FATAL] prefix');
	my @starts = ($raw =~ /\n[ \t]*\n( *)\S/g);
	is_deeply([map {length} @starts], [(length($starts[0])) x @starts],
		'with every paragraph after the first at the same indent') or diag $raw;
	my @calls = -f $calls ? split("\n", get_file($calls)) : ();
	ok(scalar(@calls), 'after safe was asked for the exodus secret');
	ok(!grep({/^(?:rm|set)\b/ || /\s--\s/} @calls), 'and nothing was removed or written');
};

done_testing;  # 24 subtests + 4 use_ok calls = 28 tests total

# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
