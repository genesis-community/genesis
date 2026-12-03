#!/usr/bin/env perl
# A Bash hook runs with the environment Genesis gives it, credentials
# included, and with the values it reads from vault.  Tracing a command
# at TRACE level must not write any of those into the hook's stderr or a
# log file: the helper names the variables without their values, the
# hook is not run under `set -x`, and the bosh helper echoes its
# arguments only where GENESIS_SHOW_BOSH_CMD asks for that.  GENESIS_TRACE
# does not trace a hook.  An operator who wants a hook's xtrace sets
# GENESIS_HOOK_XTRACE to where it is to go: the terminal (a bare true value
# means that), the log, or the hook's stderr; dev mode implies the log,
# quietly.  It warns each time, and a trace that cannot go where it was
# asked is not made.  The hook's stdout still reaches the caller, and the
# commands it runs still get their exact arguments.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Log;
use Genesis::Helpers;
use Genesis::Kit;

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/bin";
mkdir "$dir/kit";
mkdir "$dir/kit/hooks";
put_file("$dir/bin/bosh", 0755, join("\n",
	'#!/bin/bash',
	qq(for a in "\$@"; do printf '%s\\n' "\$a"; done >> "$dir/argv-bosh"),
	'exit 0', ''));
# The fake CredHub says the name does not exist until it has been written,
# and then answers the read-back the move makes before it deletes
# anything, with its one version when asked for versions.  It records
# only the arguments of the write.
put_file("$dir/bin/credhub", 0755, join("\n",
	'#!/bin/bash',
	qq([[ \$1 == get && ! -f "$dir/argv-credhub" ]] && { echo >&2 'The request could not be completed because the credential does not exist or you do not have sufficient authorization.'; exit 1; }),
	q([[ $1 == get ]] && exec perl -MJSON::PP -e 'my $v = {type => "value", value => $ENV{FAKE_VAULT_VALUE}}; print encode_json((grep {/^--versions=/} @ARGV) ? {versions => [$v]} : $v)' -- "$@"),
	qq(for a in "\$@"; do printf '%s\\n' "\$a"; done >> "$dir/argv-credhub"),
	'exit 0', ''));
put_file("$dir/bin/safe", 0755, join("\n",
	'#!/bin/bash',
	qq(for a in "\$@"; do printf '%s\\n' "\$a"; done >> "$dir/argv-safe"),
	'[[ $1 == get && -n "${FAKE_SAFE_GET_FAILS:-}" ]] && exit 1',
	'[[ $1 == get ]] && printf "%s\n" "$FAKE_VAULT_VALUE"',
	'exit 0', ''));
put_file("$dir/kit/hooks/info", 0755, <<'EOF_HOOK');
#!/bin/bash
set -eu
[[ -n "${FAKE_NO_ERREXIT:-}" ]] && set +e
echo "hook-stdout-marker"
move_secrets_to_credhub "fake/path:password" "fake/password"
bosh -d fake update-config --var "password=$FAKE_HOOK_TOKEN"
echo "hook-finished-marker"
EOF_HOOK
Genesis::Helpers->write("$dir/kit/.helper");

sub received {
	my ($name) = @_;
	my $file = "$dir/argv-$name";
	return '' unless -f $file;
	my $got = slurp($file);
	unlink $file;
	return $got;
}

# A bash that can send its xtrace to a descriptor of its own, which takes
# 4.1.  The hook names /bin/bash, 3.2 on macOS, where Genesis looks in the
# PATH for a newer one; rows that need one are skipped where none is found.
my ($modern_bash) = grep {
	-x $_ && (`'$_' -c 'echo \${BASH_VERSINFO[0]}\${BASH_VERSINFO[1]}' 2>/dev/null` || 0) >= 41
} ('/bin/bash', map {"$_/bash"} grep {length} split /:/, $ENV{PATH});

# What a row can take away: the file log, and the terminal's trace level.
our ($FILE_LOG, $TERMINAL_LEVEL) = (1, 'TRACE');

