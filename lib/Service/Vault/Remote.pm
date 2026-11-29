package Service::Vault::Remote;
use strict;
use warnings;

use Genesis;
use Genesis::State;
use Genesis::Term;

use Genesis::UI;
use JSON::PP qw/decode_json/;
use POSIX ();
use UUID::Tiny ();

use base 'Service::Vault';

### Class Variables {{{
my (@all_vaults, $default_vault, $current_vault);

# Auth methods authenticate() will try in order, and that _has_env_creds
# consults when gating attach()'s auto-provision fallback. Single source
# of truth for "supported env-var-driven auth."
my @AUTH_TYPES = (
	{method => 'approle',  label => "AppRole",                     vars => [qw/VAULT_ROLE_ID VAULT_SECRET_ID/]},
	{method => 'token',    label => "Vault Token",                 vars => [qw/VAULT_AUTH_TOKEN/]},
	{method => 'userpass', label => "Username/Password",           vars => [qw/VAULT_USERNAME VAULT_PASSWORD/]},
	{method => 'github',   label => "Github Peronal Access Token", vars => [qw/VAULT_GITHUB_TOKEN/]},
);

sub _has_env_creds {
	for my $auth (@AUTH_TYPES) {
		my @vars = @{$auth->{vars}};
		return 1 if scalar(grep { $ENV{$_} } @vars) == scalar(@vars);
	}
	return 0;
}

