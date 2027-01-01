#!perl
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;
use Test::More;
use Test::Output;
use File::Basename qw/dirname/;

$ENV{GENESIS_TESTING} = "yes";
$ENV{GENESIS_LIB}     ||= 'lib';
$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

use Genesis;
use Genesis::Term qw/csprintf/;
use_ok 'Genesis::Config';
use_ok 'Genesis::CI::Provider';
use_ok 'Genesis::CI::Provider::Concourse';
use_ok 'Genesis::CI::Provider::GithubActions';
use_ok 'Genesis::CI::Provider::Manual';

### ============================================================ ###
### Factory: Genesis::CI::Provider->new
### ============================================================ ###

subtest 'Provider->new dispatches on type' => sub {
	my $c = Genesis::CI::Provider->new(type => 'concourse', target => 'myci');
	isa_ok $c, 'Genesis::CI::Provider::Concourse', 'type=concourse';

	my $g = Genesis::CI::Provider->new(type => 'github-actions', repo => 'org/repo');
	isa_ok $g, 'Genesis::CI::Provider::GithubActions', 'type=github-actions';

	my $m = Genesis::CI::Provider->new(type => 'manual');
	isa_ok $m, 'Genesis::CI::Provider::Manual', 'type=manual';

	my $def = Genesis::CI::Provider->new();  # no type → manual
	isa_ok $def, 'Genesis::CI::Provider::Manual', 'no type → manual';
};

subtest 'Provider->new rejects unknown type' => sub {
	eval { Genesis::CI::Provider->new(type => 'bogus') };
	like $@, qr/Unknown CI provider type/i, 'unknown type bails';
};

### ============================================================ ###
### Factory: Genesis::CI::Provider->init
### ============================================================ ###

subtest 'Provider->init dispatches on ci-provider opt' => sub {
	my $c = Genesis::CI::Provider->init(
		'ci-provider' => 'concourse',
		'ci-url'      => 'https://ci.example.com',
		'ci-team'     => 'main',
	);
	isa_ok $c, 'Genesis::CI::Provider::Concourse', 'ci-provider=concourse';

	my $g = Genesis::CI::Provider->init(
		'ci-provider'      => 'github-actions',
		'ci-github-repo'   => 'myorg/myrepo',
	);
	isa_ok $g, 'Genesis::CI::Provider::GithubActions', 'ci-provider=github-actions';

	my $m = Genesis::CI::Provider->init('ci-provider' => 'manual');
	isa_ok $m, 'Genesis::CI::Provider::Manual', 'ci-provider=manual';

	my $def = Genesis::CI::Provider->init();  # no ci-provider → manual
	isa_ok $def, 'Genesis::CI::Provider::Manual', 'no ci-provider → manual';
};

subtest 'Provider->init rejects unknown type' => sub {
	eval { Genesis::CI::Provider->init('ci-provider' => 'jenkins') };
	like $@, qr/Unknown CI provider type/i, 'unknown type bails';
};

### ============================================================ ###
### parse_opts - two-pass extraction
### ============================================================ ###

subtest 'parse_opts extracts --ci-provider and general args' => sub {
	my @args = ('--ci-provider', 'concourse', '--ci-target', 'myci', 'other-arg');
	my %opts;
	Genesis::CI::Provider->parse_opts(\@args, \%opts);

	is $opts{'ci-provider'}, 'concourse', 'ci-provider extracted';
	is $opts{'ci-target'},   'myci',      'ci-target extracted';
	is_deeply \@args, ['other-arg'], 'non-option arg left in @args';
};

subtest 'parse_opts stops at -- sentinel' => sub {
	my @args = ('--ci-provider', 'concourse', '--', '--ci-target', 'x');
	my %opts;
	Genesis::CI::Provider->parse_opts(\@args, \%opts);

	is $opts{'ci-provider'}, 'concourse', 'ci-provider extracted before --';
	ok !defined $opts{'ci-target'}, 'ci-target not extracted (after --)';
	is_deeply \@args, ['--', '--ci-target', 'x'], 'args after -- preserved';
};

