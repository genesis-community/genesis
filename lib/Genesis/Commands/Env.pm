package Genesis::Commands::Env;

use strict;
use warnings;
use utf8;

use Genesis;
use Genesis::State;
use Genesis::Term;
use Genesis::Commands;
use Genesis::Top;
use Genesis::UI;
use Genesis::CI::Marker;
use Genesis::CI::Preflight;
use Genesis::Env::NetworkClaims;
use Genesis::Exit qw/ABORTED DATAERR UNAVAILABLE/;
use Service::Vault;
use Encode qw(decode_utf8);

# The one name this module offers another.  Everything else here is a command
# that bin/genesis calls by its full name, so nothing is exported by default
# and a caller outside this file asks for the one question it may need.
use Exporter qw/import/;
our @EXPORT_OK = qw/redeploy_wanted deploy_redacts/;

# _require_root_ca - stop unless the vault holds a certificate authority at a path
sub _require_root_ca {
	my ($vault, $path) = @_;
	# How safe ended is the answer: it reports a failed check on stderr.
	my ($out, $rc, $err) = $vault->x509_validate($path, ca => 1);
	bail(
		Genesis::failure_detail('reveal', $err, $out),
		"No CA certificate found in vault under '#C{%s}': safe exited %d (%s)",
		$path, $rc, Genesis::failure_kind($out, $err)
	) if $rc;
	return 1;
}

