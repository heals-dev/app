# patient_zero (patients/patient_zero), the playground patient, as a
# release, built from the repository root:
#
#   docker build -f deploy/patient-zero/Dockerfile -t heals/patient-zero:dev .
#   tools/release/build-images.sh          # every image, tagged with git describe
#
# It links to a healer from the environment at boot
# (patients/patient_zero/config/runtime.exs), with heals init's certificate
# for the patient (heals init --patient patient_zero):
#
#   HEALS_HEALER=heals-healer.heals.svc:7443
#   HEALS_PATIENT=patient_zero            (the name its certificate carries)
#   HEALS_TLS_CERT, HEALS_TLS_KEY, HEALS_TLS_CA
#   HEALS_HEALER_KEYS=/etc/heals-probe/healer.pub.json
#
# Unset, it runs alone: its background traffic and faults, nothing linked.
# It dials out only; no port is opened, and Erlang distribution is off.

# Build: elixir:1.20.5-otp-28 (Debian 13, Erlang/OTP 28.5.0.10), the image
# deploy/healer/Dockerfile and tools/ci-container.sh pin.
FROM elixir@sha256:f24f6348953c1e7d2df22cf33c8290f1471c759fa081d2f8f7d21e7556d8e396 AS build
ENV MIX_ENV=prod LANG=C.UTF-8
RUN mix local.hex --force && mix local.rebar --force
WORKDIR /src
# Path dependencies first, then the patient's lock, so deps are cached.
COPY libs /src/libs
COPY patients/patient_zero/mix.exs patients/patient_zero/mix.lock /src/patients/patient_zero/
WORKDIR /src/patients/patient_zero
RUN mix deps.get --only prod --check-locked && mix deps.compile
COPY patients/patient_zero/config /src/patients/patient_zero/config
COPY patients/patient_zero/lib /src/patients/patient_zero/lib
RUN mix compile --warnings-as-errors && mix release patient_zero \
 # No distribution, so no cookie: none is kept in the image.
 && rm _build/prod/rel/patient_zero/releases/COOKIE \
 # No compilers or dev tools in the image, and ERTS without debug symbols.
 && cd _build/prod/rel/patient_zero/erts-* \
 && rm bin/erlc bin/dialyzer bin/typer bin/ct_run bin/yielding_c_fun \
 && strip --strip-unneeded bin/beam.smp

# Run: Debian 13 slim, as the healer's image, with the shared libraries ERTS
# needs (OpenSSL 3.5 for crypto and ssl, ncurses, libstdc++ for the JIT).
FROM debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN apt-get update \
 && apt-get install -y --no-install-recommends libssl3t64 libncursesw6 libstdc++6 ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --system --gid 10001 heals \
 && useradd --system --uid 10001 --gid heals --home-dir /app --no-create-home --shell /usr/sbin/nologin heals \
 && mkdir -p /run/heals && chown heals:heals /run/heals && chmod 0700 /run/heals
# Erlang distribution off: no epmd, no node to connect to. bin/patient_zero
# still reads a cookie, which then goes nowhere.
ENV LANG=C.UTF-8 \
    HOME=/app \
    RELEASE_TMP=/run/heals \
    RELEASE_DISTRIBUTION=none \
    RELEASE_COOKIE=unused-distribution-is-off
WORKDIR /app
COPY --from=build --chown=root:root /src/patients/patient_zero/_build/prod/rel/patient_zero /app
USER 10001:10001
ENTRYPOINT ["/app/bin/patient_zero"]
CMD ["start"]
