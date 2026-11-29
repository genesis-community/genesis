#!/usr/bin/env perl
# execute() runs whatever bosh command it is handed, so the method that
# assembles the command declares what it may expose, once, for a command
# that succeeds and for one that fails.  Each row runs a method against a
# stand-in bosh that prints a made-up value on each stream, and checks the
# command bosh was given and where its output went: a `reveal` stream is in
# the trace, a `conceal` one is there by size alone.  A command run on the
# pseudo-terminal is declared as any other is.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Service::BOSH;
use Service::BOSH::Director;
use Service::BOSH::CreateEnvProxy;

my $dir = tempdir(CLEANUP => 1);
put_file("$dir/bosh", 0755, <<'SH');
#!/bin/bash
printf '%s\n' "$@" > "$FAKE_ARGS"
[[ -n $FAKE_JSON ]] && printf '%s\n' "$FAKE_JSON" || echo "out: $FAKE_OUT"
echo "err: $FAKE_ERR" >&2
exit "${FAKE_RC:-0}"
SH
# A stand-in for macOS script(1), which copies the command's output, both
# streams together, to its own stdout.
mkdir "$dir/bin";
put_file("$dir/bin/script", 0755, <<'SH');
#!/bin/bash
while [[ "$1" == -* ]]; do shift; done
shift
"$@" 2>&1
SH
$ENV{FAKE_ARGS} = "$dir/args";
delete $ENV{BOSH_LOG_LEVEL};
Service::BOSH->set_command("$dir/bosh");

sub director {
	return Service::BOSH::Director->new('exposure-test',
		url => 'https://127.0.0.1:25555', ca_cert => 'ca', client => 'admin',
		secret => 'not-under-test-here',
		exodus_vault => 'none', deployment => 'some-deployment');
}
sub bosh_args { [split /\n/, slurp("$dir/args")] }

# Runs $code against a bosh that exits $rc, and gives back what the code
# returned or raised, the trace, and the two made-up values bosh printed.
sub against_bosh {
	my ($code, %opts) = @_;
	my ($out, $err) = (fake_secret('bosh-out'), fake_secret('bosh-err'));
	local $ENV{FAKE_OUT}  = $out;
	local $ENV{FAKE_ERR}  = $err;
	local $ENV{FAKE_RC}   = $opts{rc} // 0;
	local $ENV{FAKE_JSON} = $opts{json} // '';
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	local $^O = 'darwin';
	unlink "$dir/args";
	my (@got, $error);
	my ($log) = capture_trace { @got = eval { $code->() }; $error = $@ };
	return {got => \@got, error => $error, log => $log, out => $out, err => $err};
}

sub revealed  { my ($r, $what) = @_; like($r->{log}, qr/\Q$r->{$what}\E/, "the trace holds what bosh ".($what eq 'out' ? 'printed' : 'wrote to stderr')) }
sub concealed { my ($r, $what) = @_; unlike($r->{log}, qr/\Q$r->{$what}\E/, "the trace holds none of what bosh ".($what eq 'out' ? 'printed' : 'wrote to stderr')) }

my $TABLE = '{"Tables":[{"Content":"things","Rows":[]}]}';

subtest 'a listing is handed no secret, and is revealed' => sub {
	for my $list (
		['releases',    sub { director->releases },    [qw(releases --json)]],
		['stemcells',   sub { director->stemcells },   [qw(stemcells --json)]],
		['deployments', sub { director->deployments }, [qw(deployments --json)]],
	) {
		my ($name, $code, $args) = @$list;
		my $r = against_bosh($code, json => $TABLE);
		is_deeply(bosh_args(), $args, "$name runs bosh @$args");
		like($r->{log}, qr/"Content":"things"/, "$name: the trace holds the listing");
		revealed($r, 'err');
	}
};

subtest 'a config\'s content is concealed, and what bosh says of a failure is revealed' => sub {
	my $r = against_bosh(sub { director->get_config('cloud', 'default') },
		json => '{"Tables":[{"Rows":[{"content":"password: marker-in-the-config"}]}]}');
	is_deeply(bosh_args(), [qw(config --type=cloud --name=default --json)], 'get_config reads the one config');
	is($r->{got}[0], 'password: marker-in-the-config', 'and gives its content');
	unlike($r->{log}, qr/marker-in-the-config/, 'which the trace does not hold');

	$r = against_bosh(sub { director->get_config('cloud', 'other', refresh => 1) }, rc => 1);
	revealed($r, 'err');
};

