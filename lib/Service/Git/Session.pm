package Service::Git::Session;

# The branch session: one object owns "leave the current branch, do work,
# come back", and nothing outside it switches branches.  It belongs to one
# Service::Git handle and so to one working tree, which is what keys I9.

use strict;
use warnings;

use Genesis qw/bail bug trace/;
use Genesis::CI::Marker ();
use Genesis::CI::RunFailure qw/one_line/;
use Genesis::Exit qw/TEMPFAIL DATAERR SOFTWARE/;
use Cwd qw/getcwd/;
use Fcntl qw/:flock/;
use IO::Handle;

# run - the git service's run, so a session's git output is revealed too {{{
sub run {
	require Service::Git;
	return Service::Git::run(@_);
}

# }}}
### Constructor {{{

# new - build a session on one handle, without opening it {{{
#
# The control option is the branch abort never resets, which is I2 as the
# reset rule now stands.  The session is told the name rather than reading it,
# so building one costs no read of the repository's configuration.
sub new {
	my ($class, $git, %opts) = @_;
	bail("A branch session needs a Service::Git handle") unless $git;
	return bless {
		git       => $git,
		control   => $opts{control},
		remote    => $git->_remote_for($opts{remote}, 'session'),
		active    => 0,
		finished  => 0,
		origin    => undef,
		on        => undef,
		switched  => {},
		committed => {},
		lock      => undef,
		aborted_clean => 0,
	}, $class;
}

# }}}
# }}}

### Accessors {{{

# git - the handle this session was built on {{{
#
# A caller that writes already holds the session, and reaching git
# through it keeps that caller from building a second handle for the same
# working tree, which would key a second session and break I9.
sub git { $_[0]->{git} }

# }}}
# remote - the remote the caller named, which the session resets against {{{
#
# Service::Git cannot read the configuration that says which remote it is, so
# the caller that can names it when it builds the session (D29).
sub remote { $_[0]->{remote} }

# }}}
# active - is this session open {{{
sub active { $_[0]->{active} }

# }}}
# finished - did finish complete its clean path {{{
#
# A finished session is the precondition for the post-deploy child, so a
# session that went out through abort answers false here and the child is
# never spawned behind a run that failed.
sub finished { $_[0]->{finished} ? 1 : 0 }

# }}}
# aborted_clean - did abort do everything it came to do {{{
#
# The last-resort net reads this to decide whether to say anything, and it
# asks for it rather than reaching into the hash, because a reader outside
# the class that knows the field's name is a second place the field is
# spelled.
sub aborted_clean { $_[0]->{aborted_clean} ? 1 : 0 }

# }}}
# origin - the branch, the HEAD sha, and the cwd begin recorded {{{
sub origin { $_[0]->{origin} }

# }}}
# on - the branch or commit the session last switched to {{{
sub on { $_[0]->{on} }

# }}}
# modified_paths - the tracked paths that are modified or staged now {{{
#
# The words are git's own, out of `git status --porcelain`, so a caller naming
# them to an operator names what the operator would see.  Untracked files are
# left out, because they block nothing, and this is the one reader the three
# verbs and the deploy all ask, so the list an operator is shown is the same
# list wherever they are shown it.
sub modified_paths {
	my ($self) = @_;
	return modified_paths_of($self->{git});
}

