//! The messages of google/protobuf/descriptor.proto and google/protobuf/compiler/plugin.proto that
//! the plugin reads and writes, written by hand over connect-zig's own runtime (design §8 step 6).
//! Only the fields the generator reads are named; `decode` drops the rest (decision 5). Both files
//! are proto2, so each singular field has explicit presence and is a `?T`.
const proto = @import("protobuf");
const validate = @import("buf_validate_validate");
const Repeated = proto.Repeated;
const Descriptor = proto.Descriptor;
const field_of = proto.field_of;

/// FieldDescriptorProto.Label.
pub const Label = enum(i32) {
    optional = 1,
    required = 2,
    repeated = 3,
    _,
    pub const protobuf: proto.EnumDescriptor = .{ .full_name = "google.protobuf.FieldDescriptorProto.Label", .values = &.{
        .{ .name = "LABEL_OPTIONAL", .number = @intFromEnum(@This().optional) },
        .{ .name = "LABEL_REQUIRED", .number = @intFromEnum(@This().required) },
        .{ .name = "LABEL_REPEATED", .number = @intFromEnum(@This().repeated) },
    } };
};

/// FieldDescriptorProto.Type, whose numbers are the wire's type names.
pub const Type = enum(i32) {
    double = 1,
    float = 2,
    int64 = 3,
    uint64 = 4,
    int32 = 5,
    fixed64 = 6,
    fixed32 = 7,
    bool = 8,
    string = 9,
    group = 10,
    message = 11,
    bytes = 12,
    uint32 = 13,
    @"enum" = 14,
    sfixed32 = 15,
    sfixed64 = 16,
    sint32 = 17,
    sint64 = 18,
    _,
    pub const protobuf: proto.EnumDescriptor = .{ .full_name = "google.protobuf.FieldDescriptorProto.Type", .values = &.{} };
};

/// The edition features the generator reads (descriptor.proto, FeatureSet). Each value names a
/// choice, and 0 is unknown; a field with none set inherits its parent's.
pub const FeatureSet = struct {
    field_presence: ?i32 = null,
    enum_type: ?i32 = null,
    repeated_field_encoding: ?i32 = null,
    utf8_validation: ?i32 = null,
    message_encoding: ?i32 = null,
    pub const FieldNumber = enum(u29) { field_presence = 1, enum_type = 2, repeated_field_encoding = 3, utf8_validation = 4, message_encoding = 5 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.FeatureSet", .fields = &.{
        field_of(FieldNumber.field_presence, .int32, .{}),          field_of(FieldNumber.enum_type, .int32, .{}),
        field_of(FieldNumber.repeated_field_encoding, .int32, .{}), field_of(FieldNumber.utf8_validation, .int32, .{}),
        field_of(FieldNumber.message_encoding, .int32, .{}),
    } };
};

/// FeatureSet.FieldPresence's values.
pub const presence_explicit = 1;
pub const presence_implicit = 2;
pub const presence_legacy_required = 3;
/// FeatureSet.RepeatedFieldEncoding's values.
pub const encoding_packed = 1;
pub const encoding_expanded = 2;
/// FeatureSet.EnumType's values.
pub const enum_open = 1;
pub const enum_closed = 2;
/// FeatureSet.Utf8Validation's values.
pub const utf8_verify = 2;
pub const utf8_none = 3;
/// FeatureSet.MessageEncoding's values.
pub const message_length_prefixed = 1;
pub const message_delimited = 2;

pub const FieldOptions = struct {
    @"packed": ?bool = null,
    features: ?FeatureSet = null,
    /// `(buf.validate.field)`: protovalidate's extension of FieldOptions (validate.proto,
    /// "extend google.protobuf.FieldOptions"; decision 47).
    rules: ?validate.FieldRules = null,
    /// `(buf.validate.predefined)`: the CEL rules of an extension of a rule message
    /// (validate.proto, PredefinedRules).
    predefined: ?validate.PredefinedRules = null,
    pub const FieldNumber = enum(u29) { @"packed" = 2, features = 21, rules = 1159, predefined = 1160 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.FieldOptions", .fields = &.{
        field_of(FieldNumber.@"packed", .bool, .{}),     field_of(FieldNumber.features, .message, .{}), field_of(FieldNumber.rules, .message, .{}),
        field_of(FieldNumber.predefined, .message, .{}),
    } };
};

