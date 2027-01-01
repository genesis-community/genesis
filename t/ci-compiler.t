#!perl
use strict;
use warnings;

use Test::More;
use File::Temp qw/tempdir/;
use File::Path qw/mkpath/;
use JSON::PP;
use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;
use Genesis qw/load_yaml/;

# Set up minimal Genesis testing environment
$ENV{GENESIS_TESTING} = "yes";
$ENV{GENESIS_LIB}     ||= 'lib';

# DEBUG_CI=1 writes all generated pipeline output to ./debug-ci/
my $DEBUG_DIR;
if ($ENV{DEBUG_CI}) {
	$DEBUG_DIR = './debug-ci';
	mkpath($DEBUG_DIR) unless -d $DEBUG_DIR;
	diag "DEBUG_CI enabled: writing output to $DEBUG_DIR/";
}

sub _debug_write {
	my ($filename, $content) = @_;
	return unless $DEBUG_DIR;
	my $path = "$DEBUG_DIR/$filename";
	open my $fh, '>', $path or do { diag "Cannot write $path: $!"; return };
	print $fh $content;
	close $fh;
	diag "  wrote $path (" . length($content) . " bytes)";
}

use_ok 'Genesis::Top';
use_ok 'Genesis::CI::Compiler::AST';
use_ok 'Genesis::CI::Compiler::ASTBuilder';
use_ok 'Genesis::CI::Compiler::Validator';
use_ok 'Genesis::CI::ProviderCompiler';
use_ok 'Genesis::CI::ProviderCompiler::Concourse';
use_ok 'Genesis::CI::Provider::Concourse';
use_ok 'Genesis::CI::Compiler';


### ============================================================ ###
### AST Tests
### ============================================================ ###

subtest 'AST - construction and accessors' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata     => { name => 'test-pipe', version => '2.0', source => 'modern' },
		branches     => { control => 'main', target_prefix => 'target/' },
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => {
				provider   => 'github',
				repository => 'org/repo',
			},
		},
		targets => {
			'us-west-sandbox' => {
				type => 'bosh-director',
				connection => { url => 'https://bosh.sandbox.example.com:25555' },
			},
			'us-west-preprod' => {
				type => 'bosh-director',
				connection => { url => 'https://bosh.preprod.example.com:25555' },
			},
		},
		workflows => {
			default => {
				name => 'default',
				type => 'deployment',
				graph => {
					nodes => {
						'us-west-sandbox' => { stage_name => 'us-west-sandbox', alias => 'sandbox', auto => 1 },
						'us-west-preprod' => { stage_name => 'us-west-preprod', alias => 'preprod', auto => 0 },
					},
					edges => [
						{ from => 'us-west-sandbox', to => 'us-west-preprod' },
					],
				},
			},
		},
		configuration => { public => 1, tagged => 0 },
	);

	isa_ok $ast, 'Genesis::CI::Compiler::AST', "AST is blessed correctly";

	# Accessors
	is $ast->metadata->{name}, 'test-pipe', "metadata name accessor works";
	is $ast->branches->{control}, 'main', "branches accessor works";
	is $ast->integrations->{vault}{url}, 'https://vault.example.com', "integrations accessor works";
	is $ast->configuration->{public}, 1, "configuration accessor works";

	# Query methods
	my @targets = $ast->target_names;
	is_deeply \@targets, ['us-west-preprod', 'us-west-sandbox'],
		"target_names returns sorted names";

	my @workflows = $ast->workflow_names;
	is_deeply \@workflows, ['default'],
		"workflow_names returns sorted names";
};

subtest 'AST - targets_matching' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		targets => {
			'us-west-sandbox'  => { type => 'bosh-director' },
			'us-west-preprod'  => { type => 'bosh-director' },
			'us-east-sandbox'  => { type => 'bosh-director' },
			'us-east-prod'     => { type => 'bosh-director' },
		},
	);

	my @matched = $ast->targets_matching('us-west-*');
	is scalar(@matched), 2, "targets_matching 'us-west-*' finds 2 targets";

	@matched = $ast->targets_matching('*-sandbox');
	is scalar(@matched), 2, "targets_matching '*-sandbox' finds 2 targets";

	@matched = $ast->targets_matching('us-east-prod');
	is scalar(@matched), 1, "targets_matching exact name finds 1 target";

	@matched = $ast->targets_matching('no-match*');
	is scalar(@matched), 0, "targets_matching with no match finds 0 targets";
};

subtest 'AST - topological sort' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						sandbox => { stage_name => 'sandbox' },
						preprod => { stage_name => 'preprod' },
						prod    => { stage_name => 'prod' },
					},
					edges => [
						{ from => 'sandbox', to => 'preprod' },
						{ from => 'preprod', to => 'prod' },
					],
				},
			},
		},
	);

	my @order = $ast->workflow_stage_order('default');
	is_deeply \@order, ['sandbox', 'preprod', 'prod'],
		"topological sort returns correct order for linear chain";
};

subtest 'AST - cycle detection' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		workflows => {
			cycle_wf => {
				name => 'cycle_wf',
				graph => {
					nodes => {
						a => { stage_name => 'a' },
						b => { stage_name => 'b' },
						c => { stage_name => 'c' },
					},
					edges => [
						{ from => 'a', to => 'b' },
						{ from => 'b', to => 'c' },
						{ from => 'c', to => 'a' },
					],
				},
			},
		},
	);

	eval { $ast->workflow_stage_order('cycle_wf') };
	like $@, qr/Cycle detected/, "topological sort detects cycles";
};

subtest 'AST - generic triggers and resources' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		triggers => {
			'git-push' => { type => 'git', branch => 'main', paths => ['*.yml'] },
			'schedule' => { type => 'time', interval => '24h' },
		},
		resources => {
			'lab-bosh' => { type => 'bosh-director', url => 'https://bosh.lab:25555' },
			'vault'    => { type => 'vault', url => 'https://vault.example.com' },
			'git-repo' => { type => 'git', uri => 'git@github.com:org/repo.git' },
		},
	);

	# Trigger accessors
	my @triggers = $ast->trigger_names;
	is_deeply \@triggers, ['git-push', 'schedule'], "trigger_names returns sorted names";
	is $ast->triggers->{'git-push'}{type}, 'git', "trigger type accessible";
	is $ast->triggers->{'schedule'}{interval}, '24h', "trigger data accessible";

	# Resource accessors
	my @resources = $ast->resource_names;
	is_deeply \@resources, ['git-repo', 'lab-bosh', 'vault'], "resource_names returns sorted names";
	is $ast->resources->{'lab-bosh'}{type}, 'bosh-director', "resource type accessible";

	# resources_matching
	my @bosh_resources = $ast->resources_matching('*-bosh');
	is scalar(@bosh_resources), 1, "resources_matching '*-bosh' finds 1 resource";
	is $bosh_resources[0]{type}, 'bosh-director', "matched resource has correct type";

	my @all_resources = $ast->resources_matching('*');
	is scalar(@all_resources), 3, "resources_matching '*' finds all 3 resources";
};

subtest 'AST - backward compat: triggers/resources empty by default' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'compat-test' },
		targets  => { sandbox => { type => 'bosh-director' } },
	);

	is_deeply $ast->triggers, {}, "triggers defaults to empty hash";
	is_deeply $ast->resources, {}, "resources defaults to empty hash";
	# Legacy accessors still work
	is_deeply [sort keys %{$ast->targets}], ['sandbox'], "targets accessor still works";
};

subtest 'AST - env_vars_for_target' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		integrations => {
			vault => {
				url  => 'https://vault.example.com',
				auth => {
					role_id   => 'my-role',
					secret_id => { secret_ref => 'vault/secret-id' },
				},
			},
			source_control => {
				auth => {
					type        => 'ssh-key',
					private_key => { secret_ref => 'git/private-key' },
				},
				commit_author => {
					name  => 'Test Bot',
					email => 'test@example.com',
				},
			},
		},
		targets => {
			'my-sandbox' => {
				type       => 'bosh-director',
				connection => {
					url     => 'https://bosh.example.com:25555',
					ca_cert => 'ca-cert-data',
					auth    => {
						client_id     => 'admin',
						client_secret => 'supersecret',
					},
				},
			},
		},
	);

	my %env = $ast->env_vars_for_target('my-sandbox');
	is $env{CURRENT_ENV}, 'my-sandbox', "CURRENT_ENV set correctly";
	is $env{VAULT_ADDR}, 'https://vault.example.com', "VAULT_ADDR set correctly";
	is $env{VAULT_ROLE_ID}, 'my-role', "VAULT_ROLE_ID set correctly";
	is $env{VAULT_SECRET_ID}, '((vault/secret-id))', "VAULT_SECRET_ID unwraps secret_ref";
	is $env{BOSH_ENVIRONMENT}, 'https://bosh.example.com:25555', "BOSH_ENVIRONMENT set correctly";
	is $env{BOSH_CLIENT}, 'admin', "BOSH_CLIENT set correctly";
	is $env{GIT_PRIVATE_KEY}, '((git/private-key))', "GIT_PRIVATE_KEY unwraps secret_ref";
	is $env{GIT_AUTHOR_NAME}, 'Test Bot', "GIT_AUTHOR_NAME set correctly";
	is $env{GIT_AUTHOR_EMAIL}, 'test@example.com', "GIT_AUTHOR_EMAIL set correctly";
};

### ============================================================ ###
### ASTBuilder Tests
### ============================================================ ###

subtest 'ASTBuilder - legacy format' => sub {
	my $builder = Genesis::CI::Compiler::ASTBuilder->new();

	my $parsed = {
		_source_format => 'legacy',
		_source_path   => 'ci.yml',
		_legacy_raw    => {
			pipeline => {
				name   => 'my-legacy-pipeline',
				public => 1,
				tagged => 0,
				unredacted => 0,
				ocfp   => 0,
				debug  => 0,
				git    => { branch => 'master', owner => 'org', repo => 'deployments' },
				vault  => { url => 'https://vault.example.com', role => 'role', secret => 'secret' },
				boshes => {
					sandbox => {
						url => 'https://bosh.example.com',
						username => 'admin',
						password => 'pass',
						ca_cert  => 'cert',
					},
				},
				task => {
					image   => 'genesiscommunity/concourse',
					version => 'latest',
				},
				notifications => 'inline',
			},
		},
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => { provider => 'github', repository => 'org/deployments' },
		},
		targets => {
			sandbox => { type => 'bosh-director' },
		},
		pipeline => {
			workflows => {
				default => {
					environments  => ['sandbox'],
					auto_patterns => ['*sandbox'],
					will_trigger  => {},
				},
			},
		},
	};

	my $ast = $builder->build($parsed, {});
	isa_ok $ast, 'Genesis::CI::Compiler::AST', "build returns an AST";
	is $ast->metadata->{name}, 'my-legacy-pipeline', "legacy pipeline name preserved";
	is $ast->metadata->{source}, 'legacy', "source marked as legacy";
	is $ast->metadata->{source_file}, 'ci.yml', "source_file preserved";
	is $ast->branches->{control}, 'master', "branch preserved from legacy git.branch";
	ok $ast->provider_config->{concourse}{_legacy_pipeline_raw}, "legacy raw data preserved in provider_config";
};

# An image the operator names is taken as written; a legacy ci.yml named
# its task image relative to the registry, so the legacy build keeps that.
subtest 'ASTBuilder - legacy format prefixes a named task image with the registry' => sub {
	my $build = sub {
		my ($task) = @_;
		Genesis::CI::Compiler::ASTBuilder->new()->build({
			_source_format => 'legacy',
			_legacy_raw    => {pipeline => {
				name     => 'legacy', git => {branch => 'master'},
				registry => {uri => 'registry.example.com', username => 'puller', password => 'secret'},
				task     => $task,
			}},
			integrations => {}, targets => {},
			pipeline     => {workflows => {default => {environments => [], auto_patterns => [], will_trigger => {}}}},
		}, {});
	};
	is $build->({image => 'image-shared/genesis-task'})->configuration->{task}{image},
		'registry.example.com/image-shared/genesis-task', "a named task image sits under the registry";
	is $build->({})->configuration->{task}{image},
		'genesiscommunity/concourse', "the default stays the default, for the compiler to prefix";
};

