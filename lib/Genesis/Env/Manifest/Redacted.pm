package Genesis::Env::Manifest::Redacted;

use strict;
use warnings;

use base 'Genesis::Env::Manifest';

sub description { "Full manifest with secrets redacted for safe viewing" }

sub merge_exposure {'reveal'}

sub source_files {
	my $self = shift;
	return [
		$self->builder->initiation_file(),
		$self->builder->kit_files(),
		$self->builder->cloud_config_files(optional => 0),
		$self->builder->environment_files(),
		$self->builder->conclusion_file()
	]
}

sub merge_options {
	return {}
}

sub merge_environment {
	return {
		%{$_[0]->builder->full_merge_env},
		%{$_[0]->env->vault->env},
		REDACT => "yes"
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
