package Genesis::CI::Preflight;
# The propagate run's first stage, which settles what the run is allowed to
# find before it writes anything.  Everything here reads the refresh and the
# divergence query and refuses; the only writes it makes are the reset and
# the fast-forward.
use strict;
use warnings;

use Genesis;
use Genesis::CI::Marker;

# The three codes this stage's refusals are given to spend.  They are
# imported rather than named in full, because Genesis::Exit exports nothing
# by default and a fully qualified constant in a package nobody has loaded is
# a bareword that dies where it stands.
use Genesis::Exit qw/ABORTED CONFIG DATAERR NOPERM TEMPFAIL UNAVAILABLE/;

# The gate below asks the operator a question, and the two modules that own
# asking are imported by the names it calls rather than in full, so the
# terminal read can be localised by a row that has no terminal to offer.
use Genesis::Term qw/in_controlling_terminal/;
use Genesis::UI qw/prompt_for_boolean prompt_for_line/;

# problem - one thing a check found, with the code its refusal carries {{{
#
# A check that answers rather than refuses hands back problems, and the run
# refuses once with every one of them (D115).  The text is the paragraph the
# check's own refusal said, so a run with one problem reads as it did before.
sub problem {
	my ($code, $text) = @_;
	return {code => $code, text => $text};
}

# }}}
# exit_code_for - the code a refusal naming these problems exits with {{{
#
# A person must fix or configure before a retry helps, and that outranks a
# fault the next run clears (D106); a permission is a person's decision too,
# ranked just below the configuration it cannot carry (D106, noted 2026-10-07).
my @RANK = (CONFIG, NOPERM, DATAERR, UNAVAILABLE, TEMPFAIL);
sub exit_code_for {
	my (@problems) = @_;
	return worst_code(map {$_->{code}} @problems)
		// ($problems[0] ? $problems[0]{code} : undef);
}

# }}}
# worst_code - the highest ranked of these exit codes, or undef where the rank holds none of them {{{
sub worst_code {
	my %found = map {($_ => 1)} grep {defined} @_;
	for my $code (@RANK) {
		return $code if $found{$code};
	}
	return undef;
}