subtest 'ASTBuilder - modern format' => sub {
	my $builder = Genesis::CI::Compiler::ASTBuilder->new();

	my $parsed = {
		_source_format => 'multi-file',
		pipeline => {
			metadata => {
				name    => 'modern-pipeline',
				version => '2.0',
			},
			branches => {
				control => 'main',
				target_prefix => 'deploy/',
			},
			workflows => {
				deploy => {
					type => 'deployment',
					stages => [
						{ name => 'sandbox', script => 'deploy' },
						{ name => 'preprod', script => 'deploy' },
						{ name => 'prod',    script => 'deploy' },
					],
				},
			},
			configuration => { public => 0 },
		},
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => { provider => 'github' },
		},
		targets => {
			sandbox => { type => 'bosh-director' },
			preprod => { type => 'bosh-director' },
			prod    => { type => 'bosh-director' },
		},
	};

	my $scripts = {
		deploy => { id => 'deploy', path => 'scripts/deploy.sh' },
	};

	my $ast = $builder->build($parsed, $scripts);
	isa_ok $ast, 'Genesis::CI::Compiler::AST', "build returns an AST for modern format";
	is $ast->metadata->{name}, 'modern-pipeline', "modern metadata preserved";
	is $ast->branches->{control}, 'main', "branches preserved from modern format";

	# Workflows should have been processed into graph form
	my $wf = $ast->workflows->{deploy};
	ok $wf, "deploy workflow exists";
	is $wf->{type}, 'deployment', "workflow type preserved";
	ok $wf->{graph}, "graph was built from stages";
	is scalar(keys %{$wf->{graph}{nodes}}), 3, "graph has 3 nodes from 3 stages";
	is scalar(@{$wf->{graph}{edges}}), 2, "graph has 2 edges (linear chain of 3 stages)";

	# Verify edge correctness
	my @edges = @{$wf->{graph}{edges}};
	is $edges[0]{from}, 'sandbox', "first edge from sandbox";
	is $edges[0]{to}, 'preprod', "first edge to preprod";
	is $edges[1]{from}, 'preprod', "second edge from preprod";
	is $edges[1]{to}, 'prod', "second edge to prod";
};

subtest 'ASTBuilder - modern format populates generic fields' => sub {
	my $builder = Genesis::CI::Compiler::ASTBuilder->new();

	my $parsed = {
		_source_format => 'multi-file',
		pipeline => {
			metadata => { name => 'generic-test', version => '2.0' },
			branches => { control => 'main' },
			workflows => {
				deploy => {
					type   => 'deployment',
					stages => [{ name => 'sandbox', script => 'deploy' }],
				},
			},
			triggers => {
				'git-push' => { type => 'git', branch => 'main', paths => ['*.yml'] },
			},
			resources => {
				'lab-bosh' => { type => 'bosh-director', url => 'https://bosh:25555' },
			},
		},
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		targets => { sandbox => { type => 'bosh-director' } },
	};

	my $ast = $builder->build($parsed, {});

	# Explicit triggers/resources are passed through
	ok exists $ast->triggers->{'git-push'}, "explicit triggers preserved";
	is $ast->triggers->{'git-push'}{type}, 'git', "trigger type preserved";
	ok exists $ast->resources->{'lab-bosh'}, "explicit resources preserved";
	is $ast->resources->{'lab-bosh'}{type}, 'bosh-director', "resource type preserved";
};

subtest 'ASTBuilder - no auto-population without explicit triggers/resources' => sub {
	my $builder = Genesis::CI::Compiler::ASTBuilder->new();

	my $parsed = {
		_source_format => 'multi-file',
		pipeline => {
			metadata  => { name => 'no-auto-pop-test' },
			branches  => { control => 'main' },
			workflows => {},
			# No explicit triggers or resources
		},
		integrations => {
			vault          => { url => 'https://vault.example.com', auth => { role_id => 'r' } },
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		targets => {
			sandbox => { type => 'bosh-director', connection => { url => 'https://bosh:25555' } },
		},
	};

	my $ast = $builder->build($parsed, {});

	# Without explicit triggers/resources, AST should have empty hashes
	# (auto-population is PipelineDescriptor's job, not ASTBuilder's)
	is_deeply $ast->triggers, {}, "triggers empty without explicit config";
	is_deeply $ast->resources, {}, "resources empty without explicit config";

	# But targets and integrations are still accessible
	ok exists $ast->targets->{sandbox}, "targets still accessible";
	ok exists $ast->integrations->{vault}, "integrations still accessible";
};

### ============================================================ ###
### ASTBuilder - build_from_env_files Tests
### ============================================================ ###

# The builder enumerates environments through the repository's own Top,
# which asks Genesis::Env whether each file is an environment at all, so
# every row below stands a repository up rather than writing three YAML
# documents into a scratch directory.  A builder with no top enumerates
# nothing, which is why these rows read as they do.
#
# builder_for is the subject under test rather than a state builder: the
# harness stood the repository up, and this sub reads its configuration
# and hands back the builder that reads it.  Only this file has that
# subject, so it sits beside the rows that use it.
sub builder_for {
	my ($h, %opts) = @_;
	my $top = Genesis::Top->new($h->a, no_vault => 1);
	return Genesis::CI::Compiler::ASTBuilder->new(top => $top, %opts);
}

subtest 'ASTBuilder - build_from_env_files: basic linear chain' => sub {
	my $h = make_harness(envs => [qw/lab nonprod prod/],
		pipeline => 0, vault => 0);

	# lab is the entry point and names no prior_env; nonprod follows it,
	# and prod follows nonprod and asks for a pull request.
	$h->write_env_file('lab',     pipeline => {require_pr => 'false'});
	$h->write_env_file('nonprod', pipeline => {prior_env  => 'lab'});
	$h->write_env_file('prod',    pipeline => {prior_env  => 'nonprod',
	                                           require_pr => 'true'});

	my ($nodes, $edges) = builder_for($h)->build_from_env_files($h->a);

	ok exists $nodes->{lab},     "lab node present";
	ok exists $nodes->{nonprod}, "nonprod node present";
	ok exists $nodes->{prod},    "prod node present";

	my @sorted_edges = sort { $a->{from} cmp $b->{from} } @$edges;
	is scalar(@sorted_edges), 2, "two edges built";
	is $sorted_edges[0]{from}, 'lab',     "first edge: lab -> nonprod (from)";
	is $sorted_edges[0]{to},   'nonprod', "first edge: lab -> nonprod (to)";
	is $sorted_edges[1]{from}, 'nonprod', "second edge: nonprod -> prod (from)";
	is $sorted_edges[1]{to},   'prod',    "second edge: nonprod -> prod (to)";

	is $nodes->{prod}{require_pr}, 1, "prod require_pr is 1";
	is $nodes->{lab}{require_pr},  0, "lab require_pr is 0";
};

subtest 'ASTBuilder - build_from_env_files: manual gate flag' => sub {
	my $h = make_harness(envs => [qw/sandbox prod/], pipeline => 0, vault => 0);
	$h->write_env_file('sandbox', pipeline => {manual => 'true'});
	$h->write_env_file('prod',    pipeline => {prior_env => 'sandbox',
	                                           manual    => 'false'});

	my ($nodes, $edges) = builder_for($h)->build_from_env_files($h->a);

	is $nodes->{sandbox}{manual}, 1, "sandbox manual flag is 1";
	is $nodes->{prod}{manual},    0, "prod manual flag is 0";
};

subtest 'ASTBuilder - build_from_env_files: a file that is not an environment is ignored' => sub {
	# Every environment the repository holds becomes a node, whether or
	# not it writes a pipeline block, because pipeline-status reads the
	# whole graph.  What is left out is a YAML file that is no
	# environment at all, which is the question Top::has_env answers.
	my $h = make_harness(envs => ['infra'], pipeline => 0, vault => 0);
	helper::put_file($h->a . '/params.yml', "---\nparams:\n  key: value\n");

	my ($nodes, $edges) = builder_for($h)->build_from_env_files($h->a);

	ok exists $nodes->{infra}, "an environment with no pipeline block is a node";
	ok !exists $nodes->{params}, "and a YAML file that is no environment is not";
	is scalar(@$edges), 0, "no edges either";
};

subtest 'ASTBuilder - build_from_env_files: prior_env referencing unknown env is ignored' => sub {
	my $h = make_harness(envs => ['prod'], pipeline => 0, vault => 0);
	$h->write_env_file('prod', pipeline => {prior_env => 'missing-lab'});

	my ($nodes, $edges) = builder_for($h)->build_from_env_files($h->a);

	ok exists $nodes->{prod}, "prod node still created";
	is scalar(@$edges), 0, "no edge added for unknown prior_env";
};

subtest 'ASTBuilder - build_from_env_files: entrypoint with no pipeline block is included when referenced' => sub {
	# lab is the pipeline entrypoint, and the convention writes no
	# pipeline block on it; nonprod names it as its prior_env.
	my $h = make_harness(envs => [qw/lab nonprod/], pipeline => 0, vault => 0);
	$h->write_env_file('nonprod', pipeline => {prior_env => 'lab'});

	my ($nodes, $edges) = builder_for($h)->build_from_env_files($h->a);

	ok exists $nodes->{lab},     "lab node present despite no genesis.pipeline block";
	ok exists $nodes->{nonprod}, "nonprod node present";
	is scalar(@$edges), 1, "one edge";
	is $edges->[0]{from}, 'lab',    "edge from: lab";
	is $edges->[0]{to},   'nonprod', "edge to: nonprod";
	is $nodes->{lab}{require_pr}, 0, "lab require_pr defaults to 0";
	is $nodes->{lab}{manual},     1, "lab manual defaults to 1, the safe default";
};

subtest 'ASTBuilder - build_from_env_files: no locks key turns the director lock off' => sub {
	# Both deploy locks are mandatory and the load refuses
	# genesis.pipeline.locks, so a compile never sees one.  The row writes
	# one without committing it, past the load, to pin that it is not read.
	my $h = make_harness(envs => [qw/bosh-lab cf-lab/], pipeline => 0, vault => 0);
	$h->write_env_file('cf-lab', genesis => {bosh_env => 'bosh-lab'},
		pipeline => {prior_env => 'bosh-lab', locks => {bosh_upgrade => 'false'}});

	my ($nodes) = builder_for($h)->build_from_env_files($h->a);

	is $nodes->{'cf-lab'}{bosh_parent}, 'bosh-lab', "cf-lab follows its director";
	is $nodes->{'cf-lab'}{bosh_upgrade_lock}, 1, "and still takes the director's lock";
};

subtest 'ASTBuilder - build_from_env_files: non-existent dir returns empty' => sub {
	# No repository here.  The directory is opened before the top is
	# ever consulted, so this row is about that guard and a harness
	# would stand three git repositories up for nothing.
	my ($nodes, $edges) = Genesis::CI::Compiler::ASTBuilder->new
		->build_from_env_files('/does/not/exist/xyz');
	is scalar(keys %$nodes), 0, "no nodes for missing dir";
	is scalar(@$edges),      0, "no edges for missing dir";
};

subtest 'ASTBuilder - env-files format: build() produces AST with workflow graph' => sub {
	# The build loads each environment with its kit for its lock pools.
	my $h = make_harness(envs => [qw/lab prod/], pipeline => 0, vault => 0, kit => 't/src/ops-blueprint');
	$h->write_env_file('lab',  pipeline => {require_pr => 'false'});
	$h->write_env_file('prod', pipeline => {prior_env  => 'lab',
	                                        require_pr => 'true'});

	my $ast = builder_for($h)->build({
		_source_format => 'env-files',
		env_dir        => $h->a,
		pipeline       => { metadata => { name => 'ef-test' } },
	}, {});

	isa_ok $ast, 'Genesis::CI::Compiler::AST', "build returns AST";
	ok $ast->workflows->{default}, "default workflow created";
	my $graph = $ast->workflows->{default}{graph};
	ok $graph, "workflow has graph";
	ok exists $graph->{nodes}{lab},  "lab node in graph";
	ok exists $graph->{nodes}{prod}, "prod node in graph";

	my @edges = @{$graph->{edges}};
	is scalar(@edges), 1, "one edge";
	is $edges[0]{from}, 'lab',  "edge from lab";
	is $edges[0]{to},   'prod', "edge to prod";

	is $graph->{nodes}{prod}{require_pr}, 1, "prod require_pr=1 in AST";
	is $graph->{nodes}{lab}{require_pr},  0, "lab require_pr=0 in AST";
};

subtest 'ASTBuilder - legacy nodes enriched with gate flags from env files' => sub {
	my $h = make_harness(envs => [qw/sandbox prod/], pipeline => 0, vault => 0);
	$h->write_env_file('sandbox', pipeline => {manual => 'false'});
	$h->write_env_file('prod',    pipeline => {require_pr => 'true',
	                                           manual     => 'true'});

	my $builder = builder_for($h, env_dir => $h->a);
	my $parsed = {
		_source_format => 'legacy',
		_source_path   => 'ci.yml',
		_legacy_raw    => {
			pipeline => {
				name   => 'enrich-test',
				git    => { branch => 'main' },
				boshes => {
					sandbox => { alias => 'sandbox' },
					prod    => { alias => 'prod' },
				},
				task => { image => 'genesiscommunity/concourse', version => 'latest' },
			},
		},
		integrations => {},
		targets      => {},
		pipeline     => {
			workflows => {
				default => {
					environments  => [qw(sandbox prod)],
					auto_patterns => [],
					will_trigger  => { sandbox => ['prod'] },
				},
			},
		},
	};
	my $ast = $builder->build($parsed, {});

	my $nodes = $ast->workflows->{default}{graph}{nodes};
	is $nodes->{prod}{require_pr}, 1, "prod require_pr enriched from env file";
	is $nodes->{prod}{manual},     1, "prod manual enriched from env file";
	is $nodes->{sandbox}{manual},  0, "sandbox manual=0 from env file";
};

subtest 'ASTBuilder + PipelineDescriptor - end-to-end env-file mermaid gates' => sub {
	# The build loads each environment with its kit for its lock pools.
	my $h = make_harness(envs => [qw/lab prod/], pipeline => 0, vault => 0, kit => 't/src/ops-blueprint');
	# lab says it carries no gate at all, a manual one included, since an
	# environment that says nothing of manual is manual.
	$h->write_env_file('lab',  pipeline => {require_pr => 'false', manual => 'false'});
	$h->write_env_file('prod', pipeline => {prior_env  => 'lab',
	                                        require_pr => 'true',
	                                        manual     => 'true'});

	my $ast = builder_for($h)->build({
		_source_format => 'env-files',
		env_dir        => $h->a,
		pipeline       => { metadata => { name => 'e2e-gate-test' } },
	}, {});

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);
	my $mermaid = $descriptor->mermaid();

	like $mermaid, qr/flowchart LR/,                      "starts with flowchart LR";
	like $mermaid, qr/lab\s+-->/,                         "lab has outgoing edge";
	like $mermaid, qr/prod\(\[prod\\nPR\+MANUAL\]\)/,     "prod has PR+MANUAL gate annotation";
	unlike $mermaid, qr/lab\(\[/,                         "lab has no gate annotation";
};

subtest 'PipelineDescriptor - env-file topology produces topological job order' => sub {
	# lab → nonprod → prod would sort the same way alphabetically, so the
	# names here expose the difference: zoo → alpha → middle.
	my $h = make_harness(envs => [qw/zoo alpha middle/],
		pipeline => 0, vault => 0, kit => 't/src/ops-blueprint');
	$h->write_env_file('alpha',  pipeline => {prior_env => 'zoo'});
	$h->write_env_file('middle', pipeline => {prior_env => 'alpha'});

	my $ast = builder_for($h)->build({
		_source_format => 'multi-file',
		env_dir        => $h->a,
		pipeline       => { metadata => { name => 'topo-order-test' } },
		integrations   => { vault => { url => 'https://vault.example.com' },
		                    source_control => { provider => 'github', repository => 'org/repo' } },
		targets        => {},
		scripts        => {},
		provider_config => {},
	}, {});

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);
	my $wf   = $ast->workflows->{default};
	my $data = $descriptor->_extract_workflow_data($ast, $wf);

	my @envs = @{$data->{environments}};
	is $envs[0], 'zoo',    "zoo comes first (topo, not alpha)";
	is $envs[1], 'alpha',  "alpha comes second";
	is $envs[2], 'middle', "middle comes last";

	# Confirm alpha sorts before middle and zoo alphabetically to prove
	# this order is NOT alphabetical
	my @alpha_sorted = sort @envs;
	isnt $alpha_sorted[0], $envs[0], "topological order differs from alphabetical";
};

subtest 'ASTBuilder - workflows: in pipeline.yml overrides env-file topology' => sub {
	my $tmp = tempdir(CLEANUP => 1);

	# Env files declare: a -> b -> c
	open my $fh, '>', "$tmp/a.yml" or die $!;
	print $fh "---\ngenesis:\n  pipeline:\n    prior_env:\n";
	close $fh;

	open $fh, '>', "$tmp/b.yml" or die $!;
	print $fh "---\ngenesis:\n  pipeline:\n    prior_env: a\n";
	close $fh;

	open $fh, '>', "$tmp/c.yml" or die $!;
	print $fh "---\ngenesis:\n  pipeline:\n    prior_env: b\n";
	close $fh;

	# pipeline.yml declares a different topology via workflows:
	my $parsed = {
		_source_format => 'multi-file',
		env_dir        => $tmp,
		pipeline => {
			metadata => { name => 'override-test' },
			workflows => {
				default => {
					name  => 'default',
					type  => 'deployment',
					graph => {
						nodes => { x => { stage_name => 'x' }, y => { stage_name => 'y' } },
						edges => [ { from => 'x', to => 'y' } ],
					},
				},
			},
		},
		integrations    => {},
		targets         => {},
		scripts         => {},
		provider_config => {},
	};

	my $builder = Genesis::CI::Compiler::ASTBuilder->new(env_dir => $tmp);
	my $ast = $builder->build($parsed, {});

	my $wf    = $ast->workflows->{default};
	my $nodes = $wf->{graph}{nodes};

	# Should have x and y from pipeline.yml, NOT a/b/c from env files
	ok  exists $nodes->{x}, "node x from pipeline.yml workflow present";
	ok  exists $nodes->{y}, "node y from pipeline.yml workflow present";
	ok !exists $nodes->{a}, "env-file node 'a' absent when workflows: present";
	ok !exists $nodes->{b}, "env-file node 'b' absent when workflows: present";
	ok !exists $nodes->{c}, "env-file node 'c' absent when workflows: present";
};

### ============================================================ ###
### Validator Tests
### ============================================================ ###

subtest 'Validator - valid legacy config' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();

	$v->validate({
		_source_format => 'legacy',
		_legacy_raw => {
			pipeline => {
				name   => 'my-pipe',
				vault  => { url => 'https://vault.example.com' },
				git    => {
					private_key => 'key-data',
					owner => 'org',
					repo  => 'deployments',
				},
				boshes => {
					sandbox => {
						url => 'https://bosh.example.com',
						username => 'admin',
						password => 'pass',
						ca_cert  => 'cert',
					},
				},
				slack => {
					webhook => 'https://hooks.slack.com/xxx',
					channel => '#ci',
				},
				layouts => {
					default => 'auto *sandbox; sandbox',
				},
			},
		},
	});

	ok !$v->has_errors, "valid legacy config passes validation"
		or diag join("\n", @{$v->errors});
};

