#!perl
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Test::More;
use Test::Deep;
use Test::Exception;
use Test::Output;
use Test::Exit;
use Cwd qw/abs_path/;

use Genesis::Commands;
use PadWalker qw/closed_over/;
use Genesis;

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 120;

# Initialize Genesis runtime (RC config, logger, etc.)
require Genesis::Config;
Genesis::Init();

sub reset_commands_state {
	$Genesis::Commands::COMMAND = undef;
	$Genesis::Commands::CALLED = undef;
	%Genesis::Commands::RUN = ();
	%Genesis::Commands::PROPS = ();
	%Genesis::Commands::GENESIS_COMMANDS = ();
	%Genesis::Commands::SUBCOMMANDS = ();
	%Genesis::Commands::MEMBER_OF = ();
	@Genesis::Commands::COMMANDS = ();
	$Genesis::Commands::COMMAND_OPTIONS = {};
	@Genesis::Commands::COMMAND_ARGS = ();
	$Genesis::Commands::END_HOOKS = [];
}

# ============================================================================
# Block A: Command Registry, Lookup & Equivalence (Subtests 1-9)
# ============================================================================

subtest 'define_command - minimal registration' => sub {
	reset_commands_state();

	define_command('test-minimal');

	ok(exists $Genesis::Commands::PROPS{'test-minimal'}, "props entry created");
	is($Genesis::Commands::PROPS{'test-minimal'}{scope}, 'any', "default scope is 'any'");
	is($Genesis::Commands::PROPS{'test-minimal'}{no_vault}, 0, "default no_vault is 0");
	is_deeply(
		$Genesis::Commands::PROPS{'test-minimal'}{function_group},
		Genesis::Commands::GENESIS,
		"default function_group is GENESIS"
	);
	is($Genesis::Commands::PROPS{'test-minimal'}{option_group}, Genesis::Commands::BASE_OPTIONS, "default option_group is BASE_OPTIONS");
	is($Genesis::Commands::PROPS{'test-minimal'}{option_passthrough}, 0, "default option_passthrough is 0");
	ok(exists $Genesis::Commands::RUN{'test-minimal'}, "RUN entry created");
	is(ref($Genesis::Commands::RUN{'test-minimal'}), 'CODE', "RUN entry is a coderef");
};

subtest 'define_command - full properties and coderef' => sub {
	reset_commands_state();

	my $called = 0;
	my $coderef = sub { $called = 1; return 42 };

	define_command('full-cmd', {
		summary        => 'A full command',
		description    => 'A detailed description',
		scope          => 'env',
		no_vault       => 1,
		function_group => Genesis::Commands::ENVIRONMENT,
		option_group   => Genesis::Commands::ENV_OPTIONS,
		alias          => 'fc',
		options        => ['flag|f' => 'A flag', 'name|n=s' => 'A name'],
	}, $coderef);

	is($Genesis::Commands::PROPS{'full-cmd'}{summary}, 'A full command', "summary set correctly");
	is($Genesis::Commands::PROPS{'full-cmd'}{scope}, 'env', "scope set to env");
	is($Genesis::Commands::PROPS{'full-cmd'}{no_vault}, 1, "no_vault set to 1");
	is_deeply(
		$Genesis::Commands::PROPS{'full-cmd'}{function_group},
		Genesis::Commands::ENVIRONMENT,
		"function_group is ENVIRONMENT"
	);
	is($Genesis::Commands::PROPS{'full-cmd'}{option_group}, Genesis::Commands::ENV_OPTIONS, "option_group is ENV_OPTIONS");
	is($Genesis::Commands::GENESIS_COMMANDS{'full-cmd'}, 'full-cmd', "canonical name maps to itself");
	is($Genesis::Commands::GENESIS_COMMANDS{'fc'}, 'full-cmd', "alias maps to canonical");
	ok(exists $Genesis::Commands::RUN{'full-cmd'}, "RUN entry exists for canonical");
	is(ref($Genesis::Commands::RUN{'full-cmd'}), 'CODE', "RUN entry is a coderef");

	my @cmd_list = commands();
	is(scalar(@cmd_list), 1, "one command registered");

	# Verify the wrapper closure dispatches to the provided coderef
	$Genesis::Commands::RUN{'full-cmd'}->();
	is($called, 1, "RUN closure dispatches to provided coderef");
};

subtest 'define_command - explicit function name string' => sub {
	reset_commands_state();

	define_command('my-cmd', {}, 'Genesis::Commands::Utility::my_cmd');

	my $subref = $Genesis::Commands::RUN{'my-cmd'};
	ok(defined $subref, "RUN entry exists");
	is(ref($subref), 'CODE', "RUN entry is a coderef");

	cmp_deeply(scalar(closed_over($subref)), {
		'$fn' => \'Genesis::Commands::Utility::my_cmd',
		'$fn_require' => \'Genesis/Commands/Utility.pm',
		'$name' => \'my-cmd',
	}, "closure captures correct variables for explicit function name");
};

subtest 'define_command - function name resolution from function_group' => sub {
	reset_commands_state();

	define_command('my-thing', {
		function_group => Genesis::Commands::ENVIRONMENT,
	});

	my $subref = $Genesis::Commands::RUN{'my-thing'};
	cmp_deeply(scalar(closed_over($subref)), {
		'$fn' => \'Genesis::Commands::Env::my_thing',
		'$fn_require' => \'Genesis/Commands/Env.pm',
		'$name' => \'my-thing',
	}, "hyphens converted to underscores, module from function_group");
};

subtest 'commands and known_commands' => sub {
	reset_commands_state();

	define_command('alpha', { alias => 'a' });
	define_command('beta');
	define_command('gamma', { aliases => ['g', 'gam'] });

	my @cmds = commands();
	is_deeply(\@cmds, ['alpha', 'beta', 'gamma'], "commands() returns registration order");

	my @known = known_commands();
	cmp_bag(\@known, ['alpha', 'beta', 'gamma'], "known_commands returns only canonical names");

	ok(exists $Genesis::Commands::GENESIS_COMMANDS{'a'}, "alias 'a' in GENESIS_COMMANDS");
	ok(exists $Genesis::Commands::GENESIS_COMMANDS{'g'}, "alias 'g' in GENESIS_COMMANDS");
	ok(exists $Genesis::Commands::GENESIS_COMMANDS{'gam'}, "alias 'gam' in GENESIS_COMMANDS");
};

subtest 'has_command' => sub {
	reset_commands_state();

	define_command('deploy', { alias => 'dep' });

	ok(     has_command('deploy'),     "canonical command found");
	ok(     has_command('dep'),        "alias found");
	not_ok( has_command('nosuchcmd'),  "nonexistent returns false");
	not_ok( has_command(''),           "empty string returns false");
};

subtest 'is_equivalent_command' => sub {
	reset_commands_state();

	define_command('deploy', { alias => 'dep' });
	define_command('check');

	ok(     is_equivalent_command('dep', 'deploy'),       "alias and canonical are equivalent");
	ok(     is_equivalent_command('deploy', 'dep'),       "reversed order also equivalent");
	not_ok( is_equivalent_command('deploy', 'check'),     "different commands not equivalent");
	not_ok( is_equivalent_command('', 'deploy'),           "empty string not equivalent");
	not_ok( is_equivalent_command('nonexist', 'deploy'),   "nonexistent not equivalent");
};

subtest 'equivalent_commands' => sub {
	reset_commands_state();

	define_command('deploy', { aliases => ['dep', 'd'] });

	my @equivs = equivalent_commands('deploy');
	cmp_bag(\@equivs, ['deploy', 'dep', 'd'], "list context returns all equivalent names");

	my @via_alias = equivalent_commands('dep');
	cmp_bag(\@via_alias, ['deploy', 'dep', 'd'], "lookup via alias returns same set");

	my $ref = equivalent_commands('deploy');
	is(ref($ref), 'ARRAY', "scalar context returns arrayref");
	cmp_bag($ref, ['deploy', 'dep', 'd'], "scalar arrayref has correct contents");

	my @unknown = equivalent_commands('nonexistent');
	is(scalar(@unknown), 0, "unknown command returns empty list");
};

