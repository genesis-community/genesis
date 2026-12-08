package helper;

BEGIN {
	my $carp_always_loaded = eval {
		require Carp::Always;
		Carp::Always->import();
		1;
	};

	# Print the load notice ONCE per prove run, not once per test
	# file.  Every test under one `prove` invocation shares the
	# same parent PID, so a sentinel keyed on getppid() lets the
	# first test print and the rest skip.  Stale sentinels (older
	# than 60s) are ignored so a recycled prove PID from a prior
	# run can't silently suppress the notice.
	my $sentinel = "/tmp/.genesis-helper-carp-status-".getppid();
	unlink $sentinel if -e $sentinel && -M _ > 60/86400;
	unless (-e $sentinel) {
		open my $fh, '>', $sentinel and close $fh;
		print STDERR $carp_always_loaded
			? "Carp::Always loaded successfully.\n"
			: "Carp::Always not available - falling back to standard die() and warn() behavior.\n";
	}
}

# Must come BEFORE `use Test::More`: Test2's TAP formatter clones
# STDOUT/STDERR at load time and inherits whatever IO layers are
# active then.  Without this, non-ASCII in subtest names trips
# "Wide character in print".
use open ':std', ':encoding(UTF-8)';

use lib 't';
use Harness::GitEnv;
use Mock;
use MockWrapper;
use Test::More;
use Test::Exception;
use Test::Differences;
use Test::TCP;
use IO::Socket::IP ();
use Cwd ();
use Config;
use Encode;
use File::Temp qw/tempdir/;
use File::Basename qw/dirname/;
use File::Find ();
use IO::Handle;
use JSON::PP;
use Time::HiRes ();
unified_diff;

$ENV{GENESIS_TESTING} = "yes";

# Tests should generally run without ANSI colours: assertions that
# inspect captured output (Test::Output's stderr_from/stdout_from)
# would otherwise have to either strip the escape codes or build
# colour-aware regexes.  Individual tests that *exercise* colour
# output can still `local`-set NOCOLOR=0 within a subtest.
$ENV{NOCOLOR} //= 1;

# Deterministic wrap width so bail/error messages don't get
# environment-dependent newlines.  Wrap-behaviour tests override
# locally via `local $ENV{GENESIS_OUTPUT_COLUMNS} = ...`.
$ENV{GENESIS_OUTPUT_COLUMNS} //= 200;

our $TOPDIR;

# The work area - t/tmp/<pid>, this process's own {{{
#
# A test file used to clear the whole of t/tmp and stop every suite vault as
# helper loaded, so two files at once destroyed each other's HOME and vault.
# Now each process has t/tmp/<pid>, holding its HOME and a record of the
# vaults it started.  Starting up sweeps only the areas whose process is gone,
# stopping the vaults they recorded, and ending removes this process's own.
our $TMP;
our $TMP_OWNER = 0;

sub _open_work_area {
	my $root = "$TOPDIR/t/tmp";
	mkdir($root) unless -d $root;
	_sweep_work_areas($root);

	$TMP       = "$root/$$";
	$TMP_OWNER = $$;
	`rm -rf "$TMP"`;
	`mkdir -p "$TMP/home" "$TMP/vaults"`;
	$? eq "0" or die "Failed to create the test work area $TMP\n";
	$ENV{GENESIS_TEST_TMP} = $TMP;
}