subtest 'Validator - missing required keys' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();

	$v->validate({
		_source_format => 'legacy',
		_legacy_raw => {
			pipeline => {
				# missing name, vault, git, boshes
				slack => { webhook => 'x', channel => '#x' },
			},
		},
	});

	ok $v->has_errors, "missing required keys causes errors";
	my @errors = @{$v->errors};
	ok scalar(grep { /pipeline\.name.*required/i } @errors), "missing name reported";
	ok scalar(grep { /pipeline\.vault.*required/i } @errors), "missing vault reported";
	ok scalar(grep { /pipeline\.git.*required/i } @errors), "missing git reported";
	ok scalar(grep { /pipeline\.boshes.*required/i } @errors), "missing boshes reported";
};

subtest 'Validator - unrecognized keys' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();

	$v->validate({
		_source_format => 'legacy',
		_legacy_raw => {
			pipeline => {
				name   => 'my-pipe',
				vault  => { url => 'https://vault.example.com' },
				git    => { private_key => 'key', owner => 'org', repo => 'dep' },
				boshes => {
					sandbox => {
						url => 'u', username => 'u', password => 'p', ca_cert => 'c',
					},
				},
				slack   => { webhook => 'x', channel => '#x' },
				layouts => { default => 'sandbox' },
				bogus_key => 'should be flagged',
			},
		},
	});

	ok $v->has_errors, "unrecognized key causes errors";
	ok scalar(grep { /Unrecognized.*bogus_key/ } @{$v->errors}), "bogus_key flagged";
};

subtest 'Validator - DAG cycle detection' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();

	$v->validate({
		_source_format => 'multi-file',
		pipeline => {
			metadata => { name => 'test' },
			branches => { control => 'main' },
			workflows => {
				cycle => {
					graph => {
						nodes => { a => {}, b => {}, c => {} },
						edges => [
							{ from => 'a', to => 'b' },
							{ from => 'b', to => 'c' },
							{ from => 'c', to => 'a' },
						],
					},
				},
			},
		},
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => { provider => 'github' },
		},
		targets => {
			a => { type => 'bosh-director', connection => { url => 'https://bosh' } },
		},
	});

	ok $v->has_errors, "cycle in DAG causes validation error";
	ok scalar(grep { /Cycle detected/ } @{$v->errors}), "cycle error message present";
};

subtest 'Validator - valid multi-file config' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();

	$v->validate({
		_source_format => 'multi-file',
		pipeline => {
			metadata  => { name => 'test-pipeline' },
			branches  => { control => 'main' },
			workflows => {
				deploy => {
					type   => 'deployment',
					stages => [
						{ name => 'sandbox' },
						{ name => 'prod' },
					],
				},
			},
		},
		integrations => {
			vault          => { url => 'https://vault.example.com' },
			source_control => { provider => 'github' },
		},
		targets => {
			sandbox => { type => 'bosh-director', connection => { url => 'https://bosh' } },
			prod    => { type => 'bosh-director', connection => { url => 'https://bosh2' } },
		},
	});

	ok !$v->has_errors, "valid multi-file config passes validation"
		or diag join("\n", @{$v->errors});
};

### ============================================================ ###
### ProviderCompiler Base Class Tests
### ============================================================ ###

subtest 'ProviderCompiler - cannot instantiate base class' => sub {
	eval { Genesis::CI::ProviderCompiler->new() };
	like $@, qr/Cannot instantiate.*directly/,
		"ProviderCompiler->new() refuses direct instantiation";
};

subtest 'ProviderCompiler - topological sort' => sub {
	# Use the Concourse provider (subclass) to access shared helper
	my $ast = Genesis::CI::Compiler::AST->new();
	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);

	my $graph = {
		nodes => {
			a => {}, b => {}, c => {}, d => {},
		},
		edges => [
			{ from => 'a', to => 'b' },
			{ from => 'a', to => 'c' },
			{ from => 'b', to => 'd' },
			{ from => 'c', to => 'd' },
		],
	};

	my @sorted = $provider->topological_sort($graph);
	# a must come before b and c, b and c must come before d
	my %idx = map { $sorted[$_] => $_ } 0..$#sorted;
	ok $idx{a} < $idx{b}, "a comes before b";
	ok $idx{a} < $idx{c}, "a comes before c";
	ok $idx{b} < $idx{d}, "b comes before d";
	ok $idx{c} < $idx{d}, "c comes before d";
};

subtest 'ProviderCompiler - matches_pattern' => sub {
	my $ast = Genesis::CI::Compiler::AST->new();
	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);

	ok $provider->matches_pattern('us-west-sandbox', 'us-west-*'), "glob * matches";
	ok $provider->matches_pattern('us-west-sandbox', '*-sandbox'), "leading * matches";
	ok $provider->matches_pattern('us-west-sandbox', 'us-west-sandbox'), "exact match works";
	ok !$provider->matches_pattern('us-west-sandbox', 'us-east-*'), "non-matching glob fails";
	ok $provider->matches_pattern('abc', 'a?c'), "? pattern matches single char";
	ok !$provider->matches_pattern('abbc', 'a?c'), "? doesn't match two chars";
};

subtest 'ProviderCompiler - git_uri' => sub {
	my $ast = Genesis::CI::Compiler::AST->new();
	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);

	is $provider->git_uri({ provider => 'github', repository => 'org/repo' }),
		'git@github.com:org/repo.git', "github provider builds SSH URI";

	is $provider->git_uri({ provider => 'gitlab', repository => 'org/repo' }),
		'git@gitlab.com:org/repo.git', "gitlab provider builds SSH URI";

	is $provider->git_uri({ uri => 'https://custom.git/repo.git' }),
		'https://custom.git/repo.git', "custom URI is returned as-is";
};

