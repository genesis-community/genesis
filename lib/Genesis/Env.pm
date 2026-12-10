package Genesis::Env;

use v5.20;
use warnings;
use utf8;

use base 'Genesis::Base'; # for _memoize

use Genesis; # We import 50% of the functions provided, so more efficient to just use promiscuous import
use Genesis::State qw/envset under_test in_callback/;
use Genesis::Term qw/csprintf wrap fix_wrap plain_error decolorize in_controlling_terminal bullet/;
use Genesis::UI qw/prompt_for_boolean prompt_for_line prompt_for_choice new_prompt_for_choice/;
use Genesis::Commands qw/current_command known_commands/;
use Genesis::Exit qw/CONFIG UNAVAILABLE/;
use Genesis::Env::ManifestProvider;
use Genesis::Env::Secrets::Plan;

use Genesis::Env::Deployment;

use Service::BOSH::Director;
use Service::BOSH::CreateEnvProxy;
use Service::Vault::Remote;
use Service::Vault::Local;
use Service::Vault::None;
use IPv4;
use Socket ();

use Archive::Tar;
use Data::Dumper;
use Digest::SHA qw/sha1_hex sha256_hex/;
use Digest::file qw/digest_file_hex/;
use Encode qw/decode_utf8/;
use File::Basename qw/basename dirname/;
use File::Path qw/rmtree/;
use IO::Compress::Gzip qw/gzip $GzipError/;
use IO::Uncompress::Gunzip qw/gunzip $GunzipError/;
use JSON::PP qw/encode_json decode_json/;
use MIME::Base64 qw/encode_base64 decode_base64/;
use POSIX qw/strftime/;
use Sys::Hostname ();
use Time::Piece;
use Time::Seconds;
use Time::HiRes qw/gettimeofday/;

# Class-level validation cache to avoid re-validating the same file multiple times
# Cache is keyed by absolute file path and stores validation results
my %_validation_cache;

### Class Methods {{{

# new - create a raw Genesis::Env object {{{
sub new {
	# Do not call directly, use create or load instead
	my ($class, %opts) = @_;

	# validate call
	for (qw(name top)) {
		bug("No '$_' specified in call to Genesis::Env->new!!")
			unless $opts{$_};
	}

	# drop the YAML suffix
	$opts{name} =~ s/\.yml$//;
	$opts{file} = "$opts{name}.yml";

	# environment names must be valid.
	my $err = _env_name_errors($opts{name});
	bail("Bad environment name '$opts{name}': %s", $err) if $err;

	# make sure .genesis is good to go
	bail("No deployment type specified in .genesis/config!\n")
		unless $opts{top}->type;

	$opts{__tmp} = workdir('ENV');
	return bless(\%opts, $class);
}

# }}}
# load - return an Genesis::Env object represented by a environment file {{{
sub load {
	my ($class,%opts) = @_;

	bug("No '$_' specified in call to Genesis::Env->load!!")
		for (grep {! $opts{$_}} qw/name top/);

	my $env = $class->new(get_opts(\%opts, qw(name top)));
	my (@errors, @config_warnings, @deprecations);
	while (1) {
		# Validate environment file using centralized cached validation
		my ($valid, @validation_errors) = $class->is_valid_env_file($env->{name}, $env->{top});
		push(@errors, @validation_errors) unless $valid;
		last if @errors;

		$env->notify("using environment file #M{%s}", humanize_path($env->path($env->{file})))
			if ($ENV{GENESIS_PREFIX_TYPE}//'none') eq "search";

		push(@errors, "#ci{kit.subkits} has been superceeded by #ci{kit.features}")
			if $env->defines('kit.subkits');

		my ($env_name, $env_src) = $env->lookup(['genesis.env','params.env']);
		if ($env_name) {
			push(@errors, "environment name mismatch: #ci{$env_src} specifies #ri{$env_name}, expected #ci{$env->{name}}")
				unless $env->{name} eq $env_name || in_callback || envset("GENESIS_LEGACY");
		} else {
			push(@errors, "missing required #ci{genesis.env} field")
		}

		# Deprecation Warnings
		if ($env->defines('params.genesis_version_min')) {
			push(@deprecations, "#ci{params.genesis_version_min} has been superceeded by #ci{genesis.min_version}");
			$env->{__params}{genesis}{min_version} = delete($env->{__params}{params}{genesis_version_min});
		}
		if ($env->defines('params.bosh')) {
			push(@deprecations, "#ci{params.bosh} has been superceeded by #ci{genesis.bosh_env}");
			$env->{__params}{genesis}{bosh_env} = delete($env->{__params}{params}{bosh});
		}

		# Normalize genesis.use_create_env to boolean
		if ($env->defines('genesis.use_create_env')) {
			my $val = $env->lookup('genesis.use_create_env');
			my $normalized = ref($val) eq 'JSON::PP::Boolean' ? ($val ? 1 : 0) : lc($val // '');
			my $result = {
				'yes' => 1, 'true' => 1, '1' => 1, 1 => 1,
				'no' => 0, 'false' => 0, '0' => 0, 0 => 0
			}->{$normalized};

			if (defined $result) {
				$env->{__params}{genesis}{use_create_env} = $result;
			} else {
				push(@errors,
					"Invalid value #ri{%s} for #ci{genesis.use_create_env}.\n".
					"Valid values are: #Y{yes}, #Y{no}, #Y{true}, #Y{false}, #Y{1}, or #Y{0}",
					$val
				);
			}
		}

		# Validate bosh-configs keys
		if ($env->defines('bosh-configs')) {
			my $bosh_configs = $env->lookup('bosh-configs');
			if (ref($bosh_configs) eq 'HASH') {
				my @valid_keys = qw(cloud director_cloud cpi director-cpi runtime stemcells);
				my %valid = map { $_ => 1 } @valid_keys;
				my @invalid_keys = grep { !$valid{$_} } keys %$bosh_configs;

				if (@invalid_keys) {
					my @key_errors;
					foreach my $key (@invalid_keys) {
						if ($key eq 'scale' || $key eq 'iaas') {
							push(@key_errors, "#ri{$key} should be under #Y{kit:}");
						} else {
							push(@key_errors, "#ri{$key} is invalid");
						}
					}
					push(@errors, "Encountered errors under #Y{bosh-configs:} key:\n  - ".join("\n  - ", @key_errors));
				}

				# director-cpi.name is the bosh config slot for the upload,
				# and it is meaningless without director-cpi.cpis. Surface
				# this as a config error so operators don't silently get
				# unexpected advertise-only behavior.
				if (ref($bosh_configs->{'director-cpi'}) eq 'HASH'
					&& defined $bosh_configs->{'director-cpi'}{name}
					&& !defined $bosh_configs->{'director-cpi'}{cpis}) {
					push(@errors,
						"#C{bosh-configs.director-cpi.name} requires a ".
						"sibling #C{cpis:} block. Drop #C{name} to use the ".
						"advertise-only path (just #C{default:})."
					);
				}
			}
		}

		my $version_check = $env->validate_genesis_version_requirements();
		if ($version_check->{effective_minimum}) {
			my $min_version = $version_check->{effective_minimum};
			if ($Genesis::VERSION eq "(development)") {
				my $version_min_source = $version_check->{source};
				push(@config_warnings, "using development version of Genesis, cannot confirm it meets minimum version #ci{$min_version} required by the $version_min_source");
			} else {
				push(@errors, @{$version_check->{errors}}) if @{$version_check->{errors}};
				push(@config_warnings, @{$version_check->{warnings}}) if @{$version_check->{warnings}}
			}
		}

		my $kit_name = $env->lookup('kit.name');
		my $kit_version = $env->lookup('kit.version');
		my $kit = $env->{top}->local_kit_version($kit_name, $kit_version);
		if ($kit) {
			$env->{kit} = $kit;
			my $overrides = $env->lookup('kit.overrides');
			if (defined($overrides)) {
				$overrides = [ $overrides ] unless (ref($overrides) eq 'ARRAY');
				my @override_files;

				my $i=0;
				my $override_dir = workdir;
				for my $override (@$overrides) {
					my $file="$override_dir/env-overrides-$i.yml";
					$i+=1;
					if (ref($override) eq "HASH") {
						save_to_yaml_file($override,$file);
					} else {
						mkfile_or_fail($file,$override);
					}
					push @override_files, $file;
				}
				$env->kit->apply_env_overrides(@override_files);
			}
		} elsif (!$kit_name) {
			push(@errors, "Missing #ci{kit.name} and no local dev kit");
			push(@errors, "Missing #ci{kit.version}") unless $kit_version;
		} elsif (!$kit_version) {
			push(@errors, "Missing #ci{kit.version}");
		} else {
			my $vlabel = $kit_version eq 'latest' ? 'latest version' : "v$kit_version";
			push(@errors, sprintf(
				"Unable to locate %s of #M{%s} kit for #C{%s} environment.",
				$vlabel, $kit_name, $env->name
			));
		}
		last if @errors;
		$env->kit->check_prereqs($env) or bail "Cannot use the selected kit.";

		if (! $env->kit->feature_compatibility("2.7.0")) {
			push(@errors, sprintf("kit #M{%s} is not compatible with #ci{secrets_mount} feature; check for newer kit version or remove feature.", $env->kit->id))
				if ($env->secrets_mount ne $env->default_secrets_mount);
			push(@errors, sprintf("kit #M{%s} is not compatible with #C{exodus_mount} feature; check for newer kit version or remove feature.", $env->kit->id))
				if ($env->exodus_mount ne $env->default_exodus_mount);
		}
		last;
	}

	unless (under_test && !envset 'GENESIS_TESTING_DEV_VERSION_DETECTION' ) {
		if (@deprecations && !envset("REPORTED_ENV_DEPRECATIONS")) {
			error({label => "DEPRECATIONS", colors => 'Y'},
				"Environment #C{%s} contains the following deprecation:\n[[- >>%s\n",
				$env->{file}, join("\n[[- >>",map {join("\n    ",split("\n",$_))} @deprecations)
			);
			$ENV{REPORTED_ENV_DEPRECATIONS}=1;
		}
		if (@config_warnings && !envset("REPORTED_ENV_CONFIG_WARNINGS")) {
			warning(
				"\nEnvironment #C{%s} contains the following configuration warnings:\n[[- >>%s\n",
				$env->{file}, join("\n[[- >>",map {join("\n    ",split("\n",$_))} @config_warnings)
			);
			$ENV{REPORTED_ENV_CONFIG_WARNINGS}=1
		}
	}

	bail(
		"Environment #C{%s} could not be loaded:\n[[- >>%s\n\n".
		"Please fix the above errors and try again.",
		$env->{file}, join("\n[[- >>",map {join("\n    ",split("\n",$_))} @errors)
	) if @errors;

	return $env
}

# }}}
# from_envvars -- builds a pseudo-env based on the current env vars - used for hooks callbacks {{{
sub from_envvars {
	my ($class,$top) = @_;

	bail "Can only assemble environment from environment variables in a kit hook callback"
		unless ($ENV{GENESIS_KIT_HOOK}||'') eq 'new' && in_callback();

	bug("No 'GENESIS_$_' found in enviornmental variables - cannot assemble environemnt!!")
		for (grep {! $ENV{'GENESIS_'.$_}} qw(ENVIRONMENT KIT_NAME KIT_VERSION ENVIRONMENT_PARAMS));

	my $env = $class->new(name => $ENV{GENESIS_ENVIRONMENT}, top => $top);
	$env->{is_from_envvars} =1;
	$env->{__params} = decode_json($ENV{GENESIS_ENVIRONMENT_PARAMS});

	# reconstitute our kit via top
	my $kit_name = $ENV{GENESIS_KIT_NAME};
	my $kit_version = $ENV{GENESIS_KIT_VERSION};
	my $vlabel = $kit_version eq 'latest' ? 'latest version' : "v$kit_version";
	$env->{kit} = $env->{top}->local_kit_version($kit_name, $kit_version)
		or bail "Unable to locate $vlabel of #M{$kit_name} kit for #C{$env->{name}} environment.";
	$env->kit->apply_env_overrides(split(' ',$ENV{GENESIS_ENV_KIT_OVERRIDE_FILES}))
	  if defined $ENV{GENESIS_ENV_KIT_OVERRIDE_FILES};

	my $min_version = $ENV{GENESIS_MIN_VERSION} || scalar($env->lookup('genesis.min_version', ''));
	$min_version =~ s/^v//i;

	if ($min_version) {
		if ($Genesis::VERSION eq "(development)") {
			warning(
				"Environment `$env->{name}` requires Genesis v$min_version or higher.\n".
				"\n".
				"This version of Genesis is a development version and its feature ".
				"availability cannot be verified -- unexpected behaviour may occur."
			) unless (under_test && !envset 'GENESIS_TESTING_DEV_VERSION_DETECTION');
		} elsif (! new_enough($Genesis::VERSION, $min_version)) {
			bail(
				"Environment `$env->{name}` requires Genesis v$min_version or higher.  ".
				"You are currently using Genesis v$Genesis::VERSION."
			) unless (under_test && !envset 'GENESIS_TESTING_DEV_VERSION_DETECTION');
		}
	}

	# features
	$env->{'__features'} = [split(' ',$ENV{GENESIS_REQUESTED_FEATURES})]
		if $ENV{GENESIS_REQUESTED_FEATURES};

	# bosh and credhub env overrides
	if (envset 'GENESIS_USE_CREATE_ENV') {
		$env->{__params}{genesis}{use_create_env} = 'true';
		$env->{__params}{genesis}{min_version} ||= $min_version;
		$env->{__bosh} = Service::BOSH::CreateEnvProxy->new();
	} else {
		$env->{__bosh} = Service::BOSH::Director->from_environment();
	}
	$env->{__params}{genesis}{credhub_env} = $ENV{GENESIS_CREDHUB_EXODUS_SOURCE}
		if ($ENV{GENESIS_CREDHUB_EXODUS_SOURCE});

	# determine our vault and secret path
	$env->{__params}{genesis}{vault} = $ENV{GENESIS_ENV_VAULT_DESCRIPTOR} if $ENV{GENESIS_ENV_VAULT_DESCRIPTOR};
	for (qw(secrets_mount secrets_base secrets_slug exodus_mount exodus_base ci_mount ci_base root_ca_path)) {
		$env->{'__'.$_} = $env->{__params}{genesis}{$_} = $ENV{'GENESIS_'.uc($_)}
			unless eval "\$env->$_" eq $ENV{'GENESIS_'.uc($_)};
	}

	# Check for v2.7.0 features
	unless ($env->kit->feature_compatibility("2.7.0")) {
		bail(
			"Kit #M{%s} is not compatible with #C{secrets_mount} feature\n".
			"Please upgrade to a newer release or remove params.secrets_mount from #M{%s}",
			$env->kit->id, $env->{file}
		) if ($env->secrets_mount ne $env->default_secrets_mount);
		bail(
			"Kit #M{%s} is not compatible with #C{exodus_mount} feature\n".
			"Please upgrade to a newer release or remove params.exodus_mount from #M{%s}",
			$env->kit->id, $env->{file}
		) if ($env->exodus_mount ne $env->default_exodus_mount);
	}

	bail(
		"No vault specified or configured."
	) unless $env->vault;

	return $env;
}

# }}}
# create - create a new Genesis::Env object from user input {{{
sub create {
	my ($class,%opts) = @_;

	# validate call
	for (qw(name top kit)) {
		bug("No '$_' specified in call to Genesis::Env->create!!")
			unless $opts{$_};
	}

	my $env = $class->new(get_opts(\%opts, qw(name top kit)));
	my $create_env = $opts{'create-env'};

	# environment must not already exist (unless --force)
	my $env_path = $env->path($env->{file});
	my $set_aside;
	if (-f $env_path) {
		die "Environment file $env->{file} already exists.\n"
			unless $opts{force};
		my $old_path = "${env_path}.old"; # the hook starts fresh; .old is kept
		rename($env_path, $old_path)
			or bail("Could not move existing %s to %s: %s", $env->{file}, "$env->{file}.old", $!);
		$set_aside = $old_path;
		notice("\nMoved existing #C{%s} to #C{%s.old}", $env->{file}, $env->{file});
	}

	# Sanitize the vault descriptor, if present
	if (defined($opts{vault}) && $opts{vault} ne '') {
		unless (grep {$_ =~ /^https?:\/\/[^\/]+/} (split(' ',$opts{vault}))) {
			my $vault = (Service::Vault->find(name => $opts{vault}))[0];
			bail(
				"Cannot find a vault target with alias '$opts{vault}'"
			) unless $vault;
			$opts{vault} = $vault->build_descriptor();
		}
	}

	# Setup minimum parameters (normally from the env file) to be able to build
	# the env file.
	$env->{__params} = {
		genesis => {
			env => $opts{name},
			get_opts(\%opts, qw(vault secrets_path secrets_mount exodus_mount ci_mount root_ca_path credhub_env))}
	};

	my $bosh_env = ($ENV{GENESIS_BOSH_ENVIRONMENT}//'') eq '' ? undef : $ENV{GENESIS_BOSH_ENVIRONMENT};

	# The crazy-intricate create-env/bosh_env dance...
	if ($env->kit->feature_compatibility("2.8.0")) {
		# Kits that are explicitly compatible with 2.8.0 can specify if they
		# support or require create-env deployments.
		my $uce = $env->kit->metadata('use_create_env')||'';
		if ($uce eq 'yes') {
			bail(
				"Kit %s requires use of create-env, but --no-create-env option was specified",
				$env->kit->id
			) if defined($create_env) && !$create_env;
			bail(
				"Cannot specify a bosh environment for environments that use ".
				"create-env deployment method"
			) if defined($bosh_env);
			$env->{__params}{genesis}{use_create_env} = 1;
			$env->{__params}{genesis}{bosh_env} = '';
		} elsif ($uce eq 'no') {
			bail(
				"Kit %s cannot use create-env, but --create-env option was specified",
				$env->kit->id
			) if $create_env;
			$env->{__params}{genesis}{use_create_env} = 0;
			$env->{__params}{genesis}{bosh_env} = $bosh_env//$opts{name};
		} else {
			# Either method: with neither flag, a director kit defaults to create-env.
			bail(
				"Cannot specify a bosh environment for environments that use create-env deployment method."
			) if $create_env && $bosh_env;
			unless (defined($create_env) || $bosh_env) {
				if ($env->is_bosh_director) {
					$create_env = 1;
					warning(
						"\nNo #C{--bosh-env} specified, so defaulting to #C{create-env} ".
						"deployment for this BOSH director kit."
					);
				} else {
					warning(
						"\nKit #M{%s} supports both bosh and create-env deployment.  No --create-env ".
						"option specified, so using bosh deployment method.",
						$env->kit->id
					);
				}
			}
			$env->{__params}{genesis}{use_create_env} = $create_env//0;
			$env->{__params}{genesis}{bosh_env} = $create_env ? '' : $bosh_env || $opts{name};
		}
	} else {
		bail(
			"Kit %s does not support the --[no-]create-env option",
			$env->kit->id
		) if defined($create_env);
		if ($env->is_bosh_director()) { # Prior to 2.8.0, only the bosh kit can use create_env.
			$env->{__params}{genesis}{use_create_env} = ($bosh_env) ? 0 : 1;
			$env->{__params}{genesis}{bosh_env} = $bosh_env || '';
		} else {
			$env->{__params}{genesis}{use_create_env} = 0;
			$env->{__params}{genesis}{bosh_env} = $bosh_env || $opts{name};
		}
	}

	# target vault and remove secrets that may already exist
	bail("No vault specified or configured.")
		unless $env->vault;

	# Pre-create purge: this is a fresh env, so the store is expected
	# to be empty.  Suppress the "no data" warning from store_data.
	my ($results) = $env->remove_secrets(all => 'purge', quiet_if_empty => 1);
	bail "Cannot continue with existing secrets for this environment"
		if ($results->{abort} || $results->{error});

	# credhub env overrides
	$env->{__params}{genesis}{credhub_env} = $ENV{GENESIS_CREDHUB_EXODUS_SOURCE}
		if ($ENV{GENESIS_CREDHUB_EXODUS_SOURCE});

	## initialize the environment
	$env->download_required_configs('new')
		unless $env->lookup('genesis.use_create_env','0');

	# Use the current version of Genesis as the minimum version if not specified
	$ENV{GENESIS_MIN_VERSION} ||= $Genesis::VERSION;

	bail(
		"Kit %s is not supported in Genesis %s (no hooks/new script).  Check for ".
		"a newer version of this kit.",
		$env->kit->id, $Genesis::VERSION
	) unless $env->has_hook('new');
	unless (eval {$env->run_hook('new'); 1}) {
		my $err = $@; # a retry must not meet the half-written file
		unlink $env_path;
		rename($set_aside, $env_path) if $set_aside;
		die $err;
	}

	# Load the environment from the file to pick up hierarchy, and generate secrets
	$env = $class->load(name =>$env->name, top => $env->top);

	# Make environment file executable if requested
	if ($Genesis::RC->get('executable_environments')) {
		# append hashbang to the file
		my $file = $env->path($env->file);
		my $contents = slurp($file);
		unless ($contents =~ /^#!/) {
			$contents = "#!/usr/bin/env genesis\n".$contents;
			mkfile_or_fail($file, 0755, $contents);
		}
	}

	return $env;
}

# }}}
# genesis_config_block - generate a YAML genesis: config block for injection into env files {{{
sub genesis_config_block {
	my ($self) = @_;

	# Perl analogue of the legacy bash helper `genesis_config_block`, but
	# prefers inferred/declared values from the env object.
	my @out = ('genesis:');
	push @out, "  env:<pad>".$self->{name};

	# bosh_env: only emit when not create-env, and when it differs from the env name
	my $bosh_env_desc = $self->bosh_env->{description} // '';
	push @out, "  bosh_env:<pad>$bosh_env_desc"
		if !$self->use_create_env && $bosh_env_desc ne '' && $bosh_env_desc ne $self->name;

	# vault: prefer env-configured value; omit if unset.  The alias is a safe
	# target name, which may hold characters YAML reads as a comment or a
	# mapping, so anything but a plain URL and plain words is quoted.
	my $vault_desc = $self->lookup('genesis.vault', undef);
	if (defined($vault_desc) && $vault_desc ne '') {
		(my $quoted = $vault_desc) =~ s/'/''/g;
		push @out, "  vault:<pad>".(
			$vault_desc =~ m{^https?://[A-Za-z0-9._/:+!@=%~-]*[A-Za-z0-9._/+!@=%~-](?: [A-Za-z0-9._/+!@=%~-]+)*$}
				? $vault_desc : "'$quoted'"
		);
	}

	# min_version: prefer env value, else use current runtime (except development)
	my $min_version = $self->lookup(['genesis.min_version','genesis.minimum_version'], undef);
	$min_version //= $Genesis::VERSION unless $Genesis::VERSION eq '(development)';
	push @out, "  min_version:<pad>$min_version"
		if defined($min_version) && $min_version ne '';

	# secrets/exodus/ci: derived from env
	push @out, '  secrets_path:<pad>'.$self->secrets_slug unless $self->secrets_slug eq $self->default_secrets_slug;
	push @out, '  secrets_mount:<pad>'.$self->secrets_mount unless $self->secrets_mount eq $self->default_secrets_mount;
	push @out, '  exodus_mount:<pad>'.$self->exodus_mount unless $self->exodus_mount eq $self->default_exodus_mount;
	push @out, '  ci_mount:<pad>'.$self->ci_mount unless $self->ci_mount eq $self->default_ci_mount;

	# root_ca_path: optional
	my $root_ca_path = $self->root_ca_path;
	push @out, "  root_ca_path:<pad>$root_ca_path"
		if defined($root_ca_path) && $root_ca_path ne '';

	# credhub_env: optional
	my $credhub_env = $self->lookup('genesis.credhub_env', '');
	push @out, "  credhub_env:<pad>$credhub_env" if $credhub_env ne '';

	# Determine padding for alignment based on longest key
	my $max_key_length = 0;
	for my $line (@out) {
		next unless $line =~ /^(\s*\S+):<pad>/;
		my $key_length = length($1);
		$max_key_length = $key_length if $key_length > $max_key_length;
	}
	for my $line (@out) {
		next unless $line =~ /^(\s*\S+):<pad>/;
		my $key_length = length($1);
		$line =~ s/<pad>/ ' ' x ($max_key_length - $key_length + 2)/e;
	}

	return join("\n", @out)."\n\n";
}

# }}}
# write_manifest - write the environment file manifest to disk {{{
sub write_manifest {
	my ($self, $content) = @_;
	my $path = $self->path($self->{file});
	mkfile_or_fail($path, 0644, $content);
}

# }}}
# exists - returns true if the given environment exists {{{
sub exists {
	my $ref = shift if @_ % 2 == 1;
	return -f $ref->path($ref->{file}) if ref($ref) eq __PACKAGE__;

	# Called directly or on class
	my %args = @_;
	bug(
		"%s::exists called without name and/or top named arguments",
		__PACKAGE__
	) unless $args{name} && $args{top};
	return scalar __PACKAGE__->is_valid_env_file($args{name}, $args{top});
}

# }}}
# bare - build an environment with no deployment behind it {{{
#
# This is the named constructor extracted from is_valid_env_file.  It
# performs the name check and the file-existence check that sub already
# performs and nothing else, and the object it returns resolves its
# ancestral hierarchy through lookup, with no kit loaded and nothing
# connected, so every genesis.pipeline.* read is the merged read rather
# than the leaf file alone.  A leaf-only read finds an inherited key
# absent, silently, and answers wrongly with no error, which is H35.
#
# The name is bare and not shallow, because shallow would read as
# skipping the hierarchy, which is the one thing it must not do.
sub bare {
	my ($class, $name, $top) = @_;
	my ($env, @errors) = $class->_bare_with_errors($name, $top);
	bail("%s", join("\n", @errors)) if @errors;

	# A name and a top are not enough to read through.  The merged read
	# renders its intermediate manifests under the environment's own scratch
	# directory, so an object with no __tmp writes them at the filesystem
	# root, and file is the name every path helper composes from.  Only an
	# environment that answers lookup needs either, so they are added here
	# rather than in the half is_valid_env_file also runs, which would make
	# every validation pay for a directory it never opens.
	#
	# The scratch directory is the process-wide one new takes, so a read of
	# the same files from another checkout finds the merge an earlier read
	# left there, since the signature in its name covers every file merged.
	$env->{file}  = "$env->{name}.yml";
	$env->{__tmp} = workdir('ENV');

	return $env;
}

# }}}
# _bare_with_errors - the name and file checks, with their errors {{{
#
# The one home of the pattern.  bare bails on what comes back and
# is_valid_env_file collects it, so neither reader invents its own path.
sub _bare_with_errors {
	my ($class, $name, $top) = @_;

	# Named for the check rather than for either caller, because bare and
	# is_valid_env_file both reach it and only one of them is bare.
	bug("No 'top' specified when checking an environment name and file!!")
		unless $top;

	$name =~ s/\.yml$//;

	my $name_err = _env_name_errors($name);
	return (undef, "Invalid environment name #ri{$name}:$name_err")
		if $name_err;

	my $path = $top->path("$name.yml");
	return (undef, sprintf(
		"Environment file #C{%s} does not exist.", humanize_path($path)
	)) unless -f $path;

	# Nothing beyond the name and the top, because is_valid_env_file walks
	# the ancestors on what comes back and needs no more than that.  bare
	# adds what an environment that answers lookup also needs.
	return (bless({name => $name, top => $top}, $class));
}

# }}}
# declared_env_names - the genesis.env values a file's text declares {{{
#
# Read off the text with no parse, so a caller can tell an environment file
# from an ancestor or anything else at the root before paying for a merge.
# An environment file declares exactly one, equal to its own name.
sub declared_env_names {
	my ($yaml_src) = @_;
	# Block format: genesis:\n  env: name
	my @env_names = $yaml_src =~ /^genesis: *\r?\n\r?  (?:.*\r?\n\r?  )*env:\s+(\S*)/mg;
	# Inline format: {genesis: {env: 'name'}} or {genesis: {env: name}}
	@env_names = $yaml_src =~ /\bgenesis:\s*\{[^}]*\benv:\s*'?([a-zA-Z0-9_][a-zA-Z0-9_-]*)'?/mg
		unless @env_names;
	return @env_names;
}

# }}}
# is_valid_env_file - check if a named environment file is valid without instantiation {{{
sub is_valid_env_file {
	my ($class, $name, $top) = @_;

	# Check required top parameter
	bug(
		"No 'top' specified in call to is_valid_env_file!!"
	) unless $top;

	# Strip .yml extension if present
	$name =~ s/\.yml$//;
	my $path = $top->path("$name.yml");

	# Check validation cache
	if (exists $_validation_cache{$path}) {
		my $cached = $_validation_cache{$path};
		return wantarray ? @$cached : $cached->[0];
	}

	# Collect all errors
	my @errors;
	my $yaml_src;
	my $env;

	while (1) {
		# The name and the file, through the one constructor every pipeline
		# reader uses, so the pattern exists once.  Appended rather than
		# assigned, so a check added above this line keeps its errors.
		my ($bare, @bare_errors) = $class->_bare_with_errors($name, $top);
		$env = $bare;
		push @errors, @bare_errors;
		last if @errors;

		# Check if the environment file has genesis.env declaration
		$yaml_src = eval { slurp($path) };
		unless ($yaml_src) {
			push @errors, sprintf(
				"Failed to read environment file #C{%s}.",
				humanize_path($path)
			);
			last;
		}

		my @env_names = declared_env_names($yaml_src);
		unless (scalar(@env_names) == 1 && ($env_names[0] eq $name || envset("GENESIS_LEGACY"))) {
			if (scalar(@env_names) == 0) {
				push @errors, sprintf(
					"Environment file #C{%s} does not contain a 'genesis.env' declaration.",
					humanize_path($path)
				);
			} elsif (scalar(@env_names) > 1) {
				push @errors, sprintf(
					"Environment file #C{%s} contains multiple 'genesis.env' declarations.",
					humanize_path($path)
				);
			} else {
				push @errors, sprintf(
					"Environment file #C{%s} declares environment '%s' but is named '%s.yml'.",
					humanize_path($path), $env_names[0], $name
				);
			}
			last;
		}

		# Check if the environment has kit information available
		# Kit info can be split across hierarchical files (kit.name in parent, kit.version in child)
		my $kit_name_re = qr/^kit: *\r?\n\r?  (?:.*\r?\n\r?  )*name:\s+(\S+)/m;
		my $kit_version_re = qr/^kit: *\r?\n\r?  (?:.*\r?\n\r?  )*version:\s+(\S+)/m;
		my $has_kit_name = $yaml_src =~ $kit_name_re;
		my $has_kit_version = $yaml_src =~ $kit_version_re;

		# If kit info not complete in main file, check hierarchical files
		unless ($has_kit_name && $has_kit_version) {
			my @env_files = $env->actual_environment_files();
			pop @env_files; # Remove main file, already checked
			while (my $ancestor_file = pop @env_files) {
				next unless -f $top->path($ancestor_file);
				my $ancestor_yaml = eval { slurp($top->path($ancestor_file)) };
				next unless $ancestor_yaml;

				$has_kit_name = 1 if !$has_kit_name && $ancestor_yaml =~ $kit_name_re;
				$has_kit_version = 1 if !$has_kit_version && $ancestor_yaml =~ $kit_version_re;
				last if $has_kit_name && $has_kit_version;
			}

			# Skip kit validation error if a dev kit is present AND either:
			#  - no kit: block exists in any env file (env fully relies on
			#    the dev kit); or
			#  - kit.name resolves to "dev" (kit-validator-style specs and
			#    any linked-dev-kit workflow supply the version via the
			#    symlink itself, not via YAML).
			unless ($has_kit_name && $has_kit_version) {
				my $has_kit_block = ($yaml_src =~ /^kit:/m);
				last if !$has_kit_block && !$has_kit_name && !$has_kit_version && $top->has_dev_kit();
				last if $has_kit_name && !$has_kit_version && $top->has_dev_kit()
					&& ($yaml_src =~ /^\s*name:\s*['"]?dev['"]?\s*(?:#.*)?$/m);
				my @missing;
				push @missing, "kit.name" unless $has_kit_name;
				push @missing, "kit.version" unless $has_kit_version;
				push @errors, sprintf(
					"Environment file #C{%s} is missing required kit information: %s.",
					humanize_path($path),
					join(", ", @missing)
				);
				last;
			}
		}

		last; # All validation passed
	}

	# Cache and return results
	my @result = @errors ? (undef, @errors) : (1);
	$_validation_cache{$path} = \@result;
	return wantarray ? @result : $result[0];
}

# }}}
# search_for_env_file - search for an environment file in known deployment root(s) {{{
sub search_for_env_file {
	my ($class, $env, $deployment) = @_;
	my $label = '@'.($env//'').($deployment ? ":$deployment" : '');
	my $director_target = defined($deployment) ? 'parent' : 'self';
	my %file_map;

	my ($root_labels, $root_map) = Genesis::deployment_roots_map(
		['@current', $ENV{GENESIS_ORIGINATING_DIR}],
		['@parent', Cwd::abs_path(Genesis::expand_path($ENV{GENESIS_ORIGINATING_DIR}.'/..'))],
	);
	$env = "*$env*" =~ s/\*\^//r =~ s/\$\*//r unless $env eq '*';
	my $given_deployment = $deployment//'';
	$deployment = "*$deployment*" =~ s/\*\^//r =~ s/\$\*//r if defined($deployment) && $deployment ne '*';

	for my $label (@$root_labels) {
		my $root = $root_map->{$label};
		my @deployments = map {s{/\.genesis/config$}{}r}
			glob("$root/".($deployment//'*')."/.genesis/config"); # Only include genesis repos
		next unless @deployments;
		if (defined $deployment) {
			$file_map{$label} = [map {glob("$_/$env.yml")} @deployments];
		} else {
			$file_map{$label} = [map {glob("$_/$env.yml")} grep { /\/bosh(-deployments)?$/ } @deployments];
		}
	}

	# Order the files by current directory, then by the order of the deployment
	# roots specified in the .genesis/config file, then bosh first, followed by
	# any other deployments in alphabetical order.
	my @files = ();
	for my $label ('@current', '@parent', @$root_labels) {
		if ($file_map{$label}) {
			my $is_bosh= qr{/bosh(-deployments)?/[^/]*\.yml$};
			push(@files,
				map {[$label, $_]}
				sort {
					($a =~ $is_bosh ? 0 : 1) <=> ($b =~ $is_bosh ? 0 : 1 ) || $a cmp $b
				} @{delete $file_map{$label}}
			);
		}
	}

	# Filter out files that aren't genesis environments
	@files = grep {
		my (undef, $name) = $_->[1] =~ m{(.*)/([^/]*)\.yml$};
		my $contents = slurp($_->[1]);
		($contents =~ m/^genesis:\s*$(\n  .*: .*$)*(\n  env: *$name)/m)
			&& ($contents !~ m/^name:/);
	} @files;

	bail("No environment files found matching #C{%s}", $label)
		unless @files;

		# Check if the deployment, if given, is an exact singular match
	if (scalar(@files) > 1 && $given_deployment =~ /^[\w-]+$/) {
		my @exact_matches = grep {$_->[1] =~ m{/$given_deployment(-deployments)?/}} @files;
		@files = @exact_matches	if (scalar(@exact_matches) == 1);
	}

	if (scalar(@files) > 1) {
		my $last_section = '';
		my @file_labels = map {
			my ($section, $label) = @$_;
			$label =~ m{(?:(.*?)/)?([^/]*)/([^/]*)\.yml};
			my $fmt_label = csprintf("#c{%s}/#m{%s}", $2, $3);
			if ($section ne $last_section) {
				$last_section = $section;
				my $fmt_section;
				my $target_path = $root_map->{$section} =~ s{^$ENV{HOME}/}{~/}r;
				my $is_current = $root_map->{$section} eq $ENV{GENESIS_ORIGINATING_DIR};
				my $flag = $ENV{GENESIS_NO_UTF8}
					? ''
					: $is_current ? "\x{1F4C2} " : "\x{1F4C1} ";
				if ($section eq '@current') {
					$fmt_section = csprintf("#Gu{%sCurrent Directory:} #Ki{%s}", $flag, $target_path);
				} elsif ($section eq '@parent') {
					$fmt_section = csprintf("#Yu{%sParent Directory:} #Ki{%s}", $flag, $target_path);
				} elsif ($section ne $root_map->{$section}) {
					my $is_current = $root_map->{$section} eq $ENV{GENESIS_ORIGINATING_DIR};
					$fmt_section = csprintf("#%su{%sDeployment Root '%s':} #Ki{%s}", $is_current ? 'g' : 'B', $flag, $section, $target_path);
				} else {
					$fmt_section = csprintf("#Bu{%sDeployment Root:} #Ki{%s}", $flag, $target_path);
				}
				("---$fmt_section---", [$fmt_label, csprintf("#C{%s}", humanize_path($root_map->{$section}, absolute => 1))."/$fmt_label"])
			} else {
				[$fmt_label, csprintf("#C{%s}", humanize_path($root_map->{$section}, absolute => 1))."/$fmt_label"]
			}
		} @files;

		bail(
			"Ambiguous environment name: #C{%s} matches multiple files:\n  - %s\n\n".
			"Please refine your match criteria.",
			$label, join("\n  - ", map {$_->[1]} grep {ref($_) eq 'ARRAY'} @file_labels)
		) unless in_controlling_terminal;

		my $selected_file = prompt_for_choice(
			csprintf(
				"Multiple environment files found matching #C{$label}:"
			),
			[@files, ['none']],
			$files[0],
			[ @file_labels, '---', csprintf('#R{%s of these - cancel}', scalar(@files) == 2 ? 'Neither' : "None") ],
			undef,
			"the desired environment file"
		);
		output({stderr=>1}, "");
		bail("No environment file selected.") if $selected_file->[0] eq 'none';
		$files[0] = $selected_file;
	}

	$files[0][1] =~ m{(?:(.*?)/)?([^/]*)/([^/]*)\.yml};
	my $deployment_root = $1;
	return ($deployment_root, $files[0][1]);
}

# }}}
# }}}

### Private Class Methods {{{

# _env_name_errors - ensure name is valid {{{
sub _env_name_errors {
	my ($name) = @_;

	my @errors = ();

	bug(
		"Environment name expected to be a string, got a %s",
		ref($name) || 'undefined value'
	) if !defined($name) || ref($name);

	push(@errors,"names must not be empty.\n")
		if !$name;

	push(@errors,"names must not contain whitespace.\n")
		if $name =~ m/\s/;

	push(@errors,"names can only contain lowercase letters, numbers, underscores and hyphens.\n")
		if $name !~ m/^[a-z0-9_-]+$/;

	push(@errors,"names must start with a lowercase letter.\n")
		if $name !~ m/^[a-z]/;

	push(@errors,"names must not end with a hyphen.\n")
		if $name =~ m/-$/;

	push(@errors,"names must not contain sequential hyphens (i.e. '--').\n")
		if $name =~ m/--/;

	return '' unless scalar(@errors);
	return join("\n  - ", '', @errors);
}

# }}}
# }}}

### Instance Methods {{{

# Public Accessors: name, file, kit, top {{{
sub name   { $_[0]->{name};   }
sub file   { $_[0]->{file};   }
sub kit    { $_[0]->{kit}    || bug("Incompletely initialized environment '".$_[0]->name."': no kit specified"); }
sub has_kit { defined($_[0]->{kit}) }
sub top    { $_[0]->{top}    || bug("Incompletely initialized environment '".$_[0]->name."': no top specified"); }

# }}}
# Delegations: type, path {{{
sub type   { $_[0]->top->type; }
sub path   { shift->top->path(@_); }
# }}}

# Information Lookup
# signature - unique 12-character id for the environment files a merge reads {{{
#
# A cached manifest is found by a file name carrying this, so it covers the
# hierarchy files and nothing about where the checkout sits.  A manifest type
# that merges more than these signs the rest itself.
sub signature {
	return $_[0]->_memoize( sub {
		my ($self) = @_;
		my $sha = Digest::SHA->new(1);
		$sha->add(join("\0", $self->name, $self->type, ''));
		for my $file ($self->actual_environment_files) {
			my $path = $file =~ m{^/} ? $file : $self->path($file);
			$sha->add(($file =~ m{^/} ? '' : $file), "\0",
				(-f $path ? slurp($path) : ''), "\0");
		}
		return substr($sha->hexdigest, 0, 12);
	});
}
# }}}
# deployment_slug - this environment's deployment slug {{{
#
# The thin object form of Top::deployment_slug_for, so the slug is
# composed in one place.
sub deployment_slug {
	my ($self) = @_;
	return $self->top->deployment_slug_for($self->name);
}

# }}}
# deployment_name - returns the deployment name (env name + env type) {{{
sub deployment_name {
	$_[0]->_memoize('__deployment', sub {
		my $self = shift;
		sprintf('%s-%s',$self->name,$self->type);
	});
}

# }}}
# sub manifest_store - returns the type of manifest store: exodus, hybrid, or repository {{{
sub manifest_store {
	my ($self) = @_;
	# If the environment supports a version of Genesis lower than 3.1.0, then
	# the manifest store is always 'repository' because earlier versions of Genesis
	# cannot update the exodus deployment audit data.
	my $min_version = '3.1.0';
	return $self->top->config->get('manifest_store','exodus')
		if ($self->feature_compatibility($min_version));

	debug(
		"Using 'repository' manifest store because environment does".
		"not specify a genesis.minimum_version of %s or greater",
		$min_version
	);
	return 'repository';
}

# }}}
# _remove_repository_manifest_copies - drop the copies exodus does not keep {{{
#
# A deploy under the repository or hybrid store leaves the rendered
# manifest, its vars, and the state and store files under
# .genesis/manifests, and a deploy under the exodus store takes them away
# again, because the exodus record is where they live instead.
#
# The removal runs only where somebody wrote exodus down, never where the
# schema supplied it.  A repository created before the key existed, or
# upgraded from a version 1 configuration, carries no manifest_store at
# all and has been keeping these copies; it would otherwise lose them on
# the first deploy after an upgrade with nobody having chosen that.
# is_set reads the loaded and set layers alone, where get and has look
# through the filled defaults too and cannot tell a written value from a
# supplied one.
#
# Which store is in force is manifest_store's question and not the raw
# key's.  An environment below the 3.1.0 floor is served out of the
# repository whatever the key says, because an older Genesis cannot write
# the exodus deployment record, and an environment that declares no
# minimum version resolves to 0.0.0 and is one of those.  The copies are
# the only manifest such an environment has, and terminate and the
# create-env delete path both come back for them, so reading the key here
# would delete the state file bosh delete-env needs.
sub _remove_repository_manifest_copies {
	my ($self) = @_;

	my $config = $self->top->config;
	return 0 unless $config->is_set('manifest_store');
	return 0 unless $self->manifest_store eq 'exodus';

	my $name = $self->name;
	my @found = grep {-f $_} (
		$self->path(".genesis/manifests/$name.yml"),
		$self->path(".genesis/manifests/$name.vars"),
		$self->path(".genesis/manifests/$name-state.yml"),
		$self->path(".genesis/manifests/$name-state.json"),
		$self->path(".genesis/manifests/$name-store.yml")
	);
	unlink $_ for @found;
	return scalar @found;
}

# }}}
# deployment_state - returns the status of the deployment {{{
# DEPRECATED: use deployments->current_state instead
sub deployment_state {
	return $_[0]->deployments->current_state;
}

# }}}
# is_bosh_director - returns true if the environment represents a BOSH director deployment {{{
sub is_bosh_director {
	my $self = shift;
	$self->provides_service('director');
}

# }}}
# provides_service - does this environment's kit provide a service, with its features on (D234) {{{
sub provides_service {
	my ($self, $service) = @_;
	return $self->kit->provides_service($service, sub {$self->features});
}

# }}}
# stemcell_os - the OS this environment's stemcells run, or undef when nothing declares one {{{
#
# Resolution order: an explicit bosh-configs.stemcells.os in the environment
# file, then the first entry of the manifest's stemcells block, then the
# director's own stemcell on a create-env manifest, which lives under
# resource_pools and usually points at a ((stemcell_url)) bosh-variable.
# Nothing here guesses a distribution; a caller that needs an OS and gets
# undef must say so rather than silently pick one.
sub stemcell_os {
	my ($self) = @_;
	my $os = $self->lookup('bosh-configs.stemcells.os', undef);
	return $os if $os;

	$os = ($self->manifest_lookup('stemcells', [])->[0] // {})->{os};
	return $os if $os;

	for my $pool (@{$self->manifest_lookup('resource_pools', []) // []}) {
		my $stemcell = $pool->{stemcell};
		next unless ref($stemcell) eq 'HASH';
		for my $ref (grep {defined} @{$stemcell}{qw/os name url/}) {
			$ref = $self->manifest_lookup("bosh-variables.$1", $ref)
				if $ref =~ /^\(\(\s*([^()\s]+)\s*\)\)$/;
			next unless defined $ref && !ref($ref);
			return $1 if $ref =~ /(ubuntu-[a-z]+|windows[0-9]+[a-z0-9]*)/;
		}
	}
	return undef;
}

# }}}
# use_create_env - true if the deployment uses bosh create-env {{{
sub use_create_env {

	return 'unknown' if $_[0]->_get_memo() && $_[0]->_get_memo() eq "processing";
	return $_[0]->_memoize(sub {
		my ($self) = @_;
		$self->_set_memo("processing");
		my $is_bosh_director = $self->is_bosh_director;

		my $clear_and_bail = sub {
			my $self = shift;
			$self->_clear_memo('__use_create_env');
			bail(@_);
		};

		my $validate_create_env_state = sub {
			my ($self,$is_create_env,$has_bosh_env,$env_type,$is_bosh_kit, $is_310plus) = @_;
			$clear_and_bail->($self,
				"This #M{$env_type} environment specifies an alternative bosh_env, but ".
				"is marked as a create-env (proto) environment. Create-env deployments ".
				"can't use a #C{genesis.bosh_env} value, so please remove it, or mark ".
				"this environment as a non-create-env environment.  It may be that ".
				"bosh_env is configured in an inherited environment file."
			) if $is_create_env && $has_bosh_env;
			return unless $is_bosh_kit;
			$clear_and_bail->($self,
				"This #M{$env_type} environment does not use create-env nor does it ".
				"specify an alternative #C{genesis.bosh_env} as a deploy target.  ".
				"Please provide the name of the BOSH environment that will deploy this ".
				"environment, or mark this environment as a create-env environment."
			) if $is_310plus && !($is_create_env || $has_bosh_env );
			$clear_and_bail->($self,
				"This #M{$env_type} environment does not use create-env (proto) or ".
				"specify an alternative #C{genesis.bosh_env} as a deploy target.  ".
				"Please provide the name of the BOSH environment that will deploy this ".
				"environment, or mark this environment as a create-env environment."
			) unless $is_create_env || $has_bosh_env;
		};

		my $different_bosh_env = ($self->bosh_env->{description}//$self->name) ne $self->name;

		if ($self->kit->feature_compatibility("2.8.0")) {
			# Kits that are explicitly compatible with 2.8.0 can specify if they
			# support or require create-env deployments.

			# use_create_env is already sanitized to 'yes', 'no', or 'allow' by Genesis::Kit
			my $kuce = $self->kit->metadata('use_create_env');

			if ($kuce eq 'yes') {
				$clear_and_bail->($self,
					"This kit only allows create-env deployments, but this environment ".
					"specifies an alternative bosh_env.  Please remove the ".
					"#C{genesis.bosh_env} entry from the environment file."
				) if $different_bosh_env;
				return 1;
			};
			if ($kuce eq 'no') {
				$clear_and_bail->($self,
					"BOSH environments must specify the name of the parent BOSH director ".
					"that will deploy this environment under #C{genesis.bosh_env} in the ".
					"file, because unlike other kits, it cannot derive its director from ".
					"its environment name."
				) if $is_bosh_director && !$different_bosh_env;
				return 0 ;
			}

			# Allow, but not required to use create-env
			my $is_create_env = undef;
			# genesis.use_create_env is already normalized to 1/0 by load()
			my $euce = $self->lookup('genesis.use_create_env', undef);
			my $is_310plus = $self->feature_compatibility("3.1.0-rc1");
			my $is_proto = grep {$_ eq 'proto'} @{$self->lookup('kit.features', [])};
			if ($is_310plus && $is_bosh_director) {
				# proto feature removed in 3.1.0-rc1
				$is_create_env = ($euce || !$different_bosh_env) ? 1 : 0;
			} elsif ($euce) {
				$is_create_env = 1;
			} elsif ($is_proto) {
				# Proto feature forces create-env (checked before bosh_env)
				$is_create_env = 1;
			} elsif ( $is_bosh_director && $different_bosh_env) {
				$is_create_env = 0;
			} else {
				$is_create_env = 0;
			}
			if ($is_proto && $different_bosh_env) {
				$clear_and_bail->($self,
					"This environment is marked as a create-env (proto) environment ".
					"by using the #M{proto} feature, but also specifies an alternative ".
					"bosh_env.  Create-env deployments can't use a #C{genesis.bosh_env} ".
					"value, so please remove it."
				);
			}

			$validate_create_env_state->(
				$self,$is_create_env,$different_bosh_env,$self->type,
				$is_bosh_director,$is_310plus
			);
			return $is_create_env;
		}

		# Before 2.8.0, we only support create-env deployments for bosh deployments.
		return 0 unless $is_bosh_director;

		# If creating a new bosh environment, we need to do some special handling.

		# Support pre-v2.8.0 create env schemes...
		my $euce;
		if ($self->exists) {
			my $features = scalar($self->lookup(['kit.features', 'kit.subkits'], []));
			$euce = scalar(grep {$_ =~ /^(proto|bosh-init|create-env)$/} @$features) ? 1 : 0; # FIXME: remove bosh-init prior to 3.1.0, proto prior to 3.2.0
		} else {
			$euce = $ENV{GENESIS_BOSH_ENVIRONMENT} ? 0 : 1;
		}
		dump_var detected=>$euce, diff => $different_bosh_env;
		$validate_create_env_state->($self,$euce,$different_bosh_env,"bosh",1);
		return $euce;
	});
}

# }}}
# can_build_cloud_configs - returns true if the environment can build a cloud config {{{
sub can_build_cloud_configs {
	my $self = shift;
	return 0 unless $self->feature_compatibility("3.1.0-rc.9");
	# Cloud-config generation is an OCFP-only concern; non-OCFP envs
	# have their cloud-config managed externally regardless of whether
	# the kit happens to provide a cloud-config hook.
	return 0 unless $self->is_ocfp;
	return 0 unless $self->lookup('genesis.manage-cloud-configs', 1);
	return 1;
}

# }}}

# effective_minimum_version - max(env_min, repo_min); the single floor that
# feature gates consult, so a low env_min can't artificially disable kit
# features supported by the higher repo_min (and vice versa). {{{
sub effective_minimum_version {
	my ($self) = @_;
	return $self->_memoize(sub {
		my $env_min  = $self->lookup(['genesis.min_version', 'genesis.minimum_version'], '') =~ s/^v//ri;
		my $repo_min = $self->top->config->get('minimum_version', '') =~ s/^v//ri;
		my @declared = grep { length $_ } ($env_min, $repo_min);
		return '0.0.0' unless @declared;
		my $max = shift @declared;
		for my $v (@declared) { $max = $v if new_enough($v, $max) }
		return $max;
	});
}

# }}}
# effective_minimum_version_source - returns 'environment' or 'repository'
# to identify which side contributed the effective floor.  When both
# declared values agree, prefers 'repository' (the broader scope). {{{
sub effective_minimum_version_source {
	my ($self) = @_;
	return $self->_memoize(sub {
		my $env_min  = $self->lookup(['genesis.min_version', 'genesis.minimum_version'], '') =~ s/^v//ri;
		my $repo_min = $self->top->config->get('minimum_version', '') =~ s/^v//ri;
		return undef unless length($env_min) || length($repo_min);
		return 'environment' unless length $repo_min;
		return 'repository'  unless length $env_min;
		# Both set; pick whichever is >= the other.  Tie -> repository.
		return new_enough($env_min, $repo_min) && $env_min ne $repo_min
			? 'environment'
			: 'repository';
	});
}

# }}}
# minimum_genesis_version - legacy alias for effective_minimum_version. {{{
sub minimum_genesis_version {
	$_[0]->effective_minimum_version;
}

# }}}
# feature_compatibility - returns true if the min version for the environment meets or exceeds the specified version {{{
sub feature_compatibility {
	my ($self,$version) = @_;
	trace("Comparing %s environment specified version (%s) to %s feature base", $self->name, $self->minimum_genesis_version, $version);
	return new_enough($self->minimum_genesis_version,$version);
}

# }}}
# validate_genesis_version_requirements - checks if the environment's minimum genesis version is compatible with the given version {{{
sub validate_genesis_version_requirements {
	my ($self) = @_;

	my @warnings = ();
	my @errors = ();
	my $running_version = $Genesis::VERSION;
	my $env_min = $self->lookup(['genesis.min_version', 'genesis.minimum_version'], '') =~ s/^v//ri;
	my $repo_min = $self->top->config->get('minimum_version','') =~ s/^v//ri;

	# Determine effective minimum (whichever is greater)
	my $effective_min;
	my $source;
	if ($env_min && $repo_min) {
		# Use whichever is greater as the effective floor.  Mismatch
		# between the two declared floors is informational only --
		# the running-version check below uses the greater.
		$effective_min = new_enough($env_min, $repo_min) ? $env_min : $repo_min;
		$source = $effective_min eq $repo_min ? 'repository' : 'environment';
		debug(
			"Environment minimum_version (%s) and repository (%s) differ; ".
			"using effective minimum %s from %s",
			$env_min, $repo_min, $effective_min, $source
		) if $env_min ne $repo_min;
	} elsif ($env_min) {
		$effective_min = $env_min;
		$source = 'environment';
	} elsif ($repo_min) {
		$effective_min = $repo_min;
		$source = 'repository';
	} else {
		$effective_min = '0.0.0';
		$source = 'unspecified';
	}

	# Check running version against effective minimum
	if ($running_version eq "(development)") {
		# Development version, no minimum check
		push @warnings, "Running Genesis in development mode, skipping minimum version checks";
		return {
			errors => \@errors,
			warnings => \@warnings,
			effective_minimum => $effective_min,
			running_version => $running_version,
			source => $source,
		};
	}
	if ($effective_min && !new_enough($running_version, $effective_min)) {
		my $err_source = $env_min ? "environment" : "repository";
		push @errors, sprintf(
			"Genesis version %s does not meet the minimum required version %s ".
			"specified by the %s",
			$running_version, $effective_min, $err_source
		);
	}

	return {
		errors => \@errors,
		warnings => \@warnings,
		effective_minimum => $effective_min // '0.0.0',
		running_version => $running_version,
		source => $source,
	};
}

# }}}
# get_call_path - returns the path to the genesis binary {{{
sub get_call_path {
	my ($self) = @_;
	return $self->_memoize(sub {
		my $bin = $ENV{GENESIS_CALL_BIN} || humanize_bin();
		$bin = "'$bin'" if $bin =~ / \(\)!\*\?/;
		return $bin;
	});
}

# }}}
# get_call_path_with_env - returns the path to the genesis binary and the environment name {{{
sub get_call_path_with_env {
	my ($self) = @_;
	my $bits = $self->_memoize(sub {
		my $bin = $self->get_call_path();
		my $is_alt_path = defined($ENV{GENESIS_CALLER_DIR}) && $self->path ne $ENV{GENESIS_CALLER_DIR};

		my $env_ref = $self->name;
		if (($ENV{GENESIS_PREFIX_TYPE}//'') eq 'search') {
			$env_ref = "$ENV{GENESIS_PREFIX_SEARCH}";
		} else {
			$env_ref .= '.yml' if (grep {$_ eq $self->name} known_commands);
			$env_ref = humanize_path($self->path)."/$env_ref" if $is_alt_path;
		}
		$env_ref = "'$env_ref'" if $env_ref =~ / \(\)!\*\?/;
		return [$bin, $env_ref];
	});
	return wantarray ? @$bits : join(' ', @$bits);
}

# }}}
# workpath - provide the path to the temporary file storage for this envionment {{{
sub workpath {
	my ($self, $relative) = @_;
	return $relative ? "$self->{__tmp}/$relative"
	                 :  $self->{__tmp};
}

# }}}
# _refuse_operator_call_form - refuse the (( op(args) )) form spruce also accepts {{{
#
# Genesis supports operators written (( op args )), and every place it reads
# or rewrites one assumes that form: the adaptive merge's deferral, the
# vaultinfo sanitiser entombment runs, and the vault and grab detectors.  The
# call form slips past all of them, so it is refused before any merge rather
# than taught to each, naming the file, the line, and the form to write.
# Only the environment's own files are read, its genesis.inherits files
# among them, which are found by a merge with no evaluation that the call
# form does not trouble; comment lines are passed over.
sub _refuse_operator_call_form {
	my ($self) = @_;
	return $self->_memoize(sub {
		my ($self) = @_;
		# A file that will not parse fails the listing of what is inherited,
		# and is the merge's to refuse, so the name-based files stand in.
		my @files = eval {$self->actual_environment_files};
		@files = $self->potential_environment_files unless @files;

		my @found;
		for my $file (grep {-f $self->path($_)} @files) {
			my $line = 0;
			for (split /\n/, slurp($self->path($file))) {
				$line++;
				next if /^\s*#/;
				while (/(\(\(\s*[A-Za-z][\w-]*\s*\((.*)\)\s*\)\))/g) {
					my $written = $1;
					(my $rewrite = $written) =~ s/^\(\(\s*([A-Za-z][\w-]*)\s*\((.*)\)\s*\)\)$/(( $1 $2 ))/;
					push @found, sprintf("#C{%s} line %d: #R{%s} - write #G{%s}",
						$file =~ s{^\./}{}r, $line, $written, $rewrite);
				}
			}
		}
		bail({exitcode => CONFIG},
			"Environment #C{%s} writes a spruce operator in the #y{(( op(args) ))} call ".
			"form, which Genesis does not support:\n%s\nWrite each as #y{(( op args ))}.",
			$self->name, join("\n", map {"  $_"} @found)
		) if @found;
		return 1;
	});
}

# }}}
# potential_environment_files - list the heirarchal environment files possible for this env {{{
sub potential_environment_files {
	my $env = $ENV{PREVIOUS_ENV} || ''; # ci pipelines need to pull cache for previous envs
	return $_[0]->relate($env, ".genesis/cached/$env");
}

# }}}
# actual_environment_files - list the heirarchal environment files that exist for this env {{{
sub actual_environment_files {

	# This will return all name-based and explicitly inherited environment files, with itself last.
	my ($self, $seen) = @_;

	my $ref = $_[0]->_memoize('__actual_files', sub {
		my $self = shift;
		if ($self->{is_from_envvars} && ! -f $self->path($self->file)) {
			my $tmpenv = $self->workpath("reconstructed-env.yml");
			save_to_yaml_file($self->params,$tmpenv);
			return [$tmpenv];
		}
		# FIXME:  SUPER IMPORTANT - we need to handle cached files too (ie pipeline support)
		my $self_filename = "./".$self->name.".yml";
		my @files;
		$seen //= {$self_filename => -1}; # Ensure we always include self last.

		# This will cycle through all the name-based inherited files that exist, including itself.
		my @existing_ancestors = (grep {-f $self->path($_)} $self->potential_environment_files);
		my $i = 1;
		for my $ancestor_file (@existing_ancestors) {
			next if $seen->{$ancestor_file}++ > 0; # Already seen this file
			$seen->{$ancestor_file} = 1;

			# This will cycle through all explicitly inherited files of the target
			# file (NOT including the file itself), and any actual files they inherit
			# by explicit inheritance.  We need to make sure it doesn't include itself
			# or any other files already seen to avoid infinite loops.
			my @ignore_files = keys %$seen;
			#push(@ignore_files, $self_filename) unless $seen->{$self_filename};
			for my $inherited_file ($self->_genesis_inherits($ancestor_file, @ignore_files)) {

				# For any explicitly inherited file, we need to check if it has any
				# name-based files that it should inherit as well (and recursively, if
				# they have any explicit inherits).  This should never return already
				# seen files (or the current file name).

				# Check if the inherited file should inherit name-based files
				my ($inherited_name) = $inherited_file =~ m{.*/([^/]*)\.yml$};
				next unless $inherited_name; # This should never happen, but just in case...
				my $inherited_env = bless({name => $inherited_name, top => $self->top}, ref($self)); # Lightweight env object for inspecting name-based relationships

				# Pass in the seen files to avoid duplicates and infinite loops
				for my $ancestor ($inherited_env->actual_environment_files($seen)) {
					push(@files, $ancestor);
					$seen->{$ancestor}++;
				}

				# The name-based scan above only finds files in the deployment root,
				# so an inherited file that lives in a subdirectory (./ops/bloc.yml)
				# is never returned by it.  Add the inherited file itself, after its
				# own ancestors, unless the scan already placed it.
				unless ($seen->{$inherited_file}) {
					push(@files, $inherited_file);
					$seen->{$inherited_file}++;
				}
			}
			push( @files, $ancestor_file);
		};
		return \@files;
	});
	return @$ref;
}

# }}}
# _propagation_file_kinds - the propagation set with each path marked {{{
#
# The one place the triggering split is decided.  A triggering path is one
# whose change means deploy me.  A non-triggering path must be current on the
# deployment branch without its change meaning deploy me, and those are
# .genesis/config, since nothing in it reaches the manifest, and the reaction
# scripts under bin/, since a changed script takes effect at the next deploy
# whenever that comes.
#
# The pipeline overrides file and .genesis/manifests appear nowhere here.  The
# first is compiler input, read only when compiling, which happens on control,
# and the second exists only where a deploy wrote it.
#
# Returns a hashref of git-root-relative path to 1 for triggering and 0 for
# not.
sub _propagation_file_kinds {
	my ($self) = @_;
	my %files;

	# Env file hierarchy (ancestors + self), kit-relative and triggering
	for my $f ($self->actual_environment_files) {
		$f =~ s{^\./}{};
		$files{$f} = 1;
	}

	# Kit source (compiled tarball or dev directory), triggering
	if ($self->kit->is_dev) {
		$files{'dev/'} = 1;
	} else {
		my $source = $self->kit->{source};
		if ($source) {
			my $rel = $source;
			$rel =~ s{^\Q${\$self->path}\E/?}{};
			$files{$rel} = 1;
		}
	}

	require Service::Git;
	my $git = Service::Git->new('.');

	# Manifest fragments the kit's blueprint draws from the repository -- ops
	# files and the like -- triggering.  The enumeration sits in
	# _blueprint_fragments, so the at-commit reader names the same files this
	# one does rather than keeping a second list beside it that can drift
	# from it.  The handle is handed on rather than built there, so the
	# prefix below is applied exactly once.
	$files{$_} = 1 for $self->_blueprint_fragments($git);

	# Config, non-triggering
	$files{'.genesis/config'} = 0;

	# The embedded genesis Top::embed writes for CI use, which is the eighth
	# kind and reaches no branch at all today.  Triggering, because a genesis
	# version can change rendering and hook behaviour, which is the thing a
	# pipeline exists to prove in lab before prod.
	$files{'.genesis/bin/genesis'} = 1;

	# Kit overrides, which Genesis::Kit::metadata picks up by existence alone
	# and which carry the credential, certificate and provided definitions --
	# triggering.
	$files{'kit-overrides.yml'} = 1 if -f $self->path('kit-overrides.yml');

	# Reaction scripts, non-triggering
	my $reactions = $self->lookup('genesis.reactions', {});
	if (ref($reactions) eq 'HASH') {
		for my $phase (values %$reactions) {
			next unless ref($phase) eq 'ARRAY';
			for my $action (@$phase) {
				next unless ref($action) eq 'HASH' && $action->{script};
				$files{"bin/$action->{script}"} = 0;
			}
		}
	}

	# Prefix kit-relative paths to git-root-relative, keeping each mark
	my %out;
	for my $path (sort keys %files) {
		my ($prefixed) = $git->prefixed($path);
		$out{$prefixed} = $files{$path};
	}

	# The tracked extra paths are already git-root-relative and validated,
	# and they default to triggering, because an operator declares them
	# precisely because the deployment needs them.
	$out{$_} = 1 for $self->track_additional_files;

	# The repository's code owners, where deliveries arrive as pull requests,
	# since GitHub reads them from the branch a pull request is against
	# (D217).  Git-root-relative already, and non-triggering.
	if ($self->requires_pull_request) {
		require Genesis::Top;
		my ($path) = grep {-f $git->root."/$_"} Genesis::Top::CODEOWNERS_PATHS();
		$out{$path} = 0 if defined $path;
	}

	return \%out;
}

# }}}
# requires_pull_request - whether deliveries to this environment arrive as pull requests {{{
#
# genesis.pipeline.require_pr of the merged environment, read as the
# topology reads it.
sub requires_pull_request {
	my ($self) = @_;
	my $said = $self->lookup('genesis.pipeline.require_pr', '');
	return 0 unless defined $said;
	# A YAML true arrives as a boolean object, which reads as 1 or 0.
	require Scalar::Util;
	return 0 if ref($said) && !Scalar::Util::blessed($said);
	$said = "$said";
	return 0 unless length $said;
	return $said =~ /^(false|no|0)$/i ? 0 : 1;
}

# }}}
# propagation_files - git-root-relative paths this env depends on for pipeline propagation {{{
#
# The whole set with no option, the triggering subset with triggering => 1,
# and the non-triggering subset with triggering => 0.
sub propagation_files {
	my ($self, %opts) = @_;
	my $kinds = $self->_propagation_file_kinds;

	# Guarded on defined rather than on exists, because a caller that means
	# the whole set often reaches here as triggering => $want with $want
	# undefined, and the two spellings are indistinguishable at the call
	# site.  Under exists that call answers the non-triggering half and says
	# nothing, which is a deployment branch carrying neither the environment
	# file nor the kit.
	return sort keys %$kinds unless defined $opts{triggering};

	my $want = $opts{triggering} ? 1 : 0;
	return sort grep {($kinds->{$_} ? 1 : 0) == $want} keys %$kinds;
}

# }}}
# propagation_files_at - the propagation set as it stood at a control commit {{{
#
# The at-commit reader, sliced the way propagation_files slices the
# working-tree one, so a caller that wants the triggering half at a commit
# asks for it in the same word at both readers.  The guard is on defined
# rather than on exists for the reason propagation_files gives.
sub propagation_files_at {
	my ($self, $commit, %opts) = @_;
	my $kinds = $self->_propagation_file_kinds_at($commit, %opts);

	return sort keys %$kinds unless defined $opts{triggering};

	my $want = $opts{triggering} ? 1 : 0;
	return sort grep {($kinds->{$_} ? 1 : 0) == $want} keys %$kinds;
}

# }}}
# _propagation_file_kinds_at - the set at a commit, with each path marked {{{
#
# The set is read from the tree at the commit being delivered and never from
# the working tree, because a restructure moves the prefix that defines the
# set, and a walk reading today's configuration for every commit would look
# for bosh/** at commits where nothing lives there.  We materialise the
# deployment root's config and environment files as they stand at the commit
# and answer through the ordinary readers over that tree, so the merged
# hierarchy decides the reactions and the tracked files as it always does.
# The blueprint's repository-side fragments are the one kind read on control
# instead, because that is where the kit is.
#
# Every path carries the mark its kind gives it, exactly as the working-tree
# builder marks them, so the walk can read the set and its triggering half out
# of one scratch tree rather than writing a second one for the second reading.
#
# A commit's tree never changes, so each environment's set at each commit is
# read once in the process and answered from memory after, which is what lets
# a delivery made once its branch is checked out use the set the walk read
# standing on control (T453).  The walk and the delivery hold different
# objects for one environment, so the memory is the process's, keyed on the
# environment's name, the clone and the commit.
my %KINDS_AT;
sub _propagation_file_kinds_at {
	my ($self, $commit, %opts) = @_;

	require Service::Git;
	my $git = $opts{git} ||= Service::Git->new('.');
	my $key = join("\0", $self->name, $git->root, $git->sha($commit) // $commit);
	return {%{$KINDS_AT{$key} //= $self->_read_propagation_file_kinds_at($commit, %opts)}};
}

# }}}
# _read_propagation_file_kinds_at - read the set at a commit out of a scratch tree {{{
sub _read_propagation_file_kinds_at {
	my ($self, $commit, %opts) = @_;

	require Service::Git;
	require Genesis::Top;
	my $git = $opts{git} || Service::Git->new('.');

	my $prefix = $self->_deployment_root_at($git, $commit);
	return {} unless defined $prefix;

	my %tree = map {$_ => 1} $git->ls_tree($commit, $prefix eq '' ? '.' : $prefix);

	# What the deployment root holds at the commit, named as the deployment
	# root names it.  Every kind below that has to ask whether a path exists
	# asks this listing, so nothing is answered out of the working tree and
	# nothing depends on what the scratch tree happens to carry.
	my @held = map {s{^\Q$prefix\E}{}r} keys %tree;

	require File::Temp;
	# One scratch tree per call, taken down when the call returns, because a
	# walk reads a commit for every environment and workdir's directories
	# stand until the process ends.
	my $scratch = File::Temp->newdir();
	my $root    = "$scratch";

	# The deployment root is written out whole rather than a file at a time,
	# because the kit's blueprint hook runs against this tree and reads the
	# root it is pointed at, and because an archive carries the bytes and the
	# modes git holds, which a file read through a pipe does not.  It costs
	# one extraction for each commit a walk reads, and it is what makes every
	# answer below the commit's own rather than the working tree's.
	my $archive = File::Temp->new(SUFFIX => '.tar');
	run({dir => $git->root, output => 'reveal',
		onfailure => "Failed to read the deployment root at $commit"},
		'git', 'archive', '--format=tar', '-o', "$archive", $commit,
		($prefix eq '' ? () : $prefix));
	my $depth = ($prefix =~ tr{/}{});
	run({dir => $root, output => 'reveal',
		onfailure => "Failed to write out the deployment root at $commit"},
		'tar', '-x', '-f', "$archive",
		($depth ? ('--strip-components', $depth) : ()));

	# An environment whose own file the commit does not carry had no set at
	# that commit, and bare refuses on a file that is not on disk, so the
	# empty answer is given here rather than left to a refusal that ends the
	# walk reading the commit.
	return {} unless -f "$root/.genesis/config"
	              && -f $root.'/'.$self->name.'.yml';

	# The tree is a reading surface rather than a repository, and the Top is
	# opened over it as one, which is what leaves the vault it has none of
	# and the configuration checks it cannot answer both alone.
	#
	# Opening a Top sets GENESIS_ROOT, and attaching a vault sets
	# GENESIS_TARGET_VAULT and SAFE_TARGET, so the environment is localised
	# around the read and this method leaves the process as it found it.
	local %ENV = %ENV;
	my $top = Genesis::Top->new($root, materialised_tree => 1);

	# A blueprint hook asks its environment for a vault, and a tree opened as
	# a reading surface has none of its own, so the caller's vault stands in
	# for the length of the read.  It is the vault the fragments were always
	# enumerated through, since propagation establishes one before it reads a
	# set at all.  A local vault is lent as a remote one is; what cannot be
	# lent is the absence of a vault, and the refusal for that is below,
	# where it can say which read wanted one.
	require Scalar::Util;
	my $vault = eval {$self->top->vault};
	my $lent  = Scalar::Util::blessed($vault) && $vault->isa('Service::Vault');
	$top->set_vault(vault => $vault, session_only => 1) if $lent;

	my $env = Genesis::Env->bare($self->name, $top);

	my %files;

	# The environment file hierarchy, as the names and the explicit inherits
	# stand at the commit.
	$files{$_ =~ s{^\./}{}r} = 1 for $env->actual_environment_files;

	# The configuration, the overrides, and the embedded genesis.  The
	# configuration is non-triggering, since nothing in it reaches the
	# manifest, and the other two are triggering, which is how the
	# working-tree builder marks all three.
	$files{'.genesis/config'} = 0;
	$files{'kit-overrides.yml'} = 1 if $tree{$prefix.'kit-overrides.yml'};
	$files{'.genesis/bin/genesis'} = 1 if $tree{$prefix.'.genesis/bin/genesis'};

	# The kit source, which is the compiled archive the environment names or
	# the dev directory when it runs a dev kit.  A kit named dev is the dev
	# directory whatever version stands beside it, and a version of latest or
	# no version at all is the newest archive the commit holds, which is how
	# Genesis::Top::local_kit_version reads the same declaration, so the two
	# readers name one source for one environment file.
	my $kit = $env->lookup('kit', {});
	$kit = {} unless ref($kit) eq 'HASH';
	my $source;
	if ($kit->{name} && $kit->{name} ne 'dev') {
		$source = _kit_source_at($kit->{name}, $kit->{version}, \@held);
	} elsif (grep {m{^dev/}} @held) {
		$source = 'dev/';
	}

	# A set without its kit is not a set.  The kit renders the manifest and
	# names the fragments the merge consumes, and it is a kind of the set in
	# its own right, so a commit that does not carry the kit the environment
	# declares cannot be delivered.  Answering the rest of the set would have
	# the mirror take the kit off the branch, which is the same ending an
	# answer that reads short always has here.
	bail(
		"#C{%s} declares the kit #C{%s}, which the commit #C{%s} does not ".
		"carry.\n\n".
		"A deployment branch carries the kit it deploys, so the propagation ".
		"set cannot be read at a commit that holds none.  Commit the kit ".
		"under the deployment root, or deliver a commit that does.",
		$self->name,
		join('/', grep {defined && length} $kit->{name} // 'dev', $kit->{version}),
		substr($commit, 0, 10)
	) unless defined $source;
	$files{$source} = 1;

	# The reaction scripts, which are non-triggering paths and which still
	# have to be current on the branch.
	my $reactions = $env->lookup('genesis.reactions', {});
	if (ref($reactions) eq 'HASH') {
		for my $phase (values %$reactions) {
			next unless ref($phase) eq 'ARRAY';
			for my $action (@$phase) {
				next unless ref($action) eq 'HASH' && $action->{script};
				$files{"bin/$action->{script}"} = 0;
			}
		}
	}

	# The additional files the environment tracks, resolved against the tree
	# at the commit.  The listing is what a glob expands against, because the
	# scratch tree holds the configuration and the environment files alone
	# and an entry such as ops/*.yml would match nothing there, while the
	# mirror would then take the operator's files off the branch.  A bare
	# string is promoted to a one-element list here as the working-tree
	# reader promotes it, because an operator who named a single path meant
	# that path in both readings.
	my $tracked = $env->lookup('genesis.pipeline.track_additional_files', []);
	$tracked = [$tracked] if defined $tracked && !ref $tracked;
	$files{$_} = 1 for __PACKAGE__->_resolve_track_additional_files(
		$tracked, $self->name, $root, \@held
	);

	# The hook that names the fragments asks its environment for a vault, and
	# the tree has whatever this read could lend it, so a read with nothing
	# to lend says which read wanted a vault rather than leaving the absent
	# one to complain that the command should not have needed it.
	bail(
		"Cannot read the propagation set of #C{%s} at #C{%s} without a ".
		"vault.\n\n".
		"The kit's blueprint hook names the manifest fragments the set ".
		"carries, and running it reads through a vault.  This command holds ".
		"#C{%s}, which is not one that can be lent to a tree read out of a ".
		"commit.",
		$self->name, substr($commit, 0, 10), (ref($vault) || 'no vault')
	) unless $lent;

	# The blueprint's repository-side fragments, enumerated over the tree the
	# commit holds and checked against its listing below.  They are read here
	# rather than in the caller's own working tree because the writer reads
	# its set while the session stands on the deployment branch, where the
	# kit the blueprint belongs to is not, and a fragment missed there is a
	# fragment the mirror takes off the branch.
	$files{$_} = 1 for $env->_blueprint_fragments($git);

	# Only what the tree at the commit actually holds travels, and a kind that
	# is a directory travels whole.  Each surviving path keeps the mark its
	# kind gave it, so one reading answers the whole set and either half of it.
	my %out;
	for my $path (keys %files) {
		my $prefixed = "$prefix$path";
		next unless $tree{$prefixed} || $prefixed =~ m{/$};
		$out{$prefixed} = $files{$path};
	}

	# The repository's code owners as the commit holds them, where deliveries
	# arrive as pull requests (D217).  Outside the deployment root, so it
	# takes no prefix, and non-triggering.
	if ($env->requires_pull_request) {
		my ($owners) = Genesis::Top->codeowners_at($git, $commit);
		$out{$owners} = 0 if defined $owners;
	}
	return \%out;
}

# }}}
# _deployment_root_at - where this deployment's root sat at a control commit {{{
#
# The prefix that defines the set moves when a flat repository restructures
# under a deployment root, so we find the root by its own config rather than
# by where it stands today.  Returns the git-root-relative prefix with its
# trailing slash, the empty string for a flat repository, or undef where this
# deployment had no root at that commit.
#
# A repository may hold two roots of one deployment type, and listing order
# decides nothing, so the root standing where this command is standing wins.
# Where the commit holds several and none of them is that one, the reader
# says so rather than picking, because a set read under the wrong root is a
# delivery that takes the branch apart.
sub _deployment_root_at {
	my ($self, $git, $commit) = @_;

	my $type = $self->top->type;
	my @roots;
	for my $path ($git->ls_tree($commit, '.')) {
		next unless $path =~ m{^(.*?)\.genesis/config$};
		my $prefix  = $1;
		my $content = $git->show_file($commit, $path) // '';
		my $config  = eval {load_yaml($content)} || {};
		next unless ($config->{deployment_type} // '') eq $type;
		push @roots, $prefix;
	}
	return undef  unless @roots;
	return $roots[0] if @roots == 1;

	my $here = $git->prefix // '';
	my ($mine) = grep {$_ eq $here} @roots;
	bail(
		"The commit #C{%s} holds %d deployment roots of type #C{%s}, at %s, ".
		"and none of them is the root this command is standing in.\n".
		"Run the command from the deployment root whose set you mean.",
		substr($commit, 0, 10), scalar(@roots), $type,
		join(', ', map {sprintf('#C{%s}', $_ eq '' ? '.' : $_)} @roots)
	) unless defined $mine;
	return $mine;
}

# }}}
# _blueprint_fragments - the manifest fragments the blueprint draws from here {{{
#
# The kit's blueprint hook is the authority on which repository-side files the
# merge consumes, and it is run against the tree the environment this is
# called on stands over, so the working-tree reader names what control holds
# and the at-commit reader names what the commit held.  Running the hook needs
# no BOSH configs, but it does need a reachable vault, which propagation
# establishes before it gets here.  Factored out of _propagation_file_kinds so
# the two readers enumerate the same way.
#
# The paths come back deployment-root-relative and the caller prefixes them,
# so the prefix is applied exactly once.  The handle is a parameter for that
# reason and is read by nothing here, which is what keeps this sub from
# building a second one of its own.
#
# An environment carrying no loaded kit is answered all the same, by resolving
# the kit its file declares, because the at-commit reader is built over
# Genesis::Env->bare and a bare environment has no kit of its own.  A
# declaration that resolves to no kit on this machine answers with no
# fragments rather than refusing, since the deployment branch is still owed
# every other kind.
sub _blueprint_fragments {
	my ($self, $git) = @_;

	my $env = $self;
	unless ($self->{kit}) {
		my $declared = $self->lookup('kit', {});
		$declared = {} unless ref($declared) eq 'HASH';
		my $kit = $self->top->local_kit_version(
			$declared->{name}, $declared->{version}
		);
		# No kit would mean no fragments, and a set that reads short has the
		# mirror take them off the branch.
		bail(
			"Cannot name the blueprint fragments of #C{%s}: the kit #C{%s} it ".
			"declares cannot be loaded from #C{%s}.",
			$self->name,
			join('/', grep {defined && length} $declared->{name}, $declared->{version}),
			$self->top->local_kits_path
		) unless $kit;

		# A shallow copy carries the kit, so the environment the caller
		# handed us is left as bare as it arrived.
		$env = bless {%$self}, ref($self);
		$env->{kit} = $kit;
	}

	# A fragment that does not lie under the deployment root is the kit's
	# own, extracted where the kit was unpacked, and it travels inside the
	# kit source rather than as a repository-side path.
	my $root = $env->path;

	my %out;
	for my $f ($env->kit_files(1)) {
		next unless $f =~ s{^\Q$root\E/}{};
		$out{$f} = 1;
	}
	return sort keys %out;
}

# }}}
# track_additional_files - extra paths that travel with this env's branch {{{
#
# This key was once called genesis.pipeline.required_files, and the
# rename changed nothing else.  The paths stay deployment-root-relative,
# <env> substitutes the environment's name and never the deployment slug,
# and a glob expands as it did.  The key is read from the merged
# environment.
sub track_additional_files {
	my ($self) = @_;

	my $entries = $self->lookup('genesis.pipeline.track_additional_files', []);

	# The declaration is a list and the validator promotes a bare string to
	# a one-element one, so the reader does the same.  An operator who
	# named a single path got no refusal, and used to get no file either.
	$entries = [$entries] if defined $entries && !ref $entries;
	return () unless ref($entries) eq 'ARRAY' && @$entries;

	require Service::Git;
	my $git  = Service::Git->new('.');
	my $root = $git->root;

	# Top root = git root + git prefix (e.g., "$repo/bosh" for a bosh/ kit)
	my $top_root = $root;
	if (my $prefix = $git->prefix) {
		(my $p = $prefix) =~ s{/$}{};
		$top_root = "$root/$p" if length $p;
	}

	my @top_relative = __PACKAGE__->_resolve_track_additional_files(
		$entries, $self->name, $top_root
	);
	return $git->prefixed(@top_relative);
}

# _resolve_track_additional_files - the pure resolution behind it {{{
# Class method so the resolution can be tested without an Env or Service::Git.
sub _resolve_track_additional_files {
	my ($class, $entries, $env_name, $root, $listing) = @_;
	return () unless ref($entries) eq 'ARRAY' && @$entries;
	return () unless defined $root && length $root;

	require File::Glob;

	# The pattern is refused before it is expanded, because a name an
	# operator can read is the friendlier refusal, and every expanded
	# result is refused again, because a character class spells the two
	# characters of a parent segment without writing them and the pattern
	# test cannot see through that.  The set is what gets copied between
	# branches, so a result outside the deployment root would put a file
	# there.
	my $refuse_escape = sub {
		my ($candidate, $named) = @_;
		bail(
			"genesis.pipeline.track_additional_files escapes the deployment root.\n".
			"  The entry #C{%s} must be relative to the deployment root, with ".
			"no #R{/}, #R{~/}, or #R{..}.",
			$named
		) if $candidate =~ m{^/}
			|| $candidate =~ m{^~}
			|| $candidate =~ m{(?:^|/)\.\.(?:/|$)};
		return;
	};

	my %out;
	for my $raw (@$entries) {
		next unless defined $raw && length $raw;
		(my $path = $raw) =~ s/<env>/$env_name/g;

		$refuse_escape->($path, $raw);

		# A brace group is an alternation, which _glob_regex names as one of
		# the three things a glob means, so a pattern whose only glob
		# character is a brace has to reach the expansion too.  Reading it
		# as a literal name would add a file that can never exist and leave
		# every real one out of the set.
		if ($path =~ m{[*?\[\{]}) {
			# A caller reading a commit hands in the paths that commit
			# holds, because the tree on disk is not what the set is being
			# read for and may not hold them at all.
			if ($listing) {
				my $re = _glob_regex($path);
				for my $held (grep {$_ =~ $re} @$listing) {
					$refuse_escape->($held, $raw);
					$out{$held} = 1;
				}
			} else {
				my @matches = File::Glob::bsd_glob("$root/$path");
				for my $abs (@matches) {
					(my $rel = $abs) =~ s{^\Q$root/\E}{};
					next unless length $rel;
					$refuse_escape->($rel, $raw);
					$out{$rel} = 1;
				}
			}
		} else {
			$out{$path} = 1;
		}
	}

	return sort keys %out;
}

# }}}
# _glob_regex - one shell glob as a pattern a path list can be matched on {{{
#
# The filesystem answers a glob where there is a filesystem to answer it, and
# a reader working at a commit has a list of paths instead, so the pattern is
# translated once and the list is matched on it.  The translation keeps the
# three things a deployment-root-relative glob means, which are that a star
# and a question mark stop at a directory separator, that a leading dot is
# matched only where the pattern writes one, and that a brace group is an
# alternation.
sub _glob_regex {
	my ($pattern) = @_;

	my @chars = split //, $pattern;
	my $re    = '';
	my $depth = 0;
	my $fresh = 1; # standing at the start of a path segment
	while (@chars) {
		my $c = shift @chars;
		if ($c eq '*') {
			$re .= ($fresh ? '(?!\.)' : '') . '[^/]*';
		} elsif ($c eq '?') {
			$re .= ($fresh ? '(?!\.)' : '') . '[^/]';
		} elsif ($c eq '[') {
			# A bracket standing first in the class is that bracket, which
			# is the one place a class does not end where it looks like it
			# does.
			my $class = '';
			$class .= shift(@chars) if @chars && $chars[0] eq '!';
			$class .= shift(@chars) if @chars && $chars[0] eq ']';
			$class .= shift(@chars) while @chars && $chars[0] ne ']';
			shift @chars;
			$class =~ s{^!}{^};
			$re .= length($class) ? "[$class]" : '\[';
		} elsif ($c eq '{') {
			$re .= '(?:'; $depth++;
		} elsif ($c eq '}' && $depth) {
			$re .= ')'; $depth--;
		} elsif ($c eq ',' && $depth) {
			$re .= '|';
		} else {
			$re .= quotemeta($c);
		}
		# A brace or a comma moves nothing along the path, so a star first
		# in a group is still first in its segment and keeps its guard.
		$fresh = $c eq '/' ? 1
		       : $c =~ m{^[{},]$} ? $fresh
		       : 0;
	}
	$re .= ')' while $depth-- > 0;

	return qr/\A$re\z/;
}

# }}}
# _kit_source_at - the kit archive a commit holds for a declaration {{{
#
# The compiled kit an environment names is one file in the tree, and the
# version it names may be latest or may be missing altogether, which
# Genesis::Top::local_kit_version reads as the newest version present.  The
# same rule is applied here to the paths the commit holds, so the two readers
# name one archive for one environment file.  The archives are looked for
# where Genesis keeps them, under .genesis/kits, which is the default a
# repository has to override to move.
#
# Returns the deployment-root-relative path, or undef where the commit holds
# no archive answering the declaration.
sub _kit_source_at {
	my ($name, $version, $held) = @_;
	return undef unless defined $name && length $name;

	my %archives;
	for my $path (@{$held || []}) {
		next unless $path =~ m{
			^\.genesis/kits/\Q$name\E-
			(\d+(?:\.\d+(?:\.\d+(?:[.-]rc[.-]?\d+)?)?)?)
			\.t(?:ar\.)?gz$
		}x;
		$archives{$1} = $path;
	}
	return undef unless %archives;

	return $archives{$version}
		if defined $version && length $version && $version ne 'latest';
	return $archives{(reverse sort by_semver keys %archives)[0]};
}

# }}}

# }}}
# relate - get hierarchal file relationships with another environment {{{
sub relate {
	my ($self, $them, $common_base, $unique_base) = @_;
	return relate_by_name($self->{name}, ref($them) ? $them->{name} : $them, $common_base, $unique_base);
}

# }}}
# relate_by_name - get hierarchal file relationships between named environments {{{
sub relate_by_name {
	my ($name, $other, $common_base, $unique_base) = @_;
	$common_base ||= '.';
	$unique_base ||= '.';
	$other ||= '';

	my @a = split /-/, $name;
	my @b = split /-/, $other;
	my @c = (); # common

	while (@a and @b) {
		last unless $a[0] eq $b[0];
		push @c, shift @a; shift @b;
	}
	# now @c contains common tokens (us, west, 1)
	# and @a contains unique tokens (preprod, a)

	my (@acc, @common, @unique);
	for (@c) {
		# accumulate tokens: (us, us-west, us-west-1)
		push @acc, $_;
		push @common, "$common_base/".join('-', @acc).".yml";
	}
	for (@a) {
		# accumulate tokens: (us-west-1-preprod,
		#                     us-west-1-preprod-a)
		push @acc, $_;
		push @unique, "$unique_base/".join('-', @acc).".yml";
	}

	trace("[env $name] in relate(): common $_") for @common;
	trace("[env $name] in relate(): unique $_") for @unique;

	return wantarray
		? (@common, @unique)
		: { common => \@common, unique => \@unique };
}

# }}}
# format_yaml_files - return the list of all yaml files used to create the manifest {{{
sub format_yaml_files {
	my ($self, %options) = @_;
	my $local_label = $options{'local-label'} || "./";
	my $padding = $options{padding} || '';

	my @files;
	if ($options{'include-kit'}) {
		my $kit_label   = $options{'kit-label'} || "#G{".$self->kit->id.":} ";
		$local_label = sprintf("%*s", length($kit_label), "#C{local:} ");
		my $env_path = $self->path();
		for ($options{kit_files} ? $options{kit_files}->@* : $self->kit_files) {
			if ($_ =~ qr/^$env_path\/(.*)$/) {
				push @files, "$padding$local_label$1";
			} else {
				push @files, "$padding$kit_label#K{$_}";
			}
		}
	}
	push @files, map {(my $f = $_) =~ s/^\.\//$padding$local_label/; $f}
		($self->actual_environment_files);
	return @files;
}

# }}}
# features - returns the list of features (specified and derived) {{{
sub features {
	my $ref = $_[0]->_memoize(sub {
		my $self = shift;
		my $features = scalar($self->lookup('kit.features', []));
		bail(
			"Environment #C{%s} #G{kit.features} must be an array - got a #y{%s}.",
			$self->name, defined($features) ? (lc(ref($features)) || 'string') : 'null'
		) unless ref($features) eq 'ARRAY';

		my @derived_features = grep {$_ =~ /^\+/} @$features;
		bail(
			"Environment #C{%s} cannot explicitly specify derived features:\n  - %s",
			$self->name, join("\n  - ",@derived_features)
		) if @derived_features;
		$features = $self->kit->run_hook('features',env => $self, features => $features)
			if $self->kit->has_hook('features');
		$features;
	});
	return @$ref;
}

# }}}
# has_feature - returns true if the environment requests the given feature {{{
sub has_feature {
	my ($self, $feature) = @_;
	for my $have ($self->features) {
		return 1 if $feature eq $have;
	}
	return 0;
}

# }}}
# params - get all the values from the hierarchal environment. {{{
sub params {
	return $_[0]->_memoize(sub {
		my $manifest_type = envset("GENESIS_UNEVALED_PARAMS")
			? 'unevaluated_environment'
			: 'partial_environment';
		$_[0]->manifest_provider->$manifest_type->data;
	});
}

# }}}
# defines - true if the given path is defined in the hierarchal environment parameters. {{{
sub defines {
	my ($self, $key) = @_;
	my $found;
	if (defined($self->{__params})) {
		(undef, $found) = struct_lookup($self->params(),$key);
	} else {
		(undef, $found) = $self->lookup_unevaled($key);
	}
	return defined($found);
}

# }}}
# lookup - look up a value from the heirarchal evironment {{{
sub lookup {
	my ($self, $key, $default) = @_;
	$key //= '.';
	return struct_lookup($self->params, $key, $default);
}

# }}}
# lookup_entombed - lookup against the manifest entombed into the parent's credhub, or with self => 1 the env's own; an env that isn't a director reads lookup_unevaled for self {{{
sub lookup_entombed {
	my ($self, $key, $default, %opts) = @_;
	$key //= '.';

	# Only a director has a CredHub of its own to entomb into, so any other
	# env asked for its own build reads its values as they are written.
	return $self->lookup_unevaled($key, $default)
		if $opts{self} && !$self->is_bosh_director;

	# Every other value, and whether the key is there at all, comes from the
	# entombed build, since only evaluating the whole merge shows what its
	# operators make of a value.  A build that fails is raised.  Its blueprint
	# runs before the build downloads the configs it reads, and the CPI step
	# comes before deploy downloads them, so they are fetched here first.  The
	# merge's own are fetched with them, since a blueprint that declares none
	# may still read the cloud config the merge is about to download.
	$self->download_required_configs('blueprint', 'manifest')
		if $self->missing_required_configs('blueprint', 'manifest');
	my $manifest = $opts{self} ? $self->manifest_provider->entombed_self : $self->manifest_provider->entombed;
	my ($value, @found) = struct_lookup($manifest->data, $key, $default);

	# BOSH accepts only absolute names in a CPI config, so each entombed name
	# is qualified with the CredHub it was written to.  That CredHub is only
	# looked up for a value that holds such a name.
	my $credhub;
	$value = $self->_qualify_entombed_refs(sub {$credhub //= $manifest->credhub_target}, $value);
	return wantarray ? ($value, @found) : $value;
}

# }}}
# lookup_entombed_self - lookup_entombed against the env's own credhub, for configs a director uploads to itself {{{
sub lookup_entombed_self {
	my ($self, $key, $default) = @_;
	return $self->lookup_entombed($key, $default, self => 1);
}

# }}}
# _qualify_entombed_refs - a copy of a looked-up value with each ((genesis-entombed/...)) name made absolute in the CredHub it was entombed into {{{
sub _qualify_entombed_refs {
	my ($self, $credhub, $value) = @_;
	return [map {$self->_qualify_entombed_refs($credhub, $_)} @$value]
		if ref($value) eq 'ARRAY';
	return {map {($_ => $self->_qualify_entombed_refs($credhub, $value->{$_}))} keys %$value}
		if ref($value) eq 'HASH';
	return $value if ref($value) || !defined($value);
	return $value =~ s/\(\((genesis-entombed\/[^()\s]+)\)\)/'(('.$credhub->()->_full_path($1).'))'/ger;
}

# }}}
# lookup_unevaled - look up a value from the heirarchal evironment without evaluating operators {{{
sub lookup_unevaled {
	my ($self, $key, $default) = @_;
	$key //= '.';
	return $default unless $self->actual_environment_files();
	return struct_lookup($self->manifest_provider->unevaluated_environment->data, $key, $default);
}

# }}}
# partial_manifest_lookup - look up a value from a best-effort merged manifest for this environment {{{
sub partial_manifest_lookup {
	my ($self, $key, $default) = @_;
	$key //= '.';
	return struct_lookup($self->manifest_provider->partial->data, $key, $default);
}

# }}}
# manifest_lookup - look up a value from a completely merged manifest for this environment {{{
sub manifest_lookup {
	my ($self, $key, $default) = @_;
	$key //= '.';
	return struct_lookup($self->manifest_provider->base_manifest->data, $key, $default);
}

# }}}
# last_deployed_lookup - look up values from the last deployment of this environment {{{
sub last_deployed_lookup {
	my ($self, $key, $default) = @_;
	$key //= '.';
	my $last_manifest = $self->{__last_deployed_lookup_manifest};
	unless ($last_manifest) {
		my $last_manifest_file = scalar($self->last_deployed_manifest(just => 'file'));
		die "No successfully deployed manifest found for $self->{name} environment"
			unless $last_manifest_file;
		$last_manifest = load_yaml_file($last_manifest_file);
		$self->{__last_deployed_lookup_manifest} = $last_manifest;
	}
	return struct_lookup($last_manifest, $key, $default);
}

# }}}
# exodus_lookup - lookup Exodus data from the last deployment of this (or named) deployment {{{
sub exodus_lookup {
	my ($self, $key, $default,$for) = @_;
	$key //= '.';
	$for ||= $self->exodus_slug;
	# The fact half of the staleness comparison.  A read of this
	# environment's own record is not a dependency, so it is not counted.
	$self->note_dependency_read($for) unless $for eq $self->exodus_slug;
	my $path =  $self->exodus_mount().$for;

	my $extended = 0;
	if ($key =~ m#^(/[^:]*)(?::(.*))?#) {
		$path .= $1;
		$key = $2//'';
		$extended = 1;
	}

	# No safe exists check first: has() reads any failure as false, so a
	# refused or unreachable vault would come back as the default.  The read
	# itself tells nothing stored, which is the default, from a read that
	# failed, which bails.
	debug "Retrieving exodus data from $path";
	my $out;
	eval {
		$out = $extended
			? $self->vault->get_path_strict($path)
			: $self->vault->read_flattened_secret($path);
	};
	bail("Could not get %s exodus data from the Vault:\n\n%s", $for, scalar plain_error($@)) if $@;
	return $default unless defined($out);
	return struct_lookup($extended ? $out : unflatten($out), $key, $default);
}

# }}}
# exodus_lookup_strict - exodus_lookup of a /path:key, but a failed Vault read dies instead of reading as the default {{{
sub exodus_lookup_strict {
	my ($self, $key, $default, $for) = @_;
	$for ||= $self->exodus_slug;
	my ($subpath, $inner) = ($key // '') =~ m#^(/[^:]*)(?::(.*))?#
		or bug("exodus_lookup_strict only reads extended #C{/path:key} keys, not #C{%s}", $key // '');
	my $path = $self->exodus_mount().$for.$subpath;
	debug "Retrieving $path from the Vault";
	# Nothing stored there is the one answer that is the default; a read
	# that fails dies, since reading it as the default would look to the
	# caller like an exodus record with nothing in it.
	my $out = eval {$self->vault->get_path_strict($path)};
	bail("Could not get %s exodus data from the Vault:\n\n%s", $for, scalar plain_error($@)) if $@;
	return $default unless defined($out);
	return struct_lookup($out, $inner // '', $default);
}

# }}}
# director_exodus_lookup - lookup Exodus data from the director that deploys this environment {{{
sub director_exodus_lookup {
	my ($self, $key) = (shift, shift);
	$key //= '.';
	my $default = shift if scalar(@_) % 2 == 1;
	my %opts = @_;

	# Return default (with undef source) if this is a create-env environment
	return (wantarray ? ($default, undef) : $default) if $self->use_create_env;

	# Check for cached data
	my $bosh_exodus = undef;
	my $ext_path = undef;
	if ($key =~ m#^(/[^:]*)(?::(.*))?#) {
		$ext_path = $1;
		$key = $2//'';
	}
	if (exists($self->{__director_exodus_cache}{$ext_path//''})) {
		$bosh_exodus = $self->{__director_exodus_cache}{$ext_path//''};
	} else {
		# FIXME: This assumes the bosh deployment is of type 'bosh' -- we need to pass in options to override this if needed.
		my $path = $self->bosh->exodus_path; # changed fromn ${bosh_exodus_mount}${bosh_alias}/$bosh_dep_type";
		my $out;
		if ($ext_path) {
			eval {$out = $self->bosh->vault->get_path("$path$ext_path");}; # changed from $bosh_vault to $self->bosh->vault
			bail "Could not get director exodus data from the Vault: $@" if $@;
		} else {
			# Nothing stored gives the default below; a read that failed bails.
			eval {$out = $self->bosh->vault->read_flattened_secret($path);};
			bail "Could not get director exodus data from the Vault: $@" if $@;
			$out = unflatten($out) if defined($out);
		}
		$bosh_exodus = $self->{__director_exodus_cache}{$ext_path//''} = $out;
	}
	return $bosh_exodus unless defined($key);
	return (wantarray ? ($default, undef) : $default) unless defined($bosh_exodus);
	return struct_lookup($bosh_exodus, $key, $default);
}
# }}}
# dereferenced_kit_metadata - get kit metadata that been filled with environment references {{{
sub dereferenced_kit_metadata {
	my ($self) = shift;
	return $self->kit->dereferenced_metadata(sub {
		my $val = $self->partial_manifest_lookup(@_);
		if (defined($val) && !ref($val) && $val =~ /\(\(\s*vault\s/) {
			my $full_val = eval { $self->manifest_lookup(@_) };
			return $full_val if defined($full_val) && !ref($full_val) && $full_val !~ /\(\(\s*vault\s/;
		}
		return $val;
	}, 1);
}

# }}}
# vault_paths - get the list of paths in the vault for this environment {{{
sub vault_paths {
	my ($self, %opts) = @_;

	$self->manifest_provider
		->base_manifest
		->get_vault_paths(notify=>$opts{notify}//1);
}

# }}}
# scale - returns the scale for the environment {{{
sub scale {
	my ($self) = @_;
	my $scale = $self->lookup('kit.scale');

	return $scale if $scale;
	eval {$scale = $self->director_exodus_lookup('scale',undef)};

	bug(
		"No scale set for %s environment, and no default scale set for ".
		"deployments under %s bosh director.",
		$self->name, $self->bosh->alias
	) if !$scale && $self->kit->requires_scale($self);

	return $scale//'';
}

# }}}
# iaas - the environment's iaas, from kit.iaas, then kit.features, then director exodus {{{
my @_known_iaas = qw(vsphere aws azure google openstack warden);
sub iaas {
	my ($self) = @_;

	# 1. Explicit kit.iaas (OCFP sets this; non-OCFP may also use it)
	my $iaas = $self->lookup('kit.iaas');
	return lc($iaas) if $iaas;

	# 2. Non-OCFP: silently derive from kit.features.
	#    Check kit.features directly via lookup (returns from __params
	#    cache during create).  Do NOT call is_ocfp()/has_feature()
	#    which triggers features() → features hook → get_environment_variables
	#    → iaas() recursion.
	my @features = @{$self->lookup('kit.features', [])};
	my $is_ocfp = grep { $_ eq 'ocfp' } @features;
	unless ($is_ocfp) {
		for my $f (@features) {
			return lc($f) if grep { $f eq $_ } @_known_iaas;
		}
	}

	# 3. Inherit from the BOSH director's exodus data
	unless ($self->use_create_env) {
		eval { $iaas = $self->director_exodus_lookup('iaas') }; # FIXME: How to handle multiple CPIs?
		return lc($iaas) if $iaas;
	}

	# 4. Nothing found, so bail with appropriate guidance
	if ($is_ocfp) {
		bail(
			"No IaaS type set for OCFP environment %s. ".
			"Set #C{kit.iaas} in the environment file or ensure it is ".
			"inherited from the parent BOSH director.",
			$self->name,
		);
	} elsif ($self->use_create_env) {
		bail(
			"No IaaS type found for %s environment (create-env deployment). ".
			"Set #C{kit.iaas} in the environment file or include the IaaS ".
			"as a kit feature (e.g. #C{features: [vsphere, ...]}).",
			$self->name,
		);
	}
	bail(
		"No IaaS type set for %s environment, and no default IaaS type set for ".
		"deployments under %s bosh director.",
		$self->name, $self->bosh->alias
	) if $self->kit->requires_iaas($self);

	return lc($iaas//'');
}

# }}}

# OCFP Stuff
# is_ocfp - returns true if the environment is an OCFP environment {{{
sub is_ocfp {
	my $self = shift;
	return $self->has_feature('ocfp')
}

# }}}
# ocfp_type - returns the type of OCFP environment {{{
sub ocfp_type {
	my $self = shift;
	return '' unless $self->is_ocfp;
	my $name = $self->name;
	# Match -mgmt/-ocf at end or in middle, or mgmt-/ocf- at beginning
	if ($name =~ /-(mgmt|ocf)(?:-|$)/ || $name =~ /^(mgmt|ocf)-/) {
		return $1;
	} else {
		# If it doesn't match, assume it's an OCF environment
		return 'ocf';
	}
}

# }}}
# ocfp_env - returns the OCFP environment name used in vault {{{
sub ocfp_env {
	my $self = shift;
	my $name = $self->name;
	# If -mgmt/-ocf is at the end, replace dash with slash: foo-mgmt -> foo/mgmt
	if ($name =~ /^(.*)-(mgmt|ocf)$/) {
		return "$1/$2";
	}
	# If -mgmt/-ocf is in the middle or mgmt-/ocf- at the beginning, append at end
	# Examples: ocfp-aws-mgmt-us-east-1 -> ocfp-aws-mgmt-us-east-1/mgmt
	#           mgmt-production -> mgmt-production/mgmt
	elsif ($name =~ /-(mgmt|ocf)-/ || $name =~ /^(mgmt|ocf)-/) {
		my $type = $1;
		return "$name/$type";
	} else {
		# mgmt is mgmt, anything else is ocf
		return "$name/ocf";
	}
}

# }}}
#	ocfp_config - returns the OCFP configuration for the environment {{{
sub ocfp_config {
	my ($self) = @_;
	return scalar $self->_memoize(sub {
		return {} unless $self->is_ocfp();
		return scalar $self->vault->get_path($self->ocfp_config_base);
	});
}

# }}}
# ocfp_config_lookup - look up a value from the OCFP configuration {{{
sub ocfp_config_lookup {
	my ($self, $key, $default) = @_;
	return struct_lookup($self->ocfp_config, $key, $default);
}

# }}}

# Policies

# deployment_change_reason_required_policy - returns min length of reason if policy is enabled {{{
sub deployment_change_reason_required_size_policy {
	my $self = shift;
	return $self->_memoize(sub {
		# This comes from two places: OCFP config and the repo config.
		# The OCFP config takes precedence, but if it is not set, then
		# the repo config is used.  Default is false.
		my $length = $self->ocfp_config_lookup('policies.deployment_change_reason_required_size', undef);
		$length //= $self->top->config->get('deployment_change_reason_required_size', 0);
		return $length;
	});
}

# }}}
# user_provided_bosh_creds_policy - returns ignore, allow or require for how BOSH_USER/BOSH_PASSWORD env vars are handled {{{
sub user_provided_bosh_creds_policy {
	my $self = shift;
	return $self->_memoize(sub {
		# This comes from the OCFP config, then repo config, and defaults to 'ignore'.
		my $policy = $self->ocfp_config_lookup('policies.user_provided_bosh_creds', undef);
		$policy //= $self->top->config->get('user_provided_bosh_creds', 'ignore');
		bail(
			"Invalid value for user_provided_bosh_creds policy: %s. Valid values are 'ignore', 'allow', or 'require'.",
			$policy
		) unless $policy =~ /^(ignore|allow|require)$/;
		return $policy;
	});
}

# }}}

# BOSH config stuff - Generic

sub bosh_config_name {
	return $_[0]->name.'.'.$_[0]->type;
}

# BOSH config stuff - CPI

# The CPI config is defined in the environment under the bosh-configs.cpi key.
# The contents of this key are defined as a hash, with the following keys:
#  - enabled: true/false
#  - based-on: 'parent' | <arbitrary name> # TBD: not sure if needed, or how to implement
#  - <arbitrary name>: <cpi config> - whatever the CPI needs to be configured

# Note: If using OCFP, the CPI is always enabled, but can be disabled by setting
# the 'enabled' key to false in the OCFP configuration.

# The current intent is to just apply this to the BOSH director deployments, but
# it could be extended to other deployments in the future (ie we don't know it
# _won't_ work for other deployments).

sub cpi_enabled {
	my $self = shift;
	return $self->cpi_config->{enabled}//$self->is_ocfp
}

sub cpi_config {
	my $self = shift;
	return $self->lookup('bosh-configs.cpi', {});
}

sub cpi_name {
	# REFACTOR: We need a way to determine the name of the cpi for the
	# environment.  In most cases, it will be whatever the director
	# is using, but in some cases, it may be different.  For example,
	# another BOSH deployment will use its own cpi name, and provide
	# its own cpi config.  This is already implmenented, but other cases
	# might need to be considered in the future:
	#
	# A currently unsupported reason for selecting a different cpi name is to
	# support multicloud deployments, where the cpi name is used to determine
	# which cloud is being targeted.
	my $self = shift;
	return undef unless $self->cpi_enabled;
	if ($self->has_hook('cpi-config')) {
		# TODO: Should the kit specify if it wants its own cpi name?
		return join('.', $self->name, $self->iaas, $self->type);
	}
	# Return the base cpi name of the director (now provided by exodus)
	#my $bosh_env = $self->bosh_env;
	#return join('.', $bosh_env->{name}, $self->iaas, $bosh_env->{dep_type}//'bosh')
	return scalar $self->director_exodus_lookup('default_cpi_config', undef);
}

# stated_cpi_name - the CPI an environment says its workloads run under {{{
sub stated_cpi_name {
	my $self = shift;
	my $name = $self->_given_cpi_name;
	return $name if defined $name;

	# Turned on in the environment's own files, with no name given: its own.
	# Not cpi_enabled, which is also true of an OCFP environment that says
	# nothing, and whose AZs the director's advertisement maps.
	return $self->cpi_config->{enabled} ? $self->name : undef;
}

# }}}
# _given_cpi_name - bosh-configs.cpi.name, where it holds a name {{{
sub _given_cpi_name {
	my $self = shift;
	my $name = $self->lookup('bosh-configs.cpi.name', undef);
	return defined($name) && !ref($name) && length($name) ? $name : undef;
}

# }}}
sub cpi_credhub_base {
	# This is the location that the cpi credhub secrets will be uploaded to when
	# the environment is not uploading a director default CPI config.
	my $self = shift;
	my $base = $self->lookup('bosh-configs.cpi.credhub_base');
	return $base // ($self->credhub->base."genesis-entombed/");
}

# instance_group_azs - sorted unique AZ names used across the env's manifest; which AZs the workloads run in {{{
sub instance_group_azs {
	my $self = shift;
	my $igs  = scalar $self->manifest_lookup('instance_groups', []);
	my %seen;
	my @azs = map  { @{ $_->{azs} // [] } }
	          grep { ref($_) eq 'HASH' }
	          @$igs;

	# base_manifest -> unredacted merges without --skip-eval, so any
	# `(( ... ))` reaching here violates the fully-evaluated invariant.
	# Common cause is a spruce marker inside a go-patch document (which
	# never consumes it); an unconsumed `(( replace ))` in particular
	# means the parent's AZ entries are still present alongside the
	# intended replacement.  Filtering the marker hides the corruption;
	# bail so the operator fixes the merge, not the symptom.
	if (my @unresolved = grep { /^\s*\(\(.*\)\)\s*$/ } @azs) {
		bail(
			"Unresolved spruce operator(s) in #C{instance_groups.*.azs}: %s\n".
			"The manifest was not fully evaluated before AZ resolution ran, ".
			"so downstream AZ/CPI selection would use unreliable data.\n".
			"Most common cause: a spruce operator sits inside the #C{value:} ".
			"block of a go-patch ops document.  Genesis merges with ".
			"#C{spruce merge --multi-doc --go-patch}, which applies go-patch ".
			"documents verbatim -- spruce never evaluates inside a #C{value:} ".
			"block, so the operator survives into the resolved manifest.  Note ".
			"that #C{type: replace} already replaces the target outright, which ".
			"makes an inner #C{(( replace ))} both redundant and inert: drop it ".
			"from the ops file's #C{value:} block.\n".
			"An unresolved #C{(( grab ))} (missing target) or #C{(( vault ))} ".
			"(vault unreachable at merge time) reaches here the same way and ".
			"points at the merge inputs instead.",
			join(', ', map { "'$_'" } @unresolved)
		);
	}

	return sort grep { !$seen{$_}++ } @azs;
}

# }}}
# needed_cpis - sorted unique CPI names this env's workloads run as {{{
sub needed_cpis {
	my $self = shift;
	return sort keys %{$self->cpi_az_map};
}

# }}}
# cpi_az_map - hashref of CPI name => sorted AZs using it; pure data, unresolvable AZs bucket under <default> {{{
sub cpi_az_map {
	my $self = shift;
	my @azs = $self->instance_group_azs;
	return {} unless @azs;

	my $cloud_azs = $self->_resolve_cloud_azs;
	my %az_cpi = map  { $_->{name} => $_->{cpi} }
	             grep { ref($_) eq 'HASH' && defined($_->{name}) }
	             @{$cloud_azs || []};

	# An AZ whose CPI nothing here gives is under the one the environment
	# states, and under the director's default where it states none.
	my $unmapped = $self->stated_cpi_name // '<default>';

	my %map;
	for my $az (@azs) {
		my $cpi = $az_cpi{$az};
		$cpi = $unmapped unless defined($cpi) && length($cpi);
		push @{$map{$cpi}}, $az;
	}
	$map{$_} = [sort @{$map{$_}}] for keys %map;
	return \%map;
}

# }}}
# _resolve_cloud_azs - get cloud-config azs from manifest or exodus fallback {{{
sub _resolve_cloud_azs {
	my $self = shift;
	my $cloud_azs = scalar $self->manifest_lookup('azs', []);
	return $cloud_azs if ref($cloud_azs) eq 'ARRAY' && @$cloud_azs;
	return [] if $self->use_create_env;

	my $network = $self->director_exodus_lookup('/network');
	return [] unless ref($network) eq 'HASH'
	              && ref($network->{azs}) eq 'HASH'
	              && %{$network->{azs}};
	return $self->_azs_from_director_network($network);
}

# }}}
# _azs_from_director_network - invert exodus /network into cloud-config azs {{{
sub _azs_from_director_network {
	my ($self, $network) = @_;
	my @cloud_azs;
	for my $key (sort keys %{$network->{azs}}) {
		my $az = $network->{azs}{$key};
		push @cloud_azs, {name => $az->{name}}
			if defined($az->{name}) && length($az->{name});
		if (ref($az->{for_cpi}) eq 'HASH') {
			for my $cpi (sort keys %{$az->{for_cpi}}) {
				my $rendered = $az->{for_cpi}{$cpi};
				push @cloud_azs, {name => $rendered, cpi => $cpi}
					if defined($rendered) && length($rendered);
			}
		}
	}
	return \@cloud_azs;
}

# }}}
# _unresolvable_azs - instance_group AZs not declared in cloud-config {{{
sub _unresolvable_azs {
	my $self = shift;
	my @azs = $self->instance_group_azs;
	return () unless @azs;

	my $cloud_azs = $self->_resolve_cloud_azs;
	my %az_cpi = map  { $_->{name} => 1 }
	             grep { ref($_) eq 'HASH' && defined($_->{name}) }
	             @{$cloud_azs || []};
	return sort grep { !exists $az_cpi{$_} } @azs;
}

# }}}

# _cpi_exodus_overrides - CPI portion of the deploy-time exodus overrides, advertising an inventory only for an inline list we uploaded {{{
sub _cpi_exodus_overrides {
	my $self = shift;
	return {} unless $self->is_bosh_director && $self->cpi_enabled;

	my $overrides = {};
	my $primary = $self->default_cpi_name;
	$overrides->{default_cpi_config} = $primary if defined $primary;

	# Advertise inventory only for an inline list we uploaded ourselves; the
	# advertise-only path can't know what an external director contains.
	my $inline = $self->lookup('bosh-configs.director-cpi.cpis', undef);
	if (defined($inline) && ref($inline) eq 'ARRAY' && @$inline) {
		$overrides->{available_cpis} = [
			map { $_->{name} } grep { defined $_->{name} } @$inline
		];
		$overrides->{cpi_config_name} =
			$self->lookup('bosh-configs.director-cpi.name', 'default');
	}

	return $overrides;
}

# }}}
# default_cpi_name - the primary CPI this env advertises as exodus default_cpi_config, kept separate from cpi_name {{{
sub default_cpi_name {
	my $self = shift;
	return undef unless $self->cpi_enabled;

	# Operator-declared default always wins, with or without an inline cpis
	# block. The advertise-only path uses just director-cpi.default to point
	# at an externally-uploaded CPI without genesis re-uploading it.
	my $declared = $self->lookup('bosh-configs.director-cpi.default', undef);
	return $declared if defined $declared;

	# No explicit default, so fall back to the single-entry inline shortcut.
	my $inline = $self->lookup('bosh-configs.director-cpi.cpis', undef);
	if (ref($inline) eq 'ARRAY' && @$inline == 1 && defined $inline->[0]{name}) {
		return $inline->[0]{name};
	}

	return $self->cpi_name;
}

# }}}
# _resolve_director_cpi_config - the post-deploy CPI self-upload payload, inline director-cpi taking precedence over the hook {{{
sub _resolve_director_cpi_config {
	my ($self, %opts) = @_;
	return () unless $self->cpi_enabled;

	my $credhub_prefix = $opts{credhub_prefix} // "/cpi-config/properties/";

	# Use lookup_entombed_self: post-deploy entombment runs against the
	# deployed director's OWN Credhub (via Manifest::EntombedSelf), so
	# the uploaded cpis carry ((credhub-var)) references that the new
	# director can resolve, not plaintext and not parent-credhub refs
	# (which the new director can't resolve).
	# The lookup is strict, so a value that can't be entombed is raised
	# rather than sent to the director as unevaluated text, and a literal or
	# absent list needs the director's CredHub too whenever the manifest
	# reads the vault.
	if (defined(my $inline = $self->lookup_entombed_self('bosh-configs.director-cpi.cpis', undef))) {
		bail(
			"#C{bosh-configs.director-cpi.cpis} must be a non-empty array of ".
			"CPI entries, got %s.", ref($inline) || 'scalar'
		) unless ref($inline) eq 'ARRAY' && @$inline;

		my @names = grep { defined } map { $_->{name} } @$inline;
		my $declared_default = $self->lookup('bosh-configs.director-cpi.default', undef);
		if (defined $declared_default) {
			bail(
				"#C{bosh-configs.director-cpi.default} = #R{%s} does not match ".
				"any cpi in #C{cpis[]} (have: %s).",
				$declared_default, join(', ', @names)
			) unless grep { $_ eq $declared_default } @names;
		} elsif (@$inline > 1) {
			bail(
				"Multiple entries declared under #C{bosh-configs.director-cpi.cpis} ".
				"(%d); specify #C{director-cpi.default: <name>} to identify the ".
				"primary CPI for legacy single-CPI consumers (exodus ".
				"default_cpi_config).",
				scalar(@$inline)
			);
		}

		my $bosh_config_name = $self->lookup('bosh-configs.director-cpi.name', 'default');
		return ({ cpis => $inline }, {}, 'inline', $bosh_config_name);
	}

	if ($self->has_hook('cpi-config')) {
		my ($config, $secrets, $errors) = $self->run_hook(
			'cpi-config', credhub_prefix => $credhub_prefix, self_upload => 1
		);
		return (undef, undef, 'cpi-config hook', undef, $errors) if $errors;
		return (
			$config,
			$secrets // {},
			'cpi-config hook',
			join('.', $self->cpi_name, 'director'),
		);
	}

	return ();
}

# }}}
# upload_director_cpi_config - I/O wrapper that uploads the resolved CPI config to the new director and entombs its secrets {{{
sub upload_director_cpi_config {
	my ($self, %opts) = @_;

	my ($config, $secrets, $source, $bosh_config_name, $errors)
		= $self->_resolve_director_cpi_config(%opts);

	if ($errors) {
		error("Errors were found in the cpi-config: %s", $errors);
		return 0;
	}
	return 1 unless $source;

	my $bosh = $self->get_target_bosh({self => 1});
	info({pending => 1},
		"[[  - >>uploading CPI config (from %s) to #M{%s} bosh director...",
		$source, $self->name);
	my $tstart = gettimeofday;
	my ($out, $rc, $err) = $bosh->upload_config($config, 'cpi', $bosh_config_name);
	if ($rc) {
		info("#G{failed}" . pretty_duration(gettimeofday - $tstart, 2, 5));
		error("Failed to upload the cpi-config: bosh exited %d (%s)", $rc, Genesis::failure_kind($err, $out));
		Genesis::show_failure_detail('conceal', $err, $out);
		return 0;
	}
	info("#G{done}" . pretty_duration(gettimeofday - $tstart, 2, 5));

	$self->_commit_config_credhub_secrets($secrets) if $secrets && %$secrets;
	return 1;
}

# }}}
# _upload_director_cpi_if_necessary - genesis-side fallback for bosh kits older than 4.0.0, which cannot consume an inline director-cpi {{{
sub _upload_director_cpi_if_necessary {
	my ($self) = @_;

	return 0 unless scalar $self->lookup('bosh-configs.director-cpi.cpis', undef);
	return 0 unless $self->is_bosh_director;

	my $kit = $self->kit;
	return 0 if $kit->is_dev;                          # assume latest
	return 0 if new_enough($kit->version, '4.0.0');    # kit handles it

	info "Older bosh kit (#C{%s}) detected; uploading inline director-cpi config from genesis core",
		$kit->version;
	return $self->upload_director_cpi_config;
}

# }}}
# _commit_config_credhub_secrets - entomb config-derived secrets into the new director's own credhub {{{
sub _commit_config_credhub_secrets {
	my ($self, $secrets) = @_;
	my @paths = keys %{$secrets || {}};
	return 1 unless @paths;

	require Service::Credhub;
	my $bosh = $self->get_target_bosh({self => 1});
	my $credhub = Service::Credhub->from_bosh($bosh);
	my $start = gettimeofday;
	info({pending => 1},
		"[[  - >>entombing %s secrets into #M{%s} BOSH director's credhub...",
		scalar @paths, $self->name);
	for my $path (@paths) {
		my $secret = $secrets->{$path};
		bail("No value specified for the secret %s", $path) unless $secret;
		eval { $credhub->set($path, $secret) };
		if (my $err = $@) {
			info("#G{failed}" . pretty_duration(gettimeofday - $start, 2, 5));
			bail("Failed to entomb the secret %s: %s", $path, $err);
		}
	}
	info("#G{done}" . pretty_duration(gettimeofday - $start, 2, 5));
	return 1;
}

# }}}

# Bosh Config stuff - TODO: sort later
# bosh_config_names - returns a hash of bosh config names proved by the environment {{{
sub bosh_config_names {
	my $self = shift;
	# environments need to be given a name based on the environment name and type
	my $configs = {};
	my $prefix = $self->name . '/' . $self->type;
	my @config_types = $self->kit->provided_configs;
	for my $config_type (@config_types) {
		my ($type, $purpose) = split(/:/,$config_type,2); # Support multiple files per type
		push @{$configs->{$type}}, $prefix.($purpose ? ":$purpose" : '');
	}
	return $configs;
}

# }}}
# env_config_overrides - returns the bosh config overrides for the environment {{{
sub env_config_overrides {
	my ($self, $type) = @_;
	bug("No type specified for bosh config overrides") unless $type;
	my $overrides = $self->lookup("bosh-configs.$type", {});
	# TODO: Need to figure out where to find these overrides
	return $overrides;
}

# }}}
# director_config_overrides - returns the director config overrides for the environment {{{
sub director_config_overrides {
	my ($self, $type) = @_;
	bug("No type specified for director config overrides") unless $type;
	my $overrides = $self->director_exodus_lookup('/bosh-config/'.$type, {});
	return $overrides;
}

# }}}

## Secrets Plan
# is_vaultified - returns true if the environment is vaultified {{{
sub is_vaultified {
	my $self = shift;
	return $self->_memoize('__is_vaultified', sub {

		# Short circuit if we don't meed minimum requirements
		return 0 unless $self->feature_compatibility('3.0.0-rc.1')
			&& ! $self->use_create_env
			&& scalar($self->lookup('genesis.vaultify', 1));

		# If credhub is used explicitly, we can assume we're vaultified
		return 1 if $self->kit->uses_credhub;

		# We might still be using credhub, so check each blueprint file for
		# occurances of 'variables' blocks.  Return on finding at least one.
		my @files = map {
			my $f = $_;
			$f =~ /^\// ? $_ : $self->kit->path($_)
		} $self->kit_files;
		push (@files, $self->actual_environment_files);
		for my $file (@files) {
			# Make sure we're using the top path for relative files
			$file = $self->path($file) unless ($file =~ m#^/#);

			my $content = slurp($file) =~ s/\A---\n//r;
			my @pages = split(/\n---\n/,$content);
			for my $page (@pages) {
				if ($page =~ /^- /) {
					# Go-patch-based arrays file - spruce can't handle these, so need to
					# convert to hash format
					$page = "__ops__:\n$page";
				}
				# Skip empty pages (that may be multiple lines
				next if $page =~ /\A\s*\z/;

				my $data = load_yaml($page);
				next unless $data;
				return 1 if $data->{variables};
				if (exists $data->{__ops__}) {
					return 1 if grep {
						$_->{path} =~ /^\/variables\??\// &&
						$_->{type} ne 'remove'
					} @{$data->{__ops__}};
				}
			}
		}
		return 0;
	});
}

# }}}
# can_be_entombed - returns true if the environment can be entombed {{{
sub can_be_entombed {
	my $self = shift;
	$self->feature_compatibility('3.0.0-rc.1')
	&& ! $self->use_create_env
	&& scalar($self->lookup('genesis.entomb', 1));
}

# }}}
# secrets_store - get the vault store for the environment {{{
sub secrets_store {
	return $_[0]->_memoize(sub{
		my $self = shift;
		require Genesis::Env::Secrets::Store;
		Genesis::Env::Secrets::Store->provide($self, $self->vault);
	});
}

# }}}
# secrets_plan - get the secrets plan {{{
sub secrets_plan {
	my ($self, %opts) = @_;
	my $plan = $self->_memoize(sub {
		my @sources = ('Genesis::Env::Secrets::Parser::FromKit');
		push @sources, 'Genesis::Env::Secrets::Parser::FromManifest' if $self->is_vaultified;
		my $plan = Genesis::Env::Secrets::Plan
			->new($_[0], $self->secrets_store(), $self->credhub, verbose => !$opts{silent})
			->populate(@sources);
		$plan;
	});
	$plan = $plan->filter(@{$opts{paths}//[]});
	$plan->validate unless $opts{no_validate};
	$plan;
}

# }}}
# secret_fixes - what -F would do to the secrets, and what it cannot (D129) {{{
#
# Read-only and quiet: the same validation the deploy's check runs, sorted by
# what fixing it takes.  A user-provided secret has no value to generate, so
# missing or invalid it is the operator's to provide.
sub secret_fixes {
	my ($self) = @_;
	$self->manifest_provider->kit_files(); # the blueprint decides the secrets
	my $plan = $self->secrets_plan(silent => 1);
	my %fixes = (generate => [], rotate => [], provide => []);

	# A path the manifest references that no kit secret defines has no
	# definition to generate from, so it is the operator's, vaultified or
	# not; only its absence is asked, since nothing says what valid is.
	#
	# A kit secret defines each key it writes: a formatted password its
	# formatted key as well, and a certificate, ssh, rsa or dhparams secret
	# the keys its type writes under its bare path, which a manifest reads
	# it by.  Any other key under a kit secret's path, such as a misspelling,
	# has nothing to generate it, so it is the operator's too.  A bare path
	# stays defined, for a reference that names no key.
	my %defined = map {
		my $s = $_;
		map {('/'.(($s->base_path.$_) =~ s{^/}{}r) => 1)} ($s->all_paths, $s->written_paths)
	} $plan->secrets;
	my $base = $self->secrets_base;
	for my $ref (sort keys %{$self->manifest_provider->vault_paths(notify => 0) || {}}) {
		my $full = '/'.($ref =~ s{^/}{}r);
		my ($path, $key) = split /:/, $full, 2;
		next if $defined{$full};
		next if $self->vault->has($path, $key);
		push @{$fixes{provide}}, {
			path => ($full =~ s{^\Q$base\E}{}r), full_path => $full, label => 'Manifest',
			why => 'missing', prompt => $defined{$path}
				? 'referenced by the manifest; the kit secret at its path writes no such key'
				: 'referenced by the manifest; no kit defines it',
		};
	}

	return \%fixes unless $plan->secrets;
	$plan->store->fill($plan->secrets);
	for my $secret ($plan->secrets) {
		my ($result, $msg) = $secret->validate_value($plan);
		next unless $result =~ /^(missing|error)$/;
		my %entry = (path => ($secret->describe)[0], full_path => $secret->full_path,
			written_paths => [map {'/'.(($secret->base_path.$_) =~ s{^/}{}r)} $secret->written_paths],
			label => $secret->label, why => $result eq 'missing' ? 'missing' : 'invalid');
		if ($secret->isa('Genesis::Secret::UserProvided')) {
			push @{$fixes{provide}}, {%entry, prompt => $secret->get('prompt')};
		} else {
			push @{$fixes{$result eq 'missing' ? 'generate' : 'rotate'}}, \%entry;
		}
	}
	return \%fixes;
}

# }}}

# Environment Variables
# hook_callback_bin - the Genesis a hook calls back into (T454) {{{
#
# A packed binary runs the runtime it extracted to $GENESIS_HOME/.genesis,
# while the process's GENESIS_CALLBACK_BIN names the packed file, which in a
# pipeline task is the repository's own and changes with every branch the
# clone checks out.  Where this process is that runtime, a hook is pointed at
# it; the process's value stays as it is, because embed copies it.
sub hook_callback_bin {
	require Cwd;
	my $runtime = ($ENV{GENESIS_HOME} // $ENV{HOME} // '').'/.genesis';
	my $lib     = Cwd::abs_path("$runtime/lib");
	my $running = Cwd::abs_path($INC{'Genesis.pm'} // '');
	return "$runtime/genesis"
		if -x "$runtime/genesis" && $lib && $running && index($running, "$lib/") == 0;
	return $ENV{GENESIS_CALLBACK_BIN};
}

# }}}
# get_environment_variables - returns a hash of all environment variables pertaining to this Genesis::Env object {{{
sub get_environment_variables {
	my ($self, $hook) = @_;
	$hook //= '';

	my $env = $self->_memoize("__env_vars_for_".$hook, sub {
		my $self = shift;
		# Set up the environment variables

		my %env;

		$env{GENESIS_ROOT}        = $self->path;
		$env{GENESIS_ENVIRONMENT} = $self->name;
		# A hook calls back into the Genesis running it, not into whatever a
		# working tree holds at the packed binary's path (T454).
		my $callback = hook_callback_bin();
		$env{GENESIS_CALLBACK_BIN} = $callback if defined $callback;
		$env{GENESIS_TYPE}        = $self->type;
		$env{GENESIS_PREFIX_TYPE} = $ENV{GENESIS_PREFIX_TYPE} || 'none';

		my ($bin, $env_ref)       = $self->get_call_path_with_env();
		$env{GENESIS_CALL}        =
		$env{GENESIS_CALL_BIN}    = $bin;
		$env{GENESIS_ENV_REF}     = $env_ref;
		$env{GENESIS_CALL_ENV}    = join(' ', $bin, $env_ref);

		if ($ENV{GENESIS_COMMAND}) {
			$env{GENESIS_CALL_PREFIX} = sprintf("%s %s %s", $env{GENESIS_CALL_BIN}, $env_ref, $ENV{GENESIS_COMMAND});
			$env{GENESIS_CALL_FULL} = $env{GENESIS_PREFIX_TYPE} =~ /(^search|file)$/
				? $env{GENESIS_CALL_PREFIX}
				: sprintf("%s %s '%s'", $env{GENESIS_CALL},$ENV{GENESIS_COMMAND}, $self->name);
		}

		# Full param json to reconstitution by from_envvars method.
		$env{GENESIS_ENVIRONMENT_PARAMS} = encode_json($self->params);

		# Genesis minimum version (if specified)
		my $min_version = $self->lookup('genesis.min_version');
		$env{GENESIS_MIN_VERSION} = $min_version if $min_version;

		# Vault ENV VARS
		if (my $descriptor = $self->lookup('genesis.vault')) {
			$env{GENESIS_ENV_VAULT_DESCRIPTOR} = $descriptor;
		}
		$env{GENESIS_TARGET_VAULT} = $env{SAFE_TARGET} = $self->vault->ref;
		$env{GENESIS_VERIFY_VAULT} = $self->vault->connect_and_validate->verify || "";

		# Kit ENV VARS
		$env{GENESIS_KIT_NAME}                 = $self->kit->name;
		$env{GENESIS_KIT_VERSION}              = $self->kit->version;
		$env{GENESIS_KIT_PATH}                 = $self->kit->path;
		$env{GENESIS_MIN_VERSION_FOR_KIT}      = $self->kit->genesis_version_min();
		if ($self->exists) {
			# Skip iaas/scale for the features hook, because they're derived
			# from features and calling them here recurses via bosh.
			if ($hook ne 'features') {
				$env{GENESIS_ENV_IAAS}               = $self->iaas();
				$env{GENESIS_ENV_SCALE}              = $self->scale();
			}
			$env{GENESIS_ENV_KIT_OVERRIDE_FILES} = join(' ', $self->kit->env_override_files);
		}

		# Genesis v2.7.0 Secrets management
		# This provides GENESIS_{SECRETS,EXODUS,CI}_{MOUNT,BASE}
		# as well as GENESIS_{SECRETS,EXODUS,CI}_MOUNT_OVERRIDE
		for my $target (qw/secrets exodus ci/) {
			for my $target_type (qw/mount base/) {
				my $method = "${target}_${target_type}";
				$env{uc("GENESIS_${target}_${target_type}")} = $self->$method();
			}
			my $method = "${target}_mount";
			my $default_method = "default_$method";
			$env{uc("GENESIS_${target}_MOUNT_OVERRIDE")} = ($self->$method ne $self->$default_method) ? "true" : "";
		}
		$env{GENESIS_VAULT_ENV_SLUG} = $self->env_vault_slug;
		$env{GENESIS_VAULT_PREFIX} = # deprecated in v2.7.0
		$env{GENESIS_SECRETS_PATH} = # deprecated in v2.7.0
		$env{GENESIS_SECRETS_SLUG} = $self->secrets_slug;
		$env{GENESIS_SECRETS_SLUG_OVERRIDE} = $self->secrets_slug ne $self->default_secrets_slug ? "true" : "";
		$env{GENESIS_ROOT_CA_PATH} = $self->root_ca_path;

		# Credhub support
		my %credhub_env = $self->credhub_connection_env;
		$env{$_} = $credhub_env{$_} for keys %credhub_env;

		# BOSH support
		if ($self->use_create_env) {
			$env{GENESIS_USE_CREATE_ENV} = $self->use_create_env eq 'unknown' ? 'unknown' : 'true';
			for my $bosh_env (qw/ALIAS ENVIRONMENT CA_CERT CLIENT CLIENT_SECRET DEPLOYMENT/) {
				$env{"BOSH_$bosh_env"}=undef; # clear out any bosh variables
			}
		} else {
			$env{GENESIS_USE_CREATE_ENV} = "false";
			$env{BOSH_ALIAS} = $self->bosh_alias;
			if ($self->{__bosh} || grep {$_ eq 'bosh'} ($self->kit->required_connectivity($hook))) {
				my %bosh_env = $self->bosh->environment_variables;
				$env{$_} = $bosh_env{$_} for keys %bosh_env;
			}
		}

		return \%env;
	});

	if ($hook ne 'new' && $hook ne 'features' && !defined($env->{GENESIS_REQUESTED_FEATURES})) {
		$env->{GENESIS_REQUESTED_FEATURES} = join(' ', $self->features);
	}

	return %$env
}

# }}}
# credhub_connection_env - returns environment variables hash for connecting to this environment's Credhub {{{
sub credhub_connection_env {
	my $self = shift;
	my ($credhub_src,$credhub_src_key) = $self->lookup(
		['genesis.credhub_env','genesis.bosh_env','params.bosh','genesis.env','params.env']
	);

	# create-env environments have genesis.bosh_env = '' (empty string)
	# which lookup finds as "defined".  Fall through to the next keys
	# so we don't try to parse an empty string as a BOSH env descriptor.
	if ($credhub_src_key && $credhub_src_key eq 'genesis.bosh_env' && !length($credhub_src // '')) {
		($credhub_src,$credhub_src_key) = $self->lookup(
			['genesis.env','params.env']
		);
	}

	my %env=();

	my $credhub_info = {};
	$env{GENESIS_CREDHUB_EXODUS_SOURCE_OVERRIDE} = "";
	if ($credhub_src_key && $credhub_src_key eq 'genesis.bosh_env') {
		my ($bosh_alias,$bosh_dep_type,$bosh_exodus_vault,$bosh_exodus_mount) = $self->_parse_bosh_env($credhub_src);
		$bosh_alias //= $self->name;
		$bosh_dep_type //= 'bosh';
		$bosh_exodus_mount //= $self->exodus_mount;
		my $bosh_vault = $self->vault;
		if ($bosh_exodus_vault) {
			$bosh_vault = Service::Vault->find_single_match_or_bail($bosh_exodus_vault);
			bail(
				"Could not access vault #C{$bosh_exodus_vault} to retrieve BOSH ".
				"director login credentials"
			) unless $bosh_vault && $bosh_vault->connect_and_validate;
		}
		$env{GENESIS_CREDHUB_EXODUS_SOURCE} = "$bosh_alias/$bosh_dep_type";
		$env{GENESIS_CREDHUB_ROOT}=sprintf("/%s-%s/%s-%s", $bosh_alias, $bosh_dep_type, $self->name, $self->type);
		$credhub_info = $self->_credhub_source_record(
			$bosh_vault, $bosh_exodus_mount, "$bosh_alias/$bosh_dep_type");
	} else {
		$env{GENESIS_CREDHUB_EXODUS_SOURCE_OVERRIDE} =
			(($credhub_src_key || "") eq 'genesis.credhub_env') ? $credhub_src : "";

		my $credhub_path = $credhub_src;
		if ($credhub_src =~ /\/\w+$/) {
			$credhub_path  =~ s/\/([^\/]*)$/-$1/;
		} else {
			$credhub_src .= "/bosh";
			$credhub_path .= "-bosh";
		}
		$env{GENESIS_CREDHUB_EXODUS_SOURCE} = $credhub_src;
		$env{GENESIS_CREDHUB_ROOT}=sprintf("/%s/%s-%s", $credhub_path, $self->name, $self->type);
		$credhub_info = $self->_credhub_source_record(
			$self->vault, $self->exodus_mount, $credhub_src) if ($credhub_src);
	}

	if ($credhub_info) {
		Genesis::Log::register_secret($credhub_info->{credhub_password}, 'credhub-secret');
		$env{CREDHUB_SERVER} = $credhub_info->{credhub_url}||"";
		$env{CREDHUB_CLIENT} = $credhub_info->{credhub_username}||"";
		$env{CREDHUB_SECRET} = $credhub_info->{credhub_password}||"";
		require Service::Credhub;
		$env{CREDHUB_CA_CERT} = Service::Credhub::ca_bundle(
			$credhub_info->{ca_cert}, $credhub_info->{credhub_ca_cert});
	}

	return %env;
}

# }}}
# _credhub_source_record - the exodus record CredHub's connection details are read from {{{
sub _credhub_source_record {
	my ($self, $vault, $mount, $slug) = @_;
	# Genesis's own lookup of where CredHub is.  It is no dependency of the
	# deployment's, so it is not noted as a dependency read.
	(my $path = "$mount/$slug") =~ s{/{2,}}{/}g;
	my $record = eval {$vault->read_flattened_secret($path)};
	bail(
		"Could not get %s exodus data from the Vault:\n\n%s",
		$slug, scalar plain_error($@)
	) if $@;
	return defined($record) ? unflatten($record) : undef;
}

# }}}

# Environment Dependencies
# connect_required_endpoints - ensure external dependencies are reachable {{{
sub connect_required_endpoints {
	my ($self, @hooks) = @_;
	my @endpoints;
	push(@endpoints, $self->kit->required_connectivity($_)) for (@hooks);
	for (uniq(@endpoints)) {
		$self->with_vault   if $_ eq 'vault';
		$self->with_bosh    if $_ eq 'bosh';
		$self->with_credhub if $_ eq 'credhub'; # TODO: write this...!
		bail("Unknown connectivity endpoint type #Y{%s} in kit #m{%s}", $_, $self->kit->id);
	}
	return $self
}

# }}}

# Environment Dependencies - Vault
# vault - get the vault instance for the environment, or default to the top level vault {{{
sub vault {
	my $ref = $_[0]->_memoize(sub {
		my ($self) = @_;
		my $vault_info = $self->get_ancestral_vault();
		return $self->top->vault() unless $vault_info;

		my $details = Service::Vault->parse_vault_descriptor($vault_info);

		return Service::Vault->rebind()
			if (
				in_callback &&
				$ENV{GENESIS_TARGET_VAULT} &&
				$ENV{GENESIS_TARGET_VAULT} eq $details->{url}
			);

		return Service::Vault->get_vault_from_descriptor($vault_info);
	});
	return $ref;

}
# }}}
# with_vault - ensure this environment is able to connect to the Vault server {{{
sub with_vault {
	my $self = shift;
	$ENV{GENESIS_SECRETS_MOUNT} = $self->secrets_mount();
	$ENV{GENESIS_EXODUS_MOUNT} = $self->exodus_mount();
	bail("No vault specified or configured.")
		unless $self->vault;
	return $self;
}

# }}}
# get_ancestral_vault {{{
sub get_ancestral_vault {
	my ($self) = @_;

	my $vault_info = scalar($self->lookup_unevaled('genesis.vault', undef));
	bail(
		"Expecting #C{genesis.vault} to be a singular string value, not a ".lc(ref($vault_info))
	) if ref($vault_info);
	bail(
		"Cannot use spruce operator to specify #C{genesis.vault_info}"
	)	if $vault_info && $vault_info =~ /^\(\(/;
	return $vault_info;
}

# }}}
# root_ca_path - returns the root_ca_path, if provided by the environment file (env: GENESIS_ROOT_CA_PATH) {{{
sub root_ca_path {
	my $self = shift;
	unless (exists($self->{__root_ca_path})) {
		$self->{__root_ca_path} = $self->lookup('genesis.root_ca_path','');
		$self->{__root_ca_path} =~ s/\/$// if $self->{__root_ca_path};
	}

	return $self->{__root_ca_path};
}

# }}}
# secrets_mount - returns the Vault path under which all secrets are stored (env: GENESIS_SECRETS_MOUNT) {{{
sub default_secrets_mount { '/secret/'; }
sub secrets_mount {
	$_[0]->_memoize(sub{
		(my $mount = $_[0]->lookup('genesis.secrets_mount', $_[0]->default_secrets_mount)) =~ s#^/?(.*?)/?$#/$1/#;
		return $mount
	});
}

# }}}
# secrets_slug - returns the component of the Vault path under the mount that represents this environment (env: GENESIS_SECRETS_SLUG) {{{
sub env_vault_slug {
	(my $p = $_[0]->name) =~ s|-|/|g;
	return $p;
}
sub default_secrets_slug {
	return $_[0]->env_vault_slug()."/".$_[0]->top->type;
}
sub secrets_slug {
	$_[0]->_memoize(sub {
		my $slug = $_[0]->lookup(
			['genesis.secrets_path','params.vault_prefix','params.vault'],
			$_[0]->default_secrets_slug
		);
		$slug =~ s#^/?(.*?)/?$#$1#;
		return $slug
	});
}

# }}}
# secrets_base - returns the full Vault path for secrets stored for this environment with / suffic (env: GENESIS_SECRETS_BASE) {{{
sub secrets_base {
	$_[0]->_memoize(sub {
		$_[0]->secrets_mount . $_[0]->secrets_slug . '/'
	});
}

# }}}
# exodus_mount - returns the Vault path under which all Exodus data is stored (env: GENESIS_EXODUS_MOUNT) {{{
sub default_exodus_mount { $_[0]->secrets_mount . 'exodus/'; }
sub exodus_mount {
	$_[0]->_memoize(sub {
		(my $mount = $_[0]->lookup('genesis.exodus_mount', $_[0]->default_exodus_mount)) =~ s#^/?(.*?)/?$#/$1/#;
		return $mount;
	});
}

# }}}
# exodus_slug - returns the component of the Vault path under the Exodus mount for this environment's Exodus data {{{
#
# Redefined through deployment_slug rather than composed separately, so
# the vault path and the deployment branch cannot drift apart.
sub exodus_slug {
	my ($self) = @_;
	return $self->deployment_slug;
}

# }}}
# exodus_base - returns the full Vault path of the Exodus data for this environment (env:  GENESIS_EXODUS_BASE) {{{
sub exodus_base {
	$_[0]->_memoize(sub {
		$_[0]->exodus_mount . $_[0]->exodus_slug
	});
}

# }}}
# dependency_set - the environment's dependencies, and whether they are whole {{{
#
# Dependency tracking has two sources, and the set is the union of them.
# The declared source is genesis.pipeline.track_dependencies, which kits
# need because a hook that calls exodus_lookup never appears in the
# manifest.  The discovered source is every exodus path in the unevaluated
# manifest, which vault_paths already returns.  The deployment's own path
# is excluded, and a member that both sources name counts once.
#
# This is a compile-time read that never refuses.  An environment whose
# blueprint will not render takes the declared set alone, the warning names
# what the render could not reach, and the caller marks that environment's
# discovery incomplete, because a job that cannot render cannot deploy and
# its missing triggers are moot until it can.
sub dependency_set {
	my ($self) = @_;

	my $own = $self->deployment_slug;
	my %set = map {$_ => 1} $self->_declared_dependencies;

	# The render is the one thing here that can fail, so it is the only
	# thing the eval covers, and the failure is reported rather than raised.
	my $paths = eval {$self->vault_paths(notify => 0)};
	if (my $err = $@) {
		warning(
			"Could not render #C{%s}, so only its declared dependencies are ".
			"wired:\n%s\n".
			"Re-run #C{genesis pipeline-apply} once it renders.",
			$self->name, fix_wrap($err)
		);
		return ([sort keys %set], 0);
	}

	# A path under the exodus mount names a deployment in its first two
	# segments, and anything below those is a subpath of that deployment's
	# record rather than a deployment of its own.  The key a vault path
	# carries its reference in is cut off with the colon, so a reference
	# never reaches the slug.
	my $mount = $self->exodus_mount;
	for my $path (keys %$paths) {
		next unless $path =~ m{^\Q$mount\E([^/]+/[^/:]+)};
		next if $1 eq $own;
		$set{$1} = 1;
	}

	return ([sort keys %set], 1);
}

# }}}
# pipeline_record_path - the vault path of this environment's compiled pipeline facts {{{
#
# Beside the environment's own exodus record, under a pipeline subpath,
# so the deploy's rewrite of its record cannot clobber what the apply
# left.
sub pipeline_record_path {
	my ($self) = @_;
	return $self->exodus_base . '/pipeline';
}

# }}}
# pipeline_record - this environment's compiled dependency set and discovery mark {{{
#
# Returns the two fields the apply writes, or undef when the subpath is
# absent, and that undef is the membership test that stands in place of a
# roster, because an environment the applied record does not know is one
# with no pipeline subpath, and the walk asks about its own environment
# rather than searching a list.
#
# The read goes through this environment's own vault, which is where
# exodus_base addresses and where every other exodus read and write in
# this module goes.  An environment that sets genesis.vault keeps its
# record somewhere the repository's vault cannot see, and reading through
# the repository's vault would answer undef and drop that environment out
# of the walk with nothing said.
#
# Called with a field list it writes instead, which is how pipeline-apply
# records what it compiled, and it returns what it wrote.  The set goes in
# as one comma-joined value, because an exodus record is flat and a reader
# that splits one string is simpler than one that reassembles indices.
sub pipeline_record {
	my ($self, %fields) = @_;
	my $path = $self->pipeline_record_path;

	if (%fields) {
		my @deps      = @{$fields{dependencies} || []};
		my $discovery = $fields{discovery} // 'complete';

		$self->vault->authenticate->set($path,
			dependencies => join(',', @deps),
			discovery    => $discovery,
		);

		return {dependencies => [@deps], discovery => $discovery};
	}

	my $data = $self->vault->get($path);
	return undef unless ref($data) eq 'HASH' && keys %$data;
	return {
		dependencies => _decode_path_list($data->{dependencies}),
		discovery    => $data->{discovery} // 'complete',
	};
}

# }}}
# hold_record - the propagation hold standing against this environment {{{
#
# A per-environment record beside the deployments, carrying a reason, who
# set it, where, and when, and nothing else.  Undef when the path is
# absent.  set_hold below writes it and clear_hold deletes it, and
# pipeline-hold and pipeline-release are the two commands that call them,
# while the walk has to honour the record from the day it can exist.
#
# The read goes through this environment's own vault, for the reason
# pipeline_record reads through it, since the hold addresses under
# exodus_base like every other record this module keeps there.  It is one
# strict read, which answers nothing stored apart from a secret with no keys,
# because a hold with every field blank is still a hold.
#
# The vault is asked for outright, the way pipeline_record next door asks
# for it, and not behind a guard that answers no hold where there is none.
# The walk delivers on this answer, so an environment whose vault could not
# be read has to end that environment rather than read as unheld, which is
# the one mistake the record exists to stop.
sub hold_record {
	my ($self) = @_;

	my $data = $self->vault->read_flattened_secret($self->hold_record_path);
	return undef unless defined($data);
	return {
		reason   => $data->{reason},
		user     => $data->{user},
		hostname => $data->{hostname},
		at       => $data->{at},
	};
}

# }}}
# set_hold - write the propagation hold record {{{
#
# The hold is a per-environment record carrying a reason, who set it, where,
# and when, and those four fields are all of it.  The user and the hostname
# take the shape the director's network claim lock writes, so the two identity
# fields read the same way wherever Genesis records who did something.  A time
# held as a value is EXODUS_TIME_FORMAT, and the short numeric form belongs to
# a time that is part of a path, which this record has none of.  The path is
# cleared before the write so a replacing hold cannot leave a key of the hold
# it replaced standing beside it.
sub set_hold {
	my ($self, %rec) = @_;

	bail(
		"Cannot set a propagation hold on #C{%s} without a reason.",
		$self->name
	) unless defined($rec{reason}) && $rec{reason} =~ /\S/;

	my $path = $self->hold_record_path;
	$self->vault->authenticate unless $self->vault->authenticated;
	$self->vault->clear($path);
	$self->vault->set(
		$path,
		reason   => $rec{reason},
		user     => $rec{user}     // ($ENV{USER} // 'unknown'),
		hostname => $rec{hostname} // Sys::Hostname::hostname(),
		at       => $rec{at}       // Time::Piece->new->strftime(EXODUS_TIME_FORMAT),
	);
	return $path;
}

# }}}
# clear_hold - delete the propagation hold record {{{
#
# The release deletes the record and keeps no released-by fields, because a
# cleared hold has no audit value once the next hold replaces it, and the
# release's identity is its own log line.  It returns 1 where a record stood
# and 0 where none did, so `pipeline-release` can say which it did rather than
# claiming to have released a hold nobody set.
#
# The question is whether the path stands, and not whether what is at it is a
# hold anyone can make sense of, so a record that is not a valid one can still
# be released.  A check the vault did not answer raises, and removes nothing.
sub clear_hold {
	my ($self) = @_;

	my $path = $self->hold_record_path;
	$self->vault->authenticate unless $self->vault->authenticated;
	return 0 unless $self->vault->has($path);
	$self->vault->clear($path);
	return 1;
}

# }}}
# hold_record_path - where that record lives {{{
#
# Beside the environment's own exodus record, under a hold subpath, for the
# reason pipeline_record_path sits beside it: a deploy rewrites the record
# itself and must not be able to clear a hold by doing so.
sub hold_record_path {
	my ($self) = @_;
	return $self->exodus_base . '/hold';
}

# }}}
# proposed_record_path - where the proposed record lives {{{
#
# A sibling of deployments and hold, under this environment's own exodus
# base, so one environment's records travel together and a read costs no
# client.
sub proposed_record_path {
	my ($self) = @_;
	return $self->exodus_base.'/proposed';
}

# }}}
# proposed_record - the open pull request this environment is waiting on {{{
#
# Four fields and no more, which are the control commit the pull request
# proposes, its number, its url, and when it was written.  The deploy's
# due-commits warning reads this rather than asking GitHub, so a warning
# costs no API call and works with no token at all.
sub proposed_record {
	my ($self) = @_;
	my $path = $self->proposed_record_path;
	# A read that did not finish raises, since a deploy and a propagate run
	# both act on whether a proposal stands.  get_path answers {} for a path
	# holding nothing, which is no record.
	my $record = $self->vault->get_path($path);
	return undef unless $record && ref($record) eq 'HASH' && %$record;

	# What set_proposed writes always carries both, each as a value.
	my ($subtree) = grep {ref($record->{$_})} qw/control_commit number url at/;
	my $found = $subtree ? "its #C{$subtree} is not a value but a path with more beneath it"
		: !(defined $record->{control_commit} && length $record->{control_commit}) ? "it holds no control commit"
		: !(defined $record->{number} && length $record->{number}) ? "it holds no pull request number"
		: undef;
	bail({state => 'invalid'},
		"The proposed record for #C{%s}, at #C{%s}, is not one Genesis writes: %s.  ".
		"A proposal carries the control commit a pull request proposes and that ".
		"pull request's number.\n\n".
		"#C{safe get %s} shows what is stored there.  Removing it with ".
		"#C{safe rm -rf %s} leaves the environment with no proposal on record.",
		$self->name, $path, $found, $path, $path
	) if $found;

	return {map {($_ => $record->{$_})} qw/control_commit number url at/};
}

# }}}
# set_proposed - write the proposed record for the pull request we opened {{{
#
# The caller gives the control commit the aggregate's marker names, the pull
# request's number, and its URL.  The at field is a value in
# EXODUS_TIME_FORMAT, and the path carries no timestamp of its own, because
# one proposal stands at a time and a path that grew an entry per proposal
# would be a set nobody reads the newest of.
sub set_proposed {
	my ($self, %rec) = @_;

	bail(
		"Cannot write the proposed record for #C{%s} without a control commit",
		$self->name
	) unless $rec{control_commit};
	bail(
		"Cannot write the proposed record for #C{%s} without a pull request ".
		"number", $self->name
	) unless defined $rec{number};

	$self->vault->set_path($self->proposed_record_path, {
		control_commit => $rec{control_commit},
		number         => $rec{number},
		url            => $rec{url} // '',
		at             => $rec{at} || Time::Piece->new->strftime(EXODUS_TIME_FORMAT),
	});
	return $self;
}

# }}}
# clear_proposed - delete the record when the pull request merges {{{
#
# Once the aggregate lands on the deployment branch its marker says what is
# pending, so the pointer has nothing left to point at.
sub clear_proposed {
	my ($self) = @_;
	$self->vault->clear($self->proposed_record_path);
	return $self;
}

# }}}
# last_read_dependencies - the dependency set this environment's last deploy read {{{
#
# The fact half of the staleness comparison.  Every deploy records the
# exodus paths it actually read into its own exodus record, where the
# apply's compiled set is a prediction.  An environment that has not
# deployed since the recording landed reads an empty set, which
# matches an empty compiled set and so is not stale on this input.
#
# The read goes through this environment's own vault, for the reason
# pipeline_record reads through it.  The two are the two halves of one
# comparison and both address under exodus_base, so an environment that
# sets genesis.vault would otherwise have its prediction read from one
# vault and its fact from another, and the two would never agree.
sub last_read_dependencies {
	my ($self) = @_;
	my $data = $self->vault->get($self->exodus_base);
	return [] unless ref($data) eq 'HASH';
	return _decode_path_list($data->{dependencies_read});
}

# }}}
# note_dependency_read, dependencies_read - the set this run read {{{
#
# The set the deploy read is recorded rather than the set the compile
# predicted, because an environment whose blueprint could not render at apply
# time takes its declared set alone and is marked incomplete, and its first
# real deploy is what tells the truth.  The staleness query compares the
# compiled set against this one, which is what wires such an environment in.
#
# Deployment slugs, because that is what the compiled half holds and what
# last_read_dependencies decodes, and the two are the two sides of one
# comparison.
sub note_dependency_read {
	my ($self, $slug) = @_;
	$self->{__dependencies_read}{$slug} = 1 if defined $slug && length $slug;
	return $self;
}

sub dependencies_read {
	my ($self) = @_;
	return [sort keys %{$self->{__dependencies_read} || {}}];
}

# }}}
# deployed_record - the newest successful deployment record, or undef {{{
#
# The deployed commit is exodus git.commit and the certified commit is
# git.control_commit, both in the last successful record.  The manager
# already answers that record and already counts post-failed as successful,
# through is_a_successful_result, because a post-failed deploy landed on BOSH
# and the environment is running.  So this is a name for the four fields the
# README's table fixes and not a second read of the set.
#
# An environment with no record at all answers undef.  One whose history the
# vault would not give raises, because the two callers do different things
# with undef and neither is right for a record nobody read: the branch-class
# gate takes the branch tip or says no deploy is recorded, and the secrets
# warning says nothing.
sub deployed_record {
	my ($self) = @_;
	my $deployment = $self->with_vault->deployments->latest_successful
		or return undef;

	# The two timestamps are the record's own, read through the deployment's
	# named readers.  They were state and dated, and both were dead, because
	# the deployment deletes state as it is constructed, turning it into the
	# result, and no record carries a dated field at all.  A reader asking for
	# either was answered undef every time and nothing noticed, because no
	# caller reads a timestamp.  The gate reads git.commit, the secrets
	# warning reads git.control_commit, and neither has ever asked for a date.
	return {
		git => {
			commit         => $deployment->lookup('git.commit'),
			control_commit => $deployment->lookup('git.control_commit'),
		},
		started   => $deployment->started,
		completed => $deployment->completed,
	};
}

# }}}
# uncertified_secrets_target - the control commit a secrets run serves and the one certified, where they differ {{{
#
# The read half of warn_uncertified_secrets_target, apart from the saying
# so that a command can make the read before its work and stop there on a
# history the vault will not give.
sub uncertified_secrets_target {
	my ($self, $served, $git) = @_;
	my $record = $self->deployed_record or return undef;
	my $certified = $record->{git}{control_commit} or return undef;

	require Genesis::CI::Marker;
	my $ref = $served // $self->top->branch_for($self->name);

	# A clone need not hold the deployment branch at all, and the walk
	# bails where git cannot resolve what it is handed, so the branch is
	# asked for before it is walked.
	return undef unless $git->branch_exists($ref);

	my $served_control = Genesis::CI::Marker::newest($git, $ref) or return undef;
	return undef if $served_control eq $certified;
	return {served => $served_control, certified => $certified};
}

# }}}
# warn_uncertified_secrets_target - say which version the secrets served {{{
#
# H36: one vault holds the secrets for both the version running and the
# version coming, so a rotation against the tip can hand the running version a
# value it cannot consume the next time it is redeployed.  The closure is a
# hold, which comes after the MVP, so until then we say what happened and name
# the risk.  This blocks nothing.
#
# Two control commits are compared and never a deployed commit against a
# certified one, since the two are kept apart.  The version served is a
# deployment-branch commit, and the control commit it carries is the one its
# own marker names.
sub warn_uncertified_secrets_target {
	my ($self, $served, $git, @read) = @_;
	my $gap = @read ? $read[0] : $self->uncertified_secrets_target($served, $git);
	return 0 unless $gap;
	my ($served_control, $certified) = @{$gap}{qw/served certified/};

	$self->notify(warning =>
		"The secrets this run served are for control@#C{%s}, which is not the ".
		"certified commit control@#C{%s} that #C{%s} is running.\n\n".
		"If #C{%s} is redeployed before it deploys the newer commit, it will ".
		"run the version it is running now against these values.  Deploy ".
		"#C{%s} to close the gap, or rerun with #C{--as-deployed} to serve ".
		"the version it is running.",
		$served_control, $certified, $self->name, $self->name, $self->name
	);
	return 1;
}

# }}}
# _decode_path_list - read a vault field holding a list of deployment slugs {{{
#
# A vault field is a string, so a list reaches it in one of two forms.  An
# exodus record is flat, so the records hold a set as one comma-joined
# value, and a JSON array is accepted as well so that a record written by
# hand still reads.
sub _decode_path_list {
	my ($raw) = @_;
	return [] unless defined($raw);
	return [@$raw] if ref($raw) eq 'ARRAY';
	return [] unless length($raw);
	require JSON::PP;
	my $decoded = eval { JSON::PP->new->decode($raw) };
	return [@$decoded] if ref($decoded) eq 'ARRAY';
	return [grep {length} split(/\s*,\s*/, $raw)];
}

# }}}
# _declared_dependencies - the declared half, normalised to deployment slugs {{{
#
# An entry may be a deployment type at this environment or an <env>/<type>
# pair somewhere else, so a bare type takes this environment's name and a
# pair is taken as it was written.  A key holding a single scalar is read
# as a list of one, because a list of one is what an operator who wrote a
# scalar meant.
#
# The list comes back sorted, with duplicates dropped and the deployment's
# own path removed, so it is the finished declared set rather than a
# fragment its one caller has to tidy.  That matters because the whole
# read goes through lookup and reaches no kit, so an environment that will
# not load can still be asked for it, and pipeline-apply asks exactly that
# of an environment whose kit it could not resolve.
sub _declared_dependencies {
	my ($self) = @_;

	my $declared = $self->lookup('genesis.pipeline.track_dependencies', []);
	$declared = [$declared] unless ref($declared) eq 'ARRAY';

	my %set;
	for my $entry (@$declared) {
		my $slug = $entry =~ m{/}
			? $entry
			: sprintf('%s/%s', $self->name, $entry);
		$set{$slug} = 1;
	}
	delete $set{$self->deployment_slug};

	return sort keys %set;
}

# }}}
# ci_mount - returns the Vault path under which all CI secrets are stored (env: GENESIS_CI_MOUNT) {{{
sub default_ci_mount {
	my $store = $_[0]->top->pipeline_secrets_store;
	return $_[0]->secrets_mount . 'ci/' unless $store;
	return sprintf("%s/%s/", $store->{path_prefix}, $store->{team} // '');
}
sub ci_mount {
	$_[0]->_memoize(sub {
		(my $mount = $_[0]->lookup('genesis.ci_mount', $_[0]->default_ci_mount)) =~ s#^/?(.*?)/?$#/$1/#;
		return $mount;
	});
}

# }}}
# ci_pipeline_base - the pipeline scope under ci_mount, for what one root alone uses (D141) {{{
sub ci_pipeline_base {
	my $store = $_[0]->top->pipeline_secrets_store;
	return $_[0]->ci_mount . ($store ? $store->{pipeline} : $_[0]->type) . '/';
}

# }}}
# ci_base - returns the full Vault path under which the CI secrets for this environment are stored (env: GENESIS_CI_BASE) {{{
sub ci_base {
	$_[0]->_memoize(sub {
		my $default = $_[0]->ci_pipeline_base . $_[0]->name . '/';
		(my $base = $_[0]->lookup('genesis.ci_base', $default)) =~ s#^/?(.*?)/?$#/$1/#;
		return $base
	});
}

# }}}
# ci_vault - the store the CI paths live in: the pipeline's secrets store, else this environment's vault (D141) {{{
sub ci_vault {
	$_[0]->_memoize(sub {
		my ($self) = @_;
		# One store per pipeline, so the repository's, not this environment's own.
		return $self->top->pipeline_secrets_vault // $self->vault;
	});
}

# }}}
# ocfp_config_mount - returns the Vault path under which all ocfp_config data is stored (env: GENESIS_OCFP_CONFIG_MOUNT) {{{
sub default_ocfp_config_mount { $_[0]->secrets_mount . $_[0]->lookup('params.ocfp_vault_config_prefix','config') . '/'; }
sub ocfp_config_mount {
	$_[0]->_memoize(sub {
		(my $mount = $_[0]->lookup('genesis.ocfp_config_mount', $_[0]->default_ocfp_config_mount)) =~ s#^/?(.*?)/?$#/$1/#;
		return $mount;
	});
}

# }}}
# ocfp_config_slug - returns the component of the Vault path under the ocfp_config mount for this evironments ocfp_config data {{{
sub ocfp_config_slug {
	my $self = shift;
	# 1. Explicit slug override (full slug including env type)
	my $slug = $self->lookup('params.ocfp_vault_config_slug');
	return $slug if defined $slug;

	# 2. Bloc name from env file (just the bloc name, env type appended)
	my $bloc = $self->lookup('ocfp.bloc');
	if (defined $bloc) {
		return $bloc . "/" . $self->ocfp_type;
	}

	# 3. Fallback: derive from environment name
	return $self->ocfp_env;
}

# }}}
# ocfp_config_base - returns the full Vault path of the ocfp_config data for this environment (env:  GENESIS_OCFP_CONFIG_BASE) {{{
sub ocfp_config_base {
	$_[0]->_memoize(sub {
		$_[0]->ocfp_config_mount . $_[0]->ocfp_config_slug
	});
}

sub ocfp_subnet_prefix {
	return $_[0]->lookup('params.ocfp_subnet_prefix') // 'ocfp';
}

# }}}

# Environment Dependencies - CredHub
# credhub - get the credhub instance for the environment {{{
sub credhub {
	my $ref = $_[0]->_memoize(sub {
		require Service::Credhub;
		my ($self) = @_;
		my %env = $self->credhub_connection_env;
		my $credhub = Service::Credhub->new(
			$self->deployment_name,
			$env{GENESIS_CREDHUB_ROOT},
			$env{CREDHUB_SERVER},
			$env{CREDHUB_CLIENT},
			$env{CREDHUB_SECRET},
			$env{CREDHUB_CA_CERT}
		);
		return $credhub;
	});
	return $ref;
}
# }}}

# Environment Dependencies - BOSH and BOSH Config Files
# with_bosh - ensure the BOSH director is available and authenticated {{{
sub with_bosh {
	$_[0]->bosh->connect_and_validate;
	$_[0];
}

# }}}
# bosh_env - return the bosh_env for this environment {{{
sub bosh_env {
	my $data = $_[0]->_memoize(sub {
		my $self = shift;
		my $env_bosh_target = scalar($self->lookup('genesis.bosh_env', $self->is_bosh_director ? undef : $self->{name}));
		return {} unless $env_bosh_target;
		return scalar($self->_parse_bosh_env($env_bosh_target));
	});
	return wantarray ? @$data{'name', 'dep_type','vault_url','exodus_mount','description'} : $data;
}

# }}}
# director_exodus - where this environment's director keeps its exodus record, as its deploy finds it {{{
sub director_exodus {
	my ($self) = @_;
	return () if $self->use_create_env;
	my ($alias, $dep_type, $vault_url, $mount) = $self->bosh_env;
	return () unless $alias;
	my $vault = $vault_url ? Service::Vault->find_single_match_or_bail($vault_url) : $self->vault;
	return Service::BOSH::Director->_derive_exodus_pointers($alias, $self,
		exodus_vault         => $vault,
		exodus_mount         => $mount,
		bosh_deployment_type => $dep_type,
		rel_to_env           => 'parent',
	);
}

# }}}
# bosh_alias - return the alias of the bosh used to deploy this environment (diminutive of bosh_env) {{{
sub bosh_alias {
	return $_[0]->bosh_env->{name};
}

# }}}
# bosh - the Service::BOSH::Director (or ::CreateEnvProxy) associated with this environment {{{
sub bosh {
	scalar $_[0]->_memoize(sub {
		my $self = shift;
		my $bosh;
		return Service::BOSH::CreateEnvProxy->new($self) if $self->use_create_env;

		# If we're in a callback or under test, just reload from envirionemnt variables.
		if (in_callback || under_test) {
			if ($ENV{GENESIS_BOSH_ENVIRONMENT} && $ENV{BOSH_CLIENT} && is_valid_uri($ENV{GENESIS_BOSH_ENVIRONMENT})) {
				$ENV{BOSH_ENVIRONMENT} = $ENV{GENESIS_BOSH_ENVIRONMENT};
				$ENV{BOSH_ALIAS} ||= scalar($self->lookup('genesis.bosh_env', $self->{name}));
				$ENV{BOSH_DEPLOYMENT} ||= $self->deployment_name;
				$bosh = Service::BOSH::Director->from_environment();
				return $bosh if $bosh;
			}
		}

		# bosh env can be <alias>[/<deployment-type>]@[http(s?)://<host>[:<port>]/][<mount>]
		my ($bosh_alias,$bosh_dep_type,$bosh_exodus_vault_url,$bosh_exodus_mount) = $self->bosh_env;

		my $bosh_vault = $self->vault;
		if ($bosh_exodus_vault_url) {
			$bosh_vault = Service::Vault->find_single_match_or_bail($bosh_exodus_vault_url);
			bail(
				"Could not access vault #C{$bosh_exodus_vault_url} to retrieve BOSH ".
				"director login credentials"
			) unless $bosh_vault && $bosh_vault->connect_and_validate;
		}

		$bosh = Service::BOSH::Director->from_exodus(
			$bosh_alias,
			$self,
			exodus_vault => $bosh_vault,
			exodus_mount => $bosh_exodus_mount,
			bosh_deployment_type => $bosh_dep_type,
			deployment => $self->deployment_name,
			rel_to_env => 'parent',
		) || Service::BOSH::Director->from_alias(  # FIXME: Need to pass in vault and mount/path if this ever gets used...
			$bosh_alias,
			$self,
			rel_to_env => 'parent',
			deployment => $self->deployment_name
		);
		bail(
			"Could not find BOSH director #M{%s} (under exodus #C{%s%s} or by alias in ~/.bosh/config)",
			$bosh_alias,
			$bosh_exodus_mount || $self->exodus_mount,
			$bosh_vault->name eq $self->vault->name ? "" : " in vault ".$bosh_vault->ref

		) unless $bosh;

		warning(
			"Calling shell has BOSH_ALIAS set to %s, but this environment specifies ".
			"the #M{%s} BOSH director; ignoring \$BOSH_ALIAS set in shell\n",
			$ENV{BOSH_ALIAS}, $bosh->alias
		) if ($ENV{BOSH_ALIAS} && $ENV{BOSH_ALIAS} ne $bosh->{alias});

		if ($ENV{BOSH_ENVIRONMENT}) {
			if (is_valid_uri($ENV{BOSH_ENVIRONMENT})) {
				warning(
					"Calling shell has BOSH_ENVIRONMENT set to %s, but this environment ".
					"specifies the BOSH director at #M{%s}; ignoring \$BOSH_ENVIRONMENT ".
					"set in shell.\n",
					Genesis::traced_endpoint($ENV{BOSH_ENVIRONMENT}), Genesis::traced_endpoint($bosh->url)
				) if ($ENV{BOSH_ENVIRONMENT} ne $bosh->url);
			} else {
				error(
					"Calling shell has BOSH_ENVIRONMENT set to %s, but this environment ".
					"specifies the #M{%s} BOSH director; ignoring \$BOSH_ENVIRONMENT set ".
					"in shell.\n",
					$ENV{BOSH_ENVIRONMENT}, $bosh->alias
				) if ($ENV{BOSH_ENVIRONMENT} ne $bosh->alias);
			}
		}

		return $bosh;
	});
}
# }}}
# get_target_bosh - determine the correct BOSH to target for this environment {{{

# REFACTOR: We need an internal method for being able to get the bosh director
#           that this environment is, rather than the director that deloys this
#           environment.  The below does this, but its has too much user-facing
#           output that wouldn't apply to internal usage.
sub get_target_bosh {
	my $self = shift;
	my $options = ref($_[0]) eq 'HASH' ? shift : {@_}; # allow for explicit or implicit option hash
	my $bosh;
	my $bosh_exodus_path;
	my $bosh_lookup_error;

	my $is_director = $self->is_bosh_director;
	my $is_create_env = $self->use_create_env;

	# Handle invalid option combinations first
	bail(
		"Cannot use the #y{--self} and #y{--parent} options together."
	) if ($options->{self} && $options->{parent});
	my $target = (grep {$options->{$_}} qw/self parent/)[0]//'';

	bail(
		"Environment %s is a #M{create-env} deployment, so the #y{--parent} option is invalid.",
		$self->name
	) if ($is_create_env && $target eq 'parent');

	bail(
		"Environment %s is not a BOSH director, so the #y{--self} option is invalid.",
		$self->name
	) if (!$is_director && $target eq 'self');

	bail(
		"Environment %s is a #M{create-env} deployment, but not a BOSH director, ".
		"so there is no BOSH director to target.",
		$self->name
	) if (!$is_director && $is_create_env);

	# Issue warnings for unnecessary options
	unless ($Genesis::RC->get('suppress_warnings.bosh_target' => 0)) {
		warning(
			"\nEnvironment %s is a create-env BOSH director, so the #y{--self} option is unnecessary.\n",
			$self->name
		) if ($is_director && $is_create_env && $target eq 'self');
		warning(
			"\nEnvironment %s is not a BOSH director, so the #y{--parent} option is unnecessary.\n",
			$self->name
		) if (!$is_director && $target eq 'parent');
	}

	# Determine target
	$target ||= 'self' if $is_director && $is_create_env;
	$target ||= 'parent' if !$is_director;
	$target ||= $Genesis::RC->get('default_bosh_target' => 'ask');

	if ($target eq 'ask') {
		# BOSH director deployed by another director - need to ask
		bail(
			"Environment #C{%s} is a BOSH director deployed by another BOSH ".
			"director.  You must specify either #y{--self} or #y{--parent} option ".
			"to target it or its deploying director respectively.",
			$self->name
		) unless in_controlling_terminal;

		my $self_name = $self->name;
		my $bosh_alias = $self->bosh_alias;
		$target = prompt_for_choice(
			"Which BOSH director do you want to target?",
			['self', 'parent'],
			'self',
			[ map {[ $_, s/: .*//r ]} map {csprintf("%s", $_)} (
				"#C{$self_name}: this environment",
				"#C{$bosh_alias}: the BOSH director that deployed this environment"
			) ]
		);
	}

	if ($target eq 'self') {
		$bosh_exodus_path=$self->exodus_base;
		my $exodus_data = eval {$self->vault->get($bosh_exodus_path)};
		# Keep why this failed.  The bail below fires for three different
		# reasons and used to report all of them as a permissions problem,
		# while this eval discarded the one thing that said otherwise.
		if ($@) {
			# First line only: under Carp::Always the rest is a backtrace,
			# which buries the sentence that says what went wrong.
			my $read_error = (split /\n/, "$@")[0] // 'unknown error';
			$read_error =~ s/ at \S+ line \d+\.?\s*$//;
			$bosh_lookup_error = sprintf("reading it failed: %s", $read_error);
		} elsif (ref($exodus_data) ne 'HASH' || !CORE::keys %$exodus_data) {
			$bosh_lookup_error =
				"it is empty -- the director may not have been deployed yet, ".
				"or its exodus data was never uploaded";
		} elsif (!$exodus_data->{url} || !$exodus_data->{admin_password}) {
			$bosh_lookup_error = sprintf(
				"it is incomplete: missing %s",
				join(' and ', map {"#y{$_}"}
					grep {!$exodus_data->{$_}} qw/url admin_password/)
			);
		}
		if ($exodus_data->{url} && $exodus_data->{admin_password}) {
			$bosh = Service::BOSH::Director->from_exodus($self->name, $self,
				exodus_data => $exodus_data,
				exodus_vault => $self->vault,
				exodus_path => $bosh_exodus_path,
				rel_to_env => 'self'
			);
		} else {
			# FIXME: If the environment uses BOSH aliases (ie due to requiring users to log in),
			#        then we will need to update the from_alias method and call to resolve bosh
			#        connection details from the vault and exodus path -- see above.
			$bosh = Service::BOSH::Director->from_alias($self->name, $self, rel_to_env => 'self');
		}
	} else {
		$bosh = $self->bosh;
		$bosh_exodus_path = $self->exodus_base;
	}
	bail(
		"No BOSH connection details found for #C{%s}.\n\n".
		"Looked in #M{%s}, and %s.\n".
		"%s",
		$self->name,
		$bosh_exodus_path,
		$bosh_lookup_error // "no usable connection details were found there",
		$target eq 'self'
			? "No BOSH alias named #C{".$self->name."} is configured locally either."
			: ""
	) unless $bosh;

	return wantarray ? ($bosh, $target, $bosh_exodus_path) : $bosh;
}
# }}}

# Config Management
# configs - return the list of configs being used by this environment. {{{
sub configs {
	my @env_configs = map {
		$_ =~ m/GENESIS_([A-Z0-9_-]+)_CONFIG(?:_(.*))?$/;
		lc($1).($2 && $2 ne '*' ? "\@$2" : '');
	} grep {
		/GENESIS_[A-Z0-9_-]+_CONFIG(_.*)?$/;
	} keys %ENV;
	my @configs = sort(uniq(keys %{$_[0]->{__configs}}, @env_configs));
	return wantarray ? @configs : \@configs; # can't just return the above because scalar/list context crazies
}

# }}}
# required_configs - determine what BOSH configs are needed {{{
sub required_configs {
	my ($self, @hooks) = @_;
	return () if $self->use_create_env;
	return $self->kit->required_configs(uniq($self->_expand_config_hooks(@hooks)));
}

# }}}
# _expand_config_hooks - resolve 'deploy' into the hooks it implies {{{
sub _expand_config_hooks {
	my ($self, @hooks) = @_;
	# _memoize stores the initializer's scalar return value.  The
	# initializer must return an explicit arrayref -- a trailing
	# `push @h, ...` returns the count in scalar context, which
	# would silently shrink @deploy_hooks to a one-element list of
	# an integer (pre-existing bug).
	my @deploy_hooks = @{$self->_memoize('__deploy_hooks', sub {
		my $self = shift;
		my @h = qw/blueprint check manifest/;
		push @h, grep {$self->kit->has_hook($_)} qw(pre-deploy post-deploy);
		return \@h;
	})};
	my @expanded;
	# Keep the literal 'deploy' alongside what it expands to: kits declare
	# requirements against it (vault-2.0.1 ships cloud: [blueprint, deploy,
	# check, manifest]), and consuming it here leaves those declarations
	# unmatched and silently dead.
	push(@expanded, ($_ eq 'deploy' ? (@deploy_hooks, 'deploy') : $_)) for (@hooks);
	return @expanded;
}

# }}}
# prefetch_configs - required configs plus opportunistic cpi; drives downloads, never gating {{{
sub prefetch_configs {
	my ($self, @hooks) = @_;
	return () if $self->use_create_env;
	my @expanded = $self->_expand_config_hooks(@hooks);
	my @configs = $self->kit->required_configs(uniq(@expanded));

	# Gate on `@configs && ...` so we don't append cpi to an empty
	# return -- empty here means the kit signalled "this hook is
	# being skipped" (e.g. GENESIS_CONFIG_NO_CHECK suppresses the
	# check hook; cloud-config hook explicitly returns nothing).
	# Adding cpi in those cases would override the kit's skip signal.
	my %manifest_track = map { $_ => 1 } qw(blueprint check manifest pre-deploy post-deploy);
	if (@configs && grep { $manifest_track{$_} } @expanded) {
		push @configs, 'cpi' unless grep { /^cpi(\@|$)/ } @configs;
	}
	return @configs;
}

# }}}
# missing_required_configs - determine what BOSH configs are missing {{{
sub missing_required_configs {
	my ($self, @hooks) = @_;
	return grep {!$self->has_config($_)} $self->required_configs(@hooks);
}

# }}}
# has_required_configs - determine what BOSH configs are needed {{{
sub has_required_configs {
	my ($self, @hooks) = @_;
	return scalar($self->missing_required_configs(@hooks)) == 0;
}

# }}}
# download_required_configs - determzoine what BOSH configs are needed and download them {{{
sub download_required_configs {
	my ($self, @hooks) = @_;
	# prefetch_configs, not missing_required_configs: the download path wants
	# the opportunistic cpi entry, while the gating path must not have it.
	my @configs = grep {!$self->has_config($_)} $self->prefetch_configs(@hooks);
	return $self unless @configs;
	debug "Missing configs: ".join(', ', @configs);

	my @required = grep { !/^cpi(\@|$)/ } @configs;

	eval { $self->with_bosh };
	if ($@) {
		die $@ if @required;
		debug "Skipping opportunistic cpi prefetch: director unreachable";
		return $self;
	}

	$self->download_configs(@configs);
	return $self;
}

# }}}
# download_configs - download the specified BOSH configs from the director {{{
sub download_configs {
	my ($self, @args) = @_;
	# Trailing hashref carries Director::download_configs %opts
	# (optional, refresh, ...) so env-level callers can drive the
	# Step-3 knobs without reaching past Env into the Director.
	my $opts = (@args && ref($args[-1]) eq 'HASH') ? pop @args : {};
	my @configs = @args;
	@configs = qw/cloud runtime/ unless @configs;

	# Connect once so subsequent has_config_of_type checks read the
	# cached listing (free) rather than re-issuing `bosh configs`.
	my $bosh = $self->with_bosh->bosh;

	# Pre-filter: drop cpi specs when the director has nothing
	# uploaded under the cpi type.  Single-iaas envs hit this --
	# they need no named cpi configs, and silently skipping the
	# spec avoids a spurious "(none uploaded)" bullet in the
	# "Downloading configs from..." block.
	@configs = grep {
		my ($t) = split('@', $_);
		!($t eq 'cpi' && !$bosh->has_config_of_type('cpi'));
	} @configs;
	return $self unless @configs;

	info "Downloading configs from #M{%s} BOSH director...", $self->bosh->{alias};
	my $err;
	for (@configs) {
		my $file = "$self->{__tmp}/$_.yml";
		my ($type,$name) = split('@',$_);
		$name ||= '*';
		my $label = $name eq "*" ? "all $type configs" : $name eq "default" ? "$type config" : "$type config '$name'";
		info {pending => 1}, bullet('empty',$label."...", box => 1);
		# cpi configs are inherently optional: single-iaas envs run
		# entirely against the director's default CPI and upload no
		# named cpi configs.  Force optional=>1 regardless of caller
		# opts so the call returns an empty list instead of bailing
		# when nothing is uploaded.
		my %call_opts = (%$opts, ($type eq 'cpi' ? (optional => 1) : ()));
		my @downloaded = eval {$self->with_bosh->bosh->download_configs($file,$type,$name,%call_opts)};
		if ($@) {
			$err = $@;
			info(
				"\r".bullet(
					'bad',$label.join("\n      ", ('...failed!',"",split("\n",$err),"")),
					box => 1
				)
			);
		} else {
			info(
				"\e[2K\r".bullet(
					'good',$label.($name eq '*' ? ':' : ''),
					box => 1
				)
			);
			$self->use_config($file,$type,$name);
			for (@downloaded) {
				$self->use_config($file,$_->{type},$_->{name});
				info(
					bullet('good',$_->{label}, box => 1, indent => 7)
				)if $name eq "*";
			}
		}
	}

	bail(
		"Could not fetch requested configs from #M{%s} BOSH director at #c{%s}\n",
		$self->bosh->{alias}, Genesis::traced_endpoint($self->bosh->{url})
	) if $err;
	return $self;
}

# }}}
# use_config - specify a local file to use for the given BOSH config {{{
sub use_config {
	my ($self,$file,$type,$name) = @_;
	$self->{__configs} ||= {};
	my $label = $type ||= 'cloud';
	my $env_var = "GENESIS_".uc($type)."_CONFIG";
	if ($name && $name ne '*') {
		$label .= "\@$name";
		$env_var .= "_$name";
	}
	$self->{__configs}{$label} = $file;
	$ENV{$env_var} = $file;
	return $self;
}

# }}}
# has_config - determine if the environment has the specific config file set {{{
sub has_config {
	my ($self, $type, $name) = @_;
	!!$self->config_file($type,$name);
}

# }}}
# config_file - retrieve the path of the local file (provided or downloaded) being used for the named BOSH config {{{
# FIXME: returns '' when nothing is registered, so callers cannot tell "no
# config" from "you forgot to download_configs".  See LIMITATIONS in the POD
# for the two ways out.
sub config_file {
	my ($self, $type, $name) = @_;
	my $label = $type ||= 'cloud';
	my $env_var = "GENESIS_".uc($type)."_CONFIG";
	if ($name && $name ne '*') {
		$label .= "\@$name";
		$env_var .= "_$name";
	}
	return $self->{__configs}{$label} || $ENV{$env_var} || '';
}

sub config_contents {
	my ($self, %opts) = @_;
	my $type = $opts{type} // 'cloud';
	my $name = $opts{name};
	my $to_s = $opts{to_s} // 0;
	my $content = undef;
	# Bug in cloud config download causes all the cloud configs to point at the same file
	# which is already merged together: commenting out the following code for now..
	# if (!defined($name) || $name eq '*') {
	# 	# We need to merge all the configs together for the given type
	# 	my $file_ids = grep { /$type(\@.*)?$/ } $self->configs;
	# 	$name = $self->config_file($type);
	# } else {
	# 	$content = slurp($self->config_file($type,$name));
	# }
	if ($to_s) {
		return slurp($self->config_file($type,$name));
	} else {
		return load_yaml_file($self->config_file($type,$name))
	}
}

# }}}

# Legacy non-generic config methods {{{
# TODO: Remove these
sub download_cloud_config { $_[0]->download_configs('cloud'); }
sub use_cloud_config { $_[0]->use_config($_[1],'cloud'); }
sub cloud_config { return $_[0]->config_file('cloud'); }
sub download_runtime_config { $_[0]->download_configs('runtime'); }
sub use_runtime_config { $_[0]->use_config($_[1],'runtime'); }
sub runtime_config { return $_[0]->config_file('runtime'); }

# }}}

# Kit Components
# kit_files - get list of yaml files from the kit to be used to merge the manifest {{{
sub kit_files {
	my ($self, $absolute) = @_;
	$absolute = !!$absolute; #booleanify it.
	$self->{__kit_files}{$absolute} ||= [$self->kit->source_yaml_files($self, $absolute)];
	return @{$self->{__kit_files}{$absolute}};
}

# }}}
# has_hook - true if the environment's kit provides the specified hook {{{
sub has_hook {
	my $self = shift;
	return $self->kit->has_hook(@_);
}

# }}}
# run_hook - runs the specified hook in the environment's kit {{{
sub run_hook {
	my ($self, $hook, %opts) = @_;
	my @config_hooks = ($hook);
	push(@config_hooks, "addon-".$opts{script})
		if ($hook eq 'addon');

	$self->connect_required_endpoints(@config_hooks);
	$self->download_required_configs(@config_hooks);
	debug "Started run_hook '$hook'";
	return $self->kit->run_hook($hook, %opts, env => $self);
}

# }}}
# shell - provide a bash shell with the hook environment variables and helper functions available {{{
sub shell {
	my ($self, %opts) = @_;
	if ($opts{hook}) {
		my @config_hooks = ($opts{hook});

		if ($opts{hook} =~ /^addon-/) {
			$opts{hook_script} = $opts{hook};
			push(@config_hooks, "addon");
			$opts{hook} = "addon";
		}

		$self->connect_required_endpoints(@config_hooks);
		$self->download_required_configs(@config_hooks);
	}
	info "#Y{Started shell environment for }#C{%s}#Y{:}", $self->name;
	return $self->kit->run_hook('shell', %opts, env => $self);
}

# }}}

# Manifest Management
# manifest_provider - builder for making manifests in different ways {{{
sub manifest_provider {
	return $_[0]->_memoize(sub {
		Genesis::Env::ManifestProvider->new($_[0]);
	});
}

# }}}
# deployment_manifest_type - returns the type of manifest to be generated for deploying this environment {{{
sub deployment_manifest_type {
	my ($self) = @_;

	my $entomb = $self->can_be_entombed;
	if ($self->is_vaultified && @{$self->manifest_provider->unevaluated->data->{variables}//[]}) {
		return $entomb ? 'vaultified_entombed' : 'vaultified';
	} else {
		return $entomb ? 'entombed' : 'unredacted';
	}
}

# }}}
# prunable_keys - list the keys that can be pruned from a manifest and still be deployable {{{
sub prunable_keys {
	return @{$_[0]->_memoize( sub {
		my @keys = (qw(
			meta pipeline params bosh-variables bosh-configs kit genesis exodus compilation
		));
		if (!$_[0]->use_create_env) {
			# bosh create-env needs these, so we only prune them
			# when we are deploying via `bosh deploy`.
			push(@keys, (qw(
				resource_pools vm_types disk_pools disk_types networks azs vm_extensions
			)));
		}
		return \@keys;
	})};
}
# }}}
# last_deploy - where the last successful deploy's files are, by exodus's base data (D231) {{{
sub last_deploy {
	my ($self) = @_;
	my $list   = wantarray;
	my $dated  = $self->exodus_lookup('dated');
	return $list ? (undef, sprintf("exodus records no dated deploy for %s", $self->name)) : undef
		unless $dated;

	my @looked;
	my $when = eval {Time::Piece->strptime($dated, EXODUS_TIME_FORMAT)->epoch};
	my ($record) = grep {
		my $started = $_->started;
		ref($started) eq 'Time::Piece' && defined $when
			? $started->epoch == $when
			: ($started // '') eq $dated;
	} $self->deployments->find(action => 'deploy');
	return {source => 'record', record => $record, dated => $dated} if $record;
	push @looked, "no deployment record started at $dated";

	# Only a repository- or hybrid-store deploy names the copy it left.
	if (my $sha1 = $self->exodus_lookup('manifest_sha1')) {
		my $dir = $self->path('.genesis/manifests');
		my $name = $self->name;
		if (-f "$dir/$name.yml") {
			my %copies;
			for (
				[manifest => "$name.yml"], [vars => "$name.vars"], [store => "$name-store.yml"],
				[state => "$name-state.yml"], [state => "$name-state.json"],
			) {
				$copies{$_->[0]} = slurp("$dir/$_->[1]") if -f "$dir/$_->[1]";
			}
			return {source => 'repository', where => 'the working tree', copies => \%copies, dated => $dated}
				if sha1_hex($copies{manifest}) eq $sha1;
			push @looked, "the working tree's .genesis/manifests/$name.yml is not the last deploy's";
		}
		my ($copies, $why) = $self->top->control_manifest_copies($name);
		if ($copies) {
			my ($commit, $ref) = map {delete $copies->{$_}} qw/commit ref/;
			my $where = sprintf("%s at %s", $ref, substr($commit, 0, 10));
			return {source => 'repository', where => $where, copies => $copies, dated => $dated}
				if sha1_hex($copies->{manifest}) eq $sha1;
			push @looked, "$where holds a .genesis/manifests/$name.yml that is not the last deploy's";
		} else {
			push @looked, $why;
		}
	}

	return {source => 'exodus', dated => $dated} if $self->exodus_lookup('manifest');
	push @looked, "exodus holds no manifest of its own";
	return {source => 'none', dated => $dated, looked => \@looked};
}

# }}}
# last_deployed_manifest_type - the type of the last deployed manifest, where its record says (D233) {{{
sub last_deployed_manifest_type {
	my ($self) = @_;
	# A history that cannot be read is a type that is not known, which the
	# caller takes for a manifest holding values.
	my ($last, $why) = eval {$self->last_deploy};
	$why = $@ if $@;
	unless ($last && $last->{source} eq 'record') {
		debug("The last deployed manifest's type is not known: %s",
			$why // ($last ? "its last deploy left no record ($last->{source})" : 'no last deploy'));
		return undef;
	}
	return scalar($last->{record}->lookup(['manifest.type', 'manifest_type']));
}

# }}}
# _write_last_deploy_copies - control's copies, written where the lookup reads them {{{
sub _write_last_deploy_copies {
	my ($self, $copies) = @_;
	my $dir  = $self->workpath('last-deploy-copies');
	my $name = $self->name;
	mkdir_or_fail($dir) unless -d $dir;
	my %file = (
		manifest => "$name.yml", vars => "$name.vars",
		state => "$name-state.json", store => "$name-store.yml",
	);
	for my $kind (grep {defined $copies->{$_}} keys %file) {
		mkfile_or_fail("$dir/$file{$kind}", 0600, $copies->{$kind});
	}
	return $dir;
}

# }}}
# last_deployed_manifest - get the details of last deployed manifest {{{
sub last_deployed_manifest {
	my ($self, %opts) = @_;

	# REFACTOR: Env::Deployment is now the unified interface for deployment
	#           data; this should go through it, synthesising a deployment
	#           object from the local-file form for legacy environments
	#           rather than reading the three shapes directly.

	$self->notify('retrieving previously deployed manifest data:');

	my $just_return = $opts{just} || '';
	bug(
		"Invalid value for 'just' option: %s.  Must be 'contents' or 'file'",
		$just_return
	) if $just_return && $just_return !~ /^(contents|file)$/;
	my $include_files = $opts{files} || 0;
	my $pruned = !exists($opts{pruned}) || $opts{pruned} || 0;
	my $include_contents = !exists($opts{contents}) || $opts{contents} || 0;

	my $results = undef;
	my $start = gettimeofday;
	my @errors;
	# Where .genesis/manifests copies are read: control's, written out, when
	# the last deploy's were found there, else the working tree's.
	my $copies_dir;
	while (1) {
		if ($self->manifest_store ne 'repository') {
			my $deploy_date = $self->exodus_lookup('dated');
			info({pending => 1},
				"  - looking for cached manifest..."
			);
			# Exodus's base data names the last deploy (D231); with no dated
			# deploy there, the newest record stands in, as it always has.
			my $last = $self->last_deploy;
			my $deployment = !$last ? $self->deployments->latest
				: $last->{source} eq 'record' ? $last->{record} : undef;
			info("#G{done}" . pretty_duration(gettimeofday - $start));
			$start = gettimeofday;
			if ($last && $last->{source} eq 'none') {
				$results = $just_return
					? [undef, undef, undef, undef]
					: {not_found => 1, unmatched => $last->{looked}};
				push(@errors, "The last deploy's files were not found:\n"
					.join("\n", map {"  - $_"} @{$last->{looked}}));
				last;
			}
			if ($last && $last->{source} eq 'repository') {
				# Read by the .genesis/manifests reader below.
				info("  - the last deploy's files are the .genesis/manifests copies in %s", $last->{where});
				$copies_dir = $self->_write_last_deploy_copies($last->{copies})
					unless $last->{where} eq 'the working tree';
			} elsif ($deployment && $deployment->action eq 'deploy') {
				info({pending => 1},
					"  - found manifest in exodus/deployments - retrieving..."
				);
				my $type = $deployment->lookup(['manifest.type', 'manifest_type']);
				my $sha2 = $deployment->lookup(['manifest.sha2', 'manifest_sha2']);
				my $source = 'exodus-deployments';

				# Extract the artifiacts
				my @artifacts = $deployment->artifact_types();
				my $manifest_target = $pruned ? 'manifest' : 'unpruned';
				unless (in_array($manifest_target, @artifacts)) {
					push(@errors, sprintf(
						"Manifest for %s %s is not in the tarball of deployment artifacts",
						$pruned ? 'pruned' : 'unpruned',
						$self->name
					));
					last;
				}
				if ($just_return eq 'contents') {
					my $manifest = $deployment->artifact($manifest_target);
					info("#G{done}".pretty_duration(gettimeofday - $start));
					$results = wantarray ? [$manifest, $type, $sha2, $source] : $manifest;
					last
				}
				mkdir_or_fail($self->workpath('manifests')) unless -d $self->workpath('manifests');
				if ($just_return eq 'file') {
					my $manifest_file = $deployment->extract_artifacts_to(
						$self->workpath("manifests/"), $manifest_target
					);
					info("#G{done}".pretty_duration(gettimeofday - $start));
					$results = wantarray ? [$manifest_file, $type, $sha2, $source] : $manifest_file->{manifest};
					last;
				}

				$results = {
					manifest_type => $type,
					manifest_sha2 => $sha2,
					dated         => $deploy_date,
					deployer      => $deployment->user_description,
					timestamp     => $deployment->timestamp,
					source        => $source,
					artifacts     => []
				};
				for my $name ($deployment->artifact_filenames()) {
					my $file_type =
						$name eq $self->name.".yml" ? 'manifest' :
						$name eq $self->name.'.vars' ? 'vars' :
						$name eq $self->name.'-state.json' ? 'state' :
						$name eq $self->name.'-store.yml' ? 'store' :
						$name eq $self->name.'-unpruned.yml' ? 'unpruned' :
						$name eq $self->name.'-output.log' ? 'log' :
						"other/$name";

					push(@{$results->{artifacts}}, $file_type);
					$results->{$file_type}{source} = $source;
					$results->{$file_type}{sha2} = sha256_hex($deployment->artifact($name));
					if ($include_files) {
						my $artifact_path_map = $deployment->extract_artifacts_to(
							$self->workpath('manifests'), $name
						);
						$results->{$file_type}{path} = $artifact_path_map->{$name} if ($artifact_path_map->{$name});
					}
					$results->{$file_type}{data} = $deployment->artifact($name) if ($include_contents);
				}
				last;

			} else {
				# Check for manifest in base exodus data
				info({pending => 1},
					"  - fetching exodus data..."
				);
				my $manifest_data = $self->exodus_lookup('manifest');
				my $type = $self->exodus_lookup('manifest_type');
				my $sha1 = $self->exodus_lookup('manifest_sha1');
				info("#G{done}".pretty_duration(gettimeofday - $start));

				if ($manifest_data) {
					$start = gettimeofday;
					info({pending => 1},
						"  - found manifest in exodus - retrieving..."
					);
					my $source = 'exodus';
					my $compressed_data = decode_base64($manifest_data);
					unless ($compressed_data) {
						push(@errors, "Failed to decode base64 encoded manifest");
						last;
					}

					my $data;
					gunzip(\$compressed_data => \$data);

					my $is_pruned = ! grep {/^genesis:/} split /\n/, $data;
					if ($pruned && !$is_pruned) {
						my $file_sha1 = sha1_hex($data);
						# The deployed manifest goes in as an argument and comes
						# back out, and both stay out of the trace.
						my ($pruned_data, $rc, $err) = run(
							{output => 'conceal'},
							'fin=$1; shift 1; echo "$fin" | spruce merge "$@" -',
							{redact => $data},
							map {('--prune',$_)} $self->prunable_keys
						);
						if ($rc) {
							# What spruce printed can quote the manifest.
							Genesis::show_failure_detail('conceal', $err, $pruned_data);
							push(@errors, sprintf(
								"Manifest is not pruned, and could not be retroactively pruned: spruce exited %d (%s)",
								$rc, Genesis::failure_kind($err, $pruned_data)
							));
							last;
						}
						if ($file_sha1 ne sha1_hex($data)) { # Check if original data has been tampered with
							push(@errors,
								"Manifest does not match specified sha1 at the time of deployment"
							);
							last;
						}
						$sha1 = sha1_hex($pruned_data); # We're going to fudge the sha1 because we pruned it
						$data = $pruned_data;
					} elsif (!$pruned && $is_pruned) {
						push(@errors, "Manifest is pruned, but unpruned manifest requested");
						last;
					}

					if ($just_return eq 'contents') {
						$results = wantarray ? [$data, $type, $sha1, $source] : $data;
						last;
					}
					my $manifest_file = $self->workpath('manifests/'.$self->name.".yml");
					if ($just_return eq 'file' || $opts{files}) {
						mkdir_or_fail(dirname($manifest_file)) unless -d dirname($manifest_file);
						mkfile_or_fail($manifest_file, $data);
						if ($just_return eq 'file') {
							$results =  wantarray ? [$manifest_file, $type, $sha1, $source] : $manifest_file;
							last;
						}
					}

					$results = {
						manifest_type => $type,
						manifest_sha1 => $sha1,
						dated => $deploy_date,
						deployer => scalar($self->exodus_lookup('deployer')),
						source => $source,
						artifacts => []
					};

					# Legacy workaround - find the non-manifest files in the local repo.
					# First, rename the state.yml file to state.json
					if (-f $self->path(".genesis/manifests/".$self->name."-state.yml")) {
						rename(
							$self->path(".genesis/manifests/".$self->name."-state.yml"),
							$self->path(".genesis/manifests/".$self->name."-state.json")
						);
					}
					my %files = (
						manifest => $manifest_file,
						state =>    $self->path(".genesis/manifests/".$self->name."-state.json"),
						store =>    $self->path(".genesis/manifests/".$self->name."-store.yml"),
						vars =>     $self->path(".genesis/manifests/".$self->name.".vars"),
					);

					for (grep {-f $files{$_}} keys %files) {
						push(@{$results->{artifacts}}, $_);
						$results->{$_}{source} = $_ eq 'manifest' ? $source : 'repository';
						$results->{$_}{sha1} = $_ eq 'manifest'
							? sha1_hex($data)
							: digest_file_hex($files{$_}, 'SHA-1');
						$results->{$_}{path} = $files{$_} if ($include_files);
						$results->{$_}{data} = ($_ eq 'manifest' ? $data : slurp($files{$_}))
							if ($include_contents);
					}
					info("#G{done}".pretty_duration(gettimeofday - $start));
					last;
				}
			}
		}

		# Check for legacy manifest file
		my $type = $self->exodus_lookup('manifest_type');
		my $sha1 = $self->exodus_lookup('manifest_sha1');
		$copies_dir //= $self->path('.genesis/manifests');
		my $mpath = "$copies_dir/".$self->name.".yml";

		if (-f $mpath) {
			info({pending => 1},
				"  - found manifest in .genesis/manifests - retrieving..."
			);

			my $data = load_yaml(slurp($mpath));
			my $is_pruned = exists($data->{genesis});
			if ($pruned && !$is_pruned) {
				push(@errors, "Manifest is not pruned, but pruned manifest requested");
				last;
			} elsif (!$pruned && $is_pruned) {
				push(@errors, "Manifest is pruned, but unpruned manifest requested");
				last;
			}

			if ($just_return eq 'contents') {
				$results = wantarray ? [$data, $type, $sha1, 'repository']: $data;
				last;
			} elsif ($just_return eq 'file') {
				$results = wantarray ? [$mpath, $type, $sha1, 'repository'] : $mpath;
				last;
			}
			$results = {
				manifest_type => $type,
				manifest_sha1 => $sha1,
				dated => scalar($self->exodus_lookup('dated')),
				deployer => scalar($self->exodus_lookup('deployer')),
				source => 'repository',
				artifacts => []
			};
			my %files = (
				manifest => $mpath,
				state =>    "$copies_dir/".$self->name."-state.yml",
				store =>    "$copies_dir/".$self->name."-store.yml",
				vars =>     "$copies_dir/".$self->name.".vars",
			);
			;
			for (grep {-f $files{$_}} keys %files) {
				push(@{$results->{artifacts}}, $_);
				$results->{$_}{source} = 'repository';
				$results->{$_}{sha1} = digest_file_hex($files{$_}, 'SHA-1');
				$results->{$_}{path} = $files{$_} if ($include_files);
				$results->{$_}{data} = slurp($files{$_}) if ($include_contents);
			}
			last;
		} else {
			$results = $just_return  ? [undef, undef, undef, undef] : {not_found => 1};
			unless ($opts{fail_on_error}) {
				push(@errors, "No previously deployed manifest found.");
				last;
			}
		}
	}

	# Check if we have to try harder to find a state file
	if ($self->use_create_env && ref($results) eq 'HASH' && !exists($results->{state}) && !$results->{unmatched}) {
		# No state file found in the exodus-deployments data, so check
		# repository for it.
		$copies_dir //= $self->path('.genesis/manifests');
		my $local_path = "$copies_dir/".$self->name."-state.json";
		$local_path = "$copies_dir/".$self->name."-state.yml" if (! -f $local_path);
		if (-f $local_path) {
			$results->{state} = {
				source => 'repository',
				sha1 => digest_file_hex($local_path, 'SHA-1'),
			};
			$results->{state}{data} = slurp($local_path) if ($include_contents);
			$results->{state}{path} = $local_path if ($include_files);
			push(@{$results->{artifacts}}, 'state');
		}
	}

	if (scalar(@errors)) {
		push @$results, \@errors if ref($results) eq 'ARRAY';
		$results->{errors} = \@errors if ref($results) eq 'HASH';
		trace "Errors: ".join("\n",@errors);
	}
	if (wantarray) {
		trace 'Compound Results: '.Dumper(_lookup_results_for_trace($results, $just_return));
		return %$results if ref($results) eq 'HASH';
		return @$results if ref($results) eq 'ARRAY';
		return ($results);
	} else {
		trace 'Scalar Results: '.Dumper(_lookup_results_for_trace($results, $just_return, 1));
		return $results;
	}
}

# _lookup_results_for_trace - last_deployed_manifest results, contents sized {{{
#
# A deployed manifest and its create-env state, store, and vars files carry
# the director's own credentials, so the trace gets their sizes in their
# place.  Everything else -- sources, digests, paths, errors -- is kept.
sub _lookup_results_for_trace {
	my ($results, $just, $scalar) = @_;
	my $sized = sub {
		my $data = shift;
		return $data unless defined($data);
		my $bytes = ref($data) ? length(JSON::PP->new->canonical->encode($data)) : length($data);
		return "<redacted:$bytes bytes>";
	};
	return $sized->($results) if $scalar && ($just//'') eq 'contents';
	if (ref($results) eq 'ARRAY') {
		my @copy = @$results;
		$copy[0] = $sized->($copy[0]) if ($just//'') eq 'contents';
		return \@copy;
	}
	return $results unless ref($results) eq 'HASH';
	my %copy = %$results;
	for my $key (keys %copy) {
		next unless ref($copy{$key}) eq 'HASH' && exists($copy{$key}{data});
		$copy{$key} = {%{$copy{$key}}, data => $sized->($copy{$key}{data})};
	}
	return \%copy;
}

# }}}

# }}}
# vars_file - create yml file and return path for bosh variables {{{
sub vars_file {
	my ($self,$redact,$file) = @_;
	my $manifest = $self->manifest_provider->deployment(subset=>'bosh_vars');
	$manifest = $manifest->redacted if $redact;
	$manifest->notify(sprintf(
		"generating %sBOSH variables file #i{(if applicable)}...",
		$redact ? "redacted " : ""
	));

	return unless scalar(keys %{$manifest->data});
	# The variables are the director's credentials, so only their names go
	# to the trace.
	dump_var "BOSH Variables File" => $manifest->file, "Variables" => [sort keys %{$manifest->data}];
	if ($file) {
		save_to_yaml_file($manifest->data, $file);
	} else {
		$file = $manifest->file;
	}

	# BOSH variables won't interpolate more than once, so if a bosh variable
	# contains a reference to another bosh variable, it won't be resolved.
	# So, we'll have to resolve it for them.
	my $tries = 0;
	while (1) {
		my $int_vars = $self->bosh->interpolate_vars($file);
		last if digest_file_hex($file, 'SHA-1') eq sha1_hex($int_vars);
		mkfile_or_fail($file, $int_vars);
		last if ++$tries >= 10;
	}
	return $file;
}

# }}}

# Deployment
# check - check the environment {{{
sub check {
	# TODO: should be moved to Genesis::Commands::Env::check
	my ($self,%opts) = @_;

	# FIXME: Check CPI exists if custom cpi is in use (not create-env)

	# FIXME: Check if cloud config exists if cloud-config hook exists (not create-env)

	my $ok = 1;
	my $env_check = $self->_check_environment_viability();
	bail("%s", $env_check->{msg}) if $env_check->{fatal};
	$ok = 0 unless $env_check->{state} eq 'ok';
	my $kit_files = $env_check->{kit_files};

	# TODO: Detect 'fix-secrets' option and run it against invalid or missing secrets, then run the check
	if (!exists($opts{check_secrets}) || $opts{check_secrets}) {
		my $secrets_check = $self->_check_secrets();
		my $msg_type = $secrets_check->{state};
		$msg_type = '%s' if $msg_type eq 'ok';

		$self->notify($msg_type => $secrets_check->{msg});
		$ok = 0 unless $secrets_check->{state} =~ /^(ok|warning)$/;
	}

	if ($opts{check_yamls}) {
		# Gated on blueprint because listing the files runs that hook.  Most
		# kits declare nothing for it, so this passes without a director.
		if (my @missing = $self->missing_required_configs('blueprint')) {
			$self->notify("#Y{Required BOSH configs not provided - can't list manifest YAML files: %s}", join(', ', @missing));
		} else {
			$self->notify("inspecting YAML files used to build manifest...");
			my @yaml_files = $self->format_yaml_files('include-kit' => 1, padding => '  ', kit_files => $kit_files);
			info join("\n",@yaml_files)."\n";
		}
	}

	if ($ok) {
		if (my @missing = $self->missing_required_configs('manifest')) {
			$self->notify("#Y{Required BOSH configs not provided - can't check manifest viability: %s}", join(', ', @missing));
		} elsif (!exists($opts{check_manifest}) || $opts{check_manifest}) {
			$self->notify("running manifest viability checks...");
			$self->manifest_provider->unredacted->validate or $ok = 0;
		}
	}

	# Check for release overrides in the environment file.
	if (!exists($opts{check_releases}) || $opts{check_releases}) {
		my $release_override_check = $self->_check_release_overrides();
		# Really nothing to do here, just check the status
	}

	# Check that HTTP/HTTPS release URLs have SHA1 checksums
	if (!exists($opts{check_release_sha1}) || $opts{check_release_sha1}) {
		my $release_sha1_check = $self->_check_release_url_sha1();
		if ($release_sha1_check->{state} eq 'error') {
			$ok = 0;
		}
	}

	# CPI availability check: verifies the env's needed_cpis (from
	# instance_groups + cloud-config azs) are all registered on the
	# env's parent director.  Skipped for create-env (no parent).
	if ((!exists($opts{check_cpis}) || $opts{check_cpis}) && !$self->use_create_env) {
		my $cpis_check = $self->_check_cpis();
		# msg => undef signals "_check_cpis already printed its own
		# summary inline"; only notify when the helper deferred output
		# (skip cases like create-env / no instance_groups).
		if (defined $cpis_check->{msg} && length $cpis_check->{msg}) {
			my $msg_type = $cpis_check->{state};
			$msg_type = '%s' if $msg_type eq 'ok';
			$self->notify($msg_type => $cpis_check->{msg});
		}
		$ok = 0 unless $cpis_check->{state} =~ /^(ok|warning)$/;
	}

	# TODO: secrets check for Credhub (post manifest generation)
	if ((!exists($opts{check_stemcells}) || $opts{check_stemcells}) && !$self->use_create_env) {
		my $stemcells_check = $self->_check_stemcells();
		my $msg_type = $stemcells_check->{state};
		$msg_type = '%s' if $msg_type eq 'ok';

		$self->notify($msg_type => $stemcells_check->{msg});
		$self->_advise_stemcell_updates($stemcells_check->{fix_data}) unless $stemcells_check->{state} eq 'ok';
		$ok = 0 unless $stemcells_check->{state} =~ /^(ok|warning)$/;
	}
	return $ok;
}

# }}}
# deployment_cache_setup - create the deployment cache directory {{{
sub deployment_cache_setup {
	my ($self) = @_;
	my $deploy_cache = $self->top->path('.genesis/deploy-cache/'.$self->name);
	mkdir_or_fail($deploy_cache) unless -d $deploy_cache;

	$self->{__deployment_cache_path} = $deploy_cache;
	$self->{__deployment_cache_files} = {
		manifest => $deploy_cache."/".$self->name.".yml",
		unpruned_manifest => $deploy_cache."/".$self->name."-unpruned.yml",
		redacted_manifest => $deploy_cache."/".$self->name."-redacted.yml",
		vars => $deploy_cache."/".$self->name.".vars",
		redacted_vars => $deploy_cache."/".$self->name."-redacted.vars",
		state => $deploy_cache."/".$self->name."-state.json",
		store => $deploy_cache."/".$self->name."-store.yml",
		deploy_log => $deploy_cache."/".$self->name."-output.log",
	};
}

# }}}
# deployment_cache_cleanup - remove the deployment cache {{{
sub deployment_cache_cleanup {
	my ($self) = @_;
	my $deploy_cache = $self->{__deployment_cache_path};
	if ($deploy_cache && -d $deploy_cache) {
		debug("cleaning up deployment cache...");
		rmtree($deploy_cache);
	}
}

# }}}
# _copy_cached_files_to_repository - copy cached deploy artifacts into .genesis/manifests {{{
#
# Best effort: a file that will not copy is worth a warning, never the
# deployment.
sub _copy_cached_files_to_repository {
	my ($self, @descriptors) = @_;
	for my $descriptor (@descriptors) {
		my $cached_file = $self->deployment_cache_path_lookup($descriptor);
		next unless $cached_file && -f $cached_file;
		my $file = basename($cached_file);
		eval {
			copy_or_fail("$cached_file", $self->path(".genesis/manifests/$file"));
		};
		warning("Failed to copy $file to repository: $@") if ($@);
	}
	return 1;
}

# }}}
# deployment_cache_path_lookup - return the path to a file in the deployment cache {{{
sub deployment_cache_path_lookup {
	my ($self, $descriptor) = @_;
	return {} unless defined $self->{__deployment_cache_path};

	my $deploy_cache = $self->{__deployment_cache_path};
	return $deploy_cache unless $descriptor;

	my $files = $self->{__deployment_cache_files};
	return $files if $descriptor eq 'all';
	return {
		map {($_,$files->{$_})}
		grep {-f $files->{$_}}  # Only return existing files
		keys %$files
	} if $descriptor eq 'existing';
	bug("Invalid deployment cache path: %s", $descriptor) unless exists($files->{$descriptor});
	return $files->{$descriptor};
}

# }}}
# deploy - deploy the environment {{{
sub deploy {
	my ($self, %opts) = @_;
	my $noprompt = delete($opts{yes});

	if (my $min_reason_length = $self->deployment_change_reason_required_size_policy()) {
		bail(
			"Deployment without reason is not allowed - minimum length is %d characters",
			$min_reason_length
		) unless length($opts{reason}//'') > $min_reason_length;
	}
	$opts{reason} //= 'unknown';

	# TODO: Support the --resume option to resume a deployment
	$self->deployment_cache_setup;

	# Initialize deployment state
	$self->{deployment_state} = {
		opts => \%opts,
		noprompt => $noprompt,
		deploy_started => undef,
		results => [],
		ok => undef,
	};

	# Run pre-deployment phase
	my $predeploy_ok = $self->_pre_deploy(%opts, noprompt => $noprompt);
	return unless $predeploy_ok;

	# Run the actual deployment
	$self->use_create_env
		? $self->_deploy_create_env(%opts, noprompt => $noprompt)
		: $self->_deploy_to_bosh(%opts, noprompt => $noprompt);

	if (defined $self->{deployment_state}{deploy_started}) {
		my $deploy_completed = gettimeofday;
		$self->notify(
			"BOSH deployment completed in %s",
			pretty_duration($deploy_completed - $self->{deployment_state}{deploy_started}, undef,undef, '','','-',1)
		);
	}

	# Run post-deployment phase
	return $self->_post_deploy(%opts, noprompt => $noprompt);
}

# }}}
# _stop_renewer_for_self_deploy - pause renewer when redeploying our vault {{{
#
# Avoids renew calls racing a half-deployed vault.  Next authenticate()
# re-arms via _on_auth_success.  No-op on vaults without the method.
sub _stop_renewer_for_self_deploy {
	my ($self) = @_;
	return 0 unless $self->_deployment_may_affect_secrets_vault();
	my $vault = $self->vault;
	return 0 unless $vault && $vault->can('stop_token_renewer');
	$vault->stop_token_renewer;
	return 1;
}

# }}}
# _deployment_may_affect_secrets_vault - determine if deployment could seal secrets vault {{{
sub _deployment_may_affect_secrets_vault {
	my $self = shift;

	# Check for explicit configuration override
	my $explicit_config = $self->lookup('genesis.unseal_vault_after_deploy', undef);
	return $explicit_config if defined($explicit_config);

	return 0 unless $self->vault->initialized;

	# Check if deploying a vault kit
	if ($self->provides_service('vault')) {
		debug("Vault service kit detected - deployment may affect secrets vault");

		# Check for static IPs in the vault kit.  Addresses are compared in
		# canonical form, ranges are expanded, and a hostname or IPv6 target
		# is matched as readily as an IPv4 one.
		my @kit_ips =
			map {$self->_static_ips_of($_)}
			grep {CORE::ref($_) eq 'HASH'} map {@{$_->{networks} // []}}
			grep {CORE::ref($_) eq 'HASH'} @{scalar($self->manifest_lookup('instance_groups', [])) // []};
		debug("Vault kit has static IPs: ".join(", ", @kit_ips)) if (@kit_ips);

		my %vault_port = $self->_secrets_vault_addresses;
		debug("Active vault using IPs: ".join(", ", sort CORE::keys(%vault_port))) if (%vault_port);

		return (grep {exists($vault_port{$_})} @kit_ips) ? 1 : 0;
	}

	# Check if vault domain matches any external domain in the deployment
	my $vault_url = $self->vault->url;
	my ($vault_domain) = $vault_url =~ m{^https?://([^:/]+)};
	return 0 unless $vault_domain;

	# Look for external domain parameters that might match
	my @domain_params = qw(
		external_domain
		external_url
		domain
		vault_external_domain
		vault_domain
	);

	for my $param (@domain_params) {
		my $deploy_domain = $self->lookup($param, undef);
		next unless $deploy_domain;

		# Remove protocol if present
		$deploy_domain =~ s{^https?://}{};
		# Remove port if present
		$deploy_domain =~ s{:[0-9]+$}{};

		if ($vault_domain eq $deploy_domain) {
			debug("Vault domain '$vault_domain' matches deployment domain '$deploy_domain' (from $param)");
			return 1;
		}
	}

	debug("No indication that deployment will affect secrets vault");
	return 0;
}

# }}}
# _deploy_options_json - a deploy's options, as a reaction is given them {{{
#
# What the deploy was handed to work with, its git session for one, is an
# object and no option, and JSON holds no object.
sub _deploy_options_json {
	my (%opts) = @_;
	require Scalar::Util;
	return JSON::PP->new->utf8->allow_blessed->encode(
		{map {($_ => $opts{$_})} grep {!Scalar::Util::blessed($opts{$_})} keys %opts}
	);
}

# }}}
# _pre_deploy - handle pre-deployment setup and validation {{{
sub _pre_deploy {
	my ($self, %opts) = @_;
	my $noprompt = delete($opts{noprompt});

	# A pipeline deploy does nothing of its own here any more.  This method
	# used to snapshot the working tree so that _post_deploy could diff
	# against it and name what the deploy had written, and _post_deploy now
	# asks the session whether the tree is clean instead, which needs no
	# snapshot.  The switch onto the deployment branch happens earlier
	# still, in the session the gate opens for a command that declares a
	# branch class, which is _gate_deployed_state in Genesis::Commands, and
	# the deploy's pre-flight reaches that session through
	# Genesis::Commands::branch_session rather than opening one of its own.
	# Where the repository has a pipeline, everything below therefore runs
	# on the env-branch view.  Where it has none there is no deployment
	# branch to switch to and nothing switches, and everything below runs
	# on the branch the operator was already standing on.

	# Generate and store the deployment manifest (pruned and unpruned versions)
	my $pruned_deploy_manifest = $self->manifest_provider->deployment(subset=>'pruned',notify=>1);
	my $unpruned_deploy_manifest = $self->manifest_provider->deployment(notify=>0);
	my $manifest_path = $self->deployment_cache_path_lookup('manifest');
	$pruned_deploy_manifest->write_to($manifest_path);
	my $unpruned_manifest_path = $self->deployment_cache_path_lookup('unpruned_manifest');
	$unpruned_deploy_manifest->write_to($unpruned_manifest_path);

	# Store paths in deployment state
	$self->{deployment_state}{manifest_path} = $manifest_path;
	$self->{deployment_state}{unpruned_manifest_path} = $unpruned_manifest_path;

	my ($ok, $predeploy_data, $data_fn) = ();
	my $vars_path = $self->vars_file(0, $self->deployment_cache_path_lookup('vars'));
	$self->{deployment_state}{vars_path} = $vars_path;

	if ($self->has_hook('pre-deploy')) {
		($ok, $predeploy_data) = $self->run_hook(
			'pre-deploy',
			manifest  => $manifest_path,
			vars_file => $vars_path
		);
		bail "Cannot continue with deployment!\n" unless $ok;
		$data_fn = $self->workpath("predeploy-data");
		mkfile_or_fail($data_fn, $predeploy_data) if ($predeploy_data);
		$self->{deployment_state}{predeploy_data} = $predeploy_data;
		$self->{deployment_state}{data_fn} = $data_fn;
	}

	my $disable_reactions = delete($opts{'disable-reactions'});
	$self->{deployment_state}{disable_reactions} = $disable_reactions;

	if ($self->_reactions) {
		if ($disable_reactions) {
			warning("\nReactions are disabled for this deploy");
		} else {
			$self->_validate_reactions;
			my $reaction_vars = {
				GENESIS_PREDEPLOY_DATAFILE => $data_fn,
				GENESIS_MANIFEST_FILE => $unpruned_manifest_path,
				GENESIS_BOSHVARS_FILE => $vars_path,
				GENESIS_DEPLOY_OPTIONS => _deploy_options_json(%opts),
				GENESIS_DEPLOY_DRYRUN => $opts{"dry-run"} ? "true" : "false"
			};
			$self->{deployment_state}{reaction_vars} = $reaction_vars;
			$ok = $self->_process_reactions('pre-deploy', $reaction_vars);
			bail(
				"Cannot deploy: environment pre-deploy reaction failed!"
			) unless $ok;
		}
	}

	# Generate redacted versions for caching
	my $cached_redacted_manifest_path = $self->deployment_cache_path_lookup('redacted_manifest');
	my $cached_redacted_vars_path = $self->deployment_cache_path_lookup('redacted_vars');
	$self->manifest_provider->deployment->redacted->write_to($cached_redacted_manifest_path);
	$self->vars_file('redacted', $cached_redacted_vars_path);

	$self->{deployment_state}{cached_redacted_manifest_path} = $cached_redacted_manifest_path;
	$self->{deployment_state}{cached_redacted_vars_path} = $cached_redacted_vars_path;

	# Check if this deployment might affect the vault being used for secrets
	if ($self->_deployment_may_affect_secrets_vault()) {
		# Fetch vault unseal keys if available (for post-deploy unsealing)
		my ($success, $message) = $self->vault->fetch_unseal_keys($self);
		if (!$success) {
			debug("[[ERROR: >>%s", $message);
			bail(
				"Cannot proceed with deployment - vault unsealing will be required after deployment ".
				"but no unseal keys are available. Please ensure unseal keys are stored at:\n".
				"[[  >>#C{%s}vault/seal/keys:key[1-N]\n".
				"#Ki(where N is 3 or greater, normally 5)",
				$self->secrets_mount
			);
		} else {
			info('[[  #g@{+}>>%s', $message);
		}

		# Find the vault's nodes now, while it still answers.  After the deploy
		# they may all be sealed, and _ensure_vault_ready_for_exodus needs every
		# one of them to bring a Raft cluster back.
		$self->{deployment_state}{secrets_vault_nodes} = [$self->_secrets_vault_cluster_nodes];
	} else {
		debug("Skipping unseal key check - deployment does not appear to affect secrets vault");
	}

	$self->_stop_renewer_for_self_deploy;

	$self->notify("all systems #G{ok}, initiating BOSH deploy...");
	return 1;
}

# }}}
# _last_manifest_integrity_issue - report a stale locally-stored manifest {{{
sub _last_manifest_integrity_issue {
	my ($self, $last_manifest) = @_;

	# Deployment archives carry their own manifest, so there is no local copy
	# that could have drifted from what was deployed.
	return undef unless ref($last_manifest) eq 'HASH'
		&& ($last_manifest->{source}||'') ne 'exodus-deployments'
		&& ref($last_manifest->{manifest}) eq 'HASH'
		&& $last_manifest->{manifest}{path};

	my $expected_sha1 = $last_manifest->{manifest_sha1};
	return
		"Cannot confirm local cached deployment manifest pertains to ".
		"the current deployment (sha1 sum missing from exodus data)."
		unless defined($expected_sha1) && $expected_sha1 ne '';

	# The state file is committed beside the manifest it was made with, so it is
	# the repository copy that has to match what exodus says was deployed.  A
	# manifest downloaded from exodus matches its own sha1 by construction, and
	# says nothing about the state file.
	my $repo_sha1 = $last_manifest->{manifest}{sha1};
	if (($last_manifest->{source}||'') ne 'repository') {
		my $repo_manifest = $self->path(".genesis/manifests/".$self->name.".yml");
		if (-f $repo_manifest) {
			$repo_sha1 = digest_file_hex($repo_manifest, 'SHA-1');
		} else {
			return undef unless ($last_manifest->{state}{source}||'') eq 'repository';
			return
				"Cannot confirm the state file in the local repository pertains to the ".
				"current deployment (no deployed manifest beside it to check against exodus).";
		}
	}

	return
		"Manifest in the deployment archive does not match the manifest in the ".
		"local repository; perhaps you need to perform a #C{git pull}.  #y{Differences ".
		"will not be accurate for this deployment compared to what was last deployed.}"
		unless ($repo_sha1||'') eq $expected_sha1;

	return undef;
}

# }}}
# _deploy_create_env - handle create-env deployment {{{
sub _deploy_create_env {
	my ($self, %opts) = @_;
	my $noprompt = delete($opts{noprompt});
	my $state = $self->{deployment_state};

	debug("deploying this environment via `bosh create-env`, locally");
	my $last_manifest = $self->last_deployed_manifest(files => 1, contents => 0);

	my $last_manifest_path;
	unless ($last_manifest->{not_found}) {
		if ($last_manifest->{errors}) {
			$self->_cleanup_and_bail("Errors encountered while retrieving last deployed manifest: %s",
				join("\n", @{$last_manifest->{errors}})
			);
		}
		$last_manifest_path = ($last_manifest->{manifest}{path});
	}

	my $alternative_state_file = $opts{'STATE-FILE-PATH'};
	if ($alternative_state_file) {
		$alternative_state_file = absolute_path($alternative_state_file,$ENV{GENESIS_CALLER_DIR});
		$self->_cleanup_and_bail(
			"Alternative state file option specified, but does not appear to be valid file: %s",
			humanize_path($alternative_state_file)
		) if $alternative_state_file && !-f $alternative_state_file;
	}

	my $recovered = $self->_recovered_create_env_state();

	# Exodus names a deploy whose files are nowhere to be found (D231).  With
	# no state, `bosh create-env` would build a second director.
	$self->_cleanup_and_bail(
		"Cannot find the last deploy's state, so cannot proceed with create-env: ".
		"deploying without it would create a second director.\n\n%s\n\n".
		"Commit that deploy's .genesis/manifests copies to control, or give its ".
		"state file with #C{--STATE-FILE-PATH}.",
		join("\n", map {"  - $_"} @{$last_manifest->{unmatched}})
	) if $last_manifest->{unmatched} && !$alternative_state_file && !$recovered->{state};

	# Validate manifest consistency
	if (my $issue = $self->_last_manifest_integrity_issue($last_manifest)) {
		$issue .= "  #R{This may mean your state file is also out of date!}";
		if (in_controlling_terminal) {
			warning("\n".$issue);
			prompt_for_boolean(
				"Proceed with BOSH create-env for the #C{${\($self->name)}} anyways? [y|n] ",
				0
			) or $self->_cleanup_and_bail("Aborted!\n");
			$self->notify("\nchecking for the currently deployed manifest...");
		} else {
			bail(
				"$issue\n\nRefusing to deploy to protect integrity of the environment.  ".
				"Run this command in a terminal to be asked whether to proceed anyway."
			);
		}
	}

	# Show diff if previous manifest exists
	if ($last_manifest_path) {
		bail(
			"Cannot find state file for previous deployment; cannot proceed with create-env."
		) unless $last_manifest->{state}{path}
		      || $recovered->{state}
		      || $alternative_state_file;

		$self->_show_create_env_differences(
			$last_manifest_path, $state->{manifest_path},
			$last_manifest->{vars}{path}, $state->{vars_path},
			$last_manifest->{manifest}{source}
		);
	} else {
		info "[[  - >>no previous deployment of this environment found in the deployment archive.";
	}

	# Confirm deployment (skip on dry-run, nothing destructive to confirm)
	if ($opts{'dry-run'}) {
		# no confirmation needed
	} elsif (in_controlling_terminal && !$noprompt) {
		prompt_for_boolean(
			"Proceed with BOSH create-env for the #C{${\($self->name)}}? [y|n] ",1
		) or $self->_cleanup_and_bail("Aborted!\n");
		print "\n";
	} elsif (!$noprompt) {
		$self->_cleanup_and_bail(
			"Cannot proceed with BOSH create-env for the #C{${\($self->name)}} without user confirmation. ".
			"Please run this command in a terminal, or use the --yes option to skip confirmation."
		);
	} else {
		print "\n";
	}

	# Setup state and store files
	my $state_path = $self->deployment_cache_path_lookup('state');
	my $store_path = $self->deployment_cache_path_lookup('store');

	# An explicitly supplied state file wins, then the state recovered from a
	# failed attempt, then the state of the last successful deployment.  The
	# store travels with whichever state we settled on, because the two
	# describe the same deployment.
	my ($state_source, $store_source) = ($alternative_state_file, undef);
	if (!$state_source && $recovered->{state}) {
		$state_source = $recovered->{state};
		$store_source = $recovered->{store};
	}
	$state_source //= $last_manifest->{state}{path};
	$store_source //= $last_manifest->{store}{path};

	notice("Using Custom state file: %s", humanize_path($alternative_state_file))
		if $alternative_state_file;
	copy_or_fail($state_source, $state_path) if $state_source;
	copy_or_fail($store_source, $store_path) if $store_source;

	my @bosh_opts;
	push @bosh_opts, "--$_" for grep { $opts{$_} } qw/recreate recreate-persistent-disks skip-drain/;

	# Dry-run: skip the bosh create-env call but report what would deploy.
	# bosh create-env doesn't support --dry-run natively, but we've already
	# merged the manifest, checked secrets, and validated configs by this point.
	if ($opts{'dry-run'}) {
		$self->notify("dry-run: skipping #C{bosh create-env} (not supported by BOSH CLI)");
		$self->notify("manifest: #C{%s}", humanize_path($state->{manifest_path}));
		$state->{results} = ['(dry-run)', 0];
		return $state->{ok} = 1;
	}

	# Execute deployment
	$state->{deploy_started} = gettimeofday;
	my @results = $self->bosh->create_env(
		$state->{manifest_path},
		flags => \@bosh_opts,
		vars_file => $state->{vars_path},
		state => $state_path,
		store => $self->kit->secrets_store eq 'credhub' ? $store_path : undef,
	);

	return $self->_record_deploy_result(@results);
}

# }}}
# _recovered_create_env_state - state left behind by a failed create-env attempt {{{
#
# `bosh create-env` rewrites the state file as it works, so an attempt that died
# partway still recorded what it had already changed on the IaaS: the VM it
# deleted, the stemcell it uploaded, the persistent disk it created.  Genesis
# archives that state with the failed deployment record, and it is newer than
# anything the last successful deploy left behind, so it is what the next
# attempt has to build on.  Starting again from the older state would have bosh
# delete a VM that is already gone and upload a stemcell that is already there,
# orphaning one stemcell template on the IaaS for every retry.
#
# Returns a hashref of local paths, empty when there is nothing to recover.
sub _recovered_create_env_state {
	my ($self) = @_;

	# Repository-mode environments keep their state in .genesis/manifests, and
	# a failed deploy refreshes it there, so the file on disk is already the
	# newest one.
	return {} if $self->manifest_store eq 'repository';

	my $deployment = $self->deployments->latest(
		action => 'deploy', artifacts => ['state']
	);
	return {} unless $deployment && !$deployment->succeeded;

	# An attempt before the deploy exodus names is older than that deploy's
	# state, wherever that state is kept (D231).
	if (my $dated = $self->exodus_lookup('dated')) {
		my $when = eval {Time::Piece->strptime($dated, EXODUS_TIME_FORMAT)->epoch};
		my $started = $deployment->started;
		return {} if defined $when && ref($started) eq 'Time::Piece' && $started->epoch < $when;
	}

	my $recovery_path = $self->workpath('recovered-state');
	mkdir_or_fail($recovery_path) unless -d $recovery_path;

	my @wanted = ('state');
	push @wanted, 'store' if $deployment->has_artifact('store');
	my $extracted = $deployment->extract_artifacts_to($recovery_path, @wanted);

	notice(
		"Recovering the state file from the failed deployment of %s.\n\n".
		"#C{bosh create-env} updates the state file as it goes, so that file, ".
		"and not the one from the last successful deployment, is the accurate ".
		"record of what is currently deployed.",
		$deployment->timestamp
	);

	return {
		state     => $extracted->{state},
		store     => $extracted->{store},
		timestamp => $deployment->timestamp,
	};
}

# }}}
# _deploy_to_bosh - handle regular BOSH deployment {{{
sub _deploy_to_bosh {
	my ($self, %opts) = @_;
	my $state = $self->{deployment_state};

	my @bosh_opts = ('--tty');
	push @bosh_opts, "--$_"             for grep { $opts{$_} } qw/fix fix-releases recreate recreate-persistent-disks dry-run/;
	# A dry run changes nothing, so there is nothing for bosh to confirm.
	# Without -n, bosh waits on its "Continue?" question, which never shows
	# when stdout is a pipe.
	push @bosh_opts, '-n'               if  $opts{'dry-run'};
	push @bosh_opts, "--no-redact"      if  !$opts{redact};
	$state->{unredacted_output} = $opts{redact} ? 0 : 1;
	push @bosh_opts, '--skip-drain'     if grep {$_ eq ''} @{$opts{'skip-drain'}};
	push @bosh_opts, "--skip-drain=$_"  for grep {$_} @{$opts{'skip-drain'} || []};
	push @bosh_opts, "--$_=$opts{$_}"   for grep { defined $opts{$_} } qw/canaries max-in-flight/;

	debug("deploying this environment to our BOSH director");
	$state->{deploy_started} = gettimeofday;
	my @results = $self->bosh->deploy(
		$state->{manifest_path},
		vars_file => $state->{vars_path},
		flags     => \@bosh_opts
	);

	return $self->_record_deploy_result(@results);
}

# }}}
# _record_deploy_result - how the deploy bosh just ran ended {{{
#
# The exit code alone does not decide it.  How bosh ended as it happened,
# meaning the tasks it named and whether Genesis caught a signal, comes
# from the status execute() recorded, which the transcript cannot always
# show, and a deploy that was interrupted or left a task open has not
# succeeded, whatever bosh exited with.  The one outcome drives everything
# after the deploy.
sub _record_deploy_result {
	my ($self, @results) = @_;
	my $state = $self->{deployment_state};
	$state->{results} = \@results;
	$state->{bosh_status} = eval {$self->bosh->last_interactive_status};
	$state->{outcome} = {$self->_deploy_outcome($results[0], $results[1], $state->{bosh_status})};
	return $state->{ok} = ($state->{outcome}{kind} eq 'succeeded') ? 1 : 0;
}

# }}}
# _deploy_option_flags - this run's options, as a command line {{{
#
# The options the deploy acted on rather than the ones the operator typed,
# because --recreate reaches the run from pipeline.recreate_on_deploy as well
# as from the operator, and the record is about what BOSH was given.
#
# Both audit records read it, the one a success writes and the one a failure
# writes, so the string is composed in one place and the two cannot come to
# say different things about the same run.
sub _deploy_option_flags {
	my ($self, $noprompt, $state, $opts) = @_;

	my @skip_drains = @{$opts->{'skip-drain'} // []};
	return join(' ', map {'--'.$_} sort grep {$_} (
		$noprompt ? 'yes' : undef,
		$state->{disable_reactions} ? 'no-reactions' : undef,
		$opts->{recreate} ? 'recreate' : undef,
		$opts->{'recreate-persistent-disks'} ? 'recreate-persistent-disks' : undef,
		scalar(@skip_drains) ?
			scalar(grep {$_ eq ''} @skip_drains)
			? 'skip-drain'
			: 'skip-drain['.join(',',@skip_drains).']' : undef,
		$opts->{'fix'} ? 'fix' : undef,
		$opts->{'fix-releases'} ? 'fix-releases' : undef,
		$opts->{'canaries'} ? "canaries=$opts->{'canaries'}" : undef,
		$opts->{'max-in-flight'} ? "max-in-flight=$opts->{'max-in-flight'}" : undef,
	));
}

# }}}
# _post_deploy - handle post-deployment activities {{{
sub _post_deploy {
	my ($self, %opts) = @_;
	my $noprompt = delete($opts{noprompt});
	my $state = $self->{deployment_state};
	my %outcome = %{$state->{outcome} || {$self->_deploy_outcome($state->{results}[0], $state->{results}[1], $state->{bosh_status})}};
	my $deployment_ok = $state->{ok} = ($outcome{kind} eq 'succeeded') ? 1 : 0;
	# Hooks and reactions are told a deploy that did not succeed failed,
	# even when bosh itself exited zero.
	my $deploy_rc = $deployment_ok ? 0 : ($state->{results}[1] || 1);

	# Composed above both arms, because the record a failed deploy writes
	# wants the same string the record a successful one writes wants.  It
	# used to read a flags key off the options, which no caller passes, so
	# an operator auditing a failure was shown nothing at all where the run
	# that failed is the one they came to read about.
	my $deploy_flags = $self->_deploy_option_flags($noprompt, $state, \%opts);

	$self->notify("#G{Deployment successful.}") if $deployment_ok;

	# Save deployment log.  The accessor, not the raw key, because an
	# environment below the 3.1.0 floor is served out of the repository
	# however the key is written.
	my $manifest_store = $self->manifest_store;
	$self->_save_deploy_log(
		$self->deployment_cache_path_lookup('deploy_log'),
		$state->{results}[0], $state->{results}[1], $outcome{message}, $state->{unredacted_output}
	) unless $manifest_store eq 'repository';

	# Update legacy manifest store
	if ($deployment_ok && $manifest_store ne 'exodus' && !$opts{"dry-run"}) {
		# deployment succeeded; update the cache (Legacy manifest store)
		mkdir_or_fail($self->path(".genesis/manifests")) unless -d $self->path(".genesis/manifests");
		eval {
			copy_or_fail($state->{cached_redacted_manifest_path}, $self->path(".genesis/manifests/$self->{name}.yml"));
			copy_or_fail($state->{cached_redacted_vars_path}, $self->path(".genesis/manifests/$self->{name}.vars"))
				if -e $state->{cached_redacted_vars_path};
		};
		warning("Failed to copy manifest to repository: $@") if ($@);
		$self->_copy_cached_files_to_repository('state', 'store');

	} elsif (!$deployment_ok && $self->use_create_env && $manifest_store ne 'exodus' && !$opts{"dry-run"}) {
		# The deploy failed, but `bosh create-env` rewrites the state file as it
		# works, so the cached copy is a truer account of what is deployed than
		# the state the last successful deploy left behind.  Keep it, and the
		# credentials store beside it, so that the next deploy and the next
		# terminate both work from it.  The manifest and the vars file stay as
		# they are, because they still describe the deployment that succeeded.
		mkdir_or_fail($self->path(".genesis/manifests")) unless -d $self->path(".genesis/manifests");
		$self->_copy_cached_files_to_repository('state', 'store');
	}

	# bail out early if the deployment failed;
	if (!$deployment_ok) {
		# Reactions on failure: GENESIS_DEPLOY_RC != 0 lets scripts skip.
		if ($self->_reactions && !$state->{disable_reactions}) {
			$state->{reaction_vars}{GENESIS_DEPLOY_RC} = $deploy_rc;
			$self->_process_reactions('post-deploy', $state->{reaction_vars}) or warning(
				"Environment post-deploy reaction failed!  Manual intervention may be needed."
			);
		}

		if (!$opts{"dry-run"} && $self->has_hook('post-deploy')) {
			# Call post-deploy hook with the pre-deploy data in case of cleanup on failure
			$self->run_hook('post-deploy', rc => $deploy_rc, interactive => !$noprompt, data => $state->{predeploy_data});
		}
		my $msg = $outcome{message};
		my $cleanup_cache = $outcome{cleanup_cache};
		$self->_create_deployment_audit_log(
			'deploy'      => Genesis::Env::Deployment::action_failed,
			reason        => $opts{reason},
			error         => $msg,
			flags         => $deploy_flags,
			bails_with    => $msg,
			cleanup_cache => $cleanup_cache,
		);
	}

	# The exit stays, because it is the only thing withholding the propagate
	# child from a dry run.  _propagate_after_deploy asks nothing about a dry
	# run, so a return here would hand one a child that carried a downstream
	# branch forward on the strength of a deployment nobody made.
	#
	# The session is finished first, though, because this exit never reaches
	# the finish the tail of this method makes and never returns to the
	# branch class either.  Left open, the session's last-resort net aborts
	# it on the way out and says so on stderr, since the status a dry run
	# leaves behind is zero and on a zero status nothing else has explained
	# why the branch moved.  An operator who asked what a deploy would do was
	# then told about a session they never opened.  A dry run writes nothing,
	# so the tree is clean and the finish is the whole of what is owed; a
	# deploy that was given no session asserts nothing here, as everywhere
	# else on this path.
	if ($opts{"dry-run"}) {
		$self->notify("dry-run deployment complete; post-deployment activities will be skipped.");
		# The cache goes before the exit, because a run that wrote nothing
		# should leave nothing, and an operator who asked what a deploy would
		# do met .genesis/deploy-cache standing untracked at their next git
		# status.
		$self->deployment_cache_cleanup;
		$opts{session}->finish_if_clean if $opts{session};
		exit 0;
	}

	# If vault is sealed after deployment, unseal it before updating exodus
	# data; fail fast when the vault stays unusable and nobody can answer an
	# auth prompt.
	$self->_ensure_vault_ready_for_exodus($noprompt);

	# Update exodus data
	$self->notify("preparing metadata for export...");

	my $exodus_overrides = $self->_cpi_exodus_overrides;
	$self->update_deployment_exodus(
		'deploy' => Genesis::Env::Deployment::action_succeeded,
		reason => $opts{reason},
		flags => $deploy_flags,
		exodus_overrides => $exodus_overrides
	);

	# Reactions on success: run AFTER exodus so `genesis bosh --self` works.
	if ($self->_reactions && !$state->{disable_reactions}) {
		$state->{reaction_vars}{GENESIS_DEPLOY_RC} = $deploy_rc;
		$self->_process_reactions('post-deploy', $state->{reaction_vars}) or warning(
			"Environment post-deploy reaction failed!  Manual intervention may be needed."
		);
	}

	# Clean up deployment cache
	$self->deployment_cache_cleanup;

	# Remove exodus-only manifest files
	$self->_remove_repository_manifest_copies;

	# Genesis-driven fallback for older bosh kits whose post-deploy hook
	# doesn't know how to consume inline director-cpi declarations.
	$self->_upload_director_cpi_if_necessary;

	# Run post-deploy hook
	$self->run_hook(
		'post-deploy',
		rc => $deploy_rc,
		data => $state->{predeploy_data},
		interactive => !$noprompt,
		flags => $deploy_flags,
	) if $self->has_hook('post-deploy');

	# CI-configured branch finalization: assert the working tree the deploy
	# leaves behind on the env branch, and put the operator back where they
	# started.
	#
	# It sits after the kit's post-deploy hook rather than before it, because
	# the assertion is about what the whole deploy left behind and that hook
	# is the last thing the deploy runs.  The hook runs on the environment's
	# branch rather than on control.
	#
	# The hand-off to the propagate child is not here.  It waits on this
	# finish, and a child spawned from inside this method would run while the
	# session still held the switch lock and the working tree, so it belongs
	# to the command that called us, where the session is already closed, the
	# operator is back on their own branch, and the lock is free for the
	# child to take for itself.
	#
	# The session is the only guard over this block now.  The
	# pipeline_enabled test that used to wrap it asked the same question one
	# step further away, since a session reaches us from a pre-flight that
	# runs on an enabled pipeline and from nowhere else.
	#
	# Clean means no tracked modification and nothing staged; untracked
	# files are ignored, so an operator's scratch file blocks nothing
	# and no session deletes it.  A tracked modification here is a
	# defect, a kit hook that wrote into the repository or a deploy that
	# died before its cleanup, so abort names the files before it
	# discards them and restores the branch.  The deploy itself
	# succeeded, BOSH deployed and the record is written, and the
	# command still exits non-zero, because a kit that writes into the
	# repository should be loud and nobody should redeploy believing
	# this failed.
	if (my $session = $opts{session}) {
		unless ($session->finish_if_clean) {
			my @modified = @{$session->modified_paths};
			$session->abort(sprintf(
				"%s deployed and its deployment record is written, so the ".
				"environment is running and nothing needs redeploying.\n\n".
				"The deploy left %s modified in the repository, which ".
				"Genesis does not write and has now discarded:\n%s\n\n".
				"That is the kit's doing.  Report it against %s.  ".
				"Downstream propagation was withheld.  Run ".
				"#C{genesis propagate} when the tree is sound.",
				$self->name, count_nouns(scalar(@modified), 'file'),
				join("\n", map {"  - $_"} @modified), $self->kit->id
			), named => 1, exitcode => Genesis::Exit::SOFTWARE);
		}
	}

	# Clean up deployment state
	delete $self->{deployment_state};

	return $deployment_ok;
}

# }}}
# _ensure_vault_ready_for_exodus - fail fast when exodus cannot be recorded {{{
sub _ensure_vault_ready_for_exodus {
	my ($self, $noprompt) = @_;

	# Nodes of the secrets vault that this deployment runs, recorded by
	# _pre_deploy.  More than one means a Raft cluster, where a single-target
	# unseal opens one node that cannot elect a leader alone.
	my @nodes = @{($self->{deployment_state} // {})->{secrets_vault_nodes} // []};
	my $cluster = @nodes > 1;

	# With Strongbox on, safe unseal walks every node itself, so it stays the
	# first resort there.  The cluster pass below still finishes the job if
	# the vault is not ready afterwards, for instance while no leader exists.
	my $status = $self->vault->status;
	if ($status eq 'sealed' && (!$cluster || $self->vault->strongbox)) {
		$self->notify("vault is sealed - attempting to unseal...");
		my ($out, $rc, $err) = $self->vault->unseal;
		if ($rc) {
			error(
				"Failed to unseal vault: %s\n\n%s", $err || $out,
				"#Yi{Exodus data update may fail due to sealed vault}"
			);
		} else {
			info('[[  #g@{+} >>Vault unsealed successfully');
		}
		$status = $self->vault->status;
	}
	$status = $self->_unseal_secrets_vault_cluster(@nodes)
		if $cluster && $status ne 'ok';
	return 1 if $status eq 'ok';

	bail(
		"The deployment itself succeeded, but the vault is %s, so the exodus ".
		"data for this deployment cannot be recorded, and no terminal is ".
		"available to answer a vault authentication prompt.  Restore vault ".
		"access (unseal it if sealed), then re-run this deploy: the deployment ".
		"is already up, and the re-run completes the exodus update.",
		$status
	) if $noprompt || !in_controlling_terminal;

	return 0;
}

# }}}
# _unseal_secrets_vault_cluster - unseal every node, then wait for a leader {{{
#
# Service::Vault::unseal_cluster does the work within GENESIS_VAULT_LEADER_WAIT
# seconds (90 by default) of wall-clock time: it unseals each node through its
# own address, retries nodes that are still starting, and waits for an active
# node once a quorum is open.  This reports the outcome node by node.  Returns
# the vault's status afterwards.
sub _unseal_secrets_vault_cluster {
	my ($self, @nodes) = @_;
	my $vault = $self->vault;

	my $limit = $ENV{GENESIS_VAULT_LEADER_WAIT} // '';
	$limit = 90 unless $limit =~ /^[0-9]+$/;
	$self->notify(
		"vault is not ready - unsealing each of the %d nodes in its cluster, ".
		"and allowing up to %ds for them to elect a leader...",
		scalar(@nodes), $limit
	);
	my $outcome = $vault->unseal_cluster($limit, @nodes);
	info(
		'[[  %s >>%s: %s',
		$_->{unsealed} ? '#g@{+}' : '#r@{x}', $_->{address}, $_->{message}
	) for @{$outcome->{nodes}};

	if ($outcome->{active}) {
		info('[[  #g@{+} >>%s is the active node', $outcome->{active});
	} elsif ($outcome->{open} < $outcome->{quorum}) {
		error(
			"Only %d of %d vault nodes are unsealed, short of the %d that a quorum ".
			"needs, so the cluster cannot elect an active node.",
			$outcome->{open}, scalar(@nodes), $outcome->{quorum}
		);
	} else {
		error(
			"No active node emerged within %ds, although %d of %d nodes are unsealed.",
			$limit, $outcome->{open}, scalar(@nodes)
		);
	}
	return $vault->status;
}

# }}}
# _secrets_vault_cluster_nodes - the addresses of the secrets vault's own nodes {{{
#
# When this deployment runs the vault used for secrets, its nodes are the
# static IPs on the network that carries one of that vault's addresses, one
# node per instance.  The vault's addresses come from `safe status`, which
# lists every node with its port when Strongbox is on, and from the target
# URL, whose host is resolved when it is a name.  Static IPs may be written
# as ranges.  This must run before the deploy, while the vault still answers.
# Each node comes back as address:port, with an IPv6 address in brackets.
# When the manifest clearly holds a cluster but its nodes cannot all be
# found, this says so loudly, because the deploy will then end with only the
# targeted node unsealed.
sub _secrets_vault_cluster_nodes {
	my $self = shift;
	return () unless $self->provides_service('vault');
	my %vault_port = $self->_secrets_vault_addresses;

	my (@nodes, %seen);
	my @groups = grep {ref($_) eq 'HASH'} @{scalar($self->manifest_lookup('instance_groups', [])) // []};
	for my $group (@groups) {
		for my $network (grep {ref($_) eq 'HASH'} @{$group->{networks} // []}) {
			my @ips = $self->_static_ips_of($network);
			my ($match) = grep {exists($vault_port{$_})} @ips;
			next unless defined($match);

			# The network holding a vault address carries the API.  The same
			# instances on any other network would count each of them twice.
			push @nodes, grep {!$seen{$_}++} map {
				sprintf('%s:%s', /:/ ? "[$_]" : $_, $vault_port{$_} // $vault_port{$match})
			} @ips;
			my $instances = $group->{instances} // '';
			warning(
				"Instance group #C{%s} runs %d instances of the vault that holds this ".
				"deployment's secrets, but only %d of them have static IPs on its ".
				"network.  After the deploy Genesis can unseal only those nodes.",
				$group->{name} // '?', $instances, scalar(@ips)
			) if $instances =~ /^[0-9]+$/ && $instances > @ips;
			last;
		}
	}

	warning(
		"This deployment runs the vault that holds its own secrets, but none of ".
		"that vault's addresses (%s) matches a static IP in the manifest, so ".
		"Genesis cannot find the other nodes of the cluster.  After the deploy it ".
		"can unseal only the targeted node, and one node of a Raft cluster cannot ".
		"elect a leader alone, so the deploy may stop with the vault unusable.  ".
		"Target the vault by one of its nodes' static IPs, or turn Strongbox on ".
		"for the target, so that every node can be found.",
		join(', ', sort CORE::keys(%vault_port)) || 'none could be resolved'
	) if !@nodes && grep {($_->{instances} // '') =~ /^[0-9]+$/ && $_->{instances} > 1} @groups;

	return @nodes;
}

# }}}
# _secrets_vault_addresses - every address the secrets vault answers on {{{
#
# Maps each address to the port the vault answers on there.  safe status
# lists every node with its port when Strongbox is on, and only the target
# otherwise, so the target URL always counts too.  Ports that safe status
# reports for a node win over the target's.  Hostnames are resolved, and
# every address is in canonical form.
sub _secrets_vault_addresses {
	my $self = shift;
	my $vault = $self->vault;
	my %vault_port;
	for my $url ($vault->nodes, $vault->url) {
		my ($scheme, $v6, $name, $port) =
			$url =~ m{^(https?)://(?:\[([^\]]+)\]|([^:/\[\]]+))(?::([0-9]+))?} or next;
		$port ||= $scheme eq 'https' ? 443 : 80;
		$vault_port{$_} //= $port for $self->_resolve_host_addresses($v6 // $name);
	}
	return %vault_port;
}

# }}}
# _resolve_host_addresses - the IP addresses a vault host stands for {{{
#
# An IP address comes back in its canonical form, and a name is resolved to
# every address it has.  Returns the empty list when nothing resolves.
sub _resolve_host_addresses {
	my ($self, $host) = @_;
	my $ip = _canonical_ip($host);
	return ($ip) if defined($ip);

	my ($err, @found) = Socket::getaddrinfo($host, undef, {socktype => Socket::SOCK_STREAM()});
	return () if $err;
	my %seen;
	return grep {defined($_) && !$seen{$_}++} map {
		my ($name_err, $address) = Socket::getnameinfo($_->{addr}, Socket::NI_NUMERICHOST());
		$name_err ? undef : _canonical_ip($address);
	} @found;
}

# }}}
# _canonical_ip - an IPv4 or IPv6 address in canonical form, or undef {{{
sub _canonical_ip {
	my ($ip) = @_;
	return undef unless defined($ip);
	$ip =~ s/^\s+|\s+$//g;
	for my $family (Socket::AF_INET(), Socket::AF_INET6()) {
		my $packed = Socket::inet_pton($family, $ip);
		return Socket::inet_ntop($family, $packed) if defined($packed);
	}
	return undef;
}

# }}}
# _expand_static_ips - the addresses in one static_ips entry {{{
#
# BOSH accepts a single address or an IPv4 range such as
# "10.0.0.5 - 10.0.0.7".  Anything unparsable yields nothing.
sub _expand_static_ips {
	my ($entry) = @_;
	return () unless defined($entry) && !CORE::ref($entry);
	if ($entry =~ /^\s*([0-9.]+)\s*-\s*([0-9.]+)\s*$/) {
		my ($from, $to) = (_canonical_ip($1), _canonical_ip($2));
		return () unless defined($from) && defined($to);
		return map {"$_"} eval {IPv4->span("$from-$to")->addresses};
	}
	my $ip = _canonical_ip($entry);
	return defined($ip) ? ($ip) : ();
}

# }}}

# _static_ips_of - a network's static IPs, each address of them, BOSH variables filled in (D235) {{{
sub _static_ips_of {
	my ($self, $network) = @_;
	return map {_expand_static_ips($self->_with_bosh_variables($_))} @{$network->{static_ips} // []};
}

# }}}
# _with_bosh_variables - a manifest value with the environment's BOSH variables filled in {{{
#
# A kit may write a value as ((name)) and give it under bosh-variables, as
# the bosh kit writes its director's static IP.  bosh fills these in when it
# deploys, so what Genesis compares has to be filled in the same way.  A
# variable that is not defined, or holds anything but a plain value, is left
# as it is written.
sub _with_bosh_variables {
	my ($self, $value) = @_;
	return $value unless defined($value) && !CORE::ref($value);
	# A variable may hold another, and one that leads back to itself ends here.
	for (1 .. 10) {
		my ($name) = $value =~ /\(\(\s*([^()\s]+)\s*\)\)/ or last;
		my $held = $self->manifest_lookup("bosh-variables.$name", undef);
		last unless defined($held) && !CORE::ref($held);
		$value =~ s/\(\(\s*\Q$name\E\s*\)\)/$held/g;
	}
	return $value;
}

# }}}
#	 extract_manifest_exodus - get the populated exodus data generated in the manifest {{{
sub extract_manifest_exodus {
	my ($self) = @_;
	# FIXME: May need to use an unentombed manifest...
	my $exodus = scalar($self->manifest_lookup('exodus', {}));
	my $vars_file = $self->vars_file;
	return $exodus unless ($vars_file || $self->kit->uses_credhub); ## May be redundant if vaultifying credhub secrets...?

	$exodus = flatten($exodus);

	#interpolate bosh vars first
	if ($vars_file) {
		for my $key (keys %$exodus) {
			if (defined($exodus->{$key})) {
				while ($exodus->{$key} =~ /\(\((.*)\)\)/) {
					my $val = $self->manifest_lookup("bosh-variables.$1", undef);
					# FIXME: This should be handled when its a credhub reference
					unless ($val) {
						trace("Unknown BOSH variable encountered in exodus: $1 in $key");
						last;
					}
					$exodus->{$key} =~ s/\(\($1\)\)/$val/;
				}
			}
		}
	}

	my @int_keys = grep {$exodus->{$_} =~ /^\(\(.*\)\)$/} grep {defined($exodus->{$_})} keys %$exodus;
	if ($self->kit->uses_credhub && @int_keys) {
		# Get credhub info
		my $credhub = $self->credhub;
		for my $target (@int_keys) {
			my ($secret,$key) = ($exodus->{$target} =~ /^\(\(([^\.]*)(?:\.(.*))?\)\)$/);
			next unless $secret;
			my ($out, $err, $said) = $credhub->get($secret, $key);
			if ($err) {
				error(
					"Could not retrieve %s under %s:\n%s",
					$key ? "$secret.$key" : $secret,
					$credhub->base, $err
				);
				Genesis::show_failure_detail('conceal', $said);
			}
			$exodus->{$target} = $out;
		}
	}
	return unflatten($exodus);
}

# }}}
# _stop_exodus_unread - stop on an exodus record that could not be read after a deploy or a terminate, saying what was done {{{
sub _stop_exodus_unread {
	my ($self, $action, $result, $why) = @_;
	$why = plain_error($why // 'unknown reason');
	my $went_through = Genesis::Env::Deployment::is_a_successful_result($result);
	my $unwritten =
		"The record is read before it is replaced, and Genesis does not write ".
		"over what it could not read.";

	bail({exitcode => UNAVAILABLE},
		"%s\n\n".
		"The termination of #C{%s} %s, but its exodus record at #C{%s} was not ".
		"updated to say so.  $unwritten%s\n\n".
		"Once the vault can be read, run the terminate again so the record is ".
		"brought up to date.",
		$why, $self->name, $went_through ? 'went through' : 'did not complete',
		$self->exodus_base,
		$went_through ? '  Until it is updated, the record still reads as a deployment that exists.' : ''
	) if $action eq 'terminate';

	bail({exitcode => UNAVAILABLE},
		"%s\n\n".
		"The deployment of #C{%s} %s, but its exodus record at #C{%s} was not ".
		"written.  $unwritten  The post-deploy steps were not run.\n\n".
		"Once the vault can be read, run the deploy again: the deployment is ".
		"already up, and the re-run completes the exodus update.",
		$why, $self->name,
		$went_through ? 'succeeded and is running' : "ended as $result",
		$self->exodus_base
	);
}

# }}}
# update_deployment_exodus - update the exodus data in the vault {{{
sub update_deployment_exodus {
	my ($self, $action, $result, %deployment_details) = @_;

	# Authenticate to the vault
	$self->vault->authenticate unless $self->vault->authenticated;

	my $exodus_overrides = delete($deployment_details{exodus_overrides}) // {};

	# Get the completed timestamp from overrides, or use the current time
	my $timestamp = $deployment_details{completed} || Time::Piece->new->strftime(EXODUS_TIME_FORMAT);

	# Build the base exodus data (manifest data and legacy deployment data)
	my $exodus = {};

	my $notify = !delete($deployment_details{quiet});
	my $started = gettimeofday;

	# The read is strict.  A failed read taken as no exodus data would leave
	# the old data in place after a successful terminate, where it later
	# reads as a director that still exists, so nothing is written unless
	# safe said what is stored there.  The deploy or the terminate has
	# already run by now, so a read that fails says what it did.
	my $stored;
	eval { $stored = $self->vault->read_flattened_secret($self->exodus_base); 1 }
		or $self->_stop_exodus_unread($action, $result, $@);
	# If the exodus data already exists, it is removed before any is written
	my $is_stored = keys(($stored // {})->%*) ? 1 : 0;
	my $remove = 0;

	my $info_msg = '';
	if ($action eq 'deploy') {
		if (Genesis::Env::Deployment::is_a_successful_result($result)) {
			# The set this run read is recorded, and the reads exodus_lookup
			# made are already noted, because they are the reads no manifest
			# shows.  The rest of the set is asked for here, because this run
			# rendered the blueprint that the compile may not have been able
			# to render, so what this run resolved is the fact the compile
			# could only predict.
			my $tracking = $self->top->pipeline_enabled;
			if ($tracking) {
				my ($resolved, $whole) = $self->dependency_set;
				# A resolve that could not render answers the declared set
				# alone and says so in its second value.  Writing that as
				# though it were whole records a fact smaller than the
				# prediction it is compared against, so the staleness query
				# reports a change on every run and no apply can clear it,
				# which is the failure this record exists to prevent reached
				# from the other side.  The set already recorded is carried
				# forward instead, and it is read here because the write
				# below replaces it, since the last answer known to be whole
				# is a better fact than one known to be short.
				$resolved = $self->last_read_dependencies unless $whole;
				$self->note_dependency_read($_) for @$resolved;
			}

			# if a successful deploy, generate the exodus data from the manifest using
			# $self->extract_manifest_exodus, as well as the standard deployment exodus
			# data
			$exodus = {
				$self->extract_manifest_exodus->%*,
				# The two time forms are kept apart, and every time written
				# here is a value, so EXODUS_TIME_FORMAT and never the short
				# form, which belongs to a path.
				completed => $timestamp,
				# One comma-joined value, which is the one form a flat
				# record carries.
				($tracking ? (
					dependencies_read => join(',', @{$self->dependencies_read}),
				) : ()),
			};

			$exodus = {
				%$exodus,
				manifest_sha1 => digest_file_hex(
					$self->deployment_cache_path_lookup('redacted_manifest'), 'SHA-1'
				),
				manifest_type => $self->manifest_provider->deployment->redacted->type,
			} if ($self->manifest_store ne 'exodus');

			# Special case for the started timestamp
			if ($deployment_details{started}) {
				$exodus->{dated} = $deployment_details{started};
			} else {
				$deployment_details{started} = $exodus->{dated} // $timestamp;
			}
			$remove = $is_stored;
			$info_msg = "updating exodus data for this deployment";
		} else {
			$info_msg = "retaining any previous exodus data (deployment failed)";
			# Don't change exodus on a failed deploy
			$exodus = {};
			$exodus_overrides = {};
		}
	} elsif ($action eq 'terminate') {
		if (Genesis::Env::Deployment::is_a_successful_result($result) && $is_stored) {
			$info_msg = "removing previous exodus data";
			$remove = 1;
		} else {
			$info_msg = "retaining any previous exodus data (termination failed)";
		}
	} else {
		# TODO: Support 'pending' as an result, for when the deployment has started,
		# then move it to success or failure when it's done
		bug(
			"Invalid action for deployment exodus: %s - expected 'deploy' or 'terminate'",
			$action
		)
	}

	$exodus = deep_merge($exodus, $exodus_overrides, 'flatten');

	# Set the exodus data in the vault.  The first write that fails is kept,
	# for what the vault said of it.
	my @errors = ();
	my $failed;
	info(
		"[[  - >>%s",
		$info_msg
	) if $notify;
	if (Genesis::Env::Deployment::is_a_successful_result($result)) {
		debug("setting exodus data in the Vault, for use later by other deployments");
		eval {
			$self->vault->authenticate;
		};
		my $err = $@;
		if ($err) {
			push @errors, "Failed to authenticate to vault: $err";
		} elsif (!eval { $self->vault->replace($self->exodus_base, $exodus, remove => $remove); 1 }) {
			# A director's exodus holds its admin and CredHub passwords, and
			# replace keeps them, and what safe says of them, out of the logs.
			$failed = $@;
			push @errors, "Failed to set exodus data in vault: ".(Genesis::raised($failed) ? $failed->msg : $failed);
		}
	} else {
		debug("$action failed, not updating exodus in vault");
	}

	# Capture the sequence for this deploy BEFORE _create_deployment_audit_log
	# would advance the high-watermark.  The same value is then mirrored
	# into the top-level exodus blob below regardless of manifest_store, so
	# repository-mode envs (which never build audit records) still see
	# sequence advance, and next_sequence_number reads it back on the next
	# deploy.
	my $deploy_sequence;
	if (!@errors && $action eq 'deploy'
		&& Genesis::Env::Deployment::is_a_successful_result($result)) {
		$deploy_sequence = $self->deployments->next_sequence_number;
	}

	# If the manifest store is not 'repository', build the deployment audit data
	if ($self->manifest_store ne 'repository' && !@errors) {
		info(
			"[[  - >>creating deployment audit log for %s %s",
			Genesis::Env::Deployment::is_a_successful_result($result) ? 'successful' : 'failed',
			$action eq 'deploy' ? 'deployment' : 'termination'
		) if $notify;
		eval {
			$self->_create_deployment_audit_log(
				$action => $result,
				%deployment_details,
			);
		};
		if ($@) {
			$failed //= $@;
			push @errors, fix_wrap($@);
		}
	}

	$self->vault->set($self->exodus_base, 'sequence' => $deploy_sequence)
		if defined $deploy_sequence && !@errors;

	if (@errors) {
		# BOSH has already deployed by the time we get here, so a vault that
		# has gone away leaves an environment that is running and a record
		# that does not say so, and the operator needs both facts in one
		# message.  That is H37, and UNAVAILABLE is what it costs.
		bail({exitcode => UNAVAILABLE}, Genesis::carried_detail($failed),
			"#C{%s} %s, but its deployment record was not written:%s\n\n".
			"The environment is running.  Restore write access to #C{%s} at ".
			"the vault #C{%s} and run #C{genesis %s info} to confirm what is ".
			"recorded, then %s only if the record is still missing.",
			$self->{name},
			$action eq 'deploy' ? 'deployed' : 'terminated',
			join("\n[[  - >>", '', @errors),
			$self->exodus_base, $self->vault->url, $self->{name},
			$action eq 'deploy' ? 'redeploy' : 'terminate again'
		);
	}

	info(" #G{done.}%s", pretty_duration(gettimeofday - $started)) if $notify;
	return 1;
}

# }}}
# terminate - terminate the environment {{{
sub terminate {
	my ($self, %opts) = @_;

	# FIXME: Need to be able to handle deleting the vault deployment without erroring out.
	# Vault kit should offer a backup of the vault contents to file or to running local vault.
	# May be generic enough to use a --backup-vault-to option that takes a file or url.

	my $dryrun =   $opts{dryrun}   //= 0;
	my $force =    $opts{force}    //= 0;
	my $noprompt = $opts{noprompt} //= 0;

	my $reason =     delete($opts{reason}) // 'unknown';
	my $term_flags = delete($opts{flags})  // '';
	my %clean_up = map { $_ => delete $opts{$_} } qw/resources secrets user_secrets networking credhub/;

	my $start_time = Time::Piece->new->strftime(EXODUS_TIME_FORMAT);
	my %audit_data = (
		'started' => $start_time,
		'flags'   => $term_flags,
		'reason'  => $reason,
	);

	if (my $min_reason_length = $self->deployment_change_reason_required_size_policy()) {
		bail(
			"Termination without reason is not allowed - minimum length is %d characters",
			$min_reason_length
		) unless length($reason//'') > $min_reason_length;
	}

	# Set up deployment cache early so it's available for all termination paths
	$self->deployment_cache_setup;

	# TODO: Do we want to support a full reset where all exodus data and secrets are removed?
	#my $full_reset = delete($opts{'deployment-history'})//0;
	#if ($full_reset && !$clean_up{secrets} && !$clean_up{user_secrets}) {
	#	bail("Cannot perform a full reset and keep any secrets at the same time.");
	#}

	my $ok = undef;

	my $deployment_state = $self->deployment_state();
	if ($deployment_state eq 'undeployed') {
		warning(
			"No exodus data found for #C{%s}; may not exist.%s",
			$self->name,
			$force ? '': "\n\nCowardly refusing to terminate.  Use --force to attempt anyway."
		);
		return 0 unless $force;

	} elsif ($deployment_state eq 'terminated') {
		my $last_deployment = $self->deployments->latest_successful;
		my ($date, $time) = $last_deployment->completed(EXODUS_TIME_FORMAT) =~ m{^(\d{4}-\d{2}-\d{2}).(\d{2}:\d{2}:\d{2})};
		# FIXME: Parse with Time::Piece, then present in local time

		my $term_user   = $last_deployment->lookup('user.shell');
		my $term_reason = $last_deployment->reason;
		warning(
			"\nEnvironment #C{%s} has already been terminated%s on %s at %s UTC%s\n\n%s",
			$self->name,
			$term_user   ? ' by #B{'.$term_user.'}' : '',
			$date, $time,
			$term_reason ? " for reason: '#Y{".$term_reason."}'" : '',
			$force ? 'Forcing termination anyway...' : 'Cowardly refusing to terminate.  Use --force to attempt anyway.'
		);
		return 0 unless $force;
	}

	# All the pronmpting has already been done in the Command phase
	$ENV{BOSH_NON_INTERACTIVE} = 'true';

	my $start = gettimeofday();

	if ($self->has_hook('terminate')) {
		$self->notify(
			'running %s termination hooks before deployment is terminated...%s',
			$self->kit->id,
			$dryrun ? ' (dry-run)' : '',
		);
		$ok = $self->run_hook('terminate', %opts, env => $self, mode => 'before');
		return unless $ok;
	} elsif ($self->is_bosh_director) {
		$self->_create_deployment_audit_log(
			'terminate' => Genesis::Env::Deployment::action_failed,
			reason      => $reason,
			error       => "Aborted due to unsupported BOSH director kit (no terminate hook) - no --force specified",
			started     => $start_time,
			flags       => $opts{flags} || '',
			bails_with  => [
				"Cowardly refusing to terminate a BOSH director environment without a ".
				"termination hook.  Please upgrade your kit to a version that supports ".
				"termination hooks, or use --force to terminate anyway (this will ".
				"likely leave orphaned resources on your IaaS unless you manually ".
				"cleaned it up first)."
			]
		) unless $force;

		warning(
			"\nTerminating a BOSH director environment without a termination hook.  ".
			"This will likely leave orphaned resources on your IaaS unless you ".
			"manually cleaned it up first."
		);
	}

	$self->notify(
		"terminating %s environment...%s",
		$self->use_create_env ? 'create-env' : 'deployed',
		$dryrun ? ' #i{(dry-run)}' : ''
	);
	my $results = {};
	if ($self->use_create_env) {
		$self->notify("preparing to delete a create-env environment...");
		# Gather all the files needed to send to delete-env
		my $files = {};
		if ($self->manifest_store eq 'repository') {
			info(
				"[[  - >>Regenerating the unredacted manifest and vars files as needed for `bosh delete-env`.\n".
				"[[  - >>Using the state file from the local repository."
			);
			# We can use the state file in the repo, but have to generate
			# the manifest and vars files from scratch.
			$self->manifest_provider->unredacted->write_to($self->deployment_cache_path_lookup('manifest'));
			$self->manifest_provider->unredacted(subset=>'bosh_vars')->write_to($self->deployment_cache_path_lookup('vars'));
			my ($state_path) = grep {-f $_} map {$self->path(".genesis/manifests/".$self->name."-state.$_")} (qw/json yml/);
			bail(
				"Cannot find state file for previous deployment; cannot proceed with delete-env."
			) unless $state_path;
			copy_or_fail($state_path, $self->deployment_cache_path_lookup('state'));
			my ($store) = grep {-f $_} map {$self->path(".genesis/manifests/".$self->name."-store.$_")} (qw/yml json/);
			copy_or_fail($store, $self->deployment_cache_path_lookup('store'))
				if $store;
		} else {
			# We can pull the full manifest, vars and state files from the
			# deployment artifacts in the vault.
			info(
				"[[  - >>Using the unredacted manifest, vars and state file from the deployment archive."
			);
			# A failed `bosh create-env` still updated the state file, so that
			# attempt holds the newest account of what is deployed.  Take the
			# whole artifact set from it: its manifest is the one whose
			# releases and CPI created the resources the state now records, and
			# `bosh delete-env` has to be handed the two together.
			my $last_deployment = $self->deployments->latest(
				action => 'deploy', artifacts => ['state', 'manifest']
			) // $self->deployments->latest(action => 'deploy');

			info(
				"[[  - >>The newest state file comes from the failed deployment of %s; ".
				"using that deployment's manifest along with it.",
				$last_deployment->timestamp
			) if $last_deployment && !$last_deployment->succeeded;

			# If we can't find artifacts, try to fall back to repository files if they exist
			if (!$last_deployment || !$last_deployment->artifact_types()) {
				warning(
					"Cannot find artifacts for previous deployment in vault; attempting to use local repository files."
				);

				# Check if we have local state file
				my ($state_path) = grep {-f $_} map {$self->path(".genesis/manifests/".$self->name."-state.$_")} (qw/json yml/);

				if ($state_path) {
					# We found a state file, let's try to regenerate the manifest
					info("[[  - >>Found local state file; regenerating manifest and vars files.");
					$self->manifest_provider->unredacted->write_to($self->deployment_cache_path_lookup('manifest'));
					$self->manifest_provider->unredacted(subset=>'bosh_vars')->write_to($self->deployment_cache_path_lookup('vars'));
					copy_or_fail($state_path, $self->deployment_cache_path_lookup('state'));

					# Also copy store file if it exists
					my ($store) = grep {-f $_} map {$self->path(".genesis/manifests/".$self->name."-store.$_")} (qw/yml json/);
					copy_or_fail($store, $self->deployment_cache_path_lookup('store'))
						if $store;
				} else {
					# No state file found, we can't proceed
					bail(
						"Cannot find artifacts for previous deployment in vault, and no local state file found; cannot proceed with delete-env.\n\n".
						"If the BOSH VM still exists but state is missing, you may need to manually delete it using:\n".
						"  - Cloud provider's management console/CLI\n".
						"  - Or recreate the state file manually if you know the instance details"
					);
				}
			} else {
				# We have deployment artifacts, extract them normally
				my (undef, $optional_artifacts) = compare_arrays(
					[$last_deployment->artifact_types()],
					[qw/vars store/]
				);
				$last_deployment->extract_artifacts_to(
					$self->deployment_cache_path_lookup(),
					'manifest', 'state', @$optional_artifacts
				);
			}
		}
		$self->notify("deleting create-env environment...");

		my ($out, $rc) = $self->bosh->delete_env(
			$self->deployment_cache_path_lookup('manifest'),
			%opts,
			vars_file => $self->deployment_cache_path_lookup('vars'),
			state => $self->deployment_cache_path_lookup('state'),
			store => -f $self->deployment_cache_path_lookup('store')
				? $self->deployment_cache_path_lookup('store')
				: undef,
		);
		$self->deployment_cache_cleanup;
		$ok = ($rc == 0);
		$results->{delete_env} = {
			msg => $out,
			rc  => $rc
		};
	} else {
		$self->notify("deleting deployment...");
		my ($out, $rc) = $self->bosh->delete_deployment(%opts);
		$ok = ($rc == 0);
		$results->{delete_deployment} = {
			msg => $out,
			rc => $rc
		};
		if ($ok) {
			if ($clean_up{resources} ) {
				$self->notify("cleaning up any unused resources...");
				$ok = $self->bosh->cleanup(%opts, env => $self, all => 1) ? 1 : 2;
				warning("\n".
					"The contents above is a summary of the resources currently unused ".
					"by any deployment. Further resources may become unused once this ".
					"environment is actually terminated."
				) if $dryrun;
			} else {
				dryrun("\nwould keep any unused resources on the #M{%s} BOSH director.", $self->bosh->{alias}) if $dryrun;
			}
		}
	}

	if ($self->has_hook('terminate')) {
		$self->notify(
			'running %s termination hooks after deployment terminated...%s',
			$self->kit->id,
			$dryrun ? ' (dry-run)' : '',
		);
		$opts{results} = $results;
		my $hook_results = $self->run_hook(
			'terminate', %opts, env => $self, mode => $ok ? 'after' : 'failed'
		);
		# FIXME: The results of the hook should be analyzed instead of just assuming its a boolean.
		$results->{hook} = $hook_results;
		$ok = 0 unless (ref($hook_results) eq 'HASH' ? $hook_results->{success} : $hook_results);
	}

	return $self->_create_deployment_audit_log(
		'terminate' => Genesis::Env::Deployment::action_failed,
		%audit_data,
		error => sub {
			my ($env, $results) = @_;
			my $error_message = "Deployment failed with the following issues:\n";


			if ($results->{delete_env} && ref($results->{delete_env}) eq 'HASH' && !$results->{delete_env}{rc}) {
				$error_message .= sprintf(
					"  - Error during `bosh delete-env`: %s\n",
					$results->{delete_env}{msg}
				);
			}

			if ($results->{delete_deployment} && ref($results->{delete_deployment}) eq 'HASH' && !defined($results->{delete_deployment_rc})) {
				$error_message .= sprintf(
					"  - Error during `bosh delete-deployment`: %s\n",
					$results->{delete_deployment}
				);
			}

			if ($results->{hook} && ref($results->{hook}) eq 'HASH') {
				$error_message .= sprintf(
					"  - Termination hook failed: %s\n",
					$results->{hook}{error} // 'See above for details'
				) unless $results->{hook}{success};
			} elsif (defined($results->{hook}) && !$results->{hook}) {
				$error_message .= "  - Termination hook failed: See above for details\n";
			}
			return $error_message;
		}->($self,$results)
	) unless $ok;

	# Determine existing claims, configs and secrets
	my $start_cleanup = gettimeofday();
	$self->notify({pending => 1},
		"gathering list of associated items for cleanup..."
	);
	my (@kept_secrets, @removed_secrets) = ();
	$self->manifest_provider->{suppress_notification} = 1; # Suppress notifications

	# Listing the secrets is the only step of the cleanup that evaluates the
	# kit, and the deployment is already gone.  A kit that reads another
	# deployment's exodus data can fail now, when that deployment was
	# terminated first.  A failure to list them keeps every secret, and the
	# configs, the network claims and the record are still seen to.
	my $secrets_error;
	eval {
		my @all_secrets = $self->secrets_plan(silent => 1)->secrets;
		my @generated_secrets = grep {$_->exists} grep {$_->type ne 'userprovided'} @all_secrets;
		my @user_secrets = grep {$_->exists} grep {$_->type eq 'userprovided'} @all_secrets;
		push(@{$clean_up{secrets} ? \@removed_secrets : \@kept_secrets}, @generated_secrets);
		push(@{$clean_up{user_secrets} ? \@removed_secrets : \@kept_secrets}, @user_secrets);
		$self->secrets_plan->verbose(1);
		1;
	} or do {
		my $err = $@;
		$secrets_error = Genesis::raised($err) ? $err->msg : "$err";
		$secrets_error =~ s/\s+\z//;
		@kept_secrets = @removed_secrets = ();
	};
	# Only a cleanup that removes secrets needs to know what they are.
	undef $secrets_error unless $clean_up{secrets} || $clean_up{user_secrets};

	my $claims = {};
	my $configs = {};
	if (! $self->use_create_env) {
		# TODO: kits may have multiple config files of a given type, so in the
		#       future, we'll ask the kit for the list of config file names,
		#       and then iterate over them to get the list of existing configs.
		my $config_name = sprintf('%s.%s', $self->name, $self->type);
		for my $config_type (qw{cloud runtime cpi}) {
			push(@{$configs->{$config_type}}, $config_name)
				if $self->bosh->has_config($config_type, $config_name);
		}
		my $network_claims = $clean_up{networking}
			? $self->get_network_claims()
			: {};
		if (scalar keys $network_claims->%*) {
			for my $network (keys $network_claims->%*) {
				$claims->{$network}{description} = sprintf("\n  #Cu{%s}:", $network);
				for my $subnet (sort keys $network_claims->{$network}->%*) {
					my $subnet_info = {
						'path' => $network_claims->{$network}{$subnet}{path},
						'range' => $network_claims->{$network}{$subnet}{ips},
						'description' => sprintf(
							"%s#i{%s:} #c{%s}", bullet(''), $subnet, $network_claims->{$network}{$subnet}{ips})
					};
					push $claims->{$network}{subnets}->@*, $subnet_info;
				}
			}
		}
	}
	info(" #G{done}".pretty_duration(gettimeofday() - $start_cleanup));
	warning(
		"\nThe secrets of #C{%s} could not be listed, so they will all be kept:\n\n%s",
		$self->name, $secrets_error
	) if $secrets_error;

	# Dry-run output
	if ($dryrun) {
		if (scalar keys $configs->%*) {
			my $config_descriptions = [];
			for my $config_type (sort keys $configs->%*) {
				push(@$config_descriptions, sprintf(
					"would #r{remove} the following #r{%s config} files:\n%s",
					$config_type, join("\n", map {bullet("#c{$_}")} $configs->{$config_type}->@*)
				));
			}
			dryrun("\n%s", join("\n", $config_descriptions->@*));
		} elsif (!$self->use_create_env) {
			dryrun("\nno config files found to remove.");
		}

		if (scalar(keys $claims->%*)) {
			my $claim_descriptions = [];
			for my $network (sort keys $claims->%*) {
				my $block = $claims->{$network}{description};
				$block .= "\n".$_->{description} for $claims->{$network}{subnets}->@*;
				push(@$claim_descriptions, $block);
			}
			dryrun("\nwould #%s{%s} the following network claims:\n%s",
				$clean_up{networking} ? ("r",'release') : ('G','keep'),
				join("\n", $claim_descriptions->@*)
			);
		} elsif (!$self->use_create_env) {
			dryrun("\nno network claims found to release.");
		}

		# TODO: Add the credhub secrets to the list of secrets to remove if not using create-env

		dryrun(
			"\nwould #G{keep} the following #G{%s} secrets:\n%s",
			join(" and ", ($clean_up{secrets} ? () : 'generated'), ($clean_up{user_secrets} ? () : 'user-provided')),
			join("\n", map {csprintf('  #@{*} #c{%s}#c{%s}',$self->secrets_store->base,$_->path)} sort {$a->path cmp $b->path} @kept_secrets)
		) if (scalar @kept_secrets);

		dryrun(
			"\nwould #r{remove} the following #r{%s} secrets:\n%s",
			join(" and ", ($clean_up{secrets} ? 'generated' : ()), ($clean_up{user_secrets} ? 'user-provided' : ())),
			join("\n", map {csprintf('  #@{*} #c{%s}#c{%s}',$self->secrets_store->base,$_->path)} sort {$a->path cmp $b->path} @removed_secrets)
		) if (scalar @removed_secrets);

		return 1;
	}

	# Actual cleanup
	if (scalar $configs->%*) {
		$self->notify("removing BOSH config files...");
		for my $config_type (sort keys $configs->%*) {
			for my $config_name ($configs->{$config_type}->@*) {
				my $start = gettimeofday();
				info({pending => 1}, "  - removing %s config file %s...", $config_type, $config_name);
				my ($out, $rc, $err) = $self->bosh->delete_config($config_type, $config_name);
				info(
					'%s%s',
					$rc ? "#R{failed}": "#G{done.}",
					$rc ? "\n\n$err" : pretty_duration(gettimeofday() - $start)
				)
			}
		}
	}

	if (scalar $claims->%*) {
		if ($clean_up{networking}) {
			$self->notify("releasing network claims...");
			for my $network (sort keys $claims->%*) {
				my $start = gettimeofday();
				info("  releasing claims for the #C{%s} network...", $network);
				# FIXME: Need to revisit the short-circuiting here... (also let's not reuse the $ok variable in local scope as its confusing)
				my $ok = 1;
				for my $subnet ($claims->{$network}{subnets}->@*) {
					info("%s", $subnet->{description});
					$ok = $self->bosh->vault->clear($subnet->{path});
					last unless $ok;
				}
				info(
					'%s%s',
					$ok ? " #G{done.}" : " #R{failed}",
					$ok ? pretty_duration(gettimeofday() - $start) : '' # TODO: capture bail message and print it here
				)
			}
		} else {
			$self->notify("keeping network claims for this environment");
		}
	}

	if (scalar @removed_secrets) {
		$self->notify(
			"removing #r{%s} secrets...",
			join(" and ", ($clean_up{secrets} ? 'generated' : ()), ($clean_up{user_secrets} ? 'user-provided' : ())),
		);
		my ($results, $msg) = $self->secrets_plan->_remove_secrets(
			\@removed_secrets,
			verbose => 1,
			confirm => 'none',
			no_header => 1,
		);
		if ($results->{error}) {
			info("#r{error!}");
			error("Failed to remove secrets: %s", $msg);
			return 0;
		} else {
			info("#g{done.}");
		}
	}

	# Update deployment archive with new exodus data indicating the deployment has been terminated
	#if ($full_reset) {
	#	$self->vault->authenticate->clear($self->exodus_base, 1);
	#} els ...
	if ($self->manifest_store =~ /^(?:exodus|hybrid)$/) {
		# If the manifest_store uses exodus, then we need to update the exodus
		# deployment audit data to indicate the deployment has been terminated
		# Set exodus data to indicate the deployment has been terminated
		$self->vault->authenticate;
		$ok = 2 if $secrets_error;
		my $result = [
			Genesis::Env::Deployment::action_failed,
			Genesis::Env::Deployment::action_succeeded,
			Genesis::Env::Deployment::action_post_failed,
		]->[$ok//0];
		$self->update_deployment_exodus(
			'terminate' => $result,
			reason  => $reason,
			flags   => $term_flags,
			started => Time::Piece->new(int($start))->strftime(EXODUS_TIME_FORMAT),
			quiet   => 1,
			($secrets_error ? (error => "Secrets were kept, because they could not be listed: $secrets_error") : ()),
		);
	} else {
		# No exodus deployment audit data to update, so just remove the base exodus data
		$self->vault->authenticate->clear($self->exodus_base);
	}

	if ($self->manifest_store ne 'exodus') {
		# Remove any lingering manifest files from the repo
		unlink $_ for grep {-f $_} (
			$self->path(".genesis/manifests/".$self->name.".yml"),
			$self->path(".genesis/manifests/".$self->name.".vars"),
			$self->path(".genesis/manifests/".$self->name."-state.yml"),
			$self->path(".genesis/manifests/".$self->name."-state.json"),
			$self->path(".genesis/manifests/".$self->name."-store.yml")
		);
	}

	# The deployment is gone and recorded as such, but secrets that were to be
	# removed are still in the vault, so the terminate does not end as a
	# success.
	bail(
		"#C{%s} was terminated, but its secrets were kept, because they could not ".
		"be listed (see above).  They remain under #C{%s} in the vault #C{%s}.",
		$self->name, $self->secrets_base, $self->vault->url
	) if $secrets_error;
	return 1;
}

# }}}

# Deployment Audits
# deployments - the deployment audit manager for this environment {{{
sub deployments {
	my ($self) = @_;
	return $self->_memoize(sub {
		require Genesis::Env::DeploymentManager;
		return Genesis::Env::DeploymentManager->new(
			$self,
		);
	})
}

# Secrets Processing
# add_secrets - add any secrets missing from the environment {{{
sub add_secrets {
	my ($self, %opts) = @_;

	$self->manifest_provider->kit_files(); #process blueprint
	my $plan = $self->secrets_plan(%opts);

	unless ($plan->secrets) {
		if ($plan->filters) {
			info("\nNo applicable secrets found - no need to continue.\n");
		} else {
			$self->notify(success => "doesn't have any secrets to add.\n");
		}
		return ({empty => 1});
	}

	kit_bug(
		"Kits with secrets hook are no longer supported. Check for an upgraded version."
	) if ($self->has_hook('secrets'));

	return $plan->generate_secrets(
		import         => $opts{import},
		level          => $opts{verbose}?'full':'line',
		quiet_if_empty => $opts{quiet_if_empty},
	);
}

# }}}
# check_secrets - check that the environment has no missing or invalid secrets {{{
sub check_secrets {
	my ($self,%opts) = @_;
	my ($action,$action_desc) = delete($opts{validate})
		? ('validate_secrets','validated')
		: ('check_secrets', 'checked');

	$self->manifest_provider->kit_files(); #process blueprint
	my $plan = $self->secrets_plan(%opts);

	unless ($plan->secrets) {
		my $msg = ($plan->filters)
			? "No applicable secrets found"
			: undef;
		return ({empty => 1}, $msg);
	}

	kit_bug(
		"Kits with secrets hook are no longer supported. Check for an upgraded version."
	) if ($self->has_hook('secrets'));

	return $plan->$action(
		level => $opts{verbose}?'full':'line',
	);
}

# }}}
# rotate_secrets - generate new secrets for the environment {{{
sub rotate_secrets {
	my ($self, %opts) = @_;

	$self->manifest_provider->kit_files(); #process blueprint
	my $plan = $self->secrets_plan(%opts);

	unless ($plan->secrets) {
		if ($plan->filters) {
			info("\nNo applicable secrets found - no need to continue.\n");
		} else {
			$self->notify(success => "doesn't have any secrets to rotate.\n");
		}
		# Return rather than exit: callers (_fix_secrets during deploy, the
		# rotate-secrets command) already handle an {empty=>1} result. exit 0 here
		# aborts `genesis deploy` before bosh deploy for any secret-less
		# deployment (e.g. jumpbox with no features defining secrets).
		return ({empty => 1});
	}

	kit_bug(
		"Kits with secrets hook are no longer supported. Check for an upgraded version."
	) if ($self->has_hook('secrets'));

	my %regen_opts = (
		regen_x509_keys => $opts{'regen-x509-keys'},
		update_subject  => $opts{'update-subjects'},
		no_prompt       => $opts{'no-prompt'},
		invalid         => $opts{invalid},
		interactive     => $opts{interactive},
		level           => $opts{verbose}?'full':'line'
	);
	$regen_opts{notice} = $opts{notice} if $opts{notice};
	$regen_opts{action} = $opts{action} if $opts{action};

	return $plan->regenerate_secrets(%regen_opts);
}

# }}}
# remove_secrets - remove secrets from the environment {{{
sub remove_secrets {
	my ($self, %opts) = @_;

	# Modes:
	#   all => 'purge':  pre-create, wipe vault paths without a
	#                    secrets plan (env file may not exist yet)
	#   all => 1:        interactive, wipe with plan-based labeling
	#   (neither):       targeted removal by filter
	#
	# Legacy: all => 1, no_populate => 1 is treated as all => 'purge'
	if ($opts{all} && $opts{no_populate}) {
		$opts{all} = 'purge';
		delete $opts{no_populate};
	}

	my $store = $self->secrets_store(%opts);
	my %store_opts = $opts{quiet_if_empty} ? (quiet_if_empty => 1) : ();

	if ($opts{all}) {
		my @paths = $store->store_paths(\%store_opts);
		return ({empty => 1}) unless scalar(@paths);

		# Purge mode: called from create() before the env file exists.
		# We can't build a secrets_plan (the blueprint hook needs the
		# env file), so skip plan-based labeling and just wipe the
		# vault paths directly after prompting with raw paths.
		if ($opts{all} eq 'purge') {
			unless ($opts{'no-prompt'}) {
				die_unless_controlling_terminal(
					"\nCannot prompt for confirmation to remove all secrets outside a ".
					"controlling terminal.  Use #C{-y|--no-prompt} option to provide ".
					"confirmation to bypass this limitation."
				);
				warning(
					"\nExisting secrets found under '#C{%s}' from a previous run.\n".
					"The following %d path(s) will be removed:\n",
					$self->secrets_base, scalar(@paths)
				);
				my $prefix = $store->base =~ s/^\///r;
				for my $full_path (sort @paths) {
					info(bullet("#C{%s}", $full_path =~ s/^$prefix//r));
				}
				my $response = prompt_for_line(undef, "Type 'yes' to remove these secrets; anything else will abort","");
				if ($response ne 'yes') {
					return ({abort => 1}, sprintf(
						"Keeping all existing secrets under '#C{%s}'.",
						$store->base
					));
				}
			}
			output {pending => 1}, "Deleting existing secrets under '#C{%s}'...", $store->base;
			return $self->_remove_secrets_tree($store);
		}

		my $plan = $self->secrets_plan(%opts, silent => 1);
		unless ($opts{'no-prompt'}) {
			die_unless_controlling_terminal(
				"\nCannot prompt for confirmation to remove all secrets outside a ".
				"controlling terminal.  Use #C{-y|--no-prompt} option to provide ".
				"confirmation to bypass this limitation."
			);
			warning(
				"\nThis will delete the following %s secrets under '#C{%s}', which may".
				"include non-generated values set by 'genesis new' or manually created:\n",
				scalar(@paths), $self->secrets_base
			);
			my $prefix = $store->base =~ s/^\///r;
			my $plan = $self->secrets_plan(%opts);
			for my $full_path (sort @paths) {
				my $path = $full_path =~ s/^$prefix//r;
				my $secret = $plan->secret_at($path);
				if ($secret) {
					info(bullet(sprintf(
						"#C{%s} #i{%s}",
						$path,
						scalar($secret->describe),
					)));
				} else {
					my @keys = keys %{$store->store_data->{$full_path}};
					for my $ext_path (map {$path.':'.$_} sort @keys) {
						$secret = $plan->secret_at($ext_path);
						if ($secret) {
							info(bullet(sprintf(
								"#C{%s}:#c{%s} #i{%s}",
								split(":", $secret->path, 2),
								scalar($secret->describe),
							)));
						} elsif (($secret) = grep {$_->get('format') && $_->can('format_path') && ($_->format_path//'') eq $ext_path} ($plan->secrets)) {
							info(bullet(sprintf(
								"#C{%s}:#c{%s} #i{%s}",
								split(":", $secret->format_path, 2),
								scalar($secret->describe('format')),
							)))
						} else {
							info(bullet(sprintf(
								"#C{%s}:#c{%s} #%s{%s}",
								split(":", $ext_path, 2),
								"R", "not defined by kit"
							)))
						}
					}
				}
			}
			my $response = prompt_for_line(undef, "Type 'yes' to remove these secrets; anything else will abort","");
			if ($response ne 'yes') {
				return ({abort => 1}, sprintf(
					"Keeping all existing secrets under '#C{%s}'.",
					$store->base
				));
			}
		}
		output {pending => 1}, "Deleting existing secrets under '#C{%s}'...", $store->base;
		my @removed = $self->_remove_secrets_tree($store);
		$self->secrets_plan->reset_secrets;
		return @removed;
	}

	$self->manifest_provider->kit_files(); #process blueprint
	my $plan = $self->secrets_plan(%opts);
	unless ($plan->secrets || $opts{invalid} >= 3) {
		# FIXME: this should get returned as a result to the calling proceedure
		if ($plan->filters) {
			info("\nNo applicable secrets found - no need to continue.\n");
		} else {
			$self->notify(success => "doesn't have any secrets to remove.\n");
		}
		exit 0;
	}

	return $plan->remove_secrets(
		no_prompt       => $opts{'no-prompt'},
		invalid         => $opts{invalid},
		interactive     => $opts{interactive},
		level           => $opts{verbose}?'full':'line'
	);
}

# }}}
# _remove_secrets_tree - remove everything under a store's base, for remove_secrets {{{
sub _remove_secrets_tree {
	my ($self, $store) = @_;
	return ({success => 1}, "#G{All applicable secrets removed.}")
		if eval { $store->service->clear($store->base, 1); 1 };
	# The result is handed back and not raised, so what the vault said of
	# the failure is shown here.
	my $failed = $@;
	Genesis::show_error_detail($failed);
	return ({error => 1}, Genesis::raised($failed) ? $failed->msg : "$failed");
}

# }}}

# Messaging
# notify - print an environment-specific message {{{
sub notify {
	my $self = shift;
	my ($target, $prefix,$postfix) = $_[0] =~ /^(error|warning|fatal|success)$/
		? (shift,"","")
		: ("info","[","]");
	my $opts = ref($_[0]) eq 'HASH' ? shift : {};
	my $msg = shift;
	bug(
		"Invalid message argument to 'notify' - expected a string, got undefined value: [%s]",
		join(", ", map {$_//'<undef>'} @_)
	) if grep {!defined} (@_);
	$msg = sprintf($msg, @_) if scalar(@_);

	# Check for custom prefix
	if (ref($self->{notify_prefix_overrides}) eq 'HASH' && defined $self->{notify_prefix_overrides}{$msg}) {
		$prefix = delete($self->{notify_prefix_overrides}{$msg});
		return $self->can($target)->($opts, "%s%s", $prefix, $msg);
	}

	$self->can($target)->($opts, "\n%s#M{%s}/#c{%s}%s %s", $prefix, $self->name, $self->type, $postfix, $msg);
}

# }}}

# Post-deployment Activities
# bosh_logs - get the logs for the environment {{{
sub bosh_logs {
	my ($self, @extra_opts ) = @_;

	if (grep {$_ =~ /^(-h|--help)$/} @extra_opts) {
		info("\nFetching help for 'bosh logs'...\n");
		# Help is output the operator asked for, so it goes to stdout as bosh
		# prints it, terminal or not, and bosh's exit status is ours.
		my (undef, $rc) = $self->bosh->logs_help;
		exit($rc // 1);
	}

	bail(
		"Cannot use log with -f|--follow option; use %s %s bosh logs %s instead",
		$ENV{GENESIS_CALL_BIN},
		$ENV{'GENESIS_PREFIX_'.uc($ENV{GENESIS_PREFIX_TYPE})},
		join(" ", map {$_ =~ /\s+/ ? "'$_'" : $_} @extra_opts)
	)	if (grep {$_ =~ /^(-f|--follow)$/} @extra_opts);

	my %opts = ref($extra_opts[0]) eq 'HASH' ? %{shift @extra_opts} : ();

	$self->notify("fetching BOSH logs for %s/%s...", $self->name, $self->type);
	my $log_path = $Genesis::RC->get('bosh_logs_path');
	my $deployment_root = $ENV{GENESIS_DEPLOYMENT_ROOT};
	unless ($deployment_root) {
		if (-f ".genesis/config") {
			$deployment_root = Cwd::abs_path('..');
		} else {
			$deployment_root = Cwd::abs_path('.');
		}
	}
	$log_path =~ s/^<DEPLOYMENT_ROOT>\//$deployment_root\//;
	my $dep_log_path = $log_path.'/'.$self->name.'/'.$self->type;
	info("- logs will be saved to %s", humanize_path($dep_log_path));

	mkdir_or_fail($dep_log_path) unless -d $dep_log_path;

	info("- fetching logs...\n");
	pushd($log_path);
	my $bosh = $self->bosh;
	my ($out, $rc, $err) = $bosh->logs(@extra_opts);
	info("");
	if ($rc) {
		bail("Failed to fetch logs: bosh exited %d", $rc);
	}

	$self->notify("extracting logs...");
	my $grouped = $out =~ m/Fetching group of logs: Packing log files together/;
	my @archives = $out =~ m/Downloading resource .* to '(.*)'\.\.\./g;
	my @logs = ();
	if ($grouped) {
		for my $archive (@archives) {
			my $file_name = basename($archive) =~ s/\.tgz$//r;
			my ($extract_out, $extract_rc, $extract_err) = run({output => 'reveal', stderr => 0},
				"tar", "xzf", $archive, "-C", $dep_log_path
			);
			if ($extract_rc) {
				warning("- failed to extract packed archive %s: %s", $file_name, $extract_err);
			} else {
				info("- extracted packed archive %s", $file_name);
			}
			unlink $archive;
		}
	} else {
		# Move the singleton log into the right place with the corrected name
		basename($archives[0]) =~ m/^(.*?)[-\.](\d\d\d\d)(\d\d)(\d\d)-(\d\d)(\d\d)(\d\d)-(\d+)\.tgz$/;
		my $new_archive = sprintf("%s.%s-%s-%s-%s-%s-%s.tgz", $1, $2, $3, $4, $5, $6, $7);
		require File::Copy;
		File::Copy::move($archives[0], "$dep_log_path/$new_archive")
			or bail("Failed to move %s to %s: %s", $archives[0], "$dep_log_path/$new_archive", $!);
	}

	pushd($dep_log_path);
	my @dep_archives = glob("*.tgz");

	foreach my $archive (@dep_archives) {
		my $file_name = $archive =~ s/\.tgz$//r;
		my ($job, $vmid, $ts) = split /\./, $file_name;

		my $target_dir = "$dep_log_path/$job/$vmid/$ts";
		mkdir_or_fail($target_dir) unless -d $target_dir;

		my ($out, $rc, $err) = run({output => 'reveal'}, "tar", "-zxf", $archive, "-C", $target_dir);
		if ($rc) {
			warning("failed to extract archive %s: tar exited %d (%s)", $file_name, $rc, Genesis::failure_kind($out));
			Genesis::show_failure_detail('reveal', $out, $err);
		} else {
			info("- extracted archive %s", $file_name);
		}
		unlink $archive;
	}
	popd();
	popd();
	$self->notify(success => "BOSH logs fetched successfully - they can be found in #G{%s}\n", humanize_path($dep_log_path));
}
# }}}

# }}}

### Private Instance Methods {{{

sub _check_environment_viability {
	my ($self) = @_;

	my $checks = "environmental parameters";
	$checks = "BOSH configs and $checks" if scalar($self->configs);
	my $ok = 1;

	if ($self->has_hook('check')) {
		$self->notify("running %s checks...", $checks);
		$self->run_hook('check') or $ok = 0;
	} else {
		$self->notify("#Y{%s does not define a 'check' hook; $checks checks will be skipped.}", $self->kit->id);
	}

	# manifest_provider->kit_files() returns a list, so wrap in [ ] to
	# capture as an arrayref -- assigning a list-returning call to a
	# scalar otherwise yields the last element, and downstream
	# format_yaml_files() dereferences the kit_files opt with ->@*.
	my $kit_files = eval {
		[$self->manifest_provider->kit_files()]; # pre-warm the cache
	};
	my $err = $@;
	if ($err) {
		info("[[  - >>manifest blueprint #R{failed}");
		return {
			state => 'error',
			fatal => 1,
			msg   => "Kit files could not be generated -- cannot continue with further checks:\n\n".fix_wrap($err),
		};
	}
	info("[[  - >>manifest blueprint #G{passed}");
	return {
		state     => $ok ? 'ok' : 'error',
		msg       => $ok ? "environmental is viable" : "environmental is not viable",
		kit_files => $kit_files,
	}
}

sub _check_cpi_config {
	my ($self) = @_;

	return {
		state => 'ok', msg => "using create-env, no CPI config needed."
	} if $self->use_create_env; # No cpi check needed

	my $cpi_name = $self->cpi_name;
	my $director = $self->bosh;

	# FIXME: Need to deal with the "default" config that doesn't show up in the
	# list of configs.  This is the default config that the director uses if
	# it doesn't explicitly have a cpi config.
	# FIXME: inform user that we're checking the cpi config on the director
	my $current_config = $director->get_config('cpi', $cpi_name);
	my $has_hook = $self->has_hook('cpi-config');
	unless ($current_config) {
		return $has_hook ? {
			state => 'missing',
			msg   => sprintf("missing CPI config"),
			fix_data => { name => $cpi_name, director => $director },
		} : {
			state => 'missing',
			fatal => 1,
			msg   => sprintf("missing CPI config - kit does not provide a cpi-config hook"),
		};
	}

	return {
		state => 'ok',
		msg   => sprintf("CPI config #m{%s} is provided by the BOSH director #M{%s}.", $cpi_name, $director->alias),
	} unless $has_hook;

	# Check if the config is up-to-date
	my $cpi_config = $self->run_hook(
		'cpi-config',
		credhub_prefix => $self->cpi_credhub_base
	);
	info("[[  - >>CPI config synthesized.");

	my ($diff,$rc) = spruce_diff(
		{output => 'conceal'},
		{content => $current_config,        label => 'current'},
		{content => $cpi_config->{content}, label => 'new'}
	);

	# spruce exits 2 or more when it cannot compare the two configs, and its
	# output is then the reason rather than a diff, so nothing is uploaded.
	# A CPI config holds the IaaS credentials, and the reason can quote it,
	# so only spruce's exit status and kinds of failure are reported.
	if ($rc > 1) {
		info("[[  - >>CPI config comparison #R{failed}");
		return {
			state => 'error',
			fatal => 1,
			msg   => sprintf(
				"CPI config #m{%s} could not be compared with the one on the BOSH director: %s",
				$cpi_name, Genesis::compare_failure($rc, $diff)
			),
		};
	}

	if ($rc) {
		# The diff can show old and new credentials, so the log gets only how
		# many paths differ, and the diff goes to the terminal.
		info(
			"[[  - >>required CPI config #m{%s} is different from the one currently on the BOSH director (%s):",
			$cpi_name,
			Genesis::change_counts($current_config, $cpi_config->{content}) // 'its changes could not be counted'
		);
		info({private => 1}, "\n%s\n", $diff);
		return {
			state    => 'changed',
			fix_data => {
				cpi_config => $cpi_config,
				name       => $cpi_name,
				director   => $director,
			},
			msg      => sprintf("CPI config #m{%s} is different from the one currently on the BOSH director.", $cpi_name),
		};
	} else {
		info("[[  - >>current CPI config #m{%s} is up-to-date.", $cpi_name);
	}

	# Check if any entombed secrets are empty or missing
	my @secrets = sort keys %{$cpi_config->{credhub_secrets}};

	my @empty = grep {
		($cpi_config->{credhub_secrets}{$_}//'') eq ''
	} @secrets;

	if (@empty) {
		my $credhub_base = $self->credhub->base;
		info(
			"[[  - >>%d missing secret values:\n%s",
			scalar(@empty),
			join("\n", map {sprintf("[[  %s>>#R{%s}",bullet(''), $_ =~ s#.*--(.*)--.*#$1#r)} @empty)
		);
		return {
			state    => 'error',
			fatal    => 1,
			msg      => sprintf(
				"CPI config #m{%s} references secrets that have no value!%s",
				$cpi_name,
				$self->is_ocfp ? "\n\n#yi{This may be due to missing value in the OCFP config.}" : ''
			),
		};
	}

	my @missing_secrets = grep {
		!$self->credhub->has($_)
	} @secrets;

	if (@missing_secrets) {
		my $credhub_base = $self->credhub->base;
		info(
			"[[  - >>missing %d entombed secrets under #c{%s}:\n%s",
			scalar(@missing_secrets), $self->credhub->base,
			join("\n", map {sprintf("[[  %s>>#R{%s}",bullet(''), $_ =~ s#$credhub_base##r)} @missing_secrets)
		);
		return {
			state    => 'missing secrets',
			fatal    => 1,
			fix_data => {
				cpi_config => $cpi_config,
				name       => $cpi_name,
				director   => $director,
			},
			msg      => sprintf("CPI config #m{%s} is missing %d entombed secrets.", $cpi_name, scalar(@missing_secrets)),
		};
	}

	return {
		state => 'ok',
		msg  => sprintf("CPI config is up-to-date"),
	};
}

# }}}
# _fix_cpi_config - fix the cpi config on the director {{{
sub _fix_cpi_config {
	my ($self, $state, $fix_data, %opts) = @_;

	# If no fix_data is provided, generate it using the cpi-config hook
	unless ($fix_data) {
		bail("Cannot fix CPI config without a valid cpi-config hook")
			unless $self->has_hook('cpi-config');
		$fix_data = {};
	}

	my $cpi_config = $fix_data->{cpi_config} // scalar($self->run_hook(
			'cpi-config',
			credhub_prefix => $self->cpi_credhub_base
		));
	my $cpi_name   = $fix_data->{name} // $self->cpi_name;
	my $director   = $fix_data->{director} // $self->bosh;
	my $indent     = $opts{indent} // "  - ";
	my $noprompt   = $opts{noprompt} // $ENV{BOSH_NON_INTERACTIVE} // 0;

	if ($state eq 'ok') {
		info("[[  - >>#G{CPI config is already up-to-date}");
		return {
			result => 'ok',
			msg    => sprintf("CPI config is up-to-date"),
		};
	}

	# Upload the CPI config to the BOSH director
	my $start = gettimeofday();
	if ($state ne 'missing secrets') {
		if (in_controlling_terminal && !$noprompt) {
			prompt_for_boolean(
				"Upload the new CPI config to the BOSH director ('no' will cancel ".$Genesis::Commands::COMMAND.")? [y|n]",
				1
			) or bail "Aborted by user!";
		}

		info({pending => 1}, # ??? $noprompt},
			"[[%s>>uploading CPI config #m{%s} to BOSH director #M{%s}...",
			$indent, $cpi_name, $director->alias
		);
		my ($out, $rc, $err) = $director->upload_config(
			$cpi_config->{content}, 'cpi', $cpi_name, !$noprompt
		);
		if ($rc) {
			info("#R{failed}".pretty_duration(gettimeofday() - $start));
			Genesis::show_failure_detail('conceal', $err, $out);
			return {
				result => 'error',
				fatal  => 1,
				msg    => sprintf(
					"failed to upload CPI config: bosh exited %d (%s)",
					$rc, Genesis::failure_kind($err, $out)
				),
			}
		}
		info("#G{done}".pretty_duration(gettimeofday() - $start));
	}

	# Generate any missing CredHub secrets
	if ($cpi_config->{credhub_secrets} && ref($cpi_config->{credhub_secrets}) eq 'HASH') {
		my $count = scalar keys %{$cpi_config->{credhub_secrets}};
		info(
			"[[%s>>generating %d missing CredHub secrets used by CPI config #m{%s}...",
			$indent, $count, $cpi_name
		) if $count;
		my $credhub = $self->credhub;
		my %existing_secrets = eval {map {$_, 1} $credhub->paths($self->cpi_credhub_base)};
		my $idx = 0;
		my $width = length($count);
		my $prefix = $indent =~ s/./ /gr;

		my $failed = 0;
		for my $secret (sort keys %{$cpi_config->{credhub_secrets}}) {
			my ($name,$sha1) = $secret =~ m{/[^/]+--([^/]+)--([^/]+)$};
			info({pending => 1},
				"[[%s[%*s] >>#m{%s} #Ki{(sha: %s)}...",
				$prefix, $width, ++$idx, $name, $sha1
			);

			# Only upload the secret if it doesn't exist
			if ($existing_secrets{$secret} || $credhub->has($secret)) {
				info("#B{exists}");
				next;
			}

			my $value = $cpi_config->{credhub_secrets}{$secret};
			if (!defined($value)) {
				info("#R{invalid value}");
				$failed = 1;
				next;
			}

			my ($out, $err) = $credhub->set($secret, $value);
			if ($err) {
				info("#R{failed}");
				$failed = 1;
			} else {
				info("created");
			}
		}

		if ($failed) {
			info("[[  - >>#R{failed to create some secrets}");
			return {
				result => 'error',
				fatal  => 1,
				msg    => sprintf("failed to create some secrets"),
			};
		}
	}

	return {
		result => 'ok',
		msg    => sprintf("successfully uploaded CPI config"),
	};
}

# }}}
# _check_cloud_config - check the cloud config {{{
sub _check_cloud_config {
	my ($self) = @_;
	# TODO: Implement cloud config check; see Genesis::Commands::Env for planned usage
	return;
}

# }}}
# _fix_cloud_config - fix the cloud config on the director {{{
sub _fix_cloud_config {
	my ($self, $fix_data, %opts) = @_;
	# TODO: Implement cloud config fix; see Genesis::Commands::Env for planned usage
	return;
}

# }}}
# _check_secrets - check the secrets {{{
sub _check_secrets {
	my ($self) = @_;

	my %check_opts=(indent => '  ', validate => ! envset("GENESIS_TESTING_CHECK_SECRETS_PRESENCE_ONLY"));

	# FIXME: Revisit the _check_secrets(this ui wrapper) vs check_secrets (thing that
	# actually does the work) - this is a bit confusing and thus error-prone.
	my ($secrets_results, $secrets_msg) = $self->check_secrets(%check_opts);
	if ($secrets_results) {
		return {
			state => 'error',
			msg   => '#R{invalid secrets detected}',
		}	if ($secrets_results->{error});

		if ($secrets_results->{missing}) {
			my $msg = "#R{missing secrets detected}";
			if ($self->is_vaultified && grep {$_->{source} eq 'manifest'} ($self->secrets_plan->secrets)) {
				$msg .= csprintf(
					" (you may need to run '#g{%s add-secrets} #Y{--import}' to import them from credhub)",
					scalar($self->get_call_path_with_env)
				);
			}
			return {
				state => 'error',
				msg   => $msg,
			};
		}
		return {
			state => 'warning',
			msg   => "#y{all secrets valid, but warnings were encountered.}",
		}	if ($secrets_results->{warn});
		return {
			state => 'ok',
			msg   => "#G{all secrets valid}",
		}
	}
}
# }}}
# _fix_secrets - fix the secrets {{{
sub _fix_secrets {
	my ($self, %opts) = @_;
	my $ok = 1;

	# TODO: When manifest secrets still live in credhub, import them from credhub
	# instead of bailing (does import skip secrets already in vault?).  Until then
	# we only refuse the operation for the paths that would actually diverge.
	if ($self->is_vaultified) {
		# Fixing secrets regenerates them, so it is only unsafe when a manifest
		# secret still has a live (non-entombed) copy in credhub -- regenerating
		# would diverge from the value credhub is serving.  Disjoint credhub paths
		# are harmless, so only bail for the intersection and name the offenders.
		my @conflicting_paths = $self->_manifest_secret_credhub_conflicts;
		bail(
			"Cannot safely fix secrets in this vaultified environment: the ".
			"following manifest secrets still exist in credhub and would ".
			"diverge if regenerated:\n%s\n\n".
			"Import them from credhub by calling:\n".
			"[[  >>#g{%s add-secrets} #Y{--import}\n\n".
			"Once that is done, remove the credhub copies by calling:\n".
			"[[  >>#g{%s remove-secrets} #Y{--unused}\n\n".
			"Then re-run this command to fix any remaining invalid secrets (or ".
			"run #g{%s add-secrets} again without the #Y{--import} option).",
			join("\n", map {"  - #C{$_}"} @conflicting_paths),
			(scalar($self->get_call_path_with_env)) x 3
		)	if @conflicting_paths;
	}

	my ($rotate_results, $rotate_msg) = $self->rotate_secrets(
		notice      => "checking secrets, and repairing if necessary...",
		action      => 'repair',
		'no-prompt' => $opts{noprompt},
		invalid     => 1,
		interactive => 0,
		level       => 'line', # Maybe support full in 'verbose' mode (which is not yet implemented)?
	);
	if (ref($rotate_results) eq 'HASH') {
		return {
			result => 'ok',
			msg    => "#G{no invalid secrets detected.}",
		} if $rotate_results->{empty};
		return {
			result => 'error',
			fatal  => 1,
			msg    => "#r{could not successfully rotate secrets.}"
		} if $rotate_results->{error};
		return {
			result => 'abort',
			fatal  => 1,
			msg    => "#R{user aborted secret rotation.}"
		} if $rotate_results->{abort};
		return {
			result => 'warn',
			msg    => "#y{all secrets valid, but warnings were encountered.}"
		} if $rotate_results->{warn};
		return {
			result => 'ok',
			msg    => "#G{secrets successfully rotated.}"
		}
	}

	require Data::Dumper;
	bug(
		"#R{invalid return from rotate_secrets: %s}",
		Data::Dumper::Dumper($rotate_results)
	);
}

# }}}
# _manifest_secret_credhub_conflicts - manifest secrets still live in credhub {{{
sub _manifest_secret_credhub_conflicts {
	my ($self) = @_;
	return () unless $self->is_vaultified;

	my %manifest_var_names =
		map  {($_->var_name => 1)}
		grep {$_->from_manifest && defined($_->var_name)}
		($self->secrets_plan->secrets);
	return () unless %manifest_var_names;

	# Silent no-match would hide real conflicts and let fix-secrets
	# regenerate a divergent copy; assert the prefix instead.
	my $credhub_prefix = $self->credhub->base;
	bail("credhub base is unset; cannot check for manifest-secret conflicts")
		unless defined($credhub_prefix) && length($credhub_prefix);
	$credhub_prefix .= '/' unless $credhub_prefix =~ m{/$};

	return sort
		grep {$_ !~ m{^genesis-entombed/} && $manifest_var_names{$_}}
		map  {s/^\Q$credhub_prefix\E//r}
		$self->credhub->paths();
}

# }}}
# _check_release_url_sha1 - check that HTTP/HTTPS release URLs have SHA1 checksums {{{
sub _check_release_url_sha1 {
	my ($self) = @_;
	$self->notify("checking release URLs for SHA1 checksums...");

	my @missing_sha1 = ();
	# The releases: section is invariant across manifest variants
	# (vault/credhub transforms don't touch URLs or SHAs), so reuse
	# any cached richer variant instead of forcing the entombment
	# dance for what's effectively a flat-data slice.  Falls back to
	# unredacted -- the cheapest fresh render -- when nothing's
	# cached.
	my $releases = $self->manifest_provider
		->cached_or_build(qw/unredacted deployment/)
		->subset_of('releases')
		->data;

	if (ref($releases) eq 'ARRAY' && scalar(@$releases)) {
		for my $release (@$releases) {
			# Check if the release has a URL and if it's HTTP/HTTPS
			if (defined($release->{url}) && $release->{url} =~ m{^https?://}) {
				# Check if SHA1 is missing
				unless (defined($release->{sha1}) && $release->{sha1} ne '') {
					push @missing_sha1, {
						name => $release->{name},
						version => $release->{version},
						url => $release->{url}
					};
				}
			}
		}
	}

	if (!@missing_sha1) {
		info("[[  - >>#G{All HTTP/HTTPS release URLs have SHA1 checksums}");
		return {
			state => 'ok',
			msg   => "all HTTP/HTTPS release URLs have SHA1 checksums",
		}
	}

	error "[[  - >>#R{The following releases are missing SHA1 checksums:}";
	for my $release (@missing_sha1) {
		error(
			"[[       %s #C{%s} v#M{%s}\n[[         URL: #y{%s}",
			bullet('bad', '>>', indent => 0),
			$release->{name},
			$release->{version} || 'unknown',
			$release->{url}
		);
	}
	error "\n[[  - >>BOSH requires SHA1 checksums for all HTTP/HTTPS release URLs.";
	error "[[  - >>Please add a 'sha1' field to each release definition above.";

	return {
		state => 'error',
		msg   => sprintf(
			"%d release%s missing SHA1 checksum%s for HTTP/HTTPS URL%s",
			scalar(@missing_sha1),
			scalar(@missing_sha1) == 1 ? ' is' : 's are',
			scalar(@missing_sha1) == 1 ? '' : 's',
			scalar(@missing_sha1) == 1 ? '' : 's'
		),
	};
}

# }}}
# _check_release_overrides - check the release overrides {{{
sub _check_release_overrides {
	my ($self) = @_;
	$self->notify("checking for release overrides...");

	my @overrides = ();
	my @outdated = ();
	my $env_releases = $self->manifest_provider->partial_environment(subset=>'releases')->data;
	$env_releases = $env_releases->{releases} if ref($env_releases) eq 'HASH';
	if (ref($env_releases) eq 'ARRAY' && scalar(@$env_releases)) {

		my $kit_releases = scalar(load_yaml(scalar(run(
			{output => 'reveal'},
			'spruce','merge',
			'--skip-eval','--go-patch','-m',
			'--cherry-pick', 'releases',
			map { $_ =~ m{^/} ? $_ : $self->kit->path($_)} $self->kit_files)))
		)->{releases} // [];

		# Step through each override sorted by release name
		for my $override (sort {$a->{name} cmp $b->{name}} @$env_releases) {
			my ($release) = grep {$_->{name} eq $override->{name}} @$kit_releases;
			push @overrides, [$override->{name}, $override->{version}, $release ? $release->{version} : undef]
				if !$release || !defined($release->{version}) || !defined($override->{version}) || $release->{version} ne $override->{version};
		}
	}
	if (!@overrides) {
		info("[[  - >>#G{No release overrides found}");
		return {
			state => 'ok',
			msg   => "no release overrides found",
		}
	}

	info "[[  #E{warning}>>#y{environment overrides the following releases:}";
	for my $override (@overrides) {
		my ($name, $env_version, $kit_version) = @$override;
		if (defined $kit_version) {
			if (defined $env_version) {
				info(
					"[[     %s#C{%s} #y{v%s} => #%s{v%s}",
					bullet('', '>>', indent => 0),
					$name, $kit_version,
					(defined($env_version) && defined($kit_version) && new_enough($env_version,$kit_version)) ? 'G' : 'R', $env_version
				);
			} else {
				info(
					"[[     %s#C{%s} #y{v%s} => #R{undefined version}",
					bullet('', '>>', indent => 0),
					$name, $kit_version
				);
			}
		} else {
			info(
				"[[    >>#C{%s} #G{v%s} added (not found in kit)",
				$name, $env_version // 'undefined'
			);
		}
	}
	@outdated = grep {defined($_->[1]) && defined($_->[2]) && !new_enough($_->[1],$_->[2])} @overrides;
	return {
		state => @outdated ? 'outdated' : 'overridden',
		msg   => sprintf(
			"environment overrides %d releases, %d of which are outdated",
			scalar(@overrides), scalar(@outdated)
		),
	};
}

# }}}
# _check_cpis - validate the env's needed CPIs are present on its director {{{
sub _check_cpis {
	my ($self) = @_;

	if ($self->use_create_env) {
		return {
			state => 'ok',
			msg   => 'using create-env, no parent director CPIs to validate',
		};
	}

	# Strict AZ resolution: this check owns "every instance_group AZ
	# resolves to a known cloud-config entry".  cpi_az_map itself is
	# pure data since Shape 4 refactor -- unresolvable AZs bucket
	# under <default> there so other callers (stemcell fan-out) can
	# proceed with best-effort data.
	my @unresolvable = $self->_unresolvable_azs;
	if (@unresolvable) {
		my $cloud_azs = scalar $self->manifest_lookup('azs', []);
		my @declared = map  { $_->{name} }
		               grep { ref($_) eq 'HASH' && defined($_->{name}) }
		               @{$cloud_azs || []};
		return {
			state => 'error',
			msg   => sprintf(
				"instance_groups reference AZ(s) not present in the cloud-config:\n".
				"  - %s\n\n".
				"Cloud-config declares: %s",
				join("\n  - ", map { "#R{$_}" } @unresolvable),
				(@declared ? join(', ', map { "#C{$_}" } sort @declared)
				           : '#K{<none>}'),
			),
		};
	}

	my $az_map = $self->cpi_az_map;
	my @needed = sort keys %$az_map;
	if (!@needed) {
		return {
			state => 'ok',
			msg   => 'no instance groups declare azs -- no CPI dependencies',
		};
	}

	my @real_needed = grep { $_ ne '<default>' } @needed;
	if (@real_needed && !$self->bosh->has_config_of_type('cpi')) {
		return {
			state => 'error',
			msg   => sprintf(
				"No cpi configs uploaded on director #M{%s}, but this env requires named CPI(s): %s.\n".
				"Upload a cpi-config (`#g{bosh update-config --type=cpi ...}`) declaring the required cpi entries, or remap the env's instance-group AZs to use the director default CPI.",
				($self->bosh->alias // '<unknown>'),
				join(', ', map { "#R{$_}" } @real_needed),
			),
		};
	}

	$self->notify("running CPI checks...");

	# Only consult the director when we have at least one named CPI to
	# validate.  '<default>' is satisfied by definition -- no remote
	# call needed when it's the only requirement.
	my %has;
	if (@real_needed) {
		my @available = $self->bosh->cpis;
		%has = map { $_ => 1 } @available;
	}

	my @missing;
	for my $cpi (@needed) {
		my $azs = $az_map->{$cpi};
		my $present = ($cpi eq '<default>') || $has{$cpi};
		push @missing, $cpi unless $present;
		info(
			"[[%s>>#%s{%s} (%s)",
			bullet($present ? 'good' : 'bad', '', box => 1),
			$present ? 'C' : 'R',
			$cpi,
			join(', ', map { "#c{$_}" } @$azs),
		);
	}

	if (@missing) {
		info(
			"  #R{Missing %d of %d required CPI(s)}",
			scalar(@missing), scalar(@needed),
		);
		return { state => 'error', msg => undef };
	}
	info(
		"  #G{All %d required CPI(s) available.}",
		scalar(@needed),
	);
	return { state => 'ok', msg => undef };
}

# }}}
# _check_stemcells - check the stemcells {{{
sub _check_stemcells {
	my ($self) = @_;

	if ($self->use_create_env) {
		$self->notify("#Y{create-env environment detected - skipping stemcell checks}"); # TODO: Move this out to caller for customization
		return {
			state => 'ok',
			msg   => "using create-env, no stemcell needed."
		};
	}

	$self->notify("running stemcell checks...");
	my @stemcell_status = $self->_get_stemcell_status(1);

	my (@missing, @alt) = ();
	for my $stemcell_info (@stemcell_status) {
		if ($stemcell_info->{found}) {
			my $wants_latest = $stemcell_info->{latest};
			my %details = $stemcell_info->{found}->%*;
			info(
				"[[%s>>Stemcell #C{%s} (%s/%s) %s for CPI #C{%s}",
				bullet('good', '', box => 1),
				$stemcell_info->{alias}, $details{os},
				$stemcell_info->{search_term},
				$wants_latest ? "#G{will use v$details{version}}" : '#G{present}',
				$stemcell_info->{cpi},
			);

			# Warn if alternative stemcell is found
			if ($stemcell_info->{alt}) {
				info(
					"[[       #Y{Warning:} >>#C{v%s} would be used, but does not support the #m{%s} CPI",
					$stemcell_info->{version},
					$stemcell_info->{cpi} eq '<default>' ? 'default' : $stemcell_info->{cpi}
				);
				push @alt, $stemcell_info;
			}
			next;
		}

		# Deal with missing stemcells
		info(
			"[[%s>>Stemcell #C{%s} (%s/%s) %s#R{ for CPI }#ri{%s}#R{!}",
			bullet('bad', '', box => 1),
			$stemcell_info->{alias}, $stemcell_info->{name} // $stemcell_info->{os},
			$stemcell_info->{search_term},
			$stemcell_info->{latest} ? "#R{- no matching stemcells available}" : '#R{missing}',
			$stemcell_info->{cpi},
		);
		push(@missing, $stemcell_info);
	}

	if (@missing) {
		# Some stemcells are missing, while others have preferred alternatives
		my @unknown = grep {!defined($_->{alt})} @missing;
		return {
			state    => 'error',
			fatal    => 1,
			msg      => "required stemcells source unknown - requires manual upload:\n- #R{".join("\n- ", map {($_->{name} // $_->{os})."@".$_->{search_term}} @unknown)."}",
			fix_data => {
				missing => \@missing,
				alt     => \@alt,
			},
		} if @unknown;

		return {
			state => 'error',
			msg   => "missing required or preferred stemcells",
			fix_data => {
				missing => \@missing,
				alt     => \@alt,
			}
		}
	} elsif (@alt) {
		# No stemcells missing, but there are preferred alternatives
		return {
			state => 'degraded',
			msg   => "missing preferred stemcells",
			fix_data => {
				missing => \@missing,
				alt     => \@alt,
			},
		}
	} else {
		return {
			state => 'ok',
			msg   => "all required stemcells are present and curent",
		}
	}
}

# }}}
# _fix_stemcells - fix the stemcells on the director {{{
sub _fix_stemcells {
	my ($self, $fix_data, %opts) = @_;

	unless ($fix_data) {
		bail("Cannot fix stemcells without a valid fix_data");
		# Todo: should this just call _check_stemcells() to get the fix_data if missing?
	}

	my ($missing, $alt) = $fix_data->@{qw/missing alt/};
	my @unknown = grep {!defined($_->{alt})} (@$missing, @$alt);
	bail (
		"Required stemcells source unknown - requires manual upload:\n- #R{%s}",
		join("\n- ", map {($_->{name} // $_->{os})."@".$_->{search_term}} @unknown)
	) if @unknown;

	my @downloadable = grep {$_->{alt}} (@$missing, @$alt);
	my $noprompt = $opts{noprompt} // $ENV{BOSH_NON_INTERACTIVE} // 0;

	return {
		result => 'ok',
		msg    => "all required stemcells are present and current"
	} unless @downloadable;
	my $type = 'missing and preferred';

	if (!$noprompt) {
		bail(
			"\nCannot prompt for confirmation to upload stemcells outside a controlling terminal.  ".
			"Use #Y{-y|--yes} option to provide confirmation to bypass this limitation outside a controlling terminal."
		) unless in_controlling_terminal;

		my $selection = new_prompt_for_choice(
			header => "Upload all missing and preferred stemcells, or just the required ones?",
			choices => [
				{value => 'all',      label => "Upload all missing and preferred stemcells"},
				{value => 'required', label => "Upload only the required stemcells"},
				{separator => 1},
				{value => 'abort',    label => "Abort and do not upload any stemcells"},
			],
			default => 'all',
		);

		bail "Aborted by user!" if $selection eq 'abort';
		$type = 'required' if $selection eq 'required';
		@downloadable = grep {
			$selection eq 'all' || !$_->{found}
		} @downloadable;
	}

	if ($type eq 'required' && @downloadable == 0) {
		$self->notify("#G{No required stemcells to upload}");
		return {
			result => 'ok',
			msg    => "no missing required stemcells",
		};
	}

	my @failed_required = ();
	$self->notify("uploading $type stemcells:");
	my %uploaded = ();
	my $indent = $opts{indent} // 4;
	for my $stemcell (uniq(@downloadable)) {
		my $alias = $stemcell->{alias};
		my $id = $stemcell->{os}.'@'.$stemcell->{alt}{version};
		my $required = $stemcell->{found} ? 0 : 1;
		info({pending => 1},
			"[[%*s>>%s#C{%s} stemcell (%s/%s) ...",
			$indent,
			bullet(''),
			$type eq 'required' ? '': $required ? "#R{required} " : "#B{preferred} ",
			$alias, $stemcell->{os},
			$stemcell->{alt}{version}
		);

		if ($uploaded{$id}) {
			# This really shouldn't happen, but just in case
			info("#y{already uploaded!}");
		} else {
			local $ENV{BOSH_NON_INTERACTIVE} = 1;
			my $upload_start = gettimeofday();
			my $bosh = $self->get_target_bosh({parent => 1});
			my ($out, $rc, $err) = $stemcell->{alt}->upload(
				$bosh, fix => 1, silent => 1
			);
			if ($rc) {
				info("#R{failed}".pretty_duration(gettimeofday - $upload_start));
				error(
					"\nFailed to upload stemcell: #r{%s}\n",
					join("\n", $out, $err)
				);
				push @failed_required, $stemcell;

				bail(
					"Cannot continue without required stemcells - aborting!\n".
					"Please upload the stemcells manually and re-run the command.",
				) if $required;
			} else {
				info("#G{done}".pretty_duration(gettimeofday - $upload_start));
				$uploaded{$id} = 1;
			}
		}
	}
	return {
		result => 'warning',
		msg    => sprintf(
			"failed to upload %d preferred stemcells",
			scalar(@failed_required)
		),
		failed => \@failed_required,
	} if @failed_required;

	return {
		result => 'ok',
		msg    => sprintf(
			"successfully uploaded %d stemcells",
			scalar(@downloadable)
		),
	};
}

# }}}
# _advise_stemcell_updates - report which stemcells need uploading {{{
sub _advise_stemcell_updates {
	my ($self, $fix_data) = @_;
	unless ($fix_data) {
		bail("Cannot fix stemcells without a valid fix_data");
		# Todo: should this just call _check_stemcells() to get the fix_data if missing?
	}

	my ($missing, $alt) = $fix_data->@{qw/missing alt/};
	my @downloadable = grep {$_->{alt}} (@$missing, @$alt);

	# Multi-CPI fan-out can produce the same (os, alt-version) download
	# pair multiple times -- once per CPI a single stemcell entry is
	# missing for.  Dedupe by os@alt-version so the operator sees one
	# advice line per actual download, not one per (stemcell, CPI).
	{
		my %seen;
		@downloadable = grep {
			my $id = $_->{os} . '@' . ($_->{alt}{version} // '?');
			!$seen{$id}++;
		} @downloadable;
	}
	return unless @downloadable;

	my $msg = "\n#Y{The following stemcells are available for download:}";
	my @stemcell_ids = ();
	for my $stemcell_info (@downloadable) {
		my $required = $stemcell_info->{found} ? 0 : 1;
		$msg .= sprintf(
			"\n[[%s>>%s#C{%s} stemcell (%s/%s)",
			bullet(''),
			$required ? "#R{required} " : "#B{preferred} ",
			$stemcell_info->{alias}, $stemcell_info->{os},
			$stemcell_info->{alt}{version}
		);
		push @stemcell_ids, sprintf("%s@%s", $stemcell_info->{alt}{os}, $stemcell_info->{alt}{version});
	}

	my $cmd = Genesis::Commands->current_command;
	my $fix_opt = $cmd eq 'deploy'
		? '--fix-stemcells|--fix-checks|-F'
		: '';

	$msg .= "\n\nThese can be downloaded by running the following command:\n";
	$msg .= "[[  > >>#G{%s do upload-stemcells %s}";
	$msg .= (
		"\n\n#Yu{Note:} You can also use the #Y{%s} argument to the #G{%s} command ".
		"to automatically fetch and upload stemcells.\n\n"
	) if $fix_opt;

	info(
		$msg,
		join(' ', $self->get_call_path, '<parent-bosh-director-env>'),
		join(' ', map {"'$_'"} @stemcell_ids),
		$fix_opt ? ($fix_opt, $cmd) : (),
	);
}

# }}}
# _genesis_inherits - return the list of inherited files (recursive) {{{
sub _genesis_inherits {
	my ($self,$file, @files) = @_;
	# A delete or an insert names an entry of the list the files beneath
	# this one built, and this read has the one file.  Its line is dropped,
	# or, where it shares a line with the rest of its list, it is deferred;
	# nothing but genesis.inherits is kept of what is read.
	my $path = $self->path($file);
	bail "Environment file %s does not exist.", $file unless -f $path;
	bail "Environment file %s is empty.", $file if -z $path;

	# pipefail, because spruce json ends the pipe and exits 0 on no input.
	my ($out,$rc,$err) = run({output => 'reveal', stderr => 0},
		q{set -o pipefail; sed -E }.
		# Deferred it is a string, which a list merged by key cannot hold.
		q{-e '/^[[:space:]]*-[[:space:]]*.?\(\([[:space:]]*(delete|insert)[[:space:]].*\)\).?[[:space:]]*(#.*)?$/d' }.
		q{-e 's/\(\([[:space:]]*(delete|insert)[[:space:]]/(( defer \1 /g' "$1" }.
		'| spruce merge --skip-eval --go-patch --multi-doc | spruce json', $path);
	# Nothing is resolved in this read, so what spruce said of a file it
	# could not read is revealed, as the read is declared.
	bail Genesis::failure_detail('reveal', $err),
		"Could not read %s for what it inherits: spruce exited %d (%s)%s", $file, $rc, Genesis::failure_kind($err),
		Genesis::Env::ManifestProvider::_failure_paths($err, $path) if $rc || ($out // '') !~ /\S/;

	my @contents = eval {
		map {load_json($_)} lines($out)
	};
	if ($@) {
		bail "Failed to parse JSON from spruce output for file %s: %s", $file, $@ =~ s/\n.*//sr;
	}

	my @new_files;
	for my $contents (@contents) {
		next unless $contents->{genesis}{inherits};
		bail(
			"$file specifies 'genesis.inherits', but it is not a list"
		) unless ref($contents->{genesis}{inherits}) eq 'ARRAY';

		for (@{$contents->{genesis}{inherits}}) {
			next if /^\s*\(\(.*\)\)\s*$/; # an operator, with no list here to act on
			s/\.yml$//; # remove any .yml extensions
			my $cached_file = '';
			if ($ENV{PREVIOUS_ENV}) {
				$cached_file = ".genesis/cached/$ENV{PREVIOUS_ENV}/$_.yml";
				$cached_file = undef unless -f $self->path($cached_file);
			}
			my $inherited_file = $cached_file || "./$_.yml";
			next if grep {$_ eq $inherited_file} @files;
			push(@new_files, $self->_genesis_inherits($inherited_file,$file,@files,@new_files),$inherited_file);
		}
	}
	return(@new_files);
}

# }}}
# _init_yaml_file - build the initialization yaml file for merging and return the path to it {{{
sub _init_yaml_file {
	my $self       = shift;
	my $vault_path = $self->secrets_base =~ s#/?$##r; # backwards compatibility
	my $type       = $self->type;
	my $init_file  = $self->workpath("init.yml");

	if ($self->kit->feature_compatibility('2.6.13')) {
		mkfile_or_fail($init_file, 0644, <<EOF);
---
meta:
  vault: $vault_path
kit:
  features: []
exodus:  {}
genesis: {}
params:  {}
EOF
	} else {
		mkfile_or_fail($init_file, 0644, <<EOF);
---
meta:
  vault: $vault_path
kit:
  features: []
exodus: {}
genesis: {}
params:
  env:  (( grab genesis.env ))
  name: (( concat genesis.env || params.env "-$type" ))
EOF
	}
	return $init_file;
}

# }}}
# _cap_yaml_file - build the wrap-up yaml file for merging and return the path to it {{{
sub _cap_yaml_file {
	my $self       = shift;
	my $type       = $self->type;
	my $cap_file  = $self->workpath("fin.yml");

	my $now = strftime(EXODUS_TIME_FORMAT, gmtime());
	my ($bosh_target, $bosh_exodus_path);
	if ($self->use_create_env) {
		$bosh_target = "~";
		$bosh_exodus_path = "~";
	} else {
		$bosh_target = $self->bosh_env->{description};
		# Prefer live director; fall back to bosh_env-derived path when
		# the parent director hasn't been deployed yet.
		my $bosh = eval { $self->bosh };
		$bosh_exodus_path = $bosh ? $bosh->exodus_path : $self->bosh_env->{exodus_path};
	}
	mkfile_or_fail($cap_file, 0644, <<EOF);
---
name: (( concat genesis.env "-$type" ))
genesis:
  env:           ${\(scalar $self->lookup(['genesis.env','params.env'], $self->name))}
  type:          $type
  vault_env:     ${\($self->env_vault_slug)}
  secrets_mount: ${\($self->secrets_mount)}
  secrets_path:  ${\($self->secrets_slug)}
  secrets_base:  ${\($self->secrets_base)}
  exodus_mount:  ${\($self->exodus_mount)}
  exodus_path:   ${\($self->exodus_slug)}
  exodus_base:   ${\($self->exodus_base)}
  ci_mount:      ${\($self->ci_mount)}${\(
  ($self->use_create_env || $self->bosh_env->{description} eq $self->name) ? "" :
	"\n  bosh_env:      $bosh_target".
	"\n  bosh_exodus_base:  $bosh_exodus_path"
	)}${\(
	$self->is_ocfp
	? "\n  ocfp:          true".
		"\n  ocfp_env:      ".$self->ocfp_env .
		"\n  ocfp_config_mount:  ".$self->ocfp_config_mount .
		"\n  ocfp_config_base:   ".$self->ocfp_config_base
	: ''
	)}

exodus:
  version:        $Genesis::VERSION
  dated:          $now
  deployer:       (( grab \$CONCOURSE_USERNAME || \$USER || "unknown" ))
  kit_name:       ${\($self->kit->metadata->{name} || 'unknown')}
  kit_version:    ${\($self->kit->metadata->{version} || '0.0.0-rc0')}
  kit_is_dev:     ${\($self->kit->is_dev ? 'true' : 'false')}
  vault_base:     (( grab meta.vault ))
  bosh:           $bosh_target
  iaas:           ${\($self->iaas)}
  scale:          ${\($self->scale)}
  is_director:    ${\($self->is_bosh_director ? 'true' : 'false')}
  use_create_env: ${\($self->use_create_env ? 'true' : 'false')}
  features:       (( join "," kit.features ))
  services:       ${\(join(",", $self->kit->services(sub {$self->features})) || '~')}
EOF
}

# }}}
# _cc_yaml_files - return the list of cloud config files needed to merge manifests {{{
sub _cc_yaml_files {
	my ($self,$skip_eval) = @_;

	my @cc;
	if ($self->use_create_env) {
		trace("[env $self->{name}] in _yaml_files(): IS a create-env, skipping cloud-config");
	} elsif ($skip_eval) {
		trace("[env $self->{name}] in _yaml_files(): skipping eval, no need for cloud-config");
		push @cc, $self->config_file('cloud') if $self->config_file('cloud'); # use it if its given
	} else {
		trace("[env $self->{name}] in _yaml_files(): not a create-env, we need cloud-config");

		# Ask as the manifest action, not the blueprint hook: this is the
		# merge assembling its own inputs.  Keyed on blueprint, a kit that
		# declares nothing would yield an empty list here and skip the block
		# entirely -- merging with no cloud config instead of bailing.
		my @cloud_configs = grep {$_ =~ /^cloud(\@.*)?$/} $self->required_configs('manifest');
		if (@cloud_configs) {
			$self->download_required_configs('manifest') if $self->missing_required_configs('manifest');
			my @cc_files = uniq sort map {$self->config_file($_)} @cloud_configs;
			bail(
				"No cloud-config specified for this environment\n"
			) unless @cc_files;
			trace("[env $self->{name}] in _yaml_files(): cloud-configs: %s", join(", ", @cc_files));
			push @cc, @cc_files;
		}
	}
	return @cc;
}

# }}}
# _yaml_files - create genesis support yml files and return full ordered merge list {{{
sub _yaml_files {
	my ($self,$skip_eval) = @_;

	my @cc = $self->_cc_yaml_files($skip_eval);
	return (
		$self->_init_yaml_file(),
		$self->kit_files(1), # absolute
		@cc,
		$self->actual_environment_files(),
		$self->_cap_yaml_file(),
	);
}

# }}}
# _reactions - list of reactions specified in the environment file. {{{
sub _reactions {
	return @{
		$_[0]->_memoize(sub {
				my $reactions = $_[0]->lookup("genesis.reactions", {});
				bail(
					"Value of #y{genesis.reactions} must be a hashmap"
				) if ref($reactions) ne 'HASH';
				return [sort keys %$reactions];
			})
	};
}

# }}}
# _validate_reactions - ensure user hasn't specified any in valid reation types {{{
sub _validate_reactions {
	my @valid_reactions = qw/pre-deploy post-deploy/;
	my %reaction_validator; @reaction_validator{@valid_reactions} = ();
	my @invalid_reactions = grep ! exists $reaction_validator{$_}, ( $_[0]->_reactions );
	if (@invalid_reactions) {
		bail(
			"Unexpected reactions specified under #y{genesis.reactions}: #R{%s}\n".
			"Valid values: #G{%s}",
			join(', ', @invalid_reactions), join(', ',@valid_reactions)
		);
	}
	return;
}

# }}}
# _process_reactions - handle the specified environment reaction scripts {{{
sub _process_reactions {
	my ($self, $reaction, $reaction_vars) = @_;
	my $ok = 1;

	if ($self->lookup("genesis.reactions.$reaction")) {
		my %env_vars = $self->get_environment_variables('deploy');
		my $actions = $self->lookup("genesis.reactions.$reaction");
		info '';
		bail(
			"Value of #C{genesis.reactions.%s} must be a list of one or more hashmaps",
			$reaction
		) if ref($actions) ne "ARRAY" || scalar(@{$actions}) == 0;

		for my $action (@{$actions}) {
			bail(
				"Values in #C{genesis.reactions.i%s} list must be hashmaps",
				$reaction
			) if ref($action) ne "HASH";
			my @action_type = grep {my $i = $_; grep {$_ eq $i} qw/script addon/} keys(%{$action});
			bail(
				"Values in #C{genesis.reactions.%s} must have one #C{script} or #C{addon} key",
				$reaction
			) unless scalar(@action_type) == 1;
			my $script = $action->{$action_type[0]};
			if ($action_type[0] eq "script") {
				my @args = @{$action->{args}||[]};
				my @cmd = ('bin/'.$action->{script}, @args);
				info (
					"[#M{%s}/#c{%s}: #mi{%s}] Running script \`#G{%s}\` with %s:\n",
					$self->name, $self->type, uc($reaction), $cmd[0], (
						@args ? sprintf('arguments of [#C{%s}]', join(', ',map {"\"$_\""} @args)) : 'no arguments'
					)
				);
				my ($out, $rc) = run({
						dir => $env_vars{GENESIS_ROOT},
						eval_var_args => 1,
						interactive => 1,
						env => {%env_vars,%{$reaction_vars}}
					},
					@cmd
				);
				$ok = $rc == 0;
				if ($ok && defined($action->{var})) {
					$reaction_vars->{$action->{var}} = $out;
				}
			} else {
				bail(
					"#R{Kit %s does not provide an addon hook!}",
					$self->kit->id
				) unless $self->has_hook('addon');

				$self->download_required_configs('addon', "addon-$script");

				info(
					"[#M{%s}/#c{%s}: #mi{%s}] Running #G{%s} addon from kit #M{%s}:\n",
					$self->name,
					$self->type,
					uc($reaction),
					$script,
					$self->kit->id
				);
				$ok = $self->run_hook('addon', script => $script, args => $action->{args}, eval_var_args => 1, extra_vars => $reaction_vars);
			}
			info '';
			last unless $ok;
		}
	}
	return $ok;
}

# }}}
# _parse_bosh_env - parse the bosh env into its constituent parts, and returns a hashref {{{
sub _parse_bosh_env {
	my ($self, $bosh_env_description) = @_;
	bail("Undefined BOSH environment description") unless $bosh_env_description;

	# Pattern: <name>[/<type>][@[<url>]/<mount>]
	my ($name, $dep_type, $vault_url, $exodus_mount) =
		($bosh_env_description) =~ m/^([^\/\@]+)(?:\/([^\@]+))?(?:@(?:(https?:\/\/[^\/]+)?(?:\/|$))?(.*))?$/;

	# Synthesize the BOSH director's exodus path from parsed components.
	# This allows callers to reference the path without needing a live
	# director (e.g., during env creation before the parent is deployed).
	my $mount = $exodus_mount;
	unless ($mount) {
		(my $sm = $self->secrets_mount) =~ s#/?$#/#;
		$mount = "${sm}exodus/";
	}
	$mount =~ s#/?$#/#;
	my $bosh_exodus_path = sprintf("%s%s/%s", $mount, $name, $dep_type || 'bosh');

	return wantarray ? ($name, $dep_type, $vault_url, $exodus_mount) : {
		name              => $name,
		dep_type          => $dep_type,
		vault_url         => $vault_url,
		exodus_mount      => $exodus_mount,
		exodus_path       => $bosh_exodus_path,
		description       => $bosh_env_description,
	};
}

# }}}
# _create_deployment_audit_log - create the audit log for the environment deployments and terminations {{{
sub _create_deployment_audit_log {
	my ($self, $action, $result, %audit_data) = @_;
	my $bails_with = delete($audit_data{bails_with});
	my $cleanup_cache = exists($audit_data{cleanup_cache}) ? delete($audit_data{cleanup_cache}) : 1;
	my $returns = delete($audit_data{returns});

	# Validate the action
	my @valid_actions = qw/deploy terminate/;
	bail(
		"Invalid action: %s.  Valid actions are: %s",
		$action, join(', ', @valid_actions)
	) unless in_array($action, @valid_actions);

	# A record that cannot be written raises, saying so.
	$self->deployments->build(
		$action, $result,
		%audit_data,
	)->commit();

	if ($bails_with) {
		$bails_with = $bails_with->($self) if ref($bails_with) eq 'CODE';
		$bails_with = ['%s',$bails_with] if $bails_with && ref($bails_with) ne 'ARRAY';
		if ($bails_with) {
			$self->deployment_cache_cleanup if $cleanup_cache;
			bail(@$bails_with);
		}
	}

	$self->deployments->reset;
	return $returns
		? (ref($returns) eq 'CODE' ? $returns->($self) : $returns)
		: 1;
}

# }}}
# _get_stemcell_status - get the status of the stemcells {{{
sub _get_stemcell_status {

	my ($self, $recalculate) = @_;
	require Service::BOSH::Stemcell;

	$self->{__stemcell_status} = undef if $recalculate;
	return wantarray ? @{$self->{__stemcell_status}} : $self->{__stemcell_status}
		if defined $self->{__stemcell_status};

	my $stemcells_to_check = $self->partial_manifest_lookup('stemcells');
	my %available = $self->bosh->stemcells;
	my (%newest_by_os, %newest_by_name) = ();
	for my $key (reverse sort {by_semver($available{$a}{version}, $available{$b}{version})} keys %available) {
		my ($os, $version) = split('@', $key, 2);
		push @{$newest_by_os{$os}}, $key;
		push @{$newest_by_name{$_}}, $key for keys %{$available{$key}{names}};
	}

	# Multi-CPI fan-out: validate each requested stemcell against every
	# CPI this env's workloads actually need (per instance_groups +
	# cloud-config azs[].cpi).  Empty needed_cpis falls back to the
	# legacy single-cpi behavior so envs without instance_groups (and
	# create-env envs that skip the check earlier) keep working
	# unchanged.
	my @cpis = $self->needed_cpis;
	# A name given outright comes first.  With CPIs on and none given, what
	# the director advertises is asked under, as it was, and the
	# environment's own name only where the director advertises none.
	@cpis = ($self->_given_cpi_name // ($self->cpi_enabled
		? ($self->cpi_name // $self->stated_cpi_name // '<default>')
		: '<default>')) unless @cpis;

	my @results = ();

	for my $stemcell_info (@$stemcells_to_check) {
		for my $cpi (@cpis) {
			my ($alias, $name, $os, $version) = @$stemcell_info{qw/alias name os version/};
			$alias //= "stemcell-".($name // $os)."-$version";
			# BOSH matches a named stemcell by name alone, ignoring any os given
			my @candidates = defined($name)
				? @{$newest_by_name{$name} // []}
				: @{$newest_by_os{$os} // []};
			my $cpis_for = sub {
				defined($name) ? $available{$_[0]}{names}{$name} : $available{$_[0]}{cpis}
			};
			my $result = {alias => $alias, name => $name, os => $os, search_term => $version, cpi => $cpi};
			my ($wants_latest,$major_version) = $version =~ /^((?:(\d+)\.)?latest)$/;

			# Finding "latest" stemcells is a bit tricky, because we need to
			# ballance latest known version vs latest available version for
			# the CPI.  We also support getting the latest minor version of a
			# major version, so we need to check for that too.

			# TODO:  Should latest check for latest available upstream, or just local (current behavior)?
			if ($wants_latest) {
				$result->{latest} = 1;
				$result->{search_type} = 'latest';
				my @targets = @candidates;
				my $latest_major_version = @targets ? int($available{$targets[0]}{version}) : 0;
				if (defined($major_version) && $major_version != $latest_major_version) {
					$result->{search_type} = 'latest-minor';
					@targets = (
						grep {$major_version == int($available{$_}{version})}
						@targets
					);
				}
				# There exists one or more stemcells that match the desired latest version
				if (@targets) {
					# Check if the latest version is available for the desired CPI
					my @cpi_targets = grep {
						in_array($cpi, $cpis_for->($_)->@*)
					} @targets;
					if (@cpi_targets) {
						$result->{found} = $available{$cpi_targets[0]};
					}
					if (!@cpi_targets || $cpi_targets[0] ne $targets[0]) {
						$result->{alt} = Service::BOSH::Stemcell->find(
							$self->iaas, $available{$targets[0]}->@{qw/os version/},
							scalar($self->lookup('bosh-configs.stemcells.type',undef))
						) unless defined($name);
						$result->{alt_existing_cpis} = $cpis_for->($targets[0]);
					}
				} else {
					# No stemcells available for the desired version; report the
					# cpis of the newest one for this os or name, if any.
					$result->{alt} = Service::BOSH::Stemcell->find(
						$self->iaas,
						$os,
						$version
					) unless defined($name);
					$result->{alt_existing_cpis} = @candidates ? $cpis_for->($candidates[0]) : [];
				}

			} else {
				$result->{search_type} = 'exact';
				my ($key) = grep {(split('@', $_, 2))[1] eq $version} @candidates;
				if ($key && in_array($cpi, $cpis_for->($key)->@*)) {
					$result->{found} = $available{$key};
				} else {
					$result->{alt} = Service::BOSH::Stemcell->find(
						$self->iaas,
						$os,
						$version
					) unless defined($name);
					$result->{alt_existing_cpis} = $key ? $cpis_for->($key) : undef;
				}
			}
			$result->{os} = $result->{found}{os} if $result->{found};
			push @results, $result;
		}
	}
	$self->{__stemcell_status} = \@results;
	return wantarray ? @results : \@results;
}

# }}}
# get_network_claims - get the network claims for the environment {{{
sub get_network_claims {
	my ($self) = @_;
	my @network_keys = $self->bosh->vault->keys($self->bosh->exodus_path.'/network');
	my $claims = {};
	my $name = $self->name;
	my $type = $self->type;
	for my $claim (grep {/:subnets\..*\.claims\.$name~$type~/} @network_keys) {
		my ($path, $key, $subnet, $network) = $claim =~ m/^([^:]*):(subnets\.(.*?)\.claims\.(?:.*)~net-([^~]*))$/;
		next unless $subnet && $path && $key && $network; # TODO: This should probably issue a warning at least
		# RISK: Assumes one claim per network/subnet, this may be naive
		$claims->{$network}{$subnet}{ips} = $self->bosh->vault->get($path,$key);
		$claims->{$network}{$subnet}{path} = "$path:$key";
	}
	return $claims;
}

# }}}
# rejoin_deployment - handle rejoining an interrupted deployment {{{
sub rejoin_deployment {
	my ($self, %opts) = @_;
	my $deployment_files = delete($opts{deployment_files});
	my $cache_path = $self->{__deployment_cache_path};
	my $humanized_cache_path = humanize_path($cache_path);

	# Count the files found
	my $file_count = scalar(keys %$deployment_files);
	my $file_list = join("\n", map {
			sprintf("[[  - >>%s", basename($_))
	} sort values %$deployment_files);

	# Log the detection
	$self->notify(
		"warning",
		"detected #y{%s} from a previous incomplete deployment",
		count_nouns($file_count, 'active deployment cache file'),
	);

	info(
		"\nThe following deployment cache files were found in:\n".
		"[[  >>#C{%s}\n".
		"%s\n\n".
		"This indicates that a previous deployment may have been interrupted or is still in progress.  ".
		"Genesis cannot safely continue without risking deployment state corruption; this is particularly ".
		"true when dealing with #Mu{create-env deployments} where the #Yu{state file} may have changed.\n\n".
		"#Wku{Options to resolve this:}\n".
		"[[  1. >>If you are certain the previous deployment is complete and these files are stale:\n".
		"[[     >>#G{rm -rf %s}\n\n".
		"[[  2. >>If the previous deployment failed and you want to retry but not lose the previous ".
		         "deployment data (ie a state.yml file for a create-env deployment):\n".
		"[[     >>#G{mv %s }#Gi{<target-dir>}\n".
		"[[     >>#G{%s deploy --STATE-FILE-PATH=}#Gi{<target-dir>/<state-file-name.yml>}\n\n".
		"[[  3. >>If you are unsure about the deployment state, consult with your platform team ".
		         "or Genesis support before proceeding.\n\n".
		"[[#Y{Note:} >>In the future, Genesis will support rejoining interrupted deployments, ".
		              "but this functionality is not yet implemented.",
		$humanized_cache_path,
		$file_list,
		$humanized_cache_path,
		$humanized_cache_path,
		scalar($self->get_call_path_with_env)
	);

	bail(
		"Cannot continue with active deployment cache files present.\n".
		"Please resolve the deployment state as described above."
	);
}
# }}}

# _cleanup_and_bail - cleanup the deployment cache and bail with a message {{{
# _deploy_outcome - how a deploy ended, from its exit code, status, and transcript {{{
#
# A declined prompt, an EOF at the prompt, and Ctrl-C all end bosh with a
# failure, so the last lines of the transcript tell the first two apart.
# Blank lines and color codes are ignored, so the classification holds
# however bosh and the terminal laid the end of the run out.
#
# Whether the deploy was interrupted, and which tasks bosh started without
# reporting how they ended, come from $status, which execute() records as
# the command runs, so they do not rest on the terminal echoing a ^C.  A
# deploy without a status is read from its transcript for the same facts.
# A task with no final state may still be running on the director, so the
# deployment cache is kept and the operator is told how to follow it.
sub _deploy_outcome {
	my ($self, $out, $rc, $status) = @_;
	$status = {} unless ref($status) eq 'HASH';
	my @lines = grep {/\S/} map {decolorize($_) =~ s/\r//gr} split(/\r?\n/, $out // '');
	my $tail = join("\n", @lines > 5 ? @lines[-5..-1] : @lines);
	return (kind => 'declined', message => 'User canceled deployment when prompted to continue.', cleanup_cache => 1)
		if $tail =~ /Continue\?[^\n]*: [^\n]*[nN]o?\n\s*Stopped\s*Exit code 1/sm;
	return (kind => 'eof', message => 'User interrupted deployment at continue prompt.', cleanup_cache => 1)
		if $tail =~ /Continue\?[^\n]*:\s*Asking for confirmation:\s*EOF\s*Exit code 1/sm;

	my @tasks;
	if (ref($status->{tasks}) eq 'ARRAY') {
		@tasks = grep {ref($_) eq 'HASH' && defined($_->{id}) && $_->{id} =~ /\A\d+\z/} @{$status->{tasks}};
	} else {
		my %state;
		for (@lines) {
			next unless /^Task (\d{1,12})(?: (done|error|cancelled|timeout))?\s*$/;
			push(@tasks, $state{$1} = {id => $1}) unless $state{$1};
			$state{$1}{state} //= $2;
		}
	}
	my @open = map {$_->{id}} grep {!$_->{state}} @tasks;
	my $exited_zero = defined($rc) && $rc =~ /\A-?\d+\z/ && $rc == 0;
	# A zero exit is a success only when no signal was caught and no task
	# was left open; bosh can exit zero after Ctrl-C reached Genesis.
	my $interrupted = $status->{interrupted} || defined($status->{signal})
		|| (!$exited_zero && $tail =~ /\^C\s*$/m);
	return (kind => 'succeeded', message => 'Deployment succeeded.', cleanup_cache => 1)
		if $exited_zero && !$interrupted && !@open;
	if (@open) {
		my ($it, $s) = @open == 1 ? ('it', '') : ('they', 's');
		return (
			kind => ($interrupted ? 'interrupted' : 'unfinished'),
			message => sprintf(
				"%s before bosh task%s %s reported how %s ended, so %s may still be running on ".
				"the director, and the deployment cache is kept.  %s",
				$interrupted ? 'User interrupted deployment (Ctrl-C)' : 'bosh stopped',
				$s, join(', ', @open), $it, $it,
				join('  ', map {sprintf("Follow task %s with `genesis %s bosh task %s`.", $_, $self->name, $_)} @open)
			),
			cleanup_cache => 0,
			tasks => [@open],
		);
	}
	# Ctrl-C with no task outstanding can still have reached bosh after it
	# asked the director for one, so the deployment cache is kept for a
	# rejoin.
	return (kind => 'interrupted', message => 'User interrupted deployment (Ctrl-C)', cleanup_cache => 0)
		if $interrupted;
	return (kind => 'failed', message => 'Deployment failed.', cleanup_cache => 1);
}

# }}}
# _deploy_log_content - what a deploy's saved output log keeps {{{
#
# The log is the deploy's own record, and what bosh is run under script(1)
# to capture: the transcript, then the exit code and the outcome.  A deploy
# run with --no-redact shows the manifest diff with its values, so its log
# starts at the first task line and says the diff was left out.  The log is
# not scrubbed: it is stored back in vault with the deployment.
sub _deploy_log_content {
	my ($self, $out, $rc, $outcome, $unredacted) = @_;
	my @log;
	if (!defined($out)) {
		push @log, 'No output received.';
	} elsif ($unredacted) {
		push @log, "[The manifest diff bosh showed was left out of this log, since the ".
			"deploy ran with --no-redact and the diff held the manifest's values.]", '';
		push @log, Service::BOSH::task_output($out) =~ s/\s+\z//r;
	} else {
		push @log, $out =~ s/\s+\z//r;
	}
	push @log, '', sprintf("bosh exit code: %s", defined($rc) && $rc =~ /^\d+$/ ? $rc : 'unknown');
	push @log, sprintf("Outcome: %s", $outcome // 'unknown');
	return join("\n", @log)."\n";
}

# }}}
# _save_deploy_log - write a deploy's output log, readable by its owner {{{
sub _save_deploy_log {
	my ($self, $path, $out, $rc, $outcome, $unredacted) = @_;
	my $content = $self->_deploy_log_content(
		defined($out) ? decode_utf8($out) : undef, $rc, $outcome, $unredacted
	);
	my $mask = umask(077);
	my $ok = eval { mkfile_or_fail($path, 0600, $content); 1 };
	my $died = $@;
	umask($mask);
	die $died unless $ok;
	return $path;
}

# }}}
# _show_create_env_differences - list what a create-env redeploy changes {{{
#
# The manifest and vars file of a create-env director hold its own
# credentials, and a rotated password would show as both its old and new
# value, so the comparison never shows a value.  Any key or name in them
# can have come from vault, so the manifest's changes are named by the
# keys the BOSH manifest schema owns and by list positions, and the vars
# file's are counted.
sub _show_create_env_differences {
	my ($self, $last_manifest, $manifest, $last_vars, $vars, $source) = @_;
	info("\n[[  - >>comparing against the last deployed manifest...");

	my $load = sub {
		my ($file, $what) = @_;
		return {} unless defined($file) && -f $file;
		my ($data, $rc, $err) = load_yaml_file($file);
		$self->_cleanup_and_bail(
			Genesis::failure_detail('conceal', $err),
			"Failed to read the %s for comparison: spruce exited %d (%s)",
			$what, $rc, Genesis::failure_kind($err)
		) if $rc;
		return $data;
	};
	my @changes = changed_paths(
		$load->($last_manifest, 'last deployed manifest'), $load->($manifest, 'current manifest')
	);
	my $var_changes = (defined($vars) && -f $vars) ? Genesis::change_counts(
		$load->($last_vars, 'last deployed vars file'), $load->($vars, 'current vars file')
	) : undef;
	undef $var_changes if ($var_changes // '') eq 'no paths changed';

	if (!@changes && !defined($var_changes)) {
		info(
			"[[  - >>#G{no differences found between last deployed and current manifest or bosh variables.}"
		);
		return 1;
	}
	info(
		"[[  - >>#y{found differences between last deployed and current manifest at these paths:}\n\n%s\n",
		join("\n", map {"      $_"} @changes)
	) if @changes;
	info(
		"[[  - >>#y{found differences between last deployed and current bosh variables:} %s\n",
		$var_changes
	) if defined($var_changes);
	info(
		"[[  - >>#i{Values, and names the BOSH manifest schema does not own, are not shown, since the manifest ".
		"and variables hold the director's credentials.}"
	);
	warning(
		"\n#y{NOTE}: values from vault have been redacted, so changes to them are not listed."
	) if ($source // '') eq 'repository';
	return 1;
}

# }}}
sub _cleanup_and_bail {
	my $self = shift;
	$self->deployment_cache_cleanup;
	bail({offset => 1}, @_);
}

# }}}
# }}}

1;
# vim: set ts=2 sw=2 sts=2 noet foldmethod=marker foldlevel=1 nu