# Runs the hook with fd 1 and 2 sent to files, so the hook's own streams
# are what the test reads, and with a TRACE file log.
sub run_info_hook {
	my (%env) = @_;
	my ($vault_value, $token) = (fake_secret('hook-vault-value'), fake_secret('hook-env-token'));
	my ($out_file, $err_file, $log_file) = map {"$dir/$_"} qw/stdout stderr trace.log/;
	unlink $_ for ($out_file, $err_file, $log_file, "$dir/kit/hooks/info-trace");
	no warnings qw/redefine once/;
	local *Genesis::Kit::has_hook = sub { 1 };
	local *Genesis::Kit::id = sub { "fake/1.0.0" };
	local *Genesis::Kit::name = sub { "fake" };
	local *Genesis::Kit::version = sub { "1.0.0" };
	local *Genesis::Kit::path = sub { my $p = $_[1]; $p ? "$dir/kit/$p" : "$dir/kit" };
	local *FakeEnv::get_environment_variables = sub { (FAKE_HOOK_TOKEN => $token) };
	local %ENV = (%ENV,
		PATH => "$dir/bin:$ENV{PATH}",
		GENESIS_LIB => "$ENV{GENESIS_TOPDIR}/lib",
		GENESIS_SECRETS_BASE => '/secret/fake/',
		GENESIS_CREDHUB_ROOT => 'fake-bosh/fake',
		BOSH_ENVIRONMENT => 'https://10.0.0.4:25555',
		BOSH_CA_CERT => 'fake-ca',
		BOSH_ALIAS => 'fake-bosh',
		GENESIS_BOSH_VERIFIED => 'fake-bosh',
		GENESIS_BOSH_COMMAND => "$dir/bin/bosh",
		GENESIS_ROOT => "$dir/root",
		GENESIS_ENVIRONMENT => 'fake-env',
		SAFE_TARGET => 'fake-vault',
		GENESIS_TARGET_VAULT => 'fake-vault',
		FAKE_VAULT_VALUE => $vault_value,
		GENESIS_TRACE => 'y',
		HOME => $dir,
		%env,
	);
	delete $ENV{$_} for grep {!defined $ENV{$_}} keys %ENV;
	local $Genesis::Log::Logger = undef;
	local %Genesis::Log::SECRETS = ();
	local $Genesis::Log::SECRET_PATTERN = undef;
	my $logger = Genesis::Log->new;
	$logger->configure_log(level => $TERMINAL_LEVEL);
	$logger->configure_log($log_file, level => 'TRACE') if $FILE_LOG;

	open my $saved_out, '>&', \*STDOUT or die "cannot save stdout: $!";
	open my $saved_err, '>&', \*STDERR or die "cannot save stderr: $!";
	open STDOUT, '>', $out_file or die "cannot redirect stdout: $!";
	open STDERR, '>', $err_file or die "cannot redirect stderr: $!";
	my $ok = eval { bless({}, 'Genesis::Kit')->run_hook('info', env => bless({}, 'FakeEnv')); 1 };
	my $error = $@;
	open STDOUT, '>&', $saved_out or die "cannot restore stdout: $!";
	open STDERR, '>&', $saved_err or die "cannot restore stderr: $!";
	$logger->_flush_buffer if $logger->can('_flush_buffer');
	undef $logger;
	return {
		ok => $ok, error => $error, vault_value => $vault_value, token => $token,
		stdout => slurp($out_file), stderr => slurp($err_file),
		log => (-f $log_file ? slurp($log_file) : ''),
		traced_hook => (-f "$dir/kit/hooks/info-trace" ? slurp("$dir/kit/hooks/info-trace") : undef),
		credhub => received('credhub'), bosh => received('bosh'), safe => received('safe'),
	};
}

