package Genesis::CI::PullRequest;
# The pull request arm of the propagate run.  An environment in pull request
# mode takes its propagation on <pr_prefix><env>/<type> as one aggregate
# commit, and a pull request from there into <env>/<type>, and this module
# owns the aggregate, the rule that reads what a reviewer decided, and the
# proposed record's lifecycle.
#
# deliver is never imported.  The harness exports a helper of the same name
# that every test file in this step also calls, so the two are kept apart by
# always naming this one in full.
use strict;
use warnings;

use Genesis qw/bail bail_text bug info warning/;
use Genesis::Exit;
use Genesis::CI::Marker;
use Genesis::CI::Report qw/note_detail/;
use Service::Github;

use Exporter qw/import/;
our @EXPORT_OK = qw/client_for_run pr_state carry_state state_for_scope
	sync_pull_request/;

# align_with_remote - bring the local pull request branch level with R {{{
#
# The discard report reads what is about to be destroyed, and what is about to
# be destroyed is what R carries, so the local ref has to be level with R
# before it is read.  The refresh fetches control and the deployment branches
# alone, because those are the branches the pre-flight classifies, so the pull
# request branch is fetched here, by the arm that is about to stand on it.
#
# The fetch runs every time, and not only where the tracking ref is missing.
# This sub is the only thing that ever writes that ref, so from the second run
# for an environment onward the ref is present and holds the previous run's
# tip, and a fetch skipped over it would reset the branch to yesterday's value
# and read yesterday's discard report.  branch_exists is asked afterwards for
# the one thing it can still answer, which is whether the remote has the
# branch at all.
sub align_with_remote {
	my ($git, $branch) = @_;
	my $remote = $git->pipeline_remote;

	$git->fetch_branches([$branch]);
	return 0 unless $git->branch_exists("$remote/$branch");

	$git->reset_hard("$remote/$branch");
	return 1;
}

# }}}
# aggregate_message - the whole aggregate commit message {{{
#
# The subject is the marker naming the newest due control commit, and the body
# lists every commit the aggregate carries, oldest first, each with its short
# hash and subject and the diff --stat lines for the files it changed inside
# this environment's propagation set.  The pull request body is this body
# verbatim, so the commit and the pull request can never disagree.
#
# The sha is abbreviated, which is the form T259 reads off the subject and the
# form every other builder in the tree hands the marker.  Nothing downstream
# loses by it: Marker::in_text parses four to forty hex digits, so the marker
# is still machine-read, and a reader that wants the whole sha resolves the
# abbreviation through the git handle it already holds, which is what the
# marker's own contract says it must do.
#
# The set is read at the commit being delivered, through the same reader the
# writer uses, because a restructure moves the prefix that defines it and a
# body scoped by today's configuration would name files the delivery did not
# move.
#
# The sha of each entry is read under the name the walk writes on a pending
# entry, which is control_commit rather than sha.
#
# Each entry's summary is taken of the commit itself rather than between it
# and its parent, because control's own first commit has no parent and an
# environment introduced there has that commit due on its first run.
sub aggregate_message {
	my ($git, $env, $commits, %opts) = @_;

	my $newest = $commits->[-1];
	my @paths  = $env->propagation_files_at($newest->{control_commit},
		git => $git);

	my @lines = (
		Genesis::CI::Marker::build(
			$git->sha($newest->{control_commit}, short => 1), $env->name),
		'',
	);

	# A first delivery is the files that apply to the environment, as
	# control holds them at one commit (D125).  The body says that and names
	# the commit, and the reviewer reads the whole set in the diff against
	# init.  carried_commits reads this sentence back.
	if ($newest->{squashed}) {
		my $one = @paths == 1;
		push @lines,
			sprintf('First delivery: the %d file%s that appl%s to %s, as control holds %s at:',
				scalar(@paths), $one ? '' : 's', $one ? 'ies' : 'y', $env->name,
				$one ? 'it' : 'them'),
			'',
			sprintf('%s %s', $git->sha($newest->{control_commit}, short => 1),
				$newest->{subject}),
			'';
		$commits = [];
	} else {
		push @lines, sprintf('Carries %d control commit%s:',
			scalar(@$commits), @$commits == 1 ? '' : 's'), '';
	}

	for my $commit (@$commits) {
		push @lines, sprintf('%s %s',
			$git->sha($commit->{control_commit}, short => 1),
			$commit->{subject});
		push @lines, $git->commit_stat($commit->{control_commit}, @paths);
		push @lines, '';
	}

	push @lines, $opts{gate}, ''       if $opts{gate};
	push @lines, $opts{supersedes}, '' if $opts{supersedes};
	push @lines, $opts{review}, ''     if $opts{review};

	my $message = join("\n", @lines);
	$message =~ s/\n+$/\n/;
	return $message;
}

# }}}
# carried_commits - the control commits an aggregate's message says it carries {{{
#
# The reader of what aggregate_message writes, kept beside it so the two
# change together.  An entry is a line that begins with a short hash; the
# stat lines under it are indented and the paragraphs after it begin a
# sentence, so neither is taken for one.
sub carried_commits {
	my ($message) = @_;
	return () unless defined $message;

	my (@carried, $listing, $squashed, $first);
	for my $line (split /\n/, $message) {
		if ($line =~ /^Carries \d+ control commits?:\s*$/) {
			$listing = 1;
		} elsif ($line =~ /^First delivery: the \d+ files? that appl(?:y|ies) to /) {
			($listing, $first) = (1, 1);
		} elsif ($line =~ /^Squashes (\d+) control commits? into the first delivery/) {
			# As a first delivery was worded before; branches carry it.
			($listing, $squashed) = (1, $1);
		} elsif ($listing && $line =~ /^([0-9a-f]{7,40})[ \t]+(\S.*?)\s*$/) {
			push @carried, {sha => $1, subject => $2,
				(defined $squashed ? (squashed => $squashed) : ()),
				($first ? (first => 1) : ())};
		}
	}
	return @carried;
}

