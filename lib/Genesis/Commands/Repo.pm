package Genesis::Commands::Repo;

use strict;
use warnings;

use Genesis;
use Genesis::Commands;
use Genesis::Term qw/in_controlling_terminal/;
use Genesis::Top;
use Genesis::UI;
use Service::Git;

use Cwd qw/getcwd abs_path/;
use File::Basename qw/dirname/;
use File::Path qw/rmtree/;
use JSON::PP qw/encode_json/;

# ==============================================================================
# repo-init (replaces init)
# ==============================================================================

sub repo_init {
	_repo_init_validate();
	_repo_init_report(scalar _repo_init_execute());
	exit 0;
}

# -- Phase 1: Validation (parse + validate + gather + prompt) ------------------
#
# Order within validation:
#   1. Parse options and derive values (fast, no side effects)
#   2. Check invalid option combinations (fast bail)
#   3. Gather data: validate local sources, detect git repo (no network)
#   4. Subdir preflight: dirty check, control-branch check
#   5. Check destructive prerequisites (existing directory, before network)
#   6. Validate remote kit availability (network calls)
#   7. Prompt for missing info (vault, CI provider wizard)
#   8. Store derived values and summarize intent
#
sub _repo_init_validate {
	# Passthrough options (e.g. --kit-provider-*) have already been
	# parsed by the framework's extended_handlers and are available in
	# get_options()->{kit_provider}.  @args from get_args()
	# contains only true positional arguments.
	my %opts = %{get_options()};
	my @args = get_args();

	# --- 1. Parse and derive ---

	my $name = $args[0];
	my $kit_file;

	# Check if kit is a local file path
	if ($opts{kit} && $opts{kit} =~ m#(?:.*/)?([^/]+)-\d+\.\d+\.\d+(?:-rc\.?\d+)?\.t(?:ar\.)?gz#) {
		$kit_file = $opts{kit};
		$name = $1 unless $name;
	}

	# Derive name from kit or link-dev-kit if not specified.  For
	# --link-dev-kit, validate the link target up-front so we can use
	# kit.yml's `name:` field as the authoritative deployment name:
	#   - path must exist
	#   - kit.yml must be present (else use name-only invocation)
	#   - kit.yml must parse as YAML
	#   - kit.yml must declare a `name:` field
	# Each failure mode bails with a message that names the specific
	# defect so the user can fix it at init time (rather than at first
	# `genesis new` / `genesis deploy`).
	my $link_kit_name;
	if ($opts{'link-dev-kit'}) {
		my $link_target = $opts{'link-dev-kit'};
		bail("Dev kit link target '%s' not found.", $link_target)
			unless -e $link_target;
		bail(
			"Dev kit link target '%s' is not a valid kit (missing kit.yml).\n".
			"  If you want an empty dev/ directory to write a new kit into, ".
			"run #C{repo-init <name>} (without #C{-l}) -- name-only ".
			"invocation explicitly creates an empty dev kit.",
			$link_target
		) unless -f "$link_target/kit.yml";

		my ($link_kit_meta, $rc, $err) = load_yaml_file("$link_target/kit.yml");
		bail(
			"Dev kit link target '%s' has an unreadable kit.yml:\n%s",
			$link_target, $err
		) if $rc;
		$link_kit_name = $link_kit_meta->{name};
		bail(
			"Dev kit link target '%s' has a kit.yml that is missing the ".
			"required #C{name:} field.",
			$link_target
		) unless defined $link_kit_name && length $link_kit_name;
	}
	unless ($name) {
		if ($opts{kit} && !$kit_file) {
			($name = $opts{kit}) =~ s|/.*||;
		} elsif ($opts{'link-dev-kit'}) {
			$name = $link_kit_name;
		}
	}

	# --- 2. Check invalid option combinations ---
	#
	# Name-required bail moved BEFORE target_path computation so the
	# "$parent_dir/$dir" concatenation doesn't warn on an uninit $dir
	# when no name could be derived.

	bail(
		"You must specify a deployment name, a kit (-k), or a dev link target (-l)."
	) unless $name;

	bail(
		"You can only specify one of kit (-k) or link to a kit (-l)."
	) if $opts{kit} && $opts{'link-dev-kit'};

	my $dir = $opts{directory} || $name;
	my $parent_dir = abs_path(getcwd());
	my $target_path = "$parent_dir/$dir";

	bail(
		"Cannot specify both --vault and --skip-vault."
	) if $opts{vault} && $opts{'skip-vault'};

	my $with_ci = $opts{'with-ci'};
	bail(
		"Cannot specify both --with-ci and --skip-vault: a repository with a ".
		"pipeline has to name its vault."
	) if $with_ci && $opts{'skip-vault'};

	# --- 3. Gather data: validate local sources, detect git repo ---

	# Validate local kit sources exist
	if ($kit_file) {
		bail("Local compiled kit file '%s' not found.", $kit_file)
			unless -f $kit_file;
	}
	# link-dev-kit existence + kit.yml presence are validated earlier
	# (moved up so name derivation can read kit.yml safely).

	# Check git author config.  A git identity is only consumed by the
	# initial commit, so it is only required when we are going to make
	# one.  With #C{--no-commit} the execute phase stages the new
	# repository and stops (the same option gates the commit there), so
	# provisioning tools that stage a repository on a fresh host can run
	# before any operator has configured git.
	unless ($opts{'no-commit'}) {
		if ($ENV{GIT_AUTHOR_NAME}) {
			$ENV{GIT_COMMITTER_NAME} ||= $ENV{GIT_AUTHOR_NAME};
		} else {
			run({ output => 'reveal', onfailure => 'Please setup git: git config --global user.name "Your Name"' },
				'git config user.name');
		}
		if ($ENV{GIT_AUTHOR_EMAIL}) {
			$ENV{GIT_COMMITTER_EMAIL} ||= $ENV{GIT_AUTHOR_EMAIL};
		} else {
			run({ output => 'reveal', onfailure => 'Please setup git: git config --global user.email your@email.com' },
				'git config user.email');
		}
	}

	# Guardrail: forbid creating a new Genesis repo inside (or under) an
	# existing one.  Nested Genesis repos are never correct in this
	# ecosystem -- pipeline tooling, kit discovery, and .genesis/config
	# resolution all assume a single enclosing deployment root.
	if (my $enclosing = _find_enclosing_genesis_repo()) {
		bail(
			"Cannot create a new Genesis deployment repository inside an ".
			"existing one.\n  Enclosing deployment repo: #C{%s}",
			humanize_path($enclosing)
		);
	}

	# Auto-detect whether we're inside an existing (non-Genesis) git
	# worktree.  If so, the new repo is created as a subdirectory with no
	# separate .git -- it will share history with the surrounding repo.
	# This is reported in the plan below so the user can notice an
	# unexpected enclosure.
	my $use_subdir = Service::Git->is_inside_work_tree('.');

	# A directory the enclosing repository ignores cannot be part of it:
	# nothing in it could be staged there.  The new repository is its own.
	my $ignored_by_enclosing = $use_subdir && Service::Git->is_ignored($target_path);
	$use_subdir = 0 if $ignored_by_enclosing;

	# In subdir mode, require the enclosing repo to have no staged or
	# unstaged changes to tracked files.  Untracked files are fine.
	# This means that if execution fails and we need to roll back the
	# index, we can do so without risking the user's in-progress work.
	# #C{-f|--force} bypasses this check for users who understand the
	# risk (e.g. scripted environments, known-safe index).
	if ($use_subdir && !$opts{force}) {
		my $enclosing_git = Service::Git->new('.');
		unless ($enclosing_git->is_clean) {
			bail(
				"Cannot create a Genesis deployment repository inside an ".
				"enclosing git repository that has uncommitted changes to ".
				"tracked files.\n".
				"  Please commit, stash, or discard them first, ".
				"or rerun with #C{-f|--force} to bypass this check."
			);
		}
	}

	# In subdir mode AND when a CI provider is being configured,
	# require the enclosing repo to be on the CI control branch.
	# Genesis pipeline tooling treats this branch as the single source
	# of truth that the environment files live on, that the deployment
	# branches are created for (#C{genesis pipeline-apply}), and against
	# which deploys are validated (#C{genesis deploy}).  We do not
	# rename or create branches in the enclosing repo -- the user must
	# set this up themselves.  No #C{--force} bypass: this is a topology
	# requirement, not a safety check.
	#
	# Without #C{--with-ci}, no pipeline topology is being
	# established, so the branch name is irrelevant at this point.
	my $control_branch = Genesis::Top::DEFAULT_CONTROL_BRANCH();
	if ($use_subdir && $with_ci) {
		my $enclosing_git = Service::Git->new('.');
		my $branch = $enclosing_git->current_branch;
		if (!defined($branch) || $branch ne $control_branch) {
			# A repository with nothing committed yet is one an operator
			# can easily be standing in here, and current_branch names no
			# branch there.  symbolic-ref still answers before the first
			# commit, so the name is read through that and the phrase says
			# the branch has no commits yet, in the words a session uses
			# for the same state.  An operator standing on an unborn
			# control is then told what the repository is missing rather
			# than told they are not on control, which they are.  Only a
			# HEAD that names no branch at all is left with <no branch>.
			# Coloured here rather than at the format below, because the
			# unborn form is a name with prose after it and only the name
			# is what an operator types back at git.
			my $standing_on = defined $branch ? "#C{$branch}" : undef;
			unless (defined $standing_on) {
				my $unborn = $enclosing_git->checked_out_branch;
				$standing_on = defined $unborn
					? "#C{$unborn}, which has no commits yet"
					: '#C{<no branch>}';
			}

			bail(
				"Configuring a CI provider requires the enclosing git ".
				"repository to be on a branch named #C{%s}, but it is ".
				"currently on %s.\n".
				"  Please switch to the #C{%s} branch before running ".
				"#C{repo-init --with-ci}:\n\n".
				"    git checkout %s\n\n".
				"  or, if it doesn't exist yet:\n\n".
				"    git checkout -b %s\n",
				$control_branch,
				$standing_on,
				$control_branch,
				$control_branch,
				$control_branch
			);
		}
	}

	# --- 4. Check destructive prerequisites (before expensive network calls) ---

	my $replace_existing = 0;
	if (-e $target_path) {
		if ($opts{force}) {
			$replace_existing = 1;
		} elsif (in_controlling_terminal && Genesis::UI::prompt_for_boolean(
			"Directory #C{$dir} already exists. Replace it? [y|n] ", 0
		)) {
			$replace_existing = 1;
		} else {
			bail("Cannot create repository: directory #C{$dir} already exists. Use -f to force replacement.");
		}
	}

	# --- 5. Validate remote kit availability (network, after directory check) ---

	my ($resolved_kit_name, $resolved_kit_version, $kit_provider);
	if ($opts{kit} && !$kit_file) {
		($resolved_kit_name, $resolved_kit_version) = split('/', $opts{kit}, 2);

		# Kit provider options were parsed by the framework's
		# extended_handlers into the kit_provider slot.
		my %provider_opts = %{$opts{kit_provider} // {}};
		$kit_provider = eval { Genesis::Kit::Provider->init(%provider_opts) };
		bail("Could not initialize kit provider: %s", $@) if $@;

		if ($resolved_kit_version && $resolved_kit_version ne 'latest') {
			my @versions = eval { $kit_provider->kit_versions($resolved_kit_name) };
			my $exists = grep { $_->{version} eq $resolved_kit_version } @versions;
			bail("Kit '%s/%s' not found from %s.",
				$resolved_kit_name, $resolved_kit_version, $kit_provider->label) unless $exists;
		} else {
			$resolved_kit_version = eval { $kit_provider->latest_version_of($resolved_kit_name) };
			bail("Kit '%s' not found or no versions available from %s.",
				$resolved_kit_name, $kit_provider->label) unless $resolved_kit_version;
		}
	}

	# --- 6. Prompt for missing info ---
	#
	# Interactive steps are deferred until here so we don't waste the
	# user's time if validation is going to bail (directory exists,
	# kit not found, wrong branch, etc.).

	my $vault_target;
	if ($opts{'skip-vault'}) {
		# explicitly skipped
	} elsif ($opts{vault}) {
		$vault_target = $opts{vault};
	} else {
		my $vault = _select_vault_target();
		$vault_target = $vault->{name} if $vault;
	}
	bail(
		"A repository with a pipeline has to name its vault, and none was ".
		"chosen.  Give one with #C{--vault <target>}, or create the ".
		"repository without #C{--with-ci}."
	) if $with_ci && !$vault_target;

	# --with-ci just sets a flag; provider details come later via
	# `genesis repo config ci`.  No provider object needed at init time.

	# --- 7. Store derived values and summarize intent ---

	option_defaults(
		_name                 => $name,
		_dir                  => $dir,
		_parent_dir           => $parent_dir,
		_target_path          => $target_path,
		_kit_file             => $kit_file,
		_kit_provider         => $kit_provider,
		_with_ci              => $with_ci,
		_use_subdir           => $use_subdir,
		_vault_target         => $vault_target,
		_replace_existing     => $replace_existing,
		_resolved_kit_name    => $resolved_kit_name,
		_resolved_kit_version => $resolved_kit_version,
	);

	my @plan;
	if ($resolved_kit_name) {
		push @plan, "kit: #C{$resolved_kit_name/$resolved_kit_version}";
	} elsif ($kit_file) {
		push @plan, "kit: #C{$kit_file} (local)";
	} elsif ($opts{'link-dev-kit'}) {
		push @plan, "kit: dev link to #C{$opts{'link-dev-kit'}}";
	} else {
		push @plan, "kit: #Yi{empty dev directory}";
	}
	push @plan, "vault: #C{$vault_target}" if $vault_target;
	push @plan, "vault: #Yi{deferred}" unless $vault_target;
	push @plan, "ci: #C{enabled} (manual provider)" if $with_ci;
	push @plan, "subdirectory of enclosing git repo: #C{yes} (no separate .git, auto-detected)" if $use_subdir;
	push @plan, "own git repository: #C{yes} (the enclosing git repo ignores this directory)" if $ignored_by_enclosing;
	info "\nCreating #C{%s} deployment repository in #M{%s/}:", $name, $dir;
	info "  %s", $_ for @plan;
	info "";

	return 1;
}

# -- Phase 2: Execution -------------------------------------------------------
#
# All validation is complete. This phase only does work, with no prompts and no
# bails on user input. Failures here are unexpected errors.
#
sub _repo_init_execute {
	my (
		# Derived and validated values from validation phase (prefixed with _)
		$name,             # derived name of the deployment/repo
		$dir,              # target directory name (derived from name or specified by user)
		$parent_dir,       # parent directory where repo will be created (usually cwd)
		$target_path,      # full path to the target directory ($parent_dir/$dir)
		$kit_file,         # optional local kit file to copy into the repo
		$kit_spec,         # optional remote kit name[/version] to download
		$kit_provider,     # optional pre-built kit provider (from validation, with cached versions)
		$use_subdir,       # whether to create the repo as a subdirectory of an existing git repo
		$vault_target,     # vault target to configure, or undef to skip vault
		$replace_existing, # whether to remove existing target directory if it exists
		$linked_dev_kit,   # optional path to a local dev kit to link into the repo
		$with_ci,          # enable CI pipeline support (manual provider)

		# User provided options (validated but not altered)
		$directory,        # optional custom directory name override
		$kits_path,        # optional custom kits path
		$no_commit,        # skip the initial commit (stage only)
		$reason,           # optional commit message override
	) = get_options()->@{qw/
		_name _dir _parent_dir _target_path _kit_file kit _kit_provider _use_subdir _vault_target
		_replace_existing link-dev-kit _with_ci directory kits-path no-commit reason
	/};

	# Remove existing directory if validation approved it
	if ($replace_existing && -e $target_path) {
		info "Removing existing directory #C{%s}...", $dir;
		rmtree $target_path;
	}

	# Resolve link-dev-kit to absolute path before we potentially chdir
	my $abs_dev_target;
	if ($linked_dev_kit) {
		$abs_dev_target = abs_path($linked_dev_kit);
	}

	# Build create options for Top->create
	my %create_opts;
	if ($vault_target) {
		$create_opts{vault} = $vault_target;
	} else {
		$create_opts{skip_vault} = 1;
	}
	$create_opts{directory} = $directory if $directory;

	# Kits path handling
	my $kit_path;
	if (defined $kits_path) {
		$kit_path = abs_path($kits_path // $ENV{HOME}.'/.genesis/kits');
		mkdir_or_fail($kit_path) unless -d $kit_path;
	}

	# Create the repo via Top->create (pass kit_provider if we already built one)
	$create_opts{kit_provider} = $kit_provider if $kit_provider;
	my $top = Genesis::Top->create($parent_dir, $name, %create_opts, kits_path => $kit_path);
	$top->embed($ENV{GENESIS_CALLBACK_BIN} || $0) if $with_ci;

	my $root = $top->path;
	my $human_root = humanize_path($root);
	my $kit_desc = "";

	pushd($root);
	eval {
		# Kit setup
		if ($abs_dev_target) {
			symlink_or_fail($abs_dev_target, "./dev");
			$kit_desc = "linked to kit at #C{$abs_dev_target}";
		} elsif ($kit_file) {
			my $target = $top->path(".genesis/kits");
			mkdir_or_fail($target);
			my $abs_src = $kit_file =~ m#^/# ? $kit_file : abs_path($ENV{GENESIS_CALLER_DIR}."/".$kit_file);
			copy_or_fail($abs_src, $target);
			$kit_desc = "using locally provided compiled kit #C{$kit_file}";
		} elsif ($kit_spec) {
			my ($kit_name, $kit_version) = $top->download_kit($kit_spec);
			$kit_desc = "using the #C{$kit_name/$kit_version} kit";
		} else {
			mkdir_or_fail("./dev");
			$kit_desc = "with an empty development kit in #C{$human_root/dev}";
		}

		# CI: write manual provider to config
		if ($with_ci) {
			_create_pipeline_scaffold($top);
		}

		# Only create a new .git when we're not already sitting inside
		# an enclosing git worktree; in subdir mode we share the
		# parent's .git and just stage into its index.  In standalone
		# mode, if --with-ci is set, force the initial branch name to
		# the control branch so the initial commit lands there instead
		# of whatever git's init.defaultBranch happens to be.
		# #C{git symbolic-ref HEAD} works on all git versions, unlike
		# #C{git init -b} which requires >= 2.28.
		my $repo_git;
		unless ($use_subdir) {
			if ($with_ci) {
				my $branch = Genesis::Top::DEFAULT_CONTROL_BRANCH();
				$repo_git = Service::Git->create('.', initial_branch => $branch);
			} else {
				$repo_git = Service::Git->create('.');
			}
		} else {
			$repo_git = Service::Git->new('.');
		}
		# The new directory alone.  In subdir mode the handle's root is the
		# enclosing repository's, where a bare '.' is the whole of it, so the
		# add is run from here, as the diff and the commit below are.
		if ($use_subdir) {
			run({ output => 'reveal', onfailure => "Failed to stage the initial repository in $human_root/" },
				'git', 'add', '--', '.');
		} else {
			$repo_git->add('.');
		}

		# Check if the only staged changes are metadata-only (the
		# "Last updated" comment and/or updater/creator_version in
		# .genesis/config).  If so, roll them back, because
		# re-running repo-init with --force on the same kit
		# version shouldn't produce a commit with no meaningful
		# content.
		my ($diff_names) = run({output => 'reveal'}, 'git diff --cached --name-only -- .');
		if ($diff_names && $diff_names =~ /\S/) {
			my @changed = grep { /\S/ } split /\n/, $diff_names;
			if (@changed == 1 && $changed[0] =~ m{\.genesis/config$}) {
				my ($diff_content) = run({output => 'reveal'}, 'git diff --cached -- .genesis/config');
				my @meaningful = grep {
					/^[-+]/ && !/^[-+]{3}\s/ &&
					$_ !~ /^[-+]\s*#\s*Last updated by\b/ &&
					$_ !~ /^[-+]\s*(updater_version|creator_version):/
				} split /\n/, $diff_content;
				unless (@meaningful) {
					run({output => 'reveal'}, 'git checkout -- .genesis/config');
				}
			}
		}

		# Show a summary of what we just staged so the user can see
		# exactly what the initial commit (or leftover stage) contains.
		my ($stat) = run({output => 'reveal'}, 'git diff --cached --stat -- .');
		if ($stat && $stat =~ /\S/) {
			info "\n#G{Files staged for initial commit:}";
			info "  %s", $_ for split /\n/, $stat;
			info "";
		} else {
			info "\nNo changes to commit, because the repository contents are unchanged.";
			$kit_desc = "unchanged (already up to date)";
		}

		# Commit unless the user explicitly opted out or there is
		# nothing staged.
		if (!$stat || $stat !~ /\S/) {
			# nothing to commit, already reported above
		} elsif ($no_commit) {
			info "Skipping initial commit (#C{--no-commit} set); files remain staged.";
		} else {
			my $message = $reason || "Initial Genesis repo for $name";
			if ($use_subdir) {
				run({ output => 'reveal', onfailure => "Failed to commit initial repository in $human_root/" },
					'git', 'commit', '-m', $message, '--', '.');
			} else {
				$repo_git->commit($message);
			}

			my $sha = $repo_git->sha('HEAD', short => 1);
			info "#G{Committed} #C{%s} -- %s", $sha // '<unknown>', $message;
		}
	};
	my $err = $@;
	eval { popd };  # always restore cwd; swallow errors to not mask $err

	# On failure, return only what the report phase needs to clean up
	# and bail -- the $top object may be in a partial state and its
	# accessors (vault, etc.) are not safe to call.
	if ($err) {
		return {
			error        => $err,
			root         => $root,
			human_root   => $human_root,
			target_path  => $target_path,
			parent_dir   => $parent_dir,
			use_subdir   => $use_subdir,
		};
	}

	# Success: the repository is created and (if requested) committed.
	# Resolving the vault URL for the report is not part of the
	# command's core purpose -- if it trips a runtime error, warn the
	# user but do NOT fail the command (the repo is already on disk).
	my %result = (
		error         => undef,
		root          => $root,
		human_root    => $human_root,
		name          => $name,
		kit_desc      => $kit_desc,
		ci_provider   => $with_ci ? 'manual' : undef,
		vault_skipped => $vault_target ? 0 : 1,
		vault         => $vault_target,
		submodule     => $use_subdir,
	);
	eval {
		$result{vault} = $vault_target
			? ($top->vault ? $top->vault->url : $vault_target)
			: undef;
	};
	if (my $housekeeping_err = $@) {
		warning(
			"Repository was created successfully, but a post-commit ".
			"housekeeping step failed (non-fatal):\n%s",
			$housekeeping_err
		);
	}
	return \%result;
}

# -- Phase 3: Report ----------------------------------------------------------
sub _repo_init_report {
	my ($result) = @_;

	if ($result->{error}) {
		debug(
			"removing incomplete Genesis repository at #C{%s} due to failed creation",
			$result->{root}
		);
		if ($result->{use_subdir}) { # unstage only what this run staged
			eval {
				run({ dir => $result->{parent_dir}, output => 'reveal' },
					'git', 'reset', 'HEAD', '--', $result->{target_path});
			};
		}
		rmtree $result->{root} if -e $result->{root};
		bail(
			"Failed to create Genesis repository at #C{%s}:\n%s",
			$result->{human_root}, $result->{error}
		);
	}

	success "\nGenesis repository #C{%s} created successfully.\n", $result->{name};

	return unless $result->{ci_provider};
	my ($remotes) = run({dir => $result->{root}, output => 'reveal'}, 'git', 'remote');
	return if ($remotes // '') =~ /\S/;
	info(
		"A pipeline lives in a repository other clones can reach, and #C{genesis new} ".
		"refuses one with no remote.  Add it and push control next:\n".
		"  #C{git remote add origin <url>}\n  #C{git push -u origin %s}\n",
		Genesis::Top::DEFAULT_CONTROL_BRANCH()
	);
}

# -- Helpers -------------------------------------------------------------------

# Walk upward from the current working directory looking for an
# enclosing Genesis deployment repository.  Returns the absolute path
# of the enclosing repo if found, otherwise undef.
#
# The global #C{in_repo_dir()} helper only checks cwd, and almost every
# consumer downstream uses #C{Genesis::Top->new('.')} which assumes
# cwd IS the repo root -- so teaching the global helper to walk up
# would ripple.  This variant is scoped to #C{repo-init}'s guardrail
# against creating a nested deployment repo.
sub _find_enclosing_genesis_repo {
	my $dir = abs_path(getcwd());
	while (defined($dir) && length($dir) > 1) {
		return $dir if Genesis::Top->is_repo($dir);
		my $parent = dirname($dir);
		last if $parent eq $dir;
		$dir = $parent;
	}
	return undef;
}

sub _select_vault_target {
	my $configure = Genesis::UI::prompt_for_boolean(
		"Would you like to configure a secrets vault now? [y|n] ", 1
	);
	return undef unless $configure;

	require Service::Vault::Remote;
	my $vault = eval { Service::Vault::Remote->target(undef) };
	return $vault;
}

# _create_pipeline_scaffold - write the pipeline section on a new repo {{{
#
# There is no repo.root key to write, because the git prefix already
# locates the deployment root, and an absent provider type is a manual
# pipeline rather than no pipeline.
sub _create_pipeline_scaffold {
	my ($top, %opts) = @_;

	my %provider_cfg;
	if (ref($opts{provider})) {
		%provider_cfg = $opts{provider}->config();
	} else {
		%provider_cfg = (type => $opts{provider} || 'manual');
	}

	my %pipeline = (
		enabled  => Genesis::Config::TRUE,
		provider => \%provider_cfg,
		name     => $top->config->get('deployment_type'),
	);

	$top->config->set('pipeline', \%pipeline);
	$top->_validate_config_to_save;
	$top->config->save;
}

# }}}

# ==============================================================================
# Other repo commands
# ==============================================================================

sub secrets_provider {
	command_usage(1) if @_ > 1;

	my %options = %{get_options(qw(interactive clear))};
	$options{target} = shift if scalar(@_);
	bail("You can only specify one of target, -i|--interactive or -c|--clear")
		if scalar(keys %options) > 1;

	my $ui_nl = $options{interactive} ? "" : "\n";

	# Read in repair mode, as genesis config is; a change is judged at its save.
	my $top = Genesis::Top->new('.', no_vault => 1, repair_config => 1);
	my $err;
	if (scalar(keys %options)) {
		$err = $top->set_vault(%options);
		error "$ui_nl$err\nCurrent vault was not changed.\n" if $err;
	}

	info("${ui_nl}Secrets provider for #C{%s} deployment at #M{%s}:", $top->type, $top->path);
	my %vault_info = $top->vault_status;
	if (%vault_info) {
		if ($vault_info{status} eq "unauthenticated") {
			eval {$top->vault->authenticate};
			%vault_info = $top->vault_status;
		}
		info(
			"         Type: #G{%s}\n".
			"          URL: #G{%s} %s\n".
			"  Local Alias: #%s{%s}\n".
			"       Status: #%s{%s}\n",
			"Safe/Vault", Genesis::traced_endpoint($vault_info{url}), $vault_info{security},
			$vault_info{alias_error} ? "R" : "G",
			$vault_info{alias} ? $vault_info{alias} : "$vault_info{alias_error}",
			$vault_info{status} eq "ok" ? "G" : "R",
			$vault_info{status}
		);
	} else {
		info "\n#Y{Not set - legacy mode enabled (will use current safe target on system)}\n";
	}

	exit(defined($err) ? 1 : 0);
}

sub kit_provider {
	my %options;
	Genesis::Kit::Provider->parse_opts(\@_, \%options);
	%options = %{append_options(%options)};
	my $cfg_export = delete($options{'export-config'});
	bail "Option #M{--export-config} cannot be used with any other options"
		if ($cfg_export && scalar(keys(%options)));

  my $verbose = delete($options{verbose});
	if (delete($options{default})) {
		$options{'kit-provider'} = 'genesis-community';
	}
	command_usage(1) if @_ > 0;

	my $top = Genesis::Top->new('.');
	my $err;
	my $kit_provider_lookup = "current";
	if (scalar(grep {$_ =~ /^kit-provider/} keys %options)) {
		$err = $top->set_kit_provider(%options);
		if ($err) {
			error "\n#R{[ERROR]} Current kit provider was not changed - reason:\n\n$err\n";
			exit 1;
		}
		$kit_provider_lookup = "new";
	}

	if ($cfg_export) {
		output JSON::PP::encode_json({$top->kit_provider->config});
		exit 0
	}

	info(
		"\nCollecting information on %s kit provider for #C{%s} deployment at #M{%s}",
		$kit_provider_lookup, $top->type, humanize_path($top->path)
	);
	my %info;
	eval {
		%info = $top->kit_provider_info($verbose);
	};
	info("Complete.\n");

	bail "$@" if $@;

	info("         Type: #M{%s}\n", $info{type});
	info("%13s: #C{%s}", $_, $info{$_}) for (@{$info{extras} || []});
	info("\n       Status: #%s{%s}\n", $info{status} eq "ok" ? "G" : "R", $info{status});

	my $kit_list;
	if (ref($info{kits}) eq "HASH" && scalar(keys(%{$info{kits}}))) {
		my $width = (sort {$b <=> $a} map {length($_)} keys %{$info{kits}})[0];
		$kit_list = join("\n               ",
										 map {
											 sprintf("#%s{%-${width}s} [%s]", $_ eq $top->type ? 'G' : '-', $_, $info{kits}->{$_})
										} sort keys(%{$info{kits}})
								);
	} elsif (ref($info{kits}) eq "ARRAY" && scalar(@{$info{kits}})) {
		$kit_list = join("\n               ", map {sprintf("#%s{%s}", $_ eq $top->type ? 'G' : '-', $_)} @{$info{kits}});
	} elsif (ref($info{kits}) eq "" && ($info{kits} || "") =~ /^[1-9][0-9]*$/) {
		$kit_list = $info{kits} . "kit" . ($info{kits} == 1 ? "" : "s");
	} else {
		$kit_list = "#Yi{None}";
	}
	info("         Kits: %s\n\n", $kit_list) if $info{status} eq "ok";
}

1;
# vim: fdm=marker:foldlevel=0:noet
