FROM --platform=linux/amd64 ubuntu:jammy
MAINTAINER Dennis J. Bell <dennis.j.bell@gmail.com>

RUN apt-get update \
 && apt-get install -yy wget gnupg \
 && mkdir -p -m 755 /etc/apt/keyrings \
 && wget -qO- https://cli.github.com/packages/githubcli-archive-keyring.gpg | tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null \
 && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | tee /etc/apt/sources.list.d/github-cli.list > /dev/null \
 && wget -qO- https://raw.githubusercontent.com/cloudfoundry-community/homebrew-cf/master/public.key \
      | gpg --dearmor -o /etc/apt/keyrings/cloudfoundry-community-archive-keyring.gpg \
 && chmod go+r /etc/apt/keyrings/cloudfoundry-community-archive-keyring.gpg \
 && echo "deb [signed-by=/etc/apt/keyrings/cloudfoundry-community-archive-keyring.gpg] http://apt.community.cloudfoundry.org stable main" | tee /etc/apt/sources.list.d/cloudfoundry-community.list > /dev/null \
 && apt-get update && apt-get install -yy \
    aha \
    autoconf \
    bosh-cli \
    build-essential \
    bzip2 \
    cf-cli \
    cf6-cli \
    credhub-cli \
    curl \
    file \
    git \
    gh \
    gotcha \
    jq \
    libreadline8 \
    libreadline-dev \
    libsqlite3-dev \
    libssl-dev \
    libtool \
    libxml2-dev \
    libxslt-dev \
    lsof \
    om \
    openssl \
    pivnet-cli \
    ruby \
    ruby-dev \
    sipcalc \
    safe \
    spruce \
    sqlite3 \
    vault \
    vim-common \
    unzip \
    zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*

# graft stands in for spruce, which Genesis runs by that name: it merges the
# same files several times faster.  The packaged spruce is kept, moved aside
# as spruce-official, for a run that has to be proved against it; the
# diversion keeps a later upgrade of the package there too.  Only the spruce
# name is linked to graft, so jq stays the real one.  OpenBao sits beside
# Vault as a secrets engine.  Neither graft nor OpenBao is in a package
# repository, so each comes from its own release.
ARG GRAFT_VERSION=1.49.3
ARG OPENBAO_VERSION=2.7.4
RUN curl -fsSLo /tmp/graft.deb "https://github.com/fivetwenty-io/graft/releases/download/v${GRAFT_VERSION}/graft_${GRAFT_VERSION}_linux_amd64.deb" \
 && curl -fsSLo /tmp/openbao.deb "https://github.com/openbao/openbao/releases/download/v${OPENBAO_VERSION}/openbao_${OPENBAO_VERSION}_linux_amd64.deb" \
 && dpkg -i /tmp/graft.deb /tmp/openbao.deb \
 && rm -f /tmp/graft.deb /tmp/openbao.deb \
 && dpkg-divert --local --rename --divert /usr/bin/spruce-official /usr/bin/spruce \
 && graft install-aliases --dir /usr/bin spruce \
 && graft -v | grep -F "${GRAFT_VERSION}" \
 && spruce -v | grep -F "${GRAFT_VERSION}" \
 && spruce-official -v | grep -i 'spruce' | grep -v -F "${GRAFT_VERSION}" \
 && bao -v | grep -F "v${OPENBAO_VERSION}" \
 && jq --version | grep -E '^jq-'

ARG GENESIS_VERSION
ARG GENESIS_OWNER=genesis-community

RUN curl -Lo /usr/bin/genesis "https://github.com/${GENESIS_OWNER}/genesis/releases/download/v${GENESIS_VERSION}/genesis" \
     && chmod 0755 /usr/bin/genesis

# Genesis::Kit::Validator (Perl spec-test framework for Genesis kits)
# and its non-core CPAN test deps.  Runtime deps like Test::More,
# JSON::PP, and File::Temp are already in Ubuntu's perl-base.
# Genesis's own Perl lib is discovered at runtime under ~/.genesis/lib
# via the self-extract path -- no PERL5LIB gymnastics required.
ARG KIT_VALIDATOR_REF=main
RUN apt-get update && apt-get install -y --no-install-recommends cpanminus \
 && cpanm --no-man-pages --notest Test::Deep Test::Output Test::Exit \
 && cpanm --no-man-pages --notest \
      "https://github.com/genesis-community/genesis-kit-validator/archive/${KIT_VALIDATOR_REF}.tar.gz" \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/*

RUN genesis -v \
 && perl -MGenesis::Kit::Validator -e 'print "Genesis::Kit::Validator ", Genesis::Kit::Validator->VERSION, " loaded OK\n"'
