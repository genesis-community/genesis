package Service::Github;
use strict;
use warnings;

use Genesis;
use Genesis::UI;
use Genesis::Term qw/csprintf/;
use Service::Github::Host;

use JSON::PP;
use Time::HiRes qw/gettimeofday/;
use Digest::SHA qw/sha1_hex/;

use constant {
	DEFAULT_DOMAIN => 'github.com',
	DEFAULT_ORG    => 'genesis-community',
	DEFAULT_TLS    => 'yes'
};
### Class Methods {{{

# new - create a default github kit provider {{{
sub new {
	my ($class, %config) = @_;
	my $tls = $config{tls} || DEFAULT_TLS;
	$tls = "skip" unless $tls =~ /^(no|yes|skip)$/;

	my $creds;
	if ($ENV{GITHUB_USER} && $ENV{GITHUB_AUTH_TOKEN}) {
		$creds = "$ENV{GITHUB_USER}:$ENV{GITHUB_AUTH_TOKEN}";
	} elsif ($ENV{GITHUB_AUTH_TOKEN}) {
		$creds ="Bearer $ENV{GITHUB_AUTH_TOKEN}"
	}
	# A client built for a repository's host is called at that host's API and
	# judges its answers (D119); one built without a host keeps api.<domain>.
	bless({
		domain => $config{domain} || DEFAULT_DOMAIN,
		org    => $config{org}    || DEFAULT_ORG,
		host   => defined $config{host} ? lc $config{host} : undef,
		creds  => $creds,
		tls    => $tls,
		label  => $config{label}
	}, $class);
}

# }}}
# cli_path - the gh command line on the path, where there is one {{{
sub cli_path {
	my ($gh) = grep {-f $_ && -x _} map {"$_/gh"} grep {length} split /:/, $ENV{PATH} // '';
	return $gh;
}