subtest 'parse_opts handles manual (no extra opts)' => sub {
	my @args = ('--ci-provider', 'manual', 'leftover');
	my %opts;
	Genesis::CI::Provider->parse_opts(\@args, \%opts);

	is $opts{'ci-provider'}, 'manual', 'ci-provider=manual';
	is_deeply \@args, ['leftover'], 'non-option preserved';
};

subtest 'parse_opts handles github-actions flags' => sub {
	my @args = ('--ci-provider', 'github-actions',
	            '--ci-github-repo', 'acme/deploy',
	            '--ci-github-branch', 'release');
	my %opts;
	Genesis::CI::Provider->parse_opts(\@args, \%opts);

	is $opts{'ci-provider'},      'github-actions', 'ci-provider';
	is $opts{'ci-github-repo'},   'acme/deploy',    'ci-github-repo';
	is $opts{'ci-github-branch'}, 'release',        'ci-github-branch';
	is_deeply \@args, [], 'all args consumed';
};

subtest 'parse_opts defaults to manual when no --ci-provider' => sub {
	my @args = ('other-arg');
	my %opts;
	Genesis::CI::Provider->parse_opts(\@args, \%opts);
	ok !defined $opts{'ci-provider'}, 'ci-provider undef when not supplied';
	is_deeply \@args, ['other-arg'], 'non-option preserved';
};

### ============================================================ ###
### opts_help
### ============================================================ ###

subtest 'opts_help aggregates all providers' => sub {
	my $help = Genesis::CI::Provider->opts_help();
	like $help, qr/CI PROVIDERS/,      'header present';
	like $help, qr/--ci-provider/,     'general flag documented';
	like $help, qr/concourse/,         'concourse section present';
	like $help, qr/github-actions/,    'github-actions section present';
	like $help, qr/manual/,            'manual section present';
	like $help, qr/--ci-target/,       'concourse flag in help';
	like $help, qr/--ci-github-repo/,  'gha flag in help';
};

### ============================================================ ###
### Genesis::CI::Provider::Concourse
### ============================================================ ###

subtest 'Concourse->opts returns Getopt spec' => sub {
	my @opts = Genesis::CI::Provider::Concourse->opts();
	ok grep { $_ eq 'ci-target=s' } @opts, 'ci-target=s present';
	ok grep { $_ eq 'ci-team=s'   } @opts, 'ci-team=s present';
	ok grep { $_ eq 'ci-insecure' } @opts, 'ci-insecure present';
};

subtest 'Concourse->init requires --ci-target or --ci-url+--ci-team' => sub {
	eval { Genesis::CI::Provider::Concourse->init() };
	like $@, qr/requires --ci-target/i, 'bails without ci-target or url+team';
};

subtest 'Concourse defaults team to main and insecure to 0' => sub {
	my $p = Genesis::CI::Provider::Concourse->new(type => 'concourse', target => 'ci.example.com');
	is $p->{team},    'main', 'team defaults to main';
	is $p->{insecure}, 0,     'insecure defaults to 0';
};

subtest 'Concourse->init honours all opts (new-target path)' => sub {
	my $p = Genesis::CI::Provider::Concourse->init(
		'ci-url'      => 'https://ci.example.com',
		'ci-team'     => 'platform',
		'ci-target'   => 'ci.example.com',
		'ci-insecure' => 1,
	);
	is $p->{target},   'ci.example.com', 'target set';
	is $p->{team},     'platform',       'team set';
	is $p->{insecure}, 1,                'insecure set';
};

subtest 'Concourse->config writes the Concourse, never the target' => sub {
	my $p = Genesis::CI::Provider::Concourse->new(
		type   => 'concourse',
		target => 'myci',
		url    => 'https://ci.example.com',
	);
	my %cfg = $p->config;
	is   $cfg{type},   'concourse',              'type present';
	ok !exists $cfg{target},                     'the target is the operator\'s, so it is not written';
	is   $cfg{url},    'https://ci.example.com', 'url written';
	is   $cfg{team},   'main',                   'team written, the default included, since it is required';
	ok !exists $cfg{insecure}, 'insecure omitted when false';
};

subtest 'Concourse->config includes non-default team and insecure' => sub {
	my $p = Genesis::CI::Provider::Concourse->new(
		type     => 'concourse',
		target   => 'ci',
		team     => 'ops',
		insecure => 1,
	);
	my %cfg = $p->config;
	is $cfg{team},     'ops', 'non-default team in config';
	is $cfg{insecure}, 1,     'insecure in config';
};

