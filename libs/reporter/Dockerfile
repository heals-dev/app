# Copyright 2026 milsiz LLC
# SPDX-License-Identifier: Apache-2.0
# Build: docker buildx build --platform linux/amd64,linux/arm64 -t milsiz/heals-reporter:0.1.0 .

FROM elixir@sha256:f24f6348953c1e7d2df22cf33c8290f1471c759fa081d2f8f7d21e7556d8e396 AS build
ENV MIX_ENV=prod LANG=C.UTF-8
WORKDIR /src
COPY mix.exs mix.lock* ./
COPY config ./config
COPY lib ./lib
RUN mix compile && mix release reporter

FROM debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN apt-get update \
 && apt-get install -y --no-install-recommends libstdc++6 libncurses6 openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --home /app reporter \
 && mkdir -p /data && chown reporter /data
WORKDIR /app
COPY --from=build --chown=root:root /src/_build/prod/rel/reporter /app
ENV REPORTER_SERVICE=1 REPORTER_PORT=8080 LANG=C.UTF-8
USER reporter
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s CMD ["/app/bin/reporter", "eval", "true"]
CMD ["/app/bin/reporter", "start"]
