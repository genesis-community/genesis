package Genesis::CI::Compiler::ASTBuilder;
use strict;
use warnings;

use Genesis;
use Genesis::Top ();
use Genesis::CI::Compiler::AST;
use JSON::PP;

### Constructor {{{

# new - create a new AST builder {{{
sub new {
	my ($class, %opts) = @_;

	return bless({
		top     => $opts{top},
		env_dir => $opts{env_dir},
	}, $class);
}

# }}}
# }}}
### Public Methods {{{

# build - build AST from parsed config and discovered scripts {{{
sub build {
	my ($self, $parsed, $scripts) = @_;

	my %ast_data;

	if ($parsed->{_source_format} eq 'legacy') {
		%ast_data = $self->_build_from_legacy($parsed, $scripts);
	} else {
		%ast_data = $self->_build_from_multi_file($parsed, $scripts);
	}

	return Genesis::CI::Compiler::AST->new(%ast_data);
}

# }}}
# }}}
### Legacy Format Builder {{{

# _build_from_legacy - build AST from legacy ci.yml parsed config {{{
sub _build_from_legacy {
	my ($self, $parsed, $scripts) = @_;

	my $p = $parsed->{_legacy_raw}{pipeline};

	# Metadata
	my $metadata = {
		name            => $p->{name},
		version         => '1.0',
		source          => 'legacy',
		source_file     => $parsed->{_source_path},
		deployment_type => ($self->{top} ? $self->{top}->type : undef),
	};

	# Branches
	my $branches = {
		Genesis::Top::CI_PIPELINE_CONTROL_KEY() => $p->{git}{branch} || 'master',
		target_prefix => 'target/',
	};

	# Integrations (already normalized by parser)
	my $integrations = $parsed->{integrations};

	# Normalize Slack config; apply legacy style flag
	_normalize_slack_config($integrations);
	if (my $s = $integrations->{slack}) {
		$s->{style} //= do {
			my $raw = $p->{notifications} || '';
			$raw eq 'grouped' ? 'grouped' : 'per-env';
		};
	}

	# Targets (already normalized by parser)
	my $targets_data = $parsed->{targets}{targets} || $parsed->{targets};

	# Build workflows from parsed layout data
	my $workflows = $self->_build_legacy_workflows($parsed, $p);

	# Configuration
	my $configuration = {
		public      => _yaml_bool($p->{public}, 0),
		tagged      => _yaml_bool($p->{tagged}, 0),
		unredacted  => _yaml_bool($p->{unredacted}, 0),
		ocfp        => _yaml_bool($p->{ocfp}, 0),
		debug       => $p->{debug} || 0,
		task        => {
			image      => ($p->{task}{image}
				? ($p->{registry} && $p->{registry}{uri} ? "$p->{registry}{uri}/" : '').$p->{task}{image}
				: 'genesiscommunity/concourse'),
			version    => ($p->{task}{version} || 'latest'),
			privileged => ($p->{task}{privileged} || []),
		},
		registry     => $p->{registry},
		groups       => $p->{groups},
		errands      => $p->{errands},
		auto_update  => $p->{'auto-update'},
		notifications => {
			style => $p->{notifications} || 'inline',
		},
		'require-passed-caches' => $p->{'require-passed-caches'},
	};
	_normalize_auto_update($configuration->{auto_update});

	# Provider config - include legacy raw pipeline data for Concourse bridge
	my $provider_config = $parsed->{provider_config} || {};
	if ($parsed->{_legacy_raw}) {
		$provider_config->{concourse} = {
			_legacy_pipeline_raw => $parsed->{_legacy_raw}{pipeline},
		};
	}

	return (
		metadata        => $metadata,
		branches        => $branches,
		integrations    => $integrations,
		targets         => $targets_data,
		scripts         => $scripts || {},
		workflows       => $workflows,
		configuration   => $configuration,
		provider_config => $provider_config,
	);
}

