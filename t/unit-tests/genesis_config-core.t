#!/usr/bin/env perl
use strict;
use warnings;

use lib 't';
use helper;
use Test::Deep;
use Test::Exception;
use Test::Output;

use_ok 'Genesis::Config';

my $tmp = workdir();

subtest 'constructor backward compatibility' => sub {
	# Test old-style positional parameters (backward compatibility)

	# Old style: path only
	my $c1 = Genesis::Config->new("$tmp/test.yml");
	is($c1->path, "$tmp/test.yml", "old style: path only works");
	ok(!$c1->{autosave}, "old style: autosave defaults to false");

	# Old style: path + autosave
	my $c2 = Genesis::Config->new("$tmp/test.yml", 1);
	is($c2->path, "$tmp/test.yml", "old style: path + autosave works");
	ok($c2->{autosave}, "old style: autosave is set");

	# Old style: path + autosave + content
	my $c3 = Genesis::Config->new(undef, 0, {foo => 'bar'});
	is($c3->path, undef, "old style: can have undef path");
	ok(!$c3->{autosave}, "old style: autosave off with content");
	is($c3->get('foo'), 'bar', "old style: content is set");

	# Old style: no args
	my $c4 = Genesis::Config->new();
	is($c4->path, undef, "old style: no args creates empty config");
};

subtest 'constructor new named parameters' => sub {
	# Test new-style named parameters
	# These tests document the planned API for the Genesis::Config refactoring
	# See docs/refactors/genesis_config.md for implementation plan

	SKIP: {
		skip "Hybrid constructor not yet implemented - see docs/refactors/genesis_config.md", 5;

		# New style: path as named param
		my $c1 = Genesis::Config->new(path => "$tmp/test.yml");
		is($c1->path, "$tmp/test.yml", "new style: path param works");

		# New style: path + autosave
		my $c2 = Genesis::Config->new(path => "$tmp/test.yml", autosave => 1);
		is($c2->path, "$tmp/test.yml", "new style: path + autosave works");
		ok($c2->{autosave}, "new style: autosave is set");

		# New style: content
		my $c3 = Genesis::Config->new(content => {foo => 'bar'});
		is($c3->get('foo'), 'bar', "new style: content param works");

		# New style: schema (new feature)
		my $schema = {foo => {type => 'string'}};
		my $c4 = Genesis::Config->new(path => "$tmp/test.yml", schema => $schema);
		is($c4->{schema}, $schema, "new style: schema param is stored");
	}
};

subtest 'basic config creation and loading' => sub {
	my $config_file = "$tmp/test1.yml";

	# Create a config file
	put_file($config_file, <<EOF);
---
foo: bar
number: 42
nested:
  key: value
  array:
    - one
    - two
EOF

	my $config = Genesis::Config->new($config_file);
	ok($config->exists, "config file exists");
	ok(!$config->loaded, "config not loaded until accessed (lazy loading)");

	is($config->get('foo'), 'bar', "can get simple string value");
	ok($config->loaded, "config is loaded after accessing contents");
	is($config->get('number'), 42, "can get numeric value");
	is($config->get('nested.key'), 'value', "can get nested value");
	cmp_deeply($config->get('nested.array'), ['one', 'two'], "can get array value");

	# Check source tracking (new method)
	can_ok($config, 'get_source');
	is($config->get_source('foo'), 'loaded', "value loaded from file has 'loaded' source");
	is($config->get_source('nonexistent'), undef, "nonexistent key has no source");
};

subtest 'setting values explicitly' => sub {
	my $config_file = "$tmp/test2.yml";
	put_file($config_file, "---\nfoo: original\n");

	my $config = Genesis::Config->new($config_file);

	# Set a new value
	$config->set('bar', 'baz');
	is($config->get('bar'), 'baz', "can set and get new value");

	can_ok($config, 'get_source');
	is($config->get_source('bar'), 'set', "explicitly set value has 'set' source");

	# Override existing value
	$config->set('foo', 'modified');
	is($config->get('foo'), 'modified', "can override existing value");

	is($config->get_source('foo'), 'set', "overridden value has 'set' source");

	# Set nested value
	$config->set('nested.deep.key', 'value');
	is($config->get('nested.deep.key'), 'value', "can set nested value");
};

subtest 'environment variable overrides' => sub {
	my $config_file = "$tmp/test3.yml";
	put_file($config_file, "---\nfoo: original\nbar: original\n");

	my $schema = {
		foo => {
			type => 'string',
			envvar => 'TEST_FOO'
		},
		bar => {
			type => 'string'
		}
	};

	# Set environment variable
	local $ENV{TEST_FOO} = 'from_env';

	my $config = Genesis::Config->new($config_file);
	$config->validate($schema);

	is($config->get('foo'), 'from_env', "env var overrides file value");

	can_ok($config, 'get_source');
	is($config->get_source('foo'), 'env', "env override has 'env' source");
	is($config->get_source('bar'), 'loaded', "value without env var has 'loaded' source");

	is($config->get('bar'), 'original', "value without env var is unchanged");
};

subtest 'an envvar may list several names' => sub {
	my $config_file = "$tmp/test-envvar-list.yml";
	put_file($config_file, "---\nfoo: original\n");
	my $schema = {foo => {type => 'string', envvar => [qw(TEST_NEW_NAME TEST_OLD_NAME)]}};

	my $config = Genesis::Config->new($config_file);
	$config->validate($schema);
	is($config->get('foo'), 'original', "file value is used when no name is set");

	{
		local $ENV{TEST_OLD_NAME} = 'from_old';
		my $config = Genesis::Config->new($config_file);
		$config->validate($schema);
		is($config->get('foo'), 'from_old', "the old name is still honored");
		is($config->get_source('foo'), 'env', "and counts as an env source");
	}
	{
		local $ENV{TEST_NEW_NAME} = 'from_new';
		local $ENV{TEST_OLD_NAME} = 'from_old';
		my $config = Genesis::Config->new($config_file);
		$config->validate($schema);
		is($config->get('foo'), 'from_new', "the first name listed wins when both are set");
	}
};

