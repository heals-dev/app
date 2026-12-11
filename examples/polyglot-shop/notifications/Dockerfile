# Built by tools/dev/playground.sh from its staging context, which holds
# app/ (this repository's examples) next to sdk-rs/ (heals-dev/sdk-rs), the
# same layout as the path dependency in Cargo.toml expects.
FROM rust:1.100.1-slim AS build
# protoc and the well-known types: the SDK's build.rs generates the protocol code.
RUN apt-get update && apt-get install -y --no-install-recommends protobuf-compiler libprotobuf-dev cmake clang && rm -rf /var/lib/apt/lists/*
COPY sdk-rs /src/sdk-rs
COPY app/examples/polyglot-shop/notifications /src/app/examples/polyglot-shop/notifications
WORKDIR /src/app/examples/polyglot-shop/notifications
RUN --mount=type=cache,target=/usr/local/cargo/registry --mount=type=cache,target=/src/target \
    CARGO_TARGET_DIR=/src/target cargo build --release --locked && cp /src/target/release/notifications /notifications

FROM debian:trixie-slim
COPY --from=build /notifications /notifications
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/notifications"]
