# What a `google.api.http` rule can say, and the test of each

connect-zig serves a method's `google.api.http` rules as transcoded routes
([decision 57](decisions.md)). The comments of
[http.proto](specs/google/api/http.proto) define gRPC transcoding, and no conformance suite exists
for it. This page lists each form that a rule can take, what connect-zig does with it, and the
tests that prove it. `tools/citations_check.sh` requires each test here to exist, and each
citation of http.proto to name a title of its comments or a field of `HttpRule`.

A test is a test of a Zig file, a case of `build/transcoding_check.zig`, or a request of
`tools/transcoding_differential/requests.txt`. A case of `zig build transcoding-check` is a rule
that must not compile. The plugin writes each rule, and the routes check it at compile time.

## The pattern

| What the rule says | What connect-zig does | Tests |
| --- | --- | --- |
| `get`, `put`, `post`, `delete`, or `patch` (http.proto, HttpRule.pattern) | The plugin writes the HTTP method and the path. A route takes that method alone. | `src/protoc_gen/http_test.zig`: "each pattern of a rule is written with its HTTP method, its body and its response body"; `src/connect_colibri/transcoding/transcoding_test.zig`: "a GET fills a variable of several segments, and the call's context names .http"; `src/connect_colibri/transcoding/transcoding_test.zig`: "a PUT rule takes PUT, and a query beside a body `*` fills its field"; `src/connect_colibri/transcoding/transcoding_test.zig`: "a body fills its field, and a field of the path wins over the body's"; `tools/transcoding_differential/requests.txt`: "DELETE /v1/shelves/5/books/walden" |
| `custom` with a kind such as HEAD or LOCK (http.proto, HttpRule.custom) | The kind is the HTTP method, a token of its own. | `src/connect_colibri/transcoding/transcoding_pattern.zig`: "a custom rule of kind `*` takes each HTTP method, and another kind is its own token"; `src/connect_colibri/transcoding/transcoding_test.zig`: "a custom rule of kind `*` takes each HTTP method, and another kind takes its own" |
| `custom` with the kind `*` | The route takes GET, PUT, POST, DELETE, and PATCH. | The two tests above |
| No pattern, an empty path, or an empty kind | The plugin fails the generation. | `src/protoc_gen/http_test.zig`: "a rule with no pattern, an empty path or method, or nested bindings fails the generation" |
| A rule on a stream method | The plugin writes the rule, and no route serves it. | `src/protoc_gen/http_test.zig`: "the Routes list a transcoded route for each unary method with rules, after the other routes"; `src/connect_colibri/transcoding/transcoding_pattern.zig`: "a last `**` is the pattern's wildcard, each binding of a rule is a group, and a stream has none" |
| A path that a rule of another HTTP method takes | 405, and `Allow` names the methods whose rules take the path. Else 404. | `src/connect_colibri/transcoding/transcoding_test.zig`: "a path that a rule of another method takes gets 405 with Allow, and 404 when none takes it"; `src/connect_colibri/transcoding/transcoding_allow.zig`: "an Allow value names each group that takes the path, and HEAD after GET" |
| Two rules that match the same requests | They do not compile. | `build/transcoding_check.zig`: "rules_same"; `build/transcoding_check.zig`: "verbs_same" |

## The path template