subtest 'Concourse->label' => sub {
	my $p = Genesis::CI::Provider::Concourse->new(type => 'concourse', target => 'x');
	is $p->label, 'Concourse', 'label is Concourse';
};

subtest 'Concourse->opts_help contains required flag docs' => sub {
	my $help = Genesis::CI::Provider::Concourse->opts_help(
		valid_types => [qw(concourse)]
	);
	like $help, qr/--ci-target/,   'ci-target documented';
	like $help, qr/--ci-team/,     'ci-team documented';
	like $help, qr/--ci-insecure/, 'ci-insecure documented';
};

subtest 'Concourse->opts_help empty when not in valid_types' => sub {
	my $help = Genesis::CI::Provider::Concourse->opts_help(
		valid_types => [qw(github-actions)]
	);
	is $help, '', 'empty when concourse not in valid_types';
};

### ============================================================ ###
### Genesis::CI::Provider::GithubActions
### ============================================================ ###

subtest 'GithubActions->opts returns Getopt spec' => sub {
	my @opts = Genesis::CI::Provider::GithubActions->opts();
	ok grep { $_ eq 'ci-github-repo=s'   } @opts, 'ci-github-repo=s present';
	ok grep { $_ eq 'ci-github-branch=s' } @opts, 'ci-github-branch=s present';
};

subtest 'GithubActions->init requires --ci-github-repo' => sub {
	eval { Genesis::CI::Provider::GithubActions->init() };
	like $@, qr/requires --ci-github-repo/i, 'bails without ci-github-repo';
};

subtest 'GithubActions->init validates org/repo format' => sub {
	eval { Genesis::CI::Provider::GithubActions->init('ci-github-repo' => 'invalid-no-slash') };
	like $@, qr/org\/repo/i, 'bails on bad format';
};

subtest 'GithubActions->init defaults branch to main' => sub {
	my $p = Genesis::CI::Provider::GithubActions->init('ci-github-repo' => 'acme/deploy');
	is $p->{branch}, 'main', 'branch defaults to main';
};

subtest 'GithubActions->config omits default branch' => sub {
	my $p = Genesis::CI::Provider::GithubActions->new(
		type => 'github-actions',
		repo => 'acme/deploy',
	);
	my %cfg = $p->config;
	is   $cfg{type}, 'github-actions', 'type present';
	is   $cfg{repo}, 'acme/deploy',    'repo present';
	ok !exists $cfg{branch}, 'default branch omitted';
};

subtest 'GithubActions->config includes non-default branch' => sub {
	my $p = Genesis::CI::Provider::GithubActions->new(
		type   => 'github-actions',
		repo   => 'acme/deploy',
		branch => 'release',
	);
	my %cfg = $p->config;
	is $cfg{branch}, 'release', 'non-default branch in config';
};

subtest 'GithubActions->label' => sub {
	my $p = Genesis::CI::Provider::GithubActions->new(
		type => 'github-actions', repo => 'acme/x'
	);
	is $p->label, 'GitHub Actions', 'label is GitHub Actions';
};

### ============================================================ ###
### Genesis::CI::Provider::Manual
### ============================================================ ###

subtest 'Manual->opts returns empty list' => sub {
	my @opts = Genesis::CI::Provider::Manual->opts();
	is scalar @opts, 0, 'Manual has no opts';
};

subtest 'Manual->init returns Manual object' => sub {
	my $m = Genesis::CI::Provider::Manual->init();
	isa_ok $m, 'Genesis::CI::Provider::Manual', 'Manual->init returns Manual';
};

subtest 'Manual->config returns only type' => sub {
	my $m = Genesis::CI::Provider::Manual->new(type => 'manual');
	my %cfg = $m->config;
	is_deeply \%cfg, { type => 'manual' }, 'config is {type => manual}';
};

subtest 'Manual->label' => sub {
	my $m = Genesis::CI::Provider::Manual->new(type => 'manual');
	is $m->label, 'Manual', 'label is Manual';
};

### ============================================================ ###
### check_prereqs
### ============================================================ ###

