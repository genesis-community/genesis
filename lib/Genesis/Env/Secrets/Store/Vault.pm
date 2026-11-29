package Genesis::Env::Secrets::Store::Vault;
use strict;
use warnings;

use Genesis;
use Genesis::Term;
use Service::Vault;

use vars qw($AUTOLOAD);
sub AUTOLOAD {
	my $self = shift;

	# Never propagate DESTROY methods
	return if $AUTOLOAD =~ /::DESTROY$/;

	# Strip off its leading package name (such as Employee::)
	$AUTOLOAD =~ s/^.*:://;
	$self->{service}->$AUTOLOAD(@_);
}

### Class Methods {{{

# new - crate a new Vault-based environment secrets store {{{
sub new {
	my ($class, $env, %opts) = @_;

	# validate call
	my @required_options = qw/service/;
	my @valid_options = (@required_options, qw/mount_override slug_override root_ca_override/);
	bug("No '$_' specified in call to Genesis::Env::Secrets::Store::Vault->new")
		for grep {!$opts{$_}} @required_options;
	bug("Unknown '$_' option specified in call to Genesis::Env::Secrets::Store::Vault->new")
		for grep {my $k = $_; ! grep {$_ eq $k} @valid_options} keys(%opts);

	$opts{mount_override}   //= $env->lookup('genesis.secrets_mount');
	$opts{slug_override}    //= $env->lookup(['genesis.secrets_path','params.vault_prefix','params.vault']);
	$opts{root_ca_override} //= ($env->lookup('genesis.root_ca_path','') // '') =~ s/\/$//r;

	return bless({
			env => $env,
			%opts
		},$class
	);
}

# }}}
# }}}

### Instance Methods {{{

sub env {
	$_[0]->{env}
}

sub service {
	$_[0]->{service}
}

sub default_mount {
	'/secret/'
}
sub mount {
	my $self = shift;
	unless (defined($self->{__mount})) {
		$self->{__mount} = ($self->{mount_override} || $self->default_mount);
		$self->{__mount} =~ s|^/?(.*?)/?$|/$1/|;
	}
	return $self->{__mount};
}

sub default_slug {
	my $self = shift;
	(my $slug = $self->env->name) =~ s|-|/|g;
	$slug .= "/".$self->env->type;
	return $slug
}

sub slug {
	my $self = shift;
	unless (defined($self->{__slug})) {
		$self->{__slug} = $self->{slug_override} || $self->default_slug;
		$self->{__slug} =~ s|^/?(.*?)/?$|$1|;
	}
	return $self->{__slug};
}

sub base {
	my $self = shift;
	$self->mount . $self->slug . '/';
}

sub path {
	($_[0]->base().($_[1]||'')) =~ s/\/$//r;
}

# root_ca_path - returns the root_ca_path, if provided by the environment file (env: GENESIS_ROOT_CA_PATH) {{{
sub root_ca_path {
	my $self = shift;
	unless (exists($self->{__root_ca_path})) {
		$self->{__root_ca_path} = $self->{root_ca_override} || $ENV{GENESIS_ROOT_CA_PATH} || '';
		$self->{__root_ca_path} =~ s|^/?(.*?)/?$|/$1| if $self->{__root_ca_path};
	}

	return $self->{__root_ca_path};
}

