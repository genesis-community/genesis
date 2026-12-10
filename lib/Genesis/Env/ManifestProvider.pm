package Genesis::Env::ManifestProvider;

use strict;
use warnings;

use base 'Genesis::Base';

use Genesis;
use JSON::PP qw/encode_json decode_json/;
use Time::HiRes qw/gettimeofday/;
use Data::Dumper;

# What a listed vault path holds where another secret's value belongs: spruce
# writes REDACTED, and graft the inner secret's path in angle brackets.
use constant UNBUILT_VAULT_PATH => qr/REDACTED|<[^<>]*>/;

### Class Methods {{{
# accessor methods for each Manifest type - dynamically built {{{
my $manifest_types = {};
{
	my $search   = __FILE__ =~ s/ManifestProvider.pm/Manifest\/[A-Z]*.pm/r;
	my $lib_base = __FILE__ =~ s/^(.*\/)Genesis\/Env\/ManifestProvider.pm/$1/r;

	for my $pkg_file (glob $search) {
		my $pkg = substr($pkg_file,length($lib_base),length($pkg_file)-length($lib_base)-3);
		$pkg =~ s/\//::/g;
		eval "require $pkg";
		my $method = $pkg->type();
		$manifest_types->{$method} = $pkg;
		no strict 'refs';
		*$method = sub {
			my ($self, %opts) = @_;
			my $type = $method;
			my $subset = delete($opts{subset});
			$type .= "_$subset" if $self->valid_subset($subset);
			$self->{manifests}{$type} //= $pkg->new(
				$self, $subset
			);
			$self->{manifests}{$type}->notify(
				$opts{notification}
			) if $opts{notify} || $opts{notification};
			$self->{manifests}{$type};
		}
	}
}
# }}}
# new - return a new blank ManifestProvider {{{
sub new {
	my ($class, $env) = @_;
	return bless({
		env        => $env,
		manifests  => {},
		deployment => undef
	}, $class);
}

# }}}
# without_credhub_writes - entomb by name alone, writing nothing to CredHub {{{
sub without_credhub_writes {
	$_[0]->{no_credhub_writes} = 1;
	return $_[0];
}

# }}}
# writes_credhub - whether entombing this provider's manifests writes CredHub {{{
sub writes_credhub {
	return !$_[0]->{no_credhub_writes};
}

# }}}
# entombment_results - the counts the last entombing of this provider tallied {{{
sub entombment_results {
	return $_[0]->{entombment_results};
}

