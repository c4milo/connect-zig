# connect-zig decisions

Each entry is numbered and states what it beat. A change that reverses an entry amends the entry
first. Cite an entry by number in code and commits ("decision 6").

## Scope and shape

1. **The full stack, in one repository.** connect-zig holds a protobuf runtime (binary and proto3
   JSON), a Connect client and server, and the protoc plugin `protoc-gen-connect-zig`, which
   `buf generate` runs. It speaks three protocols, as connect-go does: Connect, gRPC, and
   gRPC-Web. Beaten: a runtime alone, which leaves every user to write the RPC layer; and Connect
   alone, which cannot talk to gRPC servers.

2. **Three library modules and one executable.** `protobuf` knows no RPC. `connect` is the
   protocol core and knows no HTTP library: it reads header values and body bytes the caller
   passes, and writes header values and body bytes into storage the caller owns. `connect_colibri`
   is the one module that imports colibri. Beaten: one module over colibri, which ties the
   protocol rules to one transport and makes them harder to test.

3. **No I/O, and no clock.** The library makes no system call and reads no clock. A deadline is
   an instant in nanoseconds that the caller passes, as colibri passes time (colibri
   non-negotiable 3). The `io`, `determinism`, and `heap` lint rules hold `src/` to it. Beaten:
   reading the clock for `Connect-Timeout-Ms`, which makes a test depend on the machine.

4. **No allocator in `src/`.** Every buffer is the caller's. Sizes are named constants or caller
   choices. The one exception is the plugin executable in `src/protoc_gen/`: it is a program, not
   the library, and it uses the arena `std.process.Init` gives it. Beaten: an allocator parameter
   on decode, which colibri and stdx both refuse (colibri non-negotiable 4, stdx non-negotiable 2).

39. **The package exports the colibri modules a program builds on.** Ruled by the owner on
    2026-11-14. Amended by decision 52: the modules are fields of `connect_zig`.
    - `build.zig` exports colibri's `server`, `client`, `http`, `tls`, and `colibri` modules under
      colibri's own names. A program takes them as it takes `connect_colibri`:
      `dependency.module("server")`.
    - A program thus builds its router, its server, and its client on the one colibri that
      `connect_colibri` uses. Two colibri instances in one build fail: Zig finds one file in two
      modules.
    - The build option `rotor` goes to colibri. With `.rotor = true`, a program gets the
      `.private` kinds of `colibri.Server` and `colibri.Client`, which run on Rotor. Without it,
      a dependent fetches no Rotor, and the library still needs none (decision 32).
    - `tools/package_check.sh` proves it. A project that depends on connect-zig alone generates
      code with the plugin, and serves a method over TLS on TCP and over h3 on UDP, under the
      test identity (decision 25). It calls the method with `connect_colibri`'s client over h2
      and h3, and with curl over h11.
    - Why: before this, a project that followed the README could not reach `server.Router` or
      `client.ConnectionPool`. A project that added colibri itself got a second instance, unless
      it passed connect-zig's three arguments exactly. It could not build on Rotor at all.
    - Beaten: the README states the three arguments that colibri takes, and a `rotor` option. A
      program then repeats connect-zig's request, and a change of that request breaks it.