pub const FieldDescriptorProto = struct {
    name: ?[]const u8 = null,
    /// The message an extension extends, as ".package.Message".
    extendee: ?[]const u8 = null,
    number: ?i32 = null,
    label: ?Label = null,
    type: ?Type = null,
    type_name: ?[]const u8 = null,
    options: ?FieldOptions = null,
    oneof_index: ?i32 = null,
    json_name: ?[]const u8 = null,
    proto3_optional: ?bool = null,
    pub const FieldNumber = enum(u29) { name = 1, extendee = 2, number = 3, label = 4, type = 5, type_name = 6, options = 8, oneof_index = 9, json_name = 10, proto3_optional = 17 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.FieldDescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}),      field_of(FieldNumber.extendee, .string, .{}),
        field_of(FieldNumber.number, .int32, .{}),     field_of(FieldNumber.label, .@"enum", .{}),
        field_of(FieldNumber.type, .@"enum", .{}),     field_of(FieldNumber.type_name, .string, .{}),
        field_of(FieldNumber.options, .message, .{}),  field_of(FieldNumber.oneof_index, .int32, .{}),
        field_of(FieldNumber.json_name, .string, .{}), field_of(FieldNumber.proto3_optional, .bool, .{}),
    } };
};

pub const OneofOptions = struct {
    /// `(buf.validate.oneof)`: protovalidate's extension of OneofOptions (validate.proto,
    /// "extend google.protobuf.OneofOptions").
    rules: ?validate.OneofRules = null,
    pub const FieldNumber = enum(u29) { rules = 1159 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.OneofOptions", .fields = &.{field_of(FieldNumber.rules, .message, .{})} };
};

pub const OneofDescriptorProto = struct {
    name: ?[]const u8 = null,
    options: ?OneofOptions = null,
    pub const FieldNumber = enum(u29) { name = 1, options = 2 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.OneofDescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}), field_of(FieldNumber.options, .message, .{}),
    } };
};

pub const MessageOptions = struct {
    map_entry: ?bool = null,
    features: ?FeatureSet = null,
    /// `(buf.validate.message)`: protovalidate's extension of MessageOptions (validate.proto,
    /// "extend google.protobuf.MessageOptions").
    rules: ?validate.MessageRules = null,
    pub const FieldNumber = enum(u29) { map_entry = 7, features = 12, rules = 1159 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.MessageOptions", .fields = &.{
        field_of(FieldNumber.map_entry, .bool, .{}), field_of(FieldNumber.features, .message, .{}), field_of(FieldNumber.rules, .message, .{}),
    } };
};

pub const FileOptions = struct {
    features: ?FeatureSet = null,
    pub const FieldNumber = enum(u29) { features = 50 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.FileOptions", .fields = &.{field_of(FieldNumber.features, .message, .{})} };
};

pub const EnumValueDescriptorProto = struct {
    name: ?[]const u8 = null,
    number: ?i32 = null,
    pub const FieldNumber = enum(u29) { name = 1, number = 2 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.EnumValueDescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}), field_of(FieldNumber.number, .int32, .{}),
    } };
};

pub const EnumOptions = struct {
    features: ?FeatureSet = null,
    pub const FieldNumber = enum(u29) { features = 7 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.EnumOptions", .fields = &.{field_of(FieldNumber.features, .message, .{})} };
};

pub const EnumDescriptorProto = struct {
    name: ?[]const u8 = null,
    value: Repeated(EnumValueDescriptorProto, .message) = .{},
    options: ?EnumOptions = null,
    pub const FieldNumber = enum(u29) { name = 1, value = 2, options = 3 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.EnumDescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}), field_of(FieldNumber.value, .message, .{}), field_of(FieldNumber.options, .message, .{}),
    } };
};

