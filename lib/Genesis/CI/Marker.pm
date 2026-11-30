package Genesis::CI::Marker;

use strict;
use warnings;

use Exporter qw/import/;
use Genesis qw/bug run/;

our @EXPORT_OK = qw/STAGE RELEASE_STAGE/;

# The propagation marker, in one place.  It is the subject "[pipeline]
# control@<sha> -> <env>" on a deployment-branch commit, naming the control
# commit the branch now holds and the receiving environment, and the routing
# contract's provenance rules make it the only claim a branch makes about what
# it carries.  Everything that writes or reads that string goes through this
# module.
our $PREFIX = '[pipeline] control@';

# The head of the one regex, which is everything up to and including the
# control sha.  Both readers of a text splice it rather than writing it again,
# because a second spelling of the anchor, the bullet, or the sha's width is
# how two readers of one string come to disagree about what is a marker.  The
# sha is what it captures, so a reader that wants what follows captures into
# the group after it.
our $HEAD = qr/^[ \t]*(?:[-*][ \t]+)?\Q$PREFIX\E([0-9a-f]{4,40})/m;

# The two trailers a control commit may carry, and the keys we answer them
# under.  Genesis-Stage makes the commit a gate and carries the reason, whose
# hold form reads "hold: <reason>", and Genesis-Release-Stage releases a gate
# by naming its control commit.  It sits here beside the prefix, because both
# are module-level constants and a reader of this file looks for them in one
# place.
#
# The keys are constants rather than bare words, because every other module
# that reads a trailer has to spell one of them and a second module guessing
# at the wire name is how the two come to disagree.  The walk reads the gate
# through them, and pipeline-status reads the same two.
use constant {
	STAGE         => 'stage',
	RELEASE_STAGE => 'release_stage',
};

my %TRAILERS = (
	STAGE()         => 'Genesis-Stage',
	RELEASE_STAGE() => 'Genesis-Release-Stage',
);

# What each commit's message has been read to carry, by repository root and
# full hash: its trailers, and the commits it says it reverts.  A commit
# never changes, so a reading stands for the life of the process.
our %READ;

# seed_subject - the subject of the commit the apply cuts a branch with {{{
sub seed_subject {
	my ($branch) = @_;
	return sprintf('Initialize %s branch [ci skip]', $branch);
}

