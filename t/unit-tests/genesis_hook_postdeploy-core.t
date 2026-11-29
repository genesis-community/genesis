#!/usr/bin/env perl
use strict;
use warnings;
use utf8;

use lib 't';
use helper;
use Test::More;
use Test::Exception;
use Test::Deep;
use Test::Output;
use Genesis qw(bail);
use Service::BOSH::Director;
use Cwd qw(abs_path);

$ENV{GENESIS_CALLBACK_BIN} ||= abs_path('bin/genesis');
$ENV{GENESIS_LIB} ||= abs_path('lib');
$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

# ---------------------------------------------------------------------------
# Load the module under test
# ---------------------------------------------------------------------------
require_ok 'Genesis::Hook::PostDeploy';

# ---------------------------------------------------------------------------
# Test subclass - class name matches Genesis::Hook::<Type>::<KitName>
# convention required by label() in the base class.
# ---------------------------------------------------------------------------
{
	package Genesis::Hook::PostDeploy::test_kit;
	use parent -norequire, 'Genesis::Hook::PostDeploy';

	sub perform {
		my ($self) = @_;
		$self->done(1);
	}
}

# ---------------------------------------------------------------------------
# Shared mock objects
# ---------------------------------------------------------------------------

my $test_seq = 0;

my $kit = mock "Genesis::Kit" => {
	name                => 'test-kit',
	version             => '1.0.0',
	genesis_version_min => '3.1.0-rc.10',
	id                  => sub { return $_[0]->name . '/' . $_[0]->version },
	kit_bug => sub {
		my ($self, $msg, @args) = @_;
		bail("Throwing a kit bug: " . $msg, @args);
	},
	path => sub {
		my ($self, $file) = @_;
		return "/mock/kit/path/$file";
	},
	metadata => { supports => ['aws', 'vsphere', 'openstack'] },
	get_hook_module => sub { return undef },
};

my $bosh = mock "Genesis::BOSH" => {
	alias                => 'mock-bosh',
	connect_and_validate => sub { return $_[0] },
};

sub mock_env {
	$test_seq++;
	my $seq = $test_seq;
	mock "Genesis::Env" => {(
		name            => "test-env-$seq",
		type            => 'test',
		kit             => $kit,
		bosh            => sub {
			my $self = shift;
			return $bosh;
		},
		use_create_env  => 0,
		features        => Mock::ReferencedValue->new(['ha', 'tls']),
		iaas            => 'aws',
		scale           => 'dev',
		is_ocfp         => 0,
		cpi_name        => 'aws_cpi',
		cpi_enabled     => 1,
		deployments     => mock("Genesis::Env::Deployments::$seq" => {
			current_state => 'deployed',
		}),
		workpath => sub {
			my ($self, $path) = @_;
			return "/tmp/genesis-test-work/$path";
		},
		exodus_lookup => sub {
			my ($self, $key, $default) = @_;
			return { director_url => 'https://bosh.example.com', admin_user => 'admin' }
				if $key eq '.';
			return $default;
		},
		lookup => sub {
			my ($self, $key, $default) = @_;
			return $default;
		},
		path => sub { return "/mock/env/path/$_[1]" },
		file => 'test-env.yml',
	), @_};
}

# Convenience: instantiate the test subclass with minimal required args
sub make_hook {
	my %args = (
		env => mock_env(),
		rc  => 0,
		@_,
	);
	return Genesis::Hook::PostDeploy::test_kit->init(%args);
}

# ---------------------------------------------------------------------------
# Globals set before all subtests
# ---------------------------------------------------------------------------
$Genesis::VERSION = '3.1.0-rc.10';
$ENV{GENESIS_CALL_BIN} = 'genesis';
$ENV{GENESIS_KIT_HOOK} = 'post-deploy';
$ENV{GENESIS_CALL_ENV} = 'genesis test-env';

# ---------------------------------------------------------------------------
# Module loads
# ---------------------------------------------------------------------------
subtest 'Genesis::Hook::PostDeploy module loads' => sub {
	plan tests => 1;
	ok(defined(&Genesis::Hook::PostDeploy::init),
		'Genesis::Hook::PostDeploy::init is defined');
};

# ---------------------------------------------------------------------------
# init - required arguments
# ---------------------------------------------------------------------------
subtest 'init - dies when env is missing' => sub {
	plan tests => 1;

	throws_ok {
		Genesis::Hook::PostDeploy::test_kit->init(rc => 0)
	} qr/Missing required arguments for a perl-based kit hook call:.*env/,
		'init() without env dies with required-args message';
};

subtest 'init - dies when rc is missing' => sub {
	plan tests => 1;

	throws_ok {
		Genesis::Hook::PostDeploy::test_kit->init(env => mock_env())
	} qr/Missing required arguments for a perl-based kit hook call:.*rc/,
		'init() without rc dies with required-args message';
};

subtest 'init - dies when both env and rc are missing' => sub {
	plan tests => 1;

	throws_ok {
		Genesis::Hook::PostDeploy::test_kit->init()
	} qr/Missing required arguments for a perl-based kit hook call:/,
		'init() with no arguments dies with required-args message';
};

# ---------------------------------------------------------------------------
# init - valid construction
# ---------------------------------------------------------------------------
subtest 'init - returns blessed object with rc=0' => sub {
	plan tests => 6;

	my $env = mock_env();
	my $hook;
	lives_ok {
		$hook = Genesis::Hook::PostDeploy::test_kit->init(env => $env, rc => 0)
	} 'init() with env and rc=0 succeeds';

	ok(defined $hook, 'init() returns a defined value');
	isa_ok($hook, 'Genesis::Hook::PostDeploy',
		'returned object isa Genesis::Hook::PostDeploy');
	isa_ok($hook, 'Genesis::Hook',
		'returned object isa Genesis::Hook');
	is($hook->env, $env,
		'env() returns the env passed to init()');
	is($hook->{rc}, 0,
		'rc stored on object as 0');
};

subtest 'init - returns blessed object with rc=1' => sub {
	plan tests => 3;

	my $hook;
	lives_ok {
		$hook = Genesis::Hook::PostDeploy::test_kit->init(
			env => mock_env(),
			rc  => 1,
		)
	} 'init() with rc=1 succeeds';

	ok(defined $hook, 'init() returns a defined value');
	is($hook->{rc}, 1, 'rc stored on object as 1');
};

subtest 'init - complete flag starts at 0' => sub {
	plan tests => 1;

	my $hook = make_hook();
	is($hook->{complete}, 0, 'complete flag initializes to 0');
};

subtest 'init - type set from GENESIS_KIT_HOOK env var' => sub {
	plan tests => 1;

	my $hook = make_hook();
	is($hook->{type}, 'post-deploy',
		'type reflects GENESIS_KIT_HOOK=post-deploy');
};