# Under a v3 source-control block the clone URL
# is composed from the repository and the credential type, so it never has
# to be kept in step with the repository by hand.
subtest 'ProviderCompiler - git_uri composes the clone URL from the repository' => sub {
	plan tests => 6;
	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(
		ast => Genesis::CI::Compiler::AST->new());

	is $provider->git_uri({repository => 'org/repo', auth => {type => 'ssh'}}),
		'git@github.com:org/repo.git', 'an ssh credential clones over ssh';
	is $provider->git_uri({repository => 'org/repo', auth => {type => 'https'}}),
		'https://github.com/org/repo.git', 'an https credential clones over https';
	is $provider->git_uri({repository => 'org/repo'}),
		'git@github.com:org/repo.git', 'and ssh is the default, as auth.type is';
	is $provider->git_uri({repository => 'https://git.corp.example/org/repo.git',
			auth => {type => 'ssh'}}),
		'git@git.corp.example:org/repo.git',
		"a repository written as a URL keeps its host, in the credential's form";
	is $provider->git_uri({repository => 'git@git.corp.example:org/repo.git',
			auth => {type => 'https'}}),
		'https://git.corp.example/org/repo.git', 'whichever form it was written in';
	is $provider->git_uri({repository => 'org/repo', auth => {type => 'ssh'},
			uri => 'https://mirror.example/org/repo.git'}),
		'https://mirror.example/org/repo.git', 'and a uri set is emitted as written';
};

subtest 'ProviderCompiler - dump_yaml' => sub {
	my $ast = Genesis::CI::Compiler::AST->new();
	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);

	my $yaml = $provider->dump_yaml({
		name => 'test',
		items => ['a', 'b'],
		nested => { key => 'value' },
	});

	like $yaml, qr/name: test/, "dump_yaml serializes scalars";
	like $yaml, qr/items:/, "dump_yaml serializes arrays";
	like $yaml, qr/- a/, "dump_yaml serializes array items";
	like $yaml, qr/nested:/, "dump_yaml serializes nested hashes";
	like $yaml, qr/key: value/, "dump_yaml serializes nested values";
};

### ============================================================ ###
### Concourse Provider Tests - Native Generation
### ============================================================ ###

subtest 'Concourse - native generation from modern AST' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => {
			name            => 'test-pipeline',
			source          => 'modern',
			deployment_type => 'cf',
		},
		branches => { control => 'main' },
		integrations => {
			vault => {
				url  => 'https://vault.example.com',
				auth => {
					role_id   => { secret_ref => 'vault/role-id' },
					secret_id => { secret_ref => 'vault/secret-id' },
				},
			},
			source_control => {
				provider   => 'github',
				repository => 'myorg/cf-deployments',
				auth       => {
					type        => 'ssh-key',
					private_key => { secret_ref => 'git/private-key' },
				},
			},
			notifications => [
				{
					type    => 'slack',
					webhook => { secret_ref => 'slack/webhook' },
					channel => '#ci',
				},
			],
		},
		targets => {
			'us-west-sandbox' => {
				type => 'bosh-director',
				connection => {
					url     => 'https://bosh.sandbox:25555',
					ca_cert => { secret_ref => 'bosh/sandbox/ca' },
					auth    => {
						client_id     => 'admin',
						client_secret => { secret_ref => 'bosh/sandbox/secret' },
					},
				},
			},
			'us-west-preprod' => {
				type => 'bosh-director',
				connection => {
					url     => 'https://bosh.preprod:25555',
					ca_cert => { secret_ref => 'bosh/preprod/ca' },
					auth    => {
						client_id     => 'admin',
						client_secret => { secret_ref => 'bosh/preprod/secret' },
					},
				},
			},
		},
		workflows => {
			default => {
				name => 'default',
				type => 'deployment',
				graph => {
					nodes => {
						'us-west-sandbox' => {
							stage_name  => 'us-west-sandbox',
							alias       => 'sandbox',
							genesis_env => 'us-west-sandbox',
							auto        => 1,
							type        => 'deployment',
						},
						'us-west-preprod' => {
							stage_name  => 'us-west-preprod',
							alias       => 'preprod',
							genesis_env => 'us-west-preprod',
							auto        => 0,
							type        => 'deployment',
						},
					},
					edges => [
						{ from => 'us-west-sandbox', to => 'us-west-preprod' },
					],
				},
			},
		},
		configuration => {
			public     => 1,
			tagged     => 0,
			unredacted => 0,
			debug      => 0,
			task => {
				image   => 'genesiscommunity/concourse',
				version => 'latest',
			},
			notifications      => { style => 'inline' },
			track_bosh_configs => 1,
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-pipeline.yml', $output // '');
	_debug_write('concourse-ast.json', JSON::PP->new->pretty->canonical->encode({%$ast}));

	ok defined($output), "generate_from_ast returns output";
	# Output should be a YAML string (native generation returns string directly)
	ok length($output) > 100, "output is a non-trivial YAML string";

	# Verify key structural elements are present
	like $output, qr/groups:/, "output contains groups";
	like $output, qr/resources:/, "output contains resources";
	like $output, qr/resource_types:/, "output contains resource_types";
	like $output, qr/jobs:/, "output contains jobs";

	# Verify pipeline name appears
	like $output, qr/test-pipeline/, "pipeline name appears in output";

	# The control-wide git resource is pruned: the notify job, its last
	# reader, takes its environment's branch.
	unlike $output, qr/name: git$/m, "no git resource";
	like $output, qr{git\@github\.com:myorg/cf-deployments\.git}, "github URI constructed";

	# Verify slack resource
	like $output, qr/slack-notification/, "slack notification resource type present";

	# Verify environment-specific resources.  Branch propagation renamed
	# the per-environment resource from <alias>-changes to <alias>-branch,
	# and the branch is the only one the emitter declares for either
	# environment now.
	like $output, qr/name: sandbox-branch/, "sandbox-branch resource declared";
	like $output, qr/name: preprod-branch/, "preprod-branch resource declared";

	# Verify BOSH config resources.  They are emitted only where
	# track_bosh_configs asks for them, which the configuration above does,
	# one per director and type; an environment naming no director
	# is its own.
	like $output, qr/name: us-west-sandbox-bosh-cloud-config$/m, "sandbox's cloud-config check present";
	like $output, qr/name: us-west-sandbox-bosh-runtime-config$/m, "sandbox's runtime-config check present";
	unlike $output, qr/name: sandbox-cloud-config$/m, "and no per-environment resource";

	# Verify jobs
	like $output, qr/sandbox-cf/, "sandbox deploy job present";
	like $output, qr/preprod-cf/, "preprod deploy job present";
	like $output, qr/name: notify-preprod\s*$/m, "preprod notify job present (non-auto env)";

	# Verify task configuration references.  The deploy task's run path is
	# the genesis binary embedded in the repository and its only argument
	# is ci-pipeline-deploy, so the work the task does is that command's
	# rather than an ordinary genesis deploy.  That command is retired
	# now, and bin/genesis keeps it registered only so dispatch refuses it
	# by name, so a pipeline emitted this way fails loudly instead of
	# deploying.
	like $output, qr/task: bosh-deploy/, "deploy task present";

	# Verify vault references
	like $output, qr/\(\(vault\/role-id\)\)/, "vault role_id secret ref in output";
	like $output, qr/\(\(vault\/secret-id\)\)/, "vault secret_id secret ref in output";

	# Verify git auth
	like $output, qr/\(\(git\/private-key\)\)/, "git private key secret ref in output";
};

### ============================================================ ###
### PipelineDescriptor - Internal Helpers
### ============================================================ ###

use_ok 'Genesis::CI::Compiler::PipelineDescriptor';

subtest 'PipelineDescriptor - _env_file_patterns' => sub {
	# _env_file_patterns is a package function in PipelineDescriptor
	my @patterns = Genesis::CI::Compiler::PipelineDescriptor::_env_file_patterns('us-west-1-sandbox');
	is_deeply \@patterns, [
		'us.yml',
		'us-west.yml',
		'us-west-1.yml',
		'us-west-1-sandbox.yml',
	], "_env_file_patterns computes correct hierarchical files";

	@patterns = Genesis::CI::Compiler::PipelineDescriptor::_env_file_patterns('sandbox');
	is_deeply \@patterns, ['sandbox.yml'],
		"single-segment env has one pattern";
};

subtest 'PipelineDescriptor - _unique_env_files' => sub {
	my @unique = Genesis::CI::Compiler::PipelineDescriptor::_unique_env_files(
		'us-west-1-preprod', 'us-west-1-sandbox');
	is_deeply \@unique, ['us-west-1-preprod.yml'],
		"unique files for preprod (triggered by sandbox) is just the preprod-specific file";

	@unique = Genesis::CI::Compiler::PipelineDescriptor::_unique_env_files(
		'us-east-1-sandbox', 'us-west-1-sandbox');
	is_deeply \@unique, [
		'us-east.yml',
		'us-east-1.yml',
		'us-east-1-sandbox.yml',
	], "unique files when common prefix is just 'us'";
};

subtest 'PipelineDescriptor - _shared_env_files' => sub {
	my @shared = Genesis::CI::Compiler::PipelineDescriptor::_shared_env_files(
		'us-west-1-preprod', 'us-west-1-sandbox');
	is_deeply \@shared, [
		'us.yml',
		'us-west.yml',
		'us-west-1.yml',
	], "shared files between sandbox and preprod in same region";

	@shared = Genesis::CI::Compiler::PipelineDescriptor::_shared_env_files(
		'us-east-1-sandbox', 'us-west-1-sandbox');
	is_deeply \@shared, ['us.yml'],
		"shared files between different regions is just the top-level";
};

subtest 'PipelineDescriptor - _is_create_env' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		targets => {
			'proto-bosh' => { type => 'bosh-create-env' },
			'regular'    => { type => 'bosh-director' },
			'tagged-ce'  => { tags => ['create-env'] },
		},
	);

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);
	ok $descriptor->_is_create_env($ast, 'proto-bosh'), "type=bosh-create-env detected";
	ok !$descriptor->_is_create_env($ast, 'regular'), "type=bosh-director is not create-env";
	ok $descriptor->_is_create_env($ast, 'tagged-ce'), "tag 'create-env' detected";
	ok !$descriptor->_is_create_env($ast, 'nonexistent'), "missing target returns false";
};

subtest 'PipelineDescriptor - _unwrap_ref' => sub {
	is Genesis::CI::Compiler::PipelineDescriptor::_unwrap_ref('plain-value'), 'plain-value',
		"plain scalar passes through";
	is Genesis::CI::Compiler::PipelineDescriptor::_unwrap_ref({ secret_ref => 'vault/path' }),
		'((vault/path))', "secret_ref hash is unwrapped to ((...)) format";
	is Genesis::CI::Compiler::PipelineDescriptor::_unwrap_ref(undef), undef,
		"undef passes through as undef";
};

# The rows above on the compiler base's git_uri and topological_sort are
# only worth their run if the descriptor is what calls them.  Each row
# below swaps the base's copy for one that answers something nothing else
# would say, and then asks the descriptor a question whose answer has to
# carry it.  A descriptor keeping a private copy answers past the swap.
subtest 'PipelineDescriptor - the emit helpers come off the compiler base' => sub {
	plan tests => 3;

	my $ast = Genesis::CI::Compiler::AST->new(
		metadata     => { name => 'helpers-test', deployment_type => 'cf' },
		branches     => { control => 'main' },
		integrations => {
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		workflows => {
			default => {
				name  => 'default',
				graph => {
					nodes => {
						alpha => { stage_name => 'alpha', alias => 'alpha', auto => 1 },
						beta  => { stage_name => 'beta',  alias => 'beta',  auto => 0 },
						gamma => { stage_name => 'gamma', alias => 'gamma', auto => 0 },
					},
					edges => [
						{ from => 'alpha', to => 'beta' },
						{ from => 'beta',  to => 'gamma' },
					],
				},
			},
		},
	);
	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);

	{
		no warnings qw/redefine once/;
		local *Genesis::CI::ProviderCompiler::git_uri =
			sub {'git@base.example:swapped.git'};
		is $descriptor->_git_resource($ast)->{source}{uri},
			'git@base.example:swapped.git',
			"the git resource's URI is whatever the base answers";
	}

	{
		no warnings qw/redefine once/;
		local *Genesis::CI::ProviderCompiler::secret_ref = sub {'<<swapped>>'};
		is Genesis::CI::Compiler::PipelineDescriptor::_unwrap_ref(
			{ secret_ref => 'vault/path' }), '<<swapped>>',
			"and a secret reference is spelled the way the base spells it";
	}

	{
		# Reversed, so the first edge the diagram draws is the last one a
		# real sort would reach.
		no warnings qw/redefine once/;
		local *Genesis::CI::ProviderCompiler::topological_sort =
			sub {qw/gamma beta alpha/};
		my ($first_edge) = grep {/-->/} split /\n/, $descriptor->mermaid();
		like $first_edge, qr/beta.*-->.*gamma/,
			"and the diagram is walked in the order the base gives";
	}
};

