#!perl
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use Test::Output;
use Test::Exit;

# Explicit import: Genesis exports its own workdir() which would otherwise
# clobber helper's.
use Genesis qw/mkdir_or_fail mkfile_or_fail slurp pushd popd run/;
use Genesis::Commands;
use Genesis::Exit;
use Genesis::Commands::Core;

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 999;

# Registers the commands and runs Genesis::Init, which prepare_command and
# the logger both depend on.
require './bin/genesis';

sub config_repo {
	my ($name, %opts) = @_;

	# Harness::GitEnv, so no inherited GIT_DIR aims this at another repository.
	scrub_git_env();

	my $dir = workdir($name);

	# A row that switches the provider type wants the gate off, because an
	# enabled pipeline under an automated provider also requires the clone
	# credential and the committer identity, which is a different subject.
	my $enabled = (exists $opts{enabled} ? $opts{enabled} : 1) ? 'true' : 'false';

	mkdir_or_fail("$dir/.genesis");
	mkfile_or_fail("$dir/.genesis/config", <<EOF);
---
creator_version: 3.2.0
deployment_type: test-kit
manifest_store: exodus
pipeline:
  enabled: $enabled
  provider:
    type: manual
secrets_provider:
  url: https://vault.example.com
version: 3
EOF

	# The enabled pipeline derives its remote and its repository from git, so
	# the fixture is a checkout with a GitHub remote rather than a bare
	# directory holding a configuration file.
	run({dir => $dir}, 'git', 'init', '-q');
	run({dir => $dir}, 'git', 'remote', 'add', 'origin',
		'https://github.com/genesis/test-kit-deployments.git');

	return $dir;
}

subtest 'config with no arguments dumps the repository configuration' => sub {
	plan tests => 1;

	pushd config_repo('config-dump');
	prepare_command('config');
	build_command_environment;
	my $out = stdout_from { Genesis::Commands::Core::config() };
	popd;

	like($out, qr/manifest_store:\s*exodus/,
		"dump reports the repository's manifest_store");
};

subtest 'config with one argument prints that value' => sub {
	plan tests => 1;

	pushd config_repo('config-get');
	prepare_command('config');
	build_command_environment;
	my $out = stdout_from { Genesis::Commands::Core::config('manifest_store') };
	popd;

	is($out, "exodus\n", "prints the bare scalar, without YAML framing");
};

subtest 'config resolves a dotted path' => sub {
	plan tests => 1;

	pushd config_repo('config-get-dotted');
	prepare_command('config');
	build_command_environment;
	my $out = stdout_from { Genesis::Commands::Core::config('pipeline.provider.type') };
	popd;

	is($out, "manual\n", "walks into nested keys");
};

subtest 'config prints a boolean as the file writes it (T368)' => sub {
	plan tests => 2;

	# A boolean is held as an object, and the read sent every reference to
	# YAML on its own, which refuses a document that is not a map.
	my %read;
	for my $enabled (1, 0) {
		my $dir = config_repo("config-get-boolean-$enabled", enabled => $enabled);
		pushd $dir;
		prepare_command('config', 'pipeline.enabled');
		build_command_environment;
		local $ENV{GENESIS_IGNORE_EVAL} = 1;
		my $out;
		$out = stdout_from { exit_code { Genesis::Commands::Core::config('pipeline.enabled') } };
		popd;
		$read{$enabled} = $out;
	}

	is($read{1}, "true\n",  'true prints as true');
	is($read{0}, "false\n", 'and false as false');
};

subtest 'config renders a non-scalar key as YAML' => sub {
	plan tests => 1;

	pushd config_repo('config-get-section');
	prepare_command('config');
	build_command_environment;
	my $out = stdout_from { Genesis::Commands::Core::config('pipeline') };
	popd;

	like($out, qr/^provider:\n(?:.*\n)*?\s+type:\s*manual$/m,
		"renders the section rather than stringifying the reference");
};

subtest 'config keeps values on stdout and messages off it' => sub {
	plan tests => 2;

	pushd config_repo('config-streams');
	prepare_command('config');
	build_command_environment;
	my ($out, $err) = output_from { Genesis::Commands::Core::config('manifest_store') };
	popd;

	is($out, "exodus\n", "the value goes to stdout");
	is($err, '', "nothing is written to stderr alongside it");
};

subtest 'config reports an unset key without pretending it is empty' => sub {
	plan tests => 3;

	pushd config_repo('config-unset');
	prepare_command('config');
	build_command_environment;
	my ($out, $err, $rc);
	($out, $err) = output_from { $rc = Genesis::Commands::Core::config('no_such_key') };
	popd;

	is($out, '', "prints nothing to stdout, so a script capturing it gets nothing");
	like($err, qr/\(unset\)/, "says the key is unset, on stderr");
	isnt($rc, 0, "exits non-zero so callers can branch on it");
};

subtest 'config --set persists a value' => sub {
	plan tests => 1;

	# Disabled, because an enabled pipeline requires the exodus store and
	# the row is about the write, not the pipeline.
	my $dir = config_repo('config-set', enabled => 0);
	pushd $dir;
	prepare_command('config', '--set', 'manifest_store', 'repository');
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	like(slurp("$dir/.genesis/config"), qr/manifest_store:\s*repository/,
		"writes the new value to .genesis/config");
};

# T509: updater_version says which Genesis last wrote the file, and genesis
# config wrote it without saying so.  The stamp was each writer's own to
# remember, and this one never did, so a repository edited through it for
# months still named the build that last changed its kit provider or vault.
subtest 'a config write records the Genesis that made it' => sub {
	plan tests => 5;

	local $Genesis::VERSION = '3.2.9';

	# A repository last written by an older Genesis.
	my $stamped = sub {
		my $dir = config_repo($_[0], enabled => 0);
		(my $body = slurp("$dir/.genesis/config")) =~ s/^version: 3$/updater_version: 3.1.0\nversion: 3/m;
		mkfile_or_fail("$dir/.genesis/config", $body);
		return $dir;
	};
	my $config = sub {
		my ($dir, @args) = @_;
		pushd $dir;
		prepare_command('config', @args);
		build_command_environment;
		my ($code) = run_config();
		popd;
		return $code;
	};

	my $set = $stamped->('config-stamp-set');
	$config->($set, '--set', 'manifest_store', 'repository');
	like(slurp("$set/.genesis/config"), qr/^updater_version: 3\.2\.9$/m,
		'--set records the running Genesis');

	my $unset = $stamped->('config-stamp-unset');
	$config->($unset, '--unset', 'manifest_store');
	like(slurp("$unset/.genesis/config"), qr/^updater_version: 3\.2\.9$/m,
		'--unset does too');

	# A refused run writes nothing, and the stamp is part of nothing.
	my $refused = $stamped->('config-stamp-refused');
	my $before  = slurp("$refused/.genesis/config");
	my $code    = $config->($refused, '--set', 'manifest_store', 'nowhere');
	isnt($code, 0, 'a value the schema refuses is refused');
	is(slurp("$refused/.genesis/config"), $before, 'and the file keeps the stamp it had');

	# A read is not a write.
	my $read = $stamped->('config-stamp-read');
	$config->($read, 'manifest_store');
	like(slurp("$read/.genesis/config"), qr/^updater_version: 3\.1\.0$/m,
		'and a read leaves the stamp alone');
};

