//! connect: the Connect, gRPC and gRPC-Web protocols as functions over header values and body
//! octets (design §6). It imports no HTTP library, does no I/O and reads no clock (decisions 2
//! and 3). `connect_colibri` maps it onto colibri.
const std = @import("std");

pub const constants = @import("constants.zig");

const files = struct {
    pub const code = @import("code.zig");
    pub const envelope = @import("envelope.zig");
    pub const protocol = @import("protocol.zig");
    pub const timeout = @import("timeout.zig");
    pub const compression = @import("compression.zig");
    pub const method = @import("method.zig");
    pub const rpc_error = @import("rpc_error.zig");
    pub const json_read = @import("json_read.zig");
    pub const error_json = @import("error_json.zig");
    pub const end_stream = @import("end_stream.zig");
    pub const trailers = @import("trailers.zig");
    pub const get = @import("get.zig");
    pub const transcoding_template = @import("transcoding/transcoding_template.zig");
    pub const transcoding_query = @import("transcoding/transcoding_query.zig");
    pub const transcoding_error = @import("transcoding/transcoding_error.zig");
    pub const message_codec = @import("message_codec.zig");
    pub const server_head = @import("server_head.zig");
    pub const server_request = @import("server_request.zig");
    pub const server_reply = @import("server_reply.zig");
    pub const client = @import("client.zig");
    pub const client_call = @import("client_call.zig");
    pub const client_response = @import("client_response.zig");
    pub const websocket = @import("websocket.zig");
    pub const websocket_handshake = @import("websocket_handshake.zig");
    pub const websocket_metadata = @import("websocket_metadata.zig");
    pub const websocket_metadata_keys = @import("websocket_metadata_keys.zig");
};

pub const Code = files.code.Code;
pub const Protocol = files.protocol.Protocol;
pub const Codec = files.protocol.Codec;
pub const WireFormat = files.protocol.WireFormat;
pub const Method = files.method.Method;
pub const StreamType = files.method.StreamType;
pub const Idempotency = files.method.Idempotency;
/// One rule of a method's `google.api.http` option (decision 57).
pub const HttpRule = files.method.HttpRule;
pub const Header = files.rpc_error.Header;
pub const Detail = files.rpc_error.Detail;
pub const RpcError = files.rpc_error.RpcError;
/// google.rpc.Status, which gRPC's grpc-status-details-bin carries.
pub const Status = files.rpc_error.Status;
pub const Coding = files.compression.Coding;
pub const Decoders = files.compression.Decoders;
pub const GzipEncoder = files.compression.GzipEncoder;
/// The zstd and brotli encoders a caller places, and the encoders a server or a client
/// compresses with.
pub const ZstdEncoder = files.compression.ZstdEncoder;
pub const BrotliEncoder = files.compression.BrotliEncoder;
pub const Encoders = files.compression.Encoders;
/// The gzip decoder a caller places for `Decoders.gzip`.
pub const GzipDecoder = files.compression.GzipDecoder;
pub const ZstdDecoder = files.compression.ZstdDecoder;
pub const BrotliDecoder = files.compression.BrotliDecoder;
pub const Envelope = files.envelope.Envelope;
pub const EnvelopeFlags = files.envelope.Flags;
pub const EnvelopeReader = files.envelope.Reader;
pub const EndStream = files.end_stream.EndStream;
/// The storage one message takes while it is encoded or decoded.
pub const Scratch = files.message_codec.Scratch;
/// Finds a header's value by name through the HTTP library's own lookup.
pub const Lookup = files.server_head.Lookup;

/// A server's side of a call: the head, the request's messages, and the reply.
pub const server = struct {
    pub const accept = files.server_head.accept;
    /// Reads the head of a transcoded request, which a route matched to a method's rule.
    pub const accept_http = files.server_head.accept_http;
    pub const HttpRequest = files.server_head.HttpRequest;
    pub const Options = files.server_head.Options;
    pub const Accepted = files.server_head.Accepted;
    pub const Refused = files.server_head.Refused;
    pub const Decision = files.server_head.Decision;
    pub const Messages = files.server_request.Messages;
    pub const ReadError = files.server_request.Error;
    pub const failure_of = files.server_request.failure_of;
    pub const Reply = files.server_reply.Reply;
    pub const ReplyError = files.server_reply.Error;
    pub const Head = files.server_reply.Head;
    pub const Prepared = files.server_reply.Prepared;
    pub const Body = files.server_reply.Body;
    pub const refusal_reply = files.server_reply.refusal_reply;
};

