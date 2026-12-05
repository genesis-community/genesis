#!/usr/bin/env perl
# When a command Genesis ran fails, what the command printed is why.  The
# message Genesis writes names how the command ended and the kind of failure
# it recognised, which is safe in a log file and not enough to act on.  So
# the command's words go with it: as the detail of the error where Genesis
# stops, and shown where the command failed where Genesis carries on.  The
# terminal gets them either way.  A log file gets a note of their size,
# unless the command was handed no secret and its error output is declared
# `reveal`.
#
# Each row fails a command with a line to tell by, through the method that
# reports it.  The commands are stand-ins: what is under test is what
# Genesis does with a failure, not how to cause one.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use Test::More;
use File::Temp qw/tempdir/;
use File::Find ();
use Cwd ();
use TraceCapture;

use Genesis;
use Genesis::Commands;
use Genesis::Commands::Bosh;
use Genesis::Commands::Env;
use Genesis::Env;
use Genesis::Env::Secrets::Plan;
use Genesis::Hook::RuntimeConfig;
use Genesis::Secret;
use Genesis::Secret::X509;
use Genesis::Top;
use Service::BOSH::Director;
use Service::Credhub;

$ENV{NOCOLOR} = 1;

# Where the modules are, taken before any row runs.
my $LIB = Cwd::abs_path('lib');
my $dir = tempdir(CLEANUP => 1);

# A stand-in for whatever ran the command: every method a row asks of it
# fails as the command would, printing the line to tell by on stderr.
package FailingCommand {
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub alias { 'the-director' }
	sub host { 'director.example' }
	sub base { '/the-base/' }
	sub ensure_network_lock_held { 1 }
	sub upload_config { ('', 1, $_[0]{said}) }
	sub vms { (undef, 1, $_[0]{said}) }
	sub runtime_configs { (undef, 1, $_[0]{said}) }
	sub x509_validate { ('', 1, $_[0]{said}) }
	sub x509_renew { ('', 1, $_[0]{said}) }
	# A CredHub read that reports its failure beside the message.
	sub get { (undef, 'credhub get exited 1 (no known kind of failure)', $_[0]{said}) }
}
package FakeEnv {
	our @ISA = ('Genesis::Env');
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub name { 'the-env' }
	sub deployment_cache_cleanup { 1 }
	sub get_target_bosh { $_[0]{command} }
	sub _resolve_director_cpi_config { ('the config', {}, 'the kit hook', 'the-cpi', undef) }
	sub manifest_lookup { $_[1] eq 'exodus' ? {token => '((the-secret.the-key))'} : $_[2] }
	sub vars_file { undef }
	sub kit { $_[0] }
	sub uses_credhub { 1 }
	sub credhub { $_[0]{command} }
	sub with_vault { $_[0] }
	sub with_bosh { $_[0] }
	sub load_env { $_[0] }
	sub bosh { $_[0]{command} }
}
package FakeCertificate {
	our @ISA = ('Genesis::Secret::X509');
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub set_value { $_[0]{held} = $_[1] }
	sub value { $_[0]{held} }
	sub save { 1 }
	sub load { 1 }
	sub get { $_[1] eq 'is_ca' ? 1 : undef }
	sub base_path { '/secret/the-base/' }
	sub full_path { '/secret/the-base/ca' }
	sub plan { $_[0] }
	sub store { $_[0] }
	sub service { $_[0]{command} }
}
package FakeSecret {
	our @ISA = ('Genesis::Secret');
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub from_manifest { 1 }
	sub var_name { 'the-secret.the-key' }
	sub credhub { $_[0]{command} }
}
package FakeDirector {
	our @ISA = ('Service::BOSH::Director');
	sub execute { ('', 1, $_[0]{said}) }
}
package main;

sub command { FailingCommand->new(said => $_[0]) }

# failed - the error a block stops with, its console output kept off the
# test's own.
sub failed {
	my ($code) = @_;
	my $error;
	capture_trace { eval { $code->(); 1 } or $error = $@ };
	return $error;
}

