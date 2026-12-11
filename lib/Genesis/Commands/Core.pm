package Genesis::Commands::Core;

use strict;
use warnings;

use Genesis;
use Genesis::Term;
use Genesis::UI;
use Genesis::Commands;
use Genesis::Exit qw/CONFIG/;
use Genesis::Top;
use JSON::PP qw/encode_json/;
use Scalar::Util ();
use POSIX qw/strftime mktime/;

# The first line of a user-level file this command makes where there was none.
use constant USER_CONFIG_HEADER =>
	'Your Genesis configuration, first written by genesis config --globals.  '.
	'It is yours to edit, and that command keeps your comments.';

sub config {
	my (@keys) = @_;

	my ($pairs, $from_files, $removals) =
		@{get_options()}{qw/set set-from-file unset/};
	my $writing = ($pairs || $from_files || $removals) ? 1 : 0;

	# The user-level file, which needs no repository to stand in (D181).
	my $globals = get_options->{globals} ? 1 : 0;
	my $top     = $globals ? undef : Genesis::Top->new('.', no_vault => 1, repair_config => 1);
	my $reading = $globals ? $Genesis::RC : $top->config;


	# Keys only: a value may hold '=', and pairs arrive flat, key first.
	my @eq = grep {$_ % 2 == 0 && $pairs->[$_] =~ /=/} 0..$#{$pairs || []};
	command_usage(1, sprintf(
		"#C{--set} takes the key and the value as two arguments: #C{--set %s %s}",
		split(/=/, $pairs->[$eq[0]], 2)
	)) if @eq;

	command_usage(1, "Reading and writing cannot be combined in one run")
		if $writing && @keys;
	command_usage(1, "Only one key can be read at a time")
		if @keys > 1;

	if ($writing) {
		my $config = $reading;

		# Arity of 2 per occurrence, so the pairs arrive flat and even.
		my @pairs = (@{$pairs || []}, _pairs_from_files($config, $from_files));

		my @set_keys;
		for (my $i = 0; $i < @pairs; $i += 2) {
			push @set_keys, $pairs[$i];
		}
		my @contested;
		for my $unset (@{$removals || []}) {
			# Overlap is containment, not a shared prefix.
			push @contested, map {"$_ / $unset"}
				grep {$_ eq $unset || _contains($unset, $_) || _contains($_, $unset)}
				@set_keys;
		}
		bail(
			"Cannot set and unset overlapping keys in one run: %s",
			join(', ', map {"#Y{$_}"} @contested)
		) if @contested;

		# Twice around the rebuild, so every value meets the schema the run's
		# own version and provider type select; see the POD.  The user-level
		# schema is one schema, whatever the file says, so once is enough.
		_apply_pairs($config, \@pairs);
		unless ($globals) {
			$config->schema($top->_current_config_schema) if $config->schema;
			_apply_pairs($config, \@pairs);
		}

		# An absent key no schema declares is a typo or a key since retired.
		# Either way the file is already without it, so the run goes on.
		if (my @unknown = grep {
			$config->schema && !$config->schema_has($_) && !$config->has($_)
		} @{$removals || []}) {
			warning(
				"Nothing to unset for unknown configuration key%s: %s",
				(@unknown > 1 ? 's' : ''), join(', ', map {"#Y{$_}"} @unknown)
			);
		}
		my @present = grep {$config->has($_)} @{$removals || []};
		$config->clear($_) for @present;

		# A run that changed nothing writes nothing, the stamp included.
		return 0 unless @pairs || @present;

		if ($globals) {
			# Checked whole before anything is written, as the repository's is.
			$config->validate(Genesis::global_config_schema());
			if ($config->exists) {
				# The file is its owner's, comments and all, so it is changed
				# where it stands and never replaced (D182).
				bail(
					{exitcode => CONFIG},
					"Could not make that change to #C{%s} without rewriting the ".
					"file, which would drop its comments, so nothing was written.  ".
					"This is so for a list, for a value that is not one line, and ".
					"for a file written in YAML's flow style.  Edit it directly.",
					humanize_path($config->path)
				) unless $config->save_in_place(sets => \@pairs, unsets => $removals);
			} else {
				$config->header(USER_CONFIG_HEADER);
				$config->save;
			}
		} else {
			$top->_save_config;
		}
		return 0;
	}

	return output(to_yaml($reading->get_all)) unless @keys;

	my $key = $keys[0];
	unless ($reading->has($key)) {
		error("#Y{%s} is #Ki{(unset)}", $key);
		return 1;
	}

	my $value = $reading->get($key);
	output(
		Scalar::Util::blessed($value) && $value->isa('JSON::PP::Boolean')
			? ($value ? 'true' : 'false')
		: ref($value) ? to_yaml($value)
		: $value
	);
	return 0;
}