# }}}
# cli_token - the token the gh command line holds for a host, where it has one {{{
sub cli_token {
	my ($class, $host) = @_;
	my $gh = $class->cli_path or return undef;

	my ($out, $rc) = run({output => 'conceal', stderr => 0},
		$gh, 'auth', 'token', (defined $host && length $host ? ('--hostname', $host) : ()));
	return undef if $rc;
	$out = ($out // '') =~ s/\A\s+|\s+\z//gr;
	return length $out ? $out : undef;
}

# }}}
# }}}

### Instance Methods {{{

# get_authorized_user - returns the authorized user for the PAT {{{
sub get_authorized_user {
	my ($self) = @_;
	my $list = wantarray;
	my $missed = sub {return $list ? (undef, $_[0]) : undef};
	return unless $self->{creds};
	return '' unless $self->{creds} =~ /^Bearer (.+)$/ || $self->{creds} =~ /^([^:]+):(.+)$/;

	my $url = $self->base_url . "/user";
	my ($code, $msg, $data);
	# A host that does not answer as GitHub dies with its refusal, which goes
	# back as the why still a refusal.
	eval {($code, $msg, $data) = $self->_api("GET", $url, undef, undef, 0, $self->{creds}); 1}
		or return $missed->($@ || "the request to $url failed");
	return $missed->(sprintf("GitHub answered %s for %s", $msg || $code // 'nothing', $url))
		unless ($code // 0) == 200;
	my $user_info = eval {load_json($data)};
	return $missed->(sprintf("GitHub's answer for %s could not be read as JSON%s",
		$url, $@ ? ": $@" : '')) unless ref($user_info) eq 'HASH';
	return $user_info->{login};
}

# }}}
# check - checks the availability of this provider {{{
sub check {
	my ($self, $url, $ref) = @_;
	my $status;
	$url ||= $self->repos_url;
	$ref ||= $url;
	my ($code, $msg) = curl("HEAD", $url, undef, undef, 0, $self->{creds});
	if ($code == 404) {
		$status =  "Could not find $ref; are you able to route to the Internet?\n";
	} elsif ($code == 403) {
		$status = "Access forbidden trying to reach $ref; throttling may be in effect.  Set your GITHUB_USER and GITHUB_AUTH_TOKEN to prevent throttling.\n";
	} elsif ($code != 200) {
		$status = "Could not read $ref at $url; returned ($code):\n ".$msg."\n";
	}
	return wantarray ? ($code,$status) : $status;
}

# }}}
# label - description of the current github connection, defaults to domain/org {{{
sub label {
	return $_[0]->{label} || $_[0]->{domain}."/".$_[0]->{org};
}

# }}}
# repos_url - The url required to fetch the repos for this provider {{{
sub repos_url {
	my ($self, $page) = @_;
	my $url = sprintf("%s/users/%s/repos", $self->base_url, $self->{org});
	$url .= "?page=$page" if $page;
	return $url;
}

# }}}
# releases_url - The url required to fetch the list of releases for a given kit on this provider {{{
sub releases_url {
	my ($self, $name, $page) = @_;
	my $url = sprintf("%s/repos/%s/%s/releases",$self->base_url,$self->{org},$name);
	$url .= "?page=$page" if $page;
	return $url;
}
# }}}
# release_version_urls - The urls required to fetch the release information for a specific version of a kit on this provider {{{
sub release_version_urls {
	my ($self, $name, $version) = @_;
	# Iterate over release tag urls, with and without the 'v' prefix
	$version =~ s/^v//;
	return [
		map {
			sprintf("%s/repos/%s/%s/releases/tags/%s",$self->base_url,$self->{org},$name,$_)
		} ($version, "v$version")
	];
}
# }}}
# base_url - the base url under which all requests are made {{{
sub base_url {
	my ($self) = @_;
	return Service::Github::Host::base_for($self->{host}) if defined $self->{host};
	sprintf("%s://api.%s", ($self->{tls} eq 'no' ? "http" : "https"), $self->{domain});
}

# }}}
# _api - one call, judged by the host's answer {{{
#
# Takes and answers what Genesis::curl does.  A client built for a host other
# than github.com records the host from an answer carrying GitHub's headers,
# and an answer without them, or a 410, clears the host and is asked once
# more.  A second answer without them is refused at CONFIG.  GitHub's own 404
# is the API answering and goes to the caller, and a call that got no answer
# is not asked again (D119, noted 2026-10-13).
sub _api {
	my ($self, @args) = @_;
	my @answer = curl(@args);
	my $host = $self->{host};
	return @answer unless defined $host && $host ne 'github.com';

	for my $retry (0, 1) {
		my ($code, $line, undef, $headers) = @answer;
		return @answer if $code == 599;
		if (Service::Github::Host::is_github($headers) && ($retry || $code != 410)) {
			Service::Github::Host::record($host, $headers);
			return @answer;
		}
		Service::Github::Host::forget($host);
		Service::Github::Host::refuse($host, $args[1], $line) if $retry;
		@answer = curl(@args);
	}
}

# }}}
# repos - contents of the github orgs repos {{{
sub repos {
	my ($self,$refresh) = @_;
	unless (defined($self->{_repos}) && !$refresh) {
		my $status = $self->check;
		bail $status."\n" if $status;

		$self->{_repos} = [];
		my $page = 1;
		while (1) {
			my ($code, $msg, $data) = curl("GET", $self->repos_url($page), undef, undef, 0, $self->{creds});
			my $results;
			eval {
				$results = load_json($data);
				1
			} or bail("Failed to read repository information from #M{%s} org: %s", $self->label, $@);
			last unless ref($results) eq "ARRAY" && scalar(@$results) > 0;
			push @{$self->{_repos}}, @$results;
			$page++;
		}
	}
	return $self->{_repos};
}

# }}}
# repo_names - return a list of repositories under the organization {{{
sub repo_names {
	my ($self, $filter) = @_;
	$filter ||= qr/.*/;
	return [
		grep {$_ =~ $filter}
		map  {$_->{name}}
		@{$self->repos}
	];
}

# }}}
# releases - retrieves a list of releases for a repository {{{
sub releases {
	my ($self, $name, $prefix) = @_;

	bail("Missing repository name") unless $name;

	$prefix //='';

	$self->{_releases} ||= {};
	unless (defined($self->{_releases}{$name})) {
		my $url = $self->releases_url($name);
		my ($code, $status) = $self->check($url);
		if ($code == 404) {
			# Check if kit exists, for a better error message
			bail("No repository named #C{%s} exists under #M{%s}", $name, $self->label)
				if (! grep {$_ eq $name} @{$self->repo_names});
		}
		bail "$status"."\n" if $status;
		trace "About to get releases from Github";

		$self->get_release_info($name, label => $self->label, prefix => $prefix);
	}

	return @{$self->{_releases}{$name}};
}

# }}}
# get_release_info - fetch all release information for the given repository {{{
sub get_release_info {
	my ($self, $name, %opts) = @_;
	my ($code,$msg,$data,$headers,@results);
	my $prefix = $opts{prefix} // '';
	my $label =  $opts{label} || $self->label || "repository #C{$name}";
	my $fatal = $opts{fatal} if defined($opts{fatal});
	my $get_versions = exists($opts{versions});
	my $versions = ($opts{versions}//[]) if $get_versions;
	my $suppress_output = exists($opts{msg}) && ! defined($opts{msg});
	my $suppress_errors = $opts{suppress_errors} // 0;

	return $self->{_releases}{$name}
		if (defined($self->{_releases}{$name}) && !$get_versions);

	bug(
		"Must specify at least one version to retrieve when using the 'versions' option"
	) if $get_versions && !@$versions;

	my $time = gettimeofday;
	if (exists($opts{msg})) {
		info {pending=>1}, $opts{msg} unless $suppress_output;
	} else {
		info({pending=>1},
			"%s%setrieving list of %s releases for #M{%s} kit on #C{%s}",
			$prefix, $prefix ? 'r' : 'R',
			$get_versions ? 'requested' : 'available',
			$name, $label
		)
	}

	my $urls = $get_versions
		? $self->release_version_urls($name, $versions->[0])
		: [$self->releases_url($name)];

	my $pages = 0;
	my @retrieved_versions = ();
	my @errors;
	while (1) {
		if ($get_versions && $self->{_release_versions}{$name}{$versions->[0]}) {
			push @retrieved_versions, shift @$versions;
			last unless @$versions;
			next;
		}

		last unless @$urls;
		my $url = shift @$urls;

		($code, $msg, $data, $headers) = curl("GET", $url, undef, undef, 0, $self->{creds});
		$msg =~ s/\s*$//;
		if ($code != 200) {
			if ($code == 404 && $get_versions) {
				if ($url =~ /v\Q$versions->[0]\E/) {
					next;
				}
			}
			bail(
				"Failed to retrieve release information for #M{%s}; Github responded with a #R{%s} status:\n#y{%s}\n\nURL: %s",
				$get_versions ? $name.'/'.$versions->[0] : $name,
				$code, $msg, $url
			) if $fatal;

			error(
				"Could not find %s release information - got %s status from Github.",
				$get_versions ? $name.'/'.$versions->[0] : $name, $code
			) unless $suppress_output || $suppress_errors;
			push @errors, {
				code => $code,
				data => $data,
				url  => $url,
				msg  => $msg eq $code
					? csprintf(
						"Failed to retrieve release information for #M{%s}; Github responded with a #R{%s} status:\n#y{%s}\n\nURL: %s",
						$get_versions ? $name.'/'.$versions->[0] : $name,
						$code,  $data, $url
					): $msg
				}
		}
		my $results;
		eval {$results = load_json($data); 1};
		if (my $err = $@) {
			my $err_msg = "Failed to read releases information from Github: $err";
			bail($err_msg) if $fatal;
			push @errors, $err_msg;
		}

		info({pending=>1}, '.') unless $suppress_output;
		$pages++;
		if ($get_versions) {
			$self->{_release_versions}{$name}{$versions->[0]} = $results;
			push @retrieved_versions, shift @$versions;
			last unless @$versions;
			$urls = $self->release_version_urls($name, $versions->[0] =~ s/^v?/v/r);
			next
		} else {
			if (ref($results) eq 'ARRAY') {
				push(@results, @{$results});
			} elsif (defined $results) {
				push @errors, {
					code => $code,
					data => $data,
					url  => $url // '',
					msg  => "Unexpected non-array response from Github"
				};
			}
			my ($links) = grep {$_ =~ s/^Link: //i} split(/[\r\n]+/, $headers);
			last unless $links;
			$url = (grep {$_ =~ s/^<(.*)>; rel="next"/$1/} split(', ', $links))[0];
			last unless $url;
			push @$urls, $url;
		}

	}
	info(
		"#G{ done}".pretty_duration(gettimeofday - $time, 0.5*$pages, 1.5*$pages)
	) unless $suppress_output;

	return ($get_versions
		? [map {$self->{_release_versions}{$name}{$_}} @retrieved_versions]
		: ($self->{_releases}{$name} = \@results),
		\@errors
	)
}

# }}}
# versions - retrieves a list of versions for the given repository name{{{
sub versions {
	my ($self, $name, %opts) = @_;

	# If specific version is specified, normalize it, and don't filter out drafts
	# or prereleases
	if ($opts{version}) {
		if ($opts{version} eq 'latest') {
			$opts{latest} = 1;
			$opts{version} = undef;
		} else {
			$opts{version} =~ s/^v//;
			$opts{include_drafts} = $opts{include_prereleases} = 1;
		}
	}

	my @releases =
		grep {!$opts{version}   || $_->{tag_name} =~qr/^v?$opts{version}$/}
		grep {!$_->{draft}      || $opts{'include_drafts'}}
		grep {!$_->{prerelease} || $opts{'include_prereleases'}}
		$self->releases($name);

	if (defined $opts{latest}) {
		my $latest = $opts{latest} || 1;
		my @versions = (reverse sort by_semver (map {$_->{tag_name}} @releases))[0..($latest-1)];
		@releases = grep {my $v = $_->{tag_name}; grep {$_ eq $v} @versions} @releases;
	}
	my $asset_filter=$opts{"asset_filter"} || qr/^$name$/;
	return map {
		my $r = $_;
		(my $v = $r->{tag_name}) =~ s/^v//;
		(my $af = $asset_filter) =~ s/\[#version#\]/$v/;
		my $asset = (grep {$_->{name} =~ $af} @{$r->{assets}})[0];
		scalar({
			version    => $v,
			body       => $r->{body},
			draft      => !!$r->{draft},
			prerelease => !!$r->{prerelease},
			date       => $r->{published_at} || $r->{created_at},
			url        => $asset->{browser_download_url} || "",
			filename   => $asset->{name} || ""
		});
	} @releases;
}
# fetch_release - fetches the release tarball for the specified version of the given repository {{{
sub fetch_release {
	my ($self, $name, $version, $path, $force) = @_;

	if (!defined($version) || $version eq 'latest') {
		# Better to call `latest_version` prior to this, but this is a safety valve.
		$version = $self->latest_version_of($name);
		bail("No latest version of $name repository found with a downloadable release")
			unless $version;
	} else {
		$version =~ s/^v//;
	}

	my $version_info = (
		grep {$_->{version} eq $version}
		$self->versions($name, include_drafts => 1, include_prereleases => 1)
	)[0];
	bail(
		"Release %s/%s was not found",
		$name, $version
	) unless $version_info && ref($version_info) eq 'HASH';

	my $url = $version_info->{url};
	bail(
		"Release %s/%s was found but is missing its resource url.\n".
		"It may have been revoked (see release notes below):\n\n%s\n",
		$name, $version, $version_info->{body}
	) unless $url;

	info({pending => 1},
		"Downloading v%s of #M{%s} from #C{%s} ... ",
		$version,$name,$self->label
	);
	my ($code, $msg, $data) = curl("GET", $url);
	bail(
		"Failed to download %s/%s from %s: returned a %s status code\n",
		$name, $version, $self->label, $code
	) unless $code == 200;
	info "#G{done.}";

	my $file = "$path/$version_info->{filename}";
	if (-f $file) {
		if (! $force) {
			my $old_data = slurp($file);
			if (sha1_hex($data) eq sha1_hex($old_data)) {
				warning(
					"Exact same release already exists under #C{%s} - no change.\n",
					humanize_path($path)
				);
				exit 0
			} else {
				error "Release $name/$version already exists, but is different!";
				die_unless_controlling_terminal;
				my $overwrite = prompt_for_boolean("Do you want to overwrite the existing file with the content downloaded from\n$self->{label}",0);
				bail "Aborted!\n" unless $overwrite;
			}
		}
		chmod_or_fail(0600, $file);
	}
	mkfile_or_fail($file, 0444, $data);

	# TODO: Add to gt
	debug("downloaded release #M{%s}/#C{%s}: %s bytes", $name, $version, length($data));

	return ($name,$version,$file);
}
# }}}
# latest_version_of - The actual version for the latest release of the given repository {{{
sub latest_version_of {
	my ($self, $name, %opts) = @_;
	bail("Missing name for retrieving release") unless $name;
	my $version = (
		grep {$_->{url}}
		$self->versions($name, latest => 1, include_drafts => $opts{include_drafts}, include_prereleases => $opts{include_prereleases})
	)[0];
	return $version && $version->{version};
}

# }}}
# get_user_ssh_keys - fetch SSH public keys for a user {{{
sub get_user_ssh_keys {
	my ($self, $username) = @_;
	bail("Missing username for SSH key retrieval") unless $username;

	# Validate username format (GitHub/GitLab compatible)
	# GitHub: 1-39 chars, alphanumeric or hyphens, cannot start/end with hyphen
	# GitLab: more permissive, but we use stricter GitHub rules for safety
	bail("Invalid username format: $username")
		unless $username =~ /^[a-zA-Z0-9](?:[a-zA-Z0-9]|-(?=[a-zA-Z0-9])){0,38}$/;

	# Construct URL for .keys endpoint (works for GitHub, GitLab, Gitea, etc.)
	my $url = sprintf("%s://%s/%s.keys",
		($self->{tls} eq 'no' ? "http" : "https"),
		$self->{domain},
		$username
	);

	my ($code, $msg, $data) = curl(
		"GET", $url, undef, undef,
		$self->{tls} eq 'skip' ? 1 : 0,
		$self->{creds}
	);

	# Handle HTTP errors
	return (undef, "User '$username' not found on $self->{domain}") if $code == 404;
	return (undef, "Rate limit exceeded (HTTP 403). Set GITHUB_AUTH_TOKEN to increase limit.") if $code == 403;
	return (undef, "HTTP Error $code: $msg") if $code != 200;

	# Parse and validate SSH keys
	my @valid_keys =
		grep { $self->validate_ssh_key($_) }
		grep { /\S/ }
		split /\n/, $data;

	return (\@valid_keys, undef);
}

# }}}
# validate_ssh_key - validate SSH public key format {{{
sub validate_ssh_key {
	my ($self, $key) = @_;
	return 0 unless defined $key;
	return $key =~ /^(ssh-rsa|ssh-dss|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)\s+[A-Za-z0-9+\/]+[=]{0,3}(\s+.+)?$/;
}

# }}}
# pulls_url - URL for the GitHub pull requests API {{{
#
#   $gh->pulls_url('org/repo')         # list endpoint
#   $gh->pulls_url('org/repo', 42)     # single-PR endpoint
sub pulls_url {
	my ($self, $owner_repo, $number) = @_;
	my $url = sprintf("%s/repos/%s/pulls", $self->base_url, $owner_repo);
	$url .= "/$number" if defined $number;
	return $url;
}

# }}}
# list_prs - list pull requests for a repository {{{
#
# Options:
#   state  - 'open' (default), 'closed', or 'all'
#   head   - filter by head branch (bare branch name; owner: prefix added automatically)
#   base   - filter by base (target) branch
#
# Returns an arrayref of PR objects from the GitHub API.
sub list_prs {
	my ($self, $owner_repo, %opts) = @_;
	bail("Missing owner/repo for list_prs") unless $owner_repo;

	my $state = $opts{state} || 'open';
	my $url   = $self->pulls_url($owner_repo) . "?state=$state&per_page=100";
	$url .= "&base=" . $opts{base} if $opts{base};
	# GitHub requires owner:branch format for cross-fork head filter
	if ($opts{head}) {
		my ($owner) = split m{/}, $owner_repo;
		$url .= "&head=$owner:$opts{head}";
	}

	my @all_prs;
	while ($url) {
		my ($code, $msg, $data, $headers) = $self->_api("GET", $url, undef, undef, 0, $self->{creds});
		bail(
			"Failed to list pull requests for #C{%s}: %s",
			$owner_repo, _failure($code, $msg, $data)
		) unless $code == 200;

		my $page;
		eval { $page = load_json($data); 1 }
			or bail("Failed to parse pull request list from GitHub: %s", $@);
		push @all_prs, @$page if ref($page) eq 'ARRAY';

		$url = _next_page($headers);
	}
	return \@all_prs;
}

# }}}
# _next_page - the URL the Link header names as the next one, if any {{{
#
# GitHub pages every list endpoint and names the next page in a Link header
# rather than in the body, so a reader that takes the first answer whole acts
# on a prefix of the truth.  Both list readers walk with this.
sub _next_page {
	my ($headers) = @_;
	return undef unless $headers;

	my ($link_hdr) = grep { s/^Link:\s*//i } split /[\r\n]+/, $headers;
	return undef unless $link_hdr;

	my ($next) = grep { s/^<(.*)>; rel="next"$/$1/ } split /,\s*/, $link_hdr;
	return $next;
}

# }}}
# pr_reviews - the reviews on one pull request, oldest first {{{
#
# What a reviewer decided is what decides whether the run rebuilds a pull
# request branch or freezes it, so it is read before the arm touches the
# branch.  The API answers every review in submission order, and the caller
# takes the newest decisive one, because a comment-only review neither
# approves nor asks for changes.
#
# Every page is walked, the way the pull request list is walked.  Submission
# order puts the newest review last, so a reader that took one page whole
# would act on an older decision than the one that stands.
sub pr_reviews {
	my ($self, $owner_repo, $number) = @_;
	bail("Missing owner/repo for pr_reviews") unless $owner_repo;
	bail("Missing PR number for pr_reviews")  unless defined $number;

	my $url = $self->pulls_url($owner_repo, $number) . '/reviews?per_page=100';

	my @all;
	while ($url) {
		my ($code, $msg, $data, $headers) =
			$self->_api("GET", $url, undef, undef, 0, $self->{creds});
		bail(
			"Failed to read the review state of pull request #%d for #C{%s}: %s",
			$number, $owner_repo, _failure($code, $msg, $data)
		) unless $code == 200;

		my $page;
		eval { $page = load_json($data); 1 }
			or bail("Failed to parse the review list from GitHub: %s", $@);
		push @all, @$page if ref($page) eq 'ARRAY';

		$url = _next_page($headers);
	}
	return \@all;
}

# }}}
# closed_prs - the closed pull requests for a branch, merged and unmerged {{{
#
# The supersedes list names the closed-unmerged attempts and quotes whoever
# asked for the change, and the recovery reads a merged one's body, so all
# three come from here.
#
# The review is attached only where something reads one, which is the entries
# nobody merged.  The pull request branch is reused for every delivery, so this
# list is every pull request ever opened on that branch, and a review request
# apiece would make one propagate run cost as much as the repository's whole
# history.  Ten environments with fifty closed pull requests each would spend
# five hundred of an authenticated five thousand an hour.  A merged entry is
# read for its marker, its body, and its merged_at, and never for its review.
sub closed_prs {
	my ($self, $owner_repo, $base, $head) = @_;
	bail("Missing owner/repo for closed_prs") unless $owner_repo;
	bail("Missing base branch for closed_prs")
		unless defined $base && length $base;

	my %opts = (state => 'closed', base => $base);
	$opts{head} = $head if defined $head && length $head;

	my $prs = $self->list_prs($owner_repo, %opts);
	$prs = [ grep { ($_->{head}{ref} // '') eq $head } @$prs ]
		if defined $head && length $head;

	for my $pr (@$prs) {
		$pr->{merged_at} //= undef;
		next if $pr->{merged_at};
		$self->_attach_review($owner_repo, $pr);
	}
	return $prs;
}

# }}}
# open_prs - list open PRs against a base branch (head optional) {{{
#
# Semantic wrapper around list_prs for the rolling-branch PR
# propagation flow.  Caller decides what 0/1/many means; this
# method just returns the filtered list with state=open enforced.
#
#   $gh->open_prs($owner_repo, $base)           # all open PRs targeting $base
#   $gh->open_prs($owner_repo, $base, $head)    # filtered to PRs from $head
#
# Returns an arrayref.  When $head is provided the server-side filter
# is applied AND a defensive grep filters the response (in case the
# API surfaces unrelated results from pagination edge cases or fork
# heads).  Every entry that comes back carries merged_at and the
# newest decisive review, which is what the caller acts on.
sub open_prs {
	my ($self, $owner_repo, $base, $head) = @_;
	bail("Missing owner/repo for open_prs") unless $owner_repo;
	bail("Missing base branch for open_prs") unless defined $base && length $base;

	my %opts = (state => 'open', base => $base);
	$opts{head} = $head if defined $head && length $head;

	my $prs = $self->list_prs($owner_repo, %opts);
	# Defensive: ensure every returned PR actually has head=$head.
	# Pagination, fork heads, or future API changes could surface
	# unrelated PRs; this grep keeps the contract tight.
	$prs = [ grep { ($_->{head}{ref} // '') eq $head } @$prs ]
		if defined $head && length $head;

	$self->_attach_review($owner_repo, $_) for @$prs;
	return $prs;
}

# }}}
# _attach_review - merged_at and the newest decisive review, on one entry {{{
#
# The run acts on what a reviewer decided, so the wrapper attaches it rather
# than leaving each caller to fetch it, and the recovery needs merged_at,
# which the list endpoint gives on every entry.  A COMMENTED or a DISMISSED
# review is neither an approval nor a request for changes, so it never
# decides an arm.
sub _attach_review {
	my ($self, $owner_repo, $pr) = @_;

	$pr->{merged_at} //= undef;
	my $decisive;
	for my $r (@{$self->pr_reviews($owner_repo, $pr->{number})}) {
		my $state = uc($r->{state} // '');
		next unless $state eq 'APPROVED' || $state eq 'CHANGES_REQUESTED';
		$decisive = {
			state    => $state eq 'APPROVED' ? 'approved' : 'changes requested',
			reviewer => $r->{user}{login},
			body     => $r->{body} // '',
			at       => $r->{submitted_at},
		};
	}
	$pr->{review} = $decisive;
	return $pr;
}

# }}}
# create_pr - create a pull request {{{
#
# Required options: head (source branch), base (target branch), title
# Optional:         body
#
# Returns the PR object (hashref) from the GitHub API.
sub create_pr {
	my ($self, $owner_repo, %opts) = @_;
	bail("Missing owner/repo for create_pr")  unless $owner_repo;
	bail("Missing head branch for create_pr") unless $opts{head};
	bail("Missing base branch for create_pr") unless $opts{base};
	bail("Missing title for create_pr")       unless $opts{title};

	my $payload = JSON::PP->new->encode({
		title => $opts{title},
		body  => $opts{body} // '',
		head  => $opts{head},
		base  => $opts{base},
	});

	my ($code, $msg, $data) = $self->_api(
		"POST", $self->pulls_url($owner_repo),
		{'Content-Type' => 'application/json'}, $payload, 0, $self->{creds}
	);
	bail(
		"Failed to create pull request for #C{%s}: %s",
		$owner_repo, _failure($code, $msg, $data)
	) unless $code == 201;

	my $pr;
	eval { $pr = load_json($data); 1 }
		or bail("Failed to parse create_pr response from GitHub: %s", $@);
	return $pr;
}

# }}}
# update_pr - update an existing pull request {{{
#
# opts: title, body, state ('open' or 'closed')
#
# Returns the updated PR object.
sub update_pr {
	my ($self, $owner_repo, $number, %opts) = @_;
	bail("Missing owner/repo for update_pr") unless $owner_repo;
	bail("Missing PR number for update_pr")  unless defined $number;

	my %update;
	$update{title} = $opts{title} if defined $opts{title};
	$update{body}  = $opts{body}  if defined $opts{body};
	$update{state} = $opts{state} if defined $opts{state};

	my $payload = JSON::PP->new->encode(\%update);
	my ($code, $msg, $data) = $self->_api(
		"PATCH", $self->pulls_url($owner_repo, $number),
		{'Content-Type' => 'application/json'}, $payload, 0, $self->{creds}
	);
	bail(
		"Failed to update pull request #%d for #C{%s}: %s",
		$number, $owner_repo, _failure($code, $msg, $data)
	) unless $code == 200;

	my $pr;
	eval { $pr = load_json($data); 1 }
		or bail("Failed to parse update_pr response from GitHub: %s", $@);
	return $pr;
}

# }}}
# rulesets_url - URL for the GitHub repository rulesets API {{{
#
#   $gh->rulesets_url('org/repo')       # list and create endpoint
#   $gh->rulesets_url('org/repo', 7)    # single-ruleset endpoint
sub rulesets_url {
	my ($self, $owner_repo, $id) = @_;
	my $url = sprintf("%s/repos/%s/rulesets", $self->base_url, $owner_repo);
	$url .= "/$id" if defined $id;
	return $url;
}

# }}}
# repository - what the host says of one repository, and of this token's access {{{
sub repository {
	my ($self, $owner_repo) = @_;
	bail("Missing owner/repo for repository") unless $owner_repo;
	my ($code, undef, $data) = $self->_api(
		"GET", sprintf("%s/repos/%s", $self->base_url, $owner_repo),
		undef, undef, 0, $self->{creds}
	);
	return ($code, $code == 200 ? (eval {load_json($data)} || {}) : undef);
}

# }}}
# list_rulesets - the rulesets a repository carries {{{
#
# Answers with an empty list rather than bailing when the token may not
# read them, because a non-admin still applies the pipeline and takes the
# missing settings as a report.
sub list_rulesets {
	my ($self, $owner_repo) = @_;
	bail("Missing owner/repo for list_rulesets") unless $owner_repo;

	my ($code, $msg, $data) = $self->_api(
		"GET", $self->rulesets_url($owner_repo), undef, undef, 0, $self->{creds}
	);
	return [] unless $code == 200;

	my $sets = eval {load_json($data)};
	return ref($sets) eq 'ARRAY' ? $sets : [];
}

# }}}
# get_ruleset - one ruleset, whole {{{
sub get_ruleset {
	my ($self, $owner_repo, $id) = @_;
	bail("Missing owner/repo for get_ruleset") unless $owner_repo;
	bail("Missing id for get_ruleset")         unless defined $id;

	my ($code, $msg, $data) = $self->_api(
		"GET", $self->rulesets_url($owner_repo, $id), undef, undef, 0, $self->{creds}
	);
	return undef unless $code == 200;

	my $set = eval {load_json($data)};
	return ref($set) eq 'HASH' ? $set : undef;
}

# }}}
# ruleset_change - how a named ruleset stands against the one we would send {{{
sub ruleset_change {
	my ($self, $owner_repo, %opts) = @_;
	bail("Missing owner/repo for ruleset_change") unless $owner_repo;
	bail("Missing name for ruleset_change")       unless $opts{name};

	my $want = {
		name        => $opts{name},
		target      => $opts{target} // 'branch',
		enforcement => 'active',
		conditions  => {
			ref_name => {
				include => [map {"refs/heads/$_"} @{$opts{patterns} || []}],
				exclude => [],
			},
		},
		rules => $opts{rules} || [],
	};
	my %change = (want => $want, added => [], removed => [], changed => []);

	my ($summary) = grep {($_->{name} // '') eq $opts{name}}
		@{$self->list_rulesets($owner_repo)};
	return {%change, outcome => 'created'} unless $summary;

	$change{id} = $summary->{id};
	my $standing = $self->get_ruleset($owner_repo, $summary->{id})
		or return {%change, outcome => 'updated'};

	my %had  = map {($_->{type} => $_)} @{$standing->{rules} || []};
	my %will = map {($_->{type} => $_)} @{$want->{rules}};
	$change{added}   = [grep {!$had{$_}}  map {$_->{type}} @{$want->{rules}}];
	$change{removed} = [grep {!$will{$_}} map {$_->{type}} @{$standing->{rules} || []}];
	$change{changed} = [grep {$had{$_} && !_covers($had{$_}, $will{$_})}
		map {$_->{type}} @{$want->{rules}}];

	my $same = !@{$change{added}} && !@{$change{removed}} && !@{$change{changed}}
		&& _covers($standing, {map {($_ => $want->{$_})} qw/target enforcement conditions/});
	return {%change, outcome => ($same ? 'unchanged' : 'updated')};
}

# }}}
# _covers - whether what stands holds everything we would send {{{
sub _covers {
	my ($have, $want) = @_;
	if (ref($want) eq 'HASH') {
		return 0 unless ref($have) eq 'HASH';
		for my $key (keys %$want) {
			return 0 unless exists $have->{$key} && _covers($have->{$key}, $want->{$key});
		}
		return 1;
	}
	if (ref($want) eq 'ARRAY') {
		return 0 unless ref($have) eq 'ARRAY' && @$have == @$want;
		my $json = JSON::PP->new->canonical->allow_nonref;
		my @have = sort map {$json->encode($_)} @$have;
		my @want = sort map {$json->encode($_)} @$want;
		return join("\0", @have) eq join("\0", @want);
	}
	return (defined $have ? "$have" : '') eq (defined $want ? "$want" : '');
}

# }}}
# set_ruleset - create or replace one named ruleset, unless it already stands {{{
sub set_ruleset {
	my ($self, $owner_repo, %opts) = @_;
	bail("Missing owner/repo for set_ruleset") unless $owner_repo;
	bail("Missing name for set_ruleset")       unless $opts{name};

	my $change = $self->ruleset_change($owner_repo, %opts);
	return (1, undef, $change) if $change->{outcome} eq 'unchanged';

	my ($code, $msg, $data) = $self->_api(
		(defined $change->{id} ? "PUT" : "POST"),
		$self->rulesets_url($owner_repo, $change->{id}),
		{'Content-Type' => 'application/json'},
		JSON::PP->new->canonical->encode($change->{want}), 0, $self->{creds}
	);

	return (1, undef, $change) if $code == 200 || $code == 201;
	return (0, _failure($code, $msg, $data), $change);
}

# }}}
# hooks_url - a repository's webhooks, or one of them {{{
sub hooks_url {
	my ($self, $owner_repo, $id) = @_;
	my $url = sprintf("%s/repos/%s/hooks", $self->base_url, $owner_repo);
	$url .= "/$id" if defined $id;
	return $url;
}

# }}}
# list_hooks - the webhooks a repository carries, and whether they could be read {{{
sub list_hooks {
	my ($self, $owner_repo) = @_;
	bail("Missing owner/repo for list_hooks") unless $owner_repo;
	my ($code, $msg, $data) = $self->_api(
		"GET", $self->hooks_url($owner_repo), undef, undef, 0, $self->{creds}
	);
	return ($code, undef, _failure($code, $msg, $data)) unless $code == 200;
	my $hooks = eval {load_json($data)};
	return ($code, ref($hooks) eq 'ARRAY' ? $hooks : []);
}

# }}}
# set_hook - create a push webhook, or replace one's URL {{{
sub set_hook {
	my ($self, $owner_repo, %opts) = @_;
	bail("Missing owner/repo for set_hook") unless $owner_repo;
	bail("Missing url for set_hook")        unless $opts{url};
	my $body = {
		(defined $opts{id} ? () : (name => 'web', active => JSON::PP::true, events => ['push'])),
		config => {url => $opts{url}, content_type => 'json',
			insecure_ssl => ($opts{insecure} ? '1' : '0')},
	};
	my ($code, $msg, $data) = $self->_api(
		(defined $opts{id} ? "PATCH" : "POST"), $self->hooks_url($owner_repo, $opts{id}),
		{'Content-Type' => 'application/json'},
		JSON::PP->new->canonical->encode($body), 0, $self->{creds}
	);
	return ($code, ($code == 200 || $code == 201) ? undef : _failure($code, $msg, $data));
}

# }}}
# delete_hook - remove one webhook {{{
sub delete_hook {
	my ($self, $owner_repo, $id) = @_;
	bail("Missing owner/repo for delete_hook") unless $owner_repo;
	bail("Missing id for delete_hook")         unless defined $id;
	my ($code, $msg, $data) = $self->_api(
		"DELETE", $self->hooks_url($owner_repo, $id), undef, undef, 0, $self->{creds}
	);
	return ($code, ($code == 204 || $code == 200) ? undef : _failure($code, $msg, $data));
}

# }}}
# ruleset_named - one ruleset by its name, or why it could not be read (D153) {{{
sub ruleset_named {
	my ($self, $owner_repo, $name) = @_;
	bail("Missing owner/repo for ruleset_named") unless $owner_repo;
	my ($code, $msg, $data) = $self->_api(
		"GET", $self->rulesets_url($owner_repo), undef, undef, 0, $self->{creds}
	);
	return (undef, _failure($code, $msg, $data)) unless $code == 200;
	my $sets = eval {load_json($data)};
	my ($set) = grep {($_->{name} // '') eq $name} ref($sets) eq 'ARRAY' ? @$sets : ();
	return ($set, undef);
}

# }}}
# delete_ruleset - remove one ruleset (D153) {{{
sub delete_ruleset {
	my ($self, $owner_repo, $id) = @_;
	bail("Missing owner/repo for delete_ruleset") unless $owner_repo;
	bail("Missing id for delete_ruleset")         unless defined $id;
	my ($code, $msg, $data) = $self->_api(
		"DELETE", $self->rulesets_url($owner_repo, $id), undef, undef, 0, $self->{creds}
	);
	return ($code, ($code == 204 || $code == 200) ? undef : _failure($code, $msg, $data));
}

# }}}
# comment_on_pr - add a comment to a pull request's conversation (D153) {{{
sub comment_on_pr {
	my ($self, $owner_repo, $number, $text) = @_;
	bail("Missing owner/repo for comment_on_pr") unless $owner_repo;
	bail("Missing number for comment_on_pr")     unless defined $number;
	# A pull request's conversation is its issue's.
	my ($code, $msg, $data) = $self->_api(
		"POST", sprintf("%s/repos/%s/issues/%d/comments", $self->base_url, $owner_repo, $number),
		{'Content-Type' => 'application/json'}, JSON::PP->new->encode({body => $text}),
		0, $self->{creds}
	);
	return ($code, $code == 201 ? undef : _failure($code, $msg, $data));
}

# }}}
# _failure - a refused call in GitHub's own words, from its body {{{
#
# The status line carries no words over HTTP/2, so the body's message, and
# each error's own message under it, is what says why.
sub _failure {
	my ($code, $line, $body) = @_;
	my $answer = eval {JSON::PP->new->decode($body // '')};
	my $said = ref($answer) eq 'HASH' ? $answer->{message} : undef;
	if (defined $said && length $said) {
		$said =~ s/\s+/ /g;
		my @why = grep {defined && length}
			map {ref($_) eq 'HASH' ? $_->{message} : $_} @{$answer->{errors} || []};
		$said .= ': '.join('; ', @why) if @why;
	} else {
		$said = ($line // '') =~ s/^\s*\Q$code\E\s*//r =~ s/\s+$//r;
		$said = 'no reason given' unless length $said;
	}
	return sprintf("HTTP %s - %s", $code, $said);
}

# }}}
# }}}
# }}}

1;
# vim: fdm=marker:foldlevel=1:noet
