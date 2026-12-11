# heal-k8s, the Kubernetes probe (probes/heal_k8s), for running inside the
# playground cluster. Built by tools/dev/playground.sh from its staging
# context: app/probes/heal_k8s and app/protocol (its go.mod replace target).
FROM golang:1.27.5-alpine AS build
COPY app/protocol /src/app/protocol
COPY app/probes/heal_k8s /src/app/probes/heal_k8s
WORKDIR /src/app/probes/heal_k8s
RUN --mount=type=cache,target=/root/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /heal-k8s ./cmd/heal-k8s

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /heal-k8s /heal-k8s
USER 65532:65532
ENTRYPOINT ["/heal-k8s"]