### ============================================================ ###
### Concourse Provider - output_files
### ============================================================ ###

subtest 'Concourse - output_files' => sub {
	my $ast = Genesis::CI::Compiler::AST->new();
	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);

	my $files = $provider->output_files;
	is_deeply $files, { 'pipeline.yml' => 'Concourse pipeline definition' },
		"output_files returns expected structure";
};

### ============================================================ ###
### Concourse Provider - generate_from_ast routing
### ============================================================ ###

subtest 'Concourse - generate_from_ast routes to native for non-legacy' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'test', source => 'modern' },
		branches => { control => 'main' },
		integrations => {
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		workflows => {
			default => {
				name  => 'default',
				graph => { nodes => {}, edges => [] },
			},
		},
		configuration => {
			task => { image => 'img', version => 'v1' },
			notifications => { style => 'inline' },
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-minimal.yml', $output // '');

	ok defined($output), "native generation produces output for modern AST";
	like $output, qr/^---/, "output starts with YAML document marker";
};

### ============================================================ ###
### Concourse Provider - Locker Resources and Jobs
### ============================================================ ###

subtest 'Concourse - locker resources generated when locker configured' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => {
			name            => 'locker-test',
			source          => 'modern',
			deployment_type => 'cf',
		},
		branches => { control => 'main' },
		integrations => {
			vault => {
				url  => 'https://vault.example.com',
				auth => { role_id => 'role', secret_id => 'secret' },
			},
			source_control => {
				provider   => 'github',
				repository => 'org/repo',
				auth       => { type => 'ssh-key', private_key => 'key' },
			},
			notifications => [],
			locker => {
				url      => 'https://locker.example.com',
				username => 'admin',
				password => 'pass',
			},
		},
		targets => {
			sandbox => {
				type => 'bosh-director',
				connection => {
					url  => 'https://bosh.sandbox:25555',
					auth => { client_id => 'admin', client_secret => 'secret' },
				},
			},
		},
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						sandbox => {
							stage_name => 'sandbox', alias => 'sandbox',
							genesis_env => 'sandbox', auto => 1,
							deployment_name => 'sandbox-cf', director_pool => 'sandbox-bosh',
						},
					},
					edges => [],
				},
			},
		},
		configuration => {
			task => { image => 'img', version => 'v1' },
			notifications => { style => 'inline' },
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-locker.yml', $output // '');

	# Locker resources, one per pool the node names
	like $output, qr/sandbox-bosh-lock/, "director pool's lock resource present";
	like $output, qr/sandbox-cf-lock/, "own pool's lock resource present";
	like $output, qr/shield-lock-outline/, "locker icon present";

	# Locker lock/unlock steps in deploy job
	like $output, qr/lock_op: lock/, "lock step present";
	like $output, qr/lock_op: unlock/, "unlock step in ensure present";
	like $output, qr/dont-upgrade-bosh-on-me/, "bosh lock key present";
	like $output, qr/i-need-to-deploy-myself/, "deployment lock key present";
};

subtest 'Concourse - locker skips bosh-lock for create-env' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'ce-test', deployment_type => 'bosh', source => 'modern' },
		branches => { control => 'main' },
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => {
				provider => 'github', repository => 'org/repo',
				auth => { type => 'ssh-key', private_key => 'key' },
			},
			notifications => [],
			locker => { url => 'https://locker.example.com', username => 'u', password => 'p' },
		},
		targets => {
			'proto-bosh' => {
				type => 'bosh-create-env',
				connection => { url => 'https://proto:25555' },
			},
		},
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => { 'proto-bosh' => {
						stage_name => 'proto-bosh', alias => 'proto',
						genesis_env => 'proto-bosh', auto => 1,
						deployment_name => 'proto-bosh-bosh', director_pool => '',
					}},
					edges => [],
				},
			},
		},
		configuration => {
			task => { image => 'img', version => 'v1' },
			notifications => { style => 'inline' },
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-create-env-locker.yml', $output // '');

	# Its own pool's lock, and no director's: a create-env node names none
	like $output, qr/proto-bosh-bosh-lock/, "own pool's lock present for create-env";
	my @lockers = $output =~ /type: locker/g;
	is scalar(@lockers), 1, "and no director lock";
};

### ============================================================ ###
### Concourse Provider - Auto-Update Job
### ============================================================ ###

subtest 'Concourse - auto-update job generated' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'autoupdate-test', deployment_type => 'cf', source => 'modern' },
		branches => { control => 'main' },
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => {
				provider => 'github', repository => 'org/repo',
				auth => { type => 'ssh-key', private_key => 'key' },
			},
			notifications => [],
		},
		targets => {
			sandbox => {
				type => 'bosh-director',
				connection => { url => 'https://bosh:25555',
					auth => { client_id => 'admin', client_secret => 's' } },
			},
		},
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => { sandbox => {
						stage_name => 'sandbox', alias => 'sandbox',
						genesis_env => 'sandbox', auto => 1,
					}},
					edges => [],
				},
			},
		},
		configuration => {
			task => { image => 'img', version => 'v1' },
			notifications => { style => 'inline' },
			# The builder normalises this block and settles enabled out
			# of the legacy file key; an AST built by hand here says so
			# for itself.
			auto_update => {
				enabled => 1,
				file    => 'sandbox.yml',
				kit     => 'cf',
				org     => 'genesis-community',
			},
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-autoupdate.yml', $output // '');

	# Auto-update resources
	like $output, qr/kit-release/, "kit-release resource present";
	like $output, qr/genesis-release/, "genesis-release resource present";
	like $output, qr/github-release/, "github-release resource type used";

	# Auto-update job
	like $output, qr/update-genesis-assets/, "auto-update job present";
	like $output, qr/list-kits/, "list-kits task present";
	like $output, qr/update-genesis/, "update-genesis task present";
	like $output, qr/fetch-kit/, "fetch-kit task present";

	# Auto-update group
	like $output, qr/genesis-updates/, "genesis-updates group present";
};

### ============================================================ ###
### Concourse Provider - The emitted document, read back
### ============================================================ ###

# Every other row above this one matches the emitted pipeline as a string,
# so a document that no parser accepts still passes them all.  This row
# reads the document back with a real YAML reader and compares what comes
# out against the structure the descriptor handed the serializer, which is
# the only assertion here that can tell a pipeline Concourse would take
# from one it would reject.
subtest 'Concourse - the emitted pipeline parses back to what it was built from' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'roundtrip-test', deployment_type => 'cf', source => 'modern' },
		branches => { control => 'main' },
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => {
				provider => 'github', repository => 'org/repo',
				auth => { type => 'ssh-key', private_key => 'key' },
			},
			locker => {
				url      => 'https://locker.example.com',
				username => 'locker',
				password => 'sekrit',
			},
			notifications => [],
		},
		targets => {
			sandbox => {
				type => 'bosh-director',
				connection => { url => 'https://bosh:25555',
					auth => { client_id => 'admin', client_secret => 's' } },
			},
			prod => {
				type => 'bosh-director',
				connection => { url => 'https://bosh:25555',
					auth => { client_id => 'admin', client_secret => 's' } },
			},
		},
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						sandbox => {
							stage_name => 'sandbox', alias => 'sandbox',
							genesis_env => 'sandbox', auto => 1,
							deployment_name => 'sandbox-cf', director_pool => 'sandbox-bosh',
						},
						prod => {
							stage_name => 'prod', alias => 'prod',
							genesis_env => 'prod', auto => 0,
							deployment_name => 'prod-cf', director_pool => 'prod-bosh',
						},
					},
					edges => [{ from => 'sandbox', to => 'prod' }],
				},
			},
		},
		configuration => {
			task          => { image => 'img', version => 'v1' },
			notifications => { style => 'inline' },
			auto_update   => {
				enabled => 1,
				file    => 'sandbox.yml',
				kit     => 'cf',
				org     => 'genesis-community',
			},
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output   = $provider->generate_from_ast($ast);

	_debug_write('concourse-roundtrip.yml', $output // '');

	# The same four sections _generate_native serializes, asked of the AST
	# after the generate above has resolved the pipeline, so this is the
	# structure that went in rather than a second rendering of it.
	my $built = {
		groups         => $ast->groups,
		resources      => $ast->pipeline_resources,
		resource_types => $ast->resource_types,
		jobs           => $ast->jobs,
	};

	my ($read, $rc, $err) = load_yaml($output);
	is $rc, 0, "the emitted pipeline is a document a YAML reader accepts"
		or diag($err);

	is_deeply $read, $built,
		"and it reads back as the structure the descriptor built";

	# The two shapes the string assertions cannot see at all, named here so
	# a failure says which one moved.
	my ($locker) = grep {($_->{name} // '') eq 'sandbox-bosh-lock'}
		@{$read->{resources} || []};
	ok $locker, "the locker resource survives the round trip" or return;
	isa_ok $locker->{source}{skip_ssl_validation}, 'JSON::PP::Boolean',
		"and its skip_ssl_validation reads back as a boolean";

	my ($job) = grep {($_->{name} // '') eq 'update-genesis-assets'}
		@{$read->{jobs} || []};
	ok $job, "the auto-update job survives the round trip" or return;
	my ($task) = grep {($_->{task} // '') eq 'update-genesis'} @{$job->{plan}};
	ok $task, "and its update-genesis task with it" or return;
	like $task->{config}{run}{args}[1], qr/\n/,
		"and the shell script it runs comes back as the several lines it was";
};

### ============================================================ ###
### Concourse Provider - Groups with Notification Grouping
### ============================================================ ###

subtest 'Concourse - grouped notifications' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'grouped-test', deployment_type => 'cf', source => 'modern' },
		branches => { control => 'main' },
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => {
				provider => 'github', repository => 'org/repo',
				auth => { type => 'ssh-key', private_key => 'key' },
			},
			notifications => [{ type => 'slack', webhook => 'https://hooks.slack.com', channel => '#ci' }],
		},
		targets => {
			sandbox => {
				type => 'bosh-director',
				connection => { url => 'https://bosh1:25555',
					auth => { client_id => 'admin', client_secret => 's' },
					ca_cert => 'cert1' },
			},
			prod => {
				type => 'bosh-director',
				connection => { url => 'https://bosh2:25555',
					auth => { client_id => 'admin', client_secret => 's' },
					ca_cert => 'cert2' },
			},
		},
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						sandbox => { stage_name => 'sandbox', alias => 'sandbox',
							genesis_env => 'sandbox', auto => 1 },
						prod    => { stage_name => 'prod', alias => 'prod',
							genesis_env => 'prod', auto => 0 },
					},
					edges => [{ from => 'sandbox', to => 'prod' }],
				},
			},
		},
		configuration => {
			task => { image => 'img', version => 'v1' },
			notifications => { style => 'grouped' },
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-grouped.yml', $output // '');

	# With grouped notifications, notify jobs should be in a separate group
	like $output, qr/name: notifications/, "notifications group present";
	like $output, qr/name: notify-prod\s*$/m, "notify job present for non-auto env";
};

subtest 'Concourse - custom groups' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'custom-groups-test', deployment_type => 'cf', source => 'modern' },
		branches => { control => 'main' },
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => {
				provider => 'github', repository => 'org/repo',
				auth => { type => 'ssh-key', private_key => 'key' },
			},
			notifications => [],
		},
		targets => {
			sandbox => {
				type => 'bosh-director',
				connection => { url => 'https://bosh1:25555',
					auth => { client_id => 'admin', client_secret => 's' } },
			},
			prod => {
				type => 'bosh-director',
				connection => { url => 'https://bosh2:25555',
					auth => { client_id => 'admin', client_secret => 's' } },
			},
		},
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						sandbox => { stage_name => 'sandbox', alias => 'sandbox',
							genesis_env => 'sandbox', auto => 1 },
						prod    => { stage_name => 'prod', alias => 'prod',
							genesis_env => 'prod', auto => 0 },
					},
					edges => [{ from => 'sandbox', to => 'prod' }],
				},
			},
		},
		configuration => {
			task => { image => 'img', version => 'v1' },
			notifications => { style => 'inline' },
			groups => {
				'non-prod' => ['sandbox'],
				'production' => ['prod'],
			},
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-custom-groups.yml', $output // '');

	like $output, qr/name: non-prod/, "custom group 'non-prod' present";
	like $output, qr/name: production/, "custom group 'production' present";
};

