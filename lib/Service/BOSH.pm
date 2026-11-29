package Service::BOSH;

use IO::Handle;
use JSON::PP ();

use Genesis qw/
	trace debug info bail run slurp new_enough logger dump_var humanize_path dryrun
/;
use Genesis::Term ();
use Genesis::State qw/envset/;
use Genesis::Exit qw/NOTFOUND/;

## Class Variables {{{
my ($bosh_cmd);

#}}}

### Class Methods {{{
#
# command - get, and optionally check version, of local BOSH command {{{
sub command {
	my ($class, $min_version, $max_version) = @_;
	return $ENV{GENESIS_BOSH_COMMAND} if $ENV{GENESIS_BOSH_COMMAND};
	return $bosh_cmd if ($bosh_cmd && !$min_version && !$max_version);

	$min_version ||= '0.0.0';
	my %versions;
	foreach my $boshcmd (qw(bosh-cli bosh2 boshv2 bosh)) {
		my ($version, undef) = run({output => 'reveal'}, "$boshcmd -v 2>&1 | grep version | head -n1");
		trace("Version for $boshcmd: '$version'");
		next unless defined($version) && $version =~ /version (\S+?)(-.*)?$/;
		$version = $1;
		my $cmd = `/usr/bin/env bash -c 'command -v $boshcmd 2>/dev/null' 2>/dev/null`;
		$cmd = `which $boshcmd 2>/dev/null` if $? != 0;
		$cmd = "\\$boshcmd" if $? != 0;
		chomp $cmd;
		debug("#G{Version v$version} of #C{$cmd} is found on this system.");
		$versions{$version} = $cmd;
	}

	bail "#R{Missing `bosh`} - install the BOSH (v2) CLI from #B{https://github.com/cloudfoundry/bosh-cli/releases}"
		unless keys %versions;

	my $best = "0.0.0";
	for (keys %versions) {
		$best = $_ if (
			new_enough($_, $best) &&
			new_enough($_, $min_version) &&
			(! $max_version || new_enough($max_version, $_))
		)
	}

	if ($min_version && $best eq "0.0.0") {
		my $msg=sprintf(
			"BOSH CLI #c{v%s} %s is required, but this system only provides the following:",
			$min_version,
			$max_version ? "up to #Y{v$max_version}" : "or higher"
		);
		$msg .= "\n  - $versions{$_} (#Y{v$_})" for (keys %versions);
		bail $msg;
	}
	debug("Selecting #C{%s} (#G{v%s}) as BOSH cli for Genesis BOSH activities", $versions{$best}, $best);
	$bosh_cmd = $versions{$best};
}

# }}}
# set_command - override the command path {{{
sub set_command {
	my ($class, $cmd) = @_;
	$bosh_cmd = $cmd;
}

# }}}

sub has_director {
	return 0;
}

# available_stemcells - get a list of available stemcells from bosh.io {{{
sub available_stemcells {
	require Service::BOSH::Stemcell;
	my ($class, %opts) = @_;
	my ($iaas, $os, $type) = @opts{qw/iaas os type/};
	if ($opts{env}) {
		my $env = $opts{env};
		$iaas //= $env->iaas;
		$os //= $env->stemcell_os;
		$type //= $env->lookup('bosh-configs.stemcells.type', undef);
	}
	bail(
		"No IaaS specified for stemcell lookup"
	) unless $iaas;
	# Out of the box the OS is the current Ubuntu LTS. An operator overrides
	# it with --os or bosh-configs.stemcells.os; both arrive here as $os.
	$os //= Service::BOSH::Stemcell::default_stemcell_os();

	my $stemcells = Service::BOSH::Stemcell->available_stemcells(
		iaas => $iaas,
		os => $os,
		all => 1,
		type => $type,
	);

	return wantarray ? @$stemcells : $stemcells;
}
# }}}

## Instance Methods {{{

# environment_variables - retrieve BOSH environment variables for this BOSH director {{{
sub environment_variables {
	return ();
}