sub no_values_anywhere {
	my ($r) = @_;
	for my $value (@{$r}{qw/vault_value token/}) {
		unlike($r->{stderr}, qr/\Q$value\E/, 'the hook\'s stderr holds no credential value');
		unlike($r->{log}, qr/\Q$value\E/, 'the log file holds no credential value');
		unlike($r->{stdout}, qr/\Q$value\E/, 'the hook\'s stdout holds no credential value');
	}
}

subtest 'a hook traced at TRACE level keeps its values to itself' => sub {
	my $r = run_info_hook();
	ok($r->{ok}, 'the hook succeeds') or diag $r->{error};
	no_values_anywhere($r);
	like($r->{stderr}, qr/^\s*FAKE_HOOK_TOKEN$/m, 'the helper still names the variables it was given');
	unlike($r->{stderr}, qr/^\+ /m, 'the hook does not run under set -x');
	like($r->{stdout}, qr/hook-stdout-marker.*hook-finished-marker/s, 'the hook\'s stdout still reaches the caller');
	is($r->{credhub}, "set\n--name=/fake-bosh/fake/fake/password\n--type=value\n--value=$r->{vault_value}\n",
		'credhub gets the exact arguments');
	is($r->{bosh}, "-d\nfake\nupdate-config\n--var\npassword=$r->{token}\n", 'bosh gets the exact arguments');
	ok(!defined($r->{traced_hook}), 'no xtrace copy of the hook is written');
};

# An operator sets GENESIS_SHOW_BOSH_CMD to see the bosh commands a hook
# runs, arguments and all, so the echo is the one thing here that puts a
# value a hook handled on its stderr, and only there.
subtest 'GENESIS_SHOW_BOSH_CMD echoes the bosh command to stderr' => sub {
	my $r = run_info_hook(GENESIS_SHOW_BOSH_CMD => 'true');
	ok($r->{ok}, 'the hook succeeds') or diag $r->{error};
	like($r->{stderr}, qr/BOSH>.* \Q$dir\E\/bin\/bosh -d fake update-config --var password=\Q$r->{token}\E/,
		'the command bosh is run with is on the hook\'s stderr');
	unlike($r->{stderr}, qr/\Q$r->{vault_value}\E/, 'nothing else the hook handled is');
	for my $value (@{$r}{qw/vault_value token/}) {
		unlike($r->{log}, qr/\Q$value\E/, 'the log file holds no credential value');
		unlike($r->{stdout}, qr/\Q$value\E/, 'the hook\'s stdout holds no credential value');
	}
	is($r->{bosh}, "-d\nfake\nupdate-config\n--var\npassword=$r->{token}\n", 'bosh gets the exact arguments');
};