subtest 'the oversized secrets warning can be suppressed by either spelling' => sub {
	require Genesis;
	my $config_file = "$tmp/test-suppress.yml";
	put_file($config_file, "---\nsuppress_warnings:\n  oversized_secrets: false\n");
	my $value = sub {
		my $config = Genesis::Config->new($config_file);
		$config->validate(Genesis::global_config_schema());
		return $config->get('suppress_warnings.oversized_secrets');
	};

	ok(!$value->(), "not suppressed when neither variable is set");
	{
		local $ENV{GENESIS_SUPPRESS_OVERSIZED_SECRETS_WARNING} = 1;
		ok($value->(), "the correctly spelled variable suppresses it");
	}
	{
		local $ENV{GENESIS_SUPRESS_OVERSIZED_SECRETS_WARNING} = 1;
		ok($value->(), "the old misspelled variable still suppresses it");
	}
};

subtest 'a logs entry may use path and on_reuse in place of file' => sub {
	require Genesis;
	my $validates = sub {
		my ($yaml) = @_;
		my $config_file = "$tmp/test-logs.yml";
		put_file($config_file, $yaml);
		my $config = Genesis::Config->new($config_file);
		return eval { $config->validate(Genesis::global_config_schema()); 1 } ? 1 : 0;
	};

	ok($validates->("---\nlogs:\n  - path: ~/logs\n    on_reuse: append\n    lifespan: 5\n"),
		"an entry with path and on_reuse, and no file, is valid");
	ok($validates->("---\nlogs:\n  - level: DEBUG\n"),
		"an entry with neither file nor path is valid");
	ok($validates->("---\nlogs:\n  - file: /tmp/x.log\n    on_reuse: rotate\n"),
		"an entry with file and on_reuse is valid");
	ok(!$validates->("---\nlogs:\n  - path: ~/logs\n    on_reuse: explode\n"),
		"an on_reuse that Genesis does not know is rejected");
};

subtest 'schema defaults' => sub {
	my $config_file = "$tmp/test4.yml";
	put_file($config_file, "---\nfoo: bar\n");

	my $schema = {
		foo => {
			type => 'string'
		},
		with_default => {
			type => 'string',
			default => 'default_value'
		},
		another_default => {
			type => 'number',
			default => 123
		}
	};

	my $config = Genesis::Config->new($config_file);
	$config->validate($schema);

	is($config->get('foo'), 'bar', "explicit value is returned");
	is($config->get('with_default'), 'default_value', "default value is returned");
	is($config->get('another_default'), 123, "numeric default is returned");

	can_ok($config, 'get_source');
	is($config->get_source('foo'), 'loaded', "explicit value has 'loaded' source");
	is($config->get_source('with_default'), 'default', "default value has 'default' source");
	is($config->get_source('another_default'), 'default', "numeric default has 'default' source");
};

subtest 'nested schema defaults with parent defaults' => sub {
	# Test that defaults are applied in nested schemas even when parent has a default
	# Regression test for ui.colors.code.warning_alert not getting default value
	# when ui or ui.colors has a default of {}

	my $schema = {
		some_other => {
			type => 'string'
		},
		ui => {
			type    => 'hash',
			default => {},
			schema  => {
				some_other_setting => {
					type => 'any'
				},
				colors => {
					type    => 'hash',
					default => {},
					schema  => {
						some_other_color => {
							type => 'string'
						},
						code => {
							type        => 'string',
							default     => 'Yb',
							description => 'Color for code blocks in the UI'
						},
						warning_alert => {
							type        => 'string',
							default     => 'kYi',
							description => 'Color for warning messages in the UI'
						}
					}
				}
			}
		}
	};

	# Test 1: No ui key at all
	my $config_file1 = "$tmp/test_nested1.yml";
	put_file($config_file1, "---\nsome_other: value\n");

	my $config1 = Genesis::Config->new($config_file1);
	$config1->validate($schema);

	is($config1->get('ui.colors.code'), 'Yb',
		"nested default applied when ui key missing");
	is($config1->get('ui.colors.warning_alert'), 'kYi',
		"nested default applied when ui key missing");

	# Test 2: ui present but ui.colors missing
	my $config_file2 = "$tmp/test_nested2.yml";
	put_file($config_file2, <<EOF);
---
ui:
  some_other_setting: value
EOF

	my $config2 = Genesis::Config->new($config_file2);
	$config2->validate($schema);

	is($config2->get('ui.colors.code'), 'Yb',
		"nested default applied when ui.colors key missing");
	is($config2->get('ui.colors.warning_alert'), 'kYi',
		"nested default applied when ui.colors key missing");

	# Test 3: ui.colors present but ui.colors.code missing
	my $config_file3 = "$tmp/test_nested3.yml";
	put_file($config_file3, <<EOF);
---
ui:
  colors:
    some_other_color: Rb
EOF

	my $config3 = Genesis::Config->new($config_file3);
	$config3->validate($schema);

	is($config3->get('ui.colors.code'), 'Yb',
		"nested default applied when ui.colors.code key missing");
	is($config3->get('ui.colors.warning_alert'), 'kYi',
		"nested default applied when ui.colors.warning_alert key missing");

	# Test 4: ui.colors.code present but ui.colors.warning_alert missing
	my $config_file4 = "$tmp/test_nested4.yml";
	put_file($config_file4, <<EOF);
---
ui:
  colors:
    code: Gb
EOF

	my $config4 = Genesis::Config->new($config_file4);
	$config4->validate($schema);

	is($config4->get('ui.colors.code'), 'Gb',
		"explicit value used when present");
	is($config4->get('ui.colors.warning_alert'), 'kYi',
		"nested default applied for sibling key when one child is explicit");

	# Test 5: ui explicitly set to {} in file
	my $config_file5 = "$tmp/test_nested5.yml";
	put_file($config_file5, <<EOF);
---
ui: {}
EOF

	my $config5 = Genesis::Config->new($config_file5);
	$config5->validate($schema);

	is($config5->get('ui.colors.code'), 'Yb',
		"nested default applied when ui explicitly {} in file");
	is($config5->get('ui.colors.warning_alert'), 'kYi',
		"nested default applied when ui explicitly {} in file");

	# Test 6: ui.colors explicitly set to {} in file
	my $config_file6 = "$tmp/test_nested6.yml";
	put_file($config_file6, <<EOF);
---
ui:
  colors: {}
EOF

	my $config6 = Genesis::Config->new($config_file6);
	$config6->validate($schema);

	is($config6->get('ui.colors.code'), 'Yb',
		"nested default applied when ui.colors explicitly {} in file");
	is($config6->get('ui.colors.warning_alert'), 'kYi',
		"nested default applied when ui.colors explicitly {} in file");
};