# The fixture rather than whatever fly the machine has, so the rows run
# everywhere and assert a version rather than skipping.  Three of the four
# Concourse rows below skipped unless a real fly happened to be installed,
# which means the version check has been covered by rows that usually did
# not execute.  One harness serves all four, because the fixture is a file
# each row rewrites rather than state a row has to stand up again.
my $h = make_harness(envs => ['qa'], pipeline => 0, vault => 0);

# check_prereqs runs in this process rather than in a child the harness
# arranges a path for, so the directory the fixture sits in goes first on
# the path for the length of the call.
sub on_path {
	my ($fly) = @_;
	return join(':', dirname($fly), $ENV{PATH} // '');
}

subtest 'check_prereqs: base Provider always returns 1' => sub {
	# Base class has no prereqs; all three concrete providers inherit this
	# as a no-op default except where they override it.
	my $m = Genesis::CI::Provider::Manual->new(type => 'manual');
	ok $m->check_prereqs(), 'Manual->check_prereqs returns 1';

	my $g = Genesis::CI::Provider::GithubActions->new(
		type => 'github-actions', repo => 'acme/x'
	);
	ok $g->check_prereqs(), 'GithubActions->check_prereqs returns 1';
};

subtest 'check_prereqs: Concourse returns 1 when fly is in PATH' => sub {
	local $ENV{PATH} = on_path(fixture_fly($h, version => '7.11.2'));

	my $p = Genesis::CI::Provider::Concourse->new(
		type => 'concourse', target => 'test'
	);
	ok $p->check_prereqs(), 'check_prereqs returns 1 when fly is present';
};

subtest 'check_prereqs: Concourse returns 0 when fly is absent' => sub {
	# The fixture names a fly that does not exist through GENESIS_FLY_BIN
	# and takes nothing off the path, so the row asks the question a
	# machine with no fly asks without touching the tools beside it.
	fixture_fly($h, absent => 1);

	my $p = Genesis::CI::Provider::Concourse->new(
		type => 'concourse', target => 'test'
	);
	my ($said, $result) = ('', undef);
	$said = stderr_from {$result = $p->check_prereqs()};
	ok !$result, 'check_prereqs returns 0 when fly is not in PATH';
	like($said, qr/requires the .?fly-does-not-exist.? CLI but it was\s+not\s+found/,
		'and it says which CLI it wanted');
};

subtest 'check_prereqs: Concourse min_fly_version satisfied' => sub {
	local $ENV{PATH} = on_path(fixture_fly($h, version => '7.11.2'));

	my $p = Genesis::CI::Provider::Concourse->new(
		type            => 'concourse',
		target          => 'test',
		min_fly_version => '7.9.0',
	);
	my ($said, $result) = ('', undef);
	$said = stderr_from {$result = $p->check_prereqs()};
	ok $result, 'check_prereqs answers yes when fly meets the floor';
	unlike($said, qr/requires fly/, 'and says nothing about a version');
};

subtest 'check_prereqs: Concourse min_fly_version not satisfied' => sub {
	local $ENV{PATH} = on_path(fixture_fly($h, version => '7.4.0'));

	my $p = Genesis::CI::Provider::Concourse->new(
		type            => 'concourse',
		target          => 'test',
		min_fly_version => '7.9.0',
	);
	my ($said, $result) = ('', undef);
	$said = stderr_from {$result = $p->check_prereqs()};
	ok !$result, 'check_prereqs answers no when fly is below the floor';
	like($said, qr/requires fly >= 7\.9\.0/, 'it names the floor');
	like($said, qr/found 7\.4\.0/, 'and the version it found');
};

### ============================================================ ###
### validate_config, the provider's rules for its own block
### ============================================================ ###

# A provider validates the block where the operator wrote it, so each row
# below stands a configuration up holding that block and asks the class
# about it, rather than assembling an object out of the block and asking
# the object.  The errors come back carrying Genesis's own colour markup,
# so anything read out of them is rendered first.
# The section the block sits in is switched on, because a provider asks
# for the key its pipeline cannot run without once there is a pipeline to
# run, and a block under a section nobody has turned on is a block an
# operator is still part way through writing.
sub provider_block {
	my (%keys) = @_;
	my $cfg = Genesis::Config->new();
	$cfg->set('pipeline.enabled', 1);
	$cfg->set("pipeline.provider.$_", $keys{$_}) for sort keys %keys;
	return $cfg;
}

sub refusals_for {
	my ($class, %keys) = @_;
	return map {csprintf('%s', $_)} $class->validate_config(
		provider_block(%keys), 'pipeline.provider', 'type');
}

subtest 'validate_config: Manual wants nothing and says nothing' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::Manual', type => 'manual');
	is scalar @errors, 0, 'Manual declares no key and requires none';
};