sub create {

	# WARNING: never default --create-env; its absence means the operator chose nothing.
	command_usage(1) if @_ != 1;
	warning(
		"The --no-secrets flag is deprecated, and no longer honored."
	) if has_option("secrets", 0);

	my $name = $_[0];
	bail(
		"No environment name specified!"
	) unless $name;
	$name =~ s/\.yml$//;

	my $top = Genesis::Top->new('.');
	# Presence, not truth: a safe target can be named '0'.
	my $vault_opt = get_options->{vault};
	my $has_vault_opt = defined($vault_opt) && $vault_opt ne '';
	my $vault_desc = $has_vault_opt ? $vault_opt : $top->get_ancestral_vault($name);
	if (defined($vault_desc) && $vault_desc ne '') {
		my $vault;
		if ( $vault_desc eq "?") {
			# Picked for this command only; whether the pick is also recorded
			# for the repository is _use_vault_for_new's call, as for any other.
			$top->set_vault(interactive => 1, session_only => 1);
			$vault = $top->vault;
		} elsif ($has_vault_opt) {
			# Only --vault takes a target name; an ancestor's genesis.vault is
			# committed to the repository, so it must stay a portable descriptor.
			$vault = Service::Vault->get_vault_from_descriptor($vault_desc, '--vault option', target_name => 1);
		} else {
			$vault = Service::Vault->get_vault_from_descriptor($vault_desc);
		}
		_use_vault_for_new($top, $vault);
		# The new environment records a descriptor.  A name, or the ? that
		# asked for a pick, only means something here, so it is recorded as the
		# target it resolved to rather than read again downstream.
		get_options->{vault} = $vault->build_descriptor()
			if $has_vault_opt && defined(Service::Vault->bare_target_name($vault_desc));
	}

	# determine the kit to use (dev or compiled)
	my $kit_id=delete(get_options->{kit}) || '';
	my $kit = $top->local_kit_version($kit_id);
	if (!$kit) {
		bail(
			"Unable to determine the correct version of the Genesis Kit to use.  ".
			"Perhaps you should specify it with the `--kit` flag."
		) if (!$kit_id);

		bail(
			"No dev/ kit found in current working directory.  ".
			"Did you forget to `genesis decompile-kit` first?"
		) if ($kit_id eq 'dev');

		bail(
			"Kit '$kit_id' not found in compiled kit cache.  ".
			"Do you need to `genesis fetch-kit $kit_id`?"
		);
	}

	# Check if root ca path exists if specified
	_require_root_ca($top->vault, get_options->{'root-ca-path'})
		if get_options->{'root-ca-path'};

	# check version prereqs
	$kit->check_prereqs() or exit 86;

	# The branch class gate has already refreshed control and refused a derived branch.
	my $pipeline_enabled = $top->pipeline_enabled;
	my $git;
	if ($pipeline_enabled) {
		require Service::Git;
		$git = Service::Git->new('.');
		$git->preflight; # no session, but begin's pre-flight
		_assert_clean_index($git) unless get_options->{'no-commit'};
	}

	# create the environment
	info("\nSetting up new environment #C{$name} based on kit %s ...", $kit->id);
	my $env = $top->create_env($name, $kit, %{get_options()});
	bail "Failed to create environment $name" unless $env;

	# Pipeline metadata, from the flags or asked at a terminal.
	if ($pipeline_enabled) {
		my $provider = $top->pipeline_provider_type // 'unknown';
		info(
			"\n#G{Pipeline configuration} (pipeline provider: #C{%s})\n",
			$provider
		);

		my %cli_opts = %{get_options()};
		my $interactive = in_controlling_terminal;

		my $prior_env;
		if (exists $cli_opts{'prior-env'}) {
			$prior_env = $cli_opts{'prior-env'} // '';
			if (length($prior_env)) {
				my %known = map { $_->name => 1 } $top->envs();
				bail(
					"--prior-env '%s' does not match any environment in this repository.",
					$prior_env
				) unless $known{$prior_env};
			}
		} elsif ($interactive) {
			my @existing = grep { $_->name ne $name } $top->envs();
			if (@existing) {
				my @env_names = map { $_->name } @existing;
				my @choices = map {{ value => $_, label => $_ }} @env_names;
				push @choices, { separator => 1 };
				push @choices, {
					value => '',
					label => '#Yi{(none, nothing has to deploy before this one)}',
					summary => '(no prior environment)',
				};
				$prior_env = new_prompt_for_choice(
					header      => "Select prior environment (must succeed before this one):",
					choices     => \@choices,
					description => "environment",
				);
			} else {
				$prior_env = '';
				info("No other environments found, so nothing has to deploy before #C{%s}.", $name);
			}
		}

		# --- require_pr / manual ---
		my $require_pr;
		if (exists $cli_opts{'require-pr'}) {
			$require_pr = $cli_opts{'require-pr'} ? 1 : 0;
		} elsif ($interactive) {
			$require_pr = prompt_for_boolean(
				"Require a PR gate before this environment deploys? [y|n]",
				"n",
			);
		}

		# An environment is manual unless its file says otherwise, so
		# the key is written where the operator said something: false, which
		# is what lets it deploy on its own, or true where they asked for it
		# by flag.  It is neither asked nor written where the provider cannot
		# honour it, since the load refuses the key there by name.
		my $manual;
		require Genesis::CI::Provider;
		require Genesis::CI::ProviderRegistry;
		my $triggers = Genesis::CI::Provider->declared_capabilities(
			Genesis::CI::ProviderRegistry->provider_class($provider)
		)->{optional_git_triggers};
		if (!$triggers) {
			# Nothing deploys on its own under this provider.
		} elsif (defined $cli_opts{manual}) {
			$manual = $cli_opts{manual} ? 'true' : 'false';
		} elsif ($interactive) {
			$manual = 'false' unless prompt_for_boolean(
				"Require a manual CI trigger before this environment deploys? [y|n]",
				"y",
			);
		}

		# Write pipeline: section when there is something to record.
		# An environment with no prior_env can still carry a manual key.
		if (length($prior_env // '') || $require_pr || defined $manual) {
			my $pipeline_yaml = "  pipeline:\n";
			$pipeline_yaml .= "    prior_env:    $prior_env\n" if length($prior_env // '');
			$pipeline_yaml .= "    require_pr:   true\n"       if $require_pr;
			$pipeline_yaml .= "    manual:       $manual\n"    if defined $manual;

			my $file     = $env->path($env->file);
			my $contents = slurp($file);

			if ($contents =~ /^\s+pipeline:/m) {
				info(
					"#Y{Note}: pipeline section already present in #C{%s}, skipping injection.",
					$env->file
				);
			} else {
				my $injected = ($contents =~ s/^((\s+)env:\s+\S[^\n]*\n)/$1$pipeline_yaml/m);
				if ($injected) {
					mkfile_or_fail($file, $contents);
					info("#G{Pipeline metadata written to} #C{%s}", $env->file);
				} else {
					warning(
						"Could not inject pipeline metadata into #C{%s}: ".
						"'env:' key not found at expected indentation. ".
						"Add the pipeline section manually:\n%s",
						$env->file, $pipeline_yaml
					);
				}
			}
		} else {
			info(
				"#C{%s} has no prior environment and no gate flags, so no pipeline section was written.",
				$name
			);
		}
	}

	# Stage the environment file when the repository declares a pipeline,
	# and commit it too unless --no-commit is set.
	my %cli_opts_git = %{get_options()};
	if ($pipeline_enabled) {
		my $env_file = $env->file;
		$git->add($git->prefixed($env_file));

		if ($cli_opts_git{'no-commit'}) {
			info "Skipping commit (#C{--no-commit} set); #C{%s} remains staged.", $env_file;
		} else {
			my $message = $cli_opts_git{reason}
				|| "Add environment $name";
			$git->commit($message);

			my $sha = $git->sha('HEAD', short => 1);
			info "#G{Committed} #C{%s} -- %s", $sha // '<unknown>', $message;
			info(
				"#C{%s} reaches its deployment branch when the next ".
				"#C{genesis propagate} run delivers this commit.  The branch ".
				"itself is created by #C{genesis pipeline-apply}.",
				$name
			);
		}
	}

	# Non-fatal: the file is in place, and secrets can be retried or made at deploy.
	my $secrets_ok = eval {
		$env->add_secrets(verbose => 1, import => 1, quiet_if_empty => 1)
	};
	if (!$secrets_ok) {
		my $err = $@ || '';
		$err =~ s/\s+$//;
		warning(
			"Secret generation incomplete for #C{%s}.%s\n".
			"Run #C{genesis add-secrets '%s'} to retry, or secrets will be\n".
			"generated at deploy time.",
			$name,
			$err ? "\n$err" : '',
			$name
		);
	}

	# let the user know
	if ($pipeline_enabled && !$cli_opts_git{'no-commit'} && !$top->manual_pipeline) {
		info(
			"\nNew environment #C{%s} provisioned!\n\n".
			"The pipeline deploys #C{%s} once #C{genesis propagate} has delivered it.\n",
			$env->{name}, $env->{name}
		);
	} elsif ($pipeline_enabled && !$cli_opts_git{'no-commit'}) {
		info(
			"\nNew environment #C{%s} provisioned!\n\n".
			"To deploy, once #C{genesis propagate} has delivered it, switch to its ".
			"deployment branch and run:\n\n".
			"  #C{git checkout '%s'}\n".
			"  #C{genesis deploy '%s'}\n",
			$env->{name}, $top->deployment_slug_for($env->{name}), $env->{name}
		);
	} else {
		info(
			"\nNew environment #C{%s} provisioned!\n\n".
			"To deploy, run this:\n\n".
			"  #C{genesis deploy '%s'}\n",
			$env->{name}, $env->{name}
		);
	}
}

# _assert_clean_index - refuse a commit that would sweep in staged work {{{
#
# A session asserts a clean tree and a clean index, because its abort has to
# discard only what it wrote.  This command discards nothing, and its one real
# risk is a commit that carries somebody else's staged change, so the check is
# on the index alone.  An unstaged edit is left where it is, because it never
# enters the commit and refusing it would protect nothing.
sub _assert_clean_index {
	my ($git) = @_;

	my $status = $git->status;
	my @staged = sort grep {
		# The index column is the first character of the two.  A space
		# means the change is unstaged, and a question mark means the path
		# is untracked.
		substr($status->{$_} // '', 0, 1) !~ /[ ?]/
	} keys %$status;
	return 1 unless @staged;

	bail(
		{exitcode => DATAERR},
		"There are staged changes in this repository, and this command ".
		"makes a commit, so they would be swept into it:\n\n%s\n".
		"Commit them, unstage them with #C{git reset}, or run with ".
		"#C{--no-commit} to stage the environment file and stop there.\n",
		join('', map {"    $_\n"} @staged)
	);
}

# }}}
# _use_vault_for_new - use a vault for new, recording it only if none is {{{
#
# The repository's secrets provider is shared by every environment in it,
# so a vault picked for one new environment is recorded in .genesis/config
# only when the repository has none.  Otherwise it is used for this command
# alone, and the operator is told if the recorded provider differs.
sub _use_vault_for_new {
	my ($top, $vault) = @_;

	unless ($top->has_vault) {
		$top->set_vault(vault => $vault);
		return;
	}

	$top->set_vault(vault => $vault, session_only => 1);
	my $recorded = $top->config->get('secrets_provider');
	my $where = sub {
		my ($url, $namespace) = @_;
		($url = $url // '') =~ s{/+$}{};
		($namespace = $namespace // '') =~ s{^/+|/+$}{}g;
		return $namespace eq '' ? $url : "$url/$namespace";
	};
	my $recorded_at = $where->($recorded->{url}, $recorded->{namespace});
	my $vault_at    = $where->($vault->url, $vault->namespace);
	return if $recorded_at eq $vault_at;

	# A URL can carry a username and password, so each is shown by its
	# scheme, host, and port, with the namespace after it.
	$recorded_at = $where->(Genesis::traced_endpoint($recorded->{url}), $recorded->{namespace});
	$vault_at    = $where->($vault->endpoint, $vault->namespace);

	info(
		"\n#Y{Note:} #C{.genesis/config} was left alone, so the repository's ".
		"secrets provider is still #M{%s} (#C{%s}).  This command uses #M{%s} (#C{%s}).",
		$recorded_at, $recorded->{alias} // q(no alias), $vault_at, $vault->name
	);
	return;
}

# }}}
sub edit {
	option_defaults(
		editor => $ENV{EDITOR} || 'vim',
	);
	my ($name) = @_;
	my $top = Genesis::Top->new('.', no_vault => 1);
	# Can't use load_env because it validates, and we don't care about that here
	my $env = Genesis::Env->new(name => $name, top => $top);

	my $kit_name = $env->params->{kit}{name};
	my $kit_version = $env->params->{kit}{version};
	my $min_genesis_version = $env->params->{genesis}{min_version};
	if (get_options->{kit}) {
		($kit_name,$kit_version) = (get_options->{kit}) =~ m/^([^\/]*)(?:\/(.*))?$/;
	}

	$env->notify("Editing environment file #C{%s}", Cwd::abs_path($env->file) =~ s/^\Q$ENV{HOME}\E/~/r);
	my $kit_id = $kit_name eq 'dev' ? 'dev' : "$kit_name/$kit_version";
	info "[[  - >>based on kit #C{%s}", $kit_id;

	my $editor = get_options->{editor};
	my @cmd = split(/\s+/, $editor);
	$editor = $cmd[0];
	info "[[  - >>using editor #C{%s}%s", $editor, @cmd > 1 ? ", with option(s): ".join(', ', map {"#Y{'$_'}"} @cmd[1..$#cmd]) : '';

	my @warnings = ();
	my $manual_path = '';
	my $use_manual = defined(get_options->{manual}) ? (get_options->{manual} ? 1 : 0) : undef;
	my $prompt_for_kit = 0;

		# Validate Genesis version requirements
	my $version_check = $env->validate_genesis_version_requirements();
	push @warnings, @{$version_check->{warnings}} if @{$version_check->{warnings}};
	push @warnings, @{$version_check->{errors}} if @{$version_check->{errors}};

	bail(
		"Cannot specify #Y{--manual} unless the editor is vi-based (vi,vim,mvim,".
		"nvim,gvim), vscode (code) or emacs: ".
		"Pull request are welcome for other editors."
	) if $use_manual && $editor !~ m/^([gmn]?vim|vi|emacs|code)$/;
	if ($use_manual//1 && $editor =~ m/^([gmn]?vim|vi|emacs|code)$/) {
		if ($kit_name eq 'dev') {
			if (-d $top->path('dev')) {
				$manual_path = $top->path('dev/MANUAL.md');
				if (! -f $manual_path) {
					push @warnings, "Dev kit for environment #C{$name} has no MANUAL.md";
				}
			} else {
				push @warnings, "Dev kit for environment #C{$name} not found - no MANUAL.md available";
			}
		} else {
			my $kit = $top->local_kit_version($kit_name, $kit_version);
			if ($kit) {
				$manual_path = $kit->path('MANUAL.md');
				if (! -f $manual_path) {
					push @warnings, "Kit #C{$kit_name/$kit_version} has no MANUAL.md";
				}
			} else {
				push @warnings, "Kit #C{$kit_name/$kit_version} not found - no MANUAL.md available";
				$prompt_for_kit = 1;
			}
		}
	} else {
		if ($kit_name eq 'dev') {
			push @warnings, "Dev kit for environment #C{$name} not found!"
				unless (-d $top->path('dev'));
		} else {
			my $kit = $top->local_kit_version($kit_name, $kit_version);
			unless ($kit) {
				push @warnings, "Specified kit #C{$kit_name/$kit_version} not found!";
				$prompt_for_kit = 1;
			}
		}
	}
	info "[[  - >>showing kit manual" if $manual_path;

	my @files = ();
	my $show_ancestors = defined(get_options->{ancestors}) ? (get_options->{ancestors} ? 1 : 0) : undef;
	bail(
		"Cannot specify #Y{--include-all-ancestors} unless the editor is vi-based ".
		"(vi,vim,mvim,nvim,gvim) or vscode (code): Pull request are welcome for other editors."
	) if $show_ancestors && $editor !~ m/^([gmn]?vim|vi|code)$/;

	if ($show_ancestors//1 && $editor =~ m/^([gmn]?vim|vi|code)$/) {
		my @ancestors = reverse $env->potential_environment_files;
		shift @ancestors; # remove the current environment file
		@ancestors = grep {-f $_} @ancestors unless $show_ancestors;
		push @files, map {Cwd::abs_path($_)} @ancestors;
		info(
			"[[  - >>including %s hierarchical ancestor files",
			$show_ancestors ? "all" : 'existing'
		) if @ancestors;
	}

	my $replace_kit = undef;
	if (@warnings) {
		warning(
			"\nThe following issues were found with the environment:%s",
			join("", map {"\n[[- >>$_"} @warnings)
		);
		if ($prompt_for_kit && $editor =~ m/^([gmn]?vim|vi)$/) {
			my $local_kits = $top->local_kits;
			my @kit_names = keys %$local_kits;
			my @kit_labels = ();
			my @kits = ();
			for my $kit (@kit_names) {
				my @versions = keys %{$local_kits->{$kit}};
				if (@versions) {
					push @kit_labels, csprintf("---#C{%s-genesis-kit:}---", $kit);
					for my $version (reverse sort by_semver @versions) {
						push @kits, [$kit, $version];
						push @kit_labels, [csprintf("#%s{%s}", ($version =~ /[\.-]rc[\.-]?(\d+)$/) ? 'Y' : 'G',$version), "$kit/$version"];
					}
				}
			}
			my $selection = prompt_for_choice(
				"Would you like to select a local kit and continue?",
				[@kits, 'download','current', 'abort'],
				$kits[0],
				[@kit_labels, '---', csprintf('#g{Download} #C{%s/%s}',$kit_name, $kit_version), csprintf('#y{Keep as-is}'), csprintf('#r{Quit}')]
			) or bail("Aborted by user");

			if ($selection eq 'download') {
				my $kitsig = "$kit_name/$kit_version";
				$env->notify(
					"Attempting to retrieve Genesis kit #M{$kit_name (v$kit_version)}..."
				);
				my ($name,$version,$target) = $top->download_kit($kitsig)
					or bail "Failed to download Genesis Kit #C{$kitsig}";

				$env->notify(
					"Downloaded version #C{$version} of the #C{$name} kit\n",
				);
				$selection = [$name, $version];
				$replace_kit = 0;
			}

			bail("Aborted by user") if $selection eq 'abort';
			if ($selection ne 'current') {
				$replace_kit //= 1;
				($kit_name, $kit_version) = @$selection;
				$manual_path = $top->local_kit_version($kit_name, $kit_version)->path('MANUAL.md');
				$manual_path = '' unless -f $manual_path;
			}
		} else {
			prompt_for_boolean(
				"Continue? [y|n]",
				1
			) or bail("Aborted by user");
		}
	}

	@files = ($top->path($env->file), $manual_path, @files);

	if ($editor =~ m/vim?$/) {
		push @cmd, '-c';
		my $build_opts = 'edit '.shift(@files);
		if ($replace_kit) {
			$build_opts .= ' | %s/\(kit:\(\n  .*$\)*\n  name:\s*\).*/\1'.$kit_name.'/';
			$build_opts .= ' | %s/\(kit:\(\n  .*$\)*\n  version\s*\).*/\1'.$kit_version.'/';
		}
		if (my $manual = shift(@files)) {
			$build_opts .= ' | vsplit '. $manual;
			$build_opts .= ' | wincmd w';
		}
		$build_opts .= ' | split '. $_ for (@files);
		$build_opts .= ' | '.scalar(@files).' wincmd k' if (@files);

		push @cmd, $build_opts;
	} elsif ($editor eq 'code') {
		info(
			"\n[[#Y{Note:} >>VSCode opens files in separate tabs -- drag and drop ".
			"them to split the view if desired."
		) if grep {$_} @files > 1;
		push @cmd, '--wait', '--add','.', grep {$_} @files;
	} elsif ($editor eq 'emacs') {
		push @cmd, '-nw', shift(@files);
		push @cmd, '-f', 'split-window-horizontally', shift(@files), '-f', 'other-window'
			if @files;
	} else {
		push @cmd, shift(@files);
	}

	my ($out, $rc, $err) = run(
		{interactive => 1},
		@cmd
	);

	if ($rc) {
		bail(
			"Failed to edit environment %s",
			$name,
		);
	}
	$env->notify(success => "Environment $name edit completed.\n");
}

sub check {
	command_usage(1) if @_ != 1;

	option_defaults(
		manifest => 1,
	);
	my $env = Genesis::Top->new('.')->load_env($_[0]);
	$env->with_vault() if get_options->{secrets} || get_options->{manifest};

	if (has_option('no-config',1)) {
		$ENV{GENESIS_CONFIG_NO_CHECK}=1;
		bail(
			"Cannot specify --no-config without also specifying --no-manifest"
		) if get_options->{manifest};
	} else {
		my @hooks = qw/check/;
		push(@hooks, 'manifest', 'blueprint') if has_option('manifest',1);
		$env->download_required_configs(@hooks);
	}

	get_options->{$_} //= 0 for qw/secrets stemcells cpis/;

	my $ok = $env->check(
		(map {("check_$_" => has_option($_,1))} qw/manifest secrets stemcells cpis/)
	);
	if ($ok) {
		info "\n[#M{%s}] #G{All Checks Succeeded}", $env->name;
		exit 0;
	} else {
		bail "\n[#M{%s}] #R{PREFLIGHT FAILED}", $env->name;
	}
}

sub list_secrets {
	command_usage(1) if @_ < 1;
	my ($name, @filters) = @_;
	my $env = Genesis::Top
		->new(".")
		->load_env($name)
		->with_vault();

	# TODO: Should we support the missing|invalid|problematic|unused options here?
	my %options = %{get_options()};
	my $plan = $env->secrets_plan(no_validation=>1)->filter(@filters)->autoload;

	my $results = [];
	for my $secret ($plan->secrets) {
		my $path = $options{relative} ? $secret->path :$secret->full_path;
		if ($options{json}) {
			my $json = undef;
			if ($options{verbose}) {
				$json = {
					path => $path,
					type => $secret->type,
					description => scalar($secret->describe),
					source => $secret->source,
				};
				$json->{value} = $secret->value if $options{verbose} > 1;
				$json->{feature} = $secret->feature if $secret->from_kit;
				$json->{var_name} = $secret->var_name if $secret->from_manifest;
			} else {
				$json = $path;
			}
			push @$results, $json;
		} else {
			my $value = $path;
			if ($options{verbose}) {
				$value .= " #C{(".$secret->describe.")}";
				my $source = $secret->source;
				my $descriminator = $source eq 'kit' ? 'feature' : 'var_name';
				my $desc = $secret->$descriminator;
				$value .= " from #m{$source} (#Mi{$descriminator: $desc})";
			}
			push @$results, csprintf($value);
		}
	}
	if ($options{json}) {
		info '';
		my %json_key_order = (
			path => 1,
			type => 2,
			description => 2,
			source => 3,
			feature => 4,
			var_name => 5,
		);

		require "JSON/PP.pm";
		print(
			JSON::PP->new->pretty
			->sort_by(sub {
				my ($a, $b) = ($JSON::PP::a, $JSON::PP::b);
				return ($json_key_order{$a}//999) <=> ($json_key_order{$b}//999) || $a cmp $b;
			})
			->encode($results)
		);
	} else {
		info "\nSecrets in #C{$name}:\n";
		output(join("\n", @$results));
	}

	$env->notify(success => "found ".scalar($plan->secrets)." secrets.\n");

}
# _warn_about_the_version_served - the secrets family's one warning {{{
#
# One vault holds the secrets for both the version of an environment that is
# running and the one that is coming, and the warning about that belongs to
# the secrets family rather than to the deploy, so it has a caller of its own
# beside _warn_about_the_tip and is not folded into it.  All four commands
# need it and each of them holds a loaded environment by the time it has done
# its work, so the two values the warning wants are worked out here rather
# than four times over.
#
# The commit the run served is the one the resolver answered, which is the
# same value the gate switched the tree onto, and undef there means the run
# served the branch tip.  It is asked again rather than carried down from the
# gate, because the gate hands the command nothing and the answer is a
# reading of the same record either way.
#
# The handle comes from Service::Git->new('.'), which memoises one handle per
# repository root, so this is the handle the gate used and not a second one.
# The gate's session is not asked for it: the secrets family opens one only
# where --as-deployed opted in, so a run that named no flag has none and
# reaching through it would die on the run this warning is mostly for.
#
# A deployments directory is not always a repository, and all four commands
# ran in a plain one long before this warning existed.  The warning compares
# two control commits and a directory with no repository holds neither of
# them, so the handle is asked for inside an eval that answers undef there
# and the warning says nothing, which is the guard the gate puts around this
# same call.  It is taken before the commit the run served is resolved, so
# such a run reaches for neither of the two values.  deployed_target needs no
# guard of its own, because it reads a record in the vault rather than
# anything in a repository, and it answers undef before it reads even that
# to every run that named neither of the two deployed-commit flags.
sub _warn_about_the_version_served {
	my ($env, $read) = @_;
	return 0 unless $read;
	return $env->warn_uncertified_secrets_target(@$read);
}

# }}}
# _version_served - read what the secrets family's warning will say, before the command's work {{{
#
# The warning is said after the work, where it is true of what the run
# served, and it rests on the deployment history.  The history is read here,
# ahead of the work, so a vault that will not give it stops the command
# while nothing has been changed.
sub _version_served {
	my ($env) = @_;

	require Service::Git;
	my $git = eval { Service::Git->new('.') } or return undef;

	my $served = scalar Genesis::Commands::deployed_target($env->name, $env->top);
	my $gap;
	return [$served, $git, $gap]
		if eval {$gap = $env->uncertified_secrets_target($served, $git); 1};

	# Only a read that did not finish is worded here.  The error keeps the
	# code its cause earns; UNAVAILABLE is for one that names none.
	my $err = $@;
	die $err unless raised($err) && raised($err)->is_unreadable;
	bail({exitcode => UNAVAILABLE},
		"%s\n\n".
		"The deployment history says which version #C{%s} is running, and ".
		"the secrets commands read it to say whether the secrets they serve ".
		"are for that version.  Nothing was changed.",
		_deploy_unread_reason($err), $env->name
	);
}

# }}}
sub check_secrets {
	command_usage(1) if @_ < 1;
	my ($name,@paths) = @_;

	my $level = delete(get_options->{exists});
	my ($action_desc, $validation_level) = $level
		? (checked => 0)
		: (validated => 1);

	my $env = Genesis::Top
		->new(".")
		->load_env($name)
		->with_vault();
	my $served = _version_served($env);

	my ($results, $msg) = $env->check_secrets(
		paths=>\@paths,
		%{get_options()}
		, validate => $validation_level
	);

	_warn_about_the_version_served($env, $served);

	if ($results->{empty}) {
		if ($msg) {
			$env->notify($msg."\n")
		} else {
			$env->notify(success => "doesn't have any secrets to be $action_desc.\n");
		}
	}

	if ($results->{error}) {
		$env->notify(fatal => "- invalid secrets detected.\n");
		exit 1
	}
	if ($results->{missing}) {
		$env->notify(fatal => "- missing secrets detected.\n");
		exit 1
	}
	if ($results->{warn}) {
		$env->notify(warning => "- all secrets valid, but warnings were encountered.\n");
		exit 0;
	}
	$env->notify(success => "$action_desc secrets successfully!\n");
	exit 0
}

sub add_secrets {
	command_usage(1) if @_ < 1;
	my ($name,@paths) = @_;
	my $env = Genesis::Top
		->new(".")
		->load_env($name)
		->with_vault();
	my $served = _version_served($env);

	my ($results) = $env->add_secrets(paths=>\@paths,%{get_options()});

	_warn_about_the_version_served($env, $served);

	if ($results->{error}) {
		$env->notify(fatal => "- errors encountered while adding secrets");
		exit 1
	}
	my $msg;
	my @warnings = ();
	push(@warnings, 'warnings were encountered') if $results->{warn};
	push(@warnings, 'not all secrets could be imported from CredHub, so were generated instead')
		if $results->{generated};

	if ($results->{ok} || $results->{generated}) {
		$msg = "- all ".($results->{skipped} ? 'missing ':'')."secrets were added";
	} elsif ($results->{imported}) {
		$msg = "- all ".($results->{skipped} ? 'missing ':'')."secrets were imported";
	} elsif ($results->{skipped}) {
		$env->notify(success => "- all secrets already present, nothing to do!\n");
		exit 0;
	} else {
		$env->notify(warning => "- no secrets were added.\n");
		exit 0;
	}

	if (@warnings) {
		$env->notify(warning => "$msg, but ".sentence_join(@warnings)."\n");
	} else {
		$env->notify(success => "$msg successfully!\n");
	}
	exit 0;
}

sub rotate_secrets {
	command_usage(1) if @_ < 1;
	my ($name, @paths) = @_;
	bail(
		"--force option no longer valid. See `genesis rotate-secrets -h` for more details"
	) if get_options->{force};

	get_options->{invalid} = 2 if delete(get_options->{problematic});
	my $env = Genesis::Top
		->new(".")
		->load_env($name)
		->with_vault();
	my $served = _version_served($env);

	my ($results, $msg) = $env->rotate_secrets(paths => \@paths,%{get_options()});

	bail($msg||"User aborted secrets rotation") if $results->{abort};

	_warn_about_the_version_served($env, $served);

	if ($results->{empty}) {
		$env->notify($msg);
		exit 0
	}
	if ($results->{error}) {
		$env->notify(fatal => "- errors encountered while rotating secrets");
		exit 1;
	}
	my @warnings = ();
	push(@warnings, 'some rotations were skipped') if $results->{skipped};
	push(@warnings, 'warnings were encountered') if $results->{warn};
	if ($results->{skipped} && !$results->{ok} && !$results->{warn}) {
		$env->notify(warning => "no secrets were rotated!\n");
	} elsif (@warnings) {
		$env->notify(warning => "$msg, but ".sentence_join(@warnings)."\n");
	} else {
		my $selective = @paths ? 'specified' : 'all';
		$env->notify(success => "$selective $msg successfully!\n");
	}
	exit 0;
}

sub remove_secrets {
	command_usage(1, 'Missing environment name or file') if @_ < 1;
	my %options = %{get_options()};
	$options{invalid} //= 0;
	my ($name, @paths) = @_;
	if ( $options{all}) {
		bail(
			"Cannot specify secret paths when using the --all option."
		) if @paths;
		bail(
			"Cannot use --invalid, --problematic, --interactive or --unused at the same time as the --all option."
		) if $options{problematic} || $options{invalid} || $options{interactive} || $options{unused};
	}
	if ($options{unused}) {
		bail(
			"Cannot specify secret paths or filters when using the --unused option."
		) if @paths;
		bail(
			"Cannot use --invalid or --problematic at the same time as the --unused option."
		) if $options{problematic} || $options{invalid};
	}

	$options{invalid} = 2 if delete($options{problematic});
	$options{invalid} = 3 if delete($options{unused});
	my $env = Genesis::Top
		->new(".")
		->load_env($name)
		->with_vault();
	my $served = _version_served($env);

	my ($results, $msg) = $env->remove_secrets(paths => \@paths,%options);
	if ($results->{abort}) {
		if ($options{invalid} == 3 || $options{interactive}) { # -- unused or interactive can be partially aborted
			bail($msg||"User aborted secrets removal") unless $results->{ok} || $results->{warn} || $results->{error} || $results->{missing};
		} else {
			bail($msg||"User aborted secrets removal");
		}
	}

	_warn_about_the_version_served($env, $served);

	if ($results->{empty} && keys %$results == 1) {
		$env->notify($msg||"No secrets were found to remove");
		exit 0
	}
	if ($results->{error}) {
		$env->notify(fatal => "- errors encountered while removing secrets");
		exit 1;
	}

	my @warnings = ();
	$msg ||= "unused secrets removed" if $options{invalid} == 3;
	push(@warnings, 'some removals were skipped') if $results->{skipped};
	push(@warnings, 'warnings were encountered') if $results->{warn};
	if ($results->{missing} && !$results->{skipped} && !$results->{ok} && !$results->{warn}) {
		$env->notify(success => "no secrets to remove.\n");
	} elsif (($results->{skipped} || $results->{missing}) && !$results->{ok} && !$results->{warn}) {
		$env->notify(warning => "no secrets were removed!\n");
	} elsif (@warnings) {
		$env->notify(warning => "$msg, but ".sentence_join(@warnings)."\n");
	} else {
		my $selective = @paths ? 'specified' : 'all';
		$env->notify(success => "$selective $msg successfully!\n");
	}
	exit 0;
}

sub manifest {
	command_usage(1) if @_ != 1;

	my ($type,$subset) = @{get_options()}{qw(type subset)};

	my $env = Genesis::Top
		->new('.')
		->load_env($_[0])
		->with_vault();

	my %valid_types = $env->manifest_provider->known_types;
	my %valid_subsets = $env->manifest_provider->known_subsets;
	if (get_options->{list}) {
		# Calculate max width for consistent alignment
		my $max_len = ((sort {$b <=> $a} map {length($_ =~ s/_/-/gr)} (keys %valid_types, keys %valid_subsets))[0] || 0) + 2;

		# Format types with descriptions
		my @type_lines = map {
			my $name = $_ =~ s/_/-/gr . ':';
			sprintf("[[  #c{%-*s}>>%s", $max_len, $name, $valid_types{$_})
		} sort keys %valid_types;

		# Format subsets with descriptions
		my @subset_lines = map {
			my $name = $_ =~ s/_/-/gr . ':';
			sprintf("[[  #c{%-*s}>>%s", $max_len, $name, $valid_subsets{$_})
		} sort keys %valid_subsets;

		output(
			"Valid manifest types (defaults to default deployment manifest):\n".
			join("\n", @type_lines).
			"\n\n".
			"Valid subsets (defaults to full contents):\n".
			join("\n", @subset_lines)
		);
		return 1;
	}

	bail(
		"Unknown manifest type %s - use --list option to show valid types",
		$type
	) if ($type && ! in_array($type =~ s/-/_/gr, keys %valid_types));

	bail(
		"Unknown manifest subset %s - use --list option to show valid subsets",
		$subset
	) if ($subset && ! in_array($subset =~ s/-/_/gr, keys %valid_subsets));

	if ($env->use_create_env && scalar(@{$env->configs})) {
		warning(
			"\nThe provided configs will be ignored, as create-env environments do ".
			"not use them:\n[[- >>".join(
				"\n[[- >>", map {"#C{$_}"} (@{$env->configs})
			)
		);
	}

	$type //= 'deployment';
	$type =~ s/-/_/g if $type;
	$subset =~ s/-/_/g if $subset;

	bail(
		"Manifest type %s is not supported by this environment",
		$type
	) unless $env->manifest_provider->can($type);

	my $manifest = $env
		->download_required_configs('blueprint', 'manifest')
		->manifest_provider->$type(notify=>1,subset=>$subset);
	my $content = slurp($manifest->file) =~ s/\s*\z//msr;
	print STDERR "\n";
	# Several manifest types are unredacted, so the manifest goes to stdout
	# and never to a log file.
	output {raw => 1, private => 1}, $content;
}

# _derive_deploy_reason - build a default --reason from the pipeline commit range {{{
#
# Reads the last successful deployment's `git.commit` from exodus and compares
# it to the commit the deploy stands on.  Where the two are equal this is a
# redeploy, and it returns a "Redeploy of <sha>" stub.  Where they differ it
# walks the commits between them and delegates to _format_pipeline_reason to
# produce the audit string.
#
# Returns undef where nothing can be derived, and the caller falls back to
# the operator's reason or the default.  It never stops a deploy.
sub _derive_deploy_reason {
	my ($env, $git) = @_;

	my $env_v = eval { $env->with_vault };
	return undef unless $env_v;

	my $dep = eval { $env_v->deployments->latest_successful };
	my $last_deployed = $dep ? ($dep->lookup('git.commit') || '') : '';

	# What the deploy stands on, which is the commit its record will name.
	# A pipeline task stands detached on the commit it was given, and the
	# branch in its clone can be further on.
	my $head = $git->sha('HEAD');
	return undef unless $head;

	if ($last_deployed && $last_deployed eq $head) {
		return sprintf("Redeploy of %s", $git->sha($head, short => 1));
	}

	my $range = $last_deployed ? "$last_deployed..$head" : $head;

	# Scope the history to commits that actually touched files this env
	# depends on.  Without this filter, multi-deploy repos (e.g. bosh and
	# vault sharing one env branch) would surface propagation markers
	# from sibling deployments whose subjects are irrelevant to the deploy
	# being reasoned about.
	my @dep_files = $env->propagation_files;
	my @lines = eval {
		# Whole messages: a delivery that carries several commits lists them
		# in its body.
		$git->log_subjects($range, limit => 50, paths => \@dep_files, body => 1);
	};
	if ($@) {
		debug "Deriving no deploy reason: the history %s could not be read", $range;
		return undef;
	}

	# The oldest delivery in the range is the first where it sits on the
	# commit the branch was cut with.  Made directly, it says nothing of that
	# itself: its message is the marker, which names control's tip.
	require Genesis::CI::Marker;
	my ($oldest) = grep {defined Genesis::CI::Marker::in_text($_->{message})} reverse @lines;
	if ($oldest) {
		my ($under) = eval { $git->log_subjects("$oldest->{sha}^", limit => 1, body => 1) };
		$oldest->{first} = 1 if $under && Genesis::CI::Marker::is_seed($under->{message});
	}

	return _format_pipeline_reason(
		\@lines,
		sub { $git->sha($_[0], short => 1) },
		sub {
			# Control's commits are not ancestors of a deployment branch, so
			# a clone can hold a delivery and lack the commit it names.
			my ($subject) = eval { $git->log_subjects($_[0], limit => 1, format => '%s') };
			$subject //= '';
			$subject =~ s/\s+$//;
			return length($subject) ? $subject : sprintf('control@%s', substr($_[0], 0, 7));
		},
	);
}

# }}}
# _format_pipeline_reason - pure formatter for the derived deploy reason {{{
#
# Inputs:
#   \@log_lines   (output of `git log --format='%H %s'` for the range)
#   $short_sha    (a callback from sha to abbreviated sha, kept for API
#                  compatibility, and possibly unused)
#   $subject_of   (a callback from sha to the commit subject line)
#
# Reads the propagation marker off each env-branch log line through the one
# reader, flips the control commits it finds into oldest-first order, and
# produces a reason string made up of their subjects (SHAs are omitted
# because exodus already records `git.control_commit`).  For a single
# commit the subject is returned verbatim; for multiple commits a
# bulleted list is produced.  Returns undef if no markers are found.
#
# The lines arrive in git's `%H %s` shape, so the subject begins after the
# commit's own sha.  The reader is anchored to the start of a line, which is
# what keeps a sha named in passing from matching, so the leading field has
# to come off before the marker is at the start of anything.
#
# The line is read as it arrived first and with that field removed second,
# because a caller that hands over the subject alone would otherwise go
# silent: the strip would take the marker's own first word and leave a line
# that reads as carrying nothing.  Both reads are anchored, so the second one
# adds no way for a sha named in passing to match.
#
# An entry may be a commit's whole message instead, as {sha, message}.  A
# delivery made through a pull request carries several control commits and
# lists them in its body, and its subject names the newest alone, so with the
# message to hand every commit it carried is read from it, and control is not
# asked for them.
sub _format_pipeline_reason {
	my ($log_lines, $short_sha, $subject_of) = @_;
	require Genesis::CI::Marker;
	require Genesis::CI::PullRequest;

	# The log is newest first, and the reason reads oldest first.
	my @subjects;
	for my $entry (reverse @{$log_lines || []}) {
		my ($control, @carried);
		if (ref $entry) {
			$control = Genesis::CI::Marker::in_text($entry->{message});
			@carried = Genesis::CI::PullRequest::carried_commits($entry->{message});
		} else {
			(my $subject = $entry) =~ s/\A\S+[ \t]+//;
			$control = Genesis::CI::Marker::in_text($entry)
			        // Genesis::CI::Marker::in_text($subject);
		}
		next unless defined $control;

		push @subjects, @carried
			? (map {
				# Either way a first delivery's message has said so.
				$_->{first} || $_->{squashed}
					? sprintf('First delivery, at: %s', $_->{subject})
					: $_->{subject}
			} @carried)
			: ref($entry) && $entry->{first}
			? sprintf('First delivery, at: %s', $subject_of->($control))
			: $subject_of->($control);
	}
	return undef unless @subjects;

	return $subjects[0] if @subjects == 1;

	return join("\n",
		sprintf("%d commits:", scalar @subjects),
		map { "  - $_" } @subjects,
	);
}

# }}}
# _deploy_branch_action - classify <env>/<type> and act by the class table {{{
#
# The one ref move a deploy is allowed is the fast-forward of a behind branch,
# which moves L toward T and neither creates nor discards a commit.  An ahead
# or diverged branch is refused, because the marker-only reset and the
# hand-commit refusal are the propagate run's and a deploy never discards a
# commit.  A branch R lacks, or one sharing no ancestor with R's, is refused,
# because it has no legitimate origin and a deploy from it would certify a
# commit that is not on R.  A branch with nothing delivered to it is waiting
# on pipeline-apply and the propagation that fills what the apply cut.
# Genesis deletes nothing on any of them.
sub _deploy_branch_action {
	my ($top, $env_name, $git) = @_;

	my $branch = $top->branch_for($env_name);
	my $remote = $top->source_control_remote;
	my $d      = $git->resolve_branch($branch);

	# resolve_branch answers undef when neither ref exists, which is the one
	# case that has no state, so it is read before anything reads a state.
	bail({exitcode => DATAERR},
		"Refusing to deploy.  The environment #C{%s} has no branch on ".
		"#C{%s} or locally, so it is awaiting #C{pipeline-apply}.  A deploy ".
		"certifies the commit of the branch it stands on, and with no branch ".
		"it would deploy from control, certifying a commit no propagation ".
		"routed there.  Run #C{genesis pipeline-apply} to create the branch, ".
		"then #C{genesis propagate}.  Nothing was deployed.",
		$env_name, $remote
	) unless defined $d;

	if ($d->{state} eq 'no-remote') {
		bail({exitcode => DATAERR},
			"Refusing to deploy.  The local branch #C{%s} has no counterpart on ".
			"#C{%s}.  A deployment branch is derived from control and never ".
			"originates locally, so this branch is a legacy checkout or was ".
			"created by hand.  Genesis deletes nothing.  Inspect the branch for ".
			"anything that should live on control and move it there through a ".
			"commit or a pull request, then delete the branch with #C{git branch ".
			"-D %s}, then run #C{genesis pipeline-apply} if the environment ".
			"#C{%s} is meant to exist.  Nothing was deployed.",
			$branch, $remote, $branch, $env_name
		);
	}

	# The three states that would deploy, and the one ref move among them.
	# What the branch carries is not asked here: the pre-flight asks it after
	# this move has been made, because a branch behind a delivery carries the
	# init commit until the fast-forward lands and the answer before it would
	# be an answer about the wrong commit.
	#
	# no-local sits with the other two for the reason the propagate run's own
	# initial state gives: the refresh two steps above materialises the local
	# ref from the tracking ref, so nothing reaches here in that state, and
	# the gate's switch would have created the ref in any case.
	if ($d->{state} eq 'in-sync' || $d->{state} eq 'behind'
			|| $d->{state} eq 'no-local') {
		return {action => 'fast-forward', divergence => $d}
			if $d->{state} eq 'behind';
		return {action => 'proceed', divergence => $d};
	}

	# resolve_branch has no unrelated state: a branch sharing no ancestor
	# with the remote's counts two ways and reads as diverged.  The ancestry
	# question is asked separately, through the one test the propagate run's
	# initial state uses, so the two commands mean the same thing by it.  It
	# is asked here rather than above, because both refs have to exist for
	# git to answer it and only these two states promise that.
	if (!Genesis::CI::Preflight::shares_history($git, $branch, $remote)) {
		bail({exitcode => DATAERR},
			"Refusing to deploy.  The local branch #C{%s} shares no ancestor ".
			"with #C{%s/%s}, which #C{pipeline-apply} created.  The marker-only ".
			"reset never applies across unrelated histories, whatever the local ".
			"commits carry, and Genesis deletes nothing.  Inspect the local ".
			"branch for anything that should live on control and move it there ".
			"through a commit or a pull request, then delete the local branch ".
			"with #C{git branch -D %s}, then run #C{genesis propagate} again.  ".
			"Nothing was deployed.",
			$branch, $remote, $branch, $branch
		);
	}

	# Two states share this refusal and they read differently, so the verb
	# comes off the state rather than the state's own name being read as one.
	# Both counts carry their noun, because a number with no noun beside it
	# is a number an operator has to guess the unit of.
	bail({exitcode => DATAERR},
		"Refusing to deploy.  The branch #C{%s} %s.  A deploy never discards ".
		"a commit, so run #C{genesis propagate}, which resets a marker-only ".
		"commit and refuses a hand commit by name.  Nothing was deployed.",
		$branch,
		$d->{state} eq 'diverged'
			? sprintf("has diverged from #C{%s/%s}, standing %s ahead of it ".
			          "and %s behind", $remote, $branch,
			          count_nouns($d->{ahead}, 'commit'),
			          count_nouns($d->{behind}, 'commit'))
			: sprintf("is ahead of #C{%s/%s} by %s", $remote, $branch,
			          count_nouns($d->{ahead}, 'commit'))
	);
}

# }}}
# _warn_control_position - say where the local control stands against T {{{
sub _warn_control_position {
	my ($top, $div, $branch) = @_;
	return unless $div && ($div->{ahead} || $div->{behind});
	my $control = $top->control_branch;
	my $theirs  = sprintf('%s/%s', $top->source_control_remote, $control);

	my @said;
	push @said, sprintf("The local #C{%s} has %s not on #C{%s}, which reach ".
		"#C{%s} only once they are pushed and propagated.", $control,
		count_nouns($div->{ahead}, 'commit'), $theirs, $branch) if $div->{ahead};
	push @said, sprintf("The local #C{%s} lacks %s that #C{%s} has; pull it to ".
		"see the pipeline in effect.", $control,
		count_nouns($div->{behind}, 'commit'), $theirs) if $div->{behind};
	warning("%s  This deploy delivers from #C{%s}, which neither changes.",
		join('  ', @said), $branch);
}

# }}}
# _deploy_preflight - the deploy's pre-flight, in order {{{
sub _deploy_preflight {
	my ($top, $env_name, $options) = @_;

	require Service::Git;
	my $git = Service::Git->new('.');

	# Derived as the gate derives it, once, for everything below.
	(my $name = $env_name) =~ s{^.*/}{};
	$name =~ s/\.ya?ml$//;
	my $branch = $top->branch_for($name);

	# The commit this run is about, for step 5 and step 8's notice.
	my $target = Genesis::Commands::deployed_target($name, $top);

	# 1.  The one refresh, control included.
	my $refreshed = $top->fetch_pipeline_envs($git,
		command => "$env_name deploy",
		action  => 'deploy',
		outcome => 'Nothing was deployed.');

	# 2.  Control, refused only where it leaves nothing to read.  The gate's
	# session has already left the branch the operator ran this from, which
	# is the one a refusal for a missing control has to name.
	my $began = Genesis::Commands::branch_session();
	my $control_state = Genesis::CI::Preflight::require_control($top, $git,
		refreshed     => $refreshed,
		action        => 'deploy',
		outcome       => 'Nothing was deployed.',
		on_divergence => 'report',
		($began ? (stood_on => $began->origin->{branch}) : ()));
	info("  #Gi{%s}", $_) for @{$control_state->{events}};
	_warn_control_position($top, $control_state->{divergence}, $branch);

	# 3.  A clean tree where the gate opened no session; standing on the
	# branch is exempt, so an edit can be deployed in place.
	my $session = Genesis::Commands::branch_session();
	if (!$session && ($git->current_branch // '') ne $branch) {
		unless ($git->is_clean) {
			# Required here: the arm with no deployment branch skips the gate's load.
			require Service::Git::Session;
			my $modified = Service::Git::Session::modified_paths_of($git);
			bail(
				"Working tree has uncommitted changes.  Commit or stash them\n".
				"before deploying:\n%s",
				join("", map {"  - $_\n"} @$modified)
			);
		}
	}

	# 4.  What the branch is, and the one move its class allows, made only
	# where the deploy stands on it.
	my $on_branch = ($git->current_branch // '') eq $branch;
	my $action    = _deploy_branch_action($top, $name, $git);
	if ($action->{action} eq 'fast-forward' && $on_branch) {
		# The remote is named the way the classification named it, so the
		# move is made against the ref the class was read from.
		my $remote = $top->source_control_remote;
		info "Fast-forwarding #C{%s} to #C{%s/%s}...", $branch, $remote, $branch;
		$git->pull_ff_only($branch);
	}

	# 5.  What the branch carries, asked after the move; a resolved target
	# stands on the branch's history, detached, rather than on its name.
	unless (($on_branch || defined($target))
			&& Genesis::Commands::branch_carries_repository($top, $git, $branch)) {
		my $remote = $top->source_control_remote;

		bail({exitcode => DATAERR},
			"Refusing to deploy.  The branch #C{%s} carries no repository as ".
			"this clone holds it, and it stands %s behind #C{%s/%s}, so a ".
			"delivery has been made and this clone has not pulled it.  Nothing ".
			"was switched onto, because there is no deployment root on the ".
			"branch to read, and a deploy from here would read control and ".
			"record the branch.  Bring the branch up to its counterpart with ".
			"#C{git fetch %s %s:%s}, then deploy again.  Nothing was deployed.",
			$branch, count_nouns($action->{divergence}{behind}, 'commit'),
			$remote, $branch, $remote, $branch, $branch
		) if $action->{divergence}{state} eq 'behind';

		bail({exitcode => DATAERR},
			"Refusing to deploy.  The branch #C{%s} carries no repository, so ".
			"nothing has been delivered to the environment #C{%s} that a deploy ".
			"could read.  A deploy certifies the commit of the branch it stands ".
			"on, and from a branch carrying only what #C{pipeline-apply} cut it ".
			"would deploy from control, certifying a commit no propagation routed ".
			"there.  The branch is #C{genesis pipeline-apply}'s to create and ".
			"#C{genesis propagate}'s to fill, so run #C{genesis propagate} to ".
			"deliver control to it.  Nothing was deployed.",
			$branch, $name
		);
	}

	# 6.  The predecessor, control's, its record read once for the
	# walk.  Nothing refuses on it: propagation's hold orders delivery.
	my $bare         = Genesis::Env->bare($name, $top);
	my $prior        = $top->pipeline_topology->{parent_of}{$name} // '';
	my $prior_record = _deploy_reading(sub { _prior_env_record($bare, $prior) });

	# 7.  The provider gate, the last refusal of ours; -y never answers it.
	Genesis::CI::Preflight::assert_provider_gate($top, $options,
		owns        => 'deploys of this environment',
		outcome     => 'Nothing was deployed.',
		acknowledge => 'I accept the risk');

	# 8.  Which commit this run is about, before the warnings about the tip.
	if (defined $target) {
		info(
			"\nRedeploying #C{%s} at its deployed commit #C{%s}, which is what ".
			"it is running, rather than the tip of #C{%s}.",
			$name, $target, $branch
		);
	}

	# 9 to 12.  The four warnings, through _warn_about_the_tip, fed by the
	# propagate run's own walk read-only.  A record they read that the vault
	# will not give stops the deploy here, before anything is deployed.
	if (defined(my $unread = _unread_applied_record($top))) {
		_deploy_stop_unread($unread, sprintf(
			"Could not read the applied record at #C{%s}: ",
			$top->applied_record_path
		));
	}

	require Genesis::CI::Walk;
	# The predecessor's record was read once above, so the walk takes it
	# rather than reading it a second time.
	my $walk = Genesis::CI::Walk::plan($top,
		git       => $git,
		scope     => [$name],
		branches  => {$name => {branch => $branch}},
		certified => $prior ? {
			$prior => Genesis::CI::Walk::certified_from_record($prior_record)
		} : {},
	);
	# Asked about one environment, so an empty answer is a bug, not "nothing due".
	my ($due_record) = @{$walk->{environments} || []};
	bug("The walk answered no environment for #C{%s}.", $name)
		unless $due_record;

	# The walk answers a record of this environment it could not read as a
	# state, so that a run over many environments fails only that one.  A
	# deploy is about that one.
	_deploy_stop_unread($due_record->{error}, undef, $due_record->{exit_code})
		if ((($due_record->{certified} || {})->{state}) // '') eq 'unreadable';

	my $tip = _deploy_reading(sub {
		_warn_about_the_tip($top, $name, $git,
			bare   => $bare,
			record => $due_record,
			target => $target,
		)
	});

	# The one prompt --yes answers, asked once every warning has printed.
	_confirm_commits_due($name, $tip->{due}, $options);

	return {
		git     => $git,
		branch  => $branch,
		session => $session,
		action  => $action,
		bare    => $bare,
		target  => $target,
		prior   => $prior_record,
		due     => $tip->{due},
		drifted => $tip->{drifted},
	};
}

# }}}
# redeploy_wanted - is this run a redeploy {{{
#
# The deployed commit is selected once on the deploy, so the question "is this
# a redeploy" has one answer and wants one reader.  Four spellings of one
# question are four chances for them to drift apart.
#
# A caller with no options hash omits the second argument and the command line
# is asked, which answers the flag as the operator typed it.  A caller holding
# the deploy's own options hash passes it and the answer is read from that
# hash's redeploy key instead.  The two arms no longer answer quite the same
# question.  The deploy writes the commit its pre-flight resolved into that
# key before anything downstream reads it, so the hash arm answers whether
# this run resolved a deployed commit, and a --redeploy that resolved none is
# answered no by it.  That is the fact the hand-off turns on, and two callers
# in this module read it, _recreate_wanted for the repository's redeploy-only
# setting and _propagate_after_deploy for whether to spawn the child at all.
#
# The root is taken and not read.  It comes first so that this reads like the
# other questions the deploy asks of a run, and so that a later step can let a
# repository setting answer the question without rewriting every call site.
sub redeploy_wanted {
	my ($top, $options) = @_;
	return $options->{redeploy} ? 1 : 0 if ref($options) eq 'HASH';
	return has_option('redeploy') ? 1 : 0;
}

# }}}
# _recreate_wanted - true when this run should pass --recreate to BOSH {{{
#
# The operator's own --recreate always wins, and this only adds the flag where
# the repository asked for it.  The key applies to the CLI's --redeploy as
# well as to the pipeline's own redeploy job, because the two are one path.
sub _recreate_wanted {
	my ($top, $options) = @_;
	return 1 if $options->{recreate};

	my $setting = $top->recreate_on_deploy;
	return 1 if $setting eq 'always';
	return 1 if $setting eq 'redeploy-only' && redeploy_wanted($top, $options);
	return 0;
}

# }}}
# _propagate_after_deploy - does this deploy hand off to the child? {{{
#
# The child is spawned under the manual provider alone, and the command asks
# $top->manual_pipeline rather than reading a key, so an absent provider key
# reads as the manual default.  A redeploy withholds the child, because it
# deploys the deployed commit and certifies nothing, and the question is asked
# through redeploy_wanted so that the tree carries one reader of it.
# --no-propagate is the one flag that withholds the child and nothing else.
#
# The options hash it is handed is the deploy's own, whose redeploy key the
# deploy wrote from the commit its pre-flight resolved, so the fact read here
# is the resolved target and not the flag the operator typed.  That is the
# same fact the pre-flight's warnings and the hand-off's condition are keyed
# on, and a --redeploy that resolved no commit is a plain deploy to all three.
sub _propagate_after_deploy {
	my ($env, $options) = @_;
	return 0 unless $env->top->manual_pipeline;
	return 0 if redeploy_wanted($env->top, $options);
	return 0 if $options->{'no-propagate'};
	return 1;
}

# }}}
# _spawn_propagate_child - run genesis propagate after the deploy {{{
#
# The propagation is a separate process, and it is given the one run with no
# argument and no option.  The deploy's session has already finished when we
# get here, so there is nothing to check out, the child's own first switch
# takes the switch lock, and nothing is passed to it.
#
# Standard input comes from /dev/null rather than being inherited, because the
# child would otherwise hold this terminal and the publish confirmation is
# asked wherever one is present, so an interactive deploy would stop on a
# question about a branch the operator never asked about.  Closing it covers
# every prompt the run may grow later without each one having to test a flag.
#
# The redirect is made by reopening STDIN in place, with the handle it
# replaces saved aside and put back afterwards, and not by localising
# the glob first.  A local *STDIN gives the open a fresh glob, so the
# open takes the lowest free descriptor rather than descriptor zero,
# which is still held by the handle the local put out of the way.  The
# parent then reads /dev/null and the child, which inherits descriptors
# and not globs, is handed the very terminal this is here to keep from
# it.  Reopening in place moves descriptor zero itself, which is what
# the child inherits, and the saved dup puts the operator's own
# standard input back for whatever the deploy does after this returns.
sub _spawn_propagate_child {
	my ($env) = @_;

	# The notice names the hand-off rather than the propagation, because the
	# child's own first line opens "Propagating from" as well, with a branch
	# after it where this one has an environment.  Said the same way, the two
	# read as one sentence repeated about two different things, and nothing
	# on either line told the operator that the second process is this one's
	# child.
	$env->notify("Handing off to #C{genesis propagate} after #C{%s}...",
		$env->name);

	my $bin = $ENV{GENESIS_CALLBACK_BIN} || 'genesis';
	my @cmd = ($bin, 'propagate');

	my $rc = do {
		open(my $inherited, '<&', \*STDIN)
			or die "Cannot save standard input for the propagate child: $!\n";
		unless (open(STDIN, '<', '/dev/null')) {
			# Perl closed descriptor zero before the reopen it could not
			# make, so the saved handle goes back before we say anything.
			# Where nothing catches this the process is ending anyway, but
			# where something does, a deploy carrying on with no standard
			# input at all is worse than the failure being reported.
			my $why = $!;
			open(STDIN, '<&', $inherited);
			die "Cannot open /dev/null for the propagate child: $why\n";
		}
		system(@cmd);
		my $status = $? >> 8;
		open(STDIN, '<&', $inherited)
			or die "Cannot restore standard input after the propagate child: $!\n";
		close $inherited;
		$status;
	};

	# The deploy stands whatever the child did, so the warning says both
	# things, and the retry it names is the bare run, because one propagate
	# run walks control for every environment and an argument naming this one
	# would say something the command no longer takes.
	#
	# What it does not say is that nothing downstream moved.  The publish
	# takes one branch at a time and a run refused on the third of three
	# exits non-zero with two already delivered, so the promise the
	# operator is given is the level-triggered one, which holds either way.
	warning(
		"Propagation failed (rc=%d).  Deploy itself succeeded and is\n".
		"complete, and the next propagate run carries whatever this one\n".
		"did not.\n\n".
		"Run #C{genesis propagate} to retry it.",
		$rc
	) if $rc != 0;

	return $rc;
}

# }}}
# deploy_redacts - the deploy's default for --redact {{{
sub deploy_redacts {
	my (%known) = @_;
	return 0 if ($ENV{CI_NO_REDACT} // '') =~ /^(1|true)$/i;
	if ($ENV{GENESIS_PIPELINE_TASK}) {
		# A Concourse task is given a terminal, and its log is not the
		# operator's: it redacts unless the manifest is entombed, which is not
		# known until the environment is loaded.
		return undef unless defined $known{manifest};
		my $entombed = qr/^(?:entombed|vaultified_entombed)$/;
		return 1 unless $known{manifest} =~ $entombed;
		# bosh's diff shows the deployed manifest too, so that one has to be
		# entombed as well, and one of unknown type is taken to hold values.
		#Asked for last: it costs a read of the deployment history.
		my $was = ref($known{deployed}) eq 'CODE' ? $known{deployed}->() : $known{deployed};
		return ($was // '') =~ $entombed ? 0 : 1;
	}
	return ($known{terminal} // -t STDOUT) ? 0 : 1;
}

# }}}
# pending_changes - what deploying the branch would change, read-only {{{
sub pending_changes {
	# Redacted at a terminal too, unlike the deploy: the command is a read,
	# and its log can be a public pipeline's.
	option_defaults(redact => !(($ENV{CI_NO_REDACT} // '') =~ /^(1|true)$/i));
	command_usage(1) if @_ != 1;

	my ($name) = @_;
	my $opts = get_options;
	my $file = $opts->{'summary-file'};
	require Genesis::Env::PendingChanges;
	my $report;
	my $ok = eval {
		my $env = Genesis::Top->new('.')->load_env($name)->with_vault();
		$report = Genesis::Env::PendingChanges->new($env,
			redact       => $opts->{redact},
			verbose      => $opts->{verbose},
			summary_file => $file,
		);
		$report->report;
		1;
	};
	unless ($ok) {
		# The notify job's failure message sends the summary file, so it says
		# why on every outcome this run reaches.
		my $err = $@;
		require Genesis::CI::Walk;
		mkfile_or_fail($file, "The changes could not be determined: ".
			Genesis::CI::Walk::_load_error($err)."\n") if defined $file;
		die $err;
	}
	# A secret only an operator can provide blocks the deploy, and the notify
	# job failing on it keeps the deploy from being offered.
	return $report->blocked ? Genesis::Exit::CONFIG : 0;
}

# }}}
# _refuse_unfixable_secrets - stop a deploy before it writes a secret it cannot complete {{{
#
# Fixing generates and rotates, so what it cannot supply is refused first
# rather than at the render, after the others are written.  A missing
# reference no known secret writes has no one to ask for it, at a terminal
# or off one; a user-provided secret is asked for at a terminal.
sub _refuse_unfixable_secrets {
	my ($env) = @_;
	my $fixes = $env->secret_fixes;

	my @unknown = @{$fixes->{unknown} || []};
	my $one = @unknown == 1;
	bail(
		{exitcode => Genesis::Exit::CONFIG},
		"Refusing to deploy #C{%s}: the manifest references %s that no known secret ".
		"writes, and the vault holds no value for %s.\n\n%s\n\n".
		"Correct %s, or set %s in the vault, then deploy again.  Nothing was changed.",
		$env->name, count_nouns(scalar(@unknown), 'secret path'), $one ? 'it' : 'them',
		join("\n", map {sprintf("[[  - >>#C{%s}: #R{%s path}: %s", $_->{path}, $_->{kind}, $_->{prompt})} @unknown),
		$one ? 'the reference' : 'the references', $one ? 'its value' : 'their values'
	) if @unknown;

	return if in_controlling_terminal;
	my @provide = @{$fixes->{provide} || []};
	$one = @provide == 1;
	bail(
		{exitcode => Genesis::Exit::CONFIG},
		"Refusing to deploy #C{%s}: %s, and only an operator can set %s.\n\n%s\n\n".
		"Set %s with #C{genesis %s add-secrets} at a terminal, then deploy again.  ".
		"Nothing was changed.",
		$env->name, count_nouns(scalar(@provide), 'user-provided secret').' '.($one ? 'is' : 'are').' missing or invalid',
		$one ? 'it' : 'them',
		join("\n", map {sprintf("[[  - >>#C{%s} (%s): %s", $_->{path}, $_->{why}, $_->{prompt} // '')} @provide),
		$one ? 'it' : 'them', $env->name
	) if @provide;
	return;
}

# }}}
sub deploy {
	option_defaults(
		redact   => deploy_redacts(),
		reactions => 1,
	);
	command_usage(1) if @_ < 1 || @_ > 2;
	my ($env_name, $reason) = @_;

	my %options = %{get_options()};
	my @invalid_create_env_opts = grep {$options{$_}} (qw/fix fix-stemcells/);

	# The pre-flight reads run on the environment's own branch, because the
	# cloud-config download, the manifest viability check, the secret checks,
	# and the stemcell checks all read the files that branch carries.  The
	# switch belongs to the branch class rather than to the command, so by the
	# time this runs the gate has already opened the session, asserted a clean
	# tree and index as is_clean means it, taken the switch lock, and stood
	# the working tree on <env>/<type>.
	#
	# Top is therefore the one built on that branch and is never rebuilt
	# from '.' partway through.  A root rebuilt after a checkout is a root
	# built out of whatever the checkout left behind, which is how a deploy
	# the checkout had moved out from under came to report a repository that
	# is not there rather than the problem in front of it.
	my $top = Genesis::Top->new('.');

	# A pipeline the configuration has disowned is one that is still live,
	# still watching its branches, and still deploying, and the propagate run
	# has always refused it.  A deploy is about to read what is already there
	# rather than write to it, and an operator mid-teardown has a reason to be
	# here, so it warns and carries on; inside the pipeline's own job it
	# refuses, because nobody there reads a warning.
	#
	# It sits ahead of the block below rather than inside it, because the
	# state it answers for is a repository whose pipeline.enabled reads
	# false.  Every pipeline read below is guarded on that key being true,
	# so a check made there could never see the one state it exists to see.
	#
	# The record it answers is not bound here.  It is read again beside the
	# provider type, in the pre-flight that owns the order, and a lexical
	# nothing reads is a lexical a reader has to go looking for.
	Genesis::CI::Preflight::assert_not_disowned($top,
		command => "$env_name deploy",
		outcome => 'Nothing was deployed.',
		in_job  => 'A job never deploys what its own configuration disowns.',
		locally => 'warn');

	# Everything a pipeline deploy asks before it deploys, in the one place
	# that owns the order.  What it settled is held here rather than unpacked,
	# because the session in it is what the post-deploy commit is made inside
	# and the steps after this one read what the classification decided.
	my $preflight;
	my $pipeline_git;
	my $pipeline_branch;
	if ($top->pipeline_enabled) {
		$preflight = _deploy_preflight($top, $env_name, \%options);
		($pipeline_git, $pipeline_branch) = @{$preflight}{qw/git branch/};
	}

	$options{'disable-reactions'} = ! delete($options{reactions});

	# What the hand-off reads is the commit this run resolved, not the flag.
	# A --redeploy of an environment that has never deployed successfully
	# resolves nothing, deploys the tip, and hears both warnings about it, so
	# it is an ordinary deploy in every way that matters and it hands off to a
	# child like one.  The pre-flight resolved the target once and carries it
	# here, and the answer travels down with the rest of the options as a
	# fact.  Genesis::Env imports current_command and known_commands from
	# Genesis::Commands and cannot ask for an option itself, so what it gets
	# is an answer rather than a second place to ask.
	$options{redeploy} = ($preflight && defined $preflight->{target}) ? 1 : 0;
	my $env = $top->load_env($env_name)->with_vault()->with_bosh();

	# Everything a pipeline deploy asks, it asks in the pre-flight above.  The
	# last check to leave here was the warning about deploying by hand what a
	# pipeline manages, which spoke only where a predecessor was named, said
	# nothing about the locks it was warning of, and put its question behind
	# --yes.  The provider gate replaces it.  It refuses rather than warns, it
	# asks for an acknowledgement --yes cannot answer, and it is asked before
	# the environment is loaded rather than after.
	#
	# --pull is gone with --no-fetch.  It was a second source of truth beside
	# the refresh, because the operator chose whether the branch was brought
	# up to date, and a deploy that skipped the pull read a branch nobody had
	# moved.  The refresh above is now the one way the branch gets current,
	# and the two private subs this block was the last caller of are gone.

	my $deployment_files = $env->deployment_cache_path_lookup('existing');
	if (scalar(keys %$deployment_files)) {
		# TODO: Support the --resume option here, to resume a previous deployment.
		#       This will have to use a step file that indicates the last step
		#       that was completed, and then resume from there, if possible.
		if ($options{clear}) {
			$env->deployment_cache_clear;
		} else {
			my $cache_dir = $env->deployment_cache_dir;
			my $file_list = join("\n", map {
				sprintf("[[  - >>%s", basename($_))
			} sort values %$deployment_files);
			warning(
				"\nThere are cached deployment files in #C{%s} from the previous failed or interrupted deployment:\n%s%s",
				$cache_dir, $file_list,
				$deployment_files->{state}
					? "\n\n[[#Yr{IMPORTANT:} >>The cached files contain a state file.  ".
					"Genesis already kept the state of the failed attempt and will ".
					"deploy from it, so clearing the cache loses nothing on its own.  ".
					"This copy matters when the attempt was interrupted before Genesis ".
					"could keep it, or when the state has to be edited by hand.  Copy ".
					"it somewhere safe first, then pass it back with the ".
					"--STATE-FILE-PATH option."
					: ""
			);
			if (!$options{yes} && in_controlling_terminal()) {
				# Ask the user if they want to clear the cache directory
				prompt_for_boolean(
					"Do you want to clear the cache directory and start a new deployment? [y|n]",
					0
				) || bail("Aborted by user");

				$env->notify("Clearing deployment cache files...");
				$env->deployment_cache_clear;
			} else {
				bail(
					"\nCowardly refusing to clear deployment cache files in #C{%s} ".
					"without user confirmation.\n\n".
					"Use the #Y{--clear} option to clear them, or run the command ".
					"without the #Y{--yes} option in an interactive terminal to be ".
					"prompted.",
					$cache_dir
				);
			}
		}
	}

	# Derive a default reason from the pipeline commit range when the
	# env is on a pipeline branch and no --reason was supplied.
	if (!defined($reason) && $pipeline_git && $pipeline_branch) {
		if (my $derived = _derive_deploy_reason($env, $pipeline_git)) {
			$reason = $derived;
			$env->notify("derived deploy reason from pipeline history:\n%s", $reason);
		}
	}

	# Check if the user is compelled to provide a reason for the deployment
	if (my $min_size = $env->deployment_change_reason_required_size_policy) {
		# TODO: Maybe prompt for a reason if it wasn't provided
		bail(
			"Cannot deploy environment #C{%s} without a reason (minimum length is %d characters).\n".
			"Please provide a reason after any options on the command line",
			$env->name, $min_size
		) unless length($reason//'') >= $min_size;
	}
	$reason //= 'unknown'; # if not provided or required, use 'unknown' as the reason

	if (scalar(grep {$_} ($options{fix}, $options{recreate}, $options{'dry-run'})) > 1) {
		command_usage(1,"Can only specify one of --dry-run, --fix or --recreate");
	}

	# The repository's own answer is folded in below that guard rather than
	# above it.  The guard is about what the operator asked for, and a
	# repository setting is not that, so a value folded in above it would
	# refuse every dry run in a repository set to always.
	$options{recreate} = _recreate_wanted($top, \%options);

	my $noprompt = $options{yes} // 0;
	$ENV{BOSH_NON_INTERACTIVE} = 'true' if $noprompt;
	my $dryrun = $options{'dry-run'} // 0;

	bail(
		"The following options cannot be specified for #M{create-env}: %s",
		join(", ", @invalid_create_env_opts)
	) if $env->use_create_env && @invalid_create_env_opts;

	if (delete $options{'fix-checks'}) {
		$options{'fix-stemcells'} = 1 unless $env->use_create_env;
		$options{'fix-secrets'} = 1;
	}

	info "\nPreparing to deploy #C{%s}:\n  - based on kit #c{%s}\n  - using Genesis #c{%s}%s",
		$env->name, $env->kit->id, $Genesis::VERSION,
		_format_deploy_feature_opt_in($env);
	if ($pipeline_branch) {
		info "  - from branch #c{%s}", $pipeline_branch;
	}
	if ($env->use_create_env) {
		info "  - as a #M{create-env} deployment.";
	} else {
		info "  - to '#M{%s}' BOSH director at #c{%s}.", $env->bosh->{alias}, Genesis::traced_endpoint($env->bosh->{url});
	}
	# Name the environment's IaaS and scale, where it has either
	my $target = _format_deploy_target($env->scale, $env->iaas);
	info("%s", $target) if defined($target);
	info "";

	# Check if the kit supports the environment's IaaS
	if (my $supported_iaas = $env->kit->metadata('supports')) {
		bail(
			"Genesis kit #C{%s} does not support the IaaS type #C{%s} - ".
			"you will need to use a different kit/version.",
			$env->kit->id, $env->iaas
		) unless in_array($env->iaas, @$supported_iaas);
	}

	my ($cloud_config, $network_map, $cpi_config, $credhub_secrets, $cpi_err) = ();
	my $ok = 1;
	if (! $env->use_create_env) {
		# TODO: refactor to clean this up a bit

		# CPI config management is an OCFP concern.  Non-OCFP envs have
		# CPI config managed externally (typically via the director's
		# cloud-config), so skip the check/fix and the default-CPI notify.
		if ($env->is_ocfp) {
			if ($env->cpi_enabled) {
				if ($env->has_hook('cpi-config')) {
					$env->notify("checking CPI config for #C{%s} deployment...", $env->name); #FIXME: move this into the _check_cpi_config method
					my $check_result = $env->_check_cpi_config();

					bail(
						"Cannot provide the required CPI config: %s",
						$check_result->{msg}
					) if $check_result->{fatal}; # Should we just set a flag instead, and skip to next check?

					if ($check_result->{state} ne 'ok') {
						if ($dryrun) {
							dryrun(
								"CPI config check failed: %s\n\nThis would be fixed if not in dry-run mode.",
								$check_result->{msg}
							);
						} else {
							# Just going to force the fix for now
							my $fix_result = $env->_fix_cpi_config(
								$check_result->{state},
								$check_result->{fix_data},
								noprompt => 1,
							);
							bail(
								"Could not update required CPI config: %s",
								$fix_result->{msg}
							) unless $fix_result->{result} eq 'ok';
						}
					}
				}
			} else {
				# Use the cpi config provided by the director (via exodus data)
				$env->notify(
					"Using %s CPI config from #M{%s} BOSH director...",
					scalar $env->director_exodus_lookup('default_cpi_config','default'),
					$env->bosh->{alias}
				);
			}
		}

		if ($env->can_build_cloud_configs) {
			# Refactor this to use _check_cloud_config and _fix_cloud_config like the cpi stuff above
			if ($env->has_hook('cloud-config')) {
				$env->notify("checking cloud configs for #C{%s} deployment...", $env->name);

				# The cloud config synthesis reads the network claims on the
				# director and a real deploy rewrites them, so the deploy holds
				# the network claims lock from here until the claims are
				# submitted.  A dry run only reads, so it takes no lock.
				_deploy_under_network_claims_lock($env, sub {
					($cloud_config, $network_map) = $env->run_hook('cloud-config');

					# TODO: Support multiple cloud configs
					my $cloud_config_name = $env->name.'.'.$env->type;
					my $cloud_config_dir = $env->workpath('cloud-configs');
					my $diff_dir = $env->workpath('cloud-config-diffs');
					my $new_path = "$cloud_config_dir/${cloud_config_name}.yml";
					my $new_path_diff = "$diff_dir/${cloud_config_name}.yml";
					my $uploaded;
					info "[[  - >>cloud config synthesized.";

					# Wrap this in an eval block to ensure the lock is cleared on error
					mkdir($cloud_config_dir) unless -d $cloud_config_dir;
					mkdir($diff_dir) unless -d $diff_dir;
					mkfile_or_fail($new_path, 0644, $cloud_config);
					my ($out, $rc, $err) = run(
						{on_success => 'reveal', on_failure => 'conceal'},
						'spruce merge --skip-eval $1 > $2',$new_path,$new_path_diff
					);
					bail Genesis::failure_detail('conceal', $err, $out),
						"Error generating cloud config for diff: spruce exited %d (%s)", $rc, Genesis::failure_kind($err, $out) if $rc;
					info "[[  - >>checking for existing cloud config on #M{%s} BOSH director...", $env->bosh->{alias};
					if ($env->bosh->has_config('cloud',$cloud_config_name)) {
						my $old_path = "$cloud_config_dir/current-${cloud_config_name}.yml";
						info "[[  - >>comparing generated cloud config with existing cloud config...";
						$env->bosh->download_configs($old_path,'cloud',$cloud_config_name);
						my $out = _deploy_cloud_config_diff($old_path, $new_path_diff);
						if ($out) {
							_deploy_show_cloud_config_diff($old_path, $new_path_diff, $out);
							if ($dryrun) {
								_deploy_dryrun_cloud_config_warning($env, $cloud_config_name, 'outdated');
								dryrun(
									"Cloud config check failed: cloud config #C{%s} differs from the ".
									"director's copy, as shown above.\n\nThis would be fixed if not in ".
									"dry-run mode.",
									$cloud_config_name
								);
							} else {
								_deploy_confirm(
									"Upload the new cloud config to the BOSH director ('no' will cancel deploy)? [y|n]",
									yes => $options{yes}, default => 1
								) or bail "Aborted by user!";
								$uploaded = _deploy_upload_cloud_config($env, $new_path, $cloud_config_name);
								info "[[  - >>cloud config for #C{%s} deployment has been updated.\n", $env->name;
							}
						} else {
							info "[[  - >>no changes required in cloud config; proceeding with deploy.\n";
						}
					} elsif ($dryrun) {
						_deploy_dryrun_cloud_config_warning($env, $cloud_config_name, 'missing');
						_deploy_show_missing_cloud_config($cloud_config_name, $new_path_diff);
					} else {
						$uploaded = _deploy_upload_cloud_config($env, $new_path, $cloud_config_name);
						info "[[  - >>cloud config for #C{%s} deployment has been created.\n", $env->name;
					}

					# The CPI step may already have downloaded the cloud configs, all
					# of them or a named one the kit requires, and built the manifest
					# against them.  The download below skips a config that is already
					# registered, so read each again and drop any manifest built from
					# the old ones.  A named config registered by the download of them
					# all shares its file and is read again with it, and a name with
					# no file, like the cloud-config hook's SUBTYPE, isn't a config.
					if ($uploaded) {
						my $all = $env->config_file('cloud');
						my @cloud = grep {
							my (undef, $name) = split('@', $_, 2);
							!(defined($name) && $name eq 'SUBTYPE')
							&& $env->has_config('cloud', $name)
								&& !($name && $env->config_file('cloud', $name) eq $all);
						} grep {/^cloud(\@|$)/} $env->configs;
						if (@cloud) {
							$env->download_configs(@cloud, {refresh => 1});
							$env->manifest_provider->reset;
						}
					}

					if (ref($network_map) eq 'HASH') {
						if ($dryrun) {
							dryrun(
								"Network map would be updated on the BOSH director if not in dry-run mode."
							);
						} else {
							_deploy_submit_network_claims($env, $network_map,
								uploaded => $uploaded && $cloud_config_name);
						}
					}
				}, dryrun => $dryrun, yes => $options{yes}, completed =>
					'the cloud config was checked and uploaded where it had changed, '.
					'and any network claims it records were written');
			} else {
				warning(
					"Kit #C{%s} does not provide a cloud-config hook, so cloud configs ".
					"will not be generated.  Ensure that the BOSH director has the ".
					"necessary cloud config in place.",
					$env->kit->id,
				);
			}
		} elsif ($env->is_ocfp) {
			# OCFP env opted out via genesis.manage-cloud-configs: false.  For
			# non-OCFP envs the cloud-config is always externally managed, so
			# skip the warning entirely, since it is not actionable.
			warning(
				"Cloud Configs will not be generated for this deployment.  ".
				"Ensure that the BOSH director has the necessary cloud config in place."
			);
		}
		my @hooks = qw(blueprint manifest deploy);
		push @hooks, grep {$env->kit->has_hook($_)} qw(check pre-deploy post-deploy);
		$env->download_required_configs(@hooks);
	} # end if ! $env->use_create_env

	# Check environment for viability
	$env->{notify_prefix_overrides}{'determining manifest fragments for merging...'} = sprintf(
		"[[  - >>checking manifest components...\n[[  - >>",
	);
	my $env_check = $env->_check_environment_viability();
	bail("%s", $env_check->{msg}) if $env_check->{fatal};
	$ok = 0 unless $env_check->{state} eq 'ok';
	my $kit_files = $env_check->{kit_files};

	# Check or fix secrets for required items
	my $fix_secrets = delete($options{'fix-secrets'}) || $Genesis::RC->get('fix_on_deploy') ne 'never';

	if ($fix_secrets && !$dryrun) {
		_refuse_unfixable_secrets($env);
		my $secret_fixes = $env->_fix_secrets(noprompt => $noprompt);
		bail(
			"Failed to fix secrets: %s",
			$secret_fixes->{msg}
		) if $secret_fixes->{fatal};
		$env->notify("%s", $secret_fixes->{msg});
		$ok = 0 unless $secret_fixes->{result} =~ /^(ok|warning)$/;

	} else {
		my $secrets_check = $env->_check_secrets();
		my $msg_type = $secrets_check->{state};
		$msg_type = '%s' if $msg_type eq 'ok';

		$env->notify($msg_type => $secrets_check->{msg});
		if ($secrets_check->{state} !~ /^(ok|warning)$/) {
			dryrun(
				"Secrets would be automatically fixed if not in dry-run mode."
			) if $fix_secrets;
			$ok = 0;
		}
	}

	# Checking yaml files - more of a visual dump than a validation
	if (envset("GENESIS_CHECK_YAML_ON_DEPLOY")) {
		if (my @missing = $env->missing_required_configs('blueprint')) {
			$env->notify("#Y{Required BOSH configs not provided - can't list manifest YAML files: %s}", join(', ', @missing));
		} else {
			$env->notify("inspecting YAML files used to build manifest...");
			my @yaml_files = $env->format_yaml_files('include-kit' => 1, padding => '  ', kit_files => $kit_files);
			info join("\n",@yaml_files)."\n";
		}
	}

	# Check manifest validation
	if ($ok) {
		if (my @missing = $env->missing_required_configs('manifest')) {
			$env->notify("#Y{Required BOSH configs not provided - can't check manifest viability: %s}", join(', ', @missing));
		} else {
			$env->notify("running manifest viability checks...");
			$env->manifest_provider->unredacted->validate or $ok = 0;
		}
	}

	# Check for release overrides
	my $release_check = $env->_check_release_overrides();
	my $confirm = $noprompt ? 'never' : $Genesis::RC->get(
		'confirm_release_overrides' => $env->top->config->{'confirm_release_overrides'} // 'outdated'
	);
	if ($release_check->{state} ne 'ok' && !$dryrun) {
		if ($confirm eq 'always' || ($confirm eq 'outdated' && $release_check->{state} eq 'outdated')) {
			bail(
				"Cannot prompt user for confirmation of release version overrides - ".
				"not in a controlling terminal.  Please specify #Y{-y|--yes} to bypass this prompt."
			) unless in_controlling_terminal;

			$ok = 0 unless prompt_for_boolean(
				"Release version overrides detected.  Proceed with release version overrides? [y|n]",
				1
			);
		}
	}

	# Check for and potentially fix stemcell availability
	# FIXME: This won't be accurate if there is a missing CPI config for this env
	_deploy_check_stemcells(
		$env,
		fix      => $options{'fix-stemcells'},
		dryrun   => $dryrun,
		noprompt => $noprompt,
	) if !$env->use_create_env;

	bail(
		"Preflight checks failed; deployment operation halted."
	) unless $ok;

	# The session goes to _post_deploy, which finishes it when the tree is
	# clean and aborts naming the files when it is not.  Nothing else on this
	# path finishes it, so no early return in this sub can skip the
	# assertion, and the gate's own finish, which runs straight after this
	# function returns, then finds a session that is already closed and does
	# nothing to it.  One path inside _post_deploy does leave ahead of the
	# assertion, which is the dry run's exit before any deployment has been
	# made, and that exit never comes back here, so the gate's finish never
	# runs and the session is left open.  What closes it there is the
	# session's own last-resort net, which aborts rather than finishes, and
	# the net prints its notice to stderr because the status the dry run
	# left behind is zero.
	$options{redact} //= deploy_redacts(
		manifest => $env->deployment_manifest_type,
		deployed => sub {$env->last_deployed_manifest_type},
	);
	$ok = $env->deploy(%options, network_map => $network_map, reason => $reason,
		session => $preflight && $preflight->{session});

	if ($ok) {
		success "#M{%s}/#c{%s} deployed successfully.\n", $env->name, $env->type;

		# The hand-off.  It stands here, at the tail of the command, because
		# _post_deploy finished the deploy's session before it returned, which
		# released the switch lock, put the operator back on the branch they
		# started on, and handed the working tree back.  A child spawned any
		# earlier would open a second session inside the first one's scope, in
		# the one working tree.
		#
		# Everything above this line wrote W and the exodus record, so any
		# git write this command ends with is the child's and not the
		# deploy's.
		#
		# A finished session is the precondition, and a repository with no
		# pipeline runs no pre-flight while a deploy that already stood on its
		# own branch opened no session, which is why an absent one passes
		# rather than fails.  Where the session went out through abort, the
		# command has already left, so this is a second belt.  It is what
		# stops a later change to the failure path from fanning out a tree a
		# kit hook has written into.
		my $session = $preflight ? $preflight->{session} : undef;
		_spawn_propagate_child($env)
			if (!$session || $session->finished)
			&& _propagate_after_deploy($env, \%options);

		# The status is handed back rather than exited with, because the
		# deploy declares DEPLOYED_STATE and the gate holds a branch session
		# open around this call.  An exit here would leave that session for
		# the last-resort net to find, and the operator would be told about
		# a session they never asked for under the deployment they did.
		return 0;
	} else {
		bail "[#M{%s}] #R{Deployment Failed}", $env->name;
	}
}

# _prior_env_record - the one read of the predecessor's exodus record {{{
#
# Two readers want this record, the prior-env check for the fact that the
# predecessor deployed at all and the due computation for the commit it
# certified, so the design gives both one read.  A post-failed
# result counts, because the BOSH deploy itself succeeded and the environment
# is running.
#
# The read is of the deployment audits under the predecessor's own exodus
# base, keyed on the compact timestamp, which is the set every reader of a
# certified commit goes through.  The flat record beside them holds the same
# facts under different names and is the staleness comparison's half.
#
# A history that cannot be read raises, since it says nothing about the
# predecessor and must not pass for one that never deployed.  A path with
# nothing stored is a predecessor that never deployed.
sub _prior_env_record {
	my ($env, $prior_name) = @_;
	return undef unless $prior_name;

	# exodus_mount already ends with '/', so the path is composed directly.
	my $path = $env->exodus_mount.$prior_name.'/'.$env->type.'/deployments';
	my $deploys = $env->vault->get_path($path);
	return undef unless $deploys && ref($deploys) eq 'HASH';

	# Newest first, the entry names being the compact timestamps the deploy
	# writes, so the record answered is the predecessor's latest deployment
	# that reached the director rather than whichever one a hash happened to
	# hand back first.
	#
	# Each entry is read through the same constructor
	# Genesis::Env::DeploymentManager::_all reads them through, with
	# from_storage, because a record may predate the current schema by years
	# and the two readers must not disagree about what it says.  A record read
	# raw here and normalised there is a predecessor that has deployed by one
	# reader's reckoning and never deployed by the other's.  The environment
	# handed to the constructor is the deploying one rather than the
	# predecessor, which the constructor only stores.  The predecessor is not
	# loaded as an environment at all, because everything read here comes out
	# of its exodus deployment record, and a load would cost a kit for facts
	# vault already holds.
	require Genesis::Env::Deployment;
	for my $at (sort {$b cmp $a} keys %$deploys) {
		my $entry = $deploys->{$at};
		# An entry that is not a record could be the latest deployment that
		# reached the director, so it is not passed over for an older one.
		bail({state => 'invalid'},
			"The deployment history of #C{%s}, at #C{%s}, holds an entry that is ".
			"not a deployment record: #C{%s} is %s, where each entry is a record ".
			"of one deployment, named by when it was made.\n\n".
			"The history is read newest first for the latest deployment that ".
			"reached the director, and this entry could be that one, so nothing ".
			"was decided from the entries older than it.  #C{safe get %s} shows ".
			"what is stored there.",
			$prior_name, $path, $at,
			ref($entry) ? 'a '.lc(ref($entry)) : 'a single value',
			($path =~ s{^/}{}r)
		) unless ref($entry) eq 'HASH';
		my $record = Genesis::Env::Deployment->new(
			{from_storage => 1}, $env, timestamp => $at, %$entry
		);
		# succeeded is true of success and of post-failed, which are the two
		# results that mean the BOSH deploy reached the director.
		next unless $record->succeeded;
		return {
			at     => $record->timestamp,
			result => $record->result,
			git    => $record->lookup('git') || {},
		};
	}
	return undef;
}

# }}}
# _warn_stale_pipeline - the first of the pre-flight's warnings {{{
#
# The deploy computes no diff of its own.  pipeline_staleness is the one
# staleness query, and it reads three things: the commit the applied record
# names, a git path diff from that commit to control over each environment's
# own defining paths, and each environment's compiled dependency set against
# the set its last deployment recorded reading, which is a fact standing where
# the compile had only a prediction.  The propagate pre-flight and
# pipeline-status ask the same sub the same question, and it takes the git
# handle because a path diff is a git question.
#
# What comes back is one entry per changed environment, naming the
# environment and the reason it changed, and the warning prints the reason
# the query gave rather than deciding one of its own.  A repository with no
# pipeline, and one the apply has never run against, both answer nothing, so
# no guard is needed here for either.
sub _warn_stale_pipeline {
	my ($top, $git) = @_;

	my $changed = $top->pipeline_staleness($git);
	return 0 unless $changed && @$changed;

	warning(
		"\nThe pipeline is stale.  Control has changed the shape of %s since ".
		"#C{genesis pipeline-apply} last applied it:\n%s\n\nRun #C{genesis ".
		"pipeline-apply} to bring the pipeline back into step with control.",
		count_nouns(scalar(@$changed), 'environment'),
		join("\n",
			map {sprintf("  - #C{%s}: %s", $_->{env}, $_->{reason})} @$changed)
	);

	return scalar(@$changed);
}

# }}}
# _deploy_reading - run one of the pre-flight's reads, stopping the deploy on a vault read that fails {{{
sub _deploy_reading {
	my ($read) = @_;
	my $answer;
	return $answer if eval {$answer = $read->(); 1};
	my $err = $@;
	# Only a read that did not finish is worded here; a signal, a refusal
	# with its own account, an invalid record, and a bug pass through as
	# they came.
	die $err unless raised($err) && raised($err)->is_unreadable;
	_deploy_stop_unread($err);
}

# }}}
# _deploy_stop_unread - stop the deploy on a record its pre-flight could not read {{{
sub _deploy_stop_unread {
	my ($why, $what, $code) = @_;
	# The caught error goes in whole, so the stop keeps the code its cause
	# earns.  The walk records a failed read as text with its code beside
	# it, which is $code.  UNAVAILABLE is for a failure that names none.
	bail({exitcode => $code // UNAVAILABLE},
		"%s%s\n\n".
		"The deploy reads this before it decides anything, and will not guess ".
		"at what it holds.  Nothing was deployed.",
		$what // '', _deploy_unread_reason($why)
	);
}

# }}}
# _deploy_stop_claims_unread - stop the deploy on network claims it could not read, saying what it had done by then {{{
sub _deploy_stop_claims_unread {
	my ($env, $why, $path, $uploaded) = @_;
	my @director = ($uploaded ? $uploaded : (), $env->bosh->alias);
	my $state = $uploaded
		? "Cloud config #C{%s} was uploaded to the #M{%s} BOSH director before the read, and stays there."
		: "The cloud config on the #M{%s} BOSH director was already up to date, so nothing was uploaded.";
	bail({exitcode => UNAVAILABLE},
		"%s\n\n".
		"The network claims at #C{%s} are read before they are replaced, so ".
		"the claims of this deployment were not written.  $state  Nothing was ".
		"deployed.\n\n".
		"Once the vault can be read, run #C{%s deploy} again.  It finds the ".
		"cloud config up to date on the director, writes the claims, and ".
		"goes on to deploy.",
		_deploy_unread_reason($why), $path, @director,
		scalar($env->get_call_path_with_env)
	);
}

# }}}
# _deploy_unread_reason - a caught read failure as text to put inside another message {{{
sub _deploy_unread_reason {
	my ($why) = @_;
	return scalar(plain_error($why // 'unknown reason'));
}

# }}}
# _unread_applied_record - what the vault said, where it would not give the record {{{
#
# The pre-flight reads the applied record before it walks, and the deploy
# stops where the vault will not give it.  This asks first, and hears back
# the vault's own words where the read failed.  A repository with no
# pipeline has no record to address, and one whose record is merely absent
# reads it as absent, so both answer undef.
sub _unread_applied_record {
	my ($top) = @_;
	return undef unless $top->pipeline_enabled;
	return undef if eval {$top->applied_record; 1};
	return raised($@) // $@ =~ s/\s+$//r;
}

# }}}
# _warn_commits_due - the second of the pre-flight's warnings {{{
#
# The due set is the walk's own computation, run read-only for one
# environment, so the deploy and the propagate run read the same durable state
# and cannot disagree about what is due.  A predecessor that has never
# certified a commit holds everything below it, so the set is empty and we
# name the ancestor that holds it rather than report that we cannot tell.
# There is one remedy, and it is genesis propagate.
#
# The holding ancestor is named off the hold's own reason, where the walk put
# it, rather than off any read of our own, for the reason the stale warning
# prints the staleness query's reason: two readers deciding one fact is how
# the two come to disagree about it.
sub _warn_commits_due {
	my ($env, $record) = @_;

	# A walk that failed for this environment empties its pending list, so a
	# reader that went straight to that list would print the silence of a
	# branch with nothing due over a question nobody answered.  We say which
	# it was, and we warn nothing else, the rest of the record being whatever
	# the failure left behind.
	if (my $error = $record->{error}) {
		warning(
			"\nCould not tell what is due to #C{%s}: %s\n\nThe pre-flight goes ".
			"on from here, and the deploy proper will meet the same fault if ".
			"that is what it was.  Run #C{genesis propagate} once the reason ".
			"above is settled.",
			$env->name, $error
		);
		return [];
	}

	my @due = @{$record->{pending} || []};

	# The uncertified ancestor, which holds everything below it.  It is read
	# with the pending list rather than ahead of it, because the sentence
	# below says that nothing is due and only an empty list makes that true.
	# Nothing routed can stand beside such a hold today, hold_for returning on
	# the uncertified ancestor at lib/Genesis/CI/Walk.pm:459 before it reads
	# any file, but a hold order that changed would otherwise turn the
	# sentence into a claim that suppressed the list underneath it.
	my ($uncertified) = grep {
		($_->{reason} // '') eq 'ancestor-uncertified'
	} @{$record->{held} || []};
	if ($uncertified && !@due) {
		warning(
			"\nNothing is due to #C{%s}.  Its ancestor #C{%s} has certified no ".
			"control commit, so it holds everything below it until it deploys.",
			$env->name, $uncertified->{ancestor}
		);
		return [];
	}

	return [] unless @due;

	# The proposed record is read here rather than above, because an
	# environment with nothing due has nothing a pull request could be
	# proposing and a read made there would be a vault call every deploy
	# paid for and no deploy used.
	my $proposed = $env->proposed_record;
	warning(
		"\n%s due to #C{%s} and not yet on #C{%s}:\n%s\n%s\nRun #C{genesis ".
		"propagate} to deliver %s.",
		count_nouns(scalar(@due), 'commit'), $env->name, $env->deployment_slug,
		join("\n", map {
			sprintf("  - control\@%s  %s",
				substr($_->{control_commit}, 0, 8), $_->{subject})
		} @due),
		$proposed ? sprintf("\nPR #%s proposes control\@%s, not yet merged.\n",
			$proposed->{number}, substr($proposed->{control_commit}, 0, 8)) : '',
		scalar(@due) == 1 ? 'it' : 'them'
	);
	return \@due;
}

# }}}
# _warn_hold - say what propagation hold stands on this environment {{{
#
# The deploy reads the hold record itself, with no GitHub client, and says
# what it found.  It is its own sub beside _warn_commits_due rather than a
# clause inside it, because the two warn about unrelated things and a warning
# that says two things at once is a warning nobody finishes reading.
#
# It has to read the record for itself rather than take the hold off the
# walk's own record, because a hold moves everything due behind it into the
# held list, which empties the pending list _warn_commits_due reads and
# leaves that warning silent on exactly the environments this one is about.
#
# The sentence comes from Genesis::CI::Report::hold_detail, which the run's
# report and pipeline-status both read, so the three name one reason, one
# person, one time, and one command.  The record the sub is handed is built
# from the hold alone where the walk's record is not at hand, which is the
# shape hold_detail reads.
sub _warn_hold {
	my ($env, $record) = @_;
	require Genesis::CI::Report;

	my $hold = $env->hold_record or return undef;
	my $for  = $record && $record->{hold} ? $record
	         : {env => $env->name, hold => $hold, held => []};

	# The sentence opens in this command's own words rather than in the ones
	# pipeline-hold says as it writes the record, because an operator who
	# reads one line in two commands' output cannot tell which of the two
	# just wrote something.
	#
	# The reason is defended the way hold_detail defends the record's other
	# three fields, and for the reason it gives.  A record written before the
	# four fields were fixed can be missing any of them, and an undefined
	# argument ends this warning inside csprintf rather than printing what it
	# found.
	warning(
		"\nA propagation hold stands on #C{%s}: %s\n%s",
		$env->name, $hold->{reason} // 'an unrecorded reason',
		Genesis::CI::Report::hold_detail($for)
	);
	return $hold;
}

# }}}
# _confirm_commits_due - the one prompt -y answers on this path {{{
#
# Outside a controlling terminal we warn and proceed, because a deploy must
# not stop to ask where nobody can answer, which is the opposite of the
# provider gate's rule for the opposite reason: the gate refuses where it
# cannot ask, and this one carries on.  A deploy past a due commit is a thing
# an operator may legitimately want, and a deploy past an unlocked pipeline
# is not.
#
# It is its own sub so that the terminal half can be driven directly, no
# spawned command having a terminal to answer from.
sub _confirm_commits_due {
	my ($env_name, $due, $options) = @_;

	return 1 unless $due && @$due;
	return 1 if $options->{yes};
	return 1 unless in_controlling_terminal();

	return 1 if prompt_for_boolean("Deploy #C{$env_name} anyway? [y|n]", 0);
	bail({exitcode => ABORTED}, "Aborted.  Nothing was deployed.");
}

# }}}
# _warn_drifted - the third of the pre-flight's warnings {{{
#
# The branch should be a verified mirror of the control commit its newest
# marker names, over the propagation set and nothing else.  Where it is not,
# somebody pushed a hand commit, which is the emergency hatch: legal,
# temporary by construction, and never silent.  We name the files and deploy,
# because refusing would leave the operator with nothing to do in the case the
# hatch exists for, and the record tells the two commits apart afterwards.
#
# A branch carrying no marker anywhere has been delivered nothing, and there
# is no snapshot to compare it against, so this says nothing rather than
# reading the whole branch as drift.
#
# The environment is the loaded one rather than the pre-flight's bare one,
# because the set is built from the kit as well as from the environment file
# and a bare environment has none to ask.
#
# propagation_files answers a list, so it goes straight into diff_files's
# pathspecs and no reference reaches git.
sub _warn_drifted {
	my ($env, $git) = @_;

	my $branch    = $env->deployment_slug;

	# A clone need not hold the deployment branch, and the walk bails where
	# git cannot resolve what it is handed, so the branch is asked for
	# before it is walked.  The return below says a run with nothing to
	# compare against reports no drift rather than refusing.
	return [] unless $git->branch_exists($branch);

	my $certified = Genesis::CI::Marker::newest($git, $branch) or return [];
	my $diff  = $git->diff_files($branch, $certified, $env->propagation_files);
	my @files = sort(@{$diff->{changed}}, @{$diff->{deleted}});
	return [] unless @files;

	warning(
		"\nThe branch #C{%s} differs from the snapshot of control\@%s that its ".
		"newest marker names, in %s:\n%s\n\nDeploying it anyway, and the ".
		"deployment record will name the branch commit as deployed and ".
		"control\@%s as certified.",
		$branch, substr($certified, 0, 8), count_nouns(scalar(@files), 'file'),
		join("\n", map {"  - $_"} @files), substr($certified, 0, 8)
	);
	return \@files;
}

# }}}
# _warn_about_the_tip - the deploy's four warnings, and what they found {{{
#
# A run that resolved a deployed commit is not trying to ship the tip, so what
# is due to the branch and how the branch differs from its marker's snapshot
# are both beside the point, and telling an operator about work this run
# cannot deliver is noise.  The stale pipeline is not about the tip at all, so
# it is warned about on every deploy, redeploy included, because a repository
# and a running pipeline that disagree about which environments exist disagree
# whichever commit is being deployed.  The standing hold is kept for the same
# reason, being a decision against the environment rather than a fact about
# the tip.  The provider gate is kept for the same reason again and is nowhere
# near here, being a refusal and sitting two steps up.
#
# The four warnings have one caller so that what a redeploy skips is decided
# in one place rather than at each of the four call sites.
#
# What is asked is the resolved target rather than the flag, because the
# target is what the step above this one told the operator the run is about,
# and the two must not be able to disagree.  A --redeploy of an environment
# that has never deployed successfully resolves no commit and deploys the tip,
# as every deploy did before the flag existed, and a run deploying the tip has
# to hear what the tip carries.  The flag has its own reader in
# redeploy_wanted, which is what a caller with no resolved target to hand
# asks.
#
# The loaded environment the drifted warning reads is built here rather than
# by the caller, so a redeploy pays for neither the load nor the warning.  It
# is the one read of the pre-flight made through a loaded environment rather
# than through the bare one: the propagation set is built from the kit as much
# as from the environment file, since the kit source is a kind of the set and
# the blueprint names the fragments the merge consumes, and a bare environment
# has no kit to ask.  The load reads the kit off the branch and connects to
# nothing, and the deploy loads the same environment a step later, so a
# repository whose kit cannot be loaded fails here rather than there and says
# the same thing either way.  That second load is the same work done twice,
# and the cost is named rather than hidden, because load_env memoises nothing
# and the deploy proper pays for a full merge of the environment hierarchy and
# a full kit resolution again a step below.
#
# The two lists come back rather than being swallowed, because the prompt
# beside the due-commits warning reads the due list and _deploy_preflight
# carries both lists in the hash it returns.  A wrapper that returned nothing
# would take the prompt's input away.  The stale-pipeline warning is asked in
# void context instead, because nothing reads its count here.  It answers one
# anyway, for the propagate pre-flight and pipeline-status, which ask the same
# query, and its POD says so.  The hold warning is asked in void context for
# the same reason: a hold stops no deploy, so nothing here acts on it, and it
# answers the record it printed for a caller that wants to.
sub _warn_about_the_tip {
	my ($top, $name, $git, %what) = @_;

	_warn_stale_pipeline($top, $git);

	# The hold is warned about above the early return rather than below it,
	# so a redeploy hears it as a plain deploy does.  It belongs with the
	# stale pipeline for the same reason the stale pipeline is kept: a hold
	# is a decision standing against the environment rather than a fact
	# about the tip, and it holds whichever commit this run is deploying.
	#
	# It is said after the stale pipeline and before what is due, because
	# what is stale decides which environments the warnings after it are
	# talking about, and because a hold is what an operator acts on first
	# where both stand.
	_warn_hold($what{bare}, $what{record});

	return {due => [], drifted => []} if defined $what{target};

	return {
		due     => _warn_commits_due($what{bare}, $what{record}),
		drifted => _warn_drifted($top->load_env($name), $git),
	};
}

# }}}
# The two subs that resolved a source commit and copied the predecessor's
# state onto the branch are gone.  The step was withdrawn outright rather than
# renamed, so what the predecessor certified reaches this branch through the
# propagate run, in control order.
sub terminate {
	my ($env, $reason, @extras) = @_;
	command_usage(1) if @extras || !defined($env);

	my %options = %{get_options()};
	$env = Genesis::Top->new('.')->load_env($env)->with_vault()->with_bosh()
		unless $env->isa('Genesis::Env');

	# Check if the user is compelled to provide a reason for the deployment
	if (my $min_size = $env->deployment_change_reason_required_size_policy) {
		# TODO: Maybe prompt for reason if not provided?
		bail(
			"Cannot terminate environment #C{%s} without a reason (minimum length is %d characters).\n".
			"Please provide a reason after any options on the command line",
			$env->name, $min_size
		) unless length($reason//'') >= $min_size;
	}

	my $flags = join(" ", map {
		if ($_ =~ m/(resources|secrets|user-secrets|credhub|networking)/) {
			$options{$_} ? "--$_" : "--no-$_";
		} else {
			"--$_";
		}
	} (sort keys %options));

	my %clean_up = ();
	my $default_cleanup = delete($options{'no-cleanup'}) ? 0 : 1;
	for my $opt (qw/resources secrets user-secrets credhub networking/) {
		$clean_up{$opt =~ s/-/_/gr} = exists($options{$opt})
			? (delete($options{$opt}) ? 1 : 0)
			: $default_cleanup;
	}

	my $noprompt = delete($options{'yes'})//0;
	my $dry_run = delete($options{'dry-run'})//0;
	my $force = delete($options{'force'})//0;

	bug(
		"Undefined options passed in from the Genesis command handler: %s",
		join(", ", sort keys %options)
	) if keys %options;

	my $action_desc = $dry_run ? 'would' : 'will';
	my $msg = (
		"This $action_desc #R{terminate} this deployment:\n".
		"[[  - >>#R{all its VMs and persistent disks} $action_desc be #R{destroyed}."
	).(
		$clean_up{secrets}
		? "\n[[  - >>#R{this environment's generated secrets} $action_desc be #R{removed}".
			($default_cleanup ? " (use --no-secrets to keep)." : ".")
		: "\n[[  - >>#G{this environment's generated secrets} $action_desc be left in place".
			($default_cleanup ? "." : " (use --secrets to remove).")
	).(
		$clean_up{user_secrets}
		? "\n[[  - >>#R{this environment's user-provided secrets} $action_desc be #R{removed}".
			($default_cleanup ? " (use --no-user-secrets to keep)." : ".")
		: "\n[[  - >>#G{this environment's user-provided secrets} $action_desc be left in place".
			($default_cleanup ? "." : " (use --user-secrets to remove).")
	);
	$msg .= (
		(
			$clean_up{credhub}
			? "\n[[  - >>#R{this environment's credhub secrets} $action_desc be #R{removed}".
				($default_cleanup ? " (use --no-credhub to keep)." : ".")
			: "\n[[  - >>#G{this environment's credhub secrets} $action_desc be left in place".
				($default_cleanup ? "." : " (use --credhub to remove).")
		).(
			$clean_up{resources}
			? "\n[[  - >>#R{all unused resources} $action_desc be #R{removed} from its BOSH director".
				($default_cleanup ? " (use --no-resources to keep)." : ".")
			: "\n[[  - >>#G{all unused resources} $action_desc be left in place on its BOSH director".
				($default_cleanup ? "." : " (use --resources to remove).")
		).(
			$clean_up{networking}
			? "\n[[  - >>#R{all claimed networks} $action_desc be #R{removed} from its BOSH director".
				($default_cleanup ? " (use --no-networking to keep)." : ".")
			: "\n[[  - >>#G{all claimed networks} $action_desc be left in place on its BOSH director".
				($default_cleanup ? "." : " (use --networking to remove).")
		).(
		"\n[[  - >>#R{all associated BOSH configs on its BOSH director} $action_desc be #R{removed}."
		)
	) unless $env->use_create_env;
	$env->notify($msg);

	if (!$dry_run && !$noprompt) {
		notice(
		"\nYou can run this command with the #Y{--dry-run} option to see exactly what ".
		"would be removed without actually terminating the deployment or removing ".
		"any asscoiated items."
		);
		warning "\nThis action is #R{irreversible} and #R{cannot be undone}!";
		my $msg = sprintf(
			"Are you sure you want to terminate #M{%s}/#c{%s} deployment? [y|n]",
			$env->name, $env->type
		);
		prompt_for_boolean($msg, 0) or bail "Aborted by user!";
	}

	my $ok = $env->terminate(
		dryrun    => $dry_run,
		noprompt  => $noprompt,
		force     => $force,
		reason    => $reason,
		flags     => $flags,
		%clean_up
	);
	if ($dry_run) {
		notice(
			"\n#M{%s}/#c{%s} termination dry-run completed %s.\n",
			$env->name, $env->type,
			$ok ? "#g{successfully}" : "with #r{errors}"
		);
		exit($ok ? 0 : 1);
	}
	if ($ok) {
		success "\n#M{%s}/#c{%s} terminated successfully.\n", $env->name, $env->type;
		exit 0;
	} else {
		bail "\n#M{%s}/#c{%s} #R{termination failed!}", $env->name, $env->type;
	}
}

sub addon {
	command_usage(1) if @_ < 1;

	my ($name, $script, @args) = @_;
	$script = 'help' if !$script || $script eq '--help' || $script eq '-h';
	my $env = Genesis::Top->new('.')->load_env($name)->with_vault();

	$env->kit->check_prereqs($env)
		or bail "Cannot use the kit specified by %s.\n", $env->name;

	$env->has_hook('addon', script => $script)
		or bail "#R{Kit %s does not provide an addon hook!}", $env->kit->id;

	$env->download_required_configs('addon', "addon-$script");

	info(
		"Running #G{%s} addon for #C{%s} #M{%s} deployment",
		$script, $env->name, $env->type
	) unless $script eq 'help';

	# Returned, not exited on: the gate closes the branch session first.
	return $env->run_hook('addon', script => $script, args => \@args) ? 0 : 1;
}

sub env_shell {
	append_options(redact => ! -t STDOUT);
	command_usage(1) if @_ != 1;
	my $env = Genesis::Top->new('.')->load_env($_[0])->with_vault();
	$env->with_bosh() unless get_options->{'no-bosh'};
	$env->shell(%{get_options()});
}

# _format_deploy_feature_opt_in - returns the " (feature opt-in: ...)" tail
# for the deploy header, or '' when the env has no effective floor.
sub _format_deploy_feature_opt_in {
	my ($env) = @_;
	my $fc = $env->effective_minimum_version;
	return '' if !$fc || $fc eq '0.0.0';
	return sprintf(
		" (feature opt-in: #c{v%s} from #c{%s})",
		$fc, $env->effective_minimum_version_source
	);
}

# _format_deploy_target - the deploy header's line for the IaaS and scale, or undef with neither to name
sub _format_deploy_target {
	my ($scale, $iaas) = @_;
	my ($has_scale, $has_iaas) = map {defined($_) && length($_) ? 1 : 0} ($scale, $iaas);
	return csprintf("  - to a #Y{%s}-scale #G{%s} IaaS target", $scale, $iaas) if $has_scale && $has_iaas;
	return csprintf("  - targeting #G{%s} IaaS", $iaas) if $has_iaas;
	return csprintf("  - at #Y{%s} scale", $scale) if $has_scale;
	return undef;
}

# _deploy_cloud_config_diff - the differences between the director's cloud config and the generated one {{{
#
# Returns '' when they match, and the diff when they differ.  A spruce
# failure aborts the deploy with spruce's own message.  This goes through
# spruce_diff, which reads spruce's own exit code on every platform.  When
# this ran spruce under fake_tty directly, any change aborted a deploy on
# macOS with an empty message, and on Linux a spruce failure read as a
# difference.
sub _deploy_cloud_config_diff {
	my ($old_path, $new_path) = @_;
	my ($out, $rc) = spruce_diff({output => 'conceal'}, $old_path, $new_path);
	bail("Error comparing cloud configs: %s", Genesis::compare_failure($rc, $out))
		if $rc > 1;
	return '' unless $rc;
	$out =~ s/\(root level\)/<root>/m;
	return $out;
}

# }}}
# _deploy_show_cloud_config_diff - say how a cloud config differs, showing the diff privately {{{
#
# A cloud config can carry credentials that a kit put into it, and its
# diff would show the old and the new ones, so the log gets how many
# paths differ and the diff goes only to the terminal.
sub _deploy_show_cloud_config_diff {
	my ($old_path, $new_path, $diff) = @_;
	info(
		"[[  - >>#yui{found differences} (%s):",
		Genesis::change_counts(slurp($old_path), slurp($new_path)) // 'their number could not be counted'
	);
	info({private => 1}, "\n%s", $diff);
	return 1;
}

# }}}
# _deploy_show_missing_cloud_config - say a dry run would create a cloud config, showing it privately {{{
sub _deploy_show_missing_cloud_config {
	my ($name, $path) = @_;
	my $content = slurp($path);
	dryrun(
		"Cloud config #C{%s} missing.  This would be created and uploaded if ".
		"not in dry-run mode, with %s:",
		$name, Genesis::change_counts(undef, $content) // 'content that could not be counted'
	);
	info({private => 1}, "\n%s", $content);
	return 1;
}

# }}}
# _deploy_dryrun_cloud_config_warning - say that a dry run validates against the director's copy of the cloud config {{{
sub _deploy_dryrun_cloud_config_warning {
	my ($env, $cloud_config_name, $state) = @_;

	if ($state eq 'outdated') {
		warning(
			"A dry-run never uploads cloud configs, so the #M{%s} BOSH ".
			"director will validate the manifest against its current copy ".
			"of cloud config #C{%s} rather than the updated one shown above.  ".
			"Errors from bosh about networks, vm types, disk types, vm ".
			"extensions, or availability zones that only the updated cloud ".
			"config defines are expected here and do not indicate a manifest ".
			"problem.  Deploy without #y{--dry-run} to upload the updated cloud ".
			"config before the manifest is validated.",
			$env->bosh->{alias}, $cloud_config_name
		);
	} elsif ($state eq 'missing') {
		warning(
			"A dry-run never uploads cloud configs, and the #M{%s} BOSH director ".
			"does not hold a cloud config named #C{%s}.  When bosh validates the ".
			"manifest it will only see the cloud configs already on the director, ".
			"so errors about unknown networks, vm types, disk types, vm extensions, ".
			"or availability zones are expected here and do not indicate a manifest ".
			"problem.  Deploy without #y{--dry-run} to create and upload the cloud ".
			"config before the manifest is validated.",
			$env->bosh->{alias}, $cloud_config_name
		);
	} else {
		bug("Unknown cloud config state '%s' for a dry-run warning", $state);
	}
	return 1;
}

# }}}
# _deploy_network_claims_lock - check the network claims lock on the director and take it for a real deploy {{{
sub _deploy_network_claims_lock {
	my ($env, %opts) = @_;
	my $bosh = $env->bosh;

	info({pending => 1},
		"[[  - >>checking for existing network claims lock on #M{%s} BOSH director...",
		$bosh->alias
	);
	my $current_lock = $bosh->check_network_lock;
	if ($current_lock->{status} eq 'unlocked') {
		info "#G{available}";
	} elsif ($current_lock->{status} eq 'locked') {
		info "#r{locked} %s", $current_lock->{description};
		if ($opts{dryrun}) {
			warning(
				"Another deploy holds the network claims lock: %s\n\nA dry run only ".
				"reads the network claims, so it carries on, but the deploy that holds ".
				"the lock can change those claims while this dry run is reading them.  ".
				"Any addresses this dry run reports may therefore differ from the ones ".
				"a real deploy would claim once the lock is free.",
				$current_lock->{description}
			);
		} else {
			bail(
				"Network claims are currently locked -- cannot proceed with deployment!\n\n".
				"The network claims lock on the #M{%s} BOSH director is held %s%s.  This ".
				"usually means another deploy, or a #C{bosh-configs upload}, against this ".
				"director is running now or is waiting at a prompt.  Wait for it to finish, ".
				"then deploy again.  If no such process is running, the lock goes stale 30 ".
				"minutes after it was taken, and the next deploy offers to clear it.",
				$bosh->alias, $current_lock->{description} // 'by another process',
				defined($current_lock->{path}) ? sprintf(", and is stored at #C{%s}", $current_lock->{path}) : ''
			);
		}
	} elsif ($current_lock->{status} eq 'stale') {
		info "#y{locked (stale)} %s", $current_lock->{description};
		if ($opts{dryrun}) {
			dryrun(
				"Network claims are locked with a stale lock: %s\n\nThis would be ".
				"cleared if not in dry-run mode.", $current_lock->{description}
			);
		} elsif ($opts{yes}) {
			# --yes clears the stale lock without asking.
		} elsif (in_controlling_terminal) {
			prompt_for_boolean(
				"Clear the stale network claims lock and continue with deployment? [y|n]",
				0
			) or bail "Aborted by user!";
		} else {
			bail(
				"Network claims are locked with a stale lock: %s\n\nRerun with ".
				"#y{--yes} to clear it, or run this command in a terminal to be ".
				"asked.", $current_lock->{description}
			);
		}
		unless ($opts{dryrun}) {
			# Only the stale lock shown above is cleared; one that another
			# process has taken since is left for the acquire below to refuse.
			my $cleared = $bosh->clear_network_lock(stale => $current_lock);
			$env->notify("checking cloud configs for #C{%s} deployment (continued)...", $env->name);
			info($cleared
				? "[[  - >>stale network claims lock cleared."
				: "[[  - >>stale network claims lock was already cleared or taken by another process.");
		}
	}

	if ($opts{dryrun}) {
		info "[[  - >>a dry run reads the network claims without taking the lock.";
		return 0;
	}

	info({pending => 1},
		"[[  - >>acquiring network claims lock on #M{%s} BOSH director...", $bosh->alias
	);
	$bosh->acquire_network_lock();
	info "#G{done}";
	return 1;
}

# }}}
# _deploy_confirm - answer a yes/no question for the deploy: --yes says yes, a terminal asks, a pipe stops {{{
sub _deploy_confirm {
	my ($question, %opts) = @_;
	return 1 if $opts{yes};
	return prompt_for_boolean($question, $opts{default} // 1) ? 1 : 0
		if in_controlling_terminal;
	bail(
		"Cannot ask \"%s\" without a controlling terminal.\n\nRerun with #y{--yes} ".
		"to answer yes, or run this command in a terminal to be asked.",
		$question =~ s/\s*\[y\|n\]\s*$//r
	);
}

# }}}
# _deploy_release_network_claims_lock - release every network claims lock the deploy owes, and report how each went {{{
sub _deploy_release_network_claims_lock {
	my ($env) = @_;
	my %report = (cleared => [], not_held => [], failed => []);
	# The deploy owes one release, on the director that deploys it.  Each
	# release logs its own failure rather than dying, so it never replaces
	# the error that stopped the deploy; the report lets the caller fail the
	# deploy on it once that error has had its turn.
	for my $bosh ($env->bosh) {
		my $released = $bosh->release_network_lock;
		my $outcome = !defined($released) ? 'failed' : $released ? 'cleared' : 'not_held';
		push @{$report{$outcome}}, $bosh->network_lock_path;
	}
	return \%report;
}

# }}}
# _deploy_under_network_claims_lock - run the cloud config step under the network claims lock, releasing it on every exit {{{
sub _deploy_under_network_claims_lock {
	my ($env, $code, %opts) = @_;
	my $takes_lock = !$opts{dryrun};

	# A signal has to unwind through the release below instead of killing the
	# process with the lock still recorded on the director, and that holds
	# from before the lock is written: a signal during the write, or during
	# the wait that confirms it, would otherwise leave it there.  HUP is in
	# the list because these deploys are run over ssh from a bastion, and a
	# dropped session hangs up every process in it -- which is how a lock
	# outlives the process that took it.
	#
	# The first signal unwinds the work.  Any that follows, including one in
	# the gap before the release starts or while it runs, is held until the
	# release has finished, because dying there would skip it or cut it short.
	my $unwinding = $takes_lock;
	my $held_signal;
	my $on_signal = sub {
		my ($message) = @_;
		# $unwinding stays set until the work has been left, below, and not
		# until this first die: code inside the work can catch that die, and
		# the next signal then still has to unwind it.
		die $message if $unwinding;
		$held_signal //= $message;
	};
	local $SIG{INT}  = $takes_lock ? sub { $on_signal->("Interrupted by user\n") } : $SIG{INT};
	local $SIG{TERM} = $takes_lock ? sub { $on_signal->("Terminated\n") }         : $SIG{TERM};
	local $SIG{HUP}  = $takes_lock ? sub { $on_signal->("Hung up\n") }            : $SIG{HUP};
	local $SIG{QUIT} = $takes_lock ? sub { $on_signal->("Quit\n") }               : $SIG{QUIT};

	my ($ok, $err);
	eval {
		$ok = eval {
			_deploy_network_claims_lock($env, dryrun => $opts{dryrun}, yes => $opts{yes});
			$code->();
			1;
		};
		$err = $@;
		# Inside the outer eval, so that a signal between the two lands in it
		$unwinding = 0;
		1;
	} or ($ok, $err) = (0, $@);

	# Released whenever this process holds it, which covers an acquire that
	# wrote the lock and then failed.  A successful deploy already released
	# it when the network claims were submitted, so this is then a recheck.
	my $release = $takes_lock ? _deploy_release_network_claims_lock($env) : undef;
	die $err unless $ok;
	die $held_signal if defined($held_signal);

	# The deploy that follows entombs secrets and then deploys, and a pipeline
	# acts on the exit status, so a lock that may still be held stops the
	# deploy here rather than letting it go on, or exit zero, with the next
	# deploy on this director left waiting on it.
	my @failed = $release ? @{$release->{failed}} : ();
	bail(
		"The network claims lock could not be released, so it may still be held ".
		"at %s.  %s before the release failed.  The deploy stopped there, ".
		"before deploying, so nothing was entombed or deployed while ".
		"the lock may be held.\n\n".
		"The error above says why the release failed.  Other deploys on this ".
		"director will wait for the lock until it goes stale.  Check it with ".
		"#C{safe get %s}, and run the deploy again once the cause is fixed.",
		join(' and ', map {"#C{$_}"} @failed),
		ucfirst($opts{completed} // q{the work under the lock had finished}),
		$failed[0]
	) if @failed;
	return 1;
}

# }}}
# _deploy_upload_cloud_config - upload the deployment's cloud config, once this deploy is seen to still hold the lock {{{
sub _deploy_upload_cloud_config {
	my ($env, $path, $name) = @_;
	my $bosh = $env->bosh;

	# The synthesis and any prompt since the lock was taken can outlast its
	# stale timeout, and another deploy can have taken it in the same moment.
	$bosh->ensure_network_lock_held('upload the cloud config');

	info("[[  - >>uploading new cloud config to #M{%s} BOSH director...", $bosh->alias);
	eval {
		$bosh->upload_config_from_file($path, 'cloud', $name);
	} or bail(
		"Failed to upload cloud config %s to BOSH director: %s\n\nContent:\n%s",
		$name, fix_wrap($@), slurp($path)
	);
	return 1;
}

# }}}
# _deploy_submit_network_claims - write this deployment's network claims to the director, then release the lock {{{
sub _deploy_submit_network_claims {
	my ($env, $network_map, %opts) = @_;
	my $bosh = $env->bosh;
	$env->notify(
		"submitting network claims for this deployment to #M{%s} BOSH director...",
		$bosh->alias
	);

	# The claims replace the director's whole network record, so a deploy
	# that lost the lock while it waited would overwrite the claims of the
	# deploy that took it over.
	$bosh->ensure_network_lock_held('write the network claims');

	my $network_path = $bosh->exodus_path.'/network';

	# Strict, because a read that failed would look like a record with no
	# claims, and the summary would show every claim as new.  The cloud
	# config may be on the director by now, so a read that fails says so.
	my $stored;
	eval { $stored = $bosh->vault->get_path_strict($network_path) // {}; 1 } or do {
		my $err = $@;
		die $err if $err =~ /^(?:Interrupted by user|Terminated|Hung up|Quit)\b/;
		info("  - #R{failed to read the network map}\n");
		_deploy_stop_claims_unread($env, $err, $network_path, $opts{uploaded});
	};

	eval {
		Genesis::Env::NetworkClaims::claims_summary($network_path, $stored, $network_map);
		$bosh->vault->set_path($network_path, $network_map, flatten => 1, clear => 1);
		1;
	} or do {
		my $err = $@;
		info("  - #R{failed to update network map}\n");
		bail("\nCannot continue without a valid network map:\n\n%s", $err);
	};

	my $released = $bosh->clear_network_lock();
	info($released
		? "  - #G{network map successfully updated }#Gi{(lock removed)}\n"
		: "  - #G{network map successfully updated}, #y{but the network claims lock was not removed, because it was no longer this deploy's to remove}\n"
	);
	return 1;
}

# }}}
# _deploy_check_stemcells - check the env's stemcells on the director and fix or advise on any that are missing {{{
sub _deploy_check_stemcells {
	my ($env, %opts) = @_;
	my $stemcell_check_result = $env->_check_stemcells();
	return 1 if $stemcell_check_result->{state} eq 'ok';

	if ($opts{fix} && !$stemcell_check_result->{fatal}) {
		if ($opts{dryrun}) {
			dryrun(
				"\nStemcell check failed: %s\n\nThis would be fixed if not in dry-run mode.",
				$stemcell_check_result->{msg}
			);
		} else {
			my $stemcell_fix = $env->_fix_stemcells(
				$stemcell_check_result->{fix_data},
				noprompt => $opts{noprompt},
			);
			bail(
				"Failed to fix stemcells: %s",
				$stemcell_fix->{msg}
			) if $stemcell_fix->{fatal};
			$env->notify("%s", $stemcell_fix->{msg}); # Check if this makes sense or is reduntant
		}
		return 1;
	}

	$env->_advise_stemcell_updates(
		$stemcell_check_result->{fix_data},
	);
	bail(
		"Stemcell check failed: %s",
		$stemcell_check_result->{msg}
	);
}

# }}}

1;
# vim: fdm=marker:foldlevel=1:noet