# }}}
# modified_paths_of - the same list, for a caller holding only a handle {{{
#
# The deploy asserts the clean-tree precondition itself on the two arms of the
# gate that open no session, so it has a handle and no session to ask, and the
# list it names has to be the list the session would have named, because one
# state described twice is a state an operator fixes twice.  It is a plain
# function rather than a method, called by its full name, because there is no
# session for it to be a method on.
sub modified_paths_of {
	my ($git) = @_;
	my $status = $git->status;
	return [sort grep {($status->{$_} // '') !~ /^\?\?/} keys %$status];
}

# }}}
# committed_branches - the branches this session committed to {{{
#
# The writer does not say what it wrote, so the session works that out for
# itself rather than being told.  A branch whose tip differs from the tip
# recorded at switch is one this session committed to, which is exactly the
# set the abort resets back to T, and a branch the writer recorded outright
# joins it, because a commit can leave a tip where it was.
#
# Control is filtered out of both halves.  I2 keeps committed work on control
# whole, so control is never in the set the abort resets, however it got
# there.
sub committed_branches {
	my ($self) = @_;
	my $git = $self->{git};
	my $control = $self->{control} // '';

	my %moved = map {($_ => 1)} grep {
		my $now = eval { $git->sha($_) } // '';
		$now && $now ne ($self->{switched}{$_} // '');
	} keys %{$self->{switched}};

	return grep {$_ ne $control}
		sort keys %{{%{$self->{committed}}, %moved}};
}

# }}}
# }}}

### The verbs {{{

# begin - the pre-flight, the clean assertion, and the record {{{
#
# No lock is taken here.  The lock guards switching and switch takes it, so
# a command that opens a session and never switches never touches it.
sub begin {
	my ($self) = @_;
	my $git = $self->{git};

	# I9: within one working tree sessions are sequential and never nested.
	# A command that needs control after a deployment branch finishes the
	# first session before it begins the second.
	bail(
		"A branch session is already open in #C{%s}.\n\n".
		"Sessions are sequential and are never nested, so a command that ".
		"needs another branch finishes the open session first.",
		$git->root
	) if $self->{active};

	$git->preflight;

	# Clean means what is_clean means, which is no tracked modification and
	# nothing staged, with untracked files ignored.  An operator's scratch
	# file blocks no session, and no session removes one.
	unless ($git->is_clean) {
		my @dirty = @{$self->modified_paths};
		bail(
			"Working tree has uncommitted changes, and this command switches ".
			"branches.\n\nCommit or stash them first:\n%s",
			join("", map {"  - $_\n"} @dirty)
		);
	}

	$self->{origin} = {
		branch => $git->current_branch,
		head   => $git->sha('HEAD'),
		cwd    => getcwd(),
	};

	# begin stands the process on the repository root.  A switch to a
	# deployment branch removes whatever that branch does not carry, and a
	# process left standing in a directory that is gone resolves every later
	# relative path against nothing, which reaches an operator as a wall of
	# warnings from the path humaniser rather than as anything they can act
	# on.  The operator's own shell is untouched by a child's chdir, and
	# every run inside the session resolves from the root anyway.
	#
	# The process does not stay there for the length of the session.  switch
	# puts it back in the directory recorded just above, and finish and abort
	# put it back through _restore, each of them wherever that directory is
	# still there and each of them leaving it on the root where it is not.
	my $root = $git->root;
	if ($self->{origin}{cwd} ne $root
			&& index($self->{origin}{cwd}, "$root/") == 0) {
		chdir($root)
			or bail("Unable to enter git root %s: %s", $root, $!);
	}
	# Everything the last session recorded is cleared here rather than at
	# finish, because the handle hands out one session and a caller that
	# opens a second one would otherwise read the first one's answers: a
	# session still open would say it had finished, one that had not
	# switched would name the branch the last one stood on, and an abort
	# would reset a branch an earlier session wrote.
	$self->{active}        = 1;
	$self->{finished}      = 0;
	$self->{on}            = undef;
	$self->{switched}      = {};
	$self->{committed}     = {};
	$self->{aborted_clean} = 0;
	$self->_register_net;

	trace("Service::Git::Session: began on %s", $self->{origin}{branch});
	return $self;
}

# }}}
# switch - change to a branch or stand on a commit {{{
#
# Runs from the repository root, because the branch being checked out may
# not carry the directory we are standing in, and returns to the directory
# begin recorded only if the checkout kept it.
#
# The lock is taken here and nowhere else, because it guards switching alone.
# A command that never switches never touches it, so a kit hook that shells
# out to genesis inside a deploy is unaffected while one that tries to switch
# under that deploy is refused by name.  The directory we came from is handed
# along, so a refusal stands us back where we were rather than leaving us at
# the root.
#
# Both flags share this one path.  --redeploy checks the deployed commit out
# and deploys it, --as-deployed checks the same commit out for a secrets
# command, and finish restores the branch begin recorded either way, so a
# detached HEAD never outlives the session.  Standing on a commit is safe
# because begin asserted the tree clean and finish catches anything that wrote
# into it.
#
# The tip is recorded for a branch and not for a commit, because the record
# is what committed_branches reads to say which branches this session moved
# and a commit is not one of them.
sub switch {
	my ($self, $target, %opts) = @_;
	my $git = $self->{git};
	bail("A branch change was attempted with no session open in %s.",
		$git->root) unless $self->{active};

	# Asked before anything moves, so a record naming a commit this
	# repository does not have is refused with the working tree still
	# exactly as the operator left it.
	my $is_branch = $self->_is_branch($target);

	# The switch may also have to cut a derived branch.  A pull request branch
	# is rebuilt from the deployment branch on every run, so the first run for
	# an environment asks to stand on a name neither side holds, and
	# create_from is what the caller says to cut it from.  The absence is
	# recorded here, before the branch exists, because what the reset owes
	# such a branch is the absence and a branch already cut reads exactly like
	# one that stood before the run.  The cut itself waits for the lock below.
	my $cut = ($is_branch || !defined $opts{create_from})
		? undef : $opts{create_from};
	if (defined $cut) {
		$self->{switched}{$target} = undef
			unless exists $self->{switched}{$target};
		$is_branch = 1;
	}

	$self->_verify_reachable($target, $opts{record}) unless $is_branch;

	# The lock is handed the directory this switch was called in, because a
	# refusal is an exit and I1 has an exit stand where its call came from.
	my $cwd = getcwd();

	# What we owe the caller afterwards is the directory begin recorded, and
	# not the one we are standing in.  begin stood the process on the root,
	# so reading the current directory here would hand every switch that root
	# back and the caller would never see their own directory again.  begin
	# records it before it marks the session active, so a switch that got
	# past the check above always has one, and finish and abort come back to
	# that same directory through _restore.
	my $restore = $self->{origin}{cwd};

	chdir($git->root)
		or bail("Unable to enter git root %s: %s", $git->root, $!);

	$self->_take_lock($cwd);
	$git->create_branch($target, $cut) if defined $cut;
	$self->_through_the_door(sub {
		$is_branch ? $git->checkout($target) : $git->checkout_detached($target);
	});

	# Only where the checkout kept it.  A branch that does not carry that
	# directory takes it away mid-checkout, and standing on the root beats
	# standing in a directory that is gone.
	chdir($restore) if -d $restore;

	$self->{on} = $target;
	# Recorded whether or not the branch exists, so a branch this run created
	# is distinguishable from one that stood before it.  The old form used //=
	# on the value, so an absent branch recorded nothing and the two cases
	# read alike afterwards.
	$self->{switched}{$target} = eval { $git->sha($target) }
		if $is_branch && !exists $self->{switched}{$target};
	return $self;
}

# }}}
# finish - re-read, restore, verify, and release {{{
#
# Re-reads the branch and the cleanliness rather than assuming them, which is
# the restore clause of I7.  A tracked modification here is a defect and not a
# by-product, because the deploy writes no git and the exodus store's own
# cleanup hands the tree back as it found it, so what is left is a kit hook
# that wrote into the repository or a deploy that died before cleaning up.  It
# takes the abort path, which names the files.
sub finish {
	my ($self) = @_;
	my $git = $self->{git};
	return $self unless $self->{active};

	unless ($git->is_clean) {
		my @modified = @{$self->modified_paths};

		# The files are named here, in the error the caller is handed, and
		# abort is told so: one list, in the message that carries the whole
		# story, rather than the same list twice under two headings.
		return $self->abort(sprintf(
			"Something wrote into the repository during this command, which ".
			"it should not have done:\n%s\nThese changes are being discarded.",
			join("", map {"  - $_\n"} @modified)
		), named => 1);
	}

	$self->_restore;
	$self->_release_lock;
	$self->{active}   = 0;
	$self->{finished} = 1;
	return $self;
}

# }}}
# finish_if_clean - finish, or decline and leave the session open {{{
#
# The deploy wants to name the modified files in its own words before it
# decides what to do, so it asks for the finish and is given a false back
# rather than a death.  The session stays open, so the caller can name the
# files through modified_paths and then abort.
#
# The answer is read back off the session rather than assumed from the clean
# tree, so that a true answer means what it says.  finish is a no-op on a
# session that never opened and on one that went out through abort, and
# either of those would otherwise be reported as a finish that happened.
sub finish_if_clean {
	my ($self) = @_;
	return 0 if @{$self->modified_paths};
	$self->finish;
	return $self->finished;
}

# }}}
# abort - discard, reset, restore, verify, and die {{{
#
# What the abort reaches is settled.  Every deployment branch this session
# committed to goes back to where it stood before the run, and control is
# never touched, because committed work on control in L is never discarded.  A
# branch this run itself created is put back by being deleted, which is what
# derived state is owed.  The discard reaches the index as well as the tree,
# which is H1, and it names the modified files before it throws them away so
# the evidence reaches the operator.  Nothing here removes an untracked file,
# so an operator's scratch file survives.
sub abort {
	my ($self, $error, %opts) = @_;
	my $git = $self->{git};
	$error = 'the session was aborted' unless defined $error && length $error;
	$error =~ s/\s+$//;

	unless ($self->{active}) {
		# The caller's exit code carries here as it does below.  Nothing
		# reaches this today, because the one production caller guards on
		# the session being active, but a caller that asked for TEMPFAIL
		# and got 1 would be told the wrong thing about its own failure.
		bail({exitcode => $opts{exitcode}}, "%s", $error);
	}
	$self->{active} = 0;

	# Name what is about to go, before it goes, unless the caller has named
	# it already in the error it handed us, which finish does.
	my @modified = @{$self->modified_paths};
	Genesis::error("Discarding uncommitted changes in #C{%s}:\n%s",
		$git->root, join("", map {"  - $_\n"} @modified))
		if @modified && !$opts{named};

	my @reset = $self->committed_branches;
	my $discard_error;
	my $restore_error;
	my @restore_errors;
	eval {
		chdir($git->root)
			or die sprintf("unable to enter the git root %s: %s\n",
				$git->root, $!);

		# The tree and the index both, which is the half the baseline
		# cleanup missed.  The answer is read rather than dropped: a
		# discard that failed leaves those changes in the tree, every
		# reset and checkout below would fail over them, and carrying on
		# in silence would either stand the operator back on control with
		# somebody else's changes or leave them the failed checkout to
		# puzzle out.
		unless (run({ dir => $git->root, passfail => 1 },
			'git', 'reset', '--hard', 'HEAD')) {
			$discard_error = 1;
			die "the discard failed\n";
		}

		# Every branch this session wrote goes back through the same
		# restore a declined publish goes through, so the three cases end
		# alike whichever way the run ended: a branch the remote holds
		# goes back to the remote's tip, a branch it does not goes back
		# to the tip this session read at the switch, and a branch this
		# run created is deleted.  The restore steps the tree off such a
		# branch itself, because git will not delete the one it stands
		# on.
		#
		# Control never reaches the restore, which refuses it by name.
		# committed_branches has already filtered it out, so the arm
		# below is the guard for a set that somehow carries it rather
		# than a path the abort takes.
		#
		# Each branch goes back inside an eval of its own, and so does
		# the return to the operator's branch, because the two halves
		# answer for different things and one of them failing is no
		# reason to skip the other.  Run as one, a failed return would
		# leave every branch at the run's tip, and a failed reset would
		# leave the operator standing on a branch they never chose.
		# Every error that is raised is collected and reported.
		for my $branch (@reset) {
			eval {
				defined $self->{control} && $branch eq $self->{control}
					? $self->_reset_to_remote($branch)
					: $self->restore_branch($branch);
				1;
			} or push @restore_errors, $@;
		}
		eval {$self->_restore; 1} or push @restore_errors, $@;
		1;
	} or do {
		push @restore_errors, $@ || 'the restore failed for an unknown reason';
	};

	if (@restore_errors) {
		$restore_error = join("\n", map {s/\s+$//r} grep {/\S/} @restore_errors);
	}

	$self->_release_lock;

	# What the abort managed, recorded before it throws.  Every path out of
	# here is a bail, so a caller that needs the answer has nowhere else to
	# read it, and the net is exactly that caller: it drops its notice on a
	# run that was already failing, but only where the abort did what it
	# came for.  Asking the branch instead would answer yes to a discard
	# that failed in a session that never switched, and to a restore whose
	# checkout landed but whose return to the recorded directory did not.
	$self->{aborted_clean} = ($discard_error || $restore_error) ? 0 : 1;

	# Said before the restore failure below, because where both are true
	# this one is why: nothing could be put back over changes that could
	# not be thrown away.  It is a defect rather than a condition an
	# operator caused, so it exits SOFTWARE.
	bail({exitcode => SOFTWARE},
		"%s\n\n".
		"The uncommitted changes in #C{%s} could not be discarded, so the ".
		"working tree still holds them and we have left it standing on ".
		"%s.\n\n".
		"Put the working tree back by hand before running anything else ".
		"here.",
		$error, $git->root, $self->_standing_on
	) if $discard_error;

	# H2: a restore that fails is loud.  We are on the wrong branch, and
	# nothing a retry does moves us, so the operator is told all three
	# facts at once rather than discovering them one command later.
	bail(
		"%s\n\n".
		"We then failed to return to #C{%s}: %s\n\n".
		"You are standing on %s.  Put the working tree back by hand ".
		"before running anything else here.",
		$error, $self->{origin}{branch}, $restore_error,
		$self->_standing_on
	) if $restore_error;

	# The status the caller asked for, which is how the two classes of run
	# failure leave through the one abort and still exit differently.  A
	# caller that asks for none exits 1, which is what bail does with an
	# undefined code and what every caller before this option existed already
	# got.  The two refusals above keep SOFTWARE whatever was asked for,
	# because a tree nobody could put back is a defect in Genesis rather than
	# the failure the run was reporting.
	bail({exitcode => $opts{exitcode}}, "%s", $error);
}

# }}}
# discard - put one branch back at T, and leave the session open {{{
#
# This is the run's second stage.  An error confined to one environment resets
# that environment's branch to T so that nothing of a partial delivery
# survives, and the run then walks on to the next environment, which is why
# this is not abort.  Abort ends the session and the run with it, and every
# environment below the broken one would go unattempted, which is the very
# shape H3 names.
#
# It reaches what abort reaches for one branch and nothing else.  The tree
# and the index go first, because a delivery that died between the checkout
# and the commit leaves both holding the source, and a later switch would
# fail over them.  Control is never reset here, for the reason
# committed_branches filters it out of abort's set: committed work on
# control in L is never discarded, which is I2.
#
# The branch leaves this session's own record of what it moved, because the
# branch is back where the remote has it and an abort later in the run would
# otherwise reset a branch that has already been put back.
sub discard {
	my ($self, $branch) = @_;
	my $git = $self->{git};

	bail("A branch was discarded with no session open in #C{%s}.", $git->root)
		unless $self->{active};
	return $self unless defined $branch && length $branch;
	return $self if defined $self->{control} && $branch eq $self->{control};

	unless ($git->is_clean) {
		# Named before it goes, in the words abort uses, because this runs
		# the same reset --hard abort runs and the evidence has to reach the
		# operator either way: a file somebody was working on is gone once
		# the reset has run, and a reset that said nothing leaves them no
		# record of what it took.
		my @modified = @{$self->modified_paths};
		Genesis::error("Discarding uncommitted changes in #C{%s}:\n%s",
			$git->root, join("", map {"  - $_\n"} @modified)) if @modified;

		run({dir => $git->root, passfail => 1},
			'git', 'reset', '--hard', 'HEAD')
			or bail({exitcode => SOFTWARE},
				"The uncommitted changes in #C{%s} could not be discarded ".
				"after #C{%s} failed, so the working tree still holds them.\n\n".
				"Put the working tree back by hand before running anything ".
				"else here.",
				$git->root, $branch);
	}

	$self->_reset_to_remote($branch);

	delete $self->{committed}{$branch};
	# A recorded absence is left as it is.  What the reset owes a branch
	# this run cut is that absence, and writing the branch's current tip
	# over it here would turn a branch nobody held into one that stood
	# before the run, which the abort would then put back rather than take
	# off.
	$self->{switched}{$branch} = eval {$git->sha($branch)}
		if exists $self->{switched}{$branch}
		&& defined $self->{switched}{$branch};

	trace("Service::Git::Session: discarded %s", $branch);
	return $self;
}

# }}}
# reset_branch - put one branch back where the remote has it {{{
#
# The abort resets every branch a session committed to, and a publish that the
# remote refused wants the same thing for the one branch it was refused on,
# because a branch left carrying a commit nobody else can see is a state no
# run may end in.  Both go through the same reset, so the two cannot come to
# disagree about what putting a branch back means.
#
# Control never reaches it.  I2 keeps committed work on control whole, and the
# abort's own set filters that name out, so a caller asking for it here is
# asking for the one branch no session resets.
sub reset_branch {
	my ($self, $branch) = @_;
	bail("A branch session never resets #C{%s}, which is the control branch",
		$branch) if defined $self->{control} && $branch eq $self->{control};
	return $self->_reset_to_remote($branch);
}

# }}}
# restore_branch - put one branch back where this run found it {{{
#
# reset_branch puts a branch back at T, which is right for every branch the
# remote has.  A pull request branch may be one this run cut itself, and T has
# nothing to put it back to, so what the run found is the absence and putting
# it back is deleting it.  The session recorded which of the two it was at the
# switch, so nothing here has to guess.
#
# The answer says what happened, so a caller that promised every branch it
# hands here was either tracked or created by this run can tell the two apart.
sub restore_branch {
	my ($self, $branch) = @_;
	my $git = $self->{git};

	bail("A branch session never restores #C{%s}, which is the control branch",
		$branch) if defined $self->{control} && $branch eq $self->{control};

	my $put_back = 'reset';
	unless ($self->_reset_to_remote($branch)) {
		# The remote has no tip for it, so the tip this session read at the
		# switch is the only thing there is to put it back to.  A hard reset
		# is what puts the tree back with the ref where we are standing on the
		# branch, and set_branch_ref refuses that case by name.
		#
		# The writers go through the door, because an abort has closed the
		# session by the time it puts a branch back (D46, noted 2026-10-15).
		my $found = $self->{switched}{$branch};
		if (defined $found) {
			$self->_through_the_door(sub {
				($git->current_branch // '') eq $branch
					? $git->reset_hard($found)
					: $git->set_branch_ref($branch, $found);
			});
		} else {
			# Neither the remote nor this run's own record has a tip for it,
			# so the branch is one this run created and putting it back is
			# taking it off.  git will not delete the branch the tree stands
			# on, and the run may have stopped while standing on this one, so
			# the session steps back to the branch it began on before the ref
			# goes.
			#
			# The step back is a checkout rather than a switch, and it asks
			# nothing about the session being open.  An abort clears that flag
			# before it puts any branch back, so a switch here would be refused
			# on exactly the path that most needs the step, and the delete
			# would then answer for a branch still standing.  A session begun
			# on a detached HEAD steps back to the commit begin recorded,
			# because the name it recorded is the literal string HEAD and a
			# checkout of that would stay where it is.
			if ($self->{origin} && defined $self->{origin}{branch}
				&& ($git->current_branch // '') eq $branch) {
				my $origin = $self->{origin};
				$self->_through_the_door(sub {
					($origin->{branch} // '') eq 'HEAD'
						? $git->checkout_detached($origin->{head})
						: $git->checkout($origin->{branch});
				});
			}
			$self->_through_the_door(sub {
				$git->delete_branch($branch) if $git->branch_exists($branch);
			});
			$put_back = 'deleted';
		}
	}

	# The branch leaves the recorded half of the committed set once it is back
	# where the run found it, exactly as discard takes it off.  The moved-tip
	# half committed_branches unions in is not written here and cannot be:
	# only the tip itself decides it.  An abort running afterwards has no
	# business revisiting a branch that is already put back, and for a branch
	# this run cut the second pass would answer 'deleted' for a delete it never
	# made.
	delete $self->{committed}{$branch};
	return $put_back;
}

# }}}
# switched_to - whether this session recorded a switch to one branch {{{
#
# restore_branch puts a branch back to the tip the session read at the switch,
# and takes off a branch neither the remote nor that record has a tip for,
# because such a branch is one this run cut.  A branch this session never
# switched to has no record either, so restoring one would take off a local
# branch this run did not make.  A caller that reaches for the restore over a
# branch it may never have stood on asks here first.
sub switched_to {
	my ($self, $branch) = @_;
	return (defined $branch && exists $self->{switched}{$branch}) ? 1 : 0;
}

# }}}
# }}}

### The writer {{{

# apply_files - deliver one control commit onto this session's branch {{{
#
# The single writer.  A delivery is a mirror and not an overlay, so the
# postcondition is that the branch's tree equals the propagation set as it
# stood at the delivered control commit, which is I7 stated as this method's
# contract.  The changed and deleted lists a caller passes are the diff it has
# already computed, and they are there to skip blobs the delivery cannot have
# moved and to name files in the run's report.  They never decide what is
# delivered, and changed is read only to keep the paths the delivery was asked
# to move out of overwrote.
sub apply_files {
	my ($self, $source_sha, %opts) = @_;

	my $env = $opts{env}
		or bail("apply_files needs the environment whose set it delivers");
	my $message = $opts{message}
		or bail("apply_files needs its caller's commit message, since it builds none");

	# base belongs to the preview and to nothing else.  A writing run commits
	# what its index holds, and an index read off some other ref is an index
	# the commit below would not match, so a caller that names one without
	# saying it is previewing has asked for a delivery this sub will not make.
	bug("apply_files was given a base without a dry run, and a run that ".
		"writes commits the index of the branch it stands on")
		if $opts{base} && !$opts{dry_run};

	my $git = $self->git;

	# An empty set is refused before anything is read off the index, because
	# every path the branch holds is outside an empty set and the mirror would
	# strip the branch bare.  The postcondition would still hold afterwards,
	# so the check that runs before the commit would not fire either, and the
	# run would report a success over a branch with nothing on it.  No
	# environment has a legitimately empty set, so an empty one is a reader
	# that could not answer rather than an answer, which is a system failure
	# and not this environment's.
	#
	# The set is read from the tree at the commit being delivered and never
	# from the working tree, because a restructure moves the prefix that
	# defines it and a reader working from today's configuration would look
	# for that prefix at commits where nothing lives there.
	my @set = $env->propagation_files_at($source_sha, git => $git);
	bail({exitcode => SOFTWARE},
		"The propagation set of #C{%s} is empty, so there is nothing to ".
		"deliver onto #C{%s}.\n\n".
		"A delivery is a mirror, so delivering an empty set would take ".
		"every file off that branch.  Nothing has been written.",
		$env->name, $git->current_branch
	) unless @set;

	# The second door onto the same ending.  A set that is full but whose
	# paths the source tree holds none of leaves every path on the branch
	# outside the membership, so the whole branch is staged for removal, the
	# commit succeeds because a removal is something to commit, and the
	# postcondition holds over the emptied branch so nothing downstream fires
	# either.  It is what a handle carrying the wrong prefix produces, since
	# the set then comes back deployment-root-relative and matches nothing at
	# the commit.  No real control commit holds none of an environment's set,
	# so this says the set and the commit do not describe one repository.
	my %in_set = map { $_ => 1 } $self->_members_at($source_sha, @set);
	bail({exitcode => SOFTWARE},
		"None of the %d paths in the propagation set of #C{%s} is in the tree ".
		"of #C{%s}, so there is nothing to deliver onto #C{%s}.\n\n".
		"A delivery is a mirror, so delivering nothing would take every file ".
		"off that branch.  Nothing has been written.\n\n".
		"The set and the commit do not describe the same repository.",
		scalar(@set), $env->name, $source_sha, $git->current_branch
	) unless %in_set;

	# The mirror's removing half.  Every path the branch holds that the set no
	# longer holds goes, which is how a leftover init, a root-level file after
	# a restructure, and a path that dropped out of track_additional_files
	# leave the branch.  The branch belongs to one deployment root, so nothing
	# else on it is anybody's to keep.
	#
	# A removal git refuses is silent, because rm runs under passfail and
	# hands the handle back whatever git made of it, so nothing here notices a
	# path that stayed.  A refused removal is caught by the check below
	# instead, which is the design's own argument for asserting the
	# postcondition rather than trusting the sequence.
	# What the branch holds, and the two readers that answer it.  A run reads
	# the index, because the index is what the commit below is made from.  A
	# preview reads a tree instead, because the ref it is asked about is one
	# no run has checked out.  A dry run makes none of the pre-flight writes,
	# so the branch still stands where the fast-forward found it and the
	# pre-flight hands down the ref it would have moved it to.  Without that
	# ref the preview names every file that fast-forward is about to bring as
	# one this commit would land, and every file it would take off as one this
	# commit would remove.
	#
	# The whole of that tree, which git spells as the pathspec '.'.  Left
	# out, the listing goes in with an empty pathspec, which git refuses.
	my $base      = $opts{base};
	my @on_branch = $base ? $git->ls_tree($base, '.') : $git->ls_files;
	my @stale     = grep { !$in_set{$_} } @on_branch;

	# The diff against the source is the optimisation, so the writer touches
	# only the paths whose blob differs or that the branch does not hold.
	my %differs = map { $_ => 1 }
		$git->diff_names($base // 'HEAD', $source_sha, @set);
	my @to_write = grep { $differs{$_} } sort keys %in_set;

	# An overwrite is never silent.  A path the mirror overwrote that differed
	# from the source although the delivered commit did not change it is a
	# hand edit the branch was carrying, so it is named per file.  A path the
	# branch does not hold at all is not an edit, it is an addition.
	#
	# The report is worked out here, above the first write, because afterwards
	# the branch holds the source and nothing on disk still says what it held
	# before.
	my %held  = map {$_ => 1} @on_branch;
	my @added = grep {!$held{$_}} @to_write;

	# What the last delivery left is the file at the control commit the
	# branch's newest marker names, so a hand edit is a held path that
	# differs from it.  The caller's changed list holds triggering paths
	# alone, so it cannot say this for a config change a commit carried.
	# A branch with no marker yet has only that list to go on.
	# A preview commits no marker, so after its first delivery the caller
	# names the control commit the one before would have marked (T434).
	my @overwrote;
	my $left = $opts{left} // Genesis::CI::Marker::newest($git, $base // 'HEAD');
	if (defined $left) {
		my @held_written = grep {$held{$_}} @to_write;
		my %edited = map {$_ => 1}
			(@held_written ? $git->diff_names($left, $base // 'HEAD', @held_written) : ());
		@overwrote = grep {$edited{$_}} @held_written;
	} else {
		my %changed = map {$_ => 1} @{$opts{changed} || []};
		@overwrote = grep {$held{$_} && !$changed{$_}} @to_write;
	}

	# The dry run is the one preview, and it writes nothing at all, so nothing
	# is staged, no commit is made, and the writer's two assertions never run,
	# because the sub returns before either is reached with nothing staged for
	# them to read.  The preview still reports what would land and what would
	# go, since the mirror is the only thing that knows either list, and the
	# run's report names both per environment and per control commit.
	#
	# The return sits here rather than at the top of the sub, because the
	# three lists it carries are worked out above it and the first write is
	# the line below it.
	if ($opts{dry_run}) {
		return {
			commit    => undef,
			dry_run   => 1,
			delivered => [@to_write],
			added     => [@added],
			removed   => [@stale],
			overwrote => [@overwrote],
			# The tree this delivery would have made, so the delivery after
			# it can be worked out against what this one would have left
			# behind.  Nothing moved on the branch, so without it the next
			# preview reads this one's files as its own.
			tree      => $git->mirror_tree($source_sha, sort keys %in_set),
		};
	}

	# The first failure class, raised where the writer meets it.  A path this
	# delivery could not take off the branch or could not put into the index
	# is the writer failing to produce what it was told to produce, and
	# nothing a caller could do differently would have helped, so it ends the
	# run rather than the environment.  Without this the same die reaches the
	# per-environment guard as a plain string, is confined to one
	# environment, and the run walks on delivering through a writer that has
	# already shown it cannot write.
	#
	# The two halves raise separately, each naming its own paths.  One list
	# around both would have a refused removal report the paths the delivery
	# was about to write, which are the paths that are fine, and leave the
	# path it could not take off the branch unnamed.
	#
	# The assertions below and the commit raise the same class for the same
	# reason.  A failure to write a file and a failure to make a commit belong
	# in one class, and a caller cannot do anything differently about either.
	unless (eval {$git->rm(@stale) if @stale; 1}) {
		# Read off before anything else runs, because every git call below
		# would otherwise have had its own chance to clear it first.
		my $reason = one_line($@);
		die Genesis::CI::RunFailure->fatal(
			message => "the writer could not take the stale paths off the ".
			           "branch: $reason",
			branch  => $git->current_branch,
			source  => $source_sha,
			paths   => [@stale],
		);
	}
	unless (eval {$git->checkout_file($source_sha, $_) for @to_write; 1}) {
		my $reason = one_line($@);
		die Genesis::CI::RunFailure->fatal(
			message => "the writer could not stage the propagation set: $reason",
			branch  => $git->current_branch,
			source  => $source_sha,
			paths   => [@to_write],
		);
	}

	# The postcondition is checked on the index, before the commit, so a
	# failed check never becomes a commit.  It is two assertions and not one,
	# because the source tree carries every environment's files and no
	# whole-tree comparison is possible.
	#
	# The first is that the index matches the source over the set's own
	# paths, which catches a file the delivery could not write and a blob
	# somebody else staged in front of it.
	my $branch = $git->current_branch;
	unless ($git->diff_cached_quiet($source_sha, @set)) {
		die Genesis::CI::RunFailure->fatal(
			message => 'the staged propagation set does not match its source',
			branch  => $branch,
			source  => $source_sha,
			paths   => [$git->diff_cached_names($source_sha, @set)],
		);
	}

	# The second is that the index holds nothing outside the set, and it is
	# the half that fires in practice, because a removal git refuses is
	# silent and nothing in the sequence above would notice a path that
	# stayed.  A leftover init, a root-level file after a restructure, and a
	# path that dropped out of track_additional_files all arrive here.
	my @outside = grep {!$in_set{$_}} $git->ls_files;
	if (@outside) {
		die Genesis::CI::RunFailure->fatal(
			message => 'the index holds paths outside the propagation set',
			branch  => $branch,
			source  => $source_sha,
			paths   => [@outside],
		);
	}

	# The abort resets every deployment branch the session committed to, and
	# the writer is the one method that commits, so it is the one caller that
	# can tell the session.  Without this line the abort resets only the
	# branches whose tips moved, and a commit that left a tip where it was
	# survives it.
	unless (eval {$git->commit($message); 1}) {
		my $reason = one_line($@);
		die Genesis::CI::RunFailure->fatal(
			message => "the writer could not commit the propagation set: ".
			           $reason,
			branch  => $branch,
			source  => $source_sha,
			paths   => [@to_write],
		);
	}
	$self->_record_commit($branch);

	return {
		commit    => $git->sha('HEAD'),
		delivered => [@to_write],
		added     => [@added],
		removed   => [@stale],
		overwrote => [@overwrote],
	};
}

# }}}
# }}}

### Internals {{{

# _members_at - the set's pathspecs as paths one commit's tree holds {{{
#
# The set is a list of pathspecs and not a list of files.  A dev kit's source
# is the directory entry dev/, and a fragment the blueprint names is in the
# set whether or not anybody has written it yet, so a membership built from
# the set as it stands would read every real file under dev/ as a path outside
# the set and would ask git to check out a file the source does not carry.
#
# Resolving the pathspecs against the source tree answers both at once, and it
# is the same expansion the suite's own reader makes before it compares the
# two.  One listing is read rather than one per entry, because the set is
# small and a git process per path is not.
#
# Genesis::CI::Walk::changed_set makes the same expansion from the other end,
# matching a changed path against the directory entries the set names, so a
# change to either of the two goes looking for its twin.
sub _members_at {
	my ($self, $commit, @set) = @_;
	# The whole tree is asked for as '.', which is git's own spelling for it,
	# because ls_tree passes its path straight through and git refuses an
	# empty pathspec by name rather than reading it as no pathspec at all.
	my @tracked = $self->git->ls_tree($commit, '.');

	my %covered;
	for my $entry (@set) {
		if ($entry =~ m{/$}) {
			$covered{$_} = 1 for grep { index($_, $entry) == 0 } @tracked;
		} else {
			$covered{$entry} = 1 if grep { $_ eq $entry } @tracked;
		}
	}
	return sort keys %covered;
}

# }}}

# _record_commit - remember a branch this session committed to {{{
#
# committed_branches works the set out for itself by comparing tips, and this
# is the writer saying so outright, which covers the one case the
# comparison cannot see, a commit that leaves the tip where it was.
sub _record_commit {
	my ($self, $branch) = @_;
	$self->{committed}{$branch} = 1 if defined $branch && length $branch;
	return $self;
}

# }}}
# _through_the_door - let the handle's guarded subs run, briefly {{{
#
# The handle refuses a checkout or a detached checkout from outside a
# session, and this is what a session is from the handle's side: the
# door is open for exactly as long as one of the verbs is running, and it
# closes again however that verb ends, because the flag is localised
# rather than set and cleared.  The three forced writers take the same door,
# and an active session opens it for them too (D46, noted 2026-10-15), so a
# verb that runs after the session has closed, as the abort's restore does,
# opens it here.
sub _through_the_door {
	my ($self, $code) = @_;
	my $git = $self->{git};
	local $git->{_in_session} = 1;
	return $code->();
}

# }}}
# _is_branch - is this target a branch, or a commit {{{
#
# A narrower question than branch_exists answers, and it is asked here rather
# than by narrowing that reader, because branch_exists cannot be narrowed
# under its callers.  It runs `git rev-parse --verify <name>`, which resolves
# a sha and a tag as readily as a branch name, and resolve_branch and the
# propagation both lean on exactly that looseness to answer "is this thing
# here at all".  switch needs the strict question instead, because the whole
# of the detached-HEAD path turns on telling a branch from a commit, and
# show-ref --verify answers about a named ref and nothing else.
#
# Both halves are asked, because git's own checkout knows a branch it has
# only fetched and this has to know it too.  `git checkout qa/bosh` against a
# repository holding refs/remotes/origin/qa/bosh alone cuts the local branch
# and tracks it, which rev-parse will not do and which the caller means, so a
# name matched only by the remote-tracking half is a branch here as well.
# Reading it as a commit would stand us on a detached HEAD, and a commit made
# there afterwards would belong to no branch at all.
sub _is_branch {
	my ($self, $name) = @_;
	return 0 unless defined $name && length $name;
	my $git = $self->{git};

	return 1 if run({ dir => $git->root, passfail => 1 },
		'git', 'show-ref', '--verify', '--quiet', "refs/heads/$name");

	my $remote = $self->{remote};
	return run({ dir => $git->root, passfail => 1 },
		'git', 'show-ref', '--verify', '--quiet',
		"refs/remotes/$remote/$name") ? 1 : 0;
}

# }}}
# _verify_reachable - a recorded commit the repository no longer has {{{
#
# The append-only protection makes this rare rather than impossible, since a
# branch rewritten on the remote can leave a commit a record still names.  It
# is refused by name at DATAERR, because the record is the input and the
# operator needs to know which record is wrong.
sub _verify_reachable {
	my ($self, $commit, $record) = @_;
	my $git = $self->{git};

	# The status is read as well as the output, because run folds git's
	# stderr into the first slot and a complaint read as an answer would
	# let a commit we do not have through.
	my ($found, $rc) = run({ dir => $git->root, passfail => 0 },
		'git', 'rev-parse', '--verify', '--quiet', "$commit^{commit}");
	chomp $found if defined $found;
	return $self if !$rc && $found;

	bail({exitcode => DATAERR},
		"The commit #C{%s} is not in this repository.\n\n".
		"It is named by %s, and the branch it sat on has been rewritten or ".
		"removed on the remote since it was recorded.\n\n".
		"Deploy from the branch tip instead, or restore the commit on the ".
		"remote and refresh.",
		$commit, ($record ? "#C{$record}" : 'the record we were given')
	);
}

# }}}
# _standing_on - what to call the place a failed restore left us {{{
#
# current_branch answers the literal string HEAD on a detached HEAD, and it
# answers undefined wherever git itself failed, which in a repository with
# no commits is what an unborn HEAD does.  Neither answer names a place an
# operator whose restore failed can act on, so both of them fall through to
# the fallback below and the fallback names each state for itself.
#
# A detached HEAD is now a designed state rather than an accident, so the
# question is asked here instead.  The commit is the thing the operator can
# act on there, and the target the session last switched to is named beside it
# where the two are not the same, because that is the target they asked for.
sub _standing_on {
	my ($self) = @_;
	my $git    = $self->{git};

	# The phrase carries its own colour, because the three messages that
	# print it read it as a whole.  The name is the part an operator types
	# back at git, so that is the part the colour is on, and the prose
	# beside it is not dressed as if it belonged to the name.
	my $branch = $git->current_branch;
	return sprintf('#C{%s}', $branch)
		if defined $branch && length $branch && $branch ne 'HEAD';

	# An unborn HEAD is what the undefined answer comes from, and it is not
	# a detached one, because the branch is there and it is the commit that
	# is missing.  symbolic-ref still names that branch, so the operator is
	# told which branch they are standing on.  Asking for the commit
	# instead would hand them git's own fatal, since rev-parse writes that
	# to standard error and prints the word HEAD, and the reader below
	# merges the two.
	unless (defined $branch) {
		my $unborn = $git->checked_out_branch;
		return sprintf('#C{%s}, which has no commits yet', $unborn)
			if defined $unborn;
	}

	my $head = eval { $git->sha('HEAD') };
	return 'a detached HEAD' unless $head;

	my $on = $self->{on};
	return sprintf('a detached HEAD at #C{%s}, which we switched to as #C{%s}',
		$head, $on) if defined $on && length $on && $on ne $head;

	return sprintf('a detached HEAD at #C{%s}', $head);
}

# }}}
# _register_net - the last-resort abort, from an END block {{{
#
# This lives here rather than in DESTROY.  bail exits when it is not
# inside an eval, Perl runs END before global destruction, and the order of
# destruction after that is undefined, so a net hung on DESTROY fires late
# or never.  at_exit hooks run from END, which is early enough to still
# have a working tree to put back.
#
# The hook is registered once per session and is a no-op on a session that
# finished, so an ordinary run pays nothing for it.
sub _register_net {
	my ($self) = @_;
	return $self if $self->{net};

	require Genesis::Commands;
	my $me = $self;
	Genesis::Commands::at_exit(sub {
		return unless $me->{active};

		# The hooks run from END with $? already holding the code the
		# command chose, and the process exits on whatever $? reads once
		# they are done.  The abort shells out to git several times, so
		# without this the net would hand every refusal git's nought and a
		# caller waiting on a switch would be told it succeeded.  It is
		# saved and put back by hand because the obvious localisation,
		# local $? = $?, loses the value: assigning a magic variable to its
		# own freshly localised self does not preserve it.  An explicit save
		# says what it does at the one point where getting it wrong is
		# invisible.
		my $status = $?;

		# Inside an END block there is nobody left to catch a die, so the
		# abort is wrapped and whatever it could not do is printed here.
		eval {
			$me->abort("the process exited with a branch session still open");
			1;
		} or do {
			my $err = $@ || 'the restore failed';
			$err =~ s/\s+$//;

			# A process already exiting non-zero has told the operator why
			# it stopped, and the notice explains nothing they asked
			# about: a command that refuses inside a session exits before
			# finish is reached, and a second sentence underneath the
			# refusal buries it.  So the branch goes back and nothing is
			# said.  On a zero exit nobody has explained anything, and the
			# notice is the only account of why the branch moved.
			#
			# The silence is only for an abort that did what it came for.
			# One that could not discard, or could not return, leaves the
			# operator standing somewhere they did not ask to be, and that
			# is worth saying whatever the status, so the abort's own
			# answer is what the silence turns on.
			print STDERR "\n$err\n" unless $status && $me->aborted_clean;
		};

		$? = $status;
	});

	$self->{net} = 1;
	return $self;
}

# }}}
# take_lock - the switch lock, before anything has begun {{{
#
# D115 takes the lock first, before it reads R or asks anything, and switches
# only once every question has passed, so the lock is taken here without a
# switch, and the switch that follows finds it held and takes nothing more.
# The lock file is Genesis's own, so taking it changes nothing the operator
# has.  A holder refuses at TEMPFAIL, naming itself, before anything moves.
sub take_lock {
	my ($self) = @_;
	return $self->_take_lock;
}

# }}}
# release_lock - let go of a lock taken for a run that never began {{{
#
# A run that refuses before it begins has no session to finish, so it lets
# go here.  A session that began lets go when it finishes or aborts, which
# restore the operator's branch first; letting go before that would open the
# working tree to another run while this one still stands on its branch.
sub release_lock {
	my ($self) = @_;
	bug("Service::Git::Session::release_lock was called on an active session, ".
	    "which lets go of its lock when it finishes or aborts")
		if $self->{active};
	return $self->_release_lock;
}

# }}}
# lock_holder - who holds a working tree's switch lock, read without taking it {{{
#
# pipeline-status never takes the lock, and says when a run holds it, so the
# holder is read from the file: the pid on the first line and the command on
# the second.  A file emptied on release names nobody, and a pid that no
# longer runs is no holder, since the kernel let the flock go when it died.
sub lock_holder {
	my ($class, $git) = @_;
	my $path = $git->git_dir . '/genesis-session.lock';
	open(my $fh, '<', $path) or return undef;
	my ($pid, $command) = map {chomp; $_} grep {defined} (scalar <$fh>, scalar <$fh>);
	close $fh;
	return undef unless defined $pid && $pid =~ /^\d+$/;
	return undef unless kill(0, $pid) || $!{EPERM};
	return {pid => $pid, command => $command};
}

# }}}
# _take_lock - the switch flock, on genesis-session.lock {{{
#
# Per working tree, because git_dir resolves under .git/worktrees/<name>/
# in a linked working tree.  The pid and the command go inside so that the
# refusal can name a live holder, and there is no break-lock option: the
# kernel drops the flock when the holder dies, so an abandoned lock cannot
# arise and a refusal always names somebody who is still running.
#
# The pid is the first line and the command the second, which is the form
# every reader of this file already agrees on, so a command carrying spaces
# or a colon cannot be mistaken for part of the pid.
sub _take_lock {
	my ($self, $restore) = @_;
	return $self if $self->{lock};

	my $path = $self->{git}->git_dir . '/genesis-session.lock';
	open(my $fh, '+>>', $path)
		or bail("Unable to open the session lock at %s: %s", $path, $!);

	unless (flock($fh, LOCK_EX | LOCK_NB)) {
		my $holder = do { seek($fh, 0, 0); local $/; <$fh> } // '';
		close $fh;
		my ($pid, $command) = split /\n/, $holder, 2;
		chomp $command if defined $command;
		$pid = 'unknown' unless defined $pid && $pid =~ /^\d+$/;
		$command = 'an unknown command'
			unless defined $command && $command =~ /\S/;

		# I1 promises the directory we exit in is the one we came in on,
		# and a refusal is an exit, so we stand back where switch found us
		# before we say anything.
		chdir($restore) if defined $restore && -d $restore;

		bail({exitcode => TEMPFAIL},
			"Another Genesis process is using this working tree.\n\n".
			"  process %s is running: %s\n\n".
			"Only one session may switch branches in #C{%s} at a time.  Wait ".
			"for that command to finish and run this one again.",
			$pid, $command, $self->{git}->root);
	}

	truncate($fh, 0);
	seek($fh, 0, 0);
	print $fh sprintf("%d\n%s\n", $$, _command_line());
	$fh->flush;

	$self->{lock} = $fh;
	trace("Service::Git::Session: took the switch lock at %s", $path);
	return $self;
}

# }}}
# _release_lock - finish lets go, and nothing else does {{{
#
# The file is emptied before the flock goes, so it never names a holder that
# has already let go.  The kernel drops the flock either way, but the file
# outlives it, and a reader that tests a holder's liveness reads the pid line.
# A file still naming the process that just released would be read as held for
# the rest of that process's life.  Emptying while the flock is still held is
# what keeps anybody else from writing a pid we would then truncate away, and
# the take side truncates before it writes, so an empty file is a shape it
# already expects.
#
# The emptying is read back, because it is what the readers trust and it would
# otherwise fail in silence.  It is traced rather than raised, because the
# session is already finishing and the lock itself is going either way, and
# turning a command that succeeded into one that failed at its last step would
# say far more than a stale pid line warrants.
sub _release_lock {
	my ($self) = @_;
	my $fh = delete $self->{lock} or return $self;

	truncate($fh, 0) or trace(
		"Service::Git::Session: could not empty the switch lock: %s.  ".
		"It still names this process, which a reader testing the holder ".
		"will take for a lock that is held.", $!);

	flock($fh, LOCK_UN);
	close $fh;
	return $self;
}

# }}}
# _command_line - what the refusal names the holder as {{{
sub _command_line {
	require Genesis::Commands;
	my $command = eval { Genesis::Commands::current_command() };
	return join(' ', 'genesis', grep {defined && length} ($command))
		if $command;
	return join(' ', $0, @ARGV);
}

# }}}
# _reset_to_remote - put one branch back at T {{{
#
# A ref write rather than a switch, so it takes no lock and needs no
# checkout.  The control branch never reaches here, because
# committed_branches is the set this session moved and it filters that name
# out of it, and reset_branch refuses it in its own right.
#
# The answer says whether the branch was moved.  A branch the remote has never
# had is left exactly as it is, and a caller that promised every branch it
# hands here has a tracking ref has no other way to find out that one of them
# did not.
sub _reset_to_remote {
	my ($self, $branch) = @_;
	my $git    = $self->{git};
	my $remote = $self->{remote};
	my $t      = "refs/remotes/$remote/$branch";

	my ($tip) = run({ dir => $git->root, passfail => 0 },
		'git', 'rev-parse', '--verify', '--quiet', $t);
	chomp $tip if defined $tip;
	return 0 unless $tip;

	# On the branch itself a ref write alone would leave the tree ahead of
	# HEAD, so a hard reset is what puts the two back together.
	if (($git->current_branch // '') eq $branch) {
		run({ dir => $git->root, onfailure => "Failed to reset $branch" },
			'git', 'reset', '--hard', $tip);
	} else {
		run({ dir => $git->root, onfailure => "Failed to reset $branch" },
			'git', 'update-ref', "refs/heads/$branch", $tip);
	}
	trace("Service::Git::Session: reset %s to %s", $branch, $t);
	return 1;
}

# }}}
# _restore - return to the branch begin recorded, from the root {{{
sub _restore {
	my ($self) = @_;
	my $git    = $self->{git};
	my $origin = $self->{origin} or return $self;

	chdir($git->root)
		or bail("Unable to enter git root %s: %s", $git->root, $!);

	# current_branch answers the literal string HEAD on a detached head, so
	# the name begin recorded is not a branch and a checkout of it is a
	# no-op that leaves the run on the deployment branch.  begin records the
	# commit too, and that is what puts a detached run back where it was.
	my $detached = ($origin->{branch} // '') eq 'HEAD';
	my $home = $detached
		? sub {($git->sha('HEAD') // '') eq ($origin->{head} // '')}
		: sub {($git->current_branch // '') eq $origin->{branch}};

	$self->_through_the_door(sub {
		$detached
			? $git->checkout_detached($origin->{head})
			: $git->checkout($origin->{branch});
	}) unless $home->();

	# The directory begin recorded may not exist on the branch we came back
	# to, and saying so beats landing somewhere the caller did not choose.
	if (-d $origin->{cwd}) {
		chdir($origin->{cwd})
			or bail("Unable to return to %s: %s", $origin->{cwd}, $!);
	} else {
		Genesis::info("The directory #C{%s} is gone, so we are at #C{%s}.",
			$origin->{cwd}, $git->root);
	}

	bail("Failed to return to #C{%s}: we are on %s.",
		$detached ? $origin->{head} : $origin->{branch}, $self->_standing_on)
		unless $home->();

	return $self;
}

# }}}
# }}}

1;
# vim: fdm=marker:foldlevel=0:noet