# }}}
# is_seed - whether a commit message is the apply's seed commit {{{
sub is_seed {
	my ($text) = @_;
	return (($text // '') =~ /\AInitialize \S+ branch \[ci skip\]\s*\z/) ? 1 : 0;
}

# }}}
# build - render the marker subject for one delivery {{{
#
# The sha is written exactly as it is handed over, because only the caller has
# a git handle and knows which abbreviation git resolved for it, and the
# environment is its own name rather than the deployment slug.
sub build {
	my ($control_sha, $env) = @_;

	bug("Genesis::CI::Marker::build needs a control sha, got %s",
		defined $control_sha ? "'$control_sha'" : 'undef')
		unless defined $control_sha && $control_sha =~ /^[0-9a-f]{4,40}$/;
	bug("Genesis::CI::Marker::build needs an environment name")
		unless defined $env && length $env;

	return sprintf('%s%s -> %s', $PREFIX, $control_sha, $env);
}

# }}}
# in_text - the control shas the markers in one commit message name {{{
#
# The one regex.  It anchors to the start of a line, so a subject that
# mentions a short sha in passing can never match, which is the coincidental
# half of H7, and it runs over a whole message rather than a subject, so a
# squash merge that pushed the marker into the body still answers.  One list
# bullet may stand between the anchor and the prefix, because a squash that
# collects several commit subjects writes each of them as a bulleted line and
# the marker is still the marker with a bullet in front of it.  The literal
# prefix rather than the anchor is what defeats a coincidental short sha, so
# the bullet costs nothing.
#
# A sha comes back exactly as its marker carries it, because only a caller
# with a git handle can resolve an abbreviation.  In list context every
# marker in the text answers, in the order the text lists them, which is what
# lets a caller holding that handle weigh several against each other; in
# scalar context the first one does.
#
# A caller that names an environment is answered by the markers addressed to
# that environment alone.  The name is the marker's own second half, so the
# one regex reads it rather than a second regex reading it afterwards, and a
# caller that names nothing gets the pattern it has always got.
#
# The tail carries its own /m, because a compiled pattern spliced into
# another one brings the flags it was compiled with and the outer /m does not
# reach inside it.  Without that flag the anchor below would mean the end of
# the whole text rather than the end of a line, and a marker is rarely the
# last thing a pull request body says.  The carriage return is there for the
# same caller, since the GitHub API commonly hands a body back with its lines
# ending CRLF.
sub in_text {
	my ($text, $env) = @_;
	return wantarray ? () : undef unless defined $text;

	my $tail = defined $env ? qr/[ \t]+->[ \t]+\Q$env\E[ \t\r]*$/m : qr/\b/;

	my @written;
	while ($text =~ /$HEAD$tail/mg) {
		push @written, $1;
	}
	return wantarray ? @written : $written[0];
}

# }}}
# envs_in_text - the environments the markers in one text name {{{
#
# The other half of what in_text reads, for a caller that has to say which
# environment a marker it refused was addressed to.  It shares the head of the
# pattern with in_text, so the two agree about what a marker is, and it reads
# the name off the marker's own second half rather than parsing the string a
# second way.
#
# The names come back sorted and deduplicated, because a squash can collect
# several markers into one body and the operator is being told which
# environments they name rather than how many times each was written.  A text
# whose markers name nothing at all answers empty, which is the one reading
# in_text's environment-free form accepts and this one cannot.
sub envs_in_text {
	my ($text) = @_;
	return () unless defined $text;

	my %named;
	$named{$2}++ while $text =~ /$HEAD[ \t]+->[ \t]+(\S+)[ \t\r]*$/mg;

	# Sorted into a list first, so a caller asking in scalar context is
	# answered how many environments were named rather than by whatever sort
	# happens to hand back where nobody wanted a list.
	my @named = sort keys %named;
	return @named;
}

# }}}
# newest - the control commit the ref's newest marker names {{{
#
# Walks the ref newest first and returns the control commit of the first
# marker it meets, skipping every commit above it that carries none.  A hotfix
# pushed onto a deployment branch by hand is legal and temporary, and it must
# not move what the branch is certified to hold.  There is no fallback to a
# control tip.  A branch with no marker anywhere has been delivered nothing,
# and saying so is the point.
#
# In list context the walk also reports the number of markerless commits it
# passed, which is what the propagate base warns about, and where the answer
# came from.
#
# The recovery arm is the one that answers from anywhere but the ref, and it
# stands at the end of the walk so the branch is always asked first.
sub newest {
	my ($git, $ref, %opts) = @_;

	# A cap of nothing caps the walk at nothing, so there is no commit to
	# read and no marker to find.  The guard asks whether the caller set a
	# cap rather than whether the cap is true, because a caller that said
	# zero meant zero and a truth test hands it an uncapped walk instead.
	#
	# It skips the walk rather than leaving the sub, because a branch the
	# reader never read says no marker exactly as loudly as one it read to
	# the root, and the recovery arm answers for the two of them alike.  A
	# recovery that turned on how far the caller let the walk read would be
	# a recovery about the caller rather than about the branch.
	my $walk = !(defined $opts{limit} && $opts{limit} < 1);

	my @records = $walk ? $git->log_subjects($ref,
		body => 1,
		(defined $opts{limit} ? (limit => $opts{limit}) : ()),
		($opts{paths} ? (paths => $opts{paths}) : ()),
	) : ();

	my $depth = 0;
	for my $record (@records) {
		my @written = in_text($record->{message});
		unless (@written) {
			$depth++;
			next;
		}
		my $sha = _newest_of($git, @written);
		return wantarray ? ($sha, $depth, 'branch') : $sha;
	}

	# The recovery arm.  Where a site could not grant the rebase-only merge
	# method, a squash can rewrite the aggregate's one commit and take the
	# marker with it, and the pull request's body still carries what Genesis
	# itself wrote there.  The branch always answers first, so this arm is
	# reached only on a branch that says nothing at all.  A body is weighed
	# exactly as a commit message is, because a squash of several deliveries
	# leaves several markers in the body too.
	#
	# A body is also the one place the reader takes a marker from that is
	# not a commit on the environment's own branch, and a person may edit it
	# after Genesis wrote it.  A caller that names the environment it is
	# asking about is therefore answered by the markers addressed to that
	# environment alone.
	if (defined $opts{recover_from}) {
		my @written = in_text($opts{recover_from}, $opts{env});
		if (@written) {
			my $sha = _newest_of($git, @written);
			return wantarray ? ($sha, $depth, 'pull-request') : $sha;
		}
	}

	return wantarray ? (undef, $depth, undef) : undef;
}

# }}}
# _newest_of - the newest of the markers one message carries {{{
#
# A squash leaves every delivery's marker in one message, and the two tools
# that write those messages disagree about the order.  Git's own squash lists
# the newest commit first and indents each subject, and GitHub's lists the
# newest last and bullets each subject, so where a marker sits in the text
# says nothing about how new it is.  The markers are weighed by ancestry
# instead, which is a question this repository can answer because the reader
# holds a git handle.
#
# A marker whose commit the repository cannot reach is set aside before the
# weighing rather than during it.  Every ancestry question asked of such a
# sha fails, so a marker left in the comparison and reached first would hold
# the answer and lose each question that followed, and no reachable marker
# under it could ever take the answer back.  Where none of them can be
# reached the first marker stands, which is the order the text gave.
sub _newest_of {
	my ($git, @written) = @_;

	my (@reachable, @unreachable);
	for my $written (@written) {
		my ($sha, $reached) = _resolved($git, $written);
		push @{$reached ? \@reachable : \@unreachable}, $sha;
	}
	return $unreachable[0] unless @reachable;

	my $newest = shift @reachable;
	for my $candidate (@reachable) {
		next if $candidate eq $newest;
		$newest = $candidate if $git->is_ancestor($newest, $candidate);
	}
	return $newest;
}
# }}}

# trailers - the two Genesis trailers one commit carries {{{
#
# Git parses the trailer block, through the %(trailers) format atom, so the
# rules about where a trailer may sit and how a folded value unfolds stay
# git's rather than becoming ours.  One format string carries both keys, with
# a separator of our own between the fields, so git still does every piece of
# key matching and a walk that reads a commit forks git once rather than once
# per key.
#
# Each key is asked for twice, once for the key and once for the value.  The
# value atom prints nothing at all for a trailer written with no reason after
# it, and that is byte for byte what an absent trailer prints, so the key
# atom is what tells presence from absence.  A gate somebody set and left
# blank therefore comes back present and empty rather than vanishing, and the
# caller can refuse it instead of failing open.
#
# The read goes through run rather than through log_subjects, because run
# merges stderr into its output by default and hands back no return code
# there.  A commit this repository cannot resolve would then make git's fatal
# complaint the value of every key, inventing a gate out of an error message.
sub trailers {
	my ($git, $commit) = @_;

	# A commit read in a run, or read here before, is not read again.
	my $known = _read($git, $commit);
	return {%{$known->{trailers}}} if $known && $known->{trailers};

	my ($out, $rc) = run({dir => $git->root, passfail => 0, stderr => 0, output => 'reveal'},
		'git', 'log', '-1', '--format='._trailers_format(), $commit);
	return {} if $rc || !defined $out;

	my $found = _trailers_from($out);
	_remember($git, $commit, trailers => $found);
	return {%$found};
}

# }}}
# reverts - the commits one commit's message says it reverts {{{
#
# git's own revert writes "This reverts commit <hash>." into the body, with
# the full hash, and that line is read as it stands.  A release trailer is
# the other way a gate is released, and trailers answers that one.
sub reverts {
	my ($git, $commit) = @_;

	my $known = _read($git, $commit);
	return @{$known->{reverts}} if $known && $known->{reverts};

	my ($body, $rc) = run({dir => $git->root, passfail => 0, stderr => 0, output => 'reveal'},
		'git', 'log', '--format=%B', '-1', $commit);
	return () if $rc || !defined $body;

	my @named = _reverts_from($body);
	_remember($git, $commit, reverts => \@named);
	return @named;
}

# }}}
# read_commits - read a run of control commits' trailers and reverts at once {{{
#
# A walk asks every commit in its range for its trailers and its reverts.
# Asked one commit at a time that is a git process for each question of each
# commit, and a range that reaches back over a long history, read again for
# every environment that has never deployed, took hours.  Here the run is
# read in two calls whatever its length: one for every commit's trailers,
# and one for the bodies of the few that revert anything.  What is read is
# kept by commit, which never changes, so a commit is read once in a
# process however many ranges hold it.
#
# The commits are a run of control, oldest first, as control_commits
# answers them.  Only those not yet read are asked for, and they are read
# as the first-parent history ending at the newest of them, which is what
# such a run is.  A list that is not one run is still answered: whatever
# the two calls did not cover, trailers and reverts read for themselves.
sub read_commits {
	my ($git, @commits) = @_;

	my $known  = $READ{$git->root} //= {};
	my @unread = grep {!($known->{$_} && $known->{$_}{trailers} && $known->{$_}{reverts})} @commits;
	return unless @unread > 1;

	my $newest = $unread[-1];
	my ($out, $rc) = run({dir => $git->root, passfail => 0, stderr => 0, output => 'reveal'},
		'git', 'log', '--first-parent', '-n', scalar(@unread),
		'--format=%H%x1f%P%x1f'._trailers_format().'%x1e', $newest);
	return if $rc || !defined $out;

	my (%parent, @read);
	for my $record (split /\x1e/, $out) {
		$record =~ s/\A\s+//;
		next unless length $record;
		my ($sha, $parents, $fields) = split /\x1f/, $record, 3;
		next unless defined $sha && $sha =~ /\A[0-9a-f]{40}\z/;
		$parent{$sha} = (split ' ', $parents // '')[0];
		_remember($git, $sha, trailers => _trailers_from($fields // ''));
		push @read, $sha;
	}
	return unless @read;

	# The bodies are asked for only where one names a revert, over the same
	# stretch: from the newest read back to the parent of the oldest read,
	# or to the root where the oldest has none.
	my $before = $parent{$read[-1]};
	my ($bodies, $brc) = run({dir => $git->root, passfail => 0, stderr => 0, output => 'reveal'},
		'git', 'log', '--first-parent', '--fixed-strings', '--grep=This reverts commit',
		'--format=%H%x1f%B%x1e', $newest, (defined $before && length $before ? ("^$before") : ()));
	return if $brc;

	my %reverting;
	for my $record (split /\x1e/, $bodies // '') {
		$record =~ s/\A\s+//;
		my ($sha, $body) = split /\x1f/, $record, 2;
		next unless defined $sha && $sha =~ /\A[0-9a-f]{40}\z/;
		$reverting{$sha} = [_reverts_from($body // '')];
	}
	_remember($git, $_, reverts => $reverting{$_} // []) for @read;
	return;
}

# }}}
# _trailers_format - the format that prints a commit's two trailers, key then value {{{
#
# Each key is asked for twice; see trailers for why.
sub _trailers_format {
	return join('%x1f', map {(
		sprintf('%%(trailers:key=%s,keyonly,separator=%%x2c)', $TRAILERS{$_}),
		sprintf('%%(trailers:key=%s,valueonly,unfold,separator=%%x2c)', $TRAILERS{$_}),
	)} sort keys %TRAILERS);
}

# }}}
# _trailers_from - the trailers in what _trailers_format printed for one commit {{{
sub _trailers_from {
	my ($out) = @_;
	my @keys = sort keys %TRAILERS;

	# The limit of -1 keeps the trailing empty fields, which Perl drops
	# otherwise, and a commit carrying neither trailer is nothing else.
	my @fields = split /\x1f/, $out, -1;

	my %found;
	for my $i (0 .. $#keys) {
		my ($key, $value) = @fields[2 * $i, 2 * $i + 1];
		next unless defined $key && length $key;
		$value = '' unless defined $value;
		$value =~ s/\A\s+//;
		$value =~ s/\s+\z//;
		$found{$keys[$i]} = $value;
	}
	return \%found;
}

# }}}
# _reverts_from - the hashes a commit body says it reverts {{{
sub _reverts_from {
	my ($body) = @_;
	my @named;
	push @named, $1 while $body =~ /This reverts commit ([0-9a-f]{7,40})/g;
	return @named;
}

# }}}
# _read - what a commit has already been read to carry, if it was named in full {{{
sub _read {
	my ($git, $commit) = @_;
	return undef unless defined $commit && $commit =~ /\A[0-9a-f]{40}\z/;
	return $READ{$git->root}{$commit};
}

# }}}
# _remember - keep what a commit was read to carry {{{
#
# Only under a full hash, which names one commit for good.  A branch name or
# a short hash can come to name another, so a reading asked for by one is
# given and not kept.
sub _remember {
	my ($git, $commit, %read) = @_;
	return unless defined $commit && $commit =~ /\A[0-9a-f]{40}\z/;
	$READ{$git->root}{$commit}{$_} = $read{$_} for keys %read;
	return;
}

# }}}
# _resolved - expand a marker's sha where this repository holds the commit {{{
#
# A marker is meaningful only where its commit is fetchable, which is the
# seventh provenance rule, and a repository that cannot reach it yet still
# has to hand the caller what the marker actually says.
#
# The question is asked of rev-parse rather than of Service::Git's sha,
# because sha echoes an abbreviation this repository cannot reach straight
# back with git's complaint on stderr, and the answer wanted here is whether
# the commit is present at all.
#
# That answer is worth more than the sha to a caller weighing several markers
# against each other, because an unreachable sha can be weighed against
# nothing, so list context hands the reach back beside the sha.
sub _resolved {
	my ($git, $written) = @_;

	my ($full, $rc) = run({dir => $git->root, passfail => 0, output => 'reveal'},
		'git', 'rev-parse', '--verify', '--quiet', "$written^{commit}");
	chomp $full if defined $full;
	my $reached = !$rc && defined $full && $full =~ /^[0-9a-f]{40}$/ ? 1 : 0;

	my $sha = $reached ? $full : $written;
	return wantarray ? ($sha, $reached) : $sha;
}

# }}}

1;
