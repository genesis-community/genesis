#!perl
# --disable-pipeline has one run act as though the repository had no pipeline
# (D207).  It travels as GENESIS_DISABLE_PIPELINE, which is what the load
# reads, so a hook's callback and any child Genesis act the same way.
#
#   - pipeline.enabled is false for the run, for every reader of it
#   - the pipeline section is ignored outright: nothing in it is checked
#   - the rest of .genesis/config is judged as always
#   - nothing is written: the file keeps its own value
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

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;
delete $ENV{GENESIS_DISABLE_PIPELINE};

my $h = make_harness(envs => ['qa'], pipeline => 0, vault => 0);

sub enabled_pipeline {
	return join("\n", 'pipeline:', '  enabled: true',
		'  source_control:', '    repository: genesis/bosh-deployments', @_);
}

# A key an earlier Genesis wrote under the provider and this one retired.
my @RETIRED = ('  provider:', '    type: manual', '    pause_after_set: true');

subtest 'the pipeline is off for the run, for every reader' => sub {
	my $top = load_with($h, enabled_pipeline());
	is($top->pipeline_enabled, 1, 'left alone, the pipeline is on');
	is(Genesis::Top->pipeline_disabled_by_request, 0, 'and nobody asked for it off');

	local $ENV{GENESIS_DISABLE_PIPELINE} = 1;
	$top = load_with($h, enabled_pipeline());
	is(Genesis::Top->pipeline_disabled_by_request, 1, 'asked for off');
	is($top->pipeline_enabled, 0, 'the pipeline is off');
	ok(!$top->config->get('pipeline.enabled'),
		'and so is the key, for a reader that asks the configuration itself');
	is($top->pipeline_provider_type, undef, 'and no provider is answered for');
};

subtest 'the pipeline section is ignored outright' => sub {
	throws_ok {load_with($h, enabled_pipeline(@RETIRED))}
		qr/pipeline\.provider\.pause_after_set: unknown configuration key/,
		'left alone, a retired key in the section refuses the load';

	local $ENV{GENESIS_DISABLE_PIPELINE} = 1;
	my $top;
	lives_ok {$top = load_with($h, enabled_pipeline(@RETIRED))}
		'asked for off, the same section refuses nothing';
	is($top->pipeline_enabled, 0, 'and the pipeline is off');

	lives_ok {load_with($h, "pipeline: not-even-a-block")}
		'nor does a section that is not a block at all';
};

subtest 'the rest of the configuration is judged as always' => sub {
	local $ENV{GENESIS_DISABLE_PIPELINE} = 1;
	throws_ok {load_with($h, enabled_pipeline("nonesuch: true"))}
		qr/nonesuch: unknown configuration key/,
		'a key outside the section is still refused';
};

subtest 'nothing is written' => sub {
	local $ENV{GENESIS_DISABLE_PIPELINE} = 1;
	my $top = load_with($h, enabled_pipeline(@RETIRED));
	lives_ok {$top->_save_config} 'a save goes through';

	my $saved = helper::get_file($top->path('.genesis/config'));
	like($saved, qr/^  enabled: true$/m, 'the file keeps its own pipeline.enabled');
	like($saved, qr/pause_after_set: true/, 'and the section as it stood, retired key and all');
};

done_testing;
