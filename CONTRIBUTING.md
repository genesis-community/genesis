# Contributing

When contributing to this repository, please first discuss the
change you wish to make via issue, email, or any other method with
the owners of this repository before making a change.

Please note we have a Code of Conduct, please follow it in all
your interactions with the project.

## Pull Request Process

1. Ensure that the software still builds, launches properly, and
   that the test suite still passes.

2. Provide the context of the discussion with the repository
   owners and core team members that lead to the submission of the
   pull request.  This may be as simple as a link to an issue.

3. After review and approval, your Pull Request will be merged by
   a repository owner.

## The push gate

Run `make hooks` once per clone.  It points `core.hooksPath` at the
tracked `.githooks/` directory, after which pushing requires that
`make test` has passed for the code being pushed.

`make test` records its success automatically; the hook checks that the
record still matches the working tree.  The comparison is on file
contents, so a rebase or a branch switch does not invalidate a run that
is still valid.  It takes well under a tenth of a second.

A change confined to documentation is allowed through without a run:
`.md` files anywhere outside `t/`.

Everything else blocks, including several things that look like
documentation but are not:

- `LICENSE`, `NOTICE`, `COPYING`, `AUTHORS` and friends, **whatever
  their extension**.  These are stronger than blocked: a passing suite
  does **not** clear them.  Running `make test` says the code works, not
  that relicensing was intended, so the hook compares the push against
  what the remote already has rather than against the test record —
  which re-testing would otherwise regenerate.  Such a push requires
  `--no-verify`, deliberately.
- `.md` files **under `t/`** — kit fixtures there carry a `README.md`
  that the compilation tests read.
- `.pod` files — `t/sanity-tests/pod-complete.t` validates their
  structure, so a POD edit can genuinely fail the suite.
- comment-only edits to `.pm` files — a comment may be commented-out
  code, and POD blocks and heredocs change how the file parses.
- `Makefile`, `t/bin/*`, `t/test-manifest.txt` — they decide what runs.
- `.gitignore` — it changes `git ls-files`, which is what the record is
  built from.

The hook prints the files it saw change in both directions, so a refusal
names what caused it and an allowance shows what it waved through.

Pushes that only delete refs are not gated.  To bypass the gate for a
single push, use `git push --no-verify`.

## Private references

This repository is public.  A commit must not name what only its authors
can open: an issue-tracker key, an internal project, a private URL.  A
reader is handed a dead end, and a published commit message cannot be
taken back.  Say what the reference stood for, and leave the identifier
out.

The same `make hooks` installs three checks, all made by
`t/bin/private-refs`:

- `commit-msg` refuses a commit whose message holds such a reference.
- `pre-commit` refuses a commit that adds a line holding one.
- `pre-push` refuses a push that would publish a commit whose message
  holds one, which catches a commit made where the hooks were not
  installed or brought in by a merge.

`t/sanity-tests/no-private-refs.t` reads the tracked files for the same.

The patterns are not kept in this repository, since publishing the shape
of an organisation's internal identifiers would defeat the check.  They
are read from `GENESIS_PRIVATE_REF_PATTERNS`, or from the file
`GENESIS_PRIVATE_REF_PATTERNS_FILE` names, or from `private-ref-patterns`
in the clone's git directory (`git rev-parse --git-common-dir`), which is
never tracked and is shared by every worktree.  With no patterns, the
checks do nothing: an outside contributor has no such names to leak and
needs to configure nothing.

The gate is local.  Git has no hook that runs for a pull request and
GitHub runs none server-side, so a pull request is still gated only by
CI.

## Release notes

The text of a release is built from commit messages.  When a release is
prepared, `ci/scripts/release-notes` reads every commit since the last
release and collects the blocks in their bodies that are shaped like
this, with a blank line before and after the bracketed line:

```
[Bug Fixes]

* `genesis deploy` no longer does the thing it should not have done.
```

- The bracketed line becomes a heading in the release, and headings are
  sorted by name.  Blocks under the same heading are gathered together,
  oldest first.  Keep to the headings already in use, such as
  `Breaking Changes`, `New Features`, `Improvements` and `Bug Fixes`.
- The text under it is published as it is written, and is rendered as
  Markdown.  Text with no `* ` in it is made into one bullet.
- A block runs to the next bracketed line or the end of the message.
  A line starting `---` ends it early.
- Anything outside a block is not published.

A commit needs a block only where the change is one a user of Genesis
should hear about.

### Summarizing a release

Where a release covers a long history, the blocks it would collect were
written at different times and seldom read well together.  One commit
can speak for all of them.  Give it a line that starts
`Release-Summary:`, anywhere in its body, followed by the blocks that
are to be the release text:

```
Release-Summary: v3.2.0

[New Features]

* ...
```

The blocks of every commit before it are then left out of the release.
Its own are published, with those of any commit that follows it, so a
fix made after the summary is still announced.  Where a release holds
more than one such commit, the last one stands.  What follows the colon
is for the reader and is not used.

The script also appends every commit's whole message below a cut line,
for whoever edits the release text; that part is never published.  With
a summary, those messages start at the summary commit too, and the
messages of the commits it speaks for are not written.

A link in the release text has to be a full URL, since a relative one
resolves against the release page.  A link into the repository is best
made through the release's tag, which exists by the time the release is
published.

## Test your changes

In order to test your changes, you can use the following development workflow:

- Clone this repo
- Do some changes
- Build a development `genesis` CLI running `make release VERSION=x.y.z`
- Symlink the generated `genesis-x.y.z` (or `genesis-x.y.z-dirty` if you
  didn't commit your code yet) file to `genesis` with
  `ln -s genesis-x.y.z-dirty genesis` (to be done once only)
- Add the current directory in your `PATH` with `export PATH=$PWD:$PATH` (to
  be done only once per shell session) or just copy it to you `~/bin`
  directory if it exists and is on your path
- Go to some deployment directory, check the genesis CLI you'll be using with
  `which genesis` and `genesis version`
- Run the usual `genesis` CLI commands and verify it behaves as expected
