package Genesis::CI::Compiler::Parser;
use strict;
use warnings;

use Genesis;
use Genesis::Exit qw/CONFIG/;
use Genesis::Top ();
use Genesis::CI::Layout;
use JSON::PP;

### Constructor {{{

# new - create a new parser instance {{{
sub new {
	my ($class, %opts) = @_;

	return bless({
		ci_dir => $opts{ci_dir},
		file   => $opts{file},
		top    => $opts{top},
	}, $class);
}

# }}}
# }}}
### Public Methods {{{

# parse - load and merge all configuration files {{{
sub parse {
	my ($self) = @_;

	# A named directory, then the pipeline section (the one section
	# can_compile_from_genesis_config reads), then a legacy ci.yml.
	if ($self->{ci_dir} && -d $self->{ci_dir}) {
		return $self->_parse_multi_file($self->{ci_dir});
	} elsif ($self->{top} && $self->{top}->pipeline_section) {
		return $self->_parse_genesis_config($self->{top}->pipeline_section);
	} elsif ($self->{file} && -f $self->{file}) {
		return $self->_parse_legacy_file($self->{file});
	} elsif ($self->{ci_dir}) {
		bail({exitcode => CONFIG},
			"CI configuration directory '%s' not found", $self->{ci_dir});
	} elsif ($self->{file}) {
		bail({exitcode => CONFIG},
			"CI configuration file '%s' not found", $self->{file});
	} else {
		bail({exitcode => CONFIG},
			"No CI configuration found: no configuration directory, no ".
			"pipeline: section in .genesis/config, and no ci.yml file");
	}
}

# }}}
# }}}
### Multi-File Parser {{{

# _parse_multi_file - parse a configuration directory structure {{{
sub _parse_multi_file {
	my ($self, $ci_dir) = @_;

	my %parsed;

	# Load pipeline.yml, optional because the topology may come from
	# genesis.pipeline.* in env files where no layout or workflows are set
	my $pipeline_file = "$ci_dir/pipeline.yml";
	if (-f $pipeline_file) {
		$parsed{pipeline} = $self->_load_yaml_file($pipeline_file);
	} else {
		# No pipeline.yml: workflow topology will be derived from env files.
		# ASTBuilder will read *.yml files in env_dir for prior_env/gates.
		$parsed{pipeline} = {};
		$parsed{env_dir}  = $self->{top} ? $self->{top}->path : '.';
	}

	# Load targets.yml (required)
	my $targets_file = "$ci_dir/targets.yml";
	bail({exitcode => CONFIG}, "Missing required '%s'", $targets_file)
		unless -f $targets_file;
	$parsed{targets} = $self->_load_yaml_file($targets_file);

	# Load integrations.yml (required)
	my $integrations_file = "$ci_dir/integrations.yml";
	bail({exitcode => CONFIG}, "Missing required '%s'", $integrations_file)
		unless -f $integrations_file;
	$parsed{integrations} = $self->_load_yaml_file($integrations_file);

	# Load scripts/manifest.yml (optional)
	my $scripts_file = "$ci_dir/scripts/manifest.yml";
	if (-f $scripts_file) {
		$parsed{scripts} = $self->_load_yaml_file($scripts_file);
	} else {
		$parsed{scripts} = {};
	}

	# Load provider-config/*.yml (optional)
	$parsed{provider_config} = {};
	my $provider_dir = "$ci_dir/provider-config";
	if (-d $provider_dir) {
		for my $file (glob("$provider_dir/*.yml")) {
			(my $name = $file) =~ s{.*/}{};
			$name =~ s{\.yml$}{};
			$parsed{provider_config}{$name} = $self->_load_yaml_file($file);
		}
	}

	# Store source format for downstream use
	$parsed{_source_format} = 'multi-file';
	$parsed{_source_path}   = $ci_dir;

	return \%parsed;
}

# }}}
# }}}
### Genesis Config Parser {{{

