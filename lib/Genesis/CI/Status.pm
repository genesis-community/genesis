package Genesis::CI::Status;
# The pipeline-status read model.  One canonical record for the deployment
# root the command runs in, computed from the walk the propagate run uses,
# rendered either as the indented tree or as the JSON --json emits.  It moves
# no branch and writes nothing to vault.  The refresh it does by default
# materialises local refs the remote already holds, and it hands its events
# to the caller rather than printing them.
use strict;
use warnings;

use Exporter qw/import/;
use JSON::PP ();

use Genesis;
use Genesis::Term qw/csprintf/;
# The one refusal code this module has to tell apart, which is what says
# whether GitHub itself went quiet or the settings for reaching it are
# missing, and the two get different words.
use Genesis::Exit qw/UNAVAILABLE TEMPFAIL/;
use Genesis::CI::Walk ();
use Genesis::CI::Preflight ();
# Genesis::CI::Report owns every word an operator reads about an outcome, so
# the held qualifier, the per-commit hold reason, and the standing hold's own
# detail are rendered by the same three subs the propagation run's own report
# calls rather than by a second set here, which is the one thing that could
# make the two commands disagree about a phrase.
use Genesis::CI::Report qw/held_qualifier hold_reason hold_detail/;
# Genesis::CI::PullRequest owns every decision the run makes about a pull
# request, so the client, the state read, the copy onto the record, and the
# approved arm are asked of it here rather than written a second time.
use Genesis::CI::PullRequest ();
# Genesis::CI::Marker owns the marker's vocabulary, so the snapshot reader
# below asks it which control commits a message names rather than spelling the
# prefix a second time.
use Genesis::CI::Marker ();
use Service::Git;
use Service::Git::Session ();

our @EXPORT_OK = qw/status_records render_tree render_json/;

# The word every cell resting on a refresh carries where the operator asked
# for none, which Refresh and divergence owns and which the marking of the
# stale report writes onto the record.
use constant UNVERIFIABLE => 'unverifiable';

# The five classes a row can read as, each mapped to markup Genesis::Term
# already has, so the renderer emits no escape sequence of its own.
our %CLASS_MARKUP = (
	settled   => 'G',
	in_flight => 'Y',
	on_ice    => 'B',
	wrong     => 'R',
	inert     => 'K',
);

our %CLASS_GLYPH = (
	settled   => '+',
	in_flight => '!',
	on_ice    => 'O',
	wrong     => '-',
	inert     => '*',
);

# Worst first, so the row's glyph and name take the class an operator should
# look at before reading a phrase.
our @CLASS_ORDER = qw/wrong on_ice in_flight settled inert/;