subtest 'config --set version writes the number, as Genesis does' => sub {
	plan tests => 1;

	# T396: the schema types the version as the literal "3", so the text the
	# command line gave was written quoted, the one quoted scalar in the file.
	my $dir = config_repo('config-set-version');
	pushd $dir;
	prepare_command('config', '--set', 'version', '3');
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	like(slurp("$dir/.genesis/config"), qr/^version: 3$/m, 'version: 3, bare');
};

subtest 'config --set refuses a value the schema rejects' => sub {
	plan tests => 2;

	my $dir = config_repo('config-set-invalid');
	pushd $dir;
	prepare_command('config', '--set', 'manifest_store', 'nonsense');
	build_command_environment;
	# $@ has to be taken inside the block: popd runs before the assertions
	# and clears it.
	my $raised = '';
	my ($out, $err) = output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	like(slurp("$dir/.genesis/config"), qr/manifest_store:\s*exodus/,
		"leaves the original value on disk");
	like($err.$raised, qr/manifest_store/,
		"names the offending key");
};

subtest 'a save refused by a load check says nothing was written' => sub {
	plan tests => 6;

	# T403: the load's own checks named the file on disk as the bad one, and
	# never said the save wrote nothing, so a refused run read as a file the
	# operator had to repair by hand.
	# The gate's case needs an environment the manual provider refuses; the
	# store's must not have one, or the gate would refuse it first.
	my $gated = config_repo('config-save-refused-gate');
	mkfile_or_fail("$gated/qa.yml",
		"---\nkit: {name: dev, version: latest}\ngenesis:\n  env: qa\n  pipeline:\n    manual: true\n");
	for my $case (
		[$gated, ['--set', 'deployment_type', 'other-kit'], qr/genesis\.pipeline\.manual/, 'a refusal of the result'],
		[config_repo('config-save-refused-store'), ['--set', 'manifest_store', 'repository'],
			qr/manifest_store: repository/, 'a refusal in words of its own'],
	) {
		my ($dir, $argv, $names, $label) = @$case;
		my $before = slurp("$dir/.genesis/config");
		pushd $dir;
		prepare_command('config', @$argv);
		build_command_environment;
		my ($code, $err) = run_config();
		popd;
		$err =~ s/\s+/ /g;
		like($err, $names, "$label names what it refuses");
		like($err, qr/this run would write|Nothing was written/, 'and says the save wrote nothing');
		is(slurp("$dir/.genesis/config"), $before, 'which it did not');
	}
};

subtest 'config --unset removes a key' => sub {
	plan tests => 2;

	my $dir = config_repo('config-unset');
	pushd $dir;
	prepare_command('config', '--unset', 'manifest_store');
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	my $cfg = slurp("$dir/.genesis/config");
	unlike($cfg, qr/^manifest_store:/m, "the key is gone from the file");
	like($cfg, qr/^deployment_type:/m, "the rest of the config is left alone");
};

subtest 'config --unset removes several keys' => sub {
	plan tests => 3;

	my $dir = config_repo('config-unset-many');
	pushd $dir;
	prepare_command('config', '--unset', 'manifest_store', '--unset', 'pipeline.enabled');
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	my $cfg = slurp("$dir/.genesis/config");
	unlike($cfg, qr/^manifest_store:/m, "the first key is gone");
	unlike($cfg, qr/^\s+enabled:/m,     "the nested key is gone");
	like($cfg, qr/type:\s*manual/,      "its sibling is untouched");
};

subtest 'config mixes --set and --unset in one run' => sub {
	plan tests => 2;

	my $dir = config_repo('config-set-and-unset');
	pushd $dir;
	prepare_command('config', '--set', 'manifest_store', 'repository',
	                          '--unset', 'pipeline.enabled');
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	my $cfg = slurp("$dir/.genesis/config");
	like($cfg, qr/manifest_store:\s*repository/, "the set is applied");
	unlike($cfg, qr/^\s+enabled:/m,              "the unset is applied");
};

subtest 'config refuses to set and unset the same key' => sub {
	plan tests => 2;

	# Getopt::Long collects each option into its own list, so the order the
	# two were typed in cannot be recovered: '--set a 1 --unset a' and
	# '--unset a --set a 1' arrive identical.  Rather than pick one and be
	# wrong half the time, refuse the invocation.
	my $dir = config_repo('config-set-unset-clash');
	pushd $dir;
	prepare_command('config', '--set', 'manifest_store', 'repository',
	                          '--unset', 'manifest_store');
	build_command_environment;
	my $raised = '';
	my ($out, $err) = output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	like($err.$raised, qr/manifest_store/, "names the contested key");
	like(slurp("$dir/.genesis/config"), qr/manifest_store:\s*exodus/,
		"leaves the file exactly as it was");
};

subtest 'config will not read and write in the same run' => sub {
	plan tests => 2;

	# There is no sensible output contract for "print this and also change
	# that", and silently dropping the read is how the argument used to
	# disappear without comment.
	my $dir = config_repo('config-read-and-write');
	pushd $dir;
	prepare_command('config', 'deployment_type', '--set', 'manifest_store', 'repository');
	build_command_environment;
	output_from {
		exits_nonzero { Genesis::Commands::Core::config(get_args()) }
			"exits non-zero rather than picking one";
	};
	popd;

	like(slurp("$dir/.genesis/config"), qr/manifest_store:\s*exodus/,
		"and writes nothing");
};

subtest 'config will not read more than one key' => sub {
	plan tests => 1;

	my $dir = config_repo('config-multi-get');
	pushd $dir;
	prepare_command('config', 'manifest_store', 'deployment_type');
	build_command_environment;
	output_from {
		exits_nonzero { Genesis::Commands::Core::config(get_args()) }
			"exits non-zero rather than silently ignoring the rest";
	};
	popd;
};

subtest 'config --set key=value is refused, naming the two-argument form' => sub {
	plan tests => 6;

	# T391: --set takes the key and the value as two arguments, so key=value
	# took the next argument as its value, and was refused as a read and a
	# write in one run, or died on a key holding '='.
	my $dir = config_repo('config-set-equals');
	my $before = slurp("$dir/.genesis/config");
	for my $argv (['--set', 'version=3', '--set', 'pipeline.enabled=true'],
	              ['--set', 'version=3', 'pipeline.enabled']) {
		pushd $dir;
		prepare_command('config', @$argv);
		build_command_environment;
		# command_usage prints its sentence only outside a test run.
		my ($code, $err) = do {delete local $ENV{GENESIS_TESTING}; run_config()};
		popd;
		isnt($code, 0, "`config @$argv` is refused");
		like($err =~ s/\s+/ /gr, qr/--set version 3/, 'naming the form it takes');
		is(slurp("$dir/.genesis/config"), $before, 'and writes nothing');
	}
};