sub version {
	my @args = @_;

	# Argument shape: [env-name] [field ...]
	# The first positional, if it's NOT a known field, is treated as an
	# env name (matches the Genesis convention of env as positional 1).
	my @valid_args = qw(
		semver is_dev major minor patch rc is_rc
		build_epoch build_code build_date commit is_dirty
		feature_compatibility feature_compatibility_source
	);
	my %check_args;
	@check_args{@valid_args} = (1) x scalar(@valid_args);

	my $env_name;
	if (@args && !$check_args{$args[0]}) {
		$env_name = shift @args;
	}

	# Detect repo + (optional) env to compute feature_compatibility.
	my ($fc_level, $fc_source) = _detect_feature_compatibility($env_name);

	unless (scalar(keys %{get_options()}) || @args) {
		output "Genesis v$Genesis::VERSION$Genesis::BUILD"
			. _format_feature_level_tail($fc_level, $fc_source);
		exit 0;
	}

	if (@args) {
		my @bad_args = grep {! $check_args{$_}} @args;
		bail(
			"Invalid version field%s: %s",
			(scalar(@bad_args) > 1 ? 's' : ''),
			join(', ', @bad_args)
		)	if (@bad_args);
	}

	my %version;
	if ($Genesis::VERSION eq "(development)") {
		$version{semver} = "0.0.0-rc.0";
		$version{is_dev} = $JSON::PP::true;
	} else {
		$version{semver} = $Genesis::VERSION;
		$version{is_dev} = $JSON::PP::false;
	}

	$ENV{TZ} = get_real_local_timezone();
	POSIX::tzset();
	@version{qw[major minor patch rc]} = map {defined($_) ? $_+0 : $_} $version{semver} =~ m/^(\d+)\.(\d+)\.(\d+)(?:-rc(?:\.)?(\d+))?$/;
	$version{is_rc} = defined($version{rc}) ? $JSON::PP::true : $JSON::PP::false,
	my ($commit, $dirty, $Y, $M, $d, $h, $m, $s) = $Genesis::BUILD =~ m/\(([a-f0-9]+)(\+)?\) build (\d{4})(\d\d)(\d\d)\.(\d\d)(\d\d)(\d\d)$/;
	my $epoch = mktime($s||0,$m||0,$h||0, $d||1, ($M||1)-1, ($Y||1900)-1900,0,0,0) - mktime(0,0,0,1,0,70);
	@version{qw[build_epoch build_code build_date commit is_dirty]} = (
		$epoch,
		"$Y$M$d.$h$m$s",
		strftime("%Y-%b-%d %r %Z", localtime($epoch)),
		$commit,
		($dirty//'') eq '+' ? $JSON::PP::true : $JSON::PP::false,
	) if $Y;

	if (defined $fc_level) {
		$version{feature_compatibility}        = $fc_level;
		$version{feature_compatibility_source} = $fc_source;
	}

	if (get_options->{json}) {
		%version = %version{@args} if @args;
		output encode_json(\%version);
	} else {
		# A field with no value, such as the floor of a repository that
		# declares none, is an empty line.
		output ($_ =~ /^is_/ ? ($version{$_} ? 'true' : 'false') : $version{$_} // '')
			for (@args);
	}
	exit 0
}

sub ping {
	command_usage(1) if @_;
	print "PING!\n";
	exit 0
}

sub update {
	command_usage(1) if @_;

	require Service::Github;
	my $gh = Service::Github->new();

	my ($err,$label,@versions);
	if (get_options->{version}) {
		get_options->{version} =~ s/^v//;
		@versions = $gh->versions('genesis', version => get_options->{version});
		if (! @versions) {
			$err = csprintf("Genesis #C{v%s} does not exist", get_options->{version});
		} elsif (! $versions[0]->{url}) {
			$err = csprintf(
				"Genesis #C{v%s} found, but the executable is no longer available",
				get_options->{version}
			)
		} else {
			$label = csprintf("Version #C{v%s}",get_options->{version});
		}
	} else {
		@versions = grep {by_semver($_->{version}, $Genesis::VERSION) == 1} $gh->versions('genesis', include_prereleases => get_options->{pre});
		shift @versions while (@versions && ! defined($versions[0]->{url}));
		if (@versions) {
			$label = csprintf("A newer version (#C{v%s})", $versions[0]->{version});
		} elsif (get_options->{check}) {
			success({label => 'SUCCESS'},
				"\nYou are on the latest version of Genesis (currently #C{v%s}).\n",
				$Genesis::VERSION
			);
			exit 0
		} else {
			$err = csprintf(
				"No newer version of Genesis (currently #C{v%s}) is available",
				$Genesis::VERSION
			)
		}
	}

	if ($err) {
		if (get_options->{check}) {
			error "$err.\n";
			exit 1
		}
		bail "$err - cannot update.";
	}

	my $extra_versions = scalar(@versions)-1;
	my $summary = sprintf(
		"\n%s is available%s!\n\n",
		$label,
		($extra_versions > 0)
			? sprintf(" (with %d preceeding release%s)",$extra_versions, ($extra_versions > 2 ? 's' : ''))
			: ''
	);

	if (get_options->{details}) {
		for my $version (@versions) {
			my $c = ($version->{version} =~ /[\.-]rc[\.-]?(\d+)$/) ? "Y" : ($version->{prerelease} ? "y" : "G");
			my $d = "";
			if ($version->{date}) {
				$d = "Published ".$version->{date};
				$d .= " - \}#${c}i{Pre-release}#${c}\{" if $version->{prerelease};
				$d = " ($d)";
			}
			$summary .= sprintf("#%s{Release Notes for v%s%s}\n\n", $c, $version->{version}, $d);
			$summary .= render_markdown($version->{body});
		}
	}
	output $summary;
	exit 0 if get_options->{check};

	my $tmpdir = workdir();
	my $target = $ENV{GENESIS_CALLBACK_BIN};
	my $version = $versions[0]->{version};

	if (!get_options->{force}) {
		die_unless_controlling_terminal;
		my $overwrite = prompt_for_boolean(
			csprintf(
				"[AYour Genesis version is currently #C{v%s}, located at #M{%s}.\nDo you want to overwrite this file with #C{v%s}? [y|n]",
				$Genesis::VERSION, $target, $version
			),0);
		bail "Aborted!" unless $overwrite;
	}

	my (undef,undef,$file) = $gh->fetch_release('genesis',$version,$tmpdir);
	my (undef,undef,$fmode,undef,$fuid, $fgid) = stat($target);

	$fmode &= 0777; # Ignore setuid, setgid, sticky bits and file type

	if (-w $target && $fuid == $> && $fgid == $)) {
		copy_or_fail $file, $target;
		chmod_or_fail($fmode,$file);
	} else {
		mkfile_or_fail($tmpdir."/update_genesis", 0777, <<EOF);
#!/usr/bin/env bash
cp "$file" "$target"
chmod ${\(sprintf("%04o",$fmode))} "$target"
chown $fuid:$fgid "$target"
EOF
		my (undef,$rc) = run({output => 'reveal', stderr => '/dev/null'}, 'sudo','-n','true');
		warning( {label => "NOTICE"},
			"You will need to enter your password for sudo, as the Genesis ".
		  "executable is not in a location the current user has write-access to."
		) if ($rc);
		run({
			onfailure => "Could not overwrite existing Genesis with #C{v$version}",
			interactive =>1
		}, 'sudo', "$tmpdir/update_genesis");
	}

	# Clean up tempdir before exec-ing to another process (if safe)
	my @unexpected_contents = grep {
		$_ !~ /^(genesis|install_genesis)$/
	} lines(scalar(run({output => 'reveal'}, 'ls -1 "$1"',$tmpdir)));
	run({output => 'reveal'}, 'rm', '-rf', $tmpdir) unless scalar(@unexpected_contents);

	# Clean up before upgrading/downgrading
	delete(@ENV{'GENESIS_HOME','GENESIS_LIB','GENESIS_CALLBACK_BIN'});
	output "Verifying new version of Genesis...";
	exec {$target} $target, 'version';
}

sub hack {
	my ($cmd, @args) = @_;

	my ($top, $env);
	if (-d './.genesis/kits' || -d './dev') {
		require Genesis::Top;
		$top = Genesis::Top->new('.');
		if (-f $top->path($cmd =~ s/(.yml)?$/.yml/r)) {
			eval {$env = $top->load_env($cmd)};
			bail(
				"Attempted to load environment from #C{%s}, but encountered error: %s",
				$top->path($cmd.".yml"), $@
			) if $@;
			$cmd = shift @args;
		}
	}

	if (!$cmd || $cmd eq 'pry') {
		eval {require 'Pry.pm'};
		bail("Attempted to load Pry, but encountered error: %s", $@) if $@;
		Pry->pry;
		exit 0;
	}

	if ($cmd =~ /^(\$[^-]+)(->.*)?$/) {
		unshift @args, $2 if $2;
		my $obj = eval($1);
		if ($@) {
			bail("Attempted to evaluate Perl expression, but encountered error: %s", $@);
		}
		Genesis::dump_var({level => 'OUTPUT'}, result => $obj) unless @args;

		# Build the chain based on '(' opening arguments acceptance, ')' closing arguments acceptance, and '->' for chaining calls. First chain the -> is optional.
		unshift @args, '->' unless $args[0] && $args[0] =~ /^->/;
		my $method_name = undef;
		my @method_args = ();
		my $waiting_for = '-> operator';
		my $call_ready = 0;
		while (@args) {
			debug("Status - waiting_for: %s, call_ready: %s, method_name: %s, method_args: %s, object: %s",
				$waiting_for, $call_ready ? 'yes' : 'no', $method_name // 'undef', join(', ', @method_args), ref($obj) ? ref($obj) : $obj ? $obj : 'undef'
			);
			my ($closing, $calling, $arg, $opening, $next) = shift(@args) =~ /^(\))?(->)?(.+?)?(?:(\()|(->.*))?$/;
			debug(
				"Processing: closing=%s, calling=%s, arg=%s, opening=%s, next=%s",

				$closing ? 'yes' : 'no',
				$calling ? 'yes' : 'no',
				$arg // 'undef',
				$opening ? 'yes' : 'no',
				$next // 'undef'
			);
			unshift @args, $next if $next;
			debug("Args left: %s", join(', ', @args)) if @args;
			if ($closing) {
				unshift @args, ($calling//'').($arg//'').($opening//'') if $calling || $arg || $opening;
				bail(
					"Improperly formatted expression: no method specified for call",
				) unless $method_name;
				($calling, $arg, $opening) = (undef, undef, undef);
				$call_ready = 1;
			} elsif ($calling) {
				# TODO: support internal calls like $obj->method($top->method($arg));
				bail(
					"Improperly formatted expression: expecting a -> operator, but found '%s'",
					$arg
				) unless $waiting_for =~ /->/;
				$waiting_for = 'method';
			}
			if ($arg) {
				if ($waiting_for eq 'method') {
					# If we have an argument, we need to add it to the method arguments
					$method_name = $arg;
					$waiting_for = 'open parenthesis or -> operator';
				} elsif ($waiting_for eq 'arg') {
					push @method_args, $arg;
				} else {
					bail(
						"Improperly formatted expression: unexpected argument '%s' while waiting for %s",
						$arg, $waiting_for ? $waiting_for : 'nothing'
					);
				}
			}
			if ($opening) {
				bail(
					"Improperly formatted expression: unexpected opening parenthesis while waiting for %s",
					$waiting_for ? $waiting_for : 'nothing'
				) if ($waiting_for eq 'method');
				bail(
					"Improperly formatted expression: unexpected opening parenthesis while waiting for argument",
				) if ($waiting_for eq 'arg');
				$waiting_for = 'arg';
				$call_ready = 0;
			}
			$call_ready = 1 if ($waiting_for !~ /^(method|arg)$/) && (!@args || $args[0] =~ /^->/);
			if ($call_ready) {
				if ($method_name eq 'pry') {
					# If the method is 'pry', we want to enter a Pry session
					eval {require 'Pry.pm'};
					bail("Attempted to load Pry, but encountered error: %s", $@) if $@;
					notice('\n\nYou can access your result under $obj');
					Pry->pry;
					return 1;
				}
				notice("Calling method '%s' on %s with arguments: %s", $method_name, ref($obj)||$obj||'undef>', join(', ', @method_args));
				$obj = $obj->$method_name(@method_args);
				$waiting_for = '-> operator';
				$method_name = undef;
				$call_ready = 0;
			}
		}
		Genesis::dump_var({level => 'OUTPUT'}, result => $obj);
		return defined($obj)
	} else {
		# Move this into the upper conditional
		my ($module,$op,$cmd) = $cmd =~ /(.*)(::|->)([^:]*)$/;
		if ($module) {
			my $module_name = $module =~ s/::/\//gr;
			$module_name .= ".pm";
			require $module_name;
		}
		no strict 'refs';
		my $result = $op eq '::'
			? &{$module.'::'.$cmd}(@args)
			: $module->$cmd(@args);
		Genesis::dump_var({level => 'OUTPUT'}, result => $result);
		return 1
	}
}

# _detect_feature_compatibility - returns ($level, $source) for the current
# repo (and optional $env_name).  Returns (undef, undef) outside a repo,
# when nothing is declared, or when the env can't be loaded.
sub _pairs_from_files {
	my ($config, $from_files) = @_;
	my @pairs;

	my @args = @{$from_files || []};
	while (my ($key, $file) = splice(@args, 0, 2)) {
		bail("Cannot read #C{%s} for #Y{%s}: %s", $file, $key, $!)
			unless -f $file && -r _;
		my $content = slurp($file);

		my $spec = $config->schema ? $config->_schema_for_key($key) : undef;
		my $type = ref($spec) eq 'HASH' ? ($spec->{type} // '') : '';
		# custom_struct is a block like the rest of them.  What decides its
		# shape is declared rather than listed, but a file that fills it
		# still holds a structure and not a line of text.
		if ($type =~ /\b(?:hash|array|hasharray|custom_struct)\b/) {
			my ($parsed, $rc, $err) = load_yaml($content);
			bail(
				"Could not read #C{%s} as YAML for #Y{%s}:\n%s",
				$file, $key, $err
			) if $rc;
			push @pairs, $key, $parsed;
		} else {
			# One trailing newline is the editor's, not the value's.
			$content =~ s/\n\z//;
			push @pairs, $key, $content;
		}
	}
	return @pairs;
}

sub _apply_pairs {
	my ($config, $pairs) = @_;
	# Read by index rather than consumed, because the same list is written
	# twice, once on either side of the schema rebuild.
	for (my $i = 0; $i < @$pairs; $i += 2) {
		$config->set($pairs->[$i], $pairs->[$i + 1]);
	}
	return 1;
}

sub _contains {
	my ($ancestor, $key) = @_;
	# The separator may be a dot or an index, so 'ab' is not inside 'a'.
	return $key =~ /^\Q$ancestor\E[\.\[]/ ? 1 : 0;
}

sub _detect_feature_compatibility {
	my ($env_name) = @_;
	my ($fc_level, $fc_source);
	eval {
		require Genesis::Top;
		return unless Genesis::Top->is_repo('.');
		my $top = Genesis::Top->new('.');
		my $repo_min = $top->config->get('minimum_version', '') =~ s/^v//ri;
		if ($env_name) {
			my $env = $top->load_env($env_name);
			$fc_level  = $env->effective_minimum_version;
			$fc_source = $env->effective_minimum_version_source;
		} elsif ($repo_min) {
			$fc_level  = $repo_min;
			$fc_source = 'repository';
		}
	};
	# Treat the no-floor sentinel as "no opt-in".
	return (undef, undef)
		if !defined($fc_level) || $fc_level eq '0.0.0';
	return ($fc_level, $fc_source);
}

# _format_feature_level_tail - returns " (feature level: vX.Y.Z [source])"
# or '' when no level is supplied.  Used by the simple-line output of
# `genesis version`.
sub _format_feature_level_tail {
	my ($fc_level, $fc_source) = @_;
	return '' unless defined $fc_level;
	return sprintf(' (feature level: v%s [%s])', $fc_level, $fc_source);
}

1;
# vim: fdm=marker:foldlevel=0:noet
