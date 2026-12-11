# The shop's load generator (standard library only). Built by
# tools/dev/playground.sh from its staging context.
FROM golang:1.27.5-alpine AS build
WORKDIR /src
COPY app/examples/polyglot-shop/loadgen/ ./
RUN --mount=type=cache,target=/root/.cache/go-build CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /loadgen .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /loadgen /loadgen
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/loadgen"]