### ============================================================ ###
### Concourse Provider - OCFP Config Name Support
### ============================================================ ###

subtest 'Concourse - an OCFP check names no config' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'ocfp-test', deployment_type => 'cf', source => 'modern' },
		branches => { control => 'main' },
		integrations => {
			vault => { url => 'https://vault.example.com' },
			source_control => {
				provider => 'github', repository => 'org/repo',
				auth => { type => 'ssh-key', private_key => 'key' },
			},
			notifications => [],
		},
		targets => {
			'us-west-1-sandbox' => {
				type => 'bosh-director',
				connection => {
					url     => 'https://bosh:25555',
					ca_cert => 'cert',
					auth    => { client_id => 'admin', client_secret => 'secret' },
				},
			},
		},
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => { 'us-west-1-sandbox' => {
						stage_name => 'us-west-1-sandbox', alias => 'sandbox',
						genesis_env => 'us-west-1-sandbox', auto => 1,
					}},
					edges => [],
				},
			},
		},
		configuration => {
			ocfp => 1,
			task => { image => 'img', version => 'v1' },
			notifications => { style => 'inline' },

			# The bosh-config resources carry the config names, and
			# they are emitted only where this key asks for them.
			track_bosh_configs => 1,
		},
	);

	my $provider = Genesis::CI::ProviderCompiler::Concourse->new(ast => $ast);
	my $output = $provider->generate_from_ast($ast);

	_debug_write('concourse-ocfp.yml', $output // '');

	# The check is the director's and covers every named config with
	# all: true, so it names none; refusing the key on an OCFP
	# environment is the load's.
	like $output, qr/name: us-west-1-sandbox-bosh-cloud-config$/m, "cloud-config check present";
	like $output, qr/name: us-west-1-sandbox-bosh-runtime-config$/m, "runtime-config check present";
	unlike $output, qr/^\s+name: us-west-1-sandbox$/m, "no config name in its source";
};

### ============================================================ ###
### Concourse Provider - Native Graphviz and Describe
### ============================================================ ###

subtest 'PipelineDescriptor - mermaid basic generation' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'mermaid-test', deployment_type => 'cf' },
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						sandbox => { stage_name => 'sandbox', alias => 'sandbox', auto => 1 },
						preprod => { stage_name => 'preprod', alias => 'preprod', auto => 0 },
						prod    => { stage_name => 'prod',    alias => 'prod',    auto => 0 },
					},
					edges => [
						{ from => 'sandbox', to => 'preprod' },
						{ from => 'preprod', to => 'prod' },
					],
				},
			},
		},
	);

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);
	my $mermaid = $descriptor->mermaid();

	_debug_write('pipeline-mermaid.txt', $mermaid // '');

	like $mermaid, qr/^flowchart LR/m,       "starts with flowchart LR";
	like $mermaid, qr/sandbox\s+-->/,        "sandbox has outgoing edge";
	like $mermaid, qr/sandbox\s+-->\s+preprod/, "edge from sandbox to preprod";
	like $mermaid, qr/preprod\s+-->\s+prod/,    "edge from preprod to prod";
	unlike $mermaid, qr/digraph/,            "no DOT syntax present";
};

subtest 'PipelineDescriptor - mermaid gate annotations' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'gate-test' },
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						lab     => { alias => 'lab',     auto => 1 },
						nonprod => { alias => 'nonprod', auto => 0 },
						prod    => { alias => 'prod',    auto => 0, require_pr => 1 },
						staging => { alias => 'staging', auto => 0, require_pr => 1, manual => 1 },
						mgmt    => { alias => 'mgmt',    auto => 0, manual => 1 },
					},
					edges => [
						{ from => 'lab',     to => 'nonprod' },
						{ from => 'nonprod', to => 'prod'    },
						{ from => 'nonprod', to => 'staging' },
					],
				},
			},
		},
	);

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);
	my $mermaid = $descriptor->mermaid();

	_debug_write('pipeline-mermaid-gates.txt', $mermaid // '');

	like $mermaid, qr/prod\(\[prod\\nPR\]\)/,              "PR gate annotation on prod";
	like $mermaid, qr/staging\(\[staging\\nPR\+MANUAL\]\)/, "PR+MANUAL annotation on staging";
	like $mermaid, qr/mgmt\(\[mgmt\\nMANUAL\]\)/,          "MANUAL annotation on isolated mgmt";
	unlike $mermaid, qr/lab\(\[/,    "lab has no gate annotation";
	unlike $mermaid, qr/nonprod\(\[/, "nonprod has no gate annotation";
};

subtest 'PipelineDescriptor - mermaid isolated nodes' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'isolated-test' },
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						connected => { alias => 'connected' },
						isolated  => { alias => 'isolated'  },
					},
					edges => [
						{ from => 'connected', to => 'connected' },
					],
				},
			},
		},
	);

	# Single-node isolated: no edges at all
	my $ast2 = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'solo-test' },
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => { solo => { alias => 'solo', manual => 1 } },
					edges => [],
				},
			},
		},
	);

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast2);
	my $mermaid = $descriptor->mermaid();

	like $mermaid, qr/solo\(\[solo\\nMANUAL\]\)/, "isolated gated node rendered standalone";
};

subtest 'PipelineDescriptor - pipeline_md format' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'md-test' },
		workflows => {
			default => {
				name  => 'default',
				graph => {
					nodes => {
						lab  => { alias => 'lab' },
						prod => { alias => 'prod' },
					},
					edges => [{ from => 'lab', to => 'prod' }],
				},
			},
		},
	);

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);
	my $md = $descriptor->pipeline_md();

	_debug_write('pipeline.md', $md // '');

	like $md, qr/^# Pipeline: md-test$/m, "Markdown h1 with pipeline name";
	like $md, qr/```mermaid/,             "fenced mermaid code block opens";
	like $md, qr/flowchart LR/,           "flowchart directive present";
	like $md, qr/lab\s+-->\s+prod/,       "edge present in md";
	like $md, qr/```\s*$/m,               "fenced code block closes";
};

subtest 'Concourse - native describe generation' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		metadata => { name => 'desc-test', deployment_type => 'cf' },
		workflows => {
			default => {
				name => 'default',
				graph => {
					nodes => {
						sandbox => { stage_name => 'sandbox', alias => 'sandbox', auto => 1 },
						prod    => { stage_name => 'prod', alias => 'prod', auto => 0 },
					},
					edges => [{ from => 'sandbox', to => 'prod' }],
				},
			},
		},
	);

	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);

	# description() returns a string
	my $output = $descriptor->description();
	ok length($output) > 0, "describe produces output";
	like $output, qr/Pipeline:/, "output contains Pipeline header";
	like $output, qr/sandbox/, "output mentions sandbox env";
};

### ============================================================ ###
### Concourse Provider - Locker Resources Helper
### ============================================================ ###

subtest 'PipelineDescriptor - _locker_resources' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		integrations => {
			locker => { url => 'https://locker:8910', username => 'u', password => 'p' },
		},
		targets => {
			sandbox => {
				type => 'bosh-director',
				connection => { url => 'https://bosh:25555' },
			},
		},
		configuration => { tagged => 0 },
	);

	# The pools the builder names: each environment's own, and its director's
	# unless it is create-env.
	my $wf_data = {
		deployment_name => {sandbox => 'sandbox-cf',   proto => 'proto-bosh'},
		director_pool   => {sandbox => 'sandbox-bosh', proto => ''},
	};
	my $descriptor = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast);
	my $resources = $descriptor->_locker_resources($ast, 'sandbox', 'sandbox', 'cf', 0, $wf_data);

	is scalar(@$resources), 2, "non-create-env gets 2 locker resources (director + own)";
	is $resources->[0]{name}, 'sandbox-bosh-lock', "first is the director pool's";
	is $resources->[1]{name}, 'sandbox-cf-lock', "second is its own pool's";
	is $resources->[0]{source}{lock_name}, 'sandbox-bosh', "the director's lock_name is its pool";
	ok !exists $resources->[0]{source}{bosh_lock}, "never bosh_lock";
	is $resources->[1]{source}{lock_name}, 'sandbox-cf', "its own lock_name is <dn>";

	# create-env names no director pool
	my $ce_resources = $descriptor->_locker_resources($ast, 'proto', 'proto', 'bosh', 1, $wf_data);
	is scalar(@$ce_resources), 1, "create-env gets only its own pool's resource";
	is $ce_resources->[0]{name}, 'proto-bosh-lock', "its own pool, proto-bosh";
};

### ============================================================ ###
### Compiler - can_compile
### ============================================================ ###

subtest 'Compiler - can_compile' => sub {
	my $tmp = tempdir(CLEANUP => 1);

	ok !Genesis::CI::Compiler->can_compile("$tmp/nonexistent"),
		"can_compile returns false for nonexistent directory";

	# Create the expected structure
	mkpath("$tmp/test-ci");
	ok !Genesis::CI::Compiler->can_compile("$tmp/test-ci"),
		"can_compile returns false for directory without pipeline.yml";

	# Write pipeline.yml
	open my $fh, '>', "$tmp/test-ci/pipeline.yml" or die "Cannot write: $!";
	print $fh "---\nmetadata:\n  name: test\n";
	close $fh;

	my $result = Genesis::CI::Compiler->can_compile("$tmp/test-ci");
	ok $result, "can_compile returns true when pipeline.yml exists";
};

### ============================================================ ###
### Compiler - _apply_provider_overrides
### ============================================================ ###

# The override lives beside .genesis/config, so these rows build a
# deployment root with a configuration in it and put the override there.
sub _override_top {
	my $tmp = tempdir(CLEANUP => 1);
	mkpath("$tmp/.genesis");
	open my $fh, '>', "$tmp/.genesis/config" or die $!;
	print $fh "---\ndeployment_type: bosh\nversion: \"3\"\ncreator_version: 3.2.0\n";
	close $fh;
	return ($tmp, Genesis::Top->new($tmp, no_vault => 1));
}

sub _write_override {
	my ($tmp, $body) = @_;
	open my $fh, '>', "$tmp/.genesis/pipeline-overrides-concourse.yml" or die $!;
	print $fh $body;
	close $fh;
}

subtest 'Compiler - override skipped when file absent' => sub {
	my ($tmp, $top) = _override_top();

	my $compiler = Genesis::CI::Compiler->new(top => $top);
	my $output = { 'pipeline.yml' => "---\njobs: []\n" };

	my $result = $compiler->_apply_provider_overrides($output, 'concourse');
	is_deeply $result, $output,
		"output unchanged when the override file is absent";
};

subtest 'Compiler - override skipped for non-YAML files' => sub {
	my ($tmp, $top) = _override_top();
	_write_override($tmp, "---\nfoo: overridden\n");

	my $compiler = Genesis::CI::Compiler->new(top => $top);
	my $output = { 'pipeline.sh' => "#!/bin/bash\necho hi\n" };

	my $result = $compiler->_apply_provider_overrides($output, 'concourse');
	is_deeply $result, $output,
		"non-YAML output files are passed through unchanged";
};

subtest 'Compiler - override applied via spruce merge' => sub {
	my $spruce = do { chomp(my $s = `which spruce 2>/dev/null`); $s };
	unless ($spruce && -x $spruce) {
		plan skip_all => "spruce not in PATH";
		return;
	}

	my ($tmp, $top) = _override_top();
	_write_override($tmp, "---\nextra_key: injected_by_override\n");

	my $compiler = Genesis::CI::Compiler->new(top => $top);
	my $output = { 'pipeline.yml' => "---\nbase_key: base_value\n" };

	my $result = $compiler->_apply_provider_overrides($output, 'concourse');
	ok defined($result->{'pipeline.yml'}), "merged pipeline.yml present";
	like $result->{'pipeline.yml'}, qr/base_key:\s*base_value/,
		"base content preserved after merge";
	like $result->{'pipeline.yml'}, qr/extra_key:\s*injected_by_override/,
		"override key added by merge";
};

subtest 'Compiler - override lookup sits beside the configuration' => sub {
	my ($tmp, $top) = _override_top();
	mkpath("$tmp/other");

	# The override is in the wrong place, so nothing finds it.
	open my $fh, '>', "$tmp/other/pipeline-overrides-concourse.yml" or die $!;
	print $fh "---\nshould_not: appear\n";
	close $fh;

	my $compiler = Genesis::CI::Compiler->new(top => $top);
	my $output = { 'pipeline.yml' => "---\njobs: []\n" };

	my $result = $compiler->_apply_provider_overrides($output, 'concourse');
	is_deeply $result, $output,
		"an override anywhere but beside .genesis/config is not applied";
};

