#!/usr/bin/env perl
# An environment's own files are merged without its kit, so an operator that
# reaches for something the kit supplies cannot resolve yet.  The adaptive
# merge finds each such operator by the path spruce names and defers it.
#
# These rows hold the shape that failed on a real environment: an inject
# under a key named `.`, which is the documented way to write one, whose
# target exists only once the kit is merged in.  spruce names that key as a
# path ending in two dots, and the merge could neither look it up nor step
# back from it.  Every merge here is run by the real spruce.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use TraceCapture;
use Test::More;
use File::Temp qw/tempdir/;

use Genesis;
use Genesis::Env::ManifestProvider;

my $dir = tempdir(CLEANUP => 1);

# Nothing below quotes spruce's own wording, which differs from one spruce to
# the next, and a traced line is matched across wherever it was wrapped.
$ENV{NOCOLOR} = 1;

package FakeEnv {
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub notify { }
	sub path { my ($s, $p) = @_; defined($p) ? "$s->{root}/$p" : $s->{root} }
	sub workpath { my ($s, $p) = @_; defined($p) ? "$s->{root}/work/$p" : "$s->{root}/work" }
	sub name { 'fake-env' }
	sub type { 'fake' }
	sub secrets_base { '/secret/fake/env/' }
	sub _refuse_operator_call_form { }
}

package main;

mkdir "$dir/work";
my $provider = bless({env => FakeEnv->new(root => $dir)}, 'Genesis::Env::ManifestProvider');

my $INJECT = '(( inject instance_groups.bosh.properties.blobstore ))';
my $GRAB   = '(( grab instance_groups.bosh.properties.env ))';

# An environment file that overrides one job of the kit's instance group and
# reaches for two things only the kit's own manifest holds.
sub env_file {
	my ($name, $key) = @_;
	put_file("$dir/$name.yml", 0644, <<"YAML");
---
instance_groups:
- name: bosh
  jobs:
  - name: openstack_cpi
    properties:
      blobstore:
        $key: $INJECT
      env: $GRAB
params:
  region: us-east-2
YAML
	return "$dir/$name.yml";
}

sub merged {
	my ($file) = @_;
	my ($out, $error);
	eval { $out = $provider->_adaptive_merge({output => 'conceal'}, $file); 1 } or $error = $@;
	return (defined($out) ? load_yaml($out) : undef, $error);
}

sub properties { (((($_[0] || {})->{instance_groups} || [])->[0]{jobs} || [])->[0] || {})->{properties} || {} }

subtest 'an inject under a key named dot is deferred' => sub {
	my ($data, $error) = merged(env_file('dot', '.'));
	ok(!$error, 'the merge succeeds') or diag("$error");
	is(properties($data)->{blobstore}{'.'}, $INJECT, 'the inject is left as it was written, for the merge that has the kit');
	is(properties($data)->{env}, $GRAB, 'and so is the grab beside it');
	is($data->{params}{region}, 'us-east-2', 'what could be resolved is');
};

subtest 'under an ordinary key it is deferred as it always was' => sub {
	my ($data, $error) = merged(env_file('plain', '_'));
	ok(!$error, 'the merge succeeds') or diag("$error");
	is(properties($data)->{blobstore}{'_'}, $INJECT, 'the inject is left as it was written');
	is(properties($data)->{env}, $GRAB, 'and so is the grab');
};

subtest 'a key whose name holds dots is found as it is written' => sub {
	my ($data, $error) = merged(env_file('dotted', 'from.the.kit'));
	ok(!$error, 'the merge succeeds') or diag("$error");
	is(properties($data)->{blobstore}{'from.the.kit'}, $INJECT, 'the inject is left as it was written');
};

# The merge can still meet an error it cannot place, and it has two ways of
# ending there.  Either one must say what spruce said: as the error's detail,
# which the terminal shows and a log file does not, since spruce can quote a
# resolved value.

# The first: no path leads to the operator.  With the dot key found, nothing
# simple reaches this, so the lookup is made to find nothing.
subtest 'where no path leads to the operator, the error says what spruce said' => sub {
	my $file = env_file('unplaced', '.');
	no warnings qw/redefine once/;
	local *Genesis::Env::ManifestProvider::_spruce_path_value = sub { undef };

	my ($data, $error, $log);
	$log = capture_trace { ($data, $error) = merged($file) };
	ok($error, 'the merge fails');
	ok(ref($error) && $error->can('detail'), 'with an error that carries detail') or return diag("$error");

	my $said = "$error";
	unlike($said, qr/unchecked path/, 'the message hides no path behind a placeholder');
	unlike($said, qr/most likely a bug in Genesis/, 'and does not call it a bug in Genesis');
	like($said, qr/could not be found in the environment's files/i,
		'it says the operator could not be found to defer');
	like($error->detail, qr/\$\.instance_groups\.bosh\.jobs\.openstack_cpi\.properties\.blobstore\.\.: .*instance_groups\.bosh\.properties/,
		'and what spruce said, path and reason, is the error\'s detail');
	is($error->data_for('detail_exposure'), 'conceal', 'kept from log files');
	like($log, qr/backtracing\s+<unchecked\s+path:\d+\s+bytes>/, 'the trace still withholds the path');

	local $ENV{GENESIS_TRACE_SECRETS} = 1;
	$log = capture_trace { ($data, $error) = merged($file) };
	like($log, qr/backtracing\s+instance_groups\.bosh\.jobs\.openstack_cpi\.properties\.blobstore\.\./,
		'unless secrets are traced on purpose, when it names the path it was looking for');
};

# The second: an operator the merge found and could not defer, or an error
# line it could not read, is still failing after its last try.  spruce's line
# is read up to its first colon, so a key holding one is such a line.
subtest 'where the merge still fails after its last try, the error says what spruce said' => sub {
	put_file("$dir/colon.yml", 0644, "---\n\"a:b\": (( grab nowhere.at.all ))\n");

	my ($data, $error) = merged("$dir/colon.yml");
	ok($error, 'the merge fails');
	ok(ref($error) && $error->can('detail'), 'with an error that carries detail') or return diag("$error");
	like("$error", qr/Could not merge fake-env environment files: spruce exited 2/, 'it says the merge failed and how spruce ended');
	like($error->detail, qr/\$\.a:b: .*nowhere/,
		'and what spruce said, path and reason, is the error\'s detail');
	is($error->data_for('detail_exposure'), 'conceal', 'kept from log files');
};

done_testing;