# _sweep_work_areas - remove the areas of processes that have gone {{{
#
# A process that died without its END leaves its area and its vaults behind.
# Its vaults are named in its vaults/ directory, so they are stopped by pid
# rather than found by matching command lines, which once killed an
# operator's own vault.
sub _sweep_work_areas {
	my ($root) = @_;

	# A process that keeps its own area sweeps no one else's, so a whole run
	# under the setting leaves every area to inspect.  A process started
	# without it sweeps kept areas like any other.
	return if $ENV{GENESIS_TEST_KEEP_TMP};
	opendir(my $dh, $root) or return;
	for my $pid (grep {/^\d+$/} readdir($dh)) {
		next if $pid == $$ || kill(0, $pid) || $!{EPERM};
		for my $file (glob "$root/$pid/vaults/*.pid") {
			open(my $fh, '<', $file) or next;
			chomp(my $vault = <$fh> // '');
			kill('TERM', $vault) if $vault =~ /^\d+$/;
		}
		`rm -rf "$root/$pid"`;
	}
	closedir($dh);
}
# }}}

END {
	# $? is the test's exit status by now, and the backticks below set it, so
	# a cleanup that fails would otherwise fail a test that passed.
	local $?;
	if ($TMP_OWNER && $TMP_OWNER == $$) {
		teardown_vault();
		`rm -rf "$TMP"` unless $ENV{GENESIS_TEST_KEEP_TMP};
	}
}
# }}}

sub import {
	my ($class, @args) = @_;
	$TOPDIR = Cwd::getcwd();
	$TOPDIR =~ s|/[^/]*$|| until (-f "${TOPDIR}/bin/genesis" && -d "${TOPDIR}/t/")  || $TOPDIR eq "";
	unless (-f "${TOPDIR}/bin/genesis" && -d "${TOPDIR}/t/") {
		print "Could not find bin/genesis under the current directory. Cannot continue\n";
		exit 2
	}

	# Each test process works in t/tmp/<pid>, so files can run side by side.
	# It is set up once per process, though import runs on every `use helper`.
	_open_work_area() unless defined $TMP && $TMP_OWNER == $$;

	$ENV{HOME} = "$TMP/home";
	$ENV{GENESIS_TOPDIR} = $TOPDIR;
	$ENV{PATH} = "${TOPDIR}/bin:$ENV{PATH}";

	# Nothing the operator exported gets to say which repository a fixture
	# runs against, or which configuration file git reads on the way in.  It
	# is cleared again at each fixture entry point, because a file may arm
	# one of these itself after helper has loaded.
	scrub_git_env();

	# helper resets $ENV{HOME} to a fresh test home, so any global
	# git identity from the host or CI image is no longer visible.
	# Write a deterministic identity directly into the test HOME's
	# .gitconfig.  We do NOT shell out to `git config --global` because
	# git aborts before reading any config when it stumbles on the
	# worktree's stale .git pointer (the worktree's .git file has a
	# host-side absolute path that doesn't exist inside CI containers).
	if (open my $fh, '>', "$ENV{HOME}/.gitconfig") {
		print $fh "[user]\n\tname = Genesis Test Runner\n\temail = test\@genesis.example.com\n";
		close $fh;
	}
	$ENV{OFFLINE} = 'y';
	$ENV{GENESIS_LIB} = "$ENV{GENESIS_TOPDIR}/lib";

	# Seed $Genesis::VERSION; override via $ENV{GENESIS_TEST_VERSION}
	# for tests whose fixtures pin a specific min_version.
	{
		no warnings 'once';
		$Genesis::VERSION //= $ENV{GENESIS_TEST_VERSION} // '999.999.999';
	}

	# Ensure absolute lib paths in @INC so runtime require() works after chdir
	for my $dir ("$TOPDIR/lib", "$TOPDIR/t") {
		unshift @INC, $dir unless grep { $_ eq $dir } @INC;
	}

	# Ignore SIGURG from TCP out-of-band data (vault/Test::TCP sockets)
	$SIG{URG} = 'IGNORE';

	my $caller = caller;
	for my $glob (sort keys %helper::) {
		next if not defined *{$helper::{$glob}}{CODE}
		         or $glob eq 'import';
		*{$caller . "::$glob"} = \&{"helper::$glob"};
	}
	for my $var (qw(TOPDIR VAULT_URL)) {
		*{$caller . "::$var"} = \${"helper::$var"};
	}
	for my $var (qw(VAULT_URL)) {
		*{$caller . "::$var"} = \%{"helper::$var"};
	}
	#runs_ok("genesis ping") or die "`genesis ping` failed...\n";
}

sub reset_kit {
	my $kit = shift;
	$kit->{root} = undef;
	$kit->{__hook_check} = undef;
	$kit->{extract};
}

# provide_rc - seed $Genesis::RC for tests that need a Config object
#
# 38 test files contain a single write-only line like:
#   $Genesis::RC = Genesis::Config->new("$ENV{HOME}/.genesis/config");
# which trips the file-local "Name $Genesis::RC used only once"
# warning.  Centralising the assignment here means the only
# fully-qualified reference lives inside helper.pm, where we silence
# the warning once.  Tests call:
#   provide_rc();                 # uses $ENV{HOME}/.genesis/config
#   provide_rc($path);            # overrides the config path
#   provide_rc($path,$auto,$ct);  # full Genesis::Config->new signature
#
# Genesis::Config is loaded lazily so that helper.pm itself does not
# pull Genesis into compile-time scope -- Test::Exit's CORE::GLOBAL::exit
# override is sensitive to load ordering when used together with eval-
# based subtests (see genesis-core.t).
sub provide_rc {
	my @args = @_;
	@args = ("$ENV{HOME}/.genesis/config") unless @args;
	require Genesis::Config;
	no warnings 'once';
	$Genesis::RC = Genesis::Config->new(@args);
}

# running_under_qemu_user_mode - detect cross-arch user-mode emulation.
#
# When a Linux container runs under `docker run --platform linux/amd64`
# on an Apple Silicon (arm64) host, Docker Desktop registers
# qemu-user-static as the binfmt_misc handler for x86_64 binaries.
# Every x86_64 process in the container -- including PID 1 -- is then
# actually `qemu-x86_64` interpreting the requested binary, and
# /proc/1/exe resolves to that interpreter rather than the entrypoint.
#
# Go binaries (spruce, vault, safe, bosh-cli) misbehave catastrophically
# under that interpretation -- Go's runtime + qemu translation produce
# memory corruption that manifests as random "runtime: pointer ... to
# unallocated span" panics during spruce merges.  Tests that exercise
# those binaries hang or crash, even though the Genesis code under
# test is correct.
#
# Returns 1 when running under qemu user-mode, 0 otherwise.  Set
# GENESIS_FORCE_QEMU_DETECTED=1 to force-on for testing the skip path
# on a non-emulated host.
sub running_under_qemu_user_mode {
	return 1 if $ENV{GENESIS_FORCE_QEMU_DETECTED};
	return 0 unless -r '/proc/1/exe';
	my $exe = readlink '/proc/1/exe';
	return defined($exe) && $exe =~ m{^/usr/(?:local/)?bin/qemu-} ? 1 : 0;
}

our $WORKDIR = undef;
sub workdir {
	$WORKDIR ||= tempdir(CLEANUP => 1);
	return $WORKDIR unless @_;
	my $path = join '/', $WORKDIR, @_;
	qx(mkdir -p $path);
	return $path;
}

# fixture_repo - this process's own copy of a repository under t/repos {{{
#
# e2e files chdir into a fixture repository and write there, so each takes a
# copy in its work area rather than sharing the checkout's, which is what
# lets them run side by side.  The copy is made once per process, because a
# file's later subtests read what its earlier ones wrote.
my %FIXTURE_REPO;
sub fixture_repo {
	my ($name) = @_;
	return $FIXTURE_REPO{$name} if $FIXTURE_REPO{$name};

	my $from = "$TOPDIR/t/repos/$name";
	die "There is no fixture repository $name under t/repos\n" unless -d $from;
	my $copy = "$TMP/repos/$name";
	`mkdir -p "$TMP/repos" && cp -a "$from" "$copy"`;
	$? eq "0" or die "Failed to copy the fixture repository $name to $copy\n";
	return $FIXTURE_REPO{$name} = $copy;
}
# }}}

my ($stdin_r, $stdin_w, $stdin_orig);
sub set_stdin {
	my $input = shift;
	pipe($stdin_r, $stdin_w) or die "can't create pipe: $!";
	open $stdin_orig, '<&', \*STDIN or die "can't dup STDIN: $!";
	open STDIN, '<&', $stdin_r or die "can't dup pipe to STDIN: $!";
	print $stdin_w $input;
	close $stdin_w;
	return;
}

sub reset_stdin {
	open STDIN, '<&', $stdin_orig or die "can't restore STDIN: $!";
	close $stdin_orig;
	close $stdin_r;
	return;
}

# with_silent_stdin - run code with standard input nobody ever answers
#
# set_stdin closes its writer, so a read meets the end of the input at once.
# This keeps the writer open and writes nothing, so a read waits as it would
# at a terminal nobody is at, which is what a prompt's timeout is about.  A
# guard alarm stops a read that never gives up, so a missing timeout fails the
# row rather than hanging the run.
sub with_silent_stdin {
	my ($code, $guard) = @_;
	pipe(my $r, my $w) or die "can't create pipe: $!";
	open my $orig, '<&', \*STDIN or die "can't dup STDIN: $!";
	open STDIN, '<&', $r or die "can't dup pipe to STDIN: $!";
	my @out = eval {
		local $SIG{ALRM} = sub {die "the read never gave up\n"};
		alarm($guard // 10);
		my @got = $code->();
		alarm(0);
		@got;
	};
	my $died = $@;
	alarm(0);
	open STDIN, '<&', $orig or die "can't restore STDIN: $!";
	close $w;
	close $r;
	die $died if $died;
	return wantarray ? @out : $out[0];
}
sub mkdir_or_fail {
	my ($dir) = @_;
	unless (-d $dir) {;
		`mkdir -p "$dir"`;
		$? eq "0" or die "Failed to create directory $dir";
	}
	return $dir;
}

sub put_file {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($file, $mode, $contents) = @_;
	if (! defined($contents)) {
		$contents = $mode;
		$mode = undef;
	}
	system("mkdir -p ".dirname($file));
	open my $fh, ">", $file
		or fail "failed to open '$file' for writing: $!";

	# A write that did not land is said here, naming the file, and not left
	# for whatever reads the file next to trip over.
	print $fh $contents or die "failed to write '$file': $!\n";
	close $fh           or die "failed to write '$file': $!\n";

	# This file's handles encode as UTF-8, and that layer hands a failed
	# write back to neither print nor close, so the file is measured against
	# what was sent to it.
	my $sent = length(Encode::encode('UTF-8', $contents // ''));
	my $held = (stat $file)[7] // 0;
	die "failed to write '$file': it holds $held bytes of the $sent written\n"
		unless $held == $sent;
	chmod $mode, $file if defined($mode);
}

sub get_file($) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($file) = @_;
	open my $fh, "<", $file
		or fail "failed to open '$file' for reading: $!";

	my $contents = do { local $/; <$fh> };
	close $fh;
	return $contents;
}

sub semver {
	my ($v) = @_;
	if ($v && $v =~ m/^v?(\d+)(?:\.(\d+)(?:\.(\d+)(?:[\.-]rc[\.-]?(\d+))?)?)?$/i) {
		# The offset Genesis::semver uses, so the two order alike.
		my $rc = defined $4 ? $4 - 1e15 : 0;
		return wantarray ? ($1, $2 || 0, $3 || 0, $rc)
										 : [$1, $2 || 0, $3 || 0, $rc];
	}
	return;
}

sub by_semver ($$) { # sort block -- needs prototype
	my ($a, $b) = @_;
	my @a = semver($a);
	my @b = semver($b);
	return 0 unless @a && @b;
	while (@a) {
		return 1 if $a[0] > $b[0];
		return -1 if $a[0] < $b[0];
		shift @a;
		shift @b;
	}
	return 0;
}

sub new_enough {
	my ($v, $min) = @_;
	return 0 unless semver($v) && semver($min);
	return by_semver($v, $min) >= 0;
}


our $BOSH_CMD;
sub bosh_cmd {
	unless ($BOSH_CMD) {
		my $best = "0.0.0";
		foreach my $boshcmd (qw(bosh2 boshv2 bosh)) {
			my ($version, undef) = qx/$boshcmd -v 2>&1 | grep version | head -n1/;
			if ($version =~ /version (\S+?)(-.*)?/) {
				if (new_enough($1, $best)) {
					$BOSH_CMD = $boshcmd;
					$best = $1
				}
			}
		}
	}
	return $BOSH_CMD;
}

sub fake_bosh {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($script) = @_;
  unless ($script) {
    my $contents = '{"cmd": "<<<$@>>>"}\n';
    $contents =~ s/\n/\\n/g;
    $contents =~ s/\r/\\r/g;
    $contents =~ s/'/'\\''/g;
    $contents =~ s/"/\\"/g;
    my $json=<<EOF;
{
  "Tables": [
      {
          "Content": "config",
          "Header": {
              "content": "Content",
              "created_at": "Created At",
              "id": "ID",
              "name": "Name",
              "type": "Type"
          },
          "Rows": [
              {
                  "content": "$contents",
                  "created_at": "2020-06-10 16:50:02 UTC",
                  "id": "18",
                  "name": "default",
                  "type": "cloud"
              }
          ],
          "Notes": []
      }
  ],
  "Blocks": null,
  "Lines": [
      "Succeeded"
  ]
}
EOF
    my $json_printout = join("\n", map {(my $l = $_) =~ s/'/'\\''/g; "    echo '$l'"} split("\n", $json));
    $script=<<EOF;
#!/bin/bash
real_bosh="\$(which bosh)"
args="\$(echo "bosh \$*" | sed -e 's/"/"\\""/g')"
if [[ \$args =~ ^bosh\\ interpolate(\\ |\$) ]] ; then
	exec \$real_bosh \$@
	exit \$?
fi
if [[ \$args =~ \\ --json(\\ |\$) ]] ; then
  (
$json_printout
  ) | sed -e "s/<<<\\\$@>>>/\$args/"
else
  echo "bosh"
  for x in "\$@" ; do printf "%s\\n" "\$x"; done
fi
  exit 0
EOF
  }

	# Caller-supplied scripts may omit a shebang; bosh_runs_as scripts
	# use bash-only [[ ... ]] so default-sh (dash on Linux) fails them.
	$script = "#!/bin/bash\n$script" unless $script =~ /^#!/;
	my $tmp = workdir;
	put_file("$tmp/fake-bosh", $script);
	chmod(0755, "$tmp/fake-bosh");
	$ENV{GENESIS_BOSH_COMMAND} = "$tmp/fake-bosh";
}

sub bosh_runs_as {
	my ($expect, $output,%vars) = @_;
	$output = $output ? join("\n", map {"echo '$_'"} split("\n", $output)) : "";
	my $var_checks = '';
	for $var (keys %vars) {
		my $val = $vars{$var};
		$var_checks .= (<<EOF);
if [[ "\$$var" != "$val" ]] ; then
	varfail=1
	echo >&2 "$var: want '$val, got '\$$var'"
fi
EOF
	}
	fake_bosh(<<EOF);
$output
varfail=0
$var_checks
[[ "\$@" == "$expect" && \$varfail == 0 ]] && exit 0;
if [[  "\$@" != "$expect" ]] ; then
  echo >&2 "Output:"
  echo >&2 "got  '\$@\'"
  echo >&2 "want '$expect'"
fi
exit 2
EOF
}

sub bosh_outputs_json {
	my ($cmd,$contents) = @_;
	$contents = '{"cmd": "<<<$@>>>"}\n' unless defined($contents);
	$contents =~ s/\n/\\n/g;
	$contents =~ s/\r/\\r/g;
	$contents =~ s/'/'\\''/g;
	$contents =~ s/"/\\"/g;
	$cmd =~ s/"/\\"/g;
	my $json=<<EOF;
{
    "Tables": [
        {
            "Content": "config",
            "Header": {
                "content": "Content",
                "created_at": "Created At",
                "id": "ID",
                "name": "Name",
                "type": "Type"
            },
            "Rows": [
                {
                    "content": "$contents",
                    "created_at": "2020-06-10 16:50:02 UTC",
                    "id": "18",
                    "name": "default",
                    "type": "cloud"
                }
            ],
            "Notes": []
        }
    ],
    "Blocks": null,
    "Lines": [
        "Ran as '<<<\$@>>>'",
        "Expected '$cmd'",
        "Succeeded"
    ]
}
EOF
	$output=<<EOF;
	args="\$(echo "\$*" | sed -e 's/"/"\\""/g' | set -e 's#/#\/#g')"
EOF
	$output.="(\n";
	$output.= join("\n", map {(my $l = $_) =~ s/'/'\\''/g; "echo '$l'"} split("\n", $json));
	$output.="\n) | sed -e \"s/<<<\\\$@>>>/\$args/\"";
	fake_bosh($output);
}

sub write_bosh_config {
	my $orig_home=`echo ~\$USER`;
	my $config="";
	my @args = (@_);
	for my $info (@args) {
		if (ref($info) ne "HASH") {
			$info = {
				alias => $info
			};
		}
		my $url = sprintf("%s://%s%s",
			($info->{schema} || "https"),
			($info->{host}   || "127.0.0.1"),
			(defined($info->{port}) ? ':'.$info->{port} : '')
		);
		if ($info->{config_type} eq 'file' || !defined($VAULT_URL)) {
			$config .= "- url: $url\n".
			           "  ca_cert: |-\n" .
			           "    -----BEGIN CERTIFICATE-----\n".
			           "    MIIExxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n".
			          ("    xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n" x 24).
			           "    xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx=\n".
			           "    -----END CERTIFICATE-----\n".
			           "  alias: ".$info->{alias}."\n".
			           "  username: ".($info->{username} || 'noname')."\n".
			           "  password: ".($info->{password} || 'nopassword')."\n";
		} else {
			# Store config in exodus data
			my $exodus->{"secret/exodus/$info->{alias}/bosh"} = {
				kit_name => 'bosh',
				url => $url,
				admin_username => ($info->{username} || 'noname'),
				admin_password => ($info->{password} || 'nopassword'),
				ca_cert =>
					"-----BEGIN CERTIFICATE-----\n".
					"MIIExxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n".
					("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n" x 24).
					"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx=\n".
					"-----END CERTIFICATE-----"
			};
			{
				my @cmd = ('/bin/bash', "-c", 'echo "$1" | jq -r . | safe import 2>&1', 'bash', JSON::PP::encode_json($exodus));
				open my $pipe, "-|", @cmd;
				$out = do { local $/; <$pipe> };
				$out =~ s/\s+$//;
				close $pipe;
			}
		}
	}
	if ($config) {
		if ($ENV{HOME} eq $orig_home) {
			die 'Refusing to over-write real .bosh/config!';
		}
		mkdir_or_fail("$ENV{HOME}/.bosh");
		put_file( "$ENV{HOME}/.bosh/config","environments:\n$config");
	}
}


sub fake_bosh_directors {
	# Each director takes a free port unless it names one, and the bosh config
	# is written with that port, so files starting directors side by side
	# never take one another's and every command dials its own test's
	# director.
	my @args = map {
		my $info = ref($_) eq 'HASH' ? {%$_} : {alias => $_};
		$info->{port} ||= Test::TCP::empty_port();
		$info;
	} @_;
	write_bosh_config(@args);
	my @directors = ();
	for my $info (@args) {
		push @directors, Test::TCP->new(
			listen => 0,
			auto_start => 1,
			port => $info->{port},
			code => sub {
				my $port = shift;
				my $sock =  IO::Socket::IP->new(
					LocalPort => $port,
					LocalAddr => $info->{host} || "127.0.0.1",
					Proto     => 'tcp',
					Listen    => 5,
					Type      => IO::Socket::IP::SOCK_STREAM,
					V6Only    => 1,
					(($^O eq 'MSWin32') ? () : (ReuseAddr => 1)),
				) or die "Cannot open server socket: $!";

				while (my $remote = $sock->accept) {
					while (my $line = <$remote>) {
						note "new request";
						my ($remote, $line, $sock) = @_;
						print {$remote} $line;
						exit 0 if $line eq "quit\n";
					}
				}

				undef $sock;
			}
		);
	}
	return @directors;
}
sub fake_bosh_director {
	my ($director) = fake_bosh_directors({alias => $_[0], port => $_[1]});
	return $director;
}

sub spruce_fmt($$) {
	my ($yaml, $file) = @_;
	open my $fh, "|-", "spruce merge - >$file"
		or die "Failed to reformat YAML via spruce: $!\n";
	print $fh $yaml;
	close $fh;
}

sub compiled_genesis {
	my ($version) = @_;
	my ($rc, $out);
	my $tmp = workdir();

	my $cmd = "cd $TOPDIR && GENESIS_PACK_PATH=$tmp ./pack";
	$cmd .= " $version" if $version;
	$out = qx($cmd 2>&1);
	$rc = $? >> 8;
	die "Could not compile genesis: $!" if $? >> 8;
	die "Could not compile genesis: $out" unless $out =~ qr%packaged v${\($version || "2.x.x")}%;
	(my $bin = $out) =~ s/\A.* as (.*\/genesis[^\s]*).*\z/$1/sm;
	return Cwd::abs_path($bin);
}

sub reprovision {
	my %opts = @_;
	my $err = qx(rm -rf *.yml .genesis/kits .genesis/cache dev/);
	if ($? != 0) {
		diag "failed to clean up workdir:";
		diag "-----------------------------------------------";
		diag $err ? $err : '(no output)';
		diag "-----------------------------------------------";
		diag "";
		exit 1;
	}

	if ($opts{kit}) {
		if (!-d "$TOPDIR/t/kits/$opts{kit}") {
			diag "unable to install kit $opts{kit} into workdir";
			diag "(no kit by that name was found in $TOPDIR/t/kits)";
			diag "";
			exit 1;
		}

		if (-f ".genesis/config") {
			$contents = get_file(".genesis/config");
			$contents =~ s/deployment_type: .*/deployment_type: $opts{kit}/;
			put_file(".genesis/config", $contents);
		} else {
			qx(mkdir -p .genesis && echo "version: 2\ncreator_version: (development)\ndeployment_type: $opts{kit}" > .genesis/config);
		}

		if ($opts{compiled}) {
			$opts{version} ||= "1.0.0";
			$err = qx(cp -a $TOPDIR/t/kits/$opts{kit} $opts{kit}-$opts{version} 2>&1 && \
			          mkdir -p .genesis/kits 2>&1 && \
			          tar -czf .genesis/kits/$opts{kit}-$opts{version}.tar.gz $opts{kit}-$opts{version}/ 2>&1);
			if ($? != 0) {
				diag "failed to compile the $opts{kit}-$opts{version} kit:";
				diag "-----------------------------------------------";
				diag $err ? $err : '(no output)';
				diag "-----------------------------------------------";
				diag "";
				exit 1;
			}

		} else {
			$err = qx(cp -a $TOPDIR/t/kits/$opts{kit} dev);
			if ($? != 0) {
				diag "failed to install the $opts{kit} dev kit:";
				diag "-----------------------------------------------";
				diag $err ? $err : '(no output)';
				diag "-----------------------------------------------";
				diag "";
				exit 1;
			}
		}
	}

	pass "working directory re-provisioned for next set of tests";
}

sub not_ok {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($result, $msg) = @_;
	$msg ||= "expected a false value";
	ok !$result, $msg;
}

sub runs_ok($;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($cmd, $msg) = @_;
	$cmd .= " 2>&1" unless $cmd =~ / 2>/;
	$msg ||= "running `$cmd`";

	my $err = qx($cmd </dev/null);
	if ($? != 0) {
		my $exit = $? >> 8;
		fail $msg;
		diag "`$cmd` exited $exit";
		diag "";
		diag "----[ output from failing command: ]-----------";
		diag $err ? $err : '(no output)';
		diag "-----------------------------------------------";
		diag "";
		return wantarray ? (0, $exit, $err) : 0;
	}
	pass $msg;
	return wantarray ? (1, 0, $err) : 1;
}

sub run_fails($$;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($cmd, $rc, $msg) = @_;
	$msg ||= "running `$cmd` (expecting exit code $rc)";
	if (defined $rc && $rc !~ m/^\d+$/) {
		$msg = $rc;
		$rc = undef;
	}

	my $err = qx($cmd 2>&1 </dev/null);
	my $exit = $? >> 8;
	if (defined $rc  && $exit != $rc) {
		fail $msg;
		diag "`$cmd` exited $exit (instead of $rc)";
		diag $err;
		return wantarray ? (0, $exit, $err) : 0 ;
	} elsif (!defined $rc && $exit == 0) {
		fail $msg;
		diag "`$cmd` exited $exit (instead of non-zero)";
		diag $err;
		return wantarray ? (0, $exit, $err) : 0;
	}
	pass $msg;
	return wantarray ? (1, $exit, $err) : 1;
}

sub matches($$$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($str,$test,$msg) = @_;
	my $matches = (ref($test) eq 'Regexp') ? $str =~ $test : $str eq $test;
	if ($matches) {
		pass $msg;
	} else {
		fail $msg;
		diag "Expected:\n$test\n\nGot:\n$str\n";
	}
}

sub doesnt_match($$$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($str,$test,$msg) = @_;
	my $matches = (ref($test) eq 'Regexp') ? $str =~ $test : $str eq $test;
	if ($matches) {
		fail $msg;
		diag "Expected to not find:\n$test\n\nGot:\n$str\n";
	} else {
		pass $msg;
	}
}


sub expects_ok($;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($cmd, $msg) = @_;
	return runs_ok "${TOPDIR}/t/expect/$cmd", $msg;
}

sub expect_fails($;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($cmd, $msg) = @_;
	return run_fails "${TOPDIR}/t/expect/$cmd", $msg;
}

sub matches_utf8 {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($output, $expected, $msg) = @_;

	#return eq_or_diff encode_utf8($output), encode_utf8($expected), $msg;
	return eq_or_diff $output, encode_utf8($expected), $msg;
}

sub output_ok($$;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($cmd, $expect, $msg) = @_;
	$msg ||= "`$cmd` ≅ '$expect'";

	my $dir = workdir;
	my $got = qx($cmd 2>&1);
	if ($? != 0) {
		my $exit = $? >> 8;
		fail $msg;
		diag "`$cmd` exited $exit";
		diag $got;
		return 0;
	}
	$got =~ s/\s+$//mg;
	$expect =~ s/\s+$//mg;

	if ($got ne $expect) {
		fail "$msg: output was different.";
		put_file "$dir/got",    "$got\n";
		put_file "$dir/expect", "$expect\n";
		diag qx(cd $dir/; diff -u expect got);
		return 0;
	}
	pass $msg;
	return 0;
}

sub quietly(&) {
	# `local *STDERR` would localise the Perl typeglob without changing
	# the process's fd 2, so child processes still wrote to the real
	# stderr.  Save fd 2, point fd 2 at /dev/null for the duration of
	# the block (so Perl AND subprocesses are silenced), then restore.
	open(my $orig, '>&', \*STDERR) or die "dup STDERR: $!";
	open(STDERR, '>', '/dev/null') or die "failed to quiet stderr: $!";
	my $err;
	my @rv;
	my $list_context = wantarray;
	eval {
		if ($list_context) {
			@rv = $_[0]->();
		} else {
			$rv[0] = $_[0]->();
		}
		1;
	} or $err = $@;
	open(STDERR, '>&', $orig) or die "restore STDERR: $!";
	close($orig);
	die $err if defined $err;
	return $list_context ? @rv : $rv[0];
}

sub bosh2_cli_ok {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my $cmd = bosh_cmd;
	isnt $cmd, "", "A 'bosh' command was found";
	runs_ok "$cmd create-release --help", "the BOSH2 golang CLI works ok"
		or die "There seems to be something wrong with your bosh2 CLI.\n";
}

sub no_env($;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($env, $msg) = @_;
	$msg ||= "$env environment (in $env.yml) should not exist";
	ok ! -f "$env.yml", $msg;
}

sub have_env($;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($env, $msg) = @_;
	$msg ||= "$env environment (in $env.yml) should exist";
	ok -f "$env.yml", $msg;
}

my %VAULT_PID;
our %VAULT_URL;
our $VAULT_URL;

# vault_start spins the suite's own vault and emits no TAP of its own, so a
# fixture can build one without adding tests to whatever subtest happens to be
# running.  It dies where vault_ok fails, and vault_ok is the thin assertion
# wrapper that turns each of those deaths back into the test it has always
# emitted.
sub vault_start {
	my $target = shift || "genesis-ci-unit-tests";
	return $target if defined $VAULT_PID{$target};

	# Both streams, so a refusal such as an engine that is not installed
	# reaches the error with the command that fixes it.
	my $out = qx(SAFE_TARGET= $ENV{GENESIS_TOPDIR}/t/bin/vault $target 2>&1);
	my $rc = $? >> 8;
	chomp($out);
	die "failed to spin a vault server (rc=$rc): $out\n"
		if $rc > 0 || $out eq "";
	my ($pid) = $out =~ /(\d+)\s*\z/;
	die "expected numeric value for Vault pid, but got this:\n$out\n"
		unless defined $pid;

	# The pid is recorded only once the process answers a signal.  Recorded
	# first, it outlived the vault it named.  A vault that reported a start
	# and was then gone left its key behind, and the next vault_ok on the
	# same target found that key, said the vault was already running, and
	# passed.
	kill(-0, $pid)
		or die "failed to spin a vault server: couldn't signal pid $pid.\n";
	$VAULT_PID{$target} = $pid;

	# Named in the work area, so a sweep can stop it if this process dies
	# without reaching its END.
	if (open(my $fh, '>', "$TMP/vaults/$target.pid")) {
		print $fh "$pid\n";
		close $fh;
	}
	chomp($VAULT_URL = `SAFE_TARGET=$target safe env --json | jq -r '.VAULT_ADDR'`);
	$VAULT_URL{$target} = $VAULT_URL;  # track the latest
	return $target;
}

sub vault_ok {
	my $target = shift || "genesis-ci-unit-tests";
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	if (defined $VAULT_PID{$target}) {
		pass "vault already running.";
		return $target;
	}

	unless (eval {vault_start($target); 1}) {
		# vault_start raises a message with a newline in its middle, and a
		# newline anywhere in the text hands TAP a diagnostic line where a
		# test name belongs, so the whole message folds onto one line.  Runs
		# of whitespace collapse with it, because an indented backtrace under
		# Carp::Always otherwise comes back as one name with ragged gaps.
		my $err = $@;
		$err =~ s/\s+\z//;
		$err =~ s/\s+/ /g;
		fail $err;
		die "Cannot continue\n";
	}
	pass "vault running [pid $VAULT_PID{$target}]";
	return $target;
}

sub teardown_vault {
	my @targets = @_ ? @_ : keys %VAULT_PID;
	for my $target (@targets) {
		if (defined $VAULT_PID{$target}) {
			print STDERR "\nShutting down vault '$target' (pid: $VAULT_PID{$target})\n"
			if defined $ENV{DEBUG_TESTS} and $ENV{DEBUG_TESTS} =~ m/^(1|y|yes|true)$/i;
			my $pid = $VAULT_PID{$target};
			kill 'TERM', $pid;

			# safe local tidies its own files as it stops, and the work area
			# is removed straight after this, so it is given the moment it
			# needs.  It is not this process's child, so there is nothing to
			# wait on, and its going is watched for instead.
			my $deadline = Time::HiRes::time() + 10;
			Time::HiRes::sleep(0.05)
				while kill(0, $pid) && Time::HiRes::time() < $deadline;
			$VAULT_PID{$target} = undef;
			$VAULT_URL{$target} = undef;
			$VAULT_URL = undef;
		}
	}
}

sub no_secret($;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($secret, $msg) = @_;
	$msg ||= "secret '$secret' should not exist";
	qx(safe exists $secret);
	if ($? == 0) {
		fail $msg;
		diag "    (safe exited $?)";
		return 0;
	}

	pass $msg;
	return 1;
}

sub have_secret($;$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($secret, $msg) = @_;
	$msg ||= "secret '$secret' should exist";
	qx(safe exists $secret);
	my $rc = $? >> 8;
	if ($rc != 0) {
		fail $msg;
		diag "    (safe exited $rc)";
		return 0;
	}

	pass $msg;
	return 1;
}

sub secret($) {
	chomp(my $secret = qx(safe read $_[0]));
	return $secret;
}

sub yaml_is($$$) {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($got, $expect, $msg) = @_;
	my $dir = workdir;
	spruce_fmt $got,    "$dir/got.yml";
	spruce_fmt $expect, "$dir/expect.yml";

	$got    = get_file "$dir/got.yml";
	$expect = get_file "$dir/expect.yml";

	if ($got eq $expect) {
		pass $msg;
		return 1;
	}
	fail "$msg: strings were different.";
	diag qx(cd $dir/; diff -u expect.yml got.yml);
	return 0;
}

sub expect_exit {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my ($cmd, $expected_rc, $msg) = @_;
	$cmd->expect(300, 'eof');
	$cmd->soft_close();
	my ($rc,$sig) = ref($expected_rc) eq 'ARRAY' ? @{$expected_rc} : ($expected_rc||0,0);
	my $real_sig = $cmd->exitstatus() & 255;
	my $real_rc  = $cmd->exitstatus() >> 8;
	is $real_rc,  $rc,  $msg;
	is $real_sig, $sig, sprintf("%s (Got signal %s with %s coredump)",$msg, $real_sig & 127, $real_sig & 128 ? '' : 'no');
}

sub expect_ok {
	local $Test::Builder::Level = $Test::Builder::Level + 1;
	my $desc = shift;
	my $cmd;
	if (ref($desc) eq "Expect") {
		$cmd = $desc;
		use Data::Dumper;
		$desc = "expected questions from genesis (".Dumper(\@_).")";
	} else {
		$cmd = shift;
	}

	$cmd->expect(60, @_,
		[ timeout => sub {
				$cmd->expect(0,['eof']);
				my $remainder = $cmd->set_accum('');
				fail "Timed out waiting for $desc. Got:\n\n$remainder\n\n";
				done_testing;
				exit;
			}
		]);
}

sub cp_kit {
	my ($src, $top) = @_;
	my $dst = $top->path('dev');
	my $err = qx(rm -rf $dst 2>&1) if -d $dst;
	$err = qx(cp -a $TOPDIR/$src $dst 2>&1) unless $err;
	if ($? != 0) {
		diag "failed to copy the $src kit to $dst:";
		diag "-----------------------------------------------";
		diag $err ? $err : '(no output)';
		diag "-----------------------------------------------";
		diag "";
		exit 1;
	}
}

sub mk_test_kit {
	my ($name, $version, $dest_dir) = @_;
	my $basedir = "$name-$version";
	my $tempdir = File::Temp::tempdir(CLEANUP => 1);
	my $kitdir = "$tempdir/$basedir";

	# Create minimal kit structure
	mkdir_or_fail($kitdir) unless -d $kitdir;
	put_file("$kitdir/kit.yml", "---\nname: $name\n");

	# Ensure destination directory exists
	mkdir_or_fail($dest_dir) unless -d $dest_dir;

	# Create tarball
	my $archive = "$dest_dir/$name-$version.tar.gz";
	my $err = qx(cd $tempdir && tar czf $archive $basedir 2>&1);
	if ($? != 0) {
		diag "failed to create test kit archive $archive:";
		diag "-----------------------------------------------";
		diag $err ? $err : '(no output)';
		diag "-----------------------------------------------";
		exit 1;
	}
	return $archive;
}

sub mock {
	my ($mock_class, $definition, $class_methods) = @_;

	my $base_class = 'Mock';
	eval qq(
		require $mock_class;
		die "Mock class \$mock_class already exists" if \$mock_class->isa('Mock');
	);
	unless ($@) {
		# If the mock class exists, clean it out to not interfere with the new
		# mock.  Its nested packages are left alone: each is another module's
		# symbol table, and freeing one while that module's compiled subs
		# live on leaves them reading freed memory.
		no strict 'refs';
		my $symtab = \%{$mock_class."::"};
		delete $symtab->{$_} for grep {!/::$/} keys %$symtab;
	}
	eval qq(
		package $mock_class;
		use parent '$base_class';
	);

	if ($class_methods) {
		no strict 'refs';
		no warnings 'redefine';
		for my $method (keys %$class_methods) {
			*{$mock_class."::".$method} = $class_methods->{$method};
		}
	}
	die "Error creating mock class: $@" if $@;
  my $mock_obj = $mock_class->new(%$definition);
}

sub make_top {
	my (%opts) = @_;

	# Extract deployment name, defaulting to 'test-deployment'
	my $name = delete $opts{name} || 'test-deployment';

	# Use a temp workdir unless path is specified, creating a unique subdirectory
	# to avoid collisions when multiple Top objects are created with the same name
	my $path = delete $opts{path};
	unless ($path) {
		require UUID::Tiny;
		my $uuid = UUID::Tiny::create_uuid_as_string(UUID::Tiny::UUID_V4());
		$path = workdir() . "/$uuid";
	}

	mkdir_or_fail($path) unless -d $path;

	# Create the Top object using the real Genesis::Top->create() code path
	# This ensures tests use the actual config creation logic
	require Genesis::Top;
	return Genesis::Top->create($path, $name, %opts);
}

sub make_env_with_kit {
	my ($kit_path, $env_name, %opts) = @_;

	# Extract genesis options from opts
	my %genesis_opts;
	for my $key (grep { /^(env|min_version|entomb|secrets_mount|secrets_path|exodus_mount|ci_mount|ci_base|root_ca_path)$/ } keys %opts) {
		$genesis_opts{$key} = delete $opts{$key};
	}

	# Extract kit options (iaas, scale, features)
	my %kit_opts;
	for my $key (grep { /^(iaas|scale|features)$/ } keys %opts) {
		$kit_opts{$key} = delete $opts{$key};
	}

	# Default minimum_version to undef to avoid $Genesis::VERSION (999.999.999)
	$opts{minimum_version} //= undef;
	$opts{no_vault} //= 1;
	$opts{name} //= 'thing';

	my $top = make_top(%opts);
	$top->link_dev_kit($kit_path);

	my $genesis_block = "  env: $env_name\n";
	for my $key (keys %genesis_opts) {
		$genesis_block .= "  $key: $genesis_opts{$key}\n";
	}

	my $kit_block = "  name:    dev\n  version: latest\n";
	if (exists $kit_opts{features}) {
		$kit_block .= "  features: $kit_opts{features}\n";
	} else {
		$kit_block .= "  features: []\n";
	}
	for my $key (grep { $_ ne 'features' } keys %kit_opts) {
		$kit_block .= "  $key: $kit_opts{$key}\n";
	}

	put_file($top->path("$env_name.yml"), <<"EOF");
---
kit:
$kit_block
genesis:
$genesis_block
EOF

	return $top->load_env($env_name);
}

# sweep_files answers the list of files a tree sweep should walk.  The sweeps
# that hunt a forbidden form -- a bare exit code, a git option that post-dates
# the declared floor -- all want that same list, and three copies of it had
# drifted apart.  This is the one reader.  It is anchored on
# $ENV{GENESIS_TOPDIR} rather than on the current directory, so a sweep reads
# the same tree wherever the test has chdir'd to, and it covers every module
# and script under lib/ as well as every executable under bin/, so a second
# script or a module in a new corner cannot invent a form and stay unseen.
# The paths come back absolute and sorted; a caller that wants to print a short
# name strips the topdir prefix itself, and a caller that skips a file by name
# compares against the whole path rather than against a relative one.
#
# What it leaves out is worth saying, because a sweep is only as wide as this
# list.  Nothing under t/ is swept, since the fixtures there write exit codes
# and git commands on purpose and a guard that reports them gets weakened by
# whoever meets it first.  A file under bin/ is swept only when it carries the
# executable bit, so a script checked in without one is invisible.  And the
# sub refuses to answer quietly where the anchor is wrong: it dies when
# GENESIS_TOPDIR is unset, and it dies when the walk finds nothing at all,
# because an empty list is the one answer that makes every caller pass.
sub sweep_files {
	my $top = $ENV{GENESIS_TOPDIR}
		or die "sweep_files needs GENESIS_TOPDIR, which helper sets on import\n";

	my @files;
	File::Find::find({
		no_chdir => 1,
		wanted   => sub {push @files, $File::Find::name if -f $_ && /\.p[ml]$/},
	}, "$top/lib");

	File::Find::find({
		no_chdir => 1,
		wanted   => sub {push @files, $File::Find::name if -f $_ && -x $_},
	}, "$top/bin");

	die "sweep_files found nothing under $top; is GENESIS_TOPDIR right?\n"
		unless @files;

	my @sorted = sort @files;
	return @sorted;
}

# strip_comment removes a trailing comment from a line of Perl before a sweep
# matches a pattern against it, so a note that merely names a bare code or a
# forbidden git option is not reported as a call site.  A '#' opens a comment
# only where it sits outside a quoted string, is not escaped, is not the
# last-index sigil of $#array, and does not open the delimiters of a
# quote-like operator such as s#a#b# or m#^/#.  Everything before it comes
# back, whitespace and all, because a caller matches against the text rather
# than printing it.
#
# This is a scanner rather than a parser, and it can be wrong in both
# directions, so it is worth knowing which way.  Where a line ends while a
# quote is still open, which happens on a line carrying a lone quote character
# inside a regex, the scanner never reaches the '#' and the comment stays
# standing, and a sweep can then match against comment text and report a call
# site that is not there.  Where a regex uses a delimiter the scanner does not
# follow, the line can be cut short instead and a real call site goes unseen.
# Neither costs anything in the tree as it stands, and a guard that reports a
# comment is the louder of the two, so the false positive is the one a reader
# will meet first.
sub strip_comment {
	my ($line) = @_;
	return $line unless defined $line;

	my $quote;
	for (my $i = 0; $i < length($line); $i++) {
		my $c = substr($line, $i, 1);
		if (defined $quote) {
			if ($c eq '\\') {
				$i++;                      # whatever follows is escaped
			} elsif ($c eq $quote) {
				undef $quote;
			}
			next;
		}
		if ($c eq "'" || $c eq '"' || $c eq '`') {
			$quote = $c;
			next;
		}
		next unless $c eq '#';

		my $before = substr($line, 0, $i);
		next if $before =~ /[\$\\]\z/;      # $#array, or an escaped hash

		# A quote-like operator can take '#' for its delimiter, and the tree
		# is full of s#...#...# and m#...#.  Step over as many delimited
		# sections as the operator takes and carry on from the far side.
		if ($before =~ /(?:^|[^A-Za-z0-9_\$\@\%])(qq|qw|qr|tr|s|m|y|q)\z/) {
			my $sections = ($1 =~ /^(?:s|tr|y)\z/) ? 2 : 1;
			my $at = $i;
			SECTION: for (1 .. $sections) {
				my $from = $at + 1;
				while (1) {
					$at = index($line, '#', $from);
					last SECTION if $at < 0;
					last if substr($line, $at - 1, 1) ne '\\';
					$from = $at + 1;
				}
			}
			return $line if $at < 0;       # the operator runs off the end
			$i = $at;
			next;
		}

		return $before;
	}
	return $line;
}

# standin_vault builds a stand-in for an environment's own vault.  A row that
# reads through Genesis::Env::vault cannot spin a real vault, because spinning
# one switches the safe target the repository's default vault resolves
# through, so it hands this object in instead.  The stand-in records the path it was asked for in
# the ledger the caller passes and answers the same fixed set every time, and
# it asserts nothing of its own, so what the row means stays in the row.
sub standin_vault {
	my ($asked, $answer) = @_;
	return helper::StandinVault->new($asked, $answer);
}

{
	package helper::StandinVault;

	sub new {
		my ($class, $asked, $answer) = @_;
		return bless({asked => $asked, answer => $answer}, $class);
	}

	sub get {
		my ($self, $path) = @_;
		push @{$self->{asked}}, $path;
		return $self->{answer};
	}
}

# local_env saves the environment variables a fixture has to set in the parent
# process, where `local` will not reach because the value has to outlive the
# sub that armed it.  It sets each variable it is given, records the value it
# replaced, and hands back a guard.  When that guard goes out of scope, or
# when restore is called on it, every variable goes back to what it held, and
# one that was never set is removed rather than left standing empty.  A guard
# can be grown with set, and it unwinds in reverse, so a fixture may keep one
# guard for its whole life and still leave the parent as it found it.
#
# The guard is the whole point, so a call that throws it away is a death
# rather than a silent no-op.  In void context the guard would be built and
# destroyed on the same statement, the variables would be set and put straight
# back, and a fixture written that way would read as correct and arm nothing.
#
# Passing undef as a value removes the variable for the guard's life and puts
# it back afterwards.  That is an extension beyond setting and restoring, and
# it is here because a fixture as often needs a variable out of the way as it
# needs one set.
sub local_env {
	my (%vars) = @_;
	die "local_env returns a guard that the caller must keep\n"
		unless defined wantarray;
	return helper::EnvGuard->new->set(%vars);
}

{
	package helper::EnvGuard;

	sub new {
		my ($class) = @_;
		return bless({saved => []}, $class);
	}

	sub set {
		my ($self, %vars) = @_;
		for my $name (sort keys %vars) {
			push @{$self->{saved}},
				[$name, exists $ENV{$name}, $ENV{$name}];
			if (defined $vars{$name}) {
				$ENV{$name} = $vars{$name};
			} else {
				delete $ENV{$name};
			}
		}
		return $self;
	}

	sub restore {
		my ($self) = @_;
		while (my $entry = pop @{$self->{saved}}) {
			my ($name, $was_set, $value) = @$entry;
			if ($was_set) {
				$ENV{$name} = $value;
			} else {
				delete $ENV{$name};
			}
		}
		return $self;
	}

	sub DESTROY {
		my ($self) = @_;
		local ($@, $!, $?);
		$self->restore;
	}
}

sub wrap_obj {
	my ($obj, %overrides) = @_;
	return MockWrapper->new($obj, %overrides);
}

1;
