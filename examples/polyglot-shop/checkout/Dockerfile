FROM golang:1.27.5-alpine AS build
WORKDIR /src
COPY go.mod main.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /checkout .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /checkout /checkout
USER nonroot
EXPOSE 8080
ENTRYPOINT ["/checkout"]