subtest 'command_properties' => sub {
	reset_commands_state();

	define_command('test-props', {
		summary => 'Test props',
		scope   => 'repo',
		alias   => 'tp',
	});

	# Named lookup
	my $props = command_properties('test-props');
	is($props->{summary}, 'Test props', "named lookup returns correct summary");
	is($props->{scope}, 'repo', "named lookup returns correct scope");

	# Alias lookup
	my $alias_props = command_properties('tp');
	is($alias_props->{summary}, 'Test props', "alias lookup returns same properties");

	# Active command lookup
	prepare_command('test-props');
	my $active_props = command_properties();
	is($active_props->{summary}, 'Test props', "no-arg returns active command properties");

	# No active command and no name
	reset_commands_state();
	throws_ok { command_properties() } qr/No active or given command/,
		"no-arg with no active command throws bug";
};

# ============================================================================
# Block B: Command Preparation & Option/Arg Access (Subtests 10-17)
# ============================================================================

subtest 'prepare_command - basic' => sub {
	reset_commands_state();

	define_command('test-prep', {
		summary => 'Test prepare',
		options => ['flag|f' => 'A flag', 'name|n=s' => 'A name'],
	});

	my $result = prepare_command('test-prep', '--flag', '--name', 'hello', 'arg1', 'arg2');

	is($result, 1, "prepare_command returns 1");
	is(current_command(), 'test-prep', "current_command set correctly");
	is(current_command_alias(), 'test-prep', "current_command_alias matches (canonical used)");
	ok(get_options()->{flag}, "flag option parsed");
	is(get_options()->{name}, 'hello', "string option parsed");

	my @args = get_args();
	is_deeply(\@args, ['arg1', 'arg2'], "positional args captured");

	# Verify infrastructure options removed
	ok(!exists get_options()->{color}, "color option consumed by infrastructure");
};

subtest 'prepare_command - alias resolution' => sub {
	reset_commands_state();

	define_command('test-alias', {
		summary => 'Test alias',
		alias   => 'ta',
	});

	prepare_command('ta');
	is(current_command(), 'test-alias', "current_command is canonical name");
	is(current_command_alias(), 'ta', "current_command_alias is the alias");

	# Prepare via canonical name
	prepare_command('test-alias');
	is(current_command(), 'test-alias', "canonical via canonical");
	is(current_command_alias(), 'test-alias', "alias matches canonical when called directly");
};

subtest 'current_command initial state' => sub {
	reset_commands_state();
	is(current_command(), undef, "current_command is undef after reset");
	is(current_command_alias(), undef, "current_command_alias is undef after reset");
};

subtest 'get_options - full and sliced' => sub {
	reset_commands_state();

	define_command('opt-test', {
		options => [
			'flag|f'   => 'A flag',
			'name|n=s' => 'A name',
			'count=i'  => 'A count',
		],
	});

	prepare_command('opt-test', '--flag', '--name', 'hello', '--count', '5');

	# Full options
	my $all = get_options();
	ok($all->{flag}, "flag is set");
	is($all->{name}, 'hello', "name is set");
	is($all->{count}, 5, "count is set");

	# Sliced
	my $slice = get_options('flag', 'name');
	ok(exists $slice->{flag}, "flag in slice");
	is($slice->{name}, 'hello', "name in slice");
	ok(!exists $slice->{count}, "count excluded from slice");

	# NOTE: get_options is intended to have an underscore-to-dash fallback via
	# _u2d(), but _u2d currently lives privately in Genesis.pm and is not
	# exported to Commands.  The following TODO test documents the desired
	# behavior and exposes the current bug without breaking the suite.
	{
		local $TODO = "get_options underscore-to-dash fallback via _u2d() is currently broken";

		reset_commands_state();
		define_command('u2d-opt-test', {
			options => [
				'bosh-env=s' => 'BOSH environment',
			],
		});

		prepare_command('u2d-opt-test', '--bosh-env', 'dev');

		lives_ok {
			my $u2d = get_options('bosh_env');
			is($u2d->{bosh_env}, 'dev',
				"underscore key 'bosh_env' should be resolved from '--bosh-env' option");
		} "get_options supports underscore-to-dash fallback for option keys";
	}
};

subtest 'get_args' => sub {
	reset_commands_state();

	define_command('args-test', {});
	prepare_command('args-test', 'first', 'second', 'third');

	my @args = get_args();
	is_deeply(\@args, ['first', 'second', 'third'], "list context returns args in order");

	dies_ok { my $h = scalar(get_args()) } "scalar context dies with 'hashref not yet implemented'";
};

subtest 'has_option' => sub {
	reset_commands_state();

	define_command('hasopt-test', {
		options => [
			'mode=s' => 'Mode',
			'flag'   => 'Flag',
			'maybe'  => 'Maybe',
		],
	});
	prepare_command('hasopt-test', '--mode', 'json', '--flag');

	# Existence tests
	ok( has_option('flag'),  "existing boolean option returns true");
	ok( has_option('mode'),  "existing string option returns true");
	not_ok( has_option('maybe'), "unset option returns false");
	not_ok( has_option('nope'),  "nonexistent option returns false");

	# Value tests
	ok( has_option('mode', 'json'),     "string match returns true");
	not_ok( has_option('mode', 'yaml'),     "string mismatch returns false");
	ok(     has_option('mode', qr/^js/),    "regex match returns true");
	not_ok( has_option('mode', qr/^xml/),   "regex mismatch returns false");
};

subtest 'option_defaults' => sub {
	reset_commands_state();

	define_command('defaults-test', {
		options => ['format=s' => 'Format'],
	});
	prepare_command('defaults-test', '--format', 'json');

	option_defaults(format => 'table', verbose => 0);
	is(get_options()->{format}, 'json', "existing option not overwritten");
	is(get_options()->{verbose}, 0, "new default applied");

	option_defaults(verbose => 1, extra => 'yes');
	is(get_options()->{verbose}, 0, "already-set default not overwritten");
	is(get_options()->{extra}, 'yes', "additional default applied");

	# undef value edge case: defined() check means undef IS overwritten
	append_options(maybe => undef);
	option_defaults(maybe => 'fallback');
	is(get_options()->{maybe}, 'fallback', "undef value IS overwritten by option_defaults");
};

subtest 'append_options' => sub {
	reset_commands_state();

	define_command('append-test', {
		options => ['flag' => 'Flag'],
	});
	prepare_command('append-test', '--flag');

	my $result = append_options(injected => 1, source => 'internal');
	is(ref($result), 'HASH', "returns hashref");
	is($result->{injected}, 1, "new key added");
	is($result->{source}, 'internal', "another new key added");

	# Overwrite existing
	append_options(flag => 0);
	ok(!get_options()->{flag}, "existing key overwritten");
};

# ============================================================================
# Block C: Option Parsing & Scope (Subtests 18-25)
# ============================================================================

subtest 'parse_options - type coercion' => sub {
	reset_commands_state();

	define_command('types-test', {
		options => [
			'str=s'    => 'String option',
			'num=i'    => 'Integer option',
			'opt:s'    => 'Optional string',
			'toggle!'  => 'Negatable boolean',
			'verbose+' => 'Incrementing',
		],
	});

	prepare_command('types-test', '--str', 'hello', '--num', '42', '--opt',
		'--toggle', '--verbose', '--verbose', '--verbose');

	my $opts = get_options();
	is($opts->{str}, 'hello', "=s captures string");
	is($opts->{num}, 42, "=i captures integer");
	is($opts->{opt}, '', ":s with no value gives empty string");
	is($opts->{toggle}, 1, "! boolean is true when set");
	is($opts->{verbose}, 3, "+ increments with each use");

	# Negated boolean
	reset_commands_state();
	define_command('neg-test', {
		options => ['toggle!' => 'Negatable'],
	});
	prepare_command('neg-test', '--no-toggle');
	is(get_options()->{toggle}, 0, "! negated with --no- prefix gives 0");

	# Integer coercion
	reset_commands_state();
	define_command('int-test', {
		options => ['count=i' => 'Count'],
	});
	prepare_command('int-test', '--count', '0');
	is(get_options()->{count}, 0, "=i preserves 0 as integer");
	ok(defined(get_options()->{count}), "=i with 0 is defined");
};