# }}}
# known_types - return the list of known manifest type (dynamically determined) {{{
sub known_types {
	my @types = keys %$manifest_types;
	@types = grep {$_ !~ /entombed/} @types
		if ($_[0]->env->use_create_env);
	@types = grep {$_ !~ /vaultif/} @types
		unless ($_[0]->env->kit->uses_credhub);
	return map { $_ => $manifest_types->{$_}->description // 'No description given' } @types;
}

# }}}
# known_subsets - return the list of subset names that can be requested {{{
sub known_subsets {
	my %subsets = %{$_[0]->_subset_plans};
	return map { $_ => $subsets{$_}{description} } keys %subsets;
}
# }}}
# }}}

### Public Instance Methods {{{
# Accessors: env {{{
sub env {$_[0]->{env}}

# }}}
# set_deployment - set the default deployment manifest {{{
sub set_deployment {
	my ($self,$type) = @_;
	bug(
		"Manifest type $type is not deployable"
	) unless $manifest_types->{$type} && $manifest_types->{$type}->deployable;
	$self->{deployment} = $type;
	return $self;
}

# }}}
# deployment - return the manifest builder for the default deployment type {{{
sub deployment {
	my $self = shift;
	# FIXME: should this set/cache the deployment type to $self->{deployment}?  What are the implications?
	my $deployment_type = $self->{deployment}//$self->env->deployment_manifest_type;
	$self->$deployment_type(@_);
}

# }}}
# base_manifest - the manifest to use to look data up (ie not entombified) {{{
sub base_manifest {
	my ($self, @args) = @_;
	my $lookup_type = $self->_memoize(sub {
		return $_[0]->env->is_vaultified ? 'vaultified' : 'unredacted';
	});

	$self->$lookup_type(@args);
}

# }}}
# cached_or_build - reuse any already-built variant in the listed types {{{
# otherwise build the first one.  Always returns an unsubsetted
# manifest; chain ->subset_of('foo') for a slice.
#
# Use when the data you need is invariant across manifest variants
# (e.g. releases:, stemcells:) so you can skip rendering a richer
# variant just to read a section identical in the cheaper one.  The
# sentinel 'deployment' is rewritten to $env->deployment_manifest_type
# so callers don't have to repeat that resolution.
#
#   $mfp->cached_or_build(qw/unredacted deployment/);
#       # if either is cached, return it; else build unredacted.
#
# A variant is "cached" when its in-memory Manifest object has data
# populated (built this run) or a file populated (loaded at
# construction time from on-disk cache).
sub cached_or_build {
	my ($self, @types) = @_;
	bug("cached_or_build: at least one manifest type required") unless @types;

	# Resolve 'deployment' sentinel + dedup (a non-vaultified env's
	# deployment_manifest_type can equal 'unredacted').
	my %seen;
	@types = grep { !$seen{$_}++ }
	         map  { $_ eq 'deployment' ? $self->env->deployment_manifest_type : $_ }
	         @types;

	for my $type (@types) {
		my $m = $self->{manifests}{$type};
		return $m if $m && ($m->has_data || $m->has_file);
	}
	my $first = $types[0];
	return $self->$first;
}
# }}}
# reset - reset all stored and cached manifests {{{
sub reset {
	my ($self) = @_;
	delete($self->{manifests}{$_})->reset for (keys %{$self->{manifests}});
	delete($self->{$_}) for (grep {$_ =~ /^__/} keys %$self);
	# The env caches the files its blueprint chose, and a blueprint can
	# choose them from the configs that changed, so it runs again too.
	delete($self->env->{__kit_files});
	$self->{deployment}=undef;
	unlink($_) for (glob $self->env->workpath()."/manifest-".$self->env->name."-*");
	return $self;
}

# }}}
# }}}

### Protected Instancre Methods - should only be called by ManifestProvider and Manifest objects {{{
# merge - create a merged manifest {{{
sub merge {
	my ($self,$manifest,$sources,$options,$env_vars) = @_;

	my %option_defaults = (
		eval => 'full',
		multidoc => 1,
		gopatch => 1
	);
	my %options = (%option_defaults,%$options);
	$env_vars //= {};

	# Before any spruce run, because every reader of an operator below
	# assumes the (( op args )) form.
	$self->env->_refuse_operator_call_form;

	$self->env->notify($manifest->get_build_notice)
		if $manifest->has_notice && ! $self->{suppress_notification};

	trace(
		"%s - merging manifest in %s:\n\nSources:\n%s\n\nOptions:\n%s\n\nEnvironment:\n%s",
		ref($manifest),
		$manifest->_generate_file_name(),
		join("\n", map {"  $_"} @$sources),
		join("\n",
			map {"  $_->[0]: $_->[1]"}
			map {$options{$_} ? [$_,$options{$_}] : [$_,"#i{<null>}"]}
			keys %options
		),
		# The merge environment carries CREDHUB_SECRET, so values are shown
		# only for the keys run() would show; see Genesis::_traced_env_value.
		join("\n",
			map {"  $_->[0]: $_->[1]"}
			map {$env_vars->{$_} ? [$_,Genesis::_traced_env_value($_, $env_vars->{$_})] : [$_,"#i{<null>}"]}
			keys %$env_vars
		)
	);

	my ($out, $errors, $warnings) = ();

	my @merge_opts = ();
	push @merge_opts, "--multi-doc" if $options{multidoc};
	push @merge_opts, "--go-patch"  if $options{gopatch};
	push @merge_opts, "--skip-eval" if $options{eval} eq "no";

	pushd $self->env->path;

	# Whether the merged manifest holds resolved secrets is its type's to
	# know, so the type declares what the merge may expose.
	my $exposure = $manifest->merge_exposure;

	if ($options{eval} eq 'adaptive') {
		# TODO - pass in options to adaptive merge
		($out, $warnings) = $self->_adaptive_merge({env => $env_vars, output => $exposure}, @$sources);
	} else {
		my $descriptor = sprintf(
			"%s manifest for %s/%s environment",
			$manifest->type, $self->env->name, $self->env->type
		);
		# spruce's errors can quote a resolved value, so a failure's message
		# reports the exit status, the known kinds of failure, and the paths
		# spruce named as far as they can be checked.  What spruce said, with
		# each path whole and its reason, goes as the error's detail.
		($out,my $rc, my $err) = run({
				output => $exposure,
				stderr => 0,
				env => $env_vars
			},
			'spruce', 'merge', @merge_opts, @$sources
		);
		bail({raw => 1}, Genesis::failure_detail($exposure, $err), "#R{%s}: spruce exited %d (%s)%s",
			"Unable to merge $descriptor", $rc, Genesis::failure_kind($out, $err),
			_failure_paths($err, @$sources)
		) if $rc;
	}
	popd;
	$out =~ s/\s*\z//ms; # no terminating blank lines

	my ($data, $file) = ();
	unless ($errors) {
		$file = $manifest->_generate_file_name();
		debug(
			"saving manifest to %s [%d bytes]",
			$file,
			length($out)
		);
		mkfile_or_fail($file, 0664, $out);
		$data=load_yaml_file($file);
	}

	return ($data, $file, $warnings, $errors);
}

# }}}
# get_subset - create a manifest based on the subset of an existing manifest {{{
sub get_subset {
	my ($self, $manifest, $subset, $req) = @_;
	my $src_manifest = $self->can($manifest->type)->($self);

	# The already-existant alternative source is already resolved at this point
	$self->env->notify($manifest->get_build_notice)
		if $manifest->has_notice && ! $self->{suppress_notification};
	my $subset_plan = $self->_subset_plans()->{$subset};
	bail("Unknown subset '%s' requested for manifest %s", $subset, $manifest->type)
		unless keys %$subset_plan;
	my @valid_operators = qw/include exclude fetch/;
	my %operators = %{$subset_plan}{
		grep { exists $subset_plan->{$_} }
		@valid_operators};

	bail(
		"Invalid subset '%s' requested for manifest %s: valid operators are %s",
		$subset, $manifest->type,
		join(', ', @valid_operators)
	) unless keys %operators;
	bail(
		"Too many selections specified for subset '%s' in manifest %s",
		$subset, $manifest->type
	) if keys %operators > 1;
	my $operator = (keys %operators)[0];

	my $selection = $subset_plan->{$operator};
	if ($req eq 'data') {
		my $src = $src_manifest->data;
		my $data = undef;
		if ($operator eq 'include') {
			$data = {%{$src}{@$selection}};
		} elsif ($operator eq 'exclude') {
			$data = $src; #will be decoupled and pruned down below
		} elsif ($operator eq 'fetch') {
			$data = exists($src->{$selection->{key}})
			? $src->{$selection->{key}}
			: $selection->{default};
		} else {
			bug("Invalid subset operator '$operator'") # Should never reach here
		}
		my $new_data = decode_json(encode_json($data)); # deep-copy made easy

		if ($operator eq 'exclude') {
			delete($new_data->{$_}) for (@$selection);
		}
		return ($new_data,undef)
	} else {
		my $src = $src_manifest->file;
		my $file = $manifest->_generate_file_name();
		pushd $self->env->path;
		my @cmd = undef;
		if ($operator eq 'include') {
			@cmd = (
				'fin="$1";fout="$2"; shift 2; spruce merge --skip-eval "$@" "$fin" > "$fout"',
				$src, $file, map {('--cherry-pick', $_)} @{$selection}
			);
		} elsif ($operator eq 'exclude') {
			@cmd = (
				'fin="$1";fout="$2"; shift 2; spruce merge --skip-eval "$@" "$fin" > "$fout"',
				$src, $file, map {('--prune', $_)} @{$selection}
			);
		} elsif ($operator eq 'fetch') {
			@cmd = (
				sprintf(
					'spruce json "$1" | jq \'."%s"//%s\' | spruce merge --skip-eval > "$2"',
					$selection->{key}, JSON::PP->new->allow_nonref->encode($selection->{default})
				), $src, $file
			);
		} else {
			bug("Invalid subset operator '$operator'")
		}
		# The subset goes to a file, so a success prints nothing; the source
		# can be an evaluated manifest, which a failure can quote.
		my ($out, $rc, $err) = run({on_success => 'reveal', on_failure => 'conceal', stderr => 0}, @cmd);
		popd;

		bail (Genesis::failure_detail('conceal', $err),
			"Could not get subset %s from %s manifest: exited %d (%s)",
			$subset, $src_manifest->type, $rc, Genesis::failure_kind($out, $err)
		) if $rc;
		return (undef, $file);
	}
}

# }}}
# _failure_paths - the checked paths a failed merge named, as message text {{{
#
# See Genesis::spruce_error_paths: only paths made of the merged files' own
# keys are shown.
sub _failure_paths {
	my ($err, @files) = @_;
	my @paths = Genesis::spruce_error_paths($err, @files);
	return '' unless @paths;
	return "\n\nSpruce could not resolve:\n".join("\n", map {"  - $_"} @paths);
}

# }}}
# initiation_file - create the initiation file for merging kit manifest, return path {{{
sub initiation_file {
	return $_[0]->_memoize( sub {
		return $_[0]->env->_init_yaml_file();
	});
}

# }}}
# kit_files - return the list of files from the kit as per the blueprint {{{
sub kit_files {
	# FIXME: this takes about 2 seconds, which is a noticable delay
	return @{$_[0]->_memoize( sub {
		my $self = shift;
		$self->env->notify({pending => 1}, "determining manifest fragments for merging...")
			unless $self->{suppress_notification};
		my $tstart = gettimeofday;
		my $files = [$self->env->kit_files('absolute')];
		info("#G{done}".pretty_duration(gettimeofday-$tstart,0.5,2)) unless $self->{suppress_notification};
		return $files;
	})};
}

# }}}
# cloud_config_files - return the cloud config files needed for the manifest build {{{
sub cloud_config_files {
	my ($self, %options) = @_;
	my $optional = $options{optional} ? 1 : 0;
	my $token = "__cloud_config_files_$optional";
	return @{$self->_memoize( $token, sub {
		return [$_[0]->env->_cc_yaml_files($optional)]
	})};
}

# }}}
# environment_files - return the local environment files for the manifest build {{{
sub environment_files {
	return @{$_[0]->_memoize( sub {
		return [$_[0]->env->actual_environment_files()];
	})};
}

# }}}
# conclusion_file - create and return the file that conclused the files to build the manifest {{{
sub conclusion_file {
	return $_[0]->_memoize( sub {
		return $_[0]->env->_cap_yaml_file();
	});
}

# }}}
# full_merge_env - return the full environment variables configuration for merging manifests {{{
sub full_merge_env {
	return $_[0]->_memoize( sub {
		return {$_[0]->env->get_environment_variables('manifest')};
	});
}

# }}}
# valid_subset - returns true if the given subset, errors out otherwise {{{
sub valid_subset {
	my ($self, $subset) = @_;
	return unless defined($subset);
	return 1 if in_array($subset, keys %{$self->_subset_plans});
	bug("Invalid subset '$subset' requested for manifest")
}

# }}}
# vault_paths - list all secrets used in the manifest {{{
sub vault_paths {
	my ($self, %opts) = @_;

	my $file = '';
	if ($opts{data}) {
		$file = tmpfile(
			dir => $self->env->workpath,
			ext => '.yml',
			template => 'manifest-XXXXXXXX'
		);
		save_to_yaml_file($opts{data}, $file);
	} elsif ($opts{file}) {
		$file = $opts{file};
	} elsif ($opts{manifest}) {
		$file = $opts{manifest}->file
	} else {
		$file = $self->unevaluated(
			notify=>$opts{notify}//1
		)->file;
	}
	pushd $self->env->path;
	# spruce vaultinfo evaluates every operator while walking, so a
	# leftover `(( grab X ))` whose target was pruned in a later
	# multidoc page bails the whole pass.  Try the original file first:
	# blanking non-vault operators destroys grab/concat chains that feed
	# vault operator arguments (eg `(( vault meta.x ":ca_cert" ))` where
	# meta.x is `(( grab ... ))`), yielding bogus paths like `/:ca_cert`.
	# Only fall back to a sanitized copy when spruce cannot walk the
	# original.
	my %run_env = ($self->env->get_environment_variables);
	# `spruce vaultinfo | spruce json` swallows a vaultinfo failure:
	# with no `set -o pipefail`, bash reports the exit code of the
	# LAST command in the pipe.  `spruce json` exits 0 on the empty
	# stdin it gets when vaultinfo fails, so a genuine failure looks
	# like success and the caller tries to JSON-decode vaultinfo's
	# plain-text error output.  `set -o pipefail` makes $rc reflect
	# vaultinfo's real exit status.
	my ($out, $rc) = run({output => 'reveal', stderr => "&1", env => {%run_env}},
		'set -o pipefail; spruce vaultinfo "$1" | spruce json', $file
	);
	my $json;
	$json = eval {read_json_from($out)} if $rc == 0;
	unless (ref($json) eq 'HASH' && ref($json->{secrets}) eq 'ARRAY') {
		# The original manifest has a node spruce can't resolve (most
		# often a dangling `(( grab ))` left over from a multidoc page
		# whose target was pruned by a later page).  Rather than
		# blanking every non-vault operator -- which would also erase
		# any grab/concat chain that composes a vault operator's own
		# base path -- prune only the specific node(s) spruce reports
		# as unresolvable and retry.  This keeps operator-computed
		# vault paths (eg kits that build meta.x.vault.config via
		# grab/concat) intact.
		my $working_file = $file;
		for (1..10) {
			my ($verr, $vrc) = run({output => 'reveal', stderr => "&1", env => {%run_env}},
				'spruce vaultinfo "$1"', $working_file
			);
			last unless $vrc;
			my @unresolvable = ($verr//'') =~ /^\s*-\s*\$\.(\S+?):/mg;
			last unless @unresolvable;

			my $pruned_file = tmpfile(
				dir      => $self->env->workpath,
				ext      => '.yml',
				template => 'vaultinfo-pruned-XXXXXXXX',
			);
			my (undef, $prc) = run({output => 'reveal', stderr => "&1", env => {%run_env}},
				'fin="$1";fout="$2"; shift 2; spruce merge --skip-eval "$@" "$fin" > "$fout"',
				$working_file, $pruned_file, map {('--prune', $_)} @unresolvable
			);
			last if $prc;
			$working_file = $pruned_file;

			($out, $rc) = run({output => 'reveal', stderr => "&1", env => {%run_env}},
				'set -o pipefail; spruce vaultinfo "$1" | spruce json', $working_file
			);
			$json = eval {read_json_from($out)} if $rc == 0;
			last if ref($json) eq 'HASH' && ref($json->{secrets}) eq 'ARRAY';
		}
	}
	unless (ref($json) eq 'HASH' && ref($json->{secrets}) eq 'ARRAY') {
		# Last resort: blank every non-vault operator.  This can still
		# corrupt operator-computed vault paths, but only applies when
		# targeted pruning above could not make the manifest walkable.
		my $sanitized = slurp($file);
		$sanitized =~ s{\(\(\s*(\w[\w-]*)([^)]*?)\)\)}{
			$1 eq 'vault' ? "(( $1$2))" : '""';
		}ges;
		my $sanitized_file = tmpfile(
			dir      => $self->env->workpath,
			ext      => '.yml',
			template => 'vaultinfo-XXXXXXXX',
		);
		mkfile_or_fail($sanitized_file, 0644, $sanitized);
		$json = read_json_from(run({
				output => 'reveal',
				onfailure => "Unable to determine vault paths from ".$self->env->name." manifest",
				stderr => "&1",
				env => {%run_env}
			},
			'set -o pipefail; spruce vaultinfo "$1" | spruce json', $sanitized_file
		));
	}
	popd;

	bail(
		"Expecting spruce vaultinfo to return an array of secrets, got this instead:\n\n".
		Dumper($json)
	) unless ref($json) eq 'HASH' && ref($json->{secrets}) eq 'ARRAY' ;

	my %secrets_map = map {
		(($_->{key} =~ /^\// ? '':'/').$_->{key}, $_->{references})
	} @{$json->{secrets}};
	return \%secrets_map
		if $opts{as_reported} || !grep {$_ =~ UNBUILT_VAULT_PATH} keys %secrets_map;
	return $self->_build_nested_vault_paths(\%secrets_map, $file, notify => $opts{notify} // 1);
}

# }}}
# }}}

### Private Instance Methods {{{
# _subset_plans - defines the available subsets {{{
sub _subset_plans {
	return $_[0]->_memoize( sub {
		return {
			credhub_vars => {
				description => "The list of variable and credhub lookups used in the manifest",
				include     => [qw(variables bosh-variables)]
			},
			bosh_vars => {
				description => "BOSH variables in a format suitable for bosh-cli deploy command (--vars-file|-l)",
				fetch       => {key => 'bosh-variables', default => {}}
			},
			pruned => {
				description => "Manifest with the Genesis-specific keys pruned - suitable for use with BOSH deploy",
				exclude     => [$_[0]->env->prunable_keys]
			},
			releases => {
				description => "YAML file containing the array of BOSH releases used in the deployment",
				include     => ['releases']
			},
		}
	});
};

# }}}
# _spruce_path_value - what an unevaluated document holds at a path spruce named {{{
#
# spruce joins a path's components with dots and escapes none, so a key that
# holds a dot, or is one, cannot be told from two components by its text.
# The document says which it is: at a map the longest key that begins what is
# left of the path is tried first, and at a list an item's index, name, key
# or id.
sub _spruce_path_value {
	my ($what, $path) = @_;
	my $slot = _spruce_path_slot(\$what, $path);
	return $slot ? $$slot : undef;
}

# }}}
# _spruce_path_slot - where an unevaluated document holds a path spruce named {{{
#
# The walk _spruce_path_value describes, handing back a reference to the
# place in the document, so what is held there can be replaced.
sub _spruce_path_slot {
	my ($slot, $path) = @_;
	return $slot unless defined($path) && length($path);

	my $what = $$slot;
	my @labels;
	if (ref($what) eq 'HASH') {
		@labels = map {[$_, \$what->{$_}]} sort {length($b) <=> length($a) || $a cmp $b} keys %$what;
	} elsif (ref($what) eq 'ARRAY') {
		for my $i (0 .. $#$what) {
			my $item = $what->[$i];
			push @labels, [$_, \$what->[$i]] for grep {defined && !ref}
				(ref($item) eq 'HASH' ? @{$item}{qw/name key id/} : ()), $i;
		}
	}

	for my $label (@labels) {
		my ($name, $held) = @$label;
		next unless length($name) && index($path, $name) == 0;
		my $rest = substr($path, length($name));
		next unless $rest eq '' || $rest =~ s/^\.//;
		my $found = _spruce_path_slot($held, $rest);
		return $found if $found && defined $$found;
	}
	return undef;
}

# }}}
# _build_nested_vault_paths - list a path built from another secret as what it is {{{
#
# Each secret already listed is swapped, where the manifest reads it, for a
# marker, and spruce is asked again: a built path then names, by marker, the
# secrets it is built from, and only those are read.
sub _build_nested_vault_paths {
	my ($self, $reported, $file, %opts) = @_;

	my (%listed, %waiting);
	for my $path (keys %$reported) {
		if ($path =~ UNBUILT_VAULT_PATH) {
			$waiting{$_} = undef for @{$reported->{$path} || []};
		} else {
			$listed{$path} = [@{$reported->{$path} || []}];
		}
	}

	my $doc = load_yaml_file($file);
	my (%marker, %secret_of, %marked, %value);
	while (%waiting && ref($doc) eq 'HASH') {
		for my $path (sort keys %listed) {
			for my $where (grep {!$marked{$_}++} @{$listed{$path}}) {
				my $slot = _spruce_path_slot(\$doc, $where) or next;
				next if ref($$slot);
				$marker{$path} //= sprintf('__genesis_secret_%d__', scalar(keys %marker) + 1);
				$secret_of{$marker{$path}} = $path;
				$$slot = $marker{$path};
			}
		}

		my $found = $self->vault_paths(data => $doc, as_reported => 1, notify => 0);
		my $built = 0;
		%waiting = ();
		for my $key (sort keys %$found) {
			my ($path, $missing) = ($key, undef);
			for my $mark ($key =~ /(__genesis_secret_\d+__)/g) {
				my $secret = $secret_of{$mark};
				$value{$secret} = $self->env->vault->get($secret) unless exists $value{$secret};
				my $part = $value{$secret};
				$missing //= $secret unless defined($part) && !ref($part) && length($part);
				$path =~ s/\Q$mark\E/$part/ unless $missing;
			}
			if ($missing || $path =~ UNBUILT_VAULT_PATH) {
				$waiting{$_} = $missing for @{$found->{$key} || []};
				next;
			}
			$path =~ s{^/+}{/};
			$built += grep {!$marked{$_}} @{$found->{$key} || []};
			$listed{$path} = [uniq(@{$listed{$path} || []}, @{$found->{$key} || []})];
		}
		last unless $built;
	}
	return \%listed unless %waiting;

	my $said = sprintf(
		"The vault path of %s read in %s cannot be worked out, so %s left out:\n%s",
		(keys %waiting == 1 ? ('a secret', $self->env->name, 'it is')
			: (scalar(keys %waiting).' secrets', $self->env->name, 'they are')),
		join("\n", map {sprintf(
			"  - %s: built from %s", $_,
			defined($waiting{$_}) ? "$waiting{$_}, which vault does not hold"
				: "another secret's value, which could not be followed"
		)} sort keys %waiting)
	);
	$opts{notify} ? warning("%s", $said) : debug("%s", $said);
	return \%listed;
}

# }}}
# _adaptive_merge - merge as much as possible, deferring anything unmergible {{{
sub _adaptive_merge {
	my $self = shift;
	my %opts = ref($_[0]) eq 'HASH' ? %{shift()} : ();
	my @files = (@_);

	# What the merged manifest and spruce's errors may expose comes with the
	# options, from the caller that knows what is being merged.
	my ($out,$rc,$err) = run({stderr=>0, %opts}, 'spruce merge --multi-doc --go-patch "$@"', @files);
	# What spruce printed alongside a successful merge is not handed on.
	return (wantarray ? ($out, undef) : $out) unless $rc;

	my $orig_errors = join("\n", grep {$_ !~ /^\s*$/} lines($err));

	# What spruce says of a merge that fails for good goes with the error as
	# its detail, declared as the caller declared the merge's error output.
	my (undef, $exposure) = Genesis::_declared_exposure({%opts});

	# A path taken from spruce's errors is traced only once it is shown to
	# be made of the merged files' keys; see Genesis::spruce_error_paths.
	# Where secrets are traced on purpose it is traced as spruce gave it.
	my $checked = sub {
		my $path = shift;
		return $path // '' if Genesis::secrets_traced();
		my ($ok) = Genesis::spruce_error_paths(" - \$.$path: x", @files);
		return $ok // sprintf('<unchecked path:%d bytes>', length($path // ''));
	};
	my $contents = '';
	for my $content (map {slurp($_)} @files) {
		$contents .= "\n" unless substr($contents,-1,1) eq "\n";
		$contents .= "---\n" unless substr($content,0,3) eq "---";
		$contents .= $content;
	}
	# Nothing is resolved in a merge that skips evaluation, so this one is
	# revealed whatever the caller declared for the evaluated merge.
	my ($uneval_json, $uneval_rc, $uneval_err) = run(
		{ %opts, stderr => 0, on_success => 'reveal', on_failure => 'reveal' },
		'set -o pipefail; spruce merge --multi-doc --go-patch --skip-eval "$@" | spruce json', @files
	);
	bail(Genesis::failure_detail('reveal', $uneval_err),
		"Unable to merge files without evaluation: spruce exited %d (%s)",
		$uneval_rc, Genesis::failure_kind($uneval_json, $uneval_err)
	) if $uneval_rc;
	my $uneval = read_json_from($uneval_json, 0, '');

	my $attempt=0;
	while ($attempt++ < 5 and $rc) {
		my @errs = map {$_ =~ /^ - \$\.([^:]*): (.*)$/; [$1,$2]} grep {/^ - \$\./} lines($err);
		for my $err_details (@errs) {
			my ($err_path, $err_msg) = @{$err_details};
			my $val = _spruce_path_value($uneval, $err_path);
			my $orig_err_path = $err_path;
			my $replaced = 0;
			WANDER: while (! $val) {
				trace "[adaptive_merge] Couldn't find direct dereference error, backtracing %s", $checked->($err_path);
				# Up to the parent, by its last component: a key named for a
				# dot ends the path in dots, and those go with it.
				unless ($err_path =~ s/\.+[^.]*$// || $err_path =~ s/^[^.]+$//) {
					if ($err_details->[1] =~ /^secret (.*) not found/) {
						my $err_vault_path = $1;
						trace "[adaptive_merge] vault path not found in merged manifest, looking in original content";
						my $key = $err_details->[0] =~ s/.*\.([^\.]+)$/$1/r;
						my $vault_base = $self->env->secrets_base =~ s/\/$//r;
						my ($source_line, $src_vault_path) = $contents =~ m/($key: \(\(\s*vault (.*?)\s*\)\))/;
						if ($src_vault_path) {
							$src_vault_path =~ s/^meta.vault\s+(["'])/$1$vault_base/;
							$src_vault_path =~ s/["']//g;
							if ($src_vault_path eq $err_vault_path) {
								trace "[adaptive_merge] Found vault path $err_vault_path in original content, deferring";
								my $replacement = $source_line =~ s/\(\( *vault /(( defer vault /r;
								$contents =~ s/\Q$source_line\E/$replacement/sg;
								$replaced = 1;
								last WANDER;
							}
						}
					}
					# Nothing in the files is at the path spruce named, so
					# there is nothing to defer.  spruce's message can quote
					# a resolved value, so it goes as the error's detail.
					bail(Genesis::failure_detail($exposure, $err),
						"Could not merge %s environment files: spruce could not resolve ".
						"an operator, and that operator could not be found in the ".
						"environment's files to set it aside for the merge that has ".
						"the kit.\n\n".
						"What spruce said names the path.  If the operator is in a ".
						"file of yours, #C{export GENESIS_UNEVALED_PARAMS=1} merges ".
						"the files without resolving any.",
						$self->env->name);
				}
				$val = _spruce_path_value($uneval, $err_path) || next;
				if (ref($val) eq "HASH") {
					for my $sub_key (keys %$val) {
						if ($val->{$sub_key} && $val->{$sub_key} =~ /\(\( *inject +([^\( ]*) *\)\)/) {
							$err_path = $1;
							trace "[adaptive_merge] Found inject on $sub_key, redirecting to $err_path";
							$val = _spruce_path_value($uneval, $err_path);
							next WANDER;
						}
					}
				}
				$val = undef; # wasn't what we were looking for, look deeper...
			}

			unless ($replaced) {
				my $spruce_ops=join("|", qw/
					calc cartesian-product concat defer empty file grab inject ips join
					keys load param prune shuffle sort static_ips vault awsparam
					awssecret base64
					/);
				(my $replacement = $val) =~ s/\(\( *($spruce_ops) /(( defer $1 /;
				trace "[adaptive_merge] Resolving %s%s", $checked->($orig_err_path),
					($err_path ne $orig_err_path ? " => ".$checked->($err_path) : "");
				$contents =~ s/\Q$val\E/$replacement/sg;
			}
		}
		my $premerge = mkfile_or_fail($self->env->workpath('premerge.yml'),$contents);
		($out,$rc,$err) = run({stderr => 0, %opts }, 'spruce merge --multi-doc --go-patch "$1"', $premerge);
	}

	# spruce's errors can quote a resolved value, so the failure names the
	# exit status, the known kinds of failure, and the checked paths, and
	# what spruce said goes as its detail.
	bail(Genesis::failure_detail($exposure, $err),
		"Could not merge %s environment files: spruce exited %d (%s)%s\n\n".
		"Efforts were made to work around resolving the original errors (%s), ".
		"but if they caused the above errors, you may be able to partially ".
		"resolve this issue by using #C{export GENESIS_UNEVALED_PARAMS=1}",
		$self->env->name, $rc, Genesis::failure_kind($out, $err),
		_failure_paths($err, @files), Genesis::failure_kind($orig_errors)
	) if $rc;

	# What spruce said about the original errors is described, not repeated.
	return (wantarray ? ($out, Genesis::failure_kind($orig_errors)) : $out)
}

# }}}
# }}}

1;
# vim: fdm=marker:foldlevel=1:noet