| What the rule says | What connect-zig does | Tests |
| --- | --- | --- |
| Literals, `*`, `**`, and a verb (http.proto, "Path template syntax") | The template parses into its segments and its verb. | `src/connect/transcoding/transcoding_template.zig`: "the templates of http.proto's comments parse into segments and variables"; `src/connect/transcoding/transcoding_template.zig`: "a template holds `*`, `**`, a verb, and a variable of several segments"; `src/connect/transcoding/transcoding_fuzz_test.zig`: "fuzz: a template of the grammar parses into its structure, and any text parses or is refused" |
| `{var}`, `{var=*}`, and `{var=a/*/b/*}` | A variable takes the text of its segments. | `src/connect_colibri/transcoding/transcoding_test.zig`: "a GET fills a variable of several segments, and the call's context names .http"; `src/connect_colibri/transcoding/transcoding_fields.zig`: "a variable's text joins what its segments matched, and the query's fields come first" |
| `{var=**}` at the end, before a verb or not | A last `**` takes the rest of the path. | `src/connect_colibri/transcoding/transcoding_test.zig`: "a last `**` takes the rest of the path, and an additional binding is a route of its own" |
| `**` before the last segment, a variable in a variable, or other text the grammar refuses | It does not compile. | `src/connect/transcoding/transcoding_template.zig`: "a text the grammar refuses is no template"; `build/transcoding_check.zig`: "template_malformed" |
| One field in two variables | It does not compile. | `src/connect/transcoding/transcoding_template.zig`: "a template that names one field in two variables is no template"; `build/transcoding_check.zig`: "field_twice" |
| More segments or variables than `connect.constants.limits` allows | It does not compile. | `src/connect/transcoding/transcoding_template.zig`: "a template past the limits is too long, and one at them parses"; `build/transcoding_check.zig`: "template_too_long" |
| A verb after a variable, or after a literal | The verb picks a rule among those that share a pattern. | `src/connect_colibri/transcoding/transcoding_test.zig`: "a verb after a variable names one of the rules that share a pattern"; `src/connect_colibri/transcoding/transcoding_test.zig`: "a verb after a literal is a part of the pattern, and a query fills a field"; `src/connect_colibri/transcoding/transcoding.zig`: "a path's verb names the rule, and a path with another verb names the rule with none" |
| A literal or a verb with a percent escape | It does not compile: colibri's router matches no path with one. | `build/transcoding_check.zig`: "literal_escaped"; `build/transcoding_check.zig`: "verb_escaped" |
| A variable's field path, such as `{book.name}` | The path opens each message on its way. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a path of several names opens each message on its way once"; `src/connect_colibri/transcoding/transcoding_test.zig`: "a body fills its field, and a field of the path wins over the body's" |
| A variable that names no field | It does not compile. | `build/transcoding_check.zig`: "variable_unknown" |
| A variable whose path goes through a field that is no message | It does not compile. | `build/transcoding_check.zig`: "variable_not_message"; `src/protobuf/transcoding/transcoding_decode_test.zig`: "a path variable names a singular field that a text fills, under messages alone" |
| A variable that names a repeated field or a map (http.proto, "Special notes") | It does not compile. | `build/transcoding_check.zig`: "variable_repeated" |
| A variable that names a message, which no text fills | It does not compile. | `build/transcoding_check.zig`: "variable_no_text" |
| An escape in a segment's value (http.proto, "Path template syntax") | Each segment is decoded by itself. | `src/connect_colibri/transcoding/transcoding_test.zig`: "a GET fills a variable of several segments, and the call's context names .http" |
| "%2F" in a variable of several segments | colibri's router matches no segment that encodes "/", so the request gets 404. http.proto leaves "%2F" as it is. | `tools/transcoding_differential/requests.txt`: "GET /v1/shelves/1/books/a%2Fb" |

## The body

| What the rule says | What connect-zig does | Tests |
| --- | --- | --- |
| No body (http.proto, HttpRule.body) | The request has no body. The path and the query fill each field. A body is refused. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a body field's null, a body where the rule has none, and a name of no field"; `src/connect/transcoding/transcoding_test.zig`: "a transcoded message with no body is its fields alone"; `src/connect/transcoding/transcoding_test.zig`: "a rule with a body requires JSON's content type, and a rule with none requires no type" |
| The body `*` | The body is the message. A field of the path wins over the body's. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "the body is the message, and a field of the path or the query wins over the body's"; `src/connect/transcoding/transcoding_test.zig`: "a transcoded message is the whole body, and a field of the path wins over the body's" |
| The body `*`, with a query (http.proto, "Rules for HTTP mapping") | The rule has no query parameter. A route takes one anyway, as vanguard-go does, and its value wins over the body's. | `src/connect_colibri/transcoding/transcoding_test.zig`: "a PUT rule takes PUT, and a query beside a body `*` fills its field"; `tools/transcoding_differential/requests.txt`: "POST /v1/shelves/1/books/cosmos:lend?reader=ana {}" |
| A message field | The body is that field. The path and the query fill each other field, and the fields under it. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "the body is one field of the message, with the fields under it in its record"; `src/connect/transcoding/transcoding_test.zig`: "a transcoded message is the body's field, with the fields of the path and the query" |
| A scalar, a repeated field, or a oneof's member | The body is the field's JSON value: an array for a repeated field. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "the body is one field of the message, with the fields under it in its record" |
| A map | The body is a JSON object. | `src/protobuf/transcoding/transcoding_forms_test.zig`: "a body that names a map is a JSON object, and a field of the query fills another field" |
| A well-known type | The body is that type's JSON, such as a string for a Timestamp. | `src/protobuf/transcoding/transcoding_forms_test.zig`: "a body that names a well-known type is that type's JSON" |
| A field by its JSON name, a field under another, or no field | It does not compile, and the decode refuses it. | `build/transcoding_check.zig`: "body_json_name"; `build/transcoding_check.zig`: "body_field_path"; `build/transcoding_check.zig`: "body_unknown"; `src/protobuf/transcoding/transcoding_decode_test.zig`: "a body field's null, a body where the rule has none, and a name of no field" |
| A body that is no JSON of the field, or a content type that is not JSON | `invalid_argument`, or 415. | `src/connect_colibri/transcoding/transcoding_test.zig`: "a request no decode reads gets invalid_argument, and its handler does not run"; `src/connect/transcoding/transcoding_test.zig`: "a rule with a body requires JSON's content type, and a rule with none requires no type" |