# status_records - the canonical record for one deployment root {{{
#
# The record has a fixed shape, and a command runs in one deployment root, so
# there is one record and the caller renders it.  The walk decides the routing
# and the certification, and the command renders what it hands back.
sub status_records {
	my ($top, %opts) = @_;
	my $git     = $opts{git} // Service::Git->new('.');
	my $refresh = exists $opts{refresh} ? $opts{refresh} : 1;

	my $refreshed = $refresh
		? _read_remote($top, $git, on_events => $opts{on_events})
		: undef;

	# An applied record standing while pipeline.enabled is false means the
	# configuration disowns a pipeline that is still live, still watching its
	# branches, and still deploying, and every pipeline command refuses it,
	# this one included (D64, T287).  Whether it is enabled is the shape's to
	# say, so it is asked here, once the read above has pointed the shape at
	# R's control, and not of a T the clone may not have refreshed (D112).
	Genesis::CI::Preflight::assert_not_disowned($top,
		command => 'pipeline-status');

	# The status reports every state and resolves none, so a diverged control
	# is a line in the report rather than a refusal, and the one answer that
	# leaves the command nothing to read is still refused.
	my $control = Genesis::CI::Preflight::require_control($top, $git,
		refreshed     => $refreshed,
		command       => 'pipeline-status',
		unverifiable  => $refresh ? 0 : 1,
		on_divergence => 'report');

	# The events the control check raised, handed to the caller the moment
	# they exist rather than on the record at the end.  The refresh creates
	# the local control ref from the remote where this clone lacks it, which
	# moves a ref the operator did not, and a walk that refuses below would
	# otherwise end the command with that move unaccounted for.  They go to
	# the caller rather than to a terminal, because this module computes a
	# record and one that wrote to a terminal mid-computation would be no use
	# to a caller that wanted the record alone.
	#
	# The stage's own event lines are not raised, because it moves no branch
	# for this caller and a line reading "fast-forwarded" over a branch that
	# stands where it stood would be an account of a write nobody made.  What
	# those branches are is in the record's divergence cell.
	$opts{on_events}->(@{$control->{events}})
		if $opts{on_events} && @{$control->{events}};

	# The stage is asked read-only, because this command reports and writes
	# nothing.  A branch the stage would have reset or fast-forwarded keeps
	# its own ref and carries the ref a real run would have moved it to,
	# which is the ref this report should be reading, and no caveat about a
	# preview is said, because nobody is about to make a run.
	my $initial = Genesis::CI::Preflight::initial_state($top, $git,
		envs      => [$top->pipeline_env_names],
		command   => 'pipeline-status',
		refreshed => $refreshed // 0,
		control   => $control,
		read_only => 1);

	# The scope, composed here through the walk's own reader and handed to
	# the walk below, so the pull request branch this report asks GitHub
	# about is the branch the walk matches and the branch a run would open.
	# One composition answers both, so the two cannot disagree about a name
	# and the walk composes no scope of its own.  The topology behind it is
	# still built more than once a run, since pipeline_env_names above asks
	# for it too and Genesis::Top::pipeline_topology memoises none of that
	# work, and that is a cost for whoever takes the reader on next.
	my @composed = Genesis::CI::Walk::scope_for($top, scope => $opts{scope});
	my ($github, $pr_state_of) = _pull_request_state($top, $composed[0]);

	my $record = Genesis::CI::Walk::plan($top,
		git       => $git,
		branches  => $initial->{branches},
		composed  => \@composed,
		refreshed => $refresh ? 1 : 0,
		# One control for everything this report reads, the one the shape
		# was read at, and every environment loaded from its tree rather
		# than the working tree (D112; D115, noted 2026-10-07).
		from_control => 1,
		# The walk makes the squash recovery for itself out of these two.
		# A deployment branch whose pull request went in as a squash carries
		# no marker of its own, and the merged pull request in the answer
		# read above is the only thing that still says which control commit
		# it received.  The propagate run hands the walk the same pair, so a
		# branch like that reads caught up in both commands rather than
		# reading as though the whole of control were due in this one.
		github    => $github,
		state_of  => $pr_state_of,
		# The walk's own refusals close by saying what was written, which is
		# the account a run owes and no account at all to somebody who asked
		# for a report.  This caller writes nothing and has nothing to
		# report, so it says that instead.
		outcome   => 'No report was produced.',
	);

	# The walk writes the flag as a number, so it is made the encoder's own
	# boolean here and the marking below writes the same kind.  --json then
	# emits one shape for the field whichever form of the command wrote the
	# record, which is what every fixed field has to do.
	$record->{refreshed} = $record->{refreshed} ? JSON::PP::true : JSON::PP::false;

	# The control commit the topology was read at, and where the local control
	# branch stands against it, so an operator standing on an unpublished
	# change to the shape reads that it is not in effect (D112).  The standing
	# is the divergence the control check above already read.
	$record->{control}{shape_commit} = $top->shape_commit // $record->{control}{commit};
	$record->{control}{local}        = $control->{divergence};

	# What the API answered, carried onto the walk's own records through the
	# arm's own writer, so the column below and the run's report read one
	# answer about one pull request.  An environment the read said nothing
	# about keeps the branch the walk seeded and nothing else, and the column
	# falls back to the proposed record for it.
	for my $row (@{$record->{environments}}) {
		next unless $row->{pr};
		my $state = $pr_state_of->{$row->{env}} or next;
		Genesis::CI::PullRequest::carry_state($row, $state);

		# The approved arm is taken from the sub the run takes it from rather
		# than decided again here, so the report and the run cannot disagree
		# about what an approved pull request does to an environment.  It
		# touches nothing outside the record: the due commits move to held
		# under the awaiting-merge reason held_qualifier reads, which is the
		# wait the operator acts on and the one this row has to show.
		Genesis::CI::PullRequest::freeze($row, $row->{pending})
			if ($row->{pr}{state} // '') eq 'approved'
			&& @{$row->{pending} || []};
	}

	# Staleness is asked through the one query Genesis::Top gives it, so
	# the deploy pre-flight, the propagate pre-flight, and this command
	# cannot disagree about whether the pipeline is stale.  The query answers
	# an arrayref of env and reason pairs, and the reasons are its own two
	# words rather than any filename, so the two lists below run in step and
	# the renderer reads the pair at one index.
	#
	# The query diffs the applied commit against control, and git refuses a
	# diff against an object this clone does not have, so a clone that never
	# fetched the commit the pipeline was applied from ended the whole report
	# on that refusal.  A command that reports and resolves nothing says what
	# it cannot read instead: the three fields are left null, which is one
	# more reading than a boolean carries, and both renderers say the
	# staleness is unverifiable.
	if (my $applied = $record->{applied}) {
		if ($git->holds_commit($applied->{control_commit})) {
			# An environment whose records the query could not read keeps its
			# row and says why on it.  The staleness is then only known where
			# another environment already makes the pipeline stale; otherwise
			# it is left null, since "not stale" would answer for a record
			# nobody read.
			my %row = map {($_->{env} => $_)} @{$record->{environments} || []};
			my @unread;
			my $changes = $top->pipeline_staleness($git, unread => sub {
				my ($name, $why) = @_;
				push @unread, $name;
				my $row = $row{$name} or return;
				return if $row->{error};
				$row->{error}     = Genesis::CI::Walk::_load_error($why);
				$row->{exit_code} = Genesis::CI::Walk::_error_code($why);
				$row->{reading}   = undef;
			});
			$applied->{stale}         = @$changes ? JSON::PP::true
			                          : @unread   ? undef : JSON::PP::false;
			$applied->{stale_envs}    = [map {$_->{env}} @$changes];
			$applied->{stale_because} = [map {$_->{reason}} @$changes];
			$applied->{stale_unread}  = \@unread;
		}
	}

	# The walk leaves drifted null for this command to fill, and the fill
	# reads git off the branch the walk already named.  The ref is the one
	# the walk routed from, which under this command is the ref a real run
	# would have moved the branch to wherever the stage held its move back,
	# so the snapshot the drift is measured against is the snapshot every
	# other column of the row was read from.
	for my $row (@{$record->{environments}}) {
		# Every row carries the seed annotation, false where the row is not
		# a pending one and false where there was no branch to count it
		# over, so --json emits one shape for the field whatever the row
		# reads and no consumer meets the key missing.  It is set before the
		# two exits below for that reason.
		$row->{seeded} = JSON::PP::false;

		next if $row->{error};
		my $settled = $initial->{branches}{$row->{env}} or next;

		# The ref the walk routed this environment from, which under this
		# command is the ref a real run would have moved the branch to
		# wherever the stage held its move back.  Both fills read it, so the
		# snapshot the drift is measured against and the history the seed is
		# counted over are the ones every other column of the row was read
		# from.
		my $ref = $settled->{assumed} // $settled->{branch};
		$row->{drifted} = drift_for($git, $ref);

		# The seed is an annotation on the pending reading rather than a
		# fifth reading of its own, so only a pending row is asked and every
		# other row costs nothing, which is a whole git process and a list of
		# fifty commits.  It is written as the encoder's own boolean, as the
		# walk's manual marker is, so --json emits one shape for the field
		# whatever the row reads.
		$row->{seeded} = (($row->{reading} // '') eq 'pending-deploy'
			&& _seeded($git, $ref)) ? JSON::PP::true : JSON::PP::false;
	}

	$record->{breaches} = [unfetchable_markers($git, $record)];

	# Last, so that everything the record carries has been filled before the
	# stale form goes over it.
	$record = _mark_unverifiable($record) unless $refresh;

	return $record;
}

# }}}
# _read_remote - read R once into T, creating nothing {{{
#
# The status reads R into a namespace of its own, takes the shape from R's
# control there, and brings control and the deployment branches into T in one
# step, which removes the namespace; it creates no local branch and takes no
# lock (D115, noted 2026-10-11).  Where a live propagate holds the lock, it
# leaves T to that run and says so.  A remote it cannot reach is refused at
# TEMPFAIL, naming --no-refresh as the way to report from what T holds.
sub _read_remote {
	my ($top, $git, %opts) = @_;

	# A propagate in this clone has just read R into T and may be moving
	# local branches now, so the status leaves T to it and says so, rather
	# than contending with it for a ref.
	if (my $holder = Service::Git::Session->lock_holder($git)) {
		$opts{on_events}->(sprintf(
			"a propagate is in progress (process %s: %s), so T is read as it ".
			"left it, and local branches may be mid-delivery",
			$holder->{pid}, $holder->{command} // 'genesis propagate'))
			if $opts{on_events};
		return {ok => 1, kind => 'success', fetched => [], created => [],
		        absent => []};
	}

	$git->sweep_status_snapshots;

	my $remote  = $top->source_control_remote;
	my $control = $top->control_branch;
	my $ns      = "refs/genesis/preflight/status-$$/$remote";
	my $read    = $git->snapshot_remote(remote => $remote, namespace => $ns,
		branches => [$control], globs => ['*/' . $top->type]);

	unless ($read->{ok}) {
		my $because = $read->{kind} eq 'network'
			? 'the network or the remote is unreachable'
			: $read->{kind} eq 'auth'
			? 'the remote rejected our credentials'
			: 'the remote failed the request';
		bail({exitcode => TEMPFAIL},
			"Refusing to run #C{genesis pipeline-status}.  Failed to reach #C{%s} ".
			"to read the pipeline branches, because %s, so nothing this command ".
			"reads can be shown to be current.\n\n%s\n\nRestore access to #C{%s} ".
			"and run the command again, or run it with #C{--no-refresh} to report ".
			"from what this clone last read.",
			$remote, $because, ($read->{err} || 'no further detail') =~ s/\s+$//r,
			$remote);
	}

	# The shape is read from R's control, so the deployment branches brought
	# into T are the ones R's control names today.  A pull request branch's T
	# is left alone, since it is the tip the next publish leases against.
	my $held = $git->snapshot_refs(namespace => $ns);
	$top->read_shape_from("$ns/$control") if defined $held->{$control};
	my @branches = ($control, map {$top->branch_for($_)} $top->pipeline_env_names);
	$git->promote_snapshot(remote => $remote, namespace => $ns, names => \@branches);

	return {ok => 1, kind => 'success', created => [],
	        fetched => [grep { defined $held->{$_}} @branches],
	        absent  => [grep {!defined $held->{$_}} @branches]};
}

# }}}
# exit_code - what the command exits with for this report: the worst cause among its rows, or 0 {{{
sub exit_code {
	my ($record) = @_;
	# A row whose record could not be read carries the code its cause earns
	# (D163).  A row that failed to load carries none, since that is the
	# repository's fault and not the vault's, and adds nothing here.
	return Genesis::CI::Preflight::worst_code(
		map {$_->{exit_code}} @{($record || {})->{environments} || []}
	) // 0;
}

# }}}
# _mark_unverifiable - every value that rests on a refresh nobody ran {{{
#
# There is one --no-refresh, on this command alone, and it yields a
# read-only report with every cell that rests on the remote-tracking refs
# marked unverifiable.  The divergence cell is set through its state rather
# than replaced by a string, so --json emits one shape for that field
# whichever form of the command wrote it, and a row that had no divergence at
# all gains the same shape with the same word in it.
#
# The word goes no further than that.  Marking each phrase component with a
# class of the wrong kind would make worst_class answer wrong for every row,
# so the colour an operator reads a stale report by would carry no
# information at all.  What the renderers add is the header, the bracket on
# the routing summary, and the qualifier on the breach line, each of which
# says the reading rather than replacing it.
sub _mark_unverifiable {
	my ($record) = @_;
	$record->{refreshed} = JSON::PP::false;
	for my $row (@{$record->{environments}}) {
		# A row that failed to load is left alone, as the drift fill and the
		# breach report leave it.  Nothing about that row was read, so a
		# divergence cell saying the reading is unverifiable would claim a
		# reading was withheld where none was ever taken.
		next if $row->{error};
		$row->{divergence}{state} = UNVERIFIABLE;

		# The branchless reading rests on the same refs the divergence cell
		# does, because it is the absence of a branch record and nothing
		# else, and unrefreshed it cannot tell an environment nobody has
		# applied from one a teammate applied an hour ago.  It is marked
		# rather than withheld, because the wait is still the likelier
		# reading of the two and an operator who cannot tell them apart has
		# to be told which one they are holding.  The state is left standing
		# so that the wait is still worded by the one sub that owns it.
		$row->{certified}{unverifiable} = JSON::PP::true
			if ($row->{certified} || {})->{state} &&
			   $row->{certified}{state} eq 'no-branch';
	}
	return $record;
}

# }}}
# drift_for - the snapshot axis {{{
#
# A deployment branch carries a marker on every commit propagation wrote, so
# the newest marked commit is the snapshot the branch is certified to hold and
# everything above it is a hand edit.  That edit is legal and temporary, so
# the reading is never a refusal; it is a report, and it names every file so
# the operator sees the whole edit.
#
# The comparison is git alone.  Asking the environment for its propagation set
# would load the kit through vault, which a read-only caller that has not
# connected meets as a refusal, and the branch's own history answers the same
# question without one.
sub drift_for {
	my ($git, $branch) = @_;
	return undef unless defined $branch && length $branch;

	my ($hand, $marked) = _newest_unmarked($git, $branch);
	return undef unless $marked;

	my $diff  = $git->diff_files($marked, $branch);
	my @files = sort @{$diff->{all} || []};
	return undef unless @files;

	return {files => \@files, commit => $hand};
}

# }}}
# unfetchable_markers - the H30 breach report {{{
#
# A marker is a bare sha with no ancestry link to the branch, because
# propagation copies files and never commits, so it means something only while
# a ref still reaches the commit.  The branch protection closes that hazard;
# a rewrite that got past it is reported here by name, because nothing else
# in the command would notice.
sub unfetchable_markers {
	my ($git, $record) = @_;
	my @breaches;
	# One answer per sha, because a rewrite that dropped a commit dropped it
	# for every environment whose marker names it, and the reading costs two
	# git processes each time it is asked.
	my %reaches;
	for my $row (@{$record->{environments}}) {
		next if $row->{error};
		my $sha = $row->{merged} or next;
		$reaches{$sha} //= $git->commit_exists($sha);
		next if $reaches{$sha};
		push @breaches, {env => $row->{env}, control_commit => $sha};
	}
	return @breaches;
}

# }}}
# _seeded - is the branch's delivered history its first delivery alone {{{
#
# The seed is the branch's first delivery, and nothing about the reading tells
# it apart from the tenth, so the annotation is answered off the branch's own
# history, which carries one marked commit and no more.
#
# What bounds the cost is the fifty-commit limit, since log_subjects runs git
# and builds the whole list before the loop begins.  Returning at the second
# marked commit saves the iteration below it and no git work at all, and it is
# there so that the answer is decided at the first commit that decides it.
#
# Genesis::CI::Marker owns the marker's vocabulary here as it does in
# _newest_unmarked, so nothing spells the prefix a second time.
sub _seeded {
	my ($git, $branch) = @_;
	return 0 unless defined $branch && length $branch;

	my $marked = 0;
	for my $commit ($git->log_subjects($branch, body => 1, limit => 50)) {
		next unless Genesis::CI::Marker::in_text($commit->{message});
		return 0 if ++$marked > 1;
	}
	return $marked == 1 ? 1 : 0;
}

# }}}
# _newest_unmarked - the hand commit above the snapshot, and the snapshot {{{
#
# One walk answers both, newest first.  The hand commit is the newest commit
# carrying no marker, and the snapshot is the first commit below it that
# carries one.  Genesis::CI::Marker owns the marker's vocabulary and answers
# which control commits a message names, so nothing here spells the prefix.
sub _newest_unmarked {
	my ($git, $branch) = @_;

	my $unmarked;
	for my $commit ($git->log_subjects($branch, body => 1, limit => 50)) {
		return wantarray ? ($unmarked, $commit->{sha}) : $unmarked
			if Genesis::CI::Marker::in_text($commit->{message});
		$unmarked //= $commit->{sha};
	}
	return wantarray ? ($unmarked, undef) : $unmarked;
}

# }}}
# render_json - the record itself, in canonical key order {{{
#
# One object, because a command runs in one deployment root and the record is
# that root's.  A repository with a second root is read by running the command
# in it, which is how every other pipeline command reads one.
sub render_json {
	my ($record) = @_;
	return JSON::PP->new->canonical->pretty->encode(_jsonable($record));
}

# }}}
# _jsonable - the record with every object in it written out as its text {{{
#
# A deployment's timestamp reaches the record as a Time::Piece, because that
# is what the exodus reader answers with, and an encoder handed an object of
# any kind raises rather than guessing at one.  So each object is written as
# text, and the timestamp is written in the form vault holds it in rather than
# in the ctime form Time::Piece stringifies to, because this output is the one
# a machine reads and a reader comparing it against the stored record has to
# get the same string back, timezone and all.  The record itself is left
# alone, since a caller may still be holding it.
sub _jsonable {
	my ($value) = @_;

	return $value unless ref $value;

	# The encoder writes its own booleans back as true and false, so they are
	# the one blessed thing that goes through untouched.  It is asked first,
	# because a guard for a blessed scalar standing below the container arms
	# reads as though nothing could reach it.
	return $value if ref($value) eq 'JSON::PP::Boolean';
	return $value->strftime(EXODUS_TIME_FORMAT)
		if ref($value) eq 'Time::Piece';

	return [map {_jsonable($_)} @$value] if ref $value eq 'ARRAY';
	return {map {($_ => _jsonable($value->{$_}))} keys %$value}
		if ref $value eq 'HASH';

	return "$value";
}

# }}}
# _tree_order - the rows with each directly under the one it follows {{{
#
# The record's rows come level by level, as the pipeline is walked, and a
# tree drawn by indent in that order puts an environment under the last of
# the level above it, whichever it follows.
sub _tree_order {
	my (@rows) = @_;

	my %present = map {($_->{env} => 1)} @rows;
	my (%under, @top);
	for my $row (@rows) {
		my $prior = $row->{prior_env};
		defined $prior && $present{$prior} && $prior ne $row->{env}
			? push @{$under{$prior}}, $row
			: push @top, $row;
	}

	my (@ordered, %drawn);
	my $draw;
	$draw = sub {
		for my $row (@_) {
			next if $drawn{$row->{env}}++;
			push @ordered, $row;
			$draw->(@{$under{$row->{env}} || []});
		}
	};
	$draw->(@top);
	# A loop of environments has no top to be reached from.
	push @ordered, grep {!$drawn{$_->{env}}++} @rows;
	undef $draw;

	return @ordered;
}

# }}}
# render_tree - the root's environments as an indented tree in DAG order {{{
#
# The rendering is a constraint and not a suggestion, so we render the tree,
# the branch and deploy columns side by side, and one composed phrase per row.
# The header names the pipeline by the label the configuration gives it, and
# by the deployment type where a repository names no label.
sub render_tree {
	my ($record, %opts) = @_;
	my @out;

	push @out, csprintf("\n#G{Pipeline}: #C{%s}  #Yi{provider}: %s  #Yi{control}: #C{%s}#Yi{\@}#C{%s}",
		$record->{pipeline} // $record->{type}, $record->{provider},
		$record->{control}{branch},
		_short($record->{control}{shape_commit} // $record->{control}{commit}));
	# Directly under the header that names the commit, so an operator whose
	# local control stands elsewhere reads that before anything else.
	push @out, _local_control_line($record) // ();
	# Directly under the pipeline header, so the operator reads that the
	# report rests on a stale pipeline before they read a row.
	push @out, _applied_line($record) if $record->{applied};
	# Above the columns, because an operator has to read that the report is
	# stale before they read a row of it.
	push @out, csprintf("  #R{the report is stale, because no refresh ran; every cell marked %s rests on one}",
		UNVERIFIABLE) if $opts{stale};
	# Under the header that names the commit, since that commit is why the
	# table beneath it has no rows.
	push @out, _no_environments_lines($record, $opts{standing_on})
		unless @{$record->{environments} || []};
	push @out, '';

	my @rows = _tree_order(@{$record->{environments} || []});

	my $width = 0;
	for my $row (@rows) {
		my $w = ($row->{depth} * 2) + length($row->{env});
		$width = $w if $w > $width;
	}

	push @out, csprintf("  %s  #u{%-7s}  #u{%-7s}  #u{%s}",
		' ' x $width, 'branch', 'deploy', 'status');

	# The environments a breach names, read once before the rows, so each row
	# can take the class the breach puts on it.  The record already names
	# them, so there is no new field for the renderer to read.
	my %breached = map {($_->{env} => 1)} @{$record->{breaches} || []};

	for my $row (@rows) {
		my @phrase = compose_phrase($row, stale => $opts{stale});
		# The glyph and the name take the worst thing on the row, and a
		# marker naming a commit nothing can fetch is worse than anything
		# the phrase carries.  It is forced here rather than composed as a
		# component, because the breach is written out in full beneath the
		# table and a phrase that said it as well would say it twice.
		my $class  = $breached{$row->{env}} ? 'wrong' : worst_class(@phrase);
		my $name   = sprintf("%s%s%s",
			'  ' x $row->{depth}, $row->{env},
			' ' x ($width - ($row->{depth} * 2) - length($row->{env})));

		# The separator after the glyph is the row's own.  Some of the
		# UTF-8 glyphs carry a trailing space and the rest carry none, and
		# under GENESIS_NO_UTF8 the plain character that stands in for one
		# carries none at all, so a row that let the glyph do the spacing
		# read `+deployed` on one terminal and `+ deployed` on another.
		# Whatever the glyph brought with it comes off first.
		my $glyph = csprintf("#%s\@{%s}",
			$CLASS_MARKUP{$class}, $CLASS_GLYPH{$class});
		$glyph =~ s/ +(\e\[0m)$/$1/;
		$glyph =~ s/ +$//;

		push @out, csprintf("  #%s{%s}  %-7s  %-7s  %s %s",
			$CLASS_MARKUP{$class}, $name,
			_short($row->{merged}) // '-',
			_short($row->{deployed} ? $row->{deployed}{control_commit} : undef) // '-',
			$glyph,
			join('; ', map { csprintf("#%s{%s}", $CLASS_MARKUP{$_->[0]}, $_->[1]) } @phrase));
	}

	# Beneath the table, because a breach is about the repository rather than
	# about one row of it, and an operator reading the rows should meet it
	# after the environment it names rather than in the middle of the report.
	#
	# The whole reading rests on the remote-tracking refs, so under the stale
	# form it is qualified rather than withheld.  A commit propagated an hour
	# ago and never fetched reads here exactly like one the remote dropped,
	# and an operator who cannot tell the two apart needs to be told which
	# reading they are holding.
	for my $breach (@{$record->{breaches} || []}) {
		push @out, csprintf("  #R{%s's marker names control@%s, which the remote no longer holds%s}",
			$breach->{env}, _short($breach->{control_commit}),
			$opts{stale} ? sprintf(' [%s]', UNVERIFIABLE) : '');
	}

	push @out, '';
	return join("\n", @out)."\n";
}

# }}}
# _pull_request_state - what GitHub says about each environment's pull request {{{
#
# The client is built where an environment in scope would deliver into a pull
# request, which is the branch the walk seeded, and not at all where none
# would.  That selection is this command's own, and the building and the
# reading behind it are Genesis::CI::PullRequest::state_for_scope's, which
# propagate asks with a selection of its own.
#
# The answer is keyed by environment, and an environment it holds no key for
# is one nothing was read about.
#
# The client is asked for only where a token exists to build it with.  Asked
# without one it refuses, as a writing run must (D55, noted 2026-10-13), and a
# missing token is the fallback the pull request column is built for rather
# than something to refuse a report on.
#
# This command never refuses on any of it.  The one refusal pipeline-status
# keeps is the disowned pipeline, and the column already has to report a
# proposed record flagged as possibly outdated where no token was there to
# validate it with.  All four refusals the two subs below raise are
# therefore rendered that same way, which are an API that will not answer, a
# repository that resolves no owner and repository pair, a token GitHub will
# not name an owner for, and a host that does not answer as GitHub, and the
# run says once which of them it met.  A writing run still refuses on all
# four, because a run about to open a pull
# request branch cannot guess what a reviewer decided, which is why the
# refusal closure is handed in from here rather than softened where the
# refusals live.
sub _pull_request_state {
	my ($top, $scope) = @_;

	my @wanted = grep {$_->{pr_branch}} @$scope;
	return (undef, {}) unless @wanted;

	# The token the configuration names, where the store gives it; the
	# client built below takes it as it is made (D178).
	my $named = $top->pipeline_github_token;
	local $ENV{GITHUB_AUTH_TOKEN} = $named->{token} if defined $named->{token};
	unless ($ENV{GITHUB_AUTH_TOKEN}) {
		return (undef, {}) unless defined $named->{named_by};
		return _unconsulted("GITHUB_AUTH_TOKEN is not set$named->{why}");
	}

	# What the run would have refused on, in this command's own words rather
	# than the refusal's, because those are written for somebody who was
	# about to write a branch.  The first one is kept, since a second refusal
	# is the same story about the same API told again.
	#
	# Three refusals arrive here and each gets its own clause, because what
	# an operator does about an API that went quiet, about a repository that
	# names no pair, and about a token GitHub will not name an owner for are
	# three different things.  The exit code tells the unreadable API from
	# the other two, and the pair itself tells those two apart, which costs
	# nothing because the source control block resolves once and keeps its
	# answer.
	#
	# Every refusal inside Genesis::CI::PullRequest hands a hashref of
	# options first, which is the contract this closure is written to, and
	# anything else is read as the configuration case rather than taken
	# apart as a hashref and died on.
	#
	# A fourth is a host that answered, but not as GitHub (D119, noted
	# 2026-10-13).  It is CONFIG like the token's, and the host it carries
	# beside the code is what tells the two apart.  A fifth raised at CONFIG
	# with no host would be read as the token case, because the pair
	# resolves by the time this command runs, Genesis::Top having refused a
	# repository that names none long before the column is read.
	my $unconsulted;
	my $refuse = sub {
		my ($spec) = @_;
		my $code = ref $spec eq 'HASH' ? ($spec->{exitcode} // 0) : 0;
		my $host = ref $spec eq 'HASH' ? $spec->{host} : undef;
		$unconsulted //= $code == UNAVAILABLE
			? 'GitHub did not answer'
			: defined $host
				? "$host does not answer as GitHub"
			: $top->source_control_repository
				? 'GitHub named no owner for the token this run carries'
				: 'This repository delivers into pull requests and resolves '.
				  'no owner and repository pair';
		return;
	};

	# The client goes back with the answer, because the walk reads a marker a
	# squash merge dropped out of the merged pull request itself and wants
	# both.  propagate takes the same three values from the same reader, so
	# the two callers hand the walk the same thing.
	#
	# The stop closure ends the reading at the first refusal.  One
	# environment the API would not answer about says nothing about how it
	# would answer about the next, but a client that could not be read once
	# is not one this report should keep asking, and every environment it
	# would have served reads alike.
	my ($github, undef, $state_of) = Genesis::CI::PullRequest::state_for_scope(
		$top,
		envs   => \@wanted,
		refuse => $refuse,
		stop   => sub {defined $unconsulted});
	return _unconsulted($unconsulted) if $unconsulted;
	return (undef, {}) unless $github;

	return ($github, $state_of);
}

# }}}
# _unconsulted - the one line a report says where GitHub went unread {{{
#
# One sentence on standard error, once a run, saying why nobody asked and what
# the column is therefore reading.  It answers what _pull_request_state answers
# with no token at all, so every environment the client would have served
# renders as the no-token case does.
sub _unconsulted {
	my ($why) = @_;

	warning(
		"%s, so the pull request column below is read from each ".
		"environment's proposed record and says nothing about what a ".
		"reviewer has since decided.",
		$why
	);

	return (undef, {});
}

# }}}
# _applied_line - the header that says the pipeline is stale {{{
#
# Staleness is detected by a path comparison that needs no fly, and
# Genesis::Top gives it one method, so we ask that method rather than diffing
# here.  The line names each changed environment with the reason the query
# gave for it, and the command that fixes it.
sub _applied_line {
	my ($record) = @_;
	my $applied = $record->{applied} or return ();

	my $line = csprintf("  #Yi{applied at} #C{%s}", _short($applied->{control_commit}));

	# Null rather than false is the reading status_records leaves where this
	# clone does not hold the commit the pipeline was applied from, since the
	# query that answers the staleness cannot be asked about a commit git
	# does not have.  The remedy is the fetch that brings it, said in one
	# clause, because a report is not the place to argue the case.
	#
	# The other null is a query that ran and could not read an environment's
	# records.  The row says why; the header says only that it cannot answer.
	if (!defined $applied->{stale}) {
		my @unread = @{$applied->{stale_unread} || []};
		return $line.csprintf("  #R{[stale: %s]}  could not read %s",
			UNVERIFIABLE, join(', ', @unread)) if @unread;
		return $line.csprintf("  #R{[stale: %s]}  this clone does not hold that commit",
			UNVERIFIABLE);
	}

	return $line unless $applied->{stale};

	my @changed = @{$applied->{stale_envs} || []};
	my @reasons = @{$applied->{stale_because} || []};
	return $line.csprintf("  #R{[stale: %s]}  run #C{genesis pipeline-apply}",
		join(', ', map {sprintf('%s %s', $changed[$_], $reasons[$_])} 0 .. $#changed));
}

# }}}
# _pull_request_component - the column the pull request mode needs {{{
#
# The walk's pr field is the branch the pull request mode delivers onto, which
# Genesis::Top::pr_branch_for composes, so the name this column reads and the
# name propagation opens come from one accessor and cannot disagree.  The
# baseline matched a literal propagate/<env>/ prefix that propagation has never
# opened, which is why an operator was told nothing waited while a pull request
# sat open for review.
#
# With a token the state has been read, so the answer is what the API gave.  A
# number is only ever taken off the open listing, so a number on the record is
# an open pull request and the word open is the truth about it rather than a
# second reading.  Where the read found nothing open the column says nothing,
# because the rest of the row already says what the environment is doing.
#
# Without a token the proposed record answers.  It is a pointer to a pull
# request Genesis itself opened rather than a cache of somebody else's state,
# and reading it costs no API call at all, so the column says which pull
# request was proposed and for which control commit, and says plainly that
# nobody has read what a reviewer since decided.
sub _pull_request_component {
	my ($row) = @_;

	# An environment whose policy asks for no pull request has no pull request
	# column at all.  The walk seeds the branch onto every environment that
	# would deliver into one and leaves the field null for the rest, so that
	# field is the whole of the question, and the proposed record below is
	# read only for an environment the walk says would have one.
	my $pr = $row->{pr} or return ();

	if (defined $pr->{state}) {
		return () unless defined $pr->{number};
		return [in_flight => sprintf('[PR #%d open: %s]',
			$pr->{number}, $pr->{state})];
	}

	# A record naming no pull request is one no run has proposed anything
	# through, and a number is the whole of what this component is built on.
	my $proposed = $row->{proposed};
	return () unless $proposed && defined $proposed->{number};
	return [in_flight => sprintf(
		'[PR #%d proposes control@%s: review state unread, possibly outdated]',
		$proposed->{number}, _short($proposed->{control_commit}))];
}

# }}}
# compose_phrase - the components in their fixed order {{{
#
# The order is the certification word, the routing summary, the snapshot flag,
# the pull request, the hold, and [manual].  Each component keeps its own
# class, and detail sits in square brackets after the word it qualifies.
sub compose_phrase {
	my ($row, %opts) = @_;
	return ([wrong => sprintf('load error: %s', $row->{error})]) if $row->{error};

	my %word = (
		'deployed'       => [settled   => 'deployed'],
		'pending-deploy' => [in_flight => 'awaiting deployment'],
		'unseeded'       => [settled   => 'unseeded'],
		# The reading says what was read and nothing about what the
		# environment waits for.  What it waits for is the held qualifier
		# below, which answers awaiting pipeline-apply for the environment
		# the pipeline was never applied to, so the phrase carries that
		# wording once and a hold can stand ahead of it.
		'not-propagated' => [inert     => 'not propagated'],
	);

	my @phrase = ($word{$row->{reading}} || [wrong => 'unknown reading']);
	# The seed goes directly after the certification word, because the
	# annotation qualifies that word rather than standing beside it.  It
	# takes the in-flight class the pending word beside it takes, since a
	# seeded environment is one waiting on its first deploy.
	push @phrase, [in_flight => 'seeded'] if $row->{seeded};
	my @pending = @{$row->{pending} || []};
	# The routing summary is the component that rests on the refresh, so it
	# is the component the stale form marks.  The word rides in brackets
	# after the words it qualifies and the component keeps its own class,
	# because a component marked wrong would leave worst_class answering
	# wrong for the whole row.
	push @phrase, [in_flight => sprintf('%d pending%s', scalar @pending,
		$opts{stale} ? sprintf(' [%s]', UNVERIFIABLE) : '')]
		if @pending;
	# A branch no run may start from is described rather than refused, so the
	# row says which state it is in and what the operator does about it.  The
	# remedy is one sentence, because the whole of it is the refusal's own
	# paragraph and a tree line has room for the act rather than the argument.
	#
	# Neither remedy is offered by a stale report.  Both readings rest on the
	# remote-tracking refs, and unrefreshed they cannot tell a branch nobody
	# published from one a teammate pushed an hour ago.  Telling an operator
	# to delete the second is worse than telling them nothing, so the stale
	# form says nothing here and the divergence cell carries the word
	# instead.
	if (my $div = $opts{stale} ? undef : $row->{divergence}) {
		push @phrase, [wrong => 'unrelated [no ancestor in common with the '.
			'remote\'s; move anything wanted to control and delete it]']
			if $div->{unrelated};
		push @phrase, [wrong => 'local only [the remote has no such branch; '.
			'move anything wanted to control and delete it]']
			if ($div->{state} // '') eq 'no-remote';
	}

	if (my $drift = $row->{drifted}) {
		push @phrase, [wrong => sprintf('drifted [%s differs: hand commit]',
			join(', ', @{$drift->{files}}))];
	}
	# The pull request goes between the snapshot flag and the hold.  The
	# flag says what the branch itself holds, this says which pull request is
	# carrying the change and what a reviewer made of it, and the hold below
	# says what the environment is waiting for.
	push @phrase, _pull_request_component($row);
	# The hold sits where the design's order puts it, after the snapshot flag
	# and before the marker, because a marker says how the environment is
	# driven and a hold says what it is waiting for, and an operator reads
	# the waiting first.  The qualifier answers what the environment waits
	# for and the word held is written here, where this command decides the
	# outcome, exactly as the run writes it where it decides its own.  Every
	# held component takes the on-ice class, because a hold is something a
	# person set or the topology imposed and nothing moves until it is
	# cleared.
	if (my $qualifier = held_qualifier($row)) {
		# The word rides in brackets after the wait it qualifies, as the
		# routing summary's does, and the component keeps its own class,
		# because a component marked wrong would leave worst_class answering
		# wrong for the whole row.  What is marked is the certification cell,
		# which the stale form marks where the wait rests on a refresh.
		push @phrase, [on_ice => sprintf('held, %s%s', $qualifier,
			($row->{certified} || {})->{unverifiable}
				? sprintf(' [%s]', UNVERIFIABLE) : '')];
		# This command names who set the hold and when, and the one command
		# that clears it, and hold_detail is where that sentence is composed
		# for the run's report and for the deploy as well.  It is read
		# rather than spelled here, because three commands spelling one
		# sentence is three spellings that drift apart, which is H23.
		#
		# It is answered only for a hold somebody set, which is what
		# hold_detail returns undef for the absence of, so a row held by an
		# ancestor or by a gate keeps the qualifier alone.
		if (my $detail = hold_detail($row)) {
			push @phrase, [on_ice => $detail];
		}
		# Why this one commit is held, which is a different question from
		# what the environment waits for, and the answer carries the
		# ancestor's own state so an operator is not left to infer it from
		# another row.
		#
		# Two rules keep the row from saying one wait twice, and each one
		# sees a case the other is blind to.
		#
		# The first compares reason names.  Where the standing hold is what
		# took the commit, apply_hold stamps that commit with the hold's own
		# text while the qualifier says the same fact in the words a hold is
		# announced in, so the two strings differ and no comparison of the
		# rendered words could ever suppress the repeat.  The name on-hold is
		# the only thing the two have in common.
		my ($first) = @{$row->{held} || []};
		if ($first && ($first->{reason} // '') ne 'on-hold') {
			# The second compares the rendered words.  An approved pull
			# request is both what the environment waits for and what holds
			# every commit standing behind it, and the qualifier and the
			# frozen commit's reason both come out of Genesis::CI::Report
			# identical, so here the names differ where the words do not and
			# only the words say the row is about to repeat itself.  It is
			# compared on the words for that reason and to save a second list
			# of reason names kept in step with that module.
			my $reason = hold_reason($first);
			push @phrase, [on_ice => $reason] unless $reason eq $qualifier;
		}
	}

	push @phrase, [inert => '[manual]'] if $row->{manual};
	return @phrase;
}

# }}}
# worst_class - the class the row's glyph and name take {{{
sub worst_class {
	my (@phrase) = @_;
	my %present = map { $_->[0] => 1 } @phrase;
	for my $class (@CLASS_ORDER) {
		return $class if $present{$class};
	}
	return 'inert';
}

# }}}
# _short - the seven characters every column of this report abbreviates to {{{
#
# Genesis::CI::Report abbreviates to the same seven wherever it names a
# control commit, in hold_reason and in held_qualifier alike, so the run's
# report and this one print one sha at one width.
sub _short { my ($sha) = @_; return defined($sha) ? substr($sha, 0, 7) : undef }

# }}}
# _no_environments_lines - why a report has no rows {{{
sub _no_environments_lines {
	my ($record, $standing_on) = @_;
	my $control = $record->{control}{branch};

	my @lines = csprintf(
		"  #Y{no environments: %s\@%s carries no environment file, and the ".
		"pipeline is read from %s}",
		$control,
		_short($record->{control}{shape_commit} // $record->{control}{commit}),
		$control);
	# An operator on another branch can see environment files the report
	# did not read.
	push @lines, csprintf(
		"  #Y{this branch, %s, is not read; commit its environment files to ".
		"%s and push it}", $standing_on, $control)
		if defined($standing_on) && $standing_on ne $control;
	return @lines;
}

# }}}
# _local_control_line - where the local control branch stands against the shape's commit {{{
#
# Undefined where the two are one, which is every clone that has pulled; the
# line exists for an operator standing on a change to the shape that is not
# yet on the remote, or on a clone that has not pulled.
sub _local_control_line {
	my ($record) = @_;
	my $local = $record->{control}{local} or return;
	my $state = $local->{state} // '';
	return if $state eq 'in-sync' || $state eq 'no-local';
	my $at = sprintf('control@%s', _short($record->{control}{shape_commit}));
	my $count = sub {sprintf('%d commit%s', $_[0], $_[0] == 1 ? '' : 's')};

	return csprintf("  #Y{local control is %s ahead of %s; its changes to the pipeline ".
		"are not in effect until it is pushed}", $count->($local->{ahead}), $at)
		if $state eq 'ahead';
	return csprintf("  #Y{local control is %s behind %s; this report reads control as ".
		"the remote holds it}", $count->($local->{behind}), $at)
		if $state eq 'behind';
	return csprintf("  #Y{local control has diverged from %s, %s ahead and %s behind; its ".
		"changes to the pipeline are not in effect until they are on the remote}",
		$at, $count->($local->{ahead}), $count->($local->{behind}))
		if $state eq 'diverged';
	return csprintf("  #Y{control has no remote, so the pipeline is read from the local ".
		"branch at %s}", $at)
		if $state eq 'no-remote';
	return;
}

# }}}
1;