subtest 'priority resolution: env > set > loaded > default' => sub {
	my $config_file = "$tmp/test5.yml";
	put_file($config_file, <<EOF);
---
only_file: from_file
set_and_file: from_file
env_and_file: from_file
env_set_file: from_file
EOF

	my $schema = {
		only_file => { type => 'string' },
		set_and_file => { type => 'string' },
		env_and_file => { type => 'string', envvar => 'TEST_ENV_FILE' },
		env_set_file => { type => 'string', envvar => 'TEST_ENV_SET_FILE' },
		only_default => { type => 'string', default => 'default_val' },
		set_and_default => { type => 'string', default => 'default_val' },
		env_and_default => { type => 'string', default => 'default_val', envvar => 'TEST_ENV_DEFAULT' }
	};

	local $ENV{TEST_ENV_FILE} = 'from_env';
	local $ENV{TEST_ENV_SET_FILE} = 'from_env';
	local $ENV{TEST_ENV_DEFAULT} = 'from_env';

	my $config = Genesis::Config->new($config_file);
	$config->set('set_and_file', 'from_set');
	$config->set('env_set_file', 'from_set');
	$config->set('set_and_default', 'from_set');
	$config->validate($schema);

	# Priority tests
	is($config->get('only_file'), 'from_file', "file value when only source");
	is($config->get('set_and_file'), 'from_set', "set overrides file");
	is($config->get('env_and_file'), 'from_env', "env overrides file");
	is($config->get('env_set_file'), 'from_env', "env overrides set (which overrides file)");
	is($config->get('only_default'), 'default_val', "default when no other source");
	is($config->get('set_and_default'), 'from_set', "set overrides default");
	is($config->get('env_and_default'), 'from_env', "env overrides default");

	# Source tests
	can_ok($config, 'get_source');
	is($config->get_source('only_file'), 'loaded', "correct source for file-only");
	is($config->get_source('set_and_file'), 'set', "correct source for set override");
	is($config->get_source('env_and_file'), 'env', "correct source for env override");
	is($config->get_source('env_set_file'), 'env', "correct source for env > set");
	is($config->get_source('only_default'), 'default', "correct source for default-only");
	is($config->get_source('set_and_default'), 'set', "correct source for set > default");
	is($config->get_source('env_and_default'), 'env', "correct source for env > default");
};

subtest 'save behavior - only explicit values' => sub {
	my $config_file = "$tmp/test6.yml";
	put_file($config_file, "---\noriginal: value\n");

	my $schema = {
		original => { type => 'string' },
		with_default => { type => 'string', default => 'default_value' },
		with_env => { type => 'string', envvar => 'TEST_SAVE_ENV' },
		explicit_set => { type => 'string' }
	};

	local $ENV{TEST_SAVE_ENV} = 'from_env';

	my $config = Genesis::Config->new($config_file);
	$config->set('explicit_set', 'set_value');
	$config->validate($schema);

	# Verify all values are accessible
	is($config->get('original'), 'value', "original value accessible");
	is($config->get('with_default'), 'default_value', "default value accessible");
	is($config->get('with_env'), 'from_env', "env value accessible");
	is($config->get('explicit_set'), 'set_value', "set value accessible");

	# Save and reload
	$config->save();
	my $reloaded = Genesis::Config->new($config_file);

	# Check what was actually saved
	ok($reloaded->has('original'), "original value was saved");
	ok($reloaded->has('explicit_set'), "explicitly set value was saved");
	ok(!$reloaded->has('with_default'), "default value was NOT saved");
	ok(!$reloaded->has('with_env'), "env override was NOT saved");

	is($reloaded->get('original'), 'value', "saved original value is correct");
	is($reloaded->get('explicit_set'), 'set_value', "saved set value is correct");
};

subtest 'modifying loaded values' => sub {
	my $config_file = "$tmp/test7.yml";
	put_file($config_file, "---\nfoo: original\nbar: original\n");

	my $config = Genesis::Config->new($config_file);

	can_ok($config, 'get_source');
	SKIP: {
		skip "get_source() not yet implemented", 1;
		is($config->get_source('foo'), 'loaded', "initial source is 'loaded'");
	}

	# Modify a loaded value
	$config->set('foo', 'modified');

	is($config->get('foo'), 'modified', "value is modified");

	SKIP: {
		skip "get_source() not yet implemented", 1;
		is($config->get_source('foo'), 'set', "source changes to 'set' after modification");
	}

	# Save and verify
	$config->save();
	my $reloaded = Genesis::Config->new($config_file);

	is($reloaded->get('foo'), 'modified', "modified value persists after save");
	is($reloaded->get('bar'), 'original', "unmodified value remains unchanged");
};

subtest 'contents methods' => sub {
	my $config_file = "$tmp/test8.yml";
	put_file($config_file, "---\nloaded_key: loaded_value\n");

	my $schema = {
		loaded_key => { type => 'string' },
		default_key => { type => 'string', default => 'default_value' },
		env_key => { type => 'string', envvar => 'TEST_CONTENTS_ENV' },
		set_key => { type => 'string' }
	};

	local $ENV{TEST_CONTENTS_ENV} = 'env_value';

	my $config = Genesis::Config->new($config_file);
	$config->set('set_key', 'set_value');
	$config->validate($schema);

	# get_all() should return all effective values
	can_ok($config, 'get_all');
	my $all = $config->get_all();
	cmp_deeply($all, {
		loaded_key => 'loaded_value',
		default_key => 'default_value',
		env_key => 'env_value',
		set_key => 'set_value'
	}, "get_all() includes all sources");

	# _explicit_contents() should only return loaded/set values (what gets saved)
	can_ok($config, '_explicit_contents');
	SKIP: {
		skip "_explicit_contents() not yet implemented", 1;
		my $explicit = $config->_explicit_contents();
		cmp_deeply($explicit, {
			loaded_key => 'loaded_value',
			set_key => 'set_value'
		}, "_explicit_contents() excludes defaults and env vars (private method)");
	}

	# _contents() returns internal structure with source tracking
	SKIP: {
		skip "source tracking not yet implemented", 1;
		my $internal = $config->_contents();
		ok(ref($internal->{loaded_key}) eq 'HASH', "internal structure uses hash for tracking");
	}
	SKIP: {
		skip "source tracking not yet implemented", 1;
		my $internal = $config->_contents();
		is($internal->{loaded_key}{value}, 'loaded_value', "internal structure has value");
	}
	SKIP: {
		skip "source tracking not yet implemented", 1;
		my $internal = $config->_contents();
		is($internal->{loaded_key}{source}, 'loaded', "internal structure has source");
	}
};

