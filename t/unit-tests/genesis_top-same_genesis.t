#!/usr/bin/env perl
# Whether the Genesis embedded on a branch is the Genesis that is running
# (D206).  A deployed-state command is handed to the embedded copy unless it
# is the same one, so the answer has to be cheap and has to be right for two
# builds that share a version label.
#
# A packed Genesis says what it is on a line the pack writes near its top:
#
#   # Genesis <label> (<commit>[+]) build <stamp>
#
# with a + after the commit where the tree it was packed from was dirty.
#
#   - a different label is a different Genesis
#   - label, commit and stamp equal, and neither dirty, is the same one
#   - label equal, but dirty or a different stamp, is settled by the SHA-1
#     of the two files
#
# A file with no such line, as a script copied out of a checkout is, has no
# label, and two of those are settled by their SHA-1 as well.
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;

use Test::More;
use Digest::SHA ();

use Genesis qw/mkfile_or_fail/;
use Genesis::Top;

my $dir = workdir('same-genesis');

sub packed {
	my ($name, $line, $payload) = @_;
	my $path = "$dir/$name";
	mkfile_or_fail($path, 0755,
		"#!/usr/bin/perl\n\n".(defined $line ? "# Genesis $line\n\n" : '').
		"print qq{stub\\n};\n__DATA__\nchecksum\n".($payload // 'payload')."\n");
	return $path;
}

subtest 'the identity is read off the line the pack writes' => sub {
	my $clean = Genesis::Top::genesis_file_identity(
		packed('clean', '3.2.0-rc.29+pipeline.687d39ec (687d39ecb2) build 20261118.192124'));
	is($clean->{label},  '3.2.0-rc.29+pipeline.687d39ec', 'the label');
	is($clean->{commit}, '687d39ecb2', 'the commit');
	is($clean->{stamp},  '20261118.192124', 'the build stamp');
	ok(!$clean->{dirty}, 'and it is not dirty');
	is($clean->{sha1}, Digest::SHA->new(1)->addfile("$dir/clean")->hexdigest,
		'with the SHA-1 of the file');

	my $dirty = Genesis::Top::genesis_file_identity(
		packed('dirty', '3.2.0 (687d39ecb2+) build 20261118.192124'));
	ok($dirty->{dirty}, 'a + after the commit is a dirty build');
	is($dirty->{commit}, '687d39ecb2', 'and is no part of the commit');

	my $bare = Genesis::Top::genesis_file_identity(packed('bare', undef));
	is($bare->{label}, undef, 'a file with no such line has no label');
	ok($bare->{sha1}, 'and still has its SHA-1');

	is(Genesis::Top::genesis_file_identity("$dir/absent"), undef,
		'a file that is not there has no identity');

	# The line counts only where the pack puts it, ahead of the code.
	mkfile_or_fail("$dir/late", 0755, "#!/usr/bin/perl\n".("print 1;\n" x 200).
		"# Genesis 9.9.9 (abcdef1234) build 20260101.000000\n");
	is(Genesis::Top::genesis_file_identity("$dir/late")->{label}, undef,
		'a line further down the file is not the identity');
};

# A copy that is in a commit and not on disk is known only by its content,
# so the label is read off that, by the same line.
subtest 'the label is read off a copy\'s content, where there is no file' => sub {
	my $label = sub {Genesis::Top::embedded_label(Genesis::slurp(packed(@_)))};

	is($label->('c-clean', '3.2.0-rc20261205230359 (687d39ecb2) build 20261206.030828'),
		'3.2.0-rc20261205230359', 'the label of a copy as pack writes it');
	is($label->('c-dirty', '3.2.0 (687d39ecb2+) build 20261118.192124'), '3.2.0',
		'the label of a dirty build, which is the same line with a +');
	is($label->('c-bare', undef), undef, 'none where the copy has no such line');
	is(Genesis::Top::embedded_label(undef), undef, 'none where there is no copy');
	is(Genesis::Top::embedded_label(''), undef, 'none for an empty one');
	is(Genesis::Top::embedded_label(Genesis::slurp("$dir/late")), undef,
		'and a line further down the content is not the label');
	is(Genesis::Top::embedded_label("#!/bin/sh\n\n# Genesis 3.2.1 (0123456789) build 20261206.000000"),
		'3.2.1', 'the line need not end the content, nor be followed by a newline');

	my $file = packed('c-same', '3.2.0-rc.29 (687d39ecb2) build 20261118.192124');
	is(Genesis::Top::embedded_label(Genesis::slurp($file)),
		Genesis::Top::genesis_file_identity($file)->{label},
		'it is the label the file itself is known by');
};

subtest 'the same Genesis, and a different one' => sub {
	my %a = (label => '3.2.0', commit => 'aaaaaaaaaa', stamp => '20261118.192124', sha1 => 'one');

	my @rows = (
		['everything equal and clean, whatever the SHA-1',
			{%a}, {%a, sha1 => 'two'}, 1],
		['a different label',
			{%a}, {%a, label => '3.2.1'}, 0],
		['a different label with the same SHA-1 claimed',
			{%a}, {%a, label => '3.2.1', sha1 => 'one'}, 0],
		['the same label, a different stamp, a different file',
			{%a}, {%a, stamp => '20261119.000000', sha1 => 'two'}, 0],
		['the same label, a different stamp, the same file',
			{%a}, {%a, stamp => '20261119.000000'}, 1],
		['the same label, a different commit, a different file',
			{%a}, {%a, commit => 'bbbbbbbbbb', sha1 => 'two'}, 0],
		['one of them dirty, a different file',
			{%a, dirty => 1}, {%a, sha1 => 'two'}, 0],
		['both dirty, the same file',
			{%a, dirty => 1}, {%a, dirty => 1}, 1],
		['both dirty, a different file',
			{%a, dirty => 1}, {%a, dirty => 1, sha1 => 'two'}, 0],
		['neither has a label, the same file',
			{sha1 => 'one'}, {sha1 => 'one'}, 1],
		['neither has a label, a different file',
			{sha1 => 'one'}, {sha1 => 'two'}, 0],
		['one has a label and the other none',
			{%a}, {sha1 => 'one'}, 0],
		['nothing to compare a file with',
			{%a}, undef, 0],
		['no SHA-1 on either side of a dirty pair',
			{%a, dirty => 1, sha1 => undef}, {%a, dirty => 1, sha1 => undef}, 0],
	);
	for my $row (@rows) {
		my ($name, $one, $other, $want) = @$row;
		is(Genesis::Top::same_genesis($one, $other) ? 1 : 0, $want, $name);
		is(Genesis::Top::same_genesis($other, $one) ? 1 : 0, $want, "$name, the other way round");
	}
};

done_testing;
