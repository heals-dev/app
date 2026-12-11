# Built by tools/dev/playground.sh from its staging context (app/ holds this
# repository's libs/, patients/patient_zero and examples/). The same image
# family as CI (tools/ci-container.sh): Debian 13, OTP 28, OpenSSL 3.5, which
# the probe needs for ML-KEM-1024.
FROM elixir:1.20.5-otp-28 AS build
ENV MIX_ENV=prod
RUN mix local.hex --force && mix local.rebar --force
COPY app/libs /src/app/libs
COPY app/patients/patient_zero /src/app/patients/patient_zero
COPY app/examples/polyglot-shop/orders /src/app/examples/polyglot-shop/orders
WORKDIR /src/app/examples/polyglot-shop/orders
RUN mix deps.get --only prod && mix release

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends libssl3t64 libncurses6 libstdc++6 locales ca-certificates \
    && rm -rf /var/lib/apt/lists/*
ENV LANG=C.UTF-8 HOME=/tmp
COPY --from=build --chown=65532:65532 /src/app/examples/polyglot-shop/orders/_build/prod/rel/orders /srv/orders
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/srv/orders/bin/orders", "start"]
