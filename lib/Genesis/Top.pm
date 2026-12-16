package Genesis::Top;
use v5.20;
use warnings;

use base 'Genesis::Base';

use Genesis;
use Genesis qw/without_backtrace/;
use Scalar::Util ();
use Genesis::State;
use Genesis::Term qw/in_controlling_terminal csprintf decolorize bullet/;
use Genesis::UI qw/prompt_for_boolean prompt_for_choice/;
use Genesis::Env;
use Genesis::Kit::Compiled;
use Genesis::Kit::Dev;
use Genesis::Kit::Provider;
use Service::Vault::Remote;
use Service::Vault::None;
use Genesis::Config;
use Genesis::Exit qw/CONFIG TEMPFAIL/;

use Cwd ();
use File::Spec ();
use Scalar::Util qw/blessed/;
use File::Path qw/rmtree/;
use Time::Piece;

# ---- Constants --------------------------------------------------------------
#
# Default name of the CI "control" branch -- the branch the environment
# files live on, and against which 'genesis deploy' validates its working
# state.  The deployment branches themselves are cut by
# 'genesis pipeline-apply', and 'genesis propagate' is what delivers
# control's commits onto them.  Captured as a constant (and a config key)
# so it can change without rippling through the codebase; not currently
# exposed to end users.
use constant DEFAULT_CONTROL_BRANCH  => 'control';
use constant DEFAULT_PR_PREFIX       => 'pr/';
use constant CONTROL_PR_PREFIX       => 'control-pr/';
# Where GitHub looks for a repository's code owners, in its order.
use constant CODEOWNERS_PATHS        => ('.github/CODEOWNERS', 'CODEOWNERS', 'docs/CODEOWNERS');
use constant DEFAULT_PIPELINE_EXODUS_MOUNT => '/secret/exodus/';
use constant CI_PIPELINE_CONTROL_KEY => 'control'; # key in pipeline.branches{} hash for the control branch
use constant LATEST_CONFIG_VERSION   => 3;

### Config Section Delegation Registry {{{
# Modules may register themselves as handlers for specific top-level keys in
# .genesis/config.  Top.pm owns the core schema; registered handlers own their
# section's schema and validation.  This pattern is reusable for any future
# section beyond pipeline:.
#
#   Genesis::Top->register_config_section('pipeline', 'Genesis::CI::Compiler');
#
# The handler class must implement:
#   validate_config_section($data, $top)  # called after core schema validation

my %_config_section_handlers;

# register_config_section - register a module as owner of a config section {{{
sub register_config_section {
	my ($class, $section, $handler) = @_;
	$_config_section_handlers{$section} = $handler;
}

# }}}
# }}}
### Class Methods {{{

# _build - common construction logic for bare Genesis::Top object {{{
sub _build {
	my ($class, $root, %opts) = @_;
	my $self = bless({ root => Cwd::abs_path($root) }, $class);

	$ENV{GENESIS_ROOT}=$self->path();

	if ($opts{no_vault}) {
		debug "Top for $ENV{GENESIS_ROOT} requested with no vault support";
		$self->_set_memo('__vault', Service::Vault::None->new());
		return $self;
	}

	if ($opts{vault}) {
		# TODO: #ADDVAULT
		# if ($opts{env}) {
		#   $top->add_vault($opts{vault},$opts{env})
		# } else {
		debug ("Overriding vault %s with user specified %s for this session", $self->vault->name, $opts{vault})
			if $self->has_vault;
		$self->set_vault(target => $opts{vault}, session_only => 1);
		#}
	}

	return $self;
}

# }}}
# _set_vault_env - helper to set vault environment variables {{{
sub _set_vault_env {
	my ($self, %opts) = @_;

	if ($self->vault(silent => $opts{silent_vault_check}, no_vault => $opts{allow_no_vault})) {
		$ENV{GENESIS_TARGET_VAULT} = $ENV{SAFE_TARGET} = $self->vault->name;
	} elsif (!$ENV{GENESIS_NO_VAULT}) {
		debug {label => "WARNING"}, "Could not find any #M{safe} target.  This may cause consequences later on";
	}

	return $self;
}

# }}}
# new - returns a new Genesis::Top Repository object {{{
sub new {
	my $class = shift;

	# If args are odd, assume root wasn't given and default it to '.'
	my $root = @_ % 2 == 1 ? shift @_ : '.';
	my %opts = @_;

	# Validate that this is a proper Genesis repository, saying where the
	# roots are where that can be said (D120).
	unless ($class->is_repo($root)) {
		my $better = -d $root ? $class->no_root_refusal($root) : undef;
		bail('%s', $better) if $better;
		bail("'$root' is not a Genesis deployment repository");
	}

	# See the POD for materialised_tree and repair_config.
	$opts{no_vault} = 1 if $opts{materialised_tree};

	# Build the base object
	my $self = $class->_build($root, %opts);
	$self->{__materialised_tree} = 1 if $opts{materialised_tree};
	$self->{__config_repair} = 1 if $opts{repair_config};

	# Initialize vault connection and set environment variables
	$self->_set_vault_env(%opts) unless $opts{materialised_tree};

	return $self;
}

# }}}
# create - create a new Genesis repository at the specified location {{{
sub create {
	my ($class, $path, $name, %opts) = @_;
	debug("creating a new Genesis deployments repository named '$name' at $path...");

	# TODO: $opts{kit} does get passed in, and future versions will only allow one kit type per deployment
	# Need to determine how this gets added to the configuration and how it impacts the current use of deployment type
	# Probably becomes deployment-name and kit becomes the type (or drop type and use kit)

	$name =~ s/-deployments?//;
	bail(
		"Invalid Genesis deployment repository name '$name'"
	) unless $name =~ m/^[a-z][a-z0-9_-]+$/;

	debug("generating a new Genesis repo, named $name");

	my $dir = $opts{directory} || "${name}".(
		$Genesis::RC->get('legacy_repo_suffix') ? "-deployments" : ""
	);
	bail(
		"Repository directory name must only contain alpha-numeric characters, periods, hyphens and underscores"
	) if $dir =~ /([^\w\.-])/;

	$path .= "/$dir";
	bail(
		"Cannot create new deployments repository `$dir': already exists!"
	) if -e $path;

	# Build the bare object (path doesn't exist yet, so can't use new())
	my $self = $class->_build($path, %opts);
	$self->mkdir(".genesis");

	$self->{__kit_provider} = $opts{kit_provider} || Genesis::Kit::Provider->init(%opts);
	# Override vault if specified (will be saved to config later)
	$self->{__vault} = Service::Vault::Remote->target($opts{vault}) if $opts{vault};
	my $kits_path = '';
	if ($kits_path = $opts{kits_path}) {
		$kits_path = expand_path($kits_path);
		my $rel_path = humanize_path($kits_path, base_dir => $self->path());
		if ($rel_path !~ m#^/#) {
			debug("Kit: using relative path $rel_path for kits path");
			$kits_path = $rel_path;
		} else {
			debug("Kit: using absolute path $kits_path for kits");
			my $home_parent_dir = dirname($ENV{HOME});
			$kits_path =~ s{^$ENV{HOME}/}{~/};
			$kits_path =~ s{^$home_parent_dir/}{~};
		}
	}

	eval { # to delete path if creation fails

		# Write new configuration - Set defaults
		$self->config->set('deployment_type',$name);
		$self->config->set('version', LATEST_CONFIG_VERSION);
		$self->config->set('creator_version', $Genesis::VERSION);
		$self->config->set('minimum_version', $Genesis::VERSION) unless $Genesis::VERSION eq '(development)';
		$self->config->set('manifest_store', 'exodus');
		$self->config->set('kits_path', $kits_path) if $kits_path;

		# Apply any config overrides from %opts
		for my $override (grep {exists $opts{$_}} qw(creator_version updater_version minimum_version manifest_store)) {
			if (defined $opts{$override}) {
				$self->config->set($override, $opts{$override});
			} else {
				$self->config->clear($override);
			}
		}

		# Set vault configuration if available
		if ($opts{no_vault} || $opts{skip_vault}) {
			# no_vault: test contexts only
			# skip_vault: user explicitly deferred via --skip-vault (legacy mode)
			bail("no_vault option can only be used in test contexts")
				if $opts{no_vault} && $ENV{GENESIS_COMMAND};
		} else {
			my %provider = (
				url       => $self->vault->url,
				insecure  => $self->vault->verify ? Genesis::Config::FALSE : Genesis::Config::TRUE,
				namespace => $self->vault->namespace,
				alias     => $self->vault->name
			);
			my $strongbox = $self->_strongbox_for_config($self->vault);
			$provider{strongbox} = $strongbox if defined($strongbox);
			$self->config->set('secrets_provider', \%provider);
		}

		$self->config->set('kit_provider', $self->kit_provider->config)
			unless ref($self->kit_provider) eq "Genesis::Kit::Provider::GenesisCommunity";

		$self->_validate_config_to_save;
		$self->config->save;
		if ($kits_path) {
			my $resolved_kits_path = $self->local_kits_path;
			mkdir_or_fail($resolved_kits_path) unless -d $resolved_kits_path;
		}

		$self->mkfile("README.md", # {{{
<<EOF);
$name deployments
==============================

This repository contains the YAML templates that make up a series of
$name BOSH deployments, using the format prescribed by the
[Genesis][1] utility. These deployments are based off of the
[$name-genesis-kit][2].

Environment Naming
------------------

Each environment managed by this repository will have its own
deployment file, e.g. `us-east-prod.yml`. However, in many cases,
it can be desirable to share param configurations, or kit configurations
across all of the environments, or specific subsets. Genesis supports
this by splitting environment names based on hyphens (`-`), and finding
files with common prefixes to include in the final manifest.

For example, let's look at a scenario where there are three environments
deployed by genesis: `us-west-prod.yml`, `us-east-prod.yml`, and `us-east-dev.yml`.
If there were configurations that should be shared by all environments,
they should go in `us.yml`. Configurations shared by `us-east-dev` and `us-east-prod`
would go in `us-east.yml`.

To see what files are currently in play for an environment, you can run
`genesis <environment-name>`

Quickstart
----------

To create a new environment (called `us-east-prod`):

    genesis create us-east-prod

To edit an environment file:

    genesis us-east-prod edit

To edit without opening the kit manual:

    genesis us-east-prod edit --no-manual

To use a specific editor command:

    genesis us-east-prod edit --editor "code --wait"
    genesis us-east-prod edit --editor "grep '<feature>'" # it doesn't have to be an editor

To build the full BOSH manifest for an environment:

    genesis us-east-prod manifest

... and then deploy it:

    genesis us-east-prod deploy

To deploy and automatically fix any missing requirements (secrets, stemcells, etc.):

    genesis us-east-prod deploy -F

The `-F` flag tells Genesis to automatically generate any missing secrets,
upload required stemcells, and handle other deployment prerequisites.

To rotate credentials for an environment:

    genesis us-east-prod rotate-secrets
    genesis us-east-prod deploy

To check for missing or invalid secrets:

    genesis us-east-prod check-secrets

To manage secrets provider for the environments in this repo, select from known safe targets:

    genesis secrets-provider -i

... or clear it to use safe's currently targeted vault:

    genesis secrets-provider --clear

By default, the provider for kits is the Genesis Community at
https://github.com/genesis-community, but you can set this to another
provider url via the `genesis kit-provider` command:

    genesis kit-provider https://github.mycorp.com/mygenesiskits

This requires that url to provide releases in the same manner as GitHub does.
You can see the current kit provider by calling it with no argument, or revert
back to default with the `--default` option.

To check for kit updates and download new versions:

    genesis list-kits --updates
    genesis fetch-kit $name [version]  # omitting version downloads the latest

To update an environment to use a new kit version:

    # Edit the environment file to specify the new kit version
    vi us-east-prod.yml

    # Then deploy the updated environment
    genesis us-east-prod deploy

Environment Management
----------------------

Genesis provides several commands for managing environments:

- `genesis <env> info` - Show environment details and configuration
- `genesis <env> check` - Validate environment configuration and run checks
- `genesis <env> edit` - Edit the environment file in your default editor
- `genesis <env> deploy` - Deploy the environment to BOSH
- `genesis <env> deploy -F` - Deploy with automatic prerequisite handling
- `genesis <env> secrets` - List available secrets for the environment
- `genesis <env> check-secrets` - Check for missing certificates and credentials
- `genesis <env> add-secrets` - Generate missing certificates and credentials
- `genesis <env> rotate-secrets` - Regenerate secrets for the environment
- `genesis <env> remove-secrets` - Remove certificates and credentials
- `genesis <env> bosh <cmd>` - Run BOSH commands against the environment
- `genesis <env> credhub <cmd>` - Run Credhub commands against the environment
- `genesis <env> do <task>` - Run kit-specific addon tasks
- `genesis <env> logs` - Fetch logs from the BOSH director
- `genesis <env> terminate` - Terminate the environment on the BOSH director

Match-Mode Environment Selection
--------------------------------

Genesis supports match-mode selection using @-notation, which allows you to
work with environments without being in their repository directory. This is
especially useful when managing multiple repositories.

To set up match-mode selection, configure deployment roots in your global
Genesis configuration file `\$HOME/.genesis/config`:

    ---
    deployment_roots_map:
      ops: /path/to/root/of/ops/deployments
      test: /path/to/root/of/test/deployments

This allows you to run commands like:

  See the contents without changin the directory:
    genesis \@dev:cf edit --editor "cat"

  Not specifying the type defaults to bosh kit
    genesis \@prod info

  Targets the vault repository under the deployment roots map:
    genesis \@:v secrets-provider --interactive

The \@-notation supports several patterns:

- `\@<env-pattern>` - Match bosh environments by name pattern
- `\@<env-pattern>:<deployment-pattern>` - Match environments within specific deployment types
- `\@*:<deployment-pattern>` - Match any environment within deployment types matching the pattern
- `\@:<deployment-pattern>` - Match the repo within the specified deployment type

The patterns can be incomplete glob patterns, and can additonally use `^` and
`\$` to anchor the start and end of the name. If in a controlling terminal, you
will be presented with a list of matching environments to choose from if the
match is not unique.

The `--editor` option is particularly useful with match-mode, as it allows you
to interact with the environment files without changing directories:

    genesis \@dev:cf edit --editor "code --wait --new-window"
    genesis \@prod:vault edit --editor "emacs"
    genesis \@aws-east1:jumpbox edit # Defaults to your \$EDITOR

Deployment Options
------------------

The `genesis deploy` command supports several useful flags:

- `-F` - Automatically fix missing requirements (secrets, stemcells, releases)
- `-y` - Skip confirmation prompts and deploy automatically
- `-n` - Dry-run mode (show what would be deployed without actually deploying)
- `--redact` - Show redacted manifest during deployment process

For example, to deploy an environment with automatic fixes and no prompts:

    genesis us-east-prod deploy -F -y

Secrets Management
------------------

Genesis integrates with Vault for secrets management. Each environment
can have its own secrets path, and Genesis provides tools for:

- Generating and rotating secrets automatically
- Validating secret requirements
- Supporting both Vault and Credhub backends
- Tracking secret changes and dependencies

To configure the secrets provider, use the interactive selection:

    genesis secrets-provider -i

This will show you a list of known safe targets and allow you to select
the appropriate one for your environment.

To clear the secrets provider and use safe's currently targeted vault:

    genesis secrets-provider --clear

This resets the secrets provider to use whatever vault `safe` is currently
targeting, which is useful when switching between different vault instances
or when you want to use your default safe configuration.

Kit Features
------------

The $name kit supports various features that can be enabled in your
environment files. Common features include:

- IaaS-specific configurations (aws, azure, gcp, vsphere, etc.)
- Scaling options (small-footprint, ha, etc.)
- Integration features (external databases, load balancers, etc.)

Check the kit documentation for a complete list of available features
and their requirements:

    genesis kit-manual $name

Repository Structure
--------------------

Most of the deployment configuration happens at the base level.
Environment YAML files and shared YAML files are stored here.

The `.genesis/` directory contains:

- `config` - Repository configuration and metadata
- `kits/` - Downloaded and compiled kits
- `manifests/` - Deployed manifest archives (if enabled)
- `bin/` - Embedded Genesis binary for CI/CD (if present)

Environment files can be organized hierarchically using hyphens in names,
allowing shared configuration across related environments.

Development and Testing
-----------------------

For kit development, you can use a local development kit:

    genesis create-kit --dev --name $name

This creates a `dev/` directory with an uncompiled kit for testing
changes before release.

You can also decompile an existing kit for modification:

    genesis decompile-kit $name/version

To build a distributable kit from your dev directory:

    genesis build-kit

Information and Debugging
-------------------------

Genesis provides several commands for inspecting environments:

- `genesis <env> yamls` - List YAML files used for the environment
- `genesis <env> lookup <key>` - Look up values from environment files or manifests
- `genesis <env> vault-paths` - List vault paths used by the environment
- `genesis environments` - List all environments in known repositories

Kit Management
--------------

Genesis provides commands for managing kits:

- `genesis list-kits` - List available local kits
- `genesis list-kits --remote` - List available remote kits
- `genesis list-kits --updates` - Check for kit updates
- `genesis fetch-kit <name>` - Download a kit from the provider
- `genesis compare-kits` - Compare two kit versions

Getting Help
------------

Genesis provides comprehensive built-in help for all commands and options:

### General Help

Get an overview of all available commands:

    genesis help

Show the Genesis version and build information:

    genesis version

### Command-Specific Help

Get detailed help for any command by adding `help` after the command:

    genesis help <command>

This is synonymous with `genesis <command> --help` and provides detailed
information about the command's usage, options, and examples.

To get a list of available commands, you can use:

    genesis help

### Addon Task Help

List available addon tasks for an environment:

    genesis <env> do list

Get help for a specific addon task:

    genesis <env> do <task> --help

### Command Synopsis

Most commands support `--help` or `-h` flags for quick reference:

    genesis deploy --help
    genesis secrets --help
    genesis edit --help

The help system shows:
- Command syntax and usage patterns
- Available options and flags
- Examples of common usage scenarios
- Related commands and cross-references

### Kit Documentation

Access kit-specific documentation and manual pages:

		genesis kit-manual <kit-name>

This opens the kit's documentation in your default pager, showing:
- Available features and their descriptions
- Configuration parameters and their usage
- Examples and best practices

This file is opened automatically when you run `genesis <env> edit` and placed
in a side-by-side split with the environment file for easy reference, if you're
\$EDITOR is `code`, `emacs`, or `vim` (gvim, mvim, nvim are also supported).

Helpful Links
-------------

- [$name Genesis Kit][2] - Kit documentation, features, and parameters
- [Genesis Documentation][3] - Complete Genesis user guide
- [Genesis Community][4] - Community kits and support

[1]: https://github.com/genesis-community/genesis
[2]: https://github.com/genesis-community/$name-genesis-kit
[3]: https://github.com/genesis-community/genesis/tree/master/docs
[4]: https://github.com/genesis-community
EOF

# }}}

	};
	if (my $err = $@) {
		debug("removing incomplete Genesis deployments repository at #C{$path} due to failed creation");
		rmtree $path;
		die $err;
	}

	# Initialize vault connection and set environment variables
	$self->_set_vault_env(%opts);

	return $self;
}

