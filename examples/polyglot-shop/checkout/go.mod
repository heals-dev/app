module github.com/heals-dev/app/examples/polyglot-shop/checkout

go 1.27

toolchain go1.27.5

require github.com/heals-dev/sdk-go v0.0.0

require (
	golang.org/x/net v0.65.0 // indirect
	golang.org/x/sys v0.51.0 // indirect
	golang.org/x/text v0.45.0 // indirect
	google.golang.org/genproto/googleapis/rpc v0.0.0-20261208174415-ec42e8b014cb // indirect
	google.golang.org/grpc v1.85.1 // indirect
	google.golang.org/protobuf v1.36.12 // indirect
)

// The Go SDK isn't published: it is used from the sibling checkout of
// heals-dev/sdk-go (app/../sdk-go). tools/dev/playground.sh copies both into
// the image build context with the same layout.
replace github.com/heals-dev/sdk-go => ../../../../sdk-go
