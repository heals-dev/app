# The healer (apps/healer) as a release, built from the repository root:
#
#   docker build -f deploy/healer/Dockerfile -t heals/healer:dev .
#   tools/release/build-images.sh          # every image, tagged with git describe
#
# With --build-arg HEALS_APP=heal_agents it is the heals-healer-agents image:
# the same healer with the Phase 3 agents (apps/heal_agents, docs/25-agents.md)
# and their dependencies. The default image carries none of them.
#
# The image also carries the heals CLI (/usr/local/bin/heals, an escript on
# the release's own ERTS), so heals init and heals doctor need nothing else:
#
#   docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/work" -w /work \
#     docker.io/milsiz/heals-healer@sha256:... heals init --out heals --yes ...
#
# Configuration comes from the environment at boot (apps/healer/config/runtime.exs;
# `heals init` writes a healer.env). The entrypoint migrates the database, then
# starts the healer. Listens on 7443 (probe link), 7480 (HTTP ingest), 7490
# (approvals API); without TLS each stays on loopback.

# Build: elixir:1.20.5-otp-28 (Debian 13, Erlang/OTP 28.5.0.10, OpenSSL 3.5),
# the image tools/ci-container.sh pins. OTP is linked against Debian 13's
# OpenSSL, which the runtime stage installs from the same Debian release.
FROM elixir@sha256:f24f6348953c1e7d2df22cf33c8290f1471c759fa081d2f8f7d21e7556d8e396 AS build
ENV MIX_ENV=prod LANG=C.UTF-8
RUN mix local.hex --force && mix local.rebar --force
WORKDIR /src
# healer, or heal_agents: the healer with the agents (it depends on apps/healer).
ARG HEALS_APP=healer
RUN case "$HEALS_APP" in healer|heal_agents) ;; *) echo "HEALS_APP: healer or heal_agents" >&2; exit 1 ;; esac
# Path dependencies first, then the locks, so deps are cached.
COPY libs /src/libs
COPY apps/healer/mix.exs apps/healer/mix.lock /src/apps/healer/
COPY apps/healer/rel /src/apps/healer/rel
COPY apps/heal_agents/mix.exs apps/heal_agents/mix.lock /src/apps/heal_agents/
# heal_agents reads the healer's config (its config_path).
COPY apps/healer/config /src/apps/healer/config
WORKDIR /src/apps/$HEALS_APP
# heal_agents: its path dependency, the healer, compiles once its source is in.
RUN mix deps.get --only prod --check-locked \
 && if [ "$HEALS_APP" = healer ]; then mix deps.compile; fi
COPY apps/healer/lib /src/apps/healer/lib
COPY apps/healer/priv /src/apps/healer/priv
COPY apps/heal_agents/lib /src/apps/heal_agents/lib
# The heals CLI: OTP and Elixir only, no deps at run time. HEALS_VERSION,
# the release tag, is its version: heals init's Next: lines name the chart
# and images by it (tools/release/build-images.sh, release-images.yml).
ARG HEALS_VERSION=""
COPY apps/heals_cli/mix.exs apps/heals_cli/mix.lock /src/apps/heals_cli/
COPY apps/heals_cli/lib /src/apps/heals_cli/lib
RUN cd /src/apps/heals_cli && HEALS_VERSION="$HEALS_VERSION" mix escript.build
RUN mix compile --warnings-as-errors && mix release healer \
    # No cookie in the image, nor on any command line: each container makes
    # its own, in a 0400 file (rel/env.sh.eex, mix.exs no_cookie_argument/1).
 && test ! -e _build/prod/rel/healer/releases/COOKIE \
 # The CLI next to the release, and the boot file escript starts ERTS with.
 && install -m 0755 /src/apps/heals_cli/heals _build/prod/rel/healer/bin/heals.escript \
 && cp "$(elixir -e 'IO.write(:code.root_dir())')/bin/no_dot_erlang.boot" _build/prod/rel/healer/bin/ \
 # No compilers or dev tools in the image, and ERTS without debug symbols.
 && cd _build/prod/rel/healer/erts-* \
 && rm bin/erlc bin/dialyzer bin/typer bin/ct_run bin/yielding_c_fun \
 && strip --strip-unneeded bin/beam.smp \
 # One place for the runtime stage to copy from, whichever app was built.
 && mv /src/apps/$HEALS_APP/_build/prod/rel/healer /src/rel

# Run: Debian 13 slim, the release and the shared libraries ERTS needs
# (OpenSSL 3.5 for crypto and ssl, ncurses for the shell, libstdc++ for the JIT),
# and the openssl command, which heals init makes certificates with.
FROM debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN apt-get update \
 && apt-get install -y --no-install-recommends libssl3t64 libncursesw6 libstdc++6 ca-certificates openssl \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --system --gid 10001 heals \
 && useradd --system --uid 10001 --gid heals --home-dir /app --no-create-home --shell /usr/sbin/nologin heals \
 && mkdir -p /run/heals && chown heals:heals /run/heals && chmod 0700 /run/heals
ENV LANG=C.UTF-8 \
    HOME=/app \
    RELEASE_TMP=/run/heals
WORKDIR /app
COPY --from=build --chown=root:root /src/rel /app
COPY --chown=root:root --chmod=0755 deploy/healer/entrypoint.sh /app/bin/entrypoint.sh
COPY --chown=root:root --chmod=0755 deploy/healer/heals.sh /usr/local/bin/heals
USER 10001:10001
EXPOSE 7443 7480 7490
# The release itself, over loopback distribution: the healer's supervisor
# is up and its database answers (Healer.Release.health/0).
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD ["/app/bin/healer", "rpc", "Healer.Release.health()"]
ENTRYPOINT ["/app/bin/entrypoint.sh"]
CMD ["start"]