subtest 'has() and is_set() methods' => sub {
	my $config_file = "$tmp/test9.yml";
	put_file($config_file, "---\nexplicit: value\n");

	my $schema = {
		explicit => { type => 'string' },
		with_default => { type => 'string', default => 'default_value' },
		with_env => { type => 'string', envvar => 'TEST_HAS_ENV' },
		missing => { type => 'string' }
	};

	local $ENV{TEST_HAS_ENV} = 'env_value';

	my $config = Genesis::Config->new($config_file);
	$config->validate($schema);

	# has() returns true for any value from any source (loaded/set/env/default)
	ok($config->has('explicit'), "has() returns true for explicit value");
	ok($config->has('with_default'), "has() returns true for value with default");
	ok($config->has('with_env'), "has() returns true for value from env var");
	ok(!$config->has('missing'), "has() returns false for missing value");

	# is_set() only checks loaded/set values (not env or defaults)
	can_ok($config, 'is_set');
	ok($config->is_set('explicit'), "is_set() returns true for explicit value");
	ok(!$config->is_set('with_default'), "is_set() returns false for default-only value");
	ok(!$config->is_set('with_env'), "is_set() returns false for env-only value");
	ok(!$config->is_set('missing'), "is_set() returns false for missing value");

	# Test after setting a value
	$config->set('with_default', 'now_set');
	ok($config->is_set('with_default'), "is_set() returns true after explicitly setting a defaulted value");
};

subtest 'validation does not modify explicit contents' => sub {
	my $config_file = "$tmp/test10.yml";
	put_file($config_file, "---\nfoo: bar\n");

	my $schema = {
		foo => { type => 'string' },
		with_default => { type => 'string', default => 'default_value' }
	};

	my $config = Genesis::Config->new($config_file);

	can_ok($config, '_explicit_contents');
	# Get explicit contents before validation
	my $before = $config->_explicit_contents();
	cmp_deeply($before, { foo => 'bar' }, "explicit contents before validation");

	$config->validate($schema);

	# Get explicit contents after validation
	my $after = $config->_explicit_contents();
	cmp_deeply($after, { foo => 'bar' }, "explicit contents unchanged after validation");

	# Validate for subsequent tests (always needed to populate defaults)
	$config->validate($schema);

	# But default is accessible
	is($config->get('with_default'), 'default_value', "default value is accessible after validation");

	# And save doesn't include defaults
	$config->save();
	my $saved_content = get_file($config_file);
	like($saved_content, qr/foo:.*bar/s, "saved file contains explicit value");
	unlike($saved_content, qr/with_default/s, "saved file does not contain default value");
};

subtest 'path() method' => sub {
	my $config_file = "$tmp/test11.yml";
	put_file($config_file, "---\nfoo: bar\n");

	my $config = Genesis::Config->new($config_file);
	is($config->path, $config_file, "path() returns config file path");

	my $config_no_path = Genesis::Config->new();
	is($config_no_path->path, undef, "path() returns undef for config without path");
};

subtest 'exists() method' => sub {
	my $existing_file = "$tmp/existing.yml";
	my $nonexistent_file = "$tmp/nonexistent.yml";

	put_file($existing_file, "---\nfoo: bar\n");

	my $existing = Genesis::Config->new($existing_file);
	ok($existing->exists, "exists() returns true for existing file");

	my $nonexistent = Genesis::Config->new($nonexistent_file);
	ok(!$nonexistent->exists, "exists() returns false for non-existent file");

	my $no_path = Genesis::Config->new();
	ok(!$no_path->exists, "exists() returns false for config without path");
};

subtest 'loaded() method' => sub {
	my $config_file = "$tmp/test12.yml";
	put_file($config_file, "---\nfoo: bar\n");

	my $config = Genesis::Config->new($config_file);
	ok(!$config->loaded, "loaded() returns false before accessing contents");

	$config->get('foo');
	ok($config->loaded, "loaded() returns true after loading from file");

	my $new_config = Genesis::Config->new();
	$new_config->set('key', 'value');
	ok(!$new_config->loaded, "loaded() returns false for in-memory only config");
};

subtest 'changed() method' => sub {
	my $config_file = "$tmp/test13.yml";
	put_file($config_file, "---\nfoo: original\n");

	my $config = Genesis::Config->new($config_file);
	$config->get('foo'); # Load the file

	ok(!$config->changed, "changed() returns false after loading");

	$config->set('foo', 'modified');
	ok($config->changed, "changed() returns true after modification");

	$config->save();
	ok(!$config->changed, "changed() returns false after saving");

	$config->set('bar', 'new');
	ok($config->changed, "changed() returns true after adding new key");
};

subtest 'clear() method' => sub {
	my $config_file = "$tmp/test14.yml";
	put_file($config_file, <<EOF);
---
foo: bar
nested:
  key: value
  array:
    - one
    - two
EOF

	my $config = Genesis::Config->new($config_file);

	ok($config->has('foo'), "key exists before clear");
	$config->clear('foo');
	ok(!$config->has('foo'), "key removed after clear");

	ok($config->has('nested.key'), "nested key exists before clear");
	$config->clear('nested.key');
	ok(!$config->has('nested.key'), "nested key removed after clear");

	ok($config->changed, "config is changed after clear");
};