subtest 'config --unset accepts a key that is already unset' => sub {
	plan tests => 2;

	# Unset states a desired end state, and the end state is the same
	# whether or not the key happened to be there.
	my $dir = config_repo('config-unset-absent');
	pushd $dir;
	prepare_command('config', '--unset', 'kits_path');
	build_command_environment;
	my $raised = '';
	output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	is($raised, '', "does not complain about a key that was not set");
	like(slurp("$dir/.genesis/config"), qr/^deployment_type:/m,
		"leaves the rest of the config alone");
};

subtest 'config --unset names a key the schema does not know' => sub {
	plan tests => 2;

	# A key the file does not carry and no schema declares is a typo, or a
	# key since retired.  A presence check alone could never catch one,
	# because a typo is always absent, so the run says so by name; it is a
	# warning and not a refusal, the file being already without the key.  A
	# key the file does carry is removable, declared or not.
	my $dir = config_repo('config-unset-bogus');
	pushd $dir;
	prepare_command('config', '--unset', 'manifest_stroe');
	build_command_environment;
	my $raised = '';
	my ($out, $err) = output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	like($err.$raised, qr/manifest_stroe/, "names the key it does not recognise");
	like(slurp("$dir/.genesis/config"), qr/manifest_store:\s*exodus/,
		"writes nothing");
};

subtest 'config refuses to set inside a key it is unsetting' => sub {
	plan tests => 2;

	# Unsetting the parent removes what the set just wrote into, and which
	# of the two wins depends on an order that was not preserved.
	my $dir = config_repo('config-set-under-unset');
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.provider.type', 'concourse',
	                          '--unset', 'pipeline.provider');
	build_command_environment;
	my $raised = '';
	my ($out, $err) = output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	like($err.$raised, qr/pipeline\.provider/, "names the overlapping keys");
	like(slurp("$dir/.genesis/config"), qr/type:\s*manual/,
		"leaves the file as it was");
};

subtest 'config allows set and unset of unrelated nested keys' => sub {
	plan tests => 2;

	# A shared prefix is not an overlap: neither key contains the other.
	my $dir = config_repo('config-set-unset-siblings');
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.provider.type', 'concourse',
	                          '--unset', 'pipeline.enabled');
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	my $cfg = slurp("$dir/.genesis/config");
	like($cfg, qr/type:\s*concourse/, "the set is applied");
	unlike($cfg, qr/^\s+enabled:/m,   "the unset is applied");
};

subtest 'config --set-from-file reads a scalar, less one newline' => sub {
	plan tests => 1;

	# Disabled, for the reason 'config --set persists a value' gives.
	my $dir = config_repo('config-from-file-scalar', enabled => 0);
	mkfile_or_fail("$dir/value.txt", "repository\n");
	pushd $dir;
	prepare_command('config', '--set-from-file', 'manifest_store', "$dir/value.txt");
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	like(slurp("$dir/.genesis/config"), qr/manifest_store:\s*repository\s*$/m,
		"stores the text without its trailing newline");
};

subtest 'config --set-from-file parses a collection' => sub {
	plan tests => 2;

	my $dir = config_repo('config-from-file-collection', enabled => 0);
	mkfile_or_fail("$dir/provider.yml", "type: concourse\nurl: https://ci.example.com\n");
	pushd $dir;
	prepare_command('config', '--set-from-file', 'pipeline.provider', "$dir/provider.yml");
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	my $cfg = slurp("$dir/.genesis/config");
	like($cfg, qr/type:\s*concourse/, "the parsed structure is stored");
	like($cfg, qr/url:\s*https:\/\/ci\.example\.com/, "including its other keys");
};

subtest 'config --set coerces against the provider the same run names' => sub {
	plan tests => 2;

	# Part of the schema is built from the configuration's own values: the
	# provider's keys are declared by whichever provider the type names.  A
	# run that writes the type and one of that provider's keys together has
	# to coerce the second against the schema the first has just made true,
	# or the string "false" is stored, and every non-empty string is true.
	my $dir = config_repo('config-set-provider-boolean', enabled => 0);
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.provider.type', 'concourse',
	                          '--set', 'pipeline.provider.insecure', 'false');
	build_command_environment;
	output_from { Genesis::Commands::Core::config() };
	popd;

	my $cfg = slurp("$dir/.genesis/config");
	like($cfg, qr/type:\s*concourse/, "the provider type is saved");
	like($cfg, qr/insecure:\s*false/,
		"and the boolean saves as what was typed, on the run that names it");
};

subtest 'config --unset of the provider type refuses what it orphans' => sub {
	plan tests => 4;

	# The provider type is one of the values the schema is built from, so
	# clearing it takes the fragment that declares every other provider key
	# away with it.  The check that guards the save has to read the schema
	# as it stands after the removal, or the run saves a file whose next
	# reader cannot load it.
	my $dir = config_repo('config-unset-provider-type', enabled => 0);
	mkfile_or_fail("$dir/.genesis/config", <<'CFG');
---
creator_version: 3.2.0
deployment_type: test-kit
manifest_store: exodus
pipeline:
  enabled: false
  provider:
    target: ci
    type: concourse
version: 3
CFG

	pushd $dir;
	prepare_command('config', '--unset', 'pipeline.provider.type');
	build_command_environment;

	local $ENV{GENESIS_IGNORE_EVAL} = 1;
	my ($out, $err, $code);
	($out, $err) = output_from {
		$code = exit_code { Genesis::Commands::Core::config() };
	};
	popd;

	is($code, Genesis::Exit::CONFIG,
		"the run is refused at the configuration exit code");
	like($err, qr/pipeline\.provider\.target: unknown configuration key/,
		"because target is declarable only while the provider that declares it is named");
	unlike($err, qr/group_commits|insecure|pipeline_state_after_apply|tagged|team|public|task/,
		"and it names only the key the operator wrote, not the departing defaults");
	like(slurp("$dir/.genesis/config"), qr/type:\s*concourse/,
		"and the file is left exactly as it was");
};

# A provider block holding nothing but the type, so removing the type
# orphans no key at all and every route out of the provider is legitimate.
sub concourse_repo {
	my ($name) = @_;
	my $dir = config_repo($name, enabled => 0);
	mkfile_or_fail("$dir/.genesis/config", <<'CFG');
---
creator_version: 3.2.0
deployment_type: test-kit
manifest_store: exodus
pipeline:
  enabled: false
  provider:
    type: concourse
version: 3
CFG
	return $dir;
}

# An assertion helper, so it lives beside the rows that use it: it runs the
# prepared command and reports the exit code and what went to stderr.
sub run_config {
	local $ENV{GENESIS_IGNORE_EVAL} = 1;
	my ($out, $err, $code, $rc);
	($out, $err) = output_from {
		$code = exit_code { $rc = Genesis::Commands::Core::config() };
	};
	# A refusal exits and a success returns, so the answer is whichever of
	# the two the command actually gave.
	return (defined $code ? $code : $rc, $err);
}