subtest 'parse_options - option_passthrough' => sub {
	reset_commands_state();

	define_command('passthru-test', {
		option_passthrough => 1,
		options => ['known' => 'Known option'],
	});

	prepare_command('passthru-test', '--known', '--unknown-opt', 'extra-arg');
	ok(get_options()->{known}, "known option parsed");

	my @args = get_args();
	ok((grep { $_ eq '--unknown-opt' } @args), "unknown option passed through to args");
};

subtest 'parse_options - option_require_order' => sub {
	reset_commands_state();

	define_command('reqorder-test', {
		option_require_order => 1,
		options => ['flag|f' => 'A flag', 'name=s' => 'Name'],
	});

	prepare_command('reqorder-test', '--flag', 'positional', '--name', 'should-be-arg');

	ok(get_options()->{flag}, "option before first non-option parsed");
	ok(!exists get_options()->{name}, "option after first non-option NOT parsed");

	my @args = get_args();
	is($args[0], 'positional', "first non-option becomes arg");
	ok((grep { $_ eq '--name' } @args), "--name ends up in args");
};

subtest 'parse_options - color and quiet extraction' => sub {
	reset_commands_state();

	define_command('colorquiet-test', {});

	{
		local $ENV{NOCOLOR};
		local $ENV{QUIET};

		prepare_command('colorquiet-test', '--no-color', '--quiet');
		is($ENV{NOCOLOR}, 'y', "--no-color sets NOCOLOR env var");
		is($ENV{QUIET}, 'y', "--quiet sets QUIET env var");

		# Verify these keys are removed from options
		ok(!exists get_options()->{color}, "color key removed from options");
		ok(!exists get_options()->{quiet}, "quiet key removed from options");
	}
};

subtest 'parse_options - double dash separator' => sub {
	reset_commands_state();

	define_command('doubledash-test', {
		options => ['flag' => 'A flag'],
	});

	prepare_command('doubledash-test', '--flag', '--', '--not-an-option', 'plain-arg');

	ok(get_options()->{flag}, "option before -- parsed normally");

	my @args = get_args();
	ok((grep { $_ eq '--not-an-option' } @args), "--not-an-option treated as positional after --");
	ok((grep { $_ eq 'plain-arg' } @args), "plain arg after -- also positional");
};

subtest 'has_scope - simple string' => sub {
	reset_commands_state();

	define_command('scope-env', { scope => 'env' });
	prepare_command('scope-env');

	ok( has_scope('env'),  "'env' matches scope 'env'");
	ok(!has_scope('repo'), "'repo' does not match scope 'env'");
	ok(!has_scope('kit'),  "'kit' does not match scope 'env'");
	ok(!has_scope('any'),  "'any' does not match scope 'env'");
};

subtest 'has_scope - any scope' => sub {
	reset_commands_state();

	define_command('scope-any', { scope => 'any' });
	prepare_command('scope-any');

	ok( has_scope('any'),      "'any' matches scope 'any'");
	ok(!has_scope('env'),      "'env' does not match scope 'any' (literal match)");
	ok(!has_scope('pipeline'), "'pipeline' does not match scope 'any'");
};

subtest 'has_scope - conditional array fragments' => sub {
	reset_commands_state();

	# Conditional scope: if --create is set, scope is 'empty'; otherwise 'env'
	# Both fragments must be conditional to prevent fallback matching
	define_command('cond-scope', {
		scope   => [
			['create', 'empty'],
			['!create', 'env'],
		],
		options => ['create' => 'Create mode'],
	});

	# Without --create: second fragment matches (negated condition true)
	prepare_command('cond-scope');
	ok( has_scope('env'),   "!create fragment matches 'env' when --create not set");
	ok(!has_scope('empty'), "create fragment does not match 'empty' when --create not set");

	# With --create: first fragment matches
	prepare_command('cond-scope', '--create');
	ok( has_scope('empty'), "create fragment matches 'empty' when --create set");
	ok(!has_scope('env'),   "!create fragment does not match 'env' when --create set");

	# Value comparison: opt_name=value
	reset_commands_state();
	define_command('val-scope', {
		scope   => [
			['mode=kit', 'kit'],
			['!mode=kit', 'repo'],
		],
		options => ['mode=s' => 'Mode'],
	});

	prepare_command('val-scope', '--mode', 'kit');
	ok( has_scope('kit'),  "value comparison matches when option equals value");
	ok(!has_scope('repo'), "negated value comparison does not match");
};

subtest 'has_scope - fragments are OR-ed, not first-match-wins' => sub {
	reset_commands_state();

	# The subtest above notes that "both fragments must be conditional to
	# prevent fallback matching" -- this is the behaviour that forces it,
	# and until now nothing asserted it.
	#
	# A fragment whose CONDITIONS hold but whose SCOPES do not cover the
	# request does not decide the answer; evaluation continues to the next
	# fragment.  A bare string fragment is unconditional wherever it sits,
	# so it is reached even when an earlier conditional fragment matched.
	define_command('or-scope', {
		scope   => [
			['foo', 'env'],
			'repo',
		],
		options => ['foo' => 'Foo mode'],
	});

	prepare_command('or-scope', '--foo');
	ok(has_scope('env'),
		"the conditional fragment matches its own scope");
	ok(has_scope('repo'),
		"the bare fragment is still reached -- first-match-wins would say no");

	# And without the option, the conditional fragment is simply skipped.
	prepare_command('or-scope');
	ok(!has_scope('env'), "conditional fragment does not apply when --foo is unset");
	ok( has_scope('repo'), "bare fragment applies regardless");
};

# ============================================================================
# Block D: Environment, Help, Constants & at_exit (Subtests 26-36)
# ============================================================================

subtest 'build_command_environment - bosh-env' => sub {
	reset_commands_state();

	define_command('boshenv-test', {
		option_group => Genesis::Commands::ENV_OPTIONS,
	});

	{
		local $ENV{GENESIS_BOSH_ENVIRONMENT};
		prepare_command('boshenv-test', '--bosh-env', 'my-director');
		build_command_environment();

		is($ENV{GENESIS_BOSH_ENVIRONMENT}, 'my-director', "bosh-env sets GENESIS_BOSH_ENVIRONMENT");
		ok(!exists get_options()->{'bosh-env'}, "bosh-env removed from options");
	}
};

subtest 'build_command_environment - cpi' => sub {
	reset_commands_state();

	define_command('cpi-test', {
		option_group => Genesis::Commands::ENV_OPTIONS,
	});

	{
		local $ENV{GENESIS_TESTING_BOSH_CPI};
		prepare_command('cpi-test', '--cpi', 'vsphere');
		build_command_environment();

		is($ENV{GENESIS_TESTING_BOSH_CPI}, 'vsphere', "cpi sets GENESIS_TESTING_BOSH_CPI");
	}
};

subtest 'build_command_environment - config expansion' => sub {
	reset_commands_state();

	define_command('config-test', {
		option_group => Genesis::Commands::ENV_OPTIONS,
	});

	# Create a temp file for the config path
	my $config_file = workdir() . "/test-cloud-config.yml";
	put_file($config_file, "--- {}");
	my $abs_config = abs_path($config_file);

	{
		local $ENV{GENESIS_CLOUD_CONFIG};
		prepare_command('config-test', '--config', "cloud=$config_file");
		build_command_environment();

		is($ENV{GENESIS_CLOUD_CONFIG}, $abs_config, "cloud config sets GENESIS_CLOUD_CONFIG");
	}

	# Runtime config with name
	reset_commands_state();
	define_command('config-test2', {
		option_group => Genesis::Commands::ENV_OPTIONS,
	});

	{
		local $ENV{GENESIS_RUNTIME_CONFIG_myname};
		prepare_command('config-test2', '--config', "runtime\@myname=$config_file");
		build_command_environment();

		is($ENV{GENESIS_RUNTIME_CONFIG_myname}, $abs_config,
			"runtime\@name config sets GENESIS_RUNTIME_CONFIG_myname");
	}

	# Default type (no prefix = cloud)
	reset_commands_state();
	define_command('config-test3', {
		option_group => Genesis::Commands::ENV_OPTIONS,
	});

	{
		local $ENV{GENESIS_CLOUD_CONFIG};
		prepare_command('config-test3', '--config', $config_file);
		build_command_environment();

		is($ENV{GENESIS_CLOUD_CONFIG}, $abs_config,
			"bare path defaults to cloud config");
	}
};

