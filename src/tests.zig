//! Table-driven conformance suite for the FEEL core subset, exercised
//! through the public `feel.evaluate` API.

const std = @import("std");
const feel = @import("feel.zig");

fn renderOk(alloc: std.mem.Allocator, src: []const u8, env: feel.Env) ![]const u8 {
    switch (feel.evaluate(alloc, src, env)) {
        .ok => |v| return feel.value.formatValue(alloc, v),
        .lex_error => |d| {
            std.debug.print("lex error in `{s}`: {s}\n", .{ src, d.message });
            return error.TestUnexpectedResult;
        },
        .parse_error => |d| {
            std.debug.print("parse error in `{s}`: {s} (at byte {d})\n", .{ src, d.message, d.byte });
            return error.TestUnexpectedResult;
        },
        .eval_error => |d| {
            std.debug.print("eval error in `{s}`: {s}\n", .{ src, d.message });
            return error.TestUnexpectedResult;
        },
    }
}

fn checkCases(alloc: std.mem.Allocator, cases: []const Case, env: feel.Env) !void {
    for (cases) |tc| {
        const got = renderOk(alloc, tc.src, env) catch |e| {
            std.debug.print("in case `{s}`\n", .{tc.src});
            return e;
        };
        std.testing.expectEqualStrings(tc.want, got) catch |e| {
            std.debug.print("case `{s}`: want {s}, got {s}\n", .{ tc.src, tc.want, got });
            return e;
        };
    }
}

const Case = struct {
    src: []const u8,
    want: []const u8,
};

test "numbers, strings, booleans, null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "42", .want = "42" },
        .{ .src = "2.5", .want = "2.5" },
        .{ .src = "1e3", .want = "1000" },
        .{ .src = "\"hi\"", .want = "\"hi\"" },
        .{ .src = "'hi'", .want = "\"hi\"" },
        .{ .src = "true", .want = "true" },
        .{ .src = "false", .want = "false" },
        .{ .src = "null", .want = "null" },
    }, .{});
}

test "arithmetic and precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "1 + 2 * 3", .want = "7" },
        .{ .src = "(1 + 2) * 3", .want = "9" },
        .{ .src = "10 - 4 - 3", .want = "3" },
        .{ .src = "2 ** 3 ** 2", .want = "512" },
        .{ .src = "-2 ** 2", .want = "-4" }, // ** binds tighter than unary minus
        .{ .src = "7 / 2", .want = "3.5" },
        .{ .src = "1 / 0", .want = "null" },
        .{ .src = "0.1 + 0.2", .want = "0.30000000000000004" }, // f64 placeholder semantics
        .{ .src = "\"a\" + \"b\" + \"c\"", .want = "\"abc\"" },
    }, .{});
}

test "null propagation and three-valued logic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "null + 1", .want = "null" },
        .{ .src = "null * 0", .want = "null" },
        .{ .src = "null < 1", .want = "null" },
        .{ .src = "null = null", .want = "true" },
        .{ .src = "null != 1", .want = "true" },
        .{ .src = "null and false", .want = "false" },
        .{ .src = "null and true", .want = "null" },
        .{ .src = "null or true", .want = "true" },
        .{ .src = "null or false", .want = "null" },
        .{ .src = "not(true)", .want = "false" },
        .{ .src = "not(null)", .want = "null" },
        .{ .src = "if null then 1 else 2", .want = "2" },
    }, .{});
}

test "comparisons, between, membership, intervals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "1 < 2", .want = "true" },
        .{ .src = "\"a\" < \"b\"", .want = "true" },
        .{ .src = "\"a\" < 1", .want = "null" },
        .{ .src = "4 between 1 and 5", .want = "true" },
        .{ .src = "5 between 1 and 5", .want = "true" },
        .{ .src = "6 between 1 and 5", .want = "false" },
        .{ .src = "null between 1 and 5", .want = "null" },
        .{ .src = "5 in (1..5)", .want = "false" },
        .{ .src = "5 in [1..5]", .want = "true" },
        .{ .src = "1 in (1..5)", .want = "false" },
        .{ .src = "3 in [1, 3, 7]", .want = "true" },
        .{ .src = "2 in (1..3, 7..9)", .want = "true" },
        .{ .src = "5 in (1..3, 7..9)", .want = "false" },
        .{ .src = "null in [1, 2]", .want = "false" },
    }, .{});
}

test "if expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "if 1 > 2 then \"y\" else \"n\"", .want = "\"n\"" },
        .{ .src = "if true then 1 else 2", .want = "1" },
        .{ .src = "if null then 1 else 2", .want = "2" },
        .{ .src = "if 1 > 0 then if 2 > 1 then \"a\" else \"b\" else \"c\"", .want = "\"a\"" },
    }, .{});
}

test "context, list, navigation, index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "{}", .want = "{}" },
        .{ .src = "{a: 1}", .want = "{a: 1}" },
        .{ .src = "{a: 1, b: a + 1}.b", .want = "2" },
        .{ .src = "{a: {b: 7}}.a.b", .want = "7" },
        .{ .src = "{a: 1}.missing", .want = "null" },
        .{ .src = "missing.thing", .want = "null" },
        .{ .src = "[]", .want = "[]" },
        .{ .src = "[1, 2, 3]", .want = "[1, 2, 3]" },
        .{ .src = "[10, 20, 30][2]", .want = "20" },
        .{ .src = "[10, 20, 30][0]", .want = "null" },
        .{ .src = "[10, 20, 30][4]", .want = "null" },
        .{ .src = "[10, 20, 30][1 + 1]", .want = "20" }, // 1-based indexing
    }, .{});
}

test "builtin functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "abs(-3)", .want = "3" },
        .{ .src = "floor(2.7)", .want = "2" },
        .{ .src = "ceiling(2.1)", .want = "3" },
        .{ .src = "round(2.5)", .want = "3" },
        .{ .src = "min(3, 1, 2)", .want = "1" },
        .{ .src = "max([4, 9, 2])", .want = "9" },
        .{ .src = "sum([1, 2, 3])", .want = "6" },
        .{ .src = "sum(1, 2, 3)", .want = "6" },
        .{ .src = "string length(\"abcd\")", .want = "4" },
        .{ .src = "upper case(\"ab\")", .want = "\"AB\"" },
        .{ .src = "lower case(\"AB\")", .want = "\"ab\"" },
        .{ .src = "abs(null)", .want = "null" },
    }, .{});
}

test "variables via --set equivalent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = feel.Env{};
    switch (feel.evaluate(alloc, "20", env)) {
        .ok => |v| env = try env.with(alloc, "x", v),
        else => return error.TestUnexpectedResult,
    }
    try checkCases(alloc, &[_]Case{
        .{ .src = "x * 2", .want = "40" },
        .{ .src = "if x > 10 then \"high\" else \"low\"", .want = "\"high\"" },
        .{ .src = "missing_var", .want = "null" },
    }, env);
}

test "diagnostics report position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    switch (feel.evaluate(arena.allocator(), "1 +", .{})) {
        .parse_error => |d| {
            try std.testing.expect(d.byte >= 2);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (feel.evaluate(arena.allocator(), "noSuchFn(1)", .{})) {
        .eval_error => |d| {
            try std.testing.expect(std.mem.indexOf(u8, d.message, "unknown function") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (feel.evaluate(arena.allocator(), "@\"2024-01-15\"", .{})) {
        .eval_error => |d| {
            try std.testing.expect(std.mem.indexOf(u8, d.message, "temporal") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}