# }}}
# gate_line - the paragraph the body carries when the aggregate is a gate {{{
#
# A gate constrains only what follows it, so the aggregate runs up to and
# including the gate and the commits after it are held.  The line names the
# reason the trailer gave and how many wait, so a reviewer can see why the
# pull request stops where it does.
#
# The reason is read under gate_reason, which is the name the walk writes it
# by on the entry it gates; gate beside it is the gate's own commit, and a
# line that printed that would name a sha where the trailer wrote a sentence.
#
# A gate standing on control's own tip holds nothing, and the sentence about
# what waits is left off there rather than said of nought commits.  The gate
# is still named, because the reviewer is being asked to deploy this before
# anything later lands and that is true whether or not anything later exists
# yet.
sub gate_line {
	my ($commit, $held) = @_;
	my $reason = $commit->{gate_reason} // '';
	$reason =~ s/\s+$//;
	$reason =~ s/\.$//;

	# A gate whose trailer carried no text still gates, so the line names
	# the gate and leaves the sentence about why off rather than writing an
	# empty one.
	my $why = length $reason ? sprintf('Gate: %s.', $reason) : 'Gate.';
	return $why unless $held->{count};
	return sprintf(
		"%s Holding %d later commit%s for %s until this deploys.",
		$why, $held->{count}, $held->{count} == 1 ? '' : 's', $held->{env}
	);
}

