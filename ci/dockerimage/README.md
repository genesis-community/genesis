Genesis Docker Image
====================

This directory contains the recipe for the Genesis Docker Image,
a container image that wraps up all of the tools and libraries
necessary for running Genesis deployments. It is intended to be
useful for evaluation of Genesis and running CI/CD pipelines that
do deployments.

Build Arguments
---------------

The Dockerfile accepts two build arguments:

- `GENESIS_VERSION` (required) -- the Genesis release tag to fetch,
  without the leading `v`. Example: `3.2.0-rc.1`.
- `GENESIS_OWNER` (optional, default `genesis-community`) -- the
  GitHub org that owns the Genesis release. Override this when
  building images from a fork or a private dev org. Example:
  `RubidiumStudios`.
- `KIT_VALIDATOR_REF` (optional, default `main`) -- the git ref
  in `genesis-community/genesis-kit-validator` to install for kit
  spec-testing.  Override with a tag (e.g. `v0.1.0`) once
  genesis-kit-validator cuts a release; leave as `main` for tracking
  head.  The image installs Genesis::Kit::Validator via `cpanm` from
  `https://github.com/genesis-community/genesis-kit-validator/archive/${KIT_VALIDATOR_REF}.tar.gz`.

The binary is fetched from
`https://github.com/${GENESIS_OWNER}/genesis/releases/download/v${GENESIS_VERSION}/genesis`,
so a corresponding GitHub (pre)release must exist on that org.

Software Installed
------------------

Pinned versions of the in-image tooling drift with Ubuntu jammy
package updates. The current Dockerfile installs the following
from `apt`:

- BOSH CLI (`bosh-cli`)
- CF CLI v7 and v6 (`cf-cli`, `cf6-cli`)
- Credhub CLI (`credhub-cli`)
- GitHub CLI (`gh`)
- `gotcha`
- `jq`
- `om`
- `pivnet-cli`
- `safe`
- `sipcalc`
- `spruce`, installed as `spruce-official` (see below)
- `vault`

From their own releases, at the versions the `GRAFT_VERSION` and
`OPENBAO_VERSION` build arguments name:

- `graft`, also linked as `spruce`, which is the name Genesis runs it
  by. It merges the same files several times faster. `jq` is the real
  one; only the `spruce` name is linked.
- OpenBao (`bao`)

The packaged spruce is still there, as `spruce-official`. To run
Genesis against it, put a link named `spruce` to it ahead of
`/usr/bin` on `PATH`:

    mkdir -p /opt/spruce-official
    ln -s /usr/bin/spruce-official /opt/spruce-official/spruce
    PATH=/opt/spruce-official:$PATH genesis ...

Plus build tooling (autoconf, build-essential, ruby/dev,
libxml2/libxslt/libyaml dev libs) for kits and hooks that need
to compile native extensions inside the container.

Genesis itself is downloaded from the GitHub release at image
build time.  Genesis::Kit::Validator (the Perl spec-test framework
that replaces the earlier Ginkgo-based testkit) is installed
via `cpanm` from GitHub -- controlled by the
`KIT_VALIDATOR_REF` build arg -- along with the three non-core
test modules it needs (`Test::Deep`, `Test::Output`,
`Test::Exit`).  Kit spec-test tasks can then simply run
`prove -lv spec/spec.t`; no `PERL5LIB` setup is needed
because Genesis::Kit::Validator self-discovers Genesis's Perl lib from
`~/.genesis/lib` (populated on first invocation of the
`genesis` binary).

Usage
-----

You almost invariably want to run a shell in the docker container,
and use that to execute Genesis:

    docker run -it genesiscommunity/genesis /bin/bash
    $ genesis -v
    ... etc ...

Building Locally
----------------

The `Makefile` wraps `docker build`. With the in-tree `genesis`
binary installed, `TAG` defaults to whatever `genesis version`
reports; otherwise pass it explicitly:

    # build a prerelease image from the dev org
    make build \
      TAG=3.2.0-rc.1 \
      GENESIS_OWNER=RubidiumStudios

    # build a public release image (default owner)
    make build TAG=3.2.0

Happy Hacking!
