#!/usr/bin/env perl
use strict;
use warnings;

use lib 'lib';
use lib 't';
use helper;

use Test::More;
use Test::Exception;

use Genesis;
use_ok 'Service::Vault';

$ENV{GENESIS_OUTPUT_COLUMNS} = 80;
$ENV{GENESIS_VAULT_CONFIRM_WRITES} = '0';

# One rule for a joined path:key, in has, get and set.
#
# A secret's key can be named in the path, as `secret/myapp:password`, where
# no key is passed as an argument of its own.  The three methods read that
# form the same way and refuse the same shapes:
#
#   - exactly one colon, with a path before it and a key after;
#   - `:key`, `path:` and `a:b:c` are refused, naming the method and the
#     argument, before safe is asked anything;
#   - with the key as its own argument, has and get take the path as it is
#     written, colons included.
#
# has lost the joined form when it was made strict: it read the whole
# argument as a path, colon and all, found nothing stored there, and
# answered no.  A caller acts on no, so a kit that asked whether a key was
# there quietly took the branch for a key that was not.  Reading the form
# changes nothing about what has answers: yes, no, or it raises.

# A stand-in for the safe binary.  It holds one secret, secret/myapp, with
# the keys password and user, says in safe's words that any other path holds
# nothing, and records what it was asked.
my $FAKE_SAFE = 0;
my $CALLS;
sub fake_safe_path {
	my ($body) = @_;
	my $dir = workdir('fake-safe-'.++$FAKE_SAFE);
	$CALLS = "$dir/calls";
	put_file("$dir/safe", "#!/bin/bash\necho \"\$*\" >> '$CALLS'\n$body\n");
	chmod(0755, "$dir/safe");
	return "$dir:$ENV{PATH}";
}
sub calls { -f $CALLS ? split("\n", get_file($CALLS)) : () }
sub asked { my ($verb) = @_; map {s/^.*?\b\Q$verb\E\s+//r} grep {/(?:^|\s)\Q$verb\E\s/} calls() }

my $HOLDS = <<'EOS';
p="${@: -1}"
case " $* " in
	*' get '*)
		if [[ "$p" == "secret/myapp" ]]; then printf 'password: hunter2\nuser: admin\n'; exit 0; fi
		printf '!! no secret exists at path `%s`\n' "${p#/}" >&2; exit 1 ;;
esac
exit 0
EOS
my $REFUSED = q{printf 'Error making API request.\n\nCode: 403. Errors:\n\n* 1 error occurred:\n\t* permission denied\n' >&2; exit 1};

sub vault { Service::Vault->new('https://vault.example.com:8200', 'test-vault', 1, '', undef, '/secret/') }

my @MALFORMED = (
	[':password',      'no path before the colon'],
	['secret/myapp:',  'no key after the colon'],
	['secret:my:app',  'more than one colon'],
);

subtest 'has reads a joined path:key' => sub {
	local $ENV{PATH} = fake_safe_path($HOLDS);
	is(vault()->has('secret/myapp:password'), 1, 'a key the secret holds is there');
	is_deeply([asked('get')], ['secret/myapp'], 'safe is asked for the secret, not for a path with a colon in it');
	is(vault()->has('secret/myapp:token'), 0, 'a key the secret does not hold is not');
	is(vault()->has('secret/other:password'), 0, 'nor is a key of a secret that is not stored');
};

subtest 'has still raises on a joined path:key it cannot check' => sub {
	local $ENV{PATH} = fake_safe_path($REFUSED);
	my $answer = 'unset';
	throws_ok { $answer = vault()->has('secret/myapp:password') } qr/permission denied; HTTP status 403/,
		'a refusal is raised';
	is($answer, 'unset', 'and no answer comes back');
};

subtest 'get reads a joined path:key' => sub {
	local $ENV{PATH} = fake_safe_path($HOLDS);
	is(vault()->get('secret/myapp:password'), 'hunter2', 'a key the secret holds is returned');
	is(vault()->get('secret/myapp:token'), undef, 'a key it does not hold is undef');
	is(vault()->get('secret/other:password'), undef, 'and so is a key of a secret that is not stored');
};

subtest 'set writes a joined path:key' => sub {
	local $ENV{PATH} = fake_safe_path($HOLDS);
	vault()->set('secret/myapp:token', 'abc123');
	is_deeply([asked('set')], ['secret/myapp token=abc123'], 'the key is taken from the path');
};

for my $method (qw/has get set/) {
	subtest "$method refuses a joined argument that is not one path and one key" => sub {
		for my $case (@MALFORMED) {
			my ($arg, $why) = @$case;
			local $ENV{PATH} = fake_safe_path($HOLDS);
			my @args = $method eq 'set' ? ($arg, 'value') : ($arg);
			throws_ok { vault()->$method(@args) }
				qr/\b\Q$method\E was given.*\Q$arg\E.*exactly one colon/s,
				"$why is refused, naming $method and the argument";
			is_deeply([calls()], [], "$why: safe is asked nothing");
		}
	};
}

subtest 'the three refuse in the same words' => sub {
	my (%rule, %hint);
	for my $method (qw/has get set/) {
		local $ENV{PATH} = fake_safe_path($HOLDS);
		eval { vault()->$method('secret:my:app', $method eq 'set' ? ('value') : ()) };
		my $said = "$@" =~ s/\n.*//sr =~ s/\b\Q$method\E was given/METHOD was given/r;
		($rule{$method}, $hint{$method}) = $said =~ /\A(.*? a key after\.)\s*(.*)\z/s;
	}
	like($rule{has}, qr/METHOD was given secret:my:app, which is not one path and one key/, 'has states the rule');
	is($rule{get}, $rule{has}, 'get states it in the same words');
	is($rule{set}, $rule{has}, 'and so does set');

	# has and get take a path that holds a colon when the key is passed
	# beside it, and say so.  set has no such form, so it does not.
	like($hint{$_}, qr/pass the key as its own argument/, "$_ says how to name a path that holds a colon")
		for qw/has get/;
	is($hint{set}, '', 'set, which has no such form, does not');
};

subtest 'with the key as its own argument, the path is taken as written' => sub {
	local $ENV{PATH} = fake_safe_path($HOLDS);
	is(vault()->has('secret/my:app', 'password'), 0, 'has checks a path holding a colon, and it is not stored');
	is_deeply([asked('get')], ['secret/my\:app'], 'asking safe for that path, its colon escaped so safe does not split it');

	local $ENV{PATH} = fake_safe_path($HOLDS);
	is(vault()->get('secret/my:app', 'password'), undef, 'get reads a path holding a colon the same way');
	is_deeply([asked('get')], ['secret/my\:app'], 'with its colon escaped');

	local $ENV{PATH} = fake_safe_path($HOLDS);
	lives_ok { vault()->has('secret:my:app', 'password') } 'several colons are no error where the key is its own argument';
};

# The callers that pass one argument through.
subtest 'safe_path_exists answers for a joined path:key' => sub {
	local $ENV{PATH} = fake_safe_path($HOLDS);
	my $current = vault();
	no warnings 'redefine';
	local *Service::Vault::current = sub { $current };
	use warnings 'redefine';
	ok(Genesis::safe_path_exists('secret/myapp:password'), 'a key that is there is found');
	ok(!Genesis::safe_path_exists('secret/myapp:token'), 'and one that is not is not');
};

subtest 'clear removes a joined path:key that is there' => sub {
	local $ENV{PATH} = fake_safe_path($HOLDS);
	vault()->clear('secret/myapp:password');
	is_deeply([asked('rm')], ['-f secret/myapp:password'],
		'safe rm is reached, where a has that answered no skipped it as nothing to clear');
};

done_testing;
