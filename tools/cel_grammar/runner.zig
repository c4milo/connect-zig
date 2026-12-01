//! The Zig side of the CEL grammar's differential check (tools/cel_grammar_check.sh): reads each
//! expression of a file with the grammar the compiler runs, and prints its tree in the form that
//! tools/cel_grammar/reference prints cel-go's, one line for each expression.
//!
//!     cel-grammar-runner <file>
//!
//! A line of the file is an expression. An octet that is not printable ASCII, and "%", is "%"
//! and two hexadecimal digits, as in src/protovalidate/cel/cel_vectors.txt.
//!
//! The form names each part and its parts, with no text that two trees of one meaning write
//! apart. A refusal prints "!" and the grammar's kind of problem.
//!
//! - `i-5`, `u7`: an int, a uint. `d` and 16 hexadecimal digits: a double's bits.
//! - `true`, `false`, `null`. `s:` or `b:` and its octets in hexadecimal: a string, bytes.
//! - `n:a`: a name.
//! - `(. a f)`: a selection; `([] a i)`: an index; `(?: c t e)`: a choice.
//! - `(! a)`, `(- a)`: a unary operator. `(+ a b)` and each other binary operator by its text.
//!   A chain of `&&`, or of `||`, is one part of all its operands: cel-go builds a balanced
//!   tree of a chain, and the grammar a left-leaning one, of one meaning.
//! - `(call f _ a b)`: a call of `f` with no target, or with a target in the place of `_`.
//! - `(list a b)`; `(map k v k v)`.
const std = @import("std");
const reader = @import("cel_reader");

/// The octets of the file of expressions, at most.
const file_len_max = 67_108_864;
/// The octets of one expression, at most.
const expression_len_max = 16_384;
const io_buffer_len = 65_536;
const hexadecimal_base = 16;
/// The hexadecimal digits after a "%".
const pct_digits = 2;

const State = struct {
    file: [file_len_max]u8,
    items: [expression_len_max]reader.Item,
    links: [expression_len_max]reader.Index,
    pending: [expression_len_max]reader.Index,
    octets: [expression_len_max]u8,
    expression: [expression_len_max]u8,
    out_buffer: [io_buffer_len]u8,
};

pub const Error = error{ Usage, FileTooLarge, LineTooLong, WrongDigits };

pub fn main(init: std.process.Init) !void {
    // Not `create`, which fills all of State with the undefined pattern and so makes
    // each of its pages resident at the start (decision 48).
    const state_memory = init.arena.allocator().rawAlloc(@sizeOf(State), .of(State), @returnAddress()) orelse
        return error.OutOfMemory;
    const state: *State = @ptrCast(@alignCast(state_memory));
    var args = init.minimal.args.iterate();
    _ = args.next();
    const path = args.next() orelse return error.Usage;
    const text = std.Io.Dir.cwd().readFile(init.io, path, &state.file) catch return error.FileTooLarge;
    if (text.len == state.file.len) return error.FileTooLarge;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &state.out_buffer);
    const out = &stdout.interface;
    var lines = std.mem.splitScalar(u8, text, '\n');
    // Each line ends with a newline, so the text's length bounds the lines.
    for (0..text.len + 1) |_| {
        const line = lines.next() orelse break;
        if (line.len == 0 and lines.peek() == null) break;
        try print_line(state, try decoded(line, &state.expression), out);
    }
    try out.flush();
}

/// Prints the form of the tree the grammar reads of `expression`, or "!" and its problem.
fn print_line(state: *State, expression: []const u8, out: *std.Io.Writer) !void {
    var tree: reader.Tree = .{ .items = &state.items, .links = &state.links, .pending = &state.pending, .octets = &state.octets };
    switch (reader.parse(&tree, expression)) {
        .root => |root| try form(&tree, root, out),
        .problem => |problem| try out.print("! {t}", .{problem.kind}),
    }
    try out.writeAll("\n");
}

/// Writes the form of the part at `at`.
fn form(tree: *const reader.Tree, at: reader.Index, out: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (tree.items[at]) {
        .int => |value| try out.print("i{d}", .{value}),
        .uint => |value| try out.print("u{d}", .{value}),
        .double => |double| try out.print("d{x:0>16}", .{@as(u64, @bitCast(double.value))}),
        .boolean => |value| try out.writeAll(if (value) "true" else "false"),
        .string => |octets| try out.print("s:{x}", .{octets}),
        .bytes => |octets| try out.print("b:{x}", .{octets}),
        .null => try out.writeAll("null"),
        .name => |text| try out.print("n:{s}", .{text}),
        .select => |select| {
            try out.writeAll("(. ");
            try form(tree, select.of, out);
            try out.print(" {s})", .{select.field});
        },
        .index => |index| try parts(tree, "[]", &.{ index.of, index.at }, out),
        .unary => |unary| try parts(tree, unary.op.text(), &.{unary.of}, out),
        .binary => try operator(tree, at, out),
        .conditional => |choice| try parts(tree, "?:", &.{ choice.condition, choice.then, choice.otherwise }, out),
        .call => |call| try call_form(tree, call, out),
        .list => |span| try parts(tree, "list", tree.links[span.start..][0..span.len], out),
        .map => |span| try parts(tree, "map", tree.links[span.start..][0..span.len], out),
    }
}

/// Writes `(<head> <part>...)`.
fn parts(tree: *const reader.Tree, head: []const u8, each: []const reader.Index, out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.print("({s}", .{head});
    for (each) |part| {
        try out.writeAll(" ");
        try form(tree, part, out);
    }
    try out.writeAll(")");
}

fn call_form(tree: *const reader.Tree, call: anytype, out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.print("(call {s} ", .{call.name});
    if (call.target) |target| try form(tree, target, out) else try out.writeAll("_");
    for (tree.links[call.arguments.start..][0..call.arguments.len]) |argument| {
        try out.writeAll(" ");
        try form(tree, argument, out);
    }
    try out.writeAll(")");
}

/// Writes a binary operator. A chain of `&&`, or of `||`, is one part of all its operands.
fn operator(tree: *const reader.Tree, at: reader.Index, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const binary = tree.items[at].binary;
    try out.print("({s}", .{binary.op.text()});
    if (binary.op == .@"and" or binary.op == .@"or") {
        try chain(tree, at, binary.op, out);
    } else {
        for ([_]reader.Index{ binary.left, binary.right }) |part| {
            try out.writeAll(" ");
            try form(tree, part, out);
        }
    }
    try out.writeAll(")");
}

/// Writes each operand of the chain of `op` that the part at `at` heads, in order.
fn chain(tree: *const reader.Tree, at: reader.Index, op: @TypeOf(tree.items[at].binary.op), out: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (tree.items[at]) {
        .binary => |binary| if (binary.op == op) {
            try chain(tree, binary.left, op, out);
            return chain(tree, binary.right, op, out);
        },
        else => {},
    }
    try out.writeAll(" ");
    try form(tree, at, out);
}

/// The octets a line of the file states.
fn decoded(text: []const u8, out: []u8) Error![]const u8 {
    var len: usize = 0;
    var at: usize = 0;
    for (0..text.len) |_| {
        if (at == text.len) break;
        if (len == out.len) return error.LineTooLong;
        if (text[at] == '%') {
            if (text.len - at <= pct_digits) return error.WrongDigits;
            out[len] = std.fmt.parseInt(u8, text[at + 1 ..][0..pct_digits], hexadecimal_base) catch return error.WrongDigits;
            at += 1 + pct_digits;
        } else {
            out[len] = text[at];
            at += 1;
        }
        len += 1;
    }
    return out[0..len];
}