subtest "a provider's requirements wait for the section to be turned on" => sub {
	plan tests => 4;

	# The repository names Concourse and gives it no url, which that
	# provider cannot run without (D86, noted 2026-10-15).  Nobody has turned
	# the pipeline on, so the requirement has nothing to be about yet, and an
	# operator building a provider block a key at a time is not refused for
	# a key the block does not carry so far.
	my $dir = concourse_repo('config-gate-off');
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.provider.team', 'main');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, 'a disabled pipeline takes a provider key without complaint');
	unlike($err, qr/missing required key url/,
		"and the provider's requirement says nothing while the section is off");

	# Turning the section on is what asks the provider to run, and the
	# requirement is the schema's, declared on the provider's own fragment.
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.enabled', 'true');
	build_command_environment;
	($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG,
		'turning the section on is refused, at the configuration exit');
	like($err, qr/pipeline\.provider: missing required key url/,
		"naming the key the provider requires");
};

subtest 'config --unset of the provider type orphans nothing and goes through' => sub {
	plan tests => 3;

	# The departing provider's schema filled defaults the operator never
	# wrote.  A removal that leaves those behind is reported as a pile of
	# unknown keys, and there is then no way at all to turn a provider off.
	my $dir = concourse_repo('config-unset-type-alone');
	pushd $dir;
	prepare_command('config', '--unset', 'pipeline.provider.type');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "the run succeeds, because nothing is orphaned");
	is($err, '', "and says nothing about keys the operator never wrote");
	unlike(slurp("$dir/.genesis/config"), qr/provider:/,
		"the provider block is gone from the saved file");
};

subtest 'config --unset of the whole provider block goes through' => sub {
	plan tests => 2;

	my $dir = concourse_repo('config-unset-provider-block');
	pushd $dir;
	prepare_command('config', '--unset', 'pipeline.provider');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "removing the block is not refused");
	unlike(slurp("$dir/.genesis/config"), qr/provider:/,
		"and the block is gone from the saved file");
};

subtest 'config --unset of the whole section goes through' => sub {
	plan tests => 2;

	my $dir = concourse_repo('config-unset-pipeline-section');
	pushd $dir;
	prepare_command('config', '--unset', 'pipeline');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "removing the section is not refused");
	unlike(slurp("$dir/.genesis/config"), qr/pipeline:/,
		"and the section is gone from the saved file");
};

# A key no schema declares and the file does not carry has nothing to unset.
# That was a refusal; it is a warning, since the file is already as the
# operator asked for it to be, and a retired key is the usual case.
subtest 'config --unset warns of an absent key no schema declares' => sub {
	plan tests => 4;

	my $dir = config_repo('config-unset-unknown');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--unset', 'pipeline.provider.nonesuch');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "the run is not refused");
	like($err, qr/WARNING/, "it warns");
	like($err, qr/pipeline\.provider\.nonesuch/, "naming the key");
	is(slurp("$dir/.genesis/config"), $before,
		"and the file is as it was");
};

subtest 'config --unset of an absent unknown key lets the rest of the run through' => sub {
	plan tests => 3;

	my $dir = config_repo('config-unset-unknown-with-set');
	pushd $dir;
	prepare_command('config', '--set', 'deployment_type', 'renamed',
	                          '--unset', 'pipeline.provider.nonesuch');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "the run is not refused");
	like($err, qr/pipeline\.provider\.nonesuch/, "the warning names the key");
	like(slurp("$dir/.genesis/config"), qr/deployment_type:\s*renamed/,
		"and the value set in the same run is saved");
};

# A value the operator sets is theirs, whether or not it is what Genesis
# would have assumed.  One that matches the default is written all the same,
# so it holds if a later version changes the default.
subtest 'config --set writes a value that matches the default' => sub {
	plan tests => 4;

	# unchanged is the default; paused is not.
	for my $value (qw/paused unchanged/) {
		my $dir = concourse_repo("config-set-state-$value");
		pushd $dir;
		prepare_command('config', '--set',
			'pipeline.provider.pipeline_state_after_apply', $value);
		build_command_environment;
		my ($code, $err) = run_config();
		popd;

		is($code, 0, "setting it to $value is not refused") or diag($err);
		like(slurp("$dir/.genesis/config"),
			qr/pipeline_state_after_apply:\s*\Q$value\E/,
			"and $value is in the saved file");
	}
};

subtest 'config --unset reads the schema the same run makes true' => sub {
	plan tests => 2;

	my $dir = config_repo('config-unset-new-provider-key', enabled => 0);
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.provider.type', 'concourse',
	                          '--unset', 'pipeline.provider.team');
	build_command_environment;
	my $raised = '';
	my ($out, $err) = output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	unlike($err.$raised, qr/unknown configuration key/,
		"a key the newly named provider declares is not refused as unknown");
	like(slurp("$dir/.genesis/config"), qr/type:\s*concourse/,
		"and the run saves what it set");
};

subtest "swapping the provider takes the old one's defaults with it" => sub {
	plan tests => 3;

	# The block's shape is a function of its own type, and the defaults a
	# provider filled belong to that provider.  Nothing empties the whole
	# default store between one validation and the next, so what keeps a
	# swap clean is the sweep the block's own path gets when the provider
	# the new type names validates it.  The block holds nothing but the
	# type, so every other key under it at the moment of the swap is a
	# default the departing provider filled.
	my $dir = concourse_repo('config-swap-provider');

	pushd $dir;
	prepare_command('config', '--set', 'pipeline.provider.type', 'github-actions');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, 'the swap goes through');
	unlike($err, qr/unknown configuration key/,
		'and no key of the departing provider is left behind to be refused');
	like(slurp("$dir/.genesis/config"), qr/type:\s*github-actions/,
		'the new type is saved');
};

subtest 'config --set-from-file will not overlap --set or --unset' => sub {
	plan tests => 2;

	my $dir = config_repo('config-from-file-overlap');
	mkfile_or_fail("$dir/value.txt", "concourse\n");
	pushd $dir;
	prepare_command('config', '--set-from-file', 'pipeline.provider.type', "$dir/value.txt",
	                          '--unset', 'pipeline.provider');
	build_command_environment;
	my $raised = '';
	my ($out, $err) = output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	like($err.$raised, qr/pipeline\.provider/, "names the overlapping keys");
	like(slurp("$dir/.genesis/config"), qr/type:\s*manual/,
		"leaves the file as it was");
};

subtest 'config --set-from-file reports a file it cannot read' => sub {
	plan tests => 2;

	my $dir = config_repo('config-from-file-missing');
	pushd $dir;
	prepare_command('config', '--set-from-file', 'manifest_store', "$dir/no-such-file");
	build_command_environment;
	my $raised = '';
	my ($out, $err) = output_from {
		eval { Genesis::Commands::Core::config() };
		$raised = $@;
	};
	popd;

	like($err.$raised, qr/no-such-file/, "names the file");
	like(slurp("$dir/.genesis/config"), qr/manifest_store:\s*exodus/,
		"writes nothing");
};