subtest 'build_command_environment - spruce-log error' => sub {
	reset_commands_state();

	define_command('spruce-err', {
		option_group => Genesis::Commands::ENV_OPTIONS,
		options => ['spruce-log=s' => 'Spruce log level'],
	});

	prepare_command('spruce-err', '--spruce-log', 'invalid');

	throws_ok { build_command_environment() }
		qr/spruce-log is expected to be one of TRACE or DEBUG/,
		"invalid spruce-log value bails";
};

subtest 'command_help - exits 0' => sub {
	reset_commands_state();

	define_command('help-test', {
		summary        => 'A help test command',
		function_group => Genesis::Commands::GENESIS,
	});

	my ($stdout, $stderr) = output_from {
		exits_zero { command_help() } "command_help with no message exits 0";
	};

	like($stderr, qr/help-test/, "help output mentions registered command");
};

subtest 'command_help - exits nonzero with message' => sub {
	reset_commands_state();

	define_command('help-err', { summary => 'Error test' });

	my ($stdout, $stderr) = output_from {
		exits_nonzero { command_help("Unrecognized command 'foo'") }
			"command_help with message exits nonzero";
	};

	like($stderr, qr/Unrecognized command/, "error message appears in output");
};

subtest 'command_usage - exits 0 full help' => sub {
	reset_commands_state();

	define_command('usage-test', {
		summary     => 'Usage test command',
		description => 'A detailed usage description',
		options     => ['verbose|v' => 'Verbose output'],
	});
	prepare_command('usage-test');

	my ($stdout, $stderr) = output_from {
		exits_zero { command_usage(0) } "command_usage(0) exits 0";
	};

	like($stderr, qr/Usage test command/, "output includes command summary");
	like($stderr, qr/verbose/, "output includes option listing");
};

subtest 'command_usage - a deprecated command says so, naming its replacement' => sub {
	reset_commands_state();

	define_command('old-way', {
		summary    => 'The old way',
		deprecated => 'new-way',
	});
	define_command('gone-way', {
		summary    => 'Going away',
		deprecated => '',
	});
	define_command('current-way', {
		summary => 'The current way',
	});

	prepare_command('old-way');
	my (undef, $stderr) = output_from {exits_zero {command_usage(0)} 'help exits 0'};
	like($stderr, qr/Deprecated.*will be removed.*new-way/s,
		'the help says it is deprecated and names the replacement');

	prepare_command('gone-way');
	(undef, $stderr) = output_from {exits_zero {command_usage(0)} 'help exits 0'};
	like($stderr, qr/Deprecated.*will be removed/s, 'and says so with no replacement too');
	unlike($stderr, qr/replaced by/, 'naming none');

	prepare_command('current-way');
	(undef, $stderr) = output_from {exits_zero {command_usage(0)} 'help exits 0'};
	unlike($stderr, qr/Deprecated/, 'a current command says nothing of it');
};

subtest 'command_usage - a retired command says so, with its reason' => sub {
	reset_commands_state();

	define_command('gone-for-good', {
		summary => 'Long gone',
		retired => 'Use new-way instead.',
	});
	prepare_command('gone-for-good');
	my (undef, $stderr) = output_from {exits_zero {command_usage(0)} 'help exits 0'};
	like($stderr, qr/Retired:.*no longer runs.*Use new-way instead/s,
		'the help says it is retired and gives the reason');
};

subtest 'command_usage - exits nonzero with error' => sub {
	reset_commands_state();

	define_command('usage-err', {
		summary => 'Usage error test',
		options => ['flag' => 'A flag'],
	});
	prepare_command('usage-err');

	my ($stdout, $stderr) = output_from {
		exits_nonzero { command_usage(1, "missing required argument") }
			"command_usage(1, msg) exits nonzero";
	};

	# NOTE: under_test() is true ($ENV{GENESIS_TESTING}), so the error
	# message path (fatal + brief hint) is skipped. Instead, the full
	# usage screen is shown and exit($rc) is called. The error message
	# content cannot be verified in the test harness.
	like($stderr, qr/Usage error test/, "full usage shown even with error rc under test");
};

subtest 'show_global_options' => sub {
	reset_commands_state();

	my ($stdout, $stderr) = output_from {
		exits_zero { show_global_options() } "show_global_options exits 0";
	};

	like($stderr, qr/Global Options/, "output contains Global Options heading");
	like($stderr, qr/--help/, "output lists --help option");
};

subtest 'at_exit' => sub {
	reset_commands_state();

	my $hook_count = scalar(@$Genesis::Commands::END_HOOKS);
	is($hook_count, 0, "END_HOOKS starts empty after reset");

	at_exit(sub { 1 });
	is(scalar(@$Genesis::Commands::END_HOOKS), 1, "one callback registered");

	at_exit(sub { 2 });
	is(scalar(@$Genesis::Commands::END_HOOKS), 2, "two callbacks registered");
};

subtest 'every function group names a module that exists' => sub {
	for my $group (qw/ENVIRONMENT BOSH INFO REPOSITORY KIT PIPELINE GENESIS UTILITY DEPRECATED DEV WIP/) {
		my $module = Genesis::Commands->can($group)->()->{module};
		ok(-f "lib/Genesis/Commands/$module.pm", "$group names module $module, which exists");
	}
};

subtest 'a work-in-progress command with no function of its own reaches its handler' => sub {
	reset_commands_state();
	define_command('deployments', {function_group => Genesis::Commands::WIP});
	throws_ok {
		$Genesis::Commands::RUN{deployments}->()
	} qr/not yet fully implemented/, "the handler's own message is reached";
};

subtest 'constants' => sub {
	# Function group constants
	is(ref(Genesis::Commands::ENVIRONMENT), 'HASH', "ENVIRONMENT is a hashref");
	is(Genesis::Commands::ENVIRONMENT->{order}, 0, "ENVIRONMENT order is 0");
	is(Genesis::Commands::ENVIRONMENT->{module}, 'Env', "ENVIRONMENT module is 'Env'");
	is(Genesis::Commands::ENVIRONMENT->{label}, 'Environment Management', "ENVIRONMENT label correct");

	is(ref(Genesis::Commands::GENESIS), 'HASH', "GENESIS is a hashref");
	is(Genesis::Commands::GENESIS->{order}, 6, "GENESIS order is 6");
	is(Genesis::Commands::GENESIS->{module}, 'Core', "GENESIS module is 'Core'");

	is(ref(Genesis::Commands::DEPRECATED), 'HASH', "DEPRECATED is a hashref");
	ok(Genesis::Commands::DEPRECATED->{order} < 0, "DEPRECATED has negative order (hidden)");

	# Option group constants
	is(Genesis::Commands::BLANK_OPTIONS, 0, "BLANK_OPTIONS is 0");
	is(Genesis::Commands::BASE_OPTIONS, 1, "BASE_OPTIONS is 1");
	is(Genesis::Commands::REPO_OPTIONS, 2, "REPO_OPTIONS is 2");
	is(Genesis::Commands::ENV_OPTIONS, 3, "ENV_OPTIONS is 3");
};

# ============================================================================
# Retired-command dispatch
# ============================================================================