# _parse_genesis_config - parse the pipeline: section from .genesis/config {{{
# Into _parse_multi_file's structure, so the stages after it are format-agnostic.
sub _parse_genesis_config {
	my ($self, $data) = @_;

	my %parsed;

	# Only declared keys are read (D27, T380); the superseded layout's
	# pipeline, targets, scripts and integrations blocks are not.
	$parsed{pipeline}        = {};
	$parsed{targets}         = {};
	$parsed{scripts}         = {};
	$parsed{provider}        = $data->{provider} || {};
	$parsed{provider_config} = {};

	# Every declared block the compiler uses reaches it (T382).
	my %integ;
	$integ{$_} = $data->{$_} for grep {$data->{$_}} qw/vault locker notifications shuttle redeploy/;
	# The vault block as its owner resolves it, with the repository's own
	# vault read into what the block leaves unsaid (D169).
	$integ{vault} = $self->{top}->pipeline_vault if $integ{vault} && $self->{top};
	$integ{source_control} = $self->_source_control_model($data->{source_control})
		if $data->{source_control};
	$parsed{integrations} = \%integ;

	# The topology comes from the environment files at the repo root.
	unless (%{$parsed{pipeline}}) {
		$parsed{env_dir} = $self->{top} ? $self->{top}->path() : '.';
	}

	# pipeline.name, falling back to the deployment type as the deploy does;
	# copied, so the parse never changes the configuration it read.
	$parsed{pipeline} = {%{$parsed{pipeline}}};
	$parsed{pipeline}{metadata} = {
		%{$parsed{pipeline}{metadata} || {}},
	};
	# Set only where defined: a present-but-undef key reads unlike an absent one.
	my $name = $parsed{pipeline}{metadata}{name} // $data->{name}
		// ($self->{top} ? $self->{top}->type : undef);
	$parsed{pipeline}{metadata}{name} = $name if defined $name;

	# The repository-wide keys an emitted task reads, through their accessors,
	# and the image it runs in, from the provider block (contract e8).
	$parsed{pipeline}{configuration} = $self->{top} ? {
		unredacted => $self->{top}->pipeline_unredacted,
	} : {};
	$parsed{pipeline}{configuration}{task} = {%{$parsed{provider}{task}}}
		if ref($parsed{provider}{task}) eq 'HASH';
	$parsed{pipeline}{configuration}{public} = $parsed{provider}{public} ? 1 : 0;
	$parsed{pipeline}{configuration}{show_all_group} = $parsed{provider}{show_all_group} ? 1 : 0;
	$parsed{pipeline}{configuration}{git} = {%{$parsed{provider}{git}}}
		if ref($parsed{provider}{git}) eq 'HASH';
	# Where a task asks Concourse for something, as propagate's check requests do (D144).
	my %concourse = map {($_ => $parsed{provider}{$_})} grep {defined $parsed{provider}{$_}} qw/url team insecure/;
	$parsed{pipeline}{configuration}{concourse} = \%concourse if %concourse;
	if (my $registry = $data->{registry}) {
		$parsed{pipeline}{configuration}{registry} = {
			uri => $registry->{uri},
			%{Genesis::Top::credential_components(registry => $registry->{auth})},
		};
	}

	$parsed{_source_format} = 'genesis-config';
	$parsed{_source_path}   = $self->{top}
		? $self->{top}->path('.genesis/config')
		: '.genesis/config';

	return \%parsed;
}

