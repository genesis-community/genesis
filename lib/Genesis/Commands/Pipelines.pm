package Genesis::Commands::Pipelines;

use strict;
use warnings;

use Genesis;
use Genesis::State;
use Genesis::Term qw/bullet boxed/;
use Genesis::Commands;
use Genesis::Exit qw/CONFIG ABORTED TEMPFAIL UNAVAILABLE DATAERR/;
use Genesis::Config;
use Genesis::Top;
use Genesis::Env;
use Genesis::CI::Legacy qw//;
use Genesis::CI::Compiler;
use Genesis::CI::Marker ();
use Genesis::CI::ProviderCompiler;
use Genesis::CI::Preflight;
use Genesis::CI::ProviderRegistry;
use Genesis::CI::Publish;
use Genesis::CI::PullRequest;
use Genesis::CI::Report;
use Genesis::CI::RunFailure qw/one_line/;
use Genesis::CI::Status;
use Genesis::CI::Walk;
use Service::Git;
use Service::Vault::Remote;

use File::Basename qw/dirname/;
use File::Path qw/rmtree/;
use JSON::PP;
use Sys::Hostname ();

# The init file says who owns the branch, because an operator who finds it
# in a fresh clone has nothing else to read.
use constant INIT_FILE_BODY =>
	"This branch is managed by genesis pipeline-apply.\n";

### Public Commands {{{

# embed - embed Genesis binary in the repository {{{
sub embed {
	command_usage(1) if @_;
	Genesis::Top->new('.')->embed($ENV{GENESIS_CALLBACK_BIN} || $0);
}

# }}}
# apply - give the pipeline its shape on every provider (replaces repipe) {{{
sub apply {
	my $opts = get_options;

	command_usage(1, "Cannot specify both --paused|-P and --unpaused|-U.")
		if $opts->{paused} && $opts->{unpaused};

	# Read raw, ahead of the vault _get_top connects to.
	_refuse_disabled_pipeline();

	my $top = _get_top($opts);
	$top->read_shape_from_worktree if $opts->{'dry-run'}; # a preview (D112)

	my $platform = $top->pipeline_provider_type // 'manual';

	my $git = $top->git;

	# Read once and handed to every stage, so none can disagree on what a dry run is.
	my $dry_run = $opts->{'dry-run'} ? 1 : 0;
	my @scratch = $platform eq 'manual'
		? ()
		: grep {$opts->{$_}} qw/output-dir debug-dir/;

	# The name is given where it says more than the type does.  A shape that
	# cannot be read is refused below, in its own words, not here.
	my $named_as = eval {$top->pipeline_name};
	if (defined $named_as && length $named_as && $named_as ne $top->type) {
		info("\n#G{Applying the} #C{\"%s\"} #G{pipeline} for #C{%s}\n", $named_as, $top->type);
	} else {
		info("\n#G{Applying the pipeline} for #C{%s}\n", $top->type);
	}
	info(
		"#Yi{This is a dry run.  Nothing below is written to the repository, ".
		"the remote, or the vault%s.}\n",
		@scratch == 1 ? sprintf(', and --%s still fills its own directory',
			$scratch[0])
		: @scratch     ? ', and --output-dir and --debug-dir still fill their '.
			'own directories'
		: ''
	) if $dry_run;
	_preview_shape($top) if $dry_run;

	# rev-parse answers a missing ref with its own error text, which would be recorded.
	bail(
		{exitcode => CONFIG},
		"Refusing to apply.  The branch #C{%s} is not in this clone, and the ".
		"apply records the commit it applied from.\n\n".
		"Fetch it, or create it, then run #C{genesis pipeline-apply} again.  ".
		"No branch was created and no record was written.",
		$top->control_branch
	) unless $git->branch_exists($top->control_branch);

	# Every task runs the Genesis embedded at control, so it has to be the
	# one compiling the pipeline here (D189).  A manual provider has no task.
	_check_embedded_genesis($top,
		dry_run     => $dry_run,
		mismatch_ok => $opts->{'embed-mismatch-ok'},
	) unless $platform eq 'manual';

	# The token the apply acts on GitHub with: the one the configuration
	# names in the provider's store, which is known to be this repository's,
	# else the shell's, which may be there for another reason (D177).  The
	# store's stands in for the shell's from here to the end of the apply.
	my $shell_value = $ENV{GITHUB_AUTH_TOKEN};
	my $shell_token = $shell_value ? 1 : 0;
	my $named       = $top->pipeline_github_token(skip_vault => $opts->{'skip-vault'});
	my $no_token    = $named->{why};
	local $ENV{GITHUB_AUTH_TOKEN} = $named->{token} if defined $named->{token};

	# The host is asked about the repository before anything is cut (D118).
	Genesis::CI::Preflight::refuse_once(
		problems => [Genesis::CI::Preflight::host_repository_problems($top, $top->github_client,
			token => _token_called($named))],
		action   => 'apply',
		outcome  => 'No branch was created and no pipeline was set.',
	) if $ENV{GITHUB_AUTH_TOKEN} && !$dry_run;

	# And the fly target, which is each operator's own (D86), with the fly
	# that will be run there: found, recent enough and logged in.  All of it
	# ahead of the compile, which is long, and of everything the apply writes
	# before it tells fly to set the pipeline.
	if ($platform eq 'concourse' && !$dry_run) {
		my $provider = $top->pipeline_provider(
			(defined $opts->{target} ? (target => $opts->{target}) : ()),
		);
		my $found = $provider->target_found;
		Genesis::CI::Preflight::refuse_once(
			problems => [Genesis::CI::Preflight::problem(CONFIG, $found->{refusal})],
			action   => 'apply',
			outcome  => 'No branch was created and no pipeline was set.',
		) if $found->{refusal};

		# Only where fly will be run: an apply to a directory sets nothing.
		unless ($opts->{'output-dir'}) {
			$provider->check_prereqs() or exit 86;
			my $logged_out = $provider->login_problem;
			Genesis::CI::Preflight::refuse_once(
				problems => [Genesis::CI::Preflight::problem(CONFIG, $logged_out)],
				action   => 'apply',
				outcome  => 'No branch was created and no pipeline was set.',
			) if $logged_out;
		}
	}

	# Compiled before anything is written (T384).
	my $result = $platform eq 'manual' ? undef : _compile_pipeline($top, $platform);

	# The webhook token the pipeline references, ahead of the check that
	# would otherwise find it missing (D145).
	# Neither says anything of its own: the secret check below reports what
	# each did, on the lines of the secrets it did it to.
	my ($webhook_token, %written, @directors);
	if ($platform eq 'concourse') {
		($webhook_token, my $did) = _apply_webhook_token($top,
			dry_run    => $dry_run,
			skip_vault => $opts->{'skip-vault'},
			rotate     => $opts->{'rotate-webhook-token'},
		);
		$written{_webhook_reference()} = $did if $did;

		# The credentials each director's config checks read (D149).
		@directors = _apply_director_credentials($top, $result->{ast},
			dry_run    => $dry_run,
			skip_vault => $opts->{'skip-vault'},
		);
	}

	# Every secret it references, where Concourse will read it, before
	# anything is set (D142).
	_check_pipeline_secrets($top, $result->{output}{'pipeline.yml'},
		dry_run    => $dry_run,
		skip_vault => $opts->{'skip-vault'},
		missing_ok => $opts->{'missing-secrets-ok'},
		written    => \%written,
		directors  => \@directors,
	) if $platform eq 'concourse';

	_apply_init_branches($top, $git, dry_run => $dry_run);

	# The settings on GitHub have a heading of their own, whether they are
	# set, previewed or skipped, so they stand apart from the branches.
	my $settings_on = eval {$top->source_control_repository};
	info("\n#G{Branch protection%s}%s",
		$platform eq 'concourse' ? ' and the push hook' : '',
		defined $settings_on ? ", on #C{$settings_on}" : '');

	if ($ENV{GITHUB_AUTH_TOKEN}) {
		_say_github_token($named, $shell_token);
		my $owner_repo = $top->source_control_repository;
		# Whether control names code owners, whose review every branch that
		# requires a pull request then requires (D218).
		my ($owners) = $top->codeowners_at($top->git, $top->git->sha($top->control_branch));
		info("  #C{%s} names the code owners, so a code owner's review is ".
			"required on every branch that requires a pull request", $owners
		) if defined $owners;
		my @branches = ({
			branch => $top->control_branch,
			rules  => _protection_rules_for($top, $top->control_branch,
				control => 1, code_owners => defined $owners),
		});

		# The topology's normalised require_pr, the reader the pipeline runs by.
		my $topology = $top->pipeline_topology;
		for my $name (@{$topology->{order}}) {
			my $branch = $top->branch_for($name);
			push @branches, {
				branch => $branch,
				rules  => _protection_rules_for($top, $branch,
					require_pr  => $topology->{nodes}{$name}{require_pr},
					code_owners => defined $owners),
			};
		}
		# The rulesets and the hook need admin on the repository, so with
		# two tokens to hand they are made by one that has it (D191).
		my $admin_gh = _admin_github_client($top, $owner_repo, $named, $shell_value,
			hook => $platform eq 'concourse');
		_apply_branch_protection(
			$admin_gh, $owner_repo,
			branches => \@branches,
			dry_run  => $dry_run,
		);
		_apply_webhook_hook($top, $admin_gh, $owner_repo,
			token => $webhook_token, dry_run => $dry_run) if $platform eq 'concourse';
	} else {
		info(
			"  #Yi{skipped} the branch protection, because ".
			"#C{GITHUB_AUTH_TOKEN} is not set%s", $no_token // ''
		);
		_apply_webhook_hook($top, undef, undef, dry_run => $dry_run,
			no_token => $no_token) if $platform eq 'concourse';
	}

	# What the pipeline left for environments whose files are gone (D153).
	# A report with a gap in it is the apply's to answer for when it ends,
	# with the code the report answers: 0 where it read everything.
	my $ending = _apply_orphans($top, $git,
		($ENV{GITHUB_AUTH_TOKEN}
			? (gh => $top->github_client, owner_repo => $top->source_control_repository) : ()),
		dry_run    => $dry_run,
		cleanup    => $opts->{'cleanup-orphans'},
		yes        => $opts->{yes},
		skip_vault => $opts->{'skip-vault'},
	) || 0;

	_apply_records($top,
		control_commit => $git->sha($top->control_branch),
		provider       => $platform,
		skip_vault     => $opts->{'skip-vault'},
		dry_run        => $dry_run,
	);

	if ($platform eq 'manual') {
		info("\n%s", _manual_pipeline_notice());
		exit $ending;
	}

	_dump_debug_artifacts($opts->{'debug-dir'}, $result, $platform)
		if $opts->{'debug-dir'};

	my $ast    = $result->{ast};
	my $output = $result->{output};
	my $name   = $ast->metadata->{name}
		or bail("Pipeline AST has no name defined");

	if (my $out_dir = $opts->{'output-dir'}) {
		mkdir_or_fail($out_dir);
		for my $file (sort keys %$output) {
			mkfile_or_fail("$out_dir/$file", $output->{$file});
			info("Wrote #C{%s/%s}", $out_dir, $file);
		}
		mkfile_or_fail("$out_dir/ast.json",
			JSON::PP->new->pretty->canonical->encode({%$ast}));
		info("Wrote #C{%s/ast.json}", $out_dir);
		exit $ending;
	}

	if ($platform eq 'concourse') {
		my $provider = $result->{provider};
		my $compiler = $result->{compiler};

		if ($opts->{'dry-run'}) {
			my $yaml = $output->{'pipeline.yml'}
				or bail("Concourse provider did not produce pipeline.yml");
			output({raw => 1}, $yaml);
			exit $ending;
		}

		# A target only where the operator names one; fly resolves it otherwise (D86).
		# A flag says the pause state for this run; the key does otherwise (D184).
		my %deploy_opts = (
			  $opts->{paused}   ? (pipeline_state => 'paused')
			: $opts->{unpaused} ? (pipeline_state => 'unpaused')
			:                     ());
		$deploy_opts{target} = $opts->{target} if defined $opts->{target};
		$compiler->deploy(%deploy_opts, yaml => $output->{'pipeline.yml'},
			pipeline_name => $name, yes => $opts->{yes});

	} elsif ($platform eq 'github-actions') {
		# Unreached today: the registry refuses the type first.  See the POD.
		if ($opts->{'dry-run'}) {
			for my $file (sort keys %$output) {
				output "#G{--- %s ---}", $file;
				output({raw => 1}, $output->{$file});
			}
			exit $ending;
		}
		for my $file (sort keys %$output) {
			my $path = ".github/workflows/$file";
			mkdir_or_fail(dirname($path));
			mkfile_or_fail($path, $output->{$file});
			info("Wrote #C{%s}", $path);
		}
		info("GitHub Actions workflows written. Commit and push to activate.");

	} else {
		bail("Unsupported platform '%s' for pipeline apply", $platform);
	}

	exit $ending;
}

# }}}
# pipeline_status - report where every environment stands {{{
#
# The read model for the pipeline.  The command refreshes unless --no-refresh
# says otherwise, computes the deployment root's record from the walk, and
# renders it as JSON or as the tree.  It writes nothing.
sub pipeline_status {

	# A propagate in this clone stands on a deployment branch while it
	# delivers, and that branch holds no .genesis/config, so there is nothing
	# here for a status to open.  Where the lock file names such a run, the
	# status says so rather than that this is no repository at all (D115,
	# noted 2026-10-12).
	unless (Genesis::Top->is_repo('.')) {
		require Service::Git::Session;
		my $holder = eval {Service::Git::Session->lock_holder(Service::Git->new('.'))};
		bail({exitcode => TEMPFAIL},
			"Refusing to run #C{genesis pipeline-status}.  A propagate is in progress ".
			"in this clone (process %s: %s), and it stands on a deployment branch ".
			"while it delivers, so there is no pipeline here to read.  Run ".
			"#C{genesis pipeline-status} again once it finishes, or from another clone.",
			$holder->{pid}, $holder->{command} // 'genesis propagate'
		) if $holder;
	}

	my $top = Genesis::Top->new('.');

	# A disowned pipeline is refused by the read model, once it has read the
	# shape from R's control, and before anything reaches standard output.
	my $git     = Service::Git->new('.');
	my $refresh = get_options->{'no-refresh'} ? 0 : 1;

	# The refresh's events are said as the read model raises them, which is
	# before the walk runs, so a walk that refuses below still leaves the
	# operator an account of the control ref the refresh created.  They go to
	# standard error, because standard output carries the report alone and a
	# consumer reading the JSON off that stream should find nothing else on
	# it.
	my $record = Genesis::CI::Status::status_records($top,
		git       => $git,
		refresh   => $refresh,
		on_events => sub { info("  #Gi{%s}", $_) for @_ },
	);

	# The rendered text goes through a '%s' format, because output reads its
	# first argument as one and both a commit subject and a JSON string can
	# carry a percent sign.
	output({raw => 1}, '%s', get_options->{json}
		? Genesis::CI::Status::render_json($record)
		: Genesis::CI::Status::render_tree($record, stale => !$refresh,
			standing_on => $git->checked_out_branch));

	# The report is printed whole, and the exit says whether it is: a row
	# whose record could not be read is on it with its reason, and a reader
	# of the exit alone is not told the report read everything.
	exit(Genesis::CI::Status::exit_code($record));
}

# }}}
# pipeline_hold - set the propagation hold on one environment or the root {{{
#
# The hold has two forms, one environment or every environment in the
# deployment root, and the reason is required in both.  The environment is the
# CLI's own <env> prefix, which set_top_path has already resolved by the time
# we are called, so two arguments mean an environment and a reason, and one
# argument is read against the deployment root to find out which of the two it
# is.  The two forms differ in what fills the list and in nothing else, so the
# body is written once.
#
# A pipeline that is not enabled is refused, because a hold only stops a
# propagation and such a pipeline has none to stop (D64, noted 2026-10-13).
# The disowned pipeline, disabled with an applied record, is asked first and
# keeps its own refusal.
sub pipeline_hold {
	my @args = @_;
	my $opts = get_options();
	my $top  = _get_top($opts);

	Genesis::CI::Preflight::assert_not_disowned($top,
		command => 'pipeline-hold');
	Genesis::CI::Preflight::assert_pipeline_enabled($top, nothing_to => 'hold');

	# Both `genesis <env> pipeline-hold` and `genesis pipeline-hold
	# "<reason>"` arrive here carrying one argument, and only the repository
	# can tell the two apart.  The CLI read the prefix as an environment
	# because a file of that name sits in the deployment root, so the same
	# question is asked here and the two never disagree about what the
	# operator named.  An environment with nothing after it is the missing
	# reason the refusal below names.
	#
	# A call carrying more than two arguments, which is what an unquoted
	# reason of several words arrives as, matches neither form and leaves
	# both names undefined, so it reaches that same refusal.  There is no
	# separate refusal for the arity, because one that answered with the same
	# code and the same usage block would differ only in its sentence, and
	# the sentence below names the quoting for whichever call arrives.
	my ($env_name, $reason);
	if (@args == 2) {
		($env_name, $reason) = @args;
	} elsif (@args == 1) {
		(my $named = $args[0]) =~ s/\.yml$//;
		if (length($named) && -f $top->path("$named.yml")) {
			$env_name = $args[0];

		# A lone argument that names a file this root holds but cannot
		# resolve as an environment is a mistyped environment and not a
		# reason.  Reading it as one would hold every environment in the
		# root and write the filename in as the reason, which is the worst
		# of the three things it could do, so it is refused by name.
		} elsif (-f $top->path($args[0])) {
			command_usage(1, sprintf(
				"#C{%s} is a file in this deployment root, not a reason, and ".
				"it is not an environment either, since Genesis reads an ".
				"environment out of #C{<env>.yml}.", $args[0]
			));
		} else {
			$reason = $args[0];
		}
	}

	# set_top_path hands the prefix on as the basename of the file it
	# resolved, suffix and all, and an operator may have written the suffix
	# themselves.  It comes off once here, so the record's address and the
	# sentence the operator reads name one environment however the
	# environment was written on the command line.  Only `.yml` comes off,
	# because `.yml` is the one suffix the rest of Genesis reads an
	# environment file by, and a strip that took more than the existence
	# test below tries would read a file it never found as a reason.
	$env_name =~ s/\.yml$// if defined $env_name;

	command_usage(1,
		"A propagation hold needs a reason, and a reason of more than one ".
		"word has to be quoted."
	) unless defined($reason) && $reason =~ /\S/;

	for my $name (defined($env_name) ? ($env_name) : _root_environments($top)) {
		my $env = Genesis::Env->bare($name, $top)->with_vault;
		$env->set_hold(reason => $reason);
		info(
			"Propagation to #C{%s} is held: %s\n".
			"Release it with #C{%s}.",
			$name, $reason, Genesis::CI::Report::release_command($name)
		);
	}
	return 0;
}