# carries - an error that stops Genesis holds the command's words as detail
sub carries {
	my ($error, $marker, $exposure, $message) = @_;
	ok(ref($error) && $error->can('detail'), 'it stops with an error that can carry detail')
		or return diag(defined($error) ? "$error" : 'it did not stop');
	like($error->msg, $message, 'the message says what failed and how the command ended');
	unlike($error->msg, qr/\Q$marker\E/, 'and does not hold what the command said');
	unlike($error->msg, qr/withheld/, 'nor say that it is withheld');
	like($error->detail // '', qr/\Q$marker\E/, 'what the command said is the error\'s detail');
	is($error->data_for('detail_exposure'), $exposure,
		$exposure eq 'reveal' ? 'revealed, the command having been handed no secret' : 'concealed, so kept from log files');
}

# shows - a failure Genesis carries on from shows the command's words where
# it failed.  Returns what the block returned.
sub shows {
	my ($code, $marker, $exposure) = @_;
	my @result;
	my ($log, $console) = capture_trace { @result = $code->() };
	like($console, qr/\Q$marker\E/, 'the console shows what the command said');
	if ($exposure eq 'reveal') {
		like($log, qr/\Q$marker\E/, 'and so does a log file, the command having been handed no secret');
	} else {
		unlike($log, qr/\Q$marker\E/, 'a log file does not hold it');
		like($log, qr/\d+ bytes of output withheld from this log/, 'and notes its size');
	}
	return @result;
}

# quiet - a probe that fails prints nothing.  Returns what the block returned.
sub quiet {
	my ($code, $marker, $what) = @_;
	my @result;
	my (undef, $console) = capture_trace { @result = $code->() };
	unlike($console, qr/\Q$marker\E/, $what);
	return @result;
}

# ---------------------------------------------------------------------------
# Where Genesis stops
# ---------------------------------------------------------------------------
subtest 'a command whose JSON was wanted' => sub {
	my $marker = fake_secret('json');
	my $error = failed(sub { my $json = Genesis::read_json_from('', 2, "could not reach $marker") });
	carries($error, $marker, 'conceal', qr/The command exited 2/);
};

subtest 'a check for a certificate authority in the vault' => sub {
	my $marker = fake_secret('ca');
	my $error = failed(sub {
		Genesis::Commands::Env::_require_root_ca(command("not a CA: $marker"), 'secret/the-ca')
	});
	# The message is as written, colour markup and all.
	carries($error, $marker, 'reveal', qr/No CA certificate found in vault under '\S*secret\/the-ca\S*': safe exited 1/);
};

subtest 'the list of VMs for a broadcast' => sub {
	my $marker = fake_secret('vms');
	my $env = FakeEnv->new(command => command("no such deployment $marker"));
	no warnings 'redefine';
	local *Genesis::Top::new = sub { $env };
	local $Genesis::Commands::COMMAND_OPTIONS = {};
	my $error = failed(sub { Genesis::Commands::Bosh::broadcast('the-env', 'uptime') });
	carries($error, $marker, 'reveal', qr/Failed to fetch VM list: bosh exited 1/);
};

subtest 'a cloud config upload' => sub {
	my $marker = fake_secret('cloud');
	my $error = failed(sub {
		Genesis::Commands::Bosh::_bosh_configs_upload_cloud(undef, {
			bosh => command("rejected: $marker"), name => 'the-cloud', content => "---\n{}\n",
		})
	});
	carries($error, $marker, 'conceal', qr/Failed to upload cloud config the-cloud to BOSH director: bosh exited 1/);
};

subtest 'the list of runtime configs' => sub {
	my $marker = fake_secret('runtime-list');
	my $hook = bless({bosh => command("director said $marker")}, 'Genesis::Hook::RuntimeConfig');
	my $error = failed(sub { $hook->_get_runtime_configs('the-name') });
	carries($error, $marker, 'reveal', qr/Failed to get runtime configs: bosh exited 1/);
};

subtest 'a manifest read for a create-env comparison' => sub {
	put_file("$dir/broken.yml", 0644, "---\nparams: [unclosed\n  more: {\n");
	my $error = failed(sub {
		Genesis::Env::_show_create_env_differences(FakeEnv->new, "$dir/broken.yml", "$dir/broken.yml")
	});
	ok(ref($error) && $error->can('detail'), 'it stops with an error that can carry detail')
		or return diag(defined($error) ? "$error" : 'it did not stop');
	like($error->msg, qr/Failed to read the last deployed manifest for comparison: spruce exited \d+/,
		'the message says what could not be read');
	unlike($error->msg, qr/withheld/, 'and does not say spruce\'s words are withheld');
	like($error->detail // '', qr/\S/, 'what spruce printed, which says where the file stops parsing, is the detail');
	is($error->data_for('detail_exposure'), 'conceal', 'concealed, since a parse error can quote the manifest');
};

# ---------------------------------------------------------------------------
# Where Genesis carries on, or hands a message back
# ---------------------------------------------------------------------------
subtest 'a spruce diff that cannot compare' => sub {
	my $marker = fake_secret('diff');
	my ($said) = shows(sub { Genesis::compare_failure(2, "cannot compare $marker") }, $marker, 'conceal');
	like($said, qr/\Aspruce diff exited 2 \(/, 'the message handed back says how spruce ended');
	unlike($said, qr/\Q$marker\E|withheld/, 'and holds neither spruce\'s words nor a claim that they are withheld');
};

subtest 'a secret command of the plan' => sub {
	my $marker = fake_secret('plan');
	my ($said) = shows(sub {
		Genesis::Env::Secrets::Plan::_command_failure("wrote nothing: $marker", 1, '')
	}, $marker, 'conceal');
	like($said, qr/\Acommand exited 1 \(/, 'the message handed back says how the command ended');
	unlike($said, qr/\Q$marker\E|withheld/, 'and holds neither its words nor a claim that they are withheld');

	$marker = fake_secret('plan-unexpected');
	($said) = shows(sub {
		Genesis::Env::Secrets::Plan::_command_failure("surprise: $marker", 0, '')
	}, $marker, 'conceal');
	like($said, qr/\Acommand printed \d+ bytes of unexpected output\z/,
		'a command that printed what was not expected is described by its size alone');
};

subtest 'a certificate authority renewed on import' => sub {
	my $marker = fake_secret('renew');
	my $certificate = FakeCertificate->new(command => command("cannot renew $marker"));
	my @result = shows(sub {
		$certificate->_import_from_credhub({certificate => 'the cert', private_key => 'the key'})
	}, $marker, 'conceal');
	is($result[0], 'error', 'the import reports an error');
	like($result[1], qr/\Asafe x509 renew exited 1 \(/, 'saying how safe ended');
	unlike($result[1], qr/\Q$marker\E|withheld/, 'and neither safe\'s words nor a claim that they are withheld');
};

subtest 'a runtime config upload' => sub {
	my $marker = fake_secret('runtime-upload');
	my $hook = bless({
		bosh => command("invalid addon $marker"), interactive => 0, secrets => {},
		builds => {dns => {description => 'DNS'}},
	}, 'Genesis::Hook::RuntimeConfig');
	my (@result) = shows(sub { scalar($hook->upload_runtime_config('dns', "---\n{}\n", 'the-dns')) }, $marker, 'conceal');
	is($result[0], undef, 'the upload reports that it did not happen');
};

subtest 'a director\'s cpi-config upload' => sub {
	my $marker = fake_secret('cpi');
	my $env = FakeEnv->new(command => command("unknown cpi $marker"));
	my ($ok) = shows(sub { scalar($env->upload_director_cpi_config) }, $marker, 'conceal');
	is($ok, 0, 'the upload reports that it did not happen');
};

subtest 'a CPI config upload during a deploy' => sub {
	my $marker = fake_secret('cpi-fix');
	my $env = FakeEnv->new;
	my ($result) = shows(sub {
		$env->_fix_cpi_config('changed', {
			cpi_config => {content => "---\n{}\n"}, name => 'the-cpi', director => command("rejected $marker"),
		}, noprompt => 1)
	}, $marker, 'conceal');
	is(ref($result) eq 'HASH' && $result->{result}, 'error', 'the fix reports an error');
	like($result->{msg} // '', qr/\Afailed to upload CPI config: bosh exited 1 \(/, 'saying how bosh ended');
	unlike($result->{msg} // '', qr/\Q$marker\E|withheld/, 'and neither bosh\'s words nor a claim that they are withheld');
};

# ---------------------------------------------------------------------------
# The two that are also asked quietly
#
# Whether a credential exists, and what a director says of itself, are asked
# where "no" is an answer and not a failure.  So these hand the command's
# words back beside the message, and whoever reports the failure shows them.
# ---------------------------------------------------------------------------
subtest 'a CredHub read' => sub {
	my $marker = fake_secret('credhub');
	mkdir "$dir/bin";
	put_file("$dir/bin/credhub", 0755, "#!/bin/bash\necho 'credential not found: $marker' >&2\nexit 1\n");
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	my $credhub = bless({
		url => 'https://credhub.example:8844', username => 'the-client', password => 'unused',
		ca_cert => '', base => '/the-base/',
	}, 'Service::Credhub');

	my ($has) = quiet(sub { scalar($credhub->has('the-secret')) }, $marker,
		'asking whether a credential exists prints nothing when it does not');
	is($has, '', 'and answers no');
	quiet(sub { scalar($credhub->get('the-secret')) }, $marker, 'nor does reading one for its value alone');

	my ($value, $message, $said) = quiet(sub { $credhub->get('the-secret') }, $marker,
		'a read that asks for the error prints nothing itself');
	like($message // '', qr/\Acredhub get exited 1 \(/, 'the message says how credhub ended');
	unlike($message // '', qr/\Q$marker\E|withheld/, 'and holds neither its words nor a claim that they are withheld');
	like($said // '', qr/\Q$marker\E/, 'what credhub said comes back beside it');
};

subtest 'a secret imported from CredHub shows what a failed read said' => sub {
	my $marker = fake_secret('import');
	my $secret = FakeSecret->new(command => command("credential not found: $marker"));
	my @result = shows(sub { $secret->import_from_credhub }, $marker, 'conceal');
	is($result[0], 'error', 'the import reports an error');
	unlike($result[1], qr/\Q$marker\E/, 'whose message does not hold what credhub said');
};

subtest 'exodus data read from CredHub shows what a failed read said' => sub {
	my $marker = fake_secret('exodus');
	my $env = FakeEnv->new(command => command("credential not found: $marker"));
	shows(sub { $env->extract_manifest_exodus }, $marker, 'conceal');
};

subtest 'a director asked what it is' => sub {
	my $marker = fake_secret('director');
	no warnings 'redefine';
	local *Service::BOSH::Director::tcp_listening = sub { 'ok' };
	local $ENV{BOSH_ALL_PROXY};
	delete $ENV{BOSH_ALL_PROXY};
	my $director = bless({
		host => 'director.example', port => 25555, alias => 'the-director',
		said => "certificate signed by unknown authority $marker",
	}, 'FakeDirector');

	my ($status) = quiet(sub { $director->status }, $marker, 'asking a director its status prints nothing when bosh fails');
	is($status->{status}, 'error', 'the status is an error');
	like($status->{msg}, qr/\Abosh env exited 1 \(/, 'whose message says how bosh ended');
	unlike($status->{msg}, qr/\Q$marker\E|withheld/, 'and holds neither its words nor a claim that they are withheld');
	like($status->{detail} // '', qr/\Q$marker\E/, 'what bosh said comes back beside it');
	is($status->{detail_exposure}, 'reveal', 'revealed, bosh env being handed no secret');

	my $error = failed(sub { $director->connect_and_validate });
	carries($error, $marker, 'reveal', qr/Unable to connect to \S*the-director\S* BOSH director/);
};

# ---------------------------------------------------------------------------
# No message says the words are withheld, and none drops them
#
# Two failures sit where a row cannot reach them without a whole command
# around it: a deployed manifest that cannot be pruned, and a log archive
# that cannot be extracted.  So every sub in lib/ that names a failure's
# kind is read: it must also hand on or show what the command said.
# ---------------------------------------------------------------------------
subtest 'no failure is named by its kind without what the command said' => sub {
	# How a sub hands the words on or shows them.
	my $hands_on = qr/
		\b(?:failure_detail|carried_detail|show_failure_detail)\(   # as an error's detail, or shown where it failed
		| \b_show_hook_stderr\( | \b_show_config_failure\(           # a kit hook's own stderr or exception
		| \bbail_read_failure\(                                      # a vault read's refusal
		| \bprivate\s*=>\s*1                                         # logged as a private entry
		| \bdetail\s*=>                                              # handed back beside the message
	/x;
	# Subs that name a kind and are right not to hand the words on.
	my %exempt = (
		'Genesis.pm:_run_failure_message'  => 'returns the words to run(), which makes them the detail',
		'Service/Vault.pm:read_failure'    => 'its callers pass the words to bail_read_failure',
	);
	my (@without, @says_withheld, @old_name, $modules, $found);
	File::Find::find({no_chdir => 1, wanted => sub {
		return unless /\.p(?:m|od)\z/;
		my $file   = $_ =~ s{^\Q$LIB\E/}{}r;
		my $source = slurp($_);
		push @old_name, $file if $source =~ /\bfailure_summary\b/;
		push @says_withheld, $file if $source =~ /messages are withheld|withheld since it can quote/;
		return unless /\.pm\z/;
		$modules++;
		# Comment lines go, so a sub is not judged by what the comment
		# above the next one mentions.
		$source =~ s/^\s*#.*$//mg;
		for my $part (split /^(?=sub \w+)/m, $source) {
			my ($name) = $part =~ /\Asub (\w+)/ or next;
			next unless $part =~ /\bfailure_kind\(/;
			$found++;
			next if $exempt{"$file:$name"} || $part =~ $hands_on;
			push @without, "lib/$file: $name";
		}
	}}, $LIB);
	cmp_ok($modules // 0, '>', 100, 'the modules were read');
	cmp_ok($found // 0, '>=', 40, 'and the subs that name a failure\'s kind were found among them');
	is_deeply([sort @without], [], 'every such sub hands on or shows what the command said')
		or diag(join("\n", 'without it:', sort @without));
	is_deeply([sort @says_withheld], [], 'no module says a command\'s own messages are withheld');
	is_deeply([sort @old_name], [], 'and none uses failure_summary, which said so');
};

done_testing;
