#!perl
use strict;
use warnings;
use Test::More;

# Get all .pm files and convert to module names
my @modules;
for my $file (glob('lib/*.pm lib/*/*.pm lib/*/*/*.pm lib/*/*/*/*.pm')) {
	my $module = $file;
	$module =~ s|^lib/||;
	$module =~ s|\.pm$||;
	$module =~ s|/|::|g;
	push @modules, $module;
}

plan tests => scalar(@modules) + 1;

# A module that loads can still warn as it is compiled, a variable declared
# twice in one scope for one.  The warning is then printed by every command
# that loads the module, and the first to notice is whichever test far down
# the suite expects a command to say nothing on standard error.
my %warned;
for my $module (sort @modules) {
	local $SIG{__WARN__} = sub {push @{$warned{$module}}, $_[0]};
	use_ok($module) or BAIL_OUT("Cannot load $module - aborting further tests");
}

is(scalar(keys %warned), 0, 'no module warns as it is compiled')
	or diag(map {my $m = $_; map {"$m: $_"} @{$warned{$m}}} sort keys %warned);

done_testing();
# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