# }}}
# _build_legacy_workflows - build workflow definitions from legacy layouts {{{
sub _build_legacy_workflows {
	my ($self, $parsed, $p) = @_;

	my $wf_data = $parsed->{pipeline}{workflows} || {};
	my $boshes  = $p->{boshes} || {};

	my %workflows;
	for my $layout_name (keys %$wf_data) {
		my $layout = $wf_data->{$layout_name};
		next unless ref($layout) eq 'HASH';

		my @environments = @{$layout->{environments} || []};
		my %will_trigger = %{$layout->{will_trigger} || {}};

		# Build aliases and genesis_envs maps
		my %aliases      = map { $_ => ($boshes->{$_}{alias}       || $_) } @environments;
		my %genesis_envs = map { $_ => ($boshes->{$_}{genesis_env} || $_) } @environments;

		# Auto-trigger environments, already expanded by Genesis::CI::Layout
		my %auto_envs = map { $_ => 1 } @{$layout->{_auto_envs} || []};

		# Build trigger map (inverse of will_trigger)
		my %triggers;
		for my $a (keys %will_trigger) {
			for my $b (@{$will_trigger{$a}}) {
				$triggers{$b} = $a;
			}
		}

		# Build the workflow graph
		my %nodes;
		my @edges;

		for my $env (@environments) {
			my $alias = $aliases{$env};
			$nodes{$env} = {
				stage_name  => $env,
				target_name => $env,
				alias       => $alias,
				genesis_env => $genesis_envs{$env},
				auto        => $auto_envs{$env} ? 1 : 0,
				type        => 'deployment',
			};
		}

		for my $from (keys %will_trigger) {
			for my $to (@{$will_trigger{$from}}) {
				push @edges, { from => $from, to => $to };
			}
		}

		# Enrich nodes with require_pr/manual from env files when available
		my $env_dir = $self->{env_dir}
			|| ($self->{top} ? $self->{top}->path() : undef);
		if ($env_dir) {
			my ($ef_nodes) = $self->build_from_env_files($env_dir);
			for my $env (keys %nodes) {
				my $ef = $ef_nodes->{$env} or next;
				$nodes{$env}{require_pr}          = $ef->{require_pr};
				$nodes{$env}{manual}              = $ef->{manual};
				$nodes{$env}{redeploy}            = $ef->{redeploy};
				$nodes{$env}{redeploy_cron_start} = $ef->{redeploy_cron_start};
				$nodes{$env}{redeploy_cron_stop}  = $ef->{redeploy_cron_stop};
				# bosh_parent only valid if the director is also in this pipeline
				my $bp    = $ef->{bosh_parent} // '';
				$nodes{$env}{bosh_parent}       = (exists $nodes{$bp}) ? $bp : '';
				$nodes{$env}{bosh_upgrade_lock} = 1;
			}
		}

		$workflows{$layout_name} = {
			name        => $layout_name,
			type        => 'legacy-deployment',
			triggers    => [],
			graph       => {
				nodes => \%nodes,
				edges => \@edges,
			},
			# Preserve legacy-specific data for the Concourse provider
			_legacy => {
				environments => \@environments,
				auto_envs    => [keys %auto_envs],
				aliases       => \%aliases,
				genesis_envs  => \%genesis_envs,
				will_trigger  => \%will_trigger,
				triggers      => \%triggers,
			},
		};
	}

	return \%workflows;
}

# }}}
# }}}
### Multi-File Format Builder {{{

# _build_from_multi_file - build AST from new multi-file parsed config {{{
sub _build_from_multi_file {
	my ($self, $parsed, $scripts) = @_;

	my $pipeline = $parsed->{pipeline} || {};

	# Metadata
	my $metadata = $pipeline->{metadata} || {};
	$metadata->{deployment_type} //= $self->{top}->type if $self->{top};

	# Branches
	my $branches = $pipeline->{branches} || {
		Genesis::Top::CI_PIPELINE_CONTROL_KEY() => 'main',
		target_prefix                            => 'target/',
	};

	# Integrations
	my $integrations = $parsed->{integrations} || {};

	# Normalize Slack config; default style if absent
	_normalize_slack_config($integrations);
	if (my $s = $integrations->{slack}) {
		$s->{style} //= 'per-env';
	}

	# Targets (legacy accessor)
	my $targets_data = $parsed->{targets}{targets} || $parsed->{targets} || {};

	# Build workflows: from pipeline.yml definitions when present; otherwise
	# derive topology from genesis.pipeline.* keys in env files (Phase A).
	my $workflow_defs = $pipeline->{workflows} || {};
	my $workflows;
	if (%$workflow_defs) {
		$workflows = $self->_build_modern_workflows($workflow_defs, $scripts);
	} else {
		my $env_dir = $parsed->{env_dir}
			|| $self->{env_dir}
			|| ($self->{top} ? $self->{top}->path : '.');
		my ($nodes, $edges) = $self->build_from_env_files($env_dir);
		$self->_add_lock_pools($nodes);
		$workflows = {
			default => {
				name     => 'default',
				type     => 'deployment',
				triggers => [],
				graph    => { nodes => $nodes, edges => $edges },
			},
		};
	}

	# Configuration
	my $configuration = $pipeline->{configuration} || {};
	_normalize_auto_update($configuration->{auto_update});

	# Provider config
	my $provider_config = $parsed->{provider_config} || {};

	# Generic pipeline extensions (from pipeline description)
	my $triggers  = $pipeline->{triggers}  || {};
	my $resources = $pipeline->{resources} || {};

	return (
		metadata        => $metadata,
		branches        => $branches,
		integrations    => $integrations,
		targets         => $targets_data,
		scripts         => $scripts || {},
		workflows       => $workflows,
		configuration   => $configuration,
		provider_config => $provider_config,
		triggers        => $triggers,
		resources       => $resources,
	);
}

