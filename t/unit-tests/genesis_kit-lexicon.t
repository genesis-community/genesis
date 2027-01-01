#!/usr/bin/env perl
# A kit teaches Genesis the words its messages need an article for, with
# kit.yml's lexicon key, so a word Genesis does not know needs no new Genesis:
#
#   lexicon:
#     a:       [nats]       # said as a word, where its letters say "an"
#     an:      [herb]
#     none:    [net0]       # takes no article
#     letters: [xds]        # read letter by letter, though in lower case
#
# The kit's words are registered when its metadata is read.  A kit that is
# already in use is never stopped for an entry Genesis cannot take: the entry
# is left out, and said at debug.  compile-kit is what refuses it.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Test::More;

use Genesis;
use_ok 'Genesis::Kit';

# A kit with the metadata it is given, and no files behind it.
package TestKit {
	our @ISA = ('Genesis::Kit');
	sub new {my ($class, %o) = @_; bless {%o}, $class}
	sub name {$_[0]{name} // 'test'}
	sub id {$_[0]{id} // 'test/1.0.0'}
}
package main;

# What was said at debug while the code ran.
sub debugged {
	my ($code) = @_;
	my @said;
	no warnings 'redefine';
	local *Genesis::Kit::debug = sub {push @said, sprintf(shift, @_)};
	$code->();
	return join("\n", @said);
}

subtest 'a kit\'s words are registered' => sub {
	is(with_article('gizmo0'),    'a gizmo0',    'before: an article');
	is(with_article('xds server'), 'a xds server', 'before: a word');
	is(with_article('Oneview'),   'an Oneview',  'before: the vowel rule');

	my @rejected = TestKit->new->_register_lexicon({
		a => ['oneview'], none => ['gizmo0'], letters => ['xds'], an => 'herbarium',
	});
	is_deeply(\@rejected, [], 'none is refused');
	is(with_article('Oneview appliance'), 'a Oneview appliance', 'a');
	is(with_article('gizmo0'),            'gizmo0',              'none');
	is(with_article('xds server'),        'an xds server',       'letters');
	is(with_article('herbarium'),         'an herbarium',        'an, given as a single word');
};

subtest 'a kit with no lexicon registers nothing' => sub {
	is_deeply([TestKit->new->_register_lexicon(undef)], [], 'no key');
	is_deeply([TestKit->new->_register_lexicon({})], [], 'an empty map');
};

subtest 'what cannot be taken is left out, and said at debug' => sub {
	my @rejected;
	my $said = debugged(sub {
		@rejected = TestKit->new(name => 'shaky')->_register_lexicon({
			an => ['fjord', 'two words'], the => ['word'],
		});
	});
	is(scalar(@rejected), 2, 'two entries are refused');
	is(with_article('fjord'), 'an fjord', 'the good entry beside them is taken');
	like($said, qr/shaky/, 'the kit is named');
	like($said, qr/two words/, 'with the entry');
	like($said, qr/the/, 'and the unknown kind');

	$said = debugged(sub {@rejected = TestKit->new(name => 'shaky')->_register_lexicon(['a', 'list'])});
	is(scalar(@rejected), 1, 'a lexicon that is not a map is refused whole');
	like($said, qr/shaky.*lexicon.*map/s, 'and said so');
};

done_testing;