pub const DescriptorProto = struct {
    name: ?[]const u8 = null,
    field: Repeated(FieldDescriptorProto, .message) = .{},
    nested_type: Repeated(DescriptorProto, .message) = .{},
    enum_type: Repeated(EnumDescriptorProto, .message) = .{},
    options: ?MessageOptions = null,
    oneof_decl: Repeated(OneofDescriptorProto, .message) = .{},
    /// The extensions a message declares, which its name scopes.
    extension: Repeated(FieldDescriptorProto, .message) = .{},
    pub const FieldNumber = enum(u29) { name = 1, field = 2, nested_type = 3, enum_type = 4, extension = 6, options = 7, oneof_decl = 8 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.DescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}),        field_of(FieldNumber.field, .message, .{}),     field_of(FieldNumber.nested_type, .message, .{}),
        field_of(FieldNumber.enum_type, .message, .{}),  field_of(FieldNumber.extension, .message, .{}), field_of(FieldNumber.options, .message, .{}),
        field_of(FieldNumber.oneof_decl, .message, .{}),
    } };
};

/// MethodOptions.IdempotencyLevel.
pub const IdempotencyLevel = enum(i32) {
    idempotency_unknown = 0,
    no_side_effects = 1,
    idempotent = 2,
    _,
    pub const protobuf: proto.EnumDescriptor = .{ .full_name = "google.protobuf.MethodOptions.IdempotencyLevel", .values = &.{} };
};

/// google.api.CustomHttpPattern: an HTTP method that `HttpRule.pattern` has no name for
/// (http.proto, HttpRule.custom).
pub const CustomHttpPattern = struct {
    kind: []const u8 = "",
    path: []const u8 = "",
    pub const FieldNumber = enum(u29) { kind = 1, path = 2 };
    pub const protobuf: Descriptor = .{ .full_name = "google.api.CustomHttpPattern", .fields = &.{
        field_of(FieldNumber.kind, .string, .{}), field_of(FieldNumber.path, .string, .{}),
    } };
};

/// google.api.HttpRule: one REST mapping of a method (http.proto, HttpRule; decision 57). The
/// file is proto3, so a field with no value is its default. `selector` is not read: it names a
/// method in a service configuration, and an option sits on its method.
pub const HttpRule = struct {
    pattern: ?union(enum) {
        get: []const u8,
        put: []const u8,
        post: []const u8,
        delete: []const u8,
        patch: []const u8,
        custom: CustomHttpPattern,
    } = null,
    body: []const u8 = "",
    additional_bindings: Repeated(HttpRule, .message) = .{},
    response_body: []const u8 = "",
    pub const FieldNumber = enum(u29) { get = 2, put = 3, post = 4, delete = 5, patch = 6, body = 7, custom = 8, additional_bindings = 11, response_body = 12 };
    pub const protobuf: Descriptor = .{ .full_name = "google.api.HttpRule", .fields = &.{
        field_of(FieldNumber.get, .string, .{ .oneof = "pattern" }),     field_of(FieldNumber.put, .string, .{ .oneof = "pattern" }),
        field_of(FieldNumber.post, .string, .{ .oneof = "pattern" }),    field_of(FieldNumber.delete, .string, .{ .oneof = "pattern" }),
        field_of(FieldNumber.patch, .string, .{ .oneof = "pattern" }),   field_of(FieldNumber.body, .string, .{}),
        field_of(FieldNumber.custom, .message, .{ .oneof = "pattern" }), field_of(FieldNumber.additional_bindings, .message, .{}),
        field_of(FieldNumber.response_body, .string, .{}),
    } };
};

pub const MethodOptions = struct {
    idempotency_level: ?IdempotencyLevel = null,
    /// `(google.api.http)`: the extension of MethodOptions that maps the method to REST
    /// (annotations.proto; decision 57).
    http: ?HttpRule = null,
    pub const FieldNumber = enum(u29) { idempotency_level = 34, http = 72295728 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.MethodOptions", .fields = &.{
        field_of(FieldNumber.idempotency_level, .@"enum", .{}), field_of(FieldNumber.http, .message, .{}),
    } };
};

pub const MethodDescriptorProto = struct {
    name: ?[]const u8 = null,
    input_type: ?[]const u8 = null,
    output_type: ?[]const u8 = null,
    options: ?MethodOptions = null,
    client_streaming: ?bool = null,
    server_streaming: ?bool = null,
    pub const FieldNumber = enum(u29) { name = 1, input_type = 2, output_type = 3, options = 4, client_streaming = 5, server_streaming = 6 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.MethodDescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}),     field_of(FieldNumber.input_type, .string, .{}),     field_of(FieldNumber.output_type, .string, .{}),
        field_of(FieldNumber.options, .message, .{}), field_of(FieldNumber.client_streaming, .bool, .{}), field_of(FieldNumber.server_streaming, .bool, .{}),
    } };
};

