package Genesis::CI::Report;
# The propagate run's report.  Every word an operator reads about an outcome
# is composed here, and pipeline-status renders the same record through the
# same helpers, so the two outputs cannot disagree about a phrase.  The file
# exists for one rule, which is that nothing is silently omitted.
#
# The report stands on three axes, and every one of them is exhaustive.  Each
# environment in scope carries exactly one outcome, each control commit the
# walk routed to an environment carries one of its own, and each file the
# writer overwrote a hand edit on carries a third.  An environment with
# nothing due reads idempotent rather than being left out, which is the whole
# point of the report: a quiet run and a blocked one have to read differently.
use strict;
use warnings;

use Exporter qw/import/;
use Genesis qw/info warning bug/;

our @EXPORT_OK = qw/
	held_qualifier hold_reason hold_detail note_detail
	render_run render_preview release_command
	ENV_OUTCOMES COMMIT_OUTCOMES FILE_OUTCOME AWAITING_APPLY
/;

# The report's three axes and the outcome words on each.  The enum is
# declared here rather than in the walk, because the walk, the delivery, the
# abort, and the publish all write into one field and a word spelled in
# four places is a word the four drift apart on.
use constant ENV_OUTCOMES => (
	'propagated', 'idempotent', 'failed', 'not attempted',
	'held', 'publish rejected', 'not published',
);
use constant COMMIT_OUTCOMES => ('delivered', 'held');
use constant FILE_OUTCOME    => 'overwrote-hand-edit';

# The qualifier for an environment the pipeline has never been applied to,
# and for one with no deployment branch on either side, which is the same wait
# read off a different absence.  It is declared here because this module owns
# every word an operator reads about an outcome, and held_qualifier is the one
# thing that answers it.  The command that meets the branchless environment
# before the walk has anything to say about it carries on past it without
# writing a word, so the phrase is composed where every other qualifier is and
# is spelled in one place.
use constant AWAITING_APPLY => 'awaiting pipeline-apply';

# The two verbs a preview changes, which are the only words that differ
# between what a run did and what a preview says would happen.  They are
# named rather than spelled where they are wanted, because the environment's
# verb is written in one sub and read in another and a phrase spelled twice
# is a phrase the two spellings drift apart on.
#
# The environment's verb is written into the record by render_preview, since
# the preview is the only thing that knows the run did not happen, and the
# commit's is composed at print time, since nothing writes a per-commit
# outcome until the publish does.
use constant WOULD_PROPAGATE => 'would propagate';
use constant WOULD_DELIVER   => 'would deliver';

# The colour each outcome is printed in, so an operator reads a blocked run
# off the shape of the output before they read a word of it.
my %COLOUR = (
	'propagated'       => 'G',
	'idempotent'       => 'Gi',
	'failed'           => 'R',
	'not attempted'    => 'Y',
	'held'             => 'Y',
	'publish rejected' => 'R',
	'not published'    => 'Y',
	# A preview's propagating environment reads as the run's would, because
	# the shape of the output is what an operator takes a blocked run off
	# and a preview that greyed its good news would read as a blocked one.
	WOULD_PROPAGATE() => 'G',
);

### The words {{{

