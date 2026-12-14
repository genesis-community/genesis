package Genesis::Env::Deployment;
# Documentation available in Genesis/Env/Deployment.pod

use strict;
use warnings;
use 5.20.0;

use Genesis qw/
	bail debug bug trace
	unflatten flatten struct_lookup uniq compare_arrays
	absolute_path mkfile_or_fail slurp in_array
	EXODUS_TIME_FORMAT EXODUS_TIME_FORMAT_SHORT
/;
use Genesis::Term qw/wrap/;

use Archive::Tar;
use Digest::SHA qw/sha256_hex/;
use IO::Compress::Gzip qw/gzip $GzipError/;
use IO::Uncompress::Gunzip qw/gunzip $GunzipError/;
use JSON::PP qw/decode_json encode_json/;
use File::Basename qw/basename/;
use MIME::Base64 qw/encode_base64 decode_base64/;
use Time::Piece;

## Class Constants
use constant {
	action_succeeded   => 'success',
	action_failed      => 'failed',
	action_pending     => 'pending',
	action_post_failed => 'post-failed',
	action_assumed     => 'assumed',

	artifact_map_file  => '_artifact_map.json',
};

# Class Helper Functions
# is_a_successful_result - Check if the result is a successful deployment result {{{
sub is_a_successful_result {
	my ($result) = @_;
	return in_array($result, action_succeeded, action_post_failed);
}

# }}}
# is_a_failed_result - Check if the result is a failed deployment result {{{
sub is_a_failed_result {
	my ($result) = @_;
	return in_array($result, action_failed);
}

# }}}