## The query

| What the request says | What connect-zig does | Tests |
| --- | --- | --- |
| A field of each scalar kind (http.proto, "Rules for HTTP mapping") | The text is the field's value. An enum is its name or its number. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a text of the path or the query fills a field of each scalar kind"; `src/protobuf/transcoding/transcoding_decode_test.zig`: "a text that is not its field's value is refused" |
| A field by its .proto name or by its JSON name | Either names the field. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a field is named by its .proto name or by its JSON name" |
| A repeated scalar, as `?a=1&a=2` | Each text is one element. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a repeated field takes one element from each text that names it" |
| A field under a message, as `?a.b=c` | The texts under one message go into one record of it. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "the fields that go through one message field are written as one record of it" |
| A well-known type that JSON writes as one scalar | The text is that scalar. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a well-known type that JSON writes as one scalar takes that scalar's text" |
| A repeated message, a map, a message, or a Value (http.proto, "Special notes") | Refused: no text fills it. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a text that names no field, or a field that no text fills, is refused" |
| A name of no field | Refused. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a text that names no field, or a field that no text fills, is refused" |
| A singular field twice, or in the path and in the query | `invalid_argument`. | `src/protobuf/transcoding/transcoding_decode_test.zig`: "a field that is not repeated takes one text, under either of its names"; `tools/transcoding_differential/requests.txt`: "GET /v1/shelves/1/books/dune?name=shelves/1/books/cosmos" |
| Two members of one oneof | The last one stays, as in a JSON object. | `src/protobuf/transcoding/transcoding_forms_test.zig`: "a query that names two members of one oneof keeps the last, as a JSON object does" |
| Escapes, "+", and pairs with no "=" | Each pair is decoded. A bad escape is refused. | `src/connect/transcoding/transcoding_query.zig`: "a query's parameters are fields, in order, percent-decoded"; `src/connect/transcoding/transcoding_query.zig`: "an empty pair is skipped, and a pair with no '=' has an empty value"; `src/connect/transcoding/transcoding_query.zig`: "a bad escape, a parameter too many and octets too many are refused"; `src/connect/transcoding/transcoding_fuzz_test.zig`: "fuzz: fields written as a query read back as the fields, and any query reads or is refused" |
| A message as a JSON body and as a query | Both decode into one message. | `src/protobuf/transcoding/transcoding_fuzz_test.zig`: "fuzz: a message's JSON body and its query's texts decode into one message" |

## The response body

| What the rule says | What connect-zig does | Tests |
| --- | --- | --- |
| No `response_body` (http.proto, HttpRule.response_body) | The reply is the message's JSON. | `src/protobuf/transcoding/transcoding_encode_test.zig`: "a response with no response_body is the message in JSON"; `src/connect/transcoding/transcoding_test.zig`: "a transcoded reply is the message's JSON, or the JSON of the field response_body names" |
| A scalar or a well-known type | The reply is its JSON, at its default too. | `src/protobuf/transcoding/transcoding_encode_test.zig`: "a response_body names a scalar field, which is written at its default too" |
| A repeated field or a map | The reply is its array or its object, empty too. | `src/protobuf/transcoding/transcoding_encode_test.zig`: "a response_body names a repeated field or a map, which is written when it is empty too" |
| A message field | The reply is its JSON, or `{}`. | `src/protobuf/transcoding/transcoding_encode_test.zig`: "a response_body names a message field, which is {} when it is absent"; `src/connect_colibri/transcoding/transcoding_test.zig`: "response_body names the one field the reply holds" |
| A oneof's member | Its value when set, and its default otherwise. | `src/protobuf/transcoding/transcoding_encode_test.zig`: "a response_body names a oneof's member: its value when set, and its default otherwise" |
| A field by its JSON name, or no field of the response | It does not compile, and the reply fails. | `build/transcoding_check.zig`: "response_body_json_name"; `build/transcoding_check.zig`: "response_body_unknown"; `src/protobuf/transcoding/transcoding_encode_test.zig`: "a response_body that names no field, or a buffer with no space, fails the encode"; `src/connect/transcoding/transcoding_test.zig`: "a response_body that names no field of the message fails the reply" |

## A raw body

[httpbody.proto](specs/google/api/httpbody.proto) defines `google.api.HttpBody`, a body that is no
JSON: its `data` is the octets, and its `content_type` the Content-Type. connect-zig ships the
type as `connect_zig.google_api_httpbody` (decision 57 as amended on 2026-12-08). Where
httpbody.proto says nothing, connect-zig answers as vanguard-go v0.6.0 does.

