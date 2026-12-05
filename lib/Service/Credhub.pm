package Service::Credhub;
use strict;
use warnings;

use Genesis;
use Genesis::Term;
use Genesis::State qw/envset/;
use Genesis::UI;
use JSON::PP qw/decode_json encode_json/;
use UUID::Tiny ();

### Class Methods {{{

# new - raw instantiation of a credhub object {{{
sub new {
	my ($class, $name, $base, $url, $username, $password, $ca_cert) = @_;
	Genesis::Log::register_secret($password, 'credhub-secret');
	return bless({
		name     => $name,
		base     => $base,
		url      => $url,
		username => $username,
		password => $password,
		ca_cert  => $ca_cert,
	}, $class)
}

# }}}
# from_bosh - create a credhub object from the BOSH director details {{{
sub from_bosh {
	my ($class, $bosh, %opts) = @_;
	my ($exodus, $exodus_source);

	my $exodus_vault = $opts{exodus_vault} || $bosh->exodus_vault || Service::Vault->current || Service::Vault->default;
	my $exodus_path = $opts{exodus_path} || $bosh->exodus_path;
	$exodus = $exodus_vault->get($exodus_path);
	$exodus_source = csprintf("under #C{%s} on vault #M{%s}", $exodus_path, $exodus_vault->name);
	unless ($exodus) {
		my $msg = "No exodus data found under $exodus_source";
		bail($msg) unless $opts{return_on_error};
		debug($msg);
		return;
	}

	# validate exodus data
	my @missing_keys;
	for (qw(credhub_url credhub_username credhub_password credhub_ca_cert)) {
		push(@missing_keys,$_) unless $exodus->{$_};
	}

	if (@missing_keys) {
		my $msg = sprintf(
			"Exodus data %s does not appear to be for a deployment ".
			"containing a CredHub endpoint:\n".
			"[[  Missing keys: >>%s",
			$exodus_source, join(", ", @missing_keys)
		);
		bail($msg) unless $opts{return_on_error};
		debug($msg);
		return;
	}

	return $class->new(
		$bosh->alias,
		$exodus->{credhub_base} || $opts{base} ||	"/",
		$exodus->{credhub_url},
		$exodus->{credhub_username},
		$exodus->{credhub_password},
		ca_bundle($exodus->{ca_cert}, $exodus->{credhub_ca_cert})
	);
}
# }}}
# ca_bundle - join CA certificates into one bundle the credhub CLI reads whole {{{
sub ca_bundle {
	# A part with no final newline would put its last line and the next
	# part's first on one line, and the CLI takes neither certificate.
	my $bundle = join('', map {s/\s*\z/\n/r} grep {defined($_) && /\S/} @_);
	return $bundle =~ s/^[ \t\r]*\n//mgr;
}
# }}}
# }}}