# }}}
# _source_control_model - the compiler's source-control model, from the declared keys {{{
sub _source_control_model {
	my ($self, $sc) = @_;
	my $git      = $self->{top} ? eval {$self->{top}->git} : undef; # no clone: the root is '.'
	my ($prefix) = $git ? $git->prefixed('') : ('');
	$prefix = ($prefix // '') =~ s{/+$}{}r;

	# Where the key is not written, the repository is the one the root is
	# in, as its owner derives it from the clone's remote, on that remote's
	# host (D118).  A repository that cannot be derived is refused there.
	my ($repository, $host) = ($sc->{repository});
	if ($self->{top} && !length($repository // '') && !length($sc->{uri} // '')) {
		my $identity = $self->{top}->source_control_identity;
		($repository, $host) = ("$identity->{owner}/$identity->{repo}", $identity->{host});
	}
	return {
		repository     => $repository,
		(defined $host ? (host => $host) : ()),
		uri            => $sc->{uri},
		default_branch => $sc->{control_branch},
		root           => length($prefix) ? $prefix : '.',
		(defined $sc->{auth}     ? (auth          => $sc->{auth})     : ()),
		# The identity as its owner resolves it, each half defaulted (D172).
		($self->{top}            ? (commit_author => $self->{top}->pipeline_identity)
		: defined $sc->{identity} ? (commit_author => $sc->{identity}) : ()),
		(defined $sc->{api_token}
			? (api_token => {secret_ref => $sc->{api_token}}) : ()),
	};
}

# }}}
# }}}
### Legacy Single-File Parser {{{

# _parse_legacy_file - parse old-style single ci.yml and normalize {{{
sub _parse_legacy_file {
	my ($self, $file) = @_;

	my $raw = $self->_load_yaml_file($file);

	bail({exitcode => CONFIG}, "Missing top-level 'pipeline:' key in %s", $file)
		unless exists $raw->{pipeline};
	bail({exitcode => CONFIG},
		"Top-level 'pipeline:' key must be a map in %s", $file)
		unless ref($raw->{pipeline}) eq 'HASH';

	my $p = $raw->{pipeline};

	# Normalize into multi-file structure
	my %parsed;

	# Pipeline section: metadata + workflows + layout
	$parsed{pipeline} = {
		metadata => {
			name    => $p->{name},
			version => '1.0',
		},
		branches => {
			Genesis::Top::CI_PIPELINE_CONTROL_KEY() => $p->{git}{branch} || 'master',
			target_prefix                            => 'target/',
		},
	};

	# Extract layout/layouts into workflows
	$parsed{pipeline}{workflows} = $self->_normalize_legacy_layouts($p);

	# Configuration section (global settings)
	$parsed{pipeline}{configuration} = {};
	$parsed{pipeline}{configuration}{public}     = $p->{public}     if exists $p->{public};
	$parsed{pipeline}{configuration}{tagged}     = $p->{tagged}     if exists $p->{tagged};
	$parsed{pipeline}{configuration}{unredacted} = $p->{unredacted} if exists $p->{unredacted};
	$parsed{pipeline}{configuration}{ocfp}       = $p->{ocfp}       if exists $p->{ocfp};
	$parsed{pipeline}{configuration}{debug}       = $p->{debug}      if exists $p->{debug};

	if ($p->{notifications}) {
		$parsed{pipeline}{configuration}{notifications} = {
			style => $p->{notifications},
		};
	}
	if ($p->{groups}) {
		$parsed{pipeline}{configuration}{groups} = $p->{groups};
	}
	if ($p->{errands}) {
		$parsed{pipeline}{configuration}{errands} = $p->{errands};
	}
	if ($p->{'auto-update'}) {
		$parsed{pipeline}{configuration}{auto_update} = $p->{'auto-update'};
	}
	if ($p->{'require-passed-caches'}) {
		$parsed{pipeline}{configuration}{'require-passed-caches'} = $p->{'require-passed-caches'};
	}

	# Task configuration
	$parsed{pipeline}{configuration}{task} = $p->{task} || {};

	# Registry configuration
	$parsed{pipeline}{configuration}{registry} = $p->{registry} if $p->{registry};

	# Targets section: normalize boshes into targets format
	$parsed{targets} = $self->_normalize_legacy_boshes($p->{boshes} || {});

	# Integrations section: extract vault, git, notifications, locker
	$parsed{integrations} = $self->_normalize_legacy_integrations($p);

	# Scripts section: empty for legacy format (handled internally by Legacy)
	$parsed{scripts} = {};

	# Provider config: empty for legacy
	$parsed{provider_config} = {};

	# Store source info
	$parsed{_source_format} = 'legacy';
	$parsed{_source_path}   = $file;

	# Keep raw legacy data for providers that need it
	$parsed{_legacy_raw} = $raw;

	return \%parsed;
}

# }}}
# _normalize_legacy_boshes - convert boshes map to targets format {{{
sub _normalize_legacy_boshes {
	my ($self, $boshes) = @_;

	my %targets;
	for my $env_name (keys %$boshes) {
		my $bosh = $boshes->{$env_name};

		my $target = {
			name  => $env_name,
			alias => $bosh->{alias} || $env_name,
			tags  => [],
		};

		if ($bosh->{url}) {
			# Standard BOSH director
			$target->{type} = 'bosh-director';
			$target->{connection} = {
				url  => $bosh->{url},
				auth => {
					type          => 'basic',
					client_id     => $bosh->{username},
					client_secret => $bosh->{password},
				},
				ca_cert => $bosh->{ca_cert},
			};
		} else {
			# Create-env (proto-BOSH)
			$target->{type} = 'bosh-create-env';
			push @{$target->{tags}}, 'create-env';
		}

		if ($bosh->{genesis_env}) {
			$target->{genesis_env} = $bosh->{genesis_env};
		}

		$targets{$env_name} = $target;
	}

	return { targets => \%targets };
}

# }}}
# _normalize_legacy_integrations - extract integrations from legacy config {{{
sub _normalize_legacy_integrations {
	my ($self, $p) = @_;

	my %integrations;

	# Vault
	if ($p->{vault}) {
		$integrations{vault} = {
			url       => $p->{vault}{url},
			namespace => $p->{vault}{namespace},
			auth      => {
				type      => 'approle',
				role_id   => $p->{vault}{role},
				secret_id => $p->{vault}{secret},
			},
			options => {
				tls_verify => $p->{vault}{verify} // 1,
			},
		};
		if ($p->{vault}{'no-strongbox'}) {
			$integrations{vault}{options}{no_strongbox} = 1;
		}
	}

	# Git / source control
	if ($p->{git}) {
		my $git = $p->{git};
		$integrations{source_control} = {
			repository     => ($git->{owner} && $git->{repo})
				? "$git->{owner}/$git->{repo}" : '',
			uri            => $git->{uri},
			default_branch => $git->{branch} || 'master',
			root           => $git->{root} || '.',
			version_depth  => $git->{version_depth} || 0,
			commit_author  => {
				name  => ($git->{commits} ? $git->{commits}{user_name} : undef) || 'Concourse Bot',
				email => ($git->{commits} ? $git->{commits}{user_email} : undef) || 'concourse@pipeline',
			},
		};

		if ($git->{private_key}) {
			$integrations{source_control}{auth} = {
				type        => 'ssh-key',
				private_key => $git->{private_key},
			};
		} elsif ($git->{username}) {
			$integrations{source_control}{auth} = {
				type     => 'username-password',
				username => $git->{username},
				password => $git->{password},
			};
		}
	}

	# Notifications
	my @notifications;
	if ($p->{slack}) {
		push @notifications, {
			type     => 'slack',
			name     => 'slack',
			webhook  => $p->{slack}{webhook},
			channel  => $p->{slack}{channel},
			username => $p->{slack}{username} || 'runwaybot',
			icon     => $p->{slack}{icon} || 'http://cl.ly/image/3e1h0H3H2s0P/concourse-logo.png',
			events   => ['started', 'failed', 'succeeded'],
		};
	}
	if ($p->{email}) {
		push @notifications, {
			type       => 'email',
			name       => 'email',
			recipients => $p->{email}{to},
			from       => $p->{email}{from},
			smtp       => $p->{email}{smtp},
			events     => ['failed'],
		};
	}
	$integrations{notifications} = \@notifications if @notifications;

	# Locker
	if ($p->{locker} && $p->{locker}{url}) {
		$integrations{locker} = {
			url                 => $p->{locker}{url},
			username            => $p->{locker}{username},
			password            => $p->{locker}{password},
			ca_cert             => $p->{locker}{ca_cert},
			skip_ssl_validation => $p->{locker}{skip_ssl_validation},
		};
	}

	return \%integrations;
}

# }}}
# _normalize_legacy_layouts - extract layout/layouts and parse DSL {{{
sub _normalize_legacy_layouts {
	my ($self, $p) = @_;

	# Normalize layout/layouts into a consistent structure
	my %layouts;
	if (exists $p->{layout} && exists $p->{layouts}) {
		bail({exitcode => CONFIG},
			"Both 'pipeline.layout' and 'pipeline.layouts' specified; pick one");
	} elsif (exists $p->{layout}) {
		$layouts{default} = $p->{layout};
	} elsif (exists $p->{layouts} && ref($p->{layouts}) eq 'HASH') {
		%layouts = %{$p->{layouts}};
	} else {
		bail({exitcode => CONFIG},
			"Missing 'pipeline.layout' or 'pipeline.layouts'");
	}

	# Parse each layout into workflow definitions
	my %workflows;
	for my $layout_name (keys %layouts) {
		my $src = $layouts{$layout_name};
		$workflows{$layout_name} = $self->_parse_layout_dsl($src, $p->{boshes} || {});
	}

	return \%workflows;
}

# }}}
# _parse_layout_dsl - parse the legacy layout DSL into structured form {{{
#
# Delegates to Genesis::CI::Layout->parse for tokenizing, rule dispatch,
# and trigger-graph construction, then maps the result to the internal
# intermediate form expected by ASTBuilder::_build_legacy_workflows.
sub _parse_layout_dsl {
	my ($self, $src, $boshes) = @_;

	my @known_envs = keys %{$boshes || {}};
	my %opts = @known_envs ? (known_envs => \@known_envs) : ();

	my $layout = eval { Genesis::CI::Layout->parse($src, %opts) };
	bail({exitcode => CONFIG}, "Layout DSL error: %s", $@) if $@;

	return {
		environments => $layout->{envs},
		will_trigger => $layout->{will_trigger},
		_auto_envs   => $layout->{auto},
	};
}

# }}}
# }}}
### Internal Helpers {{{

# _load_yaml_file - load and evaluate a YAML file via spruce merge {{{
sub _load_yaml_file {
	my ($self, $path) = @_;

	return load_yaml(run({
		output    => 'reveal',
		onfailure => "Failed to evaluate configuration file $path",
		stderr    => 0,
	}, 'spruce', 'merge', $path));
}

# }}}
# }}}

1;

=head1 NAME

Genesis::CI::Compiler::Parser - Multi-format CI configuration parser

=head1 DESCRIPTION

Genesis::CI::Compiler::Parser loads and normalizes CI configuration from
either the legacy single-file C<ci.yml> format or a multi-file
configuration directory. Both formats are normalized into a common
intermediate structure for downstream processing.

=head1 SYNOPSIS

  # Parse the multi-file format out of a named directory
  my $parser = Genesis::CI::Compiler::Parser->new(
    ci_dir => $some_dir,
    top    => $top_obj,
  );
  my $parsed = $parser->parse();

  # Parse legacy single-file format
  my $parser = Genesis::CI::Compiler::Parser->new(
    file => 'ci.yml',
    top  => $top_obj,
  );
  my $parsed = $parser->parse();

=head1 SEE ALSO

Genesis::CI::Compiler::Validator, Genesis::CI::Compiler::ASTBuilder

=cut

# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
