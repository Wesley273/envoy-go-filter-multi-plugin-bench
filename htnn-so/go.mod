module htnnbench

go 1.22

require (
	github.com/envoyproxy/envoy v1.32.0
	google.golang.org/protobuf v1.36.6
	mosn.io/htnn/api v0.0.0
)

replace mosn.io/htnn/api => ../../htnn/api
