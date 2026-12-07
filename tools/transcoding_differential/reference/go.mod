module github.com/c4milo/connect-zig/tools/transcoding_differential/reference

go 1.26.0

require (
	connectrpc.com/connect/v2 v2.0.2
	connectrpc.com/vanguard v0.6.0
	google.golang.org/genproto/googleapis/api v0.0.0-20260526163538-3dc84a4a5aaa
	google.golang.org/protobuf v1.36.12
)

require google.golang.org/genproto/googleapis/rpc v0.0.0-20260526163538-3dc84a4a5aaa // indirect

tool (
	connectrpc.com/connect/v2/cmd/protoc-gen-connect-go
	google.golang.org/protobuf/cmd/protoc-gen-go
)