### Class Methods
# new - create a new Genesis::Env::Deployment object based on the provided data {{{
sub new {
	my $class = shift;
	my $opts = (ref($_[0]) eq 'HASH') ? shift : {};
	my ($env, %data) = @_;

	# from_storage marks a record being READ BACK rather than one being
	# written now.  Stored records come from vault, may have been written
	# years ago by a Genesis that predates the current schema, and may have
	# been hand-edited.  That is untrusted input, not an invariant of this
	# code, so it is normalized and defaulted rather than fatal.  Records
	# being created keep the strict checks -- a field missing there is a
	# genuine bug in Genesis and must stay loud.
	my $from_storage = $opts->{from_storage} ? 1 : 0;

	# Validate that env is a Genesis::Env object
	bug("Expected Genesis::Env object, got %s", ref($env) || 'undefined')
		unless ref($env) && $env->isa('Genesis::Env');

	# Unflatten the data if it contains dot notation
	%data = %{unflatten(\%data)} if grep {$_ =~ /\./} keys %data;

	# Normalize the original flat, snake_cased audit format into the nested
	# one.  Note this is keyed on underscores, so the unflatten() above (which
	# only fires on dots) never touched it.
	my @synthesized = _normalize_legacy_fields(\%data);

	# Lets do some sanitizing before we validate the data for older dev versions
	if (my $state = delete($data{state})) {
		$data{action} = $state eq 'deployed' ? 'deploy' : 'terminate' unless defined($data{action});
		$data{result} = action_succeeded;
		$data{genesis_version} //= 'unknown';
		$data{kit} //= {
			id => 'unknown',
			name => 'unknown',
			version => 'unknown',
			is_dev => 0,
			features => [],
		};
		$data{user} //= {
			shell => 'unknown',
			repo  => 'unknown',
			vault => 'unknown',
		};
		$data{manifest} //= {
			type => 'unknown',
			sha2 => 'unknown',
		};
	}

	# Get the timestamp from the data if provided.
	my $timestamp = delete($data{timestamp});  # TODO: Should we default to current time?
	$timestamp //= _get_ts_string($data{completed}//Time::Piece->new);

	# The `// ''` below is load-bearing: without it a caller who omitted
	# `action` gets uninit warnings instead of the missing-field list.
	my @missing = grep { !exists $data{$_} } qw(
		action result genesis_version reason user
	);
	my $is_deploy = ($data{action} // '') eq 'deploy';
	push @missing, grep { !exists $data{$_} } qw(
		kit manifest
	) if $is_deploy;

	# Kit and user are hashrefs with their own required fields
	push @missing, map { "kit.$_" } grep {ref($data{kit}) eq 'HASH' && !exists $data{kit}{$_}} qw(
		id name version is_dev features
	) if $is_deploy;
	push @missing, map { "user.$_" } grep {ref($data{user}) eq 'HASH' && !exists $data{user}{$_}} qw(
		shell
	);
	push @missing, map { "manifest.$_" } grep {ref($data{manifest}) eq 'HASH' && !exists $data{manifest}{$_}} qw(
		type sha2
	) if $is_deploy;

	# TODO: Should we validate against unknown fields, or just allow them?

	if (@missing) {
		bug(
			"Missing required fields for $timestamp deployment audit: " . join(', ', @missing)
		) unless $from_storage;

		# Stored record in a shape we don't recognize.  Fill what we can and
		# carry on: this describes a deployment that already happened, and
		# failing here would take down the deployment happening now.
		trace(
			"Deployment audit %s is missing %s; substituting 'unknown'",
			$timestamp, join(', ', @missing)
		);
		push @synthesized, @missing;
		_apply_unknown_defaults(\%data, \@missing);
	}

	# Validate the action and result fields
	my @valid_actions = qw(deploy terminate);
	my @valid_results = (
		action_succeeded, action_failed, action_pending, action_post_failed, action_assumed
	);
	unless (grep { $_ eq ($data{action} // '') } @valid_actions) {
		bug(
			"Invalid action '%s' for deployment audit - must be one of: %s",
			$data{action}, join(', ', @valid_actions)
		) unless $from_storage;
		trace(
			"Deployment audit %s has unrecognized action '%s'; assuming 'deploy'",
			$timestamp, $data{action} // '(none)'
		);
		push @synthesized, 'action';
		$data{action} = 'deploy';
	}

	unless (grep { $_ eq ($data{result} // '') } @valid_results) {
		bug(
			"Invalid result '%s' for deployment audit - must be one of: %s",
			$data{result},
			join(', ', @valid_results)
		) unless $from_storage;
		trace(
			"Deployment audit %s has unrecognized result '%s'; assuming '%s'",
			$timestamp, $data{result} // '(none)', action_assumed
		);
		push @synthesized, 'result';
		$data{result} = action_assumed;
	}

	# TDB: Should we automate the inclusion of derivable missing fields?

	my $artifact_defn = undef;
	if (my $artifacts = delete($data{artifacts})) {
		# Chunked storage: write side splits a large blob across
		# numbered vault keys (artifacts.0, artifacts.1, ...).  On read,
		# the vault round-trip surfaces those keys as an array ref
		# (or stays a scalar for older single-blob deployments).
		# Normalise by concatenating array chunks back into the
		# original single base64-gzipped string.
		if (ref($artifacts) eq 'ARRAY') {
			$artifacts = join('', @$artifacts);
		}

		if (ref($artifacts) eq 'HASH') {
			$artifact_defn = {
				format => 'local-file-hash',
				data => $artifacts,
			}
		} elsif (ref($artifacts) eq '' && _is_base64_gzipped($artifacts)) {
			$artifact_defn = {
				format => 'b64-gzipped',
				data => $artifacts,
			}
		} else {
			# TODO: Support an uncompressed raw artifact format - some
			# organizations don't allow compressed or base64-encoded
			# contents in their vault for auditability / security
			# reasons, so the operator may need to opt out of the
			# default b64-gzipped storage in favor of raw YAML stored
			# verbatim (also chunked across artifacts.<i> keys to
			# respect the per-secret size cap).
			bug("Invalid artifacts format - must be a hashref, arrayref, or base64 gzipped string");
		}
	}

	# Convert the timestamps into Time::Piece objects
	$data{started} = Time::Piece->strptime($data{started},EXODUS_TIME_FORMAT)
		if $data{started} && ref($data{started}) ne 'Time::Piece';
	$data{completed} = Time::Piece->strptime($data{completed},EXODUS_TIME_FORMAT)
		if $data{completed} && ref($data{completed}) ne 'Time::Piece';

	unless (defined($timestamp)) {
		my $ts = $data{completed} // $data{started} // Time::Piece->new;
		$timestamp = $ts->strftime(EXODUS_TIME_FORMAT_SHORT) if ref($ts) eq 'Time::Piece';
	}

	my %seen;
	my @unique_synthesized = grep { !$seen{$_}++ } @synthesized;

	return bless {
		env => $env,
		timestamp => $timestamp,
		data => {%data},
		artifacts => $artifact_defn,
		synthesized => \@unique_synthesized,
	}, $class;
}

# }}}
# _normalize_legacy_fields - fold the flat audit format into the nested one {{{
sub _normalize_legacy_fields {
	my ($data) = @_;
	my @synthesized;

	if (!exists $data->{kit} && grep { exists $data->{$_} } qw(kit_id kit_name kit_version kit_is_dev kit_features)) {
		$data->{kit} = {
			id       => $data->{kit_id} // 'unknown',
			name     => $data->{kit_name} // 'unknown',
			version  => $data->{kit_version} // 'unknown',
			is_dev   => delete($data->{kit_is_dev}) ? JSON::PP::true : JSON::PP::false,
			features => delete($data->{kit_features}) // delete($data->{features}) // '',
		};
		delete @{$data}{qw(kit_id kit_name kit_version)};
		push @synthesized, 'kit';
	}

	if (!exists $data->{manifest} && grep { exists $data->{$_} } qw(manifest_type manifest_sha2 manifest_sha1)) {
		my $sha1 = delete $data->{manifest_sha1};
		$data->{manifest} = {
			type => delete($data->{manifest_type}) // 'unknown',
			sha2 => delete($data->{manifest_sha2}) // $sha1 // 'unknown',
			# Legacy records stored a SHA-1 under the sha2 name; record which
			# it really is so callers do not compare across digest types.
			($sha1 ? (sha1 => $sha1, using_sha1 => 1) : ()),
		};
		push @synthesized, 'manifest';
	}

	if (!exists $data->{user} && exists $data->{deployer}) {
		$data->{user} = {shell => delete($data->{deployer}) // 'unknown'};
		push @synthesized, 'user';
	}

	return @synthesized;
}

# }}}
# _apply_unknown_defaults - fill required fields we could not recover {{{
sub _apply_unknown_defaults {
	my ($data, $missing) = @_;
	for my $field (@$missing) {
		next if exists $data->{$field};
		$data->{$field} =
			$field eq 'action'   ? 'deploy'
		: $field eq 'result'   ? action_assumed
		: $field eq 'user'     ? {shell => 'unknown'}
		: $field eq 'kit'      ? {
				id => 'unknown', name => 'unknown', version => 'unknown',
				is_dev => JSON::PP::false, features => '',
			}
		: $field eq 'manifest' ? {type => 'unknown', sha2 => 'unknown'}
		:                        'unknown';
	}
	return;
}

# }}}

### Instance Methods

# action - Return the action performed {{{
sub action {
	return $_[0]->{data}{action};
}

# }}}
# result - Return the result of the action {{{
sub result {
	return $_[0]->{data}{result};
}

# }}}
# succeeded - Return true if the deployment was successful {{{
sub succeeded {
	return is_a_successful_result($_[0]->{data}{result});
}

# }}}
# started - Return the started timestamp, optionally formatted {{{
sub started {
	my ($self, $strf_format) = @_;
	return $self->{data}{started} unless $strf_format;
	return $self->{data}{started}->strftime($strf_format)
		if ref($self->{data}{started}) eq 'Time::Piece';
	bail(
		"Cannot format started timestamp '%s' - not a Time::Piece object",
		$self->{data}{started}
	)
}

# }}}
# completed - Return the completed timestamp, optionally formatted {{{
sub completed {
	my ($self, $strf_format) = @_;
	return $self->{data}{completed} unless $strf_format;
	return $self->{data}{completed}->strftime($strf_format)
		if ref($self->{data}{completed}) eq 'Time::Piece';
	bail(
		"Cannot format completed timestamp '%s' - not a Time::Piece object",
		$self->{data}{completed}
	)
}

# }}}
# duration - Return the duration of the deployment {{{
sub duration {
	my ($self) = @_;
	my ($completed, $started) = @{$self->{data}}{qw(completed started)};
	return undef unless ref($completed) eq 'Time::Piece'
	                  && ref($started)   eq 'Time::Piece';
	return $completed - $started;
}

# }}}
# reason - Return the reason for the deployment {{{
sub reason {
	return $_[0]->{data}{reason} // 'unknown';
}

# }}}
# has_reason - Return true if the deployment has a meaningful reason {{{
sub has_reason {
	my ($self) = @_;
	return 0 unless exists $self->{data}{reason} && defined $self->{data}{reason};
	return 0 if in_array($self->{data}{reason}, 'unknown', '<unspecified>', 'none', 'null');
	return 1;
}

# }}}
# has_error - Return true if the deployment has an error result {{{
sub has_error {
	my ($self) = @_;
	return !!$self->{data}{error};
}

# }}}
# error - Return the error message if the deployment has an error result {{{
sub error {
	my ($self) = @_;
	return $self->{data}{error} // '';
}

# }}}
# is_synthesized - true when values were filled in for this record {{{
#
# Set when a stored record arrived in a deprecated shape (or an unrecognized
# one) and Genesis supplied values to make it readable.  The record still
# describes a real deployment; some of what it reports is inferred rather
# than recorded.
sub is_synthesized {
	my ($self) = @_;
	return scalar(@{$self->{synthesized} // []}) ? 1 : 0;
}

# }}}
# synthesized_fields - which fields were filled in {{{
sub synthesized_fields {
	my ($self) = @_;
	return @{$self->{synthesized} // []};
}

# }}}
# lookup - Explicit method to access internal data fields {{{
sub lookup {
	my $self = shift;
	return scalar struct_lookup($self->{data}, @_);
}

# }}}
# timestamp - Return the timestamp for this deployment {{{
sub timestamp {
	return $_[0]->{timestamp};
}

# }}}
# sequence - Get the sequence number for this deployment {{{
sub sequence {
	return $_[0]->{data}{sequence};
}

# }}}
# user_description - Return a description of the user who performed the deployment {{{
sub user_description {
	my ($self) = @_;

	# Add in any known user roles from the users hash
	my $user_info = $self->{data}{user} // {};
	my @extra_roles = ();
	for my $role (grep {$_ ne 'shell'} keys %$user_info) {
		next unless $user_info->{$role} && $user_info->{$role} ne 'unknown';
		push @extra_roles, "$role: $user_info->{$role}";
	}

	my $shell = $user_info->{shell} // 'unknown';
	$shell =~ s/ \(tmux\(\d*\)[^\)]*\)//; # Remove tmux session info if present

	return sprintf(
		"%s%s",
		$shell,
		@extra_roles ? ' [' . join(', ', @extra_roles) . ']' : ''
	);
}

# }}}
# user role colour map - per-role colours and their display order {{{
our $user_color_map = {
	shell => 'y',     # shell is sh-yell-ow
	repo  => 'r',     # repo is red
	vault => 'm',     # vault is violet (magenta)
	concourse => 'c', # concourse is cyan
	bosh => 'B',      # bosh is blue
};
our @sorted_roles = qw/shell bosh vault repo concourse/;

# }}}
# user_colorized_roles - Return a colorized string of user roles {{{
sub user_colorized_roles {
	my ($self) = @_;

	# Add in any known user roles from the users hash
	my $user_info = $self->{data}{user} // {};
	my @used_roles = grep {
		$user_info->{$_} && $user_info->{$_} ne 'unknown'
	} @sorted_roles;
	my @roles = map {
		sprintf(
			"#%s{%s}",
			$user_color_map->{$_} // 'y', # Default to yellow if not defined
			$user_info->{$_} =~ s/ \(tmux\(\d*\)[^\)]*\)//gr
		)
	}	@used_roles;

	if (@roles) {
		my $role_str = join('|', @roles);
		return wantarray ? ($role_str, @used_roles) : $role_str;
	}
	return '#ki{unknown}';
}

# }}}
# user_colorized_legend - Return a colorized legend for the user roles {{{
sub user_colorized_legend {
	my (@roles) = @_;
	if (!@roles) {
		@roles = @sorted_roles;
	} else {
		my (undef, $common, $unknown) = compare_arrays(\@sorted_roles, \@roles);
		@roles = @$common;
	}
	# Return a colorized legend for the user roles
	return join(
		',',
		map {
			sprintf(
				"#%s{%s}",
				$user_color_map->{$_} // 'y', # Default to yellow if not defined
				$_,
			)
		} @roles
	);
}
# }}}

# env - Accessor for the environment {{{
sub env {
	return $_[0]->{env};
}
# }}}

# committed - true if the deployment has been committed to exodus {{{
sub committed {
	my ($self) = @_;
	return 0 unless $self->timestamp();
	my $result = eval {
		$self->env->vault->has(
			'deployments/' . $self->timestamp()
		);
	};
	if ($@) {
		debug("Could not check deployment commit status in vault: %s", $@);
		return 0;
	}
	return $result;
}

# }}}
# commit - Save the deployment audit to the environment {{{
sub commit {
	my ($self) = @_;

	bail(
		"Cannot commit a deployment that already exists!"
	) if $self->committed();

	# Get the deployment data
	my $data = $self->{data};

	# If not present, determine the started, completed, and timestamp values
	my $commit_time = Time::Piece->new;
	my $timestamp_time = $self->{timestamp}
		? Time::Piece->strptime($self->{timestamp}, EXODUS_TIME_FORMAT_SHORT)
		: $data->{completed} // $commit_time;
	$data->{completed} //= $timestamp_time;
	$data->{started} //= $timestamp_time;

	# Process the artifacts.  Chunk the encoded blob across multiple
	# `artifacts[N]` vault keys so that each individual JSON string
	# value sent to Vault stays under the per-string limit
	# (`max_json_string_value_length` on Vault 1.21+ listener config;
	# compiled-in default 1 MiB).  See Service::Vault::max_json_string_value_length
	# for the source; we apply a small headroom for the `artifacts[N]=`
	# key prefix and JSON envelope overhead per value.
	my $artifacts = $self->{artifacts};
	my $deployment_time = $self->timestamp();
	my @chunk_files;
	if ($artifacts) {
		# 1. Resolve the encoded blob - either supplied directly or
		#    built from a local-file-hash of input artifacts.
		my $blob;
		if ($artifacts->{format} eq 'b64-gzipped') {
			$blob = $artifacts->{data};
		} elsif ($artifacts->{format} eq 'local-file-hash') {
			my $tmp = $self->env->workpath("artifacts-$deployment_time.tgz.b64");
			my $built = eval {
				$self->_build_artifacts_file($tmp, %{$artifacts->{data}});
			};
			if ($@) {
				unlink $tmp if -f $tmp;
				die $@;  # Re-throw after cleanup
			}
			# Read back the encoded contents for chunking, then drop
			# the intermediate file.  A terminate that left no files has
			# nothing to read back, and its record carries no artifacts.
			if ($built) {
				open my $fh, '<', $tmp or bail("Could not read %s: %s", $tmp, $!);
				local $/;
				$blob = <$fh>;
				close $fh;
				unlink $tmp;
			}
		}

		# 2. Chunk the blob into per-key files.  Each chunk lands as a
		#    separate file referenced via safe's `key@file` notation;
		#    on the read side the array reassembles by concatenation
		#    (see Deployment->new artifact normalisation).
		#    Headroom: subtract 2 KiB from the per-string limit to
		#    cover the `artifacts[N]=` key prefix and JSON envelope
		#    overhead per value.
		if (defined($blob) && length($blob)) {
			my $max = $self->env->vault->max_json_string_value_length;
			my $chunk_size = $max - 2048;
			$chunk_size = 1 if $chunk_size < 1;
			my $blob_len = length($blob);
			for (my $offset = 0; $offset < $blob_len; $offset += $chunk_size) {
				my $idx = scalar @chunk_files;
				my $f = $self->env->workpath("artifacts-$deployment_time.chunk-$idx");
				mkfile_or_fail($f, substr($blob, $offset, $chunk_size));
				push @chunk_files, $f;
			}
		}
	}

	# Create the deployment audit
	my $deployment_data = flatten({
		$self->{data}->%*,
		sequence => $self->env->deployments->next_sequence_number(),
		timestamp => _get_ts_string($timestamp_time),
	});

	# Convert the timestamps into EXODUS_TIME_FORMAT strings if they are Time::Piece objects
	$deployment_data->{started} = $deployment_data->{started}->strftime(EXODUS_TIME_FORMAT)
		if ref($deployment_data->{started}) eq 'Time::Piece';
	$deployment_data->{completed} = $deployment_data->{completed}->strftime(EXODUS_TIME_FORMAT)
		if ref($deployment_data->{completed}) eq 'Time::Piece';

	# Store the deployment audit.  Each chunk is its own indexed key, so the
	# round-trip on read becomes an array ref (handled by Deployment->new
	# normalisation).
	my $written = eval {
		$self->env->vault->authenticate->set_with_files(
			$self->env->exodus_base . '/deployments/' . $deployment_data->{timestamp},
			{__flattened__ => 1, %$deployment_data},
			{map {("artifacts[$_]" => $chunk_files[$_])} 0 .. $#chunk_files},
		);
		1;
	};
	my $failed = $@;
	$self->env->deployments->reset; # FIXME: This should be more surgical.
	unlink @chunk_files;
	# What safe said of the write stays with the error, as its detail.
	bail("Failed to set deployment audit data in exodus: %s", $failed) unless $written;
	return 1;
}

# }}}
# artifact_types - Return the list of artifact types for this deployment {{{
sub artifact_types {
	my ($self) = @_;
	return () unless $self->{artifacts};
	my $artifact_map = $self->_artifact_map();
	my @types = sort keys %$artifact_map;
	return @types;
}

# }}}
# artifact_filenames - Return the list of artifact filenames for this deployment {{{
sub artifact_filenames {
	my ($self) = @_;
	# Return the list of artifact filenames for this deployment
	return () unless $self->{artifacts};
	my $artifact_map = $self->_artifact_map();
	my @filenames = sort values %$artifact_map;
	return @filenames;
}

# }}}
# has_artifact - Return true if this deployment carries the named artifact {{{
sub has_artifact {
	my ($self, $artifact) = @_;

	bug("Artifact name is required") unless defined($artifact) && length($artifact);
	return 0 unless $self->{artifacts};
	return 1 if $self->_is_artifact_type($artifact);
	return 1 if $self->_is_artifact_filename($artifact);
	return 0;
}

# }}}
# artifact - return the contents of a specific artifact by type or filename {{{
sub artifact {
	my ($self, $artifact) = @_;

	bail("Artifact name is required") unless $artifact;
	my $artifact_hash = $self->artifacts($artifact);

	bail(
		"artifact '$artifact' not found in deployment"
	) unless ref($artifact_hash) eq 'HASH' && exists $artifact_hash->{$artifact};
	return $artifact_hash->{$artifact};
}

# }}}
# artifacts - Get the artifacts contents for one or more artifacts (default is all) {{{
sub artifacts {
	my ($self, @artifacts) = @_;

	# Make sure we have artifacts
	return {} unless $self->{artifacts};

	my $contents = $self->_get_artifact_hash(@artifacts);
	return $contents;
}

# }}}
# details_for_artifacts - Get the details for one or more artifacts (default is all) {{{
sub details_for_artifacts {
	my ($self, @artifacts) = @_;

	# If no artifacts are specified, return all available artifacts by type
	@artifacts = sort $self->artifact_types() unless @artifacts;

	my @details = ();
	my $artifacts_hash = $self->_get_artifact_hash(@artifacts);

	for my $artifact (@artifacts) {
		my $content = $artifacts_hash->{$artifact}//'';

		my $type = $self->_get_artifact_type($artifact);
		my $filename = $self->_get_artifact_filename($artifact);
		my $size = length($content);

		push @details, {
			type => $type,
			filename => $filename,
			sha2 => $size ? sha256_hex($content) : undef,
			size => $size,
			content => $content,
		};
	}

	return wantarray ? @details : \@details;
}

# }}}
# extract_artifacts_to - Extract the artifacts from the deployment to the given path {{{
sub extract_artifacts_to {
	my ($self, $path, @artifacts) = @_;

	# If path is not absolute, make it relative to the directory the user called genesis from
	my $target_path = absolute_path($path, $ENV{GENESIS_CALLER_DIR});
	bail(
		"Path #B{%s} is not a directory", $target_path
	) unless -d $target_path;

	# No artifacts to extract
	if (!$self->{artifacts}) {
		debug("No artifacts available for deployment %s", $self->timestamp);
		return {};
	}

	my $artifacts_hash = $self->_get_artifact_hash(@artifacts);

	# Write each artifact to the specified path
	my %artifact_files = ();
	for my $artifact (keys %$artifacts_hash) {
		my $fileref = $self->_get_artifact_filename($artifact);
			# Artifact names cannot contain paths as they are committed with the basename of the file
		bail(
			"Invalid artifact filename '#B{%s}'%s - artifact names cannot contain path separators",
			$fileref,
			$artifact eq $fileref ? '' : " for artifact #M{$artifact}"
		) if $fileref =~ m{/};

		# Write the artifact to the file
		my $output_path = "$target_path/$fileref";
		mkfile_or_fail($output_path, 0644, $artifacts_hash->{$artifact});
		debug("Extracted artifact '%s' to %s", $artifact, $output_path);
		$artifact_files{$artifact} = $output_path;
	}

	return \%artifact_files;
}

# }}}

### Private Instance Methods

# _get_artifact_hash - Internal helper to get all artifacts as a hash {{{
sub _get_artifact_hash {
	my ($self, @artifacts) = @_;

	my %results = ();

	if (!@artifacts) {
		# If no artifacts are specified, return all available artifacts
		@artifacts = $self->artifact_types();
	} else {
		# Validate the requested artifacts
		my @invalid_artifacts;
		for my $ref (@artifacts) {
			next if $self->_is_artifact_type($ref);
			next if $self->_is_artifact_filename($ref);
			push @invalid_artifacts, $ref;
		}
		bail(
			"Invalid artifacts requested: %s",
			join(', ', @invalid_artifacts)
		) if @invalid_artifacts;
	}

	my $artifacts_map = $self->_artifact_map();
	if ($self->{artifacts}{format} eq 'local-file-hash') {
		# Handle local file hash format - this uses type as the key, but it doesn't
		# have a secrets.json file, but rather a secrets key that contains the vault paths
		my $requested_secrets = grep {$_ eq 'secrets'} @artifacts;
		my $requested_secrets_json = grep {$_ eq 'secrets.json'} @artifacts;

		# Process all non-secrets artifacts
		foreach my $artifact (grep {$_ !~ /^secrets(\.json)?$/} @artifacts) {

			my $key = $self->_get_artifact_type($artifact);
			my $fileref = $artifacts_map->{$key} // $artifact;
			my $file = $self->{artifacts}{data}{$key};
			bail("artifact '$artifact' file not found") unless $file && -f $file;
			$results{$artifact} = slurp($file);
		}

		# Handle secrets separately if needed
		if ($requested_secrets || $requested_secrets_json) {
			# Already validated that secrets is a valid artifact type
			my $contents = $self->_collect_secrets_from_paths(@{$self->{artifacts}{data}{secrets}});

			$results{'secrets'} = $contents if $requested_secrets;
			$results{'secrets.json'} = $contents if $requested_secrets_json;
		}

	}	elsif ($self->{artifacts}{format} eq 'b64-gzipped') {
		# Handle gzipped base64 format - this uses the filename as the key
		my $artifact_tarball = $self->_get_artifact_tarball();

		# Load each artifact
		foreach my $ref (@artifacts) {
			if ($self->{derived}{manifest} && $self->_get_artifact_type($ref) eq 'manifest') {
				$results{$ref} = $self->_pruned_from_unpruned(
					$artifact_tarball->get_content($artifacts_map->{unpruned})
					// bail("Failed to extract artifact 'unpruned' from archive")
				);
				next;
			}
			my $fileref = $artifacts_map->{$ref} // $ref;
			my $content = $artifact_tarball->get_content($fileref);
			bail("Failed to extract artifact '$ref' from archive") unless defined($content);
			$results{$ref} = $content;
		}
	}
	return \%results;
}

# }}}
# _build_artifacts_file - Build a tarball of deployment artifacts {{{
sub _build_artifacts_file {
	my ($self, $artifact_file, %artifacts) = @_;

	my $tar = Archive::Tar->new;

	# Secrets aren't a file, but a collection of vault paths, so we need to
	# handle them separately
	my $secrets = delete($artifacts{secrets});

	# Add in all the artifacts
	# TODO: Support directories or list of files so dev kits, or even the whole deployment repo can be included
	for my $artifact (keys %artifacts) {
		next unless $artifacts{$artifact} && -f $artifacts{$artifact};
		# Use the basename so when it is extracted, it matches the original file name
		$tar->add_data(basename($artifacts{$artifact}), slurp($artifacts{$artifact}));
	}

	# Add in the artifact map, of what the archive holds: a manifest the
	# record answers for by pruning is no file in it.
	my $artifact_map = $self->_stored_artifact_map();
	$tar->add_data(
		artifact_map_file,
		encode_json($artifact_map)
	) if $artifact_map && keys %$artifact_map;

	# Add in all secrets used by the manifest
	$tar->add_data(
		'secrets.json',
		$self->_collect_secrets_from_paths(@$secrets)
	)	if (defined $secrets && ref($secrets) eq 'ARRAY');

	# A terminate writes no log, and a director environment has no state
	# file, so a terminate may have nothing to archive, and its record is
	# written without an archive.  A deploy always leaves files, so one that
	# archives nothing is an error.
	unless (scalar $tar->list_files()) {
		return 0 if ($self->action // '') eq 'terminate';
		bail("No artifacts to archive -- all artifact files were missing or empty");
	}

	# Compress and base64 encode the artifacts into a tarball
	my $compressed_data;
	open(my $data_fh, '>', \$compressed_data);
	$tar->write(IO::Compress::Gzip->new($data_fh, Level => 9, Append => 0, AutoClose => 1))
		or bail("Failed to compress manifest artifacts");

	my $encoded_artifacts = encode_base64($compressed_data);
	mkfile_or_fail($artifact_file, $encoded_artifacts);

	return 1;
}

# }}}
# _collect_secrets_from_paths - Collect secrets from vault paths {{{
sub _collect_secrets_from_paths {
	my ($self, @paths) = @_;

	# We cannot use vault export because it gets EVERYTHING under that path,
	# including subpaths, which we don't want.  We need to step through each
	# path and collect the secrets individually.

	my $struct = {};
	for my $path (@paths) {
		bail("Invalid vault path in secrets list: empty or undefined")
			unless defined($path) && length($path);
		bail("Malformed vault path '%s' in secrets list", $path)
			if $path =~ m{^:};
		bail("Malformed vault path '%s' in secrets list", $path)
			if $path =~ m{:$};
		# Check if we want a path:key or a path
		my ($p,$key) = $path =~ m{^(.+?)(?::([^/]+))?$};
		bail("Malformed vault path '%s' in secrets list", $path)
			unless defined($p) && length($p);

		#my $struct_key = $p =~ s{^/}{.}; -- in case we want to have a deep structure
		if ($key) {
			# Get the value at the path and key
			$struct->{"$p.$key"} = $self->env->vault->get($p, $key, {redact => 1});
		} else {
			# Get the value at the path
			$struct->{$p} = $self->env->vault->get_path($p, {redact => 1});
		}
	}

	my $secrets = encode_json(unflatten($struct));
	return $secrets // '{}'; # Return empty JSON object if no secrets found
}

# }}}
# _get_artifact_tarball - Get the artifact tarball for this deployment {{{
sub _get_artifact_tarball {
	my ($self) = @_;

	return $self->{__tarball} if $self->{__tarball};

	bug(
		"Cannot get artifact tarball for deployment without compressed artifacts"
	) unless $self->{artifacts} && $self->{artifacts}{format} eq 'b64-gzipped';

	my $artifacts_data = $self->{artifacts}{data};
	my $tar = Archive::Tar->new;
	my $compressed_data = decode_base64($artifacts_data);
	$tar->read(IO::Uncompress::Gunzip->new(\$compressed_data))
		or bail("Failed to decompress manifest artifacts");

	return $self->{__tarball} = $tar;
}

# }}}
# _artifact_map - return the artifact map for this deployment {{{
#
# A record keeps the unpruned manifest and not the pruned one, which is the
# unpruned one less the prunable keys, so the pruned one is listed where the
# record holds the unpruned one and stores no pruned one.
sub _artifact_map {
	my ($self) = @_;
	return undef unless $self->{artifacts};
	return $self->{artifacts}{map} if $self->{artifacts}{map};
	my $map = $self->_stored_artifact_map;
	if (!exists $map->{manifest} && exists $map->{unpruned}) {
		$map->{manifest} = $self->env->name.'.yml';
		$self->{derived}{manifest} = 1;
	}
	return $self->{artifacts}{map} = $map;
}

# }}}
# _pruned_from_unpruned - the pruned manifest, made from the unpruned one as a deploy makes it {{{
sub _pruned_from_unpruned {
	my ($self, $unpruned) = @_;
	my $in  = $self->env->workpath('archived-unpruned-'.$self->timestamp.'.yml');
	my $out = $self->env->workpath('archived-pruned-'.$self->timestamp.'.yml');
	mkfile_or_fail($in, 0600, $unpruned);
	# The same command, to a file, as the deploy's own prune, so the result
	# is the bytes the deploy sent: the record's checksum of them holds.
	# What spruce says is concealed, the manifest holding the deployment's
	# values.
	my (undef, $rc) = Genesis::run(
		{output => 'conceal', stderr => 0},
		'fin="$1";fout="$2"; shift 2; spruce merge --skip-eval "$@" "$fin" > "$fout"',
		$in, $out, map {('--prune', $_)} $self->env->prunable_keys
	);
	my $pruned = $rc ? undef : slurp($out);
	unlink $in, $out;
	bail(
		"Could not make the pruned manifest of deployment %s from its unpruned manifest",
		$self->timestamp
	) unless defined $pruned;
	return $pruned;
}

# }}}
# _stored_artifact_map - the artifacts the record itself stores, by type {{{
sub _stored_artifact_map {
	my ($self) = @_;

	my %artifact_map = ();
	if ($self->{artifacts}{format} eq 'local-file-hash') {
		# If the artifacts are a local file hash, let's build a map from the hash
		%artifact_map = map {
			$_ => basename($self->{artifacts}{data}{$_})
		} grep { # Only include files that exist
			$self->{artifacts}{data}{$_} && -f $self->{artifacts}{data}{$_}
		} grep {$_ ne 'secrets'} keys %{$self->{artifacts}{data}};
		if (exists $self->{artifacts}{data}{secrets}) {
			# Add 'secrets.json' if 'secrets' is available
			$artifact_map{secrets} = 'secrets.json'; # FIXME: Shouldn't be hardcoded
		}
	} elsif ($self->{artifacts}{format} eq 'b64-gzipped') {
		# If the artifacts are gzipped base64, we need to extract the artifact map from the tarball
		my $artifact_tarball = $self->_get_artifact_tarball();
		if ($artifact_tarball->contains_file(artifact_map_file)) {
			my $artifact_map_content = $artifact_tarball->get_content(artifact_map_file);
			# RISK: This will fail if the artifact map is not valid JSON
			# FIXME: Do we need to filter out any files that don't exist?
			return decode_json($artifact_map_content)
				if $artifact_map_content;
		}
		# Tarball does not contain an artifact map, so we need to build it
		my $env_name = $self->env->name;
		my $artifact_regex_map = {
			log       => qr/^${env_name}-output\.log$/,
			secrets   => qr/^secrets\.json$/,
			vars      => qr/^${env_name}\.vars$/,
			state     => qr/^${env_name}-state\.(json|yml)$/,
			store     => qr/^${env_name}-store\.(json|yml)$/,
			unpruned  => qr/^${env_name}-unpruned\.yml$/,
			redacted  => qr/^${env_name}-redacted\.yml$/,
			redacted_vars => qr/^${env_name}-redacted\.vars$/,
			manifest  => qr/^${env_name}\.yml$/
		};
		my @tarball_files = $artifact_tarball->list_files();
		for my $filename (grep {$_ ne artifact_map_file} @tarball_files) {
			my $matched = 0;
			for my $key (keys %$artifact_regex_map) {
				if ($filename =~ $artifact_regex_map->{$key}) {
					$artifact_map{$key} = $filename;
					$matched = 1;
					last;
				}
			}
			# If we didn't find a match, use the filename as the key
			if (!$matched) {
				$artifact_map{$filename} = $filename;
			}
		}
	}
	return \%artifact_map;
}

# }}}
# _is_artifact_type - Check if the given artifact is a type {{{
sub _is_artifact_type {
	my ($self, $ref) = @_;
	return exists $self->_artifact_map->{$ref} ? 1 : 0;
}

# }}}
# _is_artifact_filename - Check if the given artifact is a filename {{{
sub _is_artifact_filename {
	my ($self, $ref) = @_;
	return (grep {$_ eq $ref} values $self->_artifact_map->%*) ? 1 : 0;
}

# }}}
# _get_artifact_type - Get the artifact type for the given reference {{{
sub _get_artifact_type {
	my ($self, $ref) = @_;
	# Get the artifact type for the given reference
	my $artifact_map = $self->_artifact_map();
	return $ref if exists $artifact_map->{$ref};
	return (grep {$artifact_map->{$_} eq $ref} keys %$artifact_map)[0];
}

# }}}
# _get_artifact_filename - Get the artifact filename for the given reference {{{
sub _get_artifact_filename {
	my ($self, $ref) = @_;
	# Get the artifact filename for the given reference
	my $artifact_map = $self->_artifact_map();
	return $artifact_map->{$ref} if exists $artifact_map->{$ref};
	return (grep {$_ eq $ref} values %$artifact_map)[0];
}

# }}}
# _is_base64_gzipped - Determines if a string is base64-encoded gzipped data {{{
sub _is_base64_gzipped {
	my ($base64_data) = @_;

	# Ensure we have data and it looks like base64
	return 0 unless $base64_data && length($base64_data) >= 12;

	# Check if the string is base64-encoded
	my $snippet = substr($base64_data, 0, 12);
	return 0 unless $snippet =~ /^[A-Za-z0-9+\/=]+$/;

	# Decode the first few characters and check for gzip magic number
	my $decoded = decode_base64($snippet);
	return $decoded =~ /^\x1F\x8B/;
}

# }}}
# _get_ts_string - Make a timestamp string from a Time::Piece object or a string {{{
sub _get_ts_string {
	my ($ts) = @_;
	$ts = shift if ref($ts) eq 'Genesis::Env::Deployment';

	$ts //= Time::Piece->new;  # Default to current time if not provided
	return $ts->strftime(EXODUS_TIME_FORMAT_SHORT) if ref($ts) eq 'Time::Piece';
	return (
		$ts =~ s/[Z ]?[+-]0000$//r =~ s/[^0-9]+//gr
	) if $ts =~ /^\d{4}-?\d{2}-?\d{2}[T ]?\d{2}:?\d{2}:?\d{2}([Z ]?[+-]0000)?$/;
	# FIXME: Support non-UTC timestamps with timezone offsets?
	bail("Invalid timestamp format: $ts");
}

# }}}

1;
# vim: set ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1:
