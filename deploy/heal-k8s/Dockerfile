# heal-k8s, the Kubernetes probe (probes/heal_k8s), built from the repository root:
#
#   docker build -f deploy/heal-k8s/Dockerfile -t heals/heal-k8s:dev .
#   tools/release/build-images.sh          # both images, tagged with git describe
#
# A static binary on distroless, as user 65532 (nonroot). The playground in
# heals-dev/cookbooks builds the same way.

# golang:1.27.5-alpine (probes/heal_k8s/go.mod: toolchain go1.27.5)
FROM golang@sha256:116c17d8c68fa18fe4d06e6701246279c4640780f2b45d91282fa33b3bc8e3b1 AS build
ENV CGO_ENABLED=0 GOFLAGS=-mod=readonly GOTOOLCHAIN=local
# go.mod's replace target first (../../protocol), then the module.
COPY protocol /src/protocol
COPY probes/heal_k8s/go.mod probes/heal_k8s/go.sum /src/probes/heal_k8s/
WORKDIR /src/probes/heal_k8s
RUN --mount=type=cache,target=/root/go/pkg/mod go mod download
COPY probes/heal_k8s /src/probes/heal_k8s
RUN --mount=type=cache,target=/root/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    go build -trimpath -ldflags="-s -w" -o /heal-k8s ./cmd/heal-k8s

# gcr.io/distroless/static-debian13:nonroot: no shell, no package manager.
FROM gcr.io/distroless/static-debian13@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /heal-k8s /heal-k8s
USER 65532:65532
ENTRYPOINT ["/heal-k8s"]