sub _derive_target_name {
	my ($url) = @_;
	# Strip scheme, drop port, sanitize host → foo.bar.com:8200 becomes foo-bar-com.
	my ($host) = $url =~ m{^\w+://([^/:]+)};
	return 'vault' unless $host;
	$host =~ tr/./-/;
	return $host;
}
# }}}

### Class Methods {{{

# create - create a new safe target and target it {{{
sub create {
	my ($class, $url, $name, %opts) = @_;

	my $default = $class->default(1);

	# Tri-state, with the older no_strongbox option still honoured.  Both
	# flags are safe to pass to either era of safe: each build ignores the
	# one naming its own default, since it omits the key for that state.
	my $strongbox = exists($opts{strongbox})    ? $opts{strongbox}
	              : exists($opts{no_strongbox}) ? ($opts{no_strongbox} ? 0 : 1)
	              : undef;

	# safe gets the whole URL, and the trace only where it points.
	my $shown = Genesis::traced_endpoint($url);
	my @cmd = ('safe', 'target', ($shown eq $url ? $url : {redact => $url, display => $shown}), $name);
	push(@cmd, '-k') if $opts{skip_verify};
	push(@cmd, '-n', $opts{namespace}) if $opts{namespace};
	push(@cmd, $strongbox ? '--strongbox' : '--no-strongbox')
		if defined($strongbox);
	# A target is a name and an address, and safe is handed no secret unless
	# the URL carries a username and password, which safe can quote back
	# when it fails.
	my $on_failure = $shown eq $url ? 'reveal' : 'conceal';
	my ($out,$rc,$err) = run(
		{on_success => 'reveal', on_failure => $on_failure, stderr => 0, env => {VAULT_ADDR => "", SAFE_TARGET => ""}},
		@cmd
	);
	run({output => 'reveal'}, 'safe','target',$default->{name}) if $default; # restore original system target if there was one
	bail(
		Genesis::failure_detail($on_failure, $out, $err),
		"Could not create new Safe target #C{%s} pointing at #M{%s}: safe exited %d (%s)",
		$name, $shown, $rc, Genesis::failure_kind($out, $err)
	) if $rc;
	my $vault = $class->new($url, $name, !$opts{skip_verify}, $opts{namespace}, $strongbox, $opts{mount});
	for (0..scalar(@all_vaults)-1) {
		if ($all_vaults[$_]->{name} eq $name) {
			$all_vaults[$_] = $vault;
			return $vault;
		}
	}
	push(@all_vaults, $vault);
	return $vault;
}

# }}}
# target - builder for vault based on locally available vaults {{{
sub target {
	my ($class, $target, %opts) = @_;

	# Non-interactive path lives on the parent so the naming stays
	# honest ("Service::Vault->target" = class-agnostic lookup).
	return $class->SUPER::target($target, %opts) if defined $target && length $target;

	# Interactive picker: Remote-specific.  All find calls below are
	# deliberately $class->find, i.e. Service::Vault::Remote::find,
	# which filters to Remote objects -- the user is choosing a
	# Remote to connect to.
	$opts{default_vault} ||= $class->default;

	die_unless_controlling_terminal
		"Cannot interactively select vault unless in a controlling terminal - terminating!";

	my $w = (sort {$b<=>$a} map {length($_->{name})} $class->find)[0];

	my (%uses, @labels, @choices);
	$uses{$_->{url}}++ for $class->find;
	for ($class->find) {
		next unless $uses{$_->{url}} == 1;
		push(@choices, $_->{url});
		push(@labels, [csprintf(
		"#%s{%-*.*s}   #R{%-10.10s} #%s{%s}",
		  $_->{name} eq $opts{default_vault}->{name} ? "G" : "-",
		     $w, $w, $_->{name},
		                  $_->{url} =~ /^https/ ? ($_->{verify} ? "" : "(noverify)") : "(insecure)",
		                             $_->{name} eq $opts{default_vault}->{name} ? "Y" : "-",
		                                Genesis::traced_endpoint($_->{url})
		),$_->{name}]);
	}

	my $msg = csprintf("#u{Select Vault:}\n");
	my @invalid_urls = grep {$uses{$_} > 1} keys(%uses);

	if (scalar(@invalid_urls)) {
		$msg .= csprintf("\n".
			"#Y{Note:} One or more vault targets have been omitted because they are alias for\n".
			"      the same URL, which is incompatible with Genesis's distributed model.\n".
			"      If you need one of the omitted targets, please ensure there is only one\n".
			"      target alias that uses its URL.\n");
	}

	bail("There are no valid vault targets found on this system.")
		unless scalar(@choices);

	my $url = prompt_for_choice(
		$msg,
		\@choices,
		$uses{$opts{default_vault}->{url}} == 1 ? $opts{default_vault}->{url} : undef,
		\@labels
	);

	# The picker fed us a URL known to come from a Remote target
	# (choices were built from $class->find above), so class-filtered
	# find is safe and correct here.
	my $vault = ($class->find(url => $url))[0];
	return $vault->connect_and_validate();
}

# }}}
# attach - builder for vault based on loaded environment {{{
sub attach {
	my ($class, %opts) = @_;

	for my $opt (keys %opts) {
		# Allow vault options to be specified by ENV variables.
		my $value = $opts{$opt};
		next unless defined $value;
		$opts{$opt} = $ENV{substr($value,1)} if substr($value,0,1) eq '$';
	}

	$opts{tls} = $opts{url} =~ /https:\/\// ? 1 : 0 if $opts{url} && !defined($opts{tls});

	my $url = delete($opts{url});
	my $alias = delete($opts{alias});
	my $allow_no_vault = $opts{no_vault};
	my $silent = $opts{silent};

	bail "No vault target specified"
		unless $url;
	# A target that fails the check can carry a credential, as userinfo, a
	# signed query, or a fragment, so it is named by its endpoint alone.
	bail(
		"Expecting vault target #C{%s} to be a url of the form ".
		"#C{http[s]://<host>[:<port>]}, with no userinfo, path, query, or fragment",
		Genesis::traced_endpoint($url)
	) unless Service::Vault::_target_is_url($url);

	# Strongbox is deliberately absent from the filter.  It selects a
	# seal-state sidecar, not a vault, so it must never be the reason a
	# target cannot be found -- it is reconciled below once a candidate is
	# in hand.
	my %filter = (url => $url);
	$filter{verify} = (($opts{tls} && $opts{verify}) ? 1 : 0) if $opts{tls};
	$filter{namespace} = $opts{namespace} if defined($opts{namespace});

	my @targets = Service::Vault->find(%filter);
	if (scalar(@targets) <1) {
		my @close_targets = Service::Vault->find(url => $filter{url});
		if (@close_targets) {
			my $msg = "Could not find matching safe target, but the following are similar:\n";
			for my $target (@close_targets) {
				$msg .= "\nAlias:     '$target->{name}'\n";
				for my $property (qw/url namespace strongbox verify/) { # TODO: support name and mount in filter
					my $have = $target->{$property};
					$msg .= sprintf("%-11s'%s'", ucfirst($property.":"), defined($have) ? $have : '');
					# Only properties actually filtered on have an expectation
					# to report; the rest are context.  Comparing them all was
					# warning on undef and claiming an expected value of ''.
					$msg .= sprintf(" (expected '%s')", $filter{$property})
						if exists($filter{$property})
						&& (!defined($have) || $have ne $filter{$property});
					$msg .= "\n";
				}
			}
			bail $msg."\nAlter your ~/.saferc or .genesis/config to match, or add a matching target.\n";
		} else {
			return if $allow_no_vault;
			if (_has_env_creds()) {
				# .saferc has no matching target, but the deployment's secrets
				# provider is authoritative, so auto-provision from the caller's
				# URL+opts. Gated on env creds so authenticate() will succeed on
				# the connect_and_validate() call below.
				my $name = $alias || _derive_target_name($url);
				$class->create(
					$url, $name,
					skip_verify  => (defined($opts{verify}) ? !$opts{verify} : 0),
					namespace    => $opts{namespace},
					# Passed through as-is: undef means the deployment did not
					# record a strongbox setting, and inventing one here would
					# stamp it onto a target that will outlive this command.
					strongbox    => $opts{strongbox},
				);
				@targets = Service::Vault->find(%filter);
			} else {
				# A vault this machine cannot reach (D163, D175).
				bail {exitcode => Genesis::Exit::UNAVAILABLE},
						 "Safe target for #M{%s} not found.  Please run\n\n".
						 "  #G{safe target <name> \"%s\"%s}\n\n".
						 "then authenticate against it using the correct auth method before ".
						 "re-attempting this command.",
						 $url, $url,($opts{verify}?"":" -k");
			}
		}
	}
	if (scalar(@targets) >1 && defined($opts{strongbox})) {
		# Strongbox no longer filters, but it can still tell two otherwise
		# identical targets apart.  Narrowing only when it leaves something
		# behind keeps it a tie-breaker rather than an exclusion.
		my @stated = grep {
			defined($_->{strongbox}) && $_->{strongbox} == ($opts{strongbox} ? 1 : 0)
		} @targets;
		@targets = @stated if @stated;
	}
	if (scalar(@targets) >1) {
		my ($named_target) = grep {$_->name eq $alias} @targets;
		if ($named_target) {
			@targets = ($named_target)
		} else {
			bail(
				"Multiple safe targets found for #M{%s}:\n%s\n".
				"\n".
				"Your ~/.saferc file cannot have more than one target for the given ".
				"url, namespace and insecure combination.  If you don't, it ".
				"may be that your selected secrets provider is out of date - please ".
				"rerun #G{genesis sp -i}\n".
				"\n".
				"Please remove any duplicate targets before re-attempting this command.",
				$url, join("", map {" - #C{$_->name}\n"} @targets)
			);
		}
	}
	_reconcile_strongbox($targets[0], $opts{strongbox});
	return $targets[0]->connect_and_validate($opts{silent});
}

# }}}
# _reconcile_strongbox - compare a repository's recorded strongbox to the target's {{{
sub _reconcile_strongbox {
	my ($vault, $wanted) = @_;
	return unless defined($wanted);

	my $stated = $vault->strongbox;

	# ~/.saferc says nothing, which is what every target written by a safe
	# older than v1.20.0 with Strongbox on looks like.  safe will not use
	# Strongbox until the target says so, and the operator has no other way
	# to find that out -- `safe unseal` would quietly reach one node.
	unless (defined($stated)) {
		warning(
			"This deployment records Strongbox as #C{%s} for #C{%s}, but the safe ".
			"target does not state it, so safe will not use Strongbox for this ".
			"vault -- seal status and #C{safe unseal} will only see the targeted ".
			"node, not the rest of the cluster.\n".
			"Run #G{safe target %s--strongbox %s %s} to record it.",
			$wanted ? 'enabled' : 'disabled', $vault->name,
			$vault->verify ? '' : '-k ', $vault->endpoint, $vault->name
		) if $wanted;
		return;
	}

	# Both sides made a statement and they contradict each other.  Unlike
	# silence, that is a genuine conflict worth stopping for.
	bail(
		"Strongbox setting for #C{%s} disagrees: this deployment records it as ".
		"#C{%s}, while #M{~/.saferc} states #C{%s}.\n\n".
		"Strongbox does not affect which secrets are readable, but the two ".
		"must agree. Reconcile them with #G{safe target %s%s %s %s}, or by ".
		"updating the deployment's secrets provider.",
		$vault->name,
		$wanted ? 'enabled' : 'disabled',
		$stated ? 'enabled' : 'disabled',
		$vault->verify ? '' : '-k ',
		$wanted ? '--strongbox' : '--no-strongbox',
		$vault->endpoint, $vault->name
	) if ($stated ? 1 : 0) != ($wanted ? 1 : 0);

	return;
}

# }}}
# rebind - inherited from Service::Vault (see that class's rebind
# docstring).  Legacy callers of Service::Vault::Remote->rebind()
# continue to work via inheritance; new code should use
# Service::Vault->rebind() to make the class-agnostic intent
# explicit.

# }}}
# find - return vaults that match filter (defaults to all) {{{
sub find {
	my ($class, %filter) = @_;
	return grep {ref($_) eq $class} $class->SUPER::find(%filter);
}

# }}}

### Instance Methods {{{

# connect_and_validate - connect to the vault and validate that its connected {{{
sub connect_and_validate {
	my ($self, $silent) = @_;
	unless ($self->is_current) {
		my $log_id = info({pending => 1, delay => 2000 }, # don't show for 2 seconds (NYI)
			"\n#yi{Verifying availability of vault '%s' (%s)...}",
			$self->name, $self->endpoint
		) unless in_callback || under_test || $silent;
		my $status = $self->status;
		if ($status eq 'unauthenticated') {
			$self->authenticate;
			$status = $self->initialized ? 'ok' : 'uninitialized';
		}
		# TODO: support delayed output:
		#   Implement delay flag to logs
		#   - Print logs after delay specified
		#   - cancel_delayed_log(log_id) clear logs before delay expires by log_id
		#   - have has_been_logged(log_id) for checking
		#   - clear_delay(log_id) clears delay and logs entry
		#
		#   Issues: Perl can only handle one timeout (via alarm) at the same time
		#   - see https://metacpan.org/pod/Time::Out
		#
		#  As it applies here:
		#    if the $log_id hasn't been logged, cancel it and move on if ok, print
		#    it immediately and add bad status
		#    if it has been logged, just do what it currently does
		#
		#  Motive:  Don't print out the vault test if it quickly comes back, but
		#  if it takes a long time, let user's know what its trying to do...
		#
		info ("#%s{%s}", $status eq "ok"?"G":"R", $status)
			unless in_callback || under_test || $silent;
		debug "Vault status: $status";
		bail("Could not connect to vault%s",
			(in_callback || under_test || $silent) ? sprintf(" '%s' (%s): status is %s)", $self->name, $self->endpoint,$status):""
		) unless $status eq "ok";
	}
	return $self->set_as_current;
}

# }}}
# authenticate - attempt to log in with credentials available in environment variables {{{
sub authenticate {
	my $self = shift;
	my $ref = $self->ref();

	return $self->_on_auth_success if $self->authenticated;
	my %failed;
	for my $auth (@AUTH_TYPES) {
		my @vars = @{$auth->{vars}};
		if (scalar(grep {$ENV{$_}} @vars) == scalar(@vars)) {
			debug "Attempting to authenticate with $auth->{label} to #M{$ref} vault";
			# safe is handed the credentials on its input, so what it says
			# of a login that failed is concealed.
			my ($out, $rc) = $self->query(
				{on_success => 'reveal', on_failure => 'conceal'},
				'safe auth ${1} < <(echo "$2")', $auth->{method}, {redact => join("\n", map {$ENV{$_}} @vars)}
			);
			return $self->_on_auth_success if $self->authenticated;
			debug "Authentication with $auth->{label} to #M{$ref} vault failed!";
			$failed{$auth->{method}} = 1;
		}
	}

	# Last chance, check if we're already authenticated; otherwise fall
	# through to the interactive ladder.  This also forces an update to
	# the token, so we don't have to explicitly do that here.
	return $self->_on_auth_success if $self->authenticated;

	# Interactive fallback: only when a real operator can answer.
	if ($self->_interactive_auth_available) {
		if ($self->_authenticate_interactively) {
			return $self->_on_auth_success if $self->authenticated;
		}
	}

	# Bail with a message that distinguishes "session expired" from
	# "you have not authenticated yet".  The __renewer_armed_at marker
	# is set by start_token_renewer() on success, so its presence
	# tells us we had a working renewable session earlier.
	my $had_session = defined $self->{__renewer_armed_at};
	my $heading = $had_session
		? "Your vault session at #M{$ref} has expired and could not be renewed."
		: "Could not successfully authenticate against #M{$ref} vault with #C{safe}.";
	my $verb = $had_session ? 're-authenticate' : 'authenticate';

	bail(
		"%s\n\nGenesis can automatically %s with #C{safe} in the following ways:\n%s",
		$heading,
		$verb,
		join("", map {
			my $a=$_;
			sprintf(
				"        - #G{%s}, supplied by %s%s\n",
				$a->{label},
				join(' and ', map {"#y{\$$_}"} @{$a->{vars}}),
				($failed{$a->{method}}) ? " #R{[present, but failed]}" : ""
			)
		} @AUTH_TYPES)
	);
}

# }}}
# _on_auth_success - common return path for a successful authenticate() {{{
sub _on_auth_success {
	my ($self) = @_;
	$self->start_token_renewer;
	return $self;
}

# }}}
# DESTROY - reap any running token renewer when the vault goes out of scope {{{
sub DESTROY {
	my ($self) = @_;
	# Runs in global destruction, after END has settled the exit status,
	# which the reap's waitpid would otherwise overwrite.
	local ($?, $!, $@);
	$self->stop_token_renewer;
	return;
}

# }}}
# renewer_pid - accessor for the background renewer child's PID {{{
sub renewer_pid {
	return $_[0]->{__renewer_pid};
}

# }}}
# start_token_renewer - fork a child that keeps the vault token alive {{{
sub start_token_renewer {
	my ($self) = @_;

	# Reap any prior renewer first.
	$self->stop_token_renewer if $self->renewer_pid;

	# token_info() can die (read_json_from bails on malformed/empty
	# response, network error, etc.).  Treat any failure as "no
	# renewer", failing closed so authenticate() never crashes when the
	# vault is unreachable or returning garbage.
	my $info = eval { $self->token_info() };
	return undef unless $self->_token_renewal_available($info);

	my $parent_pid = $$;
	my $pid = fork();
	return undef unless defined $pid;

	if ($pid == 0) {
		# CHILD: never `exit`, never `die` uncaught, POSIX::_exit only.
		Genesis::init_forked_child();
		my $rc = eval {
			$self->_run_renewer_loop(
				parent_pid => $parent_pid,
				ttl        => $info->{data}{ttl},
				sleep_fn   => sub { sleep $_[0] },
				kill_fn    => sub {
					# Reparented to init means the original parent is
					# definitively gone, independent of PID reuse.
					return 0 if getppid() == 1;
					return kill 0 => $_[0];
				},
				query_fn   => sub { $self->query(@_) },
				info_fn    => sub { $self->token_info },
			);
		};
		# On die ($@ set, $rc undef): exit non-zero rather than letting
		# Perl's normal exit machinery run END blocks.
		POSIX::_exit(defined($rc) ? $rc : 2);
	}

	$self->{__renewer_pid} = $pid;
	# Marker that this session had a working, renewable token at some
	# point.  Consumed by authenticate()'s bail message to distinguish
	# "your session expired" from "you have not authenticated yet".
	$self->{__renewer_armed_at} = time;
	return $pid;
}

# }}}
# stop_token_renewer - signal and reap the background renewer child {{{
sub stop_token_renewer {
	my ($self) = @_;
	my $pid = delete $self->{__renewer_pid};
	return unless $pid;
	local $?; # the reap's status is not the caller's

	kill 'TERM', $pid;

	my $reaped = 0;
	for (1..20) {
		$reaped = waitpid($pid, POSIX::WNOHANG());
		last if $reaped;        # >0 = reaped, -1 = no such child (race)
		select(undef, undef, undef, 0.1);
	}
	if ($reaped <= 0) {
		# Child ignored TERM or is stuck.  KILL is uninterceptible.
		kill 'KILL', $pid;
		waitpid($pid, 0);
	}
	return;
}

# }}}
# _run_renewer_loop - testable renewer loop body {{{
sub _run_renewer_loop {
	my ($self, %opts) = @_;
	my $parent_pid = $opts{parent_pid};
	my $ttl        = $opts{ttl};
	my $sleep_fn   = $opts{sleep_fn};
	my $kill_fn    = $opts{kill_fn};
	my $query_fn   = $opts{query_fn};
	my $info_fn    = $opts{info_fn};

	while (1) {
		my $sleep_for = $ttl >= 120 ? int($ttl / 2) : 60;
		$sleep_fn->($sleep_for);

		return 0 unless $kill_fn->($parent_pid);

		# A renewal prints the token, and is handed no secret as an argument.
		my ($out, $rc, $err) = $query_fn->(
			{on_success => 'conceal', on_failure => 'reveal'}, 'vault', 'token', 'renew'
		);
		return 1 if $rc != 0;

		my $info = $info_fn->();
		return 0 unless $self->_token_renewal_available($info);
		$ttl = $info->{data}{ttl};
	}
}

# }}}
# _authenticate_interactively - prompt-driven re-auth flow {{{
sub _authenticate_interactively {
	my ($self) = @_;
	my $ref = $self->ref;

	my $methods = [
		{ value => 'approle',
		  label => 'AppRole (role-id / secret-id)',
		  fields => [
		  	{ prompt => 'Role ID',   hide => 0 },
		  	{ prompt => 'Secret ID', hide => 1 },
		  ],
		},
		{ value => 'token',
		  label => 'Vault Token (paste a token)',
		  fields => [
		  	{ prompt => 'Vault Token', hide => 1 },
		  ],
		},
		{ value => 'userpass',
		  label => 'Username / Password',
		  fields => [
		  	{ prompt => 'Username', hide => 0 },
		  	{ prompt => 'Password', hide => 1 },
		  ],
		},
		{ value => 'github',
		  label => 'GitHub Personal Access Token',
		  fields => [
		  	{ prompt => 'GitHub Personal Access Token', hide => 1 },
		  ],
		},
	];

	my @choices = (
		(map { {value => $_->{value}, label => $_->{label}} } @$methods),
		{value => 'abort', label => 'Abort'},
	);

	my $choice = new_prompt_for_choice(
		header => "Re-authenticate to vault $ref:",
		description => "method",
		choices => \@choices,
	);
	return 0 if !defined($choice) || $choice eq 'abort';

	my ($spec) = grep { $_->{value} eq $choice } @$methods;
	return 0 unless $spec;

	my @creds;
	for my $field (@{$spec->{fields}}) {
		my $value = $field->{hide}
			? prompt_for_password($field->{prompt})
			: prompt_for_line(undef, $field->{prompt}, undef, undef, undef);
		return 0 unless defined($value) && $value ne '';
		Genesis::Log::register_secret($value, 'vault-auth-credential') if $field->{hide};
		push @creds, $value;
	}

	my ($out, $rc) = $self->query(
		{on_success => 'reveal', on_failure => 'conceal'},
		'safe auth ${1} < <(echo "$2")',
		$spec->{value},
		{redact => join("\n", @creds)},
	);
	return 0 if $rc;

	return $self->authenticated ? 1 : 0;
}

# }}}
# _interactive_auth_available - pure: can we prompt the operator? {{{
sub _interactive_auth_available {
	return 0 unless in_controlling_terminal();
	return 0 if in_callback();
	return 0 if envset('QUIET');
	return 0 if envset('GENESIS_NONINTERACTIVE');
	return 0 if under_test();
	return 1;
}

# }}}
# _token_renewal_available - pure: does this token support background renewal? {{{
sub _token_renewal_available {
	my ($self, $info) = @_;
	return 0 unless $info && ref($info) eq 'HASH';
	my $data = $info->{data} or return 0;
	return 0 unless $data->{renewable};
	my $ttl = $data->{ttl};
	return 0 unless defined($ttl) && $ttl =~ /^\d+$/ && $ttl > 0;
	return 1;
}

# }}}
# }}}

1;
# vim: fdm=marker:foldlevel=1:noet