subtest 'validate_config: Manual refuses a key it never declared' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::Manual',
		type => 'manual', target => 'my-ci');
	is scalar @errors, 1, 'one refusal, written by nobody';
	like $errors[0], qr/pipeline\.provider\.target: unknown configuration key/,
		'and it names the key by its whole path';
};

subtest 'validate_config: Concourse passes with url and team' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::Concourse',
		type => 'concourse', url => 'https://ci.example.com', team => 'main');
	is scalar @errors, 0, 'no errors when the Concourse is named';
};

subtest 'validate_config: Concourse fails without url or team' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::Concourse',
		type => 'concourse');
	is scalar @errors, 2, 'one error for each key the enabled pipeline requires';
	like join("\n", @errors), qr/missing required key url/,  'naming url';
	like join("\n", @errors), qr/missing required key team/, 'and team';
};

# The block declares no target, so a committed one is refused as any key it
# does not declare is, with no sentence of its own.
subtest 'validate_config: Concourse refuses a committed target' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::Concourse',
		type => 'concourse', target => 'my-ci', url => 'https://ci.example.com',
		team => 'main');
	is scalar @errors, 1, 'one refusal';
	like $errors[0], qr/pipeline\.provider\.target: unknown configuration key/,
		'naming the key, as one the block does not declare';
};

subtest 'validate_config: Concourse rejects malformed url' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::Concourse',
		type => 'concourse', url => 'not-a-url', team => 'main');
	ok scalar @errors > 0, 'error returned for malformed url';
	like $errors[0], qr/url.*http/i, 'error mentions url format';
};

subtest 'validate_config: Concourse fills the keys it declared' => sub {
	my $cfg = provider_block(type => 'concourse', url => 'https://ci.example.com',
		team => 'main');
	my @errors = Genesis::CI::Provider::Concourse->validate_config(
		$cfg, 'pipeline.provider', 'type');
	is scalar @errors, 0, 'the block is valid';
	ok defined $cfg->get('pipeline.provider.insecure'),
		"and the fragment's default landed where every reader looks for it";
};

subtest 'validate_config: GithubActions admits no provider key' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::GithubActions',
		type => 'github-actions');
	is scalar @errors, 0, 'an empty fragment asks for nothing';
};

# The repository the pipeline acts on lives in the source-control block,
# so this provider declares no repo key and an operator who writes one is
# told so by name.
subtest 'validate_config: GithubActions refuses a repo key' => sub {
	my @errors = refusals_for('Genesis::CI::Provider::GithubActions',
		type => 'github-actions', repo => 'acme/deploy');
	is scalar @errors, 1, 'one refusal';
	like $errors[0], qr/pipeline\.provider\.repo: unknown configuration key/,
		'naming the key the provider block does not hold';
};

subtest 'Provider->new builds without checking the block' => sub {
	# Concourse with no target builds, because what the block says is
	# asked of the class against the configuration and not of an object
	# assembled out of it.
	my $p = Genesis::CI::Provider->new(type => 'concourse');
	isa_ok $p, 'Genesis::CI::Provider::Concourse',
		'the factory builds what it was asked for';
};

subtest 'Provider->new accepts valid Concourse config' => sub {
	my $p = Genesis::CI::Provider->new(type => 'concourse', target => 'prod');
	isa_ok $p, 'Genesis::CI::Provider::Concourse', 'valid Concourse config accepted';
};

subtest 'Provider->new accepts valid GithubActions config' => sub {
	my $p = Genesis::CI::Provider->new(type => 'github-actions', repo => 'org/repo');
	isa_ok $p, 'Genesis::CI::Provider::GithubActions', 'valid GHA config accepted';
};

done_testing;