subtest 'retired command - run_command refuses and function not invoked' => sub {
	reset_commands_state();

	my $ran = 0;
	# The sub dies after setting the flag so run_command's own exit 0
	# doesn't escape throws_ok in the RED path where the check is absent.
	define_command('retired-cmd', {
		retired => "This command has been retired. Migrate the pipeline first.",
	}, sub { $ran = 1; die "sub should not have been invoked when retired\n" });

	prepare_command('retired-cmd');

	quietly {
		throws_ok { run_command() }
			qr/retired-cmd.*retired.*cannot be run/is,
			'run_command bails when the command is marked retired';
	};
	is($ran, 0, 'the command function is not invoked when retired');
};

subtest 'retired command - registry still records the command' => sub {
	reset_commands_state();

	define_command('retired-visible', {
		retired => "gone in v3.2",
	}, sub { });

	ok(has_command('retired-visible'),
		'has_command() still returns true so --help can annotate the command');
	is(scalar(grep { $_ eq 'retired-visible' } commands()), 1,
		'commands() lists the retired command');
};

subtest 'retired command - hidden from command_help listing' => sub {
	reset_commands_state();

	define_command('visible-cmd', {
		summary        => 'A visible command',
		function_group => Genesis::Commands::GENESIS,
	});
	define_command('retired-cmd', {
		summary        => 'A retired command',
		function_group => Genesis::Commands::GENESIS,
		retired        => "gone in v3.2",
	}, sub { });

	my ($stdout, $stderr) = output_from {
		exits_zero { command_help() } "command_help exits 0";
	};

	like($stderr,   qr/visible-cmd/,  "non-retired commands appear in help");
	unlike($stderr, qr/retired-cmd/,  "retired commands do not appear in help");
};

subtest 'retired command - surfaced by help --all (parallel to DEPRECATED)' => sub {
	reset_commands_state();

	define_command('visible-cmd', {
		summary        => 'A visible command',
		function_group => Genesis::Commands::GENESIS,
	});
	define_command('retired-cmd', {
		summary        => 'A retired command',
		function_group => Genesis::Commands::GENESIS,
		retired        => "gone in v3.2",
	}, sub { });

	# Simulate `genesis help --all`
	$Genesis::Commands::COMMAND_OPTIONS = { all => 1 };

	my ($stdout, $stderr) = output_from {
		exits_zero { command_help() } "command_help --all exits 0";
	};

	like($stderr, qr/visible-cmd/,
		"non-retired commands still appear under --all");
	like($stderr, qr/retired-cmd/,
		"retired commands are surfaced under --all");
};

subtest 'define_command - a misspelled branch class is rejected' => sub {
	reset_commands_state();

	# The row pins the first of the two branch-class guards in
	# define_command, the one that compares the declared class with
	# PRE_DEPLOY and with DEPLOYED_STATE and calls bug when it matches
	# neither.  It cannot be shown red first: the guard and the attribute
	# arrived together, and a tree without the guard has no attribute for a
	# registration to misspell.  What it catches is a guard relaxed to a
	# truth test, which would let 'pre_deploy' through to a gate that reads
	# it, finds it equal to neither class, and refuses nothing at all.
	quietly {
		throws_ok {
			define_command('misclassed-cmd', {
				summary      => 'A command with a class nobody defined',
				branch_class => 'pre_deploy',
			}, sub { })
		} qr/branch class/i,
			'define_command dies when the declared class is not one of the two';
	};
};

subtest 'define_command - a branch target with no class is rejected' => sub {
	reset_commands_state();

	# The row pins the second guard, the one that calls bug when
	# branch_target is set and branch_class is not.  A target says which
	# branch a command switches to inside its own session, and the gate
	# reads it only for a command it is already gating, so a target declared
	# without a class is an exemption from a gate that was never going to
	# run.  This row catches a guard dropped as redundant.
	quietly {
		throws_ok {
			define_command('targeted-cmd', {
				summary       => 'A command that exempts itself from nothing',
				branch_target => 'control',
			}, sub { })
		} qr/branch target without a branch class/i,
			'define_command dies when a branch target carries no class';
	};
};

subtest 'define_command - a branch target nobody reads is rejected' => sub {
	reset_commands_state();

	# The third guard.  The gate compares a declared target with control
	# and with nothing else, so a command declaring any other target is
	# exempt from nothing while its registration reads as though it had
	# exempted itself.  A target spelt 'main' by a repository whose control
	# branch happens to be main is the way that arrives in practice, and it
	# would be gated as an ordinary pre-deploy command and refused on the
	# branch it goes to of its own accord.
	quietly {
		throws_ok {
			define_command('mistargeted-cmd', {
				summary       => 'A command aimed at a branch the gate never reads',
				branch_class  => Genesis::Commands::PRE_DEPLOY(),
				branch_target => 'main',
			}, sub { })
		} qr/branch target/i,
			'define_command dies when the declared target is not control';
	};

	# The one legal target still registers, so the guard refuses a value
	# rather than the attribute.
	quietly {
		lives_ok {
			define_command('targeted-ok-cmd', {
				summary       => 'A command that takes itself to control',
				branch_class  => Genesis::Commands::PRE_DEPLOY(),
				branch_target => 'control',
			}, sub { })
		} 'define_command accepts control as a branch target';
	};
};

subtest 'define_command - a commit outside the class is rejected' => sub {
	reset_commands_state();

	# Only the pre-deploy assertion asks whether a command commits on
	# control, so the attribute on any other registration is read by
	# nobody.  A command that declared it outside the class would read as
	# though it had been exempted from the control_requires_pr refusal
	# while never being subject to it, which is the same failure the
	# target guards above rule out.
	quietly {
		throws_ok {
			define_command('committing-cmd', {
				summary => 'A command that commits where nobody asks',
				commits => 1,
			}, sub { })
		} qr/commits on control without/i,
			'define_command dies when a commit carries no pre-deploy class';
	};

	# The deployed-state class is a class, and still the wrong one,
	# because that gate opens a session and asks nothing about commits, so
	# the guard refuses the pairing rather than the bare absence of a
	# class.
	quietly {
		throws_ok {
			define_command('committing-deployed-cmd', {
				summary      => 'A command that commits under the other class',
				branch_class => Genesis::Commands::DEPLOYED_STATE(),
				commits      => 1,
			}, sub { })
		} qr/commits on control without/i,
			'define_command dies when a commit carries the other class';
	};

	# The pairing the gate reads still registers, so the guard refuses a
	# combination rather than the attribute.
	quietly {
		lives_ok {
			define_command('committing-ok-cmd', {
				summary      => 'A command that commits on control',
				branch_class => Genesis::Commands::PRE_DEPLOY(),
				commits      => 1,
			}, sub { })
		} 'define_command accepts a commit declared with the pre-deploy class';
	};
};

subtest 'define_command - a fast-forward outside the class is rejected' => sub {
	reset_commands_state();

	# The gate reads branch_fast_forward only for a command it is already
	# gating under the deployed-state class, so the attribute on any other
	# registration is read by nobody while the registration reads as though
	# the command moved a ref it never touches.  A command declaring it with
	# no class at all is how that arrives: the author means "this one brings
	# its branch forward" and the gate never runs.
	#
	# Like the guards above it, this one cannot be shown red first: the
	# guard and the attribute arrived together, and a tree without the guard
	# has no attribute for a registration to misdeclare.  What it catches is
	# the guard relaxed or dropped, which lets the misdeclaration through.
	quietly {
		throws_ok {
			define_command('forwarding-cmd', {
				summary             => 'A command that moves a ref nobody gates',
				branch_fast_forward => 1,
			}, sub { })
		} qr/fast-forwards its deployment branch without/i,
			'define_command dies when a fast-forward carries no class';
	};

	# The pre-deploy class is a class and still the wrong one, because that
	# gate switches to control and asks nothing about a deployment branch,
	# so the guard refuses the pairing rather than the bare absence of a
	# class.
	quietly {
		throws_ok {
			define_command('forwarding-pre-cmd', {
				summary             => 'A command that moves a ref under the other class',
				branch_class        => Genesis::Commands::PRE_DEPLOY(),
				branch_fast_forward => 1,
			}, sub { })
		} qr/fast-forwards its deployment branch without/i,
			'define_command dies when a fast-forward carries the other class';
	};

	# The pairing the gate reads still registers, so the guard refuses a
	# combination rather than the attribute.
	quietly {
		lives_ok {
			define_command('forwarding-ok-cmd', {
				summary             => 'A command that brings its branch forward',
				branch_class        => Genesis::Commands::DEPLOYED_STATE(),
				branch_fast_forward => 1,
			}, sub { })
		} 'define_command accepts a fast-forward declared with the deployed-state class';
	};
};