# A configuration the load refuses: the rc builds wrote a ci: block that no
# schema declares, and every command but this one refuses the file because
# of it.  genesis config is how an operator repairs it, so it has to be able
# to read the file, and to write the file it is repairing.
sub ci_repo {
	my ($name, %opts) = @_;
	my $dir = config_repo($name);
	my $enabled = (exists $opts{enabled} ? $opts{enabled} : 1) ? 'true' : 'false';
	mkfile_or_fail("$dir/.genesis/config", <<CFG);
---
ci:
  enabled: true
creator_version: 3.2.0
deployment_type: test-kit
manifest_store: exodus
pipeline:
  enabled: $enabled
  provider:
    type: manual
secrets_provider:
  url: https://vault.example.com
version: 3
CFG
	return $dir;
}

# Whether the next command could load the file, asked the way the next
# command asks it: a Top over the directory, and its configuration.
sub loads_cleanly {
	my ($dir) = @_;
	require Genesis::Top;
	local $ENV{GENESIS_IGNORE_EVAL} = 1;
	my ($code, $err);
	$err = stderr_from {
		$code = exit_code { Genesis::Top->new($dir, no_vault => 1)->config };
	};
	return (defined $code ? $code : 0, $err);
}

subtest 'config reads a configuration the load refuses' => sub {
	plan tests => 2;

	my $dir = ci_repo('config-read-refused');
	pushd $dir;
	prepare_command('config', 'deployment_type');
	build_command_environment;
	local $ENV{GENESIS_IGNORE_EVAL} = 1;
	my ($out, $err, $code);
	($out, $err) = output_from {
		$code = exit_code { Genesis::Commands::Core::config('deployment_type') };
	};
	popd;

	is($code, undef, "the read is not refused by the key it would be asked to repair");
	is($out, "test-kit\n", "and prints the value it was asked for");
};

subtest 'config --unset repairs a configuration the load refuses' => sub {
	plan tests => 5;

	my $dir = ci_repo('config-unset-refused');
	pushd $dir;
	prepare_command('config', '--unset', 'ci');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "a key the file carries can be unset, though no schema declares it");
	my $cfg = slurp("$dir/.genesis/config");
	unlike($cfg, qr/^ci:/m, "the block is gone from the file");
	like($cfg, qr/^deployment_type:\s*test-kit$/m, "the rest of the file is left alone");
	like($cfg, qr/type:\s*manual/, "including the pipeline section");

	my ($load) = loads_cleanly($dir);
	is($load, 0, "and the next command loads the file it leaves");
};

subtest 'config --unset removes a nested key the file carries and no schema declares' => sub {
	plan tests => 2;

	my $dir = config_repo('config-unset-carried-nested');
	mkfile_or_fail("$dir/.genesis/config", <<'CFG');
---
creator_version: 3.2.0
deployment_type: test-kit
manifest_store: exodus
pipeline:
  enabled: true
  provider:
    nonesuch: x
    type: manual
secrets_provider:
  url: https://vault.example.com
version: 3
CFG
	pushd $dir;
	prepare_command('config', '--unset', 'pipeline.provider.nonesuch');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "what the file carries can be unset at any depth");
	unlike(slurp("$dir/.genesis/config"), qr/nonesuch/, "and the key is gone");
};

subtest 'a run whose result the load would refuse writes nothing' => sub {
	plan tests => 6;

	my $dir = ci_repo('config-set-still-refused');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--set', 'manifest_store', 'repository');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG,
		"the run is refused at the configuration exit code");
	like($err, qr/ci: is no longer read/,
		"naming the key the result still carries, as retired (T404)");
	like($err, qr/configuration this run would write/,
		"as a problem with what the run would write, which has not been written");
	# The file is named as Genesis names any path to an operator, from where
	# they stand, and not by its full path, which wrapped across two lines.
	(my $said = $err) =~ s/\s+//g;
	like($said, qr/\(\.?\/?\.genesis\/configisleftasitwas\)/,
		"naming the file from where the operator stands");
	unlike($said, qr/\Q$dir\E/, "and not by its full path");
	is(slurp("$dir/.genesis/config"), $before, "and the file is as it was");
};

subtest 'config --set and --unset of a refused file are judged on the result' => sub {
	plan tests => 3;

	# Disabled, for the reason 'config --set persists a value' gives.
	my $dir = ci_repo('config-unset-and-set-refused', enabled => 0);
	pushd $dir;
	prepare_command('config', '--unset', 'ci', '--set', 'manifest_store', 'repository');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, "the result loads, so the run goes through");
	my $cfg = slurp("$dir/.genesis/config");
	unlike($cfg, qr/^ci:/m, "the unset is applied");
	like($cfg, qr/manifest_store:\s*repository/, "and so is the set");
};

# A Concourse pipeline with every key an enabled one needs except what a row
# leaves out, written with the pipeline off so that a row turns it on.  It
# names the Concourse by url and team, and no operator's fly target (D86).
sub concourse_full_repo {
	my ($name, %opts) = @_;
	my $dir = config_repo($name, enabled => 0);
	my $url = $opts{no_url} ? '' : "    url: https://ci.example.com\n";
	mkfile_or_fail("$dir/.genesis/config", <<CFG);
---
creator_version: 3.2.0
deployment_type: test-kit
manifest_store: exodus
pipeline:
  enabled: false
  provider:
    type: concourse
${url}    team: main
  source_control:
    repository: genesis/test-kit-deployments
    auth:
      type: ssh
      path: secret/ci/git
    identity:
      name: Genesis CI
      email: ci\@genesis.example.com
  shuttle:
    backend: s3
    bucket: pipes
  vault:
    auth:
      type: approle
      path: secret/ci/vault
  locker:
    url: https://locker.example.com
secrets_provider:
  url: https://vault.example.com
version: 3
CFG
	return $dir;
}

subtest 'Concourse is named by its url and team, with no target (T369)' => sub {
	plan tests => 2;

	my $dir = concourse_full_repo('config-concourse-url-team');
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.enabled', 'true');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, 'turning the pipeline on takes a Concourse with no target') or diag $err;
	my ($load) = loads_cleanly($dir);
	is($load, 0, 'and the next command loads it');
};

subtest 'Concourse without a url is refused by the schema (T369)' => sub {
	plan tests => 2;

	my $dir = concourse_full_repo('config-concourse-no-url', no_url => 1);
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.enabled', 'true');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG, 'the run is refused at the configuration exit');
	like($err, qr/pipeline\.provider: missing required key url/, 'naming the key');
};

# The block declares no target, so the set is refused as one of any key it
# does not declare, with no sentence of its own (T369, D185).
subtest 'a committed fly target is refused by name (T369)' => sub {
	plan tests => 4;

	my $dir = concourse_full_repo('config-concourse-target');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.provider.target', 'ci');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG, 'the run is refused at the configuration exit');
	like($err, qr/pipeline\.provider\.target/, 'naming the key');
	like($err, qr/unknown configuration key/, 'as one the block does not declare');
	is(slurp("$dir/.genesis/config"), $before, 'and nothing is written');
};

