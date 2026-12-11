#!/usr/bin/env perl
# A deployment record's YAML artifact, read for pending-changes, is one value
# wherever it is read.
#
# The reader returned load_yaml's answer, which in list context is the
# document, spruce's exit code and its error.  The BOSH variables comparison
# reads the deployed variables, and their redacted copy, inside the argument
# list it hands on, so each put three values where one belonged: the branch's
# variables arrived as the exit code, 0, and the diff refused it as no
# document at all ("second argument hashref must contain a 'file', 'object',
# or 'content' key").  No row compared a record's variables, so none saw it.
use strict;
use warnings;
use utf8;

use lib 't';
use lib 'lib';
use helper;
use Test::More;

use Genesis;
provide_rc();
use_ok 'Genesis::Env::PendingChanges';

$ENV{NOCOLOR} = 1;
$ENV{GENESIS_OUTPUT_COLUMNS} = 120;

# A record holding the artifacts it is given, as YAML text.
package FakeRecord {
	sub new {my ($c, %a) = @_; bless {%a}, $c}
	sub has_artifact {exists $_[0]{artifacts}{$_[1]}}
	sub artifact {$_[0]{artifacts}{$_[1]}}
	sub lookup {$_[0]{type}}
}
package main;

my $record = FakeRecord->new(type => 'unredacted', artifacts => {
	vars          => "---\nadmin_password: SEKRIT-old\nport: 1\n",
	redacted_vars => "---\nadmin_password: REDACTED\nport: 1\n",
});

subtest 'each reader gives one value in list context' => sub {
	my @got = Genesis::Env::PendingChanges::_yaml_artifact($record, 'vars');
	is(scalar(@got), 1, 'the artifact reader') or diag explain \@got;
	is_deeply($got[0], {admin_password => 'SEKRIT-old', port => 1}, 'and that one is the document');

	my $pc = Genesis::Env::PendingChanges->new(bless({}, 'FakeEnv'), redact => 1);
	@got = $pc->_deployed_redacted($record, 'redacted_vars');
	is(scalar(@got), 1, 'the redacted copy\'s reader') or diag explain \@got;
	is_deeply($got[0], {admin_password => 'REDACTED', port => 1}, 'and that one is the copy');
};

# The call as the report makes it, reading both inside the argument list.
subtest 'the BOSH variables comparison, as the report makes it' => sub {
	my $pc = Genesis::Env::PendingChanges->new(bless({}, 'FakeEnv'), redact => 1);
	my $vars = {admin_password => 'SEKRIT-new', port => 2};
	my $said = '';
	no warnings 'redefine';
	local *Genesis::Env::PendingChanges::_say = sub {my $s = shift; $said .= sprintf(shift, @_)."\n"};
	my $ok = eval {
		$pc->_compare('the last deployed BOSH variables', Genesis::Env::PendingChanges::_yaml_artifact($record, 'vars'),
			$vars, 'exodus', 'branch', 'no deployed BOSH variables are recorded',
			$pc->_deployed_redacted($record, 'redacted_vars'),
			{admin_password => 'REDACTED', port => 2});
		1;
	};
	ok($ok, 'compares without failing') or diag $@;
	like($said, qr/port/, 'showing what changed') or diag $said;
	unlike($said, qr/SEKRIT/, 'and no vault value') or diag $said;
};

done_testing;
