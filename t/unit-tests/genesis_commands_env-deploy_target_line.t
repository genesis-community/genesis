#!/usr/bin/env perl
# The deploy preamble names what is being deployed to: the environment's
# IaaS, and its scale where it has one.  Neither is always known.  An
# environment that names no IaaS of its own takes it from its BOSH
# director's exodus, and a director last deployed before Genesis recorded
# an IaaS there has none to give; a kit that requires neither then leaves
# both empty.  The preamble once printed the line regardless, as
# "targeting  IaaS" with nothing in it.  With nothing to name, the line is
# left out.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;
use Test::More;

use_ok 'Genesis::Commands::Env';

*target_line = \&Genesis::Commands::Env::_format_deploy_target;

sub plain { Genesis::Term::decolorize(Genesis::Term::csprintf('%s', $_[0] // '')) }

is(plain(target_line('dev', 'aws')), '  - to a dev-scale aws IaaS target',
	'a scale and an IaaS are both named');

is(plain(target_line('', 'aws')), '  - targeting aws IaaS',
	'an IaaS alone is named as the target');

is(plain(target_line('dev', '')), '  - at dev scale',
	'a scale alone is named without an empty IaaS beside it');

for my $nothing (['', ''], [undef, undef], ['', undef], [undef, '']) {
	is(target_line(@$nothing), undef, 'with neither, there is no line at all');
}

done_testing;