# }}}
# pipeline_release - clear the propagation hold on one environment or the root {{{
#
# The release deletes the record and keeps no released-by fields, because the
# release's identity is its own log line, so we say who ran it here and write
# nothing about them to vault.  This is the only way a hold is cleared, which
# is why no deploy and no flag reaches this sub.
#
# The argument is read the way pipeline_hold reads its own, and there is
# nothing to tell apart here, because the only argument this command takes is
# the environment: one argument names an environment and no argument is the
# whole deployment root.  The suffix comes off for the reason it comes off
# there, since set_top_path hands the prefix on as the basename of the file it
# resolved and an operator may have written the suffix themselves.
#
# A pipeline that is not enabled is refused as the hold refuses it, for
# consistency, so a record left from when it was enabled is cleared by enabling
# it again (D64, noted 2026-10-13).  The disowned pipeline is asked first.
sub pipeline_release {
	my @args = @_;
	my $opts = get_options();
	my $top  = _get_top($opts);

	Genesis::CI::Preflight::assert_not_disowned($top,
		command => 'pipeline-release');
	Genesis::CI::Preflight::assert_pipeline_enabled($top,
		nothing_to => 'release a hold on');

	command_usage(1,
		sprintf(
			"A propagation release takes one environment at most.  Run ".
			"#C{%s} to release one environment, or ".
			"#C{genesis pipeline-release} to release every environment in ".
			"the deployment root.",
			Genesis::CI::Report::release_command(undef)
		)
	) if @args > 1;

	my $env_name = $args[0];
	$env_name =~ s/\.yml$// if defined $env_name;

	my $who = sprintf('%s@%s',
		($ENV{USER} // 'unknown'), Sys::Hostname::hostname());

	for my $name (defined($env_name) ? ($env_name) : _root_environments($top)) {
		my $env = Genesis::Env->bare($name, $top)->with_vault;

		# The record is read before it is deleted, because the line below says
		# what had been standing and for how long, and after the delete there
		# is nothing left to say it from.
		my $record = $env->hold_record;
		unless ($env->clear_hold) {
			info("No propagation hold stands on #C{%s}.", $name);
			next;
		}
		info("Released the propagation hold on #C{%s}, by #M{%s}.",
			$name, $who);

		# clear_hold answers a path whose contents it could not read as
		# cleared, and that is the one state hold_record answers nothing for,
		# so the sentence that quotes the record is written only where there
		# is a record to write it from.
		info("It had been held since %s: %s", $record->{at}, $record->{reason})
			if $record;
	}
	return 0;
}

# }}}
# pipeline_commit - send a change to control for review (D214, D215, D216) {{{
sub pipeline_commit {
	command_usage(1) if @_;
	require Genesis::UI;
	my $opts    = get_options();
	my $dry_run = $opts->{'dry-run'};

	# The tree in front of the command is what would be reviewed, so it is
	# what is read: a fix for a control that fails its checks can be sent.
	# It reads nothing from the pipeline's store, so it asks for no vault.
	my $top = Genesis::Top->new('.', no_vault => 1);
	$top->read_shape_from_worktree;
	my $git     = $top->git;
	my $control = $top->control_branch;
	my $remote  = $top->source_control_remote;

	my $branch = $git->current_branch;
	_refuse_commit(
		"This clone stands on a detached HEAD, and a change is sent from a ".
		"branch: #C{%s}, or one cut from it.", $control
	) if !defined($branch) || $branch eq 'HEAD';

	my $tip = $git->sha("refs/remotes/$remote/$control");
	_refuse_commit(
		"This clone holds no #C{%s/%s} to measure the change against.  Fetch it:".
		"\n\n    git fetch %s %s\n", $remote, $control, $remote, $control
	) unless $tip;
	_refuse_commit(
		"#C{%s} does not hold the tip of #C{%s/%s}, so its pull request would ".
		"carry a control that has moved on.  Bring it level first:".
		"\n\n    git pull --rebase %s %s\n",
		$branch, $remote, $control, $remote, $control
	) unless $git->is_ancestor($tip, 'HEAD');

	my $change = _commit_change($git, $tip);
	_refuse_commit(
		"There is nothing to send: no file is changed, and #C{%s} holds no ".
		"commit that #C{%s/%s} lacks.", $branch, $remote, $control
	) unless @{$change->{files}} || @{$change->{ahead}};

	if (my @failed = $top->worktree_config_problems) {
		_refuse_commit(
			"The working tree fails the configuration checks, so the change ".
			"would break the pipeline's shape once merged:\n%s",
			join('', map {"\n[[".bullet('', inline => 1, indent => 2).">>$_"} @failed));
	}
	Genesis::CI::Preflight::assert_pipeline_enabled($top, nothing_to => 'send a change to');
	$top->pipeline_topology; # refuses in its own words where the files disagree

	# With the operator's token they are the author, and cannot approve
	# their own change, so it is theirs or none: never the pipeline's (D215).
	local $ENV{GITHUB_AUTH_TOKEN} = $ENV{GITHUB_AUTH_TOKEN};
	my $by = _commit_token($top);
	my ($github, $owner_repo, $heads);
	unless ($dry_run) {
		_refuse_commit(
			"A pull request is opened as you, so it needs a GitHub token of ".
			"your own: %s.", $by->{why}
		) unless $by->{token};

		$owner_repo = $top->source_control_repository;
		$github     = $top->github_client;
		Genesis::CI::Preflight::refuse_once(
			problems => [Genesis::CI::Preflight::host_repository_problems($top, $github,
				token => $by->{said})],
			action   => 'send this for review',
			outcome  => 'Nothing was written.');

		$heads = {map {($_ => 1)} $git->remote_heads($remote)};
		if (my $open = _commit_open_request($top, $github, $owner_repo, $tip, $heads)) {
			_refuse_commit(
				"#C{%s} already carries a change whose pull request is still ".
				"open:\n\n    %s\n\nA second branch pushed from here would hold ".
				"both.  Merge that one and pull, then run this again:".
				"\n\n    git pull --rebase %s %s\n",
				$branch, $open->{html_url}, $remote, $control);
		}
	}

	my $summary = _commit_summary($opts->{message}, $change);
	my $slug    = lc($summary) =~ s/[^a-z0-9]+/-/gr =~ s/^-+|-+$//gr;
	$slug       = substr($slug, 0, 60) =~ s/-+$//r;
	_refuse_commit("#C{%s} leaves nothing to name a branch with.", $summary)
		unless length $slug;

	# A name the remote already holds is another change's, unless it is this
	# very commit, pushed by a run that then failed to open its pull request.
	my ($to, $pushed) = ($top->control_pr_branch_for($slug), 0);
	for (my $n = 2; $heads && $heads->{$to}; $n++) {
		$git->fetch_branches([$to]);
		my $there = $git->sha("refs/remotes/$remote/$to") // '';
		$pushed = 1 if !@{$change->{files}} && $there eq ($git->sha('HEAD') // '-');
		last if $pushed;
		$to = $top->control_pr_branch_for("$slug-$n");
	}

	info("\n#C{%s} will be sent for review:\n", $summary);
	info("  #Yi{%-7s} %s", _commit_kind($change->{status}{$_}), $_) for @{$change->{files}};
	info("  #Gi{%-7s} %s", 'commit', $_) for @{$change->{ahead}};
	info("\n[[  #Ki{left as it is:} >>%s", join(', ', @{$change->{left}}))
		if @{$change->{left}};
	info("\n  from #C{%s} to #C{%s/%s}, for a pull request against #C{%s}%s\n",
		$branch, $remote, $to, $control,
		$by->{token} ? sprintf(', opened with %s', $by->{said}) : '');

	if ($dry_run) {
		info("The pull request would say:\n\n%s\n", _commit_description($top, $git, $tip, $summary,
			files => [sort {$a cmp $b} @{$change->{files}}, $git->diff_names($tip, 'HEAD')],
			read  => sub {-f $top->path($_[0]) ? slurp($top->path($_[0])) : undef}));
		_caution("No GitHub token of your own is to hand, so a real run would refuse: %s.",
			$by->{why}) unless $by->{token};
		info("#Yi{Dry run:} nothing was committed, pushed or opened.");
		return 0;
	}

	# What is staged is the operator's own choice of files, so only a set
	# this command chose for them is asked about.
	if (@{$change->{files}} && !$change->{staged} && !$opts->{yes}) {
		bail({exitcode => ABORTED}, "Nothing was sent, and nothing was written.")
			unless Genesis::UI::prompt_for_boolean("Send these for review?", 1);
	}

	if (@{$change->{files}}) {
		$git->add('-A') unless $change->{staged};
		$git->commit($summary);
		info("  #Gi{committed} on #C{%s} as #C{%s}", $branch, substr($git->sha('HEAD'), 0, 7));
	}

	unless ($pushed) {
		my ($sent) = @{$git->push(remote => $remote,
			refs => [{branch => $to, from => $branch, kind => 'pr'}])};
		bail({exitcode => TEMPFAIL},
			"The change is committed on #C{%s}, and it could not be pushed to ".
			"#C{%s/%s}:\n\n%s\n\nNo pull request was opened.  Put that right ".
			"and run this again; it will send the commit as it stands.",
			$branch, $remote, $to, ($sent->{reason} || $sent->{stderr} || 'git gave no reason')
		) unless $sent->{ok};
		info("  #Gi{pushed} to #C{%s/%s}", $remote, $to);
	}

	my $pr = $github->create_pr($owner_repo,
		head  => $to,
		base  => $control,
		title => $summary,
		body  => _commit_description($top, $git, $tip, $summary,
			files => [$git->diff_names($tip, 'HEAD')],
			read  => sub {($git->read_blobs('HEAD', $_[0])->{$_[0]} || {})->{content}}));
	info("  #Gi{opened} %s\n", $pr->{html_url} // "pull request #$pr->{number}");
	info("Once it is merged, bring #C{%s} level with:\n\n    git pull --rebase %s %s\n",
		$branch, $remote, $control);
	return 0;
}

# }}}
# _refuse_commit - the one refusal pipeline-commit raises before it writes {{{
sub _refuse_commit {
	my ($format, @args) = @_;
	bail({exitcode => DATAERR}, "Refusing to send this for review.  %s\n\nNothing was written.",
		sprintf($format, @args) =~ s/%/%%/gr =~ s/\s+\z//r);
}

# }}}
# _commit_change - what a run would commit, and what the branch is ahead by {{{
#
# What is staged is the whole of it where anything is; otherwise every
# change git reports, a new file included.
sub _commit_change {
	my ($git, $tip) = @_;
	my $status = $git->status;
	my @staged = sort grep {$status->{$_} !~ /^[ ?!]/} keys %$status;
	my @files  = @staged ? @staged : sort keys %$status;
	my %taken  = map {($_ => 1)} @files;
	return {
		files  => \@files,
		staged => scalar(@staged) ? 1 : 0,
		left   => [sort grep {!$taken{$_}} keys %$status],
		status => $status,
		ahead  => [$git->log_subjects("$tip..HEAD", format => '%h %s')],
	};
}

# }}}
# _commit_kind - git's two-letter status of a file, as a word {{{
sub _commit_kind {
	my ($code) = @_;
	return $code =~ /^(\?\?|A)/ ? 'new'
	     : $code =~ /D/         ? 'deleted'
	     : $code =~ /R/         ? 'renamed'
	     :                        'changed';
}

# }}}
# _commit_token - the token a pull request is opened with, which is the operator's own (D215) {{{
#
# Assigns GITHUB_AUTH_TOKEN, which the caller has localised.
sub _commit_token {
	my ($top) = @_;
	return {token => $ENV{GITHUB_AUTH_TOKEN}, said => '#C{GITHUB_AUTH_TOKEN}'}
		if length($ENV{GITHUB_AUTH_TOKEN} // '');

	require Service::Github;
	my $host  = ($top->source_control_identity || {})->{host};
	my $where = defined $host ? " --hostname $host" : '';
	# No gh, and a gh that is not logged in, are put right in different ways.
	return {why => sprintf(
		"#C{GITHUB_AUTH_TOKEN} is not set, and there is no #C{gh} on the path ".
		"to ask for one.  Set the variable to a token of yours, or install ".
		"#C{gh} and log in with #C{gh auth login%s}", $where)}
		unless Service::Github->cli_path;
	my $token = Service::Github->cli_token($host);
	return {why => sprintf(
		"#C{GITHUB_AUTH_TOKEN} is not set, and #C{gh} holds no token%s.  ".
		"Set the variable to a token of yours, or log in with #C{gh auth login%s}",
		defined $host ? " for #C{$host}" : '', $where)}
		unless defined $token;
	$ENV{GITHUB_AUTH_TOKEN} = $token;
	return {token => $token,
		said => sprintf('the token #C{gh} holds%s', defined $host ? " for #C{$host}" : '')};
}

# }}}
# _commit_open_request - an open pull request whose change this branch still carries (D216) {{{
sub _commit_open_request {
	my ($top, $github, $owner_repo, $tip, $heads) = @_;
	my $git     = $top->git;
	my $control = $top->control_branch;
	my $remote  = $top->source_control_remote;
	for my $pr (@{$github->list_prs($owner_repo, state => 'open', base => $control)}) {
		my $head = ($pr->{head} || {})->{ref} // '';
		next unless $top->is_control_pr_branch($head) && ($pr->{base}{ref} // '') eq $control;
		next unless $heads->{$head};
		$git->fetch_branches([$head]);
		my $sha = $git->sha("refs/remotes/$remote/$head") or next;
		return $pr if $git->is_ancestor($sha, 'HEAD') && !$git->is_ancestor($sha, $tip);
	}
	return undef;
}

# }}}
# _commit_summary - the one line a change is committed, titled and named by {{{
#
# Given, or the subject of the newest commit where there is nothing left to
# commit, or asked for.
sub _commit_summary {
	my ($given, $change) = @_;
	my $summary = $given;
	($summary) = ($change->{ahead}[0] // '') =~ /^\S+\s+(.*)$/
		if !defined($summary) && !@{$change->{files}};
	$summary = Genesis::UI::prompt_for_line(undef, 'Summary of the change: ', undef)
		unless defined $summary;
	$summary = ($summary // '') =~ s/\s+/ /gr =~ s/^ | $//gr;
	_refuse_commit("A change needs a summary: one line that says what it does.")
		unless length $summary;
	return $summary;
}

# }}}
# _commit_description - a pull request's text: what changes, for whom, and what follows {{{
#
# Names files and never their content: a pull request is read by everyone
# who can read the repository.
sub _commit_description {
	my ($top, $git, $tip, $summary, %opts) = @_;
	my %seen;
	my @files = grep {!$seen{$_}++} @{$opts{files}};

	# A file in the deployment root belongs to each environment named for it
	# or beneath it, as Genesis reads an environment's files by its name.
	# Asking an environment for its whole set would run its kit's blueprint.
	my @order    = @{$top->pipeline_topology->{order} || []};
	my ($prefix) = $git->prefixed('');
	$prefix //= '';

	my (%own, @shared, @repository, @other);
	for my $file (@files) {
		my $path = $file;
		my $here = $path =~ s/^\Q$prefix\E//;
		my ($stem) = $here ? $path =~ m{^([^/]+)\.ya?ml$} : ();
		my @envs   = defined($stem)
			? grep {$_ eq $stem || index($_, "$stem-") == 0} @order : ();
		if    (@envs == 1) { push @{$own{$envs[0]}}, $file }
		elsif (@envs)      { push @shared, sprintf('- `%s` (%s)', $file, join(', ', @envs)) }
		elsif ($here && $path =~ m{^\.genesis/}) { push @repository, "- `$file`" }
		else               { push @other, "- `$file`" }
	}

	my @text = ($summary, '', '## What this changes', '');
	for my $name (grep {$own{$_}} @order) {
		push @text, "### $name", '', (map {"- `$_`"} @{$own{$name}}), '';
	}
	push @text, '### Shared by several environments', '', @shared, '' if @shared;
	push @text, '### The repository\'s own configuration', '', @repository, '' if @repository;
	push @text, '### Other files', '', @other, '' if @other;

	if (my @why = _commit_apply_reasons($git, $tip, \@files, $opts{read})) {
		push @text, '## After this merges', '',
			'Run `genesis pipeline-apply`, because the pipeline\'s shape changes:', '',
			(map {"- $_"} @why), '';
	}

	if (my @commits = $git->log_subjects("$tip..HEAD", format => '%h %s')) {
		push @text, '## Commits', '', (map {"- $_"} reverse @commits), '';
	}
	return join("\n", @text);
}

# }}}
# _commit_apply_reasons - why a change needs a pipeline-apply once merged, where it does {{{
#
# The shape is the repository's configuration and each environment file's
# genesis.pipeline block, so a file is read for that block as control held it
# and as the change leaves it.
sub _commit_apply_reasons {
	my ($git, $tip, $files, $read) = @_;
	my ($prefix) = $git->prefixed('');
	$prefix //= '';

	my $held  = $git->read_blobs($tip, @$files);
	my $json  = JSON::PP->new->canonical->allow_nonref;
	my $block = sub {
		my ($text) = @_;
		return 'null' unless defined($text) && length($text);
		my $yaml = eval {load_yaml($text)};
		my $genesis = ref($yaml) eq 'HASH' ? $yaml->{genesis} : undef;
		return $json->encode(ref($genesis) eq 'HASH' ? $genesis->{pipeline} : undef);
	};

	my @why;
	for my $file (@$files) {
		my $path = $file;
		next unless $path =~ s/^\Q$prefix\E//;
		if ($path eq '.genesis/config') {
			push @why, "`$file` changes";
			next;
		}
		next unless $path =~ m{^[^/]+\.ya?ml$};

		my ($was, $now) = ($block->(($held->{$file} || {})->{content}), $block->($read->($file)));
		next if $was eq $now;
		push @why, $was eq 'null' ? "`$file` joins the pipeline"
		         : $now eq 'null' ? "`$file` leaves the pipeline"
		         :                  "the `genesis.pipeline` block of `$file` changes";
	}
	return @why;
}

# }}}
# propagate - deliver each due control commit to the branches that want it {{{
sub propagate {
	command_usage(1) if @_; # the <env> argument retired with the cascade

	my $opts    = get_options;
	my $dry_run = $opts->{'dry-run'};

	# Empty before anything can refuse, so no run resends the last one's (D132).
	_write_pr_summary($opts->{'summary-file'}, []) if $opts->{'summary-file'};

	my $top     = Genesis::Top->new('.');
	my $git     = Service::Git->new('.');
	my $control = $top->control_branch;

	# The first stage takes the token the configuration names, once it has
	# the shape to read it from, and it is this run's alone (D178).
	local $ENV{GITHUB_AUTH_TOKEN} = $ENV{GITHUB_AUTH_TOKEN};
	delete $ENV{GITHUB_AUTH_TOKEN} unless defined $ENV{GITHUB_AUTH_TOKEN};

	# Every question first, against a snapshot of R, and one refusal (D115).
	my $checked = _propagate_check_first($top, $git, $opts);
	my %pr_branch_of = %{$checked->{pr_branch_of} || {}};
	my $pr_tips      = $checked->{pr_tips};

	my $refreshed = $checked->{refreshed}
		// $top->fetch_pipeline_envs($git, command => 'propagate');
	my $control_state = Genesis::CI::Preflight::require_control($top, $git,
		refreshed    => $refreshed,
		command      => 'propagate',
		preview      => $dry_run ? 1 : 0,
		permit_ahead => $dry_run ? 1 : 0);

	# A preview reads control's trees, so it opens no session (D112).
	my $session = $dry_run
		? $git->session(control => $top->control_branch)
		: open_control_session($top, $git);
	my $load_env = $dry_run
		? sub {$top->control_env($_[0])}
		: sub {$top->load_env($_[0])};

	# Closes the session, then speaks: the operator has their branch back first.
	my $refuse = sub { $session->finish; bail(@_) };

	# The pipeline's environments, as read from the control branch.
	my $topo = $top->pipeline_topology;
	$refuse->("No environments with pipeline metadata found.")
		unless %{$topo->{nodes}};

	my @dag_order = @{$topo->{order}};

	# The whole DAG, not a scope: the initial state is the repository's.
	my $initial = Genesis::CI::Preflight::initial_state($top, $git,
		envs      => \@dag_order,
		refreshed => $refreshed,
		control   => $control_state,
		command   => 'propagate',
		dry_run   => $dry_run);
	info("  #Gi{%s}", $_) for @{$initial->{events}};

	# Everything I11 lets the run read, read once; the banner's sha comes from it.
	my $state = Genesis::CI::Walk::read_durable_state(
		top       => $top,
		git       => $git,
		refreshed => $refreshed ? 1 : 0,
		refuse    => $refuse,
	);
	my $control_sha   = $state->{control}{commit};
	my $control_short = $git->sha($control_sha, short => 1);

	$refuse->({exitcode => CONFIG},
		"#C{genesis pipeline-apply} has never been run against this ".
		"repository: the vault holds no applied record at #C{%s}, so there is ".
		"no pipeline to propagate through.\n\n".
		"Run #C{genesis pipeline-apply} to apply the pipeline and record the ".
		"commit it was applied from, then run this again.  Nothing was written.",
		$top->applied_record_path
	) unless $state->{applied};

	info "\n#G{Propagating from} #C{%s} #G{@} #C{%s}",
		$control, $control_short;

	# The pull request environments the run's one client is decided from.
	my @in_scope = map {{
		env       => $_,
		branch    => $top->branch_for($_),
		pr_branch => $pr_branch_of{$_},
	}} grep {$topo->{nodes}{$_}{require_pr}} @dag_order;

	# The review state, once and ahead of the eval; the first stage's answer if it asked.
	my ($github, $owner_repo, $pr_state) = $checked->{github}
		? @{$checked->{github}}{qw/client owner_repo state_of/}
		: Genesis::CI::PullRequest::state_for_scope($top,
			envs    => \@in_scope,
			dry_run => $dry_run,
			refuse  => $refuse);
	$pr_state ||= {};
	my %pr_state_of = %$pr_state;

	my @publish_specs;
	my $publish;
	my $record;

	# Where an early end splits the outcome words.
	my $at;

	# One eval around the walk, the delivery and the push; abort_run answers it.
	my $ran = eval {
		# Writes nothing; the client lets a dropped marker come back from its pull request.
		$record = Genesis::CI::Walk::plan($top,
			git        => $git,
			state      => $state,
			branches   => $initial->{branches},
			github     => $github,
			state_of   => \%pr_state_of,
		);

		# Loaded before the first switch, while the tree still stands on control.
		my %env_of;
		for my $env_record (@{$record->{environments}}) {
			next if $env_record->{error};
			next unless @{$env_record->{pending}}
				|| $topo->{nodes}{$env_record->{env}}{require_pr};
			$env_of{$env_record->{env}} = $load_env->($env_record->{env});
		}

		for my $env_record (@{$record->{environments}}) {
			my $env_name = $env_record->{env};
			$at = $env_name;

			# Failed before branchless: a load failure outranks waiting for the apply.
			next if $env_record->{error};
			next unless $initial->{branches}{$env_name}; # awaiting the apply

			if ($topo->{nodes}{$env_name}{require_pr}) {
				my @pending = @{$env_record->{pending}};

				# Asked even with nothing due: a stale proposal is its to clear (D111).
				my $env = $env_of{$env_name} ||= $load_env->($env_name);
				Genesis::CI::Walk::walk_one(
					session => $session,
					record  => $env_record,
					writes  => $dry_run ? 0 : 1,
					deliver => sub {
						my $word = Genesis::CI::PullRequest::deliver(
							$session, $env_record,
							env     => $env,
							commits => \@pending,
							state   => $pr_state_of{$env_name}, # what the refusal stood on
							dry_run => $dry_run,
							($pr_tips ? (remote_tip => $pr_tips->{$env_record->{pr}{branch} // ''}) : ()),
						);
						# A held environment is left for the report, which adds the qualifier.
						$env_record->{outcome} = $word
							if defined $word && !(
								$word eq 'idempotent'
								&& @{$env_record->{held} || []});
					},
				);
				next if ($env_record->{outcome} // '') eq 'failed';

				# expect is carried even undef: _push_one tests exists, and undef leases empty.
				push @publish_specs, {
					branch => $env_record->{pr}{branch},
					kind   => 'pr',
					env    => $env_name,
					expect => $env_record->{pr}{expected},
				} if !$dry_run && ($env_record->{pr}{action} // '') eq 'rebuild';
				next;
			}

			my @pending = @{$env_record->{pending}};
			next unless @pending; # the report settles held or idempotent

			my $env    = $env_of{$env_name};
			my $branch = $env_record->{branch};

			# The second stage: a delivery that dies halfway fails this environment alone.
			Genesis::CI::Walk::walk_one(
				session => $session,
				record  => $env_record,
				writes  => $dry_run ? 0 : 1,
				deliver => sub {
					# A preview never checks out: that would create a branch the clone lacks (D44).
					$session->switch($branch) unless $dry_run;
					Genesis::CI::Walk::deliver_pending(
						session => $session,
						env     => $env,
						record  => $env_record,
						dry_run => $dry_run,
						# Where the pre-flight would have moved the branch, else the branch.
						base    => $dry_run
							? ($initial->{branches}{$env_name}{assumed}
								// "refs/heads/$branch")
							: undef,
					);
				},
			);
			next if ($env_record->{outcome} // '') eq 'failed';

			# A preview leaves it null for its renderer's own verb.
			$env_record->{outcome} = 'propagated' unless $dry_run;
			push @publish_specs, {
				branch => $branch,
				kind   => 'deployment',
				env    => $env_name,
			} unless $dry_run;
		}

		# The third stage, inside the session so a gone remote is answered by the abort.
		if (@publish_specs) {
			my $remote = $git->pipeline_remote;
			$publish = Genesis::CI::Publish::publish_run(
				git     => $git,
				session => $session,
				control => $control,
				records => $record->{environments},
				specs   => \@publish_specs,
				yes     => $opts->{yes},
				# Classified here, beside the run, whose remedy each class earns.
				unsurvivable => sub {
					my ($reason, $stderr) = @_;
					my ($message, $remedy) =
						_push_failure($remote, $reason, $stderr);
					die Genesis::CI::RunFailure->unsurvivable(
						message => $message,
						remedy  => $remedy,
					);
				},
			);

			$record->{published} = $publish->{published} || []; # what _write_trailer_holds reads

			# Concourse checks each deployment branch now, not at its next
			# poll; a pull request branch has no resource (D144).
			my %env_of_branch = map {($top->branch_for($_->{env}) => $_->{env})} @publish_specs;
			require Genesis::CI::Provider::Concourse;
			require Genesis::CI::Compiler::PipelineDescriptor;
			Genesis::CI::Provider::Concourse->request_branch_checks(
				map {Genesis::CI::Compiler::PipelineDescriptor->branch_resource_name($env_of_branch{$_})}
				grep {defined $env_of_branch{$_}} @{$publish->{published} || []}
			);
		}

		# Only once the branch is on the remote: GitHub opens from what it holds.
		if ($github && $owner_repo && $publish) {
			my %published = map {($_ => 1)} @{$publish->{published} || []};
			for my $env_record (@{$record->{environments}}) {
				next unless $env_record->{pr};
				next unless $published{$env_record->{pr}{branch} // ''};
				Genesis::CI::PullRequest::sync_pull_request(
					$github, $owner_repo, $env_record,
					env => $env_of{$env_record->{env}});
			}
		}
		1;
	};
	my $failure = $@;

	# Whatever the run synced, before anything below can end it (D132).
	_write_pr_summary($opts->{'summary-file'}, $record->{environments})
		if $opts->{'summary-file'} && $record;

	# The two failure classes no environment survives; they differ only in status.
	Genesis::CI::Walk::abort_run(
		session => $session,
		record  => $record,
		envs    => \@dag_order,
		at      => $at,
		error   => $failure,
	) unless $ran;

	# Control moved under the run; an unaided retry fixes it, so TEMPFAIL.
	$refuse->({exitcode => TEMPFAIL}, '%s', $publish->{refused})
		if $publish && $publish->{refused};

	$session->finish; # nothing below reads the working tree

	# After the publish settles the delivery, before the report.
	_write_trailer_holds($top, $record) if $publish;

	# The preview's caveats, read off what the first two stages settled.
	$record->{warnings} = _preview_warnings($top->source_control_remote,
		$control, $control_state, $initial, \@dag_order) if $dry_run && $record;

	# A run that reached the publish has shown every delivered file in the
	# confirmation, so its report gives outcomes without them (T436).
	$dry_run
		? Genesis::CI::Report::render_preview($record, git => $git)
		: Genesis::CI::Report::render_run($record, git => $git,
			($publish ? (files => 0) : ()));

	# Counted once the publish has settled each outcome; a preview counts its own verb.
	my $delivered = 0;
	my $due       = 0;
	for my $env (@{$record->{environments} || []}) {
		my $routed = scalar @{$env->{pending} || []};
		$due += $routed;
		$delivered += $routed if ($env->{outcome} // '') eq ($dry_run
			? Genesis::CI::Report::WOULD_PROPAGATE()
			: 'propagated');
	}

	if ($publish && $publish->{declined}) {
		info "\n#Yi{The publish was declined.  Every branch is back where ".
		     "the remote has it.}";
	} elsif ($delivered) {
		info "\n#G{Done.} %s %d commit%s.",
			$dry_run ? 'Would deliver' : 'Delivered',
			$delivered, $delivered == 1 ? '' : 's';
	} elsif (!$due) {
		# Only where nothing was due; the report has said the rest per environment.
		info "\n#Yi{No changes to propagate.}";
	}

	# Spent after the report, so it is read after what the run wrote.
	exit ABORTED if $publish && $publish->{declined};

	my $status = run_status($record);
	_caution(
		"The run was partial.  Everything the report says was published ".
		"still stands, and the next run repairs the rest."
	) if $status;
	exit $status;
}

# _write_trailer_holds - set the holds this run's deliveries carried {{{
#
# Propagate is the hold record's writer, and the write goes at delivery rather
# than at the deploy's exodus write, which closes the window between the BOSH
# step and that write.  The publish takes one branch at a time, so an
# environment whose push the remote refused was reset to T, delivered nothing,
# and takes no hold.
#
# The trailer is never read here, and it is never read twice.  gate_state is
# the one reader of the stage, and the walk asks it about each commit with the
# released set in hand, so the reason the hold form carries rides out on the
# delivered entry under hold_trailer_reason and this sub reads that.  Asking
# again from here, with a different set of arguments, is how one trailer comes
# to mean one thing to the walk and another to the writer: a gate the control
# branch has already reverted is delivered as an ordinary commit and would
# still have set a hold nothing on control accounts for.
#
# At most one entry per environment can carry the reason, because the walk
# delivers at most one unreleased gate to an environment in a run, so the
# assignment in the loop settles rather than competes.
#
# The record written here is the vault one and not the run's.  held_qualifier
# answers needs clearing off $record->{hold}, so filling that field would make
# this run's report call one environment delivered and held at once.  The run
# says what it did, under hold_set, and the next run reads the hold.
sub _write_trailer_holds {
	my ($top, $run) = @_;

	my %published = map {$_ => 1} @{$run->{published} || []};
	my @set;

	for my $env_record (@{$run->{environments} || []}) {
		next unless $published{$env_record->{branch} // ''};

		my $reason;
		for my $entry (@{$env_record->{pending} || []}) {
			next unless ($entry->{outcome} // '') eq 'delivered';
			$reason = $entry->{hold_trailer_reason}
				if defined $entry->{hold_trailer_reason};
		}
		next unless defined $reason;

		my $env = Genesis::Env->bare($env_record->{env}, $top)->with_vault;
		$env->set_hold(reason => $reason);
		$env_record->{hold_set} = $reason;
		push @set, $env->exodus_slug;
	}

	return \@set;
}

# }}}
# _preview_warnings - the three things a preview's answer rests on {{{
#
# There are three, and each is a fact one of the run's first two stages has
# already settled.  Control being ahead of its remote is what
# require_control would have refused had this been a run that writes, and a
# deployment branch with an assumed reset or an assumed fast-forward is one
# the pre-flight would have moved to its tracking ref before the walk.  All
# three come off those records rather than out of a second round of git
# reads.
#
# The pre-flight makes two assumed moves and names each on the record it
# leaves, so each is picked out by its name rather than inferred.  They earn
# a caveat apiece, and the fast-forward's says what a real run would move
# the branch up to rather than what it would discard, because a fast-forward
# discards nothing.
#
# Each caveat carries its own count, which the renderer says the noun and
# the verb of.  Every count was read once already, by the control check or
# by the classification, so none is asked of git again here.
sub _preview_warnings {
	my ($remote, $control, $control_state, $initial, $order) = @_;
	my @caveats;

	my $divergence = $control_state->{divergence} || {};
	push @caveats, {
		kind    => 'unpushed-control',
		branch  => $control,
		remote  => $remote,
		commits => $divergence->{ahead} || 1,
	} if ($divergence->{state} // '') eq 'ahead';

	# The three moves the stage assumes rather than makes, each in the order
	# the topology gives, so an operator reads the caveats in the order the
	# report goes on to name the environments.
	my %kind_of = (
		reset          => 'unreset-branch',
		'fast-forward' => 'unmoved-branch',
		create         => 'uncreated-branch',
	);
	for my $env (@$order) {
		my $branch = $initial->{branches}{$env} or next;
		my $kind = $kind_of{$branch->{assumed_move} // ''} or next;
		push @caveats, {
			kind    => $kind,
			branch  => $branch->{branch},
			remote  => $remote,
			commits => $branch->{assumed_commits} || 1,
		};
	}

	return \@caveats;
}

# }}}
# run_status - the exit status of the run's second stage {{{
#
# Zero is the run in which every environment ended published or held with
# its reason.  TEMPFAIL is a partial run, which the next run repairs, and
# sysexits defines it as a temporary failure with the user invited to retry.
#
# Three exits leave before this sub is reached and none of them is decided
# here.  The illegal initial state at DATAERR belongs to the first stage,
# because only a person can clear it.  The declined confirmation at ABORTED
# belongs to the publish.  So does the pre-publish re-check of control, which
# sits at TEMPFAIL, the same code for the same reason a partial run earns it,
# which is that the next run repairs the condition unaided.
#
# The whole outcome is matched, because the record carries
# the bare enum word in outcome and the qualifier beside it in
# outcome_detail.  Cutting a phrase at its comma was what the field split
# removed the need for, and the two ways an environment comes to read
# 'not published' both leave through a status of their own before anything
# here is reached: an aborted run through abort_run, and a declined publish
# through ABORTED.
#
# An outcome the walk left null is none of the three whichever way the report
# settles it.  Genesis::CI::Report settles one to held where a hold stands
# and to idempotent where nothing does, and neither is a partial word, so a
# record this sub is handed before the renderer has seen it and the same
# record after it answer one status.
sub run_status {
	my ($record) = @_;

	my %partial = map {$_ => 1}
		('failed', 'not attempted', 'publish rejected');

	# The run exits the worst of its partial environments' causes (D163).
	# One whose error names no code, or a code the rank does not hold, is
	# worth TEMPFAIL.
	my @partial = grep {$partial{$_->{outcome} // 'idempotent'}}
		@{$record->{environments}};
	return 0 unless @partial;
	return Genesis::CI::Preflight::worst_code(
		map {$_->{exit_code} // TEMPFAIL} @partial
	) // TEMPFAIL;
}

# }}}
# _push_failure - the sentence and the remedy one refused push earns {{{
#
# A refused push has three known causes, which are the remote unreachable, the
# credential rejected, and the host answering with a server error, and where
# the cause is known the report names it.  The three want different things of
# the operator, so each carries a corrective step of its own and a report that
# said the remote was unreachable over a rejected credential would send them
# to the wrong one.
#
# Two of git's own words arrive here rather than one.  What git wrote to its
# standard error is classified first, because the phrases that name a class
# live in the hint text git prints beside a refusal, and the short reason off
# the porcelain line is read after it, where there was no standard error to
# read.  A push that answered nothing at all carries neither, and the
# unreachable wording is what an unmatched line and an absent one both earn.
sub _push_failure {
	my ($remote, $reason, $stderr) = @_;

	my $said = (defined $stderr && length "$stderr") ? $stderr : $reason;
	my $line = ($said && length "$said") ? one_line($said) : '';

	return (
		sprintf('%s refused the credential this push offered: %s',
			$remote, $line),
		'fix the credential this repository pushes with and run it again'
	) if $line =~ m{
		authentication\ failed | permission\ denied |
		could\ not\ read\ (?:username|password) |
		terminal\ prompts\ disabled | invalid\ username\ or\ password |
		\b40[13]\b | unauthorized | forbidden
	}xi;

	return (
		sprintf('%s answered with a server error: %s', $remote, $line),
		'try again once the remote has recovered'
	) if $line =~ m{
		\bHTTP\ 5\d\d\b | internal\ server\ error |
		service\ unavailable | bad\ gateway | gateway\ time-?out
	}xi;

	return (
		sprintf('could not reach the remote %s%s',
			$remote, length($line) ? ": $line" : ''),
		'try again once the remote is reachable'
	);
}

# }}}
# }}}
# pipeline_graph - print, or write, the Mermaid flowchart {{{
sub pipeline_graph {
	my $top = Genesis::Top->new('.', no_vault => 1); # a preview reads files only
	_preview_shape($top); # returns only on an enabled pipeline

	my $topo = $top->pipeline_topology;
	_emit_graph(_topology_to_mermaid_md($top, $topo->{nodes}, $topo->{edges}));
	exit 0;
}

# }}}
# _emit_graph - the drawing to standard output, or to the file --output names {{{
sub _emit_graph {
	my ($md) = @_;
	my $file = get_options->{output};
	return output({raw => 1}, $md) unless defined $file;
	mkfile_or_fail($file, $md);
	info("Wrote #C{%s}", $file);
}

# }}}
# pipeline_describe - human-readable pipeline progression {{{
sub pipeline_describe {
	my $top = Genesis::Top->new('.', no_vault => 1); # a preview reads files only
	_preview_shape($top); # returns only on an enabled pipeline

	_describe_source_control($top);
	my $topo = $top->pipeline_topology;
	_describe_topology($top, $topo->{nodes}, $topo->{edges});
	exit 0;
}

# }}}
# diff - show compiled vs live pipeline delta {{{
sub diff {
	my $opts   = get_options;
	my $top    = _get_top($opts, skip_vault => 1);
	_preview_shape($top);
	my $result = _concourse_compile($top, 'pipeline-diff');
	my $ast    = $result->{ast};
	my $output = $result->{output};

	my $name   = $ast->metadata->{name}
		or bail("Pipeline AST has no name defined");
	my $target = _concourse_target($result->{provider}, $opts);

	my $compiled = $output->{'pipeline.yml'}
		or bail("Concourse provider did not produce pipeline.yml");

	my $dir = workdir;
	mkfile_or_fail("$dir/compiled.yml", $compiled);

	# Concourse is asked first whether it would take the pipeline at all, so
	# one it would refuse is never reported as a difference (T439).
	my %at = (target => $target);
	$result->{provider}->validate_pipeline(\%at, "$dir/compiled.yml");

	my ($live, $rc) = $result->{provider}->get_pipeline(\%at, $name);
	if ($rc != 0) {
		info("#Y{Pipeline '%s' does not exist on target '%s', so there is ".
			"nothing to diff against.}",
			$name, $target);
		info("Run #C{genesis pipeline-apply} to deploy it first.");
		exit 0;
	}
	mkfile_or_fail("$dir/live.yml", $live);

	# Concourse's own comparison, which knows its normalisation of what it
	# stores; spruce over the raw YAML reads that as differences (T439).
	# undef where this fly has no dry run to ask.
	my $dry = $result->{provider}->pipeline_diff(\%at, $name, "$dir/compiled.yml");
	if (defined($dry)) {
		if ($dry =~ /no changes to apply/) {
			info("#G{No differences}.  The compiled pipeline matches the live ".
				"pipeline.");
		} else {
			# The diff is pipeline content the operator asked for: stdout
			# has it, and no log file does.
			(my $shown = $dry) =~ s/\n*\S*pipeline name:.*\z//s;
			output({raw => 1, private => 1}, "$shown\n");
		}
		exit 0;
	}
	info("#Yi{This fly has no set-pipeline --dry-run, so the pipelines are ".
		"compared through spruce diff, which reads Concourse's normalisation ".
		"of the live pipeline as differences.}");

	# The fallback compares as data, since fly returns the pipeline in its own key order and
	# spells null its own way; JSON spells both sides alike.
	# Both sides are pipeline content, and so is a diff of them.
	for my $side (qw/live compiled/) {
		my ($json, $rc, $err) = run({output => 'conceal', stderr => 0}, 'spruce json "$1"', "$dir/$side.yml");
		bail(Genesis::failure_detail('conceal', $err, $json),
			"Could not read the %s pipeline as data: spruce exited %d (%s)",
			$side, $rc, Genesis::failure_kind($err, $json)) if $rc;
		mkfile_or_fail("$dir/$side.json", $json);
	}
	my ($diff_out, $diff_rc) = run({output => 'conceal'}, 'spruce diff "$1" "$2"',
		"$dir/live.json", "$dir/compiled.json");

	if ($diff_rc == 0 && ($diff_out // '') !~ /\S/) {
		info("#G{No differences}.  The compiled pipeline matches the live ".
			"pipeline.");
	} else {
		output({raw => 1, private => 1}, $diff_out);
	}
	exit 0;
}

# }}}
# status - show per-env job health {{{
sub status {
	my ($filter_env) = @_;

	my $opts   = get_options;
	my $top    = _get_top($opts, skip_vault => 1);
	my $result = _concourse_compile($top, 'pipeline-jobs');
	my $ast    = $result->{ast};
	my $name   = $ast->metadata->{name}
		or bail("Pipeline AST has no name defined");

	# An environment's jobs are named for it and for what they do, so its
	# name is not a job's: they are found through the compile, as for pause.
	my ($envs, $jobs_of) = _env_jobs($result);
	my ($named) = $filter_env
		? grep {$_ eq $filter_env || ($jobs_of->{$_}{alias} // '') eq $filter_env} @$envs
		: ();
	bail({exitcode => CONFIG},
		"Refusing to list the jobs.  The pipeline #C{%s} has no environment ".
		"#C{%s}.  Its environments are %s.",
		$name, $filter_env, Genesis::sentence_join(map {"#C{$_}"} @$envs)
	) if $filter_env && !defined $named;

	# The kinds asked for, as pause and resume take them, and the pipeline's
	# own job beside them.  With none named, every kind.
	my @kinds  = grep {$opts->{$_}} qw/notify deploy redeploy/;
	my $asked  = @kinds || $opts->{propagate};
	my @wanted = $asked ? @kinds : qw/notify deploy redeploy/;
	my @of     = defined $named ? ($named) : @$envs;
	bail({exitcode => CONFIG},
		"Refusing to list the jobs.  The pipeline #C{%s} has no %s job%s.",
		$name, join(' or ', @kinds), defined $named ? " for #C{$named}" : ''
	) if @kinds && !$opts->{propagate}
		&& !grep {my $e = $_; grep {$jobs_of->{$e}{$_}} @kinds} @of;

	my $target = _concourse_target($result->{provider}, $opts);

	my ($json_out, $rc) = $result->{provider}->jobs({target => $target}, $name);
	bail("Could not get jobs for pipeline '%s' on target '%s': %s", $name, $target, $json_out)
		unless $rc == 0;

	my $jobs;
	eval { $jobs = JSON::PP->new->decode($json_out) };
	bail("Failed to parse fly jobs output: %s", $@) if $@;

	# The pipeline's own state is always said (D232): paused, it runs none of
	# its jobs whatever each one's state, and silence would read as unpaused
	# where fly could not say.
	my ($state, $why) = _pipeline_pause_state($result->{provider}, $target, $name);
	output "#G{Pipeline}: #C{%s}  (#Yi{target}: %s, %s)", $name, $target,
		  $state eq 'paused'   ? '#Y{paused}'
		: $state eq 'unpaused' ? '#G{unpaused}'
		:                        '#Y{pause state unknown}';
	output "#Y{The pipeline is paused}, so none of its jobs run.  #G{genesis pipeline-resume} resumes it."
		if $state eq 'paused';
	output "#Y{Could not tell whether the pipeline is paused}: %s", $why
		if $state eq 'unknown';
	output "";

	my %job_by_name = map { $_->{name} => $_ } @$jobs;

	# A row is an environment, a job by what it does, its status and a note.
	my $row = sub {
		my ($of, $label, $job) = @_;
		return [$of, $label, _job_status_label($job), _job_status_note($job)];
	};

	# Each environment once, in the pipeline's order, its jobs under it, and
	# then the jobs that are no environment's.
	my (@rows, %seen);
	for my $env (@$envs) {
		$seen{$_} = 1 for grep {defined} @{$jobs_of->{$env}}{qw/notify deploy redeploy/};
	}
	for my $env (@of) {
		my $shown = 0;
		for my $kind (@wanted) {
			my $job_name = $jobs_of->{$env}{$kind} // next;
			my $job = $job_by_name{$job_name} or next;
			push @rows, $row->($shown++ ? '' : $env, $kind, $job);
		}
	}
	# The jobs that are no environment's: propagate where it is asked for,
	# and all of them where nothing is asked for and no environment named.
	my @own = $opts->{propagate}        ? grep {$_ eq 'propagate'} keys %job_by_name
	        : $asked || defined $named  ? ()
	        : grep {!$seen{$_}} keys %job_by_name;
	my $shown = 0;
	push @rows, map {$row->($shown++ ? '' : '(pipeline)', $_, $job_by_name{$_})} sort @own;

	# The pipeline as compiled has the jobs asked for, or the run was
	# refused above, so none here means the one fly holds does not.
	unless (@rows) {
		output "  fly lists none of the jobs asked for.  The pipeline it holds may ".
			"be older than the one this repository describes: #G{genesis pipeline-apply} sets it.";
		output "";
		exit 0;
	}

	my @head  = qw/Environment Job Status Notes/;
	my @width = map {my $i = $_; (sort {$b <=> $a} map {length $_->[$i]} [@head], @rows)[0]} 0 .. 3;
	$width[3] = 20 if $width[3] < 20;
	my $line  = sub {
		my $text = sprintf("  %-$width[0]s  %-$width[1]s  %-$width[2]s  %s", @_);
		return $text =~ s/\s+$//r;
	};
	output '%s', $line->(@head);
	output '%s', $line->(map {'-' x $_} @width);
	output '%s', $line->(@$_) for @rows;
	output "";
	exit 0;
}

# }}}
# pause - pause an environment's jobs, one kind of job, or the entire pipeline {{{
sub pause {
	return _set_paused(1, @_);
}

# }}}
# resume - resume an environment's jobs, one kind of job, or the entire pipeline {{{
sub resume {
	return _set_paused(0, @_);
}

# }}}
# _set_paused - what pause and resume share: which jobs, and telling fly {{{
#
# An environment's jobs are named for it and for what they do, deploy-<env>
# and so on, so an environment is not a job's name.  The names are read off
# the pipeline as it compiles, where an alias or a kind the repository has
# turned off is already settled.
sub _set_paused {
	my ($paused, $env) = @_;
	my ($verb, $done) = $paused ? ('pause', 'Paused') : ('resume', 'Resumed');

	my $opts   = get_options;
	bail({exitcode => CONFIG},
		"Refusing to %s.  The propagate job is no environment's: it propagates ".
		"to every one, so name it without #C{%s}.  To stop or restart ".
		"propagation to #C{%s} alone, use #G{genesis pipeline-hold} or ".
		"#G{genesis pipeline-release}.  Nothing was %sd.",
		$verb, $env, $env, $verb
	) if defined $env && $opts->{propagate};

	my $top   = _get_top($opts, skip_vault => 1);
	my @kinds = grep {$opts->{$_}} qw/notify deploy redeploy/;

	# Asked before the target is, so a run fly would do nothing for needs none.
	my ($name, $provider, @jobs);
	if (defined $env || @kinds) {
		my $result = _concourse_compile($top, "pipeline-$verb");
		$provider  = $result->{provider};
		$name      = $result->{ast}->metadata->{name}
			or bail("Pipeline AST has no name defined");
		my ($envs, $jobs_of) = _env_jobs($result);
		my ($named) = defined $env
			? grep {$_ eq $env || ($jobs_of->{$_}{alias} // '') eq $env} @$envs
			: ();
		bail({exitcode => CONFIG},
			"Refusing to %s.  The pipeline #C{%s} has no environment #C{%s}.  ".
			"Its environments are %s.  Nothing was %sd.",
			$verb, $name, $env, Genesis::sentence_join(map {"#C{$_}"} @$envs), $verb
		) if defined $env && !defined $named;

		# With no kind named, every job the environment has.
		my @of     = defined $named ? ($named) : @$envs;
		my @wanted = @kinds ? @kinds : qw/notify deploy redeploy/;
		@jobs = map {my $e = $_; map {$jobs_of->{$e}{$_} // ()} @wanted} @of;
		bail({exitcode => CONFIG},
			"Refusing to %s.  The pipeline #C{%s} has no %s job%s.  Nothing was %sd.",
			$verb, $name, join(' or ', @wanted),
			defined $named ? " for #C{$named}" : '', $verb
		) unless @jobs || $opts->{propagate};
	} else {
		# The pipeline and its propagate job are named by the configuration,
		# so stopping them waits on no environment or kit.
		_refuse_unless_concourse($top, "pipeline-$verb");
		$provider = $top->pipeline_provider;
		$name     = $top->pipeline_effective_name
			or bail("Neither pipeline.name nor deployment_type names the pipeline");
	}
	push @jobs, 'propagate' if $opts->{propagate};

	my $target = _concourse_target($provider, $opts);
	unless (@jobs) {
		$provider->set_pipeline_paused({target => $target}, $name, $paused,
			onfailure => "Could not $verb pipeline '$name'");
		info("%s pipeline #C{%s}", $done, $name);
		exit 0;
	}

	for my $job (@jobs) {
		$provider->set_job_paused({target => $target}, $name, $job, $paused,
			onfailure => "Could not $verb job '$job' in pipeline '$name'");
		info("%s job #C{%s} in pipeline #C{%s}", $done, $job, $name);
	}
	unless ($paused) {
		my ($state, $why) = _pipeline_pause_state($provider, $target, $name);
		_caution(
			"The pipeline #C{%s} is itself paused, so its jobs do not run.  ".
			"#G{genesis pipeline-resume}, with nothing named, resumes it.", $name
		) if $state eq 'paused';
		_caution(
			"Could not tell whether the pipeline #C{%s} is paused: %s\n".
			"If it is, the jobs resumed may not run until ".
			"#G{genesis pipeline-resume}, with nothing named, resumes it.", $name, $why
		) if $state eq 'unknown';
	}
	exit 0;
}

# }}}
# _pipeline_pause_state - paused, unpaused or unknown, and why where unknown (D232) {{{
sub _pipeline_pause_state {
	my ($provider, $target, $name) = @_;
	my ($state, $why) = $provider->pause_state({target => $target}, $name);
	return ($state) if defined $state && $state =~ /^(?:paused|unpaused)$/;
	$why = defined $state
		? sprintf("fly lists no pipeline %s on target %s", $name, $target)
		: ($why // 'fly gave no reason') =~ s/\s+$//r;
	debug("Could not read whether pipeline #C{%s} is paused: %s", $name, $why);
	return ('unknown', $why);
}

# }}}
# _env_jobs - each environment's jobs in the compiled pipeline, by kind {{{
sub _env_jobs {
	my ($result) = @_;
	my $ast      = $result->{ast};
	my $pipeline = eval {load_yaml($result->{output}{'pipeline.yml'} // '')} || {};
	my %compiled = map {($_->{name} => 1)} @{$pipeline->{jobs} || []};

	my (@envs, %jobs_of);
	for my $workflow ($ast->workflow_names) {
		my $nodes = ($ast->workflows->{$workflow} || {})->{graph}{nodes} || {};
		for my $env (eval {$ast->workflow_stage_order($workflow)}) {
			next if $jobs_of{$env};
			my $alias = $nodes->{$env}{alias} || $env;
			push @envs, $env;
			$jobs_of{$env} = {alias => $alias,
				map {$compiled{"$_-$alias"} ? ($_ => "$_-$alias") : ()} qw/notify deploy redeploy/};
		}
	}
	return (\@envs, \%jobs_of);
}

# }}}
# }}}
### The Session {{{

# _propagate_check_first - propagate's first stage: every question, then act {{{
sub _propagate_check_first {
	my ($top, $git, $opts) = @_;

	my $dry_run = $opts->{'dry-run'} ? 1 : 0;
	my $control = $top->control_branch;

	# A task's control trails R by Concourse's check, not by anyone's intent (D30).
	my $in_task = $ENV{GENESIS_PIPELINE_TASK} && !$dry_run ? 1 : 0;
	my $given   = $git->sha('HEAD');

	# A task's record of R may already be a tip its Genesis cannot read, so
	# it judges control once it has refreshed and looked at who should (D210).
	$top->assert_control_readable unless $in_task;

	# No pipeline section on the local control: nothing to ask R about (D64).
	if ($git->branch_exists("refs/heads/$control")) {
		# The deployment root's own config, which sits under the root's prefix
		# where the root is not the repository's top, as _topology_at reads it.
		my $path = (($git->prefixed(''))[0] // '') . '.genesis/config';
		my $blob = $git->read_blobs("refs/heads/$control", $path)->{$path};
		my $config = $blob ? eval {load_yaml($blob->{content})} : undef;
		bail({exitcode => CONFIG},
			"Refusing to run #C{genesis propagate}, because no pipeline is ".
			"configured on control: #C{.genesis/config} on #C{%s} has no ".
			"#C{pipeline} section.  Configure one on control, commit and push it, ".
			"run #C{genesis pipeline-apply}, then run this again.  Nothing was ".
			"written.", $control)
			unless ref($config) eq 'HASH' && exists $config->{pipeline};
	}

	my $remote  = $top->source_control_remote;
	my $ns      = "refs/genesis/preflight/$remote";
	my $session = $git->session(control => $control);
	$session->take_lock;

	my (@problems, $not_checked, $github);
	my ($topology, $pr_branch_of) = ({nodes => {}, order => []}, {});

	# A preview switches nothing, so only its own root's commits matter (D112).
	push @problems, $dry_run
		? ($git->preflight_problems,
		   Genesis::CI::Preflight::root_committed_problems($git, preview => 1))
		: Genesis::CI::Preflight::repository_problems($git);

	my $read = $git->snapshot_remote(remote => $remote, namespace => $ns,
		branches => [$control], globs => ['*/' . $top->type]);

	# Named below: whether its absence is a problem waits on the pipeline being enabled.
	my ($applied, @unapplied) = Genesis::CI::Preflight::applied_record_problems($top);

	my @reads_control = (
		'whether a provider pipeline owns propagation',
		'the environments',
		'the pull request branches',
		'the deployment branches',
		'the pull request reviews');

	if (!$read->{ok}) {
		my $because = $read->{kind} eq 'network'
			? 'the network or the remote is unreachable'
			: $read->{kind} eq 'auth'
			? 'the remote rejected our credentials'
			: 'the remote failed the request';
		push @problems, Genesis::CI::Preflight::problem(TEMPFAIL, sprintf(
			"Failed to reach #C{%s} to read the pipeline branches, because %s, ".
			"so nothing this command reads can be shown to be current.\n\n%s\n\n".
			"Restore access to #C{%s} and run the command again.",
			$remote, $because, ($read->{err} || 'no further detail') =~ s/\s+$//r,
			$remote));
		push @problems, @unapplied;
		$not_checked = {
			because => "nothing could be read from #C{$remote}",
			checks  => ["control's standing", @reads_control]};
	} elsif (my @standing = Genesis::CI::Preflight::control_problems($top, $git,
			tracking      => $ns,
			creates_local => $dry_run ? 0 : 1,
			preview       => $dry_run,
			permit_ahead  => $dry_run,
			permit_behind => $in_task)) {
		push @problems, @standing, @unapplied;
		$not_checked = {
			because => 'the topology is read from control',
			checks  => \@reads_control};
	} elsif ($in_task && @problems) {
		# Refused for its own tree, a task neither hands over nor reads control.
		push @problems, @unapplied;
		$not_checked = {
			because => "this build's own tree is refused first",
			checks  => \@reads_control};
	} else {
		# Before control's configuration is read, since the tip's Genesis may
		# be the only one that can read it.  It does not return where it execs.
		_hand_to_newer_genesis($top, $git, $session, $ns, $given,
			$git->snapshot_refs(namespace => $ns)->{$control}) if $in_task;

		# A preview with control ahead assumes it pushed, reading the local shape (D30).
		my $ahead = $dry_run && ((
			$git->resolve_branch($control, tracking => $ns) // {})->{state} // ''
		) eq 'ahead';
		$top->read_shape_from($ahead ? "refs/heads/$control" : "$ns/$control");
		info("There is no local #C{%s}, so this preview reads #C{%s/%s}.",
			$control, $remote, $control)
			if $dry_run && !$git->branch_exists("refs/heads/$control");

		# Not enabled ends the questions about it, the applied record's among them (D64).
		if (my @off = Genesis::CI::Preflight::pipeline_problems($top, $applied)) {
			push @problems, @off, grep {$_->{code} != CONFIG} @unapplied;
			$not_checked = {
				because => 'the pipeline is not enabled',
				checks  => \@reads_control};
		} else {
			push @problems, @unapplied;
			push @problems, Genesis::CI::Preflight::provider_gate_problems($top, $opts,
				dry_run => $dry_run);

			$topology = $top->pipeline_topology;
			push @problems, Genesis::CI::Preflight::problem(CONFIG,
				"No environments with pipeline metadata found.")
				unless %{$topology->{nodes}};

			my @prefix;
			($pr_branch_of, @prefix) = Genesis::CI::Preflight::prefix_problems($top,
				topology => $topology);
			my (undef, @initial) = Genesis::CI::Preflight::initial_state_problems($top, $git,
				envs     => $topology->{order},
				tracking => $ns);
			push @problems, @prefix, @initial;

			# By hand, the token the configuration names stands in for the
			# shell's wherever a pull request is read or written (D178).
			my $named = (grep {$topology->{nodes}{$_}{require_pr}} @{$topology->{order}})
				? _take_named_github_token($top) : {};

			# The reviews are read by pull request branch, so a branch that
			# collides would be asked about under a name that is not its own.
			if (@prefix) {
				$not_checked = {
					because => 'the pull request branches collide',
					checks  => ['the pull request reviews']};
			} elsif ($ENV{GITHUB_AUTH_TOKEN}
					and grep {$topology->{nodes}{$_}{require_pr}} @{$topology->{order}}
					and my @host = Genesis::CI::Preflight::host_repository_problems($top, $top->github_client,
						token => _token_called($named))) {
				# The reviews are read from the repository the host just refused.
				push @problems, @host;
				$not_checked = {
					because => 'the repository could not be asked about',
					checks  => ['the pull request reviews']};
			} else {
				my @github;
				($github, @github) = Genesis::CI::Preflight::github_problems($top,
					dry_run => $dry_run,
					envs    => [map {{
						env       => $_,
						branch    => $top->branch_for($_),
						pr_branch => $pr_branch_of->{$_},
					}} grep {$topology->{nodes}{$_}{require_pr}} @{$topology->{order}}]);
				push @problems, @github;
			}
		}
	}

	if (@problems) {
		$git->clear_snapshot(namespace => $ns);
		$session->release_lock;
		Genesis::CI::Preflight::refuse_once(
			problems => \@problems,
			action   => 'run #C{genesis propagate}',
			outcome  => 'Nothing was written.',
			($not_checked ? (not_checked => $not_checked) : ()));
	}

	Genesis::CI::Preflight::confirm_provider_gate($top, $opts, dry_run => $dry_run);

	# Not the pull request branches: their tracking refs are what a publish leases against.
	my @branches = ($control, map {$top->branch_for($_)} @{$topology->{order}});
	my $held     = $git->snapshot_refs(namespace => $ns);
	$git->promote_snapshot(remote => $remote, namespace => $ns,
		names => \@branches);

	# Each pull request branch as R held it at this read, which is what its
	# rebuild leases against; a task's clone tracks none of them (T462).
	my %pr_tips = map {($_ => $held->{$_})} values %$pr_branch_of;

	# Never the branch the tree stands on, and none for a preview.
	my $here = $git->checked_out_branch // '';
	my (@fetched, @created, @absent);
	for my $branch (@branches) {
		push(@absent, $branch), next unless defined $held->{$branch};
		push @fetched, $branch;
		next if $dry_run
			|| $branch eq $here || $git->branch_exists("refs/heads/$branch");
		$git->create_branch($branch, $held->{$branch});
		push @created, $branch;
	}
	_take_control_tip($top, $git, $session, $given, $held->{$control}) if $in_task;

	return {
		refreshed    => {ok => 1, kind => 'success', fetched => \@fetched,
		                 created => \@created, absent => \@absent},
		pr_branch_of => $pr_branch_of,
		pr_tips      => \%pr_tips,
		github       => $github};
}

# }}}
# _take_control_tip - a pipeline task propagates R's control, as its Genesis {{{
sub _take_control_tip {
	my ($top, $git, $session, $given, $tip) = @_;
	return unless defined $tip && defined $given && $given ne $tip
		&& $git->is_ancestor($given, $tip);

	my $control = $top->control_branch;
	$git->stand_on_fast_forward($control, $tip);
	info("This build was given #C{%s@%s}, and #C{%s/%s} has moved on since, so ".
		"propagating from #C{%s@%s}, the remote's tip.",
		$control, substr($given, 0, 8), $top->source_control_remote, $control,
		$control, substr($tip, 0, 8));
	return;
}

# }}}
# _hand_to_newer_genesis - a task whose tip embeds a newer Genesis becomes it {{{
sub _hand_to_newer_genesis {
	my ($top, $git, $session, $ns, $given, $tip) = @_;
	return unless defined $tip && defined $given && $given ne $tip
		&& $git->is_ancestor($given, $tip);

	# The cheap exits first: already handed to, not runnable, or unchanged.
	return if $ENV{GENESIS_PROPAGATE_TIP};
	my $embedded = '.genesis/bin/genesis';
	my ($bin)    = $git->prefixed($embedded);
	my ($listed) = run({dir => $top->path, stderr => 0, output => 'reveal'},
		'git', 'ls-tree', $tip, '--', $embedded);
	return unless ($listed // '') =~ /^100755 blob /;
	return if ($git->rev_parse("$given:$bin") // '') eq ($git->rev_parse("$tip:$bin") // '');

	# Newer, and not merely different: each copy says which Genesis it is.
	my $control = $top->control_branch;
	my $at      = sprintf('%s@%s', $control, substr($given, 0, 8));
	my %label   = (
		$at       => $git->read_blobs($given, $bin)->{$bin},
		'the tip' => $git->read_blobs($tip, $bin)->{$bin},
	);
	return info("The tip carries a different #C{%s}, but #C{%s} embeds none to ".
		"compare it with, so this Genesis carries on.", $embedded, $at)
		unless $label{$at};
	$_ = Genesis::Top::embedded_label($_->{content}) for values %label;
	for my $where ($at, 'the tip') {
		return info("The tip carries a different #C{%s}, but the one at %s does ".
			"not say which Genesis it is, so this Genesis carries on.",
			$embedded, $where eq $at ? "#C{$at}" : $where)
			unless defined $label{$where} && defined scalar semver($label{$where});
	}
	return debug("The tip embeds Genesis #C{%s}, which is no newer than the #C{%s} ".
		"at #C{%s}, so this Genesis carries on.", $label{'the tip'}, $label{$at}, $at)
		if new_enough($label{$at}, $label{'the tip'});

	$git->stand_on_fast_forward($control, $tip);
	info("This build was given #C{%s}, and #C{%s/%s} has moved on since.  The ".
		"tip embeds a newer Genesis (#C{%s}, where #C{%s} embeds #C{%s}), so ".
		"handing over to it to propagate #C{%s@%s}.",
		$at, $top->source_control_remote, $control,
		$label{'the tip'}, $at, $label{$at}, $control, substr($tip, 0, 8));

	# An exec skips every END block, so what this run holds is let go here.
	$git->clear_snapshot(namespace => $ns);
	$session->release_lock;
	Service::Git::reset_ci_credentials();
	delete $ENV{GENESIS_LIB}; # or the tip's Genesis loads this one's library
	$ENV{GENESIS_PROPAGATE_TIP} = $tip;
	my $path = $top->path($embedded);
	$_->flush for (*STDOUT{IO}, *STDERR{IO});
	exec {$path} $path, @ARGV
		or bail("Failed to run #C{%s}: %s", $path, $!);
}

# }}}
# _write_pr_summary - the pull requests a run opened or updated, for Slack {{{
sub _write_pr_summary {
	my ($file, $environments) = @_;
	my @lines = map {
		my $pr = $_->{pr};
		sprintf("%s: %s <%s|#%d>, %d commit%s%s", $_->{env}, $pr->{synced},
			$pr->{url}, $pr->{number}, $pr->{commits} // 0,
			($pr->{commits} // 0) == 1 ? '' : 's',
			$pr->{code_owners} ? ", needs a code owner's review" : '');
	} grep {$_->{pr} && $_->{pr}{synced} && $_->{pr}{url}} @{$environments || []};
	mkfile_or_fail($file, join('', map {"$_\n"} @lines));
	return scalar @lines;
}

# }}}
# open_control_session - begin a session and stand it on control {{{
#
# The run switches to control inside its session rather than refusing off it,
# and finish puts the operator back where they stood.  The switch is what
# makes the run read the same topology wherever the operator was standing,
# because the environment files are read off the working tree and a feature
# branch carries whichever of them its author happened to touch.
#
# Nothing here asks whether the local control ref is there, because every
# caller reaches this sub through Genesis::CI::Preflight::require_control,
# which refuses each state in which that ref could be missing.  A branch
# that exists on neither side is refused there as configuration, and one
# that is on the remote and not in this clone is refused there as data, so
# by the time the switch below runs the ref is always in hand.
#
# The session comes from the handle rather than being built here, because
# the handle memoises one session per working tree, and that is what makes
# the one-session-per-run claim of I9 checkable rather than asserted.
sub open_control_session {
	my ($top, $git) = @_;

	my $control = $top->control_branch;
	my $session = $git->session(control => $control);
	$session->begin;
	$session->switch($control);
	return $session;
}

# }}}
# }}}
### Deprecated Commands {{{

# repipe, graph and describe, the v2 commands outside the pipeline- family,
# are retired in 3.2 (D151), and ci_pipeline_deploy, ci_show_changes,
# ci_generate_cache, and
# ci_pipeline_run_errand, which were the legacy pipeline task entry points,
# have been retired.  Their commands remain registered in bin/genesis with
# `retired => ...` so run_command bails at dispatch time and a legacy pipeline
# fails loudly instead of producing a silent-but-inconsistent deploy.  See
# lib/Genesis/Commands.pm run_command.

# }}}
# }}}
### Internal Compiler Helpers {{{

# _caution - a warning as a paragraph of its own, apart from the report's lines (D186) {{{
sub _caution {
	return warning({paragraph => 1, offset => 1}, @_);
}

# }}}
# _check_embedded_genesis - refuse a control whose embedded Genesis is not the one applying (D189) {{{
sub _check_embedded_genesis {
	my ($top, %opts) = @_;

	# A dry run reads the tree in front of it, as it reads the shape (D112).
	my $found = $top->embedded_genesis(commit => $opts{dry_run} ? undef : $top->shape_commit);
	return 1 if $found->{is} eq 'same';

	my $at    = $opts{dry_run} ? 'in this working tree' : sprintf('at #C{%s}', $top->control_branch);
	my $steps = sprintf(
		"To embed this one: run #C{genesis embed}, commit #C{.genesis/bin/genesis}, ".
		"and get it to #C{%s} by the push or pull request it takes.", $top->control_branch);

	if ($found->{is} eq 'same-version') {
		_caution(
			"The Genesis embedded %s is another build of #C{%s}, the version running ".
			"this apply.  The pipeline's tasks run the embedded one.\n%s",
			$at, $found->{running}, $steps);
		return 1;
	}

	my $what = $found->{is} eq 'missing' ? "No Genesis is embedded $at"
		: defined $found->{embedded}     ? "The Genesis embedded $at is #C{$found->{embedded}}"
		:                                  "The Genesis embedded $at is not a build a version can be read from";
	my $why = sprintf(
		"%s, and this apply is run by #C{%s}.  Every task of the pipeline runs ".
		"the embedded one, so the pipeline this sets is compiled by a Genesis ".
		"its tasks do not run.\n%s",
		$what, $found->{running} // 'a Genesis of no known version', $steps);

	if ($opts{dry_run}) {
		_caution("%s\nA real apply refuses here; #C{--embed-mismatch-ok} has it go on.", $why);
		return 1;
	}
	if ($opts{mismatch_ok}) {
		_caution("%s\nGoing on, as #C{--embed-mismatch-ok} asks.", $why);
		return 1;
	}
	bail(
		{exitcode => CONFIG},
		"Refusing to apply.  %s\n\nNothing was written.  #C{--embed-mismatch-ok} ".
		"applies anyway, for a change that is the apply's own and no task's.", $why);
}

# }}}
# _take_named_github_token - act with the token the configuration names, for the caller's scope (D178) {{{
#
# Assigns GITHUB_AUTH_TOKEN, which the caller has localised.
sub _take_named_github_token {
	my ($top) = @_;
	my $shell_token = $ENV{GITHUB_AUTH_TOKEN} ? 1 : 0;
	my $named       = $top->pipeline_github_token;
	$ENV{GITHUB_AUTH_TOKEN} = $named->{token} if defined $named->{token};
	_say_github_token($named, $shell_token);
	return $named;
}

# }}}
# _token_called - what to call the token a command is acting on GitHub with {{{
sub _token_called {
	my ($named) = @_;
	return defined(($named || {})->{at})
		? sprintf('the token at #C{%s}', $named->{at})
		: '#C{GITHUB_AUTH_TOKEN}';
}

# }}}
# _say_github_token - which token the command acts on GitHub with, where the store was asked (D177, D178) {{{
sub _say_github_token {
	my ($named, $shell_token) = @_;
	if (defined $named->{at}) {
		info(
			"  #Gi{using} the GitHub token at #C{%s}, which %s names%s",
			$named->{at}, $named->{named_by},
			$shell_token ? ', in place of #C{GITHUB_AUTH_TOKEN}' : ''
		);
	} elsif ($shell_token && defined $named->{named_by}) {
		# The configuration names a token the store did not give, so the
		# operator is told the shell's is what is acting.
		info("  #Yi{using} #C{GITHUB_AUTH_TOKEN}, as%s", $named->{why} =~ s/\A and//r);
	}
	return;
}

# }}}
# _admin_github_client - the client that makes the apply's admin calls (D191) {{{
#
# With the store's token and the shell's both to hand, each is asked about
# once, by the repository's own answer for it, and the shell's makes the
# admin calls only where it has admin and the store's has not.  With one
# token there is nothing to choose and nothing is asked.
sub _admin_github_client {
	my ($top, $owner_repo, $named, $shell, %opts) = @_;
	my $stored = $named->{token};
	return $top->github_client
		unless defined($stored) && length($stored)
			&& defined($shell) && length($shell) && $shell ne $stored;

	my (%client, %admin);
	for my $which ([stored => $stored], [shell => $shell]) {
		my ($name, $token) = @$which;
		local $ENV{GITHUB_AUTH_TOKEN} = $token;
		$client{$name} = $top->github_client;
		my ($code, $repository) = $client{$name}->repository($owner_repo);
		$admin{$name} = ($code == 200 && $repository->{permissions}{admin}) ? 1 : 0;
	}

	my $calls = $opts{hook} ? 'the branch protection and the push hook' : 'the branch protection';
	if ($admin{shell} && !$admin{stored}) {
		info(
			"  #Gi{using} #C{GITHUB_AUTH_TOKEN} for %s, since it has admin on ".
			"#C{%s} and the token at #C{%s} does not",
			$calls, $owner_repo, $named->{at}
		);
		return $client{shell};
	}
	info(
		"  #Yi{using} the token at #C{%s} for %s, though neither it nor ".
		"#C{GITHUB_AUTH_TOKEN} has admin on #C{%s}",
		$named->{at}, $calls, $owner_repo
	) unless $admin{stored};
	return $client{stored};
}

# }}}
# _check_pipeline_secrets - every reference, where Concourse will read it (D142) {{{
sub _check_pipeline_secrets {
	my ($top, $yaml, %opts) = @_;
	my $store = $top->pipeline_secrets_store or return;
	my %used  = _secret_references($yaml);
	return unless %used;

	my ($vault, $why);
	if ($opts{skip_vault}) {
		$why = '--skip-vault was given';
	} else {
		$vault = eval {$top->pipeline_secrets_vault};
		my $status = $vault ? (eval {$vault->status} // 'unreachable') : 'unreachable';
		$why = "the store is $status" unless $status eq 'ok';
	}

	info("\n#G{Checking the pipeline's secrets} where Concourse reads them, %s",
		$store->{url} ? "in #C{$store->{url}}" : "in the repository's vault");
	# One status column for every line, whatever was read or written.
	my $line = sub {
		my ($colour, $word, $what) = @_;
		info("  #%s{%s}%s %s", $colour, $word, ' ' x (11 - length $word), $what);
	};
	# What the apply itself did to a secret is said on that secret's line,
	# with the word for it, where a block of its own once said it first.
	# Where a secret is, is said as the scope it is in.  The reference before
	# it has already named the secret, so its own path would say that twice.
	my $scope = sub {
		my ($path, $name) = @_;
		$name =~ s{^/+}{};
		return $path =~ s{/\Q$name\E\z}{}r;
	};
	my $acted = sub {
		my ($did, $what, $name) = @_;
		$line->($did->{word} eq 'not copied' ? 'R' : 'G', $did->{word},
			$what . ($did->{at} ? sprintf(" at #C{%s}", $scope->($did->{at}, $name)) : '')
			      . ($did->{note} // ''));
	};
	# A director's credentials are one secret of several keys, reported
	# once beneath the rest and so left out of the list of references.
	my @directors = @{$opts{directors} || []};
	my %grouped   = map {($_ => 1)} map {@{$_->{refs} || []}} @directors;

	my @missing;
	for my $ref (sort keys %used) {
		next if $grouped{$ref};
		my ($name, $key) = Genesis::Top::secret_reference_parts($ref);
		unless (defined $name) {
			info("  #Ki{not checked} %s, from a var source of its own", $ref);
			next;
		}
		if ($why) {
			$line->('Y', 'unverified', "$ref ($why)");
			next;
		}
		if (my $did = ($opts{written} || {})->{$ref}) {
			$acted->($did, $ref, $name);
			next;
		}
		my @paths = $top->pipeline_secret_paths($name);
		if (my ($found) = grep {$vault->has($_, $key)} @paths) {
			$line->('G', 'found', sprintf("%s at #C{%s}", $ref, $scope->($found, $name)));
		} else {
			$line->('R', 'missing', sprintf("%s, used by %s; Concourse reads %s",
				$ref, join(', ', @{$used{$ref}}), join(', then ', map {"#C{$_}"} @paths)));
			push @missing, $ref;
		}
	}
	if (@directors) {
		info("\n  #G{BOSH director credentials}, copied from each director's exodus record");
		$acted->($_, $_->{name}, $_->{name}) for @directors;
	}
	return unless @missing && !$opts{dry_run} && !$opts{missing_ok};

	bail({exitcode => CONFIG},
		"Refusing to apply.  %s the pipeline references %s found nowhere ".
		"Concourse would read %s, so the jobs that use %s would fail when they ".
		"run.\n\nSet %s at one of the paths above, or give ".
		"#C{--missing-secrets-ok} to set the pipeline anyway, as for a first ".
		"apply whose secrets are set afterwards.  No branch was created and no ".
		"pipeline was set.",
		@missing == 1 ? 'One secret' : scalar(@missing).' secrets',
		@missing == 1 ? 'is' : 'are', @missing == 1 ? 'it' : 'them',
		@missing == 1 ? 'it' : 'them', @missing == 1 ? 'it' : 'each');
}

# }}}
# _webhook_reference, _webhook_store_path, _webhook_url_base - where the webhook lives (D145) {{{
sub _webhook_reference {
	require Genesis::CI::Compiler::PipelineDescriptor;
	return Genesis::CI::Compiler::PipelineDescriptor::WEBHOOK_TOKEN_REF() =~ s/:/./r;
}

sub _webhook_store_path {
	my ($top) = @_;
	my $store = $top->pipeline_secrets_store or return undef;
	require Genesis::CI::Compiler::PipelineDescriptor;
	my ($name) = split /:/, Genesis::CI::Compiler::PipelineDescriptor::WEBHOOK_TOKEN_REF();
	return "$store->{path_prefix}/$store->{team}/$store->{pipeline}/$name";
}

sub _webhook_url_base {
	my ($top) = @_;
	my $store = $top->pipeline_secrets_store or return undef;
	my $url   = $top->_shape->config->get('pipeline.provider.url') or return undef;
	return sprintf('%s/api/v1/teams/%s/pipelines/%s/resources/control-branch/check/webhook',
		$url =~ s{/+$}{}r, $store->{team}, $store->{pipeline});
}

# }}}
# _apply_webhook_token - the pipeline's webhook token in the store, kept or made (D145) {{{
sub _apply_webhook_token {
	my ($top, %opts) = @_;
	return () unless $top->pipeline_webhooks;
	my $path = _webhook_store_path($top) or return ();

	# Nothing is said here: what was done is the secret check's to report,
	# on the token's own line, and a store not read is unverified there.
	return () if $opts{skip_vault};
	my $vault  = eval {$top->pipeline_secrets_vault};
	my $status = $vault ? (eval {$vault->status} // 'unreachable') : 'unreachable';
	return () if $status ne 'ok';

	my $have = $vault->has($path, 'token') ? $vault->get($path, 'token') : undef;
	return ($have) if defined $have && length $have && !$opts{rotate};

	my $verb = (defined $have && length $have) ? 'rotate' : 'generate';
	return (undef, {word => 'pending', at => $path, note => ", which this apply would $verb"})
		if $opts{dry_run};

	my $token = _random_token();
	$vault->set($path, token => $token);
	return ($token, {word => $verb eq 'rotate' ? 'rotated' : 'generated', at => $path});
}

# }}}
# _apply_director_credentials - each tracked director's credentials, from its exodus record (D149) {{{
#
# Each pair is the key the check reads and the exodus key it is copied from.
my @DIRECTOR_KEYS = (
	[url => 'url'], [ca_cert => 'ca_cert'],
	[client => 'admin_username'], [client_secret => 'admin_password'],
);
sub _apply_director_credentials {
	my ($top, $ast, %opts) = @_;
	my $store = $top->pipeline_secrets_store or return ();
	require Genesis::CI::Compiler::PipelineDescriptor;
	my $directors = Genesis::CI::Compiler::PipelineDescriptor->new(ast => $ast)->tracked_directors;
	return () unless %$directors;

	# Nothing is said here: each director is one line of the secret check,
	# and a store not read leaves its references unverified there.
	return () if $opts{skip_vault};
	my $vault  = eval {$top->pipeline_secrets_vault};
	my $status = $vault ? (eval {$vault->status} // 'unreachable') : 'unreachable';
	return () if $status ne 'ok';

	my @did;
	for my $director (sort keys %$directors) {
		my $name = "bosh/$director";
		my $path = "$store->{path_prefix}/$store->{team}/$store->{pipeline}/$name";
		my ($record, $from, $why) = _director_record($top, $directors->{$director}[0]);
		if ($why) {
			# Its references stay in the check's own list, found or missing.
			push @did, {name => $name, word => 'not copied', note => ": $why"};
			next;
		}

		my %want = map {($_->[0] => $record->{$_->[1]})} @DIRECTOR_KEYS;
		my %line = (name => $name, at => $path, refs => [map {"$name.$_"} sort keys %want]);
		my $have = $vault->has($path) ? ($vault->get($path) // {}) : {};
		unless (grep {($have->{$_} // '') ne $want{$_}} keys %want) {
			push @did, {%line, word => 'found'};
			next;
		}
		my $verb = %$have ? 'update' : 'copy';
		if ($opts{dry_run}) {
			push @did, {%line, word => 'pending',
				note => sprintf(", which this apply would %s from #C{%s}", $verb, $from)};
			next;
		}
		$vault->set($path, %want);
		push @did, {%line, word => $verb eq 'copy' ? 'copied' : 'updated',
			note => sprintf(", from #C{%s}", $from)};
	}
	return @did;
}

# }}}
# _director_record - the director's exodus record an environment deploys by, or why not {{{
#
# Returns ($record, $exodus_path) or (undef, $exodus_path, $why).
sub _director_record {
	my ($top, $env_name) = @_;
	my ($path, $vault) = eval {$top->control_env($env_name)->director_exodus};
	return (undef, undef, "the director of #C{$env_name} could not be found: "
		.(($@ // '') =~ s/\s+\z//r || 'no director')) unless $path;

	my $status = eval {$vault->status} // 'unreachable';
	return (undef, $path, "the vault holding #C{$path} is $status") unless $status eq 'ok';
	my $record = $vault->has($path) ? $vault->get($path) : undef;
	return (undef, $path, "there is no exodus record at #C{$path}") unless ref($record) eq 'HASH';
	my @lacking = grep {!defined $record->{$_} || $record->{$_} eq ''} map {$_->[1]} @DIRECTOR_KEYS;
	return (undef, $path, sprintf("the exodus record at #C{%s} lacks %s", $path, join(', ', @lacking)))
		if @lacking;
	return ($record, $path);
}

# }}}
# _apply_orphans - environments whose files left control, reported, and cleaned up on request (D153) {{{
sub _apply_orphans {
	my ($top, $git, %opts) = @_;
	# A dry run without a remote (D118) has no branches to find orphans by.
	return 0 if $opts{dry_run} && defined $top->source_control_problem;
	my @orphans = _find_orphans($top, $git, %opts) or return 0;

	info("\n#Y{Orphaned environments}, whose files have left control, and what the pipeline made for them");
	for my $o (@orphans) {
		info("  #Y{orphan} #C{%s}", $o->{env});
		info("    branch        #C{%s}", $o->{branch});
		info("    pull request  #C{%s}%s", $o->{pr_branch},
			$o->{pr} ? sprintf(", open as #%d", $o->{pr}{number}) : '') if $o->{pr_branch};
		info("    ruleset       #C{%s}%s", $_->{name}, $_->{why} ? " (unverified: $_->{why})" : '')
			for @{$o->{rulesets}};
		if (my $gap = $o->{unread}) {
			# The row stays, with the gap shown: whether it left records, and
			# whether it is still deployed, are both things nothing read.
			info("    records       #Y{%s}, because %s",
				$gap->{skipped} ? 'unverified' : 'could not read', $gap->{why});
			next;
		}
		info("    record        #C{%s}", $_) for @{$o->{records}};
		_caution("#C{%s} is still deployed, by its exodus record at #C{%s}: removing its file did not ".
			"tear it down.  Restore the file from #C{%s} and run #C{genesis %s terminate}.",
			$o->{env}, $o->{exodus}, $o->{branch}, $o->{env}) if $o->{deployed};
	}
	# A gap the operator did not ask for is the report's own failure, and is
	# worth the worst of the causes the reads failed for (D163).  One that
	# names no code, such as a vault that is not up, is worth UNAVAILABLE.
	my @unread   = grep {$_->{unread}} @orphans;
	my @failures = grep {!$_->{unread}{skipped}} @unread;
	my $code = @failures
		? Genesis::CI::Preflight::worst_code(
			map {$_->{unread}{exit_code} // UNAVAILABLE} @failures) // UNAVAILABLE
		: 0;

	unless ($opts{cleanup}) {
		info("  Nothing was removed; #C{--cleanup-orphans} removes these traces.");
		_caution(
			"The report above is incomplete: the vault records of %s could not be read.  ".
			"The apply goes on, and exits non-zero when it is done.",
			join(', ', map {"#C{$_->{env}}"} @failures)
		) if @failures;
		return $code;
	}

	# A cleanup that cannot read an orphan's records does not know the full
	# set of its traces, so it removes none of them.
	bail({exitcode => $code || UNAVAILABLE},
		"Cannot remove the traces of the orphaned environments: the vault records of ".
		"%s could not be read, because %s.  The records an orphan left in the vault are ".
		"among its traces, so without them the full set is not known.\n\n".
		"Nothing was removed.  %s  Run #C{genesis pipeline-apply --cleanup-orphans} ".
		"again once the vault can be read%s.",
		join(', ', map {"#C{$_->{env}}"} @unread), $unread[0]{unread}{why},
		$opts{dry_run} ? "A dry run changes nothing."
			: "Before this, the apply created any deployment branch that was missing and ".
			  "applied the branch protection.  It had not yet written its records or set ".
			  "the pipeline, which #C{genesis pipeline-apply} without #C{--cleanup-orphans} does.",
		$unread[0]{unread}{skipped} ? ', without #C{--skip-vault}' : ''
	) if @unread;

	if ($opts{dry_run}) {
		info("  #Yi{would remove} every trace above but the deployments themselves");
		return 0;
	}
	require Genesis::UI;
	unless ($opts{yes} || Genesis::UI::prompt_for_boolean(
			"Remove these traces of the orphaned environments? [y|n]", 0)) {
		info("  Nothing was removed.");
		return 0;
	}
	_cleanup_orphan($git, $_, %opts) for @orphans;
	return 0;
}

# }}}
# _find_orphans - each orphaned environment, with its traces (D153) {{{
sub _find_orphans {
	my ($top, $git, %opts) = @_;
	my $type    = $top->type;
	my $control = $top->control_branch;
	my %known   = map {($_ => 1)} @{$top->pipeline_topology->{order} || []};
	my $prefix  = $top->pr_prefix;
	my @heads   = $git->remote_heads;
	my %on      = map {($_ => 1)} @heads;

	# The records an orphan left in the vault are among its traces.  Where
	# they are not read, each orphan carries why, so the report can show the
	# gap and a cleanup knows it does not have the full set.
	my ($vault, $unread);
	if ($opts{skip_vault}) {
		$unread = {skipped => 1, why => '#C{--skip-vault} was given'};
	} else {
		$vault = eval {$top->vault};
		my $status = $vault ? (eval {$vault->status} // 'unreachable') : 'unreachable';
		($vault, $unread) = (undef, {why => "the vault is $status"}) unless $status eq 'ok';
	}
	my $mount = $top->_pipeline_exodus_mount;

	my @orphans;
	for my $branch (@heads) {
		my ($env) = $branch =~ m{^([^/]+)/\Q$type\E$} or next;
		next if $known{$env} || $branch eq $control || index($branch, $prefix) == 0;
		# Its file was on this root's control once, which tells it from a
		# branch of the same type another root keeps.
		my ($seen) = run({dir => $top->path, passfail => 0, stderr => 0, output => 'reveal'},
			'git', 'log', '-1', '--format=%H', $control, '--', "$env.yml");
		next unless ($seen // '') =~ /\S/;

		my $pr_branch = "$prefix$branch";
		my %o = (env => $env, branch => $branch, rulesets => [], records => [],
			exodus => "$mount$branch",
			($on{$pr_branch} ? (pr_branch => $pr_branch) : ()));
		if ($opts{gh} && $opts{owner_repo}) {
			if ($o{pr_branch}) {
				my $open = eval {$opts{gh}->open_prs($opts{owner_repo}, $branch, $pr_branch)} || [];
				($o{pr}) = @$open;
			}
			my ($set, $why) = $opts{gh}->ruleset_named($opts{owner_repo}, "genesis-$branch");
			push @{$o{rulesets}}, {name => "genesis-$branch", id => $set->{id}} if $set;
			push @{$o{rulesets}}, {name => "genesis-$branch", why => $why} if $why;
		}
		if ($vault) {
			# All of them or none: a list cut short by a read that failed
			# would pass for the whole of what the orphan left.
			my (@records, $deployed);
			if (eval {
				@records  = grep {$vault->has($_)} map {"$o{exodus}/$_"} qw/pipeline hold proposed/;
				$deployed = $vault->has($o{exodus}) ? 1 : 0;
				1;
			}) {
				@o{qw/records deployed vault/} = (\@records, $deployed, $vault);
			} else {
				# The reason, and the code its cause earns beside it (D163).
				my $failure = $@;
				require Genesis::CI::Walk;
				$o{unread} = {
					why       => Genesis::CI::Walk::_load_error($failure),
					exit_code => Genesis::CI::Walk::_error_code($failure),
				};
			}
		} else {
			$o{unread} = $unread;
		}
		push @orphans, \%o;
	}
	return @orphans;
}

# }}}
# _cleanup_orphan - remove one orphan's traces, reporting what could not go (D153) {{{
sub _cleanup_orphan {
	my ($git, $o, %opts) = @_;
	my ($gh, $repo) = @opts{qw/gh owner_repo/};
	my $done = sub {
		my ($what, $why, $did) = @_;
		$why ? _caution("#Y{could not %s} %s: %s", $did ? 'close' : 'remove', $what, $why)
		     : info("  #G{%s} %s", $did // 'removed', $what);
	};

	if ($o->{pr} && $gh) {
		my $number = $o->{pr}{number};
		my (undef, $why) = $gh->comment_on_pr($repo, $number, sprintf(
			"Closed by `genesis pipeline-apply --cleanup-orphans`: the environment %s ".
			"has no file on control any more, so nothing will be delivered here.",
			$o->{env}));
		$why //= (eval {$gh->update_pr($repo, $number, state => 'closed'); 1} ? undef
			: (($@ // '') =~ s/\s+\z//r || 'the close failed'));
		$done->("pull request #$number", $why, 'closed');
	}
	for my $set (@{$o->{rulesets}}) {
		my $why = $set->{why};
		(undef, $why) = $gh->delete_ruleset($repo, $set->{id}) unless $why;
		$done->("ruleset $set->{name}", $why);
	}
	for my $branch (grep {defined} $o->{pr_branch}, $o->{branch}) {
		my ($ok, $why) = $git->delete_remote_branch($branch);
		$done->("branch $branch", $ok ? undef : $why);
	}
	for my $path (@{$o->{records}}) {
		my $ok = eval {$o->{vault}->clear($path); 1};
		$done->("record $path", $ok ? undef : (($@ // '') =~ s/\s+\z//r || 'the clear failed'));
	}
	return;
}

# }}}
# _random_token - 256 bits from the system's cryptographic source, as hex {{{
sub _random_token {
	open my $fh, '<:raw', '/dev/urandom'
		or bail("Could not read /dev/urandom to make the webhook token: %s", $!);
	my $read = read($fh, my $bytes, 32);
	close $fh;
	bail("Could not read enough of /dev/urandom to make the webhook token")
		unless ($read // 0) == 32;
	return unpack('H*', $bytes);
}

# }}}
# _apply_webhook_hook - the GitHub push hook that calls control-branch's check (D145) {{{
sub _apply_webhook_hook {
	my ($top, $gh, $owner_repo, %opts) = @_;
	my $base = _webhook_url_base($top) or return;
	my $on   = $top->pipeline_webhooks;
	my $path = _webhook_store_path($top);
	# What an operator configures by hand: the token is named, never shown.
	my $shown = "$base?webhook_token=<the token at $path:token>";
	# The same for a warning, the URL on a line of its own so it copies whole.
	my $by_hand = "calling:\n  #C{$base?webhook_token=<token>}\n".
		"where #C{<token>} is the value at #C{$path:token}";

	unless ($gh && $owner_repo) {
		info("  #Yi{skipped} the GitHub webhook, because #C{GITHUB_AUTH_TOKEN} is not set%s; ".
			"configure a push hook calling #C{%s}", $opts{no_token} // '', $shown) if $on;
		return;
	}

	my ($code, $hooks, $why) = $gh->list_hooks($owner_repo);
	unless (defined $hooks) {
		_caution("#Y{unverified} the GitHub webhook, because the repository's hooks could not be read ".
			"(%s).\nConfigure a push hook %s", $why, $by_hand) if $on;
		return;
	}
	my @ours = grep {index($_->{config}{url} // '', $base) == 0} @$hooks;

	unless ($on) {
		for my $hook (@ours) {
			if ($opts{dry_run}) {
				info("  #Yi{would remove} the GitHub webhook calling #C{%s}", $base);
				next;
			}
			my (undef, $err) = $gh->delete_hook($owner_repo, $hook->{id});
			$err ? _caution("#Y{could not remove} the GitHub webhook calling #C{%s}: %s", $base, $err)
			     : info("  #G{removed} the GitHub webhook calling #C{%s}", $base);
		}
		return;
	}

	my ($hook) = @ours;
	unless (defined $opts{token}) {
		if ($opts{dry_run}) {
			info("  #Yi{would %s} the GitHub webhook calling #C{%s}", $hook ? 'update' : 'create', $base);
		} else {
			_caution("#Y{unverified} the GitHub webhook, because the token could not be read.\n".
				"Configure a push hook %s", $by_hand);
		}
		return;
	}

	my $want = "$base?webhook_token=$opts{token}";
	if ($hook && ($hook->{config}{url} // '') eq $want) {
		info("  #Ki{already in place} the GitHub webhook calling #C{%s}", $base);
		return;
	}
	if ($opts{dry_run}) {
		info("  #Yi{would %s} the GitHub webhook calling #C{%s}", $hook ? 'update' : 'create', $base);
		return;
	}
	my ($answered, $err) = $gh->set_hook($owner_repo, url => $want,
		insecure => $top->_shape->config->get('pipeline.provider.insecure') ? 1 : 0,
		($hook ? (id => $hook->{id}) : ()));
	unless ($err) {
		info("  #G{%s} the GitHub webhook calling #C{%s}", $hook ? 'updated' : 'created', $base);
		return;
	}
	if ($answered == 422 && !$hook) {
		my $pushes = grep {grep {$_ eq 'push'} @{$_->{events} || []}} @$hooks;
		_caution("#Y{not created} the GitHub webhook: %s, with %d push hook%s already on the ".
			"repository.\nIn place of another, configure one %s\n".
			"or let the fallback poll find each push.", $err, $pushes, $pushes == 1 ? '' : 's', $by_hand);
		return;
	}
	_caution("#Y{unverified} the GitHub webhook: %s.\nConfigure a push hook %s", $err, $by_hand);
}

# }}}
# _secret_references - each ((...)) in a compiled pipeline, with where it is used {{{
sub _secret_references {
	my ($yaml) = @_;
	my $pipeline = eval {load_yaml($yaml // '')} or return ();
	my %used;
	my $walk; $walk = sub {
		my ($node, $where) = @_;
		if (ref($node) eq 'HASH') {
			$walk->($node->{$_}, $where) for sort keys %$node;
		} elsif (ref($node) eq 'ARRAY') {
			$walk->($_, $where) for @$node;
		} elsif (defined $node) {
			while ($node =~ /\(\(\s*([^()]+?)\s*\)\)/g) {
				push @{$used{$1}}, $where unless grep {$_ eq $where} @{$used{$1} || []};
			}
		}
	};
	for my $section (qw/resource_types resources jobs/) {
		(my $kind = $section) =~ s/s$//;
		$kind =~ s/_/ /g;
		$walk->($_, "$kind $_->{name}") for grep {ref($_) eq 'HASH'} @{$pipeline->{$section} || []};
	}
	return %used;
}

# }}}
# _compile_pipeline - compile from the repository configuration {{{
sub _compile_pipeline {
	my ($top, $platform) = @_;

	my $compiler = Genesis::CI::Compiler->new(top => $top);
	my $result   = $compiler->compile(provider => $platform);

	if (my $debug_dir = get_options->{'debug-dir'}) {
		_dump_debug_artifacts($debug_dir, $result, $platform);
	}

	return $result;
}

# }}}
# _manual_pipeline_notice - what the manual provider means, and the way off it {{{
#
# Names a command rather than a hand edit of the generated configuration,
# and only the providers that can compile a pipeline.
sub _manual_pipeline_notice {
	my @types = Genesis::CI::ProviderRegistry->compilable_providers();
	my $type  = @types == 1 ? $types[0] : '<type>';
	return boxed('Manual Pipeline', [
		"This pipeline uses the #C{manual} provider.  #C{pipeline-apply} has cut ".
		"the deployment branches and recorded the pipeline, and sets no hosted ".
		"pipeline: you propagate and deploy from your terminal.",
		'',
		'[[  >>#G{genesis propagate}',
		'[[  >>#G{genesis <env> deploy}',
		'',
		"To have Genesis set an automated pipeline instead, choose the provider ".
		"and apply again".(@types == 1 ? ':' : sprintf(", where #C{<type>} is one of %s:",
			join(', ', map {"#C{$_}"} @types))),
		'',
		"[[  >>#G{genesis config --set pipeline.provider.type $type}",
		'[[  >>#G{genesis pipeline-apply}',
		'',
		"An automated provider needs its own #C{pipeline.*} settings, its source ".
		"control, vault, locker and shuttle; see ".
		"#C{docs/ci/user/configuration-reference.md} in the Genesis repository.",
	]);
}

# }}}
# _refuse_branch_collisions - refuse where a branch name blocks a deployment branch {{{
#
# A branch named for the environment alone, from before deployments had
# branches of their own (D66), blocks <env>/<type>: git cannot hold both.
# It may carry several deployment types' commits, so retiring it leads.
sub _refuse_branch_collisions {
	my ($git, $remote, @branches) = @_;
	my @lines;
	for my $branch (@branches) {
		for my $hit ($git->branch_name_collisions($branch, remote => $remote)) {
			my $x     = $hit->{name};
			my $where = join(' and ', ($hit->{here} ? 'here' : ()),
				($hit->{remote} ? "on #C{$hit->{remote}}" : ()));
			my $on    = $hit->{remote} // 'origin';
			push @lines, sprintf(
				"#C{%s} cannot be created: the branch #C{%s} (%s) is in the way, since git ".
				"cannot hold both.\n\n".
				"#C{%s} is probably a per-environment branch from before each deployment ".
				"had its own, and it may carry several deployment types' commits, which ".
				"#C{%s} must not inherit.  Delete it once nothing uses it, and the apply ".
				"cuts #C{%s} afresh for propagate to fill:\n\n".
				"[[    >>#C{git branch -D %s}\n[[    >>#C{git push %s :%s}\n\n".
				"Or, where it only ever carried this deployment's commits, rename it:\n\n".
				"[[    >>#C{git branch -m %s %s}\n[[    >>#C{git push %s :%s}\n".
				"[[    >>#C{git push -u %s %s}",
				$branch, $x, $where, $x, $branch, $branch,
				$x, $on, $x,
				$x, $branch, $on, $x, $on, $branch);
		}
	}
	bail({exitcode => CONFIG}, "%s\n\nNothing was written.", join("\n\n", @lines)) if @lines;
	return;
}

# }}}
# _apply_init_branches - create every missing deployment branch {{{
#
# This command is the only creator of a deployment branch, and the branch has
# one shape, which is an orphan whose root commit adds a single init file and
# carries [ci skip], so the pipeline's git resource registers the head as a
# version and skips the commit.  The first commit it does not skip is the seed
# the propagate run delivers later.
#
# Both sides are asked whether the branch is there, because they answer
# differently and each answer means something.  A branch the remote carries
# is left exactly as it stands, whatever the clone holds.  A branch the clone
# holds and the remote lacks is published rather than refused, since the
# creation would refuse to recreate it and the operator would be left with a
# branch that never reaches anybody else.
#
# Every question and every write names the remote source_control_remote
# finds by the repository it points at, or the clone's own pin, because that
# is where the repository's branches live.  Reading whichever remote git happens
# to list first would ask the wrong repository on a clone that has two, and
# git lists them alphabetically rather than in the order the operator added
# them.
#
# The publish goes through push_append_only, so a tip that would rewrite what
# the remote already carries is refused by name instead of being force-pushed
# or swallowed.
#
# The preview is the same stage asking the same two questions and making
# neither write, so a dry run reports the branches it would cut and the ones
# it would publish and leaves the clone and the remote as it found them.
sub _apply_init_branches {
	my ($top, $git, %opts) = @_;

	# A dry run without a remote (D118) reads the clone alone: nothing stands
	# on a remote it has not got.
	my $remote = !($opts{dry_run} && defined $top->source_control_problem);

	# The command names itself and what it has not written yet, because the
	# refresh defaults its wording to propagate and would otherwise tell the
	# operator to re-run a command they never ran.
	$top->fetch_pipeline_envs($git,
		command => 'pipeline-apply',
		outcome => 'No branch was created and no pipeline was set.') if $remote;

	# Asked of every branch before any is written, so a run that would stop
	# part way never starts, and the dry run reports what the run would hit.
	my @branches = map {$top->branch_for($_)} @{$top->pipeline_topology->{order}};
	_refuse_branch_collisions($git, $remote, @branches);

	# A heading of their own, so the branches do not read as the tail of
	# whatever the apply listed before them.
	my $repository = $remote ? eval {$top->source_control_repository} : undef;
	info("\n#G{Deployment branches}, one for each environment, %s",
		defined $repository ? "on #C{$repository}" : 'in this clone alone'
	) if @branches;

	my %report = (created => [], published => [], standing => []);
	for my $name (@{$top->pipeline_topology->{order}}) {
		my $branch = $top->branch_for($name);

		if ($remote && $git->remote_branch_exists($branch)) {
			info("  #Ki{already present} #C{%s}", $branch);
			push @{$report{standing}}, $branch;
			next;
		}

		# A dry run branches at the write and nowhere else, so the preview
		# reads the clone and the remote exactly as the writing run does and
		# reports the same three answers under the same three headings.  A
		# preview that called every missing branch a creation would tell the
		# operator that a branch they already hold is about to be cut.
		if ($git->branch_exists($branch)) {
			if ($opts{dry_run}) {
				info("  #Y{would publish} #C{%s}", $branch);
			} else {
				$git->push_append_only($branch);
				info("  #G{published} #C{%s}", $branch);
			}
			push @{$report{published}}, $branch;
			next;
		}

		# A branch that requires pull requests starts with the code owners
		# control holds, so its first delivery is theirs to approve; this
		# push is the last one made to it directly (D217).
		my %owners = $top->pipeline_topology->{nodes}{$name}{require_pr}
			? $top->codeowners_at($git, $git->sha($top->control_branch)) : ();
		my $with = %owners ? sprintf(', starting with #C{%s}', (keys %owners)[0]) : '';

		if ($opts{dry_run}) {
			info("  #Y{would create} #C{%s}%s", $branch, $with);
		} else {
			$git->create_orphan_branch($branch,
				files   => {init => INIT_FILE_BODY, %owners},
				message => Genesis::CI::Marker::seed_subject($branch),
			);
			$git->push_append_only($branch);
			info("  #G{created} #C{%s}%s", $branch, $with);
		}
		push @{$report{created}}, $branch;
	}

	return \%report;
}

# }}}
# _protection_rules_for - derive one branch's protection from decided state {{{
#
# The protection is derived from state the repository has already decided and
# one key, so nothing here is configured twice.  Control and every deployment
# branch block force pushes and require linear history, which is what makes
# the append-only rule enforceable rather than a convention Genesis observes
# on its own side.  A deployment branch requires a pull request where its
# require_pr is true, and control where control_requires_pr is true, whose
# default is false.  Rebase is the only merge method into a deployment branch,
# so the merger never gets the chance to rewrite the aggregate commit's
# message and lose its marker, while control keeps squash or rebase because
# user pull requests carry no markers.  Nothing here dismisses a stale
# approval, because review safety lives in the mechanism and an approval has
# to survive the rebuild a later run pushes.
#
# allowed_merge_methods is a parameter of GitHub's pull_request rule, and that
# rule type requires a pull request before merging, so asking for rebase-only
# on a branch that takes direct pushes would stop them.  The protection serves
# "a PR-only site and a lab that pushes directly" both, so the rule is gated
# on require_pr the way control's is gated on control_requires_pr.  Nothing is
# lost where it is off.  non_fast_forward and required_linear_history already
# keep history unrewritten and every commit fast-forward on every branch, and
# the marker rebase-only protects can only be lost by squashing a pull
# request, which a branch in no PR mode does not have.  The recovery covers a
# pull request opened into such a branch by hand, taking the marker from the
# pull request's body.
sub _protection_rules_for {
	my ($top, $branch, %opts) = @_;

	my @rules = (
		{type => 'non_fast_forward'},
		{type => 'required_linear_history'},
	);

	# GitHub refuses a pull_request rule missing any of these.  An approval
	# survives the rebuild a later run pushes (D52), and the rest are
	# GitHub's own defaults, which Genesis takes no view on.
	my %pr = (
		required_approving_review_count   => 1,
		dismiss_stale_reviews_on_push     => JSON::PP::false,
		require_code_owner_review         => $opts{code_owners} ? JSON::PP::true : JSON::PP::false,
		require_last_push_approval        => JSON::PP::false,
		required_review_thread_resolution => JSON::PP::false,
	);

	if ($opts{control}) {
		push @rules, {
			type       => 'pull_request',
			parameters => {%pr, allowed_merge_methods => ['squash', 'rebase']},
		} if $top->control_requires_pr;
		return \@rules;
	}

	push @rules, {
		type       => 'pull_request',
		parameters => {%pr, allowed_merge_methods => ['rebase']},
	} if $opts{require_pr};

	return \@rules;
}

# }}}
# _apply_branch_protection - ask the repository for the protection {{{
#
# One ruleset per branch, named for the branch, so a re-run replaces rather
# than accumulates and an operator reading the repository's settings can
# tell which rules Genesis owns.  A branch the token cannot protect is
# reported by name with the settings it needed, and the run carries on.
#
# The environment is never read here, because the caller has already derived
# every rule, so this sub takes the client, the pair, the branches it is to
# send, and whether it is to send them at all.  Under a preview it names each
# branch and the settings that branch would be given, and asks the repository
# for nothing.
sub _apply_branch_protection {
	my ($gh, $owner_repo, %opts) = @_;

	my (%missing, @refused);
	for my $spec (@{$opts{branches} || []}) {
		my %ruleset = (
			name     => sprintf('genesis-%s', $spec->{branch}),
			target   => 'branch',
			patterns => [$spec->{branch}],
			rules    => $spec->{rules},
		);

		# A dry run reads what stands and sends nothing, so nothing can be
		# reported missing and the preview leaves the missing set empty.
		if ($opts{dry_run}) {
			my $change = $gh->ruleset_change($owner_repo, %ruleset);
			if ($change->{outcome} eq 'created') {
				info("  #Y{would protect} #C{%s} with %s",
					$spec->{branch},
					join(', ', map {$_->{type}} @{$spec->{rules} || []}));
			} else {
				_report_protection($spec->{branch}, $change, 1);
			}
			next;
		}

		my ($ok, $reason, $change) = $gh->set_ruleset($owner_repo, %ruleset);
		if ($ok) {
			_report_protection($spec->{branch}, $change, 0);
			next;
		}

		$missing{$spec->{branch}} = [map {$_->{type}} @{$spec->{rules}}];
		push @refused, [$spec->{branch}, $reason];
	}

	# After the branches that were protected, and what to do with the lists
	# said once, under the last of them (D186).
	for my $i (0..$#refused) {
		my ($branch, $reason) = @{$refused[$i]};
		_caution(
			"Could not protect #C{%s}: %s\nIt needs: %s%s",
			$branch, $reason, join(', ', @{$missing{$branch}}),
			$i < $#refused ? '' : sprintf(
				"\n\nHand %s to whoever holds admin on the repository.  ".
				"Everything else was applied.",
				@refused > 1 ? 'those lists' : 'that list')
		);
	}

	return \%missing;
}

# }}}
# _report_protection - say what the protection found and did for one branch {{{
sub _report_protection {
	my ($branch, $change, $dry_run) = @_;

	if ($change->{outcome} eq 'unchanged') {
		info("  #Ki{already protected} #C{%s}", $branch);
	} elsif ($change->{outcome} eq 'created') {
		info("  #G{protected} #C{%s}", $branch);
	} else {
		my @what = (
			(map {"adding $_"}   @{$change->{added}   || []}),
			(map {"removing $_"} @{$change->{removed} || []}),
			(map {"changing $_"} @{$change->{changed} || []}),
		);
		info("  %s #C{%s}%s",
			$dry_run ? '#Y{would update protection on}' : '#G{updated protection on}',
			$branch, @what ? ', '.join(', ', @what) : '');
	}
}

# }}}
# _apply_records - write what the apply learned to exodus {{{
#
# The writes are split across two owners, because the deploy rewrites its own
# exodus record on every run and would clobber anything the apply left beside
# it.  The pipeline's own facts go to Genesis::Top's path, and each
# environment's compiled facts go beside that environment's own record.
#
# Neither this helper nor the command spells either address.  Each owner
# composes its own, so the two writers can never drift apart on where the
# facts live.
#
# The per-environment loop belongs above the return, so the sub keeps the
# shape of a stage with more than one write in it rather than the shape of
# a single call.
sub _apply_records {
	my ($top, %opts) = @_;

	# The record is written to the vault, and --skip-vault says the operator
	# has none to write to, so the stage stands aside rather than refusing a
	# run the flag asked for or dying on a handle that was never built.  The
	# warning names the record in words rather than by its vault address,
	# because composing that address reads the repository's exodus mount and
	# refuses where there is no environment to read it from, which would turn
	# the stage that stands aside into the stage that stopped the run.
	if ($opts{skip_vault}) {
		_caution(
			"Not writing the applied record, because #C{--skip-vault} was ".
			"given and that record lives in the vault.  Until an apply ".
			"writes it, nothing can tell this pipeline from one nobody has ".
			"applied."
		);
		return 1;
	}

	# apply refuses a clone without the control branch before it reaches
	# here, so a value that is not a sha means something between that
	# refusal and this call went wrong.  The record is what every reader
	# compares against, so it takes a sha or nothing at all.
	bug(
		"_apply_records was given #C{%s} as the control commit, which is not ".
		"a commit sha.  Git answers an unresolvable ref with its own error ".
		"text rather than failing, and a record holding that text would ".
		"match no commit any reader of it knows.",
		defined $opts{control_commit}
			? join(' ', split(/\s+/, $opts{control_commit}))
			: '(undefined)'
	) unless ($opts{control_commit} // '') =~ m/^[0-9a-f]{40}$/;

	# A record that cannot be read raises here, before anything is written:
	# answering it as absent would write over a record nobody had seen.
	my $had = $top->applied_record || {};
	my @moved = (
		(($had->{control_commit} // '') ne $opts{control_commit}
			? sprintf('moving control from #C{%s} to #C{%s}',
				substr($had->{control_commit} // '', 0, 8), substr($opts{control_commit}, 0, 8))
			: ()),
		(($had->{provider} // '') ne ($opts{provider} // '')
			? sprintf('moving the provider from #C{%s} to #C{%s}',
				$had->{provider} // '', $opts{provider} // '')
			: ()),
	);
	if (!%$had) {
		if ($opts{dry_run}) {
			info("  #Y{would record} the applied pipeline");
		} else {
			$top->applied_record(
				control_commit => $opts{control_commit},
				provider       => $opts{provider},
			);
			info("  #G{recorded} the applied pipeline at #C{%s}",
				$top->applied_record_path);
		}
	} elsif (!@moved) {
		info("  #Ki{already recorded} the applied pipeline at #C{%s}",
			$top->applied_record_path);
	} elsif ($opts{dry_run}) {
		info("  #Y{would update} the applied pipeline, %s", join(', ', @moved));
	} else {
		$top->applied_record(
			control_commit => $opts{control_commit},
			provider       => $opts{provider},
		);
		info("  #G{updated} the applied pipeline at #C{%s}, %s",
			$top->applied_record_path, join(', ', @moved));
	}

	# One pass over the topology computes each environment's set and writes
	# it, in the order the walk itself reads, so the report reads top down.
	# Each record goes beside that environment's own exodus record, and the
	# absence of that subpath is the membership test the walk uses in place of
	# a roster, so an environment this loop never reaches carries none and
	# reads as one the applied record does not know.
	for my $name (@{$top->pipeline_topology->{order}}) {
		my $env = eval {$top->load_env($name)};
		my ($deps, $complete) = ([], 0);

		if ($env) {
			($deps, $complete) = $env->dependency_set;
		} else {
			# An environment that will not load is the same case as one that
			# will not render, and both are answered with a warning and an
			# incomplete mark rather than a refusal.  A failure here costs the
			# manifest and nothing else, so the declared half is still read,
			# and only the discovered half goes missing.
			#
			# Both the declared read and the record write go through a bare
			# environment, which resolves the whole of genesis.pipeline and
			# the record's own address on the merged hierarchy with no kit.
			# The record is written even so, because an environment
			# carrying none at all reads as one the apply never reached.
			# The bare read is not guarded: the configuration load has
			# already merged and validated every environment's files, so a
			# failure here is no environment's and is left to stop the run.
			my $load_err = $@;
			$env  = Genesis::Env->bare($name, $top);
			$deps = [$env->_declared_dependencies];

			_caution(
				"Could not load #C{%s}, so only its declared dependencies ".
				"are wired: %s\n".
				"Re-run #C{genesis pipeline-apply} once it loads.",
				$name, one_line($load_err)
			);
		}

		# The set was computed above whichever way this run is going, so a
		# dry run reports what it counted and only the write is withheld.
		my $discovery = $complete ? 'complete' : 'incomplete';
		my $counted   = sprintf("#C{%s} with %d dependenc%s%s",
			$name, scalar(@$deps), (@$deps == 1 ? 'y' : 'ies'),
			($complete ? '' : ' #Y{(discovery incomplete)}'));
		# Compared before it is written, so a record that cannot be read
		# stops the stage here, saying what this run has already written.
		my $was = eval {$env->pipeline_record};
		if (my $err = $@) {
			# A signal passes through as it came.
			die $err if $err =~ /^(?:Interrupted by user|Terminated|Hung up|Quit)\b/;
			$err = $err =~ s/\e\[[0-9;]*m//gr =~ s/^\s*\[FATAL\]\s*//mgr =~ s/\s+$//r;
			bail(
				"%s\n\n".
				"This happened while reading the pipeline record of #C{%s}, to compare it ".
				"with what was compiled.  %s  The record of #C{%s} was not written, nor ".
				"that of any environment after it.  Run #C{genesis pipeline-apply} ".
				"again once the read works; it writes only what differs.",
				$err, $name,
				$opts{dry_run} ? "A dry run writes nothing."
					: "The applied pipeline record was written before this, as were ".
					  "the records of the environments listed above.",
				$name
			);
		}
		my @was = $was ? (
			(join(',', @{$was->{dependencies} || []}) ne join(',', @$deps)
				? sprintf('was %d: %s', scalar(@{$was->{dependencies} || []}),
					join(', ', @{$was->{dependencies} || []}) || 'none')
				: ()),
			($was->{discovery} ne $discovery
				? "discovery was $was->{discovery}" : ()),
		) : ();

		if ($was && !@was) {
			info("  #Ki{already recorded} %s", $counted);
			next;
		}
		if ($opts{dry_run}) {
			info("  #Y{%s} %s%s", $was ? 'would update' : 'would record',
				$counted, @was ? ' ('.join('; ', @was).')' : '');
			next;
		}

		$env->pipeline_record(dependencies => $deps, discovery => $discovery);
		info("  #G{%s} %s%s", $was ? 'updated' : 'recorded',
			$counted, @was ? ' ('.join('; ', @was).')' : '');
	}

	return 1;
}

# }}}
# _refuse_disabled_pipeline - refuse to apply a pipeline nobody declared {{{
#
# The key is read straight off .genesis/config, the way
# Genesis::Top::pipeline_enabled reads it, and a Genesis::Top is not built
# to read it.  That is what puts the refusal ahead of the vault.  Building
# a Top connects one, and a repository with no pipeline has no reason to
# hold a vault it would then be asked for.
#
# pipeline.enabled is the only key read, so a false key and an absent
# block answer alike.  Enabling is a configuration change the operator
# commits to control, and a command that edits configuration on the
# operator's behalf is the wrong shape, so this refuses rather than
# writing the key itself.
sub _refuse_disabled_pipeline {
	# Asked for off for the run (D207), the file's own value is not the reason.
	bail(
		{exitcode => CONFIG},
		"Refusing to apply.  This run was asked to go without a pipeline, by ".
		"#C{--disable-pipeline} or #C{GENESIS_DISABLE_PIPELINE}, and ".
		"#C{pipeline-apply} applies a configured pipeline.\n\n".
		"Run #C{genesis pipeline-apply} without it.  Nothing was written."
	) if Genesis::Top->pipeline_disabled_by_request;

	return 1 if Genesis::Config->new('.genesis/config')->get('pipeline.enabled');

	bail(
		{exitcode => CONFIG},
		"Refusing to apply.  #C{pipeline.enabled} is false or absent in ".
		"#C{.genesis/config}, and #C{pipeline-apply} applies a configured ".
		"pipeline and never enables one.\n\n".
		"Set #C{pipeline.enabled: true} on control, commit it, then run ".
		"#C{genesis pipeline-apply} again.  Nothing was written."
	);
}

# }}}
# _root_environments - the deployment root's environments, in DAG order {{{
#
# Both hold commands have a form with no environment argument, over the
# deployment root and not the repository, because two roots can share an
# environment name and holding the wrong `prod` would be worse than holding
# nothing.  The topology is the same enumeration the walk reads, so the run
# and the two commands never disagree about what the root holds.
#
# pipeline_topology answers every field empty where no environment file
# declares one, so an empty order is the one state worth a sentence, since a
# command that silently held nothing would read as success.  A disabled
# pipeline empties it too, but both callers refuse that first in its own words
# (D64, noted 2026-10-13), so the sentence names the one cause left.
sub _root_environments {
	my ($top) = @_;

	my @envs = @{$top->pipeline_topology->{order} || []};
	bail(
		{exitcode => CONFIG},
		"No environments with pipeline metadata were found in this ".
		"deployment root: no environment file here declares a ".
		"#C{genesis.pipeline} block."
	) unless @envs;
	return @envs;
}

# }}}
# _get_top - create Genesis::Top, optionally skipping vault {{{
sub _get_top {
	my ($opts, %defaults) = @_;

	my $skip = $opts->{'skip-vault'} || $defaults{skip_vault};
	if ($skip) {
		return Genesis::Top->new('.', no_vault => 1);
	}

	my $top = Genesis::Top->new('.', vault => $opts->{vault});
	bail(
		"No vault specified or configured.\n".
		"Use --skip-vault to compile without vault access."
	) unless $top->vault;
	return $top;
}

# }}}
# _dump_debug_artifacts - write compiler intermediates to a directory {{{
sub _dump_debug_artifacts {
	my ($debug_dir, $result, $platform) = @_;

	mkdir_or_fail($debug_dir);

	my $json = JSON::PP->new->pretty->canonical;

	if ($result->{parsed}) {
		mkfile_or_fail("$debug_dir/01-parsed.json",
			$json->encode($result->{parsed}));
		info("Debug: wrote #C{%s/01-parsed.json}", $debug_dir);
	}

	if (my $ast = $result->{ast}) {
		my %source;
		for my $key (qw(branches integrations targets workflows configuration
		                provider_config triggers resources)) {
			my $accessor = $ast->can($key);
			$source{$key} = $accessor->($ast) if $accessor;
		}
		$source{metadata} = $ast->metadata;
		$source{scripts}  = $ast->scripts;

		mkfile_or_fail("$debug_dir/02-ast-source.json",
			$json->encode(\%source));
		info("Debug: wrote #C{%s/02-ast-source.json}", $debug_dir);

		if ($ast->pipeline && %{$ast->pipeline}) {
			my %pipeline    = %{$ast->pipeline};
			my $mermaid     = delete $pipeline{mermaid};
			my $pipeline_md = delete $pipeline{pipeline_md};
			my $description = delete $pipeline{description};

			mkfile_or_fail("$debug_dir/03-pipeline.json",
				$json->encode(\%pipeline));
			info("Debug: wrote #C{%s/03-pipeline.json}", $debug_dir);

			if ($pipeline_md) {
				mkfile_or_fail("$debug_dir/04-pipeline.md", $pipeline_md);
				info("Debug: wrote #C{%s/04-pipeline.md}", $debug_dir);
			}

			if ($description) {
				mkfile_or_fail("$debug_dir/05-description.txt", $description);
				info("Debug: wrote #C{%s/05-description.txt}", $debug_dir);
			}
		}
	}

	if ($result->{output}) {
		if (ref($result->{output}) eq 'HASH') {
			for my $file (sort keys %{$result->{output}}) {
				mkfile_or_fail("$debug_dir/06-output-$file",
					$result->{output}{$file});
				info("Debug: wrote #C{%s/06-output-%s}", $debug_dir, $file);
			}
		} else {
			mkfile_or_fail("$debug_dir/06-output.yml", $result->{output});
			info("Debug: wrote #C{%s/06-output.yml}", $debug_dir);
		}
	}

	info("Debug artifacts written to #C{%s/}", $debug_dir);
}

# }}}
# _preview_shape - read the shape a preview shows, under its banner {{{
sub _preview_shape {
	my ($top) = @_;
	my $ref = get_options->{from};
	my $where;
	if (defined $ref) {
		$top->read_shape_from($ref);
		my $short = substr($top->shape_commit, 0, 7);
		info("Reading the pipeline's shape from #C{%s} at #C{%s}, not from control.",
			$ref, $short);
		return if $top->pipeline_enabled;
		$where = "at #C{$ref} (#C{$short})";
	} else {
		$top->read_shape_from_worktree;
		_refuse_no_pipeline($top) unless $top->config->is_set('pipeline');
		_worktree_banner($top);
		return if $top->pipeline_enabled;
		$where = 'in the working tree';
	}

	output("The pipeline is disabled %s: #C{pipeline.enabled} is not true in ".
		"its #C{.genesis/config}.", $where);
	exit 0;
}

# }}}
# _concourse_compile - the compile a command that works a live Concourse pipeline makes {{{
sub _concourse_compile {
	my ($top, $command) = @_;
	_refuse_unless_concourse($top, $command);
	$top->pipeline_topology; # the prior_env graph is refused here, by name
	return _compile_pipeline($top, 'concourse');
}

# }}}
# _refuse_unless_concourse - refuse a command that works a live Concourse pipeline where there is none {{{
sub _refuse_unless_concourse {
	my ($top, $command) = @_;
	bail({exitcode => CONFIG},
		"Refusing to run #C{genesis %s}: the pipeline is not enabled, so there is no ".
		"live pipeline to work.  Set #C{pipeline.enabled true}, then run ".
		"#C{genesis pipeline-apply}.", $command)
		unless $top->pipeline_enabled;
	my $type = $top->pipeline_provider_type // 'manual';
	bail({exitcode => CONFIG},
		"Refusing to run #C{genesis %s}: it works a Concourse pipeline, and this ".
		"pipeline's provider is %s.", $command, $type)
		unless $type eq 'concourse';
	return 1;
}

# }}}
# _refuse_no_pipeline - a preview of a repository that configures no pipeline {{{
sub _refuse_no_pipeline {
	my ($top) = @_;
	my $v2 = ($top->config->get('version') // '') eq '2';
	bail({exitcode => CONFIG},
		"No pipeline is configured: #C{.genesis/config} has no #C{pipeline} section, ".
		"so there is nothing to preview.%s",
		$v2
			? "  This repository's configuration is version 2, which takes no ".
			  "pipeline; move it to version 3 with #C{genesis config --set version 3}, ".
			  "then configure the pipeline with #C{genesis config --set pipeline.<key> <value>}."
			: "  Configure one with #C{genesis config --set pipeline.<key> <value>}, ".
			  "starting with #C{pipeline.enabled true}.");
}

# }}}
# _worktree_banner - name each gap between the previewed tree and control on T {{{
sub _worktree_banner {
	my ($top) = @_;
	my $gaps    = $top->worktree_gaps;
	my $control = $top->control_branch;
	my $the     = sub {$_[0] == 1 ? 'the commit' : "the $_[0] commits"};

	my @lines;
	push @lines, sprintf("#Y{This preview assumes the uncommitted changes to }#C{%s}#Y{ are committed.}",
		join(', ', @{$gaps->{uncommitted}})) if @{$gaps->{uncommitted}};
	push @lines, sprintf("#Y{This preview assumes }#C{%s}#Y{ is merged into }#C{%s}#Y{.}",
		$gaps->{branch}, $control) if $gaps->{branch};
	push @lines, sprintf("#Y{This preview assumes %s on }#C{%s}#Y{ %s pushed.}",
		$the->($gaps->{ahead}), $control, $gaps->{ahead} == 1 ? 'is' : 'are') if $gaps->{ahead};
	push @lines, sprintf("#Y{This preview does not include %s on }#C{%s}#Y{ that this tree lacks.}",
		$the->($gaps->{behind}), $gaps->{tracking}{ref}) if $gaps->{behind};
	if (my @failed = $top->control_config_problems) {
		push @lines, sprintf("#Y{Control at }#C{%s}#Y{ fails the configuration checks, so this ".
			"preview does not read it:}%s", substr($gaps->{tracking}{commit} // '', 0, 7),
			join('', map {"\n[[".bullet('', inline => 1, indent => 2).">>$_"} @failed));
	}
	return unless @lines;

	my $t = $gaps->{tracking};
	_caution(join("\n",
		sprintf("#Y{This preview reads the working tree of }#C{%s}#Y{, not control on the remote.}%s",
			($top->git->prefixed(''))[0] || './',
			$t ? sprintf("  #C{%s} at #C{%s}, as last fetched, is what a real apply reads.",
				$t->{ref}, substr($t->{commit}, 0, 7)) : ''),
		'', @lines, '',
		"A real apply reads only what is committed and in step with the remote, so ".
		"what follows is what it would set once that is true."));
}

# }}}
# _topology_to_mermaid_md - mermaid flowchart from nodes+edges {{{
sub _topology_to_mermaid_md {
	my ($top, $nodes, $edges) = @_;

	my $name  = $top->config->get('pipeline.name') || $top->type;
	my @lines = (
		"---",
		"config:",
		"  flowchart:",
		"    useMaxWidth: false",
		"---",
		"flowchart TD",
	);

	# Declare nodes with explicit labels so names aren't truncated
	my %declared;
	for my $n (sort keys %$nodes) {
		my $label = $nodes->{$n}{alias} || $n;
		(my $id = $n) =~ s/[^a-zA-Z0-9_]/_/g;
		push @lines, "  ${id}[\"$label\"]";
		$declared{$n} = $id;
	}

	for my $edge (@$edges) {
		push @lines, "  $declared{$edge->{from}} --> $declared{$edge->{to}}";
	}

	my $mermaid = join("\n", @lines) . "\n";
	return "# Pipeline: $name\n\n\`\`\`mermaid\n${mermaid}\`\`\`\n";
}

# }}}
# _describe_source_control - print each source-control value and its tier {{{
#
# pipeline-describe opens with the resolved source-control values, so an
# override that has drifted away from what git says is visible rather than
# silent.  Genesis::Top resolves them and says which tier each came from; this
# only lays them out.
sub _describe_source_control {
	my ($top) = @_;

	my $rows = $top->source_control_resolved;

	# Both columns are sized from the rows the way the status table sizes
	# its own, and the tier comes before the value rather than after it.  A
	# remote url is routinely longer than what is left of an eighty-column
	# line, and output wraps on whitespace, so a value printed last takes
	# the next line by itself when it is too long.  Printed after the value
	# the tier is what moves instead, and it lands on a line with no key
	# beside it, which is the one thing this report exists to show.
	my ($key_width, $tier_width) = (0, 0);
	for my $row (@$rows) {
		my ($k, $t) = (length($row->{key}), length($row->{source}));
		$key_width  = $k if $k > $key_width;
		$tier_width = $t if $t > $tier_width;
	}
	my $format = sprintf('  %%-%ds #Yi{%%-%ds} %%s', $key_width, $tier_width);

	output "\n#G{Source control}";
	output $format, $_->{key}, $_->{source}, $_->{value} for @$rows;
	output "";

	return 1;
}

# }}}
# _describe_topology - human-readable env-file topology description {{{
sub _describe_topology {
	my ($top, $nodes, $edges) = @_;

	my $name = $top->pipeline_name || $top->type;
	my $provider_type = $top->pipeline_provider_type // 'manual';
	output "\n#G{Pipeline}: #C{%s}", $name;
	output "  #Yi{Provider}: %s", $provider_type;
	if ($provider_type eq 'concourse') {
		# Reported, never refused: a describe says what is missing (D86).
		my $found = $top->pipeline_provider->target_found;
		output "  #Yi{Target}: %s", defined $found->{target}
			? "#C{$found->{target}} ($found->{how})"
			: '(none): ' . (split /\n/, $found->{refusal} // '')[0];
	}
	output "";

	unless (%$nodes) {
		output "#Yi{No environments with pipeline metadata found.}";
		output "";
		return;
	}

	# Build adjacency: parent → [children]
	my %children;
	my %has_parent;
	for my $edge (@$edges) {
		push @{ $children{$edge->{from}} }, $edge->{to};
		$has_parent{$edge->{to}} = 1;
	}

	# Roots are nodes with no incoming edge
	my @roots = sort grep { !$has_parent{$_} } keys %$nodes;

	output "#G{Environment progression}:";
	output "";

	my $print_tree;
	$print_tree = sub {
		my ($env, $indent) = @_;
		my $node = $nodes->{$env};
		my @flags;
		# Under an automated provider an environment waits for a person unless
		# its file says manual: false (contract c1, D176).  Under the manual
		# provider nothing deploys on its own and the key is refused, so
		# there is nothing to say of it.
		push @flags, $node->{manual} ? '#Y{manual}' : '#G{automatic}'
			if $provider_type ne 'manual';
		push @flags, '#M{require_pr}' if $node->{require_pr};
		my $flag_str = @flags ? '  (' . join(', ', @flags) . ')' : '';
		output "%s#C{%s}%s", $indent, $env, $flag_str;
		for my $child (sort @{$children{$env} || []}) {
			$print_tree->($child, "$indent  ");
		}
	};

	for my $root (@roots) {
		$print_tree->($root, '  ');
	}
	output "";
}

# }}}
# _concourse_target - the fly target a command talks to {{{
sub _concourse_target {
	my ($provider, $opts) = @_;
	return $opts->{target} // $provider->resolve_target;
}

# }}}
# _job_status_label - what a job is doing now, from a fly jobs JSON entry {{{
sub _job_status_label {
	my ($job) = @_;
	return 'paused' if $job->{paused};
	return _job_in_flight($job) // ($job->{finished_build} || {})->{status} || 'never run';
}

# }}}
# _job_in_flight - whether a job's build in flight is running or queued {{{
sub _job_in_flight {
	my ($job) = @_;
	my $status = ($job->{next_build} || {})->{status} // return undef;
	# "queued" for the build Concourse calls pending.
	return $status eq 'started' ? 'running' : 'queued';
}

# }}}
# _job_status_note - what a job's status leaves unsaid of its builds {{{
sub _job_status_note {
	my ($job) = @_;
	my $flight = _job_in_flight($job);
	my $last   = ($job->{finished_build} || {})->{status};

	return $job->{paused} && $last ? "last build $last" : '' unless $flight;
	return $last ? "last build $last" : 'first build' unless $job->{paused};
	return $last ? "build $flight, last build $last" : "first build $flight";
}

# }}}
# }}}

1;

=head1 NAME

Genesis::Commands::Pipelines - Pipeline management command suite

=head1 DESCRIPTION

Implements the C<genesis pipeline-*> command family and the legacy
C<repipe>, C<graph>, C<describe>, C<embed>, and C<ci-*> commands.

=head1 COMMANDS

=over 4

=item B<pipeline-apply> [--dry-run] [--paused]

Give the pipeline its shape.  It creates each missing deployment branch
and publishes it, asks the repository to protect control and every
deployment branch, records what it applied and what each environment
depends on, and then sets the pipeline on the provider the repository
chose.  Under the C<manual> provider it does all of that except set a
pipeline.  The provider is the C<type> the repository declares under
C<pipeline.provider> in C<.genesis/config>, and no flag overrides it.
C<--dry-run> reports every one of those steps and writes nothing to the
repository, the remote, or the vault, and C<--output-dir> writes the
compiled artifacts to a directory whether or not it is a dry run.  Under
the C<manual> provider the run exits before the compile, so neither
C<--output-dir> nor C<--debug-dir> has anything to write and each leaves
its directory empty.

=item B<pipeline-graph>

Compile pipeline and print a Mermaid flowchart, or write it to the file
C<--output> names.
Where the repository configures a pipeline, the flowchart is drawn from
the environment files and no provider is compiled for at all.

=item B<pipeline-describe>

Print a human-readable ordered progression.  Where the repository
configures a pipeline, the report opens with the resolved source-control
values and the tier each of them came from, so an override that has
drifted away from what git says can be seen.  Where it configures none,
the legacy configuration is compiled first and the progression is read
off the compiled result, so the command prints in either case.

=item B<pipeline-diff> [--from REF] [--target TARGET]

Compare the pipeline compiled from the working tree, or REF, against the live
pipeline via C<fly get-pipeline>, as data through C<spruce diff>.

=item B<pipeline-status> [<env>] [--target TARGET]

Query C<fly jobs> for per-environment job status.

=item B<pipeline-pause> [<env>] [--target TARGET]

Pause a specific environment's job, or the entire pipeline.

=item B<pipeline-resume> [<env>] [--target TARGET]

Resume a specific environment's job, or the entire pipeline.

=item B<repipe> (deprecated)

Alias for C<pipeline-apply>.

=item B<graph> (deprecated)

Legacy graphviz output.  Use C<pipeline-graph> for the Mermaid flowchart
the compiler writes.

=item B<describe> (deprecated)

Alias for C<pipeline-describe>.

=back

=head1 SEE ALSO

Genesis::CI::Compiler, Genesis::CI::Legacy

=cut

# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