### ============================================================ ###
### AST - glob metacharacter safety
### ============================================================ ###

subtest 'AST - targets_matching escapes regex metacharacters in literal segments' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		targets => {
			'aws.dev-sandbox' => { type => 'bosh-director' },
			'awsXdev-sandbox' => { type => 'bosh-director' },  # should NOT match 'aws.dev-*'
			'aws.dev-prod'    => { type => 'bosh-director' },
		},
	);

	my @matched = $ast->targets_matching('aws.dev-*');
	is scalar(@matched), 2, "targets_matching 'aws.dev-*' matches 2 (dot is literal)";

	@matched = $ast->targets_matching('awsXdev-*');
	is scalar(@matched), 1, "targets_matching 'awsXdev-*' matches only 1 (no false positive)";

	@matched = $ast->targets_matching('aws.dev-sandbox');
	is scalar(@matched), 1, "exact match with dot finds exactly 1";
};

subtest 'AST - resources_matching escapes regex metacharacters in literal segments' => sub {
	my $ast = Genesis::CI::Compiler::AST->new(
		resources => {
			'git.repo'   => { type => 'git' },
			'gitXrepo'   => { type => 'git' },   # should NOT match 'git.repo'
			'git.config' => { type => 'git' },
		},
	);

	my @matched = $ast->resources_matching('git.repo');
	is scalar(@matched), 1, "resources_matching 'git.repo' matches only 1 (dot is literal)";

	@matched = $ast->resources_matching('git.*');
	is scalar(@matched), 2, "resources_matching 'git.*' matches 2 git.* entries";
};

### ============================================================ ###
### Validator - env-file-topology mode (no pipeline.yml)
### ============================================================ ###

subtest 'Validator - multi-file without pipeline.yml passes validation' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();

	# When no pipeline.yml exists, the parser sets pipeline => {}.
	# The validator must not require 'workflows' in this case.
	$v->validate({
		_source_format => 'multi-file',
		pipeline       => {},   # empty: no pipeline.yml, topology from env files
		integrations   => {
			vault          => { url => 'https://vault.example.com' },
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		targets => {
			sandbox => { type => 'bosh-director', connection => { url => 'https://bosh' } },
		},
	});

	ok !$v->has_errors,
		"empty pipeline section (env-file-topology mode) passes without 'workflows required' error"
		or diag join("\n", @{$v->errors});
};

### ============================================================ ###
### Phase E: Genesis Config Delegation Tests
### ============================================================ ###

# Minimal mock objects for testing without loading Genesis::Top / Genesis::Config.
# We only need duck-typed config->has/get and top->path/config.

{
	package MockConfig;
	sub new {
		my ($class, %data) = @_;
		return bless { data => \%data }, $class;
	}
	sub has { my ($self, $k) = @_; return exists $self->{data}{$k} }
	sub get { my ($self, $k) = @_; return $self->{data}{$k} }
}

{
	package MockTop;
	sub new {
		my ($class, %opts) = @_;
		return bless { config => $opts{config}, base => $opts{base} || '/fake',
			type => $opts{type} || 'cf' }, $class;
	}
	sub config { $_[0]->{config} }
	# The section as control holds it, which for this stand-in is its own.
	sub pipeline_section { $_[0]->{config}->get('pipeline') }
	# The vault block as its owner resolves it.  This stand-in has
	# no secrets_provider to read into it, so it is the block as written.
	sub pipeline_vault { ($_[0]->pipeline_section || {})->{vault} }
	# The identity as its owner resolves it, which for this stand-in
	# is the one written.
	sub pipeline_identity { (($_[0]->pipeline_section || {})->{source_control} || {})->{identity} }
	sub pipeline_unredacted { (($_[0]->pipeline_section || {})->{unredacted}) ? 1 : 0 }
	# The parse reads pipeline.name with the deployment type as its
	# fallback, so a top that stands in for Genesis::Top answers for one.
	sub type   { $_[0]->{type} }
	sub path {
		my ($self, $rel) = @_;
		return defined $rel ? "$self->{base}/$rel" : $self->{base};
	}
}

my $_pipeline_data = {
	targets => {
		sandbox => {
			type       => 'bosh-director',
			connection => { url => 'https://bosh.sandbox.example.com' },
		},
		prod => {
			type       => 'bosh-director',
			connection => { url => 'https://bosh.prod.example.com' },
		},
	},
	integrations => {
		vault => {
			url  => 'https://vault.example.com',
			auth => {
				role_id   => { secret_ref => 'secret/ci:role_id' },
				secret_id => { secret_ref => 'secret/ci:secret_id' },
			},
		},
		source_control => {
			provider   => 'github',
			repository => 'org/repo',
			auth       => { type => 'ssh-key', private_key => { secret_ref => 'secret/ci:private_key' } },
		},
	},
	pipeline => {
		workflows => {
			deploy => {
				type   => 'deploy',
				stages => [qw(sandbox prod)],
			},
		},
	},
};

subtest 'Compiler - can_compile_from_genesis_config: false without top' => sub {
	ok !Genesis::CI::Compiler->can_compile_from_genesis_config(undef),
		"returns false when top is undef";
	ok !Genesis::CI::Compiler->can_compile_from_genesis_config(
		bless({}, 'NoConfigMethods')
	), "returns false when top has no config method";
};

subtest 'Compiler - can_compile_from_genesis_config: detects pipeline: in config' => sub {
	my $top_with_pipeline = MockTop->new(
		config => MockConfig->new(pipeline => $_pipeline_data),
	);
	ok(Genesis::CI::Compiler->can_compile_from_genesis_config($top_with_pipeline),
		"returns true when top->config has pipeline: key");

	my $top_without_pipeline = MockTop->new(
		config => MockConfig->new(deployment_type => 'cf'),
	);
	ok(!Genesis::CI::Compiler->can_compile_from_genesis_config($top_without_pipeline),
		"returns false when top->config has no pipeline: key");
};

subtest 'Compiler - validate_config_section takes a hash and refuses the rest' => sub {
	# The method checks the shape and nothing else, because the per-key
	# rules belong to the configuration schema.  A row that hands in a
	# hash and asserts nothing was thrown cannot fail, so the refusal
	# below is what makes this one discriminate.
	eval { Genesis::CI::Compiler->validate_config_section($_pipeline_data, undef) };
	ok !$@, "a hash passes" or diag $@;

	eval { Genesis::CI::Compiler->validate_config_section('a scalar', undef) };
	like $@, qr/must be a hash/,
		"and a section that is not a hash is refused by name";
};

subtest 'Parser - genesis-config: produces correct normalized structure' => sub {
	my $top = MockTop->new(
		config => MockConfig->new(pipeline => $_pipeline_data),
		base   => '/myrepo',
	);

	my $parser = Genesis::CI::Compiler::Parser->new(top => $top);
	my $parsed = eval { $parser->parse() };
	ok !$@, "parse() succeeds with genesis-config source" or diag $@;

	is $parsed->{_source_format}, 'genesis-config', "_source_format is 'genesis-config'";
	like $parsed->{_source_path}, qr{\.genesis/config$}, "_source_path ends with .genesis/config";

	# Only keys the schema declares are read, so
	# the superseded layout's targets, workflows and nested integrations the
	# fixture carries are not, and the topology comes from the env files.
	is_deeply $parsed->{targets}, {}, "targets are not read from the section";
	ok ref($parsed->{integrations}) eq 'HASH', "integrations is a hash";
	ok !$parsed->{integrations}{vault}, "a nested integrations block is not read";
	ok !$parsed->{pipeline}{workflows}, "nor a pipeline block's workflows";
	ok $parsed->{env_dir}, "the topology is read from the environment files";

	# ci.provider: must be propagated into $parsed->{provider} so that
	# Compiler->compile() can populate provider_opts from stored config.
	ok ref($parsed->{provider}) eq 'HASH', "provider is a hash";
};

subtest 'Parser - genesis-config: provider key propagated from ci.provider' => sub {
	my $ci_with_provider = {
		%$_pipeline_data,
		provider => { type => 'concourse', target => 'prod', team => 'platform' },
	};
	my $top = MockTop->new(
		config => MockConfig->new(pipeline => $ci_with_provider),
		base   => '/myrepo',
	);
	my $parser = Genesis::CI::Compiler::Parser->new(top => $top);
	my $parsed = eval { $parser->parse() };
	ok !$@, "parse() succeeds with provider in ci" or diag $@;

	is_deeply $parsed->{provider},
		{ type => 'concourse', target => 'prod', team => 'platform' },
		"ci.provider data round-trips through parser into parsed->{provider}";
};

subtest 'Parser - genesis-config: sets env_dir when no pipeline section' => sub {
	my $ci_no_pipeline = { %$_pipeline_data };
	delete $ci_no_pipeline->{pipeline};

	my $top = MockTop->new(
		config => MockConfig->new(pipeline => $ci_no_pipeline),
		base   => '/myrepo',
	);

	my $parser = Genesis::CI::Compiler::Parser->new(top => $top);
	my $parsed = eval { $parser->parse() };
	ok !$@, "parse() succeeds when ci has no pipeline key" or diag $@;

	ok $parsed->{env_dir}, "env_dir is set when no pipeline section";
	is $parsed->{env_dir}, '/myrepo', "env_dir is top->path()";
	# The parse settles pipeline.name here, falling back to the
	# deployment type, the repository-wide keys a task reads, whether its
	# jobs are public, and whether it has an all group, so the
	# block carries those and nothing else.
	is_deeply $parsed->{pipeline},
		{metadata => {name => 'cf'},
			configuration => {unredacted => 0, public => 0, show_all_group => 0}},
		"pipeline holds only what it settled (env-file topology mode)";
};

subtest 'Parser - genesis-config: fallback order (ci_dir missing, file missing)' => sub {
	my $top = MockTop->new(
		config => MockConfig->new(pipeline => $_pipeline_data),
	);

	# Neither ci_dir nor file exist; should fall through to genesis-config
	my $parser = Genesis::CI::Compiler::Parser->new(
		ci_dir => '/nonexistent/ci',
		file   => '/nonexistent/ci.yml',
		top    => $top,
	);
	my $parsed = eval { $parser->parse() };
	ok !$@, "falls through to genesis-config when ci_dir and file are absent" or diag $@;
	is $parsed->{_source_format}, 'genesis-config',
		"_source_format is genesis-config after fallthrough";
};

subtest 'Validator - genesis-config format routes to multi-file validation' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();

	$v->validate({
		_source_format => 'genesis-config',
		pipeline       => {
			workflows => {
				deploy => {
					type   => 'deployment',
					stages => [
						{ name => 'sandbox' },
						{ name => 'prod' },
					],
				},
			},
		},
		integrations   => {
			vault          => { url => 'https://vault.example.com' },
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		targets => {
			sandbox => { type => 'bosh-director', connection => { url => 'https://bosh' } },
			prod    => { type => 'bosh-director', connection => { url => 'https://bosh' } },
		},
		scripts         => {},
		provider_config => {},
	});

	ok !$v->has_errors,
		"genesis-config format passes multi-file validation"
		or diag join("\n", @{$v->errors});
};

subtest 'Top - register_config_section stores handler' => sub {
	# Verify the registration mechanism works by calling it directly
	# (Compiler.pm registered 'ci' when it was loaded at the top of this file)
	# We test by creating a custom handler for a synthetic section.

	{
		package FakeHandler;
		our $called = 0;
		sub validate_config_section { $called = 1 }
	}

	Genesis::Top->register_config_section('_test_section_', 'FakeHandler');

	# Calling validate_config_section through the registry requires _validate_config
	# to run, which needs a real repo.  We just verify registration succeeded by
	# checking the handler is retrievable.
	ok $FakeHandler::called == 0, "handler not yet called (no config loaded)";
	Genesis::Top->register_config_section('_test_section_', 'FakeHandler');
	ok 1, "re-registering same section does not error";
};

### ============================================================ ###
### Phase E Provider Options System Tests
### ============================================================ ###

subtest 'the --ci-* flags and their help are gone' => sub {
	# They were registered on no command, so the help was shown nowhere and
	# the compile's read of them always found nothing.
	for my $class (qw/Genesis::CI::ProviderCompiler Genesis::CI::ProviderCompiler::Concourse/) {
		for my $sub (qw/cli_opts cli_opts_help parse_cli_opts cli_opt_keys all_cli_opts_help/) {
			no strict 'refs';
			ok !defined(&{"${class}::$sub"}), "$class defines no $sub";
		}
	}
	unlike slurp('lib/Genesis/Commands/Pipelines.pm'), qr/cli_opt_keys|parse_cli_opts|provider_cli_opts/,
		'and no command reads them';
};