/// What the calls of one program share: its CPU features and its codecs. A program makes one as
/// it starts, and builds each request and reads each response with it (decision 51).
pub const Client = files.client.Client;

/// What a client's calls choose one by one, write and read. `Client` builds each request and
/// starts the read of each response.
pub const client = struct {
    pub const Options = files.client_call.Options;
    pub const Buffers = files.client_call.Buffers;
    pub const Request = files.client_call.Request;
    pub const RequestError = files.client_call.Error;
    pub const request_headers_max = files.client_call.request_headers_max;
    pub const Incoming = files.client_response.Incoming;
    pub const Storage = files.client_response.Storage;
    pub const Response = files.client_response.Response;
    pub const ReadError = files.client_response.Error;
    pub const failure_of = files.client_response.failure_of;
};

/// The 5-octet prefix of a streamed message.
pub const envelope = struct {
    pub const write = files.envelope.write;
    pub const write_prefix = files.envelope.write_prefix;
    pub const Error = files.envelope.Error;
};

/// Which protocol a request speaks, and the Content-Type each protocol writes.
pub const protocol = struct {
    pub const of_content_type = files.protocol.of_content_type;
    pub const content_type = files.protocol.content_type;
    pub const Error = files.protocol.Error;
};

pub const timeout = struct {
    pub const parse_connect = files.timeout.parse_connect;
    pub const format_connect = files.timeout.format_connect;
    pub const parse_grpc = files.timeout.parse_grpc;
    pub const format_grpc = files.timeout.format_grpc;
    pub const Error = files.timeout.Error;
};

pub const compression = struct {
    pub const decompress = files.compression.decompress;
    pub const compress = files.compression.compress;
    pub const choose = files.compression.choose;
    pub const accept_list_len_max = files.compression.accept_list_len_max;
    pub const Error = files.compression.Error;
};

/// The Connect error body.
pub const error_json = struct {
    pub const encode = files.error_json.encode;
    pub const decode = files.error_json.decode;
    pub const Storage = files.error_json.Storage;
    pub const EncodeError = files.error_json.EncodeError;
    pub const DecodeError = files.error_json.DecodeError;
};

/// Connect's end-stream message.
pub const end_stream = struct {
    pub const encode = files.end_stream.encode;
    pub const decode = files.end_stream.decode;
    pub const Storage = files.end_stream.Storage;
    pub const EncodeError = files.end_stream.EncodeError;
    pub const DecodeError = files.end_stream.DecodeError;
};

/// gRPC's status trailers and gRPC-Web's trailers frame.
pub const trailers = struct {
    pub const write = files.trailers.write;
    pub const read = files.trailers.read;
    pub const trailers_max = files.trailers.trailers_max;
    pub const Storage = files.trailers.Storage;
    pub const percent_encode = files.trailers.percent_encode;
    pub const percent_decode = files.trailers.percent_decode;
    pub const write_web_frame = files.trailers.write_web_frame;
    pub const read_web_frame = files.trailers.read_web_frame;
    pub const valid_field = files.trailers.valid_field;
    pub const Error = files.trailers.Error;
};

/// The unary GET of a method with no side effects.
pub const get = struct {
    pub const write_query = files.get.write_query;
    pub const read_query = files.get.read_query;
    pub const message_octets = files.get.message_octets;
    pub const Query = files.get.Query;
    pub const Error = files.get.Error;
};

/// HTTP transcoding, which serves a method's `google.api.http` rules (decision 57): what parses
/// a rule's path template and reads a request's query.
pub const http = struct {
    pub const Template = files.transcoding_template.Template;
    pub const Segment = files.transcoding_template.Segment;
    pub const Variable = files.transcoding_template.Variable;
    pub const TemplateError = files.transcoding_template.Error;
    /// Reads a query's parameters as the fields of a transcoded request.
    pub const read_query = files.transcoding_query.read_query;
    pub const QueryError = files.transcoding_query.Error;
};

/// google.rpc.Status in binary.
pub const status = struct {
    pub const encode = files.rpc_error.encode_status;
    pub const decode = files.rpc_error.decode_status;
};