sub store_data {
	my $self = shift;
	my %opts;
	while (@_ && ref($_[0]) eq 'HASH') {
		%opts = (%opts, %{shift @_});
	}
	unless (exists $self->{__data}) {
		# The store feeds the secrets Genesis writes, so a read that failed
		# must not look like an env with nothing stored: that would hide every
		# missing secret.  Only safe saying a path holds nothing reads as empty.
		#
		# safe exports its paths in turn and stops at the first one that holds
		# nothing, naming only that path, so it is dropped and the rest are
		# exported again.  An absent root CA path then never hides the env's
		# own secrets.
		my @paths = grep {$_} ($self->base, $self->root_ca_path);
		my $canonical = sub {($_[0] // '') =~ s{/+}{/}gr =~ s{^/|/$}{}gr}; # as safe names a path
		my $data;
		while (@paths) {
			my ($json, $rc, $err) = read_json_from($self->service->query(
				{stderr => 0, exact => 1},
				'export', @paths
			));
			unless ($rc || $err) {
				$data = Service::Vault::plain_export($json, join(' and ', map {$canonical->($_)} @paths));
				last;
			}
			my ($reason, @absent) = $rc ? Service::Vault::read_failure($rc, $err) : ($err);
			my %absent = map {($canonical->($_) => 1)} @absent;
			my @rest = grep {!$absent{$canonical->($_)}} @paths;
			if (defined($reason) || @rest == @paths) {
				Service::Vault::bail_read_failure(
					eval {$self->service->endpoint} // 'the vault',
					join(' and ', map {$canonical->($_)} @paths),
					$reason // "safe said #C{".join(', ', @absent)."} held nothing, which it was not asked to read",
					join(' ', 'export', map {$canonical->($_)} @paths)
				);
			}
			@paths = @rest;
		}
		# An empty store is not cached, so secrets added after this read are
		# seen by the next one.
		$self->{__data} = $data if defined($data) && CORE::keys %$data;

		# Nothing under the base is the same case however it arrives: KV v1
		# fails the export of a path whose secrets were deleted, and KV v2
		# answers it with an empty object, because a deleted secret keeps its
		# path.  Root CA data found beside it is kept, but is not the
		# environment's own.
		my $base = $self->base =~ s{^/}{}r;
		unless (defined($data) && grep {index(s{^/}{}r, $base) == 0} CORE::keys %$data) {
			# A fresh env is expected to be empty, and callers that already
			# know the store should be empty (fresh env's purge or initial
			# add_secrets) opt out via quiet_if_empty.
			warning("Vault export returned no data for %s", $self->base)
				if $self->env->exists && !$opts{quiet_if_empty};
		}
	}
	return $self->{__data} // {};
}

sub store_paths {
	my $self = shift;
	my %opts;
	while (@_ && ref($_[0]) eq 'HASH') {
		%opts = (%opts, %{shift @_});
	}
	return CORE::keys %{$self->store_data(\%opts)};
}

sub clear_data {
	delete($_[0]->{__data})
}

sub paths {
	my $self = shift;
	return $self->service->paths(@_) unless exists($self->{__data});
	return CORE::keys %{$self->{__data}} unless @_;
	my @paths = ();
	my $base = $self->base =~ s/^\///r;
	for my $path (@_) {
		if ($path =~ /^\Q$base\E/) {
			my $spath = $path =~ s/\/$//r;
			my @sub_paths = grep {$_ =~ /^\/$spath(\/|$)/} CORE::keys %{$self->{__data}};
			push(@paths, @sub_paths);
		} else {
			# if its not under the store base, then its not in the store
			push(@paths, $self->service->paths($path));
		}
	}
	return @paths;
}

sub keys {
	my $self = shift;
	return $self->service->keys(@_) unless exists($self->{__data});
	my @paths = $self->paths(@_);
	my $base = $self->base =~ s/\/$//r;
	my @keys = ();
	for my $path (@paths) {
		if ($path =~ /^\Q$base\E(\/|$)/) {
			push (@keys, CORE::keys %{$self->{__data}{$path}})
		} else {
			push (@keys, $self->service->keys($path));
		}
	}
	return @keys;
}

# }}}

sub exists {
	my ($self, $secret) = @_;
	my ($path,$key) = split /:/, $secret->full_path, 2;
	$key = $secret->default_key unless defined($key);
	return $self->service->has($path, $key);
}

sub read   {
	my ($self, $secret) = @_;
	my $path = $secret->path;
	$path .= ":".$secret->default_key if $secret->default_key;
	my $value = $self->service->has($self->path($path))
		? $self->service->get($self->path($path))
		: undef;
	$secret->set_value($value, loaded => 1);

	if ($secret->can('format_path') && (my $format_path = $secret->format_path)) {
		my $fmt_value = $self->service->has($self->path($format_path))
			? $self->service->get($self->path($format_path))
			: undef;
		$secret->set_format_value($fmt_value);
	}
	$secret->promote_value_to_stored();
	return $secret;
}

sub write   {
	my ($self, $secret) = @_;
	my @results = ();
	if ($secret->path =~ ':') {
		$self->service->set(split(":",$self->path($secret->path),2), $secret->value);
		if ($secret->can('format_path') && (my $format_path = $secret->format_path)) {
			$self->service->set(split(":", $self->path($format_path), 2), $secret->calc_format_value);
		}
	} elsif (ref($secret->value) eq 'HASH') {
		my %values = %{$secret->value};
		for my $key ( map {(split ':', $_, 2 )[1]} $self->service->keys($self->path($secret->path))) {
			next if exists($secret->value->{$key});
			$self->service->query('rm', join(":", ($self->path($secret->path),$key)));
		}	;
		$self->service->set($self->path($secret->path), $_, $values{$_}) for CORE::keys %values;
	} else {
		my $key = $secret->default_key//'value';
		$self->service->set($self->path($secret->path), $key, $secret->value);
	}
	$secret->promote_value_to_stored() if $secret->{value};

	delete($self->{__data});
	return $secret;
}

sub fill  {
	my $self = shift;
	my %opts;
	while (@_ && ref($_[0]) eq 'HASH') {
		%opts = (%opts, %{shift @_});
	}
	my @secrets = @_;
	my $data = $self->store_data(\%opts);
	my $pause = 0;
	for my $secret (@secrets) {
		my $path = $self->path($secret->path) =~ s#/?(.*?)/?#$1#r;
		my $key = $secret->default_key;
		($path,$key) = split(":",$path,2) if $path =~ /:/;
		unless (defined($data->{$path})) {
			# Secret is not in the current vault snapshot -- clear any
			# stale in-memory value carried over from a prior fill().
			# Some safe versions omit removed paths from `safe export`
			# entirely (Linux), others include them with a null/empty
			# value (macOS); silently skipping here would leave the
			# in-memory secret asserting stored_value=<old> even after
			# the vault path was cleared, which makes
			# check_secrets/validate_secrets report 'ok' for a secret
			# that is no longer present.
			$secret->reset;
			next;
		}
		if (defined($key)) {
			$secret->set_value($data->{$path}{$key});
			if ($secret->can('format_path') && (my $format_path = $secret->format_path)) {
				my ($_path, $_key) = split(":", $self->path($format_path) =~ s/^\///r, 2);
				$secret->set_format_value($data->{$_path}{$_key})
			}
			$secret->promote_value_to_stored;
		} else {
			$secret->set_value($data->{$path}, in_sync => 1)
		}
	}
	return;
}

sub empty {
	my ($self, @secrets) = @_;
	$_->reset for @secrets;
	return;
}

sub check {
	my ($self, $secret) = @_;
	$self->read($secret) unless $secret->has_value;
	return $secret->check_value;
}

sub validate {
	my ($self, $secret) = @_;
	$self->read($secret) unless $secret->has_value;
	return $secret->validate_value;
}

sub generate {
	my ($self, $secret) = @_;
	bail "Generate not implemented for Vault store";
}

sub regenerate {
	my ($self, $secret) = @_;
	bail "Regenerate not implemented for Vault store";
}

sub remove {
	my ($self, $secret) = @_;
	bail "Remove not implemented for Vault store";
}

sub remove_all {
	my ($self, @secrets) = @_;
	bail "Remove_all not implemented for Vault store";
}

# }}}

1;
