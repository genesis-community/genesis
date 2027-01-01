#!/usr/bin/env perl
# with_article() puts "a" or "an" before a noun, or nothing, and type_name()
# names the kind of value a message is about, so a message reads "got an
# array", "got a string" and "got nothing" without each caller choosing.
#
# The article follows the first sound, which the first letter only usually
# gives.  The rows are the cases the letter gets wrong, and who decides each:
# the lexicon, the rule for a word read letter by letter, or the vowel rule.
# A kit adds to the lexicon through register_articles(), which kit.yml's
# `lexicon` key feeds, so a word Genesis does not know needs no new Genesis.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;

use Test::More;

use Genesis;

sub says {
	my ($rows, $why) = @_;
	is(with_article($_->[0]), $_->[1], "$_->[1] ($why)") for @$rows;
}

subtest 'the vowel rule' => sub {
	says([
		['array',               'an array'],
		['string',              'a string'],
		['hash',                'a hash'],
		['environment',         'an environment'],
		['kit',                 'a kit'],
		['unimportant change',  'an unimportant change'],
		['onerous step',        'an onerous step'],
		['Ubuntu stemcell',     'an Ubuntu stemcell'],
	], 'by its first letter');
};

subtest 'the lexicon, for a first letter that misleads' => sub {
	says([
		['union',                'a union'],
		['unit',                 'a unit'],
		['unique name',          'a unique name'],
		['user',                 'a user'],
		['usage line',           'a usage line'],
		['utility',              'a utility'],
		['one',                  'a one'],
		['European region',      'a European region'],
	], 'a vowel letter said as a consonant');
	says([
		['hour',                 'an hour'],
		['honour',               'an honour'],
		['honor',                'an honor'],
		['honest answer',        'an honest answer'],
		['heir',                 'an heir'],
	], 'a silent h');
};

subtest 'a compound is judged by its first word' => sub {
	says([
		['user-provided secret', 'a user-provided secret'],
		['one-off deploy',       'a one-off deploy'],
		['hour-long task',       'an hour-long task'],
		['unit_test',            'a unit_test'],
		['array/of/things',      'an array/of/things'],
		['honest-to-goodness fix', 'an honest-to-goodness fix'],
	], 'split at the first character that is not a letter or digit');
};

subtest 'a word read letter by letter' => sub {
	says([
		['RSA key',              'an RSA key'],
		['SSH key',              'an SSH key'],
		['X509 certificate',     'an X509 certificate'],
		['HTTP proxy',           'an HTTP proxy'],
		['FQDN',                 'an FQDN'],
		['LDAP group',           'an LDAP group'],
		['MFA prompt',           'an MFA prompt'],
		['NFS mount',            'an NFS mount'],
		['TLS listener',         'a TLS listener'],
		['CPI config',           'a CPI config'],
		['DNS name',             'a DNS name'],
		['VM type',              'a VM type'],
		['UUID',                 'a UUID'],
		['URL',                  'a URL'],
		['UAA client',           'a UAA client'],
		['YAML file',            'a YAML file'],
		['JSON document',        'a JSON document'],
	], 'in capitals, by the name of its first letter');
	says([
		['rsa key',              'an rsa key'],
		['ssh key',              'an ssh key'],
		['x509 certificate',     'an x509 certificate'],
		['http proxy',           'an http proxy'],
		['s3 bucket',            'an s3 bucket'],
		['uuid',                 'a uuid'],
		['url',                  'a url'],
	], 'in lower case, where Genesis knows it is read that way');
	says([
		['rest call',            'a rest call'],
		['secret',               'a secret'],
		['manifest',             'a manifest'],
	], 'a lower-case word Genesis does not know as one is a word');
};

subtest 'the lexicon overrides the letter rule' => sub {
	says([
		['NATS bus',             'a NATS bus'],
		['nats bus',             'a nats bus'],
		['SQL database',         'a SQL database'],
		['NIC group',            'a NIC group'],
		['MAC address',          'a MAC address'],
		['SAML login',           'a SAML login'],
		['SAN',                  'a SAN'],
		['SHA',                  'a SHA'],
	], 'capitals that are said as a word');
};

subtest 'no article at all' => sub {
	says([
		['nothing',              'nothing'],
		['null',                 'null'],
		['none',                 'none'],
		['undef',                'undef'],
	], 'a word that stands for the absence of a thing');
	says([
		['3 nodes',              '3 nodes'],
		['10.0.0.1',             '10.0.0.1'],
	], 'a number speaks for itself');
	is(with_article(''), '', 'the empty string is left empty');
	is(with_article(undef), '', 'and so is nothing at all');
};