subtest 'init - stores extra opts on object' => sub {
	plan tests => 2;

	my $hook = Genesis::Hook::PostDeploy::test_kit->init(
		env        => mock_env(),
		rc         => 0,
		interactive => 1,
		purpose    => 'test-purpose',
	);
	is($hook->{interactive}, 1,              'extra opt "interactive" stored on hook');
	is($hook->{purpose},     'test-purpose', 'extra opt "purpose" stored on hook');
};

# ---------------------------------------------------------------------------
# deploy_successful
# ---------------------------------------------------------------------------
subtest 'deploy_successful - returns true when rc is 0' => sub {
	plan tests => 1;

	my $hook = make_hook(rc => 0);
	ok($hook->deploy_successful,
		'deploy_successful() returns true when rc=0');
};

subtest 'deploy_successful - returns false when rc is 1' => sub {
	plan tests => 1;

	my $hook = make_hook(rc => 1);
	ok(!$hook->deploy_successful,
		'deploy_successful() returns false when rc=1');
};

subtest 'deploy_successful - returns false when rc is 255' => sub {
	plan tests => 1;

	my $hook = make_hook(rc => 255);
	ok(!$hook->deploy_successful,
		'deploy_successful() returns false when rc=255');
};

subtest 'deploy_successful - returns false for any non-zero rc' => sub {
	plan tests => 3;

	for my $rc (2, 127, 128) {
		my $hook = make_hook(rc => $rc);
		ok(!$hook->deploy_successful,
			"deploy_successful() returns false when rc=$rc");
	}
};

subtest 'deploy_successful - distinguishes rc=0 from rc=1 on same hook' => sub {
	plan tests => 2;

	my $success = make_hook(rc => 0);
	my $failure = make_hook(rc => 1);

	ok( $success->deploy_successful, 'rc=0 hook: deploy_successful is true');
	ok(!$failure->deploy_successful, 'rc=1 hook: deploy_successful is false');
};

# ---------------------------------------------------------------------------
# data
# ---------------------------------------------------------------------------
subtest 'data - returns a hash reference' => sub {
	plan tests => 1;

	my $hook = make_hook();
	my $data = $hook->data;
	ok(ref($data) eq 'HASH', 'data() returns a hash reference');
};

subtest 'data - returns empty hash on first call' => sub {
	plan tests => 1;

	my $hook = make_hook();
	my $data = $hook->data;
	is(scalar keys %$data, 0, 'data() returns empty hash on first call');
};

subtest 'data - returns the same reference on subsequent calls' => sub {
	plan tests => 2;

	my $hook = make_hook();
	my $first  = $hook->data;
	my $second = $hook->data;

	is(ref($first),  'HASH', 'first call returns hash reference');
	is($first, $second, 'second call returns the same reference as first');
};

subtest 'data - mutations are visible across calls' => sub {
	plan tests => 2;

	my $hook = make_hook();
	my $data = $hook->data;
	$data->{custom_key} = 'custom_value';

	my $again = $hook->data;
	is($again->{custom_key}, 'custom_value',
		'mutation on first ref visible through second call');
	is(scalar keys %{$hook->data}, 1,
		'data hash has exactly one key after one mutation');
};

subtest 'data - each new hook instance has its own hash' => sub {
	plan tests => 2;

	my $hook_a = make_hook();
	my $hook_b = make_hook();

	$hook_a->data->{x} = 1;

	is($hook_a->data->{x}, 1, 'hook_a data has key x');
	ok(!exists $hook_b->data->{x}, 'hook_b data does not have key x');
};

# ---------------------------------------------------------------------------
# command
# ---------------------------------------------------------------------------
subtest 'command - simple args joined with spaces' => sub {
	plan tests => 1;

	my $hook = make_hook();
	my $cmd = $hook->command('do', 'test');
	is($cmd, 'genesis test-env do test',
		'command() joins GENESIS_CALL_ENV and simple args with spaces');
};

subtest 'command - no args returns just the call env' => sub {
	plan tests => 1;

	my $hook = make_hook();
	my $cmd = $hook->command();
	is($cmd, 'genesis test-env',
		'command() with no args returns GENESIS_CALL_ENV alone');
};

subtest 'command - multiple args all joined' => sub {
	plan tests => 1;

	my $hook = make_hook();
	my $cmd = $hook->command('do', 'upload-stemcells');
	is($cmd, 'genesis test-env do upload-stemcells',
		'command() with two args returns full joined string');
};

subtest 'command - uses GENESIS_CALL_ENV over GENESIS_CALL' => sub {
	plan tests => 1;

	local $ENV{GENESIS_CALL_ENV} = 'genesis my-env';
	local $ENV{GENESIS_CALL}     = 'genesis other';

	my $hook = make_hook();
	my $cmd = $hook->command('action');
	is($cmd, 'genesis my-env action',
		'command() prefers GENESIS_CALL_ENV when both env vars are set');
};

subtest 'command - falls back to GENESIS_CALL when GENESIS_CALL_ENV is unset' => sub {
	plan tests => 1;

	local $ENV{GENESIS_CALL_ENV} = undef;
	local $ENV{GENESIS_CALL}     = 'genesis fallback-env';

	my $hook = make_hook();
	my $cmd = $hook->command('do', 'something');
	is($cmd, 'genesis fallback-env do something',
		'command() falls back to GENESIS_CALL when GENESIS_CALL_ENV is unset');
};

subtest 'command - args without special chars are not quoted' => sub {
	plan tests => 1;

	my $hook = make_hook();
	my $cmd = $hook->command('deploy', '--dry-run');
	is($cmd, 'genesis test-env deploy --dry-run',
		'command() does not quote plain args');
};

subtest 'command - arg containing the quoting trigger sequence is quoted' => sub {
	plan tests => 1;

	# The regex in command() is / \(\)!\*\?/ -- a literal string match.
	# Only an arg containing exactly that sequence (space, (, ), !, *, ?)
	# will be wrapped in single quotes.
	#
	# NOTE: command() modifies its @_ aliases in place, so $trigger_arg is
	# mutated after the call.  Build the expected string before calling.
	my $hook = make_hook();
	my $raw_arg  = 'x ()!*?';
	my $expected = "genesis test-env '$raw_arg'";
	my $cmd = $hook->command($raw_arg);
	is($cmd, $expected,
		'command() single-quotes arg that matches the special-char trigger sequence');
};

# ---------------------------------------------------------------------------
# results
# ---------------------------------------------------------------------------
subtest 'results - returns 1 unconditionally' => sub {
	plan tests => 1;

	my $hook = make_hook();
	is($hook->results, 1,
		'results() returns 1 unconditionally');
};

subtest 'results - returns 1 regardless of rc' => sub {
	plan tests => 2;

	my $success = make_hook(rc => 0);
	my $failure = make_hook(rc => 1);

	is($success->results, 1, 'results() returns 1 when rc=0');
	is($failure->results, 1, 'results() returns 1 when rc=1');
};

