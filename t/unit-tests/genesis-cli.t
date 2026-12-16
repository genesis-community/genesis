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

use Genesis::Commands;
use PadWalker qw/closed_over/;
use Genesis;

# Initialize the Genesis environment
$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 999;

subtest 'bin/genesis' => sub {

	require_ok './bin/genesis';

	# TODO: Add tests to make sure all the defined commands are valid in their definitions in general (ie: specify existing function groups, correct format of options, etc)

};

# The help reads each argument, variable and option a command declares, and
# one it cannot read ends the help as a bug in Genesis.  genesis version -h
# did: it declared its optional argument as [env], where a name with a
# question mark after it is what the help reads as optional.  No row rendered
# every command's help, so nothing saw it.
subtest 'every command renders its help' => sub {
	my @broken;
	for my $cmd (sort(Genesis::Commands::known_commands())) {
		prepare_command($cmd);
		# A definition the help cannot read is raised as a bug, which dies.
		my ($exit, $stderr, $died);
		eval {
			(undef, $stderr) = output_from {$exit = exit_code {command_usage(0)}};
			1;
		} or $died = "$@";
		push @broken, sprintf('%s (exit %s): %s', $cmd, $exit // 'none',
			(grep {/invalid/i} split /\n/, ($died // '').($stderr // ''))[0] // 'no usage printed')
			unless !$died && defined $exit && $exit == 0 && ($stderr // '') =~ /Usage:/;
	}
	is_deeply(\@broken, [], 'each exits 0 with a usage line') or diag(explain(\@broken));

	prepare_command('version');
	my (undef, $help) = output_from {exit_code {command_usage(0)}};
	like($help, qr/\benv\b \(optional\)/, 'version shows its environment argument as optional');
	unlike($help, qr/\[env\]/, 'and not in brackets of its own');
};

# A usage line is how to call the command, so it begins with the command's
# own name, after the environment where it takes one.  Three did not:
# build-kit still gave the name it was renamed from, vault-paths gave another
# command's altogether, having been copied from it, and create-kit began with
# a space, which stops the help picking the name out to highlight it.
subtest 'every usage line names its own command' => sub {
	my @wrong;
	for my $cmd (sort(Genesis::Commands::known_commands())) {
		my $usage = command_properties($cmd)->{usage} // next;
		push @wrong, map {"$cmd: $_"}
			grep {$_ !~ /\A(?:<env> |\[<env>\] )?\Q$cmd\E(?:\s|\z)/} split /\n/, $usage;
	}
	is_deeply(\@wrong, [], 'each begins with the command, or the environment and then the command')
		or diag(explain(\@wrong));

	unlike(command_properties('build-kit')->{description}, qr/directy/,
		'and build-kit\'s description spells directory');
};

# An alias is one name, or a list under aliases.  pipeline-apply declared
# its alias as a list under alias, which registered the list's address as
# the alias, so help printed ARRAY(0x...) and pipeline-push resolved to
# nothing.
subtest 'every alias is a name a command line can use' => sub {
	my @refs = grep {ref(command_properties($_)->{alias})} sort(Genesis::Commands::known_commands());
	is_deeply(\@refs, [], 'no command declares its alias as anything but a name');
	ok(has_command('pipeline-push'), 'pipeline-push is a command');
	ok(Genesis::Commands::is_equivalent_command('pipeline-push', 'pipeline-apply'),
		'and it is pipeline-apply');
};

# Proves T323: one sweep reads the whole flag-carrying surface, so each
# command asserts the options its registration declares and the class
# marker it carries, and the retired seeding command is absent.
subtest 'the flag-carrying pipeline surface' => sub {

	my %surface = (
		# The deploy joins the sweep with the class it now declares, and with
		# the --force the provider gate reads.  The flag takes no short form,
		# because -f is what every other command spells force with and a
		# deploy is not a command to give a one-letter break-glass to.
		'deploy' => {
			class        => Genesis::Commands::DEPLOYED_STATE,
			options      => [qw/dry-run|n yes|y no-propagate force redeploy/],
			absent       => [qw/pull no-fetch no-refresh from=s/],
			fast_forward => 1,
		},
		# The other two commands of the deployed-state class are here for
		# one attribute apiece.  They share the deploy's gate, and the gate
		# moves a ref for the command that declares the move, so a step that
		# gave either of them the attribute would have a read writing to the
		# repository it was asked to read.  Their flags are not swept: the
		# bosh command passes its options through to the bosh cli, so the
		# set it declares is not the set it accepts.
		# T421: a read of what the branch would deploy, which moves no ref
		# and takes the deploy's redaction switch (D123).
		'pending-changes' => {
			class   => Genesis::Commands::DEPLOYED_STATE,
			options => [qw/redact!/],
			absent  => [qw/dry-run|n yes|y force/],
			# A pipeline command (D230), so the legacy ci.yml gate, which
			# keys on the group, refuses it as it does the others.
			group   => Genesis::Commands::PIPELINE,
		},
		'info' => {
			class   => Genesis::Commands::DEPLOYED_STATE,
			options => [qw/as-deployed/],
			absent  => [qw/no-fetch no-refresh/],
		},
		'bosh' => {
			class   => Genesis::Commands::DEPLOYED_STATE,
			options => [qw/as-deployed/],
			absent  => [qw/no-fetch no-refresh/],
		},
		'create' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			# manual is negatable: an environment is manual unless told
			# otherwise (D176), so --no-manual is the half that says something.
			options => [qw/prior-env=s require-pr manual! no-commit reason=s/],
			# Green on arrival, and a guard rather than a proof: a step that
			# gave genesis new a flag to skip the control refresh would put
			# the ancestry check back on a stale tracking ref.
			absent  => [qw/no-fetch no-refresh/],
		},
		# propagate is the one command in the sweep whose whole registration
		# is read, rather than its flags alone.  Its argument is retired,
		# three of its flags are retired, and -y has a new meaning, so an
		# option or an argument that came back would be a decision reversed
		# and not a flag added.  The four keys below are read only where a
		# command declares them.  summary-file was added by D132, for the
		# pipeline's pull request message.
		'propagate' => {
			class        => Genesis::Commands::PRE_DEPLOY,
			options      => [qw/dry-run|n yes|y force summary-file=s/],
			absent       => [qw/no-fetch no-refresh no-push commit=s from=s/],
			exactly      => 4,
			arguments    => [],
			scope        => 'repo',
			group        => Genesis::Commands::PIPELINE,
			option_group => Genesis::Commands::REPO_OPTIONS,
		},
		'pipeline-status' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			options => [qw/no-refresh/],
			absent  => [qw/no-fetch/],
		},
		# One pipeline per deployment root, so the layout argument ci.yml's
		# layouts needed is gone.
		'pipeline-apply' => {
			class        => Genesis::Commands::PRE_DEPLOY,
			options      => [qw/dry-run|n yes|y missing-secrets-ok rotate-webhook-token cleanup-orphans/],
			absent       => [qw/platform|provider|p=s no-fetch/],
			control_only => 1,
			arguments    => [],
		},
		# The v2 commands outside the pipeline- family are retired stubs
		# (D151): no options and no arguments of their own, and a refusal
		# naming the 3.2 command that replaced each.
		'repipe' => {
			options => [],
			exactly => 0,
			retired => 'pipeline-apply',
		},
		'describe' => {
			options => [],
			exactly => 0,
			retired => 'pipeline-describe',
		},
		'graph' => {
			options => [],
			exactly => 0,
			retired => 'pipeline-graph',
		},
		# The previews take --from, the one way to read the pipeline's shape
		# at a commit rather than the working tree, and only they take it, so
		# a shape read off a branch never reaches a command that acts (D112,
		# noted 2026-10-16).
		'pipeline-describe' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			options => [qw/from=s/],
			absent  => [qw/no-fetch no-refresh/],
		},
		'pipeline-diff' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			options => [qw/from=s/],
			absent  => [qw/no-fetch no-refresh/],
		},
		'pipeline-graph' => {
			options => [qw/from=s/],
			absent  => [qw/no-fetch no-refresh/],
		},
		# The four secrets commands are in the sweep for one flag apiece.
		# The deployed commit has exactly two selections, and this is the
		# spelling six of the seven commands take, so a step that gave one
		# of them a third spelling of its own is what these rows catch.
		# Their other flags are not swept, because what they declare is a
		# matter for the secrets surface and not for this one.  The
		# registration and branch-class rows of the four were green on
		# arrival, because those classes are already declared, and they
		# stand as guards on those declarations rather than as proof of
		# anything here.
		'check-secrets' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			options => [qw/as-deployed/],
		},
		'add-secrets' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			options => [qw/as-deployed/],
		},
		'rotate-secrets' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			options => [qw/as-deployed/],
		},
		'remove-secrets' => {
			class   => Genesis::Commands::PRE_DEPLOY,
			options => [qw/as-deployed/],
		},
		# The collection runs nothing itself, so it declares no option and no
		# class of its own: both belong to the command a subcommand names.
		# It answers anywhere, since its help is how its subcommands are found.
		'pipeline' => {
			class   => undef,
			options => [],
			exactly => 0,
			scope   => 'any',
			group   => Genesis::Commands::PIPELINE,
		},
	);

	for my $cmd (sort keys %surface) {
		ok(has_command($cmd), "$cmd is registered");
		my %opts = @{command_properties($cmd)->{options} || []};
		ok(exists $opts{$_}, "$cmd declares $_")
			for @{$surface{$cmd}{options}};
		ok(!exists $opts{$_}, "$cmd does not declare $_")
			for @{$surface{$cmd}{absent}};
		# pipeline-graph declares no branch class, so its entry names none.
		is(command_properties($cmd)->{branch_class}, $surface{$cmd}{class},
			defined $surface{$cmd}{class}
				? "$cmd carries the $surface{$cmd}{class} marker"
				: "$cmd carries no marker")
			if exists $surface{$cmd}{class};
		# Read for every command in the sweep rather than where it is
		# declared, because the fact worth pinning is which one command
		# moves a ref and not that the deploy does.
		is(command_properties($cmd)->{branch_fast_forward} ? 1 : 0,
			$surface{$cmd}{fast_forward} // 0,
			$surface{$cmd}{fast_forward}
				? "$cmd brings its deployment branch forward"
				: "$cmd moves no ref of its own");

		# The apply alone runs only on control (D113, T346); every other
		# pre-deploy command in the sweep keeps D81's feature branches.
		is(command_properties($cmd)->{control_only} ? 1 : 0,
			$surface{$cmd}{control_only} // 0,
			$surface{$cmd}{control_only}
				? "$cmd runs only on control"
				: "$cmd does not require control");

		is(scalar(keys %opts), $surface{$cmd}{exactly},
			"$cmd declares only the options read above")
			if exists $surface{$cmd}{exactly};
		cmp_deeply(command_properties($cmd)->{arguments},
			$surface{$cmd}{arguments},
			"$cmd takes the positional arguments it declares")
			if exists $surface{$cmd}{arguments};
		is(command_properties($cmd)->{scope}, $surface{$cmd}{scope},
			"$cmd is $surface{$cmd}{scope}-scoped")
			if exists $surface{$cmd}{scope};
		is(command_properties($cmd)->{function_group}, $surface{$cmd}{group},
			"$cmd belongs to the group it declares")
			if exists $surface{$cmd}{group};
		is(command_properties($cmd)->{option_group},
			$surface{$cmd}{option_group},
			"$cmd takes the option group it declares")
			if exists $surface{$cmd}{option_group};
		if (exists $surface{$cmd}{retired}) {
			my $retired = command_properties($cmd)->{retired} // '';
			like($retired, qr/\b\Q$surface{$cmd}{retired}\E\b/,
				"$cmd is retired, naming $surface{$cmd}{retired}");
			like($retired, qr/3\.2/, "and the version that retired it");
			ok(!defined command_properties($cmd)->{deprecated}, 'and is not merely deprecated');
		}
	}

	# The old alias still reaches the stub, so `genesis push` explains too.
	ok(Genesis::Commands::is_equivalent_command('push', 'repipe'),
		'push is still repipe, retired with it');

	# The seeding command is retired, so it is not part of the surface
	# this sweep reads.  Green on arrival, and a guard against a step
	# that revives it.
	ok(!has_command('pipeline-prepare')
		|| command_properties('pipeline-prepare')->{retired},
		'the retired seeding command is absent from the flag-carrying set');
};

