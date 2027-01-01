#!perl
# The per-environment keys are
# declared and read from the merged environment, the manual gate and the
# redeploy cron take their settled forms, the tracked-files key is renamed
# with its path semantics unchanged, the dependency source is a list with
# no opt-out, the BOSH-config key is per environment only, and a declared
# dependency cycle is accepted at load because the apply refuses it.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;
use Test::More;
use Test::Exception;

use Genesis;
provide_rc();
use_ok 'Genesis::Top';
use_ok 'Genesis::Env';

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{NOCOLOR} = 1;

my $h = make_harness(envs => ['qa'], pipeline => 1, vault => 0);

# An assert helper: put a genesis.pipeline block on one environment and
# load, returning the Top or dying with what the load said.
#
# The repository names an automated provider, because the keys this file is
# about are the operator's choices inside abilities a pipeline has, and a
# manual pipeline declares every ability false.  Under manual the gate
# refuses the manual flag and the redeploy cron before the schema is
# reached, so a row asking what the schema makes of a value would never
# get an answer.
sub load_env_with {
	my ($pipeline, %opts) = @_;
	write_env_file($h, $opts{env} // 'qa', pipeline => $pipeline);
	return load_with($h, automated_config('concourse',
		'url: https://ci.example.com', 'team: main'));
}

subtest 'the manual gate is a declared boolean' => sub {
	plan tests => 3;

	lives_ok {load_env_with({manual => 1})} 'a boolean validates';
	throws_ok {load_env_with({manual => 'sometimes'})}
		qr/genesis\.pipeline\.manual: expected a boolean/,
		'a non-boolean is refused by name';

	my $top = load_env_with({});
	is $top->_merged_env_params('qa')->{genesis}{pipeline}{manual}, undef,
		'an absent key is read as absent, with no default written into the block';
};

# The safe default.  An environment waits for a person unless
# its file says it need not, so one added with nothing said of it does not
# deploy the moment its branch moves.
subtest 'an environment is manual unless its file says it is not' => sub {
	plan tests => 8;

	# Each write differs from the one before it, a write of the same file
	# being a commit with nothing in it.
	my $node = sub {load_env_with({@_})->pipeline_topology->{nodes}{qa}};

	ok($node->(manual => 'true')->{manual}, 'true is manual');

	my $unsaid = $node->();
	ok($unsaid->{manual}, 'an absent key is manual');
	ok(!$unsaid->{auto}, 'and so not automatic');

	for my $no ('false', 'no', 0) {
		my $said = $node->(manual => $no);
		ok(!$said->{manual}, "$no is not manual");
		ok($said->{auto}, 'and false is what makes it automatic') if $no eq 'false';
	}

	# The block is there for another key, and says nothing of this one.
	ok($node->(require_pr => 'true')->{manual},
		'a block that says nothing of the key is manual too');
};

subtest 'the redeploy keys are declared in their settled form' => sub {
	plan tests => 5;

	lives_ok {load_env_with({redeploy_cron => '0 3 * * *'})}
		'a crontab string validates';
	lives_ok {load_env_with({redeploy_cron => ['0 3 * * *', '0 15 * * *']})}
		'a list of them validates';

	for my $gone (qw/redeploy redeploy_cron_start redeploy_cron_stop/) {
		throws_ok {load_env_with({$gone => '0 3 * * *'})}
			qr/genesis\.pipeline\.$gone: unknown configuration key.*redeploy_cron/s,
			"$gone is refused by name, with redeploy_cron among the keys offered";
	}
};

subtest 'the tracked-files key is renamed and behaves as before' => sub {
	plan tests => 5;

	throws_ok {load_env_with({required_files => ['ops/<env>.yml']})}
		qr/genesis\.pipeline\.required_files: unknown configuration key.*track_additional_files/s,
		'the old name is refused by name, with the new one among the keys offered';
	lives_ok {load_env_with({track_additional_files => ['ops/<env>.yml']})}
		'the new name is declared in its place';

	# A glob answers with the files that are there, so the row lays the
	# ones it expects down first.
	helper::put_file($h->a.'/ops/notes.md', "notes\n");

	# The path semantics are the ones the old name had.
	my @resolved = Genesis::Env->_resolve_track_additional_files(
		['ops/<env>.yml', 'ops/*.md'], 'qa', $h->a);
	is_deeply [grep {m{^ops/qa\.yml$}} @resolved], ['ops/qa.yml'],
		'<env> substitutes the environment name and not the slug';
	ok scalar(grep {m{^ops/.*\.md$}} @resolved),
		'a glob expands as it did';

	throws_ok {Genesis::Env->_resolve_track_additional_files(
			['../outside.yml'], 'qa', $h->a)}
		qr/escapes the deployment root/,
		'a parent-relative path is still refused';
};

# Notifications are the repository's settings, so the key that
# loaded and did nothing in an environment file is refused.
subtest 'the per-environment notifications key is refused' => sub {
	plan tests => 4;

	throws_ok {load_env_with({notifications => {style => 'grouped'}})}
		qr/genesis\.pipeline\.notifications: unknown configuration key/,
		'by name, as a key an environment does not have';
	lives_ok {load_env_with({manual => 'true'})} 'the same file without it loads';

	my $g = make_harness(envs => [], pipeline => 1, vault => 0);
	commit_on_control($g, message => 'a site key', files => {
		'us.yml'         => "---\ngenesis:\n  pipeline:\n    notifications:\n      style: grouped\n",
		'us-east-qa.yml' => "---\ngenesis:\n  env: us-east-qa\n",
	});
	my $refusal = '';
	eval {my $t = Genesis::Top->new($g->a, no_vault => 1); $t->config; 1} or $refusal = $@;
	$refusal = Genesis::Term::decolorize($refusal) =~ s/\s+/ /gr;
	like($refusal, qr/genesis\.pipeline\.notifications\b.*\bin us-east-qa\b/,
		'an inherited key is refused on the environment that inherits it');
	like($refusal, qr/\bset in us\.yml\b/, 'naming the shared file that sets it');
};

# A key the schema itself refuses was refused on the environment but never
# named the file that set it when that was a shared one, which the custom
# checks above always did.  Green for an own-file key.  The key is one an
# rc build wrote, refused as unknown now.
subtest 'an inherited key the schema refuses names the file that sets it' => sub {
	plan tests => 2;

	my $g = make_harness(envs => [], pipeline => 1, vault => 0);
	commit_on_control($g, message => 'a site key', files => {
		'us.yml'         => "---\ngenesis:\n  pipeline:\n    required_files: [ops/x.yml]\n",
		'us-east-qa.yml' => "---\ngenesis:\n  env: us-east-qa\n",
	});
	my $refusal = '';
	eval {my $t = Genesis::Top->new($g->a, no_vault => 1); $t->config; 1} or $refusal = $@;
	$refusal = Genesis::Term::decolorize($refusal) =~ s/\s+/ /gr;
	like($refusal, qr/genesis\.pipeline\.required_files: unknown configuration key.*\(in us-east-qa, set in us\.yml\)/,
		'the refused key names the environment and the shared file');

	throws_ok {load_env_with({required_files => ['ops/x.yml']})}
		qr/required_files: unknown configuration key.*\(in qa\)/s,
		'and its own file still reads as before';
};

subtest 'the dependency source is a list and has no opt-out' => sub {
	plan tests => 4;

	lives_ok {load_env_with({track_dependencies => ['vault', 'prod/cf']})}
		'types here and <env>/<type> elsewhere both validate';
	throws_ok {load_env_with({track_dependencies => ['prod/cf/extra']})}
		qr/genesis\.pipeline\.track_dependencies.*not a deployment type/s,
		'a malformed entry is refused by name';
	# The harness's writer renders a list entry with sprintf, which would
	# write a reference's address into the file as a string, so the row
	# that needs a nested entry writes the environment file itself.
	throws_ok {
		commit_on_control($h, files => {'qa.yml' => join("\n",
			'---', 'kit:', '  name:    dev', '  version: latest',
			'genesis:', '  env: qa', '  pipeline:',
			'    track_dependencies:', '      - cf: prod', '')});
		Genesis::Top->new($h->a, no_vault => 1)->config;
	} qr/genesis\.pipeline\.track_dependencies/,
		'an entry that is not a string is refused by name';
	throws_ok {load_env_with({skip_dependencies => 1})}
		qr/genesis\.pipeline\.skip_dependencies: unknown configuration key/,
		'there is no key offering to opt out';
};

subtest 'the BOSH-config key is per environment only' => sub {
	plan tests => 4;

	lives_ok {load_env_with({track_bosh_configs => ['cloud', 'runtime']})}
		'the per-environment placement is declared';
	# Written bare, so the YAML reader hands them over as booleans.
	lives_ok {load_env_with({track_bosh_configs => 'true'})} 'true is accepted';
	lives_ok {load_env_with({track_bosh_configs => 'false'})} 'and so is false';

	# The row rewrites the repository's own configuration, and the rows
	# below load the same repository, so what was there is put back.
	my $config = slurp($h->a.'/.genesis/config');
	throws_ok {
		commit_on_control($h, files => {'.genesis/config' => join("\n",
			'---', 'deployment_type: bosh', 'version: "3"',
			'creator_version: 3.2.0', 'pipeline:', '  enabled: true',
			'  track_bosh_configs: true', '')});
		Genesis::Top->new($h->a, no_vault => 1)->config;
	} qr/pipeline\.track_bosh_configs: unknown configuration key/,
		'the repository-wide fallback went with the multi-file layout';
	commit_on_control($h, files => {'.genesis/config' => $config});
};

subtest 'a declared dependency cycle is accepted at load' => sub {
	plan tests => 1;

	write_env_file($h, 'qa',  pipeline => {track_dependencies => ['prod/bosh']});
	write_env_file($h, 'prod', pipeline => {track_dependencies => ['qa/bosh']});
	lives_ok {Genesis::Top->new($h->a, no_vault => 1)->config}
		'the load accepts it, because the cycle needs the rendered manifest';
};

subtest 'a mapping written where a list belongs is refused' => sub {
	plan tests => 1;

	# The key declares envsplit, so without a check on the block as it was
	# written the validator splits the mapping as though it came from the
	# environment and leaves the address of a reference behind.
	#
	# The row rewrites an environment file, and the rows below load the same
	# repository, so what was there is put back.
	my $env_file = slurp($h->a.'/qa.yml');
	throws_ok {
		commit_on_control($h, files => {'qa.yml' => join("\n",
			'---', 'kit:', '  name:    dev', '  version: latest',
			'genesis:', '  env: qa', '  pipeline:',
			'    track_dependencies:', '      cf: prod', '')});
		Genesis::Top->new($h->a, no_vault => 1)->config;
	} qr/genesis\.pipeline\.track_dependencies in qa: expected a list of strings/,
		'the mapping is refused by name rather than stringified, in its environment';
	commit_on_control($h, files => {'qa.yml' => $env_file});
};

subtest 'a refusal with no bullets in it is still a refusal' => sub {
	plan tests => 1;

	# Every refusal the validator raises today is bulleted, so the fallback
	# is provoked by making it fail some other way entirely.
	my $top = Genesis::Top->new($h->a, no_vault => 1);
	no warnings qw/redefine once/;
	local *Genesis::Config::validate = sub {die "the validator fell over\n"};
	throws_ok {$top->_validate_env_pipeline_block('qa', {manual => 1})}
		qr/the validator fell over/,
		'a failure it cannot pick apart is reported rather than swallowed';
};

subtest 'an environment file that will not parse is refused' => sub {
	plan tests => 1;

	# The broken file is the ancestor of an environment, because a file no
	# environment's hierarchy reaches is not read at all.
	throws_ok {
		commit_on_control($h, files => {
			'broken.yml'    => "genesis:\n  pipeline:\n    manual: [unclosed\n",
			'broken-qa.yml' => "---\ngenesis:\n  env: broken-qa\n",
		});
		Genesis::Top->new($h->a, no_vault => 1)->config;
	} qr/An environment file could not be read as YAML.*broken\.yml/s,
		'a file nobody can read is a key nobody can see';

	# Out again, because the rows below load the same repository.
	commit_on_control($h, files => {'broken.yml' => undef, 'broken-qa.yml' => undef});
};

subtest 'the read is merged and never leaf-only' => sub {
	plan tests => 3;

	# Two tokens, so the environment has a site file above it, and the key
	# is written only there.  A leaf-only read finds it absent and answers
	# wrongly with no error at all, which is why every pipeline key is
	# read from the merged environment.
	my $g = make_harness(envs => [], pipeline => 1, vault => 0);
	write_env_file($g, 'us', site => 'us', pipeline => {manual => 'sometimes'});
	write_env_file($g, 'us-east');

	# The load reads the merged hierarchy and refuses the value, so its
	# refusal is where the leaf is seen to carry the site file's key.  The
	# site file is no environment of its own and is never named.
	eval {Genesis::Top->new($g->a, no_vault => 1)->config};
	my $refusal = $@;
	like $refusal, qr/genesis\.pipeline\.manual in us-east/,
		'the leaf reads a key only its site file declares';
	unlike $refusal, qr/genesis\.pipeline\.manual in us:/,
		'and the refusal never names the site file as an environment';
	like $refusal, qr/genesis\.pipeline\.manual in us-east\s+\(set\s+in\s+us\.yml\)/,
		'but names it as the file that sets the key';
};

subtest "a shape key resolves from the environment's own files, or is refused" => sub {
	plan tests => 9;

	# The shape is read through a merge of the environment's files with vault
	# unreachable, so what those files resolve is resolved, and a
	# shape key still holding (( afterwards is refused at load, naming the
	# environment, the key, the value, and the file that set it.
	my $g = make_harness(envs => [], pipeline => 1, vault => 0);
	my $site = "---\nmeta:\n  site:  us-east\n  value: (( vault \"secret/value:test\" ))\n";
	my $qa = sub {
		my ($pipeline) = @_;
		commit_on_control($g, message => 'qa shape', files => {
			'us.yml'         => $site,
			'us-east-lab.yml' => "---\ngenesis:\n  env: us-east-lab\n",
			'us-east-qa.yml'  => "---\ngenesis:\n  env: us-east-qa\n$pipeline",
		});
		my $refusal = '';
		my $top = eval {my $t = Genesis::Top->new($g->a, no_vault => 1); $t->config; $t}
			or $refusal = $@;
		return ($top, $refusal);
	};

	my ($top) = $qa->("  pipeline:\n    prior_env:  (( concat meta.site \"-lab\" ))\n"
		. "    require_pr: (( grab meta.pr || false ))\n");
	ok($top, 'a shape key the environment\'s files resolve loads');
	is($top && $top->_merged_env_params('us-east-qa')->{genesis}{pipeline}{prior_env},
		'us-east-lab', 'and reads resolved');
	ok($top && !$top->_merged_env_params('us-east-qa')->{genesis}{pipeline}{require_pr},
		'and a || default applies where its reference is unset');

	my (undef, $missing) = $qa->("  pipeline:\n    prior_env: (( grab meta.upsteam ))\n");
	like($missing, qr/genesis\.pipeline\.prior_env.*\bus-east-qa\b/s,
		'a reference that resolves nowhere is refused, naming the key and the environment');
	like($missing, qr/\(\( grab meta\.upsteam \)\)/, 'and the value as it stands');
	like($missing, qr/\bus-east-qa\.yml\b/, 'and the file that set it');

	my (undef, $variable) = $qa->("  bosh_env: ((director_name))\n");
	like($variable, qr/genesis\.bosh_env.*\(\(director_name\)\)/s,
		'a credhub variable is refused, since no shape key may carry one');

	my (undef, $tainted) = $qa->("  pipeline:\n    prior_env: (( concat \"c-\" meta.value \"-lab\" ))\n");
	like($tainted, qr/genesis\.pipeline\.prior_env.*c-\(\(\s+vault\s+"secret\/value:test"\s+\)\)-lab/s,
		'a vault value is refused through a concat that takes it in');
	unlike($tainted, qr/REDACTED/, 'and no vault was asked for it');
};

subtest 'every problem the load finds is refused at once' => sub {
	plan tests => 5;

	# Three classes the load checks one after another: the schema's, the
	# provider's capability gate, and an environment block's own checks.
	# Each used to stop the load, so an operator met them in three runs.
	my $g = make_harness(envs => [], pipeline => 1, vault => 0);
	commit_on_control($g, message => 'three problems', files => {
		'qa.yml' => "---\ngenesis:\n  env: qa\n  pipeline:\n    manual: true\n    track_dependencies: [a/b/c]\n",
	});
	my $refusal = '';
	eval {load_with($g, "pipeline:\n  enabled: true\n  provider:\n    type: manual\nbogus: 1"); 1}
		or $refusal = Genesis::Term::decolorize($@->rendered) =~ s/\s+/ /gr;

	like($refusal, qr/\bbogus: unknown configuration key/, "the schema's problem");
	like($refusal, qr/genesis\.pipeline\.manual in qa/, "the capability gate's");
	like($refusal, qr/genesis\.pipeline\.track_dependencies/, "an environment block's");
	my @refusals = $refusal =~ /\[FATAL\]/g; # the block shown has one prefix per refusal
	is(scalar(@refusals), 1, 'in one refusal');
	unlike($refusal, qr/environment qa:/, 'under one heading, not one per check');
};

subtest 'an inherited bad key is refused naming the file that sets it' => sub {
	plan tests => 3;

	# The block is refused on the environment that inherits it, and the
	# operator has to edit the file that sets it, so the refusal names both.
	my $g = make_harness(envs => [], pipeline => 1, vault => 0);
	commit_on_control($g, message => 'a site key', files => {
		'us.yml'          => "---\ngenesis:\n  pipeline:\n    track_dependencies: [a/b/c]\n",
		'us-east-qa.yml'  => "---\ngenesis:\n  env: us-east-qa\n",
	});
	my $refusal = '';
	eval {my $t = Genesis::Top->new($g->a, no_vault => 1); $t->config; 1} or $refusal = $@;
	$refusal = Genesis::Term::decolorize($refusal) =~ s/\s+/ /gr;

	like($refusal, qr/track_dependencies in us-east-qa\b/, 'the refusal names the environment that inherits it');
	like($refusal, qr/genesis\.pipeline\.track_dependencies.*\bset in us\.yml\b/, 'and the file that sets the key');
	unlike($refusal, qr/set in us-east-qa\.yml/, 'not the environment\'s own file, which never wrote it');
};

subtest 'the prior_env graph is refused where the shape is read, if not well formed' => sub {
	plan tests => 6;

	# A cycle or a predecessor that is no environment is refused where the
	# shape is built, on the shape's own tree, rather than left for the
	# topology to drop the environments it cannot place.  The commit is
	# published, because the shape is control as the remote holds it.  The
	# declared dependency cycle, accepted at load, is another key.
	my $g = make_harness(envs => [], pipeline => 1, vault => 0);
	my $load = sub {
		my (%prior) = @_;
		commit_on_control($g, message => 'the prior_env graph', push => 1, files => {
			map {("$_.yml" => "---\ngenesis:\n  env: $_\n"
				. (defined $prior{$_} ? "  pipeline:\n    prior_env: $prior{$_}\n" : ''))}
			qw/lab qa prod/
		});
		my $refusal = '';
		eval {Genesis::Top->new($g->a, no_vault => 1)->pipeline_topology; 1} or $refusal = $@;
		return $refusal;
	};

	is($load->(qa => 'lab', prod => 'qa'), '', 'a chain from a root loads');

	my $cycle = $load->(lab => 'prod', qa => 'lab', prod => 'qa');
	like($cycle, qr/prior_env.*cycle/is, 'a cycle is refused');
	like($cycle, qr/\blab\b.*\bqa\b.*\bprod\b|\blab\b.*\bprod\b.*\bqa\b/s,
		'naming every environment in it');

	like($load->(qa => 'qa'), qr/prior_env.*cycle.*\bqa\b/is,
		'an environment that follows itself is a cycle of one');

	my $missing = $load->(qa => 'lab', prod => 'staging');
	like($missing, qr/\bprod\b.*\bstaging\b/s,
		'a predecessor that is no environment is refused, naming both');
	unlike($missing, qr/cycle/i, 'as a missing predecessor, not a cycle');
};

subtest 'the reader promotes a bare string the way the validator does' => sub {
	plan tests => 1;

	my $env = bless {name => 'qa'}, 'Genesis::Env';
	no warnings qw/redefine once/;
	local *Genesis::Env::lookup = sub {'ops/one.yml'};

	pushd $h->a;
	my @paths = $env->track_additional_files;
	popd;

	is_deeply \@paths, ['ops/one.yml'],
		'one path declared as a string still joins the propagation set';
};

# The refusal an operator reads is built out of the one the declarative
# validator raised, so what survives that rewrite is worth its own rows.
subtest 'a caught refusal is folded into readable bullets' => sub {
	plan tests => 3;

	my $mark = Genesis::Term::decolorize(Genesis::Term::csprintf(
		Genesis::Term::bullet('', inline => 1, indent => 0)));
	my $caught = join('',
		"Configuration validation failed:\n",
		"${mark}pipeline.require_pr: expected a boolean, got pipeline\n",
		"${mark}pipeline.manual: expected a boolean",
		" at lib/Genesis/Config.pm line 412.\n",
		"\tGenesis::Config::validate called at lib/Genesis/Top.pm line 27\n");

	my @errors = Genesis::Top::_first_errors($caught);

	is scalar(@errors), 2, 'one error comes back per bullet';
	is $errors[0],
		'genesis.pipeline.require_pr: expected a boolean, got pipeline',
		'only the key the line opens with is requalified';
	is $errors[1], 'genesis.pipeline.manual: expected a boolean',
		'and a file and line trailing the error is cut away with its trace';
};

subtest 'a caught message is cut at the location that ends it' => sub {
	plan tests => 6;

	# The one cut, which _first_errors makes to each bullet and which the
	# provider refusals make to whatever they caught.
	is Genesis::without_backtrace(
		"Can't locate Nope.pm in \@INC (\@INC entries checked: lib)"
		." at lib/Genesis/Top.pm line 2128.\n"
		."\tGenesis::Config::_validate_custom_struct() called at x line 9\n"),
		"Can't locate Nope.pm in \@INC (\@INC entries checked: lib)",
		'the message stands without the line it was raised on';

	is Genesis::without_backtrace("the provider fell over\n"),
		'the provider fell over',
		'a message with nothing behind it is left as it is';

	is Genesis::without_backtrace("one\ntwo\n"), 'one two',
		'and what is left is folded onto a line';

	is Genesis::without_backtrace(undef), '',
		'an undefined text answers an empty string';

	# A provider pointing an operator at a file and a line of their own is
	# an ordinary thing for a validator to do, and the cut is for the
	# location that ends a message rather than for every one in it.
	is Genesis::without_backtrace(
		"target is required; see the setting at config.yml line 12"
		." and fix it\n"),
		'target is required; see the setting at config.yml line 12'
		.' and fix it',
		'a location the message goes on talking past is left alone';

	is Genesis::without_backtrace(
		"target is required; see the setting at config.yml line 12"
		." and fix it\n at lib/Genesis/CI/Provider/Pair.pm line 7.\n"
		."\tGenesis::CI::Provider::Pair::validate_config() called at x line 3\n"),
		'target is required; see the setting at config.yml line 12'
		.' and fix it',
		'and the trailing location behind it goes with its frames';
};

# The rows above hand the cut a caught text nobody wrapped, and the caught
# text a refusal really carries has been through Genesis's own wrap, which
# indents every line it folds and every frame behind them.
subtest 'a wrapped refusal is cut at any terminal width' => sub {
	plan tests => 3;

	my $mark = Genesis::Term::decolorize(Genesis::Term::csprintf(
		Genesis::Term::bullet('', inline => 1, indent => 0)));
	my $raw = join('',
		"Configuration validation failed:\n",
		"${mark}pipeline.require_pr: expected a boolean, got pipeline\n",
		"${mark}pipeline.manual: expected a boolean",
		" at lib/Genesis/Config.pm line 412.\n",
		"\tGenesis::Config::validate called at lib/Genesis/Top.pm line 27\n");

	# Eighty is the ordinary terminal, sixty folds the bullets, and
	# forty-four is narrow enough to break the location across a line.
	for my $width (80, 60, 44) {
		my @errors = Genesis::Top::_first_errors(
			Genesis::Term::wrap($raw, $width, '[FATAL] '));
		is_deeply \@errors, [
			'genesis.pipeline.require_pr: expected a boolean, got pipeline',
			'genesis.pipeline.manual: expected a boolean',
		], "the bullets come back with no location and no frame at $width";
	}
};

subtest 'a refusal with no bullets carries only its first line' => sub {
	plan tests => 2;

	# A row above this one leaves qa carrying a block the schema refuses, so
	# the load is given a block it accepts before the validator is replaced.
	my $top = load_env_with({manual => 'false', require_pr => 'false'});

	no warnings qw/redefine once/;
	local *Genesis::Config::validate = sub {
		die "the validator gave up\nand said a great deal more\nbesides\n";
	};

	my $refusal = '';
	eval {$top->_validate_env_pipeline_block('qa', {manual => 'false'}); 1}
		or $refusal = $@;

	like $refusal, qr/the validator gave up/,
		'the first line stands in where there is no bullet to read';
	unlike $refusal, qr/besides/,
		'and the rest of the caught text does not travel with it';
};

done_testing;
