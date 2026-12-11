# Built by tools/dev/playground.sh from its staging context, which holds
# app/ (this repository's examples) next to sdk-go/ (heals-dev/sdk-go), the
# same layout as the go.mod replace directive expects.
FROM golang:1.27.5-alpine AS build
WORKDIR /src/app/examples/polyglot-shop/checkout
COPY sdk-go /src/sdk-go
COPY app/examples/polyglot-shop/checkout/go.mod app/examples/polyglot-shop/checkout/go.sum ./
RUN --mount=type=cache,target=/root/go/pkg/mod go mod download
COPY app/examples/polyglot-shop/checkout/ ./
RUN --mount=type=cache,target=/root/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /checkout .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /checkout /checkout
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/checkout"]