# D230: pending-changes is listed with the pipeline commands and env-shell
# with the development tools.  A command's group also names the module its
# handler is found in, so a move that left the handler to the group would
# send each to a module that has no such function.
subtest 'pending-changes and env-shell keep their handlers in their new groups' => sub {
	is(command_properties('env-shell')->{function_group}, Genesis::Commands::DEV,
		'env-shell is in the development group, with hack');
	is(command_properties('pending-changes')->{function_group}, Genesis::Commands::PIPELINE,
		'pending-changes is in the pipeline group');
	for my $cmd (qw/pending-changes env-shell/) {
		(my $fn = $cmd) =~ s/-/_/g;
		my $vars = closed_over($Genesis::Commands::RUN{$cmd});
		is(${$vars->{'$fn'}}, "Genesis::Commands::Env::$fn", "$cmd still runs Genesis::Commands::Env::$fn");
		ok(Genesis::Commands::Env->can($fn), 'which exists') if require Genesis::Commands::Env;
	}
};

# `genesis pipeline <subcommand>` is the pipeline family under one name.  The
# mechanism is proved against a family of its own in genesis_commands-core.t;
# these rows are the family as it is declared: which words there are, what
# each runs, and that each command still answers to the name it always had.
subtest 'the pipeline collection' => sub {
	my %runs = (
		embed             => 'embed',
		apply             => 'pipeline-apply',
		push              => 'pipeline-apply',
		diff              => 'pipeline-diff',
		describe          => 'pipeline-describe',
		graph             => 'pipeline-graph',
		jobs              => 'pipeline-jobs',
		pause             => 'pipeline-pause',
		resume            => 'pipeline-resume',
		commit            => 'pipeline-commit',
		propagate         => 'propagate',
		status            => 'pipeline-status',
		'pending-changes' => 'pending-changes',
		hold              => 'pipeline-hold',
		release           => 'pipeline-release',
	);
	lives_ok {Genesis::Commands::check_collections()}
		'every collection lists registered commands, and every command named for one';
	is_deeply(Genesis::Commands::subcommand_words('pipeline'), \%runs,
		'the fifteen words, and the command each runs');

	for my $word (sort keys %runs) {
		is_deeply([Genesis::Commands::canonical_command_line('qa', 'pipeline', $word, '--opt', 'arg')],
			['qa', $runs{$word}, '--opt', 'arg'],
			"genesis <env> pipeline $word is genesis <env> $runs{$word}, the rest untouched");
		ok(has_command($runs{$word}) && !command_properties($runs{$word})->{retired},
			"and $runs{$word} still runs under its own name");
	}

	# Several of the words are also commands or aliases elsewhere, two of
	# them retired, so the collection reads its own list and never the
	# registry of all commands.
	ok(Genesis::Commands::is_equivalent_command('apply', 'do'), 'bare apply is still do');
	for my $retired (qw/graph describe push/) {
		ok(command_properties($Genesis::Commands::GENESIS_COMMANDS{$retired})->{retired},
			"bare $retired is still the retired command");
	}

	my @members = sort grep {(Genesis::Commands::collection_of($_) // '') eq 'pipeline'} Genesis::Commands::commands();
	is_deeply(\@members, [sort map {"pipeline-$_"}
			qw/apply commit describe diff graph hold jobs pause release resume status/],
		'the eleven commands named for it are its members, listed by it alone');
	my @declared = @{command_properties('pipeline')->{subcommands}};
	is_deeply([@declared[grep {$_ % 2 == 0} 0 .. $#declared]],
		['Setup', 'Job control', 'Workflow'], 'under three headings, in this order');

	# With no subcommand it reports where the pipeline stands.
	my $canon = sub {[Genesis::Commands::canonical_command_line(@_)]};
	is(command_properties('pipeline')->{default_subcommand}, 'status', 'its default subcommand is status');
	is_deeply(command_properties('pipeline-status')->{arguments}, [],
		'which takes no arguments, and declares that it takes none');
	is_deeply($canon->(qw(pipeline)), [qw(pipeline-status)], 'genesis pipeline alone is genesis pipeline-status');
	is_deeply($canon->(qw(pipeline --json --no-refresh)), [qw(pipeline-status --json --no-refresh)],
		'and takes status\'s options');
	is_deeply($canon->(qw(pipeline -h)), [qw(pipeline -h)], 'a help flag straight after it is the collection\'s');
	is_deeply($canon->(qw(help pipeline)), [qw(help pipeline)], 'as help for it is');
	is_deeply($canon->(qw(pipeline stauts)), [qw(pipeline stauts)],
		'a word that is no subcommand is still the collection\'s to refuse');
	is_deeply($canon->(qw(pipeline -n apply)), [qw(pipeline -n apply)],
		'as is a subcommand that does not come straight after it');

	is_deeply([Genesis::Commands::canonical_command_line(qw(help pipeline status))],
		[qw(help pipeline-status)], 'help for a subcommand is help for its command');
	is_deeply([Genesis::Commands::canonical_command_line(qw(-C pipeline apply))],
		[qw(-C pipeline apply)], 'a directory named pipeline is a directory');

	# p, for short, as s is for secrets.
	is(command_properties('pipeline')->{alias}, 'p', 'the collection answers to p');
	ok(Genesis::Commands::is_equivalent_command('p', 'pipeline'), 'which is the same command');
	is_deeply($canon->(qw(p apply --dry-run)), [qw(pipeline-apply --dry-run)], 'p takes the subcommands');
	is_deeply($canon->(qw(qa p hold reason)), [qw(qa pipeline-hold reason)], 'after an environment too');
	is_deeply($canon->(qw(p)), [qw(pipeline-status)], 'alone it is status, as pipeline alone is');
	is_deeply($canon->(qw(p --json)), [qw(pipeline-status --json)], 'with status\'s options');
	is_deeply($canon->(qw(p -h)), [qw(p -h)], 'and a help flag straight after it is the collection\'s');
	is_deeply($canon->(qw(help p apply)), [qw(help pipeline-apply)], 'help for a subcommand through it is help for its command');
	is_deeply($canon->(qw(-C p apply)), [qw(-C p apply)], 'a directory named p is a directory');
};

# `genesis <env> secrets <subcommand>` is the secrets family under one name.
# Each command is named secrets-<subcommand> and keeps the name it had as an
# alias, so every command line written before still runs, and the collection
# hides the family from the list of all commands by the same rule as
# pipeline's.  Alone, it lists, as `secrets` always has.
subtest 'the secrets collection' => sub {
	my $canon = sub {[Genesis::Commands::canonical_command_line(@_)]};
	my %runs  = (
		list     => 'secrets-list',
		check    => 'secrets-check',
		add      => 'secrets-add',
		rotate   => 'secrets-rotate',
		remove   => 'secrets-remove',
		provider => 'secrets-provider',
	);
	lives_ok {Genesis::Commands::check_collections()}
		'every collection lists registered commands, and every command named for one';
	is_deeply(Genesis::Commands::subcommand_words('secrets'), \%runs,
		'the six words, and the command each runs');
	for my $word (sort keys %runs) {
		is_deeply($canon->('qa', 'secrets', $word, '--opt', 'arg'), ['qa', $runs{$word}, '--opt', 'arg'],
			"genesis <env> secrets $word is genesis <env> $runs{$word}, the rest untouched");
		is(Genesis::Commands::collection_of($runs{$word}), 'secrets',
			"and $runs{$word} is listed by the collection alone");
	}
	my @declared = @{command_properties('secrets')->{subcommands}};
	is_deeply([@declared[grep {$_ % 2 == 0} 0 .. $#declared]],
		['Inspect', 'Change', 'Repository'], 'under three headings, in this order');

	# Alone it lists, and what follows that is no subcommand is list's: a
	# filter, or one of its options.  The word straight after it decides.
	is(command_properties('secrets')->{default_subcommand}, 'list', 'its default subcommand is list');
	is_deeply($canon->(qw(qa secrets)), [qw(qa secrets-list)], 'genesis <env> secrets alone lists');
	is_deeply($canon->(qw(qa secrets vault/path)), [qw(qa secrets-list vault/path)], 'a filter after it is list\'s');
	is_deeply($canon->(qw(qa secrets -v --json)), [qw(qa secrets-list -v --json)], 'and so are list\'s options');
	is_deeply($canon->(qw(qa secrets check)), [qw(qa secrets-check)], 'a subcommand straight after it is the subcommand');
	is_deeply($canon->(qw(qa secrets list check)), [qw(qa secrets-list check)],
		'a filter of a subcommand\'s name is given after list');
	is_deeply($canon->(qw(qa secrets -v check)), [qw(qa secrets-list -v check)],
		'and after an option it is a filter, the adjacent word being what decides');
	is_deeply($canon->(qw(qa secrets -h)), [qw(qa secrets -h)], 'a help flag straight after it is the collection\'s');
	is_deeply($canon->(qw(qa s check)), [qw(qa secrets-check)], 'the collection\'s own alias takes subcommands too');
	is_deeply($canon->(qw(qa s)), [qw(qa secrets-list)], 'and lists alone');

	# Every name that ran one of these before still runs it.
	my %was = (
		'check-secrets'  => 'secrets-check',  cs  => 'secrets-check',
		'add-secrets'    => 'secrets-add',    as  => 'secrets-add',
		'rotate-secrets' => 'secrets-rotate', rot => 'secrets-rotate', rs => 'secrets-rotate', regen => 'secrets-rotate',
		'remove-secrets' => 'secrets-remove', rms => 'secrets-remove', ds => 'secrets-remove',
		sp               => 'secrets-provider',
		s                => 'secrets',
	);
	for my $old (sort keys %was) {
		is($Genesis::Commands::GENESIS_COMMANDS{$old}, $was{$old}, "$old is still a name for $was{$old}");
	}

	# What each command is, it still is: the renamed command carries it, and
	# the collection, which runs nothing, carries none of it.
	is(command_properties('secrets')->{branch_class}, undef, 'the collection declares no branch class');
	is(scalar(@{command_properties('secrets')->{options} || []}), 0, 'and no options');
	for my $cmd (map {"secrets-$_"} qw(list check add rotate remove)) {
		is(command_properties($cmd)->{branch_class}, Genesis::Commands::PRE_DEPLOY, "$cmd is a pre-deploy command");
		is(command_properties($cmd)->{scope}, 'env', "$cmd takes an environment");
	}
	is(command_properties('secrets-provider')->{branch_class}, undef, 'secrets-provider declares no class, as before');
	is(command_properties('secrets-provider')->{scope}, 'repo', 'and is the repository\'s');
	my %list = @{command_properties('secrets-list')->{options}};
	ok(exists $list{$_}, "secrets-list takes $_") for ('verbose|v+', 'relative|r', 'json|j');
};

# The deployed-commit flag on the bosh command is the one flag whose place on
# the command line decides whether Genesis reads it at all, and nothing said
# so where a change could be caught.
subtest 'where --as-deployed has to sit on a bosh command line' => sub {
	plan tests => 4;

	my $bosh = command_properties('bosh');
	my %opts = @{$bosh->{options} || []};
	ok(exists $opts{'as-deployed'},
		'the bosh command declares the deployed-commit flag');

	# The two properties together are what makes the position matter.  Option
	# parsing stops at the first argument that is not an option, which is the
	# bosh subcommand, and everything after it is passed to the bosh cli
	# untouched, so a flag written after the subcommand reaches bosh rather
	# than Genesis and bosh refuses an option it does not know.
	ok($bosh->{option_require_order},
		'it stops parsing options at the bosh subcommand');
	ok($bosh->{option_passthrough},
		'and hands everything after that subcommand to the bosh cli');

	like($bosh->{description}, qr/must come BEFORE any bosh command/,
		'and the command says so where an operator reads it');
};

subtest 'the deployments aliases' => sub {
	require_ok './bin/genesis';

	is($Genesis::Commands::GENESIS_COMMANDS{deployments}, 'deployments', 'deployments is a command');
	for my $alias (qw/deps hist history/) {
		is($Genesis::Commands::GENESIS_COMMANDS{$alias}, 'deployments', "$alias is an alias of deployments");
	}
};

subtest 'the deployments count option' => sub {
	require_ok './bin/genesis';

	# The count option answers to its correct spelling and to the old one.
	require Getopt::Long;
	my %specs = @{$Genesis::Commands::PROPS{deployments}{options}};
	my ($spec) = grep {/\|n=i$/} keys %specs;
	ok($spec, 'deployments has a count option');
	for my $name (qw/recent resent n/) {
		my %got;
		my $parser = Getopt::Long::Parser->new(config => ['bundling_override', 'no_ignore_case']);
		my $ok = $parser->getoptionsfromarray($name eq 'n' ? ['-n', '3'] : ["--$name", '3'], \%got, $spec);
		ok($ok, $name eq 'n' ? "-n parses" : "--$name parses");
		is((values %got)[0], 3, "and takes the count");
	}
};

done_testing;
