package Genesis::Commands::Bosh;

use strict;
use warnings;

use Genesis;
use Genesis::State;
use Genesis::Term;
use Genesis::Commands;
use Genesis::Top;
use Service::BOSH;
use Genesis::UI;
use Genesis::Env::NetworkClaims;
use JSON::PP;
use IPv4;

# bosh - provide a wrapper around the bosh command {{{
#
# Returns the status it would once have exited with, because it is a
# deployed-state command and it runs inside the branch session the gate
# opened.  A command that exits under that gate never reaches the finish,
# so the session is still open when the process ends and the last-resort
# net puts the branch back instead.  The dispatcher exits with what this
# returns, once the session is closed.
#
# The bosh CLI's commands and their aliases, and the options its commands
# take, split by whether they take a value, for passthrough_args.  A word
# is shown only in the place it can stand in: a command first among the
# operands, an option where an option can be.  An option that is not
# listed may take the next word as its value, so it and everything after
# it are shown by length.
our @BOSH_COMMANDS = qw/
	add-blob alias-env attach-disk blobs cancel-task cancel-tasks clean-up
	cloud-check cloud-config config configs cpi-config create-env
	create-recovery-plan create-release curl delete-config
	delete-deployment delete-disk delete-env delete-network delete-release
	delete-snapshot delete-snapshots delete-stemcell delete-vm deploy
	deployment deployments diff-config disks environment environments
	errand errands event events export-release finalize-release
	generate-job generate-package help ignore init-release
	inspect-local-release inspect-local-stemcell inspect-release instances
	interpolate locks log-in log-out logs manifest networks orphan-disk
	orphaned-vms recover recreate releases remove-blob repack-stemcell
	reset-release restart run-errand runtime-config scp ssh start stemcells
	stop sync-blobs take-snapshot task tasks unignore update-cloud-config
	update-config update-cpi-config update-resurrection
	update-runtime-config upload-blobs upload-release upload-stemcell
	variables vendor-package vms
	cck cc d dep ds e env envs es is int l r rs ss t ts uc ur vars
/;
our $BOSH_ARGS = {
	commands => \@BOSH_COMMANDS,
	flags => [keys(%Service::BOSH::BOSH_FLAG_OPTIONS), qw/
		--details --vitals --ps --failing --fix --recreate --dry-run
		--no-redact --force --skip-drain --recreate-persistent-disks
		--converge --no-converge --hard --soft --all -a --recent -r
		--follow -f --agent --system --keep-alive --when-changed
		--download-logs --auto --report --results --recursive --rebase
		--var-errs --var-errs-unused
	/],
	options => [keys(%Service::BOSH::BOSH_VALUE_OPTIONS), qw/
		-v --var --var-file --vars-file -l --vars-env --vars-store -o
		--ops-file --canaries --max-in-flight --type --name --num --job
		--only --dir --logs-dir --instance -c --command --opts
		--gw-host --gw-user --gw-private-key --gw-disable --gw-socks5
		--resolution --sha1 --version --path --state --event --task
		--before --after --object-type --object-name --action
	/],
};

sub bosh {
	append_options(redact => ! -t STDOUT);

	command_usage(1) unless @_;
	my $env = Genesis::Top->new('.')->load_env(shift(@_))->with_vault();

	my $bosh = $env->get_target_bosh(get_options());

	if (get_options->{connect}) {
		if (in_controlling_terminal) {
			my $call = $::CALL; # Silence single-use warning
			error(
				"This command is expected to be run in the following manner:\n".
				"  eval \"\$($::CALL)\"\n".
				"\n".
				"This will set the BOSH environment variables in the current shell"
			);
			return 1;
		}
		_print_connect_exports($bosh->{alias}, $bosh->environment_variables);
		return 0;
	} else {
		# The arguments come from the operator and can carry a credential, so
		# only flags and bosh's own command names stay in view in the trace.
		my ($out, $rc) = $bosh->execute(
			{interactive => 1, passthrough => 1, dir => $ENV{GENESIS_ORIGINATING_DIR}},
			Genesis::passthrough_args($BOSH_ARGS, @_)
		);
		return $rc;
	}
}