subtest 'define_command - retired + deprecated together is rejected' => sub {
	reset_commands_state();

	quietly {
		throws_ok {
			define_command('confused-cmd', {
				retired    => "gone",
				deprecated => "replacement",
			}, sub { })
		} qr/retired.*deprecated|deprecated.*retired/i,
			'define_command dies when both retired and deprecated are set';
	};
};

# ============================================================================
# Subcommand collections
# ============================================================================
#
# A command that declares `subcommands` is a collection: `genesis fleet
# launch` runs the command `fleet-launch`.  The command line is rewritten to
# the command's own name before anything reads it, so every reader after
# that, an embedded copy that predates the form among them, sees the name
# it has always known.

# A small family shaped as a real one is: two members named for the
# collection, a command in its own right that the collection also lists, an
# alias word, and a command of its own whose name and alias are words the
# collection uses for something else.
sub define_fleet {
	my (%extra) = @_;
	reset_commands_state();
	define_command('help', {summary => 'Help.'}, sub { });
	define_command('fleet', {
		summary     => 'Run the fleet.',
		usage       => 'fleet <subcommand> [<options and args...>]',
		subcommands => [
			'Setup' => ['launch|go' => 'fleet-launch', dock => 'dock'],
			'Watch' => [status => 'fleet-status'],
		],
		%extra,
	});
	define_command('fleet-launch', {
		summary      => 'Launch the fleet.',
		branch_class => Genesis::Commands::PRE_DEPLOY(),
	}, sub { });
	# It takes no arguments and says so, which is what a collection goes by
	# where it is the default and a stray word follows.
	define_command('fleet-status', {summary => 'Say where the fleet is.', arguments => []}, sub { });
	define_command('dock', {summary => 'Dock one ship.', scope => 'env'}, sub { });
	define_command('go', {summary => 'Go somewhere else.', alias => 'status'}, sub { });
}

subtest 'a collection - the command line is rewritten to the command it names' => sub {
	define_fleet();
	my $canon = sub {[Genesis::Commands::canonical_command_line(@_)]};

	is_deeply $canon->(qw(fleet launch --now x)), [qw(fleet-launch --now x)],
		'a member is called by its own name, and what follows it is untouched';
	is_deeply $canon->(qw(fleet go)), [qw(fleet-launch)],
		'an alias word names the same command';
	is_deeply $canon->(qw(fleet dock a)), [qw(dock a)],
		'a command listed under its own name is called by that name';
	is_deeply $canon->(qw(fleet status)), [qw(fleet-status)],
		'the word is the collection\'s own, though a command elsewhere has it as an alias';
	is_deeply $canon->(qw(go)), [qw(go)],
		'and that command is still itself where it is called on its own';

	is_deeply $canon->(qw(us-east fleet status)), [qw(us-east fleet-status)],
		'an environment before the collection is left where it is';
	is_deeply $canon->(qw(-C some/path fleet status)), [qw(-C some/path fleet-status)],
		'so is -C and its path';
	is_deeply $canon->(qw(@east fleet status)), [qw(@east fleet-status)],
		'and an @ pattern';
	for my $override (map {"--$_"} Genesis::Commands::BRANCH_OVERRIDES) {
		is_deeply $canon->($override, qw(main fleet status)), [$override, qw(main fleet-status)],
			"and $override with its branch";
	}
	is_deeply $canon->(qw(-q fleet launch)), [qw(-q fleet-launch)],
		'and an option that takes no value';

	is_deeply $canon->(qw(-C fleet launch)), [qw(-C fleet launch)],
		'a directory named for the collection is -C\'s value, not the collection';
	is_deeply $canon->(qw(--use-embed-branch fleet status)), [qw(--use-embed-branch fleet status)],
		'nor is a branch named for it';
	is_deeply $canon->(qw(dock fleet launch)), [qw(dock fleet launch)],
		'nor is an argument to another command';

	is_deeply $canon->(qw(fleet sink)), [qw(fleet sink)],
		'a word the collection does not list is left for it to refuse';
	is_deeply $canon->(qw(fleet -n launch)), [qw(fleet -n launch)],
		'and so is a subcommand that does not come straight after it';
	is_deeply $canon->(qw(fleet)), [qw(fleet)], 'and the collection alone';
	is_deeply $canon->(), [], 'and nothing at all';

	is_deeply $canon->(qw(help fleet launch)), [qw(help fleet-launch)],
		'help for a subcommand is help for the command it names';
	is_deeply $canon->(qw(help fleet)), [qw(help fleet)], 'help for the collection is its own';
	is_deeply $canon->(qw(help -A fleet launch)), [qw(help -A fleet launch)],
		'and help reads only the word straight after it';

	reset_commands_state();
	is_deeply $canon->(qw(fleet launch)), [qw(fleet launch)],
		'with no commands registered, nothing is rewritten and nothing fails';
};

# A collection may name one of its subcommands as the default.  The word
# straight after the collection still decides: where it is a subcommand, that
# is what runs.  Otherwise the default runs, with whatever follows.
subtest 'a collection - a default subcommand runs where none is given' => sub {
	my $canon = sub {[Genesis::Commands::canonical_command_line(@_)]};

	# A default that takes no arguments.
	define_fleet(default_subcommand => 'status');
	is_deeply $canon->(qw(fleet)), [qw(fleet-status)], 'alone, the collection is its default';
	is_deeply $canon->(qw(fleet --json)), [qw(fleet-status --json)], 'options alone are the default\'s';
	is_deeply $canon->(qw(us-east fleet)), [qw(us-east fleet-status)], 'with an environment before it';
	is_deeply $canon->(qw(fleet -C some/path)), [qw(fleet-status -C some/path)],
		'-C and its path are not a word of their own';
	is_deeply $canon->(qw(fleet launch x)), [qw(fleet-launch x)], 'a subcommand straight after it still decides';
	is_deeply $canon->(qw(fleet status --json)), [qw(fleet-status --json)], 'the default can be named outright';

	for my $flag (qw(-h -hh --help --help-full --helpful --help-globals)) {
		is_deeply $canon->('fleet', $flag), ['fleet', $flag],
			"$flag straight after it is for the collection's own help";
	}
	is_deeply $canon->(qw(fleet --json -h)), [qw(fleet-status --json -h)],
		'a help flag further on is the default\'s';
	is_deeply $canon->(qw(help fleet)), [qw(help fleet)], 'and help for the collection is the collection\'s';

	is_deeply $canon->(qw(fleet sink)), [qw(fleet sink)],
		'a stray word, where the default takes none, is left for the collection to refuse';
	is_deeply $canon->(qw(fleet -n launch)), [qw(fleet -n launch)],
		'and so is a subcommand that is not straight after it';

	# A default that takes arguments: a word that is no subcommand is its own.
	define_fleet(default_subcommand => 'dock');
	is_deeply $canon->(qw(fleet)), [qw(dock)], 'alone, the collection is that default';
	is_deeply $canon->(qw(fleet berth-9)), [qw(dock berth-9)], 'a word that is no subcommand is its argument';
	is_deeply $canon->(qw(fleet -v berth-9)), [qw(dock -v berth-9)], 'with its options';
	is_deeply $canon->(qw(fleet -v launch)), [qw(dock -v launch)],
		'a subcommand\'s word after an option is an argument too, the adjacent word being what decides';
	is_deeply $canon->(qw(fleet launch)), [qw(fleet-launch)], 'straight after the collection it is the subcommand';
	is_deeply $canon->(qw(fleet dock launch)), [qw(dock launch)],
		'and is given to the default by naming the default first';
	is_deeply $canon->(qw(fleet -h)), [qw(fleet -h)], 'a help flag straight after it is still the collection\'s';

	# With none declared, nothing here applies.
	define_fleet();
	is_deeply $canon->(qw(fleet)), [qw(fleet)], 'a collection with no default is left as it is';
	is_deeply $canon->(qw(fleet --json)), [qw(fleet --json)], 'whatever follows it';

	quietly {
		throws_ok {define_fleet(default_subcommand => 'sink')}
			qr/fleet.*default subcommand.*sink.*not one of its subcommands/s,
			'a default that is none of the collection\'s words is rejected as it is declared';
	};

	define_fleet(default_subcommand => 'status');
	prepare_command('fleet');
	my (undef, $usage) = output_from {exits_zero {command_usage(0)} 'the collection\'s help still renders'};
	like $usage, qr/With no subcommand, .*fleet.* runs status\./s, 'and says which subcommand runs where none is given';

	prepare_command('fleet', 'sink');
	quietly {
		throws_ok {run_command()} qr/sink.*is not a subcommand of.*fleet/s,
			'a stray word it was left to refuse is refused as before';
	};
};