# A version 2 repository: no pipeline section on disk, and the older ci.yml
# beside it.  The load injects a v3-shaped pipeline default so the rest of
# Genesis sees a uniform shape, and that injected key is one the version 2
# schema never declares.  It names its vault, as init leaves a repository
# it was given one for, so a row that turns its pipeline on has one (D174).
sub v2_repo {
	my ($name) = @_;

	# Harness::GitEnv, so no inherited GIT_DIR aims this at another repository.
	scrub_git_env();

	my $dir = workdir($name);

	mkdir_or_fail("$dir/.genesis");
	mkfile_or_fail("$dir/.genesis/config", <<'CFG');
---
creator_version: 3.2.0
deployment_type: test-kit
manifest_store: exodus
secrets_provider:
  url: https://vault.example.com
version: 2
CFG
	mkfile_or_fail("$dir/ci.yml", <<'CI');
---
pipeline:
  name: test-kit
CI

	run({dir => $dir}, 'git', 'init', '-q');
	run({dir => $dir}, 'git', 'remote', 'add', 'origin',
		'https://github.com/genesis/test-kit-deployments.git');

	return $dir;
}

# The short spellings: the command as c, and its two writes as -s and -u.
subtest 'config answers to c, and --set and --unset to -s and -u' => sub {
	plan tests => 5;

	my $dir = config_repo('config-short-spellings');

	pushd $dir;
	prepare_command('c', '-s', 'minimum_version', '3.1.0', '-s', 'manifest_store', 'exodus');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, 'c -s sets a key') or diag($err);
	like(slurp("$dir/.genesis/config"), qr/minimum_version:\s*3\.1\.0/, 'the value is saved');

	pushd $dir;
	prepare_command('c', '-u', 'minimum_version');
	build_command_environment;
	($code, $err) = run_config();
	popd;

	is($code, 0, 'c -u removes it') or diag($err);
	unlike(slurp("$dir/.genesis/config"), qr/minimum_version/, 'and the key is gone from the file');

	is(Genesis::Commands::command_properties('c')->{function_group},
		Genesis::Commands::command_properties('config')->{function_group},
		'c is the config command and no other');
};

subtest 'config writes on a version 2 repository are not refused' => sub {
	plan tests => 6;

	# Loading a version 2 repository injects a pipeline default the version
	# 2 schema does not declare, and the write path validates again before
	# it saves.  A validation that inherited that injected default would
	# report it as an unknown key and refuse every write the repository can
	# make.
	my $dir = v2_repo('config-v2-writes');

	pushd $dir;
	prepare_command('config', '--set', 'minimum_version', '3.0.0');
	build_command_environment;
	my ($set_code, $set_err) = run_config();
	popd;

	is($set_code, 0, "--set goes through on a version 2 repository");
	unlike($set_err, qr/pipeline: unknown configuration key/,
		"and the injected pipeline default is not reported as a key nobody declared");
	like(slurp("$dir/.genesis/config"), qr/minimum_version:\s*3\.0\.0/,
		"the value is saved");

	pushd $dir;
	prepare_command('config', '--unset', 'minimum_version');
	build_command_environment;
	my ($unset_code, $unset_err) = run_config();
	popd;

	is($unset_code, 0, "--unset goes through too");
	unlike($unset_err, qr/pipeline: unknown configuration key/,
		"for the same reason, on the removal side");
	unlike(slurp("$dir/.genesis/config"), qr/minimum_version/,
		"and the key is gone from the saved file");
};

subtest 'a pipeline section is refused on a version 2 repository' => sub {
	plan tests => 4;

	# The version 2 schema declares the pipeline key so that the default
	# the load injects survives the first write.  Declaring a key is also
	# what makes it writable, so the write is refused on its own, and an
	# operator who wants a pipeline is told which upgrade gives them one.
	my $dir = v2_repo('config-v2-pipeline-write');

	pushd $dir;
	prepare_command('config', '--set', 'pipeline.enabled', 'true');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG,
		'the write is refused, at the configuration exit');
	like($err, qr/pipeline section belongs to a version 3 repository/,
		'and the refusal says where a pipeline section belongs');
	like($err, qr/genesis config --set version 3/,
		'and names the command that gets it there');
	unlike(slurp("$dir/.genesis/config"), qr/^pipeline:/m,
		'with nothing written to the file');
};

subtest 'config --set version 3 migrates a version 2 repository' => sub {
	plan tests => 3;

	# The version 3 schema is the version 2 schema with a version 3 and a
	# pipeline section, so a version 2 file whose version reads 3 is a
	# version 3 file.  The run is judged by the version it writes, not by
	# the one it found.
	my $dir = v2_repo('config-v2-to-v3');
	pushd $dir;
	prepare_command('config', '--set', 'version', '3');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, 'the version is set');
	like(slurp("$dir/.genesis/config"), qr/^version:\s*['"]?3['"]?$/m,
		'and saved');
	my ($load) = loads_cleanly($dir);
	is($load, 0, 'and the next command loads it as version 3');
};

subtest 'config migrates and writes a pipeline section in one run' => sub {
	plan tests => 3;

	# Setting the version changes the schema the run uses from that point,
	# so the pipeline keys beside it are read as version 3 keys.
	my $dir = v2_repo('config-v2-to-v3-with-pipeline');
	pushd $dir;
	prepare_command('config', '--set', 'version', '3',
	                          '--set', 'pipeline.enabled', 'true');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, 'the run is not refused for a pipeline section it makes legal');
	like(slurp("$dir/.genesis/config"), qr/^\s+enabled:\s*true$/m,
		'the pipeline section is saved');
	my ($load) = loads_cleanly($dir);
	is($load, 0, 'and the next command loads it');
};

subtest 'config --set version 2 is refused while a pipeline section remains' => sub {
	plan tests => 3;

	my $dir = config_repo('config-v3-to-v2-with-pipeline');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--set', 'version', '2');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG, 'the run is refused at the configuration exit');
	like($err, qr/pipeline section belongs to a version 3 repository/,
		'by the version 2 rule the result would be judged by');
	is(slurp("$dir/.genesis/config"), $before, 'and nothing is written');
};

subtest 'config --set version refuses a version Genesis does not support' => sub {
	plan tests => 3;

	my $dir = config_repo('config-unsupported-version');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--set', 'version', '4');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG, 'the run is refused at the configuration exit');
	like($err, qr/version 4 is not supported/, 'naming the version');
	is(slurp("$dir/.genesis/config"), $before, 'and nothing is written');
};

subtest 'config refuses a result the next command would refuse' => sub {
	plan tests => 3;

	# The schema accepts the repository store, but the load goes on to ask
	# whether a pipeline can use it, and one cannot.  A writer that judged by
	# the schema alone saved a file every command refused.
	my $dir = config_repo('config-store-under-pipeline');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--set', 'manifest_store', 'repository');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG, 'the run is refused at the configuration exit');
	like($err, qr/cannot be used under a pipeline/, "in the load's own words");
	is(slurp("$dir/.genesis/config"), $before, 'and nothing is written');
};

