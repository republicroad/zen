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

pub const Env = env.Env;
pub const Value = value.Value;

pub const Diagnostic = struct {
    message: []const u8,
    byte: usize,
};

pub const Result = union(enum) {
    ok: Value,
    lex_error: Diagnostic,
    parse_error: Diagnostic,
    eval_error: Diagnostic,
};

pub fn evaluate(alloc: std.mem.Allocator, source: []const u8, base_env: Env) Result {
    var lx = lexer.Lexer.init(source);
    const tokens = lx.tokenize(alloc) catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.LexFailed => return .{ .lex_error = .{ .message = lx.err_msg, .byte = lx.err_byte } },
    };

    var p = parser.Parser.init(alloc, tokens);
    const node = p.parse() catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.SyntaxError => return .{ .parse_error = .{
            .message = p.deepest_msg,
            .byte = p.deepest_byte,
        } },
    };

    var it = interp.Interp{ .alloc = alloc };
    const v = it.eval(node, base_env) catch |e| switch (e) {
        error.OutOfMemory => return oom(),
        error.TooDeep => return .{ .eval_error = .{ .message = "expression nesting too deep", .byte = 0 } },
        error.UnknownFunction => return .{ .eval_error = .{ .message = "unknown function", .byte = 0 } },
        error.UnsupportedFeature => return .{ .eval_error = .{
            .message = "temporal literals are not supported in this build",
            .byte = 0,
        } },
    };
    return .{ .ok = v };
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
    _ = @import("tests.zig");
}
