# Built from the repository root, so the SDK and protocol modules are in the
# context: docker build -f examples/polyglot-shop/checkout/Dockerfile .
FROM golang:1.27.5-alpine AS build
WORKDIR /src
COPY protocol ./protocol
COPY sdk/go ./sdk/go
COPY examples/polyglot-shop/checkout ./examples/polyglot-shop/checkout
WORKDIR /src/examples/polyglot-shop/checkout
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /checkout .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /checkout /checkout
USER nonroot
EXPOSE 8080
ENTRYPOINT ["/checkout"]