pub const ServiceDescriptorProto = struct {
    name: ?[]const u8 = null,
    method: Repeated(MethodDescriptorProto, .message) = .{},
    pub const FieldNumber = enum(u29) { name = 1, method = 2 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.ServiceDescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}), field_of(FieldNumber.method, .message, .{}),
    } };
};

pub const FileDescriptorProto = struct {
    name: ?[]const u8 = null,
    package: ?[]const u8 = null,
    dependency: Repeated([]const u8, .string) = .{},
    message_type: Repeated(DescriptorProto, .message) = .{},
    enum_type: Repeated(EnumDescriptorProto, .message) = .{},
    service: Repeated(ServiceDescriptorProto, .message) = .{},
    /// The extensions a file declares at its top level.
    extension: Repeated(FieldDescriptorProto, .message) = .{},
    options: ?FileOptions = null,
    syntax: ?[]const u8 = null,
    /// The edition of a file whose syntax is "editions": an `Edition` number such as 1000.
    edition: ?i32 = null,
    pub const FieldNumber = enum(u29) { name = 1, package = 2, dependency = 3, message_type = 4, enum_type = 5, service = 6, extension = 7, options = 8, syntax = 12, edition = 14 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.FileDescriptorProto", .fields = &.{
        field_of(FieldNumber.name, .string, .{}),          field_of(FieldNumber.package, .string, .{}),    field_of(FieldNumber.dependency, .string, .{}),
        field_of(FieldNumber.message_type, .message, .{}), field_of(FieldNumber.enum_type, .message, .{}), field_of(FieldNumber.service, .message, .{}),
        field_of(FieldNumber.extension, .message, .{}),    field_of(FieldNumber.options, .message, .{}),   field_of(FieldNumber.syntax, .string, .{}),
        field_of(FieldNumber.edition, .int32, .{}),
    } };
};

pub const CodeGeneratorRequest = struct {
    file_to_generate: Repeated([]const u8, .string) = .{},
    parameter: ?[]const u8 = null,
    proto_file: Repeated(FileDescriptorProto, .message) = .{},
    pub const FieldNumber = enum(u29) { file_to_generate = 1, parameter = 2, proto_file = 15 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.compiler.CodeGeneratorRequest", .fields = &.{
        field_of(FieldNumber.file_to_generate, .string, .{}), field_of(FieldNumber.parameter, .string, .{}), field_of(FieldNumber.proto_file, .message, .{}),
    } };
};

pub const GeneratedFile = struct {
    name: ?[]const u8 = null,
    content: ?[]const u8 = null,
    pub const FieldNumber = enum(u29) { name = 1, content = 15 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.compiler.CodeGeneratorResponse.File", .fields = &.{
        field_of(FieldNumber.name, .string, .{}), field_of(FieldNumber.content, .string, .{}),
    } };
};

/// CodeGeneratorResponse.Feature: FEATURE_PROTO3_OPTIONAL is 1.
pub const feature_proto3_optional: u64 = 1;
/// CodeGeneratorResponse.Feature: the plugin reads edition files and resolves their features.
pub const feature_supports_editions: u64 = 2;
/// The editions the plugin supports, as `Edition` numbers: from proto2 to 2024.
pub const edition_proto2: i32 = 998;
pub const edition_2024: i32 = 1001;

pub const CodeGeneratorResponse = struct {
    @"error": ?[]const u8 = null,
    supported_features: ?u64 = null,
    minimum_edition: ?i32 = null,
    maximum_edition: ?i32 = null,
    file: Repeated(GeneratedFile, .message) = .{},
    pub const FieldNumber = enum(u29) { @"error" = 1, supported_features = 2, minimum_edition = 3, maximum_edition = 4, file = 15 };
    pub const protobuf: Descriptor = .{ .full_name = "google.protobuf.compiler.CodeGeneratorResponse", .fields = &.{
        field_of(FieldNumber.@"error", .string, .{}),       field_of(FieldNumber.supported_features, .uint64, .{}),
        field_of(FieldNumber.minimum_edition, .int32, .{}), field_of(FieldNumber.maximum_edition, .int32, .{}),
        field_of(FieldNumber.file, .message, .{}),
    } };
};