# }}}
# review_paragraph - the one renderer that quotes a reviewer {{{
#
# A superseding body carries the rejection text where the API gave one, and a
# changes-requested rebuild names the review it answers.  The two are the same
# paragraph with a different opening sentence, so one renderer writes both
# and the quoting cannot drift apart between them.
sub review_paragraph {
	my ($number, $review, %opts) = @_;
	return undef unless $review && length($review->{body} // '');

	my $quoted = join("\n", map {"> $_"} split /\n/, $review->{body});
	my ($date) = ($review->{at} // '') =~ /^(\d{4}-\d{2}-\d{2})/;

	# The default is load-bearing rather than a convenience.  deliver passes
	# this same string explicitly for the changes-requested rebuild, and
	# supersedes_paragraph below passes no opening at all and takes the
	# default, so the two paragraphs read alike and are told apart by the
	# prefix.  An edit to either the default or that call site has to
	# remember the other.
	return sprintf("%s%s on #%d by %s%s:\n%s",
		$opts{prefix} // '',
		$opts{opening} // 'Changes were requested',
		$number, $review->{reviewer},
		$date ? " on $date" : '', $quoted);
}

# }}}
# supersedes_paragraph - the closing paragraph a superseding body carries {{{
#
# The body carries the rejection text where the API gives one, which is the
# body of a changes-requested review, and a link to the closed pull request
# where it does not.  A merged pull request is never a prior attempt, so
# pr_state never puts one in the rejected list.
sub supersedes_paragraph {
	my ($rejected) = @_;
	return undef unless $rejected && @$rejected;

	my ($reviewed) = grep {$_->{review} && length($_->{review}{body} // '')}
		@$rejected;
	my @bare = grep {!($_->{review} && length($_->{review}{body} // ''))}
		@$rejected;

	my @parts;
	push @parts, review_paragraph($reviewed->{number}, $reviewed->{review},
		prefix => sprintf('Supersedes #%d. ', $reviewed->{number}))
		if $reviewed;
	# An attempt the API answered with no html_url takes the sentence without
	# the colon, rather than ending it on a colon with nothing after it.  No
	# row reaches this branch: the GitHub double carries html_url on every
	# pull request it holds and GitHub itself answers one on every pull
	# request there is, so it stands for a field that has gone missing rather
	# than for a shape anything produces.
	push @parts, sprintf('Supersedes %s.',
		join(', ', map {
			$_->{html_url}
				? sprintf('#%d, closed without merging: %s',
					$_->{number}, $_->{html_url})
				: sprintf('#%d, closed without merging', $_->{number})
		} @bare))
		if @bare;

	return join("\n\n", @parts);
}

# }}}
# freeze - the approved arm, which writes nothing at all {{{
#
# An approved pull request is frozen, so the branch is left exactly as the
# reviewer read it and every new due commit is held with the reason
# awaiting-merge.  A long-stale approval is the operator's to merge or to
# dismiss, and the run never dismisses one on their behalf.
#
# It answers undef rather than a word, because the outcome is the bare enum
# word held and the qualifier beside it is held_qualifier's to compose, so the
# run, the preview, and pipeline-status all read one phrase from one place.
sub freeze {
	my ($record, $commits) = @_;

	my $pr = $record->{pr};
	$pr->{action} = 'freeze';

	push @{$record->{held}}, {
		control_commit => $_->{control_commit},
		subject        => $_->{subject},
		reason         => 'awaiting-merge',
		number         => $pr->{number},
	} for @$commits;
	$record->{pending} = [];

	return undef;
}

# }}}
# preview - what a dry run would do with this environment's pull request {{{
#
# --dry-run is the only preview, and a preview that could not say what it would
# do with the branch would be worth little, so it reads.  Writing nothing does
# not forbid reading, and only a writing run refuses on a state it cannot read.
# The asymmetry is the point, because a run that guesses wrong leaves a
# proposal standing that nobody asked for, where a preview that guesses wrong
# is read and forgotten.
#
# The title is composed the way the aggregate's own subject is, off the newest
# due commit's abbreviated control sha, so the line the operator reads here is
# the line the pull request would carry.  It is composed into a local and never
# goes back onto the record, because the record's own title is the aggregate's
# bare subject and this run writes no aggregate.  The supersedes list is read
# off the record rather than off the answer, for the reason every guard in the
# arm above carries, which is that the answer is undef for a run given no token
# and the record already holds the one copy every reader takes.
#
# It answers undef, because nothing propagated.  The renderer settles an
# environment with commits due as one that would propagate, and a word written
# here would put a fact about a run that never happened onto the record.
sub preview {
	my ($git, $record, %opts) = @_;

	my $env     = $opts{env};
	my $commits = $opts{commits} || [];
	my $pr      = $record->{pr}
		or bug("Genesis::CI::PullRequest::preview was handed %s, which the ".
		       "walk composed no pull request branch for", $record->{env});
	my $newest  = $commits->[-1]
		or bug("Genesis::CI::PullRequest::preview was handed no due commit ".
		       "to title %s's pull request from", $record->{env});

	# The rebuild is the one action left to predict.  Nothing due and the
	# freeze each took their own exit above this, and every other exit from
	# the arm names what it would do with the branch, so a preview that named nothing
	# would leave a reader of the record unable to tell an unset field from an
	# arm that never ran.
	$pr->{action} = 'rebuild';

	# The composed title goes into a local rather than onto the record, as the
	# sync's does, because the record's own title is the aggregate's bare
	# subject and a reader that met both forms would have to know which kind of
	# run had filled the field.
	my $title = title_for(
		Genesis::CI::Marker::build(
			$git->sha($newest->{control_commit}, short => 1), $env->name),
		$pr->{superseded});

	info "  #C{%s}: would title the pull request #G{%s}", $env->name, $title;

	return undef if $opts{state};

	# No token, so there was nothing to read and nothing to check the branch
	# this prediction rests on.  A writing run has something to lose by
	# guessing and refuses; this one says plainly what went unread and carries
	# on, because a preview that refused would tell the operator less than a
	# preview that answered with its own caveat attached.
	info "  #C{%s}: the review state is unread, because no GitHub token is ".
		"set, so this prediction of #C{%s} is unverified",
		$env->name, $pr->{branch};

	return undef;
}

# }}}
# forget_lost_branch - the refs left over from a branch R no longer has {{{
#
# R is authoritative for whether the pull request branch exists, because the
# branch is derived state this run publishes and nobody else keeps.  A branch
# somebody removed there leaves two refs behind in the clone, the local one and
# the remote-tracking one, and both of them say R still has it until something
# asks R.  The tracking ref is the one that costs, because the expected tip is
# read off it and a lease against a value R has not got is refused on this run
# and on every run after it.
#
# So R is asked first, before the tip is read, and where the answer is that the
# branch is gone both refs go with it.  The local ref goes too, because it is
# derived from a branch that no longer exists and the next creation would
# otherwise meet a name that is already taken, which is the second-cycle
# failure this closes.  The switch below cuts the branch again from the
# deployment branch, which is where it comes from every run anyway.
#
# R is asked by ls-remote and not by a fetch, which matters.  A fetch would
# bring the tracking ref up to date, and the expected tip read just below is
# the one thing in the run that has to be read off a ref nobody refreshed,
# because it is what catches a teammate who moved the branch after this run
# read it.  The probe answers the existence question without touching a ref,
# which is the whole of what is wanted here.
#
# It answers whether R has lost the branch, and a preview gets that answer
# with neither ref taken off, because a ref removed is a write like any other.
# An ls-remote that could not be run says nothing about the branch, and an
# unreachable remote is the publish's to answer, so nothing is taken off on
# the strength of a probe that failed.
sub forget_lost_branch {
	my ($git, $branch, %opts) = @_;
	my $remote = $git->pipeline_remote;
	return 0 unless $git->branch_exists("$remote/$branch")
		|| $git->branch_exists($branch);

	my $on_remote = eval {$git->remote_branch_exists($branch)};
	return 0 unless defined $on_remote;
	return 0 if $on_remote;
	return 1 if $opts{dry_run};

	$git->forget_branch($branch);
	$git->delete_branch($branch) if $git->branch_exists($branch);
	return 1;
}

# }}}
# expected_tip - the value on R the publish will push against {{{
#
# It is read at the run's refresh and nowhere else, because reading it again
# at the push would close no window at all.  What the arm does next is fetch
# the branch and rewrite it, so a read taken after that would name the value
# this run is about to overwrite and would lease the branch against whatever a
# teammate had just put there.
#
# An absent branch has no expected tip, which is how the publish tells a first
# push from a rewrite, and _push_one turns that undef into the empty object
# name.  The remote is asked for by name rather than spelled origin, because
# align_with_remote a few lines above reads the same ref through the same
# accessor and the two must not disagree about which remote R is.
#
# The existence question goes through branch_exists, which remembers the
# answer it gave, so this reader is right only because the run's refresh
# deletes the tracking name from that cache for every branch it fetched.
# A run that asked about the tracking ref before the refresh would otherwise
# be handed that miss here and lease a branch the remote does carry against
# nothing.  Narrowing that invalidation would give this reader and
# align_with_remote a stale miss apiece.
sub expected_tip {
	my ($git, $pr_branch) = @_;
	my $remote = $git->pipeline_remote;
	return undef unless $git->branch_exists("$remote/$pr_branch");
	return $git->rev_parse("$remote/$pr_branch");
}

# }}}
# discard_report - the commits on the branch this run did not write {{{
#
# The branch is derived state, reproducible from the deployment branch and the
# due commits, so the rebuild is right.  I4 still forbids resolving a
# divergence silently, so what the rebuild is about to destroy is counted and
# its authors named first.
#
# A commit this run's own kind wrote carries a marker naming a control commit,
# so anything above the deployment branch without one was pushed by hand.  The
# marker is asked for without naming an environment, because a commit carrying
# any marker at all was written by a propagate run and none of them is a hand
# push.
#
# Both refs are local, which is right: the caller has just brought the local
# pull request branch level with R, and the deployment branch's local ref is
# the one the delivery is about to be made from.  Reading origin/ on one side
# and the working ref on the other would compare two different moments.
sub discard_report {
	my ($git, $branch, $base) = @_;
	return undef unless $git->branch_exists($branch);

	# One walk answers all three fields.  log_subjects splits a record into
	# the sha and everything after the first unit separator, so a format
	# carrying the author between the sha and the body leaves the author at
	# the head of what comes back and the message behind it.  A call per
	# commit would read the same range once for the subjects and once more
	# for every markerless commit in it.
	my (%authors, $count);
	for my $entry ($git->log_subjects("$base..$branch",
			body => 1, format => '%H%x1f%an%x1f%B')) {
		my ($author, $message) = split /\x1f/, $entry->{message}, 2;
		next if Genesis::CI::Marker::in_text($message // '');
		# A set rather than a tally, because nothing reads a count per
		# author and a tally implies one is available.
		$authors{$author} = 1 if defined $author && length $author;
		$count++;
	}
	return undef unless $count;

	return {count => $count, authors => [sort keys %authors]};
}

# }}}
# discard_line - the qualifier the report prints beside the outcome {{{
#
# The by clause is rendered only where there is a name to put in it.  git
# refuses an empty author, so the nameless case is not one an operator will
# meet, but the reader above counts a commit whose author it could not read
# and a clause composed unconditionally would render "by ," on it.
sub discard_line {
	my ($branch, $report) = @_;
	my @authors = @{$report->{authors} || []};
	return sprintf(
		"%d commit%s on %s that this run did not write,%s discarded by ".
		"the rebuild",
		$report->{count}, $report->{count} == 1 ? '' : 's', $branch,
		@authors ? sprintf(' by %s,', join(', ', @authors)) : ''
	);
}

# }}}
# settled - true when the rebuilt branch equals R's by marker and by tree {{{
#
# Idempotency is the marker walk on both branches, so the question is not
# what the tip's subject says but which control commit the newest marker on
# each branch names, and whether the tree we would write is the tree that is
# already there.  A squash, an amend, and a rewritten subject all keep the
# marker in the body, and a coincidental short hash in somebody else's subject
# is not a marker at all.
#
# The remote is asked for by name rather than spelled origin, for the reason
# expected_tip gives: align_with_remote has just read the same ref through the
# same accessor, and the two must not disagree about which remote R is.  A
# clone with no remote has no branch on R to be settled against, which is the
# first push rather than a repeat of one.
sub settled {
	my ($git, $pr_branch, $newest, $tree) = @_;
	my $remote = $git->pipeline_remote;
	return 0 unless $git->branch_exists("$remote/$pr_branch");

	my $marker = Genesis::CI::Marker::newest($git, "$remote/$pr_branch");
	return 0 unless $marker && $marker eq $newest;

	# The read is defined because of the two questions above it.  A ref git
	# cannot resolve answers nothing now rather than git's own complaint,
	# and this comparison would meet that nothing as an uninitialized value.
	# It cannot: the marker walk two lines up read commits off this very
	# ref and answered one, so the ref was there, and nothing between the
	# two reads fetches or prunes.
	return $git->rev_parse("$remote/$pr_branch^{tree}") eq $tree ? 1 : 0;
}

# }}}
# carry_state - what the reader answered, put onto the record's own pull request {{{
#
# The four fields the record keeps from pr_state, written in one place.  The
# arm below carries them so that the publish, the sync, and the run's report
# read one answer rather than asking the API again, and genesis pipeline-status
# carries the same four onto the same record for its own column.  Two copies of
# this assignment are how the two commands would come to hold different keys.
#
# A state of undef is a run that had no client to read one with, and it clears
# the fields rather than leaving whatever a caller had put there, because a
# reader that met a stale number would report a pull request nobody had looked
# for.  The superseded list is emptied rather than undefined, since every
# reader of it walks it.
sub carry_state {
	my ($record, $state) = @_;

	my $pr = $record->{pr} or return $record;
	$pr->{state}      = $state ? $state->{state}      : undef;
	$pr->{number}     = $state ? $state->{number}     : undef;
	$pr->{url}        = $state ? $state->{url}        : undef;
	$pr->{superseded} = $state ? $state->{superseded} : [];

	return $record;
}

# }}}
# state_for_scope - one client, and what the API says about each branch {{{
#
# The run's one GitHub client and one reading per environment, for the two
# commands that both need them.  propagate selects the environments whose
# policy asks for a pull request and refuses where the API will not answer;
# pipeline-status selects the environments the walk seeded a branch for and
# degrades instead.  The selecting is the caller's, because those are
# different questions, and the refusing is the caller's for the same reason,
# so what is shared is the building and the reading and nothing else.
#
# An environment that holds a proposed record and whose policy no longer asks
# for a pull request does not earn a client here.  The design draws the rule
# wider than that, counting a proposed record as reason enough to ask the
# API, and both commands narrow it the same way, so such an environment reads
# its proposed record unvalidated in both rather than in one.
#
# The client goes back beside the answer, because the walk reads a marker a
# squash merge dropped out of the merged pull request itself and wants the
# client to read it with.  The owner and repository pair goes back too, since
# the caller that syncs a pull request at the end of its run needs the pair
# the client was built against and the block resolves once and keeps its
# answer.
#
# stop is asked after each environment is read.  A client that could not be
# read once is not one a caller should keep asking, and a caller that means
# to stop there says so rather than reading every environment and throwing
# the rest away.
sub state_for_scope {
	my ($top, %opts) = @_;

	my $envs   = $opts{envs} || [];
	my $refuse = $opts{refuse};
	my $stop   = $opts{stop};

	return (undef, undef, {}) unless @$envs;

	my $github = client_for_run($top,
		records => [map {{
			env => $_->{env},
			pr  => $_->{pr_branch} ? {branch => $_->{pr_branch}} : undef,
		}} @$envs],
		refuse  => $refuse,
		dry_run => $opts{dry_run});
	return (undef, undef, {}) unless $github;

	my $owner_repo = $top->source_control_repository;
	return ($github, $owner_repo, {}) unless $owner_repo;

	# The three fields pr_state reads and no more, which is what lets the
	# state be read before the walk has composed a record of its own.
	my %state_of;
	for my $env (@$envs) {
		$state_of{$env->{env}} = pr_state($github, $owner_repo, {
			env    => $env->{env},
			branch => $env->{branch},
			pr     => {branch => $env->{pr_branch}},
		}, refuse => $refuse);
		last if $stop && $stop->();
	}

	return ($github, $owner_repo, \%state_of);
}

# }}}
# deliver - the pull request arm for one environment {{{
#
# The branch carries exactly one commit above the deployment branch, so the
# arm resets it to the deployment branch's tip and calls the single writer
# once, at the newest due commit's source.  A delivery is a mirror, so the
# mirror of the newest commit is the whole aggregate's tree, and the two
# index assertions run against that same commit.
#
# It answers the environment's outcome word, or undef where the report is to
# settle the environment itself, which is what a freeze answers.
sub deliver {
	my ($session, $record, %opts) = @_;

	my $env     = $opts{env};
	my $git     = $session->git;
	my $remote  = $session->remote;
	my $commits = $opts{commits} || [];
	my $state   = $opts{state};
	my $pr      = $record->{pr}
		or bug("Genesis::CI::PullRequest::deliver was handed %s, which the ".
		       "walk composed no pull request branch for", $record->{env});

	# What the reader answered about the pull request, carried onto the
	# record before any arm is taken, so the publish, the sync, and the
	# report all read one answer rather than asking the API again.
	carry_state($record, $state);

	# R is asked about the branch before its tip is read, because a branch R
	# has lost leaves refs behind that would otherwise be read as R's own.
	forget_lost_branch($git, $pr->{branch}, dry_run => $opts{dry_run});

	# Recorded above everything the arm writes, so the value the publish is
	# handed is the one the rest of the arm reasoned from, and not the one the
	# arm's own rewrite leaves behind.
	# The run's snapshot of R where it took one: a task's clone tracks no
	# pull request branch, so its tracking ref would lease against absence.
	$pr->{expected} = exists $opts{remote_tip}
		? $opts{remote_tip}
		: expected_tip($git, $pr->{branch});

	# Nothing is due, because the walk found a marker at or past the commit
	# the proposed record names, so the record goes and the branch stands
	# (D111).  The run never deletes a branch it is not recreating: the next
	# delivery rebuilds this one in place under its lease whether it stands
	# or not, so removing it bought nothing but a second kind of push.
	#
	# An environment holding commits is the one shape where nothing due does
	# not mean the pull request is finished with.  The walk sends every held
	# commit to held and leaves nothing pending, so a guard reading the due
	# list alone would clear the record of a pull request that is still open
	# and is what the hold is waiting on.  The held list is read off the
	# record, which the walk filled before this arm was called.
	unless (@$commits) {
		$env->clear_proposed
			if !$opts{dry_run} && !@{$record->{held} || []}
			&& $env->proposed_record;
		return 'idempotent';
	}

	# The approved arm, which answers undef, so the report settles the
	# environment as held with the qualifier held_qualifier composes.
	#
	# The state is read off the record rather than off the answer itself, for
	# the reason the supersedes guard below carries: the answer is undef for a
	# run given no token at all, and the record already holds the one copy
	# every reader here takes.
	return freeze($record, $commits)
		if ($pr->{state} // '') eq 'approved';

	# A preview writes nothing, and everything below this line writes, because
	# the switch cuts a branch, the reset moves one, and the single writer
	# commits.  So the arm stops here and answers nothing, and the report
	# settles the environment as one that would propagate, which is the answer
	# the direct arm's preview gives and for the reason its own comment states.
	# A word written here would put a fact about a run that never happened onto
	# the record, and every reader of that field would then have to know which
	# kind of run had filled it.
	#
	# What it owes the operator before it stops is what it would have titled
	# the pull request, and what it could not read, which preview says.
	return preview($git, $record,
		env     => $env,
		commits => $commits,
		state   => $state,
	) if $opts{dry_run};

	# The switch cuts the branch where neither side holds it, because it is
	# derived state and the deployment branch is what it is derived from, and
	# the session records the absence so the reset can take it off again.
	$session->switch($pr->{branch}, create_from => $record->{branch});
	align_with_remote($git, $pr->{branch});

	# Read what we are about to destroy before we destroy it, because the
	# rebuild is right and silence about it is not (I4).
	if (my $discarded = discard_report($git, $pr->{branch}, $record->{branch})) {
		$pr->{discarded} = $discarded;
		note_detail($record, discard_line($pr->{branch}, $discarded));
	}

	$git->reset_hard($record->{branch});

	# The newest due commit's own control sha, under the name the walk gives
	# it on each pending entry, which is control_commit and not sha.
	my $newest  = $commits->[-1];
	my $source  = $newest->{control_commit};
	my %body;

	# A gate ends the delivery, so the walk has already trimmed the list to it.
	# What the paragraph is decided by is the environment's gate state as the
	# walk left it on the record, and not whether the newest commit delivered
	# is itself the gate.  gate_state reads the trailer over every control
	# commit in range whatever it touched, so a gate that changes nothing in
	# this environment's propagation set holds every commit after it while
	# never becoming a pending entry at all, which is the ordinary shape once
	# several environments share one control branch.  The aggregate then ends
	# before the gate rather than at it, and the body still owes a reviewer the
	# reason it stops there.
	#
	# The count is of what this gate holds for this environment and not of
	# everything held, for the reason Genesis::CI::Report::hold_detail gives
	# about its own count: a commit stopped for another reason is reported
	# under that reason, and counting it here would name it twice.
	#
	# The delivered commits are asked only where the gate holds nothing, which
	# is a gate standing on control's own tip.  There is no held entry to read
	# it off then, and the gate's own pending entry carries the marks.
	#
	# The first gate-ahead entry is the only gate there is to read.  The walk
	# takes the oldest unreleased gate in the range and stops at it
	# (Genesis::CI::Walk.pm ~1212-1222), because a second gate behind the
	# first is reached only once the first is cleared, so one walk of one
	# environment marks its entries with one gate and never two.
	my @gated = grep {($_->{reason} // '') eq 'gate-ahead'}
		@{$record->{held} || []};
	my ($gate) = @gated;
	($gate) = grep {$_->{gate}} @$commits unless $gate;
	$body{gate} = gate_line($gate, {
		count => scalar @gated,
		env   => $record->{env},
	}) if $gate;

	# When every pull request for this environment was closed without merging,
	# the next one supersedes them, and the old branch is rebuilt in place
	# rather than left standing, because it is derived state.
	#
	# The state is read off the record rather than off the answer itself,
	# because the answer is undef for a run given no token at all and the
	# record already carries the one copy every reader here takes.
	$body{supersedes} = supersedes_paragraph($state->{rejected})
		if ($pr->{state} // '') eq 'closed unmerged';

	# A rebuild that answers a reviewer says so, in the same shape a
	# superseding body quotes a rejection, so a reviewer opening the pull
	# request again reads their own words above the aggregate that answers
	# them.  One renderer writes both, and the opening sentence is the only
	# thing this call site gives it.
	#
	# The state is read off the record for the reason the two guards above
	# carry: the answer is undef for a run given no token at all, and the
	# record already holds the one copy every reader here takes.
	$body{review} = review_paragraph($state->{number}, $state->{review},
		opening => 'Changes were requested')
		if ($pr->{state} // '') eq 'changes requested';

	my $message = aggregate_message($git, $env, $commits, %body);
	my $written = $session->apply_files($source,
		env     => $env,
		message => $message,
		changed => [map {@{$_->{files} || []}} @$commits],
	);

	# The writer has built what we would publish, so the comparison is
	# between two trees rather than between two guesses about them.  A branch
	# we have just reported a discard on is never settled, because the
	# discard is the thing that makes it differ, and a run that skipped it
	# would leave the hand commits standing under a sentence saying they were
	# discarded.  The local branch goes back to what R carries, so the
	# aggregate the writer built above survives nowhere.
	if (!$pr->{discarded}
		&& settled($git, $pr->{branch}, $source,
			$git->rev_parse($written->{commit}.'^{tree}'))) {
		$git->reset_hard("$remote/$pr->{branch}");
		$pr->{action} = 'idempotent';
		return 'idempotent';
	}

	$pr->{action}         = 'rebuild';
	$pr->{commits}        = scalar @$commits;
	$pr->{control_commit} = $source;
	$pr->{title}          = (split /\n/, $message)[0];
	$pr->{body}           = ($message =~ s/^[^\n]*\n\n?//r) =~ s/\s+$//r;
	$pr->{commit}         = $written->{commit};
	$record->{overwrote}  = $written->{overwrote};

	# GitHub reads a pull request's code owners from the branch it is against,
	# so it is that branch that is asked, as it stands before this lands (D217).
	require Genesis::Top;
	($pr->{code_owners}) = Genesis::Top->codeowners_at($git, $record->{branch});

	return 'propagated';
}

# }}}
# client_for_run - one GitHub client for the whole run, or none at all {{{
#
# The run builds a client when any environment in scope needs the API and
# not at all when none does, which matters for a job that runs on every
# control change.  An environment needs it when it has a proposed record or
# would deliver into a pull request, whatever its hold state, because a hold
# set while a pull request was open leaves that pull request to be read.
#
# Both facts are read off the records the caller hands in.  pr is set for every
# environment whose repository policy asks for a pull request, and proposed is
# the environment's own pointer at an open pull request, so nothing here asks
# the topology a second time.
#
# The pair the client targets is the one the source-control block resolves, so
# an override is honoured rather than whichever remote git happens to list
# first, and a repository that asks for pull requests and resolves no pair is
# refused by the key to write.  Splitting a pair that is not there would say so
# as an uninitialized-value warning in the middle of a run instead.  A caller
# inside an open session hands its own refusal closure in, as it does to
# pr_state, so the operator is put back on the branch they started from before
# they are told why the run stopped.
sub client_for_run {
	my ($top, %opts) = @_;

	my $records = $opts{records} || [];
	return undef unless grep {$_->{pr} || $_->{proposed}} @$records;

	# A caller whose closure records the refusal and returns instead of
	# exiting gets no client, because there is nothing to point one at.  A
	# read-only report is the one such caller, and it renders every
	# environment as the no-token case rather than ending on it.  The
	# refusal and that answer stand in one block, so a later edit cannot
	# move one of them and leave the other behind.
	my $owner_repo = $top->source_control_repository;
	unless (defined $owner_repo && length $owner_repo) {
		($opts{refuse} || \&bail)->(
			{exitcode => Genesis::Exit::CONFIG},
			"This repository delivers into pull requests, and #C{%s} is not ".
			"set and could not be derived from any git remote.\n\nSet it to ".
			"the #C{owner/repo} pair the pull requests are opened against.",
			'pipeline.source_control.repository'
		);
		return undef;
	}

	# Without a token the review state cannot be read, and what a reviewer
	# decided is what decides whether a pull request branch is rebuilt or
	# frozen, so a writing run refuses rather than guess, at CONFIG because
	# no retry sets a token (D55, noted 2026-10-13).  A preview writes
	# nothing and runs on, saying what a real run would do (D44).  Only an
	# environment that delivers into a pull request asks for the review, so
	# a run whose clients are wanted for proposed records alone is not
	# refused for them.
	unless ($ENV{GITHUB_AUTH_TOKEN}) {
		my @delivering = map {$_->{env} // ()} grep {$_->{pr}} @$records;
		return undef unless grep {$_->{pr}} @$records;
		my $named = @delivering ? join(', ', map {"#C{$_}"} @delivering) : 'this run';
		# Why the store gave none either, where the run asked it (D178).
		my $unstored = $top->pipeline_github_token->{why} // '';
		if ($opts{dry_run}) {
			warning(
				"#C{GITHUB_AUTH_TOKEN} is not set%s, so this preview cannot read ".
				"the review state of the pull requests %s deliver%s into, and a ".
				"real run would refuse until it is set.",
				$unstored, $named, @delivering == 1 ? 's' : '');
			return undef;
		}
		($opts{refuse} || \&bail)->(
			{exitcode => Genesis::Exit::CONFIG},
			"#C{GITHUB_AUTH_TOKEN} is not set%s, so this run cannot read the ".
			"review state of the pull requests %s deliver%s into, and it will ".
			"not guess what to do with %s pull request branch%s.\n\n".
			"Set #C{GITHUB_AUTH_TOKEN} to a token that can read the ".
			"repository's pull requests, and run this again.",
			$unstored, $named, @delivering == 1 ? 's' : '',
			@delivering == 1 ? 'its' : 'their', @delivering == 1 ? '' : 'es');
		return undef;
	}

	my $github = $top->github_client;

	# The client authenticates once as it is built, which is what makes one
	# client serve the whole run rather than one per environment, and it asks
	# the one question no reader below can check for itself: who the token
	# belongs to.  An endpoint that answers and names nobody is answering for
	# somebody else, and the readers cannot tell that from a repository with
	# no pull request open, so a run that took it would propose again what it
	# has already proposed.
	#
	# An API that will not answer at all is not this build's to refuse.  Every
	# failure to read GitHub gets one refusal, at UNAVAILABLE and in the
	# reader's own words, and a bail raised here would stand in front of it
	# with a bare 1 and name a call the operator never made.  A rejected token
	# arrives there too, which is why only the answered case is refused here.
	# The refusal goes through the caller's closure like the pair's above it,
	# because this build stands inside an open session and a bare bail there
	# exits 1 with the operator left on whatever branch the run had switched
	# them to.  It is CONFIG for the same reason the pair's is, because what
	# the operator has to change is the token they set and not the state of
	# the API.
	# As above, a caller that records the refusal and returns gets no client,
	# and the refusal and that answer stand in one block.  A token the
	# endpoint will not name an owner for is one no reader here can trust, so
	# handing it back would answer with a state the refusal has just said
	# nothing can be concluded from.
	#
	# A host that answered twice and neither time as GitHub is refused at its
	# own code, through the same closure, because a reader below would refuse
	# it at UNAVAILABLE as an API that went quiet (D119, noted 2026-10-13).
	my ($who, $why) = $github->get_authorized_user;
	if (Service::Github::Host::refused($why)) {
		_refuse_foreign_host($why, %opts);
		return undef;
	}
	unless ($why || $who) {
		($opts{refuse} || \&bail)->(
			{exitcode => Genesis::Exit::CONFIG},
			"GitHub answered for #C{GITHUB_AUTH_TOKEN} without naming the ".
			"user it belongs to, so verify that it is a valid personal ".
			"access token and that #C{%s} is GitHub itself.",
			$github->base_url
		);
		return undef;
	}

	return $github;
}

# }}}
# pr_state - the pull request and what a reviewer decided about it {{{
#
# Answers the state as one of none, unreviewed, approved, changes requested,
# and closed unmerged, which are the four arms the run takes where a pull
# request exists plus the case where there is no pull request at all.
# merged carries the merged pull requests, which the squash recovery reads,
# rejected carries the closed-unmerged ones themselves so the body can quote
# one, and superseded carries their numbers for the title.  An API that
# cannot answer is not a fifth state but a refusal.
#
# The record it is handed needs three fields and no more, which are the
# environment's name, its deployment branch, and its pull request branch, so
# the run can read every environment's state before the walk has composed a
# record of its own.
sub pr_state {
	my ($github, $owner_repo, $record, %opts) = @_;

	my ($open, $closed);
	eval {
		$open   = $github->open_prs($owner_repo,
			$record->{branch}, $record->{pr}{branch});
		$closed = $github->closed_prs($owner_repo,
			$record->{branch}, $record->{pr}{branch});
		1;
	} or refuse_unreadable($record->{env}, $@, %opts);

	# A caller whose refusal closure records what happened and returns rather
	# than exiting is answered nothing, because there are no listings here to
	# read a state out of.  The read-only report is that caller, and it
	# renders the environment as the no-token case rather than ending on it.
	return undef unless $open && $closed;

	# The one the listing puts first, which GitHub orders newest first, so the
	# run acts on the most recent attempt.  The order is the API's rather than
	# anything asserted here, and the warning names the rest so an operator
	# who meant a different one can close the others.
	if (@$open > 1) {
		warning(
			"Several pull requests are open for #C{%s} from #C{%s}, which are ".
			"%s. Acting on #%d by its review state and leaving the rest alone.",
			$record->{env}, $record->{pr}{branch},
			join(', ', map {'#'.$_->{number}} @$open), $open->[0]{number}
		);
	}

	my @merged   = grep { $_->{merged_at} } @$closed;
	my @rejected = grep { !$_->{merged_at} } @$closed;

	my $pr = @$open ? $open->[0] : undef;
	my $state = !$pr          ? (@rejected ? 'closed unmerged' : 'none')
	          : $pr->{review} ? $pr->{review}{state}
	          :                 'unreviewed';

	return {
		state      => $state,
		number     => $pr ? $pr->{number}   : undef,
		url        => $pr ? $pr->{html_url} : undef,
		title      => $pr ? $pr->{title}    : undef,
		body       => $pr ? $pr->{body}     : undef,
		review     => $pr ? $pr->{review}   : undef,
		rejected   => \@rejected,
		superseded => [map {$_->{number}} @rejected],
		merged     => \@merged,
	};
}

# }}}
# refuse_unreadable - the one refusal, naming the input {{{
#
# The refusal is whole-run, because a run that cannot read what a reviewer
# decided cannot know what it would do with any pull request branch, and it
# takes UNAVAILABLE (69) since the API is the service it could not reach.
# Genesis::Exit declares codes and no subs, so it is raised through bail with
# a named code, the way every other refusal in the tree is.
#
# A caller inside an open session hands its own refusal closure in, so the
# operator is put back on the branch they started from before they are told
# why the run stopped.  A caller with no session leaves it out and the bail
# below speaks for itself.
#
# Every failure of the two readers arrives here and none is passed through.
# They raise their own already-worded message and the status behind it can
# only be read back out of that text, so the refusal quotes what the reader
# said rather than sorting a rejected token from an unreachable API and
# claiming a retry is the answer.  A retry helps some of these and not
# others, and the quoted line is what says which.
#
# The quote is stripped of the reader's own wrapping first, through bail_text,
# which is what every caller quoting a bail it caught inside an eval goes
# through.  Interpolating one whole would give the operator a banner in the
# middle of a paragraph and two wrap widths in one message.
sub refuse_unreadable {
	my ($env, $why, %opts) = @_;

	# A host that does not answer as GitHub is no API that went quiet, and it
	# keeps its own code and words (D119, noted 2026-10-13).
	if (Service::Github::Host::refused($why)) {
		_refuse_foreign_host($why, %opts);
		return;
	}

	my $said = bail_text($why);

	($opts{refuse} || \&bail)->(
		{exitcode => Genesis::Exit::UNAVAILABLE},
		"Could not read the review state of #C{%s}'s pull request from ".
		"GitHub, so this run refuses rather than guess what to do with its ".
		"pull request branch.\n\n%s",
		$env, (length $said ? $said : 'The API did not answer.')
	);
}

# }}}
# _refuse_foreign_host - a host that does not answer as GitHub, in its own words {{{
#
# The caller's closure is handed the host beside the code, because a report
# that softens every refusal into one sentence has to tell this CONFIG from the
# token's (D119, noted 2026-10-13).  bail is handed the code alone, since its
# options go on to the logger.
sub _refuse_foreign_host {
	my ($refusal, %opts) = @_;
	return $opts{refuse}->(
		{exitcode => $refusal->{exitcode}, host => $refusal->{host}},
		'%s', $refusal->{message}
	) if $opts{refuse};
	bail({exitcode => $refusal->{exitcode}}, '%s', $refusal->{message});
}

# }}}
# recover_marker - the marker a merged pull request's title or body carries {{{
#
# Rebase is the only merge method for a pull request into a deployment branch,
# so the aggregate lands unchanged and its marker lands with it.  Where the
# site could not grant the setting, a squash rewrites the subject and the
# body, and the marker is taken back from a pull request Genesis itself wrote,
# so nothing is invented.
#
# The pull request is handed in rather than fetched.  The state query fetched
# every closed one already, so a reader that went back to the API for the text
# would spend a call on an answer the run is holding.
#
# The text is read twice, once for this environment's marker and once for
# whatever environment the markers in it do name.  A text carrying a marker
# for another environment is a different thing from a text carrying none, and
# only the second read tells them apart, so the caller can say which of the
# two it met rather than silently taking the wrong one.  The second read asks
# for names rather than for shas, so a text nothing can be said about is never
# handed back as a drift the caller cannot word.
#
# Both reads go through Genesis::CI::Marker, which is the one reader of the
# marker, and the first goes through its recovery arm so that the sha comes
# back resolved against this repository.  An abbreviated sha would compare
# false against the certified commit and read as pending-deploy on a branch
# that is up to date.  The walk of the ref is capped at nothing, because the
# ref was walked already by the caller and what is wanted here is the text.
sub recover_marker {
	my ($pr, %opts) = @_;

	bug("Genesis::CI::PullRequest::recover_marker was handed no pull request ".
	    "to read %s's marker out of", $opts{env} // 'an environment')
		unless $pr;

	my @texts = grep {defined && length} ($pr->{title}, $pr->{body});
	for my $text (@texts) {
		my $mine = Genesis::CI::Marker::newest($opts{git}, $opts{ref},
			limit => 0, recover_from => $text, env => $opts{env});
		return ($mine, undef) if $mine;
	}
	for my $text (@texts) {
		my @named = Genesis::CI::Marker::envs_in_text($text);
		return (undef, $text) if @named;
	}
	return (undef, undef);
}

# }}}
# certified_marker - the branch's marker, or the one a merge recovered {{{
#
# The walk starts an environment from the newest marker its deployment branch
# carries, so a tip that merged a known pull request without one would start
# again from before the environment existed and propose everything a second
# time.  This is the only place a marker comes from anywhere but the branch,
# and the run says so out loud when it happens.
#
# The branch is asked first and answers alone where it can, which is why the
# ref the walk settled is passed in rather than composed here.  A dry run
# reads the ref a real run would have moved the branch to, and a reader that
# spelled the remote ref itself would answer about a different commit than the
# walk.
#
# The merged pull requests are walked in the order pr_state hands them over,
# which is the order the API lists them in and so is newest first.  The newest
# merge is the one that says where the branch stands now, and an older one
# taken ahead of it would name a commit the branch has already received and
# send the run to propose everything above it a second time.
sub certified_marker {
	my ($git, $github, $record, $state, %opts) = @_;

	my $ref = $opts{ref} // $record->{branch};

	my $marker = Genesis::CI::Marker::newest($git, $ref);
	return $marker if $marker;
	return undef unless $github && $state;

	for my $merged (@{$state->{merged} || []}) {
		my ($sha, $drifted) = recover_marker($merged,
			env => $record->{env}, git => $git, ref => $ref);
		if ($sha) {
			note_detail($record, sprintf(
				'recovered the marker for %s from #%d',
				$record->{env}, $merged->{number}));
			return $sha;
		}
		next unless defined $drifted;

		# A marker for another environment is not this one's, and saying so is
		# the difference between a branch that lost its marker in a squash and
		# a branch somebody merged the wrong pull request into.
		warning(
			"The merged pull request #%d for #C{%s} carries a marker, but it ".
			"names #C{%s} rather than #C{%s}, so it is not taken as this ".
			"environment's marker.",
			$merged->{number}, $record->{env},
			join(', ', Genesis::CI::Marker::envs_in_text($drifted)),
			$record->{env}
		);
	}
	return undef;
}

# }}}
# title_for - the aggregate's subject, with the supersedes list where there is one {{{
#
# The marker goes in the title as well as in the subject, so a squash merge
# keeps it, and the supersedes-title rule names every closed-unmerged attempt
# by number, because a number survives a closed pull request and a deleted
# branch where a branch name does not.
#
# The title is composed on every sync rather than only on the open, which is
# what displaces the earlier rule that an open pull request keeps the title
# it was opened with.  A title left alone names whatever control commit the
# first proposal carried, and a rebuilt branch proposing a newer one would then
# be described by a marker that is no longer true of it.
sub title_for {
	my ($subject, $superseded) = @_;
	return $subject unless $superseded && @$superseded;
	return sprintf('%s (supersedes %s)',
		$subject, join(', ', map {"#$_"} @$superseded));
}

# }}}
# sync_pull_request - open or update the pull request, after its branch is up {{{
#
# It runs after the publish and not inside the arm, because GitHub opens a
# pull request from a branch the remote holds and the pull request branch's
# push is the branch's own at the end of the run.  One call site, so the
# title and the body are composed once and the proposed record is written from
# what the API actually answered.
sub sync_pull_request {
	my ($github, $owner_repo, $record, %opts) = @_;

	my $pr = $record->{pr} or return undef;
	return undef unless ($pr->{action} // '') eq 'rebuild';

	# The composed title goes into a local rather than back onto the record,
	# because the record's own title is what the aggregate's subject said and a
	# second call that read it back would append the supersedes list to a title
	# that already carried it.
	my $title = title_for($pr->{title}, $pr->{superseded});

	$pr->{synced} = $pr->{number} ? 'updated' : 'opened';
	my $answer = $pr->{number}
		? $github->update_pr($owner_repo, $pr->{number},
			title => $title, body => $pr->{body})
		: $github->create_pr($owner_repo,
			head  => $pr->{branch},
			base  => $record->{branch},
			title => $title,
			body  => $pr->{body},
		);

	$pr->{number} = $answer->{number};
	$pr->{url}    = $answer->{html_url};

	$opts{env}->set_proposed(
		control_commit => $pr->{control_commit},
		number         => $pr->{number},
		url            => $pr->{url},
	);
	return $pr;
}

# }}}

1;
# vim: fdm=marker:foldlevel=0:noet