subtest 'replace() method' => sub {
	my $config_file = "$tmp/test15.yml";
	put_file($config_file, "---\nold: value\n");

	my $old_config = Genesis::Config->new($config_file);
	$old_config->get('old'); # Load it

	my $new_config = Genesis::Config->new();
	$new_config->set('new', 'value');
	$new_config->set('another', 'value');

	$new_config->replace($old_config);

	# Check the file was updated
	my $reloaded = Genesis::Config->new($config_file);
	ok(!$reloaded->has('old'), "old key is gone after replace");
	ok($reloaded->has('new'), "new key exists after replace");
	ok($reloaded->has('another'), "another new key exists after replace");
};

subtest 'show_diff() method' => sub {
	my $config_file = "$tmp/test16.yml";
	put_file($config_file, <<EOF);
---
foo: original
bar: value
EOF

	my $config = Genesis::Config->new($config_file);
	$config->set('foo', 'modified');
	$config->set('baz', 'new');

	# show_diff emits its result through info() (STDERR).  Capture
	# and assert on the message instead of letting it leak into the
	# prove progress line.
	my $out = stderr_from {
		lives_ok { $config->show_diff() } "show_diff() doesn't die";
	};
	like($out, qr/(No differences found|Differences between existing)/,
		"show_diff() emits either the diff or the no-diff banner");

	# Compare with another config
	my $other_config = Genesis::Config->new();
	$other_config->set('foo', 'different');
	my $out2 = stderr_from {
		lives_ok { $config->show_diff($other_config) } "show_diff(other) doesn't die";
	};
	like($out2, qr/(No differences found|Differences between existing)/,
		"show_diff(other) emits either the diff or the no-diff banner");
};

# show_diff used to call spruce_diff in scalar context, which yields the last
# element of its return list (stderr, usually undef), so every comparison
# reported no differences.
subtest 'show_diff() reports what spruce_diff found' => sub {
	plan tests => 7;
	my $config = Genesis::Config->new();
	$config->set('foo', 'modified');
	my $other = Genesis::Config->new();
	$other->set('foo', 'original');

	no warnings qw(redefine once);
	my @result;
	local *Genesis::Config::spruce_diff = sub { return @result };

	@result = ('', 0, undef);
	my $out = stderr_from { $config->show_diff($other) };
	like($out, qr/No differences found between existing and updated configuration/,
		'rc 0 says there are no differences');

	@result = ("foo\n  ± value change\n  - original\n  + modified", 1, undef);
	$out = stderr_from { $config->show_diff($other) };
	like($out, qr/Differences between existing and updated configuration:/, 'rc 1 says there are differences');
	like($out, qr/\+ modified/, 'and shows them');
	unlike($out, qr/No differences found/, 'and does not claim there are none');

	@result = ("unable to parse data from saved: yaml: line 1: did not find expected node content", 2, undef);
	lives_ok { $out = stderr_from { $config->show_diff($other) } } 'a spruce failure does not die';
	like($out, qr/could not compare.*unable to parse data from saved/si, 'it warns with what spruce said');
	unlike($out, qr/No differences found|Differences between/, 'and reports neither outcome');
};

subtest 'get() with default parameter' => sub {
	my $config = Genesis::Config->new();
	$config->set('existing', 'value');

	is($config->get('existing', 'default'), 'value', "get() returns actual value when it exists");
	is($config->get('missing', 'default'), 'default', "get() returns default when key is missing");
	ok(!$config->has('missing'), "get() with default doesn't set the value");

	# Test set_if_missing parameter (4th argument)
	my $result = $config->get('auto_set', 'default_value', 1);
	is($result, 'default_value', "get() with set_if_missing returns default");
	ok($config->has('auto_set'), "get() with set_if_missing creates the key");
	is($config->get('auto_set'), 'default_value', "auto-set key has correct value");
};

subtest 'set() with save parameter' => sub {
	my $config_file = "$tmp/test17.yml";
	put_file($config_file, "---\nfoo: bar\n");

	my $config = Genesis::Config->new($config_file);
	$config->get('foo'); # Load it

	$config->set('new_key', 'new_value', 1); # save=1

	# File should be updated immediately
	my $reloaded = Genesis::Config->new($config_file);
	is($reloaded->get('new_key'), 'new_value', "set() with save=1 persists immediately");
};

subtest 'clear() with save parameter' => sub {
	my $config_file = "$tmp/test18.yml";
	put_file($config_file, "---\nfoo: bar\nbaz: qux\n");

	my $config = Genesis::Config->new($config_file);
	$config->get('foo'); # Load it

	$config->clear('foo', 1); # save=1

	# File should be updated immediately
	my $reloaded = Genesis::Config->new($config_file);
	ok(!$reloaded->has('foo'), "clear() with save=1 persists immediately");
	ok($reloaded->has('baz'), "other keys remain after clear");
};

subtest 'validation preserves source tracking for normalized values' => sub {
	# Test that when validation normalizes values (hasharray, boolean, etc),
	# the source tracking is preserved (not marked as 'set')

	# Hasharray normalization test - reproduces the deployment_roots issue
	my $config_file = "$tmp/test19.yml";
	put_file($config_file, "---\nroots:\n- label: path/to/root\n");

	my $config = Genesis::Config->new($config_file);

	# Schema that converts hasharray format
	my $schema = {
		roots => {
			type => 'array',
			subtype => 'hasharray',
		}
	};

	$config->validate($schema);

	# After validation, the value should still be tracked as 'loaded'
	is($config->get_source('roots'), 'loaded', "hasharray normalization preserves 'loaded' source");

	# Boolean normalization test
	my $config_file2 = "$tmp/test20.yml";
	put_file($config_file2, "---\nenabled: yes\n");

	my $config2 = Genesis::Config->new($config_file2);

	my $schema2 = {
		enabled => {
			type => 'boolean',
		}
	};

	$config2->validate($schema2);

	# After validation, the value should still be tracked as 'loaded'
	is($config2->get_source('enabled'), 'loaded', "boolean normalization preserves 'loaded' source");
};