subtest 'an upload is handed the config, and both outcomes are concealed' => sub {
	put_file("$dir/cloud.yml", "azs: []\n");
	my $r = against_bosh(sub { director->upload_config_from_file("$dir/cloud.yml", 'cloud', 'fake') });
	is_deeply(bosh_args(), ['update-config', '--type=cloud', '--name=fake', "$dir/cloud.yml", '-n'], 'the config is uploaded');
	concealed($r, 'out');

	$r = against_bosh(sub { director->upload_config_from_file("$dir/cloud.yml", 'cloud', 'fake'); 1 }, rc => 2);
	like("$r->{error}", qr/Failed to upload fake configuration to 'exposure-test' BOSH director: bosh exited 2/,
		'a failure raises with the exit code');
	concealed($r, 'out');
	concealed($r, 'err');
	like($r->{error}->detail, qr/\Q$r->{err}\E/, 'and what bosh said is the error\'s detail');
	is($r->{error}->data_for('detail_exposure'), 'conceal', 'declared conceal');
};

# bosh is run under script(1) so that what it prints can be captured and
# logged, so the transcript of a command on the pseudo-terminal is in the
# trace, scrubbed as every entry is.  One part is kept out: a deploy run
# with --no-redact shows the manifest diff with its values, so its trace
# starts at the first task.
subtest 'a command on the pseudo-terminal has its transcript in the trace' => sub {
	my $r = against_bosh(sub { director->deploy('manifest.yml') });
	is_deeply(bosh_args(), [qw(deploy manifest.yml)], 'deploy runs bosh deploy');
	like($r->{got}[0], qr/\Q$r->{out}\E/, 'its caller is given the transcript');
	revealed($r, 'out');
	revealed($r, 'err');

	$r = against_bosh(sub { director->delete_deployment });
	is_deeply(bosh_args(), [qw(delete-deployment -d some-deployment)], 'delete_deployment runs bosh delete-deployment');
	revealed($r, 'out');

	$r = against_bosh(sub { director->run_errand('smoke') });
	is_deeply(bosh_args(), [qw(-n run-errand smoke)], 'run_errand runs the errand');
	revealed($r, 'out');

	$r = against_bosh(sub { director->cleanup(all => 1) });
	is_deeply(bosh_args(), [qw(clean-up --all)], 'cleanup runs bosh clean-up');
	revealed($r, 'out');
};

subtest 'an unredacted deploy is traced from its first task on' => sub {
	my $value = fake_secret('manifest-value');
	my $r = against_bosh(sub { director->deploy('manifest.yml', flags => ['--no-redact']) },
		json => "+     password: $value\nContinue? [yN]: y\n\nTask 12\nTask 12 | 12:00:00 | Updating instance web/0\nTask 12 done");
	is_deeply(bosh_args(), [qw(deploy --no-redact manifest.yml)], 'deploy passes --no-redact on');
	like($r->{got}[0], qr/\Q$value\E/, 'its caller is given the whole transcript');
	unlike($r->{log}, qr/\Q$value\E/, 'the trace holds no value from the manifest diff');
	like($r->{log}, qr/Task 12 \| 12:00:00 \| Updating instance web\/0/, 'and holds the task output');
	like($r->{log}, qr/Task 12 done/, 'to its end');
};

subtest 'create-env and delete-env have their transcript in the trace' => sub {
	my $proxy = Service::BOSH::CreateEnvProxy->new();
	for my $action (qw/create_env delete_env/) {
		my $r = against_bosh(sub { $proxy->$action('manifest.yml', state => "$dir/state.json") });
		is(bosh_args()->[0], $action =~ s/_/-/r, "$action runs bosh ".($action =~ s/_/-/r));
		revealed($r, 'out');
	}
};

subtest 'a command only its caller knows takes the caller\'s declaration' => sub {
	my $rows = '{"Tables":[{"Rows":[{"stdout":"marker-from-the-instance","exit_code":"0"}]}]}';
	my $r = against_bosh(sub { director->run_on_instance('cat /etc/hostname', target => 'api/0', output => 'reveal') }, json => $rows);
	like($r->{log}, qr/marker-from-the-instance/, 'declared reveal, the trace holds what the instance printed');

	$r = against_bosh(sub { director->run_on_instance('cat /var/vcap/jobs/x/config/secrets', target => 'api/0', output => 'conceal') }, json => $rows);
	unlike($r->{log}, qr/marker-from-the-instance/, 'declared conceal, it does not');
	unlike($r->{log}, qr{/var/vcap/jobs/x/config/secrets}, 'and the remote command is never traced, whatever is declared');
};