# ---------------------------------------------------------------------------
# Heavy methods exist as can() checks
# ---------------------------------------------------------------------------
subtest 'update_director_network_config - method exists' => sub {
	plan tests => 1;

	my $hook = make_hook();
	ok($hook->can('update_director_network_config'),
		'hook can() update_director_network_config');
};

subtest 'upload_stemcells - method exists' => sub {
	plan tests => 1;

	my $hook = make_hook();
	ok($hook->can('upload_stemcells'),
		'hook can() upload_stemcells');
};

subtest 'upload_runtime_configs - method exists' => sub {
	plan tests => 1;

	my $hook = make_hook();
	ok($hook->can('upload_runtime_configs'),
		'hook can() upload_runtime_configs');
};

# Per-config value validation.  bosh-configs.runtime.<name> must accept
# a hash (options), a JSON boolean true (enable with defaults), OR a
# JSON boolean false (explicitly disable).  Explicit-false was
# previously rejected, which broke user expectations: the only way to
# turn off a single runtime config was to omit its key entirely, and
# users configuring via defaults + per-env overrides had no way to
# disable a config that a shared default turned on.
subtest 'upload_runtime_configs - accepts per-config false to disable' => sub {
	plan tests => 4;

	my @hook_calls;
	my $env = mock_env(
		lookup => sub {
			my ($self, $key, $default) = @_;
			return { blacksmith => JSON::PP::false, dns => JSON::PP::true }
				if $key eq 'bosh-configs.runtime';
			return $default;
		},
		has_hook => sub { $_[1] eq 'runtime-config' ? 1 : 0 },
		notify   => sub { 1 },
		kit      => $kit,
		run_hook => sub {
			my ($self, $hook, %opts) = @_;
			push @hook_calls, { hook => $hook, args => $opts{args} };
			return ('', 0, '');
		},
	);
	my $hook = Genesis::Hook::PostDeploy::test_kit->init(env => $env, rc => 0);

	my ($out, $err) = output_from { eval { $hook->upload_runtime_configs } };
	is $@, '', 'no bail when a per-config value is false';
	like $err, qr/done/, 'reports completion on stderr';
	is $out, '', 'nothing on stdout';
	is_deeply $hook_calls[0]{args},
		{ blacksmith => JSON::PP::false, dns => JSON::PP::true },
		'runtime-config hook receives the full opts hash including false values';
};

subtest 'upload_runtime_configs - still bails on plain-string per-config value' => sub {
	plan tests => 1;

	my $env = mock_env(
		lookup => sub {
			my ($self, $key, $default) = @_;
			return { blacksmith => 'yes' } if $key eq 'bosh-configs.runtime';
			return $default;
		},
		has_hook => sub { $_[1] eq 'runtime-config' ? 1 : 0 },
		notify   => sub { 1 },
		kit      => $kit,
	);
	my $hook = Genesis::Hook::PostDeploy::test_kit->init(env => $env, rc => 0);

	eval { $hook->upload_runtime_configs };
	like $@, qr/hash reference or boolean/i,
		'string value still rejected; error mentions boolean as accepted type';
};

subtest 'upload_director_cpi_config - method exists' => sub {
	plan tests => 1;

	my $hook = make_hook();
	ok($hook->can('upload_director_cpi_config'),
		'hook can() upload_director_cpi_config');
};

subtest 'upload_director_cpi_config - delegates to env' => sub {
	plan tests => 3;

	# Build an env mock whose upload_director_cpi_config captures the call
	# and returns a sentinel. The hook's method should pass through opts
	# verbatim and return whatever the env returned.
	my @env_calls;
	my $env = mock_env(
		upload_director_cpi_config => sub {
			my ($self, %opts) = @_;
			push @env_calls, \%opts;
			return 'sentinel-return-value';
		},
	);
	my $hook = Genesis::Hook::PostDeploy::test_kit->init(env => $env, rc => 0);

	my $ret = $hook->upload_director_cpi_config(credhub_prefix => '/x/');

	is $ret, 'sentinel-return-value',
		'hook returns whatever env->upload_director_cpi_config returned';
	is scalar(@env_calls), 1,
		'env->upload_director_cpi_config was called exactly once';
	is_deeply $env_calls[0], { credhub_prefix => '/x/' },
		'opts passed through verbatim';
};

subtest '_commit_config_credhub_secrets - method exists' => sub {
	plan tests => 1;

	my $hook = make_hook();
	ok($hook->can('_commit_config_credhub_secrets'),
		'hook can() _commit_config_credhub_secrets');
};

subtest 'upload_stemcells - returns immediately without action when rc is non-zero' => sub {
	plan tests => 1;

	# When deploy_successful is false, upload_stemcells must return early.
	# We verify this by ensuring no BOSH call is attempted (the mock env has
	# no get_target_bosh, so any BOSH access would die).
	my $hook = make_hook(rc => 1);
	my $ret;
	lives_ok {
		$ret = $hook->upload_stemcells
	} 'upload_stemcells() with rc=1 returns early without BOSH access';
};

# ---------------------------------------------------------------------------
# update_director_network_config - the network claims lock
# ---------------------------------------------------------------------------
# The director's own cloud config is built from the claims every deployment on
# that director has recorded, and the step rewrites the director's network
# record.  It holds the director's network claims lock while it does, so a
# deploy on the same director can't record claims that the rewrite then
# erases.  When another process holds the lock, the step waits for it, and if
# the wait runs out, or the lock is stale, it fails only this step.

my @netcalls; # director, hook, and vault calls, in order
my $net_seq = 0;

# The director's real check that this process still holds the lock, for
# every director double below.  It works through the double's own
# network_locked_by_me and check_network_lock; the check for an older
# Genesis's lock is tested with the director.
my %REAL_LOCK_CHECK = (
	ensure_network_lock_held    => \&Service::BOSH::Director::ensure_network_lock_held,
	_refuse_legacy_network_lock => sub { 1 },
);

