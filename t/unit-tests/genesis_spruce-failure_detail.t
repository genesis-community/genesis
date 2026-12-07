#!/usr/bin/env perl
# When spruce cannot merge, what it printed is the one thing that says why:
# each line names a path and what at that path could not be resolved.  The
# message Genesis writes keeps to what is safe in a log file: the kind of
# failure, and the paths as far as they can be checked, with a key shown as
# <key> and a list item by its index.  That is not enough to act on, so what
# spruce printed goes with the error as its detail, which the terminal shows
# and a log file does not.
#
# The first rows run the real spruce, so the paths and reasons are its own.
use strict;
use warnings;

use lib 't';
use lib 'lib';
use helper;
use Test::More;
use File::Temp qw/tempdir/;
use File::Find ();

use Genesis;
use Genesis::Env;
use Genesis::Hook;
use Genesis::Env::ManifestProvider;

$ENV{NOCOLOR} = 1;

# Where the modules are, taken before any row runs: a merge that fails leaves
# the process in the environment's directory.
use Cwd ();
my $LIB = Cwd::abs_path('lib');

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/work";

package FakeManifest {
	sub new { my ($c, %o) = @_; bless {%o}, $c }
	sub has_notice { 0 }
	sub type { 'unredacted' }
	sub _generate_file_name { $_[0]{file} }
	sub file { $_[0]{file} }
	sub notify { }
	sub merge_exposure { $_[0]{exposure} // 'conceal' }
}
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

my $env      = FakeEnv->new(root => $dir);
my $provider = bless({env => $env}, 'Genesis::Env::ManifestProvider');

# Two operators that reach for what is not there: one at a plain key, one
# inside a named list item, under properties, where no key is shown.
put_file("$dir/env.yml", 0644, <<'YAML');
---
params:
  db_host: (( grab meta.database.host ))
instance_groups:
- name: web
  jobs:
  - name: app
    properties:
      api:
        admin_user: (( grab params.admin_user ))
YAML

# A file spruce cannot read at all, so a merge fails with or without
# evaluation.
put_file("$dir/broken.yml", 0644, "---\nparams: [unclosed\n  more: {\n");

sub failed {
	my ($code) = @_;
	my $error;
	eval { $code->(); 1 } or $error = $@;
	return $error;
}

subtest 'a failed manifest merge says what spruce said, as its detail' => sub {
	my $error = failed(sub {
		$provider->merge(FakeManifest->new(file => "$dir/merged.yml"), ["$dir/env.yml"], {}, {});
	});
	ok(ref($error) && $error->can('detail'), 'the merge fails with an error that can carry detail')
		or return diag("$error");

	my $said = $error->msg;
	like($said, qr/Unable to merge .*: spruce exited 2/, 'the message says the merge failed and how spruce ended');
	like($said, qr/\$\.params\.<key>/, 'and keeps to the checked paths, a key shown as <key>');
	unlike($said, qr/db_host|admin_user|meta\.database/, 'so it names no key of the files and no reason');

	my $detail = $error->detail // '';
	like($detail, qr/\$\.params\.db_host: .*meta/,
		'the detail names the path that failed, and what it could not find');
	like($detail, qr/\$\.instance_groups\.web\.jobs\.app\.properties\.api\.admin_user: .*params\.admin_user/,
		'and the other, by its list items\' names and its own keys');
	is($error->data_for('detail_exposure'), 'conceal',
		'declared as the manifest\'s type declares its merge: concealed, so kept from log files');

	$error = failed(sub {
		$provider->merge(FakeManifest->new(file => "$dir/merged.yml", exposure => 'reveal'), ["$dir/env.yml"], {}, {});
	});
	is(ref($error) && $error->data_for('detail_exposure'), 'reveal',
		'and revealed where the type holds nothing resolved');
};

subtest 'so does a merge that fails even without evaluation' => sub {
	my $error = failed(sub { $provider->_adaptive_merge({output => 'conceal'}, "$dir/broken.yml") });
	ok(ref($error) && $error->can('detail'), 'it fails with an error that can carry detail') or return diag("$error");
	like($error->msg, qr/Unable to merge files without evaluation: spruce exited \d+/, 'the message says which merge');
	like($error->detail // '', qr/\S/, 'what spruce printed is its detail');
	is($error->data_for('detail_exposure'), 'reveal', 'revealed, nothing being resolved in that merge');
};

# The read ends in spruce json, and only that last exit code was looked at.
# It exits 0 on no input, so a file spruce refused was reported as one that
# gave no output and "may have YAML syntax errors or be empty", whatever
# spruce had said of it.
subtest 'so does an environment file that cannot be read for what it inherits' => sub {
	my $error = failed(sub { Genesis::Env::_genesis_inherits($env, 'broken.yml') });
	ok(ref($error) && $error->can('detail'), 'it fails with an error that can carry detail') or return diag("$error");
	like($error->msg, qr/Could not read broken\.yml for what it inherits: spruce exited [1-9]/,
		'the message names the file, and says that spruce refused it');
	unlike($error->msg, qr/empty/, 'and does not call a file that holds text empty');
	like($error->detail // '', qr/yaml|parse/i, 'what spruce printed, which says where the file stops parsing, is its detail');
	is($error->data_for('detail_exposure'), 'reveal', 'revealed, as the read is declared');

	put_file("$dir/hollow.yml", 0644, '');
	$error = failed(sub { Genesis::Env::_genesis_inherits($env, 'hollow.yml') });
	ok(ref($error), 'a file of no bytes is refused too, as it was') or return diag("$error");
	like($error->msg, qr/hollow\.yml is empty/, 'as empty, in those words');
	unlike($error->msg, qr/spruce/i, 'with nothing said of spruce, which has only "no data found" to say');

	# Blank lines alone are a document to spruce, an empty one, and this
	# read has always taken such a file to inherit nothing.
	put_file("$dir/blank.yml", 0644, "\n\n");
	my @inherited = eval { Genesis::Env::_genesis_inherits($env, 'blank.yml') };
	is($@, '', 'a file of blank lines is not refused');
	is_deeply(\@inherited, [], 'and inherits nothing');

	$error = failed(sub { Genesis::Env::_genesis_inherits($env, 'absent.yml') });
	ok(ref($error), 'and so is a file that is not there') or return diag("$error");
	like($error->msg, qr/absent\.yml does not exist/, 'as not existing');
};

subtest 'so does a merge a kit\'s hook asks for' => sub {
	my $hook  = bless({}, 'Genesis::Hook');
	my $error = failed(sub { my $out = $hook->spruce_merge("$dir/env.yml"); 1 });
	ok(ref($error) && $error->can('detail'), 'it fails with an error that can carry detail') or return diag("$error");
	like($error->msg, qr/Failed to merge spruce files: spruce exited 2/, 'the message says the merge failed');
	like($error->detail // '', qr/\$\.params\.db_host: .*meta/, 'the detail names the path and what it could not find');
	is($error->data_for('detail_exposure'), 'conceal', 'concealed, since a kit\'s merge can resolve secrets');

	$error = failed(sub { my $out = $hook->spruce_merge({output => 'reveal'}, "$dir/env.yml"); 1 });
	is(ref($error) && $error->data_for('detail_exposure'), 'reveal', 'and revealed where the hook declares so');
};

# A conversion to YAML cannot be made to fail by the real spruce, so a
# stand-in fails it and prints a line to tell by.
subtest 'so does a conversion to YAML' => sub {
	mkdir "$dir/bin";
	put_file("$dir/bin/spruce", 0755, "#!/bin/bash\necho 'could not convert the-line-to-tell-by' >&2\nexit 2\n");
	local $ENV{PATH} = "$dir/bin:$ENV{PATH}";
	my $error = failed(sub { Genesis::to_yaml({some => 'data'}) });
	ok(ref($error) && $error->can('detail'), 'it fails with an error that can carry detail') or return diag("$error");
	like($error->msg, qr/Error converting data to YAML: spruce exited 2/, 'the message says the conversion failed');
	like($error->detail // '', qr/the-line-to-tell-by/, 'what spruce printed is its detail');
	is($error->data_for('detail_exposure'), 'conceal', 'concealed, since a parse error can quote the data');
};

# Two of these failures sit where a row cannot reach them without a whole
# command around it: a manifest's subset, and the cloud config merged for a
# deploy's diff.  So every place in lib/ that fails on spruce is read: where
# it bails on how spruce ended, it must hand on what spruce said.
subtest 'no failure of spruce is reported without what spruce said' => sub {
	my (@without, $modules, $found);
	File::Find::find({no_chdir => 1, wanted => sub {
		return unless /\.pm\z/;
		$modules++;
		my $file   = $_;
		my $source = slurp($file);
		while ($source =~ /\bbail\b((?:(?!\bbail\b)[^;])*?(?:spruce exited|Could not get subset)[^;]*);/gs) {
			my ($statement, $at) = ($1, $-[0]);
			$found++;
			next if $statement =~ /failure_detail\(/;
			my $line = 1 + (() = substr($source, 0, $at) =~ /\n/g);
			push @without, ($file =~ s{^\Q$LIB\E/}{lib/}r).":$line";
		}
	}}, $LIB);
	cmp_ok($modules // 0, '>', 100, 'the modules were read');
	cmp_ok($found // 0, '>=', 8, 'and the places that fail on spruce were found among them');
	is_deeply([sort @without], [], 'every such bail carries Genesis::failure_detail')
		or diag(join("\n", 'without it:', sort @without));
};

done_testing;