subtest 'config judges the end of the run, not the steps through it' => sub {
	plan tests => 2;

	# The repository store under the enabled pipeline would be refused on
	# its own; in one run that also turns the pipeline off, it is not.
	my $dir = config_repo('config-store-with-pipeline-off');
	pushd $dir;
	prepare_command('config', '--set', 'manifest_store', 'repository',
	                          '--set', 'pipeline.enabled', 'false');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, 0, 'the run goes through');
	my ($load) = loads_cleanly($dir);
	is($load, 0, 'and the next command loads what it saved');
};

subtest 'config refuses a repository that does not parse' => sub {
	plan tests => 3;

	# Syntax needs only the value, so it is judged on the write as at the
	# load (T365), whatever the clone's remotes are.
	my $dir = config_repo('config-set-unparseable-repository');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--set', 'pipeline.source_control.repository', 'not a repo');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG, 'the run is refused at the configuration exit');
	like($err, qr/pipeline\.source_control\.repository/, 'naming the key');
	is(slurp("$dir/.genesis/config"), $before, 'and nothing is written');
};

subtest 'config refuses a retired key in the load\'s own words' => sub {
	plan tests => 3;

	# ci, the one key of this file still marked retired (D185).
	my $dir = config_repo('config-set-retired-ci');
	my $before = slurp("$dir/.genesis/config");
	pushd $dir;
	prepare_command('config', '--set', 'ci', 'legacy');
	build_command_environment;
	my ($code, $err) = run_config();
	popd;

	is($code, Genesis::Exit::CONFIG, 'the run is refused at the configuration exit');
	like($err, qr/is no longer read/, 'with the sentence that says what replaces it');
	is(slurp("$dir/.genesis/config"), $before, 'and nothing is written');
};

subtest 'a deployment root outside its repository exits 1' => sub {
	plan tests => 2;

	# Genesis::Exit keeps three numbers out of its table on purpose, and the
	# first of them is that a fatal system error stays a bare 1.  A
	# deployment root that is not inside its own repository is that kind of
	# defect, so the refusal takes the bare exit and a pipeline job reading
	# the number gets the one Genesis has always answered with.
	# Test::Exit runs the block inside an eval, and bail dies rather than
	# exits inside one unless it is told to ignore it, which is what the
	# other exit-code rows here do too.
	local $ENV{GENESIS_IGNORE_EVAL} = 1;

	my $dir = config_repo('carries-outside');
	require Service::Git;
	require Genesis::Top;
	my $git = Service::Git->new($dir);

	# A second repository root, so the Top's path is genuinely outside the
	# one the git handle answers for rather than merely named differently.
	my $elsewhere = config_repo('carries-elsewhere');
	my $top = Genesis::Top->new($elsewhere, no_vault => 1);

	# One call, so the refusal is read rather than printed past the row.
	my $code;
	my $said = stderr_from {
		$code = exit_code {
			Genesis::Commands::branch_carries_repository($top, $git, 'qa/bosh')
		};
	};

	is($code, 1, 'the refusal exits a bare 1 rather than a named code');
	like($said, qr/is not inside the repository at/,
		'and names the root, the repository, and the branch');
};

# T515 (D181): --globals, or -G, reads the user-level file, ~/.genesis/config,
# in place of the repository's.  The name was the help's until D180 freed it.

# The user-level file as Genesis::Init reads it, since the command asks the
# object Init made and a row that rewrites the file has to make it again.
sub user_config {
	my ($content) = @_;
	mkdir_or_fail("$ENV{HOME}/.genesis");
	# No content is no file at all, which is how a new user starts.
	defined $content
		? mkfile_or_fail("$ENV{HOME}/.genesis/config", $content)
		: unlink("$ENV{HOME}/.genesis/config");
	$Genesis::RC = Genesis::Config->new("$ENV{HOME}/.genesis/config");
	Genesis::validate_global_config($Genesis::RC);
	return "$ENV{HOME}/.genesis/config";
}

subtest 'config --globals reads the user-level configuration, outside a repository' => sub {
	plan tests => 5;

	# Keys no environment variable overrides, so the file is what answers.
	user_config("---\noutput_style: fun # as the user wrote it\nembedded_genesis: warn\n");
	my $nowhere = workdir('config-globals-nowhere');

	pushd $nowhere;
	prepare_command('config', '--globals');
	build_command_environment;
	my $out = stdout_from { Genesis::Commands::Core::config() };
	like($out, qr/output_style:\s*fun/, 'the dump is the user-level file');
	like($out, qr/embedded_genesis:\s*warn/, 'every key of it');

	prepare_command('config', '-G');
	build_command_environment;
	$out = stdout_from { Genesis::Commands::Core::config('output_style') };
	is($out, "fun\n", '-G is the same, and one key prints as a bare value');

	prepare_command('config', '-G');
	build_command_environment;
	my ($err, $rc);
	($out, $err) = output_from { $rc = Genesis::Commands::Core::config('no_such_key') };
	like($err, qr/\(unset\)/, 'a key it does not hold is said to be unset');
	isnt($rc, 0, 'with a non-zero exit');
	popd;
};

subtest 'config --globals inside a repository still reads the user-level file' => sub {
	plan tests => 2;

	user_config("---\noutput_style: pointer\n");
	pushd config_repo('config-globals-in-repo');
	prepare_command('config', '--globals');
	build_command_environment;
	my $out = stdout_from { Genesis::Commands::Core::config() };
	popd;

	like($out, qr/output_style:\s*pointer/, 'the user-level value');
	unlike($out, qr/manifest_store|deployment_type/, "and none of the repository's keys");
};

# One write of the command's, in a directory that is no repository.
sub write_globals {
	my (@args) = @_;
	prepare_command('config', '-G', @args);
	build_command_environment;
	my $ok = eval { output_from { Genesis::Commands::Core::config() }; 1 };
	return ($ok, "$@");
}