subtest 'a collection - which commands it hides, and what it calls them' => sub {
	define_fleet();

	is Genesis::Commands::collection_of('fleet-launch'), 'fleet',
		'a command named for the collection is its member';
	is Genesis::Commands::collection_of('fleet-status'), 'fleet', 'each of them';
	is Genesis::Commands::collection_of('dock'), undef,
		'a command it lists under another name is a command in its own right';
	is Genesis::Commands::collection_of('fleet'), undef, 'and so is the collection';

	is_deeply Genesis::Commands::subcommand_words('fleet'),
		{launch => 'fleet-launch', go => 'fleet-launch', dock => 'dock', status => 'fleet-status'},
		'every word, alias words among them, maps to its command';
	is Genesis::Commands::subcommand_words('dock'), undef,
		'a command that is no collection has none';
};

subtest 'a collection - the rules a declaration is held to' => sub {
	my $rejected = sub {
		my ($why, $match, $code) = @_;
		quietly {throws_ok {$code->()} $match, $why};
	};

	$rejected->('a word listed twice is rejected as the collection is declared',
		qr/fleet.*lists the word.*launch.*more than once/s, sub {
			reset_commands_state();
			define_command('fleet', {subcommands => [
				'One' => [launch => 'fleet-launch'],
				'Two' => ['go|launch' => 'fleet-status'],
			]});
		});

	$rejected->('so is a list that is not headings and their commands',
		qr/fleet.*subcommands/s, sub {
			reset_commands_state();
			define_command('fleet', {subcommands => {launch => 'fleet-launch'}});
		});

	for my $property (
		[branch_class  => Genesis::Commands::PRE_DEPLOY()],
		[refresh       => (Genesis::Commands::REFRESH_MODES())[0], branch_class => Genesis::Commands::PRE_DEPLOY()],
		[branch_target => (Genesis::Commands::BRANCH_TARGETS())[0], branch_class => Genesis::Commands::PRE_DEPLOY()],
	) {
		my ($name, @props) = ($property->[0], @$property);
		$rejected->("so is a collection that declares $name, which belongs to the command that runs",
			qr/fleet.*collection.*\Q$name\E/s, sub {define_fleet(@props)});
	}

	$rejected->('a subcommand that names no registered command is rejected on first use',
		qr/fleet.*sink.*fleet-sink.*not a command/s, sub {
			reset_commands_state();
			define_command('fleet', {subcommands => ['Setup' => [sink => 'fleet-sink']]});
			Genesis::Commands::subcommand_words('fleet');
		});

	$rejected->('so is a command named for the collection that it does not list',
		qr/fleet-extra.*not listed.*fleet/s, sub {
			define_fleet();
			define_command('fleet-extra', {summary => 'Forgotten.'}, sub { });
			Genesis::Commands::subcommand_words('fleet');
		});

	$rejected->('and a command that would be a member of two collections',
		qr/fleet-wing-launch.*fleet.*fleet-wing|fleet-wing-launch.*fleet-wing.*fleet/s, sub {
			reset_commands_state();
			define_command('fleet', {subcommands => ['All' => [wing => 'fleet-wing-launch']]});
			define_command('fleet-wing', {subcommands => ['All' => [launch => 'fleet-wing-launch']]});
		});

	define_fleet();
	lives_ok {Genesis::Commands::check_collections()} 'a family declared as it should be passes';
};

subtest 'a collection - genesis help lists it, not its members' => sub {
	define_fleet();

	my (undef, $listing) = output_from {
		exits_zero {command_help()} 'command_help exits 0';
	};
	like   $listing, qr/^\s*\S*\s+fleet \.\.\.\s+Run the fleet\./m, 'the collection has a line';
	unlike $listing, qr/fleet-launch|fleet-status/,           'its members have none';
	like   $listing, qr/^\s*\S*\s+dock\s+Dock one ship\./m,
		'a command it lists under another name keeps its own';

	$Genesis::Commands::COMMAND_OPTIONS = {all => 1};
	(undef, $listing) = output_from {
		exits_zero {command_help()} 'command_help --all exits 0';
	};
	like $listing, qr/fleet-launch\s+Launch the fleet\./, '--all shows the members';
	like $listing, qr/fleet-status\s+Say where the fleet is\./, 'each of them';
};

# A collection answers anywhere, so that its help can be had anywhere, but
# that is not where it does anything.  Its line is marked for the contexts
# its subcommands run in.
subtest 'a collection - it is marked for the contexts its subcommands run in' => sub {
	reset_commands_state();
	define_command('yard', {
		summary     => 'Run the yard.',
		subcommands => ['All' => [berth => 'yard-berth', survey => 'yard-survey']],
	});
	define_command('yard-berth',  {summary => 'Berth one ship.',  scope => 'env'},  sub { });
	define_command('yard-survey', {summary => 'Survey the yard.', scope => 'repo'}, sub { });
	define_command('anywhere',    {summary => 'Run anywhere.'}, sub { });

	my (undef, $listing) = output_from {
		exits_zero {command_help()} 'command_help exits 0';
	};
	like $listing, qr/^ER   \s*yard \.\.\.\s+Run the yard\./m,
		'an environment and a repository, which is where its two subcommands run';
	like $listing, qr/^ERKN \s*anywhere\s+Run anywhere\./m,
		'where a command that is no collection, and runs anywhere, is marked for them all';
};

# The key to the marks listed a fifth context, P, "Can only be run in a
# Genesis pipeline by task running on a Concourse worker".  The commands that
# ran there are retired, and a command that no longer runs has no context to
# run in.  The mark and its line are gone, and the marks are four wide.
subtest 'command_help - the key to the marks has the four contexts a command runs in' => sub {
	reset_commands_state();
	define_command('anywhere', {summary => 'Run anywhere.'}, sub { });
	define_command('old-task', {
		summary => 'Ran in a task.',
		scope   => 'pipeline',
		retired => 'It ran in a pipeline task.',
	}, sub { });

	$Genesis::Commands::COMMAND_OPTIONS = {all => 1};
	my (undef, $listing) = output_from {
		exits_zero {command_help()} 'command_help --all exits 0';
	};
	like $listing, qr/^E    Targets a Genesis environment file/m, 'E, in the first place';
	like $listing, qr/^ R   Must be run in a Genesis Environment repository/m, 'R, in the second';
	like $listing, qr/^  K  Must be run in a Genesis Kit repository/m, 'K, in the third';
	like $listing, qr/^   N Cannot be run in an existing Genesis Environment or Kit/m, 'N, in the fourth';
	unlike $listing, qr/Concourse worker|^\s*P\s+Can only be run/m, 'and no P, for a pipeline task';

	like $listing, qr/^ERKN anywhere\s+Run anywhere\./m,
		'a command that runs anywhere is marked for the four, its name one space on';
	like $listing, qr/^ {5}old-task\s+Ran in a task\./m,
		'and a retired command that ran in a task carries no mark';
};

