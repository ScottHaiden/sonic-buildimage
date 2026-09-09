module bootz-client

go 1.26.1

require (
	github.com/google/go-tpm v0.9.8
	github.com/openconfig/attestz v0.6.15
	github.com/openconfig/bootz v0.7.1
	github.com/spf13/pflag v1.0.10
	go.mozilla.org/pkcs7 v0.10.0
	google.golang.org/grpc v1.83.2
	google.golang.org/protobuf v1.36.12
)

require (
	github.com/openconfig/gnmi v0.14.1 // indirect
	github.com/openconfig/gnsi v1.9.1 // indirect
	golang.org/x/net v0.59.0 // indirect
	golang.org/x/sys v0.48.0 // indirect
	golang.org/x/text v0.42.0 // indirect
	google.golang.org/genproto/googleapis/rpc v0.0.0-20260908043556-f8649ddbbfe6 // indirect
)

// This prevents other packages from forcing a downgrade to v0.3.x
replace github.com/google/go-tpm => github.com/google/go-tpm v0.9.8