# hold_reason - one held commit's reason, in the form the design fixes {{{
#
# Publish and outcomes spells these exactly, so that genesis propagate, its
# dry run, and the routing column of genesis pipeline-status can never
# disagree about a word.  The overlap form carries the ancestor's own state
# and the never-certified form carries no such clause, an environment that has
# never deployed being already clear about why.  The frozen form names the
# pull request an operator merges to release the commit, because a number is
# what they act on.
sub hold_reason {
	my ($held) = @_;

	my $reason = $held->{reason} // '';

	return sprintf('held by %s (%s), %s %s',
		$held->{ancestor}, join(', ', @{$held->{ancestor_files} || []}),
		$held->{ancestor}, $held->{ancestor_state})
		if $reason eq 'ancestor-overlap';

	if ($reason eq 'ancestor-uncertified') {
		# An ancestor the run could not read at all is neither certified nor
		# uncertified, and saying it had never certified a commit would be
		# stating something no record said.
		return sprintf('held by %s, which could not be read', $held->{ancestor})
			if ($held->{ancestor_state} // '') eq 'unreadable';
		return sprintf('held by %s, which has never certified a commit',
			$held->{ancestor});
	}

	# The gate's form carries the trailer's own text and no held prefix,
	# because the gate is a step somebody has to take rather than a state
	# the pipeline works its own way out of.
	if ($reason eq 'gate-ahead') {
		my $why = $held->{gate_reason};
		return defined $why && length $why
			? sprintf('gate: %s', $why)
			: 'gate';
	}

	return sprintf('held behind control@%s',
		substr($held->{behind}, 0, 7)) if $reason eq 'behind-held-commit';

	# The environment's own hold is what holds this commit, and what an
	# operator has to do about it is the reason somebody wrote on the record,
	# so the line carries that rather than the word on-hold.
	return sprintf('held (%s)', $held->{hold_reason})
		if $reason eq 'on-hold' && defined $held->{hold_reason};

	# An approved pull request is frozen, so what holds this commit is the
	# merge nobody has made yet, and the number is what an operator acts on.
	# The enum already carries the reason and this is its wording.
	#
	# An entry carrying the reason and no number falls through to the bare
	# wording at the foot of the sub, which reads held (awaiting-merge),
	# rather than printing an empty number under a warning.  Nothing in the
	# tree writes one: Genesis::CI::PullRequest::freeze is the only producer
	# of this reason and it always writes the pull request's number.
	return sprintf('awaiting merge (#%d)', $held->{number})
		if $reason eq 'awaiting-merge' && defined $held->{number};

	return sprintf('held (%s)', $reason);
}

# }}}
# held_qualifier - what one held environment waits for, or undef {{{
#
# The qualifier, which says what the environment waits for rather than why
# any one commit is held.  An environment with no deployment branch on either
# side waits for the apply that cuts one, one with a hold standing against it
# waits for somebody to clear it, one the pipeline was never applied to waits
# for that command, one whose environment the run could not read has failed
# instead, one whose pull request a reviewer approved waits for that merge and
# for nothing else, and one holding commits behind an ancestor waits for that
# ancestor to certify the commit it has not deployed.  They are answered in
# that order.
#
# It answers the qualifier alone and not the whole phrase, because the bare
# enum word stands in the record's outcome and the qualifier stands beside it
# in outcome_detail, and the renderer reads the two back into one line.  So
# the word held is written once, where the outcome is decided.
sub held_qualifier {
	my ($record) = @_;

	# An environment the pre-flight found no branch for on either side is
	# waiting for the one command that cuts one.  The walk reads nothing else
	# about it, so its certified state is never filled in, and that absence is
	# what says which environment this is.  It is composed here rather than by
	# the command that meets it, so the run, the preview, and pipeline-status
	# read one phrase from one place.
	#
	# It stands ahead of the hold below safely, because the walk fills the
	# certified state for every environment it reads at all and applies a hold
	# only after it has, so no record arrives here with a hold standing and no
	# certified state for this to answer over.
	return AWAITING_APPLY unless defined $record->{certified};

	# A hold is a decision somebody made for a reason the pipeline cannot
	# see, and only a human clears it, so it outranks whatever the commits
	# underneath it happen to be waiting for.
	#
	# It stands ahead of the never-applied answer below as well.  Both states
	# are read for every environment, so an environment can be in both at
	# once and the two commands would rank them apart if either ranked them
	# for itself.  The hold wins, because the apply is a command the operator
	# may run at once and the hold is a decision standing in front of it.  An
	# environment that reads as awaiting the apply while a hold stands sends
	# them to a command that would change nothing.  Clearing the hold leaves
	# the apply as what the environment waits for, and hold_detail says
	# meanwhile what the hold is holding.
	return sprintf('needs clearing (%s)',
		$record->{hold}{reason} // 'no reason given')
		if $record->{hold};

	# The same wait, in one wording for the two states that share it.  An
	# environment whose record carries no certified commit waits for the
	# apply to write one, and an environment with no deployment branch on
	# either side waits for the apply to cut it.  Both are answered here so
	# that the run and genesis pipeline-status cannot word the wait apart.
	my $certified = $record->{certified} // {};
	my $state     = $certified->{state} // '';
	return AWAITING_APPLY
		if $state eq 'never-applied' || $state eq 'no-branch';

	my ($first) = @{$record->{held} || []};
	return undef unless $first;

	# The same fact on the environment axis.  An environment whose pull
	# request is approved waits for the merge rather than for an ancestor to
	# certify anything, so it outranks the ancestor wording below.
	#
	# The entry is picked out by its reason and not off the front of the
	# list, because the walk sends every commit from the first hold backwards
	# to held, so an environment with a gate or an ancestor hold in range
	# arrives here with that list already full and the freeze's own entries
	# appended behind it.  Reading the front would then name a deployment and
	# send an operator to certify something, while what releases the
	# environment is the merge nobody has made.
	#
	# An entry carrying the reason and no number falls through to the wording
	# below rather than printing an empty number under a warning.  Nothing in
	# the tree writes one: Genesis::CI::PullRequest::freeze is the only
	# producer of this reason and it always writes the pull request's number.
	my ($frozen) = grep {($_->{reason} // '') eq 'awaiting-merge'}
		@{$record->{held}};
	return sprintf('awaiting merge (#%d)', $frozen->{number})
		if $frozen && defined $frozen->{number};

	# The environment named is whoever has to certify, which is the ancestor
	# where an ancestor holds the commit and the environment itself where a
	# gate does, and the commit named is the one that certification has to
	# reach, which is the gate itself rather than the commit it holds.
	return sprintf('awaiting deployment (%s at control@%s)',
		$first->{ancestor} // $record->{env},
		substr($first->{gate} // $first->{control_commit}, 0, 7));
}

# }}}
# hold_detail - what the standing hold is holding, in three wordings {{{
#
# A hold outranks idempotent, so an environment with one standing never
# reads as though it were fine, and this is the line that says which of three
# situations it is in.  A known number of commits are waiting on the hold
# itself, or something else is holding commits and the hold stands over them,
# or nothing at all is waiting.
#
# The count is of the commits the hold itself took, and not of everything
# held, because a commit a gate or an ancestor had already stopped is
# reported under that reason and counting it here would name it twice and
# send the operator to the wrong command.
#
# The nothing-due wording is answered only where nothing is held either.
# The report prints this line directly above the commit lines, so an
# environment whose commits a gate is holding would otherwise read that
# nothing is due and then read the commits that are, which is the one thing
# the line exists to stop.
#
# Every one of the three ends with the release command and with who set the
# hold and when, so the run's report, genesis pipeline-status, and the deploy
# name one reason, one person, one time, and one command.  That is what makes
# this the one composer of a hold's detail line and the reason no caller
# spells any part of the sentence for itself.
sub hold_detail {
	my ($record) = @_;

	my $hold = $record->{hold} or return undef;

	# Every reader of a hold names the one command that clears it, and
	# names who set it and when.  The clause is composed here rather than
	# beside each of the three callers, because a sentence spelled in three
	# places is a sentence the three spellings drift apart on.  Its test
	# quotes the first of the wordings with this clause on the end of it.
	#
	# The three identity fields are the record's own.  A hold carries four
	# fields, which are the reason, the user, the hostname, and the time,
	# and a record older than those four can be missing any of them, so
	# each is named as unrecorded rather than left to print as an empty
	# gap the reader has to guess at.
	# In backticks, because it stands mid-sentence and every reader of that
	# sentence is already printing it inside a colour span of its own.  The
	# three readers are the run's report, the preview, and pipeline-status.
	my $release = sprintf('`%s`', release_command($record->{env}));
	my $by = sprintf('held by %s@%s at %s',
		$hold->{user}     // 'an unrecorded user',
		$hold->{hostname} // 'an unrecorded host',
		$hold->{at}       // 'an unrecorded time');

	my @held = @{$record->{held} || []};
	my $blocked = grep {($_->{reason} // '') eq 'on-hold'} @held;

	return sprintf(
		'%d commit%s %s blocked until this hold is released with %s, %s',
		$blocked, $blocked == 1 ? '' : 's', $blocked == 1 ? 'is' : 'are',
		$release, $by)
		if $blocked;

	return sprintf(
		'nothing is due now, and anything that becomes due stays blocked '.
		'until this hold is released with %s, %s', $release, $by)
		unless @held;

	# Everything held here is held for a reason of its own, and the hold
	# stands over all of it, so the line says both, because clearing what
	# those commits wait for releases nothing while the hold is still
	# standing.
	return sprintf(
		'%d commit%s %s blocked for %s own, and %s blocked while this hold '.
		'stands, which %s clears, %s',
		scalar(@held), @held == 1 ? '' : 's',
		@held == 1 ? 'is' : 'are',
		@held == 1 ? 'a reason of its' : 'reasons of their',
		@held == 1 ? 'stays' : 'stay',
		$release, $by);
}

# }}}
# note_detail - add one qualifier to an environment's outcome_detail {{{
#
# The bare outcome word goes in outcome and everything qualifying it in
# outcome_detail, and more than one writer has something to say there on one
# run.  The delivery writes what the rebuild discarded, and the publish writes
# what the remote made of the push, and both land on one record.  The
# qualifiers are appended rather than assigned, so a run with two of them says
# both rather than dropping whichever was written first.
#
# It lives here rather than beside either writer, because render_run is what
# reads the field and a rule about how the field is filled belongs next to the
# thing that prints it.
sub note_detail {
	my ($record, $line) = @_;
	return $record unless defined $line && length $line;
	$record->{outcome_detail} = join('; ',
		grep {defined && length} $record->{outcome_detail}, $line);
	return $record;
}

# }}}
# }}}
### The report {{{

# render_run - the run's report, one block per environment {{{
#
# Every environment in scope gets exactly one outcome line, every routed
# control commit beneath it gets one of its own, and every overwritten hand
# edit gets a third.  An environment with nothing due reads idempotent rather
# than being left out, which is the whole point of the report.
#
# The default is settled here rather than in the walk.  The walk's record
# is computed from durable state alone and leaves the outcome null, so where
# a hold stands the renderer reads the qualifier that says what the
# environment waits for, and where nothing stands at all it reads idempotent.
# One line of code composes the held phrase for the run and for the preview
# alike, which is the whole reason this module exists rather than each output
# spelling the words itself.
#
# outcomes_only is the abort's shape.  A run that ended early published
# nothing, so the commit axis has nothing true to say and printing a pending
# commit under it would name a delivery that never happened.
#
# preview is what L</render_preview> hands down, and it does two things.  It
# lets the guard below take the one word a preview adds to the environment
# axis, and it turns the commit axis's own verb over.  Everything else reads
# the same either way, because a preview differs from a run in two verbs and
# in nothing at all besides.
sub render_run {
	my ($record, %opts) = @_;

	my $git     = $opts{git};
	my $preview = $opts{preview} ? 1 : 0;
	# The publish confirmation already named every delivered file.
	my $files   = $opts{files} // 1;
	my %known   = map {$_ => 1} ENV_OUTCOMES;
	$known{+WOULD_PROPAGATE} = 1 if $preview;

	info "";
	for my $env (@{$record->{environments} || []}) {
		_settle($env);
		bug("Genesis::CI::Report::render_run was handed the outcome '%s' for ".
			"%s, which is not one of the outcome words", $env->{outcome},
			$env->{env}) unless $known{$env->{outcome}};

		my $colour = $COLOUR{$env->{outcome}} // 'Y';
		info "  #%s{%s}: %s", $colour, $env->{env},
			join(', ', grep {defined && length}
				$env->{outcome}, $env->{outcome_detail});

		# The label is coloured and the message is not.  csprintf tolerates
		# one level of balanced braces inside a colour span, and an
		# unbalanced brace in a YAML reader's complaint ends the span early
		# and moves the characters after it, so the operator reads a message
		# that is not the one the reader wrote.
		info "    #R{error}: %s", $env->{error} if $env->{error};
		next if $opts{outcomes_only};

		# The sentence carries the release command itself now, so no second
		# line beside it says the same thing in the report's own words.
		#
		# It goes inside the colour span, where the error line above keeps
		# its message outside one.  csprintf formats first and colours the
		# result, so an argument substituted into a span is inside that span
		# however the call is written, and the span is safe here only
		# because nothing in the sentence is text an operator typed.  The
		# reason somebody wrote stands in the qualifier above; what this
		# composes is a count, a command, a username, and a host, and none
		# of those carries the unbalanced brace that would end the span
		# early and move the characters after it.
		my $detail = hold_detail($env);
		info "    #Y{%s}", $detail if defined $detail && length $detail;

		# A trailer's hold goes after the delivery, so an environment that
		# took one on this run reads as delivered with one line saying so
		# beneath it.  It is not held_qualifier's held, needs clearing,
		# which is what the next run reads off the record this one wrote.
		# A report says what this run did, and this run delivered.
		#
		# This one keeps a release line of its own, because the sentence
		# above it is about a hold the run found standing and this is about
		# a hold the run has just set, and an operator meeting the second
		# has been told nothing yet about the command that clears it.
		if ($env->{hold_set}) {
			info "    #Y{a hold was set by the commit just delivered}: %s",
				$env->{hold_set};
			info "    Release it with #C{%s}", release_command($env->{env});
		}

		# The commit axis, in control order, which is what the environment
		# received first and then what it is holding behind it.
		for my $pending (@{$env->{pending} || []}) {
			# The subject is quoted, and a delivered commit prints no word,
			# its environment's line already saying so; the enum is
			# still asked, so an unknown word is still refused.
			my $word = _commit_word($pending->{outcome}, $preview);
			$word = '' if $word eq 'delivered' || $word eq WOULD_DELIVER;
			info "    #Gi{control\@%s} \"%s\"%s",
				substr($pending->{control_commit}, 0, 7),
				$pending->{subject},
				length($word) ? "  #Y{$word}" : '';
			_render_rides($pending);
			# A path the branch did not hold is an addition, as git spells it.
			if ($files) {
				my %added = map {$_ => 1} @{$pending->{added} || []};
				info "      %s %s", ($added{$_} ? '#C{A}' : '#G{M}'), (_paths($git, [$_]))[0]
					for @{$pending->{delivered} || []};
				info "      #R{D} %s", $_ for _paths($git, $pending->{removed});
			}

			# An overwrite is never silent, and it is named per file, because
			# the branch was carrying a hand edit that the mirror has just
			# taken back off it.  It is the report's third axis rather than a
			# warning beside it, since a warning is not an outcome and the
			# report records one per file.
			info "      #Y{%s} %s", FILE_OUTCOME, $_
				for _paths($git, $pending->{overwrote});
		}
		for my $held (@{$env->{held} || []}) {
			info "    #Yi{control\@%s} \"%s\"  #Y{%s}",
				substr($held->{control_commit}, 0, 7), $held->{subject},
				_commit_word($held->{outcome} // 'held', $preview);
			_render_rides($held);
			info "      #Y{H} %s", hold_reason($held);
		}
	}

	return 1;
}

# }}}
# _render_rides - the commits whose sets could not be read, riding along {{{
sub _render_rides {
	my ($entry) = @_;
	# A first delivery is the files that apply to the environment, as
	# control holds them at the commit.  The number is of the files the
	# delivery wrote, or would; one that is held has delivered none, and
	# no number is given for it.
	if ($entry->{squashed}) {
		my $files = $entry->{delivered} ? scalar(@{$entry->{delivered}}) : undef;
		my $one = defined $files && $files == 1;
		info "      #Ci{first delivery:} the %s that appl%s to it, as control holds %s here",
			defined $files ? sprintf('%d file%s', $files, $one ? '' : 's') : 'files',
			$one ? 'ies' : 'y', $one ? 'it' : 'them';
	}
	info "      #Yi{with control\@%s} \"%s\": its set could not be read at that ".
	     "commit, so it rides with this one (%s)",
		substr($_->{control_commit}, 0, 7), $_->{subject}, $_->{reason}
		for @{$entry->{rides} || []};
}

# }}}
# render_preview - the preview's report, which is the run's own {{{
#
# --dry-run is the only preview, and it reports, per environment and per
# control commit, the files that would land and whether each commit would be
# delivered or held and why, and writes nothing.  It is the same record and
# the same renderer the run uses, because two renderers drift and the held
# forms have to read word for word as pipeline-status's do.
#
# One verb is written here rather than composed by the renderer.  An
# environment with commits due would have propagated had this been a run, and
# the preview is the only thing that knows it was not, so the word goes in
# where that is known.  The rest is left to render_run, because a hold that
# stands and an environment with nothing at all to show are both settled
# out of the record there, so the run and the preview say those words in one
# place.
sub render_preview {
	my ($record, %opts) = @_;

	# Said before a line of the report, because an operator who reads the
	# report first and the banner afterwards has already believed it.
	info "\n#Yi{This is a preview.  Nothing will be written.}";

	# Said under the banner and above the first environment, because a
	# caveat printed beneath the whole report is one the operator reads
	# after they have already believed the report.
	preview_warnings($record);

	for my $env (@{$record->{environments} || []}) {
		$env->{outcome} //= WOULD_PROPAGATE if @{$env->{pending} || []};
	}

	return render_run($record, %opts, preview => 1);
}

# }}}
# preview_warnings - the three cases a preview's answer rests on {{{
#
# The preview carries two loud warnings, because in each case its answer
# rests on something the preview deliberately did not do.  A control branch
# that is ahead of its remote is refused by a real run until it has been
# pushed, and a deployment branch whose local commits all carry a marker is
# reset to the remote by the pre-flight before the walk begins.
#
# A third stands beside them, which is a deployment branch merely behind its
# remote, fast-forwarded by the pre-flight before the walk begins.  The rule
# that gives the preview its warnings names the first two and not this one,
# and it is said here all the same, because it rests on the same kind of move
# the other two rest on and an operator who met it above the banner had not
# yet been told they were reading a preview.
#
# The warnings are read off the record rather than worked out here, counts
# and all.  The run has already asked git both questions, once to decide
# whether to refuse and once to decide whether to reset, and a renderer that
# asked them again would be a second reader of a fact the run has settled.
#
# Each caveat names how many commits it is about, and the number governs the
# noun and the verb, because the only other place either count is said is the
# pre-flight's event line, which stands above the banner where an operator has
# not yet been told they are reading a preview.
#
# No warning says anything about the files the report goes on to name.
# A preview threads each delivery's tree forward into the next, so the file
# lists are true of the branch as the reset would leave it, and a caveat over
# them would teach an operator to distrust a correct answer.
sub preview_warnings {
	my ($record) = @_;

	for my $caveat (@{$record->{warnings} || []}) {
		my $kind = $caveat->{kind} // '';

		if ($kind eq 'unpushed-control') {
			my $n = $caveat->{commits} // 1;
			warning(
				"#Y{This preview assumes %s on }#C{%s}#Y{ %s pushed.}\n".
				"It is ahead of #C{%s/%s}, and a real run refuses to propagate ".
				"until you push %s, so what follows is what would happen once ".
				"you have.",
				$n == 1 ? 'the commit' : sprintf('the %d commits', $n),
				$caveat->{branch},
				$n == 1 ? 'is' : 'are',
				$caveat->{remote}, $caveat->{branch},
				$n == 1 ? 'it' : 'them'
			);
			next;
		}

		if ($kind eq 'unmoved-branch') {
			my $n = $caveat->{commits} // 1;
			warning(
				"#Y{This preview assumes }#C{%s}#Y{ is fast-forwarded first.}\n".
				"It is behind #C{%s/%s} by %s, and a real run moves it up ".
				"to that branch before it walks, so what follows is what ".
				"would happen once that move has been made.",
				$caveat->{branch},
				$caveat->{remote}, $caveat->{branch},
				$n == 1 ? 'a commit' : sprintf('%d commits', $n)
			);
			next;
		}

		if ($kind eq 'unreset-branch') {
			warning(
				"#Y{This preview assumes }#C{%s}#Y{ is reset first.}\n".
				"A real run resets it to #C{%s/%s} before it walks, ".
				"discarding %s, so what follows is what would happen once ".
				"that reset has run.",
				$caveat->{branch}, $caveat->{remote}, $caveat->{branch},
				_commits($caveat->{commits} // 1)
			);
			next;
		}

		if ($kind eq 'uncreated-branch') {
			warning(
				"#Y{This preview assumes }#C{%s}#Y{ is created first.}\n".
				"This clone does not have it yet, and a real run creates it ".
				"from #C{%s/%s} before it walks, so what follows is what would ".
				"happen once it has.",
				$caveat->{branch}, $caveat->{remote}, $caveat->{branch}
			);
			next;
		}

		bug("Genesis::CI::Report::preview_warnings was handed the warning ".
			"'%s', which is none of the four kinds a record may carry",
			$kind);
	}

	return 1;
}

# }}}
# }}}
### Internals {{{

# _settle - fill the outcome the record left null {{{
#
# A hold that stands writes the bare word held with its qualifier beside
# it, and an environment with nothing at all to show writes idempotent.
# Everything else was decided by whoever knew, which is the walk for a
# failure and the run for a delivery.
#
# The qualifier is assigned here rather than appended through note_detail,
# and that is right, because nothing an environment reaching this sub can be
# carrying was written into the field already.  The one writer that appends
# before the report runs is the pull request arm's discard region, and an
# environment that reaches it has an outcome by the time the arm returns,
# while a freeze returns above the discard region and writes nothing there at
# all.
sub _settle {
	my ($env) = @_;

	return $env if defined $env->{outcome};

	if (my $qualifier = held_qualifier($env)) {
		$env->{outcome}        = 'held';
		$env->{outcome_detail} = $qualifier;
	} else {
		$env->{outcome} = 'idempotent';
	}
	return $env;
}

# }}}
# _commit_word - one routed commit's outcome, checked against the enum {{{
#
# The commit axis reads its words out of COMMIT_OUTCOMES the way the
# environment axis reads its own out of ENV_OUTCOMES, so the enum is
# load-bearing on all three axes rather than on one of them.  A word from
# outside it is a defect in whoever wrote the record, and the guard says so by
# name rather than printing it.
#
# A preview writes no per-commit outcome, because nothing was published, and
# what it says of a routed commit is the verb for the delivery it would have
# made.  So a commit with no word at all reads would deliver under a preview,
# and the enum's own word reads the same way where the record carries one.
#
# Under a run a commit with no word is one that went nowhere, and the axis
# says nothing about it.  Genesis::CI::Publish::_mark_delivered writes
# delivered onto the commits of an environment the remote took and leaves a
# refused environment's commits alone, so the default this sub's caller used
# to carry called those commits delivered under an environment reading publish
# rejected.  The held axis keeps a default of its own, because every commit
# under held is held by definition and nothing writes that word per commit.
sub _commit_word {
	my ($outcome, $preview) = @_;

	return WOULD_DELIVER if $preview && !defined $outcome;
	return '' unless defined $outcome;

	my %known = map {$_ => 1} COMMIT_OUTCOMES;
	bug("Genesis::CI::Report::render_run was handed the commit outcome ".
		"'%s', which is not one of the outcome words", $outcome)
		unless $known{$outcome};

	return WOULD_DELIVER if $preview && $outcome eq 'delivered';
	return $outcome;
}

# }}}
# _commits - a count of commits with the noun agreeing {{{
#
# Genesis::CI::Preflight carries the same three lines for its refusals and its
# event lines.  The shape is mirrored rather than shared, because the one that
# is there is private to that module and a renderer reaching across for it
# would be reading another stage's internals to print a noun.
sub _commits {
	my ($n) = @_;

	return sprintf('%d commit%s', $n, $n == 1 ? '' : 's');
}

# }}}
# release_command - the one command that clears a hold on an environment {{{
#
# The command is composed here and nowhere else, because a command
# spelled in two places is a command the two spellings drift apart on.  The
# callers dress it differently, hold_detail in backticks because it sits
# inside a sentence every one of its three readers already prints in a
# colour span, and render_run in the colour every command this report names
# takes, and what they share is the words.
#
# The placeholder answers a record with no environment on it, which is a
# record nothing in the tree builds, because the walk keys every record it
# makes on the environment's name. It is here so that such a record prints
# something an operator can see is wrong rather than a command with a gap
# in it.
sub release_command {
	my ($env_name) = @_;

	return sprintf('genesis %s pipeline-release', $env_name // '<env>');
}

# }}}
# _paths - one delivery's paths as the operator wrote them {{{
#
# The writer records repository paths, which carry the deployment root a
# repository may have been laid out under, and an operator reads the paths
# they committed.  A caller with no git handle gets them as they stand.
sub _paths {
	my ($git, $paths) = @_;

	return () unless $paths && @$paths;
	return $git ? $git->unprefixed(@$paths) : @$paths;
}

# }}}
# }}}

1;
# vim: fdm=marker:foldlevel=0:noet
