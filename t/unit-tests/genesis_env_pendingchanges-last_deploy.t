#!/usr/bin/env perl
# pending-changes compares the branch with the last deploy that exodus's base
# data names (D231), wherever that deploy's files are: its record, the
# .genesis/manifests copies from the working tree or control, or exodus's own
# manifest.  An environment last deployed under the repository store is not
# a first deploy, and a deployed side with no redacted copy is masked where
# it changes, with the reason, never wholesale as if every value were a
# secret.  The environment is stubbed.
use strict;
use warnings;
use utf8;

use lib 't';
use lib 'lib';
use helper;
use Test::More;
use MIME::Base64 qw/encode_base64/;
use IO::Compress::Gzip qw/gzip/;

use Genesis;
provide_rc();
use_ok 'Genesis::Env::PendingChanges';

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 120;

package FakeRecord {
	sub new {my ($c, %a) = @_; bless {%a}, $c}
	sub has_artifact {exists $_[0]{artifacts}{$_[1]}}
	sub artifact {$_[0]{artifacts}{$_[1]}}
	sub lookup {$_[0]{type}}
}

package FakeEnv {
	sub new {my ($c, %a) = @_; bless {%a}, $c}
	sub with_vault {$_[0]}
	sub name {'lab'}
	sub use_create_env {1}
	sub prunable_keys {qw/meta params genesis kit exodus/}
	sub exodus_lookup {$_[0]{exodus}{$_[1]} // $_[2]}
	sub last_deploy {
		my ($self) = @_;
		return $self->{last} if $self->{last};
		return wantarray ? (undef, 'exodus records no dated deploy for lab') : undef;
	}
	sub deployments {FakeManager->new(latest => $_[0]{latest})}
}
package FakeManager {
	sub new {my ($c, %a) = @_; bless {%a}, $c}
	sub latest_successful {$_[0]{latest}}
}
package main;

# A deploy's redacted copy, as a deploy writes it: unpruned, vault values REDACTED.
my $COPY = "---\ngenesis:\n  env: lab\nmeta:\n  x: 1\nname: lab\n"
         . "instance_groups:\n- name: api\n  jobs:\n  - name: api\n    properties:\n      password: REDACTED\n      port: 1\n";

sub pc {
	my (%env) = @_;
	return Genesis::Env::PendingChanges->new(FakeEnv->new(%env), redact => 1);
}

subtest "the deployed side is the record's, when a record started at dated" => sub {
	plan tests => 3;
	my $record = FakeRecord->new(type => 'unredacted', artifacts => {
		manifest => "---\nname: lab\n", redacted => "---\nname: lab\n",
	});
	my $pc = pc(last => {source => 'record', record => $record, dated => 'then'});
	is($pc->_record, $record, 'the record exodus names');
	my $d = $pc->_deployed;
	is_deeply($d->{manifest}, {name => 'lab'}, 'its manifest');
	is_deeply($d->{redacted}, {name => 'lab'}, 'with its redacted copy');
};

subtest 'with no dated deploy in exodus, the newest successful record, as before' => sub {
	plan tests => 1;
	my $record = FakeRecord->new(type => 'unredacted', artifacts => {manifest => "---\nname: lab\n"});
	is(pc(latest => $record)->_record, $record, 'the newest record');
};

subtest "the repository's copies are the deployed side, read as redacted" => sub {
	plan tests => 5;
	my $pc = pc(last => {source => 'repository', where => 'origin/control at 1234567890', dated => 'then',
		copies => {manifest => $COPY, vars => "---\nadmin_password: REDACTED\nport: 1\n"}});
	is($pc->_record, undef, 'there is no record');
	my $d = $pc->_deployed;
	ok(!exists $d->{manifest}{genesis} && !exists $d->{manifest}{meta}, 'the copy is pruned, as the branch side is');
	is($d->{redacted}, 'itself', 'and is its own redacted copy');
	is_deeply($d->{vars}, {admin_password => 'REDACTED', port => 1}, 'the vars copy too');
	like($d->{label}, qr{origin/control}, 'and the report says where it came from');
};

subtest "a redacted copy marks its own vault values" => sub {
	plan tests => 2;
	my $doc = {a => {password => 'REDACTED', port => 1}};
	is_deeply(Genesis::Env::PendingChanges::_secret_paths($doc, 'itself'), [[qw/a password/]],
		'the value that says REDACTED');
	my $pc = pc();
	my ($diff, $why) = $pc->_diff($doc, {a => {password => 'SEKRIT-new', port => 2}}, 'exodus', 'branch',
		old => 'itself', new => {a => {password => 'REDACTED', port => 2}});
	$diff = ($diff // '') =~ s/\e\[[0-9;]*m//gr;
	ok($diff =~ /port/ && $diff !~ /SEKRIT/ && !defined $why, 'only the vault value is masked') or diag $diff;
};

subtest "exodus's own manifest is the deployed side where it is the last deploy's" => sub {
	plan tests => 3;
	gzip(\$COPY => \my $gz) or die;
	my $pc = pc(last => {source => 'exodus', dated => 'then'},
		exodus => {manifest => encode_base64($gz), manifest_type => 'redacted'});
	my $d = $pc->_deployed;
	is($d->{manifest}{name}, 'lab', 'decoded');
	ok(!exists $d->{manifest}{genesis}, 'and pruned');
	is($d->{redacted}, 'itself', 'a redacted one is its own redacted copy');
};

subtest "an unredacted manifest in exodus has no redacted copy" => sub {
	plan tests => 1;
	my $plain = "---\nname: lab\n";
	gzip(\$plain => \my $gz) or die;
	my $d = pc(last => {source => 'exodus', dated => 'then'},
		exodus => {manifest => encode_base64($gz), manifest_type => 'unredacted'})->_deployed;
	is($d->{redacted}, undef, 'so every value that changes is masked');
};

subtest 'the summary does not call a deployed environment undeployed' => sub {
	plan tests => 3;
	my $summary = sub {
		my $pc = pc(@_);
		no warnings 'redefine';
		local *Genesis::Env::PendingChanges::_changes = sub {''};
		local *Genesis::Env::PendingChanges::blocked  = sub {0};
		$pc->_record;
		return join(' ', $pc->_summary({commits => [], stat => [], branch => 'lab'}));
	};
	like($summary->(last => {source => 'repository', where => 'origin/control at 1234567890', dated => '2026-03-04 05:06:07 +0000', copies => {}}),
		qr{last deploy, at 2026-03-04 05:06:07 \+0000, kept no deployment record.*origin/control}, 'one read from the copies');
	like($summary->(last => {source => 'none', dated => '2026-03-04 05:06:07 +0000', looked => []}),
		qr/left no files Genesis can find/, 'one whose files are nowhere');
	like($summary->(), qr/lab has never been deployed/, 'and one exodus knows nothing of, as before');
};

subtest 'no record gives no redacted copy, not an empty one' => sub {
	plan tests => 2;
	is(pc()->_deployed_redacted(undef, 'redacted'), undef, 'undef, so the diff masks what changes and says why');
	my $d = pc(last => {source => 'none', dated => 'then', looked => ['nowhere']})->_deployed;
	ok(!defined $d->{manifest}, 'and nothing deployed is made up');
};

done_testing;