# }}}
# refuse_once - one refusal naming every problem the run found {{{
#
# Framed as the stage's refusals always were, "Refusing to <action>." then
# each problem's paragraph then the outcome, so an operator meets every
# problem at once rather than fixing one only to meet the next.  A gate that
# ended the questions early says which it left unasked and why, rather than
# guessing at answers its failure made meaningless.  The composed text goes
# through a '%s' format, because bail reads its argument as one and a branch
# name can carry a percent sign.
sub refuse_once {
	my (%opts) = @_;
	my @problems = @{$opts{problems} || []};
	return 1 unless @problems;

	my @paragraphs = map {$_->{text}} @problems;
	if (my $skipped = $opts{not_checked}) {
		my @checks = @{$skipped->{checks} || []};
		my $list = @checks > 1
			? join(', ', @checks[0 .. $#checks - 1]) . " and $checks[-1]"
			: $checks[0];
		push @paragraphs, sprintf('Not checked, because %s: %s.',
			$skipped->{because}, $list) if @checks;
	}

	bail({exitcode => exit_code_for(@problems)}, '%s',
		join('  ', sprintf('Refusing to %s.', $opts{action}), @paragraphs,
			$opts{outcome} // ()));
}

# }}}
# repository_problems - what the clone itself must have before a run {{{
#
# The pre-flight's empty repository and missing identity, and a working tree
# with uncommitted changes, which the session's begin refuses with the same
# words.  None of them invalidates another question, so they are collected
# with the rest (D115, noted 2026-10-07); dubious ownership is refused on the
# spot by the git handle, since git answers nothing after it.  On an unborn
# HEAD the tree is not asked about, because with no commit to compare against
# every file the index holds reads as a change; the pre-flight's own problem
# names the branch it stands on.
sub repository_problems {
	my ($git) = @_;
	my @problems = $git->preflight_problems;
	return @problems if !defined $git->sha('HEAD') || $git->is_clean;

	my $status = $git->status;
	my @dirty  = sort grep {$status->{$_} !~ /^\?\?/} keys %$status;
	push @problems, problem(DATAERR, sprintf(
		"Working tree has uncommitted changes, and this command switches ".
		"branches.\n\nCommit or stash them first:\n%s",
		join('', map {"  - $_\n"} @dirty)));
	return @problems;
}

# }}}
# root_committed_problems - the deployment root's own uncommitted changes {{{
sub root_committed_problems {
	my ($git, %opts) = @_;
	my ($prefix) = $git->prefixed('');
	my $status   = $git->status(length($prefix // '') ? $prefix : ());
	my @dirty    = sort grep {$status->{$_} !~ /^\?\?/} keys %$status;
	return () unless @dirty;
	return problem(DATAERR, sprintf(
		"The deployment root has uncommitted changes, and %s\n\n%s:\n%s",
		$opts{preview}
			? "a preview of propagation walks control's commits, so it needs the ".
			  "change committed and not pushed."
			: "this command reads what is committed and pushed, not the tree in ".
			  "front of it.",
		$opts{preview} ? 'Commit them first' : 'Commit and push them first',
		join('', map {"  - $_\n"} @dirty)));
}

# }}}
# applied_record_problems - the applied record, and why the run cannot read it {{{
#
# With no applied record the pipeline has never been applied here, or the
# mount that held it is gone, and either way the run has nothing to route
# from (D109).  A vault that would not say is not taken for a record that is
# not there.  Nothing else a run asks reads the vault, so neither is a gate.
sub applied_record_problems {
	my ($top) = @_;
	my $path    = $top->applied_record_path;
	my $applied = eval {$top->applied_record};

	# The reader's error names the code its cause earns (D163), and its
	# message goes in as written, to be rendered once with the problem.
	# UNAVAILABLE is for a failure that names no code.
	if (my $failure = $@) {
		my $raised = raised($failure);
		return (undef, problem(($raised && $raised->exitcode) // UNAVAILABLE, sprintf(
			"Could not read the applied record at #C{%s}: %s\n\n".
			"The run reads which commit the pipeline was applied from before it ".
			"decides anything, so it will not guess at one.",
			$path, $raised ? $raised->msg : $failure =~ s/\s+$//r)));
	}

	return (undef, problem(CONFIG, sprintf(
		"#C{genesis pipeline-apply} has never been run against this ".
		"repository: the vault holds no applied record at #C{%s}, so there is ".
		"no pipeline to propagate through.\n\n".
		"Run #C{genesis pipeline-apply} to apply the pipeline and record the ".
		"commit it was applied from, then run this again.",
		$path))) unless $applied;

	return ($applied);
}

# }}}
# github_problems - the GitHub client the run needs, and why it cannot have it {{{
#
# The pull request environments' review states are read through
# state_for_scope, as the run reads them, with its refusals recorded as
# problems rather than raised (D55).  The first problem ends the reads,
# because an API that refused one environment will not answer the rest and a
# second refusal would only repeat the first (D115, noted 2026-10-07).
sub github_problems {
	my ($top, %opts) = @_;
	require Genesis::CI::PullRequest;

	my @problems;
	my ($github, $owner_repo, $state_of) = Genesis::CI::PullRequest::state_for_scope(
		$top,
		envs    => $opts{envs} || [],
		dry_run => $opts{dry_run},
		refuse  => sub {
			my ($how, $format, @args) = @_;
			push @problems, problem($how->{exitcode}, sprintf($format, @args));
		},
		stop    => sub {scalar @problems});

	return ({client => $github, owner_repo => $owner_repo, state_of => $state_of},
		@problems);
}

# }}}
# host_repository_problems - the repository as its host answers for it (D118) {{{
sub host_repository_problems {
	my ($top, $github, %opts) = @_;
	my $repo = $top->source_control_repository;
	my ($code, $info) = $github->repository($repo);
	# What the caller acted with, so the remedy is said of the right token.
	my $token = $opts{token} // '#C{GITHUB_AUTH_TOKEN}';

	return problem(UNAVAILABLE, sprintf(
		"Could not reach #C{%s} to ask about #C{%s}.\n\n".
		"Check the network and run the command again.",
		$github->base_url, $repo)) if $code == 599;
	return problem(CONFIG, sprintf(
		"#C{%s} at #C{%s} does not exist, or this token cannot see it.\n\n".
		"GitHub answers a private repository the token has no access to as ".
		"missing.  Check #C{pipeline.source_control.repository}, and that ".
		"%s can read the repository.",
		$repo, $github->base_url, $token)) if $code == 404;
	return problem(CONFIG, sprintf(
		"#C{%s} at #C{%s} answered %d when asked about the repository.\n\n".
		"Check that %s is valid for that host.",
		$repo, $github->base_url, $code, $token)) unless $code == 200;
	return problem(CONFIG, sprintf(
		"This token can read #C{%s} but cannot push to it, and the ".
		"pipeline's branches are pushed there.\n\n".
		"Give %s write access to the repository.",
		$repo, $token)) unless ($info->{permissions} || {})->{push};
	return ();
}

# }}}
# prefix_problems - every pull request branch's collision, all of them {{{
#
# The pull request prefix is asked of every environment that delivers by pull
# request, in the topology's order, and every collision is answered, so an
# operator who changes the prefix is not told about a second collision by the
# next run.  The branch of each environment comes back too, for the run that
# proceeds to deliver into.
sub prefix_problems {
	my ($top, %opts) = @_;
	my $topology = $opts{topology};
	my @names    = keys %{$topology->{nodes}};

	my (%branch_of, @problems);
	for my $env (grep {$topology->{nodes}{$_}{require_pr}} @{$topology->{order}}) {
		my ($branch, @found) = $top->pr_branch_problems($env, envs => \@names);
		$branch_of{$env} = $branch;
		push @problems, @found;
	}
	return (\%branch_of, @problems);
}

# }}}
# local_only_commits - the commits a branch holds and no remote has {{{
#
#   my @commits = Genesis::CI::Preflight::local_only_commits($git, $branch);
#
# Runs `git log <branch> --not --remotes`, which asks for the commits the
# branch holds that no remote-tracking ref reaches, and which must run
# before any prune, since a prune deletes the very tracking refs it reads.
# Each commit comes back as
#
#   { sha => $sha, short => $short, subject => $subject, marker => $control }
#
# where marker is the control commit that commit's marker names, or undef
# for a hand edit.  One commit is classified by asking the marker reader for
# the newest marker within a walk of one, so this module carries no second
# reader of its own.
sub local_only_commits {
	my ($git, $branch, %opts) = @_;

	# A view of R the caller names, as D115's snapshot, is excluded beside the
	# tracking refs, so a commit R has and the tracking ref has not yet seen is
	# not taken for one only this clone holds.
	my @also = defined $opts{tracking}
		? ('--glob=' . ($opts{tracking} =~ s{/+$}{}r) . '/*') : ();

	# stderr => 0, because the default folds git's standard error into
	# what comes back and the loop below reads every line as a commit
	# record.  A git that warned while succeeding would have the warning
	# parsed as a commit.  shares_history below and Marker::trailers
	# both read git the same way for the same reason.
	my ($out) = run({
			dir       => $git->root,
			stderr    => 0,
			output    => 'reveal',
			onfailure => "Failed to list local-only commits on '$branch'",
		},
		'git', 'log', '--format=%H%x00%h%x00%s', $branch, '--not', '--remotes', @also);

	my @commits;
	for my $line (grep { /\S/ } split /\n/, ($out // '')) {
		my ($sha, $short, $subject) = split /\0/, $line, 3;
		push @commits, {
			sha     => $sha,
			short   => $short,
			subject => $subject // '',
			# scalar, because the last element of a hash constructor is
			# in list context and newest answers its depth and where it
			# read the marker from as well, which would land on every
			# record as a fifth key named after the depth.
			marker  => scalar Genesis::CI::Marker::newest($git, $sha, limit => 1),
		};
	}
	return @commits;
}

# }}}
# require_control - control exists, and it is in step with the remote {{{
#
#   my $state = Genesis::CI::Preflight::require_control($top, $git,
#       refreshed => $result, command => 'propagate');
#
# Returns { divergence => $div, events => \@lines }.
#
# Three cases.  Where the remote has control and this clone does not, the
# refresh has already created the local ref, and the creation is reported as
# an event line rather than passed over in silence.  Where control exists
# nowhere, every pipeline command refuses, because the environment files live
# on control and nothing can read the topology without it, and no command
# creates it, since cutting the branch that becomes the source of truth is
# the operator's act.  Where both have it, control must be in sync, and the
# stage refuses either way, naming ahead as unpushed and behind as stale,
# because a marker names a control commit by its sha alone and a deploy on
# another machine can only read what the remote has.
#
# on_divergence => 'report' is for `genesis pipeline-status`, which reports
# every state and resolves none.
sub require_control {
	my ($top, $git, %opts) = @_;

	my $control = $top->control_branch;
	# The remote is the one the source-control block resolves (D29), which a
	# pipeline repository always has, since the load refuses one that cannot
	# derive it.
	my $remote  = $top->source_control_remote;
	my $action  = $opts{action}  // sprintf('run #C{genesis %s}', $opts{command} // 'propagate');
	my $outcome = $opts{outcome} // 'Nothing was written.';

	my @events;
	push @events, sprintf('created control from %s/%s', $remote, $control)
		if grep {$_ eq $control} @{($opts{refreshed} || {})->{created} || []};

	my ($div, @problems) = _control_standing($top, $git, %opts);
	my $refuse = sub {
		bail({exitcode => $_[0]{code}}, '%s',
			sprintf('Refusing to %s.  %s  %s', $action, $_[0]{text}, $outcome));
	};

	$refuse->($problems[0]) unless defined $div;

	my $state = {divergence => $div, events => \@events};
	return $state if ($opts{on_divergence} // 'refuse') eq 'report';
	$refuse->($problems[0]) if @problems;
	return $state;
}

# }}}
# control_problems - control's standing against R, answered rather than raised {{{
#
# The questions require_control asks, each answered as a problem in the words
# its refusal had, with the frame left to the one refusal (D115).  tracking
# names the view of R, which D115's run gives as its snapshot, and
# creates_local says the run will create a control the clone lacks, so its
# absence is no problem.  Control's divergence is a gate: every question that
# reads control is left unasked where it stands.
sub control_problems {
	my ($top, $git, %opts) = @_;
	my (undef, @problems) = _control_standing($top, $git, %opts);
	return @problems;
}

# }}}
# control_absent_text - the refusal for a control that exists nowhere, and how to make one {{{
#
# No command creates control (D65), so the refusal says how.  The branch the
# operator stands on carries the repository, since a command got far enough
# to ask, so control is made from it.  Every caller words the state through
# here, so the one state has one refusal.
sub control_absent_text {
	my ($top, $git, %opts) = @_;
	my $control = $top->control_branch;
	my $remote  = $top->source_control_remote;

	# Where the operator ran the command from.  A deploy's session has left
	# that branch by the time it asks, so it says where it began.
	my $here = exists $opts{stood_on} ? $opts{stood_on} : $git->checked_out_branch;
	undef $here if defined($here) && $here eq 'HEAD';

	# An environment's own branch carries that environment's files alone.
	my $type = eval {$top->type};
	my $deployment = defined($here) && defined($type) && $here =~ m{/\Q$type\E$};

	my $name_it = sprintf(
		"  #G{git branch %s <branch>}\n".
		"  #G{git push -u %s %s}",
		$control, $remote, $control);
	my $make = $deployment
		? sprintf(
			"#C{%s} is a deployment branch, which carries one environment's ".
			"files.  Make control from the branch that carries every ".
			"environment's, and publish it:\n\n%s",
			$here, $name_it)
		: defined($here)
		? sprintf(
			"This branch, #C{%s}, carries the repository, so make control ".
			"from it and publish it:\n\n".
			"  #G{git checkout -b %s}\n".
			"  #G{git push -u %s %s}",
			$here, $control, $remote, $control)
		: sprintf(
			"Make it from the branch that carries every environment's ".
			"files, and publish it:\n\n%s",
			$name_it);

	return sprintf(
		"The control branch #C{%s} exists neither on #C{%s} nor locally, and ".
		"the environment files live on it, so nothing can read the topology.  ".
		"No command creates it, because it holds the repository itself.\n\n".
		"%s\n\n".
		"The pipeline is read from control, so commit any change to ".
		"#C{.genesis/config} or to an environment file before the push, ".
		"then run the command again.",
		$control, $remote, $make);
}

# }}}
# _control_standing - control's divergence, and the problems it makes {{{
sub _control_standing {
	my ($top, $git, %opts) = @_;
	my $control = $top->control_branch;
	my $remote  = $top->source_control_remote;

	my $div = $git->resolve_branch($control,
		unverifiable => ($opts{unverifiable} ? 1 : 0),
		(defined $opts{tracking} ? (tracking => $opts{tracking}) : ()));

	return (undef, problem(CONFIG, control_absent_text($top, $git,
		(exists $opts{stood_on} ? (stood_on => $opts{stood_on}) : ()))))
		unless defined $div;

	return ($div) if $div->{state} eq 'in-sync';

	return ($div, problem(DATAERR, sprintf(
		"The control branch #C{%s} exists here and not on ".
		"#C{%s}, so nothing it holds can be read by a deploy on another ".
		"machine.  Push it with #C{git push -u %s %s}, then run the command ".
		"again.",
		$control, $remote, $remote, $control))) if $div->{state} eq 'no-remote';

	if ($div->{state} eq 'no-local') {
		return ($div) if $opts{creates_local}
			&& ($git->checked_out_branch // '') ne $control;
		return ($div) if $opts{preview}; # reads control on T (D44)
		return ($div, problem(DATAERR, sprintf(
			"The control branch #C{%s} is on #C{%s/%s} and not in ".
			"this clone.  The refresh writes the local ref for a branch the remote ".
			"has and this clone lacks, so something stopped it here, and a working ".
			"tree standing on #C{%s} with no commit on it is what usually does.  ".
			"Write the ref with #C{git checkout -B %s %s/%s}, then run the command ".
			"again.",
			$control, $remote, $control, $control, $control, $remote, $control)));
	}

	return ($div) if $opts{permit_ahead} && $div->{state} eq 'ahead';
	return ($div) if $opts{permit_behind} && $div->{state} eq 'behind';

	my $counts = $div->{state} eq 'diverged'
		? sprintf("is ahead of #C{%s/%s} by %s and behind it by %s, so it is ".
		          "both unpublished and stale",
		          $remote, $control, _commits($div->{ahead}), _commits($div->{behind}))
		: $div->{state} eq 'ahead'
		? sprintf("is ahead of #C{%s/%s} by %s, which %s unpublished.  A ".
		          "propagation marker names a control commit by its sha alone, ".
		          "so a deploy on another machine can read only a commit the ".
		          "remote has",
		          $remote, $control, _commits($div->{ahead}),
		          $div->{ahead} == 1 ? 'is' : 'are')
		: sprintf("is behind #C{%s/%s} by %s, so it is stale and propagating ".
		          "from it would deliver state a teammate has already moved past",
		          $remote, $control, _commits($div->{behind}));

	my $remedy = $div->{state} eq 'behind'
		? sprintf("Rebase it with #C{git pull --rebase %s %s}", $remote, $control)
		: $div->{state} eq 'ahead'
		? sprintf("%s with #C{git push %s %s}",
		          $div->{ahead} == 1 ? 'Push it' : 'Push them', $remote, $control)
		: sprintf("Rebase with #C{git pull --rebase %s %s} and push with ".
		          "#C{git push %s %s}", $remote, $control, $remote, $control);

	return ($div, problem(DATAERR, sprintf(
		"The control branch #C{%s} %s.  Genesis never moves ".
		"control.  %s, then run the command again.",
		$control, $counts, $remedy)));
}

# }}}
# assert_not_disowned - refuse, or warn about, a disowned pipeline {{{
#
#   my $applied = Genesis::CI::Preflight::assert_not_disowned($top,
#       command => "$env_name deploy", outcome => 'Nothing was deployed.',
#       locally => 'warn');
#
# Where pipeline-apply has left an applied record while pipeline.enabled
# reads false, the configuration disowns a pipeline that is still live, still
# watching its branches, and still deploying.  The check needs the record and
# not just the key, because a repository that never had a pipeline has
# neither and is not disowning anything.  Such a repository falls through to
# the pre-flight, which has its own words for a repository with no pipeline
# at all.
#
# Two callers want the same state answered two ways, so the check lives here
# rather than beside either of them.  The propagate run is about to write, so
# it refuses.  A deploy is about to read what is already there, and an
# operator mid-teardown has a reason to be here, so it warns and carries on.
# Inside the pipeline's own job the answer is a refusal whatever the caller
# asked for, because nobody there reads a warning and a job never deploys
# what its own configuration disowns.
#
# command, outcome, and in_job give the refusal the caller's own words, so
# one state is described in one sentence however the operator arrived at it.
# in_job is the caller's alone, because only the caller knows what it was
# about to do, and a propagate run told that a job never deploys is being
# told about a command it is not.  Its default says neither.
sub assert_not_disowned {
	my ($top, %opts) = @_;

	return 1 if $top->pipeline_enabled;

	# A record the vault would not give cannot say whether the disabled
	# pipeline is still live, and this check is not what decides whether the
	# vault is fit to use, so it says what it could not read and carries on.
	my $applied = eval {$top->applied_record};
	if (my $unread = $@) {
		warning(
			"Could not read the applied record at #C{%s}: %s\n\n".
			"Whether this repository's disabled pipeline is still live could ".
			"not be checked.",
			$top->applied_record_path,
			raised($unread) ? raised($unread)->msg : $unread =~ s/\s+$//r
		);
		return 1;
	}
	return 1 unless $applied;

	my $command = $opts{command} // 'propagate';
	my $outcome = $opts{outcome} // 'Nothing was written.';
	my $sha     = $applied->{control_commit} // '<unknown>';
	my $at      = $applied->{at} // '<unknown>';

	my ($disowned) = disowned_problems($top, $applied, %opts);
	bail({exitcode => CONFIG}, '%s',
		sprintf('Refusing to run #C{genesis %s}.  %s  %s',
			$command, $disowned->{text}, $outcome)
	) if $ENV{GENESIS_PIPELINE_TASK}
		|| ($opts{locally} // 'refuse') ne 'warn';

	warning(
		"Warning: the pipeline is disabled in #C{.genesis/config}, but the ".
		"applied record says #C{pipeline-apply} applied it from control\@%s at ".
		"%s.  Set #C{pipeline.enabled: true} again, or tear the pipeline down ".
		"by hand, which has no command yet.",
		$sha, $at
	);
	return $applied;
}

# }}}
# disowned_problems - the disowned pipeline, answered rather than raised {{{
#
# The refusal assert_not_disowned raises, as a problem in its words with the
# frame left to the caller, for D115's run to collect with the rest.  Nothing
# where the pipeline is enabled or no applied record exists.  in_job gives the
# words for the pipeline's own job, as assert_not_disowned takes them.
sub disowned_problems {
	my ($top, $applied, %opts) = @_;
	return () if $top->pipeline_enabled || !$applied;

	my $sha = $applied->{control_commit} // '<unknown>';
	my $at  = $applied->{at} // '<unknown>';

	return problem(CONFIG, sprintf(
		"#C{GENESIS_PIPELINE_TASK} is set, so this runs inside the pipeline's ".
		"own job, and the pipeline is disabled in #C{.genesis/config} while the ".
		"applied record says #C{pipeline-apply} applied it from control\@%s at ".
		"%s.  %s  Set #C{pipeline.enabled: true} again, or tear the pipeline ".
		"down by hand, which has no command yet.",
		$sha, $at,
		$opts{in_job} // 'A job never acts on what its own configuration disowns.'
	)) if $ENV{GENESIS_PIPELINE_TASK};

	return problem(CONFIG, sprintf(
		"The pipeline is disabled in #C{.genesis/config}, but the applied ".
		"record says #C{pipeline-apply} applied it from control\@%s at %s, so ".
		"the configuration disowns a pipeline that is still live, still ".
		"watching its branches, and still deploying.  Set ".
		"#C{pipeline.enabled: true} again, or tear the pipeline down by hand, ".
		"which has no command yet.",
		$sha, $at));
}

# }}}
# pipeline_problems - a pipeline that is not enabled, for propagate {{{
#
# A pipeline the shape says is not enabled is refused, where it was applied as
# the disowned pipeline and where it never was by the key, since there is no
# pipeline to propagate through and the remedy is to enable and apply it (D64,
# noted 2026-10-10).  Nothing where the pipeline is enabled.
sub pipeline_problems {
	my ($top, $applied, %opts) = @_;
	return () if $top->pipeline_enabled;
	return disowned_problems($top, $applied, %opts) if $applied;
	return problem(CONFIG,
		"#C{pipeline.enabled} is false or absent in #C{.genesis/config}, so there ".
		"is no pipeline to propagate through.  Set #C{pipeline.enabled: true} on ".
		"control, commit it, push it, run #C{genesis pipeline-apply}, then run ".
		"this again.");
}

# }}}
# assert_pipeline_enabled - a pipeline that is not enabled, for hold and release {{{
#
# A hold only stops a propagation, and a pipeline that is not enabled has none
# to stop, so the hold commands refuse it as propagate does, and the release
# refuses too, for consistency (D64, noted 2026-10-13).  The disowned pipeline
# is assert_not_disowned's, asked first, so this answers only the pipeline
# that was never applied.  nothing_to finishes the sentence for the caller.
sub assert_pipeline_enabled {
	my ($top, %opts) = @_;
	return 1 if $top->pipeline_enabled;
	bail({exitcode => CONFIG},
		"#C{pipeline.enabled} is false or absent in #C{.genesis/config}, so ".
		"there is no pipeline to %s.  Set #C{pipeline.enabled: true} on control, ".
		"commit it, and push it, then run this again.",
		$opts{nothing_to} // 'act on');
}

# }}}
# assert_provider_gate - the break-glass past a pipeline that owns the work {{{
#
#   Genesis::CI::Preflight::assert_provider_gate($top, $options,
#       owns        => 'deploys of this environment',
#       outcome     => 'Nothing was deployed.',
#       acknowledge => 'I accept the risk');
#
# One rule with two sentences, one for the propagate run and one for the
# deploy.  Under an automated provider the pipeline owns the work, so a bare
# command refuses and --force is the only way past.  With the flag at a
# terminal the operator acknowledges once; outside a terminal the refusal
# stands, because an acknowledgement nobody reads is not one and the
# pipeline's own job sets GENESIS_PIPELINE_TASK and never reaches here.  -y
# answers no part of this, which is why nothing below reads it.
#
# Three things come from the caller.  owns is the sentence about what the
# pipeline owns, outcome is the closing words, and acknowledge is the phrase
# an operator types.  A caller that names no phrase is asked a yes-or-no
# question instead, which is what the propagate run has always asked.
# dry_run passes with the warning alone, which the propagate run uses because
# a preview writes nothing.
#
# H33 closes here rather than with a lock, and H34 is named rather than
# closed: nothing in the tree is a locker client, and the acknowledgement
# says outright that no shuttle event is written for this command, so an
# operator who takes the break-glass knows the dependents are not woken.
sub assert_provider_gate {
	my ($top, $opts, %how) = @_;
	my ($first) = provider_gate_problems($top, $opts, %how);
	bail({exitcode => $first->{code}}, '%s  %s',
		$first->{text}, $how{outcome} // 'Nothing was written.') if $first;
	return confirm_provider_gate($top, $opts, %how);
}

# }}}
# provider_gate_problems - the gate's refusals, answered rather than raised {{{
#
# The outcomes that need no terminal, no --force and --force with no terminal
# to give it at, come back as problems in the words their refusals had, the
# outcome left to the one refusal that frames them (D115).  A dry run is
# warned and passes, because a preview writes nothing.
sub provider_gate_problems {
	my ($top, $opts, %how) = @_;
	my $warning = _provider_gate_warning($top, %how) or return ();

	if ($how{dry_run}) {
		warning($warning);
		return ();
	}
	return problem(NOPERM, sprintf(
		"%s\n\nRun it with #C{--force} at a terminal if you mean to.", $warning))
		unless $opts->{force};
	return problem(NOPERM, sprintf(
		"%s\n\n#C{--force} needs a terminal, because the acknowledgement ".
		"cannot be given without one.", $warning))
		unless in_controlling_terminal();
	return ();
}

# }}}
# _provider_gate_warning - what the pipeline owns, or nothing where none does {{{
sub _provider_gate_warning {
	my ($top, %how) = @_;
	my $provider = $top->pipeline_provider_type;
	return undef unless defined $provider && $provider ne 'manual';
	return undef if $ENV{GENESIS_PIPELINE_TASK};
	return sprintf(
		"The #C{%s} pipeline owns %s.  Running it by hand does the pipeline's ".
		"work without taking any of the pipeline's locks, so the pipeline has ".
		"no way to see you.",
		$provider, $how{owns} // 'propagation for this repository'
	);
}

# }}}
# confirm_provider_gate - the acknowledgement at a terminal, asked last {{{
#
# Asked once every question has passed, so nobody confirms a run that then
# refuses (D115).  It assumes provider_gate_problems found nothing.
sub confirm_provider_gate {
	my ($top, $opts, %how) = @_;
	my $warning = _provider_gate_warning($top, %how) or return 1;
	return 1 if $how{dry_run};
	my $outcome = $how{outcome} // 'Nothing was written.';

	warning($warning);

	# The run holds the switch lock while it asks, so a prompt nobody answers
	# gives up rather than holding the clone (D115, noted 2026-10-07).
	local $Genesis::UI::PROMPT_TIMEOUT = Genesis::UI::prompt_timeout();
	my $nobody = sub {
		bail({exitcode => ABORTED},
			"Nobody answered within %s, so the run stops and lets go of this ".
			"clone.  %s", Genesis::UI::prompt_timeout_words(), $outcome);
	};

	unless ($how{acknowledge}) {
		my $yes = prompt_for_boolean("Proceed anyway? [y|n]", 0);
		$nobody->() unless defined $yes;
		bail({exitcode => ABORTED}, "Aborted at your request.  %s", $outcome)
			unless $yes;
		return 1;
	}

	# The phrase is typed rather than answered, because a question that takes
	# a keystroke is one an operator can answer without having read it.  The
	# default is the empty string, which is what makes a bare Enter an answer
	# the gate can refuse rather than a prompt that asks again.
	my $answer = prompt_for_line(
		"\nPause the pipeline and wait for quiescence before continuing.\n".
		"The environment being deployed, its director, and every pipeline\n".
		"that deploys to that director should all be quiet first.  Note\n".
		"that no shuttle event is written for this command, so nothing\n".
		"fans out to the deployments that read this one.",
		sprintf("Type '%s' to continue", $how{acknowledge}), ''
	);
	$nobody->() unless defined $answer;
	bail({exitcode => ABORTED}, "Aborted.  %s", $outcome)
		unless $answer eq $how{acknowledge};

	return 1;
}

# }}}
# initial_state - the whole first stage of a propagation run {{{
#
#   my $state = Genesis::CI::Preflight::initial_state($top, $git,
#       envs => \@scope, refreshed => $result, control => $control_state);
#
# Runs in the order the design fixes.  The refresh has already happened and
# control is already settled when the caller passes them in.  Then every
# deployment branch in scope is classified, every refusal is collected before
# anything is written, and only after that does the run touch a ref.  A
# violation is an illegal initial state, so the run stops before it writes
# and the refusal states the corrective measure beside the branch.  A caller
# that passes read_only is reporting rather than running, and it is given the
# classification without the refusal, because there is no write in front of
# it for the gate to stand before.  Each branch record then carries what its
# class was, so the report can say it.
#
# The whole DAG is classified rather than the cascade's scope, because the
# initial state is a property of the repository rather than of the run: a
# hand-made branch anywhere in the pipeline is a defect the operator should
# hear about before any run writes anything.
#
# Returns:
#
#   { refreshed => 1,
#     control   => $div,
#     branches  => { $env => { branch, state, ahead, behind, reset,
#                              fast_forwarded } },
#     events    => \@lines }
sub initial_state {
	my ($top, $git, %opts) = @_;

	my %pass = map {$_ => $opts{$_}} grep {defined $opts{$_}}
		qw/command action outcome/;

	my $refreshed = $opts{refreshed} // $top->fetch_pipeline_envs($git, %pass);
	my $control   = $opts{control}
		// require_control($top, $git, refreshed => $refreshed, %pass);

	my $state = {
		refreshed => 1,
		control   => $control->{divergence},
		branches  => {},
		events    => [@{$control->{events}}],
	};

	my $remote  = $top->source_control_remote;
	# The act the refusal opens with, spelled the way require_control spells
	# it, so every refusal this stage raises names the run the same way.
	my $action  = $opts{action}  // sprintf('run #C{genesis %s}', $opts{command} // 'propagate');
	my $outcome = $opts{outcome} // 'Nothing was written.';

	# Two callers want the stage to move nothing, and they want it for two
	# different reasons.  A preview holds its writes back because the operator
	# asked to be shown a run rather than given one, and it says so in its
	# caveats.  A report holds them back because reporting is all it ever does,
	# and a caveat about a run nobody is about to make would be a sentence it
	# has no business printing.  So the assumption is one flag and the preview's
	# wording stays on the other.
	my $assume = $opts{dry_run} || $opts{read_only};

	my ($local_only, $unrelated, $hand, $reset) =
		_classify_initial_state($top, $git, $state, %opts);
	my @local_only = @$local_only;
	my @unrelated  = @$unrelated;
	my @hand       = @$hand;
	my @reset      = @$reset;

	# One refusal for every class, because a repository can hold a branch of
	# each and an operator who fixes one class only to meet the next on the
	# following run has been told a third of what the stage already knew.
	# The composed text goes through a '%s' format, because bail reads its
	# argument as a format and a branch name or a commit subject can carry a
	# percent sign.
	#
	# A caller that only ever reports is not refused.  The illegal initial state
	# is a gate in front of the propagate run's first write, and the refusal's
	# own closing sentence says what was not written, so a command that was
	# never going to write anything has nothing for the gate to stop.  Commands
	# and flags gives the status one refusal, the disowned pipeline, and this is
	# not it.
	#
	# What the suppression admits is worth naming exactly, because it is not the
	# hand commit's escape hatch.  A hand commit has two fates, and the legal
	# one is the commit pushed to the remote, which no branch here is ever
	# refused over, because an in-sync branch has no local-only commit for the
	# classification to find.  What reaches a report through this arm is the
	# unpushed hand commit, the branch the remote has never had, and the branch
	# that shares no ancestor with the remote's, and the first of those is a
	# state that refuses a run.  So the report describes all three and names the
	# remedy beside each, rather than refusing to describe the repository at all
	# because one branch in it is in a state no run may start from.
	#
	# A preview is refused all the same, because a preview stands for a run
	# that would be refused and showing that run would be a lie about what
	# happens next.
	bail({exitcode => DATAERR}, '%s',
		_illegal_state_refusal($action, $outcome, $remote,
			\@local_only, \@unrelated, \@hand))
		if (@local_only || @unrelated || @hand) && !$opts{read_only};

	# The first write of the run, and the one forced write onto a deployment
	# branch that rule 3 of the class table admits beside the session's abort.
	for my $r (@reset) {
		my $tracking = sprintf('refs/remotes/%s/%s', $remote, $r->{branch});
		my $line = sprintf('%s %s to %s/%s, discarding %s that the walk reproduces',
			$assume ? 'would reset' : 'reset',
			$r->{branch}, $remote, $r->{branch}, _commits(scalar @{$r->{commits}}));

		# The assumption is recorded rather than warned about here, because the
		# preview says it under its own banner and a caveat printed above that
		# banner is one the operator meets before they have been told they are
		# reading a preview.  The event line below is printed either way, so
		# nothing about the reset goes unsaid.
		if ($assume) {
			# Nothing moved, so the record keeps the state the
			# classification gave it and names the ref a real run would
			# have moved the branch to.  A reader that wants the diff base
			# takes that ref, and the report then says what a real run
			# would say rather than what this un-moved branch would.  The
			# move's name goes with it, because the reset and the
			# fast-forward below each earn a caveat of their own and the
			# report tells them apart by that name, and the count goes with
			# both, because each caveat names it.
			$state->{branches}{$r->{env}}{assumed}         = $tracking;
			$state->{branches}{$r->{env}}{assumed_move}    = 'reset';
			$state->{branches}{$r->{env}}{assumed_commits} =
				scalar @{$r->{commits}};
		} else {
			$git->set_branch_ref($r->{branch}, $tracking);
			# The branch stands on its tracking ref now, so the record is
			# settled with it.  A caller reading state or either count off
			# a record the stage has written would otherwise get the value
			# the classification wrote, which is no longer true.
			my $record = $state->{branches}{$r->{env}};
			$record->{reset}  = 1;
			$record->{state}  = 'in-sync';
			$record->{ahead}  = 0;
			$record->{behind} = 0;
		}
		push @{$state->{events}}, $line;
	}

	# Last, a branch that is merely behind moves by fast-forward, which resolves
	# nothing a human would decide and which the deploy's own --ff-only is the
	# precedent for.  After this a deployment branch is in-sync or it has no
	# local ref at all, which is what lets the diff base stay the local ref.
	#
	# The divergence is asked again rather than read off the record, because
	# a branch this stage has just reset stands where its tracking ref does
	# and the record was written before that move.
	for my $env (@{$opts{envs} // []}) {
		my $record = $state->{branches}{$env} or next;
		my $branch = $record->{branch};

		my $div = $git->resolve_branch($branch);
		next unless $div && $div->{state} eq 'behind';

		my $line = sprintf('%s %s to %s/%s, %s behind',
			$assume ? 'would fast-forward' : 'fast-forwarded',
			$branch, $remote, $branch, _commits($div->{behind}));

		my $tracking = sprintf('refs/remotes/%s/%s', $remote, $branch);

		# The assumption is recorded rather than warned about here, for the
		# reason the reset above gives.  A caveat printed above the preview's
		# banner is one the operator meets before they have been told they
		# are reading a preview, and all three caveats take one sentence
		# shape so that an operator who meets them reads one kind of
		# sentence rather than two.  The event line below is printed either
		# way, so nothing about the move goes unsaid.
		if ($assume) {
			$record->{assumed}         = $tracking;
			$record->{assumed_move}    = 'fast-forward';
			$record->{assumed_commits} = $div->{behind};
		} else {
			$git->set_branch_ref($branch, $tracking);
			$record->{fast_forwarded} = 1;
			$record->{state}  = 'in-sync';
			$record->{behind} = 0;
		}
		push @{$state->{events}}, $line;
	}

	# A branch R has and this clone lacks is one a run creates from T before
	# the stage begins, so only a caller that moves nothing meets one here.  It
	# is read at T, as the created branch would stand, and the creation is
	# assumed and named like the other two moves (D44, noted 2026-10-09).
	if ($assume) {
		for my $env (@{$opts{envs} // []}) {
			my $record = $state->{branches}{$env} or next;
			next unless $record->{state} eq 'no-local';
			my $branch = $record->{branch};
			$record->{assumed}      = sprintf('refs/remotes/%s/%s', $remote, $branch);
			$record->{assumed_move} = 'create';
			push @{$state->{events}}, sprintf('would create %s from %s/%s',
				$branch, $remote, $branch);
		}
	}

	return $state;
}

# }}}
# initial_state_problems - the stage's questions, answered and moving nothing {{{
#
# What initial_state asks of every deployment branch, read against the view of
# R the caller names, which D115's run gives as its snapshot, and answered as
# problems, one per paragraph of the refusal it would have raised, so the one
# refusal that frames them reads word for word as that refusal did.  Nothing is
# moved: the resets and fast-forwards it found are left on the state, under
# reset and in each branch's standing, for the run to make once it proceeds.
sub initial_state_problems {
	my ($top, $git, %opts) = @_;
	my $remote = $top->source_control_remote;
	my $state  = {branches => {}, events => []};

	my ($local_only, $unrelated, $hand, $reset) =
		_classify_initial_state($top, $git, $state, %opts);
	$state->{reset} = $reset;

	return ($state, map {problem(DATAERR, $_)}
		_local_only_refusal($remote, $local_only),
		_unrelated_refusal($remote, $unrelated),
		_hand_commit_refusal($remote, $hand));
}

# }}}
# _classify_initial_state - every deployment branch's standing, and its class {{{
#
# Records each branch's standing on the state, and answers the branches the
# remote never had, the ones sharing no ancestor with the remote's, the ones
# carrying a commit no marker accounts for, and the ones whose local-only
# commits all carry markers and may be reset.  tracking names the view of R the
# branches are measured against, T where it is not given.
sub _classify_initial_state {
	my ($top, $git, $state, %opts) = @_;
	my $remote = $top->source_control_remote;
	my %view   = defined $opts{tracking} ? (tracking => $opts{tracking}) : ();

	my (@local_only, @unrelated);
	for my $env (@{$opts{envs} // []}) {
		my $branch = $top->branch_for($env);
		my $div    = $git->resolve_branch($branch, %view);

		# Neither side has it, so the environment is awaiting pipeline-apply,
		# which is the walk's outcome and not a refusal here.
		next unless defined $div;

		$state->{branches}{$env} = {
			branch         => $branch,
			state          => $div->{state},
			ahead          => $div->{ahead},
			behind         => $div->{behind},
			reset          => 0,
			fast_forwarded => 0,
			# The ref a dry run would have moved the branch to, and undef
			# under a real run, which has moved it already, with the name
			# of the move beside it.  The stage makes two, and they differ
			# in what they cost the branch, so a reader that cares which
			# one it was asks rather than inferring it from the counts.
			# The reset's own count rides with them, because the caveat the
			# preview says about it names the number and the only other
			# place that number is said is above the banner.
			assumed         => undef,
			assumed_move    => undef,
			assumed_commits => undef,
			# Whether this branch and the remote's of the same name share a
			# commit.  The divergence states cannot tell an orphan from an
			# ordinary divergence, because both sides hold the name and both
			# sides are ahead of nothing, so the answer is recorded here for
			# the reader that has to tell them apart.
			unrelated       => 0,
		};

		# Nothing downstream of this stage makes a deployment branch any
		# more, so a branch this clone holds and the remote has never had
		# is one a person cut, which is what the refusal below says it is.
		# genesis pipeline-apply is the one command that cuts a deployment
		# branch, and it publishes what it cuts, so a branch the remote has
		# never had did not come from there.
		push(@local_only, {env => $env, branch => $branch}), next
			if $div->{state} eq 'no-remote';

		# A branch the remote has and this clone lacks is never asked the
		# ancestry question.  There is no refs/heads/<branch> for git to
		# answer it with, and shares_history reads a ref it cannot resolve
		# as no shared history, so the branch would be refused with a text
		# written for a different fault.  The refresh creates the local ref
		# from the tracking ref before this stage runs, and D115's run creates
		# it once it proceeds, so a branch in this state is one to create.
		next if $div->{state} eq 'no-local';

		next if shares_history($git, $branch, $remote, %view);
		push @unrelated, $branch;
		$state->{branches}{$env}{unrelated} = 1;
	}

	# Each branch's local-only commits, classified.  A marker means the walk
	# reproduces the commit, so the branch may be reset; no marker means a
	# hand edit that belongs on control, so the whole run refuses.
	#
	# A branch already refused for its origin is not asked.  Every commit on
	# a branch the remote has never had is local-only by construction, and so
	# is every commit on an orphan, so asking would name each of them a hand
	# edit as well and say the same branch twice in one refusal under two
	# headings.  What such a branch needs is the remedy its own class gives.
	my %illegitimate = map {($_ => 1)}
		(map {$_->{branch}} @local_only), @unrelated;

	my (@reset, @hand);
	for my $env (@{$opts{envs} // []}) {
		my $record = $state->{branches}{$env} or next;
		my $branch = $record->{branch};
		next if $record->{state} eq 'no-local';
		next if $illegitimate{$branch};

		my @commits = local_only_commits($git, $branch, %view);
		next unless @commits;

		if (grep {!defined $_->{marker}} @commits) {
			push @hand, {branch  => $branch,
			             ahead   => $record->{ahead},
			             behind  => $record->{behind},
			             commits => [grep {!defined $_->{marker}} @commits]};
			next;
		}
		push @reset, {env => $env, branch => $branch, commits => \@commits};
	}

	return (\@local_only, \@unrelated, \@hand, \@reset);
}

# }}}
# shares_history - has this branch a commit in common with its counterpart {{{
#
# Asked through run with passfail on and stderr off rather than through
# Service::Git::merge_base, which folds git's stderr into the value it
# answers with.  A ref that is not there makes merge-base print to stderr and
# exit non-zero, and a folded message is a truthy string, so the stage would
# read a missing ref as a shared ancestor and let the branch through.  The
# status is the whole answer here, and both of the states that answer no,
# which are a pair with no common commit and a ref this clone cannot resolve,
# are states this stage refuses rather than passes over.
sub shares_history {
	my ($git, $branch, $remote, %opts) = @_;
	my $theirs = ($opts{tracking} // "refs/remotes/$remote") =~ s{/+$}{}r;
	return run({dir => $git->root, passfail => 1, stderr => 0, output => 'reveal'},
		'git', 'merge-base', "refs/heads/$branch",
		"$theirs/$branch") ? 1 : 0;
}

# }}}
# _illegal_state_refusal - one refusal for every illegal initial state {{{
#
# The stage raises at most one refusal, so the act is named once, the
# closing sentence is said once, and an operator holding a branch of each
# class hears about all of them at the same time.  The three classes come in
# the order the stage asks about them, which is the branch the remote has
# never had, the branch that shares no ancestor with the remote's, and then
# the branch carrying a commit no marker accounts for.  The deploy raises
# the same text in its own form, which is why the act and the closing
# sentence are arguments.
#
# It was named for the two origin classes when it carried only those.  The
# hand commit is not a question about where a branch came from, so the name
# moved to what the three have in common, which is that each is an illegal
# initial state.
sub _illegal_state_refusal {
	my ($action, $outcome, $remote, $local_only, $unrelated, $hand) = @_;
	return sprintf("Refusing to %s.  %s  %s", $action,
		join('  ',
			_local_only_refusal($remote, $local_only),
			_unrelated_refusal($remote, $unrelated),
			_hand_commit_refusal($remote, $hand)),
		$outcome);
}

# }}}
# _local_only_refusal - the text for a branch the remote has never had {{{
#
# One paragraph per branch, so the single-branch case reads exactly as the
# design quotes it and a run with several names them all.  The act and the
# closing sentence belong to _illegal_state_refusal, which frames whichever
# classes the stage found.
sub _local_only_refusal {
	my ($remote, $offenders) = @_;
	return map {
			sprintf(
				"The local branch #C{%s} has no counterpart on #C{%s}.  A ".
				"deployment branch is derived from control and never ".
				"originates locally, so this branch is a legacy checkout or ".
				"was created by hand.  Genesis deletes nothing.  Inspect the ".
				"branch for anything that should live on control and move it ".
				"there through a commit or a pull request, then delete the ".
				"branch with #C{git branch -D %s}, then run ".
				"#C{genesis pipeline-apply} if the environment #C{%s} is meant ".
				"to exist.",
				$_->{branch}, $remote, $_->{branch}, $_->{env})
		} @{$offenders || []};
}

# }}}
# _unrelated_refusal - the text for a branch that shares no ancestor {{{
#
# One paragraph per branch, framed by _illegal_state_refusal like its
# neighbour.
sub _unrelated_refusal {
	my ($remote, $branches) = @_;
	return map {
			sprintf(
				"The local branch #C{%s} shares no ancestor with #C{%s/%s}, ".
				"which #C{pipeline-apply} created.  The marker-only reset ".
				"never applies across unrelated histories, whatever the local ".
				"commits carry, and Genesis deletes nothing.  Inspect the ".
				"local branch for anything that should live on control and ".
				"move it there through a commit or a pull request, then delete ".
				"the local branch with #C{git branch -D %s}, then run ".
				"#C{genesis propagate} again.",
				$_, $remote, $_, $_)
		} @{$branches || []};
}

# }}}
# _hand_commit_refusal - the paragraphs for a branch carrying a hand edit {{{
#
# Names each branch, each commit, and the two ways out with the command for
# each, which is what an illegal initial state calls for.  No flag does the
# operator's half, because the right friction here is to undo by hand.
#
# One block rather than one paragraph per branch, because the opening
# sentence and the indented list are shared and a per-branch block would say
# the opening once for every offender.  The act and the closing sentence
# belong to _illegal_state_refusal, which frames whichever classes the stage
# found.
#
# The counts are the branch's and the list is not.  A branch carrying a
# marker commit beside a hand commit reads as ahead by two over a list of
# one, which is right, because the counts say how the branch stands against
# the remote and the list says what has to be dealt with.  The review that
# found this asked only that it be recorded, so the text is unchanged and
# the distinction is written here for the next reader of it.
sub _hand_commit_refusal {
	my ($remote, $offenders) = @_;
	return () unless @{$offenders || []};

	return sprintf(
		"%s\n\n%s\n\n%s",
		"These branches carry a commit the remote does not have and that ".
		"carries no propagation marker, so it is a hand edit that belongs on ".
		"control.",
		join("\n", map {
			my $branch = $_->{branch};
			map {sprintf('    %s  %s  %s', $branch, $_->{short}, $_->{subject})}
				@{$_->{commits}}
		} @$offenders),
		join('  ', map {
			sprintf(
				"#C{%s} is ahead of #C{%s/%s} by %s and behind it by %s.  Push ".
				"it with #C{git push %s %s} if it is meant, or move the change ".
				"to control and reset the branch with ".
				"#C{git branch -f %s %s/%s} if it is not.",
				$_->{branch}, $remote, $_->{branch},
				_commits($_->{ahead}), _commits($_->{behind}),
				$remote, $_->{branch}, $_->{branch}, $remote, $_->{branch})
		} @$offenders));
}

# }}}
# _commits - "1 commit" or "4 commits", so a count reads as English {{{
sub _commits {
	my ($n) = @_;
	return sprintf('%d commit%s', $n, $n == 1 ? '' : 's');
}

# }}}
1;

# vim: fdm=marker:foldlevel=0:noet