#}}}
# Trace redaction for bosh output {{{
#
# Much of what bosh prints carries credentials: `bosh manifest`, `bosh int`,
# configs, variables, and the diff in a deploy transcript, and a failing
# command can quote them on stderr.  Even a read-only listing holds text
# the director controls, such as a failed task's result in `bosh tasks`, so
# no stdout and no stderr is traced verbatim; each leaves a byte count.
# For these listings, the trace also gets what the parsed output measures,
# its tables and how many rows each has.  `events` is left out because an
# event's context can carry a task's error text.  A command that cannot be
# identified, including a shell command that chains anything onto a
# listing or one with an option the parser does not know, is not a listing,
# so a misreading errs on the safe side.
our %SUMMARIZED_LISTINGS = map {$_ => 1} qw(
	deployments env errands instances locks releases stemcells tasks vms
);

# bosh's global options, split by whether they take a value.  An option's
# value is never the subcommand: `bosh -e vms manifest` runs `manifest`
# against an environment named vms.
our %BOSH_VALUE_OPTIONS = map {$_ => 1} qw(
	-e --environment -d --deployment --ca-cert --client --client-secret
	--config --column --parallel
);
our %BOSH_FLAG_OPTIONS = map {$_ => 1} qw(
	--json --tty --no-color -n --non-interactive --sha2 -v --version -h --help
);