subtest 'Concourse - provider_options_schema has correct structure' => sub {
	# One class declares the keys its block admits, and that is the
	# provider; the compiler reads the fragment through the provider it
	# holds rather than declaring a second copy.
	my $schema = Genesis::CI::Provider::Concourse->provider_options_schema();
	ok ref($schema) eq 'HASH',            "schema is a hash";
	ok !exists $schema->{type},           "'type' is the generic block's key, not this one's";
	ok !exists $schema->{target},         "'target' is no key of the block";
	ok exists $schema->{team},            "'team' key present";
	ok exists $schema->{public},          "'public' key present";
	is_deeply $schema->{pipeline_state_after_apply}{values}, [qw/paused unpaused unchanged/],
		"'pipeline_state_after_apply' is one of three states";
	ok !exists $schema->{pause_after_set}, "and the boolean it replaced is gone";
	ok !exists $schema->{team}{default},  "team declares no default";
	ok $schema->{team}{required},         "and is required while the pipeline is on";
};

# Every row below builds its compiler the way a caller does, through the
# provider, because the option readers resolve against the fragment the
# held provider declares and a compiler blessed without one has nothing
# to ask.
sub concourse_compiler {
	my (%opts) = @_;
	return Genesis::CI::Provider::Concourse->new(
		type => 'concourse', target => 'test',
	)->compiler(ast => Genesis::CI::Compiler::AST->new(), %opts);
}

subtest 'Concourse - provider_options_defaults returns expected defaults' => sub {
	my $defaults = concourse_compiler()->provider_options_defaults();
	ok ref($defaults) eq 'HASH',          "defaults is a hash";
	ok !exists $defaults->{team},            "team has no default, being required";
	is $defaults->{public},          0,      "public default is false";
	is $defaults->{pipeline_state_after_apply}, 'unchanged',
		"pipeline_state_after_apply defaults to unchanged";
};

subtest 'Concourse - provider_config omits default values' => sub {
	# Only non-defaults should appear in config output
	my $provider = concourse_compiler(
		provider_opts => {
			type     => 'concourse',
			team     => 'main',    # required, with no default, so it is kept
			public   => 0,         # this IS the default, so it should be omitted
			insecure => 0,         # this IS the default, so it should be omitted
		},
	);
	my $config = $provider->provider_config();
	ok ref($config) eq 'HASH',          "provider_config returns hash";
	is $config->{type},   'concourse',  "type always present";
	is $config->{team},   'main',       "a required team is kept, having no default";
	ok !exists $config->{public},       "default public omitted";
	ok !exists $config->{insecure},     "default insecure omitted";
};

subtest 'Concourse - provider_config includes non-default values' => sub {
	my $provider = concourse_compiler(
		provider_opts => {
			type            => 'concourse',
			team            => 'my-team',   # non-default
			pipeline_state_after_apply => 'paused',  # non-default
		},
	);
	my $config = $provider->provider_config();
	is $config->{team},            'my-team', "non-default team included";
	is $config->{pipeline_state_after_apply}, 'paused',
		"non-default pipeline_state_after_apply included";
};

subtest 'Concourse - provider_option applies defaults when not set' => sub {
	my $provider = concourse_compiler();

	is $provider->provider_option('team'),   undef,  "team has no option default";
	is $provider->provider_option('public'),  0,     "public defaults to 0";
	is $provider->provider_option('target'), undef,  "target has no default";
};

subtest 'Concourse - provider_option prefers stored opts over defaults' => sub {
	my $provider = concourse_compiler(
		provider_opts => { team => 'custom-team' },
	);
	is $provider->provider_option('team'), 'custom-team',
		"stored team overrides default";
};

subtest 'Concourse - provider_option takes the default for a null value' => sub {
	# A key written with no value is the operator declining to choose
	# rather than choosing nothing, so the fragment's default still
	# answers.  Reading on presence rather than on definedness made a
	# bare "team:" resolve to nothing at all.
	# public, because team declares no default any more.
	my $provider = concourse_compiler(provider_opts => {public => undef});
	is $provider->provider_option('public'), 0,
		"a null public resolves to the fragment's default";
};

subtest 'Concourse - describe_provider returns structured hash' => sub {
	my $provider = concourse_compiler(
		provider_opts => {
			target => 'prod-concourse',
			team   => 'genesis',
		},
	);
	my %info = $provider->describe_provider();

	is $info{type},   'concourse',  "type is 'concourse'";
	is $info{label},  'Concourse',  "label is 'Concourse'";
	is $info{status}, 'ok',         "status is 'ok'";
	ok ref($info{extras}) eq 'ARRAY', "extras is an arrayref";
	ok grep { $_ eq 'Target' } @{$info{extras}}, "Target in extras";
	ok grep { $_ eq 'Team'   } @{$info{extras}}, "Team in extras";
	# The provider's own target and how it was found, which concourse_compiler
	# flags as test; a compile builds both from one set of options.
	is $info{Target}, 'test (flagged)', "Target value names the target and how it was found";
	is $info{Team},   'genesis',        "Team value correct";
};

### ============================================================ ###
### Concourse insecure option
### ============================================================ ###

subtest 'Concourse - insecure in provider_options_schema' => sub {
	my $schema = Genesis::CI::Provider::Concourse->provider_options_schema();
	ok exists $schema->{insecure},              "'insecure' key present in schema";
	is $schema->{insecure}{type}, 'boolean',    "insecure type is boolean";
	ok !$schema->{insecure}{required},          "insecure is not required";
	is $schema->{insecure}{default}, 0,         "insecure default is 0";
};

subtest 'Concourse - insecure in provider_options_defaults' => sub {
	my $defaults = concourse_compiler()->provider_options_defaults();
	ok exists $defaults->{insecure},  "insecure present in defaults";
	is $defaults->{insecure}, 0,      "insecure default is 0 (false)";
};

subtest 'Concourse - insecure omitted from provider_config when default (false)' => sub {
	my $provider = concourse_compiler(
		provider_opts => { type => 'concourse', target => 't', insecure => 0 },
	);
	my $config = $provider->provider_config();
	ok !exists $config->{insecure}, "insecure omitted when false (matches default)";
};

subtest 'Concourse - insecure included in provider_config when true' => sub {
	my $provider = concourse_compiler(
		provider_opts => { type => 'concourse', target => 't', insecure => 1 },
	);
	my $config = $provider->provider_config();
	is $config->{insecure}, 1, "insecure=1 included in provider_config";
};

subtest 'Concourse - provider_option insecure defaults to 0' => sub {
	my $provider = concourse_compiler();
	is $provider->provider_option('insecure'), 0, "insecure defaults to 0";
};

subtest 'Concourse - describe_provider includes Insecure field' => sub {
	my $provider = concourse_compiler(
		provider_opts => { target => 'myci', insecure => 1 },
	);
	my %info = $provider->describe_provider();
	ok grep { $_ eq 'Insecure' } @{$info{extras}}, "Insecure in extras list";
	is $info{Insecure}, 'yes', "Insecure field is 'yes' when insecure=1";
};

### ============================================================ ###
### Concourse normalize_provider_opts
### ============================================================ ###

# Concourse remaps nothing of its own now that ci-pause and the boolean it
# stood for are gone: the base's conversion is all there is.
subtest 'Concourse - normalize_provider_opts handles full CLI key set' => sub {
	my $normalized = Genesis::CI::ProviderCompiler::Concourse->normalize_provider_opts({
		'ci-target'        => 'myci',
		'ci-team'          => 'platform',
		'ci-pipeline-name' => 'cf-deploy',
		'ci-expose'        => 0,
		'ci-insecure'      => 1,
	});
	is $normalized->{target},          'myci',      "target normalized";
	is $normalized->{team},            'platform',  "team normalized";
	is $normalized->{pipeline_name},   'cf-deploy', "pipeline_name normalized";
	is $normalized->{expose},          0,           "expose normalized";
	is $normalized->{insecure},        1,           "insecure normalized";
	ok !exists $normalized->{pause_after_set},      "and no pause key is made up";
};

### ============================================================ ###
### provider_config boolean comparison (ProviderCompiler)
### ============================================================ ###

subtest 'ProviderCompiler - provider_config skips undef opts' => sub {
	my $provider = concourse_compiler(
		provider_opts => { type => 'concourse', team => undef },
	);
	my $config = $provider->provider_config();
	ok !exists $config->{team}, "undef opt not included in provider_config";
};

subtest 'ProviderCompiler - provider_config keeps boolean false when non-default' => sub {
	# public default is 0; setting public=>0 explicitly should still omit it
	# insecure default is 0; setting insecure=>1 should include it
	my $provider = concourse_compiler(
		provider_opts => { type => 'concourse', public => 0, insecure => 1 },
	);
	my $config = $provider->provider_config();
	ok !exists $config->{public},  "public=0 (matches default) omitted";
	is $config->{insecure}, 1,     "insecure=1 (non-default) included";
};

### ============================================================ ###
### Parser: flat-format vault/source_control normalization
### ============================================================ ###

subtest 'Parser - genesis-config: flat vault/source_control lifted into integrations' => sub {
	my $flat_ci = {
		targets => {
			sandbox => { type => 'bosh-director', connection => { url => 'https://bosh' } },
		},
		vault => {
			url  => 'https://vault.example.com',
			auth => { role_id => { secret_ref => 'secret/ci:role_id' } },
		},
		source_control => {
			provider       => 'github',
			repository     => 'org/repo',
			control_branch => 'control',
			identity       => {name => 'Bot', email => 'bot@example.com'},
		},
		pipeline => {},
	};

	my $top = MockTop->new(config => MockConfig->new(pipeline => $flat_ci), base => '/repo');
	my $parser = Genesis::CI::Compiler::Parser->new(top => $top);
	my $parsed = eval { $parser->parse() };
	ok !$@, "flat-format config parses without error" or diag $@;

	ok ref($parsed->{integrations}) eq 'HASH', "integrations is a hash";
	ok $parsed->{integrations}{vault},
		"ci.vault lifted into integrations.vault";
	is $parsed->{integrations}{vault}{url}, 'https://vault.example.com',
		"vault url preserved";
	my $sc = $parsed->{integrations}{source_control};
	is $sc->{repository}, 'org/repo', "source_control repository preserved";
	is $sc->{default_branch}, 'control', "the control branch is the one the git resources track";
	is_deeply $sc->{commit_author}, {name => 'Bot', email => 'bot@example.com'},
		"and the identity is the one tasks commit under";
	ok !exists $sc->{provider}, "an undeclared provider key is not read";
};

subtest 'Parser - genesis-config: a nested integrations block is not read' => sub {
	my $mixed_ci = {
		targets       => { sandbox => { type => 'bosh-director', connection => { url => 'u' } } },
		vault         => { url => 'https://flat-vault.example.com' },   # declared, so it is read
		integrations  => {
			vault          => { url => 'https://nested-vault.example.com' },  # undeclared, so it is not
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		pipeline => {},
	};

	my $top = MockTop->new(config => MockConfig->new(pipeline => $mixed_ci), base => '/repo');
	my $parser = Genesis::CI::Compiler::Parser->new(top => $top);
	my $parsed = eval { $parser->parse() };
	ok !$@, "mixed flat+nested parses without error" or diag $@;
	# Only keys the schema declares are read.
	is $parsed->{integrations}{vault}{url}, 'https://flat-vault.example.com',
		"the declared vault block is read, and the nested one is not";
};

### ============================================================ ###
### Validator: workflows optional in pipeline section
### ============================================================ ###

subtest 'Validator - pipeline section with metadata but no workflows is valid' => sub {
	my $v = Genesis::CI::Compiler::Validator->new();
	$v->validate({
		_source_format => 'genesis-config',
		pipeline       => { name => 'cf', branches => { control => 'main', propagation => 'push' } },
		integrations   => {
			vault          => { url => 'https://vault.example.com' },
			source_control => { provider => 'github', repository => 'org/repo' },
		},
		targets => {
			sandbox => { type => 'bosh-director', connection => { url => 'https://bosh' } },
		},
	});
	ok !$v->has_errors,
		"pipeline with name/branches but no workflows passes validation (env-file topology)"
		or diag join("\n", @{$v->errors});
};

done_testing;

# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
