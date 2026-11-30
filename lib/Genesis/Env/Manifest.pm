package Genesis::Env::Manifest;

use strict;
use warnings;

use base "Genesis::Base";

use Genesis;
use Genesis::Term;
use POSIX qw/strftime/;
use Digest::SHA qw/sha1_hex/;

# Constructors
sub new {
	my ($class, $builder, $subset) = @_;

	my $manifest = bless({
		builder => $builder,
		subset => $subset,
		file => undef,
		data => undef
	}, $class);

	my $cached_file = $manifest->_generate_file_name;
	if (-f $cached_file) {
		trace "Loading cached manifest file $cached_file";
		$manifest->set_file($cached_file);
	}
	$manifest;
}

# Instance Methods

sub builder {$_[0]->{builder}}
sub env     {$_[0]->{builder}->env}

sub type {
	my $self = shift;
	my $type = (ref($self)||$self) =~ s/.*::([^:]*)$/\l$1/r;
	$type =~ s/(?<=\w)([A-Z])/_\l$1/g;
	$type;
}
sub label {
	$_[0]->type =~ s/_/ /gr;
}

sub subset {
	$_[0]->{subset} // '';
}

sub redacted {
	bug("redacted: Not implemented for %s manifest types", $_[0]->label);
}

sub manifest_lookup_target {$_[0]}

sub merge_exposure {'conceal'}

sub data {
	return $_[0]->_memoize('data', sub {
		my $self = shift;
		if ($self->has_file) {
			trace "Loading prebuild %s manifest for %s", $self->type, $self->env->name;
			return $self->_load_file();
		}

		my ($data,$file) = ();
		if ($self->is_subset) {
			($data, $file) = $self->_get_subset('data');
		} else {
			($data, $file) = $self->_merge();
		}
		$self->set_file($file) if $file;
		return $data;
	});
}

sub file {
	return $_[0]->_memoize('file', sub {
		my $self = shift;
		return $self->_save_data_to_file($self->{data}) if ($self->has_data);

		my ($data,$file) = ();
		if ($self->is_subset) {
			($data, $file) = $self->_get_subset('file');
		} else {
			($data, $file) = $self->_merge();
		}
		$self->set_data($data) if $data;
		return $file;
	});
}


sub deployable {0}

sub has_data   {defined($_[0]->{data})}
sub has_file   {defined($_[0]->{file})}

sub set_data   {$_[0]->{data} = $_[1]}
sub set_file   {$_[0]->{file} = $_[1]}

sub write_to   {copy_or_fail($_[0]->file,$_[1])}
sub reset {
	my $self = shift;
	trace(
		"Resetting %s manifest to allow rebuild (data: %s, filename: %s, file: %s)",
		$self->label,
		$self->has_data ? 'yes' : 'no',
		-f $self->_generate_file_name ? 'yes' : 'no',
		$self->{file} ? 'yes' : 'no'
	);

	unlink $self->{file} if $self->{file} && -f $self->{file};
	$self->{data} = $self->{file} = undef;
	$self;
}

sub is_subset  {defined($_[0]->{subset})};

# subset_of - return a sibling subset manifest of the same parent type.
#
# Equivalent to asking the provider for `<type>(subset => $subset)`,
# but written as a method on the parent so callers can chain:
#
#   $mfp->cached_or_build(qw/unredacted deployment/)
#       ->subset_of('releases')
#       ->data;
#
# type() derives from the class name only, so calling this on a
# manifest that is itself a subset always rebases off the
# unsubsetted parent type -- never nests subsets.  The provider's
# `${type}_${subset}` cache key means a subset already built is
# returned directly.
sub subset_of {
	my ($self, $subset) = @_;
	bug("subset_of requires a subset name") unless defined $subset && length $subset;
	my $type = $self->type;
	return $self->builder->$type(subset => $subset);
}

sub notify {
	$_[0]->{notice} = $_[1]//sprintf(
		"generating #c{%s} manifest...",
		$_[0]->label
	);
}

sub dewrap {
	my $msg = shift;
	my $delabeled = $msg =~ s/\s*\[[0-9;]+m(\[[A-Z]+\])\[0m //r;
	my $label = $1;
	return $msg unless $label;
	my $indent = ' ' x (length($label) + 1);
	$delabeled =~ s/\n$indent/\n/gr =~ s/\s+\z//r;
}

sub validate {
	my $self = shift;
	eval {
		my $type = $self->type;
		$self->builder->$type->data;
	};
	my $err = $@;
	error(
		"Failed to build %s manifest:\n\n%s",
		$self->label, dewrap($err)
	) if $err;
	return $err ? 0 : 1;
}

sub has_notice {defined($_[0]->{notice})}
sub get_build_notice {$_[0]->{notice}}


# Helper methods
sub _load_file { load_yaml_file($_[0]->file) }
sub _save_data_to_file {
	my ($self) = @_;
	my $file = $self->{file}//$self->_generate_file_name();
	save_to_yaml_file($self->{data},$file);
	$file;
}

sub _generate_file_name {
	my ($self,$transient_flag) = @_;
	my $path = $self->env->workpath();
	my $type = $self->type;
	my $subset = $self->{subset} ? "-".$self->{subset} : '';
	my $transient = $transient_flag ? "transient-" : "";
	sprintf(
		"%s/%smanifest-%s-%s-%s%s.yml",
		$path,
		$transient,
		$self->env->name,
		$self->signature,
		$type,
		$subset
	);
}

# signature - what this manifest's merge reads, for its cached file's name {{{
#
# The default is for the types that merge the kit's files.  The blueprint
# picks those, local ops files among them, and only running it names them, so
# the kit's fingerprint and the checkout the files are read from are signed as
# well, and such a manifest is cached per checkout.  A type that reads the
# environment's files alone overrides this with the environment's signature.
sub signature {
	my ($self) = @_;
	my $env = $self->env;
	return substr(sha1_hex(join("\0",
		$env->signature,
		($env->has_kit ? $env->kit->fingerprint : ''),
		$env->path,
	)), 0, 12);
}
# }}}

sub get_vault_paths {
	shift->builder->vault_paths(@_);
}

sub _merge {bug "Expected %s to define private _merge method", ref($_[0])}

sub _get_subset {
	my ($self, $req) = @_;
	return $self->builder->get_subset(
		$self, $self->{subset}, $req
	);
}

1;