# }}}
# _build_modern_workflows - build workflows with DAG from modern config {{{
sub _build_modern_workflows {
	my ($self, $workflow_defs, $scripts) = @_;

	my %workflows;
	for my $name (keys %$workflow_defs) {
		my $wf_def = $workflow_defs->{$name};

		# If this is a parsed legacy layout, just pass it through
		if (ref($wf_def) eq 'HASH' && $wf_def->{environments}) {
			$workflows{$name} = $wf_def;
			next;
		}

		# Build workflow with graph
		my $workflow = {
			name        => $name,
			description => $wf_def->{description} || '',
			type        => $wf_def->{type} || 'deployment',
			triggers    => $wf_def->{triggers} || [],
		};

		# Build graph from stages
		if ($wf_def->{stages} && ref($wf_def->{stages}) eq 'ARRAY') {
			$workflow->{graph} = $self->_build_workflow_graph($wf_def->{stages}, $scripts);
		} elsif ($wf_def->{graph}) {
			$workflow->{graph} = $wf_def->{graph};
		}

		# Analysis section (for distribution workflows)
		$workflow->{analysis} = $wf_def->{analysis} if $wf_def->{analysis};

		# Merge strategy
		$workflow->{merge_strategy} = $wf_def->{merge_strategy} if $wf_def->{merge_strategy};

		$workflows{$name} = $workflow;
	}

	return \%workflows;
}

# }}}
# _build_workflow_graph - construct DAG from a list of stages {{{
sub _build_workflow_graph {
	my ($self, $stages, $scripts) = @_;

	my %nodes;
	my @edges;

	# Build nodes from stages
	for my $stage (@$stages) {
		my $name = $stage->{name};
		my $node = {
			stage_name => $name,
		};

		if ($stage->{type} && $stage->{type} eq 'manual-approval') {
			$node->{type}      = 'manual-approval';
			$node->{approvers} = $stage->{approvers} || [];
			$node->{timeout}   = $stage->{timeout};
		} else {
			$node->{script_id}  = $stage->{script};
			$node->{inputs}     = $stage->{inputs}  || [];
			$node->{outputs}    = $stage->{outputs} || [];
			$node->{on_failure} = $stage->{on_failure};
		}

		$nodes{$name} = $node;
	}

	# Build edges: sequential by default (stage N -> stage N+1)
	for my $i (0 .. $#$stages - 1) {
		push @edges, {
			from => $stages->[$i]{name},
			to   => $stages->[$i + 1]{name},
		};
	}

	return {
		nodes => \%nodes,
		edges => \@edges,
	};
}

# }}}
# }}}
### Env-File Topology Builder {{{

# _add_lock_pools - each node's own and director pools, the environment's answers {{{
#
# Loaded from control with its kit, as the legacy pipeline loaded it, so
# create-env and the director are Env's own.  The
# director's name is kept too, for its BOSH-config checks.
sub _add_lock_pools {
	my ($self, $nodes) = @_;
	my $top = $self->{top} or return;
	for my $env (sort keys %$nodes) {
		my $E = $top->control_env($env);
		my ($name, $type) = $E->use_create_env ? () : $E->bosh_env;
		$nodes->{$env}{deployment_name} = $E->deployment_name;
		$nodes->{$env}{director_pool}   = $name ? sprintf('%s-%s', $name, $type || 'bosh') : '';
		$nodes->{$env}{bosh_env}        = $name // '';
	}
}

