module bootz-client

go 1.26.1

require (
	github.com/google/go-tpm v0.9.8
	github.com/openconfig/attestz v0.6.10
	github.com/openconfig/bootz v0.7.1
	github.com/spf13/pflag v1.0.10
	go.mozilla.org/pkcs7 v0.9.0
	google.golang.org/grpc v1.81.1
	google.golang.org/protobuf v1.36.11
)

require (
	github.com/openconfig/gnmi v0.14.1 // indirect
	github.com/openconfig/gnsi v1.9.1 // indirect
	golang.org/x/net v0.51.0 // indirect
	golang.org/x/sys v0.42.0 // indirect
	golang.org/x/text v0.34.0 // indirect
	google.golang.org/genproto/googleapis/rpc v0.0.0-20260226221140-a57be14db171 // indirect
)

// This prevents other packages from forcing a downgrade to v0.3.x
replace github.com/google/go-tpm => github.com/google/go-tpm v0.9.8
