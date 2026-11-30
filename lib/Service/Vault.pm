package Service::Vault;
use strict;
use warnings;

use Genesis;
use Genesis::State;
use Genesis::Term qw/csprintf/;

use Genesis::UI;
use JSON::PP qw/decode_json encode_json/;
use List::Util qw/min max/;
use POSIX ();
use Time::HiRes qw/gettimeofday/;
use UUID::Tiny ();

### Class Variables {{{
my (@all_vaults, $default_vault, $current_vault);
# }}}

### Class Methods {{{

# new - raw instantiation of a vault object {{{
sub new {
	my ($class, $url, $name, $verify, $namespace, $strongbox, $mount) = @_;
	$mount =~ s#^/*(.*[^/])/*$#/$1/# if $mount;
	return bless({
			url       => $url,
			name      => $name,
			verify    => $verify ? 1 : 0, # Cleans out JSON::Boolean types
			namespace => $namespace || '',
			# Tri-state: undef means no safe target ever stated it.  Coercing
			# to true here is what made safe's old default indistinguishable
			# from a deliberate choice -- see strongbox_intent below.
			strongbox => defined($strongbox) ? ($strongbox ? 1 : 0) : undef,
			mount     => $mount || '/secret/',
			id        => sprintf("%s-%06d",$name,rand(1000000))
		}, $class);
}

# }}}
# create - return all vaults known to safe {{{
sub create {
  my $class = shift;
  bug 'Cannot directly instantiate a Genesis::Vault - use a derived class'
    if $class eq __PACKAGE__;
	# FIXME:  Should subclasses call this to add a created vault to the @all_vaults class property?
  bug "Expected $class to provide 'create' method, but it did not (or called SUPER)"
    if $class eq __PACKAGE__;
}