# }}}
# search_for_repo_path - search for an deployment repository path in known deployment root(s) {{{
sub search_for_repo_path {
	my ($class, $deployment, %opts) = @_;
	my $label = "\@:$deployment";

	# Process and validate options
	my $return_all = delete($opts{all_paths}) // 0;
	bug(
		"Invalid option specified to search_for_repo_path: %s",
		join(", ", keys %opts)
	) if scalar(keys %opts) > 0;

	my ($root_labels, $root_map) = Genesis::deployment_roots_map(
		['@current', $ENV{GENESIS_ORIGINATING_DIR}],
		['@parent', Cwd::abs_path(Genesis::expand_path($ENV{GENESIS_ORIGINATING_DIR}.'/..'))],
	);

	$deployment = "*$deployment*" =~ s/\*\^//r =~ s/\$\*//r if defined($deployment) && $deployment ne '*';

	my %path_map = ();
	for my $root_label (@$root_labels) {
		my $root = $root_map->{$root_label};
		my @deployments = map {s{/\.genesis/config$}{}r} grep {-f $_}
			glob("$root/".($deployment//'*')."/.genesis/config"); # Only include genesis repos
		next unless @deployments;
		$path_map{$root_label} = [@deployments];
	}

	# Order the files by current directory, then by the order of the deployment
	# roots specified in the .genesis/config file, then bosh first, followed by
	# any other deployments in alphabetical order.
	my @paths = ();
	for my $root_label (uniq ('@current', '@parent', @$root_labels)) {
		if ($path_map{$root_label}) {
			my $is_bosh= qr{/bosh(-deployments)?/?$};
			push(@paths,
				map {[$root_label, $_]}
				sort {
					($a =~ $is_bosh ? 0 : 1) <=> ($b =~ $is_bosh ? 0 : 1 ) || $a cmp $b
				} @{$path_map{$root_label}}
			);
		}
	}

	if (!@paths) {
		bail("No deployment repositories found matching #C{%s}", $label);

	} elsif (scalar(@paths) > 1) {
		my $last_section = '';
		my @path_labels = map {
			my ($section, $path) = @$_;
			$path =~ m{(?:(.*?)/)?([^/]*/?)$};
			my $fmt_label = csprintf("#c{%s}/", $2);
			if ($section ne $last_section) {
				$last_section = $section;
				my $fmt_section;
				my $target_path = $root_map->{$section} =~ s{^$ENV{HOME}/}{~/}r;
				my $is_current = $root_map->{$section} eq $ENV{GENESIS_ORIGINATING_DIR};
				my $flag = $ENV{GENESIS_NO_UTF8}
					? ''
					: $is_current ? "\x{1F4C2} " : "\x{1F4C1} ";
				if ($section eq '@current') {
					$fmt_section = csprintf("#Gu{%sCurrent Directory:} #Ki{%s}", $flag, $target_path);
				} elsif ($section eq '@parent') {
					$fmt_section = csprintf("#Yu{%sParent Directory:} #Ki{%s}", $flag, $target_path);
				} elsif ($section ne $root_map->{$section}) {
					my $is_current = $root_map->{$section} eq $ENV{GENESIS_ORIGINATING_DIR};
					$fmt_section = csprintf("#%su{%sDeployment Root '%s':} #Ki{%s}", $is_current ? 'g' : 'B', $flag, $section, $target_path);
				} else {
					$fmt_section = csprintf("#Bu{%sDeployment Root:} #Ki{%s}", $flag, $target_path);
				}
				("---$fmt_section---", [$fmt_label, csprintf("#C{%s}", humanize_path($root_map->{$section}, absolute => 1))."/$fmt_label"])
			} else {
				[$fmt_label, csprintf("#C{%s}", humanize_path($root_map->{$section}, absolute => 1))."/$fmt_label"]
			}
		} @paths;
		bail(
			"Ambiguous deployment repository name: #C{%s} matches multiple paths:\n  -#\@{_}%s\n\n".
			"Please refine your match criteria.",
			$label, join("\n  -#\@{_}", map {$_->[1]} grep {ref($_) eq 'ARRAY'} @path_labels)
		) unless in_controlling_terminal || $return_all;

		return @paths if $return_all;

		my $selected_path = prompt_for_choice(
			csprintf(
				"Multiple deployment repositories found matching #C{$label}:"
			),
			[@paths, ['none']],
			$paths[0],
			[ @path_labels, '---', csprintf('#R{%s of these - cancel}', scalar(@paths) == 2 ? 'Neither' : "None") ],
			undef,
			"the desired deployment repository path"
		);
		output({stderr=>1}, "");
		bail("No deployment repository path selected.") if $selected_path->[0] eq 'none';
		$paths[0] = $selected_path;
	}
	$paths[0][1] =~ m{(?:(.*?)/)?([^/]+)/?$};
	my $deployment_root = $1;
	return ($deployment_root, $paths[0][1]);
}
# }}}
# is_repo - returns true if the specified path is a Genesis deployment repository {{{
sub is_repo {
	my ($class, $path) = @_;
	# type: is the oldest v1 key for it, which the v1 upgrade reads too
	return -d "$path/.genesis" && -f "$path/.genesis/config" && slurp("$path/.genesis/config") =~ /deployment_type:|^type:/m;
}
# }}}
# no_root_refusal - what to say where a command finds no deployment root {{{
#
# Undefined where nothing better than the old words can be said: outside a
# git work tree, or with neither a root on this branch nor a control (D120,
# noted 2026-11-02).
sub no_root_refusal {
	my ($class, $path) = @_;
	my $git = sub {
		my ($out, $rc) = run({dir => $path, stderr => 0, output => 'reveal'}, 'git', @_);
		return $rc ? undef : $out;
	};
	my $top = $git->('rev-parse', '--show-toplevel') // return undef;
	my $here = Cwd::abs_path($path);
	my ($rel) = File::Spec->abs2rel($here, $top);
	$rel = '' if $rel eq '.';

	my @roots = $class->_roots_at($top, 'HEAD');
	if (@roots) {
		my ($inside) = grep {$_ ne '.' && "$rel/" =~ m{^\Q$_\E/}} @roots;
		return sprintf(
			"This directory is inside the deployment root #C{%s}, not at it, ".
			"and Genesis runs from the root.  Change to it:\n  #C{cd %s}",
			$inside, File::Spec->abs2rel("$top/$inside", $here)) if $inside;
		return sprintf(
			"This directory is not a Genesis deployment root.  The roots on this ".
			"branch, #C{%s}, are:\n%s\nChange into the one you want:\n  #C{cd %s}",
			_checked_out_label($git), _root_list(@roots),
			File::Spec->abs2rel("$top/$roots[0]", $here));
	}

	my ($control) = grep {length} split /\n/,
		($git->('for-each-ref', '--format=%(refname)',
			'refs/heads/control', 'refs/remotes/*/control') // '');
	return undef unless $control;
	my @there = $class->_roots_at($top, $control);
	return sprintf(
		"This directory is not a Genesis deployment root, and the branch checked ".
		"out here, #C{%s}, carries no deployment root.  The pipeline's roots live on ".
		"#C{control}%s\nCheck control out and change into the root you want:\n".
		"  #C{git checkout control}\n  #C{cd %s}",
		_checked_out_label($git),
		@there ? ":\n"._root_list(@there) : ', which carries none yet.',
		@there ? File::Spec->abs2rel("$top/$there[0]", $top) : '<root>');
}

# _roots_at - the deployment roots a commit's tree carries, repository-relative
sub _roots_at {
	my ($class, $top, $ref) = @_;
	my ($list, $rc) = run({dir => $top, stderr => 0, output => 'reveal'},
		'git', 'ls-tree', '-r', '--name-only', $ref);
	return () if $rc || !defined $list;
	return sort map {
		my $path = $_;
		my ($config) = run({dir => $top, stderr => 0, output => 'reveal'}, 'git', 'show', "$ref:$path");
		(($config // '') =~ /deployment_type:|^type:/m)
			? ($path eq '.genesis/config' ? '.' : $path =~ s{/\.genesis/config$}{}r) : ();
	} grep {m{(?:^|/)\.genesis/config$}} split /\n/, $list;
}

sub _root_list {
	return join("\n", map {"  #C{".($_ eq '.' ? '. (the repository\'s top)' : $_)."}"} @_);
}

sub _checked_out_label {
	my ($git) = @_;
	my $branch = $git->('symbolic-ref', '--short', '-q', 'HEAD');
	chomp $branch if defined $branch;
	return $branch if defined $branch && length $branch;
	my $sha = $git->('rev-parse', '--short', 'HEAD') // '';
	chomp $sha;
	return "a detached HEAD at $sha";
}
# }}}

### Instance Methods

# Kit Provider handling
# kit_provider - return the kit provider for the Top object {{{
sub kit_provider {
	my $ref = $_[0]->_memoize(sub {
		my ($self) = @_;
		return Genesis::Kit::Provider->new(%{$self->config->get("kit_provider", {})});
	});
	return $ref;
}

# }}}
# set_kit_provider - set the kit provider {{{
sub set_kit_provider {

	my ($self, %opts) = @_;
	my $new_provider;

	# TODO: If needed, provide an interactive wizard to enter provider type and details
	#	if ($opts{interactive}) {
	#		$new_provider = Genesis::Kit::Provider->target(undef);
	#	} else ...
	eval {
		info {pending => 1}, "\nSetting up new kit provider...";
		$new_provider = Genesis::Kit::Provider->init(%opts);
		info "done.";
		info {pending => 1}, "Writing configuration...";
		$self->{__kit_provider} = $new_provider;
		if (ref($self->kit_provider) eq "Genesis::Kit::Provider::GenesisCommunity") {
			$self->config->clear('kit_provider');
		} else {
			$self->config->set('kit_provider', $self->kit_provider->config);
		}
		$self->_save_config;
		info "done.";
	};
	return $@;
}

# }}}
# kit_provider_info - return that status of the kit provider {{{
sub kit_provider_info {
	my $self = shift;
	$self->kit_provider->status(@_);
}

# }}}

# Secrets provider handling
# vault - initialize connectivity to the vault specified by the secrets provider {{{
sub vault {
	my ($self, %opts) = @_;
	my $ref = $self->_memoize(sub {
		return Service::Vault::None->new() if ($ENV{GENESIS_NO_VAULT});
		my ($self) = @_;
		if (in_callback && $ENV{GENESIS_TARGET_VAULT}) {
			return Service::Vault->rebind();
		} elsif ($self->has_vault) {
			my $namespace =  $self->config->get("secrets_provider.namespace");
			my $strongbox = $self->config->get("secrets_provider.strongbox");
			my %attach_opts = (
				url      => $self->config->get("secrets_provider.url"),
				verify   => $self->config->get("secrets_provider.insecure") ? 0 : 1,
				silent   => $opts{silent},
				no_vault => $opts{no_vault}
			);
			$attach_opts{namespace} = $namespace if defined($namespace);
			$attach_opts{strongbox} = ($strongbox ? 1: 0) if defined($strongbox);
			my $vault = Service::Vault::Remote->attach(%attach_opts);
			$vault = Service::Vault::None->new() if (!$vault && $opts{no_vault});
			return $vault;
		} else {
			my $vault = Service::Vault::default;
			$vault->connect_and_validate($opts{silent})->ref_by_name() if $vault;
			return $vault;
		}
	});
	return $ref;
}

# }}}
# repo_vault - returns the repository vault if specified in config, or env vault otherwise {{{
# TODO: examine how this can work with multiple vaults (#ADDVAULT)
sub repo_vault {
	my $self = shift;
	return Service::Vault::default unless $self->has_vault();
	my $namespace = $self->config->get("secrets_provider.namespace");
	my $strongbox = $self->config->get("secrets_provider.strongbox");
	my %opts = (
		url    => $self->config->get("secrets_provider.url"),
		verify => $self->config->get("secrets_provider.insecure") ? 0 : 1,
	);
	$opts{namespace} = $namespace if defined($namespace);
	$opts{strongbox} = ($strongbox ? 1 : 0) if defined($strongbox);
	return Service::Vault::Remote->attach(%opts);
}

# }}}
# has_vault - returns true if the configuration has a vault defined {{{
sub has_vault {
	my ($self) = @_;
	defined($self->config->get("secrets_provider")) && ref($self->config->get("secrets_provider")) eq 'HASH' && scalar(keys %{$self->config->get("secrets_provider")}) > 0;
}

# }}}
# _strongbox_for_config - the strongbox value to record for a vault {{{
sub _strongbox_for_config {
	my ($self, $vault) = @_;

	# An unstated flag is not a statement that Strongbox is off.  safe omits
	# the key for whichever state is its own default, and that default
	# flipped, so a vault object with nothing to say must not overwrite a
	# value that was recorded here when something did know.
	return $self->config->get('secrets_provider.strongbox')
		unless defined($vault->strongbox);

	return $vault->strongbox ? Genesis::Config::TRUE : Genesis::Config::FALSE;
}

# }}}
# set_vault - set the secret provider to the specified vault. {{{
sub set_vault {
	my ($self,%opts) = @_;
	my $new_vault;
	if ($opts{interactive}) {
		my $current_vault = $self->config->get("secrets_provider");
		if ($current_vault) {
			$current_vault = (Service::Vault->find_by_target($current_vault->{url}))[0];
		}
		$new_vault = Service::Vault::Remote->target(undef, default_vault => $current_vault);
	} elsif (exists($opts{target})) {
		# TODO: allow the creation of a new safe target by parsing target string (#BETTERVAULTTARGET)
		my @candidates = Service::Vault->find_by_target($opts{target});
		return "#R{[Error]} No vault found that matches $opts{target}." unless @candidates;
		return "#R{[Error]} Target $opts{target} has URL that is not unique across the known vaults on this system."
			if scalar(@candidates) > 1;
		$new_vault = $candidates[0];
	} elsif ($opts{clear}) {
		$new_vault = undef;
	} elsif (exists($opts{vault})) {
		my $vault = $opts{vault};
		my $in_family = blessed($vault) && $vault->isa('Service::Vault');
		# A local vault serves a read as a remote one does, so any vault of
		# the family may be lent for the session.  Only Genesis lends one, so
		# a lend of anything else, Service::Vault::None included, is a bug.
		bug "Invalid call to Genesis::Top->set_vault"
			if $opts{session_only} && !$in_family;
		# Only a remote safe target can be recorded, and what is recorded
		# comes from a lookup the operator controls, so it is worded for them.
		bail(
			"Cannot use %s as the secrets provider for this repository, because ".
			"only a remote safe target can be one.",
			$in_family
				? sprintf("vault #C{%s} at #M{%s}", $vault->name, $vault->endpoint)
				: "an unresolved vault"
		) unless $opts{session_only}
		      || ($in_family && $vault->isa('Service::Vault::Remote'));
		$new_vault = $vault;
	} else {
		bug "Invalid call to Genesis::Top->set_vault"
	}
	$self->{__vault} = $new_vault;
	return if $opts{session_only};

	if ($new_vault) {
		my %provider = (
			url       => $new_vault->url,
			insecure  => $new_vault->verify ? Genesis::Config::FALSE : Genesis::Config::TRUE,
			namespace => $new_vault->namespace,
			alias     => $new_vault->name
		);
		my $strongbox = $self->_strongbox_for_config($new_vault);
		$provider{strongbox} = $strongbox if defined($strongbox);
		$self->config->set('secrets_provider', \%provider);
	} else {
		$self->config->clear('secrets_provider');
	}
	$self->_save_config;
	return;
}

# }}}
# add_vault - TODO: #ADDVAULT add ability to support multiple vaults, default, base and per env {{{
sub add_vault {
}
# }}}
# vault_status - get the status for the associated secret-provider vault {{{
sub vault_status {
	my ($self) = @_;
	return () unless $self->has_vault;

	my $info = $self->config->get("secrets_provider");
	$info->{security} = ($info->{url} =~ /^https/)
		? ($info->{insecure} ? "#Y{(noverify)}" : "")
		: "#Y{(insecure)}";

	my @candidates = Service::Vault->find(url => $info->{url});
	if (! scalar(@candidates)) {
		$info->{alias_error} = "No alias for this URL found on local system";
		# A URL can carry a username and password, so the suggestion names
		# the vault by its scheme, host, and port.
		$info->{status} = sprintf(q(Run 'safe target "%s" "}#Ri{<alias>}#R{"), Genesis::traced_endpoint($info->{url})) . ($info->{insecure} ? " -k" : "") . "' to create an alias for this URL";
		return %$info;
	}

	if (scalar(@candidates) > 1) {
		$info->{alias_error} = "Multiple aliases for this URL found on local system";
		$info->{status} = "Remove all but one of the following safe targets: ".join(", ", map {$_->{name}} @candidates);
		return %$info;
	}

	my $vault = $candidates[0];
	local $ENV{QUIET} = 1;
	$info->{alias} = $vault->name;
	$info->{status} = $vault->status;
	return %$info;
}

# }}}
# get_ancestral_vault {{{
sub get_ancestral_vault {
	my ($self, $env) = @_;
	return Genesis::Env->new(name=>$env, top=>$self)->get_ancestral_vault();
}

sub reset_vault {
	my $self = shift;
	my $no_vault = defined($_[0]) && $_[0] eq 'no-vault';

	$self->_clear_memo('__vault');
	$ENV{GENESIS_NO_VAULT}=($no_vault ? '1' : '')
}

# }}}

# Repository management
# link_dev_kit - build a symbolic link to the specified path as a dev kit {{{
sub link_dev_kit {
	my ($self, $path) = @_;
	debug("linking dev kit '$path'");
	my $abs = Cwd::abs_path($path)
		or die "Unable to locate $path from ".Cwd::getcwd."\n";

	my $dev = $self->path('dev');
	unlink($dev) if -l $dev; # overwrite the link
	die "dev/ already exists, and is not a symbolic link\n"
		if -e $dev;

	symlink_or_fail($abs, $dev);
	return $self;
}

# }}}
# embed - embed the current version of genesis in the repository for CI pipeline usage {{{
sub embed {
	my ($self, $bin) = @_;
	debug("embedding `genesis' binary installed at $bin...");

	$self->mkdir(".genesis/bin");
	copy_or_fail(Cwd::abs_path($bin), $self->path(".genesis/bin/genesis"));
	chmod_or_fail(0755, $self->path(".genesis/bin/genesis"));
	return 1;
}

# }}}
# embedded_genesis - how the Genesis embedded here compares with the one running (D189) {{{
#
# At a commit, or in the working tree where none is named.  What is running
# is the file embed would write.
sub embedded_genesis {
	my ($self, %at) = @_;
	my $path = '.genesis/bin/genesis';
	my $hash = sub {
		my ($sha, $rc) = run({stderr => 0, output => 'reveal'}, 'git', 'hash-object', '--no-filters', '--', $_[0]);
		return $rc ? undef : $sha =~ s/\s+\z//r;
	};

	my $held;
	if (defined $at{commit}) {
		my ($in_git) = $self->git->prefixed($path);
		$held = $self->git->read_blobs($at{commit}, $in_git)->{$in_git};
	} elsif (-f $self->path($path)) {
		$held = {sha => $hash->($self->path($path)), content => slurp($self->path($path))};
	}

	return embedded_genesis_verdict(
		$held, $hash->(Cwd::abs_path($ENV{GENESIS_CALLBACK_BIN} || $0)), $Genesis::VERSION);
}

# }}}
# embedded_genesis_verdict - same, same-version, differs or missing, with both versions {{{
sub embedded_genesis_verdict {
	my ($held, $running_sha, $running) = @_;
	return {is => 'missing', running => $running} unless $held;
	return {is => 'same', running => $running, embedded => $running}
		if defined $running_sha && ($held->{sha} // '') eq $running_sha;

	my $embedded = packed_genesis_version($held->{content});
	my $alike    = defined $embedded && defined $running && $embedded eq $running;
	return {is => $alike ? 'same-version' : 'differs', running => $running, embedded => $embedded};
}

# }}}
# packed_genesis_version - the version a packed Genesis was branded with, or undef {{{
sub packed_genesis_version {
	my ($bytes) = @_;
	my ($payload) = ($bytes // '') =~ /^__(?:END|DATA)__\n[^\n]*\n(.+)\z/ms or return undef;

	require MIME::Base64;
	require IO::Uncompress::Gunzip;
	my $packed = MIME::Base64::decode_base64($payload);
	my $tar;
	IO::Uncompress::Gunzip::gunzip(\$packed => \$tar) or return undef;

	# pack writes `$VERSION = "X.Y.Z";`; earlier releases wrote $Genesis::VERSION.
	my ($version) = ($tar // '') =~ /^\$(?:Genesis::)?VERSION\s*=\s*"([^"]*)"/m;
	return $version;
}

# }}}
# genesis_file_identity - what a Genesis file says it is, with its SHA-1 (D206) {{{
sub genesis_file_identity {
	my ($path) = @_;
	return undef unless defined $path && -f $path;

	# pack writes the line ahead of the stub's code.
	open my $fh, '<', $path or return undef;
	my $head = '';
	for (1 .. 5) {
		defined(my $line = <$fh>) or last;
		$head .= $line;
	}
	close $fh;
	my ($label, $commit, $dirty, $stamp) = _identity_line($head);

	require Digest::SHA;
	my $sha1 = eval {Digest::SHA->new(1)->addfile($path, 'b')->hexdigest};

	return {
		label => $label, commit => $commit, stamp => $stamp,
		dirty => $dirty ? 1 : 0, sha1 => $sha1,
	};
}

# }}}
# _identity_line - the label, commit, dirty mark and stamp pack wrote {{{
sub _identity_line {
	my ($head) = @_;
	return ($head // '') =~ /^# Genesis (\S+) \(([0-9a-f]+)(\+)?\) build (\S+)$/m;
}

# }}}
# embedded_label - the version a packed Genesis says it is, from its content {{{
sub embedded_label {
	my ($content) = @_;
	return undef unless defined $content;
	# pack writes the line ahead of the stub's code.
	my @head = split /\n/, substr($content, 0, 2048), 6;
	return (_identity_line(join("\n", @head[0 .. ($#head < 4 ? $#head : 4)], '')))[0];
}

# }}}
# same_genesis - whether two identities are one Genesis (D206) {{{
sub same_genesis {
	my ($one, $other) = @_;
	return 0 unless $one && $other;
	return 0 if ($one->{label} // '') ne ($other->{label} // '');

	my $stamped = defined $one->{label} && !grep {
		!defined $one->{$_} || !defined $other->{$_} || $one->{$_} ne $other->{$_}
	} qw/commit stamp/;
	return 1 if $stamped && !$one->{dirty} && !$other->{dirty};

	return defined $one->{sha1} && defined $other->{sha1}
		&& $one->{sha1} eq $other->{sha1} ? 1 : 0;
}

# }}}
# path - return the path of the repo, or absolute path of the specified relative path {{{
sub path {
	my ($self, $relative) = @_;
	return $relative ? "$self->{root}/$relative"
	                 :  $self->{root};
}

# }}}
# git - the handle on the repository this deployment root lives in {{{
#
# The one handle every caller of the repository shares (Service::Git keeps
# one per root), so a reader holding a Top asks here rather than building one
# from a path.  For a pipeline it carries the remote the source-control block
# resolved, which _source_control sets on it.
sub git {
	my ($self) = @_;
	require Service::Git;
	my $git = Service::Git->new($self->path);

	# Weak, because the handle is shared and outlives any one Top.
	Scalar::Util::weaken(my $top = $self);
	return $git->pipeline_remote_resolver(sub {
		return undef unless $top && $top->config->get('pipeline.enabled');
		return $top->_source_control->{remote};
	});
}

# }}}
# mkfile - make a file with the given content relative to the root of the repo {{{
sub mkfile {
	my ($self, $file, @rest) = @_;
	mkfile_or_fail($self->path($file), @rest);
}

# }}}
# mkdir - make a directory relative to the root of the repo {{{
sub mkdir {
	my ($self, $dir, @rest) = @_;
	mkdir_or_fail($self->path($dir), @rest);
}

# }}}
# config - read the configuration of the repo {{{
sub config {
	my ($self) = @_;
	return $self->{__config} if defined($self->{__config});
	my $ref = $self->_memoize(sub {
		my ($self) = @_;
		return Genesis::Config->new(
			$self->_config_from_branch // $self->path(".genesis/config"));
	});
	$self->_validate_config if -f $self->path(".genesis/config");
	return $ref;
}

# }}}
# config_unjudged - whether this Top reads its configuration without judging it {{{
sub config_unjudged {
	return $_[0]{__config_repair} ? 1 : 0;
}

# }}}
# _config_from_branch - another branch's .genesis/config written out, where one is named (D206) {{{
sub _config_from_branch {
	my ($self) = @_;
	my $branch = $ENV{GENESIS_USE_CONFIG_BRANCH};
	return undef unless defined $branch && length $branch;

	# A tree written out from a commit reads its own file.
	return undef if $self->{__materialised_tree};

	require Service::Git;
	my $git = Service::Git->new($self->path);
	my ($read) = grep {$git->branch_exists($_)} $branch, map {"$_/$branch"} $git->remote_names;
	bail({exitcode => CONFIG},
		"Cannot read the configuration from #C{%s}, as #C{--use-config-branch} ".
		"asks: there is no such branch in this clone.", $branch) unless $read;

	my ($path) = $git->prefixed('.genesis/config');
	my $held   = $git->read_blobs($read, $path)->{$path};
	bail({exitcode => CONFIG},
		"Cannot read the configuration from #C{%s}, as #C{--use-config-branch} ".
		"asks: that branch carries no #C{%s}.", $branch, $path) unless $held;

	my $file = workdir().'/config';
	mkfile_or_fail($file, $held->{content});
	return $file;
}

# }}}
# type - return the deployment type {{{
sub type {
	my ($self) = @_;
	return $self->config->get("deployment_type");
}

# }}}
# deployment_slug_for - the deployment slug for an environment name {{{
#
# <env>/<type>, the one identity the branch, the vault path, and the BOSH
# deployment name all render.  The argument is a name as a string and
# never an environment object, so that a caller holding only a name
# composes the slug without loading one, which is what pipeline-apply
# creating branches and pipeline-status listing them both do.
sub deployment_slug_for {
	my ($self, $env_name) = @_;
	bug(
		"deployment_slug_for expects an environment name, got a %s",
		ref($env_name)
	) if ref($env_name);
	bug("deployment_slug_for called without an environment name")
		unless defined($env_name) && length($env_name);
	return sprintf('%s/%s', $env_name, $self->type);
}

# }}}
# branch_for - the deployment branch for an environment name {{{
#
# The deployment branch is the slug, with no decoration of its own.
sub branch_for {
	my ($self, $env_name) = @_;
	return $self->deployment_slug_for($env_name);
}

# }}}
# pr_branch_for - the pull request branch for an environment name {{{
#
# The prefix joined onto the slug, with no second argument, so the branch
# reads pr/qa/bosh under the defaults.  The join can take a name that is
# already the control branch or that a deployment branch already owns,
# and the second of those needs an environment whose name is the prefix
# followed by another environment's name, as with the prefix pr- and the
# environments lab and pr-lab.  Both the prefix and the type append, so
# the type cancels on both sides and the comparison is against the
# composed branch names.  Refusing the collision belongs here, in the one
# place a pull request branch is named, rather than in each caller.
#
# The names to compare against are the caller's to pass where it already
# holds them.  pipeline_env_names memoises nothing and builds the whole
# topology, which walks every environment file, so a run asking about each
# pull request environment in turn paid for one entire topology per ask.
# Every such caller already has one in hand and passes its environment
# names through envs.
sub pr_branch_for {
	my ($self, $env_name, %opts) = @_;
	my ($branch, @collisions) = $self->_pr_branch_collisions($env_name, %opts);
	bail({exitcode => CONFIG}, @{$collisions[0]}) if @collisions;
	return $branch;
}

# }}}
# pr_branch_problems - the join, with every collision answered as a problem {{{
#
# D115 collects every collision with every other problem a run finds, so the
# branch comes back beside each collision's refusal as a CONFIG problem.
sub pr_branch_problems {
	my ($self, $env_name, %opts) = @_;
	my ($branch, @collisions) = $self->_pr_branch_collisions($env_name, %opts);
	return ($branch, map {
		{code => CONFIG, text => sprintf($_->[0], @{$_}[1 .. $#$_])}
	} @collisions);
}

# }}}
# _pr_branch_collisions - the join, and each name it collides with {{{
#
# Each collision is its refusal as a format and its arguments, so the one
# that refuses passes the names through as arguments and the one that answers
# composes the same words.
sub _pr_branch_collisions {
	my ($self, $env_name, %opts) = @_;
	my $branch = $self->pr_prefix . $self->deployment_slug_for($env_name);
	my @envs   = $opts{envs} ? @{$opts{envs}} : $self->pipeline_env_names;

	my @collisions = map {[
		"The pull request branch for #C{%s} would be #R{%s}, which is the ".
		"deployment branch of the environment #C{%s}.\n".
		"Change #C{pipeline.source_control.pr_prefix} to a prefix no ".
		"environment name begins with.",
		$env_name, $branch, $_
	]} grep {$branch eq $self->branch_for($_)} @envs;

	push @collisions, [
		"The pull request branch for #C{%s} would be #R{%s}, which is the ".
		"control branch.\n".
		"Change #C{pipeline.source_control.pr_prefix} so the two names ".
		"cannot meet.",
		$env_name, $branch
	] if $branch eq $self->control_branch;

	return ($branch, @collisions);
}

# }}}
# pipeline_enabled - whether this repository declares a pipeline {{{
#
# Reads pipeline.enabled and nothing else.  It replaces ci_configured
# and ci_enabled, which are removed rather than kept as a guard beside
# the provider read, because pairing the two is what let a repository
# with no pipeline and one with a manual pipeline read alike.
sub pipeline_enabled {
	my ($self) = @_;
	return 0 if $self->pipeline_disabled_by_request;
	return $self->_shape->config->get('pipeline.enabled') ? 1 : 0;
}

# }}}
# pipeline_disabled_by_request - whether this run was asked to act as though there were no pipeline (D207) {{{
sub pipeline_disabled_by_request {
	return envset('GENESIS_DISABLE_PIPELINE') ? 1 : 0;
}

# }}}
# _schema_as_judged - a schema with the pipeline section left unread where the run asked for that (D207) {{{
sub _schema_as_judged {
	my ($self, $schema) = @_;
	return $schema unless $self->pipeline_disabled_by_request;
	return {%$schema, pipeline => {type => 'any'}};
}

# }}}
# _shape - the Top the pipeline's shape is read from {{{
sub _shape {
	my ($self) = @_;
	return $self if $self->{__materialised_tree};
	my $shape = $self->{__shape} //= $self->_read_shape;
	$self->_refuse_invalid_shape($shape) if $shape->{__config_problems};
	return $shape;
}

# }}}
# _refuse_invalid_shape - refuse a shape whose tree fails the configuration checks {{{
sub _refuse_invalid_shape {
	my ($self, $shape) = @_;
	my $at = substr($self->{__shape_commit} // '', 0, 7);
	bail({exitcode => CONFIG},
		"%s".
		"%s at #C{%s} fails the configuration checks, so the pipeline's shape ".
		"cannot be read from it:\n%s\n\n".
		"Fix the configuration on #C{%s} and push it.  A preview, such as ".
		"#C{genesis pipeline-describe}, reads the fix from the working tree ".
		"before it is committed.",
		$self->_unsaved_control_edits,
		"#C{".($self->{__shape_ref} // $self->{__control_ref} // $self->control_branch)."}",
		$at, join('', map {"\n[[".bullet('', inline => 1, indent => 2).">>$_"}
			@{$shape->{__config_problems}}),
		$self->control_branch);
}

# }}}
# _unsaved_control_edits - what this clone holds that the shape cannot see {{{
#
# The shape is control as committed, and on the remote where there is one,
# so the likeliest reason it still fails is a fix made here and not yet
# committed or pushed.  Said first, ahead of the failure.
sub _unsaved_control_edits {
	my ($self) = @_;
	my $text = '';
	my $read = $self->{__control_ref} // $self->control_branch;

	my ($status) = run({dir => $self->path, stderr => 0, output => 'reveal'}, 'git', 'status', '--porcelain', '--', '.');
	my @dirty = map {substr($_, 3)} grep {length > 3 && !/^\?\?/} split /\n/, ($status // '');
	$text .= sprintf(
		"This reads #C{%s} as committed, not this working tree, which has ".
		"uncommitted changes to:\n%s\nCommit them on #C{%s} and push them.\n\n",
		$read, join("\n", map {"[[  - >>#C{$_}"} @dirty), $self->control_branch
	) if @dirty;

	my $shape = $self->{__shape_commit};
	my $local = $shape && (run({dir => $self->path, stderr => 0, output => 'reveal'},
		'git', 'rev-parse', '-q', '--verify', 'refs/heads/'.$self->control_branch))[0];
	if ($local && $local ne $shape) {
		my ($ahead) = run({dir => $self->path, stderr => 0, output => 'reveal'},
			'git', 'rev-list', '--count', "$shape..$local");
		$text .= sprintf(
			"Local #C{%s} is %d commit%s ahead of #C{%s}, which is what this reads; push %s.\n\n",
			$self->control_branch, $ahead, $ahead == 1 ? '' : 's', $read, $ahead == 1 ? 'it' : 'them'
		) if $ahead;
	}
	return $text;
}

# }}}
# assert_control_readable - refuse where control's tree fails the configuration checks {{{
sub assert_control_readable {
	my ($self) = @_;
	$self->_shape;
	return 1;
}

# }}}
# control_config_problems - what control's own configuration fails, without refusing {{{
sub control_config_problems {
	my ($self) = @_;
	return () if $self->{__materialised_tree};
	return () if $self->pipeline_disabled_by_request; # control is not read (D207)
	my $at = $self->_control_shape;
	return () if !$at || $at == $self;
	return @{$at->{__config_problems} || []};
}

# }}}
# worktree_config_problems - what the working tree's own configuration fails, without refusing {{{
sub worktree_config_problems {
	my ($self) = @_;
	return () if $self->pipeline_disabled_by_request; # the section is not judged (D207)
	return $self->_config_problems;
}

# }}}
# shape_commit - the control commit the pipeline's shape was read at {{{
#
# The commit _shape resolved control to, which is control on T, or the local
# control branch in a clone with no remote, or the commit read_shape_from
# read, so a report can name what its topology came from.  Undefined where
# the tree reads its own files.
sub shape_commit {
	my ($self) = @_;
	$self->_shape;
	return $self->{__shape_commit};
}

# }}}
# read_shape_from - read the pipeline's shape at a ref other than control {{{
#
# The one exception to control's shape (D112): the two describing commands
# preview a change to the shape before it is merged.  The ref's tree is read
# the way control's is, so it is validated as control's would be, and every
# shape read on this Top answers from it from here on.
sub read_shape_from {
	my ($self, $ref) = @_;

	my $git = $self->git;
	my $sha = $git->sha("$ref^{commit}")
		or bail("Cannot read the pipeline's shape from #C{%s}, which names no ".
			"commit in this repository.", $ref);

	# Opening a Top sets GENESIS_ROOT, and this read must leave the
	# command's own repository where it stands.
	local %ENV = %ENV;
	my (undef, $at) = $self->_topology_at($git, $sha);
	$self->{__shape}        = $at // $self->_no_pipeline_shape;
	$self->{__shape_commit} = $sha;
	$self->{__shape_ref}    = $ref;
	return $self;
}

# }}}
# shape_ref - the ref read_shape_from read the shape at {{{
sub shape_ref {
	return $_[0]{__shape_ref};
}

# }}}
# read_shape_from_worktree - read the pipeline's shape off the tree in front of the command {{{
sub read_shape_from_worktree {
	my ($self) = @_;
	$self->{__shape} = $self;
	Scalar::Util::weaken($self->{__shape});
	delete @{$self}{qw/__shape_commit __shape_ref/};
	return $self;
}

# }}}
# worktree_gaps - what separates the deployment root's working tree from control on T {{{
sub worktree_gaps {
	my ($self) = @_;
	my $git     = $self->git;
	my $control = $self->control_branch;

	# Only the files a shape is read from, as _topology_at reads them.
	my ($prefix) = $git->prefixed('');
	my $status   = $git->status(length($prefix // '') ? $prefix : ());
	my %gaps     = (uncommitted => [sort grep {
		$_ eq '.genesis/config' || $_ eq 'dev/kit.yml' || m{^[^/]+\.ya?ml$}
	} $git->unprefixed(keys %$status)]);

	my $branch = $git->current_branch;
	$gaps{branch} = $branch if defined($branch) && $branch ne $control;

	my $remote = eval {$self->source_control_remote};
	return \%gaps unless defined($remote) && length($remote);
	my $sha = $git->sha("refs/remotes/$remote/$control") or return \%gaps;
	$gaps{tracking} = {ref => "$remote/$control", commit => $sha};

	return \%gaps if exists $gaps{branch};
	my $div = $git->resolve_branch($control, remote => $remote) // {};
	@gaps{qw/ahead behind/} = map {$div->{$_} // 0} qw/ahead behind/;
	return \%gaps;
}

# }}}
# _read_shape - resolve control once and write its tree out {{{
#
# Control is read as R holds it when the command starts, so this runs once
# per Top and _shape keeps its answer, a failure to read control included.
# Control moving on R after that is guarded where it matters, by the
# publish's leases and control re-check, and the next command reads it anew.
#
# A deployment root under no git control can hold no pipeline, so it reads its
# own files and asks git nothing more.  A clone with no control ref at all
# reads its own files too, so the refusals about a missing control branch are
# met where they always were.  A control that carries no root for this
# deployment type has no pipeline for it, whatever the branch in front of the
# command declares, so the shape is empty rather than the branch's.
#
# The tree one commit writes out is the same for every command that reads it,
# so it is kept for the life of the process under the root and the commit,
# and a later command in the process at that commit resolves control and
# reads nothing more.
my %SHAPE_AT;
sub _read_shape {
	my ($self) = @_;
	my $sha = $self->{__shape_commit} = $self->_control_commit or return $self;
	return $self->_control_shape($sha);
}

# }}}
# _control_shape - control's tree, written out once per commit {{{
sub _control_shape {
	my ($self, $sha) = @_;

	$sha //= $self->_control_commit or return $self;

	require Cwd;
	my $key = join("\0", Cwd::abs_path($self->path) // $self->path, $sha);
	return $SHAPE_AT{$key} //= do {
		my $git = $self->git;

		# Opening a Top sets GENESIS_ROOT, and this read must leave the
		# command's own repository where it stands.
		local %ENV = %ENV;
		my (undef, $at) = $self->_topology_at($git, $sha);
		$at // $self->_no_pipeline_shape;
	};
}

# }}}
# _no_pipeline_shape - the shape of a deployment type control has no root for {{{
#
# A tree holding nothing but a configuration that names the type and no
# pipeline, so every shape key reads as a repository with no pipeline: not
# enabled, no environments, every default.
sub _no_pipeline_shape {
	my ($self) = @_;
	require File::Temp;
	my $scratch = File::Temp->newdir();
	CORE::mkdir("$scratch/.genesis");
	open my $fh, '>', "$scratch/.genesis/config"
		or bug("Could not write a scratch configuration under %s: %s", "$scratch", $!);
	print $fh "---\ndeployment_type: ".$self->type."\n";
	close $fh;

	my $at = Genesis::Top->new("$scratch", materialised_tree => 1);
	$at->{__scratch_tree} = $scratch;
	return $at;
}

# }}}
# _control_commit - the commit control stands at, in one git call {{{
#
# One for-each-ref reads the local control branch and every remote's copy of
# it, and the remote is the one _resolve_remote finds, but without its
# refusal, which the configuration load raises for a pipeline.  A clone with
# no remote copy of control, or whose remotes settle on none, reads its local
# branch, and one with no control at all, or a directory under no git
# control, where the call itself fails, answers undef.
sub _control_commit {
	my ($self) = @_;
	my $control = $self->control_branch;
	my %sha = $self->_control_refs($control) or do {
		# A pipeline task's single-branch clone holds no control (D121), so
		# control is fetched from the remote rather than read off this tree.
		# An operator's clone without it is told so, by the pre-flight.
		return undef unless $ENV{GENESIS_PIPELINE_TASK};
		my $remote = $self->_resolve_remote($control)->{remote};
		run({stderr => 0, output => 'reveal'}, 'git', '-C', $self->path, 'fetch', '-q', $remote,
			"+refs/heads/$control:refs/remotes/$remote/$control") if defined $remote;
		$self->_control_refs($control);
	};
	return undef unless %sha;
	my @refs = ("refs/heads/$control");
	if (grep {m{^refs/remotes/}} keys %sha) {
		my $remote = $self->_resolve_remote($control)->{remote};
		unshift @refs, "refs/remotes/$remote/$control" if defined $remote;
	}
	for my $ref (@refs) {
		next unless $sha{$ref};
		# Kept so a refusal can say which copy of control it read.
		$self->{__control_ref} = $ref =~ s{^refs/(?:remotes|heads)/}{}r;
		return $sha{$ref};
	}
	return undef;
}

# }}}
# _control_refs - the local and remote control refs this clone holds, ref to sha {{{
sub _control_refs {
	my ($self, $control) = @_;
	my ($out, $rc) = run({stderr => 0, output => 'reveal'},
		'git', '-C', $self->path, 'for-each-ref',
		'--format=%(refname)%09%(objectname)',
		"refs/heads/$control", "refs/remotes/*/$control");
	return () if $rc || !defined $out;
	return map {split /\t/} split /\n/, $out;
}

# }}}
# control_manifest_copies - an environment's .genesis/manifests copies, as control holds them (D231) {{{
sub control_manifest_copies {
	my ($self, $name) = @_;
	my $list   = wantarray;
	my $missed = sub {return $list ? (undef, $_[0]) : undef};

	my $sha = $self->_control_commit
		or return $missed->(sprintf("there is no control branch (%s) to read in %s",
			$self->control_branch // 'unnamed', $self->path));
	my $ref = $self->{__control_ref} // $self->control_branch;

	my $git    = $self->git;
	my $prefix = ($git->prefixed(''))[0] // '';
	my %path   = (
		manifest   => "$name.yml",
		vars       => "$name.vars",
		state      => "$name-state.json",
		state_yml  => "$name-state.yml",
		store      => "$name-store.yml",
	);
	my $blobs = $git->read_blobs($sha, map {"$prefix.genesis/manifests/$_"} values %path);
	my %copies;
	for my $kind (keys %path) {
		my $blob = $blobs->{"$prefix.genesis/manifests/$path{$kind}"} or next;
		$copies{$kind} = $blob->{content};
	}
	my $older_state = delete $copies{state_yml};
	$copies{state} //= $older_state if defined $older_state;

	return $missed->(sprintf("%s at %s holds no .genesis/manifests/%s",
		$ref, substr($sha, 0, 10), $path{manifest})) unless defined $copies{manifest};
	return {%copies, commit => $sha, ref => $ref};
}

# }}}
# _resolve_remote - the remote this clone's pipeline lives on (D118) {{{
#
# A remote is found by the repository it points at, not by its name, since
# the name and the protocol are each cloner's own.  The clone's own pin,
# genesis.remote in its .git/config, is read first and wins.  Otherwise one
# remote is used whatever its URL, unless it names a repository other than
# the configured one.  Among several, the ones naming the repository are
# kept, the configured one or else the one they all agree on, and control's
# upstream chooses between spellings of it; a fork is never chosen by
# tracking.
#
# It answers a refusal rather than raising one, because _control_commit asks
# before the configuration is validated, and in repositories with no
# pipeline at all, where the shape reads the local branch instead.  Read from
# the tree in front of the command, because it says where control is.  The
# answer is kept on this Top, since every read at one command is one read.
sub _resolve_remote {
	my ($self, $control) = @_;
	return $self->{__resolved_remote} //= do {
		my $config = $self->config;
		my $git    = $self->git;

		my $written = $config->get('pipeline.source_control.repository');
		my $want    = defined $written ? repository_identity($written) : undef;
		my ($pin, $outside) = $git->remote_pin;
		my @listed  = map {
			[$_, $git->configured_url($_), $self->_remote_identity($_)]
		} $git->remote_names;

		_warn_outside_pin($outside) if defined $outside && !defined $pin;

		  defined $pin   ? _pinned_remote($pin, \@listed, $want)
		: !@listed       ? {refusal => _remote_refusal(none => want => $want)}
		: @listed == 1   ? _only_remote($listed[0], $want)
		:                  _matched_remote($git, $control, \@listed, $want);
	};
}

# }}}
# _pinned_remote - the remote the clone's own genesis.remote names {{{
#
# Read before the match and not checked against the repository, because the
# pin is for a remote whose URL the identity cannot match.  A pin naming no
# remote is refused rather than passed over, since it was set on purpose.
sub _pinned_remote {
	my ($pin, $listed, $want) = @_;
	my ($entry) = grep {$_->[0] eq $pin} @$listed;
	return {refusal => _remote_refusal(absent_pin => pin => $pin,
			listed => $listed)} unless $entry;
	return {remote => $pin, identity => $want // $entry->[2], how => 'pinned'};
}

# }}}
# _warn_outside_pin - say why a genesis.remote set outside the clone is ignored {{{
sub _warn_outside_pin {
	my ($pin) = @_;
	warning(
		"#C{genesis.remote} is set to #C{%s} outside this clone, in your own or ".
		"the system's git configuration, which would pin every repository on ".
		"this machine, so it is ignored.  To pin this clone's pipeline remote, ".
		"set it in this clone alone:\n\n  git config --local genesis.remote %s\n",
		$pin, $pin
	);
}

# }}}
# _remote_identity - the repository one remote points at, or undef {{{
#
# Read from the URL as configured, and from the URL git rewrites it to only
# where the configured one names no repository, so a shorthand resolves
# through its rewrite while a rewrite sending a repository's traffic
# elsewhere leaves its identity as written.  An ssh host alias is resolved to
# its real host first.
sub _remote_identity {
	my ($self, $remote) = @_;
	my $git = $self->git;
	for my $url ($git->configured_url($remote), $git->remote_url($remote)) {
		my $identity = repository_identity(_ssh_host_resolved($git, $url));
		return $identity if $identity;
	}
	return undef;
}

# }}}
# _ssh_host_resolved - an ssh URL with its host alias replaced by the real host {{{
sub _ssh_host_resolved {
	my ($git, $url) = @_;
	return $url unless defined $url
		&& $url =~ m{^((?:ssh://)?[^@/]+\@)([^:/]+)(.*)$};
	my ($user, $host, $rest) = ($1, $2, $3);
	return $url if $host =~ /github/i;
	my $real = $git->ssh_hostname($host);
	return defined $real ? "$user$real$rest" : $url;
}

# }}}
# _only_remote - a clone's single remote, unless it names another repository {{{
sub _only_remote {
	my ($entry, $want) = @_;
	my ($remote, undef, $identity) = @$entry;
	return {refusal => _remote_refusal(unmatched =>
			want => $want, listed => [$entry])}
		if $want && $identity && _identity_key($want) ne _identity_key($identity);
	return {remote => $remote, identity => $want // $identity, how => 'only'};
}

# }}}
# _matched_remote - among several remotes, the one naming the repository {{{
sub _matched_remote {
	my ($git, $control, $listed, $want) = @_;
	my %id = map {($_->[0] => $_->[2])} @$listed;
	my @names = map {$_->[0]} @$listed;

	my @matched;
	if ($want) {
		my $key = _identity_key($want);
		@matched = grep {$id{$_} && _identity_key($id{$_}) eq $key} @names;
	} else {
		my %by;
		push @{$by{_identity_key($id{$_})}}, $_ for grep {$id{$_}} @names;
		return {refusal => _remote_refusal(several => listed => $listed)}
			if keys(%by) > 1;
		@matched = map {@$_} values %by;
	}
	return {refusal => _remote_refusal(unmatched => want => $want,
			listed => $listed)} unless @matched;

	my $chosen = @matched == 1 ? $matched[0] : do {
		my $upstream = $git->branch_upstream_remote($control);
		(defined $upstream && grep {$_ eq $upstream} @matched) ? $upstream : undef;
	};
	my %matched = map {($_ => 1)} @matched;
	return {refusal => _remote_refusal(ambiguous => control => $control,
			listed => [grep {$matched{$_->[0]}} @$listed])}
		unless defined $chosen;
	return {remote => $chosen, identity => $want // $id{$chosen}, how => 'matched'};
}

# }}}
# _remote_refusal - the words for a remote _resolve_remote cannot settle {{{
#
# Each lists the clone's remotes with the URL each is configured with and the
# repository it points at, since the operator's next step is to change one of
# them, the configuration, or the pin, and each gives those steps as commands
# with the names filled in where there is one name to fill.
sub _remote_refusal {
	my ($kind, %o) = @_;
	my $name   = sub {join('/', @{$_[0]}{qw/owner repo/})};
	my @listed = @{$o{listed} || []};
	my $lines  = join('', map {
		my ($remote, $url, $identity) = @$_;
		sprintf("  #C{%s}  %s  (%s)\n", $remote, $url // '(no url)', $identity
			? $name->($identity) . " on $identity->{host}"
			: 'names no repository');
	} @listed);
	my $one = @listed == 1 ? $listed[0][0] : '<remote>';
	my $url = $o{want}
		? sprintf('git@%s:%s.git', $o{want}{host}, $name->($o{want}))
		: '<url>';
	my $pin = sprintf("  git config genesis.remote %s\n", $one);

	if ($kind eq 'none') {
		return sprintf(
			"This clone has no git remote, and the pipeline's branches live on ".
			"one.  Add the repository the pipeline lives in:\n\n".
			"  git remote add origin %s\n", $url);
	}
	if ($kind eq 'absent_pin') {
		return sprintf(
			"#C{genesis.remote} names #C{%s}, which is not a remote of this ".
			"clone.  The clone's remotes are:\n\n%s\n".
			"Take the pin off:\n\n  git config --local --unset genesis.remote\n\n".
			"or set it to one of the remotes above:\n\n%s",
			$o{pin}, $lines, $pin);
	}
	if ($kind eq 'several') {
		return sprintf(
			"This clone's remotes point at more than one repository, so which one ".
			"the pipeline lives in cannot be told from them:\n\n%s\n".
			"Set #C{pipeline.source_control.repository} in #C{.genesis/config} to ".
			"the repository the pipeline lives in, which settles it for every ".
			"clone, or pin the remote for this clone alone:\n\n%s",
			$lines, $pin);
	}
	if ($kind eq 'ambiguous') {
		my $first = $listed[0][0];
		return sprintf(
			"Remotes %s all point at #C{%s}, and the control branch's upstream ".
			"names none of them:\n\n%s\nChoose one by tracking it:\n\n".
			"  git branch --set-upstream-to=%s/%s %s\n\n".
			"or pin it for this clone alone:\n\n%s",
			join(' and ', map {"#C{$_->[0]}"} @listed),
			$name->($listed[0][2]), $lines, $first, $o{control}, $o{control},
			$pin);
	}
	# no match
	return sprintf(
		"No remote of this clone points at a repository the pipeline can be ".
		"told to live in.  The clone's remotes are:\n\n%s\n".
		"Set #C{pipeline.source_control.repository} in #C{.genesis/config} to ".
		"the repository the pipeline lives in, or pin the remote for this ".
		"clone alone:\n\n%s", $lines, $pin
	) unless $o{want};
	return sprintf(
		"No remote of this clone points at #C{%s} on #C{%s}, which ".
		"#C{pipeline.source_control.repository} names.  The clone's remotes ".
		"are:\n\n%s\nAdd one:\n\n  git remote add <name> %s\n\n".
		"point one at it:\n\n  git remote set-url %s %s\n\n".
		"or, for a remote that mirrors the repository on a host it cannot be ".
		"matched to, pin it for this clone alone:\n\n%s",
		$name->($o{want}), $o{want}{host}, $lines, $url, $one, $url, $pin);
}

# }}}
# pipeline_provider_type - the pipeline's provider, or undef when there is none {{{
#
# Checks pipeline_enabled first and answers undef when the pipeline is not
# enabled, so one read answers both questions and no call site needs a
# guard beside it.  The default is manual, so pipeline.enabled on its own
# is a manual pipeline rather than a half-configured one.  The name is
# qualified because Genesis classifies providers of several kinds.
sub pipeline_provider_type {
	my ($self) = @_;
	return undef unless $self->pipeline_enabled;
	return $self->_shape->config->get('pipeline.provider.type', 'manual') // 'manual';
}

# }}}
# pipeline_provider - the configured provider, holding this clone {{{
sub pipeline_provider {
	my ($self, %opts) = @_;
	require Genesis::CI::Provider;
	return Genesis::CI::Provider->new(
		%{$self->_shape->config->get('pipeline.provider') || {}},
		type  => $self->pipeline_provider_type // 'manual',
		clone => $self->git,
		%opts,
	);
}

# }}}
# manual_pipeline - whether the enabled pipeline is the manual one {{{
#
# True only when pipeline_provider_type is defined and equals manual, so
# the check stays out of every call site.
sub manual_pipeline {
	my ($self) = @_;
	my $type = $self->pipeline_provider_type;
	return (defined($type) && $type eq 'manual') ? 1 : 0;
}

# }}}
# recreate_on_deploy - when this repository recreates VMs on a deploy {{{
#
# Never, redeploy-only, or always, repository-wide rather than per
# environment, because a key that changes how a deployment progresses has to
# be uniform or the earlier environments stop rehearsing the later ones.  It
# has no capability behind it, since --recreate is a BOSH flag and not a
# provider feature.
sub recreate_on_deploy {
	my ($self) = @_;
	return $self->_shape->config->get('pipeline.recreate_on_deploy') // 'never';
}

# }}}
# pipeline_unredacted - whether a pipeline's deploys skip redaction {{{
sub pipeline_unredacted {
	my ($self) = @_;
	return $self->_shape->config->get('pipeline.unredacted') ? 1 : 0;
}

# }}}
# control_branch - the name of the branch that is control {{{
#
# The one reader of pipeline.source_control.control_branch.  The
# constant is its default and nothing more, so a site that reads the
# constant instead of this accessor contradicts the design.
sub control_branch {
	my ($self) = @_;
	return $self->config->get(
		'pipeline.source_control.control_branch', DEFAULT_CONTROL_BRANCH
	);
}

# }}}
# control_requires_pr - the one reader of the pull request key {{{
#
# It decides the branch protection pipeline-apply applies to control, and
# it also decides whether a command that commits on control expects a
# feature branch instead.  One key, two readings of it, so a site that
# turns the protection on never has to find a second switch.
sub control_requires_pr {
	my ($self) = @_;
	return $self->_shape->config->get('pipeline.source_control.control_requires_pr', 0)
		? 1 : 0;
}

# }}}
# pr_prefix - the prefix every pull request branch carries {{{
#
# The one reader of pipeline.source_control.pr_prefix, which falls back
# to the DEFAULT_PR_PREFIX constant above.  The prefix it answers is
# joined onto the deployment slug to name the pull request branch.
sub pr_prefix {
	my ($self) = @_;
	return $self->_shape->config->get(
		'pipeline.source_control.pr_prefix', DEFAULT_PR_PREFIX
	);
}

# }}}
# codeowners_at - the repository's CODEOWNERS file at a commit, where GitHub would read it (D217) {{{
sub codeowners_at {
	my ($self, $git, $commit) = @_;
	my $held = $git->read_blobs($commit, CODEOWNERS_PATHS);
	for my $path (CODEOWNERS_PATHS) {
		return ($path, $held->{$path}{content}) if $held->{$path};
	}
	return ();
}

# }}}
# control_pr_branch_for - the branch a change to control is sent for review on (D214) {{{
sub control_pr_branch_for {
	my ($self, $name) = @_;
	bug("#R{control_pr_branch_for} was handed no name for the branch")
		unless defined($name) && length($name);
	return CONTROL_PR_PREFIX . $name;
}

# }}}
# is_control_pr_branch - whether a branch is one control_pr_branch_for names {{{
sub is_control_pr_branch {
	my ($self, $branch) = @_;
	return index($branch // '', CONTROL_PR_PREFIX) == 0 ? 1 : 0;
}

# }}}
# pipeline_name - the name the configuration gives the pipeline, or undef {{{
#
# A key that says what the pipeline is, so it is control's, through the one
# reader of the shape.
sub pipeline_name {
	my ($self) = @_;
	return $self->_shape->config->get('pipeline.name');
}

# }}}
# pipeline_effective_name - the name the pipeline goes by, pipeline.name or the deployment type {{{
sub pipeline_effective_name {
	my ($self) = @_;
	return $self->pipeline_name // $self->type;
}

# }}}
# pipeline_secrets_store - where Concourse resolves the pipeline's references, or undef {{{
sub pipeline_secrets_store {
	my ($self) = @_;
	# Concourse always resolves through a credential manager, so under it the
	# store exists whether the block is written or not (D141, noted 2026-11-05).
	return undef unless ($self->pipeline_provider_type // '') eq 'concourse';
	my $config = $self->_shape->config;
	my $store  = $config->get('pipeline.provider.secrets_store');
	$store = {} unless ref($store) eq 'HASH';
	(my $prefix = $store->{path_prefix} // '/concourse') =~ s#^/?(.*?)/?$#/$1#;
	return {
		%$store,
		path_prefix => $prefix,
		# "shared" unless the store says otherwise; an empty value says
		# Concourse has no shared path (D170).
		shared_path => $store->{shared_path} // 'shared',
		team        => $config->get('pipeline.provider.team'),
		pipeline    => $self->pipeline_name // $self->type,
	};
}

# }}}
# pipeline_webhooks - whether the pipeline's git resources take webhooks (D143) {{{
sub pipeline_webhooks {
	my ($self) = @_;
	return 0 unless ($self->pipeline_provider_type // '') eq 'concourse';
	return $self->_shape->config->get('pipeline.provider.git.webhooks') ? 1 : 0;
}

# }}}
# pipeline_secrets_vault - the vault the secrets store is in, or undef (D141) {{{
sub pipeline_secrets_vault {
	my ($self) = @_;
	my $store = $self->pipeline_secrets_store or return undef;
	return $self->vault unless $store->{url};
	return $self->_memoize(sub {
		Service::Vault::Remote->attach(
			url       => $store->{url},
			verify    => $store->{insecure} ? 0 : 1,
			namespace => $store->{namespace} // '',
		);
	});
}

# }}}
# pipeline_secret_paths - where Concourse looks for a secret, in its order {{{
sub pipeline_secret_paths {
	my ($self, $name) = @_;
	my $store = $self->pipeline_secrets_store or return ();
	return secret_store_paths($store, $name);
}

# }}}
# secret_store_paths - a store's paths for a secret: pipeline, team, then shared {{{
sub secret_store_paths {
	my ($store, $name) = @_;
	$name =~ s{^/+}{};
	my $prefix = $store->{path_prefix};
	return (
		"$prefix/$store->{team}/$store->{pipeline}/$name",
		"$prefix/$store->{team}/$name",
		(defined $store->{shared_path} && length $store->{shared_path}
			? ("$prefix/" . ($store->{shared_path} =~ s{^/+|/+$}{}gr) . "/$name") : ()),
	);
}

# }}}
# secret_reference_parts - a reference's secret and field, or none for a var source's {{{
sub secret_reference_parts {
	my ($ref) = @_;
	return () if $ref =~ /^[^".]+:/;   # ((source:path.field)) is another source's
	my ($name, $key) = $ref =~ /^"?([^"]+?)"?(?:\.(.+))?$/;
	return ($name, $key // 'value');
}

# }}}
# pipeline_github_token - the GitHub token the configuration names, from the store (D177, D178) {{{
sub pipeline_github_token {
	my ($self, %opts) = @_;
	return $self->_memoize(sub {
		# The compiler hands a task its token in the environment (f8).
		return {} if $ENV{GENESIS_PIPELINE_TASK};
		my $store = $self->pipeline_secrets_store or return {};

		# The token a task is given: api_token, else an https clone
		# credential's password.
		my $sc    = ($self->pipeline_section || {})->{source_control} || {};
		my $key   = '#C{pipeline.source_control.api_token}';
		my $said  = $sc->{api_token};
		unless (defined $said && length $said) {
			my $auth = ref($sc->{auth}) eq 'HASH' ? $sc->{auth} : {};
			return {why => " and $key names no token"}
				unless ($auth->{type} // '') eq 'https';
			$key  = '#C{pipeline.source_control.auth}';
			$said = credential_components(source_control => $auth)->{password}{secret_ref};
		}

		require Genesis::CI::ProviderCompiler;
		my ($ref) = (Genesis::CI::ProviderCompiler->secret_ref($said) // '')
			=~ /\A\s*\(\(\s*(.*?)\s*\)\)\s*\z/;
		my ($name, $field) = defined $ref ? secret_reference_parts($ref) : ();
		return {named_by => $key, why => " and $key names no secret of this store"}
			unless defined $name;

		my $unread = " and the token $key names was not read (%s)";
		return {named_by => $key, why => sprintf($unread, '--skip-vault was given')}
			if $opts{skip_vault};
		my $vault  = eval {$self->pipeline_secrets_vault};
		my $status = $vault ? (eval {$vault->status} // 'unreachable') : 'unreachable';
		return {named_by => $key, why => sprintf($unread, "the store is $status")}
			unless $status eq 'ok';

		my @paths = secret_store_paths($store, $name);
		for my $path (@paths) {
			next unless $vault->has($path, $field);
			my $token = $vault->get($path, $field);
			return {named_by => $key, token => $token, at => "$path:$field"}
				if defined $token && length $token;
		}
		return {named_by => $key, why => sprintf(
			" and #C{%s}, which %s names, is at none of %s",
			$ref, $key, join(', ', map {"#C{$_}"} @paths))};
	});
}

# }}}
# pipeline_identity - the name and email a pipeline task commits under (D172) {{{
sub pipeline_identity {
	my ($self) = @_;
	my $written = $self->_shape->config->get('pipeline.source_control.identity');
	$written = {} unless ref($written) eq 'HASH';
	# What a v2 pipeline committed as, for each half left unsaid.
	my %default = (name => 'Concourse Bot', email => 'concourse@pipeline');
	return {map {
		($_ => (defined $written->{$_} && length $written->{$_}) ? $written->{$_} : $default{$_})
	} sort keys %default};
}

# }}}
# pipeline_vault - the vault a pipeline task writes exodus through, or undef (D169) {{{
sub pipeline_vault {
	my ($self) = @_;
	my $config = $self->_shape->config;
	my $block  = $config->get('pipeline.vault');
	return undef unless ref($block) eq 'HASH';

	# The block says how a task logs in.  Where the vault is, is the
	# repository's to say, since a task and an operator reach one endpoint,
	# and a repository with a pipeline names it (D174).
	my $repository = $config->get('secrets_provider');
	$repository = {} unless ref($repository) eq 'HASH';
	my %at = (
		url          => $repository->{url},
		namespace    => $repository->{namespace},
		insecure     => $repository->{insecure} ? 1 : 0,
		no_strongbox => (defined $repository->{strongbox} && !$repository->{strongbox}) ? 1 : 0,
	);

	# A task verifies TLS and expects strongbox unless the repository says
	# otherwise, so an option is carried only where it does.
	my %options = (
		($at{insecure}     ? (tls_verify   => 0) : ()),
		($at{no_strongbox} ? (no_strongbox => 1) : ()),
	);
	return {
		(defined $block->{auth} ? (auth => $block->{auth}) : ()),
		(defined $at{url} && length $at{url} ? (url => $at{url}) : ()),
		(defined $at{namespace} && length $at{namespace} ? (namespace => $at{namespace}) : ()),
		(%options ? (options => \%options) : ()),
	};
}

# }}}
# pipeline_section - the pipeline section of the configuration, as control holds it {{{
#
# For a reader that takes the whole block, such as the compiler's parser, so
# it reads control's block through the one reader of the shape rather than
# the configuration in front of the command.  The keys that say where control
# is are in it as control holds them too, and their readers stay the
# accessors that read them locally.
sub pipeline_section {
	my ($self) = @_;
	return $self->_shape->config->get('pipeline');
}

# }}}
# pipeline_env - an environment of the pipeline, read from control's tree {{{
#
# For a reader that wants an environment's pipeline facts, its own pipeline
# keys and the files it takes, where the tree in front of the command may not
# carry its file at all: a deploy standing on a deployment branch holds only
# its own environment's hierarchy.  The environment is loaded bare from the
# tree control was read from, and the repository's vault is lent to that tree
# so its records are read where the environment's own would be.
sub pipeline_env {
	my ($self, $name) = @_;
	my $shape = $self->_shape_with_vault;
	require Genesis::Env;
	return Genesis::Env->bare($name, $shape);
}

# }}}
# control_env - an environment loaded whole from control's tree {{{
#
# The full load a run makes, kit and all, from the tree control was read
# from rather than the tree in front of the command, for a reader that must
# not read the working tree at all: pipeline-status, which a propagate in the
# same clone may be switching between branches (D112; D115, noted
# 2026-10-07).  The shape's scratch tree holds only what the topology reads,
# so the deployment root at the shape's commit is written out over it whole
# the first time one is asked for.
sub control_env {
	my ($self, $name) = @_;
	my $shape = $self->_shape_with_vault;
	return $self->load_env($name) if $shape == $self;

	unless ($shape->{__whole_tree}) {
		my $git    = $self->git;
		my $prefix = ($git->prefixed(''))[0] // '';
		my $commit = $self->shape_commit;
		require File::Temp;
		my $archive = File::Temp->new(SUFFIX => '.tar');
		run({dir => $git->root, output => 'reveal',
			onfailure => "Failed to read the deployment root at $commit"},
			'git', 'archive', '--format=tar', '-o', "$archive", $commit,
			($prefix eq '' ? () : $prefix));
		my $depth = ($prefix =~ tr{/}{});
		run({dir => $shape->path, output => 'reveal',
			onfailure => "Failed to write out the deployment root at $commit"},
			'tar', '-x', '-f', "$archive",
			($depth ? ('--strip-components', $depth) : ()));
		$shape->{__whole_tree} = 1;
	}
	return $shape->load_env($name);
}

# }}}
# _shape_with_vault - the shape's Top, with the repository's vault lent {{{
#
# A tree read out of git has no vault of its own, so the repository's vault
# is lent to it once, and an environment read from it reads its records where
# its own would be read.
sub _shape_with_vault {
	my ($self) = @_;
	my $shape = $self->_shape;
	unless ($shape == $self || $shape->{__vault_lent}) {
		my $vault = eval {$self->vault};
		if (Scalar::Util::blessed($vault) && $vault->isa('Service::Vault')) {
			local %ENV = %ENV;
			$shape->set_vault(vault => $vault, session_only => 1);
		}
		$shape->{__vault_lent} = 1;
	}
	return $shape;
}

# }}}
# source_control_remote - the remote the pipeline derives its url from {{{
sub source_control_remote {
	my ($self) = @_;
	return $self->_source_control->{remote};
}

# }}}
# source_control_uri - the url a pipeline task clones {{{
sub source_control_uri {
	my ($self) = @_;
	return $self->_source_control_identified->{uri};
}

# }}}
# source_control_repository - the owner/repo the GitHub API targets {{{
sub source_control_repository {
	my ($self) = @_;
	return $self->_source_control_identified->{repository};
}

# }}}
# source_control_identity - the host, owner and repo of the repository the pipeline lives in {{{
sub source_control_identity {
	my ($self) = @_;
	return $self->_source_control_identified->{identity};
}

# }}}
# _source_control_identified - the source control, refused only where the repository is unknown {{{
sub _source_control_identified {
	my ($self) = @_;
	my $sc = $self->_source_control_found;
	return $sc if $sc->{identity};
	bail({exitcode => CONFIG},
		"#C{pipeline.source_control.repository} is not set, and could not be ".
		"derived from this clone:\n\n%s\n\nName the repository the pipeline ".
		"lives in, as #C{owner/repo} or as its URL.",
		($sc->{refusal} // 'no remote names it') =~ s/%/%%/gr);
}

# }}}
# github_client - a GitHub client for the host the repository is on {{{
#
# Built for the identity's host, so a GitHub Enterprise repository is called
# at its own /api/v3 and its answers say whether it is GitHub at all (D119).
sub github_client {
	my ($self) = @_;
	require Service::Github;
	my $identity = $self->_source_control_identified->{identity};
	return Service::Github->new(
		org  => $identity->{owner},
		host => $identity->{host},
	);
}

# }}}
# source_control_resolved - every source-control value and its tier {{{
sub source_control_resolved {
	my ($self) = @_;

	my $sc = $self->_source_control_found;
	my %derived = map {($_ => 1)} qw/uri repository/;
	require Genesis::CI::ProviderCompiler;

	my %how = (matched => 'matched', pinned => 'pinned', only => 'derived');
	my @rows = ({
		key    => 'remote',
		value  => !defined $sc->{remote}
			? sprintf('(none): no remote points at %s', $sc->{repository} // 'a repository')
			: $sc->{remote_how} eq 'pinned'
			? "$sc->{remote} (genesis.remote in this clone's .git/config)"
			: $sc->{remote},
		source => defined $sc->{remote} ? $how{$sc->{remote_how}} : 'missing',
	});
	for my $key (qw/uri repository control_branch pr_prefix/) {
		my $value = $sc->{$key};
		# The uri the compiled pipeline clones from, where git derives none (a2).
		my $composed = $key eq 'uri' && !defined $value && defined $sc->{repository}
			? Genesis::CI::ProviderCompiler->git_uri({
				repository => $sc->{repository},
				auth       => $self->config->get('pipeline.source_control.auth'),
			}) : undef;
		push @rows, {
			key    => $key,
			value  => $value // $composed // '(none)',
			source => $self->config->is_set("pipeline.source_control.$key")
				? 'explicit'
				: defined $composed ? 'composed'
				: $derived{$key}
					? (defined $value ? 'derived' : 'unset')
					: 'default',
		};
	}

	return \@rows;
}

# }}}
# _pipeline_exodus_mount - the one exodus mount the pipeline shares {{{
#
# pipeline.exodus_mount, the pipeline's own key under D116, normalised to one
# leading and one trailing slash the way an environment's exodus_mount is.
# No environment is loaded to learn it, so a command standing on a
# deployment branch, which carries only its own environment's file, can
# address every pipeline record.  It is read whether or not the pipeline is
# enabled, because a disowned repository is exactly one whose key is off
# while the record still stands, and the refusal that exists to find that
# record has to be able to address it.
sub _pipeline_exodus_mount {
	my ($self) = @_;
	(my $mount = $self->config->get(
		'pipeline.exodus_mount', DEFAULT_PIPELINE_EXODUS_MOUNT
	)) =~ s#^/?(.*?)/?$#/$1/#;
	return $mount;
}

# }}}
# applied_record_path - the vault path of the pipeline's own facts {{{
#
# <exodus mount>_pipelines/<type>, which reads /secret/exodus/_pipelines/bosh
# under the nominal mount.  The leading underscore makes the address
# unreachable by any environment, because Env::_env_name_errors requires a
# name to start with a lowercase letter.
sub applied_record_path {
	my ($self) = @_;
	return sprintf(
		'%s_pipelines/%s', $self->_pipeline_exodus_mount, $self->type
	);
}

# }}}
# applied_record - read or write the control commit the pipeline was applied from {{{
#
# This is the owner of the pipeline's own facts, so pipeline-apply writes
# through here and never spells the address for itself.  Called with no
# arguments it reads the three flat fields, answers undef where the path is
# absent, and dies with what the vault said where the read failed.  Called with a field list it writes those fields and
# returns what it wrote.  The deploy rewrites its own exodus record every
# run, which is why these live at their own path rather than beside the
# deployments.
#
# The `at` field is an EXODUS_TIME_FORMAT value rather than an ISO one,
# and a write that names no time of its own is stamped with the current
# time in that format.
sub applied_record {
	my ($self, %fields) = @_;
	my $path = $self->applied_record_path;

	unless (%fields) {
		# An absent record and a vault that answered an error are different
		# things, and the run refuses differently on each, so the read tells
		# them apart and an error dies for the caller to name.  A repository
		# that names no secrets_provider.url reads safe's current target, and
		# where safe has none there is no vault at all, which is said as such.
		my $vault = $self->vault
			or die "no vault is available for this repository: it configures ".
			       "no secrets_provider.url, and safe has no current target to ".
			       "read instead\n";
		# The reader every record is read by.  Its error goes through whole,
		# so a caller can ask it why the read failed.
		my $data = $vault->read_flattened_secret($path);
		return undef unless defined $data;

		# What was read with fidelity and is still not an applied record is
		# neither a record nor an absence.  Answered as a record it matches
		# no commit a reader knows, and answered as absent the next apply
		# writes over it, so it is said here, by the method that owns it.
		my $found =
			ref($data) ne 'HASH' ? 'it holds a single value where the record is a set of fields'
			: !defined($data->{control_commit}) || !length($data->{control_commit}) ? sprintf(
				'it holds %s, and no control_commit',
				join(' and ', sort keys %$data) || 'no fields')
			: $data->{control_commit} !~ m/^[0-9a-f]{40}$/ ? sprintf(
				'its control_commit is "%s", which is not a commit sha',
				join(' ', split(/\s+/, $data->{control_commit})))
			: undef;
		bail({state => 'invalid'},
			"The record at #C{%s} is not a valid applied record: %s.  An applied ".
			"record names the control commit the pipeline was applied from.  ".
			"Look at it with #C{safe get %s}.  If it is not what pipeline-apply ".
			"wrote, remove it with #C{safe rm %s} and run #C{genesis pipeline-apply}, ".
			"which records the pipeline again.",
			$path, $found, $path, $path
		) if $found;

		return {
			map  {($_ => $data->{$_})}
			grep {defined $data->{$_}}
			qw/control_commit provider at/
		};
	}

	# A caller who hands us nothing but undefined values has nothing to
	# record, and Service::Vault::set would answer an empty argument list
	# with "no key was given", which blames the vault for a mistake this
	# call made.  We say what the fields are instead.
	bug(
		"Genesis::Top::applied_record was asked to write the applied record ".
		"without a value for any of #C{control_commit}, #C{provider}, or ".
		"#C{at}, so there is nothing to record."
	) unless grep {defined $fields{$_}} qw/control_commit provider at/;

	$fields{at} //= Time::Piece->new->strftime(EXODUS_TIME_FORMAT);

	my @written =
		map  {($_ => $fields{$_})}
		grep {defined $fields{$_}}
		qw/control_commit provider at/;

	$self->vault->authenticate->set($path, @written);
	return {@written};
}

# }}}
# pipeline_staleness - the environments whose pipeline no longer matches control {{{
#
# The one home of the comparison.  The propagate pre-flight, the deploy
# pre-flight, and pipeline-status all ask this rather than each
# computing its own, because three copies would drift three ways.
#
# Three inputs go in.  The applied commit comes from the applied record.
# The second is a path diff between that commit and control over the
# known set, which is .genesis/config and every file of each
# environment's hierarchy.  The third is each environment's compiled
# dependency set against the set its last deploy recorded reading, which
# is a fact where the compile's answer was a prediction.
#
# A repository the apply has never run against reports nothing, because
# there is no commit to be stale against; that case is the awaiting
# pipeline-apply outcome, which is a different read.
#
# A repository with no pipeline at all reports nothing too, and it has to
# answer before the applied record is addressed.  The deploy pre-flight
# asks this on every deploy, and composing the record's address in a
# repository with no pipeline reaches the refusal in
# _pipeline_exodus_mount, which would stop an ordinary deploy with a
# sentence about a pipeline the operator does not have.
sub pipeline_staleness {
	my ($self, $git, %opts) = @_;

	return [] unless $self->pipeline_enabled;

	my $applied = $self->applied_record;
	return [] unless $applied && $applied->{control_commit};

	# The roster, the environment files and the diff all come from control
	# through the one reader of the shape, at the one commit it read, because
	# a deploy asks this standing on a deployment branch, which carries one
	# environment's hierarchy, and a roster read from that tree was a list of
	# one.
	#
	# The nothing answer is for a control this clone cannot read a deployment
	# root out of at all, which is a question about control that the caller's
	# own control check has already asked.
	#
	# Lending the tree a vault sets the vault's own variables, so the read is
	# localised and this query leaves the process as it found it.
	local %ENV = %ENV;
	my $at = $self->_shape;
	return [] if $at == $self;
	my $topology = $at->pipeline_topology;

	my %changed = map {($_ => 1)} $git->diff_names(
		$applied->{control_commit}, $self->{__shape_commit}
	);

	# The environments' own records are read through the vault this
	# repository has, lent to the materialised tree, which carries none of
	# its own.  Both halves of the dependency comparison then address under
	# one vault, which is the whole point of reading them together.
	my $vault = eval {$self->vault};
	$at->set_vault(vault => $vault, session_only => 1)
		if Scalar::Util::blessed($vault) && $vault->isa('Service::Vault');

	my @changes;
	for my $name (sort keys %{$topology->{nodes}}) {
		my $env = Genesis::Env->bare($name, $at);

		# The names an environment's hierarchy could hold rather than the
		# ones a tree happens to carry, because a defining path that exists
		# only on control has to be compared rather than skipped.  It is
		# pure name derivation and reads no disk, which is what lets it
		# answer for an environment this clone is not standing on.  What it
		# gives up is explicitly inherited files, which need file contents
		# and so need a tree whichever way this is read.
		my @defining = $git->prefixed(
			'.genesis/config',
			map {s{^\./}{}r} $env->potential_environment_files
		);
		if (grep {$changed{$_}} @defining) {
			push @changes, {env => $name, reason => 'configuration-changed'};
			next;
		}

		# A command that acts stops on a record it cannot read, so the read
		# raises.  A report hands in `unread`, and is told which environment
		# could not be answered for, so one refused record costs it a row
		# and not the rows that could be read.
		my ($record, $recorded);
		my $read = sub {
			$record   = $env->pipeline_record or return 1;
			$recorded = $env->last_read_dependencies;
			return 1;
		};
		if (my $unread = $opts{unread}) {
			unless (eval {$read->()}) {
				$unread->($name, $@);
				next;
			}
		} else {
			$read->();
		}
		next unless $record;

		my $compiled  = join("\n", sort @{$record->{dependencies}});
		my $last_read = join("\n", sort @$recorded);
		push @changes, {env => $name, reason => 'dependencies-changed'}
			if $compiled ne $last_read;
	}

	return \@changes;
}

# }}}
# _topology_at - the pipeline's environments as one ref holds them {{{
sub _topology_at {
	my ($self, $git, $ref) = @_;

	my $prefix = ($git->prefixed(''))[0] // '';
	my %tree   = map {($_ => 1)} $git->ls_tree($ref, $prefix eq '' ? '.' : $prefix);

	my $config = $prefix.'.genesis/config';
	return () unless $tree{$config};

	# The dev kit's declaration too: an environment naming the dev kit with no
	# version is valid only beside one.
	my $dev_kit = $prefix.'dev/kit.yml';
	my @want = grep {
		$_ eq $config || $_ eq $dev_kit || m{^\Q$prefix\E[^/]+\.ya?ml$}
	} sort keys %tree;

	# One git process, each path with the deployment root's prefix taken off (D117).
	require File::Temp;
	my $scratch = File::Temp->newdir();
	my $root    = "$scratch";
	my $blobs   = $git->read_blobs($ref, @want);
	for my $path (sort keys %$blobs) {
		(my $relative = $path) =~ s{^\Q$prefix\E}{};
		mkfile_or_fail("$root/$relative", $blobs->{$path}{content});
	}

	# Sets GENESIS_ROOT; the caller localises the environment around it.
	my $at = Genesis::Top->new($root, materialised_tree => 1);
	$at->{__scratch_tree} = $scratch;
	if (my @problems = $at->_config_problems) {
		$at->{__config_problems} = \@problems;
		return (undef, $at);
	}
	return ($at->pipeline_topology, $at);
}

# }}}
# has_legacy_ci_yml - return true when a legacy pipeline ci.yml is present {{{
#
# Set at config-load time when a top-level `ci.yml` file exists AND its
# content is a pipeline config (has a top-level `pipeline:` key).  Used
# by command dispatch to gate the PIPELINE-group commands
# behind a migration message, while letting non-pipeline commands run
# in v2 mode against the same repo.
sub has_legacy_ci_yml {
	my ($self) = @_;
	# Ensure config validation has run so the flag is populated.
	# Genesis::Top->new() defers _validate_config until config() is
	# first accessed; without this touch, callers that only ever
	# call has_legacy_ci_yml (like the dispatch gate) would silently
	# see 0 and let pipeline commands slip past migration.
	$self->config if -f $self->path(".genesis/config");
	return $self->{__has_legacy_ci_yml} ? 1 : 0;
}

# }}}
# pipeline_env_names - return the sorted list of env names in this repo {{{
#
# Returns the names of all valid environments in this repo, sorted
# alphabetically.  Returns an empty list when CI is not configured.
# Delegates to envs() for the canonical name-and-validation logic.
sub pipeline_env_names {
	my $self = shift;
	return sort keys %{$self->pipeline_topology->{nodes}};
}

# }}}
# pipeline_topology - the pipeline's environments, edges and order {{{
#
# The single answer to "what environments are in this pipeline, and in
# what order".  Previously that question had two implementations that
# agreed only by coincidence: this method globbed *.yml, while
# Genesis::CI::Compiler::ASTBuilder::build_from_env_files walked the
# same directory building a DAG -- and the DAG one, though private, was
# called from four places in Genesis::Commands::Pipelines.  Anything
# reading pipeline membership now goes through here.
#
# Returns a hashref:
#
#   nodes      env name => its genesis.pipeline data
#   edges      [ {from => ..., to => ...}, ... ] from prior_env
#   children   env => [ envs downstream of it ]
#   parent_of  env => the env it follows
#   order      topological, roots first, siblings by name
#
# Empty in every field where the repository declares no pipeline, so
# callers can iterate unconditionally.
sub pipeline_topology {
	my ($self) = @_;

	# Control's shape rather than the tree in front of the command, through
	# the one reader.  A materialised tree is that shape already, and its
	# files cannot change, so it keeps the answer it built.
	my $shape = $self->_shape;
	return $shape->pipeline_topology unless $shape == $self;
	return $self->{__topology} if $self->{__topology};
	return $self->{__topology} = $self->_topology_here
		if $self->{__materialised_tree};
	return $self->_topology_here;
}

# }}}
# _topology_here - the topology the files of this tree declare {{{
sub _topology_here {
	my ($self) = @_;

	my %empty = (nodes => {}, edges => [], children => {}, parent_of => {}, order => []);
	return \%empty unless $self->pipeline_enabled;

	# The prior_env graph is checked here, on the shape's own tree, rather
	# than at configuration load: a deployment branch carries one
	# environment's hierarchy, so the tree in front of a deploy never holds
	# the predecessor it names.
	$self->_validate_prior_env_graph;

	require Genesis::CI::Compiler::ASTBuilder;
	my $builder = Genesis::CI::Compiler::ASTBuilder->new(
		top     => $self,
		env_dir => $self->path,
	);
	my ($nodes, $edges) = $builder->build_from_env_files($self->path);
	return \%empty unless $nodes && %$nodes;

	my (%children, %has_parent, %parent_of);
	for my $edge (@$edges) {
		push @{$children{$edge->{from}}}, $edge->{to};
		$has_parent{$edge->{to}} = 1;
		$parent_of{$edge->{to}}  = $edge->{from};
	}

	# Breadth-first from the roots.  Sorted at every step so siblings
	# come back in a stable order -- callers print this, and tests
	# compare it.
	my (@order, %visited);
	my @queue = sort grep {!$has_parent{$_}} keys %$nodes;
	while (@queue) {
		my $env = shift @queue;
		next if $visited{$env}++;
		push @order, $env;
		push @queue, sort @{$children{$env} || []};
	}

	return {
		nodes     => $nodes,
		edges     => $edges,
		children  => \%children,
		parent_of => \%parent_of,
		order     => \@order,
	};
}

# }}}
# fetch_pipeline_envs - the one refresh, control included {{{
#
#   my $result = $top->fetch_pipeline_envs($git);
#   my $result = $top->fetch_pipeline_envs($git, command => 'qa deploy',
#                                                action  => 'deploy',
#                                                outcome => 'Nothing was deployed.');
#
# Brings the remote into the remote-tracking refs for the control branch and
# for every deployment branch in the pipeline, in one round trip, so
# credentials are prompted once.  Control is named unconditionally, because a
# run that never compares control with the remote propagates whatever the
# clone happens to hold.
#
# The names are deployment branches rather than environment names, because
# the branch is what the remote has and an environment name is not a ref on
# it.  A refresh asking for the name fetched nothing for any environment
# whose branch carries a type, which is every environment in a typed
# repository.
#
# Returns fetch_branches' result, whose `created` list is what the caller
# reports the creation of a local ref from.  A failure is fatal here rather
# than survivable later, because every pipeline command but pipeline-status
# refreshes unconditionally, so an unreachable remote is the unsurvivable
# class and exits TEMPFAIL for the caller to retry.
sub fetch_pipeline_envs {
	my ($self, $git, %opts) = @_;
	return undef unless $self->pipeline_enabled;
	my $remote = $self->source_control_remote;

	my $action  = $opts{action}  // sprintf('run #C{genesis %s}', $opts{command} // 'propagate');
	my $outcome = $opts{outcome} // 'Nothing was written.';

	my @names = ($self->control_branch,
		map { $self->branch_for($_) } $self->pipeline_env_names);

	my (undef, $result) = $git->fetch_branches(\@names);
	return $result if $result->{ok};

	my $because = $result->{kind} eq 'network'
		? 'the network or the remote is unreachable'
		: $result->{kind} eq 'auth'
		? 'the remote rejected our credentials'
		: 'the remote failed the request';

	bail({exitcode => TEMPFAIL},
		"Refusing to %s.  Failed to reach #C{%s} to refresh the pipeline ".
		"branches, because %s, so nothing this command reads can be shown to ".
		"be current.\n\n%s\n\n".
		"Restore access to #C{%s} and run the command again.  %s",
		$action, $remote, $because,
		($result->{err} // 'no further detail') =~ s/\s+$//r,
		$remote, $outcome
	);
}

# }}}
# version - return the version of the cofiguration schema {{{
sub version {
	my ($self) = @_;
	return $self->config->get("version") if ($self->config->get("version")||'') =~ /^\d+$/;
	return 1;
}

# }}}
# genesis_version - return the genesis version that initialized the repo {{{
sub genesis_version {
   my ($self) = @_;
	 return $self->config->get("creator_version") if $self->config->get("creator_version");
   return $self->config->get("genesis_version") if $self->config->get("genesis_version");
   return $self->config->get("version") if $self->config->get("version") !~ /^\d+$/;
   return "Unknown";
}
# }}}
# local_kits_path - return the path to the local kit directory {{{
sub local_kits_path {
	my ($self) = @_;

	# Check user config first (highest precedence).  The schema default is
	# owned here, since a materialised tree applies none, and $GENESIS_ROOT
	# is this Top's root rather than whatever root the process names.
	my $root = $self->path();
	my $kits_path = $Genesis::RC->get('kits_path') // $self->config->get('kits_path')
		// '$GENESIS_ROOT/.genesis/kits';
	$kits_path =~ s/\$(?:\{GENESIS_ROOT\}|GENESIS_ROOT\b)/$root/g;
	return expand_path($kits_path, $root);
}

# }}}
# has_dev_kit - returns true if the repo has an embedded dev kit {{{
sub has_dev_kit {
	my ($self) = @_;
	return -d $self->path("dev");
}

# }}}

# Environment handling
# envs - return a list of the environments in the repo {{{
sub envs {
	my ($self) = @_;

	my $root_path = $self->path();
	my @envs;
	my @candidates =
		grep {! scalar(Genesis::Env::_env_name_errors($_))} # only pick envs with valid names
		map {s{^$root_path/}{}r}                            # strip the root path
		map {s{.yml$}{}r}                                   # strip the .yml extension
		glob($self->path("*.yml"));

	foreach my $env (@candidates) {
		# Use has_env to validate the environment (checks for genesis.env and kit info)
		next unless $self->has_env($env);
		push @envs, Genesis::Env->new(name => $env, top => $self);
	}
	return @envs;
}
# }}}
# load_env - return a Genesis::Env object for the specified environment in the repo {{{
sub load_env {
	my ($self, $name) = @_;
	$name =~ s/.yml$//;
	debug("loading environment #C{%s}", $name);

	# Check if environment exists and get validation errors if any
	my ($valid, @errors) = $self->has_env($name);
	if ($valid) {
		return Genesis::Env->load(top  => $self, name => $name);
	} elsif (in_callback() && $name eq $ENV{'GENESIS_ENVIRONMENT'}) {
		return Genesis::Env->from_envvars($self);
	} else {
		# If we have specific validation errors, use them; otherwise generic message
		if (@errors) {
			bail(join("\n\n", @errors));
		} else {
			bail(
				"Environment file #C{%s} does not exist%s",
				humanize_path($self->path($name.".yml")),
				-f $self->path(".genesis/config") ? '' : " - this does not appear to be a Genesis deployment directory!"
			);
		}
	}
}

# }}}
# has_env - returns true if the repo has an environment of the given name {{{
sub has_env {
	my ($self, $name) = @_;
	# Delegate to Genesis::Env for all validation logic
	# This ensures consistent validation behavior and DRY principle
	return Genesis::Env->is_valid_env_file($name, $self);
}

# }}}
# create_env - create a new environment of the given name in the repo {{{
sub create_env {
	my ($self, $name, $kit, %opts) = @_;
	debug("setting up new environment #C{%s}", $name);
	return Genesis::Env->create(
		%opts,
		top  => $self,
		name => $name,
		kit  => $kit,
	);
}

# }}}

# Kit handling
# local_kits - return the list of the kits available locally {{{
sub local_kits {
	my ($self) = @_;
	return Genesis::Kit::Compiled->local_kits(
		$self->kit_provider(),
		$self->local_kits_path()
	);
}

# }}}
# local_kit_version - return the Genesis::Kit object for the given name and version {{{
sub local_kit_version {
	my ($self, $name, $version) = @_;

	($name, $version) = ($1, $2)
		if (!defined($version) && defined($name) && $name =~ m{(.*)/(.*)});

	# local_kit_version('dev') or local_kit_version() with a dev kit present
	return Genesis::Kit::Dev->new($self->path("dev"))
		if ((!$name && !$version) || ($name && $name eq 'dev')) && $self->has_dev_kit;
	return undef if ($name and $name eq 'dev');

	#    local_kit_version() without a dev/ directory
	# or local_kit_version($name, $version)
	my $kits = $self->local_kits();

	# we either need a $name, or only one kit type
	# (i.e. we can autodetect $name for the caller)
	$name = (keys %$kits)[0] if (!$name && keys(%$kits) == 1);
	return undef unless $kits->{$name};

	$version = (reverse sort by_semver keys %{$kits->{$name}})[0]
		if (!defined($version) || $version eq 'latest');
	return $kits->{$name}{$version};
}

# }}}
# remote_kit_names - get available kit names from kit provider {{{
sub remote_kit_names {
	my $self = shift;
	$self->kit_provider->kit_names(@_);
}

# }}}
# remote_kit_versions - get versions available for a remote kit from the kit provider {{{
sub remote_kit_versions {
	my $self = shift;
	$self->kit_provider->kit_versions(@_);
}

# }}}
# remote_kit_version_info - return the metadata about the specified remote kit version {{{
sub remote_kit_version_info {
	my ($self, $name, $version) = @_;
	($name, $version) = ($1, $2)
		if (!defined($version) && defined($name) && $name =~ m{(.*)/(.*)});
	$version = $self->kit_provider->latest_version_of($name) unless $version && $version ne 'latest';
  $self->kit_provider->kit_versions($name, version => $version);
}

# }}}
# download_kit - install remote kit into the local repository {{{
sub download_kit {
	my ($self, $id, %opts) = @_;
	my ($name, $version) = ($1, $2) if $id =~ m/([^\/]+)(?:\/(.*))?/;
	$version = $self->kit_provider->latest_version_of($name) unless $version && $version ne 'latest';

	my $target;
	if ($opts{to}) {
		$target = $opts{to};
		bail(
			"#C{%s} is not a directory", $opts{to}
		) unless -d $opts{to};
		bail(
			"#C{%s} is not writable", $opts{to}
		) unless -w $opts{to};
	} elsif ($opts{'as-dev'}) {
		$target = workdir;
	} else {
		$target = $self->local_kits_path();
		mkdir_or_fail($target) unless -d $target;
	}

	$self->kit_provider->fetch_kit_version($name,$version,$target,$opts{force});
}

# }}}

# Private Methods

# _validate_config - validate the configuration of the repo {{{
my %stale_ci_yml_warned; # once a run, however many roots it opens
sub _validate_config {
	my ($self) = @_;
	return 1 if $self->{__materialised_tree};
	my $config_version = $self->config->get(version => 1);

	# Classify before comparing: `==` on a semver string warns.
	my $is_integer = ($config_version =~ /^\d+$/);
	my $is_semver  = ($config_version =~ /^\d+\.\d+\.\d+(-[A-Za-z0-9_-]\.?\d+)?$/);

	if (($is_integer && $config_version == 1) || $is_semver) {

		# The upgrade rewrites the file, and a preview writes nothing (T408).
		$self->_refuse_config_text(
			"This repository's configuration is version 1, and a preview writes ".
			"nothing, so it is not upgraded here.  Upgrade it with any command ".
			"that is not a preview, such as #C{genesis config}, then preview again."
		) if $Genesis::Commands::COMMAND && Genesis::Commands::previewing();

		my $upgrade_automatically = $Genesis::RC->get(automatic_config_upgrade => 'no');
		bail({exitcode => CONFIG},
			"Genesis deployment repo v1 configuration is not supported, and cannot ".
			"update automatically.  Run any Genesis command from a terminal to ".
			"upgrade it to version 2, or set #C{automatic_config_upgrade: yes} in ".
			"#C{~/.genesis/config} to upgrade it unattended."
		) unless in_controlling_terminal || $upgrade_automatically ne 'no';

		$self->_upgrade_config_to_v2($config_version, $upgrade_automatically);
		return $self->_validate_config; # now version 2, judged as one
	}

	# Recorded afresh by each judgement; a writer's is of a different result.
	delete $self->{__has_legacy_ci_yml};

	# Asked for off, the section's one key answers false from a layer that is
	# never saved, and nothing else in the section is read (D207).
	my $unread = $self->pipeline_disabled_by_request;
	$self->config->_update_source('env', 'pipeline.enabled', Genesis::Config::FALSE)
		if $unread;

	if ($is_integer && $config_version == 2){
		$self->{__config_version} = 2;
		$self->_refuse_v2_pipeline unless $self->{__config_repair} || $unread; # before the schema
		$self->_check_config($self->_schema_as_judged($self->_repo_config_schema_v2()));

		my $ci_yml = $self->path('ci.yml');
		$self->{__has_legacy_ci_yml} = 1
			if -f $ci_yml && _is_legacy_ci_file($ci_yml);

		# Default layer: never saved.
		$self->config->_update_source('default', 'pipeline', {
			enabled => Genesis::Config::FALSE,
		});

	} elsif ($is_integer && $config_version == 3){
		$self->{__config_version} = 3;
		# A repair refuses nothing, and is judged at its save.
		local $self->{__problems} = $self->{__config_repair} ? undef : [];
		$self->_check_config($self->_schema_as_judged($self->_repo_config_schema()));
		return 1 if $self->{__config_repair};

		# A check may die over a shape the schema already refused; that refusal stands.
		if (@{$self->{__problems}}) {
			eval {$self->_validate_pipeline_config};
		} else {
			$self->_validate_pipeline_config; # its own bails keep CONFIG
		}
		if (my @problems = @{$self->{__problems}}) {
			local $self->{__problems};
			$self->_refuse_config(@problems);
		}

		my $ci_yml = $self->path('ci.yml');
		if (-f $ci_yml && _is_legacy_ci_file($ci_yml)) {
			if ($self->config->get('pipeline.enabled')) {
				warning(
					"Legacy #C{%s} present alongside a v3 CI configuration; ".
					"the v3 config wins.  Remove #C{%s} to clear this warning.",
					(humanize_path($ci_yml)) x 2
				) unless $stale_ci_yml_warned{$ci_yml}++;
			} else {
				$self->{__has_legacy_ci_yml} = 1;
			}
		}

		# Delegate validation of registered sections to their owning modules
		for my $section (sort keys %_config_section_handlers) {
			next unless $self->config->has($section);
			next if $unread && $section eq 'pipeline';
			my $handler = $_config_section_handlers{$section};
			$handler->validate_config_section($self->config->get($section), $self)
				if $handler->can('validate_config_section');
		}
	} else {
		$self->_refuse_config_text(
			"Genesis deployment repo configuration version %s is not supported",
			$config_version
		);
	}
	return 1;
}

# }}}
# _check_config - validate the configuration, or only read it for repair {{{
sub _check_config {
	my ($self, $schema) = @_;
	return $self->config->problems($schema) if $self->{__config_repair};
	return $self->_refuse_config($self->config->problems($schema)) if $self->{__problems};
	return $self->config->validate($schema, $self->{__config_to_save});
}

# }}}
# _config_problems - what this tree's configuration fails, by its version's schema {{{
sub _config_problems {
	my ($self) = @_;
	my $version = $self->config->get(version => 1);
	return sprintf("#R{version}: %s is not a configuration version this Genesis ".
		"reads, which are 2 and 3", $version) unless $version =~ /^[23]$/;
	return $self->config->problems($version == 3
		? $self->_repo_config_schema : $self->_repo_config_schema_v2);
}

# }}}
# _validate_config_to_save - judge what a writer is about to save {{{
sub _validate_config_to_save {
	my ($self) = @_;
	delete $self->{__source_control}; # an answer about the loaded config
	local $self->{__config_repair} = 0;
	local $self->{__config_to_save} = sprintf(
		'the configuration this run would write (#C{%s} is left as it was)',
		humanize_path($self->path('.genesis/config'))
	);
	return $self->_validate_config;
}

# }}}
# _save_config - stamp, judge and write what a writer has changed {{{
sub _save_config {
	my ($self) = @_;
	# Which Genesis last wrote the file, for every writer alike.
	$self->config->set('updater_version', $Genesis::VERSION) if $self->config->exists();
	$self->_validate_config_to_save;
	$self->config->save;
	return;
}

# }}}
# _refuse_config - a load check's problems, refused against what is being judged {{{
sub _refuse_config {
	my ($self, @problems) = @_;
	return push @{$self->{__problems}}, @problems if $self->{__problems}; # one refusal (T411)
	bail({exitcode => CONFIG}, "Configuration validation failed for %s:%s",
		$self->{__config_to_save} // sprintf('#C{%s}', humanize_path($self->path('.genesis/config'))),
		join('', map {"\n[[".Genesis::Term::bullet('', inline => 1, indent => 0).">>$_"} @problems));
}

# }}}
# _refuse_config_text - a load check's refusal in its own words, saying a save wrote nothing {{{
sub _refuse_config_text {
	my ($self, $fmt, @args) = @_;
	return push @{$self->{__problems}}, sprintf($fmt, @args) if $self->{__problems};
	bail({exitcode => CONFIG}, $fmt.($self->{__config_to_save}
		? "\n\nNothing was written: #C{%s} is left as it was." : ''),
		@args, ($self->{__config_to_save} ? humanize_path($self->path('.genesis/config')) : ()));
}

# }}}
# _upgrade_config_to_v2 - upgrade the configuration to version 2 from previous unversioned configs {{{
sub _upgrade_config_to_v2 {
	my ($self, $config_version, $upgrade_automatically) = @_;

	# Check if we can upgrade to v2
	my $new_config = Genesis::Config->new();
	$new_config->set('deployment_type', $self->config->get('deployment_type' => $self->config->get('type')));
	$new_config->set('version', 2);
	if ($config_version =~ /^\d+\.\d+\.\d+(-[A-Za-z0-9_-]\.?\d+)?$/) {
		$new_config->set('creator_version', $config_version);
	} else {
		$new_config->set('creator_version',  # There are several possible keys for the creator version
				 $self->config->get('creator_version'
			=> $self->config->get('genesis_version'
			=> $self->config->get('genesis' => 'Unknown'
		))));
	}
	$new_config->set('updater_version', $Genesis::VERSION);
	$new_config->set('kit_provider', $self->config->get('kit_provider')) if $self->config->has('kit_provider');
	if ($self->config->has('secrets_provider')) {
		$new_config->set('secrets_provider', $self->config->get('secrets_provider'))
	} elsif ($self->config->has('vault')) {
		my %provider = (
			url       => $self->vault->url,
			insecure  => $self->vault->verify ? Genesis::Config::FALSE : Genesis::Config::TRUE,
			namespace => $self->vault->namespace,
			alias     => $self->vault->name
		);
		my $strongbox = $self->_strongbox_for_config($self->vault);
		$provider{strongbox} = $strongbox if defined($strongbox);
		$new_config->set('secrets_provider', \%provider);
	}

	if ($self->config->has('allow_oversized_secrets')) {
		$new_config->set('allow_oversized_secrets', $self->config->get('allow_oversized_secrets'));
	}

	# Judged before anything is shown, asked or saved (D28).
	if (my @problems = $new_config->problems($self->_repo_config_schema_v2)) {
		bail({exitcode => CONFIG},
			"Cannot upgrade Genesis deployment repo v1 configuration to v2.  ".
			"Manual intervention required:%s",
			join('', map {"\n[[".bullet('', inline => 1, indent => 0).">>$_"} @problems));
	}

	my $old_config = $self->config;
	$self->{__config} = $new_config;

	# Show and ask permission to upgrade
	if ($upgrade_automatically ne 'silent') {
		warning "Genesis deployment repo v1 configuration detected, preparing to upgrade to v2";
		$self->config->show_diff($old_config);
	}

		# Ask user permission to upgrade to v2

	my $upgrade = $upgrade_automatically ne 'no' || prompt_for_boolean(
		"Proceed [y|n]?", 1
	);

	if ($upgrade) {
		$self->config->replace($old_config);
		info(
			"Genesis deployment repo configuration upgraded to v2"
		) unless $upgrade_automatically eq 'silent';
	} else {
		bail "Genesis deployment repo configuration upgrade to v2 aborted";
	}
}

# }}}
# _repo_config_schema_v2 - v2 configuration validation schema {{{
sub _repo_config_schema_v2 {
	my ($self) = @_;
	return {
		# Declared because _validate_config injects a version 3 shaped
		# block here at default priority, so that downstream readers meet
		# one shape whichever version is on disk.  Nothing clears the
		# defaults between one validation and the next, so a validation
		# that met the injection undeclared would report it as a key
		# nobody wrote and refuse every write the repository can make.
		# Only the gate is declared, because the gate is the whole of
		# what is injected and the rest of the block means nothing here.
		pipeline => {
			type        => 'hash',
			description => 'The version 3 shaped gate the loader injects',
			schema => {
				enabled => {
					type        => 'boolean',
					description => 'Whether this repository has a pipeline'
				},
			},
		},
		deployment_type => {
			type           => 'string',
			required       => 1,
			description    => 'Type of deployment this repository manages'
		},
		version => {
			type           => '"2"',
			required       => 1,
			description    => 'Configuration schema version'
		},
		creator_version => {
			type           => 'semver||"(development)"||"Unknown"',
			required       => 1,
			description    => 'Genesis version that created this repository'
		},
		updater_version => {
			type           => 'semver||"(development)"',
			description    => 'Genesis version that last updated this repository'
		},
		minimum_version => {
			type           => 'semver',
			description    => 'Minimum Genesis version required for this repository'
		},
		manifest_store => {
			type           => 'enum',
			values         => ['repository','hybrid','exodus'],
			default        => 'exodus',
			description    => 'Where to store manifests'
		},
		kits_path => {
			type           => 'string',
			default        => '$GENESIS_ROOT/.genesis/kits',
			description    => 'Path to directory containing compiled kits (defaults to .genesis/kits under the deployment base directory)',
		},
		kit_provider => {
			type           => 'hash',
			description    => 'Configuration for kit provider',
			schema => {
				type         => {type => 'enum', values => ['github','genesis-community']},
				organization => {type => 'string'},
				label        => {type => 'string'},
				tls          => {type => 'enum', values => ['yes', 'no', 'skip', 'insecure']},
				domain       => {type => 'string'},
			}
		},
		secrets_provider => {
			type           => 'hash',
			description    => 'Configuration for secrets provider (Vault)',
			schema => {
				url          => {type => 'string', required => 1},
				insecure     => {type => 'boolean', default => Genesis::Config::FALSE},
				# No default: an absent key means no one stated it, which is
				# a third state and not a synonym for on.  Defaulting here
				# would re-create on read the ambiguity the writer avoids.
				strongbox    => {type => 'boolean'},
				namespace    => {type => 'string'},
				alias        => {type => 'string'}
			}
		},
		deployment_change_reason_required_size => {
			type           => 'number',
			default        => 0,
			description    => 'Minimum size of the deployment change reason in characters (0 to disable)',
		},
		user_provided_bosh_creds => {
			type           => 'enum',
			default        => 'ignore',
			values         => [qw/ignore allow require/],
			description    => 'How should BOSH_USER and BOSH_PASSWORD env vars be handled',
		},
		allow_oversized_secrets => {
			type           => 'boolean',
			description    => 'Allow secrets larger than recommended size'
		},
		confirm_release_overrides => {
			type           => 'enum',
			values         => [qw/always outdated never/],
			envvar         => 'GENESIS_CONFIRM_RELEASE_OVERRIDES',
			description    => 'Confirm release overrides'
		},
	};
}

# }}}
# _repo_config_schema - v3 configuration validation schema (superset of v2) {{{
sub _repo_config_schema {
	my ($self) = @_;
	return {
		%{$self->_repo_config_schema_v2()},
		version => {
			type           => '"3"',
			required       => 1,
			description    => 'Configuration schema version'
		},
		pipeline => $self->_pipeline_config_schema(),
		# What an rc build wrote, refused naming what replaced it (T404).
		ci => _retired_key("the pipeline is configured under #C{pipeline} in this file; ".
			"set its keys there, then remove this block with #C{genesis config --unset ci}"),
	};
}

# }}}
# _retired_key - a declared key refused as no longer read, naming what replaced it {{{
sub _retired_key {
	my ($replaced_by) = @_;
	return {type => 'any', retired => 1, description => 'Retired',
		check => sub {"is no longer read: $replaced_by."}};
}

# }}}
# _pipeline_config_schema - the pipeline section of the v3 schema {{{
sub _pipeline_config_schema {
	my ($self) = @_;

	return {
		type        => 'hash',
		description => 'Pipeline configuration',
		schema => {
			enabled => {
				type        => 'boolean',
				default     => Genesis::Config::FALSE,
				description => 'Whether this repository has a pipeline'
			},
			# Shaped by its own type; the empty default lets the type's default apply.
			provider => {
				type                  => 'custom_struct',
				discriminator         => 'type',
				default               => {},
				discriminator_default => 'manual',
				noun                  => 'CI provider',
				schema_method         => 'provider_options_schema',
				description           => 'The automation that owns the pipeline',
				modules               => $self->_provider_module_map(),
			},
			# The provider's label only; deliberately not checked as a ref component.
			name => {
				type        => 'string',
				check       => \&_pipeline_name_rule,
				description => "The pipeline's name in its provider (defaults to deployment_type)"
			},

			# Every pipeline record lives under it, the applied record included (D116).
			exodus_mount => {
				type        => 'string',
				default     => DEFAULT_PIPELINE_EXODUS_MOUNT,
				description => "The vault mount the pipeline's records live under"
			},

			# A BOSH flag, so no capability gates it; repository-wide, so the
			# earlier environments rehearse the later ones.
			recreate_on_deploy => {
				type        => 'enum',
				values      => [qw/never redeploy-only always/],
				default     => 'never',
				description => 'Which runs pass --recreate to the BOSH deploy'
			},

			# Reaches the deploy as CI_NO_REDACT (contract f9).
			unredacted => {
				type        => 'boolean',
				default     => Genesis::Config::FALSE,
				description => "Whether a pipeline's deploys print their manifest diffs unredacted"
			},

			source_control => {
				type        => 'hash',
				required    => \&_automated_provider_configured, # its auth and identity are (T385)
				description => 'What the pipeline needs to know about the repository',
				schema => {
					# Derived from git, with an explicit override.
					uri        => {type => 'string', description => "The URL CI clones from, where it cannot be composed from the repository"},
					repository => {type => 'string', check => \&_repository_rule, description => "The repository the pipeline lives in, as owner/repo or its URL"},

					# Defaulted, and read through one accessor apiece.
					control_branch      => {type => 'string',  default => DEFAULT_CONTROL_BRANCH, check => \&_control_branch_rule, description => "The control branch's name"},
					pr_prefix           => {type => 'string',  default => 'pr/', check => \&_pr_prefix_rule, description => 'The pull request branch prefix'},
					control_requires_pr => {type => 'boolean', default => Genesis::Config::FALSE, description => 'Whether control accepts direct pushes'},

					# CI only, and required wherever a pipeline task has to
					# clone and commit on its own.
					auth => {
						%{_credential_schema(source_control => 'The clone credential, as a type and its vault paths')},
						required => \&_automated_provider_configured,
					},
					# The token propagate opens pull requests with, where the
					# clone's own credential is not one (contract f8).
					api_token => {type => 'string', description => 'Vault reference, as <path>:<key> or ((path.key)), to the GitHub token propagate opens pull requests with, and pipeline-apply, propagate and pipeline-status act with by hand, ahead of GITHUB_AUTH_TOKEN'},
					# Optional; pipeline_identity answers what is left unsaid (D172).
					identity => {
						type        => 'hash',
						description => 'The name and email a pipeline task commits under',
						schema => {
							name  => {type => 'string', description => 'Committer name (Concourse Bot where unset)'},
							email => {type => 'string', description => 'Committer email (concourse@pipeline where unset)'},
						}
					},
				}
			},

			# The registry every image the compiler names is pulled through (D137).
			registry => {
				type        => 'hash',
				description => 'The image registry the pipeline pulls through',
				schema => {
					uri  => {type => 'string', required => 1, description => 'The prefix every image the compiler names by default is pulled through'},
					auth => _credential_schema(registry => 'The credential the registry is pulled with, as a type and its vault paths'),
				},
			},

			# Shaped by its backend; s3 is the one the shuttle resource has (D23).
			shuttle => {
				type          => 'custom_struct',
				discriminator => 'backend',
				noun          => 'shuttle backend',
				schema_method => 'options_schema',
				required      => \&_automated_provider_configured,
				description   => "The object store behind every deployment's queue and event",
				modules => {
					s3  => {class => 'Genesis::CI::Shuttle::S3',  module => 'Genesis/CI/Shuttle/S3.pm'},
				},
			},

			# How a pipeline task logs in to the vault it writes exodus
			# through.  Where that vault is comes from secrets_provider (D169).
			vault => {
				type        => 'hash',
				required    => \&_automated_provider_configured,
				description => 'How a pipeline task logs in to the vault it writes exodus through',
				schema => {
					# The one thing the block says (D173).
					auth      => {
						%{_credential_schema(vault => 'The task credential, as a type and its vault paths')},
						required => \&_automated_provider_configured,
					},
				}
			},

			# The locker behind the two mandatory deploy locks.
			locker => {
				type        => 'hash',
				required    => \&_automated_provider_configured,
				description => 'The locker behind the two mandatory deploy locks',
				schema => {
					url                  => {type => 'string',  required => 1, description => 'Locker URL'},
					username             => {type => 'string',  description => 'Locker username'},
					password             => {type => 'string',  description => 'Locker password, written into the pipeline as given; name a secret as ((path.key))'},
					ca_cert              => {type => 'string',  description => 'CA certificate for the locker'},
					# v2's default, until the locker has a certificate for a name a pipeline reaches it by (D183).
					skip_ssl_validation  => {type => 'boolean', default => Genesis::Config::TRUE, description => 'Skip TLS verification of the locker; true unless set false'},
				}
			},

			# The pipeline's redeploy jobs, repository-wide (D136).
			redeploy => {
				type        => 'hash',
				description => 'Whether the pipeline has redeploy jobs, and where they sit',
				schema => {
					enabled => {type => 'boolean', default => Genesis::Config::TRUE,
						description => 'Emit each environment\'s redeploy job, queue and event'},
					style   => {type => 'enum', values => [qw/inline grouped/], default => 'inline',
						description => 'Beside each deploy, or all in one redeploys group'},
				}
			},

			# Optional, and the repository's alone; no environment overrides it.
			notifications => {
				type        => 'hash',
				description => 'How the pipeline notifies, and where',
				schema => {
					style => {type => 'enum', values => [qw/inline parallel grouped/], default => 'inline',
						description => 'Whether a manual deploy waits on its notify job, or the notify jobs sit apart'},
					slack => {
						type        => 'hash',
						description => 'Where the pipeline posts to Slack',
						schema      => {
							webhook             => {type => 'string', required => 1, description => 'Vault reference, as <path>:<key> or ((path.key)), to the webhook URL'},
							channel             => {type => 'string', description => 'The channel posted to, for a legacy webhook'},
							username            => {type => 'string', description => 'The name posted as, for a legacy webhook'},
							icon                => {type => 'string', description => 'The icon URL posted with, for a legacy webhook'},
							mentions_on_failure => {type => 'any', description => 'Handles prefixed to a failure'},
						}
					},
					email => {type => 'any', description => 'Email entries'},
				}
			},
		}
	};
}

# }}}
# _current_config_schema - the schema for the version the configuration says {{{
sub _current_config_schema {
	my ($self) = @_;
	my $version = $self->config->get(version => 1);
	return ($version =~ /^\d+$/ && $version >= 3)
		? $self->_repo_config_schema
		: $self->_repo_config_schema_v2;
}

# }}}
# _refuse_v2_pipeline - a pipeline section is version 3 work {{{
sub _refuse_v2_pipeline {
	my ($self) = @_;
	return 1 unless ($self->{__config_version} // 0) == 2;
	$self->_refuse_config_text(
		"A pipeline section belongs to a version 3 repository configuration, ".
		"and this repository is still version 2.  Migrate ".
		"#C{.genesis/config} to version 3 with #C{genesis config --set version 3}; ".
		"the pipeline keys can be set in the same run."
	) if $self->config->is_set('pipeline');
	return 1;
}

# }}}
# _provider_module_map - every provider type, and the class that owns it {{{
#
# One read of the registry, where the enum and the lookup used to be
# two.  Every registered type has a CLI class, so the map is total and
# nothing downstream asks whether a provider has a class.
sub _provider_module_map {
	my ($self) = @_;

	require Genesis::CI::ProviderRegistry;
	my %map;
	for my $type (Genesis::CI::ProviderRegistry->known_providers) {
		my $info = Genesis::CI::ProviderRegistry->provider_info($type);
		$map{$type} = {class => $info->{cli_class}, module => $info->{cli_file}};
	}
	return \%map;
}

# }}}
# _provider_env_options_schema - what the configured provider lets an environment set {{{
sub _provider_env_options_schema {
	my ($self) = @_;
	require Genesis::CI::ProviderRegistry;
	my $type  = $self->config->get('pipeline.provider.type', 'manual') // 'manual';
	my $class = Genesis::CI::ProviderRegistry->provider_class($type) or return {};
	return $class->provider_env_options_schema;
}

# }}}
# _pipeline_env_keys_schema - the genesis.pipeline block of an env file {{{
sub _pipeline_env_keys_schema {
	my ($self) = @_;
	return {
		type        => 'hash',
		description => "The environment's pipeline settings",
		schema => {
			prior_env  => {type => 'string',  description => 'The topology edge, the environment this one follows'},
			require_pr => {type => 'boolean', description => 'Propagate through a pull request rather than directly'},
			manual     => {type => 'boolean', description => "The deploy job waits for a human trigger, which it does unless this is false"},

			# What the configured provider lets an environment set (D139).
			provider => {
				type        => 'hash',
				description => "The environment's settings for the configured provider",
				schema      => $self->_provider_env_options_schema,
			},

			# A bare string is normalised to a one-element list before validation.
			redeploy_cron => {
				type        => 'array',
				subtype     => 'string',
				envsplit    => ',',
				description => 'Crontab expressions, in UTC, that trigger the redeploy job'
			},

			# An entry's shape is checked beside the declaration.
			track_dependencies => {
				type        => 'array',
				subtype     => 'string',
				envsplit    => ',',
				description => 'Deployments whose exodus records this one reads'
			},

			# This key was once called genesis.pipeline.required_files, and
			# its path semantics are unchanged.
			track_additional_files => {
				type        => 'array',
				subtype     => 'string',
				envsplit    => ',',
				description => 'Extra deployment-root-relative paths for the propagation set'
			},

			# A boolean or a list of config types, checked beside the declaration.
			track_bosh_configs => {
				type        => 'any',
				description => "The director's BOSH config types a Classic environment watches, notifying on a change"
			},
			# No notifications: they are the pipeline's, never an environment's (D152).
		}
	};
}

# }}}
# The components each credential type needs, each read from `path` under its own name by default.
my %CREDENTIAL_COMPONENTS = (
	vault          => {approle => [qw/role_id secret_id/], token => [qw/token/]},
	source_control => {ssh => [qw/private_key/], https => [qw/username password/]},
	registry       => {basic => [qw/username password/]},
);

# _credential_schema - a credential block: a type, a path, and its components {{{
sub _credential_schema {
	my ($block, $description) = @_;
	my $types = $CREDENTIAL_COMPONENTS{$block};
	my %components = map {($_ => 1)} map {@$_} values %$types;
	return {
		type        => 'hash',
		description => $description,
		check       => sub {_credential_rule($block, @_)},
		schema      => {
			type => {type => 'enum', values => [sort keys %$types], required => 1, description => 'The kind of credential'},
			path => {type => 'string', description => 'The vault secret holding every component under its own name'},
			(map {($_ => {type => 'string', description => "The <path>:<key> or ((path.key)) holding $_, in place of path's"})}
				sort keys %components),
		},
	};
}

# }}}
# _credential_rule - every component the type needs is reachable, and no other {{{
sub _credential_rule {
	my ($block, $auth) = @_;
	return undef unless ref($auth) eq 'HASH';
	my $needs = $CREDENTIAL_COMPONENTS{$block}{$auth->{type} // ''} or return undef;
	my %takes = map {($_ => 1)} @$needs, qw/type path vault/;
	if (my @stray = grep {!$takes{$_}} sort keys %$auth) {
		return sprintf("%s is not a component of the %s credential, which takes %s",
			join(', ', @stray), $auth->{type}, join(', ', @$needs));
	}
	my @missing = grep {!defined $auth->{path} && !defined $auth->{$_}} @$needs;
	return sprintf("the %s credential needs %s: name the secret holding %s with ".
		"#C{path}, or give each as <path>:<key>", $auth->{type}, join(', ', @missing),
		@missing > 1 ? 'them' : 'it') if @missing;
	return undef;
}

# }}}
# credential_components - a credential block's components, as the references the compiler emits {{{
sub credential_components {
	my ($block, $auth) = @_;
	return {} unless ref($auth) eq 'HASH';
	my $needs = $CREDENTIAL_COMPONENTS{$block}{$auth->{type} // ''}
		or return {map {($_ => $auth->{$_})} grep {$_ ne 'type'} keys %$auth};
	return {map {
		($_ => {secret_ref => $auth->{$_} // "$auth->{path}:$_"})
	} @$needs};
}

# }}}
# _automated_provider_configured - true when the pipeline is not manual {{{
#
# The predicate the required flag of source_control.auth, identity,
# shuttle, vault, and locker reads.  An absent provider type is manual,
# so an absent block is only required once somebody names an automation
# that has to do the work unattended.
sub _automated_provider_configured {
	my ($siblings, $config) = @_;
	return 0 unless $config && $config->get('pipeline.enabled');
	my $type = $config->get('pipeline.provider.type', 'manual') // 'manual';
	return $type eq 'manual' ? 0 : 1;
}

# }}}
# _source_control - the resolved source-control values, refused where the clone cannot give them {{{
sub _source_control {
	my ($self) = @_;
	my $sc = $self->_source_control_found;
	bail({exitcode => CONFIG}, $sc->{refusal} =~ s/%/%%/gr) if $sc->{refusal};
	return $sc;
}

# }}}
# source_control_problem - why this clone cannot give the pipeline's remote, or undef {{{
sub source_control_problem {
	my ($self) = @_;
	return $self->_source_control_found->{refusal};
}

# }}}
# _source_control_found - the source-control values, and what the clone could not give {{{
sub _source_control_found {
	my ($self) = @_;
	return $self->{__source_control} if $self->{__source_control};

	require Service::Git;
	my $config  = $self->config;
	my $written = $config->get('pipeline.source_control.repository');

	# pr_prefix off this file, not control's (D112): see the POD.
	my %sc = (
		control_branch => $self->control_branch,
		pr_prefix      => $config->get('pipeline.source_control.pr_prefix', DEFAULT_PR_PREFIX),
		uri            => $config->get('pipeline.source_control.uri'),
		identity       => defined $written ? repository_identity($written) : undef,
	);
	my $found = sub {
		$sc{repository} = join('/', @{$sc{identity}}{qw/owner repo/}) if $sc{identity};
		return $self->{__source_control} = \%sc;
	};

	# Before the handle is built, whose constructor refuses the path instead.
	unless (Service::Git->is_inside_work_tree($self->path)) {
		$sc{refusal} = sprintf(
			"#C{pipeline} is enabled, but #C{%s} is not a git checkout.\n".
			"A pipeline is a set of branches, so the deployment repository has ".
			"to be under git before one can be configured.",
			$self->path);
		return $found->();
	}

	my $git      = $self->git;
	my $resolved = $self->_resolve_remote($sc{control_branch});
	if ($resolved->{refusal}) {
		$sc{refusal} = $resolved->{refusal};
		return $found->();
	}
	@sc{qw/remote remote_how/} = @{$resolved}{qw/remote how/};
	$git->pipeline_remote($sc{remote});

	# The url is asked of git only where the repository must come from it.
	unless (defined $written) {
		$sc{uri} //= $git->remote_url($sc{remote});
		$sc{identity} = $resolved->{identity} // repository_identity($sc{uri});
		$sc{refusal} = sprintf(
			"#C{pipeline.source_control.repository} could not be derived from ".
			"#C{%s}, which carries no #C{owner/repo} pair.\nName the repository ".
			"the pipeline lives in, as #C{owner/repo} or as its URL.",
			$sc{uri} // '<no remote url>'
		) unless $sc{identity};
	}
	return $found->();
}

# }}}
# _repository_rule - pipeline.source_control.repository names a repository {{{
sub _repository_rule {
	my ($written) = @_;
	return undef if repository_identity($written);
	return "is #C{$written}, which names no repository.  Write it as ".
		"#C{owner/repo}, or as the repository's https or ssh URL.";
}

# }}}
# _control_branch_rule - pipeline.source_control.control_branch is not empty {{{
sub _control_branch_rule {
	my ($branch) = @_;
	return undef if length $branch;
	return "must not be empty.  The control branch is the branch every ".
		"pipeline command reads the repository from, so there is nothing to ".
		"name without it.";
}

# }}}
# _pr_prefix_rule - pipeline.source_control.pr_prefix is not empty {{{
sub _pr_prefix_rule {
	my ($prefix) = @_;
	return undef if length $prefix;
	return "must not be empty.  An empty prefix gives the pull request branch ".
		"the deployment branch's own name, so the two could not be told apart.";
}

# }}}
# _pipeline_name_rule - the provider's pipeline needs a name {{{
sub _pipeline_name_rule {
	my ($name) = @_;
	return undef if length $name;
	return "must not be empty.  Leave it out to name the pipeline after the ".
		"#C{deployment_type}.";
}

# }}}
# repository_identity - host, owner and repo, however the repository is written {{{
#
# A repository is one identity whether it is written owner/repo, as an https
# URL, or in either ssh form (D118), so a clone's remotes can be matched to it
# under any protocol.  owner/repo alone means github.com.
#
# Any host parses the same way, because a GitHub-compatible host need not
# carry "github" in its name, and whether it speaks GitHub's API is asked of
# the API rather than read from the name.  A path or a file:// URL carries no
# host and so names no repository.
sub repository_identity {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my ($host, $owner, $repo);
	if ($text =~ m{^([A-Za-z0-9][\w.-]*)/([\w.-]+?)(?:\.git)?/?$}) {
		($host, $owner, $repo) = ('github.com', $1, $2);
	} elsif ($text =~ m{^https?://(?:[^@/]+\@)?([^/:]+)(?::\d+)?/([^/]+)/([^/]+?)(?:\.git)?/?$}i) {
		($host, $owner, $repo) = ($1, $2, $3);
	} elsif ($text =~ m{^(?:ssh://)?[^@/]+\@([^:/]+)(?::\d+)?[:/]([^/]+)/([^/]+?)(?:\.git)?/?$}i) {
		($host, $owner, $repo) = ($1, $2, $3);
	}
	return undef unless defined $host;
	return {host => lc($host), owner => $owner, repo => $repo};
}

# }}}
# _identity_key - one string two spellings of a repository share {{{
#
# Owner and repo compare without regard to case, as GitHub's do, so the key
# folds them; the identity keeps its spelling for the API and for messages.
sub _identity_key {
	my ($identity) = @_;
	return undef unless $identity;
	return lc(join('/', @{$identity}{qw/host owner repo/}));
}

# }}}
# _ref_component_errors - why a value is not a git ref component {{{
#
# The pattern admits three shapes git then rejects, so they are refused
# beside it: a trailing dot, a .lock suffix, and any '..' sequence.
sub _ref_component_errors {
	my ($value) = @_;
	return 'it must not be empty'                unless defined $value && length $value;
	return 'it must match ^[A-Za-z0-9][A-Za-z0-9._-]*$'
		unless $value =~ m{^[A-Za-z0-9][A-Za-z0-9._-]*$};
	return 'it must not end in a dot'            if $value =~ m{\.$};
	return 'it must not contain ".."'            if $value =~ m{\.\.};
	return 'it must not end in ".lock"'          if $value =~ m{\.lock$};
	return undef;
}

# }}}
# _validate_repository_vault - a repository with a pipeline names its vault (D174) {{{
sub _validate_repository_vault {
	my ($self) = @_;

	my $url = $self->config->get('secrets_provider.url');
	return 1 if defined $url && length $url;

	$self->_refuse_config(
		"#R{secrets_provider}: a repository with a pipeline has to name its ".
		"vault, and this one names none, so each command reads whichever ".
		"vault #C{safe} targets on the machine it runs on.  Record the vault ".
		"with #C{genesis secrets-provider <target>}."
	);
	return 1;
}

# }}}
# _validate_slug_components - both halves of the deployment slug {{{
sub _validate_slug_components {
	my ($self) = @_;

	my $type = $self->config->get('deployment_type');
	if (my $why = _ref_component_errors($type)) {
		$self->_refuse_config_text(
			"The deployment type #R{%s} in #C{.genesis/config} is not a git ".
			"ref component: %s.\nIt names the branch #C{<env>/%s} for every ".
			"environment of this repository.",
			$type // '<unset>', $why, $type // ''
		);
	}

	return 1; # the environment half is held by the environment naming rules
}

# }}}
# _validate_one_exodus_mount - every environment resolves the pipeline's mount {{{
sub _validate_one_exodus_mount {
	my ($self) = @_;

	my $want = $self->_pipeline_exodus_mount;
	my %off;
	for my $env_name ($self->_env_file_names) {
		my $genesis = $self->_merged_env_params($env_name)->{genesis};
		next unless ref($genesis) eq 'HASH' && exists $genesis->{pipeline};

		# Resolved as the run time does: the secrets mount, normalised, with
		# exodus/ under it; an empty value is a mount, taken as written.
		my $mount = $genesis->{exodus_mount};
		unless (defined $mount) {
			(my $secrets = $genesis->{secrets_mount} // '/secret/')
				=~ s{^/?(.*?)/?$}{/$1/};
			$mount = $secrets.'exodus/';
		}
		$mount =~ s{^/?(.*?)/?$}{/$1/};
		$off{$env_name} = $mount unless $mount eq $want;
	}
	return 1 unless %off;

	$self->_refuse_config_text(
		"Every environment of a pipeline must resolve #C{genesis.exodus_mount} ".
		"to the pipeline's own mount, because its records live beside the ".
		"pipeline's.\n%s, but #C{pipeline.exodus_mount} is #C{%s}.\n".
		"Set #C{pipeline.exodus_mount} in #C{.genesis/config} to the mount the ".
		"environments use, or set their #C{genesis.exodus_mount} to it.",
		join('; ', map {sprintf("%s resolves #R{%s}", $_, $off{$_})} sort keys %off),
		$want
	);
}

# }}}
# _validate_pipeline_config - the checks a declarative schema cannot state {{{
# The order, and why, is in the POD.
sub _validate_pipeline_config {
	my ($self) = @_;

	return 1 unless $self->config->get('pipeline.enabled');

	$self->_validate_repository_vault;
	$self->_validate_slug_components;
	$self->_validate_shape_values;      # before anything reads the shape
	$self->_validate_capability_gates;
	$self->_validate_redeploy_schedules;
	$self->_validate_manifest_store;
	$self->_validate_one_exodus_mount;  # after the store it lives in
	$self->_validate_override_files;

	# Every environment's genesis.pipeline block, read merged.
	for my $env_name ($self->_env_file_names) {
		my $params  = $self->_merged_env_params($env_name);
		my $genesis = $params->{genesis};
		next unless ref($genesis) eq 'HASH';
		next unless exists $genesis->{pipeline};
		$self->_validate_env_pipeline_block($env_name, $genesis->{pipeline});
	}

	return 1;
}

# }}}
# _validate_shape_values - the keys that shape the pipeline resolve from the files {{{
#
# The shape is read through a merge of each environment's own files with
# vault unreachable (D117), so a shape key whose value still contains (( is
# a credhub variable, a vault value directly or by reference, or a reference
# that resolves nowhere in those files.  Each is refused on the environment
# that inherits it, naming the nearest file that sets the key, which is found
# by reading the hierarchy's files one at a time and only on the way to a
# refusal.
my @SHAPE_KEYS = (
	'genesis.bosh_env',
	map {"genesis.pipeline.$_"} qw/
		prior_env require_pr manual redeploy_cron notifications
		track_dependencies track_additional_files track_bosh_configs
	/
);
sub _validate_shape_values {
	my ($self) = @_;

	my $unresolved;
	$unresolved = sub {
		my ($value) = @_;
		return grep {defined} map {$unresolved->($_)} values %$value if ref($value) eq 'HASH';
		return grep {defined} map {$unresolved->($_)} @$value         if ref($value) eq 'ARRAY';
		return (defined($value) && !ref($value) && $value =~ /\(\(/) ? ($value) : ();
	};

	my @errors;
	for my $env_name ($self->_env_file_names) {
		my $params = $self->_merged_env_params($env_name);
		for my $key (@SHAPE_KEYS) {
			my ($held) = $unresolved->(scalar struct_lookup($params, $key)) or next;

			my $from = $self->_file_setting($env_name, $key);

			push @errors, sprintf(
				"#R{%s} in #C{%s} is #C{%s}, set in #C{%s}: a key that shapes the ".
				"pipeline must resolve from the environment's own files, and this ".
				"one still holds a credhub variable, a vault value, or a reference ".
				"those files do not resolve (a value only Genesis or the kit supplies ".
				"is not among them)",
				$key, $env_name, $held, $from // "$env_name.yml"
			);
		}
	}

	$self->_refuse_config(@errors) if @errors;

	return 1;
}

# }}}
# _validate_override_files - every override the provider would merge is a YAML map {{{
sub _validate_override_files {
	my ($self) = @_;

	# The file being judged, not control's shape: the load reads nothing of control.
	my $type = $self->config->get('pipeline.provider.type', 'manual') // 'manual';
	my $dir  = $self->path('.genesis');
	opendir(my $dh, $dir) or return 1;
	my @files = sort grep {/^pipeline-overrides-\Q$type\E(-.+)?\.yml$/ && -f "$dir/$_"} readdir($dh);
	closedir $dh;

	my @errors;
	for my $file (@files) {
		my ($data, $rc, $err) = load_yaml_file("$dir/$file");
		# spruce prefixes a parse error with the not-a-map words; only the type
		# assertion means the document parsed and is something else.
		($err) = (($err // '') =~ /not a hash\/map:\s*(.*)/) or ($err) = split /\n/, $err // '';
		push @errors, ($rc && $err !~ /type assertion/)
			? sprintf("#C{.genesis/%s} is not valid YAML: %s", $file, $err)
			: sprintf("#C{.genesis/%s} must be a map, merged over the emitted pipeline", $file)
			if $rc || ref($data) ne 'HASH';
	}

	$self->_refuse_config(@errors) if @errors;

	return 1;
}

# }}}
# _file_setting - the nearest file in an environment's hierarchy that sets a key {{{
sub _file_setting {
	my ($self, $env_name, $key) = @_;
	my $env = Genesis::Env->bare($env_name, $self);
	my ($from) = grep {
		defined scalar struct_lookup(scalar(load_yaml_file($env->path($_))) // {}, $key)
	} reverse grep {-f $env->path($_)} $env->actual_environment_files;
	return defined $from ? $from =~ s{^\./}{}r : undef;
}

# }}}
# _validate_prior_env_graph - every predecessor is an environment, and no chain loops {{{
sub _validate_prior_env_graph {
	my ($self) = @_;

	my @names = $self->_env_file_names;
	my %is_env = map {($_ => 1)} @names;
	my %prior;
	for my $name (@names) {
		my $pipeline = ($self->_merged_env_params($name)->{genesis} // {})->{pipeline};
		next unless ref($pipeline) eq 'HASH';
		my $up = $pipeline->{prior_env};
		$prior{$name} = $up if defined($up) && length($up);
	}

	my @errors;
	for my $name (sort keys %prior) {
		push @errors, sprintf(
			"#R{genesis.pipeline.prior_env} in #C{%s} names #C{%s}, which is no ".
			"environment of this pipeline", $name, $prior{$name}
		) unless $is_env{$prior{$name}};
	}

	# A chain back on itself is a cycle, named once from its first member.
	my %reported;
	for my $start (sort keys %prior) {
		my (@chain, %on_chain);
		my $at = $start;
		while (defined $at && $is_env{$at} && !$on_chain{$at}) {
			$on_chain{$at} = 1;
			push @chain, $at;
			$at = $prior{$at};
		}
		next unless defined $at && $on_chain{$at};
		my @cycle = @chain[(grep {$chain[$_] eq $at} 0..$#chain)[0] .. $#chain];
		my ($first) = sort @cycle;
		next if $reported{$first}++;
		push @errors, sprintf(
			"#R{genesis.pipeline.prior_env} forms a cycle: %s; a pipeline orders its ".
			"environments from the ones that follow nothing, so these would never be reached",
			join(', ', map {sprintf('#C{%s} follows #C{%s}', $_, $prior{$_})} sort @cycle)
		);
	}

	$self->_refuse_config(@errors) if @errors;

	return 1;
}

# }}}
# _validate_capability_gates - refuse a key whose capability is false {{{
sub _validate_capability_gates {
	my ($self) = @_;

	# The type in the file being validated, not control's.
	require Genesis::CI::Provider;
	require Genesis::CI::ProviderRegistry;
	my $type  = $self->config->get('pipeline.provider.type', 'manual') // 'manual';
	my $class = Genesis::CI::ProviderRegistry->provider_class($type);
	my $caps  = Genesis::CI::Provider->declared_capabilities($class);
	my $gates = Genesis::CI::Provider->capability_gates;

	# Sorted by where the key lives, so the environment files are walked once.
	my (%env_gates, %repo_gates);
	for my $capability (sort keys %$gates) {
		next if $caps->{$capability};
		my $key = $gates->{$capability};
		if ($key =~ s/^genesis\.pipeline\.//) {
			$env_gates{$key} = $capability;
		} else {
			$repo_gates{$key} = $capability;
		}
	}
	return 1 unless %env_gates || %repo_gates;

	# What the operator wrote, not a filled default: is_set, not has.
	my @errors;
	for my $key (sort keys %repo_gates) {
		next unless $self->config->is_set($key);
		push @errors, sprintf(
			"#R{%s}: the #C{%s} provider does not declare the #C{%s} capability",
			$key, $type, $repo_gates{$key}
		);
	}

	if (%env_gates) {
		for my $env_name ($self->_env_file_names) {
			my $genesis = $self->_merged_env_params($env_name)->{genesis};
			next unless ref($genesis) eq 'HASH';
			my $block = $genesis->{pipeline};
			next unless ref($block) eq 'HASH';
			for my $key (sort keys %env_gates) {
				next unless exists $block->{$key};
				my $from = $self->_file_setting($env_name, "genesis.pipeline.$key");
				push @errors, sprintf(
					"#R{genesis.pipeline.%s} in #C{%s}%s: the #C{%s} provider ".
					"does not declare the #C{%s} capability",
					$key, $env_name,
					(defined $from && $from ne "$env_name.yml" ? " (set in #C{$from})" : ''),
					$type, $env_gates{$key}
				);
			}
		}
	}

	$self->_refuse_config(@errors) if @errors;

	return 1;
}

# }}}
# _validate_redeploy_schedules - no schedule for a redeploy job not emitted {{{
sub _validate_redeploy_schedules {
	my ($self) = @_;
	return 1 if $self->config->get('pipeline.redeploy.enabled', 1);

	my @errors;
	for my $env_name ($self->_env_file_names) {
		my $genesis = $self->_merged_env_params($env_name)->{genesis};
		next unless ref($genesis) eq 'HASH' && ref($genesis->{pipeline}) eq 'HASH';
		next unless exists $genesis->{pipeline}{redeploy_cron};
		my $from = $self->_file_setting($env_name, 'genesis.pipeline.redeploy_cron');
		push @errors, sprintf(
			"#R{genesis.pipeline.redeploy_cron} in #C{%s}%s: #C{pipeline.redeploy.enabled} ".
			"is false in #C{.genesis/config}, so no redeploy job exists for it to trigger",
			$env_name,
			(defined $from && $from ne "$env_name.yml" ? " (set in #C{$from})" : ''));
	}
	$self->_refuse_config(@errors) if @errors;
	return 1;
}

# }}}
# _validate_manifest_store - the store a pipeline repository may use {{{
sub _validate_manifest_store {
	my ($self) = @_;

	my $store = $self->config->get('manifest_store'); # no fallback: an explicit null is refused
	$self->_refuse_config_text(
		"#R{manifest_store: %s} cannot be used under a pipeline.\n".
		"The certified commit and the applied, hold and proposed records ".
		"live in exodus, so the store must be #C{exodus}.",
		$store // '<unset>'
	) unless defined $store && $store eq 'exodus';

	# The effective floor: the higher of the repository's and the environment's.
	my $repo_min = $self->config->get('minimum_version', '') =~ s/^v//r;
	my (%low, @low_files);
	for my $env_name ($self->_env_file_names) {
		my $params = $self->_merged_env_params($env_name);
		my $genesis = $params->{genesis};
		next unless ref($genesis) eq 'HASH';
		my $env_min = $genesis->{min_version}
			// $genesis->{minimum_version}
			// '';
		$env_min =~ s/^v//;

		# Neither line written resolves to 0.0.0, which the run time serves
		# from the repository store, so it is refused, not skipped.
		my @declared = grep {length $_} ($env_min, $repo_min);
		my $floor = shift(@declared) // '0.0.0';
		for my $version (@declared) {
			$floor = $version if new_enough($version, $floor);
		}
		next if new_enough($floor, '3.1.0');

		unless (length $env_min || length $repo_min) {
			$self->_refuse_config_text(
				"The environment #C{%s} declares no minimum Genesis version, and ".
				"neither does the repository, so its floor is #C{0.0.0}, which ".
				"forces the repository store whatever #C{manifest_store} says.\n".
				"Set #C{genesis.min_version} to #C{3.1.0} or later on the ".
				"environment, or #C{minimum_version} on the repository.",
				$env_name
			);
			next;
		}

		# A low floor is one line in one file, whichever environments read it.
		my ($file, $key, $set) = ('.genesis/config', 'minimum_version', $repo_min);
		if (length $env_min) {
			$key  = 'genesis.'.(defined $genesis->{min_version} ? 'min_version' : 'minimum_version');
			$file = $self->_file_setting($env_name, $key) // "$env_name.yml";
			$set  = $env_min;
		}
		push @low_files, $file unless $low{$file};
		$low{$file} //= {key => $key, set => $set};
		push @{$low{$file}{envs}}, $env_name;
	}

	for my $file (@low_files) {
		my @envs  = @{$low{$file}{envs}};
		my @said  = (
			"#C{%s} sets #C{%s} to #C{%s}, a Genesis floor below #C{3.1.0}, which ".
			"forces the repository store whatever #C{manifest_store} says. It ".
			"reaches the %s %s",
			$file, @{$low{$file}}{qw/key set/},
			(@envs == 1 ? 'environment' : 'environments'),
			sentence_join(map {"#C{$_}"} @envs)
		);
		if ($file eq '.genesis/config') {
			$said[0] .= ", which %s none of %s own.\nRaise it to #C{3.1.0} or ".
				"later, which lifts every environment at once.";
			push @said, (@envs == 1 ? ('sets', 'its') : ('set', 'their'));
		} else {
			$said[0] .= ".\nRaise it there to #C{3.1.0} or later. Setting ".
				"#C{minimum_version} in #C{.genesis/config} to #C{3.1.0} or later ".
				"lifts every environment at once; it is %s now.";
			push @said, length $repo_min ? "#C{$repo_min}" : 'not set';
		}
		$self->_refuse_config_text(@said);
	}

	return 1;
}

# }}}
# _merged_env_params - an environment's merged parameters, without a kit {{{
sub _merged_env_params {
	my ($self, $env_name) = @_;

	# Kept on the instance; there is no invalidator (see the POD).
	return $self->{__merged_env_params}{$env_name}
		if $self->{__merged_env_params}{$env_name};

	require Genesis::Env;

	my $env = Genesis::Env->bare($env_name, $self);

	# Ahead of the merge's own refusal below, so an operator in the call form
	# is refused in its own words rather than as a file that will not parse.
	$env->_refuse_operator_call_form;

	# A file that will not merge is refused, not skipped; it names files only.
	my ($merged, $err);
	eval {$merged = $env->manifest_provider->vaultless_environment->data; 1}
		or $err = $@;
	local $self->{__problems} unless ref($merged) eq 'HASH'; # every reader needs the file
	$self->_refuse_config_text(
		"An environment file could not be read as YAML.\n%s\n%s\n".
		"Every environment file has to parse before anything can be ".
		"said about what the pipeline reads from it.",
		join("\n", map {"  #C{".humanize_path($env->path($_))."}"}
			grep {-f $env->path($_)} $env->potential_environment_files),
		($err // 'the merge answered no document') =~ s/\s+\z//r
	) unless ref($merged) eq 'HASH';

	return $self->{__merged_env_params}{$env_name} = $merged;
}

# }}}
# _env_file_names - the environment names the deployment root holds {{{
#
# The root's *.yml files that declare themselves an environment, a
# genesis.env equal to their own name, found off the text with no parse, under
# a name the environment naming rules accept, the filter Top::envs applies.  An
# ancestor is not one: its keys are checked where they take effect, on each
# environment whose merged hierarchy carries them.  Anything else at the root,
# a legacy ci.yml among them, is never read.
sub _env_file_names {
	my ($self) = @_;
	my @names;
	require File::Glob;
	require Genesis::Env;
	for my $path (File::Glob::bsd_glob($self->path('*.yml'))) {
		# A directory whose name ends in .yml is not an environment file
		# however much it looks like one.
		next unless -f $path;
		my $name = (split m{/}, $path)[-1];
		$name =~ s/\.yml$//;
		next if Genesis::Env::_env_name_errors($name);
		my @declared = Genesis::Env::declared_env_names(slurp($path) // '');
		push @names, $name if @declared == 1 && $declared[0] eq $name;
	}
	return sort @names;
}

# }}}
# _validate_env_pipeline_block - check one environment's block {{{
sub _validate_env_pipeline_block {
	my ($self, $env_name, $block) = @_;

	my %block = ref($block) eq 'HASH' ? %$block : (); # a non-hash goes to the validator as is

	# A bare string becomes a one-element list, split on nothing.
	my @list_keys = qw/redeploy_cron track_dependencies track_additional_files/;
	for my $key (@list_keys) {
		$block{$key} = [$block{$key}]
			if defined $block{$key} && !ref $block{$key};
	}

	# As written, before envsplit turns a mapping into a reference's address.
	my %raw = map {$_ => $block{$_}} @list_keys;

	my @errors;
	my $probe = Genesis::Config->new(undef, 0,
		{pipeline => ref($block) eq 'HASH' ? \%block : $block});
	eval {$probe->validate({pipeline => $self->_pipeline_env_keys_schema}); 1}
		or do {
			# Taken first, since the readers below clear it; no bullets, first line.
			my $caught = $@;
			my @found  = _first_errors($caught);
			my ($first) = grep {length}
				split /\n/, decolorize($caught // 'validation failed');
			push @errors, @found ? @found : ($first // 'validation failed');
		};

	# A mapping written where a list is declared is refused outright,
	# before any entry of it is read.
	for my $key (@list_keys) {
		next unless defined $raw{$key};
		next unless ref($raw{$key}) && ref($raw{$key}) ne 'ARRAY';
		push @errors, sprintf(
			"#R{genesis.pipeline.%s}: expected a list of strings", $key);
	}

	# Two shapes the declaration cannot state.
	for my $entry (@{ref($raw{track_dependencies}) eq 'ARRAY'
			? $raw{track_dependencies} : []}) {
		push @errors, sprintf(
			"#R{genesis.pipeline.track_dependencies}: not a deployment ".
			"type or an #ri{<env>/<type>} pair: #ri{%s}",
			ref($entry) ? ref($entry).' reference' : $entry
		) unless !ref($entry) && $entry =~ m{^[^/]+(?:/[^/]+)?$};
	}
	if (exists $block{track_bosh_configs}) {
		my $v = $block{track_bosh_configs};
		push @errors, "#R{genesis.pipeline.track_bosh_configs}: expected a ".
			"boolean or a list of config types"
			unless !ref($v) || ref($v) =~ /^(?:ARRAY|JSON::PP::Boolean)$/;
	}

	# Worded as the capability gate words its own, so one refusal reads as one
	# list; an inherited key is edited where it is set, so its file is named.
	my $set_in = sub {
		my $from = $self->_file_setting($env_name, $_[0]);
		return defined $from && $from ne "$env_name.yml" ? $from : undef;
	};
	for (@errors) {
		if (my ($head, $key, $rest) = /^(#R\{(genesis\.pipeline\.\w+)[^}]*\})(.*)\z/s) {
			my $from = $set_in->($key);
			$_ = "$head in #C{$env_name}".($from ? " (set in #C{$from})" : '').$rest;
			next;
		}
		# The schema's own refusals, retired and unknown keys among them.
		my ($key) = /^(genesis\.pipeline\.\w+)/;
		my $from  = $key ? $set_in->($key) : undef;
		$_ .= " (in #C{$env_name}".($from ? ", set in #C{$from}" : '').")";
	}
	push @errors, $self->_ocfp_tracks_bosh_configs($env_name, $block{track_bosh_configs});
	$self->_refuse_config(@errors) if @errors;

	return 1;
}

# }}}
# _ocfp_tracks_bosh_configs - the refusal of BOSH-config tracking where the deploy uploads them (D147) {{{
sub _ocfp_tracks_bosh_configs {
	my ($self, $env_name, $track) = @_;
	my $off = sub {my ($v) = @_; !$v || $v =~ /^(?:false|no|off|0)$/i};
	return () if !defined $track || (ref($track) eq 'ARRAY' ? !@$track : $off->($track));

	my $params   = $self->_merged_env_params($env_name);
	my $features = ($params->{kit} // {})->{features};
	return () unless grep {defined && $_ eq 'ocfp'} ref($features) eq 'ARRAY' ? @$features : ();
	my $manage = ($params->{genesis} // {})->{'manage-cloud-configs'};
	return () if defined $manage && $off->($manage);

	my $key  = 'genesis.pipeline.track_bosh_configs';
	my $from = $self->_file_setting($env_name, $key) // "$env_name.yml";
	return sprintf(
		"#R{%s} in #C{%s}, set in #C{%s}: an OCFP environment's deploy generates ".
		"and uploads its own named configs, so there is nothing to watch.  Remove ".
		"the key, or set #C{genesis.manage-cloud-configs} to false where someone ".
		"else uploads them", $key, $env_name, $from);
}

# }}}
# _first_errors - the bullet lines out of a caught validation bail {{{
#
# Genesis::Config::validate bails with the errors already formatted and
# wrapped to the terminal, so the caught text is split on the bullet the
# formatter itself uses, each error is folded back onto one line, and the
# pipeline. prefix is rewritten to the genesis.pipeline. one the operator
# actually wrote.  The bullet is asked for rather than assumed, because
# which glyph it is depends on what the terminal can render.
sub _first_errors {
	my ($caught) = @_;

	my $mark = decolorize(csprintf(
		Genesis::Term::bullet('', inline => 1, indent => 0)));
	$mark =~ s/\s+//g;
	return () unless length $mark;

	my @parts = split /\Q$mark\E/, decolorize($caught // '');
	shift @parts;  # the heading above the first bullet

	my @errors;
	for my $part (@parts) {
		# Carp::Always folds its backtrace into the bullet it was raised
		# under, so the error is cut at the first file and line behind it
		# and the stack stays out of what the operator reads.
		$part = without_backtrace($part);
		next unless length $part;
		# Anchored to the head of the folded line, because the rewrite is
		# for the key the error opens with and a value of the operator's
		# that happens to carry the word is not a key.
		$part =~ s/^pipeline(?![\w])/genesis.pipeline/;
		push @errors, $part;
	}
	return @errors;
}

# }}}
# _is_legacy_ci_file - detect whether ci.yml is a pipeline config (not an env file) {{{
sub _is_legacy_ci_file {
	my ($path) = @_;
	open my $fh, '<', $path or return 0;
	while (defined(my $line = <$fh>)) {
		return 1 if $line =~ /^pipeline:/;
		return 0 if $line =~ /^kit:/ || $line =~ /^genesis:/;
	}
	close $fh;
	return 0;
}

# }}}
# }}}

1;
# vim: fdm=marker:foldlevel=1:noet