# With no file there is nothing of the user's to lose, so the first write
# makes one, holding what was set and no more: no default is written out.
subtest 'config --globals --set with no file writes one holding what was set' => sub {
	plan tests => 7;

	my $file = user_config(undef);
	pushd workdir('config-globals-create');

	my ($ok, $why) = write_globals('--set', 'output_style', 'fun');
	ok($ok, 'the set goes through') or diag($why);
	ok(-f $file, 'and the file exists');
	my $wrote = slurp($file);
	like($wrote, qr/^output_style: fun$/m, 'holding the key that was set');
	my @keys = grep {/^[^#\s-][^#]*:/} split /\n/, $wrote;
	is_deeply(\@keys, ['output_style: fun'], 'and no other, no default among them') or diag($wrote);
	like($wrote, qr/^# .*genesis config --globals/m, 'under a header saying what wrote it');
	like($wrote, qr/yours to edit/, 'and that it is the user\'s to edit');

	user_config($wrote);
	prepare_command('config', '-G');
	build_command_environment;
	is(stdout_from { Genesis::Commands::Core::config('output_style') }, "fun\n",
		'and the file loads, reading back what was set');
	popd;
};

subtest 'config --globals updates a file it wrote' => sub {
	plan tests => 6;

	my $file = user_config(undef);
	pushd workdir('config-globals-update');

	write_globals('--set', 'output_style', 'fun');
	user_config(slurp($file));
	my ($ok, $why) = write_globals('--set', 'embedded_genesis', 'warn');
	ok($ok, 'a second set goes through') or diag($why);
	like(slurp($file), qr/^embedded_genesis: warn$/m, 'adding its key');
	like(slurp($file), qr/^output_style: fun$/m, 'beside the first');

	user_config(slurp($file));
	($ok, $why) = write_globals('--unset', 'output_style');
	ok($ok, 'an unset goes through') or diag($why);
	unlike(slurp($file), qr/^output_style:/m, 'removing its key');
	like(slurp($file), qr/^embedded_genesis: warn$/m, 'and leaving the other');
	popd;
};

subtest 'config --globals writes nothing for a value the schema refuses' => sub {
	plan tests => 4;

	my $file = user_config(undef);
	pushd workdir('config-globals-refused');

	my ($ok, $why) = write_globals('--set', 'output_style', 'sparkly');
	ok(!$ok, 'a value that is not one of the key\'s is refused');
	like($why, qr/output_style/, 'naming the key');
	ok(!-f $file, 'and no file is made');

	user_config(undef);
	($ok, $why) = write_globals('--set', 'no_such_key', 'x');
	ok(!$ok && !-f $file, 'a key the schema does not have is refused too, and no file is made')
		or diag($why);
	popd;
};

# The file is the user's own, written by hand and often commented.  A write
# through Genesis::Config->save would replace it whole, comments gone, so a
# file that is there is changed where it stands (D182).
subtest 'config --globals changes a file kept by hand where it stands' => sub {
	plan tests => 6;

	my $written = "---\n# How I like it.\noutput_style: fun # as the user wrote it\n\n".
		"suppress_warnings:\n  # noisy\n  bosh_target: false\n";
	my $file = user_config($written);
	pushd workdir('config-globals-write');

	my ($ok, $why) = write_globals('--set', 'output_style', 'plain');
	ok($ok, 'a set goes through') or diag($why);
	(my $want = $written) =~ s/output_style: fun #/output_style: plain #/;
	is(slurp($file), $want, 'changing the value and no other byte, the comments kept');

	user_config(slurp($file));
	($ok, $why) = write_globals('--set', 'embedded_genesis', 'warn',
		'--set', 'suppress_warnings.deprecations', 'true');
	ok($ok, 'two keys the file lacks are added') or diag($why);
	$want =~ s/(  bosh_target: false\n)/$1  deprecations: true\n/;
	is(slurp($file), $want."embedded_genesis: warn\n",
		'one under its parent and one at the end, the rest as it was');

	user_config(slurp($file));
	($ok, $why) = write_globals('--unset', 'output_style');
	ok($ok, 'an unset goes through') or diag($why);
	$want =~ s/output_style: plain # as the user wrote it\n//;
	is(slurp($file), $want."embedded_genesis: warn\n", 'removing its line alone');
	popd;
};

# Validation holds some values in a form of its own: a labelled deployment
# root, written as a one-key mapping, is kept as a pair.  The edit is checked
# against the file and not against that, or a file holding one could never
# be changed, which is what a copy of a real user's file showed.
subtest 'config --globals changes a file whose values validation normalises' => sub {
	plan tests => 2;

	my $written = "---\noutput_style: fun # loud\ndeployment_roots:\n- lab-ops: /ops/ # mine\n".
		"logs:\n- file: ~/.genesis/logs/last-trace\n  level: TRACE # all of it\n";
	mkdir_or_fail("$ENV{HOME}/.genesis/logs");
	my $file = user_config($written);
	pushd workdir('config-globals-normalised');
	my ($ok, $why) = write_globals('--set', 'output_style', 'plain');
	popd;

	ok($ok, 'the set goes through') or diag($why);
	(my $want = $written) =~ s/output_style: fun/output_style: plain/;
	is(slurp($file), $want, 'changing the one value, the lists and their comments as they were');
};

# The edit is checked by parsing what it wrote, and one that cannot be made
# without rewriting the file is refused, with the file left as it was.
subtest 'config --globals refuses a change it cannot make in place' => sub {
	plan tests => 6;

	my $dir = workdir('config-globals-inplace-refused');
	mkfile_or_fail("$dir/warnings.yml", "bosh_target: true\n");
	pushd $dir;
	for my $case (
		["---\nui: {colors: {code: Yb}} # flow style\n", ['--set', 'ui.colors.code', 'Gb']],
		# A whole block from a file is more than one line's change.
		["---\n# mine\nsuppress_warnings:\n  bosh_target: false # noisy\n",
			['--set-from-file', 'suppress_warnings', "$dir/warnings.yml"]],
	) {
		my ($written, $args) = @$case;
		my $file = user_config($written);
		my ($ok, $why) = write_globals(@$args);
		ok(!$ok, "$args->[0] $args->[1] is refused");
		like($why, qr{\.genesis/config.*nothing was written}s, 'naming the file and saying nothing was written');
		is(slurp($file), $written, 'and the file is as the user left it');
	}
	popd;
};

# Through the dispatcher, which decides whether a command needs a repository
# before the command runs.  The rows above call the command itself, and passed
# while the real command line refused the directory as no repository.
# embedded_genesis is warn here because that setting is one of the things
# that sends the dispatcher looking for a repository.
subtest 'the real command line reads the user-level file with no repository' => sub {
	plan tests => 4;

	user_config("---\noutput_style: fun\nembedded_genesis: warn\n");
	my $nowhere = workdir('config-globals-cli');

	for my $flag (qw/-G --globals/) {
		my ($out, $rc, $err) = run({dir => $nowhere, stderr => 0, passfail => 0},
			"$helper::TOPDIR/bin/genesis", 'config', $flag, 'output_style');
		is($rc, 0, "config $flag exits 0 outside a repository") or diag($err);
		is($out, 'fun', 'and prints the value');
	}
};

subtest 'the real command line makes the user-level file where there is none' => sub {
	plan tests => 3;

	my $file = user_config(undef);
	my $nowhere = workdir('config-globals-cli-create');

	my (undef, $rc, $err) = run({dir => $nowhere, stderr => 0, passfail => 0},
		"$helper::TOPDIR/bin/genesis", 'config', '-G', '--set', 'output_style', 'pointer');
	is($rc, 0, 'config -G --set exits 0 with no file and no repository') or diag($err);
	like(-f $file ? slurp($file) : '', qr/^output_style: pointer$/m, 'and the file holds the key');

	my ($out) = run({dir => $nowhere, stderr => 0, passfail => 0},
		"$helper::TOPDIR/bin/genesis", 'config', '-G', 'output_style');
	is($out, 'pointer', 'which the next run reads');
};

user_config("--- {}\n");

done_testing;