### Instance Methods {{{
sub base {$_[0]->{base} =~ s/\/?\z/\//r};

sub env {
	my $self = shift;
	return {
		CREDHUB_SERVER  => $self->{url},
		CREDHUB_CLIENT  => $self->{username},
		CREDHUB_SECRET  => $self->{password},
		CREDHUB_CA_CERT => $self->{ca_cert}
	};
}

sub preload {
	my $self = shift;
	# An export is every credential under the base, and is handed none.
	my ($out,$rc,$err) = run({
			on_success => 'conceal', on_failure => 'reveal',
			env => $self->env(),
			redact_env => 1,
			stderr => 0
		},
		'credhub', 'export', '-j', '-p', $self->base
	);
	if ($rc) {
		delete($self->{cached});
	} else {
		my $data = read_json_from($out, $rc, $err);
		my $base = $self->base();
		$self->{cached} = $rc ? {} : {(
			map {($_->{Name} =~ s/\Q$base\E//r, $_->{Value})} @{$data->{Credentials} // []}
		)};
	}
	return $self;
}

sub is_preloaded {
	my $self = shift;
	return defined($self->{cached}) && ref($self->{cached}) eq 'HASH';
}

sub has {
	my ($self,$path,$key) = @_;
	if ($self->{cached} && exists($self->{cached}{$path})) {
		return !defined($key) || exists($self->{cached}{$path}{$key});
	}
	my $data = $self->data($path);
	return "" if !defined($data) || ref($data) ne 'HASH' || $data->{error};
	return defined($data->{value}) unless defined($key);
	return ref($data->{value}) eq 'HASH' && defined($data->{value}{$key});
}

sub get {
	my ($self,$path,$key) = @_;
	my $data = ($self->{cached} && exists($self->{cached}{$path}))
		? {value => $self->{cached}{$path}}
		: $self->data($path);
	my $value = defined($key) ? $data->{value}->{$key} : $data->{value};
	return wantarray ? ($value, $data->{error}, $data->{detail}) : $value;
}

sub data {
	my ($self,$path) = @_;
	my ($out,$rc,$err) = run({
			output => 'conceal',
			env => $self->env(),
			redact_env => 1,
			stderr => 0
		},
		'credhub', 'get', '-j', '-n', $self->_full_path($path)
	);
	# What credhub prints on a failure can quote credential data, so the
	# error names the exit status and the known kinds of failure only.  A
	# credential that is not there fails the same way and is no failure to
	# `has`, so what credhub said is handed back and not shown here: a
	# caller that reports the error shows it, concealed.
	if ($rc) {
		my $said = decolorize($err // '') =~ s/\AWARNING: Two different login methods were detected.*?\n\n\n//sr;
		return {
			error  => sprintf("credhub get exited %d (%s)", $rc, Genesis::failure_kind($out, $said)),
			detail => Genesis::failure_detail('conceal', $said, $out)->{detail},
		};
	}
	return scalar(read_json_from($out,$rc,$err));
}

sub set {
	my ($self, $path, $value, $type) = @_;
	my @args = ();

	$type ||= (defined($value) && ref($value)) ? 'json' : 'value';
	if ($type eq 'certificate') {
		my @valid_keys = qw/certificate private_key root root_path/;
		my ($unused,$used,$invalid) = compare_arrays \@valid_keys, [keys %$value];
		my ($missing, $provided, $optional) = compare_arrays [qw/certificate private_key/], $used;

		# Need certificate and private_key, and one of ca or root_path.
		bail(
			"Invalid parameters specified for creating a CredHub certificate value: ".
			join(', ',@$invalid)
		) if @$invalid;
		bail(
			"You must supply the certificate and the private_key when creating ".
			"a CredHub certificate value."
		) if @$missing;
		bail(
			"You must supply either the root ca certificate (root) or the CredHub path ".
			"to the root ca (root_path) when creating a certificate, but not both."
		) if scalar(@$optional) != 1;

		push @args, '-c', $value->{certificate};
		push @args, '-p', {redact => $value->{private_key}};
		push @args, '-r', $value->{root} if defined($value->{root});
		push @args, '-m', $value->{root_path} if defined($value->{root_path});

	} elsif ($type eq 'ssh' || $type eq 'rsa') {
		my @valid_keys = qw/public_key private_key/;
		my ($missing,$provided,$invalid) = compare_arrays \@valid_keys, [keys %$value];

		bail(
			"Invalid parameters specified for creating a CredHub %s value: %s",
			uc($type), join(', ',@$invalid)
		) if @$invalid;
		bail(
			"You must supply the %s when creating a Credhub %s value",
			sentence_join(@$missing), uc($type)
		) if @$missing;

		push @args, '-u', $value->{public_key};
		push @args, '-p', {redact => $value->{private_key}};

	} elsif ($type eq 'user' || $type eq 'password') {
		my @valid_keys = ('password');
		push @valid_keys, 'username' if $type eq 'user';
		my ($missing,$provided,$invalid) = compare_arrays \@valid_keys, [keys %$value];

		bail(
			"Invalid parameters specified for creating a CredHub %s value: %s",
			uc($type), join(', ',@$invalid)
		) if @$invalid;
		bail(
			"You must supply the %s when creating a Credhub %s value",
			sentence_join(@$missing), uc($type)
		) if @$missing;

		push @args, '-z', $value->{username} if defined($value->{username});
		push @args, '-w', {redact => $value->{password}};

	} elsif ($type eq 'json') {
		bail(
			"You must specify a HASH or an ARRAY as the value when creating a CredHub ".
			"json value"
		) unless ref($value) =~ /^(ARRAY|HASH)$/;
		push @args, '-v', {redact => encode_json($value)};

	} elsif ($type eq 'value') {
		bail(
			"You must specify a non-empty string when creating a CredHub ".
			"'value' value"
		) unless defined($value) and ref($value) eq '' && $value ne '';
		# run() hands arguments to the shell positionally, so a value is data
		# and a $ inside it (a bcrypt or crypt hash, say) needs no escaping.
		push @args, '-v', {redact => $value};

	} else {
		bail(
			"Unknown CredHub type: $type - expecting one of: certificate, rsa, ssh, ".
			"user, password, json, or value"
		);
	}
	unshift @args, "-n", $self->_full_path($path), "-t", $type;
	# credhub is handed the value and can echo it, so both outcomes are
	# concealed.
	my ($out,$rc, $err) =run({
			output => 'conceal',
			env => $self->env(),
			redact_env => 1,
			stderr => 0
		},
		'credhub', 'set', '-j', @args
	);
	return ($out, $rc, $err) if wantarray;

	bail(
		Genesis::failure_detail('conceal', $out, $err),
		"Could not create the Credhub %s value for path #c{%s}: credhub exited %d (%s)",
		$type eq 'value' ? 'secret' : $type,
		$path, $rc, Genesis::failure_kind($out, $err)
	) if $rc;
	my $result = read_json_from($out, $rc, $err);
	# Cache the value credhub returned, except when it's redacted.
	# Older credhub CLIs returned the actual value in the set
	# response; newer ones return "<redacted>".  When we see the
	# redacted sentinel, drop the cache entry so the next get() pulls
	# the live value from credhub for verification.
	if (defined($self->{cached})) {
		if (defined($result->{value}) && $result->{value} ne '<redacted>') {
			$self->{cached}{$path} = $result->{value};
		} else {
			delete $self->{cached}{$path};
		}
	}
	return ($result->{id});
}

sub paths {
	my ($self,$filter) = @_;
	my @filter = ();
	if (!  defined($filter)) {
		push(@filter, '-n', $self->base());
	} elsif ($filter && ref($filter) eq "") {
		push(@filter, '-n', $self->_full_path($filter));
	}

	# A listing gives names, and is handed no credential.
	my ($paths, $rc, $err) = read_json_from(run({
			output => 'reveal',
			env => $self->env(),
			redact_env => 1,
			stderr => 0,
		},
		'credhub', 'find', '-j', @filter
	));
	if ($rc) {
		$err = decolorize($err) =~ s/\AWARNING: Two different login methods were detected.*?\n\n\n//sr =~ s/^\s+|\s+\z//gr;
		bail(
			Genesis::failure_detail('reveal', $err),
			"Could not list CredHub paths under #c{%s}: credhub exited %d (%s)",
			defined($filter) ? $filter : $self->{base},
			$rc, Genesis::failure_kind($err)
		) unless $err =~ /^No credentials exist which match/;
		return ();
	}
	return
		grep {ref($filter) ne "Regexp" || $_ =~ $filter}
		map {$_->{name}}
		@{$paths->{credentials}};
}

sub keys {
	bug "Service::Credhub::keys method not supported";
}

sub delete {
	my ($self,$name) = @_;
	# A deletion names a credential, and is handed none.
	return run({
			output => 'reveal',
			env => $self->env(),
			redact_env => 1,
			stderr => 0
		},
		'credhub', 'delete', '--name', $self->_full_path($name)
	);
}

sub delete_all {
	my ($self,$path) = @_;
	return run({
			output => 'reveal',
			env => $self->env(),
			redact_env => 1,
			stderr => 0
		},
		'credhub', 'delete', '--path', $self->_full_path($path)
	);
}

sub query {
	my ($self,$path,%params) = @_;

	my @args;
	push @args, '-X', uc(delete($params{_method}))
		if defined $params{_method};
	push @args, '-d', {redact => delete($params{_data})}
		if defined $params{_data};
	# TODO: extract uri-encoded query params out of %params
	# The API's reply can be any credential, and so can the data sent, so
	# both outcomes are concealed.
	my ($out, $rc, $err) = run({
			output => 'conceal',
			env => $self->env(),
			redact_env => 1,
			stderr => 0
		},
		'credhub', 'curl', '--path', "$path", @args
	);
	bail(
		Genesis::failure_detail('conceal', $out, $err),
		"CredHub request to #C{%s} failed: credhub exited %d (%s)",
		$path, $rc, Genesis::failure_kind($out, $err)
	) if $rc;
	return scalar(read_json_from($out, 0, ''));
}

sub _full_path {
	my ($self,$path) = @_;
	return $self->{base} unless $path;
	return $path if ($path =~ /^\//);
	# base() ends in exactly one slash, so a root base gives /name, not //name.
	return $self->base . $path;
}

# The credhub CLI's commands and their aliases, and the options its
# commands take, split by whether they take a value, for passthrough_args.
# A word is shown only in the place it can stand in, and an option that is
# not listed may take the next word as its value, so it and everything
# after it are shown by length.
our @CREDHUB_COMMANDS = qw/
	api login logout get set generate regenerate bulk-regenerate delete find
	export import interpolate curl get-permission set-permission
	delete-permission update-permission version help
	a l o g s n r d f e i
/;
our $CREDHUB_ARGS = {
	commands => \@CREDHUB_COMMANDS,
	flags => [qw/
		-j --output-json -q --quiet --skip-tls-validation -h --help --version
		--include-special --exclude-number --exclude-upper --exclude-lower
		--self-sign --is-ca --no-overwrite --sso
	/],
	options => [qw/
		-n --name -t --type -w --password -v --value -u --username -p
		--private --public --path -c --certificate --common-name -r --root
		-m --ca --ca-name -k --key-length -l --length -s --server
		--client-name --client-secret --ca-cert -d --duration -a --actor
		-o --operations -f --file
	/],
};

sub execute {
	my ($self,$cmd,@args) = @_;
	# The arguments come from the operator and can carry a credential, so
	# only flags and credhub's own command names stay in view.
	# What the operator asked for can be any credential, so where it is
	# captured it is concealed.
	return run({
			output => 'conceal',
			env => $self->env(),
			interactive => 1,
			redact_env => 1,
			stderr => 0
		},
		'credhub', Genesis::passthrough_args($CREDHUB_ARGS, $cmd, @args)
	);
}

# TODO: export, import
# }}}
1;
