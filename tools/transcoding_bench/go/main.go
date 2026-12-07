// The servers of tools/transcoding_bench_check.sh in Go (decision 58), each over the library of
// library.go:
//
//	transcoding-bench-go vanguard <port>
//	transcoding-bench-go gateway <port>
//	transcoding-bench-go upstream <port>
//
// vanguard transcodes on vanguard-go and connect-go, as the reference of
// tools/transcoding_differential_check.sh does. gateway transcodes on grpc-gateway, which calls the
// handlers in its own process. upstream serves gRPC on connect-go in cleartext h2, for Envoy's
// transcoder. Each listens on 127.0.0.1:<port>, and prints "listening on port <port>".
package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"

	"connectrpc.com/connect/v2"
	"connectrpc.com/connect/v2/connecthttp"
	"connectrpc.com/connect/v2/connectproto"
	"connectrpc.com/vanguard"
	"github.com/grpc-ecosystem/grpc-gateway/v2/runtime"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"

	libraryv1 "github.com/c4milo/connect-zig/tools/transcoding_bench/go/gen/library/v1"
	"github.com/c4milo/connect-zig/tools/transcoding_bench/go/gen/library/v1/libraryv1connect"
)

// connectLibrary answers on connect-go.
type connectLibrary struct {
	libraryv1connect.UnimplementedLibraryServiceHandler
}

func connectError(failed *failure) error {
	if failed.notFound {
		return connect.NewError(connect.CodeNotFound, failed.message)
	}
	return connect.NewError(connect.CodeInvalidArgument, failed.message)
}

func (connectLibrary) GetBook(_ context.Context, request *libraryv1.GetBookRequest) (*libraryv1.Book, error) {
	book, failed := getBook(request)
	if failed != nil {
		return nil, connectError(failed)
	}
	return book, nil
}

func (connectLibrary) ListBooks(_ context.Context, request *libraryv1.ListBooksRequest) (*libraryv1.ListBooksResponse, error) {
	list, failed := listBooks(request)
	if failed != nil {
		return nil, connectError(failed)
	}
	return list, nil
}

func (connectLibrary) CreateBook(_ context.Context, request *libraryv1.CreateBookRequest) (*libraryv1.Book, error) {
	book, failed := createBook(request)
	if failed != nil {
		return nil, connectError(failed)
	}
	return book, nil
}

// grpcLibrary answers through grpc-gateway, in grpc-go's types.
type grpcLibrary struct {
	libraryv1.UnimplementedLibraryServiceServer
}

func grpcError(failed *failure) error {
	if failed.notFound {
		return status.Error(codes.NotFound, failed.message)
	}
	return status.Error(codes.InvalidArgument, failed.message)
}

func (grpcLibrary) GetBook(_ context.Context, request *libraryv1.GetBookRequest) (*libraryv1.Book, error) {
	book, failed := getBook(request)
	if failed != nil {
		return nil, grpcError(failed)
	}
	return book, nil
}

func (grpcLibrary) ListBooks(_ context.Context, request *libraryv1.ListBooksRequest) (*libraryv1.ListBooksResponse, error) {
	list, failed := listBooks(request)
	if failed != nil {
		return nil, grpcError(failed)
	}
	return list, nil
}

func (grpcLibrary) CreateBook(_ context.Context, request *libraryv1.CreateBookRequest) (*libraryv1.Book, error) {
	book, failed := createBook(request)
	if failed != nil {
		return nil, grpcError(failed)
	}
	return book, nil
}

// Each transcoder writes proto3 JSON as connect-zig does: no field at its default value, and
// a refusal of a member that the message does not name (decision 38).

func vanguardHandler() http.Handler {
	server := connect.NewServer()
	libraryv1connect.RegisterLibraryServiceHandler(server, connectLibrary{})
	mux := http.NewServeMux()
	codec := vanguard.WithCodec(func(resolver connectproto.TypeResolver) vanguard.RESTCodec {
		json := vanguard.NewJSONCodec(resolver)
		json.MarshalOptions.EmitUnpopulated = false
		json.UnmarshalOptions.DiscardUnknown = false
		return json
	})
	if err := vanguard.Mount(mux, server, codec); err != nil {
		panic(err)
	}
	return mux
}

func gatewayHandler() http.Handler {
	mux := runtime.NewServeMux(runtime.WithMarshalerOption(runtime.MIMEWildcard, &runtime.JSONPb{
		MarshalOptions:   protojson.MarshalOptions{EmitUnpopulated: false},
		UnmarshalOptions: protojson.UnmarshalOptions{DiscardUnknown: false},
	}))
	if err := libraryv1.RegisterLibraryServiceHandlerServer(context.Background(), mux, grpcLibrary{}); err != nil {
		panic(err)
	}
	return mux
}

func upstreamHandler() http.Handler {
	server := connect.NewServer()
	libraryv1connect.RegisterLibraryServiceHandler(server, connectLibrary{})
	mux := http.NewServeMux()
	connecthttp.Mount(mux, server)
	return mux
}

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: transcoding-bench-go vanguard|gateway|upstream <port>")
		os.Exit(2)
	}
	served := &http.Server{}
	switch os.Args[1] {
	case "vanguard":
		served.Handler = vanguardHandler()
	case "gateway":
		served.Handler = gatewayHandler()
	case "upstream":
		// gRPC over HTTP/2 with prior knowledge, which Envoy's cluster speaks, and HTTP/1.1 for
		// the script's check that the server started.
		served.Handler = upstreamHandler()
		served.Protocols = new(http.Protocols)
		served.Protocols.SetHTTP1(true)
		served.Protocols.SetUnencryptedHTTP2(true)
	default:
		fmt.Fprintf(os.Stderr, "transcoding-bench-go: no server named %s\n", os.Args[1])
		os.Exit(2)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:"+os.Args[2])
	if err != nil {
		panic(err)
	}
	fmt.Printf("listening on port %d\n", listener.Addr().(*net.TCPAddr).Port)
	if err := served.Serve(listener); err != nil {
		panic(err)
	}
}