subtest 'YAML special value handling' => sub {
	# Test that YAML keywords and special characters are properly quoted
	# when saved and correctly parsed when loaded

	my $config_file = "$tmp/test_yaml_special.yml";
	my $config = Genesis::Config->new($config_file);

	# Set various YAML-special string values
	$config->set('string_true', 'true');
	$config->set('string_false', 'false');
	$config->set('string_yes', 'yes');
	$config->set('string_no', 'no');
	$config->set('string_null', 'null');
	$config->set('string_array', '[this is not an array]');
	$config->set('string_hash', '{this is not a hash}');
	$config->set('actual_null', undef);
	$config->save();

	# Reload config from disk to verify proper serialization/deserialization
	my $config2 = Genesis::Config->new($config_file);

	is($config2->get('string_true'), 'true', "string 'true' preserved as string");
	is($config2->get('string_false'), 'false', "string 'false' preserved as string");
	is($config2->get('string_yes'), 'yes', "string 'yes' preserved as string");
	is($config2->get('string_no'), 'no', "string 'no' preserved as string");
	is($config2->get('string_null'), 'null', "string 'null' preserved as string");
	is($config2->get('string_array'), '[this is not an array]', "string that looks like array preserved");
	is($config2->get('string_hash'), '{this is not a hash}', "string that looks like hash preserved");
	is($config2->get('actual_null'), undef, "undef preserved as null");

	# Verify file contents have proper quoting
	my $config_content = get_file($config_file);
	like($config_content, qr/string_true:\s+['"]true['"]/, "string 'true' is quoted in file");
	like($config_content, qr/string_false:\s+['"]false['"]/, "string 'false' is quoted in file");
	like($config_content, qr/string_yes:\s+['"]yes['"]/, "string 'yes' is quoted in file");
	like($config_content, qr/string_no:\s+['"]no['"]/, "string 'no' is quoted in file");
	like($config_content, qr/string_null:\s+['"]null['"]/, "string 'null' is quoted in file");
	like($config_content, qr/string_array:\s+['"][^'"]*\[/, "string array is quoted in file");
	like($config_content, qr/string_hash:\s+['"][^'"]*\{/, "string hash is quoted in file");
	like($config_content, qr/actual_null:\s+(null|~)/, "undef written as unquoted null (null or ~)");
};

subtest 'partial deep hash override preserves other branches' => sub {
	# Test that setting a deep nested value doesn't lose other branches
	# This validates the flatten→merge→unflatten approach in _explicit_contents()

	my $config_file = "$tmp/test_partial_override.yml";
	put_file($config_file, <<EOF);
---
top:
  branch1:
    leaf1: value1
    leaf2: value2
  branch2:
    leaf3: value3
    leaf4: value4
EOF

	# Load config and override one deep leaf
	my $config = Genesis::Config->new($config_file);
	$config->set('top.branch1.leaf2', 'overridden');
	$config->save();

	# Reload and verify all values preserved
	my $config2 = Genesis::Config->new($config_file);
	is($config2->get('top.branch1.leaf1'), 'value1', "unmodified leaf in same branch preserved");
	is($config2->get('top.branch1.leaf2'), 'overridden', "overridden leaf has new value");
	is($config2->get('top.branch2.leaf3'), 'value3', "unmodified leaf in different branch preserved");
	is($config2->get('top.branch2.leaf4'), 'value4', "another unmodified leaf in different branch preserved");
};

subtest 'replace() preserves prev_config autosave' => sub {
	my $config_file = "$tmp/test15b.yml";
	put_file($config_file, "---\nold: value\n");

	my $old_config = Genesis::Config->new($config_file, 1); # autosave=1
	$old_config->get('old'); # Load it

	my $new_config = Genesis::Config->new();
	$new_config->set('new', 'value');

	$new_config->replace($old_config);

	is($old_config->{autosave}, 1, "prev_config autosave is preserved after replace");
	is($new_config->{autosave}, 1, "new config inherits prev_config autosave");
};

subtest '_load() with explicit path argument' => sub {
	my $alt_file = "$tmp/test_alt_load.yml";
	put_file($alt_file, "---\nalt_key: alt_value\n");

	# Config object with no path of its own
	my $config = Genesis::Config->new();
	$config->_load($alt_file);

	is($config->get('alt_key'), 'alt_value', "_load with explicit path loads from that file");
};

subtest 'validate() integer type accepts zero and rejects leading zeros' => sub {
	my $config = Genesis::Config->new(undef, 0, {count => 0});
	my $schema = { count => { type => 'integer' } };

	ok(eval { $config->validate($schema); 1 }, "integer type accepts 0");
	is($config->get('count'), 0, "zero value is preserved after validation");

	my $config2 = Genesis::Config->new(undef, 0, {count => -0});
	ok(eval { $config2->validate($schema); 1 }, "integer type accepts -0");

	my $config3 = Genesis::Config->new(undef, 0, {count => 42});
	ok(eval { $config3->validate($schema); 1 }, "integer type accepts positive integer");

	my $config4 = Genesis::Config->new(undef, 0, {count => -7});
	ok(eval { $config4->validate($schema); 1 }, "integer type accepts negative integer");

	my $config5 = Genesis::Config->new(undef, 0, {count => '007'});
	throws_ok(
		sub { $config5->validate($schema) },
		qr/expected an integer/,
		"integer type rejects leading-zero string 007"
	);

	my $config6 = Genesis::Config->new(undef, 0, {count => '0123'});
	throws_ok(
		sub { $config6->validate($schema) },
		qr/expected an integer/,
		"integer type rejects leading-zero string 0123"
	);
};

subtest 'conditional required (polymorphic)' => sub {
	local $ENV{NOCOLOR} = 1;
	my $schema = {
		mode => {type => 'string', required => 1},
		target => {type => 'string', required => 'mode'},
		url => {type => 'string', required => {mode => 'remote'}},
		port => {type => 'number', required => {mode => 'remote'}},
	};

	# mode=local, no target → fails (required => 'mode' means required when mode is truthy)
	my $c1 = Genesis::Config->new(undef, 0, {mode => 'local'});
	throws_ok(
		sub { $c1->validate($schema) },
		qr/target: missing required key/,
		"required => 'sibling': fails when sibling is truthy and key missing"
	);

	# mode=local, target present, no url → ok (url only required when mode eq 'remote')
	my $c2 = Genesis::Config->new(undef, 0, {mode => 'local', target => '/tmp'});
	lives_ok(
		sub { $c2->validate($schema) },
		"required => {mode => 'remote'}: passes when mode is 'local'"
	);

	# mode=remote, target present, no url → fails
	my $c3 = Genesis::Config->new(undef, 0, {mode => 'remote', target => 'srv1'});
	throws_ok(
		sub { $c3->validate($schema) },
		qr/url: missing required key/,
		"required => {mode => 'remote'}: fails when mode is 'remote' and key missing"
	);

	# mode=remote, all present → passes
	my $c4 = Genesis::Config->new(undef, 0, {mode => 'remote', target => 'srv1', url => 'http://x', port => 8080});
	lives_ok(
		sub { $c4->validate($schema) },
		"required => {mode => 'remote'}: passes when all keys present"
	);

	# required => 0 means not required
	my $schema2 = {
		name => {type => 'string', required => 0},
	};
	my $c5 = Genesis::Config->new(undef, 0, {});
	lives_ok(
		sub { $c5->validate($schema2) },
		"required => 0 means not required"
	);
};

subtest 'set() coerces string values to their schema type' => sub {
	my $schema = {
		enabled => {type => 'boolean', default => Genesis::Config::FALSE()},
		count   => {type => 'integer'},
		name    => {type => 'string'},
		nested  => {type => 'hash', schema => {
			on => {type => 'boolean'},
		}},
	};

	my $c = Genesis::Config->new("$tmp/coerce.yml");
	$c->validate($schema);

	# Values arriving from a command line are always strings, and every
	# non-empty string is true in Perl -- 'false' most of all.
	$c->set('enabled', 'false');
	ok(!$c->get('enabled'), "the string 'false' becomes a false boolean");

	$c->set('enabled', 'true');
	ok($c->get('enabled'), "the string 'true' becomes a true boolean");

	# is() compares as strings, so '42' and 42 look identical; encoding is
	# what reveals whether the value would persist quoted.
	$c->set('count', '42');
	like(JSON::PP->new->encode({v => $c->get('count')}), qr/"v":42[,}]/,
		"a numeric string becomes a number, not a quoted string");

	$c->set('name', 'false');
	is($c->get('name'), 'false', "a string-typed key keeps the literal text");

	$c->set('nested.on', 'no');
	ok(!$c->get('nested.on'), "coercion follows a dotted path into a sub-schema");
};

subtest 'set() coercion respects union types' => sub {
	my $schema = {
		maybe_str  => {type => 'string||null'},
		maybe_bool => {type => 'boolean||null'},
		maybe_int  => {type => 'integer||null'},
	};

	my $c = Genesis::Config->new("$tmp/coerce-union.yml");
	$c->validate($schema);

	# 'false' is a perfectly good string, so a union admitting strings
	# keeps it verbatim rather than guessing at a boolean.
	$c->set('maybe_str', 'false');
	is($c->get('maybe_str'), 'false', "string||null keeps the literal text");

	$c->set('maybe_bool', 'false');
	ok(!$c->get('maybe_bool'), "boolean||null still coerces to a boolean");

	$c->set('maybe_int', '7');
	like(JSON::PP->new->encode({v => $c->get('maybe_int')}), qr/"v":7[,}]/,
		"integer||null still coerces to a number");

	# The only way to express null on a command line.
	$c->set('maybe_str', 'null');
	ok(!defined($c->get('maybe_str')), "the literal 'null' becomes undef when the union allows it");
};

subtest 'clear() on a nested key keeps its siblings' => sub {
	my $path = "$tmp/clear-nested.yml";
	put_file($path, <<'EOF');
---
ci:
  enabled: true
  provider:
    type: manual
deployment_type: test-kit
EOF

	my $c = Genesis::Config->new($path);
	$c->clear('ci.enabled');

	ok(!$c->has('ci.enabled'), "the cleared key is gone");
	is($c->get('ci.provider.type'), 'manual', "its sibling survives");
	is($c->get('deployment_type'), 'test-kit', "unrelated keys survive");

	# What gets written back is the explicit view, so an empty parent left
	# behind in set_values would erase the branch on save.
	my $explicit = $c->_explicit_contents;
	is($explicit->{ci}{provider}{type}, 'manual',
		"the sibling is still in what would be persisted");
};

subtest 'an unknown key lists the expected keys sorted (T383)' => sub {
	my $path = "$tmp/unknown-sorted.yml";
	put_file($path, "---\nzeta: 1\nblock:\n  bogus: 1\n");
	my $schema = {
		mango  => {type => 'string'}, apple => {type => 'string'},
		kiwi   => {type => 'string'},
		block  => {type => 'hash', schema => {
			yew => {type => 'string'}, ash => {type => 'string'}, oak => {type => 'string'},
		}},
	};
	my @errors = Genesis::Config->new($path)->problems($schema);
	my ($top)    = grep {/zeta/}  @errors;
	my ($nested) = grep {/bogus/} @errors;
	like($top, qr/expected one of apple, block, kiwi, mango$/, 'the top-level keys, sorted');
	like($nested, qr/expected one of ash, oak, yew$/, 'and a block\'s keys, sorted');
};

# Proves T521: a schema can mark a key retired, whichever keys are retired
# at the time (D185).  The schema is this row's own for that reason.
subtest 'a key marked retired is refused in its own words and never offered (T521)' => sub {
	plan tests => 4;

	my $schema = {
		apple => {type => 'string'},
		plum  => {type => 'any', retired => 1, check => sub {'is no longer read: it is apple now.'}},
		block => {type => 'hash', schema => {
			ash => {type => 'string'},
			elm => {type => 'any', retired => 1, check => sub {'is no longer read: it is ash now.'}},
		}},
	};
	my $problems = sub {
		[map {Genesis::Term::csprintf('%s', $_)}
			Genesis::Config->new(undef, 0, $_[0])->problems($schema)];
	};

	is_deeply($problems->({plum => 'x'}), ['plum: is no longer read: it is apple now.'],
		'a retired key is refused with what its own check says');
	is_deeply($problems->({block => {elm => 'x'}}), ['block.elm: is no longer read: it is ash now.'],
		'and so is one inside a block');
	like($problems->({zeta => 1})->[0], qr/expected one of apple, block$/,
		'a retired key is not among those an unknown key is offered');
	like($problems->({block => {bogus => 1}})->[0], qr/expected one of ash$/,
		"nor among a block's");
};

subtest 'a scalar where a hash belongs names the keys the hash takes (T400)' => sub {
	my $path = "$tmp/expected-hash.yml";
	put_file($path, "---\nblock: a-string\n");
	my $schema = {block => {type => 'hash', schema => {
		yew => {type => 'string'}, ash => {type => 'string'},
	}}};
	my ($error) = Genesis::Config->new($path)->problems($schema);
	like(Genesis::Term::csprintf('%s', $error), qr/^block: expected a hash, with keys ash, yew$/,
		'the hash and its keys, sorted');
};

subtest 'clear() reaches a parent already read' => sub {
	# A load's validation reads the whole pipeline block before genesis config
	# clears a key beneath it, so the parent's cached answer must go too, as
	# set() already sees to; otherwise --unset of a nested key is ignored.
	my $path = "$tmp/clear-cached-parent.yml";
	put_file($path, <<'EOF');
---
pipeline:
  vault:
    url: https://vault.example.com
    auth: secret/ci/pipeline:approle
EOF

	my $c = Genesis::Config->new($path);
	ok(exists $c->get('pipeline.vault')->{auth}, 'the parent is read with the key in it');
	ok(exists $c->get('pipeline')->{vault}{auth}, 'and so is the grandparent');
	$c->clear('pipeline.vault.auth');
	ok(!exists $c->get('pipeline.vault')->{auth}, 'the parent no longer answers the cleared key');
	ok(!exists $c->get('pipeline')->{vault}{auth}, 'nor does the grandparent');
};

subtest 'clear() retracts a default alongside the value' => sub {
	my $path = "$tmp/clear-default.yml";
	put_file($path, <<'EOF');
---
deployment_type: test-kit
pipeline:
  provider:
    type: concourse
EOF

	my $c = Genesis::Config->new($path);
	$c->validate({
		deployment_type => {type => 'string'},
		pipeline => {
			type   => 'hash',
			schema => {
				provider => {
					type   => 'hash',
					schema => {
						type => {type => 'string'},
						team => {type => 'string', default => 'main'},
					}
				}
			}
		},
	});
	is($c->get('pipeline.provider.team'), 'main',
		"validate fills the default the schema declares");
	is($c->get_source('pipeline.provider.team'), 'default',
		"and the default is where it came from");

	# A removal has to be a removal in every source.  A default the
	# departing schema wrote outliving the value it was filled from is a
	# key nobody asked for, which the next validation reports as unknown.
	$c->clear('pipeline.provider');

	ok(!$c->has('pipeline.provider.team'),
		"clearing the parent retracts the filled default too");
	ok(!$c->has('pipeline.provider'),
		"and the block itself is gone");
	is($c->get('deployment_type'), 'test-kit', "unrelated keys survive");
};

subtest 'validate() twice keeps the nested defaults its schema declares' => sub {
	my $path = "$tmp/revalidate-default.yml";
	put_file($path, <<'EOF');
---
deployment_type: test-kit
pipeline:
  provider:
    type: concourse
EOF

	my $schema = {
		deployment_type => {type => 'string'},
		pipeline => {
			type   => 'hash',
			schema => {
				provider => {
					type   => 'hash',
					schema => {
						type => {type => 'string'},
						team => {type => 'string', default => 'main'},
					}
				}
			}
		},
	};

	my $c = Genesis::Config->new($path);
	$c->validate($schema);
	is($c->get('pipeline.provider.team'), 'main',
		"the first validation fills the nested default");

	# Reading the parent hash warms the value cache for it, which is where
	# a second validation reads the parent from when it decides whether a
	# sub-key still wants filling.  Nothing is dropped between the two
	# walks now, so what the cache answers and what the stores hold are
	# the same thing, and the row proves the default survives the round
	# rather than being filled afresh.
	my $block = $c->get('pipeline.provider');
	is($block->{team}, 'main', "and the parent hash carries it");

	$c->validate($schema);
	is($c->get_all->{pipeline}{provider}{team}, 'main',
		"the second validation fills the nested default again");
	is($c->get_source('pipeline.provider.team'), 'default',
		"and it is still a default rather than a key nobody wrote");
	is($c->get('pipeline.provider.type'), 'concourse',
		"the value the operator wrote is untouched");
};

subtest 'clear() beneath a scalar default is a no-op' => sub {
	my $path = "$tmp/clear-under-scalar.yml";
	put_file($path, <<'EOF');
---
deployment_type: test-kit
EOF

	my $c = Genesis::Config->new($path);
	$c->validate({
		deployment_type => {type => 'string'},
		manifest_store  => {type => 'string', default => 'hybrid'},
	});
	is($c->get_source('manifest_store'), 'default',
		"the schema fills a scalar default");

	# Nothing is stored beneath a scalar, so there is nothing there to
	# remove.  Walking the default store for such a key has to pass over it
	# rather than treat the scalar it meets on the way down as a fault.
	lives_ok {$c->clear('manifest_store.sub')}
		"clearing a key beneath a scalar default does not bail";
	is($c->get('manifest_store'), 'hybrid',
		"and the scalar default is left where it was");
	is($c->get('deployment_type'), 'test-kit', "as are unrelated keys");
};

subtest 'a key with several types takes what any one takes, and refuses the rest (T367)' => sub {
	plan tests => 6;

	# creator_version's own declaration, which the load judges every file by.
	my $schema = {v => {type => 'semver||"(development)"||"Unknown"'}};
	my $problems = sub {
		my ($value, $with) = @_;
		return [Genesis::Config->new(undef, 0, {v => $value})->problems($with // $schema)];
	};

	is_deeply($problems->('3.2.0'), [], 'a release takes the first type');
	is_deeply($problems->('3.2.0-rc.28+pipeline.abc'), [], 'a packed build takes it too');
	is_deeply($problems->('(development)'), [], 'a literal takes the second');
	is_deeply($problems->('Unknown'), [], 'and the third');
	like(join('', @{$problems->('garbage')}), qr/v.*expected one of/,
		'a value no type takes is refused, naming the types');

	# 5 is both a string and a number, and matching more than one type is
	# still matching one.
	is_deeply($problems->(5, {v => {type => 'string||number'}}), [],
		'a value every type takes is taken');
};

done_testing;

# vim: ts=2 sw=2 sts=2 noet fdm=marker foldlevel=1 nu