52. **A program imports one module, `connect_zig`, and a build option leaves colibri out of
    it.** Ruled by the owner on 2026-11-24.
    - The package exports one module, `connect_zig`. Its fields name `protobuf`, `connect`,
      `protovalidate`, stdx's `platform`, the generated code of validate.proto and
      descriptor.proto, and, with colibri, `connect_colibri`, `oidc`, and colibri's `server`,
      `client`, `http`, `tls`, and `colibri` (amended below). Each is the module the library builds on, so a
      program and its generated code hold one copy of each, and a program names no stdx.
    - The build option `colibri`, true by default, chooses whether the module names colibri. A
      program that codes or checks messages, or runs the protocol on an HTTP library of its
      own, passes `.colibri = false`. Its module then reaches no colibri module, and the
      program links no chapulin and no libc. A colibri name it uses stops the build with a
      message that names the option.
    - Generated code imports `connect_zig`, and reads `protobuf`, `connect`, `protovalidate`,
      and the library's generated code from it. The two files of the library's own generated
      code import `protobuf` and each other by module, since the library builds them below
      `connect_zig`.
    - The build's own checks and benchmarks give generated code the module without colibri,
      so a check that serves no RPC links no chapulin.
    - This amends decision 39: colibri's modules are fields of `connect_zig`, and no longer
      exports of their own.
    - `examples/std_http` serves ELIZA on `std.http.Server` and calls it with
      `std.http.Client`, with `.colibri = false`. It is the first program that runs the
      protocol over a socket on an HTTP library other than colibri. `std.http` speaks HTTP/1.1
      and sends no trailers, so it speaks Connect and gRPC-Web, and not gRPC.

    Beaten:
    - One module that always names colibri. A program that imports it links chapulin and libc
      and defines `ch_assert_fail`, even one that only codes messages, because Zig links the
      objects of every module a compilation reaches.
    - `connect_zig` beside an exported `protobuf`, with generated code that imports one or the
      other. A file with rules then had to import `connect_zig` for `protovalidate`, so a
      program that validates and serves nothing linked chapulin, and a program of messages
      whose schema declares a service did too.
    - `connect_zig` beside a second module with no colibri. A program then maps the name of
      generated code to one of two modules. A build option is what a Cargo feature is to
      tonic, whose transport is a default feature, and connect-zig already takes `rotor` so.
    - What it costs: two projects in one build must pass connect-zig the same `colibri` and
      `rotor`, or Zig builds two packages and the compile fails with a file in two modules.
    - Amended on 2026-11-25, on the owner's word: colibri at a88c515 exports one module,
      `colibri`, which names each of its others (colibri decision 170). `connect_colibri` and
      `connect_zig` import it, and read `server`, `client`, `http`, and `tls` from it. Decision
      32 keeps its point: the library names none of colibri's kinds on Rotor, `colibri.Server`
      and `colibri.Client`, and the `layering` rule still refuses a chain that starts with
      `colibri` outside `src/connect_zig`. The owner had CLAUDE.md's third non-negotiable say so
      the same day.
    - Amended again on 2026-11-25, on the owner's choice: no program uses the API yet, so each
      name says one thing once. `connect_zig` names `CpuFeatures`, stdx's type, in place of the
      whole `platform` module: a program needs the type alone, and connect-zig exports no other
      part of stdx, as colibri exports nothing of chapulin (colibri decision 162). It names
      `colibri` and no longer `server`, `client`, `http`, or `tls` beside it, so a program writes
      `connect_zig.colibri.server`. Beaten: the whole `stdx` module, which makes stdx's API part
      of connect-zig's; and the four names beside `colibri`, two names for each module.
    - Amended by the owner on 2026-12-05: the module's root is `src/connect.zig`, at the root
      of `src/`, and its test of a program's messages is `src/messages_test.zig`. A reader who
      opens `src/` finds the package's entry point first, and each library module in a folder
      beside it. The owner named the file `connect.zig`. The module keeps its name,
      `connect_zig`, which each program imports. The `layering` rule now leaves out that one
      file. Before: `src/connect_zig/connect_zig.zig`, a folder of its own as each library
      module has.
    - Kept by the owner on 2026-12-21: `connect_zig` names no `memset`. Zig 0.16's `memset`
      stores one octet at a time on Linux, and stdx gives a vector one, which each program
      exports from its root file (stdx's decision 41 as amended). A library that exports it
      collides with its program's, so a program adds stdx itself, at connect-zig's pin and with
      its options (decision 34). Each program of this tree whose build links stdx exports it,
      the examples among them, and the `memset-export` lint rule checks each root. Beaten:
      `connect_zig` names `memset` and `memset_applies`; and a function of connect-zig's own
      that exports it.

41. **Each example is a Zig project of its own.** Ruled by the owner on 2026-11-14.
    - `examples/<name>/` holds `build.zig`, `build.zig.zon`, `buf.gen.yaml`, `proto/`, `gen/`, and
      `src/`. Its manifest names connect-zig by path, `../..`. A reader copies the folder, and
      swaps the path for a URL.
    - `examples/harness` is a package, not an example: colibri's in-memory links, the server and
      client rounds over h11, h2, and h3, the test identity, and chapulin's hook. Each project that
      runs in memory depends on it by path. `socket_server` depends by path on the projects
      whose services it serves.
    - `examples/quickstart` is the README's "Use it in your project", as a project.
      `tools/package_check.sh` builds it against a fetched copy of connect-zig, so no program
      source lives in a script.
    - The root's `zig build examples` runs `zig build test` in each project, with the root's
      package folder and cache. So the tree fetches each package once and compiles each module
      once. `zig build example-<name>` and `zig build run-eliza-server` stay.
    - The coverage converter, the interop client, and the test of the generated code are checks,
      not examples. They move to `tools/`, with the schemas that only they read.
    - Why: a reader copies one folder and has a program that builds. Each project writes the
      build that a dependent writes, so the examples prove decision 39 too.
    - Beaten: one build for every example, which hides the build a project writes; and a copy
      of the harness in each project, which repeats about 900 lines in six places.
    - Amended the same day, on the owner's choice: each example owns the schema it is about, and
      no project holds every proto. `demo.proto` splits into one schema for each of streaming,
      interceptors, and errors. A project that builds on another example's service, such as
      `socket_server`, `std_io`, and `sans_io_call`, depends on that project by path and imports
      its exported modules. The interop service, which only the checks call, moves to
      `tools/interop_server` with a server of its own. `large.proto` stays beside
      `kitchen.proto`, whose `shared.proto` it imports. Beaten: one project of every proto,
      which makes each example depend on schemas it does not use.
    - Amended again the same day, on the owner's choice: each example is also a program to play
      with. `zig build serve -- [port]` serves its service on a real socket, over TLS under the
      test identity, on h11, h2, and h3, through the harness's `Served`. Each project keeps its
      `App` and route table in `src/app.zig`, which the check and the server share.
    - A project that depends on another passes connect-zig the same options, or Zig builds a
      second `connect` module. `eliza` and the harness take a `rotor` option for a project with
      no Rotor, such as `std_io` (decision 32).

42. **Every tree of hand-written Zig takes the library's rules.** Ruled by the owner on
    2026-11-14.
    - `examples/`, `bench/`, `conformance/`, and the programs of `tools/` take every lint rule
      that `src/` takes, except the four that state what a library is: no allocator, no I/O, no
      clock, and no Rotor. A program owns its memory, its sockets, its clock, and its loop. `tools/`
      joined when the checks moved there from `examples/` (decision 41).
    - Each tree names its limits in a `constants.zig`, as `src/` does (the `magic-numbers`
      rule).
    - A program holds no container-level `var` (the `global-state` rule). Its `main` allocates
      one `State` from `init.arena` before the first call, with `rawAlloc` (decision 48), and
      hands a pointer to each function.
      TigerStyle allocates once, at startup, in the same way. The allocator gives the type's
      alignment, which Zig 0.16's x86_64 backend does not always give a static.
    - Why: a reader copies an example into a program, so the rules that hold the library to its
      bar hold the copy to it too. The package check's program lived in a shell script that no
      rule read, and a misaligned static reached CI that way.
    - Beaten: one aligned static `State` that the rule allows by name, since pepegrillo's rule
      has no such option; and `threadlocal` statics, which break `std_io_server`'s queue, which
      its tasks share across threads.

48. **A program takes its `State` from `rawAlloc`, so a page holds memory only once it is
    written.** The owner asked on 2026-11-23 for the sink to hold less memory: in CI's run 266 it
    peaked at 321 MiB, where connect-rust grew to 54 MiB.
    - In Debug and ReleaseSafe, `Allocator.create` writes the undefined pattern over the whole
      value it returns. A program's `State` holds every buffer it will use (decision 42), so that
      write puts each page of it in memory at the start. The sink's `State` is 331 MB: 137 MB of
      server, 123 MB of router with its calls' storage, 44 MB of TLS buffers, and 28 MB of zstd and
      brotli decoders. It was 318 MiB in memory before its first connection.
    - So each program calls `rawAlloc` on its arena and casts the result to `*State`. The pages
      stay unmapped until the program first writes them. The sink starts in 6 MiB, and under the
      peak part's 64 calls of 512 spans it grew to 75 MiB on an x86-64 machine. What it holds now
      is what its connections and calls write.
    - The lint rule `state-fill` (`tools/lint/state_fill.zig`) refuses `.create(State)` in every
      tree of hand-written Zig, so a new program cannot bring the fill back.
    - What it costs: a read of a field that `main` never wrote gives zeros, not the pattern, so
      Debug no longer shows such a read as `0xaa`. Every program writes each field it reads
      before it reads it, and the tests that serve and call each example pass.
    - Beaten: building the programs ReleaseFast, which drops the fill and every safety check
      with it, where `-Drelease` builds ReleaseSafe; a smaller `State`, which would only cut the
      cost of a fill that need not happen; and a helper in the library, which would name an
      allocator in `src/` (decision 4).

## Protobuf

5. **Unknown fields are dropped in v0.** `decode` skips a field it does not know, groups included,
   and `encode` writes only known fields. Beaten: keeping them as a span of the input, which costs
   a field in every struct before any user needs it. Decision 24 keeps them.

6. **Decoding copies nothing.** A string or bytes field is a slice of the input. A repeated field
   is a `Repeated(T, kind)`: either `items`, which a program sets to encode, or a view of the
   enclosing message's bytes from the field's first record to its last, plus the field number,
   which an iterator reads (packed and unpacked). A singular message that may contain its own type is a `Lazy(T)`: encoded bytes or a
   pointer. Beaten: decoding into caller arrays, which needs a size for every repeated field.

   Cost: a view names one span. When a singular message field occurs twice in one input, and the
   first occurrence set a `Repeated` view or a `Lazy` field in it, the merge cannot hold both
   spans. `decode` then returns `error.MergeUnsupported` and fails closed, instead of keeping one
   occurrence's elements. A serializer never writes a message field twice, so this needs an
   input built by hand or by concatenation.

   Amended on 2026-11-13 by decision 37: `decode_into` reads each repeated field's elements
   into storage the caller passes, once, and `decode` keeps the views above.

7. **Field types.** Implicit-presence scalars are plain values with defaults (`x: i32 = 0`).
   Explicit presence (`optional`, proto2) is `?T`. A singular message is `?Sub`, or `Lazy(Sub)`
   when it is recursive. A oneof is `?union(enum)`. A map is a `Repeated` of its entry messages.
   An enum is a non-exhaustive `enum(i32)`, so an unknown number decodes (proto3 enums are open).
   Its tags are the value names in lower snake case, and its `EnumDescriptor` lists the .proto
   names, aliases included, for JSON. Beaten: Zig tags spelled as the .proto names, which
   breaks the naming rule and cannot hold aliases.

8. **The table is named `protobuf`, and generated code imports the runtime as `proto`.** A
   struct's `pub const protobuf: Descriptor` is the name the design settled. A file that also
   names the import `protobuf` makes the reference ambiguous, which Zig refuses. Generated code
   and tests write `const proto = @import("protobuf");`.

9. **JSON decode transcodes to binary.** `decode_json` reads the JSON text with stdx's
   `json.TextReader` and writes the binary encoding into a scratch buffer the caller owns, then
   decodes that with `decode`. Strings and bytes then point into the scratch buffer. A nested
   message's length is written into a 5-byte placeholder once the message ends, and the body
   moves up to meet the octets the length needs, so the binary is canonical: an Any keeps its
   message's bytes as they are, and Go writes them canonical. Beaten: a second decoder that writes
   struct fields from JSON, which doubles the merge and presence rules.
   Amended on 2026-11-14: `decode_json` decodes the transcoder's binary one level, as
   `Lazy.get` decodes bytes `decode` checked, and does not check each nested payload again.
   The transcoder read the JSON to its full depth and checked each value as it wrote it: stdx
   refuses a lone surrogate and any text that is not UTF-8, and each scalar is parsed into its
   field's type. A test, and a fuzz test, hold that what the transcoder writes passes `decode`
   whole. The second check read each subtree again, and cost tree's JSON decode 30% more
   instructions, as the owner asked on 2026-11-14 to cut JSON decode on arm64.
   Amended on 2026-11-14 again: an array of a field the descriptor packs is written as one
   packed record, as an encoder writes it, where each element was a record of its own. The
   binary is canonical then, as an Any keeps it, and the decode reads one record for the array.
   Amended on 2026-11-30 by decision 53: `Decoder.decode` with `.format = .json` takes the place
   of `decode_json`, and its `.json` names the scratch buffer `.binary` and the token buffer
   `.tokens`.

50. **A program decodes and encodes with a `Decoder` and an `Encoder`, which take its CPU
    features once.** Ruled by the owner on 2026-11-24
    (https://github.com/c4milo/connect-zig/issues/14): a library takes the CPU features its
    program detects, and a program sets them as it starts and uses them from then on.
    - `protobuf.Decoder.init(cpu_features)` makes the value that holds `decode`, `decode_into`,
      `decode_into_use`, `merge`, `decode_json` and `decode_json_with`. Each checks a string for
      UTF-8 with those features. `protobuf.Encoder` holds `encode_json` and `encode_json_with`.
      Binary `encode` and `encoded_len` use no feature and stay free functions.
    - A decode checks each string of its input once. A repeated field's iterator and `Lazy.get`
      read bytes a decode checked, and check no string again, as they check no nested message
      again (decision 9 as amended). A view or a `Lazy` a program sets itself is the
      program's to keep well formed, as the strings of `items` are, which `encode` does not
      check either.
    - The features go down a decode in its context, the value each mode carries to each level:
      a checked decode carries a pointer to them, a stored one its `Store`, which holds the
      pointer, and a shallow one nothing. `wire.Reader` stays as it was.
    - `connect` makes a `Decoder` or an `Encoder` from the features of the call's server
      options or of its `Client`, which the program set once (decisions 10 and 51). A test, a
      benchmark and a check program use the build target's features. The lint's rule
      `target-features` refuses each other call of `target()` in `src/protobuf`.
    - Counted by `tools/perf_check.sh` on 2026-11-24, built for x86-64-v3, against `main`
      counted the same day. Binary decode took 1.1% to 3.8% more instructions: a string of 32
      octets or more now hands stdx's check runtime features, which the compiler folded when
      they were the build target's. JSON decode took 1.5% to 17.3% fewer, since a transcoded
      string is no longer checked twice. Built for the baseline CPU, x86-64-v3's features in
      place of the build target's cut large JSON decode by 15.5% and large binary decode by
      3.6%, measured that day with a patch that was not kept.

    Beaten: free functions on the build target's features, which the owner's ruling refuses; a
    `cpu_features` argument of each call, which the owner refused, since the features are set
    once; `protobuf.Codec`, a name `connect.Codec` holds; the iterator and `Lazy.get` checking
    each string again, with no features or with the decoder passed to each read; a flag in
    each `View` of the bytes a decode checked, which `Lazy` has no room for; and the features
    in `wire.Reader`, which counted within 0.5% of the context but gives every reader a field
    only a decode's strings read.

    Amended on 2026-11-30 by decision 53: `Decoder` holds one call, `decode`, and `Encoder` one,
    `encode`, which writes binary too. Binary encoding still uses no feature.

53. **One call decodes and one call encodes, and the options at the call site choose the code.**
    Ruled by the owner on 2026-11-30, who asked for one function to decode and one to encode,
    "without losing any performance". It amends decisions 9, 37, and 50.
    - `Decoder.decode(T, input, options)` takes the place of `decode`, `decode_into`,
      `decode_into_use`, `decode_json`, `decode_json_with`, `decode_json_into`, and
      `decode_json_into_use`. `Encoder.encode(T, message, output, options)` takes the place of
      `protobuf.encode`, `encode_json`, and `encode_json_with`. `merge` leaves: no program or
      check called it. `encoded_len` stays a call of its own, since it writes nothing.
    - The options are a struct literal. A decode names `.format`, `.storage`, and
      `.storage_usage`, the `StorageUsage` it writes or `null`. A JSON decode also names `.json`,
      the transcoder's `.binary` and `.tokens` (decision 9), and `.any_types` (decision 21). An
      encode names `.format`, and a JSON encode `.any_types`. `protobuf.Format` names the two
      formats.
    - The owner chose `.storage_usage` on 2026-11-30, and the type takes the same name:
      `StorageUse` became `StorageUsage`. It beat `.use`, which names nothing alone;
      `.storage_use`, whose noun reads as a verb beside `.storage`; and `.storage_used`, which
      reads as a count of octets, where the value also says whether the storage ran short.
    - Each option is written at each call, with no default, as pepegrillo's API guide asks
      (section 3.6). A reader sees whether a decode stores, and what it reports.
    - Zig makes a field of a literal whose value is known at compile time a comptime field of the
      literal's type: `.format = .binary`, `.storage = null`, and `.any_types = &.{}`. `decode`
      and `encode` are `inline`, and each calls the private function its options name, whose
      body is the old call's. So a call compiles to what the old call compiled to, and tests no
      option as it runs.
    - `call_options` refuses, at compile time, options that are not a struct, a missing or an
      unknown option, a format or a list of types not known at compile time, `.storage_usage`
      without `.storage`, and a `.json` that is not the two buffers. Each refusal names its
      option.
      `zig build options-check` compiles each and requires its message.
    - Code that writes binary alone and holds no CPU features, as connect's `Status.encode` and
      protovalidate's `Report.encode`, encodes with `Encoder.init(.none())`. If binary encoding
      ever reads a feature, that code takes the program's.
    - The options' type is the literal's own, not a named type. A named options struct would
      hold `.format`, a `null`, and the types as fields of one type, known only as the call
      runs. pepegrillo's API guide shows a named struct; this is the departure its section 5 asks
      a decision for. `Decoder` and `Encoder` cite this decision.
    - Counted by `tools/perf_check.sh`, built for x86-64-v3, against the tree before the change
      on the same machine: 55 of the 68 operations took the same count, and 13 moved by 10
      instructions or fewer, 0.03% or less (design §8 step 42). Each of those runs the same copies
      as before; one copy of the decoded message takes 80 instructions in `memcpy` where it took
      75, from where the compiler placed it on the stack.

    Beaten:
    - Decision 37's one `decode` that takes storage, `&.{}` for none. It tested the storage's
      length as it ran, and the empty path took 4% to 39% more instructions. Here `null` is known
      at compile time, and that decode holds no code of storage.
    - A named options type with defaults. A default hides from the reader what a call does.
    - A `comptime options` parameter. `.storage`, `.storage_usage`, and the JSON buffers are known
      only as the call runs, and a comptime parameter cannot hold them.
    - Two calls each, one for binary and one for JSON. The owner asked for one.
    - `Format` as a run-time argument with a switch. Every call would carry both formats' code.
    - Two layouts the count refused. `decode` as a plain function, which each set of options
      copies: the routed call of `medium` took 84 more instructions, and its decode and validate
      79 more. A JSON encode through one private function, where the old `encode_json` took two:
      small's JSON encode took 3.6% more instructions, since the compiler kept the writer's setup
      out of line.

    Cost: an options error reads as a compile error from `call_options`, not from the call's
    signature. A call site is longer: a binary decode with no storage writes
    `.{ .format = .binary, .storage = null, .storage_usage = null }`.

## Connect

10. **Compression comes from stdx.** gzip and zstd encode and decode; brotli decodes only, since
    stdx has no brotli encoder yet. connect-zig accepts `gzip`, `zstd`, and `br`. A program places
    the encoders it compresses with in `connect.Encoders`, and a server answers in the first
    coding the peer lists that it holds an encoder for. The zstd encoder runs at level 1 with a
    128 KiB window, which an RPC message rarely outgrows. connect-zig pins the stdx colibri
    pins, since two stdx in one binary repeat its exported symbols. Beaten: a C codec, which
    stdx exists to replace.
    Amended on 2026-11-10: base64 comes from stdx too, for proto3 JSON's bytes, Connect's error
    details, gRPC's "-bin" values, and a unary GET's message. stdx's decoder reads either alphabet
    in one pass and refuses a text that mixes them. It refuses pad characters that do not
    complete a quantum of four (RFC 4648 §4), which connect-zig's own reader dropped before.
    Beaten: `std.base64`, which reads one alphabet in a call, so a reader that takes either one
    tried each in turn.
    Amended on 2026-11-16: brotli encodes too, since stdx v0.1.1 holds an encoder.
    `connect.BrotliEncoder` runs at level 1 with a window of 128 KiB (WBITS 17, RFC 7932 §9.1),
    as the zstd encoder does, and takes 519 KiB, where the zstd encoder takes 1.4 MiB. A program
    places it in `Encoders.brotli`. Beaten: stdx's default window of 256 KiB at level 1, which
    costs 128 KiB more for the messages past 128 KiB alone, and level 5, which takes 3.2 MiB at
    the least.
    Amended on 2026-11-24, ruled by the owner (https://github.com/c4milo/connect-zig/issues/18):
    each codec takes the CPU features the program passes, in `Encoders.cpu_features` and
    `Decoders.cpu_features`. Their type is stdx's `platform.CpuFeatures`, which stdx's decision
    40 as amended that day moved from `codec`. connect-zig names no type of its own for it. A
    program detects the features once with `platform.CpuFeatures.detect()`, as it does for
    `protovalidate` (decision 47). The default is `.target()`, the build target's, so a program
    that sets neither field codes as before. Under callgrind, the OTLP sink built for the
    baseline x86-64 CPU took 315.9 million instructions for 40 gzip exports of 512 spans with the
    target's features, and 269.4 million with the detected ones. gzip's CRC-32 fell from 36.2 to
    5.3 million, from a table to PCLMULQDQ, and inflate from 40.9 to 27.3 million, on its x86-64
    fast path. Valgrind runs a CPU of its own, with no AVX-512, so a real CPU may take other paths.
    connect-zig pins the stdx that colibri pins, now
    once: `protovalidate` takes `regex` from it too. Beaten: the build target's features inside
    `compress` and `decompress`, which no program can raise; a default of `.detect()`, which is
    a probe in the library; and a field of the App, which a program with no connect_colibri
    does not have.
    Amended on 2026-11-24 (https://github.com/c4milo/connect-zig/issues/14): Connect's error
    body, its end-stream message, gRPC's "-bin" trailers and a GET's query read and write their
    JSON and base64 with the same features. The server and the client take them from `Encoders`
    and `Decoders`, which each call already holds. A call a program makes itself takes them as
    its last argument, or in its `Storage`, with no default. stdx's JSON and base64 write the
    same octets on every path, so no test sees the features a call took. The lint's rule
    `target-features` refuses each call of `target()` in `src/connect` but the two defaults
    above and the tests' one constant. Beaten: a field of `Scratch`, which an encode call does
    not take; and a default of `.target()` in each `Storage`, which ruling 2 of issue 14
    refuses.
    Amended on 2026-11-24 again, as the owner asked that day: no server takes the build
    target's features by default, and a program states its features once.
    - `Encoders` and `Decoders` hold codecs alone again. The features were in both, so a
      program stated them twice, and an App with no `codings` had no place to state them: its
      routes took the build target's. A refused request's reply took them too.
    - A server's `Options` holds `cpu_features`, with no default. `accept` copies it into its
      decision: `Accepted`, where the call's `Messages` and `Reply` read it, and `Refused`,
      where `refusal_reply` reads it. So a server names its features in one place, and no call
      passes them on by hand. `compress`, `decompress`, and the client's `Response.init` take
      them as an argument.
    - A route of `connect_colibri` reads the field `cpu_features` of the program's App, as
      `protovalidate.Interceptor` does (decision 47), and as issue 14 planned. An App without
      the field stops the build, with a message that names the field. A program sets it once:
      `state.app = .{ .cpu_features = .detect() }`. `rpc.Codings` holds codecs alone.
    - The rule `target-features` holds `src/connect_colibri` too.
    - A client's `Options.cpu_features` keeps the build target's features as its default, the
      one such default left, and the rule passes that one line of that one file. A client's
      options are written for each call, 55 times in the examples, some in constant tables. A
      required field would state a CPU in each call. The client needs a value it sets once, as
      the server has its App, and that value is a new public type, which the owner rules first.
      Decision 51 is that value, `connect.Client`: it took the default and the rule's one
      passing line away the same day, and `Response.init` with them.

    Beaten: the fields in `Encoders` and `Decoders` with no default, which states the features
    twice and makes `codings` a field every App needs; a field `cpu_features` of `rpc.Codings`,
    a second place beside the one `protovalidate` reads; and a required field in a client's
    `Options`, as above.

11. **Plain gRPC waits on colibri for the client.** colibri's `client.Response` holds no
    trailers, so a client cannot read `grpc-status` over h2. The server speaks gRPC now. The
    client speaks Connect for every stream type, through the end-stream message, and gRPC-Web,
    whose trailers are a body frame. Beaten: reading trailers below colibri's API, which colibri's
    rules forbid to a dependent. Lifted on 2026-11-05: colibri `2cf693b1` holds a response's
    trailers apart (colibri decision 152), and the client reads gRPC's status from them.
    Amended on 2026-11-09: `connect` still writes `te: trailers` for a gRPC request
    (PROTOCOL-HTTP2.md, "Requests"), since it serves any HTTP library. colibri adds its own only
    when the request names no TE (colibri decision 152), so the header goes once. A gRPC request
    sends no trailers. Beaten: leaving the header to colibri, which a `connect` caller on another
    HTTP library would then lose.

12. **Streams are whole bodies in v0.** colibri's router hands a route the whole request body,
    and a route writes its response into the response memory the router pool holds. A server
    stream is therefore bounded by `response_buffer_bytes`, and a bidirectional stream is
    half-duplex.
    Beaten: waiting for flow control in colibri before shipping any stream. A later step writes
    long streams at `on_writable`. Decision 18 lifts the half-duplex part for type handlers.
    Amended on 2026-11-09: a client's streamed call sends its request and reads its response in
    pieces, through colibri's pool (colibri decision 153), so the client side of a stream is no
    whole body. The server side keeps this decision's bounds.
    Amended by the owner on 2026-11-09, a second time: a type handler with `next` sends a stream
    of any length (decision 33). A function handler keeps this decision's bound on what it
    writes in its one call.

13. **Examples run in cleartext.** The ELIZA programs speak h2 with prior knowledge and h11, and
    hold no TLS identity, so they need no certificate to run. colibri's `tls` module still links
    chapulin, so each program defines `ch_assert_fail`. Beaten: colibri's test identity, which
    colibri does not package. Decision 25 adds a round over h3, under a test identity
    of the examples' own; the cleartext rounds stay.

14. **A handler returns its error as a value.** A handler fills its response and returns null, or
    returns the `connect.RpcError` the client reads. A Zig error from a handler is a fault, which
    the route table's `error_handler` answers. Beaten: a Zig error set per handler, which cannot
    carry a message or details.

17. **Generated code passes every lint rule the tree runs, but file-length.** Two choices
    follow from it:
    - Each message numbers its fields in a `FieldNumber` enum, and its descriptor names each
      number through it, as the magic-numbers rule asks. An enum's table names numbers through
      its tags. Hand-written messages use the same shape, through `proto.field_of`.
    - A generated file imports another by module name, never by a path with `../`, as the
      relative-import rule asks. Its header names the modules the build gives it: the module of
      `kitchen/v1/shared.proto` is `kitchen_v1_shared`.
    Each .proto file becomes one `<file>.pb.zig`, whatever its length, and the file-length rule
    skips `.pb.zig`. The cognitive-complexity score still reads it, with the same limit of 15. protoc-gen-go writes one file per .proto file, and prost-build one per
    package, with no limit. Beaten: exempting `.pb.zig` from every rule, as colibri exempts its
    generated tables from magic-numbers, which would leave a project's own lint failing on the
    code it generates; and, first chosen and then dropped, a file for each declaration of a long
    .proto file, which turned `coverage.proto` into 28 files and left a message of more than about
    160 fields too long all the same.

18. **A type handler streams full-duplex.** A client or bidirectional stream's handler may be a
    type with `on_message` and `on_end`. Its route sets no `.whole_body`, so colibri hands it the
    body as it arrives, and it passes each whole envelope on and keeps a partial one for the
    next read. Each message a `Sender` writes is flushed to the endpoint at once. Over h2 a
    client reads answers while it still sends; `tools/interop_check.sh` checks it with buf curl.
    A function handler still takes its stream whole. Beaten: a handler that blocks on a
    `Receiver`, which needs a thread or a coroutine the library does not have.
    Amended by the owner on 2026-11-09: a client streams full-duplex too, over h2 and h3.
    - `ClientCall.init_stream` builds a client or bidirectional stream whose two bodies go in
      pieces (colibri decision 153 ruling 7). Its `Sender` writes each message, as the server's
      does, and `close_send` ends the request. The pool holds one piece at a time, so a message
      written meanwhile waits and goes at the next `body_taken` event.
    - The program passes the pool's `headers`, `body`, and `body_taken` events to the call. Each
      response piece is copied after the octets not read yet and given back at once, so an
      envelope two pieces split is read whole, and the call's `reader` reads each message.
    - `rpc.full_duplex(protocol)` decides the mode: full-duplex over h2 and h3, half-duplex over
      h11, where the whole request goes before the response is read. The Connect protocol
      ("Streaming RPCs") leaves the duplex a call can use to the HTTP version; the owner ruled
      h11 half-duplex on 2026-11-09, since proxies that buffer an HTTP/1.1 body would stall an
      interleaved one. The library sends and reads the same way over each; the program follows
      the mode.
    - Interceptors see a streamed call as they see any: `on_request` before the first message,
      with an empty body, and `on_response` once, at the response's head.
    - Unary and server-stream calls keep `init` with every message.
    Amended on 2026-12-28: a client reads a server stream as it arrives too. A stream such as a list
    of commands stays open for as long as its client runs, so a client that waits for the whole
    response never reads a message. The owner approved a design that needs this, and has not ruled
    the name.
    - `ClientCall.init_server_stream` takes the one message, which goes in one body. The response
      arrives in pieces, and the call takes the same events and has the same `reader` as a call of
      `init_stream`. Interceptors see the request with its message.
    - `sender` does not compile for a server stream, whose request is whole from the start.
    - `init` still builds a server stream whose response comes whole.
    Beaten: pointing colibri's `Response.body` at the free end of the gathering buffer, which
    changes a slice the pool reads during the exchange (colibri decision 124); a pool behind
    function pointers, which decision 19 beat for interceptors, where `ClientCallOptions.pool`
    names its type; a `Sender` that refuses a message while the pool holds a piece, which
    makes every program keep its own queue; and `init_stream` for a server stream, whose program
    would send one message and close the request by hand.

19. **Interceptors are types, chosen at compile time.** A route lists its interceptors in its
    options. Each may define `on_call`, which runs in list order and may refuse the call, and
    `on_finish`, which runs in reverse and returns the outcome the client reads. A client's
    `ClientCall` lists `on_request` and `on_response` interceptors the same way, in its options:
    `ClientCall(method, .{ .interceptors = ... })`, as a route takes `RouteOptions`. A handler and
    an interceptor read the call through `Call`: its protocol, codec, timeout, and request
    headers, and the response headers and trailers they add. Beaten: a runtime list of function
    pointers, which costs an indirect call and loses the `app` type; and, amended 2026-11-07, a
    `ClientCallWith(method, interceptors)` beside `ClientCall(method)`, which named two types for
    one and left no room for a client option but interceptors. Amended 2026-11-11: a server
    hook takes the call's `Context`, `AnyRequest`, and `AnyResponse`, and `Call` goes (decision
    36). Amended 2026-11-21: an interceptor may also define `on_message`, which runs in list
    order with each request message once it is decoded, and may refuse the call (decision 47).

20. **Examples share their services.** The programs in `examples/` import the ELIZA and demo
    services, the in-memory link, and its client loop from `examples/services/`, so each program
    holds only its calls and its checks. The socket server serves both services. Beaten: one
    copy of the link loop per program.

21. **An Any's JSON names its type from a comptime list.** Writing or reading an Any in JSON
    needs the type its URL names. The well-known types are always in the list. A program adds
    its own with `pub const protobuf_any_types: []const type = &.{ ... };` in its root file, or
    passes them to
    `encode_json_with` and `decode_json_with`, which a test needs since a test's root is the
    test runner. The list is a `[]const type`, as std passes a list of types, not a tuple
    (amended 2026-11-07). A type outside the list fails with `UnknownAnyType`. Beaten: a runtime registry,
    which needs an allocator or a fixed table of function pointers, and loses comptime decoding.

22. **A message is encoded into the body it goes out in.** The server encodes each reply message
    into the free space of the response writer's buffer, after room for its envelope prefix, and
    the client into its request body, so no message is copied from scratch storage. gzip, when it
    shrinks a message, compresses into scratch storage and copies the shorter result back. A
    server message that does not fit the buffer, and a Connect unary reply that may be
    compressed, whose head names its coding, go through scratch storage as before. A 16 KB
    stream message takes 0.38 us against 3.3 us. Beaten: always encoding into scratch, one copy
    per message more.
    Amended by the owner on 2026-11-09: a client compresses each request message in the coding
    it asked for, as connect-go does, whether or not the coding shrinks it. Its head names the
    coding: Content-Encoding for a Connect unary request, connect-content-encoding or
    grpc-encoding for a stream, and each envelope is flagged compressed. `client.Options`
    gains `compress_len_min`, default 0, below which a message goes as it is, so a program may
    still skip tiny messages. A server's replies keep the floor of 1 KiB and the shrink test: the
    Connect protocol ("Compression") and PROTOCOL-HTTP2.md ("Message-Encoding") let a sender
    send any message uncompressed, and the reply's head names the coding it chose. Beaten: the
    shrink test on requests, which sent a Connect unary request under 1 KiB with no
    Content-Encoding, so a server that checks the coding it was promised refused it.

23. **The plugin reads editions 2023 and 2024, and the runtime writes groups.** The plugin
    resolves three features for each field, from its file down through its messages: presence,
    which makes a singular field a `?T`; repeated encoding, packed or expanded; and message
    encoding, where DELIMITED makes a message field a `.group`, written between start and end
    tags as a proto2 group is. A map entry's fields never have presence. LEGACY_REQUIRED reads
    as explicit, since the runtime checks no required field. Beaten: refusing edition files, which
    buf generates by default for new modules. Amended on 2026-11-05: the plugin resolves
    `enum_type` and `utf8_validation` too, as protobuf.dev's editions overview defines them. A
    closed enum's descriptor says `closed`, and a number it does not name goes to the unknown
    fields: a singular or oneof field stays as it was, a repeated field's iterator passes over it,
    a map passes over the whole entry, and `encode` writes each back. A string field with NONE has
    the kind `.unvalidated_string`, which no parser checks and JSON still refuses when it is not
    UTF-8. upb is the reference for both, through `tools/coverage_check.sh`, since Go treats closed
    enums as open. `json_format` changes nothing: JSON is strict for every file.

24. **A generated message keeps the fields it does not know.** Its struct ends with
    `_unknown: proto.Unknown`, the span of the input from its first unknown record to its last.
    `encode` writes those records back after the known fields, as Go and C++ do, and skips the
    known records the span also holds. So a service built on an older schema passes a newer
    client's fields on, as `tools/coverage_check.sh` checks against Go. A map entry keeps none,
    and a message merged from two inputs fails with `MergeUnsupported`, as a view does
    (decision 6). JSON writes no unknown field (proto3 JSON mapping). Beaten: dropping them, as
    v0 did (decision 5), which loses data a proxy forwards.

25. **The examples run h3 too, under a test-only identity.** Each program over the in-memory link
    adds a round over h3: QUIC over colibri's datagram link. The server presents a P-256 CA and a
    leaf for `localhost` from `examples/testdata/tls`, which `tools/test_identity.sh` mints with
    openssl, and the client trusts the CA. Both certificates are valid from 2020 to 2099, and the
    programs judge them at the fixed instant 1_800_000_000. The key is public and for tests
    alone: no module of `src/` reads it. The rounds over h2 and h11 stay in cleartext (decision
    13). Beaten: colibri's test identity, which colibri does not package; and minting an identity
    at each run, which needs openssl in every build. Amended 2026-11-14 (decision 39):
    `tools/package_check.sh` copies the identity into the project it builds. That project's
    server presents it over TLS for h11, h2, and h3, and its client and curl trust the CA. The
    check is a test too, and the fetched package does not hold the identity.

26. **The conformance suite runs against a server of its own.** `conformance/` holds a program
    that serves connectrpc's ConformanceService on a socket the kernel picks, as the runner's
    server mode asks. It runs on `colibri.Server` in cleartext, as the example socket server
    runs on it over TLS (decision 31). `tools/conformance_check.sh` downloads runner v1.0.7, pinned by
    SHA-256, and `conformance/known_failing.txt` names each case that fails on purpose, with the
    reason; the runner fails when a listed case passes. The client half waits on colibri's
    client (decision 11). Beaten: the runner's reference server against our client alone, which
    leaves the server untested; and a copy of the loop in each program.
    Amended on 2026-11-09: the client half no longer waits. `conformance/client.zig` runs the
    runner's client mode against its reference server, over h11, h2, and h3, in cleartext and
    over TLS, with the features of `conformance/client_config.yaml`. It drives one
    `client.ConnectionPool` with `poll` over a TCP and a UDP socket, one case at a time
    (decision 32): `colibri.Client` takes no streamed exchange and no cancel. Each case it fails
    on purpose is in `conformance/client_known_failing.txt` with its reason, and each it may fail
    in `client_known_flaky.txt`. Beaten: a Rotor loop of the program's own, which needs the
    socket bookkeeping of colibri's `client_tcp.zig` for one connection at a time.
    Amended on 2026-11-16: the runner is v1.0.7, where it was v1.0.4 (design §8 step 25). It
    sends 16 calls at once in server mode, as many as the server's router holds. The server
    keeps an idle connection 30 s, colibri's default, and holds 512 sockets for the grpc-go
    client, which leaves a connection open for each case.
    Amended on 2026-11-17: the server waits 120 s for a connection's first request and between
    requests, past the 90 s that Go's client keeps a connection. Go's client opens connections
    it may not use at once. At a first-request wait of 5 s, CI's run 173 failed one h11 case
    with "unexpected EOF". Beaten: colibri's defaults, which close a connection the client may
    still send on.
    Amended on 2026-12-19: the runner is v1.0.8, where it was v1.0.7 (design §8 step 68). Its
    suites hold the WebSocket cases of decision 59. The server serves them over HTTP/1.1, and
    `conformance/config.yaml` declares them with `supports_websocket`. The client declares no
    WebSocket: `connect_colibri` holds no WebSocket client yet. The runner also checks three
    rules of Connect over HTTP that v1.0.7 did not: a timeout of 0, and the charset of a JSON
    content type on each side.
    Amended again on 2026-12-19: the client declares WebSocket too, once `connect_colibri`
    holds a WebSocket client (decision 61, design §8 step 69). `conformance/client_config.yaml`
    sets `supports_websocket`, and the client calls a client stream and a bidirectional stream
    over one WebSocket connection each, in cleartext and over TLS.

27. **A method Connect does not serve gets 405.** colibri's router answers 501 for a method no
    route of the table names, and 405 with an Allow header for one that a route names on another
    path (colibri decision 122). connect-go answers 405, and the conformance suite asks it. So a
    table joins `rpc.Refusals(App, method).routes` once: on that method's path they answer 405
    with Allow, and on every other path colibri answers 405 itself. A method outside RFC 9110's
    eight and PATCH still gets 501, as RFC 9110 §15.6.2 says. Beaten: refusal routes on every
    path, which multiply the table for no other answer; adding the entries to the generated
    `Routes`, which a table of several services would then name twice; and a change to
    colibri's router, which is colibri's ruling.

28. **The socket server speaks h3 on the UDP port of its TCP port.** `socket_loop.zig` opens a
    datagram socket on the same Rotor loop when `quic_connections` is set, with one multishot
    receive into buffers the loop owns and a slot for each datagram in flight, as colibri's
    `src/testing/udp.zig` does. The example server presents the test identity of decision 25,
    and draws its keys and each TLS session's secrets from `std.Io`'s entropy. The conformance
    server stays in cleartext. Beaten: a second loop for UDP, which splits one clock in two; and
    waiting for colibri's `colibri.Server` (colibri decision 150), which colibri had not built.
    Decision 31 moves both servers onto `colibri.Server`, which colibri v0.14.0 ships.

29. **Clients in other languages call the server, across the protocol and every type.**
    `interop.v1.InteropService` has each RPC shape once, and each message is a
    `coverage.v1.Everything`. `interop/` holds clients on connect-go and grpc-go, connect-es,
    grpcio, and tonic, each pinned by its lock file, which echo every coverage case in each
    protocol, codec, and compression their library speaks, and run every stream shape, a typed
    error, a timeout, headers, and trailers. Two messages are the same when a runtime writes the
    same octets for both. Beaten: buf curl alone, which is one client; and the conformance
    runner alone, whose reference client is connect-go.
    Amended on 2026-11-09, with the client half the owner approved: the client side runs too,
    on `rpc.ClientCall` over `client.ConnectionPool` (decision 32), not on `colibri.Client`.
    `interop/` also holds servers on connect-go and grpc-go, connect-node, grpcio, and
    connect-rust, each pinned by its client's lock file. `examples/interop_client.zig` runs every
    scenario against each, in each protocol, codec, and HTTP version the server speaks, and
    `tools/interop_servers_check.sh` runs it. connect-zig writes no map in a deterministic order,
    so where the octets differ the client compares the two messages' proto3 JSON as values.
    Beaten: a third transport, where the conformance client's already drives a pool over TLS.

30. **CI gates performance on instruction counts.** `tools/perf_check.sh` counts each benchmark
    operation under callgrind, on an x86-64-v3 build, and fails past 2% above
    `bench/instructions.txt`. Counts repeat exactly on one build, so a shared runner judges them as
    a quiet machine would. Beaten: wall time on shared runners, which moved 2x between runs here;
    and a dedicated machine, which this project does not have.

31. **Both socket servers run on `colibri.Server`, and the example one is TLS everywhere.**
    colibri v0.14.0 ships `colibri.Server` (colibri decision 150), so `socket_loop.zig` and
    `socket_datagram.zig` go. With an identity, colibri puts TLS on TCP, picks h2 or h11 by ALPN,
    serves h3 on the UDP socket of the same port, and advertises it in Alt-Svc. The example server
    keeps the test identity of decision 25, so curl, buf curl, and the clients of `interop/` trust
    its CA. The conformance server holds no identity and stays in cleartext, as the runner asks.
    A connection past the socket limit waits in the kernel's backlog until a socket frees, as
    colibri rules. Beaten: a server with no identity, which drops h3; and keeping our loop, a copy
    of colibri's.

32. **The library runs on any event loop.** Ruled by the owner on 2026-11-08. `connect_colibri`
    builds on colibri's protocol modules alone: `server`, `client`, and `http`, which take octets
    and give octets back. No file in `src/` names `rotor` or colibri's `colibri` module, whose
    `Server` and `Client` own a Rotor loop. `build.zig` gives the library no such module, and the
    `layering` lint rule reports a reference to either. So `rpc.ClientCall` stays on
    `client.ConnectionPool` when `colibri.Client` ships, and the example programs show Rotor as
    one way to run the library. `examples/std_io_server.zig` and `examples/std_io.zig` prove it:
    they run the engine and the pool on Zig 0.16's `std.Io` alone, with no Rotor. Beaten:
    building on `colibri.Client` and `colibri.Server`, which is shorter for a Rotor program and
    makes every program adopt Rotor and its task model.
    Amended on 2026-12-27, by the plan that the owner approved for a two-way gRPC call of a program
    on Rotor:
    - `ClientCallOptions.pool` may name a `colibri.Client`, which has the pool's calls and, since
      colibri decision 208, its events for a body in pieces. The library still names no such
      type: `start` returns the errors that `request` of the given pool names, such as the
      client's own error after its `shutdown`.
    - Beaten: a fixed `client.RequestError`, which no `colibri.Client` compiles with.

33. **A long stream's handler gives one message at a time.** Ruled by the owner on 2026-11-09.
    A type handler of a server or bidirectional stream may declare `next`, which fills one
    response and answers `rpc.Next`: `.message`, `.wait`, `.end`, or `.failure`. A server stream's
    type handler takes its one request in `on_request`.
    - The route declares colibri's `on_writable`, and calls `next` while the response memory has
      room. So colibri's `response_buffer_bytes` bound the octets in flight, not the stream (colibri
      decisions 103 and 127 as amended on 2026-11-09).
    - A message that found no room stays in the call as one envelope, and goes out first at the
      next call. The handler never sees a full writer, and never gives a message twice.
    - Each envelope goes to colibri's writer as one slice, which that writer takes whole or not
      at all. `Reply.prepare` leaves room for the prefix before the message, so no copy joins
      them.
    - The route builds the stream's end once, when the handler ends the stream, and writes it
      when the memory has room. The handler's memory may change in between.
    - Each call of `on_writable` ends with one flush, so the client reads the messages of a
      call before the next call.
    - colibri's `end` and `trailers` can return `error.Full` or `error.NoSpaceLeft`, which
      leave the response as it was. The route then returns, and makes the call again at the
      next `on_writable`.

    Limits. An envelope longer than the response memory never fits, and colibri then cancels its call,
    so a route table that streams sets `response_buffer_bytes` above `message_bytes`. Beaten: a
    handler with `on_writable` and a `Sender` whose `send` fails when the writer is full, which
    makes each handler keep its own position, and which colibri cancels when a call sends nothing;
    and a function handler that blocks in `send`, which needs a thread or a coroutine the library
    does not have (decision 18).

    Amended on 2026-12-27, by the owner's approval of a server that sends on an open two-way stream
    at any time. colibri's `wake` (its decision 199) closed colibri issue 130.
    - `Context.handle` gives colibri's `RequestHandle` of the call. The program passes it to the
      `wake` of its server or its router, and the route asks `next` again.
    - A server stream may also answer `.wait`, and so may a bidirectional stream after its request
      ended. The stream then has a time limit, because colibri cancels a response that waits with no
      timer. The limit is the route's `wait_ns_max` from the first `.wait`, 1 hour by default, the
      client's timeout from the start of the call, or an interceptor's `end_after`: the earliest one
      stands. The first two end the stream with `deadline_exceeded`.
    - A message too long for the response memory then stays in the call until that limit, or until
      the client ends its request, since colibri cancels only a call that has no timer.
    - The route asks `next` at the head of a bidirectional stream and after each piece of its
      body. colibri calls `next` at neither, so before this change a handler that answered `.wait`
      got no call after the client's next message, although this decision said so.
    - A stream that the handler ended takes no more messages of its client.
    - Beaten: a wake of connect-zig's own, with a token, as a waiting call has (decision 63). That
      token is an index into the program's pool of calls, and a stream with `next` is not in that
      pool: colibri's request holds its state. Also beaten: a message that the program pushes from
      outside, which needs a queue for each stream, and a rule for a full one.
    - Over WebSocket, decision 60 as amended on the same day holds the rules.

34. **OpenID Connect tokens are checked in a module of their own, `oidc`, on chapulin.** Ruled
    by the owner on 2026-11-11. A server that takes bearer tokens from an OpenID provider is
    common, so the library holds the check: a `Verifier` with no I/O, and a server interceptor
    that lets the paths a program names through.
    - The signature check and base64url are chapulin's `jws` calls: RS256, ES256, and EdDSA
      with Ed25519. The module reads the JSON with stdx, and checks the claims itself. It names
      no colibri module, and colibri exports no crypto of chapulin's: the owner refused both a
      path through colibri's `dnssec` module and a signature module in colibri.
    - connect-zig names chapulin in its own `build.zig.zon`, at the commit colibri pins, and
      asks for its object with colibri's own request (`build/chapulin.zig`). Zig keys a
      dependency by its package and its options, so a program that links colibri and `oidc`
      links one chapulin object; a request that differs in one value fails the link with a
      duplicate symbol (decision 10). Amended 2026-11-12: since colibri v0.16.2 that request
      holds `JWS=on` and `SCRAM=on` itself (colibri decision 162), so `oidc` links beside
      `connect_colibri`. chapulin builds `jws` for a host target alone, so another target has
      no `oidc` module.
    - The program fetches the issuer's JWK Set, and passes its text to `set_keys` and the time
      to `set_time` (decisions 3 and 4). `keys_stale` says when a token named a key the
      verifier does not hold.
    - Each key verifies with one algorithm, which its JWK fixes (RFC 8725 §3.1). The key comes
      from the verifier's set, never from the token. `VerifierOptions.algorithms` takes all three by
      default, because no token can move a key to another algorithm.
    - The order of the checks is RFC 7519 §7.2's: the form, the header, the signature, then
      the issuer, the audience, "exp", and "nbf". No claim is read before the signature passed.
      A token with no "exp" is refused, as OpenID Connect Core 1.0 §2 and RFC 9068 §2.2
      require one.
    - A name the module reads appears once in its object, in a header, a claims set, and a JWK.
      The RFCs let a parser refuse a second one, and the refusal leaves no two readings of one
      text.
    - The claims belong to the call (amended 2026-11-11, decision 35). `verify` writes them
      into a `Claims` the caller owns, which holds a copy of the subject and of the payload. The
      interceptor verifies into its call's values, the field `oidc`, a
      `?oidc.Claims`, which stays null on an excluded path and after a refusal. A handler reads
      `ctx.values(Values).oidc` at any callback of its call, the tenth message of a stream
      included.
    - A program reads its own claims on demand, with `Claims.string`, `integer`, and `holds`
      over the payload's copy. A string a lookup returns stays valid until the next lookup on
      the same `Claims`. A claim nobody asks for costs nothing.
    - The verifier takes the program's one `stdx.crypto` context (amended 2026-12-26). Since stdx
      784fe8be a signature is checked through that value, which holds the CPU features too. So
      `VerifierOptions.crypto` replaces `cpu_features`. Beaten: both fields, which could name two
      sets of features; and a context that the verifier makes from the features, which needs a
      random source that the library does not have.
    - The JSON readers take the program's CPU features (amended 2026-11-24,
      https://github.com/c4milo/connect-zig/issues/14). `VerifierOptions.crypto` has no
      default, and `init` copies it. `verify` writes its features into the `Claims` it fills, so that a
      lookup of the program's runs with it too. A `Claims` that no `verify` filled holds
      `.none()`, and its lookups read no payload. The lint's rule `target-features` refuses each
      call of `target()` in `src/oidc` but the tests' one constant. Beaten: a parameter of each
      lookup, which a handler would have to pass at each call; and the verifier's features read
      through a pointer in `Claims`, which a call's values would hold past the verifier's
      `deinit`.
    - `Interceptor(.{ .exclude = ... })` takes its list at compile time, because a generated
      `Routes` gives one interceptor list to each method of a service. An entry is a method's
      path, or a service's prefix that ends in "/". Its `on_call` takes any call type with
      `path`, `request_header`, and `add_header`, so the module serves another transport too.
    - A refused call gets `unauthenticated`, which Connect writes as HTTP 401, and RFC 6750
      §3's `WWW-Authenticate: Bearer` challenge, with `error="invalid_token"` when the call
      carried a token.

    Limits. One issuer and one audience for each verifier, and 16 keys. An RSA key holds 2048
    to 4096 bits. A token holds 4096 characters at most, which is what a route copies of a
    request's headers. A string a lookup returns holds `claim_bytes_max` octets at most. A
    `Claims` takes about 4.4 KB of each call's values. A NumericDate with an exponent
    is refused.
    The module reads no "typ",
    "nonce", "azp", or "at_hash": those belong to the client that ran the login, not to the
    server that takes the token. Beaten: Zig's `std.crypto`, which the owner refused for
    chapulin; one copy of the JWT code in colibri, which the owner refused for a copy in each
    library; claims in the verifier, valid until its next `verify`, which a later callback of a
    stream read wrong (this decision's first form); a struct of claims the program declares,
    which stdx's typed decoder cannot fill, since it refuses the members a struct does not name,
    and which needs a bound for each string and array; and an exclusion list read at run time,
    which a comptime list makes free for a route with none.
    - Amended on 2026-11-25, for colibri decision 172: colibri asks chapulin once, for
      `TRANSPORT=nonblocking`, whose one module holds the TCP object as `tcp` and the QUIC object
      as `quic`, and defines chapulin's hook, `ch_assert_fail`. `build/chapulin.zig` asks with the
      same request, and `oidc` reads the JWS calls from `chapulin.tcp`. No program of this tree
      defines the hook, and a program that still does fails to link with a second definition, as
      the owner chose. Zig exports the hook only when something references chapulin's module, so
      the module `connect_zig` references colibri whenever a program reaches it. A test binary
      that reaches no part of connect-zig, as two in this tree do, names colibri itself.
    - Amended again on 2026-11-25, for colibri decision 174 and stdx's decision 87: chapulin
      comes through stdx alone.
      - stdx asks chapulin once and gives its module as `stdx.crypto`, and colibri takes its TLS
        stack from there. `oidc` reads the JWS calls from `stdx.crypto.jws` and the build record
        from `stdx.crypto.tls`. connect-zig names chapulin nowhere: `build/chapulin.zig` and the
        pin are gone.
      - connect-zig asks stdx for what colibri asks, `.target`, `.release` and `.crypto = true`,
        whenever its module names colibri. Zig keys a dependency by its package and its
        options, so the two requests give one stdx, and through it one chapulin. A program that
        names stdx beside connect-zig asks the same.
      - With `.colibri = false`, connect-zig asks stdx with no `crypto`, so the program links no
        chapulin, and no `oidc` module exists, as decision 52 states.
      - stdx's root keeps chapulin's hook when Zig reads it. The module `connect_zig` now
        references stdx's root in place of colibri, so a program that reaches only `protobuf`
        keeps the hook. A test binary that reaches no part of connect-zig still names one root
        that reads stdx's: the github service's names `connect_zig`, and the interop client's
        names colibri.
      - In this tree's own build, stdx holds `crypto`, so a check over `connect_zig` without
        colibri links chapulin's objects too. It still reaches no colibri module.
    - Amended on 2026-11-26, on the owner's choice, for colibri v0.22.0 and stdx v0.4.0: each TLS
      value takes the program's one `stdx.crypto.Context`, of its CPU features and a secure random
      source (colibri decision 175). A program that holds a TLS client depends on stdx itself, at
      the commit and hash connect-zig pins, with connect-zig's options, and calls
      `stdx.crypto.init`. `connect_zig` names nothing of `stdx.crypto`. A server may take no
      context: `colibri.Server` then makes one of its engine's CPU features and the system's
      entropy. The examples' harness, the quickstart, the conformance client and the interop client
      each make theirs; the harness's and the conformance client's draw from their seeded
      generators. Each test program's context, the harness's `serve` and the interop server's
      included, states `CpuFeatures.none()`, so its TLS runs ChaCha20 alone, as it ran before. Beaten: `connect_zig` naming
      stdx's `crypto`, a public name that would move with each stdx release.
    - Amended on 2026-12-20, on the owner's ruling (design §8 step 78): a call that
      `Interceptor` let in ends when its token expires. Once `verify` took the token, `on_call`
      passes `ctx.end_after` (decision 35 as amended on 2026-12-20) the time from the
      verifier's time to the token's "exp", in nanoseconds, with `unauthenticated` and the
      message "token expired during the call". A new call is refused from that instant on (RFC
      7519 §4.1.4), so a stream outlives its token no more than a new call could. The
      interceptor verifies nothing again, and a call on an excluded path has no such end.
      - The span adds the verifier's leeway, since `verify` takes a token until "exp" and the
        leeway pass. The owner ruled on 2026-12-20 for "exp" plus the leeway less the
        verifier's time, over "exp" less that time: with a leeway the second is negative for a
        token that the leeway let in. "exp"'s whole seconds count
        (`Claims.expires_unix_seconds`), so a call whose "exp" holds a fraction ends a second
        early at most. A span past a u64 of nanoseconds, near 585 years, stays at its largest.
      - Beaten: a span to "exp" alone, which ends at once a call that the leeway let in.
        Beaten: a check of the token at each message, which needs a clock where none is read.
      - What it costs: each stream behind the interceptor takes the request's timer.

35. **A call keeps values of the type the program declares.** Ruled by the owner on
    2026-11-11. What an interceptor learns about a call belongs to that call: the claims of its
    token, the user a rate limit counted, an identifier a log prints. Before this decision it
    lived in the program's `App`, which every call shares. So a stream's later callback could
    read what another call wrote in between.
    - `RouteOptions.Values` is a struct whose fields each have a default, `struct {}` when the
      program names none. The route keeps one in each call's state. colibri sets that state to
      its defaults at each request, so every call starts with `.{}`.
    - An interceptor and a handler read it at any callback with `ctx.values(Values)` (decision
      36). The call keeps a pointer to it and the name of its type, and an assertion compares
      the name, so a read with the wrong type fails at once. A library's interceptor that
      writes into it takes the program's type as a parameter, as `oidc.Interceptor(Values, ...)`
      does.
    - Each request entry of the router grows by `@sizeOf(Values)`.

    Beaten: a `State` for each interceptor, read through the interceptor's type, which needs a
    table keyed by type in the call, and gives two interceptors no slot they share; a generic
    `CallWith(T)`, which changes every signature for one type; a hook that takes the values as
    a parameter of its own, which gave each hook two signatures (this decision's first form);
    and the names `Local`, `Locals`, and `RequestContext`, before the call's own object took the
    name `Context`. The owner chose `Values`, connect-es's word for the same values.

    Amended on 2026-11-15, at colibri v0.17.0 (decision 45). The values live in colibri's request
    context. The route table names their type as `.Values`, colibri starts each request with its
    defaults, and `ctx.values(T)` reads them through colibri, which halts a read with another
    type. `RouteOptions.Values` goes. A table names one type for all its routes, so a table that
    joins services declares one struct with the fields of each.

    Amended on 2026-12-20, on the owner's ruling (design §8 step 78). An interceptor's `on_call`
    may cap the time that its call runs, with `ctx.end_after(span_ns, failure)`. The span counts
    from the instant of the event that `on_call` runs in, and the route ends the call there with
    `failure`, unless the call ended first. Of two spans the shorter stands, with its error. The
    call keeps the limit beside its values, and the route reads it once `on_call` returned. Time
    stays a value: the interceptor computes the span from the program's clock (decision 3), as
    `oidc.Interceptor` does from its verifier's time (decision 34 as amended on 2026-12-20). A
    unary call, and every call of a function handler, ends in the callback of its `on_call`, so
    its route sets no timer. Beaten: an instant in place of a span, which needs the route to
    read a clock. Beaten: a limit that any callback may set, which the route reads again after
    each one. Beaten: a field of the values that the route reads, which names the program's
    type in the route.

36. **A handler takes the call's context, its request, and its response.** Ruled by the owner on
    2026-11-11 ("ctx, request and response split is cleaner"), as connect-go splits a call
    into a `context.Context`, a `Request`, and a `Response`. `Call` goes; it held all three.
    - `Context` is the call: its path, protocol, codec, and timeout, the counts of the messages
      it read and wrote, and `values(T)` (decision 35). A handler's parameter is `ctx`.
    - `Request(T)` holds one message and the request's headers and query. `RequestStream(T)`
      reads a stream's messages with `next`, and holds the headers and query too. It replaces
      `Receiver`.
    - `Response(T)` holds one message to fill, and adds response headers and trailers.
      `ResponseStream(T)` sends each message with `send`, and adds headers and trailers too. It
      replaces `Sender`.
    - A function handler takes `(app, ctx, request, response)`, each of the kind its stream
      type needs. A type handler's callbacks take `(app, ctx, state, ...)` with the same
      kinds: `on_message` a `Request` and, for a bidirectional stream, a `ResponseStream`;
      `on_request` a `Request`; `next` a `Response`; `on_end` an `AnyRequest`, whose headers
      last to the stream's end, and a `ResponseStream` or a `Response`.
    - An interceptor takes `on_call(app, ctx, *const AnyRequest, *AnyResponse)` and
      `on_finish(app, ctx, *AnyResponse, ?RpcError)`: the request and the response without a
      message, as connect-go's `AnyRequest` and `AnyResponse`. Amended 2026-11-21: `on_message(app,
      ctx, comptime T: type, *const T)` is the one hook that takes a message, of any type, so
      one interceptor serves every method (decision 47).
    - Each of these is a view of the call the route keeps, valid during the callback that
      receives it. A program keeps nothing of it past the callback but what it copies.

    Beaten: one object for the call, its request, and its response, as connect-es's
    `HandlerContext`, which the owner found less clean; messages as plain parameters with the
    headers on two more, which gave a unary handler six parameters; and bare messages in a type
    handler's callbacks, which read headers another way than a function handler does.

    Amended on 2026-12-20 (design §8 step 78): `Context` adds `end_after`, which an
    interceptor's `on_call` alone calls (decision 35 as amended on 2026-12-20).

37. **A second decode takes storage the caller owns, for the elements of repeated fields.**
    Ruled by the owner on 2026-11-13, after the owner wrote "we need to beat buffa on binary
    encoding and decoding for medium size docs". It amends decision 6.
    - `decode_into(T, bytes, storage)` decodes as `decode` does. It also reads each run of a
      repeated field's records once, into elements in `storage`, and each `Lazy` field's
      message. An iterator then reads them as a slice, and parses nothing again.
    - A field whose records come in two runs, and a run that finds no room, keep decision 6's
      view. A closed enum's field keeps it too. `decode_into` refuses the inputs `decode`
      refuses, with the same error.
    - Strings and bytes still point into the input. A message from `decode_into` points into
      the input and into `storage`, and both must outlive it.
    - A run whose elements hold no repeated field and no message of their own takes one pass:
      each element follows the one before. Any other run is counted first, so its elements stay
      together while their own runs take storage after them.
    - The decoder's mode, `stored`, is known at compile time, so `decode` compiles as before.
    - The owner named the call `decode_into` on 2026-11-13: it says where the elements go. It
      beat `decode_stored`, the name the call first shipped with, and `decode_eager`.
    - connect's codec takes `decode_into` for a binary message when its `Scratch` holds
      storage. Each route holds `message_bytes` of it by default, which the owner chose over
      none (design §8 step 15).
    - Cost, found on 2026-11-23: a decoded list takes more room than its octets, about 3.6
      times for an OTLP export. A run that finds no room is decoded by the route's check and
      thrown away, and decoded again by each reader. In the OTLP sink, a 512-span export past
      the default 256 KiB cost protovalidate 0.96 µs a span where 1 MiB cost 0.16 µs. The sink
      sets `storage_bytes` for its decoded exports, and `RouteOptions` and
      docs/protovalidate.md tell a program to size it so.
    - Amended on 2026-11-23, ruled by the owner: a route's storage defaults to 4 times
      `message_bytes`, `connect_colibri.constants.storage_per_message`, and a decode counts each
      message whose lists did not fit in the context's field `messages_past_storage`, when the
      context has one (design §8 step 38). Beaten: a fixed 1 MiB, which a route of small messages
      pays for each call it holds, and which a decoded message can still outgrow; and a silent
      default, which a program learns of only from a profile.
    - An iterator gives a message in place (design §8 step 16). `next` returns `?Item`: for a
      message, a pointer that holds until the next call, into `items` or into the iterator's
      own slot for a message of a view; for a number, a string, or an enum, the value. The
      owner ruled it on 2026-11-14. It follows TigerStyle's `*const` for a value of more than
      16 octets, and std has iterators whose `next` returns a pointer. No std iterator chooses
      by a compile-time parameter, so the iterator names the choice `Item`. Before, `next`
      returned each message by value, and a walk copied a 56-octet node three times: with
      messages in place and a run counted with no call, tree's decode with every field read
      took 4.5 µs where it took 10.0 µs, on an EPYC 9V74. It beat a second method `next_ptr`
      beside `next`, which the owner ruled first and then replaced, since one method reads a
      field; a pointer for every element, where a number needs `.*` at each read and passes
      through the slot; and a slot the caller passes, which adds a line at each call.
    - Why: a program that reads every field parsed each repeated field twice, once when
      `decode` checked it and once when the program read it. So Buffa's decode with every field
      read beat connect-zig's on medium, large, tree, and packed.

    Beaten: one `decode` that takes storage, `&.{}` for none. The owner chose it first, then
    chose two calls once it was measured: 76 call sites passed no storage, and the empty path
    took 4% to 39% more instructions. Also beaten: an array for each repeated field, as decision
    6 beat it, where one slice serves every field; and `decode` alone, which parses each repeated
    field twice.

    Cost: a second decode call, and a second copy of the decoder in a program that calls both. A
    run that is counted first reads its records' tags twice.

    Amended on 2026-11-30, ruled by the owner: a JSON message decodes into storage too.
    - `Decoder.decode_json_into(T, text, binary, tokens, storage)` transcodes as `decode_json`
      does (decision 9). Then it reads the binary's runs into `storage`, in a mode of its own,
      `transcoded`, which checks no string again: the transcoder checked each one. A `Lazy` field
      keeps its payload, as `decode_json` keeps it. `decode_json_into_use` also writes a
      `StorageUse`.
    - It takes what `decode_json` takes, and refuses what it refuses. A message that the stored
      decode refuses below its top level is decoded as `decode_json` decodes it, with nothing in
      storage. A list element's field that the text names twice does that: `decode_json` leaves
      it for the read of the element to refuse.
    - connect's codec takes it for a JSON message when its `Scratch` holds storage, and counts a
      message whose lists did not fit in `storage_short`, as it does for binary (design §8 step
      41).
    - Why: after `decode_json`, a walk of the benchmark's tree parsed each level again through its
      views. The walk took 94,700 of the 185,400 instructions of tree's JSON decode+walk, and
      zig-protobuf 6.0.0 read every field of it faster than connect-zig on one machine, 19.6 µs to
      22.4 µs. With storage the judge counts 10.4% fewer instructions for tree, 16.2% fewer for
      medium, 10.6% fewer for packed, and 2.7% fewer for large. Tree's took 10.7 µs where it took
      22.7, in five rounds in turns on one core of an Intel Xeon at 2.30 GHz.
    - Beaten: storage in `decode_json` itself, which every program would pay for, one that reads a
      few fields too, as this decision's two calls beat one decode that takes storage. The room
      `binary` has past the transcoded octets as the storage: whether a call stores would then
      depend on the size of `binary`, and nothing would report it, the silent default this
      decision beat on 2026-11-23. Each `Lazy` message stored too, as `decode_into` stores it:
      deep's JSON decode+walk, a chain of 50, took 2.95% more instructions. And `stored` with no
      features in place of a mode of its own: a second caller of `decode_into`'s functions made
      LLVM lay them out again, and varints' binary decode+walk took 8.7% more instructions.
    - Cost: two calls more. A list below a `Lazy` field, as in a `Struct`'s nested values, stays
      in `binary`, and each read parses it again, as after `decode_json`. Varints' and small's JSON
      decode+walk take 1.3% and 0.6% more instructions. A message that the stored decode refuses
      below its top level is decoded twice.

    Amended on 2026-11-30 by decision 53: one `Decoder.decode` takes the place of the four calls.
    Its `.storage` is `null` or the storage, and its `.storage_usage` is `null` or the
    `StorageUsage`, as `StorageUse` is now named.
    Both are written at each call, and `null` is known at compile time, so a decode with no
    storage holds no code of storage, which is what the two calls bought.

44. **A client interceptor takes the program's context, as `std.sort` takes one.** Ruled on
    2026-11-15. A client call's options name a `Context` type, `void` by default. `init` and
    `init_stream` take a value of it, and each hook gets that value first.
    - The hooks are `on_request(context, *connect.client.Request) !void` and
      `on_response(context, *connect.client.Response) void`. A server interceptor gets the
      program's `app` first in the same way (decision 36).
    - The program chooses the type. A pointer, such as `*State`, lets an interceptor count or
      record what it sees. A call with no interceptor, or one whose interceptors need nothing,
      names no type and passes `{}`.
    - The call keeps the value from `init` until it ends, since `on_response` runs at the
      response's head, in `on_headers` or in `read`.
    - Why: a client interceptor had no place for state but statics, and decision 42 removed
      them. So the interceptors example lost its check that counts each response (design §8
      step 19).

    Beaten: a context pointer of `*anyopaque` in each call, which a hook would cast; the
    program's `App` as a type parameter of `ClientCall`, which every call names even with no
    interceptor; and a field the program writes after `init`, which a call can forget.

45. **`connect_colibri` serves each method as a stream route of colibri v0.17.0.** Ruled on
    2026-11-15. colibri decision 163 makes a struct route a stream: `on_request` at the head,
    `on_data` at each event of the body, and `next` while the response has room. One request
    context reaches every callback.
    - Each method's route is a struct route, whose state holds the call. A function route reads
      a body whole but holds no state, and a call's state takes tens of KiB.
    - A route that reads its body whole keeps each piece, so colibri holds the body in the
      router's `request_body_bytes`. At the body's end colibri gives the kept octets once more as
      the last piece, with no new octet, and the route reads the whole body there, in place. A body
      past `request_body_bytes` gets 413 from colibri, as it did before.
    - A type handler's route of a client or bidirectional stream reads each whole envelope of a
      piece as it arrives, and keeps a cut one for the next piece.
    - The 405 refusals are struct routes with `on_request` alone, which answer at the head.
    - Each route reads its header at the head, so every router names `header_bytes = 0`.
    - A call's nested buffers default to `undefined`, and `on_request` sets their counters.
      colibri v0.17.0 resets a state one field at a time, and a field whose default is
      `undefined` costs no store. On v0.16.3 the router copied the whole state at each request:
      about 375 KB at the default message size.
    - Why: a small routed Connect call took 77,238 instructions on v0.16.3 and 3,935 on
      v0.17.0, on x86-64-v2 (design §8 step 24).

    Beaten: a copy of the body into the call's state, with a new `RouteOptions.body_bytes` to
    size it, which cost the same within 0.7% and added a public option; and a function route for
    each unary method, which holds no state for the call.

51. **A program's calls share one `connect.Client`, which holds its CPU features and its
    codecs.** Ruled by the owner on 2026-11-24
    (https://github.com/c4milo/connect-zig/issues/14): a program sets its CPU features as it
    starts and uses them from then on, and no library names the build target's in their place.
    - `connect.Client` holds `cpu_features`, with no default, and `encoders` and `decoders`,
      which hold no codec by default. A program makes one as it starts:
      `const client: connect.Client = .{ .cpu_features = .detect() };`.
    - The client makes each call. `request` builds a request, `write_message` writes one
      message of a streamed request, and `response` starts the read of a response. Each is a
      declaration alias of a function in `client_call.zig` or `client_response.zig`, so each
      file stays under 500 lines.
    - `connect.client.Options` holds what differs from call to call: the protocol, the codec,
      the timeout, the choice of a GET, the request's coding and its floor, and the headers.
      Each field has a default. A table of options stays constant data, and `&.{}` is a call
      with the defaults.
    - `connect_colibri.ClientCall.init` and `init_stream` take the client as their first
      argument. The call keeps a copy of it, as an `init` of colibri copies what it keeps of
      a pointer it takes (colibri decision 158 ruling 2). So a program's client may change or
      end before its calls do.
    - `connect.client.request`, `connect.client.write_message`, and
      `connect.client.Response.init` are gone, and `Options` holds no `encoders`, `decoders`,
      or `cpu_features`.
    - No type of the library holds a default of the build target's features. The rule
      `target-features` passes the test-support files alone.

    Beaten: a required `cpu_features` in each call's `Options`, which states a CPU in each of
    the examples' 55 calls, and makes a constant table of options read a value of the run;
    the default of the build target's features, which the owner's ruling refuses, and which a
    program built for a generic CPU keeps without a warning; the features of the call's
    `Context`, as a route reads its App's, which a call with no interceptor does not have
    (the decision 44 of this section), and which a program on `connect` alone has no place
    for; and a pointer to the client in each call, which saves a copy of a few words and
    makes each call depend on how long the client lives.
    The owner asked on 2026-11-24 why colibri's client does not hold these, and agreed that
    day to keep `connect.Client`. Beaten then:
    - The features in colibri's `client.Config`, which `ClientCall.init` would read from the
      pool. colibri's configuration holds none: each of its decoder pools takes them at its
      `init`. A program on `connect` alone has no pool. The codecs would stay in connect-zig,
      since colibri's client removes HTTP content codings and knows no envelope, so a program
      would state its client in two places. A route reads the program's own `App`, never
      colibri's server configuration, and a call follows it.

    Amended on 2026-11-24: colibri at 19a4b51 holds the features in `server.Config` and in
    `client.Config`, with no default (colibri decision 169,
    https://github.com/c4milo/colibri/issues/156). So a program states them to colibri too, for
    the HTTP content codings colibri codes: a server in `.engine`, with the value of its `App`,
    and a client in its pool's configuration, with the value of its `connect.Client`. No name
    of connect-zig changes, and `connect.Client` stays. A call still reads no configuration of
    a pool: `ClientCall`'s pool is any type with `request`, and a program on `connect` alone
    has none. Beaten: the App's and the `Client`'s field read from colibri's configuration,
    which makes a route and a call depend on which server or pool carries them.
    - The name `connect.client.Config`. A program makes each request through the value, as
      it does through `std.http.Client`, which a struct literal makes from an allocator and an
      `Io`, and whose `RequestOptions` hold what one request chooses. Pepegrillo's API guide
      puts std's idioms before a project's own choice.
    - What it costs: a program names colibri's `client` module, `colibri.Client`, and
      `connect.Client`, so the README and the guide say which is which. A program hands its
      features to TLS, to each decoder pool of colibri, to its `App`, and to its `Client`.
      One field of colibri's `client.Config` that its own pools read would cut that, and that
      change is colibri's.

57. **A service's `google.api.http` rules are served as transcoded routes of the generated
    `Routes`, through HTTP transcoding.** Ruled by the owner on 2026-12-05, in four parts
    (https://github.com/c4milo/connect-zig/issues/11). REST here is gRPC transcoding as the
    comments of `google/api/http.proto` state it: a JSON body, and fields in the path and in the
    query (`docs/specs/google/api/http.proto`).
    - The plugin reads the option `google.api.http` of each method and writes its rules on
      `connect.Method`, as data: `.http = &.{.{ .method = "GET", .path =
      "/v1/{name=shelves/*/books/*}" }}`. A rule names its HTTP method as a token, so a
      `custom` pattern needs no second form. A rule's `additional_bindings` follow it in the
      same list. `connect` parses each path template at compile time, as `protovalidate` reads
      its tables (decision 47). So the generated file stays data, and a template the grammar
      refuses stops the build.
    - Ruling 1, the match. `connect_colibri` turns each template into a pattern of colibri's
      router at compile time. A literal stays a literal. `*` and `{field}` become one
      parameter. `{name=shelves/*/books/*}` becomes `/shelves/:p0/books/:p1`, and the route
      joins the segments again for the field. A last `**` becomes colibri's last `*`. colibri
      does not change, and it still answers 404 and 405 from its compiled table.
    - A verb, as in `{name=shelves/*}:archive`, is no part of a colibri pattern when it follows
      a variable. So the rules of one service that share an HTTP method and a pattern share one
      route, which reads the verb and calls the method it names. A verb after a literal stays
      in the literal.
    - Ruling 2, the switch. The generated `Routes` also lists the REST routes, through
      `transport.rest`. A service with rules serves REST with no change to the program. One
      `RouteOptions` gives every route the same interceptors, so no REST route misses the
      program's authentication.
    - Ruling 3, the request. The JSON transcoder of decision 9 writes the body, then each
      query value, then each path value, as the binary encoding, and one decode reads it.
      Presence, oneofs, closed enums, and storage keep their one code path. A path value is
      written last, so it wins ("Last One Wins"). `protobuf.Format` gains `rest`, with options
      of its own, so no decode call that exists changes (decision 53).
    - Ruling 4, the reference. `tools/transcoding_differential_check.sh` sends the same requests to
      connect-zig and to a vanguard-go server on one schema, and compares each status and each
      JSON body, as `tools/cel_differential_check.sh` compares with protovalidate-go
      (decision 56). vanguard-go is connectrpc's own transcoder.
    - `connect.Protocol` gains `rest`, so a handler and an interceptor see which protocol a
      call spoke. A REST call is unary. Its reply is a Connect unary reply in JSON, but for two
      things: `response_body` may name the one field the body holds, and an error is a
      `google.rpc.Status` as JSON, under the HTTP status that `google/rpc/code.proto` gives
      the code. That status is the one the Connect protocol's table gives it.
    - What it costs. The package holds no REST client. A stream method's rule gets no route,
      and `google.api.HttpBody` is a message like any other. A REST error holds its details
      only when each is a well-known type, since a route names no other type of an Any
      (decision 21). The service configuration's YAML rules are not read.
    - Where colibri's router sets a limit. Its last `*` takes one segment or more, where `**`
      takes none or more. It matches no segment that encodes "/", where http.proto leaves "%2F"
      as it is in a variable of several segments. Two services whose rules share an HTTP method
      and a pattern, and differ by a verb alone, do not compile into one router.
    - Amended on 2026-12-05, from what the code and the differential check found. The owner
      ruled on the same day on four of these points: the content type, the 405, a second
      reference, and a query beside the body "*".
      - A singular field takes one value. A value of the path or of the query replaces the
        body's value of the field. A request that names a field in the path and in the query,
        or twice in the query, gets `invalid_argument`. vanguard-go v0.6.0 refuses the same
        requests. Before: a path value won over a query value.
      - Ruled, a query beside the body "*" (design §8 step 51). http.proto, "Rules for HTTP
        mapping", gives such a rule no query parameter. A route takes one anyway, and its
        value replaces the body's value of the field, as above. vanguard-go v0.6.0 does the
        same, and grpc-gateway drops the query.
      - Two members of one oneof in a query keep the last, as connect-zig's JSON reader does
        for a JSON object. Protobuf's conformance suite, "OneofFieldDuplicate", accepts the
        last member or a parse failure for such an object.
      - A REST error holds its details when each type is a well-known type or a type of the
        program's `protobuf_any_types` (decision 21). Before: a well-known type alone.
      - Ruled, the content type. A request for a rule with a body states JSON's content type,
        or it gets 415, as a Connect request does. A rule with no body takes a request with no
        content type. vanguard-go reads a body of each content type as JSON.
      - Ruled, the 405. colibri's router reads no verb, so it can give a route a path that no
        rule of the route takes. One such request is `POST /v1/shelves/1/books/dune`, where
        the POST rule ends with `:lend`. The route then reads the rules of the other HTTP
        methods with its pattern. When one takes the path, the route answers 405 and names
        those methods in `Allow` (RFC 9110 §15.5.6). When none takes it, the route answers
        404. Before: 404 for each such path.
      - The `Allow` value has the order of colibri's `Allow`, with HEAD after GET when no rule
        of the pattern names HEAD. Neither answer has a body, as the answers of colibri's
        router have none.
      - The 405 has two limits. A route reads the rules of its own pattern alone. So a rule of
        another HTTP method that takes the path under another pattern is in no `Allow`, and
        does not change a 404. colibri's own `Allow` names each method with a route of the
        pattern, since the router reads no verb. For `PUT /v1/shelves/1/books/dune` it names
        POST.
      - Ruled, a second reference. Step 48 serves the `Compliance` service of gapic-showcase,
        and Google's generated Go REST client calls it (design §8 step 48). The server answers
        each request with the message it read, and the check compares that message with the
        one the client sent. The suite runs over h11, over h2, and over h3. The owner ruled
        the h3 run on the same day: Go's standard client holds no HTTP/3, so Google's client
        takes the transport of quic-go. 51 of the suite's 53 calls pass over each version. Two
        fail on purpose, and `tools/transcoding_showcase/known_failing.txt` lists them:
        - One request holds a "/" in the value of a variable of one segment, and Google's Go
          client writes the "/" as it is. http.proto, "Path template syntax", gives such a
          variable one segment, so no rule takes the path. Google's showcase server matches
          each variable with a pattern that takes a "/".
        - Google's Go client writes the path of a method's first rule alone. One request fits
          the second rule and not the first, so no rule takes its path. Google's showcase
          server refuses that call too.
      - A handler does not learn which rule took its request. So the server of step 48 leaves
        the `binding_uri` of its answer empty, and does not compare a request's
        `intended_binding_uri` with the rule. Google's showcase server does both.
      - The reference server changes two settings of vanguard-go's JSON codec, so that it
        follows proto3 JSON as connect-zig does. It leaves out a field that holds its default
        value. It refuses a member of a body that the message does not name (decision 38).
      - `tools/transcoding_differential/requests.txt` lists each request whose two answers differ on
        purpose, with its reason. A line `body differs:` marks a request whose two answers
        hold the same status, and the check requires that. These are the reasons:
        - colibri's router and connect-zig's route answer 404 and 405 with no body.
          vanguard-go writes a `google.rpc.Status` under the same status.
        - colibri's router gives a variable no empty segment, and matches no segment that
          encodes "/". vanguard-go's `*` and `**` take an empty last segment.
        - connect-zig reads a number's text as proto3 JSON reads a number in a string. It
          takes `1.0` as an int32, which Go's `strconv` refuses. It refuses a space before a
          number, which Go's JSON reader skips.
        - connect-zig refuses a query with a malformed percent escape. vanguard-go drops the
          pair.
        - vanguard-go reads a body of each content type as JSON.
      - Two more points differ, and the list holds no request for them. connect-zig reads no
        `X-Server-Timeout` header, with which vanguard-go takes a timeout. A REST reply of
        connect-zig holds no `trailer-` header.
      - Ruled, the layout. Each module keeps its REST files in a folder `rest/`:
        `src/protobuf/rest`, `src/connect/rest`, and `src/connect_colibri/rest`, as
        `src/protovalidate/cel` holds the CEL files. A reader finds the transcoding code in
        three folders, and each module keeps its own layer of it. A file outside those
        folders names REST where it chooses between the protocols or the formats. It also
        names REST where a REST call enters a part of the protocol core that the file keeps
        private: `accept_rest`, `Messages.next_rest`, `Reply.prepare_rest`, and
        `Reply.write_direct_rest`. No public name changed. Before: the files stood beside the
        others of their module, with the prefix `rest_`. Beaten: one module `rest` for all of
        it, which would hold the protobuf layer, the protocol layer, and the colibri layer in
        one module, against the module graph of design §3.
      - Ruled, the cost. The owner ruled on the same day that REST must not slow a call of
        another protocol (design §8 step 49). A REST route keeps its rule and its fields in
        its own state, and chooses its decode and its encode at compile time:
        `Messages.next_rest`, `Reply.prepare_rest`, and `Reply.write_direct_rest`. `Accepted`
        holds nothing of REST. Before: `Accepted.rest`, which `Messages.next` and the reply
        read on each call. It cost a routed call of another protocol 1.0% to 1.1% more
        instructions. Now each operation of the benchmarks counts as many instructions as on
        main, or fewer. Beaten: the field as a pointer, and the REST code out of line, which
        each kept most of the cost.
    - Amended by the owner on 2026-12-06: the feature is HTTP transcoding, in the prose, in the
      public API, and in the names of the files (design §8 step 56). The version is 0.11.0,
      since a program that names the old public names no longer compiles.
      - The public names take `http`, as the option `google.api.http` and the rules on
        `connect.Method` do: `connect.Protocol.http`, `protobuf.Format.http` with its option
        `.http`, `protobuf.HttpEncodeError`, the namespace `connect.http`, `connect_colibri.http`,
        and the generated `transport.http`. Each protocol runs over HTTP, so the docs state that
        `.http` names a call through a `google.api.http` rule.
      - The names of the protocol core follow: `server.accept_http`, `server.HttpRequest`,
        `Messages.next_http`, `Reply.prepare_http`, and `Reply.write_direct_http`. So do the
        limits `http_fields_max`, `http_path_bytes`, and `http_eval_branches_per_method`.
      - The folders and the files, the build steps, the checks of `tools/ci.sh`, and the charts
        take `transcoding`: `src/connect/transcoding/`, `examples/transcoding`,
        `zig build transcoding-check`, the checks `transcoding-differential`,
        `transcoding-showcase`, and `transcoding-bench`, and the chart `transcoding-vs-others`.
      - The prose says "transcoded route", "transcoded call", and "HTTP transcoder". Google's
        generated Go REST client and vanguard-go's `RESTCodec` keep their names.
      - Before: `rest` in each of these names, and "REST" in the prose. Beaten, for the scope:
        the prose alone, which kept the public names and broke nothing; and the prose with the
        public API, which kept the names of the files. Beaten, for the public names: `http_json`,
        Google's term "HTTP/JSON", which is longer and does not read as plain HTTP; and
        `transcoded`, which names what happens to a call and not its format. Beaten, for the
        files: the API's word, as `http_bench_check.sh`, since each check of connect-zig
        measures HTTP.
    - Amended by the owner on 2026-12-08: a transcoded route reads and writes the body of a
      `google.api.HttpBody` raw, as `docs/specs/google/api/httpbody.proto` states it (design §8
      step 66). Before: `HttpBody` was a message like any other, and its `data` was base64 in a
      JSON body.
      - Ruled, the type. connect-zig ships the generated code of httpbody.proto, as it ships
        validate.proto's (decision 47), and the package exports it as `google_api_httpbody`.
        The plugin names that module for a file that imports httpbody.proto, so a program
        generates no googleapis code. Beaten: a program that generates httpbody.proto beside
        its own files, which adds a module to each program's build.
      - Ruled, the silent cases. httpbody.proto does not say what some requests and replies
        give, such as a request with no `Content-Type`, or a reply whose `content_type` is
        empty. connect-zig gives vanguard-go v0.6.0's answer, and the differential check
        measures each case (ruling 4). Beaten: a ruling of the owner for each case.

    Beaten: a change to colibri's router first, for variables of several segments and for
    verbs, which makes the REST work wait on a colibri release; one wildcard route for each
    HTTP method with a matcher of connect-zig's own, which takes REST out of colibri's compiled
    table and makes connect-zig write the 404 and the 405 answers; a generated `RestRoutes`
    that a program joins to its table, which lets a program pass it other interceptors than
    its `Routes` took; a `RouteOptions.rest` that is false by default, which leaves an
    annotated service without REST until the program asks; a decode of the body that then sets
    each path and query field on the struct, which gives `connect` rules of its own for
    presence, oneofs, and repeated fields, and storage of its own for a repeated query field;
    a differential check against grpc-gateway, which differs from vanguard-go on an unknown
    query parameter and on a stream's JSON; Envoy's test vectors copied into the tree, which
    do not grow with new cases; and unit tests with a curl check alone.

58. **A transcoding benchmark loads six HTTP transcoders over sockets, each on one core.** Asked
    for by the owner on 2026-12-05, who ruled its method on the same day. It measures connect-zig's
    REST routes against the transcoders of other languages (design §8 steps 52 and 53).
    - The servers: connect-zig's routes on `colibri.Server`; vanguard-go v0.6.0 on connect-go,
      the reference of `tools/transcoding_differential_check.sh`; grpc-gateway v2.34.0, with its
      handlers in the same process; ASP.NET Core's gRPC JSON transcoding 11.0.1 on Kestrel; and
      Envoy v1.40.2's `grpc_json_transcoder` filter.
    - Each serves the schema of `examples/transcoding`, with its rules, and the same five books,
      which no call changes. CreateBook answers the book that it names and does not keep it, so each
      call answers 200 again. So a call costs the HTTP server, the router, and the transcoder,
      and its handler costs almost nothing.
    - Found on 2026-12-05: Envoy's transcoder takes a `response_body` only for a field of type
      `google.api.HttpBody`, and refuses to start with ListBooks' rule ("not supported yet").
      So Envoy reads the schema without that one line, and serves no list call. The report
      gives the reason in that call's table, and the check fails when the line is gone.
    - Ruled, the method: over sockets, as decision 44 measures the OTLP receivers. Each server
      runs alone on one core, and the load generators run on two other cores.
    - Ruled, the transport: HTTP/1.1 in cleartext. Most REST clients speak HTTP/1.1, and TLS
      adds the same work to each server, which hides part of the difference.
    - Ruled, Envoy's upstream: Envoy runs on one core, and sends each call over gRPC to the
      reference's connect-go server on cores of its own. The upstream never limits Envoy, and
      the chart says that Envoy's core alone counts. A machine of 4 CPUs has no core left, so
      there the upstream takes CPU 0, where the scripts run. The report names the upstream's
      CPUs, and gives its CPU time a call.
    - The calls: a GET whose path fills a variable of several segments, and a GET whose query
      fills two fields, with a `response_body`. Then a POST whose body is one field, and whose
      query fills another. Each round sends each call once first, and requires status 200 and
      the same message as JSON from each server. The times report and never gate.
    - The load: h2load with `--h1` gives the peak, on 64 connections, after 5 s of warm load.
      oha then climbs at fixed rates on 64 connections, with its latency correction, as
      colibri's judge measures latency. The rates are shares of the server's median peak: 0.5
      to 2.0, then three steps that halve the gap after the first failure. A step fails when p99 passes 100 ms, a call is not
      answered 200, or the server answers less than 95% of the step's calls. The report gives
      each server's peak and the highest step it holds.
    - Decision 44 replaced oha with a load of its own: oha opens its connections again at each
      step, and over TLS each connection costs a handshake. In cleartext a connection costs no
      handshake, so oha stays here. oha asks for no coding: by default it asks for gzip, and
      connect-go then compresses each answer, which no other server does.
    - Found on 2026-12-05: ASP.NET Core's peak rose by 20% over its first 20 s of load, as
      .NET's JIT compiled its code again. After a warm load of 2 s, it held more than 1.3 times
      its peak. So the warm load takes 5 s, and the ladder ends at 2.0.
    - Amended on 2026-12-06, on the owner's choice, after a review of step 52's run (design §8
      steps 54 and 55). The 5 s measured .NET cold: ASP.NET Core served about 45,000 calls a
      second for 25 s, then about 185,000, as .NET's tiered JIT compiled its code again. So
      each server takes 45 s of saturated load after it starts, 15 s of each call, then 5 s of
      each call before its peak. The order of the calls turns each round.
    - Amended on 2026-12-06: Envoy's upstream runs with one P. With six, its goroutines woke
      each other on other CPUs, Envoy's core was 60% busy, and each call waited 2 ms in the
      upstream. So the upstream limited Envoy, which the rule above forbids.
    - Amended on 2026-12-06: the report flags a peak whose core was less than 90% busy, a peak
      whose two halves differ by more than 10%, and a rate held above its peak. A ratio of two
      servers is the median of their ratios in each round, with the range. The chart marks
      each round, and each flagged result.
    - Beaten, for the warm load: a load until two windows agree, since ASP.NET Core's rate
      held steady for 20 s before it rose four times; and .NET settings that compile sooner,
      which change the defaults of one server alone.
    - Ruled, the place: CI runs the check on each tag, on arm64 and on x86-64, and draws its
      charts, as decision 44 does. Each version is pinned, and each download by the digest that
      its publisher states: SHA-256, or SHA-512 for the .NET SDK.
    - Beaten: one call in memory, as `bench/call.zig` runs it, which leaves Envoy out, since
      Envoy is a proxy; h2 and TLS, as production serves REST; one core for Envoy and its
      upstream, which charges Envoy for a second server; and a local run with a table alone.
    - Amended on 2026-12-06, with decision 57: the benchmark takes the word `transcoding`. Its
      script is `tools/transcoding_bench_check.sh`, its check is `transcoding-bench`, and its
      charts are `transcoding-vs-others-<arch>.svg`. Before: `rest`. The charts job compares
      a chart with the previous tag's chart of the same name (`tools/charts_compare.py`). So
      v0.11.0's comparison gives each value of these charts as new.
    - Amended on 2026-12-07, on the owner's choice, after a probe on CI's runners (design §8
      step 57). The report no longer flags a rate held above 1.05 times its peak. oha paces its
      calls with tokio's timer, whose resolution is 1 ms, so its calls arrive in a burst each
      millisecond. A burst costs a server less CPU a call than h2load's closed loop: up to 22%
      less on the arm64 runner, and up to 7% less on x86-64. The peak was steady: oha in a closed
      loop reached it within 6%, and h2load reached it again after the climb. So a rate held can
      pass the peak, and the report and `docs/benchmarks.md` say why.
    - Beaten, on 2026-12-07: a second probe, with larger bursts and with calls spread evenly, to
      prove the cause; and a load of our own for the climb, which spreads its calls evenly.
    - Amended on 2026-12-07, on the owner's request (design §8 step 59): a sixth server,
      rest_over_grpc 0.3.2, of Microsoft's Oxidizer project. Its build script writes the routes of
      each rule, which call a tonic 0.14 service in the same process, and pbjson writes the JSON.
      hyper serves HTTP/1.1 on one thread of tokio's current-thread runtime, with TCP_NODELAY on
      each connection, as Go's `net/http` and Kestrel set it by default. The owner ruled on
      2026-12-06 that it joins after v0.10.0. Before: five servers.
    - Beaten, for the sixth server: tonic-rest 0.1.5, which does not take `body: "field"`; and
      grpc-gw, which is not on crates.io.
    - Amended on 2026-12-07, on the owner's choice (design §8 step 62): the probe also sends a
      list call with `pageSize=1` on shelf 1, and requires Dune alone. No call of the load
      reaches the limit of `page_size`, since the list call's filter matches one book. The load
      does not send it.
    - Amended on 2026-12-07, on the owner's choice (design §8 step 64): the report gives each
      server's user and system time a call after its CPU time a call. A probe on CI's runners
      found that the kernel holds most of each call, and that connect-zig's lead over
      rest_over_grpc is mostly system time (step 63). The chart does not change.

59. **Connect over WebSocket: `connect` holds its rules, and colibri holds the upgrade and the
    frames.** Asked for by the owner on 2026-12-19. A browser's `fetch` writes no request stream,
    so a client-streaming or a bidirectional call from a browser needs another carrier. Connect's
    protocol names one: a WebSocket connection (RFC 6455) for each call, which an HTTP/1.1 GET
    opens ("WebSocket Streaming RPCs"). connect-es v2.4.0, connect-go v2.2.0, connect-rust
    v0.10.0, and connect-py v0.14.0 speak it.
    - `connect.websocket` is the protocol core (design §8 step 67). It holds each rule as a
      function over values, as `connect` holds the other three protocols:
      - the handshake: the subprotocol token that names the codec, the check of the Origin, and
        the deadline in the query;
      - the marker of each message, `M`, `B`, `C`, or `S`, with the frame type its codec takes;
      - the order of the messages of one call, for each peer, and the count of a response's
        messages;
      - the Metadata-JSON of an `M` message, the names a peer may not send, and a server's allow
        list of request keys;
      - the close codes, and the error a call ends with when no `S` arrived.
    - `connect` imports no HTTP library (decision 2). So the caller's WebSocket layer reads the
      upgrade, joins the frames of a message, decompresses it, and checks that a text message is
      UTF-8. It passes `connect.websocket` whole messages. colibri gains that layer for this
      feature (colibri's decision 191), and `connect_colibri` joins the two in a later step.
    - A server's allow list is empty by default, as the protocol requires, so a call's `M`
      carries no key until the program names one.
    - A server permits its own origin and a handshake with no Origin. A program names each other
      origin.
    - A handshake for a unary or a server-streaming method completes, and the server reports
      `unimplemented` in its `S` message, as "Handshake Failures and In-Band Rejections" states.
      Those calls stay on HTTP.
    - Beaten: a WebSocket library inside `connect`, which would read frames for one protocol of
      four and break decision 2. Beaten: the rules inside `connect_colibri`, where no program on
      another HTTP library could use them, and where a test would need a connection.
    - What it costs: the core cannot check what the WebSocket layer must do first. The UTF-8
      check of a text message and the limit of a message's size are that layer's.

60. **Connect over WebSocket on colibri: a route on the GET of a method's path, with the POST
    route's handler.** Decision 59 left the connection to `connect_colibri`. colibri answers an
    HTTP/1.1 GET that asks the upgrade with 101, and gives the octets after it as the request's
    body and the response's body (colibri's decision 191). It gives each request one timer
    (colibri's decision 192). Design §8 step 68 builds the route over both.
    - `connect_colibri.websocket(App, method, handler, options)` is a router entry: the GET of
      the method's path, with a struct route. `handler` is the handler of the method's POST
      route, so one handler serves a call over HTTP and over WebSocket. A type handler takes
      each message as it arrives. A function handler takes its whole request at the client's
      `C` message, which the route keeps in `RouteOptions.request_bytes`.
    - A program serves WebSocket by choice: it joins the service's `websocket_routes` to its
      `routes`, and the generated `routes` hold the POST routes alone. The owner ruled on
      2026-12-20 that this stays a choice, for two reasons.
      - Each entry of colibri's router pool holds the largest state of the table's routes. So a
        WebSocket route makes each entry larger, the entry of a POST call too. In
        `examples/streaming`, with its options, the router grows by 80,896 bytes: 10,112 bytes
        for each of its 8 entries.
      - Each method then answers a GET, which a page of another origin can try. So the program
        decides to open it, and the `websocket` field names the origins it permits.
    - The program's context may hold a field `websocket: connect_colibri.WebSocket`: the allow
      list of metadata keys, the origins beside the server's own, the storage of
      permessage-deflate, and the three times below. A context with no such field takes the
      defaults: no key, no other origin, and no compression.
    - The route keeps one frame of 4,096 octets. colibri's connection writes each frame there,
      and the route copies it whole into the response memory. So a longer message leaves as
      fragments (RFC 6455 §5.4), and a client that reads slowly holds one frame and the
      message that waits, and no more. The response memory holds the 101's header lines and
      one frame at least, or the first callback fails with `error.WebSocketResponseMemoryShort`.
    - Compression is permessage-deflate with no context takeover (RFC 7692 §7.1.1), which the
      protocol names. The program places a pool of decoders and one encoder for each loop. A
      `B` message of 1,024 octets or more, its marker included, is compressed when the encoder
      is free. A message
      keeps the encoder until its last frame leaves, and a call that finds it busy sends its
      message as it is.
    - One timer serves three times, since a route reads no clock (non-negotiable 4). Each is a
      field of `WebSocket`, and the route counts the span of each timer that passed.
      - `deadline_ns`, one hour by default: the server's maximum deadline. A call's deadline is
        the shorter of it and of the handshake's `connect-timeout-ms`, from the 101. When it
        passes, the route sends `M` if it sent none, `S` with `deadline_exceeded`, and a Close
        frame with 1000.
      - `ping_interval_ns`, 30 seconds by default, or null: the route sends a Ping frame with
        no payload at each interval while the call runs.
      - `close_wait_ns`, 5 seconds by default: after its own Close frame the route reads and
        drops up to 64 KiB for that long, and then closes the connection.
      The owner ruled the three defaults on 2026-12-20.
    - The handler's end runs after each octet that arrived with the client's `C` message. A
      message among them is a protocol error: `S` with `internal`, and a Close frame with 1002.
      A Ping among them gets its Pong first. A message that arrives after the server's `S` is
      discarded, as decision 59 states. A handler with no `next` runs to its end on the loop, so
      the server's `S` follows the client's `C` in the same callback. A handler with `next` may
      send after `C` (the amendment of 2026-12-27 below).
    - A connection that closes before the server's `S` ends the call, and the route sends no
      `S`.
    - A limit of the route's storage ends the stream with `S` and `resource_exhausted`, and a
      Close frame with 1009, the code that the protocol names for a message past the size
      limit. The limits are a function handler's request past `request_bytes`, a message with
      a JSON token longer than `token_bytes`, and an `M` message with more values or octets
      than the call keeps. Each one is a limit that the program set, and no fault of the
      message, so `internal` and 1002 would name the wrong side.
    - A method that is served as a GET keeps its path for that request, and its route answers
      a handshake with 400. A table with no WebSocket route answers a handshake as it answers
      any GET of that path: 405.
    - Not built at first: a handler with `next`, which the amendment of 2026-12-27 below adds. The
      client, which waited for colibri's, is decision 61.
    - Beaten: a second handler shape for WebSocket, which would make each service twice.
      Beaten: a whole message in the response memory, written with one call. It was built
      first. It made the response memory hold the longest message, and it could not wait for
      room in the middle of a message. Beaten: a clock in the route, which non-negotiable 4
      refuses. Beaten: the handler's end at the `C` message itself, which answered a message
      that arrived with the `C` message as if the client had sent none.
    - What it costs: each frame is copied twice, into the route's frame and then into the
      response memory. Each call holds 4,096 octets of input and 4,096 of output beside its
      messages. One encoder for each loop means that a client that reads a compressed message
      slowly makes the other calls of its loop send uncompressed. A route cannot see a clock,
      so a callback that takes long makes the deadline late by that time.
    - Amended on 2026-12-20, on the owner's request: a call may have an idle timeout,
      `WebSocket.idle_ns`, in nanoseconds (design §8 step 72). Its default was null, no timeout,
      since the protocol says a peer MAY configure one ("Deadlines and Keepalive"). The owner
      ruled 90 seconds in its place on 2026-12-20, below, and the three times above the same
      day.
      - When no octet of the client's arrives for `idle_ns`, the route cancels the call. It
        drops the messages that no frame holds yet, sends no `S`, and closes with 1011.
        "Deadlines and Keepalive" says that a server cancels the RPC and closes with 1011, and
        "Connection Closure" gives no `S` for an idle timeout. The handler's end does not run,
        as for a connection that closes before `S`. The interceptors' `on_finish` did not run
        either, until the owner's ruling below. The route then reads for the client's Close
        frame for `close_wait_ns`.
      - Each octet counts: a data frame, a Ping, a Pong, or a part of a frame. So a Ping
        interval under `idle_ns` keeps a client that answers each Ping open.
      - The one timer serves a fourth time. The route sees whether an octet arrived while a
        timer ran, and not when. So it adds the span of each timer in which none arrived, and
        a timer in which one arrived starts the count again. While `idle_ns` is set, each span
        is a quarter of `idle_ns` at most (`websocket_idle_checks`, 4), rounded up to a
        nanosecond. The last span ends where the count reaches `idle_ns`.
      - The bound: the route closes a silent call after `idle_ns` at least, and at most a
        quarter of `idle_ns` past it, rounded up to a nanosecond. Both count from the callback
        that gave the client's last octet, or from the 101. A timer that colibri reports late
        makes the close late by that time too.
      - The deadline still loses each span that passed, and it comes first. A deadline and an
        idle timeout that pass at one timer end the call with `S` and `deadline_exceeded`.
      - Beaten: a new timer at each arrival. The route sees no clock, so it cannot know how
        much of the deadline's span passed before it set the new timer. Beaten: spans of
        `idle_ns` itself, which can close a call up to twice `idle_ns` after its last octet.
        Beaten: an `S` with `unavailable` before the 1011, which the protocol does not give.
      - What it costs: a call with an idle timeout takes four timer callbacks in each
        `idle_ns`, beside its Pings. Each call's timing holds 32 octets more.
    - Amended on 2026-12-20, on the owner's request (design §8 step 74): the plugin writes the
      WebSocket routes. Each generated `Routes` holds `websocket_routes`, an entry of
      `transport.websocket` for each method whose path serves no GET: each method but a unary
      method with no side effects. A unary call and a server stream among them answer the
      handshake with `unimplemented` in band, as above. A program joins the list to `routes`
      with `++`. Zig reads a declaration only where a program names it, so a transport with no
      `websocket`, and a program that serves no WebSocket, compile as before.
      - The eliza example serves the generated list. The streaming example keeps its own list,
        since its Chat runs behind an interceptor that its Sum does not, and `Routes` takes one
        set of options. The conformance server keeps its own too: it serves no route on
        Unimplemented's path, so that a POST there gets 404, and a WebSocket route on that path
        makes the POST a 405.
      - Beaten: the WebSocket entries inside `routes`, which would serve WebSocket in every
        program that serves a service, and which a transport with no `websocket` could not
        compile. Beaten: entries for client streams and bidirectional streams alone, which
        would answer a handshake for a unary method with 405, where the protocol asks a server
        that serves WebSocket to answer it in band.
      - What it costs: one more declaration in each generated service.
    - Amended on 2026-12-20, on the owner's rulings (design §8 step 75):
      - The owner ruled the defaults of the three times: `deadline_ns` one hour,
        `ping_interval_ns` 30 seconds, and `close_wait_ns` 5 seconds.
      - `idle_ns` is 90 seconds by default, three Ping intervals
        (`websocket_idle_ns_default`). A client that lives answers each Ping in time, so it
        stays open. A dead or half-open connection sends nothing, and the route closes it after
        90 to 113 seconds, and not at the deadline an hour after its 101. Beaten: null, which
        held such a connection for the hour. Beaten: two intervals, 60 seconds, which closes a
        client whose answer to one Ping comes late. Beaten: minutes, which hold a dead
        connection's memory that long. What it costs: a call takes four checks in each
        90 seconds beside its three Pings. A route that turns its Pings off and keeps the
        default closes a quiet client after 90 seconds, so such a program sets `idle_ns` to
        null too. The owner ruled on 2026-12-20 to keep the default apart from the Pings.
        Beaten: a default that turns off with the Pings, which needs the route to tell a value
        the program set from the default.
      - The interceptors' `on_finish` runs for a call that ends with no `S`, once, and only
        when their `on_call` ran. The idle timeout gives it `unavailable`, the code that a
        client reads for a close with 1011 and no `S` ("Connection Closure"). The client's
        Close frame, and colibri's `on_finished` while the tunnel is open, give it `canceled`
        ("End of Stream and Cancellation": the call is canceled). A connection that failed at
        a rule of RFC 6455 or RFC 7692 gives it the code of the `S` that the route sends for
        the same fault when it finds it itself: `resource_exhausted` for a message past the
        limit, and `internal` for each other fault. The protocol names no such call, and the
        owner ruled this case on 2026-12-20. Nothing goes on the wire: the outcome that `on_finish` returns,
        and each trailer that it adds, are dropped. A function handler's interceptors run with
        its whole request, at the client's `C`, so they see no call that ends before it.
      - Beaten: no `on_finish` for such a call, which an interceptor that counts calls or
        records spans missed. Beaten: `unavailable` for a client that leaves, which names the
        server's side for the client's choice. Beaten: `on_finish` at colibri's `on_finished`
        alone, which runs it late for a Close frame, and only after the close wait for a
        connection that failed.
      - What it costs: `on_finish` runs where the call has no response to change, so an
        interceptor that turns an outcome into an error changes nothing there. The POST route
        runs no `on_finish` for a client that goes away in the middle of a stream, so the two
        routes differ there. The owner ruled on 2026-12-20 that the POST route matches, in a
        step of its own.
    - Amended on 2026-12-20, on the owner's rulings (design §8 step 77): the POST route runs the
      interceptors' `on_finish` once for a call whose `on_call` ran and whose request ended
      before the route ended the call. colibri's error handler answered an error of the route,
      the client went away or reset its stream, or a timeout of colibri ended the request.
      colibri calls a struct route's `on_finished` at each request's end, with its
      `server.Result` (colibri decision 126), and a POST route of a type handler declares it.
      Nothing goes on the wire, as over WebSocket. A call that the route ended, `on_call`'s
      refusal included, runs no second `on_finish`. The call keeps a stage, `call.Stage`, which
      the interceptors' hooks set, and the route reads it.
      - The owner ruled on 2026-12-20 that `on_finish` reads the result. `sent`, a response
        that is whole with no end of the call that the route wrote (colibri decision 103),
        gives `internal`: colibri's error handler answered in place of the route. A `timeout`
        (colibri decision 110) gives `deadline_exceeded`. `peer_reset`, `closed`, `refused` and
        `program` (colibri decision 119) give `canceled`. colibri's deadlines are rules of HTTP,
        and none is the call's own deadline, which the program keeps (decision 3).
      - A function handler's route declares no `on_finished`: its call runs from `on_call` to
        `on_finish` in one callback. A transcoded route serves unary function handlers alone,
        so it declares none either.
      - The WebSocket route keeps `canceled` at colibri's `on_finished`, as the owner ruled for
        step 75. The two routes give the same code for `peer_reset`, `closed` and `program`. A
        tunnel's response ends only once the call ended, so it sees no `sent`. A send deadline
        or a drain deadline of colibri on a tunnel (colibri decision 191) gives `canceled` there,
        and `deadline_exceeded` on a POST stream.
      - Beaten: `canceled` for every result, step 77's first form, which hides an error of the
        route and a deadline of colibri. Beaten: `unavailable` for a request that colibri
        cancelled, which names the server's side for the client's choice. Beaten: `on_finished`
        on every POST route, which adds a callback to each unary call for a call that cannot be
        left open.
      - What it costs: three stores and a load for each call, in the interceptors' hooks, and
        one switch on the result at a request's end.
    - Amended on 2026-12-20, on the owner's rulings (design §8 step 78):
      - The WebSocket route runs the interceptors' `on_call` at the client's `M`, for a function
        handler too. The effective headers are what interceptors see and what authentication
        MUST inspect ("Request Metadata and Allow List"). A refusal ends the stream in band:
        the server's `M`, `S` with the refusal, and a Close frame with 1000 ("Handshake
        Failures and In-Band Rejections"). The owner ruled on 2026-12-20 to keep that path: the
        server's `M` holds the headers that `on_call` added, such as a challenge. A function
        handler still takes its whole request at `C`, where its interceptors' `on_message` run.
        So a function handler's call that closes before `C` runs `on_finish` with `canceled`,
        as a type handler's does. Beaten: `on_call` at `C`, which takes a whole request into
        the route's storage before the interceptors judge its token.
      - A call whose `on_call` set a time limit (decision 35 as amended on 2026-12-20) ends
        there as at its deadline: `M` if it did not leave, `S` with the interceptor's error,
        and a Close frame with 1000. The route's one timer counts the limit beside the
        deadline, the Pings and the idle timeout. A deadline that passes at the same instant
        ends the call first, with `deadline_exceeded`. The limit counts from the `M` message,
        so the route sets its timer again there.
      - A POST stream whose `on_call` set a time limit ends there through the request's one
        timer: the route of a type handler declares colibri's `on_timer`. The stream ends with
        the interceptor's error in Connect's end-of-stream message, in gRPC's trailers, or in
        gRPC-Web's trailers frame. A call that ended first ignores the timer, its end that
        waits for room included.
      - Beaten: a time limit that the route reads from a token itself, which ties the route to
        OpenID Connect. Beaten: a limit on the WebSocket route alone, which leaves a POST stream
        open past its token.
      - What it costs: over WebSocket, the timer that ran before `M` is not counted, so the
        deadline, the Pings and the idle check pass late by that part, about a round trip after
        the 101. The owner ruled on 2026-12-20 to keep it. Beaten: a limit counted from the
        running timer, which ends the call early by the same part.
    - Amended on 2026-12-27, on the owner's request: a bidirectional stream's handler with `next`
      runs over WebSocket too, so its server can send at any time (design §8 step 86).
      - The route asks `next` at the end of each callback that gives it octets of the tunnel, when
        the response memory has space, at its timer, and at the program's `wake` (decision 33 as
        amended on 2026-12-27). It never asks before the interceptors let the call in at the
        client's `M`.
      - The route asks for a message only when no frame and no message waits for space, because a
        message that waits keeps the reply's storage.
      - After the client's `C`, `on_end` runs once. An error that it returns ends the call. Without
        one, the call stays open until `next` answers `.end` or `.failure`, or until a time limit of
        the tunnel passes. `deadline_ns` bounds the wait, so the route's `wait_ns_max` does not
        apply.
      - A frame that waited for space and then left counts as activity for the idle timeout, for
        each handler. colibri reads nothing of a tunnel whose response waits (colibri decision 196),
        so without this rule a stream that always has a message would end at `idle_ns`, although its client
        reads. What it does not solve: while such a stream waits, the client's `C`, Close frame, and Pings
        wait too.
      - Beaten: `pull.zig` for both routes. It writes envelopes and trailers into the response
        memory, and a tunnel writes frames that share one buffer with Pongs and the Close frame.

61. **A client call over WebSocket
: a call type of its own, driven as a streamed `ClientCall`
    is.** colibri's pool asks the upgrade for a request that sets `websocket`, while its
    protocols are h11 alone, and gives the octets after the 101 as the request's body and the
    response's body (colibri's decision 191, design §8 step 124 there). Design §8 step 69
    builds the client of decision 59's rules over it.
    - `connect_colibri.ClientWebSocketCall(method, options)` is one call of a client-streaming
      or a bidirectional method. A unary or a server-streaming method does not compile, since
      the protocol keeps those on HTTP. The program drives it as it drives a streamed
      `ClientCall`: `init`, `start`, then colibri's `headers`, `body` and `body_taken` events to
      `on_headers`, `on_body` and `on_body_taken`, the `Sender` for each message, `reader.next`
      for each answer, and `read` after the `finished` event. The interceptors of a
      `ClientCall` run, `on_request` on the handshake's target and the headers of the `M`
      message, and `on_response` once, at the server's `M` message.
    - The handshake carries the version, the key and one subprotocol, and no application
      header. The request's headers, with those the interceptors add, leave in the `M` message
      at the 101. `send` and `close_send` before the `headers` event return `TunnelNotOpen`,
      as colibri refuses a piece before the 101.
    - `ClientWebSocketRandom` is the program's random source. The call takes the nonce of its
      handshake and the masking key of each frame from it (RFC 6455 §4.1 and §5.3), since
      `src/` reads no random source (non-negotiable 4). The program gives a cryptographically
      secure one (RFC 6455 §10.3).
    - `ClientWebSocketBuffers` names the call's memory. The request buffer holds the frames
      that wait for the pool, and a message longer than it leaves as fragments. The response
      buffer holds each `B` message and the `S` message as an envelope, so the reader of a
      streamed `ClientCall` reads them, with the `S` message as Connect's end-stream message.
      The call copies each piece of the tunnel and gives it back to the pool at once, but for a
      piece that waits for room (the amendment of 2026-12-20 below).
    - One limit bounds the `M`, `B` and `S` messages that the call reads: the length of the
      reader's message scratch. The marker does not count. A longer message fails the call
      with `resource_exhausted`, and the client closes with 1009.
    - A `B` message is decoded as it arrives, and once more when the program reads it. So a
      message that does not decode closes with 3102 at once, as the protocol asks, and the
      reader gives the messages before it first.
    - The client closes with 1000 at the server's `S` message, and reads nothing after it. The
      protocol lets a client send only a Close frame after `S`, and its conformance suite waits
      for that frame. A message of the client's that waits is dropped.
    - A Close frame of the client's ends the request body, and colibri then closes the
      connection. The client does not wait for the server's Close frame (RFC 6455 §7.1.1 says
      it SHOULD). The call's outcome is decided before each Close frame that it sends.
    - A failure is the call's outcome, and `read` gives it after each message that arrived
      whole. `connect.client.Response` gains the field `end_failure` for it: what a body that
      ends with no end of its stream fails with.
    - `cancel(failure)` ends a call that runs: the Close frame with 1000 leaves, and `failure`
      is the outcome, `canceled` or `deadline_exceeded`. The call reads no clock, so the
      program's timer keeps the deadline. The handshake's query still carries
      `connect-timeout-ms` for the server.
    - The call offers no permessage-deflate. A 101 that accepts an extension fails the call
      with `internal` and a Close frame with 3102, whose reason names it. The amendment of
      2026-12-20 below adds an option that offers it.
    - Beaten: a mode of `ClientCall`, which would add a tunnel's state and a branch for it to
      each call over HTTP. Beaten: a random source inside the call, which non-negotiable 4
      refuses. Beaten: the `M` message with the handshake, which colibri refuses before the
      101. Beaten: a second reader for WebSocket messages, where the envelope reader holds
      each rule of a response's messages already. Beaten: reading on after `S` until the
      server's Close frame, which was built first and which the conformance suite's cases
      failed.
    - What it costs: each call holds 4,096 octets of the tunnel's input, beside its buffers.
      Each octet of a message is copied twice, from the pool's piece to the input and from
      there to the response buffer, and each `B` message is decoded twice. The pool of a
      WebSocket call speaks h11 alone, so a program that also calls over h2 or h3 keeps a
      second pool. A connection carries one call, and no pool keeps it for the next.
    - Amended on 2026-12-20, on the owner's request: a message waits for room in the response
      buffer (design §8 step 73).
      - A message that the buffer holds, but not in the room that the program's unread
        messages leave, waits. The call holds the pool's piece that carries it and does not
        give it back, so colibri reads no more of the connection. The server's writes then
        wait on TCP's flow control.
      - The octets that colibri's connection gave stay at the start of the call's input, and
        the rest of the piece stays in the pool's piece, which the pool does not write while
        the call holds it.
      - The program calls `on_read` once it read with `reader.next`. The call takes the octets
        once they fit, gives the piece back, and returns true, and the program reads again. A
        call that holds no piece returns false. `cancel` gives a held piece back.
      - A message longer than the whole buffer fails the call with `resource_exhausted` and
        1009, as before, since no read makes room for it.
      - What it costs: a program that never reads waits until its own deadline cancels the
        call, where the call failed before. A call that waits reads no Ping and no Close frame
        of the server's until the program read. A message that `reader.next` returned is valid
        until the next `on_body` or `on_read`, since `on_read` moves the unread messages to the
        buffer's start.
      - Beaten: a failure at the first message that does not fit, which ends a call whose
        program reads a moment late. Beaten: a copy of the waiting octets into storage of the
        call's own, which the held piece makes needless. Beaten: a take of the part of a
        frame's octets that fits, which gives the program no message sooner.
    - Amended on 2026-12-20, on the owner's request: a Ping of the client's and an idle timeout
      (design §8 step 73).
      - `ClientWebSocketOptions` names both, and `init` takes it after
        `connect.client.Options`. A call with neither asks for no timer. The owner ruled
        their defaults later the same day, below.
      - The call reads no clock. It asks for one timer, as a route of colibri does (colibri
        decision 192): `timer_ns` names the span after which it wants `on_timer`, and the call
        adds up the spans that passed. The program arms its own timer with each span.
      - At each interval the call writes a masked Ping with no payload, since the protocol
        forbids application data in one. A Ping that the request buffer has no room for
        waits, and may leave between the fragments of a message (RFC 6455 §5.4).
      - The call counts the server's silence in whole spans: a span in which an octet of the
        server's arrived counts none. A span is at most the timeout over
        `constants.websocket_idle_spans`, 4, rounded up, and the last span of a silence ends at
        the timeout. So a server that sends nothing fails the call with `unavailable` and a
        Close frame with 3102 at most a quarter of the timeout late, beside the program's own
        lateness in calling `on_timer`, and never early. A call that waits for room reads
        nothing, and counts no silence.
      - The protocol counts frames, and the call counts octets. So a frame whose octets arrive
        over a longer time than the timeout keeps the call alive.
      - What it costs: a program that sets either option keeps a timer for each call, which
        fires up to four times in each timeout. Each Ping takes 6 octets of the request
        buffer.
      - Beaten: a clock read in the call, which non-negotiable 4 refuses. Beaten: an instant
        that the program passes with each event, which each event of the pool would then
        carry. Beaten: one span of the whole timeout, which fails up to twice the timeout
        after the server's last octet.
    - Amended on 2026-12-20, by the owner's ruling: the client takes a route's defaults (design
      §8 step 76). `ping_interval_ns` is 30 seconds and `idle_ns` 90 seconds by default, the
      constants a route reads, so both ends of a connection behave alike. A server that goes
      silent fails the call with `unavailable` and 3102 after 90 to 113 seconds.
      - A program that arms no timer gets neither, since the call reads no clock. A program
        sets either to null to turn it off.
      - Beaten: both off, which leaves a call to a silent server waiting for the program's
        own deadline. Beaten: the idle timeout alone, which keeps the connection with no
        Pings through an intermediary that closes idle connections.
    - Amended on 2026-12-20, on the owner's request: permessage-deflate (design §8 step 73).
      - `ClientWebSocketOptions.deflate` gives the call the program's pool of decoders and its
        encoder, the types a route takes: `WebSocket.Deflate` and `WebSocket.Encoder`. It is
        null by default, since the program places that memory. A call without it keeps the
        rule above.
      - With it, the handshake offers `permessage-deflate; client_no_context_takeover;
        server_no_context_takeover`, colibri's `websocket.deflate.offer`. colibri's
        `read_response` reads the 101. The call also requires `client_no_context_takeover`,
        which colibri's reader does not. A 101 that lacks either parameter, names one that is
        not defined, or accepts the extension twice fails the call with `internal` and a Close
        frame with 3102, whose reason names both parameters. One that accepts another
        extension fails the same way, and its reason names the offer. A 101 that accepts no
        extension runs the call with no compression.
      - The connection inflates each compressed message into the response buffer, where a
        plain message goes. A compressed message waits for room as a plain one does, but it
        needs one octet of room past its end, since the decoder ends the message in that room.
        So a compressed message that fills the whole buffer fails with `resource_exhausted`
        and 1009, where a plain one passes. colibri's `message_len_max` bounds the inflated
        octets. A message that finds no decoder free fails the call with
        `resource_exhausted`.
      - A `B` message of `constants.websocket_compress_len_min` octets or more leaves
        compressed while no other message holds the encoder, as a route's does, and gives the
        encoder back at its last frame. A call that closes gives the encoder back at once. The
        connection gives the decoder of a cut message back once the call's Close frame left,
        or once the exchange ended (colibri's `transport_closed`).
      - The request buffer holds the call's longest Close frame, since a control frame leaves
        whole, and `init` asserts it. The reason that names both parameters makes that frame
        90 octets.
      - What it costs: the program places a decoder pool and an encoder of about 163 KiB,
        which the calls of a loop may share. A compressed message needs one octet of the
        response buffer more than a plain one.
      - Not built: a bound on the compressed octets of one message, which the protocol asks
        of a receiver that enforces a limit. colibri bounds the inflated octets alone. The
        owner ruled on 2026-12-20 that a compressed message may hold no more octets than
        `message_len_max`, with no margin, on a route and on a client alike. colibri's
        `websocket` module skips that check for a compressed frame, so the bound goes there,
        and both ends take it with a colibri release that holds it.
      - Beaten: compression of the `M` message, which carries a few headers. Beaten: a
        message that waits for the encoder, which would delay it behind another call's
        message. Beaten: colibri's reader alone, which takes a 101 without
        `client_no_context_takeover`, where the protocol asks a client to fail it.

## Validation

47. **protovalidate's rules are checked in a module of their own, `protovalidate`, from tables
    the plugin writes.** Ruled by the owner on 2026-11-21. A server that checks each request
    against the rules of its schema is common, so the library holds the check:
    [protovalidate](https://github.com/bufbuild/protovalidate) v1.2.2's
    `(buf.validate.message)`, `(buf.validate.oneof)`, and `(buf.validate.field)` options.
    - It lives in this repository. The rules are read from the plugin's request, and the check
      reads a generated message's fields, which no public contract describes. A second
      repository needs a second plugin that copies this one's names, index, and features.
    - `protovalidate` imports `protobuf` and the generated code of `validate.proto`, and no
      `connect` module. A program with no RPC validates a message. The owner expects `protobuf`
      to move to stdx one day, and a module that names no `connect` can move with it.
    - No rule is read at run time. The plugin writes a message's rules as a table,
      `pub const protovalidate: validate.Rules`, beside its `protobuf` descriptor. `validate`
      reads the table at comptime, as `encode` reads the descriptor, so a rule that a field
      lacks costs no instruction.
    - A CEL expression compiles at comptime too, in the module. Amended by the owner on
      2026-11-21: the plugin was to write each expression as a Zig function. The table already
      holds each rule's expression as text. The module parses the text at comptime, gives each
      part a type from the message's descriptor, and unfolds it into plain code, as it does for
      a standard rule (design §8 step 34).
      - A generated file stays data, which the lint of decision 17 reads as it is. A function
        that the plugin wrote would need a name for each number of its expression, and a split
        at cognitive complexity 15.
      - A table written by hand takes CEL rules as a generated one does.
      - An expression that does not parse, that names a field its message lacks, or that calls
        a function with the wrong types stops the build through `rules_error`, as a rule that
        does not fit its field does. `dyn` moves such an error to run time, as CEL states it.
      - An expression that fails at run time, such as a division by zero, ends `validate` with
        `Unevaluable`. The message is not valid and not refused: the rule gave no verdict.
      - The module compiles the CEL it has a use for, and grows by use. A function or a macro
        it does not hold stops the build with a message that names it. `map` and `filter` build
        a list, which needs room the module does not have, so they stop the build too. The
        amendment of 2026-11-22 below gives them a list that is computed as it is read.
      - A list and a map are views of a repeated field, read one element at a time and never
        copied. One expression reads at most `cel_steps_max` elements, the pairs of
        `compared_items_max`, so a macro inside a macro has a bound whatever a message holds.
        Past it `validate` ends with `TooManyItems`.
      - `&&`, `||`, `all`, and `exists` absorb a side or an element that fails when another one
        decides the result, as CEL states them.
      - The grammar is written once, over a builder (`cel_grammar.zig`). The compiler runs it
        with a builder that makes the tree in its own memory, and a test runs the same code
        at run time with a builder that writes into storage it passes. So Zig's fuzzer and
        the vectors of a Lean model check the code that reads a schema's rules. Beaten: a
        second reader for the tests, which a test would check in place of the first.
      - The reader follows the CEL language definition's lexis: a string of three quotes, a
        bytes literal's `b` before its `r`, `0x` in lower case, no line end in a string of
        single quotes, the reserved words, a keyword as no field's name, a comma after a
        list literal's last element, and a number's sign as part of its literal. It reads no
        message literal and no name that starts with ".". It reads a map literal since the
        amendment of 2026-11-22 below.
      - Where the definition gives a text two readings, the reader takes cel-go's, which
        protovalidate's libraries run. One "-" before a number is the number's sign, which a
        member starts with: "-2.5.isInf()" asks -2.5. A run of two or more is a run of
        negations of a number with no sign. Beaten: the last "-" of a run as the sign, which
        read "--9223372036854775808" where cel-go refuses it.
      - An expression has the verdict protovalidate-go gives it. `tools/cel_differential_check.sh`
        writes random rules and random messages, and compares this module's verdicts with
        protovalidate-go's: valid, invalid with the violation's message, a failure as the
        expression runs, and a rule that does not compile. Its first runs found six
        differences, and each follows cel-go now:
        - `==`, `!=`, and `in` take two values of one type: `1 == 1u` stops the build. An
          order takes two numbers of any types, as protovalidate's CEL does.
        - Behind `dyn`, `==`, `!=`, and `in` take any two values and compare them as they
          run: two values of unlike types are not equal, and two numbers compare by value.
        - A conversion of a literal that fails, such as `int('x')` and `bool('k')`, stops
          the build: cel-go computes such a conversion once, before the expression runs.
        - `uint` takes no double below zero, and `int` no double at or below the least int.
        - A duration literal holds an int64 of nanoseconds at most.
        - A macro reads a list literal, and the compiler reads a signed `duration('-3s')`.
          Both stopped the build with a compiler error before.
        Beaten: the conformance suite alone, whose cases hold few expressions and found none
        of the six. One difference stays: behind `dyn` this module compiles some expressions
        that cel-go's checker refuses, since it marks a part as dynamic where cel-go gives
        the part a type.
      - The tree holds the CEL language definition as cel-spec published it, in
        `docs/specs/cel/langdef.md`, and each CEL rule in the code cites its section.
        `docs/specs/README.md` lists where the definition is silent or gives two readings and
        the module follows cel-go. Beaten: a link to the definition, which changes under the
        code that cites it.
      - A Lean model in `spec/lean/` states the lexis and the grammar a second time, from the
        language definition and production by production, where the Zig reads every level of
        operators in one loop. Its vectors are replayed against the Zig grammar. The model
        proves no theorem yet (spec/README.md).
      - A schema of thousands of rules compiles in time that grows with them: about 7.5 ms
        for a rule. The compiler runs comptime code as an interpreter, so the module counts
        its steps (docs/performance.md, "The compiler's time"). An enum names each operator,
        each keyword, and each function once, and an enum that the compiler builds once for a
        message finds a field by its name. The typing of an expression is a constant's
        value, so the compiler computes it once. Tests hold the reading and the typing to a
        count of branches, and `tools/compile_time_check.sh` holds the whole build to a
        baseline. Not built: a plugin that writes each expression's tree beside its text,
        which would end the 4 ms the compiler takes to read the text. It changes what the
        table holds, so it waits for the owner's word.
      - The compiler reads each token once, keeps one tree for each expression's text, and
        finds a field's entry by a search of a descriptor whose numbers rise. The plugin
        raises the compiler's branch quota in a table whose literal makes more than 500
        calls, since Zig counts each call of a declaration's value against a quota of 1000.
      - The plugin still reads the predefined rules of an extension, since only its request
        holds an extension's descriptor. It writes each one's value into the table.
        - A rule message's generated type does not know an extension, so the extension's
          records lie among the message's unknown fields (decision 24). The plugin finds each
          record's extension in its request, by the rule message's name and the record's
          number, and reads the values through a `Repeated` view of that span.
        - The protobuf module gives no list of the numbers in a span. The plugin walks the
          span's tags itself, in `rules_predefined.zig`, and reads no value there. Beaten: a
          public name for the module's wire reader, for one caller, which waits for the
          owner's word.
        - A value is a scalar, a wrapper of wrappers.proto, which CEL reads as its scalar, or
          a list of them. Any other value, such as a Duration, marks the table unsupported,
          and the build stops with a message that names the extension.
        - An extension with no `(buf.validate.predefined).cel` states no rule, and the plugin
          passes over it. A field that neither the plugin's validate.proto nor an extension
          of the request states marks the table unsupported, so a rule of a later
          validate.proto never goes unchecked.
    - The table holds the generated types of `validate.proto` itself, such as
      `buf.validate.FieldRules`. The plugin reads each option with that type, and writes it as
      a Zig literal from the type's own descriptor, so the plugin names no rule. A violation's
      rule path takes each rule's number, name, and type from the generated descriptor.
    - The package exports that generated code as the module `buf_validate_validate`, the name
      the plugin gives `buf/validate/validate.proto`, and `google_protobuf_descriptor`, which
      it imports. A program's generated code that names `buf.validate.Violations` imports the
      same module, so one `Violation` type exists in a build.
    - A rule fails closed. A rule that the library has no check for, or that does not fit its
      field, stops the build with a message that names it. `rules_error` gives that message as
      a value, for a program that must report it at run time, as the conformance executor
      does.
    - Each number above 1 of a rule is a constant of the message's `RuleNumber`, named for its
      field and its rule, as decision 17 asks of every number in generated code.
    - A message with no rule, in itself or in a message it holds, keeps the code it had. Its
      file imports no `protovalidate`.
    - `validate` writes each violation into a `Report` over storage the caller passes: the
      field's path, the rule's path, the rule's id, and a message, as `buf.validate.Violation`
      holds them. A full report ends the walk and says so. A standard rule's message is a
      comptime string.
    - The module holds no set, so it compares the elements of a `unique` list, and the keys of
      a map, pair by pair, up to `compared_items_max` of them. A longer `unique` list fails with
      `TooManyItems`. A map is read as a program reads it with `map_get`: the last entry of a
      key is the map's. A longer map is read entry by entry, which checks more than the map
      holds and never less, and is refused where `min_pairs` would count a key twice.
    - A rule that reads the time takes it from `Options.now` (decision 3). A message whose
      rules need the time fails with `TimeMissing` when the caller passed none.
    - A server checks each request message in an interceptor's `on_message` hook, which runs
      once the message is decoded and before the handler (design §8 step 33, which amends
      decisions 19 and 36). `protovalidate.Interceptor` refuses a message with
      `invalid_argument` and a `buf.validate.Violations` detail. It takes the `connect` module
      as a parameter, as a generated `Routes` takes its transport (decision 2).
      - The hook takes the message's type as a comptime parameter. A message with no rule
        then costs no instruction, and one interceptor serves every method of a route table.
      - An error's message and details must last until the reply is written, after the hook
        returns. The call's values hold them (decision 35), in a field `protovalidate` of the
        type `protovalidate.InterceptorStorage(connect, options)`, as `oidc` keeps its claims.
        The room holds the report's storage too, so no message costs a fill of the stack.
      - The error's message names the first violation's field and what it broke, and the
        count of the others. A detail that does not fit its room holds the first violations
        that do.
      - A rule that reads the time takes it from a field `protovalidate_now` of the program's
        `App`, which the program writes from its clock. With no such field the call fails
        with `internal`: the rule cannot be checked, so the message is not passed on.
      - A function handler of a client or bidirectional stream reads its messages through
        `RequestStream(T).next`, which names no `App`. The stream holds the hook as a function
        pointer with the `App` behind an untyped pointer: one indirect call for each message,
        and only when an interceptor declares `on_message`. Beaten: an `App` type parameter on
        `RequestStream`, which changes every such handler's signature.
    - `pattern` and CEL's `matches` take RE2's syntax, on stdx's `regex` module, which the
      owner chose on 2026-11-21. Amended the same day for design §8 step 35:
      - The compiler reads each pattern into a program once. A pattern that stdx refuses is a
        problem of the rules, which `rules_error` reports.
      - The pattern of CEL's `matches` is a string literal, for the same reason. cel-go reads a
        pattern each time the expression runs, so it takes a pattern from a field too. No rule
        of protovalidate's suite does that.
      - `bytes.pattern` of octets that are not UTF-8 fails as it runs, as `string(this)` fails
        in validate.proto's expression.
      - Each search runs stdx's `Searcher` in memory on the stack, with a DFA cache of
        `pattern_cache_words`. The library keeps no memory between calls, so each search
        builds its DFA's states again. Amended on 2026-11-22, ruled by the owner: each thread
        keeps one searcher for each pattern, made ready at its first check, in `threadlocal`
        memory of a size the build knows. Its DFA states depend on the pattern alone, so a
        check gives the answer a fresh searcher would, and no two threads write one. A
        pattern's memory is about 8 to 14 KiB a thread, and the email pattern's 73 KiB. It is
        zero storage the binary does not hold. The medium message's checks took 64% fewer
        instructions. Beaten: a fresh searcher for each check, 1 to 3 µs each, and a cache the
        caller passes to `validate`, which every program would size for each pattern.
      - A search takes the CPU features the program passes. Amended on 2026-11-22, ruled by the
        owner:
        - `Options.cpu_features` holds stdx's `codec.Features`, of the stdx that `regex` comes
          from. The module names no type of its own for it: the program depends on stdx at the
          commit that `build.zig.zon` pins as `stdx_regex`, with connect-zig's options, so its
          `codec` is the module that `protovalidate` imports, as colibri's decision 162 has a
          program name chapulin. The field has no default, as stdx's
          `SearcherOptions.features` and colibri's `tls.Cpu` have none. A program calls
          `codec.Features.detect()` once as it starts.
        - `Interceptor` reads the features from the App's field `cpu_features`, one field that
          each module of the program reads. An App with no such field stops the build.
        - A kept searcher is made ready again when a check passes other features, so each check
          searches with its caller's. Each check compares 12 octets to know. One pattern's text
          has one searcher on a thread, wherever a rule or an expression names it.
        - Beaten: the build target's features inside the library, as the module's codecs of
          stdx 0.1.2 take them, which never reach AVX2 in a program built for the baseline CPU;
          a probe in the library, which colibri and stdx leave to the program; a default; a
          name of the module's own for stdx's type, which the owner refused, since the program
          detects with stdx and holds stdx's type; a field of the App for each module; and the
          features of a thread's first check kept for each later check, which would search with
          features its caller did not pass.
      - stdx's `regex` came in a release that colibri does not pin yet. So `build.zig.zon`
        pins that commit a second time, as `stdx_regex`, and takes `regex` alone from it. A
        second copy of stdx's `json` would export the same kernel symbols twice, and `regex`
        exports none. The two pins become one when colibri moves to a stdx that holds
        `regex`.
      - Amended on 2026-11-24: the two pins are one. colibri at e5dd6ba pins stdx at 1df5f9f,
        which holds `regex`, and `stdx_regex` goes. `Options.cpu_features` holds stdx's
        `platform.CpuFeatures`, which stdx's decision 40 as amended that day moved from
        `codec`, and the codecs take the same value (decision 10 as amended).
      - Beaten: one pin moved to the new stdx, whose `json` and colibri's would collide at
        the link; waiting for a colibri release; and a matcher alone, which costs less on a
        text of under about 18 octets and about 375 instructions an octet past it.
    - CEL's `format` follows the CEL strings extension (`docs/specs/cel/strings.md`). Amended
      on 2026-11-22:
      - The text is a string literal and the list a list literal, so the compiler reads the
        text once and types each value alone. The values may differ in type.
      - It reads `%s`, `%d`, `%x`, and `%X`, which protovalidate's schemas use. `%f`, `%e`, `%o`,
        `%b`, and a precision stop the build.
      - The run writes the text into the free part of the report's storage, and the violation
        keeps it at the storage's end. A text with no room ends `validate` as a full report
        does. So the library holds no buffer of its own.
      - Beaten: a buffer on the stack for each rule, which bounds a message by a constant and
        costs a fill on each call; and a public scratch passed to `validate`, which every
        program would size.
    - CEL's `filter(x, p)`, `map(x, t)`, and `map(x, p, t)` give a lazy list. Amended on
      2026-11-22:
      - The list holds its source and the values of the expression's names. Each read of an
        element takes the source's next element, or a map's next key, and runs the predicate and
        the transform on it. So the list needs no room, and its length has no bound but the
        expression's count of steps.
      - `size`, `in`, an index, and the macros read it as any other list. Each read runs the
        expressions again, so a rule that reads one list twice computes it twice.
      - A key that two entries of a map hold is read once. A failure of the predicate or the
        transform fails the read, as it fails the macro in CEL.
      - `map(x, t)` of a list literal or of a predefined rule's list keeps the array it gave
        before, whose length the compiler knows.
      - Beaten: a list in the free part of the report's storage, which copies each element and
        bounds the list by the room; and a buffer on the stack, which bounds it by a constant.
    - CEL's `+` of two strings or two bytes values, and `string` of a number or a bool, write
      their text where `format` writes its own. Amended on 2026-11-22:
      - A part whose value holds no text gives back what it wrote once its value is known. A
        reader of a list that writes its elements, such as `map(x, string(x))`, gives back each
        element's text once it is done with the element. So the room bounds the text that one
        part of an expression holds at a time, and not the text of a whole run.
      - `+` of two lists joins them as they are read, as `filter` and `map` give a list.
      - Beaten: a rope of the two sides, which every function of strings would read as one;
        and the room given back only when the rule ends, which a macro over a long list fills.
    - CEL's timestamps and durations follow cel-go: `timestamp(string)` reads RFC 3339 as Go
      does, arithmetic fails where cel-go's checked arithmetic fails, and the `get` functions
      take a zone. Amended on 2026-11-22:
      - A zone is `UTC` or a fixed offset. A zone's name needs the IANA time zone database,
        which the library does not hold. A literal name stops the build, and a name read from
        a field fails the expression.
      - `string` of a timestamp writes UTC, as a `google.protobuf.Timestamp` holds no zone.
      - Beaten: the database compiled into the library, some 400 KB that each program would
        carry and that would age with each release of the database; and the database read from
        the system, which is I/O.
    - cel-spec's conformance suite runs against the code that a rule's expression compiles into.
      Amended on 2026-11-22:
      - `tools/cel_conformance_check.sh` reads the suite of cel-spec v0.25.3, the release of
        `docs/specs/cel`, and runs each test that declares no variables and builds no message:
        1,819 of 2,504. A rule's names are its own, so the check declares none.
      - 1,045 pass. 742 differ for a reason that `tools/cel_conformance/known.txt` gives: an
        extension that protovalidate's CEL environment does not turn on, a function of the
        strings extension other than `format`, and parts of the language the module does not
        build: a map literal, a message literal, an empty list literal, a list of two types,
        and `==` of two lists. 29 turn the type check off, which a rule always has.
      - The same day the owner asked for the largest of those parts: map literals, `[]`, and
        `==` of two lists. The module builds them, `==` of two maps too, and 1,142 pass.
      - The owner then asked for a list or a map literal of two element types, such as
        `[1, 'a']`, which cel-go types `list(dyn)`. The compiler knows each element's type, so
        such a literal is a Zig tuple (`cel_mixed.zig`). Its size, `in`, `==`, `type`, `%s` of
        `format`, an index the build knows, and `all`, `exists`, and `exists_one` unfold for
        each element, and a macro reads its variable as behind `dyn`. An index the build does
        not know, and `filter` and `map` of such a literal, give no one type, and stop the
        build. 1,174 pass. Beaten: a union of CEL's types for each element, whose every read
        is a switch at run time, where the build knows each element's type.
      - Its first run found four differences, and each follows cel-go now: a double compares
        with an integer as the integer made a double; a side of `&&` or `||` behind `dyn` that
        holds no bool fails and is absorbed; a list takes a uint and a whole double as its
        index behind `dyn`; and `%s` of `format` writes a timestamp, a duration, and a type. A
        function that no library declares stops the build behind `dyn` too, and `%%` writes
        one `%`.
      - Beaten: the suite's tests with variables, which a runner would declare one by one, and
        a differential check alone, whose generator writes only what it was taught.
    - protovalidate's conformance harness v1.2.2 runs against `zig build
      protovalidate-executor`. The harness sends each case as an Any beside a
      `FileDescriptorSet`. The library has no dynamic message, so the executor holds the
      suite's generated messages and finds a case's type by its URL, as decision 21 does.

    Beaten: a repository of its own, for the reasons above; a CEL interpreter at run time, as
    every other protovalidate library has, which needs an allocator and messages read through
    reflection (decisions 4 and 6); a Zig function that the plugin writes for each CEL
    expression, which puts a CEL compiler in the plugin and code in each generated file; rule tables written by hand in the library, a second copy
    of `validate.proto`'s shape with each rule's number typed in; the rules as encoded octets
    that `validate` decodes at comptime, which no reader can check against the schema; and a
    check function that the plugin writes for each message, which passes cognitive complexity
    15 at a message of many rules (decision 17).

## Tooling

15. **pepegrillo is lazy.** `build.zig` requests it only when `b.pkg_hash.len == 0`, so a project
    that depends on connect-zig never fetches it, as in colibri (colibri decision 36).

16. **CI downloads Zig 0.16.0 and buf 1.74.0 pinned by SHA-256**, and every check a person runs
    is one `zig build` step or one script of `tools/`, as in colibri's workflow (colibri decision
    47). `bench-compare` runs a second time on GitHub's arm64 runner, with Zig and buf pinned
    for that machine too. The owner asked on 2026-11-14 for an arm64 chart in the README, and
    a chart's numbers come from one CI job (decision 30). The runner is the workflow's to name,
    so this one job joins the workflow file and no other check does.

38. **Google's protobuf conformance suite checks the runtime, in binary and in JSON.** Ruled by
    the owner on 2026-11-13 and 2026-11-14.
    - `tools/protobuf_conformance_check.sh` runs the suite's runner against
      `conformance/protobuf_testee.zig`, for the proto3, proto2, and edition 2023 test messages,
      with the recommended cases enforced. The program answers `skipped` for the text format,
      for JSPB, and for a JSON case that asks to ignore unknown members: connect-zig has none
      of the three.
    - The suite is that of protobuf v37.0's first release candidate, which the owner chose over
      v36.2, the latest stable release.
    - The runner comes prebuilt in the npm package `protobuf-conformance` 37.0.0-rc1, pinned by
      the SHA-512 of its tarball. One maintainer publishes it from `timostamm/protobuf-npm` as
      an unofficial package, and Buf's `protobuf-conformance` repository names it as the
      runner's home since v32.0. The owner kept it on 2026-11-14 with that known. It beat a
      build of the runner from protobuf's source in CI, which adds minutes to the job or a
      cache. The package holds a runner for x86-64 Linux and for macOS, so the check runs on
      the x86-64 runner.
    - The test protos are the package's own, copied to `conformance/proto`, and the check
      compares them with the package's at each run.
    - A case that fails on purpose, or that does not pass yet, is in
      `conformance/protobuf_known_failing.txt` under its reason. The runner fails when a listed
      case passes, so a fix removes its lines.
    - connect-zig reads no proto2 extension: an extension's field is an unknown field, which it
      keeps and writes back.
    - Why: connectrpc's suite tests the RPC protocols, and the coverage check compares with
      Go's runtime on this repository's own cases. Neither holds the encoding's corner cases.
      This suite's first run found a generated name that did not compile, a JSON decoder that
      did not compile for a message of 150 fields, and 113 failing cases.
    - Amended on 2026-11-17, ruled by the owner: JSON encode writes a map key once. A map read
      from binary may hold a key twice, and its last entry wins ("Maps", language guide). A JSON
      object holds each name once (RFC 8259 §4), and Go's protojson refuses a key twice. So
      `json_map.skipped` leaves out each entry whose key a later entry holds. A first pass sets
      a bit of a 1,024-bit filter for each key's fingerprint; only two keys on one bit start a
      second pass, which compares the keys. The check runs on a map of at most
      `json_map_entries_checked_max` entries, 256, and a larger map is written as received, so
      hostile input costs at most 32,640 comparisons a map. The 72 `DuplicateKey.JsonOutput`
      cases now pass. Medium's JSON encode, whose map holds 16 keys, took 1.89% more
      instructions under callgrind on arm64.
    - Beaten: a scratch buffer from the caller, which adds a public name and still needs a rule
      without one; and a comparison of every pair with no bound, which a map of 2 GiB makes
      take hours.

40. **The examples serve OpenTelemetry's trace export, and OpenTelemetry's Go SDK calls it.**
    Ruled by the owner on 2026-11-14.
    - `examples/otlp/proto/opentelemetry` holds the four files of opentelemetry-proto v1.11.1
      that trace export needs, as OpenTelemetry wrote them, under their Apache 2.0 license. The
      denied-words rule skips the folder, as it skips `conformance/proto`.
    - The project `examples/otlp` serves `opentelemetry.proto.collector.trace.v1.TraceService`,
      and `socket_server` serves it beside the other services (decision 41). `Export` keeps the
      encoding of each request, up to a named bound, and answers a request past the bound with
      `partial_success.rejected_spans`.
    - `otlpstore.v1.SpanStore/Received`, a method of this repository, answers with every request
      the service kept, as one `ExportTraceServiceRequest`. Two encodings of one message, one
      after the other, decode as one message whose repeated fields hold both.
    - `interop/otel` exports spans with OpenTelemetry's Go SDK v1.47.0 and its gRPC exporter,
      with gzip, over TLS under the test CA (decision 25). The SDK also records each span in
      memory. The program then calls `Received`, and compares each span field by field.
      `tools/interop_check.sh` runs it against the socket server, beside the calls of curl and buf
      curl to the other example services.
    - Why: the other clients call schemas of this repository. This schema and this client are
      the work of others, and many programs use them, so the check shows connect-zig serve a
      real API as its users would.
    - Beaten: gRPC health and reflection, since reflection needs a design for the plugin first;
      and ELIZA in the package check, which adds no client that others wrote.

43. **Line coverage comes from pepegrillo's tool under kcov, and the badge from a named CI run.**
    Ruled by the owner on 2026-11-14.
    - Zig 0.16 has no line coverage of its own for tests. pepegrillo's `coverage` tool, pinned at
      `580a9d1`, runs each library module's test binary under kcov 43, and prints each module's
      share of lines and a total. The owner chose that the tool live in pepegrillo, so each of
      the owner's Zig projects shares it.
    - `zig build line-coverage` builds each module's tests in Debug with LLVM, since Zig's own
      x86-64 backend writes an incomplete line table. `tools/line_coverage_check.sh` runs it on
      Linux: GitHub's Ubuntu 24.04 has no kcov package, so the check runs it in an ubuntu:26.04
      container, which packages kcov 43. `tools/ci.sh` holds it as the check `line-coverage`.
    - Zig compiles only the functions that code references, so the share is of the lines the
      tests compile, and a function no test references does not lower it.
    - The README's badge is a static shields.io badge. A commit takes its number from a named CI
      run of the check, as the README's charts take theirs. Beaten: Codecov, which needs an
      account and a token in the repository's secrets.
44. **A full-stack benchmark loads whole servers over TLS and h2, beside OpenTelemetry's
    Collector.**
    - The routed call (design §8 step 23) leaves out the socket, TLS, and HTTP/2.
      `tools/fullstack_check.sh` measures them. h2load sends OTLP's `TraceService/Export` over
      gRPC, TLS 1.3, and h2 to connect-zig's OTLP sink and to OpenTelemetry's Collector v0.165.0,
      which the script downloads pinned by SHA-256.
    - The Collector runs its OTLP receiver into its `nop` exporter, with no processor. The sink,
      `tools/otlp_sink`, decodes each export, counts its spans, and drops it. So each server reads
      and checks every octet, and keeps nothing. Beaten: a full Collector in Zig, which is a
      product of its own and not an example of a library.
    - colibri's `.private` server runs one loop on one thread. So each server runs alone on one
      core, the Collector with GOMAXPROCS=1, and h2load runs on two other cores (colibri decision
      33). The report gives each server's CPU time a call, which holds on any count of cores.
    - Go's runtime encodes the exports, through `tools/fullstack/otlp_request.py` and `buf
      convert`, so connect-zig encodes none of the octets it reads. One export holds 16 spans.
      The other holds 512, the largest batch an OpenTelemetry SDK exports by default.
    - Each round first sends one export through `buf curl`, which must answer with OTLP's full
      success, no span refused and no message: gRPC states a call's status in its trailers,
      which h2load does not read. After
      each round, each server's own count of spans must equal what it was sent, with none
      refused. Either failure fails the check. The times report and never gate, as
      `bench-compare`'s do.
    - TLS runs TLS_AES_128_GCM_SHA256, which every TLS 1.3 implementation has (RFC 8446 §9.1).
      The sink states its thread's timing mode, as colibri's test programs do, so it runs AES-GCM,
      as Go does.
    - h2load is the load generator, as in colibri's judge: a gRPC call is an HTTP/2 POST, so its
      body is fixed ahead of time. Beaten: ghz, which speaks gRPC alone, so it cannot send the
      Connect calls of issue 7. CI installs h2load from Ubuntu's `nghttp2-client` for this check
      alone, as it installs valgrind for `perf`.
    - A second part models production traffic: one gateway core for a fleet of 33,000 servers.
      Each server runs a Collector agent, which exports over OTLP/gRPC with gzip, the default of
      the Collector's otlp exporter, on one TLS connection. A gateway tier of 64 cores shares the
      connections, so one core holds 516 of them. 70% send exports of 16 spans, 25% exports of
      128, and 5% exports of 512. The spans carry the attributes of OpenTelemetry's semantic
      conventions for Kubernetes, HTTP, gRPC, databases, and Kafka, and 2% are errors.
    - The production part climbs: oha sends at fixed rates with its latency correction, as
      colibri's judge measures latency, so a call's latency holds its time in a queue. A step
      fails when p99 passes 100 ms, a call is refused, or the server takes less than 95% of the
      step's spans. The report gives the highest step each server holds. Beaten: a peak rate
      alone, which hides the queue, and h2load's `--rps`, which corrects no latency.
    - Amended on 2026-11-17: after the first step that fails, three more steps halve the gap
      between it and the last step that passed. The steps grow by up to half, so the rate a core
      holds is known within 1/16 of it. Before, a ratio of two servers' rates could be off by
      half: Vector held 71,200 spans a second and failed 106,800. A step after a failure waits
      5 s for the server's queue to empty.
    - Amended on 2026-11-23, ruled by the owner: five halvings, not three, so a rate is known
      within 1/64 of it, between 0.6% and 1.6% of the rate held. Three left a gap of 2.5% to
      6.2%, wider than a cost of a few percent, such as validation's or a coding's. The report
      gives each server's gap as its resolution, and the chart draws it as a whisker. A cost is
      compared as CPU a span at the highest rate both servers held: a span costs less CPU as
      the rate rises, 2.25 µs on connect-zig at 35,600 spans a second and 1.36 µs at 712,000 in
      run 243.
    - Amended again on 2026-11-23: a call refused in a step's first 2 s fails no step, as a
      latency there counts in no p99. Each step opens its 516 connections again, and the calls
      queued behind their TLS handshakes arrive at once. A server that queues them shows it as
      latency there; connect-zig's sink, which refuses a call past its 64, showed it as refusals,
      and run 248's climbs ended there: 229,202 spans a second over TLS with uncompressed exports,
      where gzip's held 747,584, and every refusal fell 0.11 to 0.26 s into its step. The report
      gives the held step's refusals in its first seconds in a column of their own.
    - Amended a third time on 2026-11-23, after a review of the method: the climb's load is
      `tools/fullstack/load`, a program of this repository on h2, tokio, and rustls, in place of
      oha. It opens its 516 connections once and keeps them across the climb, as the agents keep
      theirs. So a step holds no TLS handshake, every call counts, and the 2 s that each step
      left out goes, with its column. It sends each class's 32 variants of its export in turn,
      so a decoder does not read the same octets on every call. It offers AES-128-GCM alone, as
      h2load does at the peak, and the report names the suite its connections ran. It offers it
      in TLS 1.3 and in TLS 1.2: Vector's gRPC listener speaks TLS 1.2 alone, and answered run
      265's offer of TLS 1.3 alone with a protocol_version alert, so Vector ran no climb there. It
      keeps oha's open schedule: each connection sends at ticks of its own, each class spreads
      its ticks over the interval, and a call's latency runs from its tick. Before each step it
      opens again a connection the server closed, and the report counts them. Beaten: oha, which
      opens its connections again at each step, sends one body, and pins no suite. In a 4-CPU
      container, its two cores were 18% busy where connect-zig held 712,000 spans a second.
    - Amended a fourth time on 2026-11-23, after the same review: each server climbs in three
      rounds, each on a new process. One climb's rate moved by up to 38% between CI runs on
      x86-64, so a single climb could not tell a cost of a few percent from the runner. The first
      round climbs from the lowest rate. Each later round runs a step of 5 s at half the rate held
      before, then brackets it at 0.8 and 1.2 times and halves the gap four times, so it costs
      about half a climb. Round r runs the servers in their order rotated by r - 1, so a drift of
      the runner does not always fall on the same server. The reports give the median round, the
      range, and each ratio of two servers round by round, since one round runs both near in
      time. Two rates whose intervals over the rounds overlap read as rates the rounds cannot
      tell apart. The compression part runs three rounds of each coding, and each receiver's first
      climb alone steps up from the lowest rate. To hold the 90 minutes of a CI job, the peak and
      the climbs in cleartext run in checks of their own, `fullstack-peak` and
      `fullstack-cleartext`, on x86-64 alone, and draw no chart. Beaten:
      three whole climbs, which do not fit a job, and three runs of the job, whose runners differ.
    - Amended a fifth time on 2026-11-23: after its rounds, each server runs one step of 60 s at
      the median rate it held, on a new process, after a step at half of it, and the report says
      whether it held. A rate that a step of 10 s held by chance then shows. The report also gives
      the most spans a second a step of the first round held with p99 at most 10 ms, a latency an
      interactive caller would accept, beside the rate at the climb's 100 ms. The compression part
      runs no long step: its rates compare codings, and its 90 minutes hold no more.
    - Amended on 2026-11-17: the `fullstack` and `bench-compare` checks draw the README's charts
      from their own output, and CI keeps them with the run for 90 days, as `charts-<check>-<arch>`.
      A person copies a chosen run's charts to `docs/images`, so the README still names one run.
      Beaten: CI that commits the charts, which needs write access, and moves the README's numbers
      with each runner's CPU model.
    - Amended on 2026-11-25, on the owner's choice: the benchmarks, `bench-compare`,
      `validate-compare`, and the `fullstack` checks, run on each tag alone, and no longer on
      each push. The job `charts` then attaches each chart the tag's run drew to the tag's GitHub
      release, and `docs/images` is gone. The README and `docs/benchmarks.md` show the latest
      release's charts, quote no measured number, and point at the charts, each of which names
      its run, so the text no longer moves with a runner's CPU model. A push loses these checks
      as gates: a wrong answer or a changed octet shows at the next tag. Beaten: the charts of
      every push, which a person copied; CI that commits charts while the text still quotes their
      numbers; and CI that commits them to `main`, which lands a commit after the tag and needs
      the workflow to push to `main`.
    - Amended again the same day, on the owner's choice: each chart compares connect-zig's bars
      with the previous tag's. A chart writes the values of its connect-zig bars beside it, as
      `<chart>.json`, which the release holds too. Drawn with the previous tag's file, it crosses
      each bar with a dashed line at the previous value and marks a change of 5% or more with ▲
      or ▼ (`tools/chart_change.py`). The full stack's three rounds spread less than 5% on arm64.
      A chart whose CPU model differs from the previous tag's marks nothing, since x86-64 runners
      change their CPU from job to job. `tools/charts_compare.py` writes the same comparison as a
      table, which the release's notes and the run's summary take. Beaten: a threshold of 2%,
      which a time on a shared runner passes by chance, and of 10%, which hides a real change.
    - Amended on 2026-11-26, on the owner's choice: the job `charts` also writes the tag's charts
      as the one commit of the branch `charts`, which it pushes over the last tag's, and the
      README and `docs/benchmarks.md` show them from raw.githubusercontent.com on that branch.
      GitHub serves each file of a release as `application/octet-stream`, with `Content-Disposition:
      attachment`, whatever type the upload names, so no page shows a release's SVG as an image:
      the links of the amendment of 2026-11-25 never drew a chart. A branch's file is served as
      `image/svg+xml`. The release keeps each tag's charts and their values, which
      `tools/charts_previous.sh` reads. Beaten: GitHub Pages, which needs the site turned on and
      a deploy of its own, and `docs/images` on `main`, which a person copies by hand.
    - Amended on 2026-12-02, on the owner's choice: a full-stack value counts its change against
      connect-rust's in the same job. v0.9.1's notes marked connect-zig's x86-64 full stack 25%
      worse than v0.9.0's, on the same CPU model, with no change to the code it runs. Every server
      of the job had slowed: at 427,200 spans a second, each spent 22% to 32% more CPU a span.
      Against connect-rust's change, connect-zig's was -1.2%. So each connect-zig bar of
      `fullstack` and `fullstack-validate` names its receiver on connect-rust as its reference,
      and the change is the quotient of the two changes (`tools/chart_change.py`). The other
      charts already divide by Go's time in the same job. A previous tag whose file names no
      reference, as v0.9.1's, compares nothing for that value. Beaten: the median of every other
      server's change, which would have marked connect-zig 6% worse, since Go's and the
      Collector's rates fell less than connect-rust's; and a wider threshold on x86-64, which
      hides a real change.
    - Amended on 2026-12-04, on the owner's choice: each chart names the version and the commit it
      measured, on the image itself. A reader could not tell which release a chart measured: the
      subtitle named the run and the commit, and no version. colibri, stdx and paila use the same
      form. The first line under each title is `connect-zig <version>, commit <commit>`, as
      `connect-zig v0.9.2, commit 116d64b`. A run past a tag names the tag and the count of
      commits after it, as `connect-zig v0.9.2+4, commit 1a2b3c4`. The line of the run no longer
      names the commit, so the commit shows once. `tools/version.sh` gives the version of the
      checkout that CI measured: `git describe --tags --match 'v[0-9]*'`, with `-<n>-g<hash>`
      written as `+<n>`. `tools/ci.sh` passes it to each chart after the commit, and
      `tools/chart_version.py` writes the line, and exits when the version is not of that form.
      `tools/chart_version_test.py` checks the line in each chart, the exits, and the script.
      Set aside: the version in the title, which already carries each chart's verdict.
    - Amended on 2026-12-07, on the owner's choice: each chart's title ends with its architecture,
      as "…, on arm64" or "…, on x86-64". The v0.10.0 notes showed two charts of HTTP transcoding
      with the same title, one of each architecture. Only the line of the run named the machine.
      `tools/chart_machine.py` takes the architecture from the first machine line of the chart's
      log, which names it as `uname -m` does. `tools/fullstack/machine.py` adds it at the end of
      its line. So each chart's machine, which `tools/chart_change.py` compares with the previous
      tag's, stays the same. Set aside: the CPU's model in the title, which is long and does not
      name the architecture; and a heading over each chart in the release notes alone, which the
      README and `docs/benchmarks.md` do not show.
    - Amended on 2026-12-20, on the owner's choice: the right panel of each full-stack chart gives
      each server's calls by their time at one rate, in place of a line of p99 as the rate climbs.
      A p99 is one point of a distribution: a line of them does not show where most calls lie, or
      how far the slowest reach. colibri's WebSocket latency chart has the same form (colibri's
      design §8 step 131). `tools/fullstack/production_step.py` counts each call of a step in a
      bin of 1/20 of a decade of its time, from 1 µs, from the time the load writes to the
      microsecond. The step's line ends with the bins. The report gives a row for each step of a
      server's first climb, up to its first that failed. `tools/fullstack_chart_latency.py` draws
      the rows of one rate: the highest at which every server of the chart held its step. Where
      there is none, it draws the lowest rate that each was offered, and says so. A row has a
      solid line at its p50, a dotted line at its p99, a dashed line at the limit of 100 ms, and
      the share of its core that the server ran. The chart draws a server's row beside its bar.
      Only the first round's steps fall on the same rates for every server, so a row is one step
      of 10 s, and its p99 has no range over the rounds. The slowest server sets the rate, so the
      other rows show servers far under the rates they hold: in run 408 on x86-64 both charts
      would draw 71,200 spans a second, where connect-zig's core was 9% busy. No measurement is
      new. Set aside: a step at that rate in each later round, which would give each row's p99 a
      range, for about 3 minutes more of a job that took 61 of its 90 in run 408; and each
      server's row at the rate it held, whose rows would compare different loads.
    - Vector and Rotel run as they ship, with Nagle's algorithm on. Each passes its accepted
      sockets to tonic itself, and neither sets TCP_NODELAY, so their p99 stays near 40 ms, Linux's
      delayed ACK, from a low rate. colibri and Go set TCP_NODELAY. Beaten on 2026-11-17: a
      preloaded library that sets it on each accepted socket. In an arm64 container it cut their
      p99 at 1.5 exports a connection a second from 42 ms to 5 ms, but did not raise the rate
      either held: Rotel 9.5 and 7.75 exports a connection a second, Vector 3 and 2.875.
    - Slack, whose fleet the model takes its size from, publishes no rate of spans. So the model
      states each core's rate, and the fleet's rate divided by it gives the cores a tier needs.
      The 516 connections, the mix, and the 100 ms limit were chosen on 2026-11-17.
    - oha v1.16.0 is pinned by SHA-256, the digest GitHub states for each release asset. Removed
      on 2026-11-23 with oha, as amended above: Cargo.lock pins the load's crates.
    - CI runs the check on x86-64 and on GitHub's arm64 runner, as it runs `bench-compare`, so the
      README can chart both machines. Each job's numbers belong to its machine alone.
    - Two servers in Rust join, chosen on 2026-11-17. Vector v0.62.0 takes OTLP over TLS with its
      `opentelemetry` source into its blackhole sink, on one thread, and counts one event for each
      span. Its gRPC listener offers no ALPN protocol unless its TLS names `h2`, so the check
      names it (RFC 7301 §3.2). Vector joins the peak part and the climb over TLS.
    - Vector runs its default decoding, which converts each span into an event of its own model.
      Beaten on 2026-11-17: the source's `otlp` codec, which keeps OTLP's form. Its gRPC handler
      decodes each export, encodes it again, and decodes it into a tree. On one core of an
      arm64 container, it answered 4,400 calls a second of 16 spans where the default answered
      9,400, and 120 of 512 spans where the default answered 390.
    - Rotel v0.2.7, the Rust OpenTelemetry collector, has no TLS on its OTLP receiver. So a second
      climb runs in cleartext h2, for connect-zig, the Collector, and Rotel. Rotel counts its spans
      in its internal metrics, which it sends by OTLP every 10 seconds; its release build has no
      metrics endpoint. A second Collector takes them and shows them to Prometheus. Beaten: a TLS
      proxy before Rotel, which the climb would measure too, and Rotel's log of each call, which
      costs it CPU that the other servers do not pay.
    - Amended on 2026-11-20, ruled by the owner: CI runs on GitHub's Ubuntu 26.04 images,
      `ubuntu-26.04` and `ubuntu-26.04-arm`, as colibri, stdx, and chapulin do. The image moves
      the numbers of `bench-compare` and `fullstack`, so a lab branch ran one commit on both
      arm64 images, each a Neoverse-N2 on kernel 7.0 (run 44664572054). connect-zig did not
      move: its codec's median time was 1.001 times 24.04's, and it held 729,722 spans a second
      over TLS against 729,752. The other servers gained on 26.04: connect-go 10%, the Collector
      9%, Vector 7%, and connect-rust 3.5% in the climb over TLS, and connect-rust's routed call
      took 11% less time. So the charts' ratios to them shrink a little. Each chart after this
      names a run on 26.04. Python 3.14 on 26.04 also needed the cp314 wheels of grpcio and
      grpcio-tools in `interop/python/requirements.txt`, and the coverage check now names its
      upb environment after the Python too, since the dependency cache is kept per architecture.

46. **The full-stack benchmark loads receivers on connect-go and connect-rust beside the sink.**
    Ruled by the owner on 2026-11-18, for issue 7.
    - The routed call (design §8 step 23) compares connect-zig with connect-go and connect-rust in
      memory, with no socket, TLS, or HTTP/2. The full stack (decision 44) puts sockets, TLS, and
      HTTP/2 in, beside OTLP products with pipelines of their own. Neither shows how much of the
      library's lead survives the transport.
    - So two receivers join the full-stack check: `tools/fullstack/connect-go`, on connect-go
      and `net/http`, and `tools/fullstack/connect-rust`, on connect-rust's `connectrpc` server,
      hyper, and rustls. Each serves TraceService/Export over TLS with the test identity, counts
      each export's spans, and drops it, as `tools/otlp_sink` does. connect-go decodes each export
      into Go's structs; connect-rust into Buffa's view of the request's octets.
    - Each runs alone on one core: connect-go with GOMAXPROCS=1, and connect-rust with
      TOKIO_WORKER_THREADS=1. Both join the peak part and the climb over TLS, under the probes and
      the counts of step 28. connect-go answers `GET /sink/count` as the sink does. connect-rust's
      server has no plain route, so a thread on a second port answers the counts; it waits in
      `accept` while the load runs.
    - The check builds both into the cache: connect-go with the modules its go.sum pins, and
      connect-rust in release with the crates its Cargo.lock pins. connect-rust's server sets
      TCP_NODELAY, so it has no 40 ms floor.
    - Beaten: a second harness that loads the interop servers with `Echo` of
      `coverage.v1.Everything`. It measured the same libraries over the same transport, and adds
      only the Connect protocol and a large reply. It needed a second check, a second chart, and
      a CPU probe in the interop server, which runs ChaCha20 alone. Beaten too: one cipher suite,
      ChaCha20, for every server, which Go and rustls choose only on a CPU with no AES hardware.
    - Amended on 2026-11-23, ruled by the owner: two more receivers validate each export against
      OpenTelemetry's span rules, written as protovalidate rules in `tools/fullstack/validate`
      (its README lists them). `otlp-sink-validate` is the sink with `protovalidate.Interceptor`
      (decision 47). connect-rust with `validate` checks each request with protovalidate-buffa
      0.8.0, on the view it decodes. Both join the peak part and the climb over TLS, and must
      refuse an export whose trace ID is 3 octets with `invalid_argument`. The chart
      `fullstack-validate.svg` sets each beside the receiver that does not validate. Beaten:
      protovalidate in connect-zig alone, which gives its cost and no scale to read it on.
    - Amended again on 2026-11-23, ruled by the owner: connect-go joins with protovalidate-go
      v1.4.1, the third pair of the chart. The three Connect receivers also run both loads with
      exports in no coding and in gzip, zstd, and brotli, over TLS and in cleartext h2, in two
      checks of their own, `fullstack-compression` and `fullstack-compression-cleartext`: the two
      transports in one job pass the 60 minutes a CI job had. stdx's encoders write every export,
      as a connect-zig client places them. connect-go reads zstd with klauspost/compress and
      brotli with andybalholm/brotli, and connect-rust brotli with the `brotli` crate, since
      neither library holds those codings. Beaten: the Collector and Vector in the compression
      checks, which would hold each job past 90 minutes.
    - The compression checks send the production model's exports at peak too: the peak's own
      export repeats its values, compresses 14.7 times where the production model's compresses
      7.5, and so gives a decoder less work than real spans do. Each round of the peak rotates the
      order of the codings and the receivers, and each receiver climbs its codings in an order of
      its own, so a runner that slows over a job does not always slow the same coding. Each
      coding is drawn as a share of the same receiver uncompressed, net of the TLS and HTTP/2 a
      smaller export saves. Beaten: one axis for the three libraries, on which connect-go's
      costs hid the differences between connect-zig's codings.
    - Amended on 2026-11-23, after a review of the method, on three baselines. The peak part runs
      connect-go a second time with GOGC=off and GOMEMLIMIT=320MiB, about the memory connect-zig's
      sink sets aside when it starts, so Go's collector runs only as its heap nears that. Without
      it, connect-go held a tenth of the sink's memory, and its collector paid for the difference.
      Decision 48 then cut the sink's peak in that part to 75 MiB, and the limit followed it to
      75MiB.
      The routed call's Go and Rust programs leave the building of a request out of the timed
      calls, as the Zig side replays a head it built once: Go copies a request httptest built
      once into a writer it clears, and Rust clones a head the builder made once. In a 4-CPU
      container Go's small call fell from 7 to 11 µs to 2 to 4 µs, and Rust's by about 10%.
      `tools/bench_check.sh` runs Zig, Go, and Rust in three rounds, each in an order rotated by
      one, and gives each cell the median round. Beaten: one run of each language after the other,
      on which a runner that drifts slows the last.

49. **The Python, Go, Rust, and JavaScript of `bench/` and `tools/` keep cognitive complexity 15
    and files of 500 lines.** Asked for by the owner on 2026-11-23.
    - `zig build lint` holds each Zig function to 15, in `bench/` and `tools/` too. The programs
      and scripts that run the benchmarks and the checks are in four more languages, and no check
      read them. Eleven functions were over 15: a chart's reader scored 35, and the Go validation
      benchmark's `run` scored 27.
    - `tools/complexity_check.sh` scores each function of `bench/` and `tools/` by SonarSource's
      method, as the Zig scorer does: complexipy for Python, gocognit for Go, rust-code-analysis
      for Rust, and eslint's sonarjs plugin for JavaScript. Each tool is pinned in
      `tools/complexity`. It skips each `gen/`.
    - complexipy scores functions alone, so a script that does its work at its top level escapes
      it. `tools/complexity/top_level.py` refuses control flow there, and each script runs its work
      from `main()`.
    - No tool scores a shell script, so ShellCheck alone reads them (`tools/scripts_check.sh`).
    - Each file of the four languages keeps 500 lines too. `zig build lint` runs pepegrillo's
      file-length rule over them a second time, as `file-length-scripts`, beside its first run
      over the Zig and the shell scripts. It skips each `gen/`, and the `target/`, `node_modules/`,
      `__pycache__/`, and virtual environment that a build or an install fills.
    - Beaten: clippy's `cognitive_complexity` lint, which scored 7 for a Rust function that the
      other tools score 17 and 18 in their languages, and which needs each crate built with its
      descriptor sets and protoc. Ruff's rule C901, which counts paths and not nesting. The clients
      and servers of `interop/` stay outside the check: they test interoperability, not speed.

54. **CI runs Zig's fuzzer on each push, and a longer pass on each tag.** Asked for by the owner
    on 2026-11-30.
    - `tools/fuzz_check.sh <runs>` runs `zig build test-<module> -Drelease --fuzz=<runs>` for each
      module that holds a fuzz property: `protobuf`, `connect`, `protovalidate`, and `oidc`. It
      refuses to run when that list differs from the modules whose sources call
      `std.testing.fuzz`, so no property goes without a run.
    - `<runs>` counts the runs of each property. The fuzzer runs a module's properties in turn,
      and its report names the first alone, with the runs of all of them. On an x86-64 Linux
      machine of 4 cores, 8M runs of each of `connect`'s seven properties took 1,466 seconds, and
      2M runs of `oidc`'s one took 312.
    - Zig 0.16.0's `zig build --fuzz` exits 0 when a property fails. The script fails a module
      whose output holds a line that begins `error: `, as stdx's `tools/fuzz.sh` does. It prints
      the input that failed in hex, since a runner's files go when its job ends.
      `tools/fuzz_check_test.py` holds that verdict to a stand-in `zig`, which prints what Zig
      printed when a property of `protobuf` failed in this tree.
    - The check `fuzz` runs 50K runs of each property on each push and pull request. The check
      `fuzz-long` runs 500K on each tag, beside the benchmarks, in the 60 minutes of a job. Most
      of each check's time is `protobuf`'s eight properties, which ran about 6,500 runs a second.
    - The workflow keeps `.zig-cache` under a key that names the check, so each job starts from
      the inputs that the last job of its check kept. GitHub deletes a cache that no run reads for
      7 days, and the inputs then start again from the tests' corpora.
    - The job `charts` waits for every job of a tag, so a `fuzz-long` that fails holds back the
      tag's charts, as a benchmark that fails does.
    - Beaten: a nightly pass, as stdx runs, which needs a schedule and a third matrix in the
      workflow, where a tag needs neither. The long pass on each push, which a job's 60 minutes
      do not hold. A pass that a `timeout` ends, which loses the report that `zig build` prints
      last.
    - Amended on 2026-12-01, on the owner's choice: the code the plugin writes is fuzzed too, as
      the module `generated-fuzz`, `zig build test-generated-fuzz` in `tools/generated_fuzz`. A
      message of every shape keeps its values through a binary and a JSON round trip, and a
      message with rules gets the same verdict and violations before and after a binary round
      trip. It is a test of its own, since a fuzz build compiles each test of its module in
      ReleaseSafe: a fuzz build of `test-generated`, whose message has 1,200 fields, took 8.7 GB
      and had not finished after 14 minutes.
    - Amended on 2026-12-01, after the seeds were found not to run as written. A
      `std.testing.Smith` reads a slice as its length in four octets, little-endian, and then
      that many octets, cut at the end of the input. It reads a value as eight octets. So it read
      the first four octets of each entry of plain text as a length, which for text passes the
      end. A property got the entry without those octets, as "Wikipedia" runs as "pedia", and an
      entry of four octets or fewer, such as "1500", as an empty slice. That held under `zig build
      test` and as the fuzzer's seed alike, and no seed of the 20 properties ran as written. The module `fuzz_input`, which the tests alone
      import, writes each entry in the Smith's form. The lint rule `fuzz-seeds` refuses a corpus
      of plain text. Each property holds on each of its seeds.
    - Beaten: a property that reads `smith.in` in place of a slice, which is null under the
      fuzzer; and seeds written in octets by hand, whose lengths a reader cannot check.
    - Amended on 2026-12-02: `fuzz-seeds` is pepegrillo's rule, configured here with the
      directories it reads and the reason its finding gives, and no longer a copy of this tree's
      own. Another project held the same copy.
    - Amended by the owner on 2026-12-04: the tests write their seeds with stdx's
      `stdx.testing.fuzz_input`, and this tree's module `fuzz_input` is gone. stdx held the same
      writer, and now names it for the tests of a dependent (stdx's decision 90 as amended). Each
      test still binds it as `fuzz_input`, so `fuzz-seeds` reads the same lines.
    - Beaten: this tree's build makes a module of its own from stdx's file, by its path in stdx's
      package, which leaves stdx's names as they were. connect-zig would then read a file that
      stdx does not export, and a move of its folder breaks the build at the next pin.
    - Amended on 2026-12-01, on the owner's choice: `connect_colibri` is fuzzed too, the module
      `connect-colibri`. A route gets any request in pieces, and connect-zig's own client reads
      its answer with no error, in the outcome the interceptor saw. The next request on the same
      router gets what a new router gives it. A client call reads any response as messages and
      one outcome, and in pieces it gives the messages of the whole read, or the first of them.
    - Beaten: a property over colibri's server engine, which would fuzz colibri's h2 and h3 as
      well, where colibri holds its own fuzz properties; the routes get their events from a
      stand-in engine, as their unit tests do.

55. **Each Zig block of a document a reader follows is an excerpt of code that runs.** Asked for
    by the owner on 2026-12-01, after the README's server example kept the router's old option
    names through the move to colibri v0.24.0.
    - `tools/doc_snippets.py` reads each tracked Markdown file but the specifications as their
      publishers wrote them, the copies of other projects' files, and three records whose code
      may show what a later change replaced: docs/decisions.md, docs/design.md, and
      CHANGELOG.md. Each Zig block, indented under a list item or not, must be consecutive lines
      of a tracked file of `src/` or of a project of `examples/`, whatever their indentation.
      `zig build test` compiles and runs both. It is the check `doc-snippets` of tools/ci.sh.
    - The first run refused 24 of 26 blocks. Several had drifted from the API: the router's old
      options, `platform.CpuFeatures`, a `client.Config` that colibri's pool no longer takes, and
      an ELIZA handler in a GreetService walkthrough. The README and the guide now quote
      examples/quickstart and the examples they cite.
    - No example called `protovalidate.validate` with a report, as docs/protovalidate.md showed.
      examples/validate now checks a message itself before its calls, and requires the one
      violation it expects, so the excerpt runs.
    - Beaten: a project of its own that compiles each document's code, as stdx's `readme-check`
      builds tools/consumer/, which would hold a second copy of code the examples already run;
      and colibri's fixed list of three documents, which a new document escapes.

56. **The CEL grammar is compared with cel-go's parser, text by text.** Chosen by the owner on
    2026-12-01, from design §8's work not done. The check of verdicts holds the grammar only
    through the rules it writes. The Lean model shares no code with the grammar, but it can
    share a reading of the definition with it, and then the two agree where both are wrong.
    - `tools/cel_grammar_check.sh [seed...]` gives the 6,671 expressions of the Lean model's
      vectors, and 20,000 random texts for each seed (`tools/cel_grammar/generate.py`), to the
      grammar the compiler runs (`zig build cel-grammar-runner`). It gives them to cel-go's
      parser too, at v0.33.2, the one protovalidate-go v1.4.1 runs, with no macros
      (`tools/cel_grammar/reference`). Each side prints a text's tree in one form. A chain of
      `&&` or `||` is one part, since cel-go builds a balanced tree of it, and a double is its
      bits. `tools/cel_grammar/compare.py` fails on a difference that
      `tools/cel_grammar/known.txt` does not hold. It is the check `cel-grammar` of tools/ci.sh.
    - Its first run found three readings where the grammar departed from the definition and
      cel-go. The grammar and the model refused `[,]` and `{,}`, which "[ExprList] [',']"
      holds. They read a `\u` or `\U` escape of a surrogate, or of a code point past U+10FFFF,
      as U+FFFD, where the definition calls it "syntactically invalid". The grammar alone read an
      escape whose digits hold a sign or a "_", such as `\x+1`, since `std.fmt.parseInt` takes
      both. The grammar, the model, and the vectors now follow the definition.
    - It passes three differences: a name with a leading ".", and a message literal, which the
      module does not build; and a text whose octets are no UTF-8, which cel-go reads as U+FFFD.
      cel-go also drops each two of a run of "!" or "-", which the definition's "Unary" keeps.
      The grammar's tree keeps no brackets, so the comparison matches the two trees part by
      part, and lets cel-go's leave out such a pair.
    - Beaten: the parse tests of cel-spec's conformance suite alone, a fixed set that held none
      of the three; and random texts from the Lean model, which share its readings.

62. **Connect over WebSocket is timed against the previous tag's build, in turns on one runner,
    and its instructions are counted on each push.** Asked for by the owner on 2026-12-20, for
    the latency and the throughput of a bidirectional call over WebSocket. The owner chose the
    load, the base, and the gate in one dialog on the same day (design §8 step 82).
    - Chosen, the load: a Go program of its own, `tools/websocket_bench/load`, from the Go
      standard library alone, after colibri's `bench/websocket/load` (colibri decision 193). It
      speaks Connect's WebSocket protocol itself: the handshake, the client's `M` message, and a
      masked `B` message for each request. A load on connect-zig's own client shares
      `connect.websocket` with the server, so a bug in both would hide, and the client's cost
      would enter each number. h2load and oha speak no WebSocket.
    - Chosen, the base: the previous tag's build, measured in the same job. Decision 44 found a
      climb's rate moved up to 38% between two x86-64 runs, and 25% on one CPU model with no
      change of code. So two runs do not compare at 5%. The check builds the streaming example's
      server at the previous tag, from `git archive`, and at HEAD. It runs the two in turns on one
      runner, as colibri's decision 33 compares a base and a change. The first tag after
      v0.13.0 thus compares with v0.13.0, which has no file of values.
    - The server: the streaming example's `streaming-server`, which serves Chat over TLS under
      the harness's test identity, at both commits. A program that a user builds is what the
      check times, and v0.13.0 holds it. Its router holds 8 calls, so the load opens 8. Its
      16 KiB of request memory holds (16384 − 1024) / the echo's wire length in flight on a call:
      204 small messages and 14 medium ones. So a call holds 16 small messages or 12 medium
      ones in flight.
    - The rounds: round 0 runs each build's closed loop once. It warms the runner, and 5% of the
      lower peak of the two builds sets the rate of each open loop. Three rounds follow, and the
      order of the two builds flips each round. Each value is the median of its three rounds.
    - The rate: half the peak measured a saturated server (design §8 step 82). An open loop's
      write carries few messages, and a closed loop's carries 16, so a message costs the server
      more in the open loop. Its knee lay near 12% of the closed loop's peak.
    - The values: for a small message of 64 octets of text and a medium one of 1 KiB, the closed
      loop's messages a second, and the open loop's p50 and p99, timed from each message's
      planned instant (colibri decision 193, amendment point 3). The log holds the p99.9 too,
      which no mark reads: in the first run it moved from 120 µs to 5.2 ms between rounds.
    - The mark: ▲ or ▼ when a median moved 5% or more against the base's median, and each of
      its rounds lies past each round of the base. So the spread of a runner marks nothing.
      `tools/chart_change.py` holds the rule, and the job's summary, the charts, and the
      release's notes read it from there. The check reports and never gates.
    - Chosen, the gate: `tools/perf_check.sh` counts the instructions of an echo of a
      bidirectional call in memory (`bench-websocket`), and fails a push at 2% more, as
      decision 30 gates the codec. Its messages are the load's two. A count does not move with
      the runner, so it catches a cost that the socket's spread hides.
    - Beaten: a Chrome page of `tools/browser_demo` in CI, whose tail the browser's garbage
      collector and the virtual machine's late wakes set (design §8 step 81); the previous tag's
      file of values, which compares two runners; and connect-go as a reference server, whose
      first mark comes two tags after the check lands.

63. **A handler may wait for something of the program, such as a row of a database, and answer
    later on the same event loop.** Asked for by the owner on 2026-12-22, who chose the limits,
    `Context.now_ns`, and a stackless generator over fibers on cards that day.
    - The rule: a function handler of a unary method or a server stream waits when it returns a
      frame in place of the error. A frame is a struct with `WaitResult`, an error union of
      `void`; `wait_poll`, which runs it until it waits and returns null then; and `wait_stop`,
      which tells it to end. An interceptor's `on_call` may return one too. The generator oruga
      writes a frame from a function that reads from top to bottom. The library names no
      generator, so a frame written by hand works too.
    - A handler that does not wait keeps its type, its route, and its code. The choice is made
      at compile time, for each route.
    - The program's `App` holds the calls that wait in a field `waiting`, an
      `rpc.WaitingCalls(.{ .calls = n, .call_bytes = m })`. A build with too few octets stops,
      and names the count. A request past `calls` gets 503.
    - Why a pool of the program, and not the request's entry of colibri's router: a handler that
      stops may still have to clean up, such as by a rollback, after its request ended. colibri
      gives the entry to the next request then.
    - `ctx.wait_token()` names the call. The program's loop passes it to `App.waiting.wake` with
      what serves the routes. A call that still answers runs in colibri's next callback of its
      request (colibri decision 199). One that cleans up runs inside `wake`. A token of a call
      that ended wakes nothing, so a late answer needs no check.
    - The limits: 60 s for a unary call, 1 hour for a stream, or the route's `wait_ns_max`. A
      client's shorter timeout and an interceptor's shorter `end_after` stand. At the deadline
      the client reads `deadline_exceeded` at once, and the handler cleans up after that.
    - The deadline and the end of the request stop the handler alike. `on_finish` runs once for
      each call that `on_call` let in, before the handler cleans up.
    - An error that `ctx.fail` made reaches the client. Each other error reads as `internal`,
      with no name, since a name such as `RelationDoesNotExist` tells what the program is made of.
    - The call copies its request's body and the program's `.Values`, since colibri lends both
      during a callback alone. `ctx.reserve` and `ctx.copy` give memory for a reply, which a local of
      the handler cannot hold, since the route writes the reply after the handler ended.
    - The call keeps a copy of the request's context too. So a handler or an interceptor that waits
      reads the client's address, the instant of the event, and the request's span. The path, the
      query, and the form leave the copy, since colibri lends them during a callback alone. The
      span leaves it when the request finishes, since colibri's entry holds the span.
    - A server stream's `send` is a thing to wait for. So a client that reads slowly holds back
      the handler, and the response memory stays bounded.
    - Beaten: fibers, whose stacks each call pays for; a thread for each call, which breaks a
      program with one loop for each core; a type handler with an `on_event`, which splits each
      handler by hand; and a wait in the request's entry of the router, which has no room for a
      rollback after the request.
    - Not built: `await` in a client stream, in a bidirectional stream or in a type handler, whose
      `next` waits in another way (decision 33 as amended on 2026-12-27), a wait in `on_finish` or
      `on_message`, and a wait over WebSocket. Each stops the build with a message.
64. **A verifier of `oidc` also takes the tokens of a SPIFFE trust domain, and its audience can
    change.** SPIFFE gives each program of a company an identity, and its JWT-SVID is a JWT that
    states it. A service that lets such programs in needs both.
    - `VerifierOptions.tokens` is `.openid_connect` or `.jwt_svid`. With `.jwt_svid`, the token
      needs no "iss" (JWT-SVID §3), a key has the "use" "jwt-svid" (JWT-SVID §6.1), and a key with
      no "use" is not kept (SPIFFE Bundle §4.2.2). Each other check is the same.
    - `issuer` stays empty with `.jwt_svid`, and `init` refuses one: the verifier would compare
      nothing with it. The trust domain is known by its keys, and `Claims.subject` is the SPIFFE ID.
    - `Verifier.set_audience` replaces the audience and keeps the keys. A service that gives each
      customer an audience of its own had to start a verifier for each.
    - Beaten: a second verifier, which would repeat every check; and an option that only leaves out
      the issuer, which a program could set for an OpenID provider by mistake.
    - Not taken: a SPIFFE ID over `constants.subject_bytes_max`, 255 octets, where the standard has
      2,048 (SPIFFE ID §2.3); and the algorithms that the verifier does not read, such as ES384,
      PS256, and ML-DSA. SPIRE signs with ES256 by default.