# }}}
# _print_connect_exports - print a director's exports for `eval` {{{
#
# The exports carry the director's credentials, so they are printed
# straight to stdout, where the caller's `eval` reads them, and never pass
# through the logger.  The log names the variables only.  Each value is
# single-quoted with shell_quote, so the caller's shell takes it as one
# literal word and never expands a dollar sign or runs a backtick in it.
sub _print_connect_exports {
	my ($alias, %envs) = @_;
	for (sort keys %envs) {
		print STDOUT "export $_=".Genesis::shell_quote($envs{$_} // '')."\n";
	}
	info "Exported environmental variables for BOSH director %s: %s", $alias, join(', ', sort keys %envs);
	return;
}

# }}}
# credhub - execute a credhub command for the target environment {{{
sub credhub {

	command_usage(1) unless @_;
	my $env = Genesis::Top->new('.')->load_env(shift(@_))->with_vault();

	# TODO: Support a --connect option similar to `bosh` command so that it
	#       will set the environment variables in the current shell.

	my ($cmd,@args) = @_;

	my ($bosh, $target) = $env->get_target_bosh(get_options());

	my $credhub = ($target eq 'self')
		? Service::Credhub->from_bosh($bosh)
		: $env->credhub;

	# Check for invalid commands in the context of Genesis-augmented CredHub
	# environments
	if ($cmd =~ m/^(l|login|a|api|o|logout)$/) {
		bail(
			"Command #C{genesis credhub %s} is not allowed in when Genesis is ".
			"managing authentication to CredHub",
			$cmd
		);
	}

	unless (get_options->{raw}) {

		# Find the name or path option, and make it magically work under the
		# environment's base path

		my $name_idx = index_of('-n', @args) // index_of('--name', @args);
		my $path_idx = index_of('-p', @args) // index_of('--path', @args) // index_of('--prefix', @args);

		# Commands that take a --name option only
		if ($cmd =~ m/^(g|get|s|set|n|generate|r|regenerate|d|delete)$/) {
			if (defined($name_idx)) {
				$args[$name_idx+1] = $credhub->base. $args[$name_idx+1]
					if ($args[$name_idx+1] !~ m/^\//);
			} else {
				# Can't generate a name if --name isn't present -- let credhub handle it
			}

		# Commands that take a --path or --prefix option (both use -p for short)
		} elsif ($cmd =~ m/^(e|export|interpolate|f|find)$/) {
			if (defined($path_idx)) {
				$args[$path_idx+1] = $credhub->base. $args[$path_idx+1]
					if ($args[$path_idx+1] !~ m/^\//);
			} else {
				unshift(@args, '-p', $credhub->base);
			}
		}
	}

	pushd($ENV{GENESIS_ORIGINATING_DIR});
	$env->notify(
		"Running #C{credhub %s} against CredHub server on #M{%s} (#C{%s}):\n",
		$cmd, $credhub->{name}, Genesis::traced_endpoint($credhub->{url})
	);
	my ($out, $rc) = $credhub->execute($cmd, @args);
	popd();
	if ($rc) {
		$env->notify(
			fatal => "command #C{credhub %s} failed with exit code #R{%d}\n",
			$cmd, $rc
		);
	} else {
		$env->notify(
			success => "command #C{credhub %s} succeeded!\n",
			$cmd
		);
	}
	exit $rc;
}


# }}}
sub logs {
	my %options = %{get_options()};
	my ($env_name, @extra_args) = @_;

	my $env = Genesis::Top->new('.')->load_env($env_name)->with_vault()->with_bosh();
	bail(
		"No bosh logs for environments deployed with #M{create-env}"
	) if $env->use_create_env;

	my @logs = $env->bosh_logs(@extra_args);
}

sub broadcast {
	my %options = %{get_options()};
	my ($env_name, @extra_args) = @_;

	my $targets = $options{on}; # default to all jobs

	my $env = Genesis::Top->new('.')->load_env($env_name)->with_vault()->with_bosh();
	my $bosh = $env->bosh;
	my ($out,$rc, $err) = read_json_from($bosh->execute({interactive => 0}, 'vms', '--json'));
	bail("Failed to fetch VM list: bosh exited %d (%s)", $rc, Genesis::failure_summary($err)) if $rc;
	my @vms = ();
	eval {
		@vms = @{$out->{Tables}[0]{Rows}};
	} or bail("Failed to parse VM list: %s", $@);

	my @errors = ();
	if ($targets) {
		my @instances = ();
		for my $target (@$targets) {
			my $search_target = $target;
			$search_target .= '/' unless $search_target =~ m{/};
			my @match = map {$_->{instance}} grep {$_->{instance} =~ m{^\Q$target\E}} @vms;
			if (@match) {
				push @instances, @match;
			} else {
				@errors = (@errors, ($target =~ m{/})
					? "No instances found matching specified instance ID #c{$target}"
					: "No instances found matching specified instance type #C{$target}");
			}
		}
		$targets = \@instances;
	} else {
		$targets = [map {$_->{instance}} @vms];
	}

	bail(
		"Errors were encountered while determining broadcast targets:\n%s",
		join("\n", map {"- $_"} @errors)
	) if @errors;

	for my $target ( uniq @$targets ) {
		info("\n" . ('=' x terminal_width()));
		info("#g{Broadcasting to }#C{%s}#g{...}", $target);
		info('-' x terminal_width());
		# What follows -- is a command line for the instance, which can carry
		# a credential, so each operand is traced as its size alone.
		my ($out, $rc, $err) = $bosh->execute(
			{interactive => 1, passthrough => 1},
			'ssh', $target, '--', map {{redact => $_}} @extra_args
		);
		error("Failed to broadcast to %s: bosh exited %d", $target, $rc) if $rc;
	}

	info("\n" . ('=' x terminal_width()));
	success("\nBroadcast complete!\n");
}

# bosh_configs - manage the bosh configs the environment synthesizes and the director holds {{{
my @BOSH_CONFIG_TYPES = qw(cloud runtime cpi);

sub bosh_configs {
	my %options = %{get_options()};
	my ($env_name, $action, @extra_args) = @_;

	command_usage(1, "Environment name is required") unless $env_name;

	$action //= 'upload';
	my @valid_actions = qw(upload list view compare delete summary);
	bail(
		"Invalid action: %s - expected one of: %s (leave blank for 'upload')",
		$action, sentence_join(@valid_actions)
	) unless grep {$_ eq $action} @valid_actions;

	bail("Too many arguments provided") if @extra_args > 0;

	bail(
		"Invalid config type: %s - expected one of: %s",
		$options{type}, sentence_join(@BOSH_CONFIG_TYPES)
	) if defined($options{type}) && !grep {$_ eq $options{type}} @BOSH_CONFIG_TYPES;

	my $env = Genesis::Top->new('.')->load_env($env_name)->with_vault();
	bail(
		"Environment #C{%s} is deployed with #M{create-env} and is not a BOSH ".
		"director, so there is no BOSH director to hold bosh configs for it.",
		$env->name
	) if $env->use_create_env && !$env->is_bosh_director;

	# The director that deploys this environment holds its cloud and cpi
	# configs.  A create-env director has no such director, so $bosh stays
	# undefined for it; its runtime configs and its own cloud config live on
	# the director itself, and every config record carries the director that
	# holds it, so no action reaches for $bosh to handle them.
	my $bosh = $env->use_create_env ? undef : $env->with_bosh->bosh;

	my $subcommand = "bosh_configs_$action";
	return (\&{$subcommand})->($env, $bosh, %options);
}

# }}}
# bosh_configs_summary - list each config the environment provides and whether the director holds an identical, different, or no copy {{{
sub bosh_configs_summary {
	my ($env, $bosh, %options) = @_;

	$env->notify("checking the bosh configs provided for #C{%s}...", $env->name);
	my ($configs, $notes) = _bosh_configs_provided($env, $bosh, %options);

	if (@$configs) {
		_bosh_configs_status($_) for @$configs;
		my $table = "| Type | Name | Director | Status |\n".
		            "|:-----|:-----|:---------|:-------|\n";
		$table .= sprintf(
			"| %s | %s | %s | %s |\n",
			$_->{type}, $_->{name}, $_->{bosh}->alias, _bosh_configs_status_label($_)
		) for @$configs;
		info("\n%s", build_markdown_table($table));
	} else {
		info(
			"\nNo bosh configs are provided for #C{%s}%s.",
			$env->name, _bosh_configs_filter_description(%options)
		);
	}
	_bosh_configs_notes($notes);
	return 1;
}

# }}}
# bosh_configs_upload - upload the synthesized configs to the director, after confirmation {{{
sub bosh_configs_upload {
	my ($env, $bosh, %options) = @_;
	my $yes = $options{yes} // 0;

	$env->notify("preparing the bosh configs for #C{%s}...", $env->name);

	# Cloud configs record network claims on the director, so their synthesis
	# and upload happen under the same network claims lock the deploy path
	# uses.  The lock is released on every exit path below.  A director
	# environment's own cloud config records the claims on the director
	# itself, so it takes that director's lock as well: the parent's first,
	# then the director's, the same order on every run.
	my @locked = ();
	my $wants_cloud = (!$options{type} || $options{type} eq 'cloud')
		&& (!$options{name} || $options{name} eq $env->bosh_config_name)
		&& !$env->use_create_env
		&& $env->has_hook('cloud-config')
		&& $env->can_build_cloud_configs;
	my $wants_director = _bosh_configs_director_buildable($env, %options);

	# A signal while the lock is held has to unwind through the release below
	# instead of killing the process with the lock still on the director.  HUP
	# is in the list because this runs over ssh from a bastion, and a dropped
	# session hangs up every process in it -- which is how a lock outlives the
	# process that took it.
	#
	# The first signal unwinds the work.  Any that follows, including one that
	# was held back while a release ran, is held until every lock has been
	# released and is then raised, because dying between two releases would
	# leave the second lock on its director.
	my $unwinding = 1;
	my $held_signal;
	my $on_signal = sub {
		my ($message) = @_;
		# $unwinding stays set until the work has been left, below, and not
		# until this first die: code inside the work can catch that die, and
		# the next signal then still has to unwind it.
		die $message if $unwinding;
		$held_signal //= $message;
	};
	local $SIG{INT}  = sub { $on_signal->("Interrupted by user\n") };
	local $SIG{TERM} = sub { $on_signal->("Terminated\n") };
	local $SIG{HUP}  = sub { $on_signal->("Hung up\n") };
	local $SIG{QUIT} = sub { $on_signal->("Quit\n") };

	my $err;
	my @uploaded = (); # what reached a director, for a release failure to report
	eval {
		eval {
			# Each director goes on the list before its lock is taken, so that an
			# acquire that wrote the lock and then failed is released below too.
			if ($wants_cloud) {
				push @locked, $bosh;
				_bosh_configs_acquire_network_lock($env, $bosh, $yes);
			}
			if ($wants_director) {
				my $director = _bosh_configs_director_bosh($env);
				push @locked, $director;
				_bosh_configs_acquire_network_lock($env, $director, $yes);
			}

			my ($configs, $notes) = _bosh_configs_provided($env, $bosh, %options);
			unless (@$configs) {
				info(
					"\nNo bosh configs are provided for #C{%s}%s, so there is nothing to upload.",
					$env->name, _bosh_configs_filter_description(%options)
				);
				_bosh_configs_notes($notes);
				# This return leaves only the eval, not the sub, so the locks
				# taken above are still released below.
				return 1;
			}

			my @runtime_builds = ();
			my @runtime_skipped = ();
			my $failures = 0;
			my $compare_failures = 0;
			for my $config (@$configs) {
				_bosh_configs_status($config);
				my $label = _bosh_configs_label($config);

				if ($config->{status} eq 'unsynthesized') {
					error("[[  - >>%s could not be synthesized; see the errors above.", $label);
					$failures++;
					next;
				}
				if ($config->{status} eq 'error') {
					# Excluded from the runtime-config hook's upload as well, which
					# would otherwise upload every enabled build.
					error("[[  - >>%s could not be compared with the director's copy: %s", $label, $config->{compare_failure});
					push @runtime_skipped, $config->{build} if $config->{type} eq 'runtime';
					$compare_failures++;
					next;
				}
				if ($config->{status} eq 'identical') {
					info("[[  - >>%s is #G{already up to date}.", $label);
					push @runtime_skipped, $config->{build} if $config->{type} eq 'runtime';
					# The upload that would have recorded the claims is skipped, so a
					# record left behind by an earlier failed write is repaired here.
					_bosh_configs_sync_claims($env, $config)
						if $config->{type} eq 'cloud' && ref($config->{network_map}) eq 'HASH';
					next;
				}

				_bosh_configs_show_change($config, $label, 'it would be created with');

				unless (_bosh_configs_confirm(sprintf(
					"Upload %s config #C{%s} to #M{%s} BOSH director? [y|n]",
					$config->{type}, $config->{name}, $config->{bosh}->alias
				), $yes, 1)) {
					info("[[  - >>#y{skipped} %s\n", $label);
					push @runtime_skipped, $config->{build} if $config->{type} eq 'runtime';
					next;
				}

				if ($config->{type} eq 'cloud') {
					_bosh_configs_upload_cloud($env, $config);
					push @uploaded, $label;
				} elsif ($config->{type} eq 'cpi') {
					_bosh_configs_upload_cpi($env, $config);
					push @uploaded, $label;
				} else {
					# Runtime configs are uploaded by the kit's runtime-config hook,
					# which also stores any secrets the build generated.
					push @runtime_builds, $config->{build};
				}
			}

			if (@runtime_builds) {
				my $requests = _bosh_configs_runtime_requests($env, $options{name});
				$env->run_hook(
					'runtime-config',
					args => {%$requests, map {($_ => JSON::PP::false)} @runtime_skipped},
					interactive => 0,
				);
				push @uploaded, sprintf("the runtime configs for build%s #C{%s}",
					@runtime_builds == 1 ? '' : 's', join(', ', @runtime_builds));
			}

			_bosh_configs_notes($notes);
			bail(
				"%d bosh config%s could not be synthesized, so %s not uploaded.",
				$failures, $failures == 1 ? '' : 's', $failures == 1 ? 'it was' : 'they were'
			) if $failures;
			bail(
				"%d bosh config%s could not be compared with the director's cop%s, so %s not uploaded.",
				$compare_failures, $compare_failures == 1 ? '' : 's',
				$compare_failures == 1 ? 'y' : 'ies', $compare_failures == 1 ? 'it was' : 'they were'
			) if $compare_failures;
			1;
		};
		$err = $@;
		# Inside the outer eval, so that a signal between the two lands in it
		$unwinding = 0;
		1;
	} or $err = $@;
	# Each release logs its own failure rather than dying, so one that fails
	# neither replaces the error above nor leaves the other director locked.
	my @failed = ();
	for my $director (reverse @locked) {
		push @failed, $director unless defined($director->release_network_lock);
	}
	die $err if $err;
	die $held_signal if defined($held_signal);

	# A pipeline acts on the exit status, so a lock that may still be held
	# fails the command, after every release it owes has been attempted.
	bail(
		"The network claims lock could not be released on %s, so it may still be ".
		"held at %s.  %s before the release failed.\n\n".
		"The error above says why the release failed.  Other deploys and ".
		"#C{bosh-configs upload} runs on %s will wait for the lock until it goes ".
		"stale.  Check it with #C{safe get %s}, and run this command again once the ".
		"cause is fixed.",
		join(' and ', map {"the #M{".$_->alias."} BOSH director"} @failed),
		join(' and ', map {"#C{".$_->network_lock_path."}"} @failed),
		@uploaded
			? "The upload had already finished, and ".join(" and ", @uploaded)." had been uploaded"
			: "The upload had already finished, and nothing was uploaded",
		@failed == 1 ? 'that director' : 'those directors',
		$failed[0]->network_lock_path
	) if @failed;
	return 1;
}

# }}}
# bosh_configs_list - list the configs on the director that belong to this environment {{{
sub bosh_configs_list {
	my ($env, $bosh, %options) = @_;

	my @directors = _bosh_configs_directors($env, $bosh);
	$env->notify(
		"listing the bosh configs on %s that belong to #C{%s}...",
		join(' and ', map {"#M{".$_->alias."}"} @directors), $env->name
	);

	my @rows = _bosh_configs_uploaded($env, $bosh, %options);
	unless (@rows) {
		info(
			"\nNo bosh configs belonging to #C{%s}%s were found on %s.",
			$env->name, _bosh_configs_filter_description(%options),
			join(' or ', map {"#M{".$_->alias."}"} @directors)
		);
		return 1;
	}

	my $table = "| Type | Name | Director | ID | Uploaded | Versions |\n".
	            "|:-----|:-----|:---------|---:|:---------|---------:|\n";
	for my $row (@rows) {
		my $entry = $row->{entry};
		my $id = $entry->{current};
		$table .= sprintf(
			"| %s | %s | %s | %s | %s | %d |\n",
			$row->{type}, $row->{name}, $row->{bosh}->alias,
			$id // '-', ($id ? $entry->{entries}{$id}{date} : '-'),
			scalar(keys %{$entry->{entries}})
		);
	}
	info("\n%s", build_markdown_table($table));
	return 1;
}

# }}}
# bosh_configs_view - print the synthesized config, or the director's copy with --uploaded {{{
sub bosh_configs_view {
	my ($env, $bosh, %options) = @_;

	if ($options{uploaded}) {
		my @rows = _bosh_configs_uploaded($env, $bosh, %options);
		bail(
			"No bosh configs belonging to #C{%s}%s were found on %s.",
			$env->name, _bosh_configs_filter_description(%options),
			join(' or ', map {"#M{".$_->alias."}"} _bosh_configs_directors($env, $bosh))
		) unless @rows;
		for my $row (@rows) {
			my $content = $row->{bosh}->get_config($row->{type}, $row->{name});
			bail(
				"%s config #C{%s} on #M{%s} BOSH director has no current version to show.",
				$row->{type}, $row->{name}, $row->{bosh}->alias
			) unless defined $content;
			_bosh_configs_print($row, $content, sprintf("uploaded to %s", $row->{bosh}->alias));
		}
		return 1;
	}

	$env->notify("synthesizing the bosh configs for #C{%s}...", $env->name);
	my ($configs, $notes) = _bosh_configs_provided($env, $bosh, %options);
	_bosh_configs_notes($notes);
	bail(
		"No bosh configs are provided for #C{%s}%s.",
		$env->name, _bosh_configs_filter_description(%options)
	) unless @$configs;

	my $failures = 0;
	for my $config (@$configs) {
		unless (defined $config->{content}) {
			error("[[  - >>%s could not be synthesized; see the errors above.", _bosh_configs_label($config));
			$failures++;
			next;
		}
		_bosh_configs_print($config, $config->{content}, 'synthesized');
	}
	bail(
		"%d bosh config%s could not be synthesized.",
		$failures, $failures == 1 ? '' : 's'
	) if $failures;
	return 1;
}

# }}}
# bosh_configs_compare - diff each synthesized config against the director's copy {{{
sub bosh_configs_compare {
	my ($env, $bosh, %options) = @_;

	$env->notify(
		"comparing the bosh configs provided for #C{%s} with the director's copies...",
		$env->name
	);
	my ($configs, $notes) = _bosh_configs_provided($env, $bosh, %options);
	unless (@$configs) {
		info(
			"\nNo bosh configs are provided for #C{%s}%s, so there is nothing to compare.",
			$env->name, _bosh_configs_filter_description(%options)
		);
		_bosh_configs_notes($notes);
		return 1;
	}

	for my $config (@$configs) {
		_bosh_configs_status($config);
		my $label = _bosh_configs_label($config);
		if ($config->{status} eq 'unsynthesized') {
			error("[[  - >>%s could not be synthesized; see the errors above.", $label);
		} elsif ($config->{status} eq 'error') {
			error("[[  - >>%s could not be compared with the director's copy: %s", $label, $config->{compare_failure});
		} elsif ($config->{status} eq 'identical') {
			info("[[  - >>%s is #G{identical} to the director's copy.", $label);
		} else {
			_bosh_configs_show_change($config, $label, 'the synthesized config is');
		}
	}
	_bosh_configs_notes($notes);
	return 1;
}

# }}}
# bosh_configs_delete - remove the named config from the director, after confirmation {{{
sub bosh_configs_delete {
	my ($env, $bosh, %options) = @_;

	bail(
		"The delete action needs the name of the config to remove; give it with ".
		"#y{--name} (the #C{list} action shows the names the director holds)."
	) unless defined $options{name};

	if ($env->is_bosh_director
		&& $options{name} eq _bosh_configs_director_name($env)
		&& (!$options{type} || $options{type} eq 'cloud')) {
		bail(
			"Cloud config #C{%s} is the BOSH director's own cloud config, so ".
			"bosh-configs will not delete it.  The director's compilation network ".
			"is defined there, and the network claims in the director's exodus ".
			"record describe it, so without it the director cannot compile ".
			"packages for any deployment.  If the config is wrong, rebuild it with ".
			"#C{genesis %s bosh-configs upload --type cloud --name %s} instead.",
			$options{name}, $env->name, $options{name}
		);
	}

	my @rows = _bosh_configs_uploaded($env, $bosh, %options);
	bail(
		"No bosh config named #C{%s}%s belonging to #C{%s} was found on %s.  Only ".
		"configs named for this environment can be deleted here; use ".
		"#C{genesis %s bosh delete-config} for anything else.",
		$options{name}, ($options{type} ? " of type #C{$options{type}}" : ''),
		$env->name,
		join(' or ', map {"#M{".$_->alias."}"} _bosh_configs_directors($env, $bosh)),
		$env->name
	) unless @rows;
	bail(
		"Config name #C{%s} matches %d configs (%s); specify #y{--type} to pick one.",
		$options{name}, scalar(@rows),
		sentence_join(map {sprintf("%s on %s", $_->{type}, $_->{bosh}->alias)} @rows)
	) if @rows > 1;

	my ($row) = @rows;
	unless (_bosh_configs_confirm(sprintf(
		"Delete %s config #C{%s} from #M{%s} BOSH director? [y|n]",
		$row->{type}, $row->{name}, $row->{bosh}->alias
	), $options{yes}, 0)) {
		info("[[  - >>#y{skipped}\n");
		return 1;
	}

	info({pending => 1},
		"[[  - >>deleting %s config #C{%s} from #M{%s} BOSH director...",
		$row->{type}, $row->{name}, $row->{bosh}->alias
	);
	$row->{bosh}->delete_config($row->{type}, $row->{name});
	info "#G{done}";
	return 1;
}

# }}}

# Internal helpers for the bosh-configs actions {{{
# _bosh_configs_provided - synthesize the configs the environment provides, honoring --type and --name {{{
sub _bosh_configs_provided {
	my ($env, $bosh, %options) = @_;
	my @configs = ();
	my @notes = ();
	my %wanted = map {$_ => 1} ($options{type} ? ($options{type}) : @BOSH_CONFIG_TYPES);
	my $name = $options{name};

	# A director environment's cloud configs come in two parts.  The
	# parent-side one, <env>.<type>, lives on the director that deploys this
	# one; the director's own, <env>.<type>.director, lives on the director
	# itself.  A create-env director has no deploying director, so only the
	# second applies to it.
	if ($wanted{cloud}) {
		if ($env->use_create_env) {
			push @notes, sprintf(
				"a create-env director has no deploying director, so the parent-side ".
				"cloud config #C{%s} does not apply to it.",
				$env->bosh_config_name
			) if !defined($name) || $name eq $env->bosh_config_name;
		} elsif (!$env->has_hook('cloud-config')) {
			push @notes, sprintf(
				"kit #C{%s} provides no cloud-config hook, so no cloud config is synthesized.",
				$env->kit->id
			);
		} elsif (!$env->can_build_cloud_configs) {
			push @notes, "cloud configs are not managed by genesis for this environment.";
		} elsif (!defined($name) || $name eq $env->bosh_config_name) {
			my ($content, $network_map) = $env->run_hook('cloud-config');
			push @configs, {
				type        => 'cloud',
				name        => $env->bosh_config_name,
				bosh        => $bosh,
				content     => $content,
				network_map => $network_map,
			};
		}
	}

	if ($wanted{cloud}) {
		my ($director_config, $director_notes) = _bosh_configs_director_config($env, %options);
		push @configs, $director_config if $director_config;
		push @notes, @$director_notes;
	}

	if ($wanted{cpi}) {
		if ($env->use_create_env) {
			push @notes, "cpi configs do not apply to a create-env director.";
		} elsif (!$env->has_hook('cpi-config')) {
			push @notes, sprintf(
				"kit #C{%s} provides no cpi-config hook, so no cpi config is synthesized.",
				$env->kit->id
			);
		} elsif (!$env->is_ocfp || !$env->cpi_enabled) {
			push @notes, "cpi configs are not managed by genesis for this environment.";
		} elsif (!defined($name) || $name eq ($env->cpi_name // '')) {
			my $results = scalar $env->run_hook(
				'cpi-config', credhub_prefix => $env->cpi_credhub_base
			);
			bail(
				"The cpi-config hook reported errors: %s", $results->{error}
			) if $results->{error};
			push @configs, {
				type       => 'cpi',
				name       => $env->cpi_name,
				bosh       => $bosh,
				content    => $results->{content},
				cpi_config => $results,
			};
		}
	}

	if ($wanted{runtime}) {
		if (!$env->has_hook('runtime-config')) {
			push @notes, sprintf(
				"kit #C{%s} provides no runtime-config hook, so no runtime configs are synthesized.",
				$env->kit->id
			);
		} elsif (my $requests = _bosh_configs_runtime_requests($env, $name)) {
			my $collected = eval {
				$env->run_hook('runtime-config', args => $requests, collect => 1);
			};
			if (my $err = $@) {
				chomp($err);
				push @notes, sprintf("runtime configs could not be synthesized: %s", $err);
			} else {
				my $target = $env->is_bosh_director
					? scalar($env->get_target_bosh(self => 1))
					: $bosh;
				for my $entry (@{$collected // []}) {
					next if defined($name) && $name ne $entry->{name};
					push @configs, {
						type        => 'runtime',
						name        => $entry->{name},
						bosh        => $target,
						content     => $entry->{content},
						build       => $entry->{build},
						description => $entry->{description},
					};
				}
			}
		} elsif (!defined($name)) {
			push @notes, sprintf(
				"kit #C{%s} provides a runtime-config hook, but the environment enables ".
				"no runtime configs under #C{bosh-configs.runtime}.",
				$env->kit->id
			);
		}
	}

	return (\@configs, \@notes);
}

# }}}
# _bosh_configs_director_name - the name of a director environment's own cloud config {{{
sub _bosh_configs_director_name {
	my ($env) = @_;
	return join('.', $env->name, $env->type, 'director');
}

# }}}
# _bosh_configs_director_bosh - the director that holds a director environment's own cloud config {{{
sub _bosh_configs_director_bosh {
	my ($env) = @_;
	# The same director the post-deploy hook uploads the config to: the
	# director itself, which get_target_bosh picks unasked for create-env.
	return scalar($env->get_target_bosh({self => !$env->use_create_env}));
}

# }}}
# _bosh_configs_director_selected - whether --type and --name select a director environment's own cloud config {{{
sub _bosh_configs_director_selected {
	my ($env, %options) = @_;
	return 0 unless $env->is_bosh_director;
	return 0 if $options{type} && $options{type} ne 'cloud';
	return 0 if defined($options{name}) && $options{name} ne _bosh_configs_director_name($env);
	return 1;
}

# }}}
# _bosh_configs_director_buildable - whether a director environment's own cloud config is selected and can be built {{{
sub _bosh_configs_director_buildable {
	my ($env, %options) = @_;
	return 0 unless _bosh_configs_director_selected($env, %options);
	return 0 unless $env->can_build_cloud_configs;
	return $env->has_hook('cloud-config', purpose => 'director') ? 1 : 0;
}

# }}}
# _bosh_configs_director_config - synthesize a director environment's own cloud config, or say why not {{{
sub _bosh_configs_director_config {
	my ($env, %options) = @_;
	return (undef, []) unless _bosh_configs_director_selected($env, %options);

	my $name = _bosh_configs_director_name($env);
	return (undef, [sprintf(
		"the director's own cloud config #C{%s} is not managed by genesis for this environment.",
		$name
	)]) unless $env->can_build_cloud_configs;
	return (undef, [sprintf(
		"kit #C{%s} provides no cloud-config-director hook, so the director's own ".
		"cloud config #C{%s} is not synthesized.",
		$env->kit->id, $name
	)]) unless $env->has_hook('cloud-config', purpose => 'director');

	my ($content, $network_map) = $env->run_hook('cloud-config', purpose => 'director');
	return ({
		type        => 'cloud',
		name        => $name,
		bosh        => _bosh_configs_director_bosh($env),
		content     => $content,
		network_map => $network_map,
		exodus_path => $env->exodus_base.'/network',
	}, []);
}

# }}}
# _bosh_configs_runtime_requests - the runtime-config hook requests for the enabled builds, or for one named config {{{
sub _bosh_configs_runtime_requests {
	my ($env, $name) = @_;
	my $enabled = $env->lookup('bosh-configs.runtime', undef);
	$enabled = {} unless ref($enabled) eq 'HASH';

	if (defined $name) {
		my $prefix = $env->bosh_config_name.'.';
		return undef unless index($name, $prefix) == 0 && length($name) > length($prefix);
		# A director's own cloud config shares the prefix but is no runtime build
		return undef if $env->is_bosh_director && $name eq _bosh_configs_director_name($env);
		my $build = substr($name, length($prefix));
		my $opts = ref($enabled->{$build}) eq 'HASH' ? $enabled->{$build} : {};
		return {$build => $opts};
	}
	return keys(%$enabled) ? $enabled : undef;
}

# }}}
# _bosh_configs_status - compare a synthesized config with the director's copy and record the outcome on it {{{
sub _bosh_configs_status {
	my ($config) = @_;
	my $bosh = $config->{bosh};

	unless (defined $config->{content}) {
		$config->{status} = 'unsynthesized';
		return $config->{status};
	}
	unless ($bosh->has_config($config->{type}, $config->{name})) {
		$config->{status} = 'missing';
		return $config->{status};
	}

	my $uploaded = $bosh->get_config($config->{type}, $config->{name});
	my ($diff, $rc) = spruce_diff(
		{content => $uploaded,          label => 'uploaded'},
		{content => $config->{content}, label => 'synthesized'}
	);
	$config->{uploaded} = $uploaded;
	# spruce exits 2 or more when it cannot compare the two, and its output
	# is then the reason, not a diff.  The reason can quote either config,
	# so only its exit status and kinds of failure are kept.
	if ($rc > 1) {
		$config->{compare_failure} = Genesis::compare_failure($rc, $diff);
		$config->{status} = 'error';
		return $config->{status};
	}
	$config->{diff}     = $diff;
	$config->{status}   = $rc ? 'different' : 'identical';
	return $config->{status};
}

# }}}
# _bosh_configs_show_change - describe a missing or different config {{{
#
# A config can carry credentials, such as a CPI's API key, so the log gets
# the config's identity, its status, and how many paths differ, and the
# config or its diff goes only to the terminal, as private output.
sub _bosh_configs_show_change {
	my ($config, $label, $missing_intro) = @_;
	if ($config->{status} eq 'missing') {
		my $size = Genesis::change_counts(undef, $config->{content});
		info(
			"[[  - >>%s is #R{missing} from the director (%s); %s:",
			$label, $size // 'its paths could not be counted', $missing_intro
		);
		info({private => 1}, "\n%s", $config->{content});
	} else {
		my $size = Genesis::change_counts($config->{uploaded}, $config->{content});
		info(
			"[[  - >>%s is #Y{different} from the director's copy (%s):",
			$label, $size // 'its changes could not be counted'
		);
		info({private => 1}, "\n%s\n", $config->{diff});
	}
	return 1;
}

# }}}
# _bosh_configs_status_label - colored status word for the summary table {{{
sub _bosh_configs_status_label {
	my ($config) = @_;
	my %labels = (
		identical     => '#G{identical}',
		different     => '#Y{different}',
		missing       => '#R{missing}',
		unsynthesized => '#R{not synthesized}',
		error         => '#R{could not compare}',
	);
	return $labels{$config->{status} // ''} // '#R{unknown}';
}

# }}}
# _bosh_configs_label - describe a config for progress lines {{{
sub _bosh_configs_label {
	my ($config) = @_;
	return sprintf(
		"%s config #C{%s} on #M{%s}",
		$config->{type}, $config->{name}, $config->{bosh}->alias
	);
}

# }}}
# _bosh_configs_filter_description - describe the --type and --name filters in effect {{{
sub _bosh_configs_filter_description {
	my (%options) = @_;
	my @parts = ();
	push @parts, "of type #C{$options{type}}" if $options{type};
	push @parts, "named #C{$options{name}}" if defined $options{name};
	return @parts ? ' '.join(' and ', @parts) : '';
}

# }}}
# _bosh_configs_notes - print the reasons a config type was left out {{{
sub _bosh_configs_notes {
	my ($notes) = @_;
	info("\n#Yi{Note:} %s", $_) for @{$notes // []};
	return 1;
}

# }}}
# _bosh_configs_print - print a config's content on stdout under a heading {{{
sub _bosh_configs_print {
	my ($config, $content, $source) = @_;
	info("\n#Cu{%s config %s} #Ki{(%s)}", $config->{type}, $config->{name}, $source);
	# Configs can carry credentials, such as a CPI's API key, so the content
	# goes to stdout and never to a log file.
	output({raw => 1, private => 1, data => 1}, "%s", $content);
	return 1;
}

# }}}
# _bosh_configs_confirm - ask before changing the director, unless --yes was given {{{
sub _bosh_configs_confirm {
	my ($question, $yes, $default) = @_;
	return 1 if $yes;
	bail(
		"Not in a controlling terminal, so cannot prompt for confirmation.  Use ".
		"#y{--yes} to skip the confirmation prompt."
	) unless in_controlling_terminal;
	return prompt_for_boolean($question, $default) ? 1 : 0;
}

# }}}
# _bosh_configs_directors - the directors that may hold this environment's configs {{{
sub _bosh_configs_directors {
	my ($env, $bosh) = @_;
	my @directors = grep {defined} ($bosh);
	if ($env->is_bosh_director) {
		my $self_director = eval { scalar($env->get_target_bosh(self => 1)) };
		push @directors, $self_director
			if $self_director && !grep {$_->alias eq $self_director->alias} @directors;
	}
	return @directors;
}

# }}}
# _bosh_configs_belongs_to_env - whether a director config name is one this environment owns {{{
sub _bosh_configs_belongs_to_env {
	my ($env, $type, $name) = @_;
	my $base = $env->bosh_config_name;
	return 1 if $name eq $base;
	return 1 if index($name, "$base.") == 0;
	return 1 if $type eq 'cpi'
		&& $env->has_hook('cpi-config')
		&& $env->cpi_enabled
		&& ($env->cpi_name // '') eq $name;
	return 0;
}

# }}}
# _bosh_configs_uploaded - the environment's configs currently on the directors, honoring --type and --name {{{
sub _bosh_configs_uploaded {
	my ($env, $bosh, %options) = @_;
	my @rows = ();
	for my $director (_bosh_configs_directors($env, $bosh)) {
		my $configs = $director->configs;
		for my $type (sort keys %$configs) {
			next if $options{type} && $options{type} ne $type;
			for my $name (sort keys %{$configs->{$type}}) {
				next if defined($options{name}) && $options{name} ne $name;
				next unless _bosh_configs_belongs_to_env($env, $type, $name);
				push @rows, {
					type  => $type,
					name  => $name,
					bosh  => $director,
					entry => $configs->{$type}{$name},
				};
			}
		}
	}
	return @rows;
}

# }}}
# _bosh_configs_acquire_network_lock - take the network claims lock before synthesizing a cloud config {{{
sub _bosh_configs_acquire_network_lock {
	my ($env, $bosh, $yes) = @_;

	info({pending => 1},
		"[[  - >>checking for existing network claims lock on #M{%s} BOSH director...",
		$bosh->alias
	);
	my $current_lock = $bosh->check_network_lock;
	if ($current_lock->{status} eq 'unlocked') {
		info "#G{available}";
	} elsif ($current_lock->{status} eq 'locked') {
		info "#r{locked} %s", $current_lock->{description};
		bail(
			"Network claims are currently locked -- cannot upload a cloud config now!\n\n".
			"The network claims lock on the #M{%s} BOSH director is held %s%s.  This ".
			"usually means a deploy, or another #C{bosh-configs upload}, against this ".
			"director is running now or is waiting at a prompt.  Wait for it to finish, ".
			"then upload again.  If no such process is running, the lock goes stale 30 ".
			"minutes after it was taken, and the next upload offers to clear it.",
			$bosh->alias, $current_lock->{description} // 'by another process',
			defined($current_lock->{path}) ? sprintf(", and is stored at #C{%s}", $current_lock->{path}) : ''
		);
	} elsif ($current_lock->{status} eq 'stale') {
		info "#y{locked (stale)} %s", $current_lock->{description};
		if ($yes) {
			# proceed
		} elsif (in_controlling_terminal) {
			prompt_for_boolean(
				"Clear the stale network claims lock and continue? [y|n]", 0
			) or bail "Aborted by user!";
		} else {
			bail(
				"Network claims are locked with a stale lock: %s\n\nRerun with #y{--yes} ".
				"to clear it.", $current_lock->{description}
			);
		}
		# Only the stale lock shown above is cleared; one that another process
		# has taken since is left for the acquire below to refuse.
		info($bosh->clear_network_lock(stale => $current_lock)
			? "[[  - >>stale network claims lock cleared."
			: "[[  - >>stale network claims lock was already cleared or taken by another process.");
	}

	info({pending => 1},
		"[[  - >>acquiring network claims lock on #M{%s} BOSH director...", $bosh->alias
	);
	$bosh->acquire_network_lock();
	info "#G{done}";
	return 1;
}

# }}}
# _bosh_configs_upload_cloud - upload a cloud config and record its network claims, as the deploy path does {{{
sub _bosh_configs_upload_cloud {
	my ($env, $config) = @_;
	my $bosh = $config->{bosh};

	# A prompt since the lock was taken can wait past its stale timeout, and
	# another process may have cleared and taken it in the meantime.
	$bosh->ensure_network_lock_held('upload the cloud config');

	# Read before the director is changed, so a record that cannot be read
	# stops the upload instead of leaving it half done.
	my $stored = ref($config->{network_map}) eq 'HASH'
		? _bosh_configs_claims_stored($env, $config) : undef;

	info({pending => 1},
		"[[  - >>uploading cloud config #C{%s} to #M{%s} BOSH director...",
		$config->{name}, $bosh->alias
	);
	my ($out, $rc, $err) = $bosh->upload_config($config->{content}, 'cloud', $config->{name});
	if ($rc) {
		info "#R{failed}";
		bail(
			"Failed to upload cloud config %s to BOSH director: bosh exited %d (%s)",
			$config->{name}, $rc, Genesis::failure_summary($err, $out)
		);
	}
	info "#G{done}";

	_bosh_configs_write_claims($env, $config, $stored, uploaded => 1)
		if ref($config->{network_map}) eq 'HASH';
	return 1;
}

# }}}
# _bosh_configs_claims_target - the vault and path of the network record a cloud config's claims are written to {{{
sub _bosh_configs_claims_target {
	my ($env, $config) = @_;
	# A director's own cloud config names the director's own exodus record,
	# the one post-deploy writes; any other cloud config's claims belong
	# under the director that holds it.
	return $config->{exodus_path}
		? ($env->vault, $config->{exodus_path})
		: ($config->{bosh}->vault, $config->{bosh}->exodus_path.'/network');
}

# }}}
# _bosh_configs_claims_differ - whether the stored network record holds other claims than a cloud config's network map {{{
sub _bosh_configs_claims_differ {
	my ($stored, $map) = @_;
	my $json = JSON::PP->new->canonical;
	return $json->encode(Genesis::Env::NetworkClaims::claims_flat($stored))
		ne $json->encode(Genesis::Env::NetworkClaims::claims_flat($map));
}

# }}}
# _bosh_configs_claims_stored - the network record stored in exodus for a cloud config's claims, empty when none was written {{{
sub _bosh_configs_claims_stored {
	my ($env, $config) = @_;
	my ($vault, $path) = _bosh_configs_claims_target($env, $config);
	# Strict, because a read that failed would look like a record with no
	# claims in it, and the write that follows clears the record.  Only a
	# record that was never written is empty.
	return $vault->get_path_strict($path) // {};
}

# }}}
# _bosh_configs_sync_claims - write the claims of an up-to-date cloud config when the stored record differs from them {{{
sub _bosh_configs_sync_claims {
	my ($env, $config) = @_;
	my $stored = _bosh_configs_claims_stored($env, $config);
	return 0 unless _bosh_configs_claims_differ($stored, $config->{network_map});

	my (undef, $path) = _bosh_configs_claims_target($env, $config);
	info(
		"[[  - >>the network claims recorded at #C{%s} #Y{differ} from the ones %s builds, ".
		"so they will be written.", $path, _bosh_configs_label($config)
	);
	_bosh_configs_write_claims($env, $config, $stored, uploaded => 0);
	return 1;
}

# }}}
# _bosh_configs_write_claims - record a cloud config's network map in the exodus network record, after saying what it changes {{{
sub _bosh_configs_write_claims {
	my ($env, $config, $stored, %opts) = @_;
	my $bosh = $config->{bosh};
	my ($network_vault, $network_path) = _bosh_configs_claims_target($env, $config);

	# The write clears the director's whole network record, so a process
	# that lost the lock would wipe the claims of the one that holds it.
	$bosh->ensure_network_lock_held('write the network claims');

	Genesis::Env::NetworkClaims::claims_summary($network_path, $stored, $config->{network_map}, say_unchanged => 1);

	info({pending => 1},
		"[[  - >>submitting network claims for #C{%s} to #M{%s} BOSH director...",
		$env->name, $bosh->alias
	);
	eval {
		$network_vault->set_path(
			$network_path, $config->{network_map}, flatten => 1, clear => 1
		);
		1;
	} or do {
		# Kept before info runs, which can reset $@
		my $err = $@ || 'no error was reported';
		info "#R{failed}";
		bail(
			"Cloud config #C{%s} %s, but the network map could not be ".
			"updated at #C{%s}:\n\n%s\n\nThe director now holds the new cloud ".
			"config while that record may be empty or out of date, because the ".
			"write clears the record before filling it.  This usually means the ".
			"vault is sealed or unreachable, or the token has expired or cannot ".
			"write that path.  Check #C{safe target} and #C{safe get %s}, restore ".
			"the record from a saved copy if it is empty, and then run #C{%s ".
			"bosh-configs upload --type cloud --name %s -y}, which finds the ".
			"cloud config already up to date on the director and writes the claims.",
			$config->{name}, $opts{uploaded} ? 'was uploaded' : 'is on the director',
			$network_path, $err, $network_path,
			scalar($env->get_call_path_with_env), $config->{name}
		);
	};
	info "#G{done}";
	return 1;
}

# }}}
# _bosh_configs_upload_cpi - upload a cpi config and generate its CredHub secrets through the shared fixer {{{
sub _bosh_configs_upload_cpi {
	my ($env, $config) = @_;
	my $result = $env->_fix_cpi_config(
		($config->{status} eq 'missing' ? 'missing' : 'changed'),
		{
			cpi_config => $config->{cpi_config},
			name       => $config->{name},
			director   => $config->{bosh},
		},
		noprompt => 1,
	);
	bail(
		"Could not upload cpi config #C{%s}: %s", $config->{name}, $result->{msg}
	) unless ($result->{result} // '') eq 'ok';
	return 1;
}

# }}}
# }}}

1;
# vim: fdm=marker:foldlevel=1:noet
