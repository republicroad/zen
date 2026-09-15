//! Library root: re-exports the pipeline and provides a one-call
//! `evaluate` API with structured diagnostics.

const std = @import("std");

pub const token = @import("token.zig");
pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const peg = @import("peg.zig");
pub const parser = @import("parser.zig");
pub const value = @import("value.zig");
pub const env = @import("env.zig");
pub const interp = @import("interp.zig");
pub const num = @import("num.zig");
pub const dec128 = @import("dec128.zig");
pub const temporal = @import("temporal.zig");
pub const temporalToValue = interp.temporalToValue;

pub const Env = env.Env;
pub const Value = value.Value;

pub const Diagnostic = struct {
    message: []const u8,
    byte: usize,
    /// Source text the byte offset refers to (lex/parse diagnostics only).
    source: []const u8 = "",
};

pub const Result = union(enum) {
    ok: Value,
    lex_error: Diagnostic,
    parse_error: Diagnostic,
    eval_error: Diagnostic,
};

pub fn evaluate(alloc: std.mem.Allocator, source: []const u8, base_env: Env) Result {
    return evaluateWithNames(alloc, source, base_env, &[_][]const u8{});
}

/// Like `evaluate`, with a hint of DMN variable names that may contain
/// spaces or hyphens; the parser merges name token runs that match one
/// of them ("decision A 1", "Pre-bureauRiskCategory").
pub fn evaluateWithNames(
    alloc: std.mem.Allocator,
    source: []const u8,
    base_env: Env,
    known_names: []const []const u8,
) Result {
    var lx = lexer.Lexer.init(source);
    const tokens = lx.tokenize(alloc) catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.LexFailed => return .{ .lex_error = .{
            .message = lx.err_msg,
            .byte = lx.err_byte,
            .source = source,
        } },
    };

    var p = parser.Parser.init(alloc, tokens);
    p.known_names = known_names;
    const node = p.parse() catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.SyntaxError => return .{ .parse_error = .{
            .message = p.deepest_msg,
            .byte = p.deepest_byte,
            .source = source,
        } },
    };

    var it = interp.Interp{ .alloc = alloc };
    return runInterp(alloc, &it, node, base_env);
}

/// Unary-tests evaluation: `source` is a decision-table cell condition
/// (implicit `?` input reference, comma disjunction, `-` for "any").
pub fn evalUnaryTests(alloc: std.mem.Allocator, source: []const u8, input: Value, base_env: Env) Result {
    var lx = lexer.Lexer.init(source);
    const tokens = lx.tokenize(alloc) catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.LexFailed => return .{ .lex_error = .{
            .message = lx.err_msg,
            .byte = lx.err_byte,
            .source = source,
        } },
    };

    var p = parser.Parser.init(alloc, tokens);
    const node = p.parseUnaryTests() catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.SyntaxError => return .{ .parse_error = .{
            .message = p.deepest_msg,
            .byte = p.deepest_byte,
            .source = source,
        } },
    };

    var it = interp.Interp{ .alloc = alloc, .input = input };
    return runInterp(alloc, &it, node, base_env);
}

fn runInterp(alloc: std.mem.Allocator, it: *interp.Interp, node: *ast.Node, base_env: Env) Result {
    const v = it.eval(node, base_env) catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.TooDeep => return .{ .eval_error = .{ .message = "expression nesting too deep", .byte = 0 } },
        error.UnknownFunction => return .{ .eval_error = .{
            .message = std.fmt.allocPrint(alloc, "unknown function '{s}'", .{it.diag_name}) catch "unknown function",
            .byte = 0,
        } },
    };
    return .{ .ok = v };
}

/// Renders a diagnostic with source line and caret marker when the
/// diagnostic carries source text.
pub fn renderDiagnostic(alloc: std.mem.Allocator, d: Diagnostic) ![]const u8 {
    if (d.source.len == 0 or d.byte > d.source.len) return d.message;

    var line: usize = 1;
    var line_start: usize = 0;
    for (d.source, 0..) |c, i| {
        if (i >= d.byte) break;
        if (c == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    var line_end = line_start;
    while (line_end < d.source.len and d.source[line_end] != '\n') line_end += 1;
    const col = d.byte - line_start;

    var out = peg.GrowList(u8).init(alloc);
    try out.appendSlice(d.message);
    try out.appendSlice("\n  --> line ");
    try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}", .{line}));
    try out.appendSlice(", col ");
    try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}", .{col}));
    try out.appendSlice("\n  | ");
    try out.appendSlice(d.source[line_start..line_end]);
    try out.appendSlice("\n  | ");
    var i: usize = 0;
    while (i < col) : (i += 1) try out.append(' ');
    try out.append('^');
    return out.slice();
}

fn oom() Result {
    return .{ .eval_error = .{ .message = "out of memory", .byte = 0 } };
}

test {
    _ = token;
    _ = lexer;
    _ = ast;
    _ = peg;
    _ = parser;
    _ = value;
    _ = env;
    _ = interp;
    _ = num;
    _ = dec128;
    _ = temporal;
    _ = @import("tests.zig");
}
