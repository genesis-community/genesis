package Genesis;
use strict;
use warnings;
no warnings 'utf8';
use utf8;

our $APP     = "genesis";
# `//=` lets a caller (t/helper.pm's test-harness seed) pin
# $Genesis::VERSION before `use Genesis;` and have that pin survive
# the load.  `pack` rewrites this line to a literal `= "X.Y.Z";` at
# release time; local dev overrides via $GENESIS_DEV_VERSION.
our $VERSION;
$VERSION //= $ENV{GENESIS_DEV_VERSION} // "(development)";
our $BUILD   = "";

our $GITHUB  = "https://github.com/genesis-community/genesis";

use Genesis::Log;
use Genesis::Term;
use Genesis::State;
use Genesis::Error;

use Cwd ();
# Snapshot cwd as early as possible so the END block below can restore
# it before File::Temp's rmtree runs at process exit.  BEGIN so the
# snapshot lands at compile time, before any Genesis-triggered chdir
# (env loading, kit resolution) has a chance to move us.
our $INITIAL_CWD;
BEGIN { $INITIAL_CWD = Cwd::cwd() }
use Data::Dumper;
use Encode qw/decode_utf8/;
use File::Basename qw/basename dirname/;
use File::Find ();
use File::Temp qw/tempdir/;
use IO::Socket;
use JSON::PP ();
use POSIX qw/strftime/;
use Scalar::Util ();
#use Symbol qw/qualify_to_ref/;
use Time::HiRes qw/gettimeofday/;
use Time::Piece;
use Time::Seconds;

use utf8;

BEGIN { # Enable development mode if GENESIS_DEV_MODE is set
	if ($ENV{GENESIS_DEV_MODE} && $ENV{GENESIS_DEV_MODE} =~ /^(?:1|yes|true)$/i) {
		printf STDERR "Running in development mode, using Genesis lib from %s\n",
			$ENV{GENESIS_LIB} || $ENV{HOME}.'/.genesis/lib';
		eval {require Pry; Pry->import()};
		printf STDERR "  - Pry is %s on this system\n", $@ ? 'not available' : 'available';
		eval {require Carp::Always; Carp::Always->import()};
		printf STDERR "  - Carp::Always is %s\n", $@ ? 'not available on this system' :'active';
		eval {require Smart::Comments; Smart::Comments->import()};
		printf STDERR "  - Smart::Comments is %s\n", $@ ? 'not available on this system' :'active';
	}
}

# A Carp backtrace quotes each caller's arguments, and development mode
# adds one to every die, Carp::Always included, so a die anywhere below a
# call that was handed a credential would put it in the message.  Each
# argument is shown by its type or length instead, unless secrets are being
# traced on purpose, where Carp shows them as it always did.
require Carp;
my $carp_format_arg = \&Carp::format_arg;
{
	no warnings 'redefine';
	*Carp::format_arg = \&_backtrace_arg;
}
sub _backtrace_arg {
	my ($arg) = @_;
	return $carp_format_arg->(@_) if secrets_trace_asked();
	return 'undef' unless defined($arg);
	if (ref($arg)) {
		require Scalar::Util;
		my $class = Scalar::Util::blessed($arg);
		my $type = Scalar::Util::reftype($arg);
		return defined($class) ? "$class=$type" : $type;
	}
	return sprintf('<%d bytes>', length($arg));
}

use constant {
	EXODUS_TIME_FORMAT => "%Y-%m-%d %H:%M:%S %z",
	EXODUS_TIME_FORMAT_SHORT => "%Y%m%d%H%M%S",
};

# Timezone hackage to workaround keeping local TZ;
unless ($ENV{ORIG_TZ}) {
	POSIX::tzset();
	$ENV{ORIG_TZ}=(POSIX::tzname)[(localtime())[8]];
	$ENV{TZ} = "UTC";
	POSIX::tzset();
}

use base 'Exporter';
our @EXPORT = qw/
	EXODUS_TIME_FORMAT
	EXODUS_TIME_FORMAT_SHORT

	in_repo_dir in_kit_dir

	logger
	error bail bug fatal warning info output success notice dryrun
	raised
	debug trace dump_stack dump_var qtrace

	vaulted
	workdir tmpfile

	semver
	by_semver
	new_enough

	time_exec

	parse_uri
	is_valid_uri

	strfuzzytime
	get_real_local_timezone
	local_strftime
	pretty_duration
	ordify
	count_nouns
	with_article register_articles type_name
	bail_text

	spruce_diff changed_paths

	run lines curl fake_tty pty_command shell_quote
	read_json_from
	safe_path_exists

	slurp
	mkfile_or_fail mkdir_or_fail
	chdir_or_fail chmod_or_fail
	symlink_or_fail
	copy_or_fail
	copy_tree_or_fail
	expand_path
	absolute_path
	humanize_path
	humanize_bin

	load_json load_json_file save_to_json_file
	load_yaml load_yaml_file save_to_yaml_file
	to_yaml

	pushd popd

	struct_set_value
	struct_lookup
	struct_has
	flatten
	unflatten
	deep_merge
	priority_merge
	in_array
	index_of
	compare_arrays
	delete_from_array
	sentence_join
	parse_fixed_width_table
	uniq
	get_opts

	tcp_listening
	die_unless_controlling_terminal

	validate_global_config global_config_schema
/;

# Asked for by name rather than handed to every module that says
# use Genesis, because the name is a general one and a module of its own
# could reasonably want it for something else.
our @EXPORT_OK = qw/
	without_backtrace
/;

sub init_forked_child {
	# Defensive setup run inside the child branch immediately after fork()
	# in any Genesis-spawned helper process.  The child is expected to
	# exit via POSIX::_exit (which skips END / DESTROY entirely); this
	# routine guards against accidental `exit` / `die` paths and against
	# terminal contention with the parent.
	#
	# Notes on what is NOT needed here:
	# - Service::Vault::Local::shutdown already self-guards by comparing
	#   the encoded parent PID in the vault name against $$, so a child
	#   running its DESTROY chain will no-op rather than killing the
	#   parent's safe.  No need to clear the vault cache.
	# - bin/genesis's END block calls shutdown_all, which inherits the
	#   same PID guard.  POSIX::_exit also skips it.

	# Wipe the at_exit hook queue inherited from the parent.  User code
	# may have registered arbitrary callbacks via Genesis::Commands::at_exit;
	# those belong to the parent's lifecycle, not ours.
	@{$Genesis::Commands::END_HOOKS} = ()
		if defined $Genesis::Commands::END_HOOKS;

	# Don't compete with the parent for terminal input.  Redirect rather
	# than close so fd 0 stays bound to a benign source — a closed fd 0
	# can be reclaimed by the next open() in the child, which would let
	# something later refer to STDIN and actually be reading/writing the
	# wrong file.
	open(STDIN, '<', '/dev/null') or close STDIN;

	# Signal-driven exits go through POSIX::_exit so END / DESTROY do not
	# run even if our caller forgot to handle a signal explicitly.
	$SIG{TERM} = sub { POSIX::_exit(0) };
	$SIG{INT}  = sub { POSIX::_exit(0) };
	$SIG{HUP}  = sub { POSIX::_exit(0) };

	return;
}

sub Init {
	my $version = shift // $Genesis::VERSION;
	$Genesis::RC = Genesis::Config->new($ENV{HOME}."/.genesis/config");
	# FIXME: If command is ping, don't error out, but print validation errors
	validate_global_config($Genesis::RC);
	Genesis::Log->setup_from_configs($Genesis::RC->get("logs",[]));

	our $USER_AGENT_STRING = "genesis/$Genesis::VERSION";

	# Config vars
	$ENV{GENESIS_SHOW_DURATION} //= $Genesis::RC->get("show_duration", 0);

	# Systems Operations
	$ENV{GENESIS_LIB}          ||= $ENV{HOME}."/.genesis/lib";
	$ENV{GENESIS_CALLBACK_BIN} ||= $ENV{HOME}."/.genesis/genesis";
	$ENV{GENESIS_VERSION}        = $version;
	$ENV{GENESIS_ORIGINATING_DIR}= Cwd::getcwd;
	$ENV{GENESIS_CALL_BIN}       = humanize_bin();
	# The command line can carry a credential an operator passed through to
	# bosh or credhub, and it heads every log.  The command and its options
	# are not known yet, so it shows only the length of every argument, and
	# prepare_command shows the command and its options once they are.
	$ENV{GENESIS_FULL_CALL}      = join(" ", $ENV{GENESIS_CALL_BIN}, traced_cli_args({}, @ARGV));
}

sub deployment_roots_map {
	# Returns a list of deployment root labels, and a hash of label => path.
	my @extras = @_;
	my @roots = @{$Genesis::RC->get("deployment_roots", [])};
	my @expanded_roots;

	# Humanize in the extras list
	@extras = map {[$_->[0], expand_path($_->[1])]} @extras;

	# Process the roots list, validating root labels and expanding paths.
	for my $root (@roots) {
		my ($label, $given, $path);
		if (ref($root) eq 'ARRAY') {
			($label, $given) = @$root;
			bail(
				"Deployment root labels cannot start with a '\@' character.  This is ".
				"reserved for Genesis internal use.  Please check your configuration ".
				"file or GENSIS_DEPLOYMENT_ROOTS environment variable."
			) if $label =~ /^@/;
			$path = expand_path($given);
		} else {
			$given = $root;
			$path = expand_path($given);
		}

		# expand_path ends in abs_path, which yields undef for a path that
		# is not there.  Carrying that undef leaves every later reader of
		# the map to warn about it instead.
		unless (defined $path) {
			warning(
				"Deployment root %s does not exist -- skipping it.",
				defined($label) ? "#C{$label} (#C{$given})" : "#C{$given}"
			);
			next;
		}

		# Check if unlabeled roots are in the extras list
		unless (defined $label) {
			my ($extra_label) = map {$_->[0]} grep {$_->[1] eq $path} @extras;
			$label = $extra_label // $path;
		}
		push @expanded_roots, { label => $label, path => $path };
	}

	# Check for any duplicate labels
	my @labels;
	my %deployment_roots = ();
	# FIXME: This should process the labels as a pool, not a first-come-first-serve
	# manner, so that each path using the same label is equally expressive.  As it
	# is now, the third path will get the original label, while the first two are
	# modified to be expanded based on their unique path components.
	for my $root (@expanded_roots) {
		my $label = $root->{label};
		if ($deployment_roots{$label}) {
			bail("Duplicate deployment root label '%s' found", $label);

			# TODO: Come up with another unique label based on the existing path using that label
			my ($first_label, $second_label) = unique_path_diff($label, $deployment_roots{$label}, $root->{path});
			unless ($first_label eq $label) {
				$deployment_roots{$first_label} = delete($deployment_roots{$label});
				$labels[index_of($label, @labels)] = $first_label;
			}
			$label = $second_label;
		}
		push @labels, $label;
		$deployment_roots{$label} = $root->{path};
	}

	# Add any unused extras to the list
	my ($missing_extras) = compare_arrays(
		[map {$_->[1]} @extras ],
		[values %deployment_roots]
	);
	for my $extra (@$missing_extras) {
		my ($label) = map {$_->[0]} grep {$_->[1] eq $extra} @extras;
		push @labels, $label;
		$deployment_roots{$label} = $extra;
	}

	return wantarray ? (\@labels, \%deployment_roots) : {
		labels => \@labels,
		roots  => \%deployment_roots
	}
}