subtest 'the methods that take the place of commands built outside the service' => sub {
	my $r = against_bosh(sub { director->interpolate_vars("$dir/vars.yml") });
	is_deeply(bosh_args(), ['interpolate', '-l', "$dir/vars.yml", "$dir/vars.yml"], 'interpolate_vars interpolates a file against itself');
	like($r->{got}[0], qr/\Q$r->{out}\E/, 'and gives what bosh printed');
	concealed($r, 'out');
	concealed($r, 'err');
	$r = against_bosh(sub { director->interpolate_vars("$dir/vars.yml") }, rc => 1);
	like("$r->{error}", qr/Failed to interpolate BOSH variables: bosh exited 1/, 'a failure raises with the exit code');
	unlike("$r->{error}".$r->{log}, qr/\Q$r->{out}\E|\Q$r->{err}\E/, 'and neither the message nor the trace holds what bosh said');
	like(eval { $r->{error}->detail } // '', qr/\Q$r->{err}\E/, 'which is the error\'s detail');
	is(eval { $r->{error}->data_for('detail_exposure') }, 'conceal', 'declared conceal');

	$r = against_bosh(sub { director->manifest('lab-bosh') });
	is_deeply(bosh_args(), ['manifest'], 'manifest reads the deployed manifest');
	concealed($r, 'out');
	$r = against_bosh(sub { director->manifest('lab-bosh') }, rc => 1);
	revealed($r, 'err');

	$r = against_bosh(sub { director->api_get('/deployments/lab-bosh/variables') });
	is_deeply(bosh_args(), ['curl', '/deployments/lab-bosh/variables'], 'api_get asks the director\'s API');
	concealed($r, 'out');
	$r = against_bosh(sub { director->api_get('/deployments/lab-bosh/variables') }, rc => 1);
	revealed($r, 'err');

	$r = against_bosh(sub { director->vms }, json => $TABLE);
	is_deeply(bosh_args(), [qw(vms --json)], 'vms lists the instances');
	like($r->{log}, qr/"Content":"things"/, 'and the trace holds the listing');

	$r = against_bosh(sub { director->runtime_configs('dns') }, json => $TABLE);
	is_deeply(bosh_args(), [qw(configs --type=runtime --json --name=dns)], 'runtime_configs lists the runtime configs of a name');
	like($r->{log}, qr/"Content":"things"/, 'and the trace holds the listing');

	$r = against_bosh(sub { director->logs('--dir', '/tmp/logs') });
	is_deeply(bosh_args(), [qw(logs --dir /tmp/logs)], 'logs fetches the logs');
	revealed($r, 'out');

	$r = against_bosh(sub { director->passthrough('ssh', 'api/0') });
	is_deeply(bosh_args(), [qw(ssh api/0)], 'passthrough runs the operator\'s command');
	concealed($r, 'out');

	$r = against_bosh(sub { director->broadcast_ssh('api/0', 'cat', '/var/vcap/jobs/x/config/secrets') });
	is_deeply(bosh_args(), [qw(ssh api/0 -- cat /var/vcap/jobs/x/config/secrets)], 'broadcast_ssh runs a command on one instance');
	concealed($r, 'out');
	unlike($r->{log}, qr{/var/vcap/jobs/x/config/secrets}, 'whose words are not traced');
};

# A kit's hook can ask bosh for anything through read_json_from_bosh, so
# what comes back is concealed, and so is what bosh says when it fails.
subtest 'a kit\'s bosh query is concealed, and its failure keeps bosh\'s words out of the message' => sub {
	require Genesis::Hook;
	my $hook = bless({__bosh => director}, 'Genesis::Hook');
	my $r = against_bosh(sub { $hook->read_json_from_bosh('vms') }, json => '{"Tables":[{"Rows":[{"instance":"marker-row"}]}]}');
	is_deeply(bosh_args(), [qw(vms --json)], 'the command is run with --json');
	is_deeply($r->{got}[0], [{instance => 'marker-row'}], 'and its rows are given');
	unlike($r->{log}, qr/marker-row/, 'which the trace does not hold');

	$r = against_bosh(sub { $hook->read_json_from_bosh('vms') }, rc => 1);
	like("$r->{error}", qr/Failed to read JSON from BOSH command: bosh exited 1/, 'a failure raises with the exit code');
	unlike("$r->{error}".$r->{log}, qr/\Q$r->{err}\E/, 'and neither the message nor the trace holds what bosh said');
	like(eval { $r->{error}->detail } // '', qr/\Q$r->{err}\E/, 'which is the error\'s detail');
	is(eval { $r->{error}->data_for('detail_exposure') }, 'conceal', 'declared conceal');
};

done_testing;