# Quoting a word makes it a name or a literal, which is said as it is: "got
# 'net0'", where the bare word is a kind of thing, "got a net0".  The same
# goes for any noun that is marked up, which begins with the mark.
subtest 'a quoted or marked word takes no article' => sub {
	says([
		[q{'net0'},              q{'net0'}],
		[q{"staging"},           q{"staging"}],
		[q{'array'},             q{'array'}],
		[q{"user-provided"},     q{"user-provided"}],
		[q{`kit.yml`},           q{`kit.yml`}],
		[q{'RSA' key},           q{'RSA' key}],
	], 'a quoted word is a name, not a kind of thing');
	says([
		['<missing>',            '<missing>'],
		['#C{array}',            '#C{array}'],
		['(unknown)',            '(unknown)'],
		['[redacted]',           '[redacted]'],
		['/secret/path',         '/secret/path'],
	], 'and so is one in brackets or colour markup, or a path');
	is(with_article('array'), 'an array', 'where the bare word still takes one');
	is(with_article("user's choice"), "a user's choice", 'and an apostrophe inside a word quotes nothing');
};

subtest 'a word with a number in it keeps its article' => sub {
	says([
		['net0',                 'a net0'],
		['eth0 device',          'an eth0 device'],
	], 'until it is listed as taking none');
};

subtest 'register_articles() adds to the lexicon' => sub {
	is(with_article('widget'), 'a widget', 'before: the vowel rule');
	is(with_article('gnat'),   'a gnat',   'before: the vowel rule');
	is(with_article('net9'),   'a net9',   'before: an article');
	is(with_article('qrs key'), 'a qrs key', 'before: a word');

	my @rejected = register_articles(
		an      => ['widget', 'Herb'],
		a       => ['eunuch'],
		none    => ['net9'],
		letters => ['xrs', 'qrs'],
	);
	is_deeply(\@rejected, [], 'every entry is taken');

	is(with_article('widget'),      'an widget',      'an entry decides, right or wrong: the kit knows its word');
	is(with_article('herb garden'), 'an herb garden', 'an entry is matched without regard to case');
	is(with_article('Eunuch'),      'a Eunuch',       'and so is the noun');
	is(with_article('net9'),        'net9',           'none takes the article away');
	is(with_article('xrs key'),     'an xrs key',     'a lower-case word is read letter by letter once listed');
	is(with_article('qrs key'),     'a qrs key',      'by the name of its own first letter');

	register_articles(a => ['xrs']);
	is(with_article('xrs key'), 'a xrs key', 'the lexicon overrides a listed letter word too');
	register_articles(an => ['nats']);
	is(with_article('NATS bus'), 'an NATS bus', 'and a later entry replaces an earlier one');
	register_articles(a => ['nats']);
};

subtest 'register_articles() reports what it cannot take' => sub {
	my @rejected = register_articles(
		the  => ['word'],
		an   => ['two words', '', undef, {}, 'fine'],
		a    => 'lonely',
		none => ['also-fine'],
	);
	is(scalar(@rejected), 6, 'six entries are refused') or diag(explain(\@rejected));
	like(join("\n", @rejected), qr/the/, 'an unknown kind is named');
	like(join("\n", @rejected), qr/two words/, 'and so is an entry of more than one word');
	is(with_article('fine'), 'an fine', 'the good entries beside them are taken');
	is(with_article('lonely planet'), 'a lonely planet', 'a single word stands for a list of one');
	is(with_article('also-fine'), 'an also-fine',
		'an entry is one word, so a compound given as taking none is refused and keeps its article');
};

subtest 'type_name() names the kind of value' => sub {
	is(type_name(undef),       'nothing',     'nothing at all');
	is(type_name('text'),      'string',      'a plain value');
	is(type_name(42),          'string',      'a number is a plain value too');
	is(type_name(''),          'string',      'and so is the empty string');
	is(type_name([]),          'array',       'an array reference');
	is(type_name({}),          'hash',        'a hash reference');
	is(type_name(sub {1}),     'code',        'a code reference');
	is(type_name(\'text'),     'scalar',      'a reference to a plain value');
	is(type_name(bless({}, 'Some::Class')), 'hash object',  'an object, by what it is made of');
	is(type_name(bless([], 'Some::Class')), 'array object', 'whatever its class');

	is(with_article(type_name($_->[0])), $_->[1], "together: $_->[1]") for (
		[undef,  'nothing'],
		['text', 'a string'],
		[[],     'an array'],
		[{},     'a hash'],
		[bless({}, 'Some::Class'), 'a hash object'],
	);
};

done_testing;