sub expand_path {
	my ($path, $base_path) = @_;
	return undef unless defined $path;

	# Expand tilde patterns
	if ($path =~ /^~/) {
		if ($path eq '~' || $path =~ m{^~/}) {
			$path =~ s{^~}{$ENV{HOME}};
		} elsif ($path =~ m{^~([^/]+)}) {
			# Handle ~username expansion
			my $user_home = (getpwnam($1))[7];
			bail("Unknown user '$1' in path expansion") unless $user_home;
			$path =~ s{^~[^/]+}{$user_home};
		}
	}

	# Expand environment variables
	while ($path =~ s#\$(?:\{([A-Za-z0-9_]+)\}|([A-Za-z0-9_]+))#$ENV{$1//$2}||$&#e) {
		bail(
			"Environment variable '%s' is not set in path %s", $1//$2, $path
		) unless defined $ENV{$1//$2};
	}

	# Convert to absolute path and resolve symlinks (abs_path does both)
	pushd($base_path) if ($base_path);
	$path = Cwd::abs_path($path);
	popd() if ($base_path);

	return $path;
}

# Legacy alias for backward compatibility
sub absolute_path {
	return expand_path(@_);
}

sub in_repo_dir {
	return  -d ".genesis" && -e ".genesis/config" && slurp(".genesis/config") =~ m/^deployment_type:/m;
}

sub in_kit_dir {
	return -f "kit.yml";
}

sub vaulted {
	return !! Service::Vault->current
}

sub safe_path_exists {
	bug("Cannot verify path exists in safe without a vault being selected first")
		unless Service::Vault->current;
	return Service::Vault->current->has($_[0]);
}

sub logger     {$Genesis::Log::Logger//Genesis::Log->new()->configure_log()}
sub output     {logger->output({offset => 1},@_);}
sub fatal      {logger->fatal({offset => 1},@_);}
sub error      {logger->error({offset => 1},@_);}
sub warning    {logger->warning({offset => 1},@_);}
sub deprecation{logger->warning({offset => 1, context => 'deprecation', label => 'DEPRECATED'}, @_);}
sub success    {logger->warning({offset => 1, emoji => 'tada', colors => 'gk', label => 'DONE'}, @_);}
sub dryrun     {logger->warning({offset => 1, emoji => 'noentry', colors => 'Wg', label => 'DRYRUN'}, @_);}
sub notice     {logger->notice({offset => 1}, @_);}
sub info       {logger->info({offset => 1},@_);}
sub debug      {logger->debug({offset => 1},@_);}
sub trace      {logger->trace({offset => 1},@_);}
sub qtrace     {logger->trace({show_stack => 'none', offset => 1},@_);}
sub dump_var   {logger->dump_var({offset => 1},@_);}
sub dump_stack {logger->dump_stack({offset => 1},@_);}

# Set with local by a caller that reports an exception itself, so a bail
# inside its eval does not trace the message.
our $BAIL_IS_PRIVATE = 0;

sub bail {
	# Get any prefix options (sent as hash references)
	my $options = {};
	while (ref($_[0]) eq 'HASH') {
		my $more_options = shift;
		$options->{offset} = $options->{offset}||0 + delete($more_options->{offset}) if $more_options->{offset};
		@{$options}{keys %$more_options} = values %$more_options;
	}

	# A caught error handed on as an argument keeps what it knew: the kind
	# of failure, and its exit code where it named one.  It is looked for
	# before the arguments are formatted, which leaves only their text.
	my ($carried) = grep {raised($_)} @_;
	my $state = delete($options->{state});
	my $rc    = delete($options->{exitcode});
	($state, $rc) = ($carried->state, $carried->exitcode)
		if $carried && defined $carried->exitcode;

	# What a failed command itself said, where that may quote a secret, is
	# given as detail and kept out of the message.  It stays with the error,
	# and with one that carries this one on.
	my $exposure = delete($options->{detail_exposure});
	my $detail   = delete($options->{detail});
	($detail, $exposure) = ($carried->detail, $carried->data_for('detail_exposure'))
		if !defined($detail) && $carried;

	# It goes into this message as it was written, so its colours are made
	# once, with this message's, and it is wrapped once with it.
	my $msg = fix_wrap(map {raised($_) ? $_->msg : $_} @_)."\n";
	my $error = Genesis::Error->new(
		state => $state // 'error', exitcode => $rc, msg => $msg =~ s/\s+\z//r,
		(defined($detail) ? (data => {detail => $detail, detail_exposure => $exposure // 'conceal'}) : ()));

	# Make sure there's a stderr log running and its level is at least fatal
	logger->configure_log(level => "FATAL") unless (logger->is_logging("FATAL"));

	if ($^S && !envset("GENESIS_IGNORE_EVAL")) {
		# die if in an eval, with an error that still says its kind and its
		# code to whoever catches it.  A caller that will report the failure
		# itself, such as a config hook whose kit messages can quote
		# credentials, sets $BAIL_IS_PRIVATE, and the trace then gets only
		# the size, unless secrets are being traced on purpose.
		if ($BAIL_IS_PRIVATE && !secrets_traced()) {
			logger->trace("Fatal exception caught (%d bytes of message withheld)", length($msg));
		} else {
			logger->trace("Fatal exception caught: %s", $msg);
		}
		die $error;
	}

	# log a fatal message and exit
	$rc = $error->exitcode // 1;
	logger->fatal({offset=>1},$options, "\n".$msg);
	show_error_detail($error);
	show_cursor(); # restore cursor visibility if we hid it
	exit $rc;
}

# show_error_detail - show what a failed command said, on the console alone {{{
#
# An error's detail is what the command printed.  It is logged at the error
# level, so the console gets it under --quiet too.  Unless the method that
# built the command declared its error output `reveal`, the detail can quote
# a secret and is a private entry: a log file gets a note of its size.
sub show_error_detail {
	my ($error) = @_;
	my $detail = raised($error) ? $error->detail : undef;
	return unless defined($detail) && $detail =~ /\S/;
	my $private = ($error->data_for('detail_exposure') // 'conceal') eq 'reveal' ? 0 : 1;
	logger->error({private => $private, raw => 1, offset => 1}, "%s", $detail =~ s/\s+\z//r);
	return 1;
}

# }}}
# failure_detail - the bail options that carry a failed command's words {{{
#
# For the method that built the command: what it printed, trimmed and
# joined, with how that method declares its error output.
sub failure_detail {
	my ($exposure, @streams) = @_;
	bug("failure_detail was given the exposure '%s', and it takes 'reveal' or 'conceal'", $exposure // 'undef')
		unless defined($exposure) && $exposure =~ /\A(?:reveal|conceal)\z/;
	my @said = map {s/\s+\z//r} grep {defined && /\S/} @streams;
	return {} unless @said;
	return {detail => join("\n", @said), detail_exposure => $exposure};
}

# }}}
# show_failure_detail - show what a failed command said, where it failed {{{
#
# For a failure Genesis reports and carries on from, or hands back as a
# message for its caller to print: there is no error to carry the command's
# words, so they are shown here, as an error's detail is.
sub show_failure_detail {
	my ($exposure, @streams) = @_;
	my $said = failure_detail($exposure, @streams)->{detail};
	return unless defined $said;
	logger->error({private => ($exposure eq 'reveal' ? 0 : 1), raw => 1, offset => 1}, "%s", $said);
	return 1;
}

# }}}
# carried_detail - the bail options that hand a caught error's detail on {{{
#
# For a caller that reports a caught error inside a message of its own:
# bail carries the detail of an error among its arguments, and this is for
# the caller that has only the error's text there.
sub carried_detail {
	my ($error) = @_;
	return {} unless raised($error) && defined($error->detail);
	return {detail => $error->detail, detail_exposure => $error->data_for('detail_exposure') // 'conceal'};
}

# }}}

# raised - the error a caught failure is, where bail raised it {{{
sub raised {
	my ($caught) = @_;
	return Scalar::Util::blessed($caught) && $caught->isa('Genesis::Error')
		? $caught : undef;
}

# }}}
# uncaught - a __DIE__ handler: an error bail raised leaves with its own code {{{
sub uncaught {
	# Compiling, or inside an eval, where something is there to catch it
	return if !defined($^S) || $^S;
	my $raised = raised($_[0]) or return;
	print STDERR $raised->rendered;
	show_error_detail($raised);
	show_cursor();
	exit($raised->exitcode // 1);
}

# }}}

sub bug {

	# Get any prefix options (sent as hash references)
	my $options = {};
	while (ref($_[0]) eq 'HASH') {
		my $more_options = shift;
		$options->{offset} = $options->{offset}||0 + delete($more_options->{offset}) if $more_options->{offset};
		@{$options}{keys %$more_options} = values %$more_options;
	}
	my $msg = fix_wrap(@_);

	$msg .= "\n\n".
					"#R{This is most likely a bug in Genesis itself.}  ".
					"Please file an issue on #Bu{$GITHUB/issues/new} with the following ".
					"stack info:\n";
	$msg .= csprintf("  #Ki{%s:L%d%s\n}", $_->{file}||'', $_->{line}, $_->{sub} ? " (in $_->{sub})" : '')
		for (Genesis::Log::get_stack(1));

	if ($Genesis::VERSION =~ /dev/) {
		$msg .= "\n".
			"[[#Y{NOTE:} >>This is a development build of Genesis, not an official ".
			              "release.  Please try to reproduce this behavior with an ".
			              "officially-released version before submitting issues to ".
			              "the Genesis Github repository.\n"
	}

	if ($^S && !envset("GENESIS_IGNORE_EVAL")) {
		# die if in an eval;
		logger->trace("Bug caught: $msg");
		show_cursor(); # restore cursor visibility if we hid it
		die "\n".csprintf("%s",wrap($msg,terminal_width,"#r{[FATAL]} ")."\n\n");
	}

	# Make sure there's a stderr log running and its level is at least fatal
	logger->configure_log(level => "FATAL") unless (logger->is_logging("FATAL"));

	my $rc = delete($options->{exitcode}) // 1;
	logger->fatal({offset=>1, show_stack => 'none'},$options, "\n".$msg."\n");
	show_cursor(); # restore cursor visibility if we hid it
	exit $rc;
}

my $WORKDIRS = {};
sub workdir {
	my $suffix = shift // '';
	$suffix =~ s/^(.+)$/_\U$1/;
	if ($suffix) {
		$WORKDIRS->{$suffix} //= $ENV{"GENESIS_WORKDIR$suffix"} if $ENV{"GENESIS_WORKDIR$suffix"};
		if (defined($WORKDIRS->{$suffix})) {
			trace "Reusing temporary directory %s specified by \$GENESIS_WORKDIR%s", $WORKDIRS->{$suffix}, $suffix;
			return $WORKDIRS->{$suffix} ;
		}
	}
	# Provide a temporary directory inside of the autocleaning temporary
	# directory so that the inside directory can be deleted and recreated
	my $workdir = tempdir(DIR => tempdir(CLEANUP => 1));
	trace "Provided temporary directory $workdir, which will be removed when this process ends";
	return $workdir unless $suffix;
	return $ENV{"GENESIS_WORKDIR$suffix"} = $WORKDIRS->{$suffix} = $workdir;
}

sub tmpfile {
	my (%opts) = @_;
	my $dir = $opts{dir} // workdir;
	my $ext = $opts{ext} // '';
	my $template = $opts{template} // 'tmp_XXXXXXXXXX';
	my (undef, $filename) = File::Temp::tempfile($template, DIR => $dir, SUFFIX => $ext, OPEN => 0);
	return $filename;
}

# Above any candidate number, a time to the second included (14 digits),
# and far enough below 2**53 that the subtraction is exact in a double.
use constant RC_OFFSET => 1e15;

sub semver {
	my ($v) = @_;
	if ($v && $v =~ m/^v?(\d+)(?:\.(\d+)(?:\.(\d+)(?:[\.-]rc[\.-]?(\d+))?)?)?(?:\+[0-9A-Za-z.-]+)?$/i) {
		# A candidate's number less an offset no number reaches, so it is
		# below its release's 0; see the POD for the offset.
		my $rc = defined $4 ? $4 - RC_OFFSET : 0;
		return wantarray ? ($1, $2 || 0, $3 || 0, $rc)
		                 : [$1, $2 || 0, $3 || 0, $rc];
	}
	return;
}

sub by_semver ($$) { # sort block -- needs prototype
	my ($a, $b) = @_;
	my @a = semver($a);
	my @b = semver($b);
	return 0 unless @a && @b;
	while (@a || @b) {
		$a[0] ||= 0;
		$b[0] ||= 0;
		return 1 if $a[0] > $b[0];
		return -1 if $a[0] < $b[0];
		shift @a;
		shift @b;
	}
	return 0;
}

sub new_enough {
	my ($v, $min) = @_;
	return 0 unless semver($v) && semver($min);
	return by_semver($v, $min) >= 0;
}

# next_rc - the candidate number after the one semver() gave {{{
sub next_rc {
	my ($rc) = @_;
	return ($rc ? $rc + RC_OFFSET : 0) + 1;
}

# }}}

sub strfuzzytime {
	my ($datestring,$output_format, $input_format) = @_;
	$input_format //= ref($datestring) eq 'Time::Seconds'
		? 'seconds'
		: "%Y-%m-%d %H:%M:%S %z";

	my ($delta,$fuzzy,$past,$time);
	if ($input_format eq 'seconds') {
		if (ref($datestring) eq 'Time::Seconds') {
			$delta = $datestring;
			$time = $delta->seconds;
		} elsif ($datestring->can('seconds')) {
			$time = $datestring->seconds;
			$delta = Time::Seconds->new($time);
		} elsif (ref($datestring) eq '' && $datestring =~ /^\d+$/) {
			$time = $datestring;
			$delta = Time::Seconds->new($datestring);
		} else {
			bug("Invalid input for 'seconds' format: %s", ref($datestring) || $datestring);
		}
	} else {
		$time = ref($datestring) eq 'Time::Piece'
			? $datestring
			: Time::Piece->strptime($datestring, $input_format);
		$delta = Time::Piece->new() - $time;
		$past = ($delta >= 0);
		$delta = - $delta unless $past;
	}

	# Adapted from rails' distance_of_time_in_words
	if ($delta->minutes < 2) {
		if ($delta->seconds < 20) {
			$fuzzy = "a few moments";
		} elsif ($delta->seconds < 40 ) {
			$fuzzy = "half a minute";
		} elsif ($delta->seconds < 60 ) {
			$fuzzy = "less than a minute" ;
		} else {
			$fuzzy = "about a minute";
		}
	} elsif ($delta->minutes < 50) {
		$fuzzy = sprintf("about %d minutes", $delta->minutes);
	} elsif ($delta->minutes < 90) {
		$fuzzy = "about an hour";
	} elsif ($delta->hours < 22) {
		$fuzzy = sprintf("about %d hours", $delta->hours);
	} elsif ($delta->hours < 42) {
		$fuzzy = "about a day";
	} elsif ($delta->days < 6) {
		$fuzzy = sprintf("about %d days", $delta->days + 0.5);
	} elsif ($delta->days < 13) {
		$fuzzy = "about a week";
		$fuzzy .= " and a half" if $delta->days >= 10;
	} elsif ($delta->days < 34) {
		my $half = (int($delta->weeks) == int($delta->weeks + 0.5)) ? "" : " and a half";
		$fuzzy = sprintf("about %d%s weeks", $delta->weeks, $half );
	} elsif ($delta->months < 1.5) {
		$fuzzy = "more than a month";
	} elsif ($delta->months < 22) {
		my $approach = (int($delta->months) == int($delta->months + 0.5)) ? "just over" : "almost";
		$fuzzy = sprintf("%s %d months", $approach, $delta->months + 0.5);
	} elsif ($delta->months < 25) {
		$fuzzy = "about 2 years";
	} else {
		my $half = (int($delta->years) == int($delta->years + 0.5)) ? "" : " and a half";
		$fuzzy = sprintf("more than %d%s years", $delta->years, $half );
	}
	if ($input_format eq 'seconds') {
		$fuzzy = sprintf(
			# ie "%s seconds - %~"
			join($fuzzy, split(/%~/, $output_format)),
			$time
		) if $output_format;
	} else {
		$fuzzy = $past ? "$fuzzy ago" : "in $fuzzy";
		if ($output_format) {
			my @lt = localtime($time->epoch); # Convert to localtime
			$fuzzy = join($fuzzy, map {strftime($_, @lt)} split(/%~/, $output_format))
		}
	}
	return $fuzzy;
}

sub get_real_local_timezone {
	my $tz = $ENV{ORIG_TZ};
	if (-l '/etc/localtime') {
		($tz = readlink '/etc/localtime') =~ s#.*zoneinfo/##;
	} elsif (-f '/etc/timezone') {
		$tz = `cat /etc/timezone`
	}
	$tz
}

sub local_strftime {
	my $time = shift;
	$ENV{TZ} = get_real_local_timezone();
	POSIX::tzset();
	my $out = localtime($time)->strftime(@_);
	$ENV{TZ} = "UTC";
	POSIX::tzset();
	return $out;
}

our %ord_suffix = (11 => 'th', 12 => 'th', 13 => 'th', 1 => 'st', 2 => 'nd', 3 => 'rd');
sub ordify {
	return "$_[0]". ($ord_suffix{ $_[0] % 100 } || $ord_suffix{ $_[0] % 10 } || 'th')." ";
}

sub parse_uri {
	my ($uri) = @_;
	# https://tools.ietf.org/html/rfc3986
	# We use very basic validation
	$uri =~ m/^(?<uri>
		(?<scheme>[a-zA-Z][a-zA-Z0-9+.-]+):\/\/
		(?<authority>
			(?:(?<userinfo>(?<user>[^:@]+)(?::(?<password>[^@]+)))?@)?
			(?<host>[a-zA-Z0-9.\-_~]+)?
			(?::(?<port>\d+))?
		)
		(?<path>(?:[a-zA-Z0-9-._~]|[a-f0-9]|[!\$&'()*+,;=:@])+(?:\/(?:[a-zA-Z0-9-._~]|[a-f0-9]|[!\$&'()*+,;=:@])*)*|(?:\/(?:[a-zA-Z0-9-._~]|[a-f0-9]|[!\$&'()*+,;=:@])+)*)?
		(?:\?(?<query>(?:[a-zA-Z0-9-._~]|[a-f0-9]|[!\$&'()*+,;=:@]|%[A-Fa-f0-9]{2})+))?
		(?:\#(?<fragment>(?:[a-zA-Z0-9-._~]|[a-f0-9]|[!\$&'()*+,;=:@])+))?
	)$/gsx;
	return %+;
}

sub is_valid_uri {
	return unless defined($_[0]);
	my %components = parse_uri($_[0]);
	return unless ($components{scheme}||"") =~ /^(https?|file)$/;
	return unless $components{authority} || ($components{scheme} eq 'file' && $components{path});
	return $components{uri};
}

# Environment variables whose values run() may write to a trace.  The
# environment handed to a command routinely carries credentials -- every
# bosh call gets BOSH_CLIENT_SECRET, every manifest merge CREDHUB_SECRET --
# so this is an allowlist: a key shows its value only if it is named here,
# and every other key shows its name and a byte count.  Add a key only if
# its value can never be a credential.  Proxy URLs stay off the list,
# since they can embed a username and password, and so do free-form
# values such as a vault descriptor.
our %TRACE_VISIBLE_ENV = map {$_ => 1} qw(
	BOSH_ALIAS BOSH_CLIENT BOSH_DEPLOYMENT BOSH_EXODUS_PATH
	BOSH_NON_INTERACTIVE BOSH_REL_TO_ENV BOSH_LOG_LEVEL

	CREDHUB_CLIENT

	VAULT_NAMESPACE VAULT_SKIP_VERIFY DEBUG NOCOLOR

	GENESIS_CALL GENESIS_CALL_BIN GENESIS_CALL_ENV GENESIS_CALL_FULL
	GENESIS_CALL_PREFIX GENESIS_CI_BASE GENESIS_CI_MOUNT
	GENESIS_CI_MOUNT_OVERRIDE GENESIS_CREDHUB_EXODUS_SOURCE
	GENESIS_CREDHUB_EXODUS_SOURCE_OVERRIDE GENESIS_CREDHUB_ROOT
	GENESIS_ENVIRONMENT GENESIS_ENV_IAAS GENESIS_ENV_KIT_OVERRIDE_FILES
	GENESIS_ENV_REF GENESIS_ENV_SCALE
	GENESIS_EXODUS_BASE GENESIS_EXODUS_MOUNT GENESIS_EXODUS_MOUNT_OVERRIDE
	GENESIS_KIT_HOOK GENESIS_KIT_ID GENESIS_KIT_NAME GENESIS_KIT_PATH
	GENESIS_KIT_VERSION GENESIS_MIN_VERSION GENESIS_MIN_VERSION_FOR_KIT
	GENESIS_PREFIX_TYPE GENESIS_REQUESTED_FEATURES GENESIS_ROOT
	GENESIS_ROOT_CA_PATH GENESIS_SECRETS_BASE GENESIS_SECRETS_MOUNT
	GENESIS_SECRETS_MOUNT_OVERRIDE GENESIS_SECRETS_PATH GENESIS_SECRETS_SLUG
	GENESIS_SECRETS_SLUG_OVERRIDE GENESIS_TYPE
	GENESIS_USE_CREATE_ENV GENESIS_VAULT_ENV_SLUG GENESIS_VAULT_PREFIX
	GENESIS_VERIFY_VAULT
);

# Environment variables that name an endpoint.  A URL can carry a username
# and password, so run() shows these only as their scheme, host, and port.
our %TRACE_ENDPOINT_ENV = map {$_ => 1} qw(
	BOSH_ENVIRONMENT BOSH_EXODUS_VAULT CREDHUB_SERVER
	GENESIS_TARGET_VAULT SAFE_TARGET VAULT_ADDR
);

# traced_endpoint - an endpoint as a trace may show it
#
# A URL is reduced to its scheme, host, and port, dropping any userinfo,
# path, query, and fragment.  A bare name or host[:port], such as a bosh
# alias or a safe target name, is shown as it is.  Anything else is a
# byte count.
sub traced_endpoint {
	my ($value) = @_;
	return '<undef>' unless defined($value);
	if ($value =~ m{\A([a-zA-Z][a-zA-Z0-9+.-]*)://(?:[^/?\#]*\@)?(\[[0-9a-fA-F:.]+\]|[A-Za-z0-9._~-]+)(:\d+)?(?:[/?\#]|\z)}) {
		return sprintf("%s://%s%s", $1, $2, $3 // '');
	}
	return $value if $value =~ /\A[A-Za-z0-9._~-]+(?::\d+)?\z/;
	return sprintf("<redacted:%d bytes>", length($value));
}

# What failure_kind() may report about a failed command.  A command's
# own diagnostics can quote whatever it was handed, credentials included,
# so a failure is described only by which of these it matched.
our @FAILURE_DIAGNOSTICS = (
	[qr/Required property '[^'\n]*' was not specified/                         => 'a required property is missing'],
	[qr/Property '[^'\n]*' value .* did not match the required type/           => 'a property has the wrong type'],
	[qr/permission denied|forbidden|\b403\b/i                                 => 'permission denied'],
	[qr/\b401\b|unauthori[sz]ed|not authenticated|missing client token|token (?:is )?(?:expired|invalid)|invalid token|bad token/i => 'authentication failed'],
	[qr/\b404\b|not found|no such|does not exist|\bno secret exists\b/i                            => 'not found'],
	[qr/connection refused|no route to host|timed? ?out|could not resolve|no such host|network is unreachable/i => 'connection failed'],
	[qr/x509|certificate|tls/i                                               => 'TLS certificate problem'],
	[qr/\bsealed\b/i                                                          => 'vault is sealed'],
	[qr/missing data fields/i                                                 => 'no data was given'],
	[qr/yaml|json|parse|syntax|unmarshal|malformed|unexpected/i              => 'could not parse its input'],
	[qr/\$\(\(|operator|spruce|unresolved|unable to resolve|could not find|cannot find|could not be found/i          => 'could not resolve a reference'],
);

# The fields of BOSH's manifests and configs that failure_kind() may
# name when the director says one is missing or has the wrong type.  The
# director names the field it looked for, so a name from this list is its
# own word, not the operator's.
our %BOSH_CONFIG_FIELDS = map {($_ => 1)} qw(
	name type version url sha1 os alias releases stemcells stemcell
	instance_groups instances jobs release properties consumes provides
	networks network static_ips default azs az vm_types vm_type
	vm_extensions vm_resources disk_types disk_type persistent_disk
	persistent_disk_type disk_size compilation workers
	reuse_compilation_vms orphan_workers cloud_properties subnets range
	gateway dns reserved static update canaries max_in_flight
	canary_watch_time update_watch_time serial addons include exclude
	variables options tags features cpis cpi migrated_from exec_path
	lifecycle env
);

# failure_kind - the kinds of failure a command's streams name, and no words {{{
#
# For a failure's message, which a log file keeps.  The command's own words
# go beside it: failure_detail on a bail, show_failure_detail elsewhere.
sub failure_kind {
	my $text = join("\n", grep {defined} @_);
	my %seen;
	my @found = grep {!$seen{$_}++} map {$text =~ $_->[0] ? $_->[1] : ()} @FAILURE_DIAGNOSTICS;
	# Metadata is kept only as the number it was validated to be, so no
	# text around it comes along.
	my @meta;
	push @meta, "task $1" if $text =~ /\btask[ ']+(\d{1,12})\b/i;
	push @meta, "HTTP status $1"
		if $text =~ /\bstatus code[: ]+'?([1-5]\d\d)(?!\d)/i
		|| $text =~ /\bHTTP\/\d(?:\.\d)?\s+([1-5]\d\d)(?!\d)/
		|| $text =~ /^Code: ([1-5]\d\d)\. Errors:/m;
	# The director's error code heads the JSON body the bosh CLI quotes.
	push @meta, "BOSH error code $1" if $text =~ /response '\{"code":\s*(\d{1,7})(?!\d)/;
	my %field;
	my @fields = grep {$BOSH_CONFIG_FIELDS{$_} && !$field{$_}++}
		$text =~ /(?:Required property|Property) '([a-z][a-z0-9_]{0,63})' (?:was not specified|value )/g;
	push @meta, sprintf("field%s %s", @fields == 1 ? '' : 's', join(', ', @fields)) if @fields;
	return join('; ', @found, @meta) if @found;
	return join('; ', @meta, 'no known kind of failure');
}

# }}}

# _run_failure_message - what run() bails with for a failed onfailure call {{{
#
# The caller's message, how the command ended, and the kinds of failure
# its streams matched.  Where the command's error output was declared
# `reveal` the streams are quoted in the message.  Where it was declared
# `conceal` the message gives their kind of failure, and the streams come
# back beside it as the detail the error is to carry.
sub _run_failure_message {
	my ($opts, $rc, $signal, $out, $err, $on_failure) = @_;
	my $ended = $signal ? "killed by signal $signal" : "exited $rc";
	my $said = join("\n\n",
		(defined($err) && length($err) ? "STDERR:\n$err" : ()),
		(defined($out) && length($out) ? "STDOUT:\n$out" : ()));
	return sprintf("#R{%s} (command %s)%s", $opts->{onfailure}, $ended, length($said) ? "\n\n$said" : '')
		if ($on_failure // 'conceal') eq 'reveal';
	my $kind = length($said) ? ': '.failure_kind($err, $out) : '';
	return (sprintf("#R{%s} (command %s%s)", $opts->{onfailure}, $ended, $kind), length($said) ? $said : undef);
}

# }}}
# _declared_exposure - what a run() call says its output may expose {{{
#
# `reveal` or `conceal`, for a command that succeeds and for one that fails.
# `output` says both at once, and `on_success` or `on_failure` beside it wins
# for its own outcome.  A call that says nothing is revealed and never
# refused, so a kit hook written before there was a declaration to make
# still runs; t/sanity-tests/run-exposure-declared.t keeps such a call out
# of lib/.  The keys are taken out of the options.
sub _declared_exposure {
	my ($opts) = @_;
	for my $key (grep {exists $opts->{$_}} qw/output on_success on_failure/) {
		bug("run() was given %s => '%s', and it takes 'reveal' or 'conceal'", $key, $opts->{$key} // 'undef')
			unless defined($opts->{$key}) && $opts->{$key} =~ /\A(?:reveal|conceal)\z/;
	}
	my $both = delete($opts->{output});
	my $on_success = delete($opts->{on_success}) // $both // 'reveal';
	my $on_failure = delete($opts->{on_failure}) // $both // 'reveal';
	return ('conceal', 'conceal') if $opts->{redact};
	return ($on_success, $on_failure);
}

# }}}
# spruce_error_paths - where a failed spruce merge's unresolved nodes are {{{
#
# Spruce names each node it could not resolve by its path, as in
# " - $.properties.password: ...", and a path counts only if it heads one
# of spruce's error lines and it can be walked, component by component,
# through one of $files as parsed: a key of a mapping, a list index, or the
# literal name of a list item.  Text that only looks like a key, such as a
# line inside a block scalar, is not part of the structure, and a name that
# is a spruce operator is not literal.  Anything else is dropped whole.
#
# Even a walked path is made of labels the merged files chose, and a
# generated or vendored file can hold a credential as a key or an item's
# name.  So a path is shown by the labels BOSH's manifest schema owns, by
# list indexes, and by <key> for any other key, and a named list item is
# shown by its index in that file.  Below a free-form key such as
# properties, no key is shown.  Each path is followed by the file that
# holds it and the line its deepest located component is on, so the
# operator can open it there.  Returns up to ten paths.
our %_PARSED_SOURCES;
our %_FREE_FORM_KEYS = map {($_ => 1)} qw(
	properties env options tags cloud_properties consumes provides
	meta params exodus
);
our %_MANIFEST_OWNED_KEYS = (%BOSH_CONFIG_FIELDS, map {($_ => 1)} qw(meta params exodus kit genesis));
sub spruce_error_paths {
	my ($text, @files) = @_;
	my @docs;
	for my $file (grep {defined && -f} @files) {
		my @st = stat($file);
		my $id = join(':', $file, @st[1,7,9]);
		unless (exists($_PARSED_SOURCES{$id})) {
			my ($data, $rc) = eval {load_yaml_file($file)};
			$_PARSED_SOURCES{$id} = (!$@ && !$rc && ref($data)) ? $data : undef;
		}
		push @docs, [$file, $_PARSED_SOURCES{$id}] if defined($_PARSED_SOURCES{$id});
	}
	# The path as shown and the keys and indexes it was walked by, or
	# nothing when it does not walk through $node.
	my $walks = sub {
		my ($node, @parts) = @_;
		my ($free, @shown, @walked) = (0);
		for my $part (@parts) {
			if (ref($node) eq 'HASH') {
				return unless exists($node->{$part});
				my $owned = !$free && $_MANIFEST_OWNED_KEYS{$part};
				push @shown, $owned ? $part : '<key>';
				push @walked, $part;
				$free ||= !$owned || $_FREE_FORM_KEYS{$part};
				$node = $node->{$part};
			} elsif (ref($node) eq 'ARRAY') {
				if ($part =~ /\A\d+\z/ && $part < @$node) {
					# Shown as the index it was walked by, since a name of
					# digits, such as 0002, is a label the file chose.
					push @shown, $part + 0;
					push @walked, $part + 0;
					$node = $node->[$part];
					next;
				}
				my ($named) = grep {
					my $item = $node->[$_];
					ref($item) eq 'HASH' && defined($item->{name}) && !ref($item->{name})
						&& $item->{name} !~ /\A\s*\(\(/ && $item->{name} eq $part
				} 0..$#$node;
				return unless defined($named);
				push @shown, $named;
				push @walked, $named;
				$node = $node->[$named];
			} else {
				return;
			}
		}
		return [join('.', '$', @shown), @walked];
	};
	my (@paths, %seen);
	for my $line (split /\n/, $text // '') {
		next unless $line =~ /^\s*-\s+\$\.([^\s:]+):(?:\s|$)/;
		my $path = $1;
		next if $seen{$path}++;
		my @parts = split(/\./, $path, -1);
		next if grep {$_ eq ''} @parts;
		# Spruce merges later files over earlier ones, so the last file
		# that holds the path is the one to open.
		my ($found) = grep {defined($_->[2])} map {[@$_[0,1], $walks->($_->[1], @parts)]} reverse @docs;
		next unless $found;
		my ($shown, @walked) = @{$found->[2]};
		my $where = sprintf("%s (in %s, line %d)",
			$shown, $found->[0], _yaml_line_of($found->[0], @walked));
		next if $seen{" $where"}++;
		push @paths, $where;
		last if @paths >= 10;
	}
	return @paths;
}

# }}}
# _yaml_line_of - the line a walked path's deepest located component is on {{{
#
# @parts are the keys and list indexes the path was walked by.  The file's
# block structure is walked the same way, by indentation: a key is looked
# for only among the keys of the block the path has reached, and an index
# counts out that block's list items, so a key that an earlier item also
# holds is never taken for the one the path names.  Flow collections are
# not walked into, so the line found is that of the deepest component
# located, or 1 when none is.
sub _yaml_line_of {
	my ($file, @parts) = @_;
	my @lines = eval {split(/\n/, slurp($file))};
	my @shape = map {scalar(_yaml_line_shape($_))} @lines;
	my ($lo, $hi, $line) = (0, scalar(@lines), 1);
	for my $part (@parts) {
		# A list item whose dash stands alone has its keys on the lines
		# after it, so a key is looked for from the first line with one.
		my $index = $part =~ /\A\d+\z/;
		my ($first) = grep {$shape[$_] && ($index || defined($shape[$_]{key}))} $lo .. $hi - 1;
		last unless defined($first);
		my ($at, $col);
		if ($index) {
			# The block's list items are the lines whose dash is where its
			# first item's dash is.
			$col = $shape[$first]{dash};
			last unless defined($col);
			my @items = grep {$shape[$_] && ($shape[$_]{dash} // -1) == $col} $lo .. $hi - 1;
			last unless $part < @items;
			$at = $items[$part];
		} else {
			# The block's keys are the lines whose key is where its first
			# line's is.
			$col = $shape[$first]{col};
			($at) = grep {
				$shape[$_] && $shape[$_]{col} == $col && ($shape[$_]{key} // '') eq $part
			} $lo .. $hi - 1;
			last unless defined($at);
		}
		# What the component holds runs to the next line that is not
		# indented past it: one at its column, unless it continues a list
		# under a key at that column, or one to the left of it.
		my ($end) = grep {
			$shape[$_] && ($shape[$_]{indent} < $col
				|| ($shape[$_]{indent} == $col && ($index || !defined($shape[$_]{dash}))))
		} $at + 1 .. $hi - 1;
		($lo, $hi, $line) = ($index ? $at : $at + 1, $end // $hi, $at + 1);
	}
	return $line;
}

# _yaml_line_shape - where a YAML line's dash and key sit, for _yaml_line_of
#
# Returns nothing for a blank line, a comment, or a document marker, and
# otherwise its indent, the column its content starts at once any list
# dashes are passed, the column of its first dash, if it has one, and its
# key, unquoted, if it starts with one.
sub _yaml_line_shape {
	my ($text) = @_;
	return if $text =~ /^\s*(?:#.*)?$/ || $text =~ /^(?:---|\.\.\.)(?:\s|$)/;
	my ($indent, $dashes, $rest) = $text =~ /^( *)((?:-(?: +|$))*)(.*)$/;
	my %shape = (indent => length($indent), col => length($indent) + length($dashes));
	$shape{dash} = length($indent) if length($dashes);
	if ($rest =~ /^("(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|[^\s"'#\[\{][^#]*?)\s*:(?:\s|$)/) {
		my $key = $1;
		$key = $key =~ /^"/ ? substr($key, 1, -1) =~ s/\\(.)/$1/gr
		     : $key =~ /^'/ ? substr($key, 1, -1) =~ s/''/'/gr
		     : $key;
		$shape{key} = $key;
	}
	return \%shape;
}

# }}}
# Response headers whose values curl() may write to a trace.  Any other
# header, such as Set-Cookie or a Location carrying a signed URL, is shown
# by name only.
our %TRACE_VISIBLE_HEADERS = map {$_ => 1} qw(
	content-length content-type date etag last-modified server
	x-github-request-id x-ratelimit-limit x-ratelimit-remaining
	x-ratelimit-reset x-ratelimit-used
);

# _traced_header - a response header line as curl() traces it
sub _traced_header {
	my ($line) = @_;
	my ($name, $value) = ($line // '') =~ /\A([^:\s]+):\s?(.*?)\s*\z/s;
	return $line unless defined($name);  # status line or blank line
	return $line if $TRACE_VISIBLE_HEADERS{lc($name)};
	return sprintf("%s: <redacted:%d bytes>", $name, length($value));
}

# _is_redacted_arg - true for a {redact => $value [, prefix|display => $p]} argument
sub _is_redacted_arg {
	my ($arg) = @_;
	return 0 unless ref($arg) eq 'HASH' && exists($arg->{redact});
	return (grep {$_ ne 'redact' && $_ ne 'prefix' && $_ ne 'display'} keys %$arg) ? 0 : 1;
}

# redacted_arg - wrap a command argument so run() traces it redacted
#
# A `key=value` or `key: value` argument keeps its key in view; anything
# else is redacted whole.
sub redacted_arg {
	my ($value) = @_;
	return $value if _is_redacted_arg($value);
	my ($prefix) = ($value // '') =~ /\A([^=:\s]+(?:=|: ))/;
	return defined($prefix) ? {redact => $value, prefix => $prefix} : {redact => $value};
}

# traced_arg - how run() shows one argument in the trace
sub traced_arg {
	my ($arg) = @_;
	return $arg unless _is_redacted_arg($arg);
	# Shown whole where secrets are being traced on purpose.
	return $arg->{redact} // '' if secrets_traced();
	return $arg->{display} if defined($arg->{display});
	my $value = $arg->{redact} // '';
	my $prefix = $arg->{prefix} // '';
	$prefix = '' unless substr($value, 0, length($prefix)) eq $prefix;
	return sprintf("%s<redacted:%d bytes>", $prefix, length($value) - length($prefix));
}

# passthrough_args - wrap the operands of a command line handed to a CLI
#
# An operator can pass a credential to bosh, credhub, or Genesis as any
# operand, and a credential can be spelled like anything, a command name
# and a flag included.  So whether a word is shown is decided by where it
# stands, never by how it is spelled.  $spec names the CLI's commands, the
# options it knows that take no value (flags), and those that take one:
#
#   {commands => [...], flags => [...], options => [...]}
#
# A name in both lists is taken to take a value, which hides more.  A known
# command is shown in the command position, the first operand, and a known
# flag or option is shown where an option can stand.  Every
# option value is wrapped whole, and so is every other operand, so run()
# hands the child the same arguments and the trace shows each one's
# length.  A --option=value or -oVALUE that the spec knows keeps its option
# as the prefix.  A word in an option's place that the spec does not know
# may be an option that takes the next word as its value, so it is wrapped,
# and so is every word after it; so is every word after a bare --.  A list
# in place of $spec is read as the old form, its words starting with a
# hyphen as flags and the others as commands.
sub passthrough_args {
	my $spec = ref($_[0]) eq 'HASH' ? shift
		: ref($_[0]) eq 'ARRAY' ? do {
			my $words = shift;
			{commands => [grep {!/\A-/} @$words], flags => [grep {/\A-/} @$words]};
		}
		: {};
	my %commands = map {($_ => 1)} @{$spec->{commands} || []};
	my %options  = map {($_ => 1)} @{$spec->{options} || []};
	my %flags    = map {($_ => 1)} grep {!$options{$_}} @{$spec->{flags} || []};

	my ($command, $value_next, $opaque) = (undef, 0, 0);
	my @args;
	for my $arg (@_) {
		if (!defined($arg) || _is_redacted_arg($arg)) {
			push @args, $arg;
			$value_next = 0;
			next;
		}
		if ($opaque || $value_next) {
			push @args, {redact => $arg};
			$value_next = 0;
			next;
		}
		if ($arg eq '--') {
			push @args, $arg;
			$opaque = 1;
			next;
		}
		if ($arg =~ /\A(--[A-Za-z][\w-]*)(=?)/) {
			my ($name, $eq) = ($1, $2);
			if ($eq) {
				# The value is attached, so the next word is not in doubt.
				push @args, ($options{$name} || $flags{$name})
					? {redact => $arg, prefix => "$name="} : {redact => $arg};
			} elsif ($arg ne $name) {
				push @args, {redact => $arg};
				$opaque = 1;
			} elsif ($flags{$name}) {
				push @args, $arg;
			} elsif ($options{$name}) {
				push @args, $arg;
				$value_next = 1;
			} else {
				push @args, {redact => $arg};
				$opaque = 1;
			}
			next;
		}
		if ($arg =~ /\A-[A-Za-z]/) {
			# A short option, or a bundle of them, whose last can take the
			# rest of the word as its value.
			my ($i, $shown) = (1, '-');
			while ($i < length($arg)) {
				my $short = '-'.substr($arg, $i, 1);
				if ($flags{$short} && substr($arg, $i, 1) =~ /[A-Za-z]/) {
					$shown .= substr($arg, $i++, 1);
				} elsif ($options{$short}) {
					$shown .= substr($arg, $i++, 1);
					last;
				} else {
					$shown = undef;
					last;
				}
			}
			if (!defined($shown)) {
				push @args, {redact => $arg};
				$opaque = 1;
			} elsif ($i < length($arg)) {
				push @args, {redact => $arg, prefix => $shown};
			} else {
				push @args, $arg;
				$value_next = 1 if $options{'-'.substr($arg, -1)};
			}
			next;
		}
		if (!defined($command)) {
			$command = $commands{$arg} ? $arg : '';
			if ($command ne '') {
				push @args, $arg;
				next;
			}
		}
		push @args, {redact => $arg};
	}
	return @args;
}

# traced_cli_args - how a trace or log shows command-line arguments
sub traced_cli_args {
	my $spec = ref($_[0]) eq 'HASH' || ref($_[0]) eq 'ARRAY' ? shift : {};
	return map {traced_arg($_)} passthrough_args($spec, @_);
}

# getopt_spec_words - the flags and value options a Getopt::Long spec takes
#
# For passthrough_args.  'name|n=s' takes a value as --name or -n, as does
# 'name:s', whose value is optional; 'name', 'name+', and 'name!' take none,
# and 'name!' also takes --no-name and --noname.
sub getopt_spec_words {
	my (@flags, @options);
	for my $spec (@_) {
		next unless defined($spec) && $spec =~ /\A([\w|?-]+)([=:!+].*)?\z/;
		my ($names, $type) = ($1, $2 // '');
		my @names = map {length($_) == 1 ? "-$_" : "--$_"} grep {length} split(/\|/, $names);
		if ($type =~ /\A[=:]/) {
			push @options, @names;
		} else {
			push @flags, @names;
			push @flags, map {("--no-$_", "--no$_")} grep {length($_) > 1} split(/\|/, $names)
				if $type eq '!';
		}
	}
	return {flags => \@flags, options => \@options};
}

# _traced_env_value - what run()'s trace shows for one environment value
sub _traced_env_value {
	my ($key, $value, $redact_all) = @_;
	# Shown whole where secrets are being traced on purpose.
	return csprintf("#C{%s}", $value // '') if secrets_traced();
	return csprintf("#Ci{<redacted>}") if $redact_all;
	return csprintf("#C{%s}", $value) if $TRACE_VISIBLE_ENV{$key};
	return csprintf("#C{%s}", traced_endpoint($value)) if $TRACE_ENDPOINT_ENV{$key};
	return csprintf("#Ci{<redacted:%d bytes>}", length($value // ''));
}

# What run has started, by tool and subcommand: how many, and how long they
# took.  profile_summary reports it where GENESIS_PROFILE asks.
our %RUN_PROFILE;

sub run {
	my (@args) = @_;
	my %opts = %{((ref($args[0]) eq 'HASH') ? shift @args: {})};
	$opts{stderr} = '&1' unless exists $opts{stderr};

	# What the output may expose is declared by whoever built the command,
	# for a command that succeeds and for one that fails; run() carries
	# that out and decides nothing.  `redact` keeps everything about a
	# command out of the trace, so it conceals both.
	my ($on_success, $on_failure) = _declared_exposure(\%opts);
	$opts{redact_env} //= 1 if $opts{redact};

	# stderr is a shell redirect target, so `stderr => 1` renders `2>1` and
	# writes a file called "1" into the working directory -- silently, since
	# the command still succeeds.  Nobody names a file after a file
	# descriptor, so take the integer as the descriptor it plainly means.
	# 0 is exempt: it already means "capture separately", and callers
	# throughout the tree depend on that.
	if (defined($opts{stderr}) && $opts{stderr} =~ /^[1-9][0-9]*$/) {
		debug(
			"run() was given #C{stderr => %s}; reading it as file descriptor ".
			"#C{&%s}, since a bare integer is a descriptor and not a filename",
			$opts{stderr}, $opts{stderr}
		);
		$opts{stderr} = '&'.$opts{stderr};
	}

	# stderr => 0 keeps stderr apart from the output.  Both are read from
	# pipes into memory, so what a failed command printed, credentials
	# included, is never written to a file.
	my $capture_err = (defined($opts{stderr}) && $opts{stderr} eq '0' && !$opts{interactive}) ? 1 : 0;

	my $prog = shift @args;
	my $profile_key = _profile_key($prog, @args);
	if ($prog !~ /\$\{?[\@0-9]/ && scalar(@args) > 0) {
		$prog .= ' "${@}"'; # old style of passing in args as array, need to wrap for shell call
	}
	# Under `redact`, a command line given as a string can hold the very
	# values the caller wants kept out, so only its first word is shown.
	my $traced_prog = $opts{redact}
		? sprintf("%s <redacted:%d bytes>", ($prog =~ /\A\s*(\S+)/)[0] // '', length($prog))
		: $prog;

	local %ENV = %ENV; # To get local scope for duration of this call

	# Snapshot GENESIS_ACTIVE_LOG_<N> entries so child-process log
	# inheritance survives even if a caller passes
	# env => { GENESIS_ACTIVE_LOG_N => undef } and unintentionally
	# clears the inheritance.  Cheap: only iterates a small set.
	my %_active_log_inherit =
		map { $_ => $ENV{$_} }
		grep { /^GENESIS_ACTIVE_LOG_\d+$/ }
		keys %ENV;

	my $tracemsg = "";
	if (scalar(keys %{$opts{env} || {}})) {
		$tracemsg = "#M{Setting environment values:}";
		for (sort keys %{$opts{env} || {}}) {
			if (defined($opts{env}{$_})) {
				$ENV{$_} = $opts{env}{$_};
				$tracemsg .= csprintf("\n#B{%s}='%s'", $_, _traced_env_value($_, $ENV{$_}, $opts{redact_env}));
			} else {
				my $was = delete $ENV{$_};
				$tracemsg .= csprintf("\n#B{%s} unset - was '%s' ", $_, _traced_env_value($_, $was, $opts{redact_env}))
					if defined($was);
			}
		}
		$tracemsg .= "\n\n";
	}

	# Restore any GENESIS_ACTIVE_LOG_<N> that opts{env} cleared.  See
	# the snapshot above for rationale.
	$ENV{$_} //= $_active_log_inherit{$_} for keys %_active_log_inherit;

	my $shell = $opts{shell} || '/bin/bash';
	if (!$opts{interactive} && $opts{stderr}) {
		# Wrap in `{ ;}` so 2> applies before any inner `<` runs.
		# Without this, an input-redirect failure leaks to the real
		# STDERR instead of the redirect target.  (stderr => 0 needs no
		# wrap: the shell's own stderr is already the capture pipe.)
		# Newline (not `;`) separates the last statement from `}`
		# so a trailing `&` (backgrounded command) parses cleanly.
		# `{ CMD & ; }` is a bash syntax error; `{ CMD &\n}` is not.
		$prog = "{ $prog\n} 2>$opts{stderr}";
		$traced_prog = "{ $traced_prog\n} 2>$opts{stderr}";
	} elsif ($capture_err) {
		# The same group, with no redirect, so the shell stays the parent of
		# what it runs, as it did when stderr went to a file: a command that
		# is killed is then reported as the shell reports it.
		$prog = "{ $prog\n}";
		$traced_prog = "{ $traced_prog\n}";
	}
	pushd($opts{dir}) if ($opts{dir});

	unshift @args, basename($shell) if @args;

	my @trace_args;
	my @cmd_args;
	for (my $i = 0; $i < scalar(@args); $i++) {
		my $cmd_arg = $args[$i];
		my $trace_arg = undef;
		if (_is_redacted_arg($cmd_arg)) {
			$trace_arg = traced_arg($cmd_arg);
			$cmd_arg = $cmd_arg->{redact} // '';
		} elsif ($opts{redact} && $i > 0 && !secrets_traced()) {
			$trace_arg = sprintf("<redacted:%d bytes>", length($cmd_arg // ''));
		}
		# FIXME: How to handle undefined values
		# Opt-in only: arguments are handed to the shell positionally, so they
		# are data, and expanding them unasked corrupts any value holding a $.
		$cmd_arg =~ s/(?<!\\)\$(?:{([^\}]+)}|([A-Za-z0-9_]*))/my $v = $ENV{$1||$2}; defined($v) ? $v : ""/eg
			if $opts{eval_var_args};

		# Normal flow, assume arg is string-equivalent as before
		push(@trace_args, $trace_arg//$cmd_arg);
		push(@cmd_args,   $cmd_arg)
	}

	$tracemsg .= csprintf("#M{From directory:} #C{%s}\n", Cwd::getcwd);
	$tracemsg .= csprintf("#M{Executing:} `#C{%s}`%s", $traced_prog, ($opts{interactive} ? " #Y{(interactively)}" : ''));
	if (@trace_args) {
		$tracemsg .= csprintf("\n#M{ - with arguments:}");
		$tracemsg .= csprintf("\n#M{%4s:} '#C{%s}'", $_, $trace_args[$_]) for (1..$#trace_args);
	}
	trace("%s",$tracemsg);

	my @cmd = ($shell, "-c", $prog, @cmd_args);
	my $start_time = gettimeofday();
	my ($out, $err);

	# Handle STDIN redirection if requested
	set_stdin($opts{stdin}) if ($opts{stdin});

	eval {
		if ($opts{stream} || $capture_err) {
			($out, $err) = _run_piped(\%opts, $capture_err, @cmd);
			# A streamed output is returned as printed, as with exact, and
			# so is one whose caller turned trimming off.
			$out =~ s/\s+$// unless $opts{exact} || $opts{stream} || !($opts{trim} // 1);
		} elsif ($opts{interactive}) {
			system @cmd;
		} else {
			open my $pipe, "-|", @cmd
				or bail("Could not open pipe to run #C{%s}", join(' ',@cmd));
			$out = do { local $/; <$pipe> };
			# exact keeps the output as printed: trimming drops the newline
			# that ends a YAML literal block when that block ends the output.
			$out =~ s/\s+$// if ($opts{trim} // 1) && !$opts{exact};
			close $pipe;
		}
	};
	my $eval_err = $@;

	# Take the exit status before anything else runs.  The trace calls below
	# run code of their own, and under GENESIS_TRACE that resets $?, which
	# made every failed command look like it had exited 0.
	my $exit_status = $?;

	# Always reset STDIN if it was redirected
	reset_stdin() if ($opts{stdin});

	# Re-throw any errors after STDIN cleanup
	die $eval_err if $eval_err;

my $duration = gettimeofday() - $start_time;
qtrace("command duration: %s", pretty_duration($duration, undef,undef,'','',undef,1));
	$RUN_PROFILE{$profile_key}{count}++;
	$RUN_PROFILE{$profile_key}{time} += $duration;

	my $rc = $exit_status >> 8;
	my $signal = $exit_status & 127;
	if ($signal) {
		# A process killed by a signal has no exit code, so >> 8 reads it as
		# 0 and whatever it printed before it died as a finished run.  It is
		# reported as a shell would, 128 plus the signal, whatever was
		# captured.
		$rc = 128 + $signal;
		$err = join("\n", grep {defined && length} ($err // '') =~ s/\s+$//r, "killed by signal $signal")
			if defined($err) || $opts{exact};
	}
	# Both streams go where the declaration says for how the command ended:
	# to the trace, or past it to CONCEALED, which no log records unless
	# secrets are being traced on purpose.  The trace then keeps their size.
	my $exposure = $rc ? $on_failure : $on_success;
	for my $stream ([run_output => $out, 'output'], [run_stderr => $err, 'stderr']) {
		my ($name, $text, $what) = @$stream;
		next unless defined($text);
		if ($what eq 'output' && $text =~ m/[\x00-\x08\x0b-\x0c\x0e\x1f\x7f-\xff]/) {
			qtrace "[%sb of binary data omitted from debug]", length($text);
		} elsif ($exposure eq 'reveal') {
			dump_var -1, $name => $text;
		} else {
			qtrace "[%sb of concealed %s]", length($text), $what;
			logger->dump_var({offset => 1, level => 'CONCEALED'}, -1, $name => $text);
		}
	}
	if ($rc) {
		if ($opts{onfailure}) {
			my ($msg, $detail) = _run_failure_message(\%opts, $rc, $signal, $out, $err, $on_failure);
			bail({raw => 1, detail => $detail}, "%s", $msg);
		}
		trace("command %s (rc %d)",
			$signal ? "killed by signal $signal" : sprintf("exited with status %x", $exit_status), $rc);
	} else {
		trace("command exited #G{0}");
	}
	popd() if ($opts{dir});

	return unless defined(wantarray);
	return ($rc == 0) if $opts{passfail};
	return (wantarray ? ($out, $rc, $err) : $rc) if $opts{stream};
	return (wantarray ? (undef, $rc) : $rc) if $opts{interactive};
	return $out if $opts{onfailure};
	return ($out,  $rc, $err) if wantarray;
	return ($rc > 0 && defined($err) ? $err : $out);
}

# The tools whose first word after the name says what they were asked to do.
my %PROFILED_SUBCOMMANDS = map {$_ => 1} qw/git safe bosh spruce fly credhub vault openssl/;

# _profile_key - the name a command is counted under: its tool, and its subcommand {{{
#
# Nothing else of a command line is kept, since an argument can be a path,
# a value or a credential.  The subcommand is taken only where it is the
# first word after the tool and is a plain lower-case word, as a subcommand
# is.
sub _profile_key {
	my ($prog, @args) = @_;
	my ($tool, $rest) = ($prog // '') =~ /\A[\s({]*(\S+)\s*(.*)\z/s;
	return 'shell' unless defined $tool && length $tool;
	$tool =~ s{.*/}{};
	return $tool unless $PROFILED_SUBCOMMANDS{$tool};

	for my $word (split(' ', $rest // ''), map {ref($_) ? '' : ($_ // '')} @args) {
		next if $word =~ /\A-[A-Za-z-]*\z/ && $word !~ /\A-C\z/;
		return $word =~ /\A[a-z][a-z0-9-]*\z/ ? "$tool $word" : $tool;
	}
	return $tool;
}

# }}}
# _profile_time - a number of seconds, as short as it reads {{{
sub _profile_time {
	my ($seconds) = @_;
	return sprintf("%dms", $seconds * 1000 + 0.5) if $seconds < 1;
	return sprintf("%.1fs", $seconds) if $seconds < 60;
	my $whole = int($seconds + 0.5);
	my ($h, $m, $s) = (int($whole / 3600), int(($whole % 3600) / 60), $whole % 60);
	return $h ? "${h}h ${m}m ${s}s" : "${m}m ${s}s";
}

# }}}
# _profile_count - a whole number with its thousands marked {{{
sub _profile_count {
	my ($n) = @_;
	my $text = sprintf("%d", $n // 0);
	1 while $text =~ s/^(\d+)(\d{3})/$1,$2/;
	return $text;
}

# }}}
# _profile_memory - what the process holds in memory, in megabytes, and what that number is {{{
#
# Linux keeps the most a process has held, which is the number wanted.
# Elsewhere it is what the process holds now, which at the end of a command
# is near enough, since the log entries that fill it are never let go.
sub _profile_memory {
	if (open my $fh, '<', "/proc/$$/status") {
		while (my $line = <$fh>) {
			return ('peak memory', int($1 / 1024)) if $line =~ /^VmHWM:\s+(\d+)\s+kB/;
		}
	}
	my $rss = qx(ps -o rss= -p $$ 2>/dev/null) // '';
	return ('memory', $rss =~ /(\d+)/ ? int($1 / 1024) : 0);
}

# }}}
# profile_summary - where a command's time went, in a block that fits a screen {{{
sub profile_summary {
	my (%opts) = @_;
	my $wall = $opts{wall} // (gettimeofday() - $^T);

	my ($count, $time) = (0, 0);
	for my $entry (values %RUN_PROFILE) {
		$count += $entry->{count} // 0;
		$time  += $entry->{time}  // 0;
	}
	my ($memory_label, $memory) = _profile_memory();
	my $entries = scalar(@{logger->{buffer} // []});

	my @lines = ('', 'Genesis profile');
	my $row = sub { push @lines, sprintf("  %-13s %s", @_) };
	$row->('command', 'genesis '.($opts{command} // $ENV{GENESIS_COMMAND} // ''));
	$row->('wall time', _profile_time($wall));
	$row->('commands run', sprintf("%s in %s (%d%% of wall time)",
		_profile_count($count), _profile_time($time), $wall > 0 ? 100 * $time / $wall : 0));
	$row->($memory_label, _profile_count($memory).' MB');
	$row->('log entries', _profile_count($entries).' held in memory');

	my @keys = sort {
		$RUN_PROFILE{$b}{time} <=> $RUN_PROFILE{$a}{time} || $a cmp $b
	} keys %RUN_PROFILE;
	if (@keys) {
		push @lines, '', sprintf("  %9s  %10s  %6s  %s", 'count', 'total', 'mean', 'command');
		my $line = sub {
			my ($n, $t, $name) = @_;
			push @lines, sprintf("  %9s  %10s  %6s  %s",
				_profile_count($n), _profile_time($t), _profile_time($n ? $t / $n : 0), $name);
		};
		my @top = splice(@keys, 0, 10);
		$line->($RUN_PROFILE{$_}{count}, $RUN_PROFILE{$_}{time}, $_) for @top;
		if (@keys) {
			my ($n, $t) = (0, 0);
			($n, $t) = ($n + $RUN_PROFILE{$_}{count}, $t + $RUN_PROFILE{$_}{time}) for @keys;
			$line->($n, $t, sprintf("(%d others)", scalar(@keys)));
		}
	}
	return join("\n", @lines, '', '');
}

# }}}
# print_profile_summary - print profile_summary where GENESIS_PROFILE asks for it {{{
sub print_profile_summary {
	my ($fh) = @_;
	return unless envset('GENESIS_PROFILE');
	print {$fh // \*STDERR} profile_summary();
	return;
}

# }}}
# Quote a list of arguments so a POSIX shell parses each back as a single
# literal word.  Use wherever a pre-tokenized argument list must be flattened
# into a shell command string (e.g. `script -c`): without this, argument
# values containing shell metacharacters (|, ;, $, quotes, backticks) get
# split into separate words -- or executed as commands (shell injection).
sub shell_quote {
	return join(' ', map {(my $s = $_) =~ s/'/'\\''/g; "'$s'"} @_);
}

# shell_command - shell_quote an argument list that may hold wrapped arguments
#
# A command flattened into one shell string, as `script -c` needs, must
# carry each wrapped argument's value, and its trace must not.  With no
# wrapped arguments this is shell_quote; with any, it returns a wrapped
# argument whose value is the real command and whose display form quotes
# each wrapped argument's trace form instead.
sub shell_command {
	my @cmd = @_;
	my $real = shell_quote(map {_is_redacted_arg($_) ? ($_->{redact} // '') : $_} @cmd);
	return $real unless grep {_is_redacted_arg($_)} @cmd;
	return {redact => $real, display => shell_quote(map {traced_arg($_)} @cmd)};
}

# _run_piped - run a command, reading what it prints from pipes into memory {{{
#
# For run()'s stream option and for stderr => 0.  The output is kept in
# memory and returned whole, and with $opts->{stream}, each chunk also goes
# to that callback as it arrives, so a caller can show it live without any
# copy reaching a file.  With $capture_err, stderr is read from a second
# pipe at the same time, so neither stream can stall the other, and it is
# returned apart; without it, stderr is the caller's.  While a streamed
# command runs, INT, TERM, and HUP are passed on to it rather than ending
# Genesis, so that the command, such as bosh waiting on a director task,
# decides how to stop; the first one is handed to $opts->{on_signal}, so
# the caller knows the run was interrupted however the command reports it.
# $? holds the command's status on return.
sub _run_piped {
	my ($opts, $capture_err, @cmd) = @_;
	require IO::Select;
	require POSIX;
	pipe(my $out_r, my $out_w) or bail("Could not open pipe to run #C{%s}", $cmd[0]);
	my ($err_r, $err_w);
	if ($capture_err) {
		pipe($err_r, $err_w) or bail("Could not open pipe to run #C{%s}", $cmd[0]);
	}
	my $pid = fork();
	bail("Could not open pipe to run #C{%s}", $cmd[0]) unless defined($pid);
	unless ($pid) {
		# dup2 onto descriptors 1 and 2 themselves: a caller can have
		# STDOUT or STDERR open on something that is not a descriptor, such
		# as a scalar, and reopening the handle would leave the command's
		# own descriptors where they were.
		close($out_r);
		close($err_r) if $err_r;
		POSIX::dup2(fileno($out_w), 1) // POSIX::_exit(127);
		POSIX::dup2(fileno($err_w), 2) // POSIX::_exit(127) if $err_w;
		close($out_w) if fileno($out_w) > 2;
		close($err_w) if $err_w && fileno($err_w) > 2;
		{ no warnings 'exec'; exec {$cmd[0]} @cmd; }
		print STDERR "Could not run $cmd[0]: $!\n";
		POSIX::_exit(127);
	}
	close($out_w);
	close($err_w) if $err_w;

	my $signal;
	my $pass_on = sub {
		my ($name) = @_;
		return sub { $signal //= $name; kill($name, $pid) };
	};
	local $SIG{INT}  = $opts->{stream} ? $pass_on->('INT')  : $SIG{INT};
	local $SIG{TERM} = $opts->{stream} ? $pass_on->('TERM') : $SIG{TERM};
	local $SIG{HUP}  = $opts->{stream} ? $pass_on->('HUP')  : $SIG{HUP};

	my ($out, $err) = ('', $capture_err ? '' : undef);
	my $select = IO::Select->new($out_r, $err_r // ());
	while ($select->count) {
		my @ready = $select->can_read;
		unless (@ready) {
			next if $!{EINTR};
			last;
		}
		for my $fh (@ready) {
			my $read = sysread($fh, my $chunk, 65536);
			if (!defined($read)) {
				next if $!{EINTR};
				$select->remove($fh);
			} elsif (!$read) {
				$select->remove($fh);
			} elsif ($fh == $out_r) {
				$out .= $chunk;
				$opts->{stream}->($chunk) if $opts->{stream};
			} else {
				$err .= $chunk;
			}
		}
	}
	close($out_r);
	close($err_r) if $err_r;
	my $waited;
	do { $waited = waitpid($pid, 0) } while ($waited == -1 && $!{EINTR});
	my $status = $?;
	$opts->{on_signal}->($signal) if defined($signal) && $opts->{on_signal};
	$? = $status;
	return ($out, $err);
}

# }}}
# pty_command - run a command on a pseudo-terminal, with no typescript {{{
#
# script(1) gives the command a terminal, so that it prompts and colours
# its output as it would for an operator, and copies what it prints to its
# own stdout.  The typescript goes to /dev/null, so no copy of the
# transcript is ever written to disk; the caller reads it from the pipe,
# in memory.
sub pty_command {
	my @cmd = @_;
	return ('script', '-q', '/dev/null', @cmd) if $^O eq 'darwin';
	# util-linux: -e returns the command's own exit code, -f flushes as it
	# goes, and -c re-parses its argument with a shell, so the list is
	# flattened with shell_command, which keeps wrapped arguments wrapped.
	return ('script', '-qef', '-c', shell_command(@cmd), '/dev/null') if $^O eq 'linux';
	return @cmd;
}

# }}}
# Wrap the command in an OS-specific script call to fake being in a tty terminal.
sub fake_tty {
	my ($file, @cmd) = @_;
	my $OS = "$^O";
	if ($OS eq 'darwin') {
		unshift @cmd, 'script', '-qeF', $file
	} elsif ($OS eq 'linux') {
		# `script -c` re-parses its argument with a shell, so the argument
		# list must be flattened with shell_quote: naive joining lets values
		# containing shell metacharacters split into separate arguments or
		# execute as injected commands.
		@cmd = ('script', '-qef', $file, '-c', shell_command(@cmd));
	}
	return @cmd
}

sub lines {
	my ($out, $rc, $err) = @_;
	return $rc ? () : split $/, $out;
}

sub read_json_from {
	my ($out, $rc, $err) = @_;
	local $@;
	my $json;
	unless ($rc) {
		eval {$json = load_json($out)};
		$err = $@; # previous error was non-fatal, so override
	}
	return ($json,$rc,$err) if (wantarray);
	# Whose command it was is not known here, so its stderr is concealed.  A
	# parse error from load_json is fixed text.
	bail(failure_detail('conceal', $err), "The command exited %d (%s)", $rc, failure_kind($err)) if $rc && $err;
	bail($err) if $err && $err ne "";
	return $json;
}

# secrets_traced - whether the trace records redacted values, on purpose {{{
#
# GENESIS_TRACE_SECRETS, for debugging what a credential or a write carried;
# the first time it is consulted it says, in the logs, that secrets are going
# to the trace.
my $secrets_trace_warned;
sub secrets_traced {
	my $why = secrets_trace_asked();
	return 0 unless $why;
	# Dev mode traces Bash hooks to the log as well, unless
	# GENESIS_HOOK_XTRACE says where or says off, and this is its one word
	# on that.
	my $hooks = $why eq 'GENESIS_DEV_MODE' && ($ENV{GENESIS_HOOK_XTRACE} // '') !~ /\S/
		? ", and each Bash hook is traced to the trace log (GENESIS_HOOK_XTRACE=off stops that)" : '';
	warning("#Y{$why} is set: secrets are being written to the trace log and stack traces in the clear$hooks")
		unless $secrets_trace_warned++;
	return 1;
}

# }}}
sub curl {
	my ($url, $args);
	if (ref($_[0]) eq 'HASH') {
		($args, $url) = @_;
		$args->{method} ||= 'GET';
		$args->{headers} ||= {};
	} else {
		$args = {};
		$args->{method} = shift // 'GET';
		$url = shift;
		$args->{headers} = shift || {};
		$args->{data} = shift if @_;
		$args->{skip_verify} = shift if @_;
		$args->{creds} = shift if @_;
	}

	# TODO: Validate args to ensure invalid keys are not passed


	bug(
		"Internal error: \$args is not a hash reference, got %s", ref($args) || 'scalar'
	)	unless (ref($args) eq 'HASH');

	my ($method, $headers, $data, $skip_verify, $creds, $file) = $args->@{qw/method headers data skip_verify creds file/};

	bug("No url provided to Genesis::curl") unless $url;
	bug("No method provided to Genesis::curl") unless $method;
	# PATCH is on the list because GitHub updates one resource with it and
	# nothing else, so an update of an open pull request had no method to go
	# out under and was refused here before it ever reached the API.
	bail(
		"Invalid method '%s' provided to Genesis::curl.  Must be one of GET, ".
		"POST, PUT, PATCH, DELETE, HEAD",
		$method
	) unless !ref($method) && $method =~ m/^(GET|POST|PUT|PATCH|DELETE|HEAD)$/i;

	my $header_opt = "";
	my @flags = ("-X", $method);
	if ($method eq "HEAD") {
		$header_opt = 'I';
	}
	# A credential, an Authorization header and a body go to curl as redacted
	# arguments, so neither trace below records them.
	push (@flags, "-D", "/dev/stderr")      if  $method ne "HEAD";
	push @flags, qw/--post301 --post302/    if  $method eq "POST";
	# Header values, the request body, and the credentials can each carry a
	# token, so run() traces them redacted.
	push @flags, "-H", redacted_arg("$_: $headers->{$_}") for (keys %$headers);
	push @flags, "-d", redacted_arg($data)  if  $data;
	push @flags, "-k"                       if  $skip_verify;
	if ($creds) {
		if ($creds =~ "^Bearer ") {
			push @flags, "-H", redacted_arg("Authorization: $creds")
		} else {
			push @flags, "-u", {redact => $creds}
		}
	}
	# Verbose output echoes the request headers, the credential among them.
	push @flags, "-v"                       if  (envset('GENESIS_DEBUG') && !$creds);
	push @flags, "-o", $file                if  $file;

	my $status = "";
	my $status_line = "";

	trace 'Running cURL: `'.'curl -'.$header_opt.'sSL $url '.join(' ', map {traced_arg($_)} @flags).'`';
	# Stderr holds the response headers of every hop, and with -v the request
	# headers too, Authorization included, and the body can hold a token.  So
	# run() conceals both, and what is safe of the answer is traced below:
	# the headers by name, the size of the body, and the body of a refusal.
	my ($out, $rc, $err) = run(
		{output => 'conceal', stderr => 0},
		'curl', '-'.$header_opt.'sSL', $url, @flags
	);
	if ($rc) {
		# No answer came.  curl says why on a line of its own.
		my @said = grep {/^curl: /} split /\r?\n/, $err // '';
		trace("curl exited %d%s", $rc, @said ? ": ".join("\n", @said) : '');
		return (599, "Error executing curl command", $err);
	}

	my @data = lines($out, $rc);
	my @err_data = lines($err, $rc);
	my $in_header;
	my @header_data;
	my $line;

	my $header_src = $method eq 'HEAD' ? \@data : \@err_data;
	while ($line = shift @$header_src) {
		if ($line =~ m/^HTTP\/\d+(?:\.\d)?\s+((\d+)(\s+.*)?)$/) {
			$in_header = 1;
			$status = $2;
			$status_line = $1 =~ s/[\r\n]+$//r; # Strip off line endings
		}
		last unless $in_header;
		push @header_data, $line;
		$in_header = 0 if ($line =~ /^\s+$/);
	}
	unshift @$header_src, $line if defined($line);

	dump_var header => join($/, map {_traced_header($_)} @header_data);
	return  $status, $status_line, join($/, @header_data, @data, @err_data)
		if ($header_opt eq 'I');
	# A body that answers a request that worked can be large and can carry a
	# token, so the trace has its size.  The body of a refusal is where the
	# API says why, so the trace has that, scrubbed as every entry is.
	unless ($file) {
		my $body = join($/, @data);
		trace("curl response body: %d bytes", length($body));
		dump_var(-1, curl_refusal_body => $body)
			if ($status || 0) >= 400 && length($body);
	}
	return $status, $status_line, $file ? $file : join($/, @data), join($/, @header_data), join($/, @err_data);
}

# spruce_diff - diff two yaml files, and return the diff as a colored string,
# along with spruce's own exit code: 0 for no differences, 1 for differences,
# and 2 or more when spruce could not compare the files, in which case the
# output holds spruce's error.  Always use this instead of running
# `spruce diff` under fake_tty directly, because it strips script(1)'s
# header and trailer and reads the exit code the trailer records.
# changed_paths - the paths that differ between two data structures {{{
#
# Lists each path added, removed, or changed, as "+ path", "- path", or
# "~ path", and never a value, so it can describe a change to data that
# holds credentials.  The data is an evaluated or archived manifest, so
# any key or name in it can have come from vault or a parameter, and a
# path is labeled only by keys the BOSH manifest schema owns and by list
# positions.  A list the schema names items in, such as instance groups,
# jobs, networks, and releases, is matched by name, so a reordered list is
# not a change, and its items are labeled by position: their place in the
# new data, or in the old for one that was removed.  Below a key the
# schema does not own, such as properties, every change is counted under
# the last owned path, as "~ path (2 paths changed, 1 path added)".
# Booleans and numbers are compared by value, so a redeploy of the same
# manifest shows no change.
our %NAMED_LISTS = map {($_ => 1)} qw(
	releases stemcells instance_groups addons variables networks
	resource_pools disk_pools vm_types vm_extensions disk_types azs jobs
	instance_groups.*.jobs instance_groups.*.networks addons.*.jobs
	jobs.*.templates jobs.*.networks
);
my @UPDATE_KEYS = qw(
	canaries max_in_flight canary_watch_time update_watch_time serial
	vm_strategy initial_deploy_az_update_strategy
);
our %SCHEMA_KEYS = map {my ($at, @keys) = @$_; ($at => {map {($_ => 1)} @keys})} (
	['', qw(
		name director_uuid releases stemcells instance_groups update variables
		addons features tags properties networks resource_pools disk_pools jobs
		cloud_provider compilation azs vm_types vm_extensions disk_types
	)],
	['releases.*',                  qw(name version url sha1 stemcell exported_from)],
	['releases.*.stemcell',         qw(os version)],
	['stemcells.*',                 qw(alias os version name)],
	['update',                      @UPDATE_KEYS],
	['instance_groups.*',           qw(
		name azs instances jobs vm_type vm_resources vm_extensions stemcell
		networks persistent_disk persistent_disk_type persistent_disks update
		migrated_from lifecycle properties env
	)],
	['instance_groups.*.update',    @UPDATE_KEYS],
	['instance_groups.*.jobs.*',    qw(name release properties consumes provides custom_provider_definitions)],
	['instance_groups.*.networks.*', qw(name static_ips default)],
	['variables.*',                 qw(name type options consumes update_mode)],
	['addons.*',                    qw(name jobs include exclude properties)],
	['addons.*.jobs.*',             qw(name release properties)],
	['features',                    qw(
		use_dns_addresses use_short_dns_addresses use_link_dns_names
		randomize_az_placement converge_variables use_tmpfs_config
	)],
	['resource_pools.*',            qw(name network stemcell cloud_properties env)],
	['resource_pools.*.stemcell',   qw(url sha1)],
	['disk_pools.*',                qw(name disk_size cloud_properties)],
	['networks.*',                  qw(name type subnets dns cloud_properties)],
	['networks.*.subnets.*',        qw(range gateway dns reserved static az azs cloud_properties)],
	['jobs.*',                      qw(name instances templates resource_pool persistent_disk_pool networks properties)],
	['jobs.*.templates.*',          qw(name release properties)],
	['jobs.*.networks.*',           qw(name static_ips default)],
	['cloud_provider',              qw(template mbus properties ssh_tunnel cert)],
	['cloud_provider.template',     qw(name release)],
);
sub changed_paths {
	my ($old, $new, $path) = @_;
	my (@lines, %open, @order);
	for my $change (_changed_paths($old, $new, $path, '', 1)) {
		my ($sign, $at, $owned) = @$change;
		if ($owned) {
			push @lines, "$sign $at";
			next;
		}
		push @order, $at unless $open{$at};
		$open{$at}{$sign}++;
	}
	for my $at (@order) {
		my $n = $open{$at};
		push @lines, sprintf("~ %s (%s)", $at, join(', ', map {
			my ($sign, $verb) = @$_;
			$n->{$sign} ? sprintf("%d path%s %s", $n->{$sign}, $n->{$sign} == 1 ? '' : 's', $verb) : ()
		} (['~', 'changed'], ['+', 'added'], ['-', 'removed'])));
	}
	return @lines;
}

# _changed_paths - each change as [sign, shown path, whether its own path is shown]
sub _changed_paths {
	my ($old, $new, $path, $pattern, $owned) = @_;
	my $at = sub { defined($path) ? "$path.$_[0]" : $_[0] };
	my $like = sub { $pattern eq '' ? $_[0] : "$pattern.$_[0]" };
	my $named = sub {
		my ($list) = @_;
		return 0 unless @$list;
		my %seen;
		for (@$list) {
			return 0 unless ref($_) eq 'HASH' && defined($_->{name}) && !ref($_->{name}) && !$seen{$_->{name}}++;
		}
		return 1;
	};
	# Each key: [its value in old, its value in new, its label, its pattern]
	my (%old, %new, %label, $item);
	if (ref($old) eq 'HASH' && ref($new) eq 'HASH') {
		%old = %$old;
		%new = %$new;
		%label = map {($_ => $_)} keys %{{%old, %new}};
	} elsif (ref($old) eq 'ARRAY' && ref($new) eq 'ARRAY') {
		$item = 1;
		if ($NAMED_LISTS{$pattern} && $named->($old) && $named->($new)) {
			%old = map {($_->{name} => $_)} @$old;
			%new = map {($_->{name} => $_)} @$new;
			%label = map {($old->[$_]{name} => $_)} 0..$#$old;
			%label = (%label, map {($new->[$_]{name} => $_)} 0..$#$new);
		} else {
			%old = map {($_ => $old->[$_])} 0..$#$old;
			%new = map {($_ => $new->[$_])} 0..$#$new;
			%label = map {($_ => $_)} keys %{{%old, %new}};
		}
	} else {
		return _same_value($old, $new) ? () : (['~', $path // '.', $owned]);
	}
	my @changes;
	for my $key (sort {
		my ($x, $y) = ($label{$a}, $label{$b});
		(($x =~ /\A\d+\z/ && $y =~ /\A\d+\z/) ? $x <=> $y : $x cmp $y) || (exists($new{$a}) <=> exists($new{$b}))
	} keys %label) {
		my $mine = $owned && ($item || ($SCHEMA_KEYS{$pattern} || {})->{$key});
		my $shown = $mine ? $at->($label{$key}) : ($path // '.');
		if (!exists($new{$key})) {
			push @changes, ['-', $shown, $mine];
		} elsif (!exists($old{$key})) {
			push @changes, ['+', $shown, $mine];
		} else {
			push @changes, _changed_paths($old{$key}, $new{$key}, $mine ? $shown : $path,
				$like->($item ? '*' : $key), $mine);
		}
	}
	return @changes;
}

# change_counts - how far two documents differ, in counts of paths {{{
#
# A BOSH config or manifest can hold credentials, so a change to one is
# logged by its size and never by its text or its paths.  Either side may
# be YAML text, a decoded structure, or undef for a document that does
# not exist yet.  Returns text such as "2 paths changed, 1 path added", or
# undef when a side cannot be parsed, since a count of a document that
# could not be read would mislead.
sub change_counts {
	my ($old, $new) = @_;
	my @sides;
	for my $side ($old, $new) {
		if (!defined($side) || ref($side)) {
			push @sides, $side // {};
			next;
		}
		my ($data, $rc) = eval {load_yaml($side)};
		return undef if $@ || $rc;
		push @sides, $data // {};
	}
	my %n = map {($_ => 0)} ('~', '+', '-');
	$n{$_->[0]}++ for _changed_paths(@sides, undef, '', 1);
	my @parts = map {
		my ($sign, $verb) = @$_;
		$n{$sign} ? sprintf("%d path%s %s", $n{$sign}, $n{$sign} == 1 ? '' : 's', $verb) : ()
	} (['~', 'changed'], ['+', 'added'], ['-', 'removed']);
	return @parts ? join(', ', @parts) : 'no paths changed';
}

# }}}
# compare_failure - why spruce could not compare two documents {{{
#
# spruce diff exits 2 or more when it cannot compare, and what it printed
# then is the reason.  That can quote either document, so it is shown here,
# concealed, and the message handed back names how spruce ended.
sub compare_failure {
	my ($rc, $out) = @_;
	return sprintf("spruce diff exited %d with no output", $rc)
		unless defined($out) && $out =~ /\S/;
	show_failure_detail('conceal', $out);
	return sprintf("spruce diff exited %d (%s)", $rc, failure_kind($out));
}

# }}}
# _same_value - whether two decoded scalars are the same value of one type
sub _same_value {
	my ($old, $new) = @_;
	my ($old_type, $new_type) = (_value_type($old), _value_type($new));
	return 0 unless $old_type eq $new_type;
	return 1 if $old_type eq 'null';
	return (!!$old) == (!!$new) if $old_type eq 'boolean';
	return $old == $new if $old_type eq 'number';
	return "$old" eq "$new" if $old_type eq 'string';
	return 0;
}

# _value_type - null, boolean, number, string, or other, as JSON decoded it
sub _value_type {
	my ($value) = @_;
	return 'null' unless defined($value);
	return 'boolean' if JSON::PP::is_bool($value);
	return 'other' if ref($value);
	require B;
	my $flags = B::svref_2object(\$value)->FLAGS;
	return 'number' if $flags & (B::SVf_IOK() | B::SVf_NOK()) && !($flags & B::SVf_POK());
	return 'string';
}

# }}}
sub spruce_diff {
	# What the two documents hold is the caller's to know, so the caller
	# declares what the diff may expose, in options ahead of the two.
	my %exposure = (@_ == 3 && ref($_[0]) eq 'HASH') ? %{shift()} : ();
	my ($first, $second) = @_;
	bug("spruce diff requires two files") unless @_ == 2;
	my @unknown = grep {!/\A(?:output|on_success|on_failure)\z/} sort keys %exposure;
	bug("spruce diff takes output, on_success and on_failure as options, and was given %s", join(', ', @unknown))
		if @unknown;

	my $scratchdir = workdir('spruce-diff');

	# Helper function to process arguments consistently
	my $process_arg = sub {
		my ($arg, $arg_id) = @_;

		# If the argument is a file, just return it
		return $arg if (ref($arg) eq '' && $arg && -f $arg);

		if (ref($arg) eq 'HASH') {
			bug(
				"Can only specify one of 'file', 'object', or 'content' in the %s argument hashref",
				$arg_id
			) if (grep {in_array($_, qw/file object content/)} keys %$arg) > 1;

			# If we have a file and no label, just use the given file directly
			return $arg->{file} if ($arg->{file} && !$arg->{label});

			# Sanitize the label to make sure it is a valid file name
			my $label = $arg->{label} // "spruce-diff-$arg_id";
			$label =~ s/[^\w]+/_/g; # replace non-word characters with underscores
			my $tmpfile;
			while (1) {
				$tmpfile = sprintf(
					"%s/%s-%06.6d.yml",
					$scratchdir,
					$label,
					int(rand(1000000))
				);
				last unless -e $tmpfile; # make sure the file does not already exist
			}
			trace("Creating temporary file %s for %s argument", $tmpfile, $arg_id);

			copy_or_fail($arg->{file}, $tmpfile) if $arg->{file};
			save_to_yaml_file($arg->{object}, $tmpfile) if $arg->{object};
			mkfile_or_fail($tmpfile, 0644, $arg->{content}) if $arg->{content};

			return $tmpfile if -f $tmpfile;
			bug("$arg_id argument hashref must contain a 'file', 'object', or 'content' key");
		}

		bug(
			"Invalid %s argument type '%s', expected a file path, or a hashref with 'file', 'object', or 'content' key, or a string",
			$arg_id, ref($arg) ? lc(ref($arg)) : defined $arg ? 'scalar' : 'undef'
		)
	};

	# Process both arguments using the helper function
	$first = $process_arg->($first, "first");
	$second = $process_arg->($second, "second");

	# The diff shows values from both documents, so it is read from the
	# pipe, in memory: script(1) writes no typescript.  Its exit code is
	# spruce's own on both platforms, and a spruce killed by a signal ends
	# with a code above 1, which is a failure to compare.
	my ($out, $rc, $err) = run({%exposure, stderr => 0, exact => 1}, pty_command("spruce", "diff", $first, $second));
	$out //= '';
	$out =~ s/\A\^D\x08*//; # macOS script(1) echoes the EOF it sends when stdin is not a terminal

	$out = decode_utf8($out) =~ s/\A\s*(.*?)\s*\z/$1/smr;
	return ($out, $rc, $err);
}

sub slurp {
	my ($file) = @_;
	open my $fh, "<", $file
		or bail "failed to open '$file' for reading: $!\n";
	my $contents = do { local $/; <$fh> };
	close $fh;
	return $contents;
}

sub mkfile_or_fail {
	my ($file, $mode, $content) = @_;
	unless (defined($content)) {
		$content = $mode;
		$mode = undef;
	}
	trace("creating file $file");

	my $dir = dirname($file);
	if ($dir && ! -d $dir) {
		trace("creating parent directories $dir");
		mkdir_or_fail($dir);
	}

	eval {
		open my $fh, ">", $file or bail "Unable to open $file for writing: $!";
		print $fh $content;
		close $fh;
	} or bail "Error creating file $file: $@";
	chmod_or_fail($mode, $file) if defined $mode;
	return $file;
}

sub mkdir_or_fail {
	my ($dir,$mode) = @_;
	unless (-d $dir) {;
		trace("creating directory $dir/");
		run({ output => 'reveal', onfailure => "Unable to create directory $dir" },
			'mkdir -p "$1"', $dir);
	}
	chmod_or_fail($mode, $dir) if defined $mode;
	return $dir;
}
sub chdir_or_fail {
	my ($dir) = @_;
	debug("changing current working directory to $dir/");
	chdir $dir or bail "Unable to change directory to $dir/: $!";
}

sub symlink_or_fail {
	my ($source, $dest) = @_;
	-e $source or bail "$source does not exist!";
	-e $dest and bail abs_path($dest)." already exists!";
	trace("creating symbolic link $source -> $dest");
	symlink($source, $dest) or bail "Unable to link $source to $dest: $!\n";
}

sub copy_or_fail {
	my ($from, $to) = @_;
	-f $from or bail "$from: $!\n";
	$to.=($to =~ /\/$/?'':'/').basename($from) if -d $to;
	trace("copying $from to $to");
	open IN,  "<", $from or bail "Unable to open $from for reading: $!";
	open OUT, ">", $to   or bail "Unable to open $to for writing: $!";

	my $blksize = (stat IN)[11] || 16384; # preferred block size?
	my ($len, $written, $buf, $offset);
	while ($len = sysread IN, $buf, $blksize) {
		if (!defined $len) {
			next if $! =~ /^Interrupted/;       # ^Z and fg
			die "System read error: $!\n";
		}
		$offset = 0;
		while ($len) { # Handle partial writes.
			defined($written = syswrite OUT, $buf, $len, $offset)
				or die "System write error: $!\n";
			$len    -= $written;
			$offset += $written;
		};
	}

	close(IN);
	close(OUT);
}

sub copy_tree_or_fail {
	my ($from, $to, $trim) = @_;
	-e $from or bail "$from: No such file or directory";
	(-d $to || ! -e $to) or bail "$to: Exists and is not a directory";
	mkdir_or_fail $to unless -d $to;
	my @subfiles;
	$trim = '' unless defined($trim);
	File::Find::find({wanted => sub {push @subfiles, $File::Find::name}},$from);
	for (grep {$_ ne '.'} @subfiles) {
		(my $src = $_) =~ s#^\./##;
		my $effective_trim = ($trim ne '') ? $trim : $from;
		(my $dst = $_) =~ s{^\Q$effective_trim\E/?}{};
		$dst = "$to/$dst";
		$dst =~ s#//#/#g;
		if (-d $src) {
			mkdir_or_fail "$dst"
		} else {
			copy_or_fail($src,$dst);
		}
	}
}

# chmod_or_fail 0755, $path; <-- don't quote the mode. make it an octal number.
sub chmod_or_fail {
	my ($mode, $path) = @_;
	-e $path or bail "$path: $!";
	chmod $mode, $path
		or bail "Could not change mode of $path: $!";
}

our %path_cache = ();
sub humanize_path {
	my ($path, %opts) = @_;

	#TODO: cache paths better
	my $pwd = $opts{base_dir} || Cwd::abs_path($ENV{GENESIS_CALLER_DIR} || Cwd::getcwd());
	return $path_cache{"$path\@$pwd"}
		if ($path =~ m{^/} && defined($path_cache{"$path\@$pwd"}));

	$path = $ENV{HOME}.substr($path,1) if substr($path,0,1)  eq '~';
	$path = "$pwd/$path" unless $path =~ /^\//;
	while ($path =~ s/\/[^\/]*\/\.\.\//\//) {};
	while ($path =~ s/\/\.\//\//) {};

	if (defined $opts{root_map}) {
		my %root_map = %{$opts{root_map}{roots}};
		my %path_lookup = map {($root_map{$_}, $_)} keys %root_map;
		for my $root (sort {length($b) <=> length($a)} keys %path_lookup) {
			next if ($root eq $path_lookup{$root}); # skip unnamed roots
			if (substr($path,0,length($root)) eq $root) {
				$path = "[Deployment Root '$path_lookup{$root}']:".substr($path,length($root)+1);
				return $path;
			}
		}
	}

	my $rel_path;
	unless ($opts{absolute}) {
		my @path_bits = split('/',$path);
		my @pwd_bits = split('/',$pwd);
		my $i=-1; while ($i < $#path_bits && $i < $#pwd_bits && $path_bits[++$i] eq $pwd_bits[$i]) {};
		$i++ if $path_bits[$i] && $pwd_bits[$i] && $path_bits[$i] eq $pwd_bits[$i];
		$rel_path = join('/', (map {'..'} ($i .. $#pwd_bits)), @path_bits[$i .. $#path_bits]);
		$rel_path .= '/' if $path =~ m{/$};
		$rel_path = "./$rel_path" if -x $path && ! -d $path && $rel_path !~ /(^\.|\/)/;
	}

	my $new_path = (substr($path, 0, length($pwd) + 1) eq $pwd . '/')
		? '.' . substr($path, length($pwd))
		: (substr($path, 0, length($ENV{HOME}) + 1) eq $ENV{HOME} . '/')
		? "~" . substr($path, length($ENV{HOME})) : $path;
	while ($new_path =~ s/\/[^\/]*\/\.\.\//\//) {};
	$new_path =~ s/^\.\/\.\.\//..\//;
	$rel_path = undef if ($rel_path//'') =~ m{^(\.\./){3,}};
	$path_cache{"$path\@$pwd"} = ($rel_path && length($rel_path) < length($new_path)) ? $rel_path : $new_path;
}

my $humanized_bin;
sub humanize_bin {
	return "" unless $ENV{GENESIS_CALLBACK_BIN};
	return $humanized_bin if $humanized_bin;

	my $bin = basename($ENV{GENESIS_CALLBACK_BIN});
	my $rel_bin = humanize_path($ENV{GENESIS_CALLBACK_BIN});
	chomp(my $path_bin = `which $bin`);
	trace "bin:       %s\npath_bin:  %s\nhumanized: %s",
	       $bin,          $path_bin,     $rel_bin;
	# Resolve both sides to absolute paths up front so a missing/
	# unresolvable callback bin doesn't feed undef into the eq.
	my $resolved_path = $path_bin ? Cwd::abs_path($path_bin)                   : undef;
	my $resolved_cb   =             Cwd::abs_path($ENV{GENESIS_CALLBACK_BIN});
	$humanized_bin =
		(defined($resolved_path) && defined($resolved_cb) && $resolved_path eq $resolved_cb)
		? $bin
		: $rel_bin;
	return $humanized_bin;
}

sub time_exec {
	my ($cmd, $args) = @_;
	my @results = ();
	my $start = gettimeofday();
	$cmd->($args);
	my $err = @$;
	my $end = gettimeofday();
	trace "\nTIME RUN: %0.6f\n\n", $end-$start;
	die $err if $err;
	return $end-$start;
}

# Data handling

# What load_json() may say about why JSON could not be parsed.  JSON::PP
# quotes the input after the point of failure, and the input can be vault
# or CredHub data, so its message is matched against these and never kept.
our @JSON_PARSE_FAILURES = (
	[qr/^unexpected end of/                                => 'the input ended early'],
	[qr/^malformed JSON string/                            => 'not a JSON value'],
	[qr/^garbage after JSON/                               => 'unexpected text after the JSON value'],
	[qr/^'(?:true|false|null)' expected/                   => 'expected a literal'],
	[qr/^(?:, or [\]}]|':'|'"'|\[|\{) expected|^unexpected/  => 'malformed structure'],
	[qr/^malformed number/                                 => 'malformed number'],
	[qr/^illegal backslash escape|^missing high|^missing low|^surrogate/ => 'malformed escape in a string'],
	[qr/^invalid character|^malformed UTF-8|^Wide character|^illegal|^invalid/ => 'invalid character'],
	[qr/^json text or perl structure exceeds maximum nesting/ => 'nested too deeply'],
);

sub load_json {
	my ($json) = @_;
	my $data = eval { JSON::PP->new->allow_nonref->decode($json) };
	if (my $err = $@) {
		# Only the offset is taken from the parser's message, and only when
		# it is a number; the rest of the error is fixed text.
		my ($offset) = $err =~ /\bat character offset (\d+)\b/;
		my ($kind) = map {$_->[1]} grep {$err =~ $_->[0]} @JSON_PARSE_FAILURES;
		die sprintf("Could not parse JSON (%s)%s of %d bytes of input\n",
			$kind // 'unrecognized parse error',
			defined($offset) ? " at character offset $offset" : '',
			length($json // ''));
	}
	return $data;
}

sub load_json_file {
	my ($file) = @_;
	my $json = undef;
	eval {
		$json = load_json(slurp($file));
	};
	return (wantarray) ? ($json,$@ ? 1 : 0, $@) : $json
}

sub load_yaml_file {
	my ($file) = @_;
	# Manifests and vault data pass through here, so the converted copy
	# stays out of the trace.
	my ($out, $rc, $err) = run({ output => 'conceal', stderr => 0 }, 'spruce json < "$1"', $file);
	my $json = load_json($out) if $rc == 0;
	return (wantarray) ? ($json,$rc,$err) : $json;
}

sub load_yaml {
	my ($yaml) = @_;

	my $tmp = workdir();
	open my $fh, ">", "$tmp/json.yml"
		or bail "Unable to create tempfile for YAML conversion: $!";
	print $fh $yaml;
	close $fh;
	return load_yaml_file("$tmp/json.yml")
}

sub save_to_json_file {
	my ($data, $file) = @_;
	mkfile_or_fail($file, 0644, JSON::PP->new->allow_nonref->encode($data));
}

sub save_to_yaml_file {
	my ($data, $file) = @_;
	my $i=1; while (-f "$file.$i.json") {$i++};
	my $tmpfile = "$file.$i.json";
	save_to_json_file($data,$tmpfile);
	# The YAML goes to the file, so a success prints nothing, and a failure
	# can quote the data.  The conversion copy is removed either way.
	my ($out, $rc) = run(
		{on_success => 'reveal', on_failure => 'conceal'},
		'set -o pipefail; '.
		'spruce merge --skip-eval "$1" | perl -e \'my $c=do{local $/;<STDIN>};$c=~s/\s*\z/\n/ms;print $c\' > "$2"; '.
		'rc=$?; rm "$1"; exit $rc',
		$tmpfile, $file
	);
	bail(failure_detail('conceal', $out),
		"Could not write YAML to %s: the conversion exited %d (%s)", $file, $rc, failure_kind($out)
	) if $rc;

	# Fix orphaned ')) on new lines - join them with previous line
	my $content = slurp($file);
	my @lines = split /\n/, $content;
	my @fixed_lines;

	for my $i (0 .. $#lines) {
		my $line = $lines[$i];

		# If this line is just whitespace + )), join it with the previous line
		if ($line =~ /^\s*\)\)\s*$/ && @fixed_lines) {
			$fixed_lines[-1] .= ' ))';
		} else {
			push @fixed_lines, $line;
		}
	}

	mkfile_or_fail($file, join("\n", @fixed_lines) . "\n");
}

sub to_yaml {
	my ($data) = @_;
	my $json = JSON::PP->new->allow_nonref->encode($data);
	my $tmp = tmpfile(template => 'to_yaml_XXXXXXXXXX', ext => '.json');
	mkfile_or_fail($tmp, 0644, $json);
	# As in load_yaml_file, the converted copy stays out of the trace.
	# A parse error can quote the data, so only a summary of it is shown.
	my ($out,$rc,$err) = run({ output => 'conceal', stderr => 0 }, qw/spruce merge --skip-eval/, $tmp);
	bail(failure_detail('conceal', $err),
		"Error converting data to YAML: spruce exited %d (%s)", $rc, failure_kind($err)) if $rc;
	return $out if $out;
}

my @DIRSTACK;
sub pushd {
	my ($dir) = @_;
	push @DIRSTACK, Cwd::cwd;
	chdir_or_fail($dir);
}
sub popd {
	@DIRSTACK or bug "popd called when we don't have anything on the directory stack";
	chdir_or_fail(pop @DIRSTACK);
}

# Restore the compile-time cwd on interpreter exit.  A die between
# pushd and popd (or any other unbalanced chdir) leaves us inside a
# tempdir that File::Temp's own END block will try to rmtree,
# emitting "cannot remove path when cwd is X" from File::Path.  Silent
# on failure -- hygiene fixup, not a functional guarantee.
END {
	chdir($INITIAL_CWD) if defined($INITIAL_CWD) && -d $INITIAL_CWD;
}

sub tcp_listening {
	my ($host,$port) = @_;
	my $timeout = $ENV{GENESIS_NETWORK_TIMEOUT} || 10;

	# Check if host is listening on given port
	eval {
		local $SIG{ALRM} = sub {die "timeout\n"; };
		alarm $timeout;
		my $socket = IO::Socket::INET->new(PeerAddr => $host, PeerPort => $port, Proto => 'tcp');
		alarm 0;
		die "failed\n" unless $socket;
		$socket->close();
	};
	alarm 0;
	return ($@ eq "timeout\n" ? "timeout" : "failed") if ($@);
	return 'ok';
}

sub die_unless_controlling_terminal {
	return if in_controlling_terminal;
	trace("Terminating due to not being in a controlling terminal");
	dump_stack(1);
	bail(@_ ? @_ : (
		"Method #C{%s} was called from a non-controlling terminal but it requires user input.",
		(caller(1))[3]||'main'
	));
}



sub _lookup_key {
	my ($what, $key) = @_;

	return (1,$what) if $key eq '';

	$key =~ s/\.\./\0/g;
	for (split /[\[\.]+/, $key) {
		if (ref($what) eq 'ARRAY') {
			my ($k, $v) = (/^(?:(.*?)=)?(.*?)]?$/);
			if ($v =~ /^(\d+)$/ && !defined($k) && eval {exists($what->[$v])}) {
				$what = $what->[$v]
			} else {
				my @possible_keys = defined($k) ? ($k) : qw/name key id/;
				my $found=0;
				for my $k (@possible_keys) {
					for (my $i = 0; $i < scalar(@$what); $i++) {
						if (ref($what->[$i]) eq 'HASH' && defined($what->[$i]{$k}) && ($what->[$i]{$k} eq $v)) {
							$what = $what->[$i];
							$found=1;
							last;
						}
					}
					last if $found;
				}
				return (0, undef) unless $found;
			}
		} else {
			(my $k = $_) =~ s/\0/./g;
			return (0, undef) unless eval {exists $what->{$k}};
			$what = $what->{$k};
		}
	}
	return (1, $what);
}
sub struct_set_value {
	my ($what, $key, $value, $clear) = @_;

	$key =~ s/\.\./.\0/;
	my @bits = split(/[\[\.]+/, $key);
	my $path;

	while (@bits) {
		my $bit = shift(@bits);
		if ($bit =~ /^(\d+)\]$/) {
			my $idx = $1;
			$path .="[$idx]";
			bail(
				"Type Mismatch: expected array at %s, got %s",
				$path, lc(ref($what) || "scalar")
			) unless ref($what) eq 'ARRAY';
			if (@bits) {
				$what->[$idx] = ($bits[0] =~ /^\d+\]$/) ? [] : {}
					unless exists($what->[$idx]);
				$what=$what->[$idx];
			} elsif ($clear) {
				#return delete $what->[$idx];
			} else {
				return $what->[$idx] = $value;
			}
		} elsif ($bit && $bit =~ /([^=]+)=(.*)/) {
			# This is a search for a hash in an array, e.g. "name=unique-identifier"
			# lets find the index of the hash, and use that as the 'what'.
			my ($k, $v) = ($1, $2);
			bail(
				"Type Mismatch: expected array of hashes at %s, got %s",
				$path, lc(ref($what) || "scalar")
			) unless ref($what) eq 'ARRAY';
			my $idx = 0; $idx += 1
				while $idx < scalar(@{$what}) && ref($what->[$idx]) eq 'HASH' && $what->[$idx]{$k} ne $v;
			if ($idx >= scalar(@{$what})) {
				# If not found, and no more path bits, push the new value as the result;
				if (!@bits) {
					return undef if $clear;
					bail(
						"Cannot append new entry to array of hashes, as it is not a hash with %s set to %s",
						$k, $v
					) unless ref($value) eq 'HASH' && exists($value->{$k}) && $value->{$k} eq $v;
					push @{$what}, $value;
					return undef;
				}
				bail(
					"Could not find hash with key '%s' and value '%s' at %s",
					$k, $v, $path
				);
			}

			bail(
				"Type Mismatch: expected array of hashes at %s, got %s at position %d",
				$path, lc(ref($what->[$idx]) || "scalar"), $idx
			) unless ref($what->[$idx]) eq 'HASH';
			if (@bits) {
				$what=$what->[$idx];
			} elsif ($clear) {
				my $old = $what->[$idx];
				splice(@$what, $idx, 1);
				return $old;
			} else {
				my $old = $what->[$idx];
				$what->[$idx] = $value;
				return $old;
			}

		} else {
			$path .= ($path ? "." : "") . $bit;
			bail(
				"Type Mismatch: expected hash at %s, got %s",
				$path, lc(ref($what) || "scalar")
			) unless ref($what) eq 'HASH';
			if (@bits) {
				$what->{$bit} = ($bits[0] =~ /^\d+\]$/) ? [] : {}
					unless exists($what->{$bit});
				$what=$what->{$bit};
			} elsif ($clear) {
				return delete $what->{$bit};
			} else {
				my $old = $what->{$bit};
				$what->{$bit} = $value;
				return $old;
			}
		}
	}
}

sub struct_lookup {
	my ($what, $keys, $default) = @_;
	$keys = [$keys] unless ref($keys) eq 'ARRAY';
	my $found = 0;
	my ($key,$value);
	for (@{$keys}) {
		($found,$value) = _lookup_key($what,$_);
		if ($found) {
			$key = $_;
			last;
		}
	}
	unless ($found) {
		$key = undef;
		$value = (ref($default) eq 'CODE') ? $default->() : $default;
	}
	return wantarray ? ($value,$key) : $value;
}

# struct_has - return true if the given key exists in the structure {{{
sub struct_has {
	my ($what, $keys) = @_;
	my (undef, $found) = struct_lookup($what, $keys, undef);
	return defined $found;
}
# }}}

# flatten - convert deep structure to single sequence of key:value {{{
sub flatten {
	my ($final, $key, $val) = (@_ == 1 ) ? ({},'', $_[0]) : @_;

	if (ref $val eq 'ARRAY') {
		if (@$val == 0) {
			# Preserve empty arrays by storing the array ref itself
			# Skip if top-level (key is empty string from initial call)
			$final->{$key} = [] if defined($key) && length($key);
		} else {
			for (my $i = 0; $i < @$val; $i++) {
				flatten($final, $key ? "${key}[$i]" : "$i", $val->[$i]);
			}
		}

	} elsif (ref $val eq 'HASH') {
		if (keys %$val == 0) {
			# Preserve empty hashes by storing the hash ref itself
			# Skip if top-level (key is empty string from initial call)
			$final->{$key} = {} if defined($key) && length($key);
		} else {
			for (keys %$val) {
				my $leaf_key = $_ =~ s/\./~/gr;
				flatten($final, $key ? "$key.$leaf_key" : "$leaf_key", $val->{$_})
			}
		}

	} else {
		# Normalize undef top-level key to '' (matches single-arg form);
		# trace it so caller misuse stays visible.
		debug("flatten(): undef top-level key normalized to ''") unless defined($key);
		$final->{$key // ''} = $val;
	}

	return $final;
}

# }}}
# unflatten - convert a flattened hashmap to a deep structure {{{
sub unflatten {
	my ($data, $branch) = @_;

	return $data unless ref($data) eq 'HASH'; # Catchall for scalar data coming in.

	# Data must represent all array elements or all hash keys.
	my ($elements, $keys) = ([],[]);
	push @{($_ =~ /^\[\d+\](?:\.|\[|$)/) ? $elements : $keys}, $_ for (sort keys %$data);
	die("Cannot unflatten data that contains both array elements and hash keys at same level "
		 . ($branch ? "(at $branch)" : "(top level)") ."\n") if @$elements && @$keys;

	if (@$elements) {
		my @a_data;
		for my $k (sort keys %$data) {
			my ($i, $sk) = $k =~ /^\[(\d+)\](?:\.)?([^\.].*)?$/;
			if (defined $sk) {
				die "Array cannot have scalar and non-scalar values (at ${branch}[$i])"
					if defined $a_data[$i] && ref($a_data[$i]) ne 'HASH';
				$a_data[$i]->{$sk} = $data->{$k};
			} else {
				die "Array cannot have scalar and non-scalar values (at ${branch}[$i])"
					if defined $a_data[$i];
				$a_data[$i] = $data->{$k};
			}
		}
		for my $i (0..$#a_data) {
			$a_data[$i] = unflatten($a_data[$i], ($branch||"")."[$i]");
		}
		return [@a_data];
	} else {
		my %h_data;
		for my $k (sort keys %$data) {
			my ($pk, $sk) = $k =~ /^([^\[\.]*)(?:\.)?([^\.].*?)?$/;
			$pk =~ s/~/./g;
			if (defined $sk) {
				# If $h_data{$pk} is an array ref,
				die "Hash cannot have scalar and non-scalar values (at ".join('.', grep $_, ($branch, $pk)).")"
					if defined $h_data{$pk} && ref($h_data{$pk}) ne 'HASH';
				$h_data{$pk}->{$sk} = $data->{$k};
			} else {
				die "Hash cannot have scalar and non-scalar values (at ".join('.', grep $_, ($branch, $pk)).")"
					if defined $h_data{$pk};
				$h_data{$pk} = $data->{$k};
			}
		}
		for my $k (sort keys %h_data) {
			my $nk = $k =~ s/~/./gr;
			$h_data{$nk} = unflatten($h_data{$nk}, join('.', grep $_, ($branch, "$k")));
		}
		return {%h_data}
	}
}

# }}}
# deep_merge - merge hash references {{{
sub deep_merge {
	my ($base, @overlays) = @_;
	my $flatten = 0;
	my $flat_base = flatten($base);
	for my $removed_key (grep {! defined $flat_base->{$_}} keys %$flat_base) {
		delete $flat_base->{$removed_key};
	}
	# FIXME: This doesn't handle arrays of hashes properly -- it just overwrites them in position order.
	while (my $overlay = shift @overlays) {
		if (ref($overlay) eq 'HASH') {
			my $flat_overlay = flatten($overlay);
			for my $removed_key (grep {not defined $flat_overlay->{$_}} keys %$flat_overlay) {
				delete $flat_base->{$removed_key};
				delete $flat_overlay->{$removed_key};
			}
			$flat_base = { %$flat_base, %$flat_overlay };
		} elsif (ref($overlay) eq '') {
			if (!defined($overlay)) {
				$flatten = 1;
			} elsif($overlay =~ /^(un)?flatten(ed)?$/) {
				$flatten = defined($1) ? 0 : 1;
			} elsif($overlay =~ /^(?:flatten=)?([01])$/) {
				$flatten = $1;
			} else {
				bug("deep_merge: unknown overlay value: %s - expecting either '(un)flatten(ed)' or 'flattened=1|0'", $overlay);
			}
		} else {
			bug("deep_merge: unknown overlay type: %s", ref($overlay));
		}
	}
	return $flatten ? $flat_base : unflatten($flat_base);
}

# }}}
# priority_merge - priority-aware merge with conflict detection {{{
sub priority_merge {
	my @structures = @_;  # In priority order, highest first
	my $merged = {};
	my $blocked = {};  # Ancestors blocked because descendants exist

	for my $structure (@structures) {
		my $flat = flatten($structure);

		for my $key (keys %$flat) {
			# Don't add keys if there are deeper keys already present
			next if grep {$_ =~ /^\Q$key\E(\.|[\[]|$)/} keys %$merged;

			# Don't add keys if any ancestor is already present
			next if grep {$key =~ /^\Q$_\E(\.|[\[]|$)/} keys %$merged;

			# No conflict - add the key and block all its ancestors
			$merged->{$key} = $flat->{$key};
		}
	}

	return unflatten($merged);
}

# }}}

sub uniq {
	my (@items,%check);
	for (@_) {
		push @items, $_ unless $check{$_}++;
	}
	@items
}

sub in_array {
	my ($item, @arr) = @_;
	return !!scalar(grep {defined($_) ? (defined($item) && $item eq $_) : !defined($item)} (@arr));
}

sub index_of {
	my ($item, @arr) = @_;
	for (my $i = 0; $i < scalar(@arr); $i++) {
		return $i if $arr[$i] eq $item;
	}
	return undef;
}

sub compare_arrays {
	my ($arr1, $arr2) = @_;

	# Create sets for presence checking
	my %in_arr1 = map { $_ => 1 } @$arr1;
	my %in_arr2 = map { $_ => 1 } @$arr2;

	my @results = ([], [], []);
	my %processed = ();

	# Process arr1 first to preserve its order for "only in arr1" and "in both"
	for my $item (@$arr1) {
		next if $processed{$item}++; # Skip duplicates - treat as sets
		push(@{$results[$in_arr1{$item} && $in_arr2{$item} ? 1 : 0]}, $item)
	}

	# Process arr2 for "only in arr2" items
	for my $item (@$arr2) {
		next if $processed{$item}++; # Skip duplicates and already processed items
		push(@{$results[2]}, $item) if ($in_arr2{$item} && !$in_arr1{$item})
	}
	return wantarray ? @results : \@results;
}

sub delete_from_array {
	my ($arr_ref, @search_terms) = @_;

	my %index_matches;
	for my $i (0 .. $#{$arr_ref}) {
		for my $term (@search_terms) {
			if ($arr_ref->[$i] =~ $term) {
				$index_matches{$i} = 1;
				last;  # Stop checking other terms if a match is found
			}
		}
	}
	return () unless keys %index_matches;

	my @removed = ();
	my @kept = ();

	for my $idx (0 .. $#{$arr_ref}) {
		if (exists $index_matches{$idx}) {
			push @removed, $arr_ref->[$idx];
		} else {
			push @kept, $arr_ref->[$idx];
		}
	}
	@$arr_ref = @kept;
	return @removed;
}

sub sentence_join {
  return '' unless @_;
  return $_[0] if scalar(@_) == 1;
  join(' and ', grep {$_} (join(", ",@_[0...scalar(@_)-2]), @_[scalar(@_)-1]))
}

# bail_text - what a bail said inside an eval, ready to be quoted once
#
# Inside an eval bail dies with its message already coloured, already wrapped
# to the terminal, and already prefixed [FATAL] on every line it folded.  A
# caller that catches one and interpolates it whole into a refusal of its own
# hands the operator a banner in the middle of a paragraph and two wrap widths
# in one message, so the colour and the prefix come off here and the hard wrap
# inside each paragraph is undone, which leaves the outer refusal one
# paragraph per paragraph to wrap once for itself.
#
# The blank lines stay, because they are the caught message's own structure
# rather than the wrap's, and a refusal that ran its paragraphs together would
# lose the shape its author gave it.
sub bail_text {
	my ($text) = @_;
	return '' unless defined $text;

	$text =~ s/\e\[[0-9;]*m//g;
	my @said;
	for my $paragraph (split /\n[ \t]*\n/, $text) {
		my @lines = grep {/\S/}
			map {s/^\s*(?:\[FATAL\]\s*)?//r =~ s/\s+$//r}
			split /\n/, $paragraph;
		push @said, join(' ', @lines) if @lines;
	}
	return join("\n\n", @said);
}

# A caught $@ ends in the file and line it was raised at, and under
# Carp::Always the frames behind it follow, so a refusal that interpolates
# one hands the operator a stack to read instead of a sentence.  This is
# the one cut every refusal that quotes something it caught makes.
#
# Only the location that ends the message goes.  A module pointing an
# operator at a file and a line of their own is an ordinary thing for a
# validator to do, so "see the setting at config.yml line 12 and fix it"
# has to come back whole, and cutting at the first location anywhere would
# take the rest of that sentence with it.
#
# The frames go first, because Carp writes a tab in front of every one of
# them and that is what tells a frame from a sentence.  What is left then
# ends in the location the message was raised at, if it has one at all,
# and only a location at the end is taken.
#
# Both patterns allow for the wrap.  A caught text that has been through
# Genesis::Term::wrap carries the wrap's indent in front of every line it
# folded, Carp's tabbed frames included, and a location near the end of a
# line can be folded across two of them.  So the frame pattern takes the
# spaces in front of the tab and the location pattern takes any whitespace
# between its words.  The fold is last, because a pattern that ran after
# it would have no newline left to anchor on.
sub without_backtrace {
	my ($text) = @_;
	return '' unless defined $text;
	$text =~ s/\n[ ]*\t.*\z//s;
	$text =~ s/\s+at\s+\S+\s+line\s+\d+\.?\s*\z//s;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub get_opts {
	my ($hash_ref, @keys) = @_;
	my %slice;
	for (@keys) {
		if (exists($hash_ref->{$_})) {
			$slice{$_} = $hash_ref->{$_};
		} elsif ($_ =~ '_') {
			my $__ = _u2d($_);
			$slice{$_} = $hash_ref->{$__} if exists($hash_ref->{$__});
		}
	}
	return %slice
}

sub _u2d {
	my $str = shift;
	$str =~ s/_/-/g;
	$str
}

sub pretty_duration {
	my ($duration, $good, $bad, $wrap, $prefix, $style, $force) = @_;
	return '' unless $ENV{GENESIS_SHOW_DURATION} || $force;
	$wrap //= '()';
	$prefix //= ' ';
	$style //= '-';
	my ($fmt, @values)
		= $duration < 0.001
		? ('%d µs', $duration * 1000000)
		: $duration < 2
		? ('%d ms', $duration * 1000)
		: $duration < 10
		? ('%0.1f s', $duration)
		: $duration < 60
		? ('%d s', $duration)
		: $duration < 3600
		? ('%d m %d s', $duration / 60, $duration % 60)
		: ('%d h %d m', $duration / 3600, $duration / 60 % 60);
	my $color = $good && $duration <= $good
		? $style =~ s/^[\*kwrgbcmyp-]?/g/ir
		: $bad && $duration >= $bad
		? $style =~ s/^[\*kwrgbcmyp-]?/r/ir
		: $style;

	my ($start,$end) = (substr($wrap,0,1),substr($wrap, length($wrap)-1, 1));
	return csprintf(
		"#%s{%s%s}#%s{$fmt}#%s{%s}",
		$style, $prefix, $start, $color, @values, $style, $end
	);
}

my $pluralize_exceptions = {
};
sub count_nouns {
	my ($count, $noun, %opts) = @_;
	my $value = defined $opts{prefix}
		? $opts{prefix}[($count == 1) ? 0 : 1] . ' '
		: '';
	$value .= "$count " unless $opts{suppress_count};
	return "$value$noun" if $count == 1;
	return "$value".$pluralize_exceptions->{$noun} if $pluralize_exceptions->{$noun};
	return "$value${noun}es" if $noun =~ /(ch|sh|x|ss)$/; # we will not be counting oxen...
	return "$value${noun}$1es" if $noun =~ /[aeiou]([sz])$/;
	return "$value${1}ies" if $noun =~ /^(.*[^aeiou])y$/;
	return "$value${noun}s";
}

# The article goes by a word's first sound, which its first letter only
# usually gives.  The lexicon holds the words it misleads for, by their first
# word in lower case: 'a', 'an', or '' for a word that takes none.
my %article_lexicon = (
	(map {$_ => 'a'} qw/
		union unit unique uniform universal unicode
		user usage use usual utility
		one once european
		nats sql nic mac saml san sha fips socks
	/),
	(map {$_ => 'an'} qw/hour honour honor honest heir/),
	(map {$_ => ''}   qw/nothing null none undef/),
);
# Lower-case words that are read letter by letter, as a word in capitals is.
my %article_letter_words = map {$_ => 1} qw/
	rsa ssh ssl sdn sni s3 x509 http https hsm ha lb ldap mfa mtls nfs fqdn
	tls dns vm cpi az ca crl csr uuid url uri uaa
/;
sub with_article {
	my ($noun) = @_;
	return '' unless defined($noun) && length($noun);
	my ($first) = $noun =~ /^([A-Za-z0-9]+)/;
	return $noun if !defined($first) || $first =~ /^[0-9]/;

	my $word = lc($first);
	my $article =
		  exists $article_lexicon{$word} ? $article_lexicon{$word}
		: ($article_letter_words{$word} || $first =~ /^[A-Z][A-Z0-9]+$/)
			? ($word =~ /^[aefhilmnorsx]/ ? 'an' : 'a') # by the letter's own name
		: $word =~ /^[aeiou]/ ? 'an' : 'a';
	return length($article) ? "$article $noun" : $noun;
}

sub register_articles {
	my %opts;
	%opts = (%opts, %{shift(@_)}) while ref($_[0]) eq 'HASH';
	my (%entries) = @_;
	my %takes = (a => 'a', an => 'an', none => '');
	my @rejected;
	for my $kind (sort keys %entries) {
		unless (exists $takes{$kind} || $kind eq 'letters') {
			push @rejected, "unknown kind '$kind': expecting a, an, none or letters";
			next;
		}
		my $words = $entries{$kind};
		for my $entry (ref($words) eq 'ARRAY' ? @$words : ($words)) {
			unless (defined($entry) && !ref($entry) && $entry =~ /^[A-Za-z0-9]+$/) {
				push @rejected, sprintf("%s: %s is not a single word of letters and digits",
					$kind, defined($entry) && !ref($entry) ? "'$entry'" : with_article(type_name($entry)));
				next;
			}
			next if $opts{check};
			if ($kind eq 'letters') {
				$article_letter_words{lc $entry} = 1;
			} else {
				$article_lexicon{lc $entry} = $takes{$kind};
			}
		}
	}
	return @rejected;
}

sub type_name {
	my ($value) = @_;
	return 'nothing' unless defined $value;
	return 'string' unless ref($value);
	return lc(Scalar::Util::reftype($value)).(defined(Scalar::Util::blessed($value)) ? ' object' : '');
}

sub parse_fixed_width_table {
	my ($header, @rows) = @_;

	my $opts = {};
	if (ref($header) eq 'HASH') {
		$opts = $header;
		$header = shift @rows;
	}

	return wantarray ? () : [] unless $header;

	# Get column names and their positions
	my @cols = split(/\s{2,}/, $header);
	my @positions = (0);
	push @positions, pos($header)
		while ($header =~ /(?:\S+)(\s{2,})/g);

	# Create array of column ranges
	my @ranges = map {
		[$positions[$_], $positions[$_+1] - $positions[$_]]
	} (0..$#cols-1);
	push @ranges,	[$positions[$#cols], 999999]; # RISK: 999999 allows for a wide table, but not infinite

	# Parse each row into a hash
	my @results;
	for my $row (@rows) {
		my %hash;
		$row = sprintf("%-*s", $positions[-1], $row); # Make sure row is long enough
		$hash{$cols[$_]} =
			substr($row, $ranges[$_][0], $ranges[$_][1]) =~ s/^\s+|\s+$//gr
				for (0..$#cols);
		push @results, ($opts->{array_rows} ? [@hash{@cols}] : \%hash);
	}
	unshift @results, \@cols if $opts->{array_rows};
  return wantarray ? @results : \@results;
}

# validate_global_config - validate global configuration {{{
sub validate_global_config {
	my ($config_obj) = @_;
	$config_obj->validate(global_config_schema());
}

# }}}
# global_config_schema - return the global configuration validation schema {{{
sub global_config_schema {
	return {
		default_bosh_target => {
			type          => 'enum',
			default       => 'ask',
			values        => [qw/ask self parent/],
			envvar        => 'GENESIS_DEFAULT_BOSH_TARGET',
			description   => 'Default BOSH target selection behavior'
		},
		legacy_repo_suffix => {
			type          => 'boolean',
			default       => 0,
			envvar        => 'GENESIS_LEGACY_REPO_SUFFIX',
			description   => 'Use legacy "-deployments" suffix for new repositories'
		},
		embedded_genesis => {
			type          => 'enum',
			default       => 'ignore',
			values        => [qw/ignore check warn/],
			description   => 'How to handle embedded genesis versions'
		},
		output_style => {
			type          => 'enum',
			default       => 'plain',
			values        => [qw/plain fun pointer/],
			description   => 'CLI output style'
		},
		show_duration => {
			type          => 'boolean',
			default       => 0,
			envvar        => 'GENESIS_SHOW_DURATION',
			description   => 'Show command execution duration'
		},
		automatic_config_upgrade => {
			type          => 'enum',
			default       => 'no',
			values        => [qw/no yes silent/],
			envvar        => 'GENESIS_CONFIG_AUTOMATIC_UPGRADE',
			description   => 'Automatically upgrade configuration files'
		},
		fix_on_deploy => {
			type          => 'enum',
			default       => 'never',
			values        => [qw/always ask never/],
			envvar        => 'GENESIS_FIX_ON_DEPLOY',
			description   => 'Automatically fix issues during deployment'
		},
		confirm_release_overrides => {
			type          => 'enum',
			values        => [qw/always outdated never/],
			envvar        => 'GENESIS_CONFIRM_RELEASE_OVERRIDES',
			description   => 'Confirm release overrides'
		},
		spec_cache_dir => {
			type          => 'string',
			default       => "",
			envvar        => 'GENESIS_SPEC_CACHE_DIR',
			description   => 'Directory for caching kit specifications'
		},
		bosh_logs_path => {
			type          => 'string',
			default       => "<DEPLOYMENT_ROOT>/bosh_logs",
			envvar        => 'GENESIS_DEPLOYMENT_LOGS_PATH',
			description   => 'Path for storing BOSH logs'
		},
		deployment_roots  => {
			type          => 'array',
			default       => [],
			subtype       => 'string||hasharray', # Can be a string or a hash of label => path
			envvar        => 'GENESIS_DEPLOYMENT_ROOTS', # Comma-separated list of path strings or label=path pairs
			envsplit      => ':',
			envconvert    => [
			                   { type => 'hasharray', pair_split => ';', kv_split => '=', key_type => 'string', value_type => 'string' },
			                   { type => 'string' }
			],
			str_format    => \*Genesis::deployment_roots_str_format,
			description   => 'List of deployment root directories',
		},
		kits_path => {
			type          => 'string',
			description   => 'Path for storing kit files. Defaults to deployment repository\'s config settings.',
		},

		suppress_warnings => {
			type   => 'hash',
			schema => {
				oversized_secrets => { type => 'boolean', default => 0 , envvar => [qw(GENESIS_SUPPRESS_OVERSIZED_SECRETS_WARNING GENESIS_SUPRESS_OVERSIZED_SECRETS_WARNING)]},
				bosh_target =>       { type => 'boolean', default => 0 , envvar => 'GENESIS_SUPPRESS_BOSH_TARGET_WARNING'},
				deprecations =>      { type => 'boolean', default => 0 , envvar => 'GENESIS_SUPPRESS_DEPRECATIONS'},
			}
		},

		ui => {
			type    => 'hash',
			default => {},
			schema  => {
				colors => {
					type    => 'hash',
					default => {},
					schema  => {
						code => {
							type        => 'string',
							default     => 'Yb', # Yellow on dark blue
							envvar      => 'GENESIS_UI_COLOR_CODE',
							description => 'Color for code blocks in the UI'
						},
						warning_alert => {
							type        => 'string',
							default     => 'kYi', # Black on yellow header, yellow text
							envvar      => 'GENESIS_UI_COLOR_WARNING',
							description => 'Color for warning messages in the UI'
						},
					}
				}
			}
		},

		logs => {
			type => 'array',
			subtype => 'hash',
			schema => {
				file => {
					type        => 'string',
					description => 'File path (or template) for the log file; '.
						'with neither file nor path, the default trace file is used'
				},
				path => {
					type        => 'string',
					description => 'Directory for the log file; with no file, '.
						'logs go to <path>/{env}/{command}/{timestamp}.log'
				},
				on_reuse => {
					type        => 'enum',
					default     => 'truncate',
					values      => [qw/truncate append rotate/],
					description => 'What to do when the log file already exists'
				},
				level => {
					type => 'enum',
					default => 'INFO',
					values => [qw/TRACE DEBUG INFO WARN ERROR OUTPUT/],
					description => 'Log level for the file'
				},
				show_stack => {
					type => 'enum',
					default => 'default',
					values => [qw/default none full current fatal/],
					description => 'Stack trace visibility',
				},
				truncate => {
					type => 'boolean',
					default => 1,
					description => 'Truncate the log file on startup',
				},
				style => {
					type => 'enum',
					default => 'plain',
					values => [qw/plain fun pointer rfc-5424/],
					description => 'Log output style',
				},
				lifespan => {
					type => 'string',
					default => '1',
					description => 'Log file retention policy: '.
						'"forever", a count (1, "5 logs"), a duration '.
						'("30d", "1w"), or a compound bound ("5 or 30d", '.
						'"min of 5 or 30d").  Grammar validated at '.
						'setup time by Genesis::Log::parse_lifespan.',
				},
				timestamp => {
					type => 'boolean',
					default => 0,
					description => 'Include timestamps in log entries',
				},
			}
		}
	};
}

# }}}
# deployment_roots_str_format - format for deployment roots in config {{{
sub deployment_roots_str_format {
	my ($root) = @_;
	return $root unless ref($root);
	return "#Y[$root->{label}] #m{$root->{path}}";
}

# }}}
1;
# vim: fdm=marker:foldlevel=1:noet