# net_bosh - a director mock whose lock answers come from @$states in turn
# (the last one repeats), or from its own state once this process takes it
sub net_bosh {
	my (%o) = @_;
	my $alias  = $o{alias} // 'lab-ocf';
	my @states = @{$o{states} // [{status => 'unlocked'}]};
	my $mine   = 0;
	my $tries  = 0;
	my $asked  = 0;   # how often this process asked whether the lock is still its own
	$net_seq++;
	return mock "Mock::PostDeploy::NetBosh$net_seq" => {
		alias => $alias,
		%REAL_LOCK_CHECK,
		check_network_lock => sub {
			push @netcalls, ['check_network_lock', $alias];
			# Past the cap, a lock that can't be taken reads stale, which ends
			# any wait loop that would otherwise keep going
			return {status => 'stale', description => 'runaway wait loop'} if $o{acquire_cap} && $tries > $o{acquire_cap};
			return {status => 'locked', description => 'just now by this process'} if $mine;
			return @states > 1 ? shift(@states) : $states[0];
		},
		acquire_network_lock => sub {
			push @netcalls, ['acquire_network_lock', $alias];
			$tries++;
			die $o{fail_acquire} if $o{fail_acquire};
			$mine = 1;
		},
		network_locked_by_me => sub {
			# With lose_lock_after, another process takes the lock over once
			# this one has been told that many times that it holds it
			if ($mine && defined($o{lose_lock_after}) && $asked++ >= $o{lose_lock_after}) {
				$mine = 0;
				@states = ({status => 'locked', description => 'about 2 minutes ago by ops@jumpbox (env: other, pid: 99)'});
			}
			return $mine;
		},
		clear_network_lock   => sub {
			push @netcalls, ['clear_network_lock', $alias];
			die $o{fail_clear} if $o{fail_clear};
			$o{on_clear}->() if $o{on_clear};
			$mine = 0;
			1;
		},
		network_lock_path    => "secret/exodus/$alias/bosh/network-claim-lock",
		# The real release, which works through the calls above
		release_network_lock => sub {
			push @netcalls, ['release_network_lock', $alias];
			return Service::BOSH::Director::release_network_lock(@_);
		},
		upload_config => sub {
			my ($self, $content, $type, $name) = @_;
			push @netcalls, ['upload_config', $alias, $type, $name];
			die "director refused the cloud config\n" if $o{fail_upload};
			return 1;
		},
	};
}

sub net_env {
	my (%o) = @_;
	my $self_bosh   = $o{self_bosh};
	my $create_env  = $o{create_env} ? 1 : 0;
	$net_seq++;
	my $vault = mock "Mock::PostDeploy::NetVault$net_seq" => {
		get_path_strict => sub {
			my ($self, $path) = @_;
			push @netcalls, ['get_path_strict', $path];
			die $o{fail_read} if $o{fail_read};
			if (defined $o{read_stderr}) {
				# The real strict read, so a failure carries the text it really raises
				no warnings 'redefine';
				local *Service::Vault::query = sub { return ('', 1, $o{read_stderr}) };
				return bless({url => 'https://v:8200'}, 'Service::Vault')->get_path_strict($path);
			}
			return $o{stored};
		},
		set_path => sub {
			my ($self, @args) = @_;
			push @netcalls, ['set_path', @args];
			die "vault sealed\n" if $o{fail_set_path};
			return 1;
		},
	};
	return mock_env(
		name                    => 'lab-ocf',
		type                    => 'bosh',
		use_create_env          => $create_env,
		can_build_cloud_configs => 1,
		notify                  => sub { 1 },
		exodus_base             => 'secret/exodus/lab-ocf/bosh',
		vault                   => $vault,
		get_call_path_with_env  => sub { wantarray ? ('genesis', 'lab-ocf') : 'genesis lab-ocf' },
		get_target_bosh => sub {
			my ($self, $opts) = @_;
			push @netcalls, ['get_target_bosh', $opts->{self} ? 'self' : 'default'];
			# create-env directors answer for themselves with no option
			return ($opts->{self} || $create_env) ? $self_bosh : die "the parent director was asked for\n";
		},
		run_hook => sub {
			my ($self, $hook, %opts) = @_;
			push @netcalls, ['run_hook', $hook, $opts{purpose} // ''];
			die "the director cloud-config hook failed\n" if $o{fail_hook};
			return ("director: yes\n", $o{network} // {subnets => {'ocfp-2' => {claims => {}}}});
		},
	);
}

sub netcall {
	my (@want) = @_;
	CALL: for my $i (0..$#netcalls) {
		for my $j (0..$#want) {
			next CALL unless defined($netcalls[$i][$j]) && $netcalls[$i][$j] eq $want[$j];
		}
		return $i;
	}
	return undef;
}

subtest 'update_director_network_config - takes the lock before the hook and releases it after the exodus write' => sub {
	plan tests => 6;
	@netcalls = ();
	my $bosh = net_bosh();
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my $ret;
	output_from { $ret = $hook->update_director_network_config };
	my $acquire = netcall('acquire_network_lock', 'lab-ocf');
	my $build   = netcall('run_hook', 'cloud-config', 'director');
	my $write   = netcall('set_path', 'secret/exodus/lab-ocf/bosh/network');
	my $release = netcall('clear_network_lock', 'lab-ocf');
	ok(defined $acquire && defined $build && $acquire < $build, 'the lock is taken before the hook runs')
		or diag explain \@netcalls;
	ok(defined $write && defined $acquire && $acquire < $write, 'and before the exodus write');
	ok(defined $release && $release > $write, 'and released after the exodus write');
	ok(defined(netcall('upload_config', 'lab-ocf', 'cloud', 'lab-ocf.bosh.director')), 'the director config is uploaded');
	ok(!$bosh->network_locked_by_me, 'no lock of ours is left');
	is($ret, 1, 'the step reports success');
};

subtest 'update_director_network_config - waits for a lock that another process releases' => sub {
	plan tests => 5;
	no warnings 'once';
	local $Genesis::Hook::PostDeploy::NETWORK_LOCK_POLL_SECONDS = 1;
	local $ENV{GENESIS_NETWORK_LOCK_WAIT} = 30;
	@netcalls = ();
	my $held = {status => 'locked', description => 'about 1 minute ago by ubuntu@bastion (env: cf, pid: 4242)'};
	my $bosh = net_bosh(states => [$held, $held, {status => 'unlocked'}]);
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my ($ret, $out, $err);
	($out, $err) = output_from { $ret = $hook->update_director_network_config };
	is(scalar(grep { $_->[0] eq 'check_network_lock' } @netcalls[0..(netcall('acquire_network_lock') // 0)]), 3,
		'the lock is checked until the third check finds it free');
	my $all = ($out.$err) =~ s/\s+/ /gr;
	like($all, qr/held about 1 minute ago by ubuntu\@bastion \(env: cf, pid: 4242\); waiting up to 30 seconds/, 'the wait names the holder and the limit');
	is(scalar(() = $all =~ /waiting up to/g), 1, 'and is announced once');
	ok(defined(netcall('set_path')), 'the step then completes');
	is($ret, 1, 'and reports success');
};

subtest 'update_director_network_config - fails only this step when the wait runs out' => sub {
	plan tests => 8;
	no warnings 'once';
	local $Genesis::Hook::PostDeploy::NETWORK_LOCK_POLL_SECONDS = 1;
	local $ENV{GENESIS_NETWORK_LOCK_WAIT} = 2;
	@netcalls = ();
	my $held = {status => 'locked', description => 'about 3 minutes ago by ubuntu@bastion (env: cf, pid: 4242)'};
	my $bosh = net_bosh(states => [$held]);
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my ($ret, $out, $err);
	lives_ok { ($out, $err) = output_from { $ret = $hook->update_director_network_config } } 'the step does not bail';
	my $all = ($out.$err) =~ s/\s+/ /gr; # the error is wrapped to the terminal
	is($ret, 0, 'it returns 0, so only this step fails');
	ok(!defined(netcall('run_hook')), 'no hook runs');
	ok(!defined(netcall('upload_config')), 'nothing is uploaded');
	ok(!grep({ $_->[0] =~ /^(acquire|clear)_network_lock$/ } @netcalls), 'the other process\'s lock is left untouched');
	like($all, qr/held about 3 minutes ago by ubuntu\@bastion \(env: cf, pid: 4242\)/, 'the error names the holder');
	like($all, qr/genesis lab-ocf bosh-configs upload --type cloud --name lab-ocf\.bosh\.director -y/,
		'and gives the exact command that finishes the step');
	like($all, qr/deployed and is working, but its own cloud config lab-ocf\.bosh\.director and its network record in exodus were not updated/,
		'and says the director deployed but its network record was not updated');
};

subtest 'update_director_network_config - fails this step when every attempt to take the lock errors' => sub {
	plan tests => 8;
	no warnings 'once';
	local $Genesis::Hook::PostDeploy::NETWORK_LOCK_POLL_SECONDS = 1;
	local $ENV{GENESIS_NETWORK_LOCK_WAIT} = 2;
	@netcalls = ();
	# The vault read answers unlocked while every write fails, so the lock never
	# looks held.  The cap ends the wait if a regression stops it from counting.
	my $bosh = net_bosh(fail_acquire => "vault write failed: permission denied\n", acquire_cap => 40);
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my ($ret, $out, $err);
	my $start = time;
	($out, $err) = output_from { $ret = $hook->update_director_network_config };
	ok(time - $start < 10, 'within the wait limit');
	my $attempts = scalar(grep { $_->[0] eq 'acquire_network_lock' } @netcalls);
	ok($attempts >= 2 && $attempts <= 4, 'the attempts are spaced by the poll interval') or diag "attempts: $attempts";
	is($ret, 0, 'the step returns 0, so only this step fails');
	ok(!defined(netcall('run_hook')), 'no hook runs');
	ok(!defined(netcall('upload_config')), 'nothing is uploaded');
	my $all = ($out.$err) =~ s/\s+/ /gr; # the error is wrapped to the terminal
	like($all, qr/vault write failed: permission denied/, 'the error reports the last failure');
	like($all, qr/genesis lab-ocf bosh-configs upload --type cloud --name lab-ocf\.bosh\.director -y/,
		'and gives the exact command that finishes the step');
	ok(!grep({ $_->[0] eq 'clear_network_lock' } @netcalls), 'no lock is cleared, since none was taken');
};

subtest 'update_director_network_config - fails at once on a stale lock and leaves it in place' => sub {
	plan tests => 5;
	no warnings 'once';
	local $Genesis::Hook::PostDeploy::NETWORK_LOCK_POLL_SECONDS = 1;
	local $ENV{GENESIS_NETWORK_LOCK_WAIT} = 30;
	@netcalls = ();
	my $stale = {status => 'stale', description => 'about 2 hours ago by ubuntu@bastion (env: cf, pid: 4242)'};
	my $bosh = net_bosh(states => [$stale]);
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my ($ret, $out, $err);
	my $start = time;
	($out, $err) = output_from { $ret = $hook->update_director_network_config };
	is($ret, 0, 'the step fails');
	ok(time - $start < 5, 'without waiting');
	ok(!grep({ $_->[0] =~ /^(acquire|clear)_network_lock$/ } @netcalls), 'the stale lock is not cleared');
	my $all = ($out.$err) =~ s/\s+/ /gr; # the error is wrapped to the terminal
	like($all, qr/stale: it was taken about 2 hours ago by ubuntu\@bastion/, 'the error names the stale holder');
	like($all, qr/genesis lab-ocf bosh-configs upload --type cloud --name lab-ocf\.bosh\.director -y/, 'and gives the command that finishes the step');
};

# Building the director's cloud config and uploading it both take time,
# and the exodus write clears the director's whole network record, so the
# step checks that it still holds the lock before the upload and again
# before the write.
subtest 'update_director_network_config - a lock lost while the config was built stops the upload' => sub {
	plan tests => 7;
	@netcalls = ();
	my $bosh = net_bosh(lose_lock_after => 0);
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my ($out, $err, $died);
	($out, $err) = output_from { eval { $hook->update_director_network_config; 1 } or $died = $@ };
	my $all = (($died // '').$out.$err) =~ s/\s+/ /gr;
	ok(defined(netcall('run_hook', 'cloud-config', 'director')), 'the director cloud config was built');
	like($all, qr/Cannot upload the cloud config.*lab-ocf.*no longer holds.*ops\@jumpbox/,
		'the step stops, naming who holds the lock now');
	like($all, qr/failed while uploading the director cloud config/, 'and says which part of the step it was');
	like($all, qr/its own cloud config lab-ocf\.bosh\.director and its network record in exodus were not updated/,
		'and that neither the cloud config nor the network record was updated');
	ok(!defined(netcall('upload_config')), 'nothing is uploaded');
	ok(!defined(netcall('set_path')), 'no network record is written');
	ok(!defined(netcall('clear_network_lock')), 'and the other process\'s lock is left alone');
};

subtest 'update_director_network_config - a lock lost during the upload stops the exodus write' => sub {
	plan tests => 8;
	@netcalls = ();
	my $bosh = net_bosh(lose_lock_after => 1);
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my ($out, $err, $died);
	($out, $err) = output_from { eval { $hook->update_director_network_config; 1 } or $died = $@ };
	my $all = (($died // '').$out.$err) =~ s/\s+/ /gr;
	ok(defined(netcall('upload_config', 'lab-ocf', 'cloud', 'lab-ocf.bosh.director')), 'the director config had been uploaded');
	like($all, qr/Cannot write the network claims.*lab-ocf.*no longer holds.*ops\@jumpbox/,
		'the step stops, naming who holds the lock now');
	like($all, qr/failed while storing the director network details in exodus/, 'and says which part of the step it was');
	like($all, qr/its own cloud config lab-ocf\.bosh\.director was uploaded, but its network record in exodus was not updated/,
		'that the cloud config was uploaded and the network record was not updated');
	unlike($all, qr/were not updated/, 'without saying the cloud config was not updated');
	like($all, qr/genesis lab-ocf bosh-configs upload --type cloud --name lab-ocf\.bosh\.director -y/,
		'and gives the command that finishes the step');
	ok(!defined(netcall('set_path')), 'no network record is written over the other process\'s');
	ok(!defined(netcall('clear_network_lock')), 'and the other process\'s lock is left alone');
};

subtest 'update_director_network_config - releases the lock when a step inside it fails' => sub {
	plan tests => 9;
	my %cases = (
		'a failed upload'       => {fail_upload   => 1, error => qr/director refused the cloud config/},
		'a failed exodus write' => {fail_set_path => 1, error => qr/vault sealed/},
		'a failed hook'         => {fail_hook     => 1, error => qr/the director cloud-config hook failed/},
	);
	for my $case (sort keys %cases) {
		my $c = $cases{$case};
		@netcalls = ();
		my $bosh = net_bosh(fail_upload => $c->{fail_upload});
		my $hook = make_hook(env => net_env(self_bosh => $bosh, fail_set_path => $c->{fail_set_path}, fail_hook => $c->{fail_hook}));
		throws_ok { output_from { $hook->update_director_network_config } } $c->{error}, "$case is reported";
		ok(defined(netcall('clear_network_lock', 'lab-ocf')), "$case: the lock is released");
		ok(!$bosh->network_locked_by_me, "$case: no lock of ours is left");
	}
};

subtest 'update_director_network_config - says what the write changes before it writes' => sub {
	plan tests => 5;
	@netcalls = ();
	my $bosh = net_bosh();
	my $stored = {subnets => {'ocfp-2' => {claims => {'lab-ocf.bosh.net-compilation' => '10.0.0.1-10.0.0.4'}}}};
	my $hook = make_hook(env => net_env(self_bosh => $bosh, stored => $stored, network => {
		subnets => {'ocfp-2' => {claims => {'lab-ocf.bosh.net-compilation' => '10.0.0.1-10.0.0.6'}}},
	}));
	my ($out, $err) = output_from { $hook->update_director_network_config };
	my $all = ($out.$err) =~ s/\s+/ /gr;
	like($all, qr{the network claims at secret/exodus/lab-ocf/bosh/network change: lab-ocf\.bosh\.net-compilation \(ocfp-2\): adds 10\.0\.0\.5-10\.0\.0\.6},
		'the summary names the path, the network, the subnet, and the added addresses');
	my $read  = netcall('get_path_strict', 'secret/exodus/lab-ocf/bosh/network');
	my $write = netcall('set_path', 'secret/exodus/lab-ocf/bosh/network');
	ok(defined $read && defined $write && $read < $write, 'the record is read strictly before it is written');
	ok(index($all, 'change:') < index($all, 'storing director network details'), 'and the summary comes before the write');

	@netcalls = ();
	$hook = make_hook(env => net_env(self_bosh => net_bosh(), stored => {}, network => {subnets => {}}));
	($out, $err) = output_from { $hook->update_director_network_config };
	unlike(($out.$err) =~ s/\s+/ /gr, qr/the network claims at .* (?:keep the same addresses|change)/, 'an unchanged record prints no summary');
	ok(defined(netcall('set_path')), 'and is still written');
};

subtest 'update_director_network_config - a failed strict read after a good deploy says what failed and what to check' => sub {
	plan tests => 9;
	@netcalls = ();
	my $bosh = net_bosh();
	my $read_error = "Could not read secret/exodus/lab-ocf/bosh/network from vault at https://v:8200: permission denied\n";
	my $hook = make_hook(env => net_env(self_bosh => $bosh, fail_read => $read_error));
	my ($err, $out);
	throws_ok { ($out) = output_from { $hook->update_director_network_config } } qr/BOSH director deployed and is working/,
		'the failure is reported as the director having deployed';
	$err = $@ =~ s/\s+/ /gr;
	like($err, qr/while storing the director network details in exodus/, 'it names the step');
	# The read comes after the upload, so "not updated" is true of the
	# record alone (D156, T486)
	like($err, qr/its own cloud config lab-ocf\.bosh\.director was uploaded, but its network record in exodus was not updated/,
		'it says the cloud config was uploaded and the network record was not updated');
	unlike($err, qr/were not updated/, 'and does not say the cloud config was not updated');
	like($err, qr/secret\/exodus\/lab-ocf\/bosh\/network.*permission denied/, 'and the path and safe\'s reason');
	like($err, qr/token has expired or has no read or write access.*sealed or unreachable|sealed or unreachable.*token has expired/s,
		'it gives the likely causes');
	like($err, qr/safe vault status.*safe export secret\/exodus\/lab-ocf\/bosh\/network.*genesis lab-ocf bosh-configs upload --type cloud --name lab-ocf\.bosh\.director -y/,
		'and what to check and the command that finishes the step');
	ok(defined(netcall('clear_network_lock', 'lab-ocf')), 'the lock is released');
	ok(!defined(netcall('set_path')), 'and nothing is written');
};

subtest 'update_director_network_config - a failed strict read reports once, with one prefix and one set of causes' => sub {
	plan tests => 11;
	# Carp::Always, which the harness may load, appends a stack trace to every
	# die; the operator sees the message without it
	local $SIG{__DIE__} = 'DEFAULT';
	require_ok 'Service::Vault';
	@netcalls = ();
	my $hook = make_hook(env => net_env(
		self_bosh   => net_bosh(),
		read_stderr => "!! permission denied reading secret/exodus/lab-ocf/bosh/network\n",
	));
	throws_ok { output_from { $hook->update_director_network_config } } qr/BOSH director deployed and is working/,
		'the failure is reported as the director having deployed';
	# The block an operator is shown, which the caught error makes on request
	my $raw = $@->rendered;
	my $err = $raw =~ s/\s+/ /gr;
	is(scalar(() = $raw =~ /\[FATAL\]/g), 1, 'it carries one [FATAL] prefix');
	is(scalar(() = $err =~ /likely causes|usually means/gi), 1, 'and one paragraph of likely causes');
	like($err, qr/while storing the director network details in exodus/, 'it still names the step');
	like($err, qr/Could not read secret\/exodus\/lab-ocf\/bosh\/network from vault at https:\/\/v:8200: safe exited \d+ \(permission denied\)/,
		'and the path, the vault, and safe\'s reason');
	like($err, qr/safe auth.*safe export secret\/exodus\/lab-ocf\/bosh\/network/,
		'and the remedy for a refusal, with the check to run');
	unlike($err, qr/safe vault status/, 'and not the check for an outage');
	like($err, qr/genesis lab-ocf bosh-configs upload --type cloud --name lab-ocf\.bosh\.director -y/,
		'and the command that finishes the step');
	my @starts = ($raw =~ /\n[ \t]*\n( *)\S/g);
	is_deeply([sort {$a <=> $b} map {length} @starts], [(length($starts[0])) x @starts],
		'every paragraph after the first starts at the same indent');
	cmp_ok(max_indent($raw), '<=', 8, 'and nothing is indented past one wrap');
};

# The text of the real bail from the code that raises it, so the step is tested
# against what an operator gets and not against a stand-in
sub real_bail {
	my ($code) = @_;
	local $ENV{NOCOLOR} = 'y';
	eval { $code->(); 1 } and die "the code did not bail\n";
	return $@;
}

sub max_indent {
	my ($text) = @_;
	my ($max) = sort {$b <=> $a} map {/^( *)\S/ ? length($1) : 0} split /\n/, $text;
	return $max // 0;
}

subtest 'update_director_network_config - an error that lists its own causes gets no second list' => sub {
	local $SIG{__DIE__} = 'DEFAULT';
	require Genesis::Hook::CloudConfig::Director;
	require Genesis::Hook::CloudConfig;
	my $own = mock "Mock::PostDeploy::ClaimsEnv" => {
		exodus_base     => 'secret/exodus/lab-ocf/bosh',
		use_create_env  => 0,
		get_target_bosh => sub { mock "Mock::PostDeploy::ClaimsBosh" => {
			alias       => 'lab-ocf',
			deployments => sub { {cf => 1, shield => 1} },
		} },
	};
	my $director = mock "Mock::PostDeploy::ClaimsHook" => {env => $own};
	require IPv4;
	my @cases = (
		['an empty claims record on a director with deployments',
			real_bail(sub { Genesis::Hook::CloudConfig::Director::_check_claims_record_not_lost($director, {}) }),
			qr/GENESIS_ALLOW_EMPTY_CLAIMS=1/, qr/failed or partial claims write/],
		['two networks claiming the same addresses',
			real_bail(sub { Genesis::Hook::CloudConfig::_bail_on_claim_clash(
				$director, 'cf', 'cf-subnet', IPv4->range('10.8.0.4-10.8.0.6'),
				{other => IPv4->range('10.8.0.5-10.8.0.9')}) }),
			qr/both claim/, qr/saved claims without holding the network claims lock/],
		['a vault error with its likely causes',
			real_bail(sub { Genesis::bail("Could not reach the vault.  Likely causes are an expired token.  Check #C{safe vault status}.") }),
			qr/Could not reach the vault/, qr/Likely causes are an expired token/],
	);
	plan tests => 5 * @cases + 5;
	for my $case (@cases) {
		my ($name, $nested, $says, $cause) = @$case;
		@netcalls = ();
		my $hook = make_hook(env => net_env(self_bosh => net_bosh(), fail_read => $nested));
		throws_ok { output_from { $hook->update_director_network_config } } qr/BOSH director deployed and is working/,
			"$name is reported as the director having deployed";
		my $raw = $@->rendered;
		my $err = $raw =~ s/\s+/ /gr;
		is(scalar(() = $raw =~ /\[FATAL\]/g), 1, "$name carries one [FATAL] prefix");
		like($err, $says, "$name keeps what it said");
		unlike($err, qr/vault is sealed or unreachable, the token has expired/, "$name gets no second list of causes from the step");
		cmp_ok(max_indent($raw), '<=', 8, "$name stays within one wrap of indent");
	}

	# An error Genesis does not word, here a bare die, has no causes of its own
	@netcalls = ();
	my $hook = make_hook(env => net_env(self_bosh => net_bosh(), fail_read => "connection reset by peer\n"));
	throws_ok { output_from { $hook->update_director_network_config } } qr/BOSH director deployed and is working/,
		'a bare die is reported as the director having deployed';
	my $raw = $@->rendered;
	like($raw =~ s/\s+/ /gr, qr/connection reset by peer/, 'it keeps the text it died with');
	like($raw =~ s/\s+/ /gr, qr/This usually means the vault is sealed or unreachable, the token has expired/,
		'and the step adds the causes and checks for it');
	like($raw =~ s/\s+/ /gr, qr/safe vault status.*safe export secret\/exodus\/lab-ocf\/bosh\/network/, 'with the checks to run');
	cmp_ok(max_indent($raw), '<=', 8, 'at one wrap of indent');
};

subtest 'update_director_network_config - the wait is announced again when its reason changes' => sub {
	plan tests => 3;
	no warnings 'once';
	local $Genesis::Hook::PostDeploy::NETWORK_LOCK_POLL_SECONDS = 1;
	local $ENV{GENESIS_NETWORK_LOCK_WAIT} = 30;
	@netcalls = ();
	my $held = {status => 'locked', description => 'about 1 minute ago by ubuntu@bastion (env: cf, pid: 4242)'};
	my $free = {status => 'unlocked'};

	# A failed take of a free lock, then a lock held by someone else, then free again
	my $takes = 0;
	my $base = net_bosh(states => [$free, $free, $held, $held, $free]);
	my $bosh = mock "Mock::PostDeploy::ChangingBosh" => {
		alias                => 'lab-ocf',
		check_network_lock   => sub { $base->check_network_lock },
		acquire_network_lock => sub { die "vault write failed\n" if ++$takes == 1; $base->acquire_network_lock },
		network_locked_by_me => sub { $base->network_locked_by_me },
		clear_network_lock   => sub { $base->clear_network_lock },
		network_lock_path    => sub { $base->network_lock_path },
		release_network_lock => sub { Service::BOSH::Director::release_network_lock($_[0]) },
		upload_config        => sub { $base->upload_config(@_[1..$#_]) },
		%REAL_LOCK_CHECK,
	};
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	my ($out, $err) = output_from { $hook->update_director_network_config };
	my $all = ($out.$err) =~ s/\s+/ /gr;
	like($all, qr/could not be taken \(vault write failed.*retrying for up to 30 seconds/, 'a vault error is announced');
	like($all, qr/is held about 1 minute ago by ubuntu\@bastion.*waiting up to 30 seconds/, 'then the lock held by another process is announced');
	is(scalar(() = $all =~ /waiting up to|retrying for up to/g), 2, 'each once');
};

subtest 'update_director_network_config - releases the lock on a signal' => sub {
	plan tests => 4;
	@netcalls = ();
	my $sent = 0;
	my $base_bosh = net_bosh();
	# Delivers TERM to ourselves while the lock is held, which is the only way
	# to exercise the handler the step installs
	my $signal_bosh = mock "Mock::PostDeploy::SignalBosh" => {
		alias                => 'lab-ocf',
		check_network_lock   => sub { $base_bosh->check_network_lock },
		acquire_network_lock => sub { $base_bosh->acquire_network_lock },
		network_locked_by_me => sub { $base_bosh->network_locked_by_me },
		clear_network_lock   => sub { $base_bosh->clear_network_lock },
		network_lock_path    => sub { $base_bosh->network_lock_path },
		release_network_lock => sub { Service::BOSH::Director::release_network_lock($_[0]) },
		upload_config        => sub { $sent++; kill TERM => $$; return 1 },
		%REAL_LOCK_CHECK,
	};
	my $hook = make_hook(env => net_env(self_bosh => $signal_bosh));
	throws_ok { output_from { $hook->update_director_network_config } } qr/Terminated/, 'TERM stops the step';
	is($sent, 1, 'it arrived while the lock was held');
	ok(defined(netcall('clear_network_lock', 'lab-ocf')), 'the lock is released on the way out');
	ok(!$base_bosh->network_locked_by_me, 'no lock of ours is left');
};

subtest 'update_director_network_config - releases through the director\'s release, which logs rather than dies' => sub {
	plan tests => 4;
	@netcalls = ();
	my $bosh = net_bosh();
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	output_from { $hook->update_director_network_config };
	ok(defined(netcall('release_network_lock', 'lab-ocf')), 'the lock is released through release_network_lock');
	ok(defined(netcall('clear_network_lock', 'lab-ocf')), 'which clears the lock this process holds');

	@netcalls = ();
	my $failing = net_bosh(fail_clear => "Could not write the lock: Vault is sealed\n");
	$hook = make_hook(env => net_env(self_bosh => $failing));
	my ($out, $err);
	($out, $err) = output_from { eval { $hook->update_director_network_config } };
	like(($out.$err) =~ s/\s+/ /gr, qr/could not be released.*Vault is sealed/, 'a release that fails is logged with why');
	like($out.$err, qr/network-claim-lock/, 'naming where the lock is stored');
};

subtest 'the post-deploy network update fails when its lock release fails' => sub {
	@netcalls = ();
	my $failing = net_bosh(fail_clear => "Could not write the lock: Vault is sealed\n");
	my $hook = make_hook(env => net_env(self_bosh => $failing));
	my ($ret, $err);
	output_from { $ret = eval { $hook->update_director_network_config }; $err = $@ };
	ok(!defined($ret), 'the step does not report success');
	ok($err, 'it fails');
	my $text = ($err // '') =~ s/\s+/ /gr;
	like($text, qr/lab-ocf BOSH director deployed/, 'saying the director deployed');
	like($text, qr{secret/exodus/lab-ocf/bosh/network-claim-lock}, 'naming the lock');
	like($text, qr/may still be held/, 'and saying it may still be held');
	ok(defined(netcall('set_path', 'secret/exodus/lab-ocf/bosh/network')), 'after the network record was written');
};

subtest 'update_director_network_config - a signal during the release waits for the release to finish' => sub {
	plan tests => 4;
	for my $signal (qw/INT TERM/) {
		@netcalls = ();
		my $finished = 0;
		my $bosh = net_bosh(on_clear => sub { kill $signal => $$; $finished = 1 });
		my $hook = make_hook(env => net_env(self_bosh => $bosh));
		throws_ok { output_from { $hook->update_director_network_config } }
			qr/^(?:Interrupted by user|Terminated)\b/, "$signal: the step still stops with the signal";
		ok($finished && !$bosh->network_locked_by_me, "$signal: after the release has run to its end");
	}
};

subtest 'update_director_network_config - a signal while the lock is being taken stops the step' => sub {
	plan tests => 8;
	no warnings 'once';
	local $Genesis::Hook::PostDeploy::NETWORK_LOCK_POLL_SECONDS = 1;
	local $ENV{GENESIS_NETWORK_LOCK_WAIT} = 30;
	for my $signal (qw/INT TERM/) {
		@netcalls = ();
		my ($takes, $uploads) = (0, 0);
		my $base = net_bosh();
		my $bosh = mock "Mock::PostDeploy::AcquireSignalBosh" => {
			alias                => 'lab-ocf',
			check_network_lock   => sub { $base->check_network_lock },
			acquire_network_lock => sub {
				if (++$takes == 1) { kill $signal => $$; my $x = 0; $x++ for 1 .. 10 }
				$base->acquire_network_lock;
			},
			network_locked_by_me => sub { $base->network_locked_by_me },
			clear_network_lock   => sub { $base->clear_network_lock },
			network_lock_path    => sub { $base->network_lock_path },
			release_network_lock => sub { Service::BOSH::Director::release_network_lock($_[0]) },
			upload_config        => sub { $uploads++; $base->upload_config(@_[1..$#_]) },
			%REAL_LOCK_CHECK,
		};
		my $hook = make_hook(env => net_env(self_bosh => $bosh));
		my ($out, $err);
		($out, $err) = output_from {
			throws_ok { $hook->update_director_network_config }
				qr/^(?:Interrupted by user|Terminated)\b/, "$signal: the step stops with the signal";
		};
		is($takes, 1, "$signal: the lock is not taken again");
		is($uploads, 0, "$signal: nothing is built or uploaded after the signal");
		unlike(($out.$err), qr/could not be taken/, "$signal: and it is not reported as a vault error");
	}
};

subtest 'update_director_network_config - a signal that follows one the step caught still stops the step' => sub {
	plan tests => 3;
	@netcalls = ();
	my ($takes, $reached) = (0, 0);
	my $base = net_bosh();
	my $bosh = mock "Mock::PostDeploy::CaughtSignalBosh" => {
		alias                => 'lab-ocf',
		check_network_lock   => sub { $base->check_network_lock },
		# The first signal is raised inside code that catches it
		acquire_network_lock => sub {
			eval { kill INT => $$; my $x = 0; $x++ for 1 .. 10; 1 };
			$base->acquire_network_lock;
		},
		network_locked_by_me => sub { $base->network_locked_by_me },
		clear_network_lock   => sub { $base->clear_network_lock },
		network_lock_path    => sub { $base->network_lock_path },
		release_network_lock => sub { Service::BOSH::Director::release_network_lock($_[0]) },
		upload_config        => sub { kill TERM => $$; my $x = 0; $x++ for 1 .. 10; $reached = 1; 1 },
		%REAL_LOCK_CHECK,
	};
	my $hook = make_hook(env => net_env(self_bosh => $bosh));
	throws_ok { output_from { $hook->update_director_network_config } } qr/^Terminated\b/, 'the second signal is raised';
	ok(!$reached, 'and it stopped the step where it landed, instead of being held until the step ended');
	ok(!$base->network_locked_by_me, 'and the lock is released');
};

subtest 'update_director_network_config - a create-env director locks itself' => sub {
	plan tests => 3;
	@netcalls = ();
	my $bosh = net_bosh();
	my $hook = make_hook(env => net_env(self_bosh => $bosh, create_env => 1));
	output_from { $hook->update_director_network_config };
	ok(defined(netcall('get_target_bosh', 'default')), 'the director is resolved without --self, as create-env requires');
	ok(defined(netcall('acquire_network_lock', 'lab-ocf')), 'the lock is taken on the director itself');
	ok(defined(netcall('clear_network_lock', 'lab-ocf')), 'and released there');
};

done_testing;