/// Connect over WebSocket (Connect protocol, "WebSocket Streaming RPCs"): the rules of the
/// handshake, and the messages of one client-streaming or bidirectional call on one WebSocket
/// connection. The caller's HTTP library holds the upgrade and the frames (decision 59).
pub const websocket = struct {
    pub const Marker = files.websocket.Marker;
    pub const FrameType = files.websocket.FrameType;
    pub const Peer = files.websocket.Peer;
    pub const Message = files.websocket.Message;
    pub const ReadError = files.websocket.ReadError;
    /// Reads one whole WebSocket message.
    pub const read = files.websocket.read;
    pub const describe = files.websocket.describe;
    pub const frame_type = files.websocket.frame_type;
    pub const Order = files.websocket.Order;
    pub const ServerState = files.websocket.ServerState;
    pub const ClientState = files.websocket.ClientState;
    pub const CloseCode = files.websocket.CloseCode;
    pub const close_of_protocol_error = files.websocket.close_of_protocol_error;
    pub const code_without_end = files.websocket.code_without_end;
    pub const carries = files.websocket.carries;
    pub const CardinalityError = files.websocket.CardinalityError;
    pub const check_response_body = files.websocket.check_response_body;
    pub const check_response_end = files.websocket.check_response_end;
    pub const client_end_message = files.websocket.client_end_message;
    pub const write_metadata = files.websocket.write_metadata;
    pub const write_end = files.websocket.write_end;

    /// The handshake: the subprotocol, the Origin, and the deadline in the query.
    pub const Codecs = files.websocket_handshake.Codecs;
    pub const token = files.websocket_handshake.token;
    pub const select = files.websocket_handshake.select;
    pub const offer = files.websocket_handshake.offer;
    pub const selected = files.websocket_handshake.selected;
    pub const origin_permitted = files.websocket_handshake.origin_permitted;
    pub const Deadline = files.websocket_handshake.Deadline;
    pub const deadline_of_query = files.websocket_handshake.deadline_of_query;
    pub const Request = files.websocket_handshake.Request;
    pub const Options = files.websocket_handshake.Options;
    pub const Accepted = files.websocket_handshake.Accepted;
    pub const Decision = files.websocket_handshake.Decision;
    pub const accept = files.websocket_handshake.accept;

    /// The Metadata-JSON of an M message, and the rules of its keys.
    pub const metadata = struct {
        pub const encode = files.websocket_metadata.encode;
        pub const decode = files.websocket_metadata.decode;
        pub const Storage = files.websocket_metadata.Storage;
        pub const EncodeError = files.websocket_metadata.EncodeError;
        pub const DecodeError = files.websocket_metadata.DecodeError;
        pub const valid_key = files.websocket_metadata_keys.valid_key;
        pub const is_binary = files.websocket_metadata_keys.is_binary;
        pub const reserved = files.websocket_metadata_keys.reserved;
        pub const is_protocol_key = files.websocket_metadata_keys.is_protocol_key;
        pub const handshake_header_kept = files.websocket_metadata_keys.handshake_header_kept;
        pub const Refusal = files.websocket_metadata_keys.Refusal;
        pub const check_request = files.websocket_metadata_keys.check_request;
    };
};

test "the root exports the names a program calls" {
    try @import("public_names").expect(@This(), &.{
        "constants",   "Code",        "Protocol",      "Codec",       "WireFormat",    "Method",
        "StreamType",  "Idempotency", "Header",        "Detail",      "RpcError",      "Status",
        "Coding",      "Decoders",    "GzipEncoder",   "ZstdEncoder", "BrotliEncoder", "Encoders",
        "GzipDecoder", "ZstdDecoder", "BrotliDecoder", "Envelope",    "EnvelopeFlags", "EnvelopeReader",
        "EndStream",   "envelope",    "protocol",      "timeout",     "compression",   "error_json",
        "end_stream",  "trailers",    "get",           "status",      "Scratch",       "Lookup",
        "server",      "client",      "Client",        "HttpRule",    "http",          "websocket",
    });
}

test {
    std.testing.refAllDecls(files);
    _ = @import("exchange_test.zig");
    _ = @import("client_response_test.zig");
    _ = @import("transcoding/transcoding_test.zig");
    _ = @import("transcoding/transcoding_fuzz_test.zig");
}
