module github.com/ceraweek-03363036-project-3/go-simulator

go 1.24.0

toolchain go1.24.13

require (
	github.com/bdau-goog/gdc-das-cs/proto v0.0.0
	github.com/rabbitmq/amqp091-go v1.9.0
	google.golang.org/protobuf v1.36.11
	gopkg.in/yaml.v3 v3.0.1
)

require (
	golang.org/x/net v0.48.0 // indirect
	golang.org/x/sys v0.39.0 // indirect
	golang.org/x/text v0.32.0 // indirect
	google.golang.org/genproto/googleapis/rpc v0.0.0-20251202230838-ff82c1b0f217 // indirect
	google.golang.org/grpc v1.79.1 // indirect
)

replace github.com/bdau-goog/gdc-das-cs/proto => ../../core/proto
