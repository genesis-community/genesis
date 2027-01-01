#!/usr/bin/env perl
# The pipeline `genesis pipeline-apply --dry-run` prints notifies as the
# legacy pipeline's notifications did, with a manual environment's notify job
# and every deploy's Slack messages.
use strict;
use warnings;
use utf8;

use lib 'lib';
use lib 't';
use helper;
use Harness::Propagation;
use Harness::Contract;

use Test::More;

$ENV{GENESIS_OUTPUT_COLUMNS} = 999;
$ENV{NOCOLOR} = 1;

my $ENV_NAME = $Harness::Contract::ENV_NAME;
my $TYPE     = $Harness::Contract::TYPE;
my $DN       = "$ENV_NAME-$TYPE";
my $NOTIFY   = "notify-$ENV_NAME";
my $DEPLOY   = "deploy-$ENV_NAME";
my $BRANCH   = "$ENV_NAME-branch";

my %SLACK = (
	'pipeline.notifications.slack.webhook' => 'ci/slack:webhook',
	'pipeline.notifications.slack.channel' => '#deploys',
);

sub slack_puts {
	my ($node) = @_;
	return grep {($_->{put} // '') eq 'slack'} plan_steps($node || {});
}
sub deploy_plan {(pipeline_job($_[0], $DEPLOY) || {})->{plan}[0] || {}}
sub branch_get  {
	my ($job) = @_;
	return (grep {($_->{get} // '') eq $BRANCH} plan_steps($job))[0] || {};
}

# What fly validate-pipeline refuses: a step naming no resource, a passed
# naming no job or a job that does not read that resource, an unknown type,
# and two gets of one name in a job.  A step names its resource by resource
# where it has one, and by its own name otherwise, as Concourse reads it.
sub pipeline_faults {
	my ($p) = @_;
	my %res   = map {($_->{name} => $_)} @{$p->{resources} || []};
	my %types = map {($_->{name} => 1)} @{$p->{resource_types} || []},
		map {{name => $_}} qw/git registry-image time s3/;
	my %reads;
	for my $job (@{$p->{jobs} || []}) {
		$reads{$job->{name}}{$_->{resource} // $_->{get}} = 1 for grep {$_->{get}} plan_steps($job);
	}
	my @faults;
	push @faults, "resource $_->{name} has unknown type $_->{type}"
		for grep {!$types{$_->{type}}} values %res;
	for my $job (@{$p->{jobs} || []}) {
		my %got;
		push @faults, "$job->{name}: get $_->{get} repeated name"
			for grep {$got{$_->{get}}++ == 1} grep {$_->{get}} plan_steps($job);
		for my $step (plan_steps($job)) {
			my $r = $step->{resource} // $step->{get} // $step->{put} // next;
			push @faults, "$job->{name} names no resource $r" unless $res{$r};
			for my $up (@{$step->{passed} || []}) {
				push @faults, "$job->{name}: passed $up is no job reading $r"
					unless $reads{$up} && $reads{$up}{$r};
			}
		}
	}
	return @faults;
}

subtest 'rows for a manual environment under the default style' => sub {
	my $h = contract_harness(config => {%SLACK,
		'pipeline.notifications.slack.mentions_on_failure' => ['@oncall'],
	}, pipeline => {manual => 'true'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);
	is_deeply([pipeline_faults($p)], [], 'fly would accept it');

	my $slack = pipeline_resource($p, 'slack') || {};
	is($slack->{type}, 'slack-notification', 'a slack resource');
	is_deeply($slack->{source}, {url => '((ci/slack.webhook))'},
		"on the webhook, in Concourse's dot form");
	ok($slack->{expose_build_created_by}, 'handed BUILD_CREATED_BY');
	my ($type) = grep {$_->{name} eq 'slack-notification'} @{$p->{resource_types} || []};
	is($type && $type->{source}{repository}, 'cfcommunity/slack-notification-resource',
		'and its type');

	my $nj = pipeline_job($p, $NOTIFY);
	ok($nj, "$NOTIFY") or return;
	ok($nj->{serial}, 'serial');

	my @gets = grep {$_->{get}} plan_steps($nj);
	is_deeply([map {$_->{get}} @gets], [$BRANCH], 'it gets the branch alone');
	is($gets[0] && $gets[0]{trigger}, 1, 'and triggers on it');

	my $task = task_step($nj) || {};
	my $dtask = task_step(pipeline_job($p, $DEPLOY)) || {};
	my @args = @{$task->{config}{run}{args} || []};
	is_deeply([@args[0..2]], [$ENV_NAME, 'pending-changes', '--summary-file'],
		"it runs pending-changes, never the deploy's dry run, writing its summary");
	# The summary path is relative to the run directory, and has to land in
	# the task's own output, at the task's working directory, to be sent.
	my @at = grep {length} split m{/}, ($task->{config}{run}{dir} // '')."/".($args[3] // '');
	my @resolved; for (@at) {$_ eq '..' ? pop @resolved : push @resolved, $_}
	is(join('/', @resolved), 'summary/summary.txt', 'into the summary output');
	is_deeply($task->{config}{outputs}, [{name => 'summary'}], 'which the task declares');
	is_deeply([@{$task->{config}{run} || {}}{qw/dir path/}], [@{$dtask->{config}{run} || {}}{qw/dir path/}],
		"from the deploy's directory and binary");
	is_deeply($task->{config}{image_resource}, $dtask->{config}{image_resource}, "on its image");
	is_deeply($task->{config}{params}, $dtask->{config}{params}, 'with its params');
	is_deeply($task->{config}{inputs}, [{name => $BRANCH}], 'reading the branch');

	# Each message links its own build, from the metadata the Slack
	# resource expands, and the staged one links the deploy job to run next.
	my $at    = '$ATC_EXTERNAL_URL/teams/$BUILD_TEAM_NAME/pipelines/$BUILD_PIPELINE_NAME/jobs';
	my $build = "<$at/\$BUILD_JOB_NAME/builds/\$BUILD_NAME|\$BUILD_JOB_NAME #\$BUILD_NAME>";
	my @put = slack_puts($nj->{plan});
	is(scalar(@put), 1, 'its plan puts to slack once');
	# The summary between the staged line and the two links, sent from the
	# task's output.
	is($put[0] && $put[0]{params}{text},
		":inbox_tray: $TYPE: Changes are staged to be deployed to $DN.\n\$TEXT_FILE_CONTENT\n".
		"See $build for the change summary, then schedule and run a deploy via <$at/$DEPLOY|$DEPLOY>",
		'the staged text, its summary, linking its build and the deploy job');
	is($put[0] && $put[0]{params}{text_file}, 'summary/summary.txt', 'the summary sent from its file');
	is($put[0] && $put[0]{params}{channel}, '#deploys', 'on the channel');
	my @plan = @{$nj->{plan} || []};
	ok(@plan && grep({($_->{put} // '') eq 'slack'} plan_steps($plan[-1])), 'after its task');

	my $bget = branch_get(pipeline_job($p, $DEPLOY));
	is_deeply($bget->{passed}, [$NOTIFY], 'inline, the deploy takes what was announced');
	is($bget->{trigger}, 0, 'and still waits for the button');

	my $dp = deploy_plan($p);
	my ($ok)   = slack_puts($dp->{on_success});
	my ($fail) = slack_puts($dp->{on_failure});
	# Each text begins with its kind's emoji, ahead of the mentions.  A manual
	# deploy, which only a person can start, names who did.
	my $by = ', started by $BUILD_CREATED_BY';
	is($ok && $ok->{params}{text}, ":white_check_mark: $TYPE: Concourse successfully deployed $DN ($build)$by",
		'success text');
	is($fail && $fail->{params}{text}, ":x: \@oncall: $TYPE: Concourse deployment to $DN failed ($build)$by",
		'failure text, with the mentions');
	my ($err)   = slack_puts($dp->{on_error});
	my ($abort) = slack_puts($dp->{on_abort});
	is($err && $err->{params}{text}, ":warning: \@oncall: $TYPE: Concourse deployment to $DN errored ($build)$by",
		'errored text, with the mentions');
	is($abort && $abort->{params}{text},
		":black_square_for_stop: $TYPE: Concourse deployment to $DN was aborted ($build)$by",
		'aborted text, without them');

	my $rp = (pipeline_job($p, "redeploy-$ENV_NAME") || {})->{plan}[0] || {};
	my ($rok)   = slack_puts($rp->{on_success});
	my ($rfail) = slack_puts($rp->{on_failure});
	is($rok && $rok->{params}{text}, ":recycle: $TYPE: Concourse successfully redeployed $DN ($build)",
		"the redeploy's success links its build");
	is($rfail && $rfail->{params}{text}, ":x: \@oncall: $TYPE: Concourse redeploy of $DN failed ($build)",
		"and its failure");

	# The failure says why from the summary file, which the preview writes on
	# a block and on an error alike; the legacy could-not-determine text is
	# replaced.
	my $could_not = ":no_entry: \@oncall: $TYPE: Could not offer the changes staged for $DN for deploy.\n".
		"\$TEXT_FILE_CONTENT\nSee $build";
	for my $outcome (qw/on_failure on_error/) {
		my ($np) = slack_puts($nj->{$outcome});
		is($np && $np->{params}{text}, $could_not, "the notify job $outcome says so, with the mentions");
		is($np && $np->{params}{text_file}, 'summary/summary.txt', "and sends why from the summary file");
	}
	ok(grep({($_->{put} // '') eq "${DN}_deployed"} plan_steps($dp->{on_success})),
		'the _deployed put stays on success');
	ok(!grep({($_->{put} // '') =~ /_(?:re)?deployed$/} map {plan_steps($dp->{$_})} qw/on_failure on_abort on_error/),
		'and on no other outcome');
};

subtest 'parallel and grouped leave the deploy ungated' => sub {
	for my $style (qw/parallel grouped/) {
		my $h = contract_harness(config => {%SLACK, 'pipeline.notifications.style' => $style},
			pipeline => {manual => 'true'});
		my ($p, $why) = dry_pipeline($h);
		unless (ok($p, "$style: the dry apply prints a pipeline")) {diag($why); next}
		is_deeply([pipeline_faults($p)], [], "$style: fly would accept it");
		ok(pipeline_job($p, $NOTIFY), "$style: the notify job");
		ok(!branch_get(pipeline_job($p, $DEPLOY))->{passed}, "$style: no passed on the deploy");
		my ($ng) = grep {$_->{name} eq 'notifications'} @{$p->{groups} || []};
		if ($style eq 'grouped') {
			is_deeply($ng && $ng->{jobs}, [$NOTIFY], 'grouped: notify jobs in a notifications group');
			ok(!grep({$_->{name} ne 'notifications' && grep {$_ eq $NOTIFY} @{$_->{jobs}}} @{$p->{groups} || []}),
				'grouped: and in no other');
		} else {
			ok(!$ng, 'parallel: no notifications group');
		}
	}
};

subtest 'an automatic environment gets the deploy messages alone' => sub {
	# Automatic is what the file has to say now, manual being the default.
	my $h = contract_harness(config => {%SLACK}, pipeline => {manual => 'false'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);
	is_deeply([pipeline_faults($p)], [], 'fly would accept it');
	ok(!grep({$_->{name} =~ /^notify-/} @{$p->{jobs} || []}), 'no notify job');
	my $dp = deploy_plan($p);
	is(scalar(slack_puts($dp->{on_success})), 1, 'success put');
	is(scalar(slack_puts($dp->{on_failure})), 1, 'failure put');
	ok(!branch_get(pipeline_job($p, $DEPLOY))->{passed}, 'no passed');
};

subtest 'an app webhook needs no channel, name or icon' => sub {
	my $h = contract_harness(config => {'pipeline.notifications.slack.webhook' => 'slack:webhook'},
		pipeline => {manual => 'true'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'a webhook alone loads and compiles') or return diag($why);
	my @puts = map {slack_puts($_)} @{$p->{jobs} || []};
	ok(scalar(@puts), 'and the jobs put to slack');
	# The staged put also names its summary file, and every put is
	# silent, and nothing more.
	is_deeply([sort map {grep {!/^(text_file|silent)$/} keys %{$_->{params} || {}}} @puts], [('text') x @puts],
		'each put carrying its text alone, beside its summary file and silence');
};

# The pipeline half of a log that reads whole: every task writes at
# 120 columns, since a task has no terminal and Genesis would wrap at 80, and
# every Slack put is silent, keeping the resource's curl trace out of the log.
subtest 'a pipeline log reads whole' => sub {
	my $h = contract_harness(config => {'pipeline.notifications.slack.webhook' => 'slack:webhook'},
		pipeline => {manual => 'true'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'it compiles') or return diag($why);
	my @jobs  = @{$p->{jobs} || []};
	my @tasks = map {my $j = $_; grep {$_->{task}} map {plan_steps($j->{$_})} qw/plan on_error on_abort/} @jobs;
	ok(scalar(@tasks), 'the jobs run tasks');
	is_deeply([map {$_->{config}{params}{GENESIS_OUTPUT_COLUMNS}} @tasks], [(120) x @tasks],
		'every task at 120 columns');
	my @puts = map {my $j = $_; map {slack_puts($j->{$_})} qw/plan on_success on_failure on_error on_abort ensure/} @jobs;
	ok(scalar(@puts), 'the jobs put to slack');
	is_deeply([map {$_->{params}{silent} ? 1 : 0} @puts], [(1) x @puts], 'every Slack put silent');
};

# Propagate writes the pull requests it opened or updated to its own output,
# and its job sends the file in its ensure, so a partial run that opened one
# still reports it, and an empty file, which the resource sends nothing for,
# is a run that opened none.
subtest 'propagate reports its pull requests' => sub {
	my $h = contract_harness(config => {%SLACK});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);
	is_deeply([pipeline_faults($p)], [], 'fly would accept it');
	my $job  = pipeline_job($p, 'propagate') || {};
	my $task = (grep {$_->{task}} plan_steps($job->{plan}))[0] || {};
	my @args = @{$task->{config}{run}{args} || []};
	is_deeply([@args[0..1]], ['propagate', '--summary-file'], 'propagate, writing its summary');
	my @at = grep {length} split m{/}, ($task->{config}{run}{dir} // '')."/".($args[2] // '');
	my @resolved; for (@at) {$_ eq '..' ? pop @resolved : push @resolved, $_}
	is(join('/', @resolved), 'summary/summary.txt', 'into its summary output');
	is(scalar(@args), 3, 'and nothing else');
	is_deeply($task->{config}{outputs}, [{name => 'summary'}], 'which the task declares');

	my @put = slack_puts($job->{ensure});
	is(scalar(@put), 1, 'its ensure puts to slack once');
	is($put[0] && $put[0]{params}{text},
		":twisted_rightwards_arrows: $TYPE: Propagation opened pull requests for review:\n\$TEXT_FILE_CONTENT",
		'the pull requests, after their emoji, from the file alone');
	is($put[0] && $put[0]{params}{text_file}, 'summary/summary.txt', 'sent from the summary');
	is($put[0] && $put[0]{params}{channel}, '#deploys', 'on the channel');
	ok(!grep({slack_puts($job->{$_})} qw/plan on_success on_failure on_error on_abort/),
		'and nowhere else');

	my $quiet = contract_harness();
	my ($q, $qwhy) = dry_pipeline($quiet);
	ok($q, 'without Slack it compiles') or return diag($qwhy);
	my $qjob  = pipeline_job($q, 'propagate') || {};
	my $qtask = (grep {$_->{task}} plan_steps($qjob->{plan}))[0] || {};
	is_deeply($qtask->{config}{run}{args}, ['propagate'], 'without Slack, propagate alone');
	ok(!$qtask->{config}{outputs}, 'no output');
	ok(!$qjob->{ensure}, 'and no ensure');
};

# A deploy and a redeploy announce their start from inside their own plans,
# after the locks and the gets and just before the task, in a try, so a Slack
# failure cannot stop the deploy.
subtest 'deploy and redeploy announce their start' => sub {
	my $h = contract_harness(config => {%SLACK}, pipeline => {manual => 'true'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);
	my $at    = '$ATC_EXTERNAL_URL/teams/$BUILD_TEAM_NAME/pipelines/$BUILD_PIPELINE_NAME/jobs';
	my $build = "<$at/\$BUILD_JOB_NAME/builds/\$BUILD_NAME|\$BUILD_JOB_NAME #\$BUILD_NAME>";

	# The manual deploy, which only a person can start, names who did; the
	# redeploy, which its queue can start, does not.
	for my $case (
		[$DEPLOY,              ':rocket:',                  'deploying',   ', started by $BUILD_CREATED_BY'],
		["redeploy-$ENV_NAME", ':arrows_counterclockwise:', 'redeploying', ''],
	) {
		my ($job, $emoji, $verb, $by) = @$case;
		my @do = @{((pipeline_job($p, $job) || {})->{plan} || [{}])->[0]{do} || []};
		my ($task) = grep {$do[$_]{task}} 0..$#do;
		my ($try)  = grep {$do[$_]{try}}  0..$#do;
		my ($gets) = grep {$do[$_]{in_parallel}} 0..$#do;
		ok(defined $try, "$job has a try in its plan") or next;
		is($try, $task - 1, "just before its task");
		ok(defined $gets && $gets < $try, "after its gets, which follow its locks");
		my $put = $do[$try]{try} || {};
		is($put->{put}, 'slack', "putting to slack");
		is($put->{params}{text}, "$emoji $TYPE: Concourse started $verb $DN ($build)$by",
			"$job announces its start");
		ok($put->{params}{silent}, 'silently');
		is($put->{params}{channel}, '#deploys', 'on the channel');
	}

	# An automatic deploy, which the pipeline starts as often as a person,
	# names nobody, in its start or its outcome.
	my $auto = contract_harness(config => {%SLACK}, pipeline => {manual => 'false'});
	my ($ap, $awhy) = dry_pipeline($auto);
	ok($ap, 'an automatic environment compiles') or return diag($awhy);
	my $aplan = ((pipeline_job($ap, $DEPLOY) || {})->{plan} || [{}])->[0];
	my ($astart) = map {$_->{try}} grep {$_->{try}} @{$aplan->{do} || []};
	is($astart && $astart->{params}{text}, ":rocket: $TYPE: Concourse started deploying $DN ($build)",
		'an automatic deploy announces its start naming nobody');
	my ($aok) = slack_puts($aplan->{on_success});
	unlike($aok && $aok->{params}{text}, qr/started by/, 'nor its success');

	my $quiet = contract_harness(pipeline => {manual => 'true'});
	my ($q, $qwhy) = dry_pipeline($quiet);
	ok($q, 'without Slack it compiles') or return diag($qwhy);
	ok(!(grep {$_->{try}} @{((pipeline_job($q, $DEPLOY) || {})->{plan} || [{}])->[0]{do} || []}),
		'and no deploy announces its start');
};

subtest 'no Slack, no notifications' => sub {
	my $h = contract_harness(pipeline => {manual => 'true'});
	my ($p, $why) = dry_pipeline($h);
	ok($p, 'the dry apply prints a pipeline') or return diag($why);
	ok(!pipeline_resource($p, 'slack'), 'no slack resource');
	ok(!grep({$_->{name} eq 'slack-notification'} @{$p->{resource_types} || []}), 'nor its type');
	ok(!grep({$_->{name} =~ /^notify-/} @{$p->{jobs} || []}), 'no notify job');
	ok(!grep({slack_puts($_)} @{$p->{jobs} || []}), 'no slack put');
	ok(!branch_get(pipeline_job($p, $DEPLOY))->{passed}, 'no passed');
};

done_testing;