# }}}
# strongbox_intent - what ~/.saferc states about a target, if anything {{{
sub strongbox_intent {
	my ($alias) = @_;
	return undef unless defined $alias;

	# safe locates its rc at $HOME/.saferc in every version that has ever
	# shipped, with no environment override, so this needs no discovery.
	my $rc = ($ENV{HOME} // '') . '/.saferc';
	return undef unless -f $rc;

	# The file belongs to safe.  An unreadable or unparseable one says
	# nothing about intent, and must not take down a command over a flag
	# that only affects seal-state reporting.
	my $config = eval {load_yaml_file($rc)};
	return undef unless ref($config) eq 'HASH';

	my $target = ($config->{vaults} // {})->{$alias};
	return undef unless ref($target) eq 'HASH';

	# Two keys, two eras.  v1.20.0+ writes `strongbox` and omits it when
	# off; v1.4.0 through v1.10.0 wrote `no_strongbox` and omitted it when
	# on.  Absence therefore means opposite things depending on who wrote
	# the file, which is why neither key present has to stay undef rather
	# than pick a side.  `strongbox` wins when both appear: safe's own
	# migration rewrites the legacy key into it, so it is the newer intent.
	return $target->{strongbox} ? 1 : 0 if exists $target->{strongbox};
	return $target->{no_strongbox} ? 0 : 1 if exists $target->{no_strongbox};
	return undef;
}

# }}}
# all_vaults - return all vaults known to safe {{{
sub all_vaults {
	my @available_vaults;
	my @targets = sort {$a->{name} cmp $b->{name}} @{
		read_json_from(run({output => 'reveal', env => {VAULT_ADDR => undef, SAFE_TARGET => undef}}, "safe targets --json"))
	};
	require Service::Vault::Local;
	require Service::Vault::Remote;
	for (@targets) {
		if (Service::Vault::Local->valid_local_vault($_->{name})) {
			push @available_vaults, (
				Service::Vault::Local->rebind($_->{name})
				|| Service::Vault::Local->create($_->{name})
			);
		} else {
			# strongbox comes from the rc rather than from this listing:
			# safe reports the conclusion its own default produced, which
			# cannot distinguish an unstated flag from a disabled one.
			push @available_vaults, Service::Vault::Remote->new(
				$_->{url}, $_->{name}, $_->{verify}, $_->{namespace},
				strongbox_intent($_->{name}), $_->{mount}
			)
		}
	}
	return @available_vaults;
}

# }}}
# find - return vaults that match filter (defaults to all) {{{
sub find {
	my ($class, %filter) = @_;

	@all_vaults = all_vaults() unless @all_vaults; #TODO: is it that important to cache this?  Does it save much time?
	my @matches = @all_vaults;
	for my $quality (keys %filter) {
		@matches = grep {$_->{$quality} eq $filter{$quality}} @matches;
	}
	return @matches;
}

# }}}
# find_by_target - return all vaults matching url associated with specified target alias or url {{{
sub find_by_target {
	my ($class, $target) = @_;
	my ($url, @aliases) = _get_targets($target);
	return map {$class->find(name => $_)} @aliases;
}

# }}}
# default - return the default vault (targeted by system) {{{
sub default {
	my ($class,$refresh) = @_;
	unless ($default_vault && !$refresh) {
		my $json = read_json_from(run({output => 'reveal', env => {VAULT_ADDR => "", SAFE_TARGET => ""}},"safe target --json"));
		$default_vault = (Service::Vault->find(name => $json->{name}))[0];
	}
	return $default_vault;
}

# }}}
# target - resolve an alias or URL to a vault and connect_and_validate {{{
sub target {
	my ($class, $target, %opts) = @_;
	bail "Service::Vault->target requires an alias or url (use ".
		"Service::Vault::Remote->target for interactive selection)"
		unless defined $target && length $target;

	my ($url, @targets) = _get_targets($target);
	bail "Safe target \"#M{%s}\" not found.  Please create it".
		 "and authorize against it before re-attempting this command.",
		 $target
		if scalar(@targets) < 1;
	bail "Multiple safe targets use url #M{%s}:\n%s\n".
		 "\n".
		 "Your ~/.saferc file cannot have more than one target for the ".
		 "given url.  Please remove any duplicate targets before ".
		 "re-attempting this command.",
		 $url, join("", map {" - #C{$_}\n"} @targets)
		if scalar(@targets) > 1;

	# Deliberate: Service::Vault->find here, not $class->find.  The
	# resolved URL may point at a Local vault; a subclass override
	# like Service::Vault::Remote::find would silently drop it.
	# Matches the class-agnostic lookup pattern already used by
	# Service::Vault::Remote::attach.
	my $vault = (Service::Vault->find(url => $url))[0];
	return $vault->connect_and_validate();
}

# }}}
# set_default - set the default vault (targeted by system) {{{
sub set_default {
	my ($class, $vault) = @_;
	my ($out, $rc, $err) = run({output => 'reveal', env => {VAULT_ADDR => "", SAFE_TARGET => ""}},"safe", "target", $vault->name);
	bail(
		Genesis::failure_detail('reveal', $out, $err),
		"Could not set default vault to #C{%s}: safe exited %d (%s)",
		$vault->name, $rc, Genesis::failure_kind($out, $err)
	) unless $rc == 0;
	return $vault;
}
# }}}
# current - return the last vault returned by attach, target, or rebind {{{
sub current {
	return $current_vault
}

# }}}
# clear_all - clear all cached data {{{
sub clear_all {
	for (@all_vaults) {
		delete($_->{_env});
	}
	@all_vaults=();
	$default_vault=undef;
	$current_vault=undef;
	return $_[0]; # chaining Service::Vault
}
# }}}
# find_single_match_or_bail - error out if there are duplicate vaults for a url {{{
sub find_single_match_or_bail {

	my ($class, $url, $current) = @_;
	my @matches =  $class->find(url => $url);

	bail(
		"\nMore than one target is specified for URL '%s'\n".
		"Please edit your ~/.saferc, and remove all but one of these:\n".
		"  - %s\n".
		"(or alter the URLs to be unique)",
		$url, join("\n  - ", map {
			$_->name eq ($current||'') ? "#G{".$_->name." (current)}" : "#y{".$_->name."}"
		} @matches)
	) if scalar(@matches) > 1;
	return $matches[0]
}

# }}}
# rebind - callback-context vault lookup by URL or legacy name {{{
sub rebind {
	my ($class) = @_;

	bail("Cannot rebind to vault in callback due to missing environment variables!")
		unless $ENV{GENESIS_TARGET_VAULT};

	my $vault;
	if (is_valid_uri($ENV{GENESIS_TARGET_VAULT})) {
		# URL form: class-agnostic lookup -- accepts whatever
		# vault kind sits at this URL in .saferc.
		$vault = ($class->find(url => $ENV{GENESIS_TARGET_VAULT}))[0];
		bail(
			"Cannot rebind to vault at address '%s' - not found in .saferc",
			Genesis::traced_endpoint($ENV{GENESIS_TARGET_VAULT})
		) unless $vault;
		trace "Rebinding to %s: matches %s",
			Genesis::traced_endpoint($ENV{GENESIS_TARGET_VAULT}), $vault->{name} || "<unnamed>";
	} else {
		# Legacy named-target path: match against the default vault.
		my $default = $class->default;
		if ($default && $ENV{GENESIS_TARGET_VAULT} eq $default->{name}) {
			$vault = $default->ref_by_name();
			trace "Rebinding to default vault `$ENV{GENESIS_TARGET_VAULT}` (legacy mode)";
		}
	}
	return unless $vault;
	return $vault->set_as_current;
}

# }}}
# bare_target_name - the safe target name an input names, if it is one {{{
sub bare_target_name {
	my ($class, $input) = @_;
	# A single token with no URL scheme can never be a working descriptor,
	# because a descriptor needs its URL, so taking it as a target name
	# shadows no descriptor.  Clause keywords, colons and slashes are all
	# legal in a target name.
	my $name = $input // '';
	$name =~ s/^\s+|\s+$//g;
	return undef unless $name =~ /^\S+$/ && $name !~ m{^[a-z][a-z0-9+.-]*://}i;
	return $name;
}

# }}}
# get_vault_from_descriptor - find unique vault from vault descriptor, or bail {{{
sub get_vault_from_descriptor {
	my ($class, $descriptor, $source, %opts) = @_;
	require Service::Vault::Remote;

	my $name = $opts{target_name} ? $class->bare_target_name($descriptor) : undef;
	if (defined($name)) {
		my ($target) = Service::Vault->find(name => $name);
		bail(
			"Safe target '#M{%s}' given by the #G{%s} was not found.\n".
			"Run #G{safe targets} to list the known targets, or give a vault descriptor:\n".
			"  http#Cu{s}://<domain-or-ip>#Cu{:<port>}#Cu{/<namespace>} #Cu{as <alias>} #Cu{[no-]verify} #Cu{[no-]strongbox}%s",
			$name, $source || 'genesis.vault',
			$name =~ /^(no-)?(verify|strongbox)$/
				? "\n'$name' is also a descriptor clause, but a descriptor needs a URL."
				: ''
		) unless $target;
		# Genesis hands a vault to safe, and to hooks, by URL, and safe will
		# not pick between targets that share one.
		my @shared = grep {$_->name ne $target->name} Service::Vault->find(url => $target->url);
		bail(
			"Safe target '#M{%s}' shares its URL #M{%s} with %s.\n".
			"Genesis needs one safe target per URL, because it hands the vault to ".
			"safe by URL.  Remove the other targets for that URL from ~/.saferc, ".
			"or point them elsewhere, before re-attempting this command.",
			$target->name, $target->endpoint, join(', ', map {$_->name} @shared)
		) if @shared;
		# The name already picked exactly one target, so it is used as is.
		# attach would only look it up again, by fields it reads a leading
		# '$' in as an environment variable, which a target name may start
		# with.
		return $target->connect_and_validate();
	}

	my $details = $class->parse_vault_descriptor($descriptor, $source);
	return Service::Vault::Remote->attach(
		url       => $details->{url},
		alias     => $details->{alias},
		tls       => $details->{tls},
		verify    => $details->{verify},
		namespace => $details->{namespace} // '',
		strongbox => $details->{strongbox},
	);
}

# }}}
# parse_vault_descriptor - Get all the components of the genesis.vault {{{
sub parse_vault_descriptor {
	my ($class, $vault_info, $source) = @_;
	$source ||= 'genesis.vault';
	# strongbox stays undef until a clause says otherwise: a descriptor that
	# omits it has stated nothing, and build_descriptor omits it for both
	# unstated and enabled.  Defaulting to 1 here turned every such env into
	# one that had asked for Strongbox.
	my ($url, $verify, $alias, $namespace, $strongbox, $tls, $domain, $port);
	# The alias may be the last thing in the descriptor, so the trailing
	# separator has to be optional -- requiring it left 'as' and the alias
	# behind as clauses and killed the parse.
	$vault_info =~ s/\s+as\s+(\S+)(?:\s|$)/ / and $alias = $1;
	for my $clause (split(' ',$vault_info)) {
		if ($clause =~ /^(no-)?strongbox$/) {
			$strongbox = $1 ? 0 : 1;
		} elsif ($clause =~ /^(no-)?verify/) {
			$verify = $1 ? 0 : 1;
		} elsif ($clause =~ /^(http(s)?:\/\/([^:\/]*)(?::([0-9]+))?)(?:\/(.*))?$/) {
			$url = $1;
			$tls = ($2 // '') eq 's' ? 1 : 0;
			$domain = $3;
			$port = $4;
			$namespace = $5;
		} else {
			$ENV{GENESIS_TRACE}=1;
			dump_stack();
			bail(
				"Unknown clause in #G{$source}: '#Y{$clause}'\n".
				"Expected http#Cu{s}://<domain-or-ip>#Cu{:<port>}#Cu{/<namespace>} #Cu{as <alias>} #Cu{[no-]verify} #Cu{[no-]strongbox}\n".
				"#i{Values in }#Cui{cyan}#i{ are optional}"
			)
		}
	}
	bail(
		"Missing connect clause in #G{$source}\n".
		"Expected http#Cu{s}://<domain-or-ip>#Cu{:<port>}#Cu{/<namespace>} #Cu{as <alias>} #Cu{[no-]verify} #Cu{[no-]strongbox}\n".
		"#i{Values in }#Cui{cyan}#i{ are optional}"
	) unless $url;
	$verify = $tls unless defined($verify);

	return wantarray ? (
		$url, $verify, $namespace, $alias, $strongbox
	) : {
		url => $url,
		verify => $verify,
		alias => $alias,
		namespace => $namespace,
		strongbox => $strongbox,
		tls => $tls,
		domain => $domain,
		port => $port
	};
}

# }}}
# TODO: Validate dependencies with output that is compatible wth
# Genesis::Command::check_reqs
# }}}

### Instance Methods {{{

# public accessors: url, name, port, verify, namespace, strongbox, tls {{{
sub url {
	$_[0]->{url};
}

# endpoint - the URL as a message may show it: its scheme, host, and port.
# A target URL can carry a username and password, so no diagnostic, prompt,
# or suggested command quotes the URL itself.
sub endpoint {
	Genesis::traced_endpoint($_[0]->{url});
}

sub name {
	$_[0]->{name};
}

# undef for urls that rely on the scheme's default port -- callers that care
# about the port are local vaults, which always carry an explicit one.
sub port {
	$_[0]->{url} =~ m{^\w+://[^/:]+:(\d+)} ? $1 : undef;
}

sub verify {
	$_[0]->{verify};
}

sub namespace {
	$_[0]->{namespace};
}

sub strongbox {
	$_[0]->{strongbox};
}

sub tls {
	$_[0]->{url} =~ "^https://";
}

#}}}
# connect_and_validate - connect to the vault and validate that its connected {{{
sub connect_and_validate {
	bug(
		"Expected %s to provide 'connect_and_validate' method, but it did not (or called SUPER)",
		ref($_[0])
	);
	# FIXME:  Should subclasses call this to set object as current?
}

# }}}
# authenticate - attempt to log in with credentials available in environment variables {{{
sub authenticate {
	bug(
		"Expected %s to provide 'authenticate' method, but it did not (or called SUPER)",
		ref($_[0])
	);
}

# }}}
# authenticated - returns true if authenticated {{{
sub authenticated {
	my $self = shift;
	delete($self->{_env}); # Force a fresh token retrieval
	return unless $self->token;
	my ($auth,$rc,$err) = read_json_from($self->query({output => 'reveal', stderr => '/dev/null'},'safe auth status --json'));
	return $rc == 0 && $auth->{valid};
}

# }}}
# initialized - returns true if initialized for Genesis {{{
sub initialized {
	my $self = shift;
	my $secrets_mount = $ENV{GENESIS_SECRETS_MOUNT} || $self->{mount};
	# A probe, not a read: whether this vault answers for a handshake at all
	# is the question, so a check that fails is the answer no, and has, which
	# raises on one, is not what is asked.
	my $probe = sub {$self->query({output => 'reveal', passfail => 1}, 'exists', $_[0] =~ s/\/{2,}/\//gr)};
	$probe->($secrets_mount.'handshake') || ($secrets_mount ne '/secret/' && $probe->('/secret/handshake'))
}

# }}}
# query - make safe calls against this vault {{{
sub query {
	my $self = shift;
	my $opts = ref($_[0]) eq "HASH" ? shift : {};
	my @cmd = _redact_set_values(_split_safe_set_string(@_));

	# What safe prints can be any secret in vault, so a query is private
	# unless its caller asks for output or stderr to be traced.  A command
	# string _split_safe_set_string could not split is kept out whole.
	if (!ref($cmd[0]) && $cmd[0] =~ /^\s*safe\s+(?:\S+\s+)*?set\s/ && $cmd[0] =~ /=/) {
		$opts->{redact} = 1;
	}
	# Commands such as `safe vault write` and `safe vault login` take
	# credentials as arguments, so only the arguments of commands that
	# name paths and keys are traced as they are.
	@cmd = _private_query_args($opts, @cmd);
	unshift(@cmd, 'safe') unless $cmd[0] eq 'safe' || $cmd[0] =~ /^safe /;
	$opts->{env} ||= {};
	$opts->{env}{DEBUG} = ""; # safe DEBUG is disruptive
	$opts->{env}{SAFE_TARGET} = $self->ref unless defined($opts->{env}{SAFE_TARGET});
	$opts->{stderr} = 0 unless defined($opts->{stderr});
	return run($opts, @cmd);
}

# }}}
# _private_query_args - wrap the arguments a safe command can take credentials in {{{
#
# The arguments of safe's commands that name paths, keys, and sizes are
# traced as they are, and `set` values have already been wrapped.  Every
# other command's arguments are judged by the place each stands in, never
# by how it is spelled, since a credential can be spelled like a command
# word or a flag.  A known command word is shown only in a command's place,
# and a known option only where an option can stand, with its value shown
# by length.  `vault write` and `vault kv put` keep the key of each
# key=value after the path, and `curl` keeps a known method and the path
# that follows it.  A word in an option's place that is not known may take
# the next word as its value, so it and every word after it in the command
# are shown by length.  Each command chained with -- is judged on its own.
# A command string that would show a hidden word is wrapped after its last
# shown word, or, as the program run() executes, redacted whole.
our %SAFE_PATH_COMMANDS = map {($_ => 1)} qw/
	get exists check paths keys tree ls delete rm export versions cp mv copy
	move gen ssh rsa dhparam uuid fmt x509 set ask prompt
/;
our %SAFE_OTHER_COMMANDS = map {($_ => 1)} qw/
	vault target targets auth login logout curl status version help init
	unseal seal env renew
/;
# vault's commands, with the subcommands of those that group them.
our %VAULT_COMMANDS = (
	(map {($_ => undef)} qw/status read write list delete login unseal seal version/),
	token   => {map {($_ => 1)} qw/lookup lookup-self create renew revoke capabilities/},
	policy  => {map {($_ => 1)} qw/list read write delete fmt/},
	secrets => {map {($_ => 1)} qw/enable disable list move tune/},
	kv      => {map {($_ => 1)} qw/get put patch list delete metadata enable-versioning/},
	auth    => {map {($_ => 1)} qw/enable disable list tune/},
);
our %VAULT_VALUE_OPTIONS = map {($_ => 1)} qw/
	-format -field -method -path -mount -namespace -address -ca-cert -ttl
	-type -description -version -policy
/;
our %VAULT_FLAG_OPTIONS = map {($_ => 1)} qw/
	-force -no-print -non-interactive -tls-skip-verify -detailed -recursive
/;
# The operands after the path of these vault commands are key=value pairs.
our %VAULT_KEY_VALUE = map {($_ => 1)} ('write', 'kv put', 'kv patch');
our %SAFE_AUTH_METHODS = map {($_ => 1)} qw/token ldap github okta userpass approle oidc/;
our %HTTP_METHODS = map {($_ => 1)} qw/GET HEAD POST PUT PATCH DELETE LIST/;
sub _private_query_args {
	my ($opts, @cmd) = @_;
	my ($sub, $vault_cmd, $grouped, $operands, $value_next, $opaque);
	my $reset = sub {
		($sub, $vault_cmd, $grouped, $operands, $value_next, $opaque) = (undef, undef, 0, 0, 0, 0);
	};
	$reset->();

	# 'show', 'hide', or the prefix of the word that may be shown.
	my $judge = sub {
		my ($word) = @_;
		unless (defined($sub)) {
			return 'show' if $word eq 'safe';
			$sub = $word;
			return 'show' if $SAFE_PATH_COMMANDS{$word} || $SAFE_OTHER_COMMANDS{$word};
			$opaque = 1;
			return 'hide';
		}
		return 'hide' if $opaque;
		return 'show' if $SAFE_PATH_COMMANDS{$sub};
		if ($value_next) {
			$value_next = 0;
			return 'hide';
		}
		if ($sub eq 'curl') {
			return 'show' if $word eq '--data-only';
			if ($word =~ /\A-/) {
				$opaque = 1;
				return 'hide';
			}
			$operands++;
			return 'show' if $operands == 1 && $HTTP_METHODS{$word};
			return 'show' if $operands == 2;
			return 'hide';
		}
		if ($sub eq 'auth') {
			return 'show' if ++$operands == 1 && $SAFE_AUTH_METHODS{$word};
			return 'hide';
		}
		return 'hide' unless $sub eq 'vault';

		if ($word =~ /\A(--?)([A-Za-z][\w-]*)(=?)/) {
			my ($dashes, $name, $eq) = ($1, "-$2", $3);
			if ($VAULT_VALUE_OPTIONS{$name}) {
				return "$dashes$2=" if $eq;
				$value_next = 1 if $word eq "$dashes$2";
				return 'show' if $value_next;
			} elsif ($VAULT_FLAG_OPTIONS{$name} && $word eq "$dashes$2") {
				return 'show';
			}
			$opaque = 1;
			return 'hide';
		}
		unless (defined($vault_cmd)) {
			$vault_cmd = exists($VAULT_COMMANDS{$word}) ? $word : '';
			return 'show' if $vault_cmd ne '';
			$opaque = 1;
			return 'hide';
		}
		if (ref($VAULT_COMMANDS{$vault_cmd}) && !$grouped) {
			$grouped = 1;
			if ($VAULT_COMMANDS{$vault_cmd}{$word}) {
				$vault_cmd .= " $word";
				return 'show';
			}
			$opaque = 1;
			return 'hide';
		}
		return $1 if ++$operands > 1 && $VAULT_KEY_VALUE{$vault_cmd} && $word =~ /\A([A-Za-z_][\w.-]*=)/;
		return 'hide';
	};

	my @args;
	for my $i (0..$#cmd) {
		my $arg = $cmd[$i];
		if (!defined($arg) || ref($arg)) {
			# A wrapped argument fills the place it stands in: an option's
			# value, or an operand.  In a command's place, what follows can
			# no longer be placed, so it is all wrapped.
			push @args, $arg;
			if ($value_next) {
				$value_next = 0;
			} elsif (!defined($sub) || ($sub eq 'vault' && !defined($vault_cmd))) {
				$opaque = 1;
			} else {
				$operands++;
			}
			next;
		}
		if ($arg eq '--') {
			push @args, $arg;
			$reset->();
			next;
		}
		my $program = $i == 0 && $arg =~ /\A\s*safe\s/;
		my @words = split(' ', $arg);
		if ($program && $arg =~ /\$\{?[\@0-9]/) {
			# A shell template from the code, whose values come in as
			# arguments: only its subcommand matters.
			$sub = $words[1];
			push @args, $arg;
			next;
		}
		if (@words == 1 && $arg !~ /\s/) {
			my $verdict = $judge->($arg);
			push @args, $verdict eq 'show' ? $arg
				: $verdict eq 'hide' ? {redact => $arg}
				: {redact => $arg, prefix => $verdict};
			next;
		}
		# A string of several words, such as 'vault write'.
		my @shown;
		my $hidden = 0;
		for my $word (@words) {
			my $verdict = $judge->($word);
			if ($verdict eq 'show' && !$hidden) {
				push @shown, $word;
			} else {
				$hidden = 1;
			}
		}
		if (!$hidden) {
			push @args, $arg;
		} elsif ($program) {
			$opts->{redact} = 1;
			push @args, $arg;
		} else {
			push @args, {redact => $arg, prefix => @shown ? join(' ', @shown).' ' : ''};
		}
	}
	return @args;
}

# }}}
# _redact_set_values - wrap the values of `safe set` pairs for the trace {{{
#
# Every value written with `safe set`, in any of the commands chained with
# `--`, goes to safe as data but to the trace as key=<redacted:N bytes>.
# All values are redacted, not just the ones that look secret: exodus data,
# generated secrets, and kit secrets all pass through here.
sub _redact_set_values {
	my @cmd = @_;
	my $sub = '';
	my $at_start = 1;
	for my $arg (@cmd) {
		next if ref($arg);
		if ($at_start) {
			# The subcommand is the first word, after any leading `safe`.
			my @words = split(/\s+/, $arg =~ s/^\s+//r);
			shift @words if @words && $words[0] eq 'safe';
			if (@words) {
				$sub = $words[0];
				$at_start = 0;
				# A string handed to safe as one argument, such as
				# 'set path key=value', keeps the words before its first
				# pair in view and the rest out.
				if ($sub eq 'set' && @words > 1 && $arg !~ /\A\s*safe\s/ && $arg =~ /\A(.*?\s)(?=\S*=)/s) {
					$arg = {redact => $arg, prefix => $1};
				}
			}
			next;
		}
		if ($arg eq '--') {
			$at_start = 1;
			$sub = '';
			next;
		}
		$arg = Genesis::redacted_arg($arg) if $sub eq 'set' && $arg =~ /=/;
	}
	return @cmd;
}

# }}}
# _split_safe_set_string - turn a 'safe set ...' command string into words {{{
#
# A first argument starting with `safe` is run as a shell command line, so
# any pair inside it would reach the trace as part of the command.  When
# that line runs `set` and holds nothing a shell would expand, it is split
# into words the way the shell would split it, so each pair becomes an
# argument _redact_set_values can wrap.  A line that could expand is left
# as it is, and query() keeps it out of the trace whole.
sub _split_safe_set_string {
	my @cmd = @_;
	return @cmd unless @cmd && defined($cmd[0]) && !ref($cmd[0]);
	return @cmd unless $cmd[0] =~ /^\s*safe\s+(?:\S+\s+)*?set\s/;
	return @cmd if $cmd[0] =~ /[\$`;&|<>(){}*?\[\]~!#\n]/;
	require Text::ParseWords;
	my @words = Text::ParseWords::shellwords($cmd[0]);
	return @cmd unless @words;
	return (@words, @cmd[1..$#cmd]);
}

# }}}
# _split_path_key - the path and key of a joined path:key, or the path alone {{{
#
# has, get and set read a key named in the path the same way: exactly one
# colon, with a path before it and a key after.  Any other shape is refused
# here, before safe is asked anything, since safe would read each its own
# way: an empty path, an empty key, or a split at the last of several colons.
sub _split_path_key {
	my ($method, $path) = @_;
	return ($path, undef) unless $path =~ /:/;
	return ($1, $2) if $path =~ /\A([^:]+):([^:]+)\z/;
	bail(
		"%s was given #C{%s}, which is not one path and one key: a joined ".
		"path:key takes exactly one colon, with a path before it and a key ".
		"after.%s",
		$method, $path,
		$method eq 'set' ? '' : "  For a path that holds a colon, pass the key as its own argument."
	);
}

# }}}
# get - get a key or all keys under for a given path {{{
sub get {
	my ($self, $path, $key) = @_;
	$path =~ s/\/{2,}/\//g; # Clean up any double slashes from joins
	if (defined($key)) {
		# The key is its own argument, so a colon in the path is part of
		# the path, and is escaped so that safe does not split there.
		$path =~ s/(?<!\\):/\\:/g;
	} else {
		($path, $key) = _split_path_key('get', $path);
	}
	# One strict whole-secret read serves both call forms, so a read that
	# did not finish raises, and only safe saying nothing is stored answers
	# as absent: undef for a key, an empty secret without one.  These callers
	# have always addressed a version with a trailing ^N, which stays theirs.
	my $secret = $self->read_flattened_secret($path, versioned => 1);
	return defined($secret) ? $secret->{$key} : undef if defined($key);
	return $secret // {};
}

# }}}
# get_path - get all the keys under a given path, including subpaths; a failed read dies and nothing stored is an empty tree {{{
sub get_path {
	my ($self, $path) = @_;
	# An outage read as an empty tree looks like a path with nothing in it,
	# which once let a pipeline pull control HEAD for a predecessor whose
	# history it could not read.  Only safe saying nothing is stored there
	# reads as empty.
	return $self->get_path_strict($path) // {};
}
# }}}
# get_path_strict - get_path, except a path with nothing stored comes back undef {{{
sub get_path_strict {
	my ($self, $path) = @_;
	$path =~ s{(^/*|/*$)}{}; # Trim preceeding and trailing / as safe doesn't honour it
	# When safe exited cleanly, only an unparseable payload is an error.
	my ($data,$rc,$err) = $self->export($path);
	if ($rc || $err) {
		my ($reason) = $rc ? read_failure($rc, $err) : ($err);
		return undef unless defined($reason);
		bail_read_failure($self->endpoint, $path, $reason, "export $path", $rc ? $err : undef);
	}
	# KV version 2 still lists a secret whose newest version was deleted or
	# destroyed, so safe exports it without a word and with nothing in it.
	# Nothing is stored there, which is undef here on either version.
	return undef if ref($data) eq 'HASH' && !CORE::keys(%$data);
	return $self->_unpack_path_export($path, $data);
}
# }}}
# read_failure - why a safe read did not finish, or the paths safe said hold nothing {{{
sub read_failure {
	my ($rc, $err) = @_;

	# safe names a path with nothing stored on stderr, and exits the same way
	# for it as for an unreachable or sealed vault.  A secret whose newest
	# version was deleted or destroyed has nothing to read either, and safe get
	# says which version that was.  A token that can list a path but not read
	# it gets the absent-secret line after a refusal, so a refusal anywhere in
	# the output means the path was not read.  The paths quoted in the absent
	# lines are left out of that scan, since an environment name can hold 403
	# or forbidden and is not a refusal.  safe exits 1 for every error it
	# reports, absence included (internal/cli/cli.go in safe), so any other
	# status means safe did not finish: a safe killed by a signal leaves 128
	# plus the signal, whether run notes the signal or the shell running safe
	# exits with it, and whatever it said about absent paths settles nothing.
	# What safe said can quote a value, so the reason is how safe ended and
	# the kind of failure it reported, never its words: those go to
	# bail_read_failure, which sends them on as the error's detail.
	my $reason = ($err // '') =~ s/\s+$//r;
	my @absent;
	my $others = $reason =~ s{
		no\s+secret\s+exists\s+at\s+path\s+`([^`]*)`
		| version\s+\d+\s+of\s+secret\s+`([^`]*)`\s+has\s+been\s+(?:deleted|destroyed)
	}{push(@absent, $1 // $2); ''}gerx;
	my $refused = $others =~ /\b403\b|permission denied|forbidden/i;
	return (undef, @absent) if ($rc // 0) == 1 && @absent && !$refused;
	return "safe was killed by signal $1" if $reason =~ /(?:^|\n)killed by signal (\d+)\z/;
	return sprintf("safe exited %d (%s)", $rc // 0, Genesis::failure_kind($reason))
		if length($reason);
	return sprintf("safe exited %d", $rc // 0);
}
# }}}
# bail_read_failure - stop on a read that safe did not finish, saying how to see why {{{
sub bail_read_failure {
	my ($url, $what, $reason, $command, $said) = @_;
	# A refusal and an outage stop a read alike, and are fixed by different
	# people in different ways, so each is said in its own words.  What safe
	# said that is neither gets the list of all three causes.  A read can
	# quote a value, so safe's own words are the error's concealed detail.
	my $kind = read_failure_kind($reason);
	my $advice =
		$kind eq 'refused' ?
			"The vault refused the read.  This usually means the token has no read ".
			"access on that path, or has expired or been revoked.  Authenticate ".
			"again with #C{safe auth}, or have the token's policy extended to cover ".
			"the path.  #C{safe %s} with the same token shows the refusal."
		: $kind eq 'unreachable' ?
			"The vault gave no usable answer.  This usually means it is sealed or ".
			"cannot be reached.  Check it with #C{safe vault status}, and run the ".
			"command again once it answers.  #C{safe %s} shows whether the read works."
		:
			"Likely causes are that the token has no read access on that path, ".
			"that the vault is sealed, or that the vault cannot be reached.  ".
			"Run #C{safe %s} with the same token to see which, and ".
			"#C{safe vault status} to check whether the vault is sealed.";
	# The state is the cause, and earns the exit code (D163).
	bail({state => $kind eq 'unclassified' ? 'unread' : $kind},
		Genesis::failure_detail('conceal', $said),
		"Could not read #C{%s} from vault at #M{%s}: %s\n\n$advice",
		$what, $url, $reason, $command
	);
}
# }}}
# read_failure_kind - whether a failed read's reason is a refusal, an outage, or neither {{{
sub read_failure_kind {
	my ($reason) = @_;
	$reason //= '';
	# The vault answers 403 for a path the policy does not cover, and for a
	# token that has expired or been revoked.
	return 'refused' if $reason =~ /\b403\b|permission denied|forbidden/i;
	# No usable answer came back: sealed, or not reached at all.  The reason
	# a reader hands over names a failure by its kind and not in safe's
	# words, so "connection failed" is matched as safe's own lines are.
	return 'unreachable' if $reason =~ m{
		\bsealed\b | \b50[234]\b | connection\s+failed | connection\s+refused | connection\s+reset
		| dial\s+tcp | no\s+such\s+host | no\s+route\s+to\s+host
		| network\s+is\s+unreachable | i/o\s+timeout | timed\s+out
		| deadline\s+exceeded | tls\s+handshake
	}xi;
	return 'unclassified';
}
# }}}
# read_flattened_secret - read one secret whole with safe get, as the strings safe prints {{{
sub read_flattened_secret {
	my ($self, $path, %opts) = @_;

	# safe splits a path at its last unescaped colon and reads a trailing ^N
	# as a version, so a path holding either is escaped, backslash first,
	# unless the caller addresses versions that way, as get always has.  An
	# ordinary path is passed as it is, so every safe version, including
	# those that predate the escapes, gets the same bytes it always did.
	my $arg = !$opts{versioned} && $path =~ /[\\:^]/ ? $path =~ s/([\\:^])/\\$1/gr : $path;

	# exact keeps the output as safe printed it, since trimming it drops the
	# newline of a literal block that ends the output, and it reports a safe
	# killed by a signal rather than reading what it printed as finished.
	my $start = gettimeofday();
	my ($yaml,$rc,$err) = $self->query({output => 'conceal', stderr => 0, exact => 1}, 'get', $arg);
	my ($values, $said);
	unless ($rc) {
		if (defined($yaml) && length($yaml)) {
			my ($json, $yrc, $yerr) = eval {load_yaml($yaml)};
			# A parser's error can quote the line it stopped at, so neither
			# its words nor safe's output are kept.
			if ($@ || $yrc) {
				$err = "its output could not be parsed as YAML";
			} elsif (ref($json) ne 'HASH') {
				$err = sprintf("it printed a %s rather than a map of keys", ref($json) ? lc(ref($json)) : defined($json) ? 'string' : 'empty document');
			} else {
				($values, $err) = ($json, undef);
			}
		} else {
			# safe has exited 0 on failures it reported only on stderr, and
			# what it said there is named by its kind, as a failed safe's is.
			$said = $err if ($err // '') =~ /\S/;
			$err = "safe printed nothing".(defined($said) ? " (".Genesis::failure_kind($said).")" : '');
		}
	} else {
		$said = $err;
	}
	# A lenient caller takes a read that safe did not finish as nothing
	# stored, and that includes a safe that printed nothing at all, since
	# safe has exited 0 on failures that it reported only on stderr.  Output
	# safe did print is still checked, so a list or a string never passes
	# for an empty secret.
	if ($opts{lenient} && ($rc || !(defined($yaml) && length($yaml)))) {
		debug(
			"#R{[ERROR]} Could not read all key/value pairs from #C{%s} in vault at #M{%s}: %s",
			$path, $self->endpoint, $rc ? (read_failure($rc, $err))[0] // 'safe named it as holding nothing'
				: $err // 'safe printed nothing'
		);
		return undef;
	}
	if ($rc || defined($err)) {
		my ($reason) = $rc ? read_failure($rc, $err) : ($err);
		return undef unless defined($reason);
		bail_read_failure($self->endpoint, $path, $reason, "get $arg", $said);
	}
	trace(
		"Read %s key/value pairs from #C{%s} in vault at #M{%s} in %.3f seconds",
		scalar(CORE::keys %$values), $path, $self->endpoint, gettimeofday() - $start
	);
	return $values;
}
# }}}
# _unpack_path_export - nest the paths in a safe export under the path it was made for {{{
sub _unpack_path_export {
	my ($self, $path, $data) = @_;
	$data = plain_export($data, $path);
	my $results = {};
	for my $subpath (sort keys %$data) {
		if ($subpath eq $path) {
			$results = delete($data->{$subpath}{__flattened__})
				? Genesis::unflatten($data->{$subpath})
				: $data->{$subpath};
			next;
		}
		my @path_bits = split('/',substr($subpath,length($path)+1));
		my $refobj = $results;
		$refobj = $refobj->{shift @path_bits} //= {} while @path_bits > 1;
		$refobj->{$path_bits[0]} = delete($data->{$subpath}{__flattened__})
			? Genesis::unflatten($data->{$subpath})
			: $data->{$subpath};
	}
	return $results;
}
# }}}
# plain_export - a decoded safe export as {path => {key => string}}, refusing any form but the one safe writes unasked {{{
sub plain_export {
	my ($data, $what) = @_;
	return {} unless defined($data);

	_refuse_export($what, "it is %s, where the export Genesis reads is an object of paths",
		ref($data) eq 'ARRAY' ? 'an array' : 'a '._json_type($data)
	) unless ref($data) eq 'HASH';

	my %export;
	for my $path (sort CORE::keys %$data) {
		my $pairs = $data->{$path};
		next unless defined($pairs); # a path with no value has nothing to read
		_refuse_export($what, "#C{%s} is not an object of keys, but a JSON %s", $path, _json_type($pairs))
			unless ref($pairs) eq 'HASH';
		for my $key (sort CORE::keys %$pairs) {
			my $type = _json_type($pairs->{$key});
			_refuse_export($what, "the #C{%s} key of #C{%s} holds a JSON %s, not a string", $key, $path, $type)
				unless $type eq 'string';
		}
		$export{$path} = {%$pairs};
	}
	return \%export;
}

# }}}
# _refuse_export - stop on an export Genesis does not read, saying what writes one {{{
sub _refuse_export {
	my ($what, $detail, @args) = @_;
	# What came back is not a faithful copy of what is stored, so the record
	# was not read.
	bail({state => 'unread'},
		"Cannot use the safe export of #C{%s}: $detail.\n\n".
		"Genesis reads the export safe writes when it is asked for nothing more: ".
		"an object of paths, each holding keys whose values are strings.  Only ".
		"safe 1.26.0 wrote another form unasked, and any safe does when it is ".
		"given #C{-a} or #C{--typed}.  Check #C{safe version}, and use safe ".
		"1.26.1 or later.",
		$what, @args
	);
}

# }}}
# _json_type - the JSON type a decoded value had {{{
my $JSON_SCALAR = JSON::PP->new->allow_nonref;
sub _json_type {
	my ($value) = @_;
	return 'null' unless defined($value);
	if (my $type = ref($value)) {
		return 'object'  if $type eq 'HASH';
		return 'list'    if $type eq 'ARRAY';
		return 'boolean' if JSON::PP::is_bool($value);
		return lc($type); # nothing a JSON decoder gives
	}
	# JSON::PP writes back unquoted only what it decoded as a number.
	return $JSON_SCALAR->encode($value) =~ /\A"/ ? 'string' : 'number';
}

# }}}
# set - write a secret to the vault (prompts for value if not given) {{{
sub set {
	my ($self, $path, @args) = @_;
	$path =~ s/\/{2,}/\//g; # Clean up any double slashes from joins

	# A joined path:key names the key, so what follows is a value -- and
	# only one, since pairs after it would name a second key.
	if ($path =~ /:/) {
		my ($base, $key) = _split_path_key('set', $path);
		bail(
			"Could not write to #C{%s} in vault at #M{%s}: a joined path:key ".
			"names a single key, so it takes at most one value.",
			$path, $self->endpoint
		) if @args > 1;
		($path, @args) = ($base, $key, @args);
	}

	bail(
		"Could not write to #C{%s} in vault at #M{%s}: no key was given.",
		$path, $self->endpoint
	) unless @args;

	# A lone key, or an explicit undef value, means "prompt for it" -- the
	# undef case would otherwise read as a pair with an empty value.
	if (@args == 1 || (@args == 2 && !defined($args[1]))) {
		my $key = $args[0];
		# Interactive - you must supply the prompt before hand
		die_unless_controlling_terminal
			"#R{[ERROR]} Cannot interactively provide secrets unless in a controlling terminal - terminating!";
		my ($out,$rc) = $self->query({interactive => 1},'set', $path, $key);
		bail(
			"Could not write #C{%s:%s} to vault at #M{%s}",
			$path, $key,$self->endpoint
		) unless $rc == 0;
		return $self->get($path,$key);
	}

	bail(
		"Could not write to #C{%s} in vault at #M{%s}: set() takes key/value ".
		"pairs, but was given an odd number of arguments.",
		$path, $self->endpoint
	) if @args % 2;

	my %pairs = @args;
	$self->_write_pairs($path, \%pairs);
	return @args == 2 ? $args[1] : \%pairs;
}

# }}}
# _write_pairs - write key/value pairs, in as few commands as safe allows {{{
sub _write_pairs {
	my ($self, $path, $pairs) = @_;

	my (@batch, %written);
	for my $key (sort CORE::keys %$pairs) {
		push(@batch, sprintf("%s=%s", $key, $pairs->{$key} // ''));
		next if length(join(' ', @batch)) <= 900;

		# The pair that crossed the line starts the next batch -- unless it
		# is alone, since there is no smaller write to fall back to.
		my @carry = (@batch > 1) ? (pop @batch) : ();
		$self->_write_batch($path, \@batch, \%written);
		@batch = @carry;
	}
	$self->_write_batch($path, \@batch, \%written) if @batch;
	return;
}

# }}}
# _write_batch - send one `safe set`, then confirm all of it is readable {{{
sub _write_batch {
	my ($self, $path, $batch, $written) = @_;
	return unless @$batch;

	# What safe prints on a failed write can echo the pairs it was given,
	# so the error reports the exit status and a safe diagnostic only.
	my ($out,$rc,$err) = $self->query({output => 'conceal'}, 'set', $path, @$batch);
	$self->_trace_keys_written($path, $rc, map {(split /=/, $_, 2)[0]} @$batch);
	bail(
		Genesis::failure_detail('conceal', $out, $err),
		"Could not write #C{%s} to vault at #M{%s}: safe exited %d (%s)",
		$path,$self->endpoint,$rc,Genesis::failure_kind($out,$err)
	) unless $rc == 0;

	# Confirm everything written so far, not just this batch: a batch that
	# merged into a stale base drops the earlier ones, not itself.
	for my $pair (@$batch) {
		my ($key, $value) = split /=/, $pair, 2;
		$written->{$key} = $value;
	}
	$self->_confirm_written($path, $written);
	return;
}

# }}}
# _trace_keys_written - say in the trace which keys a write was for, and whether it went through {{{
#
# safe set echoes the values it wrote, so what it prints is concealed.  The
# names of the keys are no secret, and one safe set is one write, so how
# safe ended answers for all of them.
sub _trace_keys_written {
	my ($self, $path, $rc, @keys) = @_;
	trace(
		"%s %d key%s at #C{%s} in vault at #M{%s}: %s",
		$rc ? 'Failed to write' : 'Wrote', scalar(@keys), @keys == 1 ? '' : 's',
		$path, $self->endpoint, join(', ', sort @keys)
	);
	return;
}

# }}}
# _confirm_timeout - how long a read-back may take before giving up {{{
sub _confirm_timeout {
	my $t = $ENV{GENESIS_VAULT_CONFIRM_TIMEOUT};
	return $t if defined($t) && $t =~ /^\d+(?:\.\d+)?$/ && $t > 0;
	return 10;
}

# }}}
# _confirm_written - wait until a write reads back with the values sent {{{
sub _confirm_written {
	my ($self, $path, $written) = @_;
	return unless $self->needs_write_confirmation;

	# Values, not key names: a batch that merged into a stale base carries
	# the right names and the wrong contents.
	my $timeout = _confirm_timeout();
	my $deadline = gettimeofday() + $timeout;
	my @wrong;
	while (1) {
		my $have = $self->_read_for_confirmation($path);
		@wrong = grep {
			!defined($have->{$_})
			|| _readback_value($have->{$_}) ne _readback_value($written->{$_})
		} CORE::keys %$written;
		last unless @wrong;
		last if gettimeofday() >= $deadline;
		select(undef, undef, undef, 0.25);
	}
	bail(
		"Wrote #C{%s} to the vault at #M{%s}, but %s of its %s keys did not ".
		"read back within %ss.\n\n".
		"A write merges into whatever a read returns, so continuing would ".
		"discard what has already been written.\n\n".
		"This usually means the vault target is a standby node whose reads ".
		"lag the leader; pointing it at the cluster leader avoids it.",
		$path, $self->endpoint, scalar(@wrong),
		scalar(CORE::keys %$written), $timeout
	) if @wrong;
	return;
}

# }}}
# _read_for_confirmation - what a path holds now, for a confirm loop that reads until it settles {{{
sub _read_for_confirmation {
	my ($self, $path) = @_;
	# A read that did not finish counts as not there yet, since the loop
	# reads again until its deadline and a node that is catching up can fail
	# a read on the way.  Output that is not a map of keys still raises.
	return $self->read_flattened_secret($path, versioned => 1, lenient => 1) // {};
}

# }}}
# _readback_value - flatten a read-back value for comparison with what was sent {{{
sub _readback_value {
	my ($value) = @_;
	# A path outside a kv mount (an approle role, for one) hands a
	# comma-separated list back as a list and a numeric string back as a
	# number, so we compare the flattened forms rather than the raw ones.
	return join(',', map {defined($_) ? "$_" : ''} @$value)
		if ref($value) eq 'ARRAY';
	# A read through safe drops a value's trailing newlines, so a PEM
	# written whole never reads back the same; they are dropped here too.
	return defined($value) ? "$value" =~ s/\n+\z//r : '';
}

# }}}
# _confirm_cleared - wait until a cleared path reads back empty {{{
sub _confirm_cleared {
	my ($self, $path) = @_;
	return unless $self->needs_write_confirmation;

	# The write after a clear merges into what a read returns, so keys that
	# outlive the delete are carried straight into the new value.
	my $timeout = _confirm_timeout();
	my $deadline = gettimeofday() + $timeout;
	my @left;
	while (1) {
		my $have = $self->_read_for_confirmation($path);
		@left = CORE::keys %$have;
		last unless @left;
		last if gettimeofday() >= $deadline;
		select(undef, undef, undef, 0.25);
	}
	bail(
		"Cleared #C{%s} in the vault at #M{%s}, but %s of its keys were still ".
		"readable after %ss.\n\n".
		"The write that follows a clear merges into what a read returns, so ".
		"continuing would carry those keys into the new value.\n\n".
		"This usually means the vault target is a standby node whose reads ".
		"lag the leader; pointing it at the cluster leader avoids it.",
		$path, $self->endpoint, scalar(@left), $timeout
	) if @left;
	return;
}

# }}}
# clear - remove all keys under a given path {{{
sub clear {
	my ($self, $path, $recursive) = @_;
	my ($out,$rc,$err) = ('',0,'');
	if ($recursive) {
		debug("Clearing #C{%s} and all subpaths in vault at #M{%s}", $path, $self->endpoint);
		($out,$rc,$err) = $self->query({output => 'reveal'}, 'rm', '-rf', $path);
	} elsif (!$self->has($path)) {
		debug("Path #C{%s} does not exist in vault at #M{%s} - no need to clear", $path, $self->endpoint);
		# A stale read can call a path absent while its keys are still there
		# for the next write to merge into, so this is checked not trusted.
		$self->_confirm_cleared($path);
		return;
	} else {
		debug("Clearing #C{%s} in vault at #M{%s}", $path, $self->endpoint);
		($out,$rc,$err) = $self->query({output => 'reveal'}, 'rm', '-f', $path);
	}
	bail(
		Genesis::failure_detail('reveal', $out, $err),
		"Could not clear #C{%s} in vault at #M{%s}: safe exited %d (%s)",
		$path, $self->endpoint, $rc, Genesis::failure_kind($out, $err)
	) unless $rc == 0;
	$self->_confirm_cleared($path);
	return 1;
}

# }}}
# set_path - writes a set of key value pairs to the vault {{{
sub set_path {
	my ($self, $path, $data, %opts) = @_;

	my $flatten = $opts{flatten} // 0;
	my $clear = $opts{clear} // 0;
	if ($flatten) {
		$data = Genesis::flatten({},'',$data);
		$data->{__flattened__} = JSON::PP::true;
	}

	$self->clear($path, !$flatten) if ($clear);

	my %pairs;
	for my $key (sort keys %$data) {
		my $value = $data->{$key};

		# Skip empty containers from flatten() - vault cannot store refs
		if (ref($value) eq 'HASH') {
			next if keys %$value == 0;  # Skip empty hashes
			$self->set_path("$path/$key", $value);
			next;
		}

		if (ref($value) eq 'ARRAY') {
			next if @$value == 0;  # Skip empty arrays
			for my $i (0..$#{$value}) {
				if (ref($value->[$i]) eq 'HASH') {
					$self->set_path("$path/$key/$i", $value->[$i]);
				} else {
					$pairs{"${key}[${i}]"} = $value->[$i] // '';
				}
			}
			next;  # Don't fall through to scalar handling
		}

		$pairs{$key} = $value // '';
	}

	return $data unless %pairs;
	# Straight to the writer: these keys are already the ones to store, so
	# set()'s path:key splitting would only mangle one containing a colon.
	$self->_write_pairs($path, \%pairs);
	return $data;
}

# }}}
# has - return true if vault has given key {{{
sub has {
	my ($self, $path, $key) = @_;
	$path =~ s/\/{2,}/\//g; # Clean up any double slashes from joins
	# A key named in the path is split off before the read.  With the key as
	# its own argument the path is read as written, colons included, which
	# the reader escapes for safe.
	($path, $key) = _split_path_key('has', $path) unless defined($key);
	# Absence is what safe says in words, never its silence, so this reads
	# through the strict reader and a check that did not finish raises.
	my $secret = $self->read_flattened_secret($path);
	return 0 unless defined($secret);
	return 1 unless defined($key);
	return exists($secret->{$key}) ? 1 : 0;
}

# }}}
# paths - return all paths found under the given prefixes (or all if no prefix given) {{{
sub paths {
	my ($self, @prefixes) = @_;

	# TODO: Once safe stops returning invalid pathts, the following will work:
	# return lines($self->query('paths', @prefixes));
	# instead, we have to do this less efficient routine
	return lines($self->query({output => 'reveal'}, 'paths')) unless scalar(@prefixes);

	my @all_paths=();
	for my $prefix (@prefixes) {
		my @paths = lines($self->query({output => 'reveal'}, 'paths', $prefix));
		if (scalar(@paths) == 1 && $paths[0] eq $prefix) {
			next unless $self->has($prefix);
		}
		push(@all_paths, @paths);
	}
	return @all_paths;
}

# }}}
# keys - return all path:key pairs under the given prefixes (or all if no prefix given) {{{
sub keys {
	my ($self, @prefixes) = @_;
	return lines($self->query({output => 'reveal'}, 'paths','--keys')) unless scalar(@prefixes);

	my @all_paths=();
	for my $prefix (@prefixes) {
		my @paths = lines($self->query({output => 'reveal'}, 'paths', '--keys', $prefix));
		next if (scalar(@paths) == 1 && $paths[0] eq $prefix);
		push(@all_paths, @paths);
	}
	return @all_paths;
}

# }}}
# export - run safe export on paths, and give what it printed and how it ended {{{
sub export {
	my ($self, @paths) = @_;
	return read_json_from($self->query({output => 'conceal', stderr => 0, exact => 1}, 'export', @paths));
}

# }}}
# nodes - the URLs of the nodes safe status lists for this vault {{{
sub nodes {
	my ($self) = @_;
	return map {Genesis::Term::decolorize($_) =~ m{(https?://\S+)} ? $1 : ()}
		lines($self->query({output => 'reveal'}, 'status'));
}

# }}}
# replace - remove what a path holds and write pairs in its place, in one safe run {{{
sub replace {
	my ($self, $path, $pairs, %opts) = @_;
	my @set = map {"$_=$pairs->{$_}"} grep {defined $pairs->{$_}} sort(CORE::keys %{$pairs // {}});
	my @cmd = $opts{remove} ? ('rm', $path, '-f') : ();
	push @cmd, (@cmd ? '--' : ()), 'set', $path, @set if @set;
	return 1 unless @cmd;

	# safe set echoes the pairs it wrote, and a removal is handed no secret.
	my $exposure = @set ? 'conceal' : 'reveal';
	my ($out, $rc, $err) = $self->query({output => $exposure}, @cmd);
	$self->_trace_keys_written($path, $rc, map {(split /=/, $_, 2)[0]} @set) if @set;
	bail(
		Genesis::failure_detail($exposure, $out, $err),
		"Could not replace #C{%s} in vault at #M{%s}: safe exited %d (%s)",
		$path, $self->endpoint, $rc, Genesis::failure_kind($out, $err)
	) unless $rc == 0;
	return 1;
}

# }}}
# set_with_files - write pairs, and keys whose values are files, to a path in one safe run {{{
sub set_with_files {
	my ($self, $path, $pairs, $files) = @_;
	my ($out, $rc, $err) = $self->query({output => 'conceal'}, 'set', $path,
		(map {"$_=$pairs->{$_}"} sort(CORE::keys %{$pairs // {}})),
		(map {"$_\@$files->{$_}"} sort(CORE::keys %{$files // {}})),
	);
	$self->_trace_keys_written($path, $rc, CORE::keys %{$pairs // {}}, CORE::keys %{$files // {}});
	bail(
		Genesis::failure_detail('conceal', $out, $err),
		"Could not write #C{%s} to vault at #M{%s}: safe exited %d (%s)",
		$path, $self->endpoint, $rc, Genesis::failure_kind($out, $err)
	) unless $rc == 0;
	return 1;
}

# }}}
# set_from_file - write one key of a path from the contents of a file {{{
sub set_from_file {
	my ($self, $path, $key, $file) = @_;
	my ($out, $rc, $err) = $self->query({output => 'conceal'}, 'set', $path, "$key\@$file");
	$self->_trace_keys_written($path, $rc, $key);
	bail(
		Genesis::failure_detail('conceal', $out, $err),
		"Could not write #C{%s:%s} to vault at #M{%s}: safe exited %d (%s)",
		$path, $key, $self->endpoint, $rc, Genesis::failure_kind($out, $err)
	) unless $rc == 0;
	return 1;
}

# }}}
# prompt_set - have safe ask the operator for one key's value and store it {{{
sub prompt_set {
	my ($self, $prompt, $path, $key, %opts) = @_;
	return $self->query(
		{interactive => 1, onfailure => "Failed to save data to #C{$path:$key} in vault"},
		'prompt', $prompt, '--', ($opts{echo} ? 'ask' : 'set'), $path, $key
	);
}

# }}}
# remove_key - remove one key of a path {{{
sub remove_key {
	my ($self, $path, $key) = @_;
	return $self->query({output => 'reveal'}, 'rm', "$path:$key");
}

# }}}
# delete_path - delete a path, as safe delete does {{{
sub delete_path {
	my ($self, $path) = @_;
	return $self->query({output => 'reveal'}, 'delete', $path);
}

# }}}
# x509_validate - have safe check a certificate, as an authority or against its signer {{{
sub x509_validate {
	my ($self, $path, %opts) = @_;
	my ($out, $rc, $err) = $self->query({output => 'reveal'}, 'x509', 'validate',
		($opts{ca} ? '-A' : ()),
		(defined($opts{signed_by}) ? ('--signed-by', $opts{signed_by}) : ()),
		$path
	);
	return wantarray ? ($out, $rc, $err) : $rc == 0;
}

# }}}
# x509_renew - have safe renew a certificate, under a signer where one is named {{{
sub x509_renew {
	my ($self, $path, %opts) = @_;
	# A renewal is handed no secret and reports the path alone, and what
	# safe says of one that failed can quote the certificate or its key.
	return $self->query({on_success => 'reveal', on_failure => 'conceal'}, 'x509', 'renew', $path,
		(defined($opts{signed_by}) ? ('--signed-by', $opts{signed_by}) : ()),
	);
}

# }}}
# status - returns status of vault: sealed, unreachable, unauthenticated, uninitialized or ok {{{
sub status {
	my $self = shift;

	# See if the url is reachable to start with
	$self->url =~ qr(^http(s?)://(.*?)(?::([0-9]*))?$) or
		bail("Invalid vault target URL #C{%s}: expecting http(s)://ip-or-domain(:port)", $self->endpoint);
	my $ip = $2;
	my $port = $3 || ($1 eq "s" ? 443 : 80);
	my $status = tcp_listening($ip,$port);
	return "unreachable - $status" unless $status eq 'ok';

	my ($out,$rc) = $self->query({output => 'reveal', stderr => "&1"}, "vault", "status");
	if ($rc != 0) {
		if ($out =~ /More than one target for Vault at '(.*)'/) {
			return "ambiguous - multiple targets for $1";
		}
		$out =~ /exit status ([0-9])/;
		return "sealed" if $1//0 == 2;
		return "unreachable";
	}

	return "unauthenticated" unless $self->authenticated;
	return "uninitialized" unless $self->initialized;
	return "ok"
}

# }}}
# max_json_string_value_length - return the per-string JSON value cap {{{
sub max_json_string_value_length {
	my ($self) = @_;

	return $self->{__max_json_string_value_length}
		if defined $self->{__max_json_string_value_length};

	if (defined($ENV{GENESIS_VAULT_MAX_JSON_STRING_VALUE_LENGTH})
		&& $ENV{GENESIS_VAULT_MAX_JSON_STRING_VALUE_LENGTH} =~ /^\d+$/
		&& $ENV{GENESIS_VAULT_MAX_JSON_STRING_VALUE_LENGTH} > 0)
	{
		return $self->{__max_json_string_value_length}
			= $ENV{GENESIS_VAULT_MAX_JSON_STRING_VALUE_LENGTH} + 0;
	}

	# Try to consult the server's listener config.  `safe curl
	# --data-only` strips safe's own wrapping; Vault's response envelope
	# (request_id, data, ...) is preserved, so the actual content lives
	# at $decoded->{data}->...
	my ($out, $rc, $err) = $self->query(
		{output => 'reveal', stderr => 0},
		'curl', '--data-only', '/sys/config/state/sanitized'
	);
	if ($rc == 0 && defined($out) && length($out)) {
		my $decoded = eval { decode_json($out) };
		if ($decoded && ref($decoded) eq 'HASH') {
			my $listeners = $decoded->{data}{listeners};
			if (ref($listeners) eq 'ARRAY' && @$listeners) {
				my $max = $listeners->[0]{config}{max_json_string_value_length};
				if (defined($max) && $max =~ /^\d+$/ && $max > 0) {
					return $self->{__max_json_string_value_length} = $max + 0;
				}
			}
		}
	}

	# Vault's compiled-in default for max_json_string_value_length.
	return $self->{__max_json_string_value_length} = 1024 * 1024;
}

# }}}
# needs_write_confirmation - whether a write must be read back to be trusted {{{
sub needs_write_confirmation {
	my ($self) = @_;

	return $self->{__needs_write_confirmation}
		if defined $self->{__needs_write_confirmation};

	if (defined($ENV{GENESIS_VAULT_CONFIRM_WRITES})
		&& $ENV{GENESIS_VAULT_CONFIRM_WRITES} =~ /^[01]$/)
	{
		return $self->{__needs_write_confirmation}
			= $ENV{GENESIS_VAULT_CONFIRM_WRITES} + 0;
	}

	# ha_enabled decides it, never is_self: leadership fails over, and the
	# target is usually a load balancer fronting more than one node.
	my ($out, $rc, $err) = $self->query(
		{output => 'reveal', stderr => 0},
		'curl', '--data-only', '/sys/leader'
	);
	if ($rc == 0 && defined($out) && length($out)) {
		my $decoded = eval {decode_json($out)};
		if (ref($decoded) eq 'HASH') {
			# sys endpoints answer flat, but the response envelope survives
			# on some builds, so accept the key in either position.
			my $ha = $decoded->{ha_enabled};
			$ha = $decoded->{data}{ha_enabled}
				if !defined($ha) && ref($decoded->{data}) eq 'HASH';
			return $self->{__needs_write_confirmation} = ($ha ? 1 : 0)
				if defined($ha);
		}
	}

	# A confirm that was not needed costs one read.  Skipping one that was
	# needed loses data with no error, so an unusable answer confirms.
	return $self->{__needs_write_confirmation} = 1;
}

# }}}
# token_info - return the token information for the active user token {{{
sub token_info {
	my $self = shift;
	# The lookup returns the token itself as its id.
	my ($out,$rc, $err) = $self->query(
		{on_success => 'conceal', on_failure => 'reveal'},
		'vault', 'token', 'lookup', '-format=json'
	);
	return read_json_from($out) if $rc == 0;
	debug(
		"#R{[ERROR]} Could not get token information from vault at #M{%s}",
		$self->endpoint
	);
	return {};
}

# }}}
# sub user - return the user information for the active user token {{{
sub user {
	my $self = shift;
	my $token_info = $self->token_info;
	return $token_info->{data}{meta}{username} || $token_info->{data}{display_name};
}

# env - return the environment variables needed to directly access the vault {{{
sub env {
	my $self = shift;
	unless (defined $self->{_env}) {
		# The output holds the vault token, so it stays out of the trace.
		$self->{_env} = read_json_from(
			run({
					on_success => 'conceal', on_failure => 'reveal',
					stderr =>'/dev/null',
					env => {SAFE_TARGET => $self->ref }
				},'safe', 'env', '--json')
		);
		Genesis::Log::register_secret($self->{_env}{VAULT_TOKEN}, 'vault-token');
		$self->{_env}{VAULT_SKIP_VERIFY} ||= "";
		# Explicitly override any existing SAFE_TARGET
		$self->{_env}{SAFE_TARGET} = $self->{_env}{VAULT_ADDR};
		# die on missing VAULT_ADDR env?
	}

	return $self->{_env};
}

# }}}
# token - the authentication token for the active vault {{{
sub token {
	my $self = shift;
	return $self->env->{VAULT_TOKEN};
}

# }}}
# ref - the reference to be used when identifying the vault (name or url) {{{
sub ref {
	my $self = shift;
	return $self->{$self->{ref_by} || 'url'};
}

# }}}
# ref_by_name - use the name of the vault as its reference (legacy mode) {{{
sub ref_by_name {
	$_[0]->{ref_by} = 'name';
	$_[0];
}
# }}}
# build_descriptor - builds a descriptor for the current vault {{{
sub build_descriptor {
	my ($self) = @_;
	my $descriptor = $self->url;
	$descriptor .= ("/".$self->namespace) if $self->namespace;
	# The alias is one whitespace-delimited word, and attach reads a leading
	# '$' in it as an environment variable, so a name that would not read
	# back as itself is left out rather than written as some other alias.
	# It only breaks ties between targets at one URL, which Genesis cannot
	# use anyway, since it hands vaults to safe by URL.
	my $name = $self->name // '';
	$descriptor .= " as $name" if $name =~ /^[^\s\$]\S*$/;
	$descriptor .= " no-verify" if $self->tls && !$self->verify;
	# Only a stated setting earns a clause, in either direction.  A target
	# that never stated the flag emits nothing, so the descriptor carries
	# all three states and parse_vault_descriptor reads back what was meant.
	$descriptor .= $self->strongbox ? " strongbox" : " no-strongbox"
		if defined($self->strongbox);
	return $descriptor;
}

# }}}
# set_as_current - set this vault as the current Genesis vault {{{
sub set_as_current {
	$current_vault = shift;
}
sub is_current {
  $current_vault && $current_vault->{id} eq $_[0]->{id};
}

# }}}
# fetch_unseal_keys - fetch and store unseal keys for post-deploy unsealing {{{
sub fetch_unseal_keys {
	my ($self, $env) = @_;

	# Clear any previously stored keys
	my $secrets_mount = $env->secrets_mount;
	my $keys_path = "${secrets_mount}vault/seal/keys";
	# key1..keyN in numeric order, then anything else by name, so every run
	# offers the keys in the same order.
	my $stored = $self->get($keys_path) // {};
	my @names = sort {
		my ($x) = $a =~ /^key([0-9]+)$/;
		my ($y) = $b =~ /^key([0-9]+)$/;
		(defined($x) ? 0 : 1) <=> (defined($y) ? 0 : 1)
			|| ($x // 0) <=> ($y // 0)
			|| $a cmp $b
	} CORE::keys(%$stored);
	$self->{unseal_keys} = [map {$stored->{$_}} @names];
	Genesis::Log::register_secret($_, 'vault-unseal-key') for @{$self->{unseal_keys}};
	my $key_count = scalar(@{$self->{unseal_keys}});

	# Check if the keys path exists
	return (0, "Vault unseal keys not found at #C{$keys_path}")
		unless ($key_count);

	return (0, "Insufficient unseal keys found at #C{$keys_path}: Need at least 3, found $key_count")
		unless $key_count >= 3;

	return (1, sprintf("Successfully fetched vault unseal keys from #C{%s}", $keys_path));
}

# }}}
# unseal - unseal the vault using stored unseal keys {{{
sub unseal {
	my $self = shift;

	# Check if we have stored unseal keys
	unless ($self->{unseal_keys} && @{$self->{unseal_keys}}) {
		return ("No unseal keys available", 1, "fetch_unseal_keys() must be called first");
	}

	# Check if we have at least 3 keys (required by safe unseal)
	unless (@{$self->{unseal_keys}} >= 3) {
		return ("Insufficient unseal keys available", 1, sprintf("safe unseal requires 3 keys, but only %d available", scalar(@{$self->{unseal_keys}})));
	}

	# Use safe unseal which unseals all vault instances in the cluster
	# safe unseal expects exactly 3 keys, so take the first 3
	my @keys_to_use = @{$self->{unseal_keys}}[0..2];
	my $keys_input = join("\n", @keys_to_use) . "\n";

	# Use the stdin option with query to pass keys to safe unseal.  safe's
	# stderr is kept, because it is where safe reports that Strongbox was off
	# and only the targeted address was reached.  Its output and stderr stay
	# out of the trace, in case safe ever echoes a key.
	my ($out, $rc, $err);
	my ($tries, $max_tries) = (0, 3);
	while ($tries++ < $max_tries) {
		($out, $rc, $err) = $self->query(
			{on_success => 'reveal', on_failure => 'conceal', stdin => $keys_input}, 'unseal'
		);
		if (($rc == 0) || ($out =~ /Vault is already unsealed/)) {
			# A success here may only cover one node.  The caller checks
			# status next, which also sees only that node, so nothing
			# downstream can tell an unsealed cluster from an unsealed
			# member of a sealed one.
			my @caveat = $self->_strongbox_unseal_caveat;
			warning(@caveat) if @caveat;
			return ($self->_redact_unseal_keys($out), 0, '');
		}

		$self->_log_unseal_keys_for_recovery(sprintf("[Attempt %s] ", $tries));
		$self->_pause(2) if $tries < $max_tries; # nothing to wait for before giving up
	}

	# If we reach here, all attempts failed.  safe's own words go back to the
	# caller, who prints them, so any key it echoed is struck out first.
	my @reason = ($self->_redact_unseal_keys($out) || "Failed to unseal vault cluster");
	unshift(@reason, $self->_redact_unseal_keys($err)) if $err;
	my @caveat = $self->_strongbox_unseal_caveat;
	push(@reason, csprintf(@caveat)) if @caveat;
	return ('', $rc // 1, join("\n\n", @reason));
}

# }}}
# _log_unseal_keys_for_recovery - BREAK GLASS: log every unseal key when an unseal has failed {{{
#
# ###########################################################################
# ##                                                                       ##
# ##   DO NOT REMOVE THIS.  DO NOT SCRUB, REDACT OR CONCEAL WHAT IT LOGS.  ##
# ##                                                                       ##
# ###########################################################################
#
# This writes the unseal keys to the trace log in the clear, on purpose.
#
# Genesis reads the keys from the secrets vault before a deploy that will
# restart that same vault.  Once it is sealed, the copy stored in it at
# <secrets_mount>vault/seal/keys cannot be read by anyone: reading it needs
# the vault unsealed, which needs the keys.  The only copy left is the one
# this process holds, and it is gone when the process exits.  If the unseal
# has failed and the operator kept no copy of their own, the trace log is
# what stands between them and a vault that can never be opened again.
#
# It is a security risk, and it is the lesser one.  It was removed once, on
# 2026-09-29, on the reasoning that the keys were still in the vault, which
# is the one place they cannot be read from.  Keeping keys out of logs is
# the rule everywhere else in Genesis, and this is the exception to it.
#
# It is called only when an unseal has failed: by unseal for each attempt
# that fails, and by unseal_cluster when it falls short of a quorum.  An
# unseal that works logs no key, and service_vault-unseal_break_glass.t
# holds all of that.
sub _log_unseal_keys_for_recovery {
	my ($self, $prefix, $used) = @_;
	logger->trace(
		{unscrubbed => 1, offset => 1},
		"%sFailed to unseal vault cluster at #M{%s} - all available keys%s:\n%s",
		$prefix // '', $self->endpoint, $used // ' (first three used)',
		join("\n", map {sprintf("#C{%s}", $_)} @{$self->{unseal_keys} // []})
	);
	return;
}

# }}}
# unseal_nodes - unseal each listed node through its own sys/unseal {{{
#
# A Raft cluster's safe target reaches only one node, which cannot elect a
# leader on its own, and with standby reads disabled nothing authenticated
# works until a quorum is open.  Each node is given the fetched keys a
# threshold's worth at a time.  A well-formed but wrong key, such as one left
# over from a rekey, is only found out once the threshold is reached, when
# the node throws the whole round away, so the next combination of keys is
# tried after a failed one.  Keys go to curl on stdin and never appear in an
# argument, a trace, or a result.
#
# An optional leading hashref carries a deadline, past which no request
# starts and against which every request is capped, and a record of the
# rounds that already failed on each node, so a later pass never repeats
# them.  Returns one {address, unsealed, message} hashref per node.
sub unseal_nodes {
	my $self = shift;
	my $opts = CORE::ref($_[0]) eq 'HASH' ? shift : {};
	my @nodes = @_;
	my @keys = @{$self->{unseal_keys} // []};
	my $failed = $opts->{failed_rounds} // {};

	# One request to a node, capped at the time left before the deadline.
	# Under a tenth of a second counts as no time at all, because curl reads
	# a limit that rounds to zero as no limit.
	my $ask = sub {
		my ($node, $method, $path, $payload) = @_;
		my $time = 10;
		if (defined($opts->{deadline})) {
			$time = min($time, $opts->{deadline} - $self->_now);
			return (undef, 'not reached before the time allowed ran out') if $time < 0.1;
		}
		return $self->_node_request($node, $method, $path, $payload, $time);
	};

	my @results;
	for my $node (@nodes) {
		my $result = {address => $node, unsealed => 0};
		push @results, $result;

		my ($state, $problem) = $ask->($node, 'GET', 'sys/seal-status');
		unless ($state && exists($state->{sealed})) {
			$result->{message} = $problem // 'unreachable';
			next;
		}
		unless ($state->{sealed}) {
			@$result{qw/unsealed message/} = (1, 'already unsealed');
			next;
		}
		unless (@keys) {
			$result->{message} = 'sealed, and no unseal keys were fetched';
			next;
		}
		my $threshold = ($state->{t} // '') =~ /^[1-9][0-9]*$/ ? $state->{t} : 3;
		if ($threshold > @keys) {
			$result->{message} = sprintf(
				'sealed, and it needs %d unseal keys where only %d were fetched',
				$threshold, scalar(@keys)
			);
			next;
		}

		my $progress = $state->{progress};
		my ($opened, $failure, $cut_short);
		for my $round (_combinations($threshold, 0 .. $#keys)) {
			my $id = join(',', @$round);
			next if $failed->{$node}{$id};

			# Progress this round did not make belongs to someone else, such as
			# an operator unsealing by hand, or to an earlier round of ours that
			# a malformed key cut short.  Mixing it into this round would spoil
			# the round, so it is cleared, but only now that a round is about to
			# be submitted.
			if (!defined($progress) || $progress > 0) {
				my ($reset, $why) = $ask->($node, 'PUT', 'sys/unseal', {reset => JSON::PP::true});
				unless ($reset && exists($reset->{sealed}) && !($reset->{progress} // 0)) {
					$failure = $why // 'would not reset its unseal progress, so no keys were sent to it';
					last;
				}
				$progress = 0;
			}

			my ($reply, $why);
			my $sent = 0;
			for my $index (@$round) {
				($reply, $why) = $ask->($node, 'PUT', 'sys/unseal', {key => $keys[$index]});
				$sent++;
				last unless $reply && exists($reply->{sealed}) && $reply->{sealed};
			}
			unless ($reply) {
				$failure = $why // 'stopped answering while it was being unsealed';
				last;
			}
			if (exists($reply->{sealed}) && !$reply->{sealed}) {
				$opened = 1;
				last;
			}

			# Only a round the node judged in full is known to be wrong.  One cut
			# short by an error, such as a new Raft node that is not ready yet,
			# says nothing about its keys, so a later pass may send it again.
			if ($sent == @$round) {
				$failed->{$node}{$id} = 1;
			} else {
				$cut_short++;
			}
			$progress = $reply->{progress};
		}
		unless ($opened || $failure) {
			($state, $problem) = $ask->($node, 'GET', 'sys/seal-status');
			$opened = $state && exists($state->{sealed}) && !$state->{sealed};
			$failure = $problem unless $state;
		}
		@$result{qw/unsealed message/} = $opened
			? (1, 'unsealed')
			: (0, $failure // ($cut_short
				? 'still sealed, and it refused keys before a round was complete, so it will be tried again'
				: 'still sealed after every combination of unseal keys was tried'));
	}
	return @results;
}

# }}}
# unseal_cluster - unseal a Raft cluster and wait for it to elect a leader {{{
#
# Everything here happens within $timeout seconds of wall-clock time.  No
# request starts after the deadline, and each one is capped at the time left.
# Nodes that are still starting when first asked are asked again every few
# seconds until a quorum is open, and a round of keys that failed on a node
# is never sent to it again.  With a quorum, this waits for an active node
# and then, if time remains, gives any node that is still closed one more
# try.  Without a quorum no leader can be elected, so it does not wait for
# one.  Returns a hashref with the per-node results, the active node's
# address (undef when none emerged), the number of open nodes, and the
# quorum size.
sub unseal_cluster {
	my ($self, $timeout, @nodes) = @_;
	my $pass = {deadline => $self->_now + $timeout, failed_rounds => {}};
	my $quorum = int(scalar(@nodes) / 2) + 1;
	my $left = sub {$pass->{deadline} - $self->_now};

	# A bound of zero still makes one full pass, with each request allowed its
	# usual time, so that setting it to zero means "do not wait" rather than
	# "do nothing".
	my %result = map {$_->{address} => $_}
		$self->unseal_nodes($timeout > 0 ? $pass : {failed_rounds => $pass->{failed_rounds}}, @nodes);
	my $open = sub {scalar(grep {$result{$_}{unsealed}} @nodes)};
	my $closed = sub {grep {!$result{$_}{unsealed}} @nodes};

	while ($open->() < $quorum && $left->() > 0) {
		my $wait = max(0, min(3, $left->()));
		$self->_pause($wait) if $wait > 0;
		last if $left->() <= 0;
		$result{$_->{address}} = $_ for $self->unseal_nodes($pass, $closed->());
	}

	my $active;
	if ($open->() >= $quorum) {
		$active = $self->wait_for_active_node(max(0, $left->()), @nodes);
		my @late = $closed->();
		$result{$_->{address}} = $_ for (@late && $left->() > 0 ? $self->unseal_nodes($pass, @late) : ());
	}

	# BREAK GLASS, and not to be removed: a cluster short of a quorum is as
	# sealed as a single vault, and these keys are the only copy that can be
	# read.  See _log_unseal_keys_for_recovery.
	$self->_log_unseal_keys_for_recovery(
		sprintf("Only %d of %d nodes unsealed, short of the %d a quorum needs.  ", $open->(), scalar(@nodes), $quorum), ''
	) if $open->() < $quorum;

	return {
		nodes  => [map {$result{$_}} @nodes],
		active => $active,
		open   => $open->(),
		quorum => $quorum,
	};
}

# }}}
# wait_for_active_node - wait, within a bound, for a cluster to elect a leader {{{
#
# Unsealing a quorum is not the end of it, because a Raft cluster then has to
# elect an active node before an authenticated request can succeed.  Asks
# each node's unauthenticated sys/health every few seconds until $timeout
# seconds of wall-clock time have passed.  Each request is capped at the time
# that remains, so a node that never answers cannot stretch the wait.  Every
# node is asked at least once, even when $timeout is zero.  Returns the active
# node's address, or undef when none emerged.
sub wait_for_active_node {
	my ($self, $timeout, @nodes) = @_;
	my $deadline = $self->_now + $timeout;
	my $interval = 3;
	my $first_round = 1;
	while (1) {
		for my $node (@nodes) {
			my $left = $deadline - $self->_now;
			return undef if $left <= 0 && !$first_round;
			my $health = $self->_node_request(
				$node, 'GET', 'sys/health', undef, max(1, min(10, $left))
			);
			return $node
				if $health && exists($health->{standby})
				&& !$health->{sealed} && !$health->{standby};
		}
		$first_round = 0;
		my $left = $deadline - $self->_now;
		last if $left <= 0;
		$self->_pause(min($interval, $left));
	}
	return undef;
}

# }}}
# _strongbox_unseal_caveat - why an unseal may have covered only one node {{{
sub _strongbox_unseal_caveat {
	my ($self) = @_;

	# Nothing to say when Strongbox is on: safe walked the cluster.
	return () if $self->strongbox;

	return (
		"Strongbox is not enabled for safe target #C{%s}, so #C{safe unseal} ".
		"only reached #M{%s}; any other nodes in the cluster were left as they ".
		"were.%s\n".
		"Enable it with #G{safe target %s--strongbox %s %s}.",
		$self->name, $self->endpoint,
		defined($self->strongbox) ? ''
			: "  The target does not state the flag at all, which is how every ".
			  "target written before safe made Strongbox opt-in appears.",
		$self->verify ? '' : '-k ', $self->endpoint, $self->name
	);
}

# }}}
# _node_request - one unseal-related API call to a single node {{{
#
# $node is an address with an optional port, as in 10.0.0.5:8200 or
# [fd00::5]:8200, and a missing port means the target's.  The request goes to
# the target's own URL, and --connect-to sends the connection to the node, so
# TLS is verified against the name safe verifies, and -k is passed only when
# the target skips verification.  The rule leaves its first host empty, which
# matches whatever curl makes of the URL's host, so a target written in a
# non-canonical form still reaches the node rather than itself.  -q comes
# first so that no curlrc can add a trace or a key log, and CURL_HOME and
# SSLKEYLOGFILE are cleared for the same reason.  A $payload goes to curl as
# a JSON body on stdin, and the reply is kept out of the trace.  $max_time
# caps the whole request in seconds.  Returns the decoded reply, or undef
# when the node did not answer with JSON; in list context, a second value
# says why not, naming the node when its certificate fails verification.
sub _node_request {
	my ($self, $node, $method, $path, $payload, $max_time) = @_;
	my $give = sub {wantarray ? @_ : $_[0]};

	my ($scheme, $host, $port) = _split_url($self->url);
	return $give->(undef, 'the target is not an http or https URL') unless $scheme;
	my ($address, $node_port) = $node =~ /^\[([^\]]+)\](?::([0-9]+))?$/
		? ($1, $2)
		: $node =~ /^([^:]+)(?::([0-9]+))?$/ ? ($1, $2) : ($node, undef);
	$node_port ||= $port;
	my $bracket = sub {$_[0] =~ /:/ ? "[$_[0]]" : $_[0]};

	# curl takes a limit that rounds to zero as no limit at all, so every
	# limit is rounded up to the next tenth of a second, and never below one.
	$max_time = 10 unless defined($max_time) && $max_time > 0;
	my $tenths = sub {sprintf('%.1f', max(1, POSIX::ceil($_[0] * 10 - 1e-9)) / 10)};
	my @args = (
		'-q', '-s',
		'--connect-timeout', $tenths->(min(5, $max_time)),
		'-m', $tenths->($max_time),
		'-X', $method,
		'--connect-to', join(':', '', $port, $bracket->($address), $node_port),
	);
	push @args, '-k' unless $self->verify;

	# A payload carries an unseal key to curl on its input.  The keys are
	# registered with the logger, which strikes them from every entry, so
	# what curl prints is revealed and nothing is concealed whole.
	my $opts = {
		output => 'reveal',
		stderr => 0,
		env => {CURL_HOME => undef, SSLKEYLOGFILE => undef},
	};
	if (defined($payload)) {
		$opts->{stdin} = encode_json($payload);
		push @args, '-H', 'Content-Type: application/json', '--data-binary', '@-';
	}

	my ($out, $rc) = run($opts, 'curl', @args, sprintf(
		'%s://%s:%s/v1/%s', $scheme, $bracket->($host), $port, $path
	));
	if ($rc) {
		# Verification stays on, and fails closed.  Exit 35 is any failed
		# handshake, which includes a node still starting that resets the
		# connection, so it is worded more loosely than the exits that can
		# only mean the certificate did not check out.
		return $give->(undef, sprintf(
			'the TLS handshake with %s failed, which can mean its certificate does '.
			'not match the target name %s or that the node is still starting (curl exit %d)',
			$node, $host, $rc
		)) if $rc == 35;
		return $give->(undef, sprintf(
			'TLS verification failed: the certificate that %s presented does not '.
			'verify against the target name %s (curl exit %d)',
			$node, $host, $rc
		)) if grep {$rc == $_} (51, 58, 60);
		return $give->(undef, $rc == 28
			? 'unreachable (timed out)'
			: sprintf('unreachable (curl exit %d)', $rc));
	}
	return $give->(undef, 'unreachable (no answer)') unless $out;
	my $reply = eval {decode_json($out)};
	return $give->(undef, 'answered, but not with JSON') unless CORE::ref($reply) eq 'HASH';
	return $give->($reply, undef);
}

# }}}
# _redact_unseal_keys - strike any fetched unseal key out of a message {{{
sub _redact_unseal_keys {
	my ($self, $text) = @_;
	return $text unless defined($text);
	for my $key (grep {defined($_) && length($_)} @{$self->{unseal_keys} // []}) {
		$text =~ s/\Q$key\E/<redacted>/g;
	}
	return $text;
}

# }}}
# _now - the current time in seconds; a seam for tests {{{
sub _now {
	return scalar(gettimeofday());
}

# }}}
# _pause - sleep between attempts; a seam for tests {{{
sub _pause {
	Time::HiRes::sleep($_[1]);
}

# }}}

### Private helper functions {{{

# _split_url - scheme, bare host, and port of a vault URL {{{
# The port defaults by scheme, and an IPv6 host loses its brackets.  Returns
# the empty list for anything that is not an http or https URL.
sub _split_url {
	my ($url) = @_;
	return () unless ($url // '') =~ m{^(https?)://(?:\[([^\]]+)\]|([^:/\[\]]+))(?::([0-9]+))?(?:/|$)};
	return ($1, $2 // $3, $4 || ($1 eq 'https' ? 443 : 80));
}

# }}}
# _combinations - every way to choose $size items from a list, in order {{{
# Lexicographic by position, so the first combination is the first $size
# items.  Stops at 64 combinations, which covers every choice of 3 from 8.
sub _combinations {
	my ($size, @items) = @_;
	my @found;
	my $walk;
	$walk = sub {
		my ($from, @picked) = @_;
		return if @found >= 64;
		return push(@found, [@picked]) if @picked == $size;
		for my $i ($from .. $#items) {
			last if @items - $i < $size - @picked;
			$walk->($i + 1, @picked, $items[$i]);
		}
	};
	$walk->(0);
	undef $walk;
	return @found;
}

# }}}
# _target_is_url - determine if target is in valid URL form {{{
sub _target_is_url {
	my $target = lc(shift);
	return 0 unless $target =~ qr(^https?://([^:/]+)(?::([0-9]+))?$);
	return 0 if $2 && $2 > 65535;
	my @comp = split(/\./, $1);
	return 1 if scalar(@comp) == 4 && scalar(grep {$_ =~ /^[0-9]+$/ && $_ >=0 && $_ < 256} @comp) == 4;
	return 1 if scalar(grep {$_ !~ /[a-z0-9]([-_0-9a-z]*[a-z0-9])*/} @comp) == 0;
	return 0;
}

# }}}
# _get_targets - find all matching safe targets for the provided name or url {{{
sub _get_targets {
	my $target = shift;
	unless (_target_is_url($target)) {
		my $target_vault = (Service::Vault->find(name => $target, @_))[0];
		return (undef) unless $target_vault;
		$target = $target_vault->{url};
	}
	my @names = map {$_->{name}} Service::Vault->find(url => $target, @_);
	return ($target, @names);
}
# }}}
# }}}
# }}}
1;
# vim: fdm=marker:foldlevel=1:noet