# }}}
# build_from_env_files - build workflow graph nodes+edges from genesis.pipeline.* {{{
# Returns (\%nodes, \@edges), an edge per prior_env -> env.  Genesis::Top
# calls it for the topology, so its name and arguments are a seam.
sub build_from_env_files {
	my ($self, $dir) = @_;

	opendir(my $dh, $dir) or return ({}, []);
	my @files = sort grep { /\.ya?ml$/i && -f "$dir/$_" } readdir($dh);
	closedir $dh;

	# Pass 1: environments only (has_env skips shared parent files), each
	# read merged so a site file's key reaches those beneath it.
	my $top = $self->{top};
	my (%pipeline_data, %file_exists);
	for my $file (@files) {
		(my $env = $file) =~ s/\.ya?ml$//i;
		next unless $top && $top->has_env($env);
		$file_exists{$env} = 1;
		my $genesis = $top->_merged_env_params($env)->{genesis};
		$genesis = {} unless ref($genesis) eq 'HASH';
		my %data = ref($genesis->{pipeline}) eq 'HASH' ? %{$genesis->{pipeline}} : ();
		$data{_bosh_env} = $genesis->{bosh_env} if defined $genesis->{bosh_env};
		$pipeline_data{$env} = \%data if %data;
	}

	# A named prior_env may carry no genesis.pipeline block of its own.
	my %referenced_upstream;
	for my $env (keys %pipeline_data) {
		my $upstream = $pipeline_data{$env}{prior_env} or next;
		$referenced_upstream{$upstream} = 1;
	}

	# Pass 2: every environment is a node, block or not (pipeline-status
	# reads the whole graph), plus each upstream that resolves to a file.
	my %nodes;
	my %prior_env_map;
	my %envs_to_include = (
		(map { $_ => ($pipeline_data{$_} // {}) } keys %file_exists),
		map { $_ => {} } grep { $file_exists{$_} } keys %referenced_upstream,
	);

	for my $env (sort keys %envs_to_include) {
		my $data = $pipeline_data{$env} || {};
		my $rd = $data->{redeploy} || '';
		if ($rd && $rd !~ /^(manual|cron)$/) {
			$rd = _truthy($rd) ? 'manual' : '';
		}
		# Manual unless the file says otherwise, the safe default.
		my $manual = _manual($data->{manual});
		$nodes{$env} = {
			stage_name          => $env,
			target_name         => $env,
			alias               => $env,
			genesis_env         => $env,
			branch              => $top->branch_for($env),
			auto                => $manual ? 0 : 1,
			type                => 'deployment',
			require_pr          => _truthy($data->{require_pr}),
			manual              => $manual,
			redeploy            => $rd,
			redeploy_cron_start => $data->{redeploy_cron_start} || '',
			redeploy_cron_stop  => $data->{redeploy_cron_stop}  || '',
			bosh_parent         => '',  # resolved in second pass below
			bosh_upgrade_lock   => 1,   # default: enabled
			track_bosh_configs  => $data->{track_bosh_configs},
			worker_tags         => _worker_tags($data->{provider}),
		};
		$prior_env_map{$env} = $data->{prior_env} if $data->{prior_env};
	}

	# bosh_parent from genesis.bosh_env, only where that director is a node.
	for my $env (sort keys %envs_to_include) {
		my $data   = $pipeline_data{$env} || {};
		my $be     = $data->{_bosh_env}  || '';
		next unless $be && exists $nodes{$be};
		$nodes{$env}{bosh_parent}       = $be;
		$nodes{$env}{bosh_upgrade_lock} = 1;
	}

	my @edges;
	for my $env (sort keys %prior_env_map) {
		my $upstream = $prior_env_map{$env};
		push @edges, { from => $upstream, to => $env }
			if exists $nodes{$upstream};
	}

	return (\%nodes, \@edges);
}

# }}}
# }}}
### Internal Helpers {{{

# _worker_tags - an environment's worker tags as a list, from its provider block {{{
sub _worker_tags {
	my ($provider) = @_;
	my $tag = ref($provider) eq 'HASH' ? $provider->{tag} : undef;
	return [] unless defined $tag;
	return ref($tag) eq 'ARRAY' ? [@$tag] : [$tag];
}

# }}}

# _normalize_auto_update - normalize auto_update config to internal representation {{{
#
# Accepts both the legacy format (file, label) and the v2 format
# (kit_version_file, commit_label, enabled, update_genesis, update_kit,
# target_branch).  Normalizes in-place so downstream code only needs to
# read the internal keys.
#
# Internal keys after normalization:
#   enabled          0 or 1.  The legacy form declares no such key and
#                    counts as enabled wherever 'file' is present.
#   file             the kit version file path, read from
#                    kit_version_file or from file
#   label            the commit prefix, read from commit_label or from
#                    label
#   update_genesis   0 or 1, default 1
#   update_kit       0 or 1, default 1
#   target_branch    an optional branch override for the push commit
sub _normalize_auto_update {
	my ($au) = @_;
	return unless ref($au) eq 'HASH';

	# Key aliases: v2 names → internal names
	$au->{file}  //= $au->{kit_version_file} if defined $au->{kit_version_file};
	$au->{label} //= $au->{commit_label}     if defined $au->{commit_label};

	# Feature flag defaults
	$au->{update_genesis} //= 1;
	$au->{update_kit}     //= 1;

	# enabled: legacy path auto-enables when 'file' is declared;
	# v2 path requires explicit enabled: true
	if (!defined $au->{enabled}) {
		$au->{enabled} = defined($au->{file}) ? 1 : 0;
	} else {
		$au->{enabled} = _truthy($au->{enabled}) ? 1 : 0;
	}
}

# }}}
# _normalize_slack_config - normalize Slack notification config to integrations.slack {{{
#
# Accepts either the new structured format:
#   integrations.slack: { webhook, channel, style, mentions_on_failure, per_env_overrides }
# or the .genesis/config block, which sets its style itself:
#   integrations.notifications: { style, slack: { webhook, channel, ... } }
# or the legacy notifications array format:
#   integrations.notifications: [{ type: slack, webhook, channel, ... }]
#
# Normalizes integrations.slack in-place.  The caller is responsible for
# defaulting the style key afterwards (since it depends on the source format).
sub _normalize_slack_config {
	my ($integrations) = @_;

	if (my $s = $integrations->{slack}) {
		# New format already present, so ensure structural defaults
		$s->{mentions_on_failure} //= [];
		$s->{per_env_overrides}   //= {};
		return 1;
	}

	# The .genesis/config block, its style named as the legacy one was
	my $block = $integrations->{notifications};
	if (ref($block) eq 'HASH' && ref($block->{slack}) eq 'HASH') {
		my $sn      = $block->{slack};
		my $webhook = $sn->{webhook};
		my %style   = (inline => 'per-env', parallel => 'parallel', grouped => 'grouped');
		$integrations->{slack} = {
			webhook             => (defined $webhook && $webhook !~ /^\(\(/)
				? {secret_ref => $webhook} : $webhook,
			channel             => $sn->{channel},
			username            => $sn->{username},
			icon_url            => $sn->{icon},
			mentions_on_failure => $sn->{mentions_on_failure} || [],
			per_env_overrides   => {},
			style               => $style{$block->{style} || 'inline'} || 'per-env',
		};
		return 1;
	}

	# Legacy format: extract Slack entry from the notifications array
	my $notifs = $integrations->{notifications} || [];
	$notifs = [] unless ref($notifs) eq 'ARRAY';
	my ($sn) = grep { ref($_) eq 'HASH' && ($_->{type} || '') eq 'slack' } @$notifs;
	return 0 unless $sn;

	$integrations->{slack} = {
		webhook             => $sn->{webhook},
		channel             => $sn->{channel},
		username            => $sn->{username},
		icon_url            => $sn->{icon},
		mentions_on_failure => [],
		per_env_overrides   => {},
		# style: set by caller based on legacy notifications: flag
	};
	return 0;
}

# }}}
# _truthy - convert YAML-ish string values to 0/1 {{{
sub _truthy {
	my ($v) = @_;
	return 0 unless defined $v && $v ne '';
	return 0 if $v =~ /^(false|no|0)$/i;
	return 1;
}

# }}}
# _manual - whether an environment waits for a person, from its manual key {{{
sub _manual {
	my ($v) = @_;
	return 1 unless defined $v;
	return $v =~ /^(false|no|0)$/i ? 0 : 1;
}

# }}}
# _yaml_bool - handle yaml boolean values with defaults {{{
sub _yaml_bool {
	my ($bool, $default) = @_;
	return ($default || 0) unless defined $bool;
	return $bool ? 1 : 0;
}

# }}}
# }}}

1;

=head1 NAME

Genesis::CI::Compiler::ASTBuilder - Builds AST from parsed configuration

=head1 DESCRIPTION

Genesis::CI::Compiler::ASTBuilder constructs a Genesis::CI::Compiler::AST
from parsed configuration and discovered script metadata. It handles both
legacy (single ci.yml) and modern (multi-file directory) formats,
normalizing them into the common AST representation.

=head1 SYNOPSIS

  my $builder = Genesis::CI::Compiler::ASTBuilder->new(top => $top_obj);
  my $ast = $builder->build($parsed_config, $scripts);

  # The resulting AST can be passed to any provider
  my $yaml = $provider->generate_from_ast($ast);

=head1 SEE ALSO

Genesis::CI::Compiler::AST, Genesis::CI::Compiler::Parser,
Genesis::CI::Compiler::ScriptDiscovery

=cut

# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
