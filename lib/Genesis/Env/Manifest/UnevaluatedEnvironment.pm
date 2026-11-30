package Genesis::Env::Manifest::UnevaluatedEnvironment;

use strict;
use warnings;

use base 'Genesis::Env::Manifest';

sub description { "Raw merged environment files only (no kit components) - spruce operators still in place" }

sub merge_exposure {'reveal'}

sub source_files {
	my $self = shift;
	return [
		$self->builder->environment_files(),
	]
}

# The environment's files are all this merge reads.
sub signature { $_[0]->env->signature }

sub merge_options {
	return {
		eval => 'no'
	}
}

sub merge_environment {
	return {
		REDACT => undef
	}
}

sub _merge {
	my $self = shift;
	my ($data, $file, $warnings, $errors) = $self->builder->merge(
		$self,
		$self->source_files,
		$self->merge_options,
		$self->merge_environment
	);

	# FIXME: Do something if there were errors or warnings...
	return ($data,$file);
}

1;