| What the rule or the request says | What connect-zig does | Tests |
| --- | --- | --- |
| A file that imports httpbody.proto | The generated code takes the type from connect-zig. | `src/protoc_gen/main_test.zig`: "a file that names google.api.HttpBody names connect-zig's copy through connect_zig" |
| The body `*` of a request that is an `HttpBody` | The body is its `data`, raw, and the request's Content-Type its `content_type`. A route takes each content type, and none. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "the body `*` of an HttpBody is its data, raw, under the request's content type"; `src/connect/transcoding/transcoding_test.zig`: "a rule whose body is a raw HttpBody takes each content type, and none"; `src/connect_colibri/transcoding/transcoding_raw_test.zig`: "the body `*` of an HttpBody takes each content type, and none, and fills it raw"; `tools/transcoding_differential/requests.txt`: "POST /v1/covers:check raw image/png 89504e470d0a1a0a00ff" |
| A body that names a field that holds an `HttpBody` | The field is the body, raw. The path and the query fill each other field. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "a body that names a field of an HttpBody fills that field raw, and the path fills the rest"; `src/connect_colibri/transcoding/transcoding_raw_test.zig`: "a body that names an HttpBody fills it raw, and response_body sends it raw"; `tools/transcoding_differential/requests.txt`: "PUT /v1/shelves/1/books/dune/cover raw image/png 89504e470d0a1a0a00ff" |
| A field of the path or the query under a raw body | `invalid_argument`: the body sets it. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "a field of the path or the query under a raw body is refused, as vanguard-go refuses it"; `src/connect_colibri/transcoding/transcoding_raw_test.zig`: "a query that names a field under a raw body gets invalid_argument, as vanguard-go answers"; `tools/transcoding_differential/requests.txt`: "PUT /v1/shelves/1/books/dune/cover?cover.data=aGk raw text/plain 6869" |
| A Content-Type that is no UTF-8 | `invalid_argument`, as for each string of a message. vanguard-go v0.6.0 closes the connection. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "a raw content type that is no UTF-8 is refused, as each string of a message is" |
| A raw body past the route's space | Refused. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "a raw body fills the transcoder's buffer, and one octet more is refused" |
| The body `*` of a message that holds an `HttpBody`, or a body that names a field of one | The body is JSON, as for each other message. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "a body that is no raw HttpBody stays JSON" |
| A response that is an `HttpBody`, or a `response_body` that names a field that holds one | The reply is its `data`, raw, under its `content_type`. `extensions` stays out. A `response_body` field that is not set is a reply of no octets. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "a reply that is an HttpBody, or whose response_body names one, is its data, raw"; `src/connect_colibri/transcoding/transcoding_raw_test.zig`: "a reply that is an HttpBody goes out raw under its content type, or the default"; `tools/transcoding_differential/requests.txt`: "GET /v1/shelves/1/books/dune/cover" |
| A raw reply with no `content_type` | The Content-Type is `application/octet-stream`. | `src/connect_colibri/transcoding/transcoding_raw_test.zig`: "a reply that is an HttpBody goes out raw under its content type, or the default"; `tools/transcoding_differential/requests.txt`: "PUT /v1/shelves/1/books/dune/cover raw -" |
| A raw reply whose `content_type` holds CR, LF or NUL (RFC 9110 §5.5) | `internal`, before the head goes out. The interceptors see it. vanguard-go v0.6.0 sends a space in place of each. | `src/connect_colibri/transcoding/transcoding_raw_test.zig`: "a reply whose content type is no field value fails internal, and the interceptor sees it"; `src/connect_colibri/transcoding/transcoding_raw_test.zig`: "an interceptor that clears that error does not send the content type" |
| A raw reply past the route's space | Refused. | `src/protobuf/transcoding/transcoding_raw_test.zig`: "a raw reply longer than the output is refused" |

## Additional bindings

| What the rule says | What connect-zig does | Tests |
| --- | --- | --- |
| Bindings one level deep (http.proto, HttpRule.additional_bindings) | Each binding is a route of its own, with its own body. | `src/protoc_gen/http_test.zig`: "a rule's additional bindings follow it, and a method with no option has no rules"; `src/connect_colibri/transcoding/transcoding_test.zig`: "a last `**` takes the rest of the path, and an additional binding is a route of its own" |
| A binding with bindings of its own | The plugin fails the generation. | `src/protoc_gen/http_test.zig`: "a rule with no pattern, an empty path or method, or nested bindings fails the generation" |

## What the option cannot say

- `selector` (http.proto, HttpRule.selector) names a method in a service configuration. An option
  sits on its method, so the plugin does not read it.
- The message `Http`, with its `rules` and `fully_decode_reserved_expansion`, is a service
  configuration. connect-zig reads no service configuration (decision 57).