# A bare true value means the terminal, as does the word.  The test has no
# terminal, so one is stood in for; the copy then finds none when it runs,
# says so, and the hook goes on untraced.
subtest 'GENESIS_HOOK_XTRACE warns and traces only to the terminal' => sub {
	plan skip_all => 'no bash of 4.1 or later is here to keep a trace off stderr' unless $modern_bash;
	no warnings qw/redefine once/;
	local *Genesis::Kit::_has_terminal = sub { 1 };
	for my $value (qw/true 1 terminal/) {
		my $r = run_info_hook(GENESIS_HOOK_XTRACE => $value);
		ok($r->{ok}, "$value: the hook succeeds") or diag $r->{error};
		no_values_anywhere($r);
		like($r->{stderr}, qr/GENESIS_HOOK_XTRACE is set/, "$value: the operator is warned on the terminal");
		like($r->{stdout}, qr/hook-stdout-marker.*hook-finished-marker/s, "$value: the hook's stdout still reaches the caller");
		ok(defined($r->{traced_hook}), "$value: an xtrace copy of the hook is written");
		like($r->{traced_hook} // '', qr{BASH_XTRACEFD=.*/dev/tty|/dev/tty.*BASH_XTRACEFD}s,
			"$value: its trace goes to the controlling terminal, not to stderr");
		like($r->{traced_hook} // '', qr/\A#!\S*\/bash\n/, "$value: and the copy keeps an interpreter line");
	}
};

subtest 'GENESIS_HOOK_XTRACE=stderr traces on the hook\'s stderr, under its own bash' => sub {
	my $r = run_info_hook(GENESIS_HOOK_XTRACE => 'stderr');
	ok($r->{ok}, 'the hook succeeds') or diag $r->{error};
	like($r->{stderr}, qr/GENESIS_HOOK_XTRACE is set/, 'the operator is warned');
	like($r->{stderr}, qr/^\++ echo hook-stdout-marker$/m, 'each command the hook runs is on its stderr');
	like($r->{traced_hook} // '', qr/\A#!\/bin\/bash\nset -x\n/, 'the copy runs under the hook\'s own bash, whatever its version');
	unlike($r->{log}, qr/^\s*\++ echo hook-stdout-marker$/m, 'and the trace is not put in the log');
	like($r->{stdout}, qr/hook-stdout-marker.*hook-finished-marker/s, 'the hook\'s stdout still reaches the caller');
	is($r->{bosh}, "-d\nfake\nupdate-config\n--var\npassword=$r->{token}\n", 'bosh gets the exact arguments');
};

# The log is asked for by name, so the values a hook handled are in it;
# the terminal gets the trace only where it is at trace level itself.
subtest 'GENESIS_HOOK_XTRACE=log puts the trace in the log and nowhere else' => sub {
	plan skip_all => 'no bash of 4.1 or later is here to keep a trace off stderr' unless $modern_bash;
	local $TERMINAL_LEVEL = 'INFO';
	my $r = run_info_hook(GENESIS_HOOK_XTRACE => 'log', GENESIS_TRACE => undef);
	ok($r->{ok}, 'the hook succeeds') or diag $r->{error};
	like($r->{stderr}, qr/GENESIS_HOOK_XTRACE is set/, 'the operator is warned');
	unlike($r->{stderr}, qr/^\++ /m, 'nothing is traced on the hook\'s stderr');
	unlike($r->{stdout}, qr/^\++ /m, 'nor on its stdout');
	like($r->{log}, qr/^\s*\++ echo hook-stdout-marker$/m, 'each command the hook runs is in the log');
	like($r->{log}, qr/password=\Q$r->{token}\E/, 'with the values it handled, which is what was asked for');
	like($r->{stdout}, qr/hook-stdout-marker.*hook-finished-marker/s, 'the hook\'s stdout still reaches the caller');
	is($r->{bosh}, "-d\nfake\nupdate-config\n--var\npassword=$r->{token}\n", 'bosh gets the exact arguments');
	is_deeply([glob("$dir/kit/hooks/*xtrace*")], [], 'and nothing the trace was collected in is left behind');
};

# Dev mode turns everything on, hook tracing to the log included, without
# a word for each hook; a value given still wins, off among them.
subtest 'GENESIS_DEV_MODE traces hooks to the log, quietly' => sub {
	plan skip_all => 'no bash of 4.1 or later is here to keep a trace off stderr' unless $modern_bash;
	local $TERMINAL_LEVEL = 'INFO';
	my $r = run_info_hook(GENESIS_DEV_MODE => 1, GENESIS_TRACE => undef);
	ok($r->{ok}, 'the hook succeeds') or diag $r->{error};
	unlike($r->{stderr}, qr/GENESIS_HOOK_XTRACE is/, 'no hook is warned about');
	unlike($r->{stderr}, qr/^\++ /m, 'nothing is traced on the hook\'s stderr');
	like($r->{log}, qr/^\s*\++ echo hook-stdout-marker$/m, 'each command the hook runs is in the log');

	$r = run_info_hook(GENESIS_DEV_MODE => 1, GENESIS_HOOK_XTRACE => 'off', GENESIS_TRACE => undef);
	ok($r->{ok}, 'with off, the hook succeeds') or diag $r->{error};
	ok(!defined($r->{traced_hook}), 'and no traced copy is written');
	unlike($r->{log}, qr/^\s*\++ echo hook-stdout-marker$/m, 'nor any trace logged');

	$r = run_info_hook(GENESIS_DEV_MODE => 1, GENESIS_HOOK_XTRACE => 'stderr', GENESIS_TRACE => undef);
	like($r->{stderr}, qr/^\++ echo hook-stdout-marker$/m, 'a destination given wins over the implied log');
	unlike($r->{log}, qr/^\s*\++ echo hook-stdout-marker$/m, 'and the log is not given the trace as well');
};

# Dev mode says once, with its warning about secrets, that hooks are traced
# to the log and how to stop it.  The warning is given once a process, so
# each case asks a process of its own.
subtest 'dev mode\'s one warning says hooks are traced to the log' => sub {
	my $warned = sub {
		my (%env) = @_;
		local %ENV = (%ENV, GENESIS_DEV_MODE => undef, GENESIS_TRACE_SECRETS => undef, GENESIS_HOOK_XTRACE => undef, %env);
		delete $ENV{$_} for grep {!defined $ENV{$_}} keys %ENV;
		return scalar `$^X -Ilib -MGenesis -e 'Genesis::secrets_traced()' 2>&1 </dev/null`;
	};
	my $said = $warned->(GENESIS_DEV_MODE => 1);
	like($said, qr/GENESIS_DEV_MODE is set: secrets are being written/, 'dev mode warns about secrets');
	like($said, qr/Bash hook.*traced.*GENESIS_HOOK_XTRACE=off/s, 'and says hooks are traced, and what stops it');
	# The notice is looked for by its own words.  Dev mode also prints where
	# its library is, and a checkout in a directory with "hook" in its name
	# would answer a bare /hook/ by itself.
	my $notice = qr/Bash hook|GENESIS_HOOK_XTRACE/;
	unlike($warned->(GENESIS_TRACE_SECRETS => 1), $notice, 'GENESIS_TRACE_SECRETS says nothing of hooks, tracing none');
	unlike($warned->(GENESIS_DEV_MODE => 1, GENESIS_HOOK_XTRACE => 'off'), $notice, 'nor does dev mode with hook tracing off');
};

# A hook names /bin/bash, which may be too old to keep a trace off stderr.
subtest 'a newer bash in the PATH runs the traced copy where the hook\'s own is too old' => sub {
	plan skip_all => 'no bash of 4.1 or later is here to stand in for one in the PATH' unless $modern_bash;
	mkdir "$dir/newer";
	symlink $modern_bash, "$dir/newer/bash" unless -e "$dir/newer/bash";
	no warnings qw/redefine once/;
	local *Genesis::Kit::_bash_version = sub { $_[0] eq "$dir/newer/bash" ? (5, 1) : (3, 2) };
	local $TERMINAL_LEVEL = 'INFO';
	my $r = run_info_hook(GENESIS_HOOK_XTRACE => 'log', GENESIS_TRACE => undef, PATH => "$dir/bin:$dir/newer:$ENV{PATH}");
	ok($r->{ok}, 'the hook succeeds') or diag $r->{error};
	like($r->{traced_hook} // '', qr/\A#!\Q$dir\E\/newer\/bash\n/, 'the copy names the bash found in the PATH');
	like($r->{log}, qr/^\s*\++ echo hook-stdout-marker$/m, 'and the trace is in the log');
	like($r->{log}, qr/\Q$dir\E\/newer\/bash/, 'which says the bash the hook was run under');
};

subtest 'a trace that cannot go where it was asked is ignored with a warning' => sub {
	no warnings qw/redefine once/;
	local $TERMINAL_LEVEL = 'INFO';
	my %quiet = (GENESIS_TRACE => undef);
	{
		local *Genesis::Kit::_bash_version = sub { (3, 2) };
		# The test has no terminal, and that is not what this row is about.
		local *Genesis::Kit::_has_terminal = sub { 1 };
		for my $to (qw/log terminal/) {
			my $r = run_info_hook(GENESIS_HOOK_XTRACE => $to, %quiet);
			ok($r->{ok}, "$to, no bash of 4.1 anywhere: the hook succeeds") or diag $r->{error};
			ok(!defined($r->{traced_hook}), "$to: no traced copy is written");
			like($r->{stderr}, qr/GENESIS_HOOK_XTRACE is ignored.*older than 4\.1.*GENESIS_HOOK_XTRACE=stderr/s,
				"$to: the warning says why and what would work");
		}
		my $r = run_info_hook(GENESIS_HOOK_XTRACE => 'stderr', %quiet);
		like($r->{stderr}, qr/^\++ echo hook-stdout-marker$/m, 'stderr needs no newer bash');

		$r = run_info_hook(GENESIS_DEV_MODE => 1, %quiet);
		ok($r->{ok}, 'under dev mode, the hook succeeds') or diag $r->{error};
		ok(!defined($r->{traced_hook}), 'no traced copy is written');
		unlike($r->{stderr}, qr/GENESIS_HOOK_XTRACE/, 'and nothing is said on the terminal');
		like($r->{log}, qr/older than 4\.1/, 'only in the trace');
	}
	SKIP: {
		skip 'no bash of 4.1 or later is here', 6 unless $modern_bash;
		{
			local $FILE_LOG = 0;
			my $r = run_info_hook(GENESIS_HOOK_XTRACE => 'log', %quiet);
			ok($r->{ok}, 'log, no log file configured: the hook succeeds') or diag $r->{error};
			ok(!defined($r->{traced_hook}), 'no traced copy is written');
			like($r->{stderr}, qr/GENESIS_HOOK_XTRACE is ignored.*no log file/s, 'the warning says why');
		}
		{
			local *Genesis::Kit::_has_terminal = sub { 0 };
			my $r = run_info_hook(GENESIS_HOOK_XTRACE => 'terminal', %quiet);
			ok($r->{ok}, 'terminal, no terminal: the hook succeeds') or diag $r->{error};
			ok(!defined($r->{traced_hook}), 'no traced copy is written');
			like($r->{stderr}, qr/GENESIS_HOOK_XTRACE is ignored.*no controlling terminal.*GENESIS_HOOK_XTRACE=stderr/s,
				'the warning says why and what would work');
		}
	}
	my $r = run_info_hook(GENESIS_HOOK_XTRACE => 'banana', %quiet);
	ok($r->{ok}, 'a value that is no destination: the hook succeeds') or diag $r->{error};
	ok(!defined($r->{traced_hook}), 'no traced copy is written');
	like($r->{stderr}, qr/GENESIS_HOOK_XTRACE is ignored.*banana.*terminal, log, stderr/s, 'the warning names the value and the ones it takes');
};

subtest 'a failed vault read moves nothing and deletes nothing' => sub {
	my $r = run_info_hook(FAKE_NO_ERREXIT => 1, FAKE_SAFE_GET_FAILS => 1);
	ok(!$r->{ok}, 'the hook fails');
	is($r->{credhub}, '', 'credhub is not given an empty value');
	unlike($r->{safe}, qr/^rm$/m, 'the vault secret is not removed');
	like($r->{stderr}, qr/Failed to read secret.*fake\/path:password/s, 'the failed read is reported');
};

subtest 'a failed credhub set does not echo what credhub printed' => sub {
	my $marker = fake_secret('credhub-output');
	put_file("$dir/bin/credhub", 0755, "#!/bin/bash\n"
		. "[[ \$1 == get ]] && { echo >&2 'The request could not be completed because the credential does not exist or you do not have sufficient authorization.'; exit 1; }\n"
		. "echo 'stdout $marker'; echo >&2 'stderr $marker'; exit 3\n");
	my $r = run_info_hook();
	ok(!$r->{ok}, 'the hook fails');
	no_values_anywhere($r);
	unlike($r->{stderr}.$r->{log}, qr/\Q$marker\E/, 'credhub\'s output is kept out of the message and the log');
	like($r->{stderr}, qr/credhub exited 3/, 'the exit status is reported');
};

done_testing;