# _subcommand - the bosh subcommand a command list runs, or '' if unknown
sub _subcommand {
	my (@cmd) = @_;
	# A shell command can pipe, chain, or substitute more output onto the
	# listing it starts with, so it can't be identified.
	return '' if @cmd && defined($cmd[0]) && !ref($cmd[0]) && $cmd[0] =~ /[|;&\$`<>()\n'"\\]/;
	my @words = (@cmd && defined($cmd[0]) && !ref($cmd[0]) && $cmd[0] =~ /\s/)
		? (split(/\s+/, $cmd[0] =~ s/^\s+//r), @cmd[1..$#cmd])
		: @cmd;
	shift @words if @words && defined($words[0]) && !ref($words[0]) && $words[0] =~ m{(?:^|/)bosh$};
	while (@words) {
		my $word = shift @words;
		return '' if !defined($word) || ref($word) || $word eq '' || $word eq '--';
		return $word unless $word =~ /^-/;
		next if $BOSH_FLAG_OPTIONS{$word};
		if ($BOSH_VALUE_OPTIONS{$word}) {
			return '' unless @words;
			shift @words;
			next;
		}
		# --option=value, and a short option with its value attached.
		next if $word =~ /^(--[a-z][a-z0-9-]*)=/ && $BOSH_VALUE_OPTIONS{$1};
		next if $word =~ /^(-[ed])./ && $BOSH_VALUE_OPTIONS{$1};
		return '';
	}
	return '';
}

# _logging_settings - what the operator set for bosh's own debug logging
#
# bosh's debug logging writes whole director requests and responses,
# tokens included, to its output or to BOSH_LOG_PATH, so Genesis turns it
# off for every bosh command it runs.  Returns the names of the settings
# that would have turned it on, so the operator can be told once.
our $WARNED_LOGGING = 0;
sub _logging_settings {
	my ($env) = @_;
	my $get = sub { exists($env->{$_[0]}) ? $env->{$_[0]} : $ENV{$_[0]} };
	my @set;
	my $level = $get->('BOSH_LOG_LEVEL') // '';
	push @set, 'BOSH_LOG_LEVEL' if $level ne '' && lc($level) ne 'none';
	push @set, 'BOSH_LOG_PATH' if ($get->('BOSH_LOG_PATH') // '') ne '';
	return @set;
}

# }}}
# managed_environment - settle the environment every bosh Genesis starts gets {{{
#
# Takes the environment a bosh command is about to run with, as a hash in
# which an undef value unsets the variable, and changes it in place.
# bosh's debug logging writes director requests and responses, tokens
# included, to its output or to a log file, where a CI log or a saved
# transcript would keep them, so it is off for every bosh command Genesis
# starts, hooks included.  bosh also mishandles HTTPS_PROXY, which is
# dropped unless GENESIS_HONOR_ENV says to keep the caller's environment,
# or the command runs in a pipeline task, which reaches its director
# through the proxy it was given.
sub managed_environment {
	my ($env) = @_;
	if (my @set = _logging_settings($env)) {
		print STDERR Genesis::Term::csprintf(
			"#Y{[WARNING]} Ignoring %s for the bosh commands Genesis runs: bosh's debug ".
			"logging writes director requests and responses, tokens included.\n",
			join(' and ', @set)
		) unless $WARNED_LOGGING++;
	}
	$env->{BOSH_LOG_LEVEL} = 'none';
	$env->{BOSH_LOG_PATH} = undef;
	unless ($ENV{GENESIS_HONOR_ENV} || $ENV{GENESIS_PIPELINE_TASK}) { # a pipeline keeps its proxy
		$env->{HTTPS_PROXY} = undef; # bosh dislikes this env var
		$env->{https_proxy} = undef; # bosh dislikes this env var
	}
	return $env;
}

# }}}
# exec_managed - replace this process with a bosh command in the managed environment {{{
#
# The launcher for bosh commands that Genesis does not run itself, such as
# the bosh a hook calls when there is no environment file to go through.
# The arguments are the command and its arguments exactly as they are to
# be run, starting with the bosh executable; nothing is traced, and none
# of them is reinterpreted by a shell.
sub exec_managed {
	my (@argv) = @_;
	unless (@argv) {
		print STDERR "Service::BOSH::exec_managed was given no command to run\n";
		exit 2;
	}
	my %env = %ENV;
	managed_environment(\%env);
	for (keys %env) {
		if (defined($env{$_})) {$ENV{$_} = $env{$_}} else {delete $ENV{$_}}
	}
	{ no warnings 'exec'; exec {$argv[0]} @argv; }
	printf STDERR "Could not run %s: %s\n", $argv[0], $!;
	exit NOTFOUND;
}

# }}}
# execute - execute a bosh command {{{
sub execute {
	my ($self, @cmd) = @_;
	my %env = $self->environment_variables;

	# The caller's hash is copied, since what follows changes it, and a
	# caller can pass one hash to several calls.
	my $opts = (ref($cmd[0]) eq 'HASH') ? {%{shift @cmd}} : {};

	# passfail is answered here, from the exit code; given to run(), it
	# would replace the exit code with a boolean that execute() never reads.
	my $passfail = delete($opts->{passfail});

	$env{BOSH_DEPLOYMENT} = delete($opts->{deployment}) || $self->{deployment}; # TODO: do we need this still?
	$opts->{stderr} = 0 unless (defined($opts->{stderr}) || $opts->{interactive});

	$env{$_} = $opts->{env}{$_} for (keys %{$opts->{env}||{}});
	$opts->{env} = \%env;
	my $noninteractive = envset('BOSH_NON_INTERACTIVE') ? ' -n' : '';
	$opts->{env}{BOSH_NON_INTERACTIVE} = undef;
	managed_environment($opts->{env});

	# See %SUMMARIZED_LISTINGS.
	my $listing = $SUMMARIZED_LISTINGS{_subcommand(@cmd)} ? _subcommand(@cmd) : undef;

	my $watch;

	my $bosh = ref($self)->command();
	if ($cmd[0] =~ m/^bosh(\s|$)/) {
		# ('bosh', 'do', 'things') or 'bosh do things'
		$cmd[0] =~ s/^bosh/$bosh$noninteractive/;

	} elsif ($cmd[0] =~ /(\||\$\{?[\@0-9])/) {
		# ('deploy "$1" | jq -r .whatever', $d)
		$cmd[0] = "$bosh$noninteractive $cmd[0]";

	} else {
		# ('deploy', $d)
		my $allow_script_wrapper = !(grep {$_ eq $cmd[0]} (qw(
			int
		)));
		unshift(@cmd, '-n') if $noninteractive;
		unshift(@cmd, $bosh);

		# An interactive command runs on a pseudo-terminal, through script(1),
		# so that bosh prompts and shows progress as it would for an operator.
		# What it prints is read from the pipe, in memory, and no typescript
		# is written.  It merges bosh's stdout and stderr, and whether that
		# is traced is for the method that built the command to declare, as
		# it is for any other.
		#
		# A passthrough command is one whose output the operator asked for,
		# such as `genesis <env> bosh vms`.  Off a terminal, it needs no
		# pseudo-terminal: bosh writes to the operator's stdout itself, as it
		# would if run by hand, and Genesis neither reads nor keeps it.
		my $direct = delete($opts->{passthrough}) && !-t STDOUT;
		if ($opts->{interactive} && $allow_script_wrapper && !$direct) {
			@cmd = Genesis::pty_command(@cmd);
			$watch = _interactive_watch();
			$opts->{stream}    = $watch->{chunk};
			$opts->{on_signal} = $watch->{signal};
		}
	}

	dump_var("bosh command" => [map {Genesis::traced_arg($_)} @cmd]);
	delete $self->{last_interactive_status};
	my @results = run($opts, @cmd);
	return $results[0] if $opts->{passfail}; # run answers passfail itself

	if ($watch) {
		my $status = $self->{last_interactive_status} = $watch->{finish}->($results[1]);
		$results[0] =~ s/^\^D[\x08]*// if defined($results[0]); # macOS script(1) echoes the EOF it sends
		$results[2] = undef; # script(1)'s own stderr, which is not bosh's
		trace("bosh tasks: %s; exit code %s%s",
			(join(', ', map {"$_->{id} ".($_->{state} // 'with no final state')} @{$status->{tasks}}) || 'none'),
			$results[1] // 'unknown',
			$status->{interrupted} ? '; interrupted' : '');
	}
	_trace_listing_summary($listing, $results[0])
		if $listing && !$watch && !$results[1] && defined($results[0]);
	return !$results[1] if $passfail;
	return wantarray ? @results : $results[1];
}

# }}}
# _trace_listing_summary - trace what a listing's parsed output measures {{{
#
# Only what bosh itself names is kept: each table's content type, when it is
# a plain word, and its count of rows.  Output that is not bosh's JSON is
# measured in lines.  No value from a row is traced.
sub _trace_listing_summary {
	my ($listing, $out) = @_;
	my $data = eval { JSON::PP->new->allow_nonref(0)->decode($out) };
	if (ref($data) eq 'HASH' && ref($data->{Tables}) eq 'ARRAY') {
		my @tables = map {
			my $content = (ref($_) eq 'HASH' && defined($_->{Content}) && $_->{Content} =~ /\A[a-z][a-z_-]{0,31}\z/)
				? $_->{Content} : 'a table';
			my $rows = (ref($_) eq 'HASH' && ref($_->{Rows}) eq 'ARRAY') ? scalar(@{$_->{Rows}}) : 0;
			sprintf("%s with %d row%s", $content, $rows, $rows == 1 ? '' : 's');
		} @{$data->{Tables}};
		trace("bosh %s listed %s", $listing, @tables ? join(', ', @tables) : 'no tables');
	} else {
		my $lines = () = $out =~ /^.*\S.*$/mg;
		trace("bosh %s listed %d line%s", $listing, $lines, $lines == 1 ? '' : 's');
	}
	return;
}

# }}}
# last_interactive_status - how the last interactive bosh command ended {{{
#
# The tasks it named, each with the final state bosh reported for it, if
# any, its exit code, and whether it was interrupted, all taken from what
# bosh printed and how it ended, as they happened.  A task with no final
# state may still be running on the director.
sub last_interactive_status {
	return $_[0]->{last_interactive_status};
}

# }}}
# _interactive_watch - follow an interactive bosh command's output {{{
#
# What bosh prints is passed straight to Genesis's stdout as it arrives,
# wherever that points, a terminal or a pipeline's build log, and to nothing
# else: it is where an operator reads how a deploy is going and why one
# failed.  The tasks bosh names and the final state it reports for each are
# kept for the caller.
sub _interactive_watch {
	my $raw;
	STDOUT->flush;
	STDERR->flush;
	open($raw, '>&', \*STDOUT) or undef($raw);
	binmode($raw) if $raw;
	my %status = (tasks => [], signal => undef);
	my %task;
	my $line = '';
	my $seen = sub {
		my ($text) = @_;
		$text = Genesis::Term::decolorize($text) =~ s/\r//gr =~ s/\s+\z//r;
		return unless $text =~ /^Task (\d{1,12})(?: (done|error|cancelled|timeout))?$/;
		my ($id, $state) = ($1, $2);
		push @{$status{tasks}}, ($task{$id} = {id => $id}) unless $task{$id};
		$task{$id}{state} = $state if $state && !$task{$id}{state};
	};
	return {
		chunk => sub {
			my ($data) = @_;
			if ($raw) {
				syswrite($raw, $data);
			} else {
				print STDOUT $data;
			}
			$line .= $data;
			$seen->($1) while $line =~ s/\A([^\n]*)\n//;
			$line = substr($line, -4096) if length($line) > 65536;
		},
		signal => sub { $status{signal} //= $_[0] },
		finish => sub {
			my ($rc) = @_;
			$seen->($line) if length($line);
			close($raw) if $raw;
			$status{rc} = $rc;
			$status{interrupted} = (defined($status{signal}) || _interrupt_exit($rc)) ? 1 : 0;
			return \%status;
		},
	};
}

# }}}
# _interrupt_exit - whether an exit code is that of a command stopped by a signal {{{
#
# util-linux script(1) and a shell report a command killed by a signal as
# 128 plus its number.  macOS script(1) exits with the signal's number,
# so there INT and TERM are 2 and 15; HUP would be 1, which is also how
# bosh reports any failure, so it is not counted.
sub _interrupt_exit {
	my ($rc) = @_;
	return 0 unless defined($rc) && $rc =~ /\A\d+\z/;
	return 1 if $rc > 128 && $rc < 160;
	return 1 if $^O eq 'darwin' && ($rc == 2 || $rc == 15);
	return 0;
}

# }}}
# task_output - a bosh transcript from its first task line on {{{
#
# What a deploy prints ahead of its first task is the manifest diff and
# the prompt.  Run with --no-redact, that diff holds the manifest's values,
# so a record of such a deploy starts here.  Empty where no task started.
sub task_output {
	my ($transcript) = @_;
	return undef unless defined($transcript);
	my $plain = Genesis::Term::decolorize($transcript) =~ s/\r//gr;
	return $plain =~ /^(Task \d+[ \t]*\n.*)\z/ms ? $1 : '';
}

# }}}
# interpolate_vars - have bosh interpolate a variables file against itself {{{
sub interpolate_vars {
	my ($self, $file) = @_;
	# The file holds a deployment's variables, and so does what bosh prints.
	my ($out, $rc, $err) = $self->execute({output => 'conceal'}, 'interpolate -l "$1" "$1"', $file);
	bail(
		Genesis::failure_detail('conceal', $err, $out),
		"Failed to interpolate BOSH variables: bosh exited %d (%s)", $rc, Genesis::failure_kind($err, $out)
	) if $rc;
	return $out;
}

# }}}
# passthrough - run the operator's own bosh command, for the operator {{{
sub passthrough {
	my ($self, @args) = @_;
	my $opts = ref($args[0]) eq 'HASH' ? shift @args : {};
	# What the operator asked for is theirs to read, and can be anything,
	# so where it is read through the pseudo-terminal it is concealed.
	return $self->execute({%$opts, output => 'conceal', interactive => 1, passthrough => 1}, @args);
}

# }}}

# dryrun_of - execute a bosh command in dry-run mode {{{
sub dryrun_of {
	my ($self, @cmd) = @_;
	my $opts = {};
	my $execute = 0;
	my $exec_msg = "";
	my $interactive = undef;
	if (ref($cmd[0]) eq 'HASH') {
		$opts = {%{shift @cmd}}; # the caller's hash is left as it was
		$execute = delete($opts->{execute}) || 0;
		$interactive = delete($opts->{interactive});
		if (defined($opts->{exec_msg})) {
			$exec_msg = " ".delete($opts->{exec_msg});
		}
	}
	$interactive = 1 if $execute && !defined($interactive);

	my $command = join(' ', map {$_ =~ /\s/ ? "'$_'" : $_} (humanize_path(scalar($self->command)), @cmd));
	if (ref($self)->has_director) {
		dryrun(
			"\nwould execute #G{%s} on #M{%s} BOSH director%s",
			$command,
			$self->{alias} || $self->{host},
			$execute ? ", resulting in$exec_msg:" : "."
		);
	} else {
		dryrun(
			"\nwould execute #G{%s}%s",
			$command,
			$execute ? ", resulting in$exec_msg:" : "."
		);
	}
	return 1 unless $execute;
	$execute = [qw/--dry-run/] unless ref($execute) eq 'ARRAY';
	@cmd = (@cmd, @$execute);
	return $self->execute({%$opts, interactive => $interactive}, @cmd);
}
# }}}
# }}}
# }}}
1
# vim: fdm=marker:foldlevel=1:noet