# A collection's help lists its subcommands with their marks, and said
# nothing of what a mark means: the key was drawn inside the list of all
# commands and nowhere else.  It is drawn above the subcommands too, for the
# contexts they run in and no others.
subtest 'a collection - its help has the key to the marks its subcommands carry' => sub {
	reset_commands_state();
	define_command('yard', {
		summary     => 'Run the yard.',
		subcommands => ['All' => [berth => 'yard-berth', survey => 'yard-survey']],
	});
	define_command('yard-berth',  {summary => 'Berth one ship.',  scope => 'env'},  sub { });
	define_command('yard-survey', {summary => 'Survey the yard.', scope => 'repo'}, sub { });
	prepare_command('yard');

	my (undef, $usage) = output_from {
		exits_zero {command_usage(0)} 'the collection\'s help exits 0';
	};
	like $usage, qr/^Context:\s*$/m, 'it has the key';
	like $usage, qr/^E    Targets a Genesis environment file/m, 'with E, which one subcommand carries';
	like $usage, qr/^ R   Must be run in a Genesis Environment repository/m, 'and R, which the other does';
	unlike $usage, qr/Genesis Kit repository\.|Cannot be run in an existing/,
		'and not K or N, which none of them carries';

	my ($key_at, $list_at) = (index($usage, 'Context:'), index($usage, 'Berth one ship.'));
	ok $key_at >= 0 && $list_at > $key_at, 'above the subcommands it is the key to';
	like $usage, qr/^E    berth\s+Berth one ship\./m, 'whose marks stand in the places the key gives them';
	like $usage, qr/^ R   survey\s+Survey the yard\./m, 'each of them';
};

# A collection is a command that holds other commands, and in the list of all
# commands it read as any other: the same green.  Its name is drawn in the
# darker green the binary's own name has in the usage line, and in italics,
# so the commands that have subcommands under them stand out from the ones
# that do not.  Both, since italics are not drawn under tmux and the colour
# then carries it alone.  Asked of the line as it is written, the colour
# being markup until printed.
subtest 'a collection - its name is drawn apart from a plain command\'s' => sub {
	reset_commands_state();
	define_command('yard', {
		summary     => 'Run the yard.',
		subcommands => ['All' => [berth => 'yard-berth']],
	});
	define_command('yard-berth', {summary => 'Berth one ship.', scope => 'env'}, sub { });
	define_command('anywhere',   {summary => 'Run anywhere.'}, sub { });

	my $line = sub {Genesis::Commands::_command_list_line(@_, width => 10)};
	like $line->('yard'), qr/#gi\{yard\}/, 'a collection\'s name is the darker green, in italics';
	unlike $line->('yard'), qr/#G\w*\{yard\}/, 'and not the green of a plain command';
	like $line->('anywhere'), qr/#G\{anywhere\}/, 'a plain command keeps its green';
	like $line->('yard-berth', word => 'berth'), qr/#G\{berth\}/,
		'and so does a subcommand, listed under its collection';

	# And it is followed by " ...", for the subcommands that go after it,
	# which says the same where no colour is drawn at all.
	like $line->('yard'), qr/#gi\{yard\}#g\{ \.\.\.\}/, 'a collection\'s name is followed by " ..."';
	unlike $line->('anywhere'), qr/\.\.\./, 'and a plain command\'s is not';

	# The column is as wide as the longest name with what follows it, so a
	# collection with the longest name still stands clear of its summary.
	define_command('shipyards', {
		summary     => 'Run every yard.',
		subcommands => ['All' => [berth => 'yard-berth']],
	});
	$Genesis::Commands::COMMAND_OPTIONS = {};
	my (undef, $listing) = output_from {
		exits_zero {command_help()} 'command_help exits 0';
	};
	like $listing, qr/^[A-Z ]{4} shipyards \.\.\.  Run every yard\.$/m,
		'the longest name, a collection\'s, has its dots and two spaces before its summary';
	like $listing, qr/^[A-Z ]{4} anywhere {7}Run anywhere\.$/m,
		'and a plain command\'s summary starts in the same column';
};

# The list is written in colour markup and wrapped to the terminal.  Where a
# command's aliases, which are one coloured run, wrapped onto a second line,
# that line's leading markup and the branch marker were printed as written.
# Read with the terminal narrow enough to wrap the line, which no row did.
subtest 'command_help - a line that wraps leaves no markup behind' => sub {
	reset_commands_state();
	define_command('moor', {
		summary      => 'Moor one ship.',
		scope        => 'env',
		aliases      => [qw(tie-up make-fast secure-alongside)],
		branch_class => Genesis::Commands::PRE_DEPLOY(),
	}, sub { });

	local $ENV{GENESIS_OUTPUT_COLUMNS} = 70;
	my (undef, $listing) = output_from {
		exits_zero {command_help()} 'command_help exits 0';
	};
	unlike $listing, qr/#[-A-Za-z*]{0,4}\@?\{/, 'nothing of the markup is printed as it was written';
	like $listing, qr/^E\s+moor\s+Moor one ship\. \(aliases: tie-up, make-fast, \[control\]$/m,
		'the marker ends the line the command is named on, where the aliases go on to the next';
	# Eleven in: the four marks, a space, the name and the two after it.
	like $listing, qr/^ {11}(?=\S)[^\n]*secure-alongside\)$/m, 'which begins under the summary';
	is_deeply [grep {length($_) > 70} split /\n/, $listing], [], 'and no line is wider than the terminal';
};

# The introduction ran two words together: its sentences are joined from
# pieces, and one piece ended without the space the next needed.
subtest 'command_help - its introduction reads as sentences' => sub {
	reset_commands_state();
	define_command('moor', {summary => 'Moor one ship.'}, sub { });

	my (undef, $listing) = output_from {
		exits_zero {command_help()} 'command_help exits 0';
	};
	like $listing =~ s/\s+/ /gr, qr/for how to use it in the different contexts\./,
		'"in the different contexts", as two words';
};

subtest 'a collection - its own help lists its subcommands under their headings' => sub {
	define_fleet();
	prepare_command('fleet');

	my (undef, $usage) = output_from {
		exits_zero {command_usage(0)} 'command_usage exits 0';
	};
	like $usage, qr/Run the fleet\./, 'the collection\'s summary';
	like $usage, qr/^Setup\s*\n.*^Watch\s*$/ms, 'the headings, in the order declared';

	my ($setup, $watch) = $usage =~ /^Setup\s*\n(.*?)^Watch\s*\n(.*?)^\s*$/ms;
	like $setup, qr/^\s*\S*\s+launch\s+Launch the fleet\. \(alias: go\) \[control\]\s*\n\s*\S*\s+dock\s+Dock one ship\./m,
		'each command under its heading, by its word, with its alias and its marker, in order';
	unlike $setup, qr/fleet-launch/, 'and not by the name it is hidden under';
	like $watch, qr/^\s*\S*\s+status\s+Say where the fleet is\./m, 'the second heading has its own';

	like $usage, qr/Run .*genesis fleet <subcommand> -h.* for a subcommand's options\./s,
		'it says how to see one subcommand\'s options';
	like $usage, qr/Each also runs on its own: as .*genesis fleet-<subcommand>.*, or, for dock, under that\s+name\./s,
		'and that each runs on its own, naming the ones that keep their name';
	unlike $usage, qr/Extended Usage Information/, 'under no heading but its own';
};

subtest 'a collection - what is left for it to answer' => sub {
	define_fleet();

	prepare_command('fleet', 'sink', 'now');
	quietly {
		throws_ok {run_command()} qr/sink.*is not a subcommand of.*fleet.*launch, dock and status/s,
			'a word it does not list is refused, naming the ones it does';
	};

	define_fleet();
	prepare_command('fleet', '-n', 'launch', 'x');
	quietly {
		throws_ok {run_command()} qr/subcommand goes directly after.*fleet.*genesis fleet launch -n x/s,
			'a subcommand that is not straight after it is refused, showing where it goes';
	};

	define_fleet();
	prepare_command('fleet');
	my (undef, $usage) = output_from {
		exits_zero {run_command()} 'alone, it shows its help and exits 0';
	};
	like $usage, qr/^Setup\s*$/m, 'which lists its subcommands';
};

done_testing;
