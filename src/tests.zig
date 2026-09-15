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
        .{ .src = "0.1 + 0.2", .want = if (feel.num.use_f64) "0.30000000000000004" else "0.3" }, // decimal exact; f64 artifact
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
        .{ .src = "round(2.5)", .want = if (feel.num.use_f64) "3" else "2" }, // f64: away from zero; decimal: half-even
        .{ .src = "min(3, 1, 2)", .want = "1" },
        .{ .src = "max([4, 9, 2])", .want = "9" },
        .{ .src = "sum([1, 2, 3])", .want = "6" },
        .{ .src = "sum(1, 2, 3)", .want = "6" },
        .{ .src = "string length(\"abcd\")", .want = "4" },
        .{ .src = "upper case(\"ab\")", .want = "\"AB\"" },
        .{ .src = "lower case(\"AB\")", .want = "\"ab\"" },
        .{ .src = "abs(null)", .want = "null" },
        .{ .src = "abs(\"x\")", .want = "null" }, // wrong argument type → null
        .{ .src = "abs(1, 2)", .want = "null" }, // wrong arity → null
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
        .{ .src = "x(nope())", .want = "null" }, // non-function callee short-circuits
    }, env);
}

test "for-comprehensions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "for x in [1, 2, 3] return x * 2", .want = "[2, 4, 6]" },
        .{ .src = "for x in [1, 2, 3] return x + 1", .want = "[2, 3, 4]" },
        .{ .src = "for w in [\"a\", \"b\"] return upper case(w)", .want = "[\"A\", \"B\"]" },
        .{ .src = "for x in 5 return x", .want = "null" }, // non-list source
        .{ .src = "for x in [] return x", .want = "[]" },
        .{ .src = "for n in [1, 2, 3] return sum(for k in [1, 2] return k * n)", .want = "[3, 6, 9]" },
    }, .{});
}

test "quantifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "some x in [1, 2, 3] satisfies x > 2", .want = "true" },
        .{ .src = "some x in [1, 2] satisfies x > 5", .want = "false" },
        .{ .src = "some x in [1, null] satisfies x > 0", .want = "true" },
        .{ .src = "some x in [1, null] satisfies x > 2", .want = "null" },
        .{ .src = "some x in [] satisfies x > 0", .want = "false" },
        .{ .src = "every x in [1, 2, 3] satisfies x > 0", .want = "true" },
        .{ .src = "every x in [1, 2, 3] satisfies x > 1", .want = "false" },
        .{ .src = "every x in [1, null] satisfies x > 0", .want = "null" },
        .{ .src = "every x in [] satisfies x > 0", .want = "true" }, // empty → vacuously true
        .{ .src = "every x in 5 satisfies true", .want = "null" },
    }, .{});
}

test "function literals, invocation, recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "function(x) x + 1", .want = "function" },
        .{ .src = "(function(x) x * 2)(21)", .want = "42" },
        .{ .src = "{d: function(x) x * 2, r: d(21)}.r", .want = "42" },
        .{ .src = "{k: 10, g: function(x) x + k, r: g(5)}.r", .want = "15" }, // closure capture
        .{ .src = "{f: function(n) if n <= 1 then 1 else n * f(n - 1), r: f(5)}.r", .want = "120" }, // recursion
        .{ .src = "{f: function(a, b) a - b, r: f(10, 4)}.r", .want = "6" },
        .{ .src = "{f: function(a, b) a - b, r: f(10)}.r", .want = "null" }, // wrong arity
        .{ .src = "{x: 1, r: x(2)}.r", .want = "null" }, // calling a non-function
        .{ .src = "5(1)", .want = "null" }, // invoking a non-function value
        .{ .src = "{add: function(a, b) a + b, r: add(1, 2) + add(3, 4)}.r", .want = "10" },
    }, .{});
}

test "unicode strings and duplicate keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "string length(\"héllo\")", .want = "5" }, // code points, not bytes (6)
        .{ .src = "string length(\"\")", .want = "0" },
        .{ .src = "{a: 1, a: 2}.a", .want = "2" }, // duplicate keys: last wins
        .{ .src = "{a: 1, b: a + 1, a: 5, c: a}.c", .want = "5" },
        .{ .src = "{a: 1} = {a: 1}", .want = "true" },
    }, .{});
}

test "decimal128 semantics conformance" {
    if (feel.num.use_f64) return; // exactness cases are decimal-only
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 34 significant digits, generated to avoid manual counting errors.
    const exact34 = "0." ++ "1234567890" ** 3 ++ "1234";
    const tie35 = exact34 ++ "5"; // 35th digit 5: tie, last kept even -> down
    const tieup35 = "0." ++ "1234567890" ** 3 ++ "12335"; // tie, last kept odd -> up
    const long_int = "1234567890123456789012345678901234567890"; // 40 digits
    const big_tie = "1" ++ "0" ** 32 ++ "25"; // 10^34 + 25: 35 digits -> quantum 10, tie -> even
    try checkCases(arena.allocator(), &[_]Case{
        // Precision: the f64 artifacts disappear.
        .{ .src = "3 * 0.1", .want = "0.3" },
        .{ .src = "1 - 0.9", .want = "0.1" },
        .{ .src = "0.5 + 0.25", .want = "0.75" },
        .{ .src = "100 * 0.01", .want = "1" },
        .{ .src = "0.07 * 100", .want = "7" },
        .{ .src = "1.10 * 3", .want = "3.3" },
        .{ .src = "19.99 + 0.01", .want = "20" },
        .{ .src = "0.1 + 0.2 = 0.3", .want = "true" },
        .{ .src = "1 = 1.00", .want = "true" }, // values, not representations
        // Division: 34 significant digits, half-even on the guard digit.
        .{ .src = "10 / 4", .want = "2.5" },
        .{ .src = "2 / 3", .want = "0.6666666666666666666666666666666667" },
        .{ .src = "1 / 3 * 3", .want = "0.9999999999999999999999999999999999" },
        // Large / small literals and results.
        .{ .src = exact34, .want = exact34 },
        .{ .src = tie35, .want = exact34 }, // half-even: tie rounds to even
        .{ .src = tieup35, .want = exact34 }, // half-even: tie rounds to even
        .{ .src = long_int, .want = "1234567890123456789012345678901235000000" }, // 40-digit int, half-even at 34 sig
        .{ .src = big_tie, .want = "1" ++ "0" ** 32 ++ "20" }, // 35 digits: tie 5 -> even 0
        .{ .src = "9999999999999999999999999999999999 + 1", .want = "10000000000000000000000000000000000" },
        .{ .src = "1e100", .want = "1e100" }, // scientific beyond 64 chars, parses back
        .{ .src = "10 ** 40", .want = "10000000000000000000000000000000000000000" },
        .{ .src = "2 ** 100", .want = "1267650600228229401496703205376" },
        .{ .src = "2 ** 64", .want = "18446744073709551616" },
        .{ .src = "1.5 ** 2", .want = "2.25" },
        .{ .src = "2 ** -2", .want = "0.25" },
        .{ .src = "2 ** -3", .want = "0.125" },
        .{ .src = "2 ** 0.5", .want = "1.4142135623730951" }, // non-integer exponent: f64 fallback
        // Exponent window [emin, emax] on the adjusted exponent.
        .{ .src = "1e6144", .want = "1e6144" },
        .{ .src = "1e6144 + 1e6144", .want = "2e6144" },
        .{ .src = "1e6144 * 8", .want = "8e6144" },
        .{ .src = "2e6144 + 8e6144", .want = "null" }, // overflow -> null
        .{ .src = "9e6144 * 9", .want = "null" }, // overflow -> null
        .{ .src = "1e-3088 / 1e3087", .want = "1e-6175" }, // recoverable underflow keeps value
        .{ .src = "1e-4000 * 1e4000", .want = "1" },
        .{ .src = "1e-6177", .want = "0" }, // beyond window flushes to zero
        // Rounding (half-even) and floor/ceiling at the boundaries.
        .{ .src = "round(1.005)", .want = "1" },
        .{ .src = "round(0.5)", .want = "0" },
        .{ .src = "round(-0.5)", .want = "0" },
        .{ .src = "ceiling(2.1)", .want = "3" },
        .{ .src = "ceiling(-2.9)", .want = "-2" },
        .{ .src = "floor(0.9)", .want = "0" },
        .{ .src = "floor(-0.1)", .want = "-1" },
        // Aggregation and membership over decimals.
        .{ .src = "sum([0.1, 0.2])", .want = "0.3" },
        .{ .src = "min(0.1, 0.01)", .want = "0.01" },
        .{ .src = "max([1.5, 2.5, 1.05])", .want = "2.5" },
        .{ .src = "0.3 between 0.1 and 0.5", .want = "true" },
        .{ .src = "[1.5, 2.5][2]", .want = "2.5" },
        .{ .src = "-1 > -2", .want = "true" },
    }, .{});
}

test "decimal exponent window consistency" {
    if (feel.num.use_f64) return; // f64 parses window-exceeding literals as inf
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Overflow at the window boundary is a literal error.
    switch (feel.evaluate(alloc, "1e6145", .{})) {
        .parse_error => {},
        else => return error.TestUnexpectedResult,
    }
    // Same numeric value must be treated consistently regardless of the
    // position of the decimal point in the literal.
    switch (feel.evaluate(alloc, "1.2e6145", .{})) {
        .parse_error => {},
        else => return error.TestUnexpectedResult,
    }
    switch (feel.evaluate(alloc, "12e6144", .{})) {
        .parse_error => {},
        else => return error.TestUnexpectedResult,
    }
}

test "M5 string functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "substring(\"abc\", 2)", .want = "\"bc\"" },
        .{ .src = "substring(\"abc\", -2)", .want = "\"bc\"" },
        .{ .src = "substring(\"abc\", 1, 2)", .want = "\"ab\"" },
        .{ .src = "substring(\"abc\", 2, 100)", .want = "\"bc\"" },
        .{ .src = "substring before(\"abc\", \"c\")", .want = "\"ab\"" },
        .{ .src = "substring after(\"abc\", \"b\")", .want = "\"c\"" },
        .{ .src = "substring before(\"abc\", \"x\")", .want = "\"\"" },
        .{ .src = "contains(\"abc\", \"b\")", .want = "true" },
        .{ .src = "starts with(\"abc\", \"ab\")", .want = "true" },
        .{ .src = "ends with(\"abc\", \"c\")", .want = "true" },
        .{ .src = "string join([\"a\", \"b\"], \"-\")", .want = "\"a-b\"" },
        .{ .src = "split(\"a,b,c\", \",\")", .want = "[\"a\", \"b\", \"c\"]" },
        .{ .src = "replace(\"aXbXc\", \"X\", \"-\")", .want = "\"a-b-c\"" }, // D6 literal mode
        .{ .src = "matches(\"abc\", \"b\")", .want = "true" }, // D6 literal mode
    }, .{});
}

test "M5 numeric functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "decimal(1.005, 2)", .want = "1" }, // half-even at scale 2? no: 1.005 -> 1.00 -> 1
        .{ .src = "decimal(1.55, 1)", .want = "1.6" },
        .{ .src = "floor(1.5, 0)", .want = "1" },
        .{ .src = "ceiling(1.5, 0)", .want = "2" },
        .{ .src = "round up(1.21, 1)", .want = "1.3" },
        .{ .src = "round down(1.29, 1)", .want = "1.2" },
        .{ .src = "round half up(1.25, 1)", .want = "1.3" },
        .{ .src = "round half down(1.25, 1)", .want = "1.2" },
        .{ .src = "modulo(7, 3)", .want = "1" },
        .{ .src = "modulo(-7, 3)", .want = "2" }, // sign of the divisor
        .{ .src = "modulo(7, -3)", .want = "-2" },
        .{ .src = "modulo(7, 0)", .want = "null" },
        .{ .src = "sqrt(16)", .want = "4" },
        .{ .src = "sqrt(-1)", .want = "null" },
        .{ .src = "exp(0)", .want = "1" },
        .{ .src = "log(1)", .want = "0" },
        .{ .src = "odd(3)", .want = "true" },
        .{ .src = "even(4)", .want = "true" },
        .{ .src = "odd(2)", .want = "false" },
        .{ .src = "odd(2.5)", .want = "null" },
    }, .{});
}

test "M5 list functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "list contains([1, 2], 2)", .want = "true" },
        .{ .src = "count([1, 2, null])", .want = "3" },
        .{ .src = "sublist([1, 2, 3], 2)", .want = "[2, 3]" },
        .{ .src = "sublist([1, 2, 3], 1, 2)", .want = "[1, 2]" },
        .{ .src = "append([1], 2, 3)", .want = "[1, 2, 3]" },
        .{ .src = "concatenate([1], [2, 3])", .want = "[1, 2, 3]" },
        .{ .src = "insert before([1, 3], 1, 0)", .want = "[0, 1, 3]" },
        .{ .src = "remove([1, 2, 3], 2)", .want = "[1, 3]" },
        .{ .src = "reverse([1, 2, 3])", .want = "[3, 2, 1]" },
        .{ .src = "index of([1, 2, 3, 2], 2)", .want = "[2, 4]" },
        .{ .src = "union([1, 2], [2, 3])", .want = "[1, 2, 3]" },
        .{ .src = "distinct values([1, 2, 1, 3])", .want = "[1, 2, 3]" },
        .{ .src = "flatten([[1, 2], [3], [[4]]])", .want = "[1, 2, 3, 4]" }, // fully recursive
        .{ .src = "list replace([1, 2, 3], 2, 9)", .want = "[1, 9, 3]" },
        .{ .src = "list replace([1, 2, 3], function(x) x = 2, 9)", .want = "[1, 9, 3]" },
        .{ .src = "sort([3, 1, 2], function(x, y) x < y)", .want = "[1, 2, 3]" },
        .{ .src = "all([true, true])", .want = "true" },
        .{ .src = "all([])", .want = "true" },
        .{ .src = "any([false, false])", .want = "false" },
        .{ .src = "any([])", .want = "false" },
        .{ .src = "all([true, null])", .want = "null" },
        .{ .src = "any([false, null])", .want = "null" },
    }, .{});
}

test "M5 context functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "get value({a: 1}, \"a\")", .want = "1" },
        .{ .src = "get value({a: 1}, \"b\")", .want = "null" },
        .{ .src = "get entries({a: 1})", .want = "[{key: \"a\", value: 1}]" },
        .{ .src = "context({a: 1})", .want = "{a: 1}" },
        .{ .src = "context put({a: 1, b: 2}, \"a\", 9)", .want = "{a: 9, b: 2}" },
        .{ .src = "context put({a: {b: 1}}, [\"a\", \"b\"], 9)", .want = "{a: {b: 9}}" },
        .{ .src = "context merge({a: 1}, {b: 2})", .want = "{a: 1, b: 2}" },
        .{ .src = "context merge({a: 1}, {a: 3})", .want = "{a: 3}" },
    }, .{});
}

test "M5 conversion and temporal extraction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "number(\"1.5\")", .want = "1.5" },
        .{ .src = "number(\"1.234,5\", \".\", \",\")", .want = "1234.5" },
        .{ .src = "string(1.5)", .want = "\"1.5\"" },
        .{ .src = "string(\"a\")", .want = "\"a\"" },
        .{ .src = "years and months duration(@\"2024-01-15\", @\"2024-03-01\")", .want = "P1M" },
        .{ .src = "years and months duration(@\"2024-01-15\", @\"2025-03-01\")", .want = "P1Y1M" },
        .{ .src = "date(@\"2024-01-15T10:00:00\")", .want = "2024-01-15" },
        .{ .src = "time(@\"2024-01-15T10:30:45\")", .want = "10:30:45" },
        .{ .src = "day of year(@\"2024-03-01\")", .want = "61" }, // leap year
        .{ .src = "day of week(@\"2024-01-15\")", .want = "\"Monday\"" }, // Monday
        .{ .src = "month of year(@\"2024-01-15\")", .want = "\"January\"" },
        .{ .src = "week of year(@\"2024-01-04\")", .want = "1" }, // ISO week 1
        .{ .src = "is(@\"2024-01-15\", @\"2024-01-15\")", .want = "true" },
        .{ .src = "is(1, 1.0)", .want = "true" },
    }, .{});
}

test "M6.3 duration arithmetic and in comparison forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Duration arithmetic
        .{ .src = "10 * @\"P1D\"", .want = "P10D" },
        .{ .src = "@\"P1D\" * 10", .want = "P10D" },
        .{ .src = "24 * @\"PT1H\"", .want = "P1D" },
        .{ .src = "0 * @\"P1D\"", .want = "PT0S" },
        // In comparison forms (open-ended intervals)
        .{ .src = "1 in <= 10", .want = "true" },
        .{ .src = "11 in <= 10", .want = "false" },
        .{ .src = "1 in < 10", .want = "true" },
        .{ .src = "10 in < 10", .want = "false" },
        .{ .src = "5 in >= 3", .want = "true" },
        .{ .src = "2 in > 3", .want = "false" },
        // Null propagation in temporal arithmetic
        .{ .src = "null + @\"P1D\"", .want = "null" },
        .{ .src = "@\"P1D\" * null", .want = "null" },
    }, .{});
}

test "M6.3 date and time datetime overload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        .{ .src = "date and time(@\"2024-01-15T10:30:00\")", .want = "2024-01-15T10:30:00" },
        .{ .src = "date(@\"2024-01-15T10:00:00\")", .want = "2024-01-15" },
        .{ .src = "time(@\"2024-01-15T10:30:45\")", .want = "10:30:45" },
    }, .{});
}

test "M7 DMN indexing semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Negative indexes count from the end.
        .{ .src = "[1,2,3][-1]", .want = "3" },
        .{ .src = "[1,2,3][-3]", .want = "1" },
        .{ .src = "[1,2,3][0]", .want = "null" },
        .{ .src = "[1,2,3][-4]", .want = "null" },
        // Boolean indexes are filters: true = all elements, false = none.
        .{ .src = "[1,2,3][true]", .want = "[1, 2, 3]" },
        .{ .src = "[1,2,3][false]", .want = "[]" },
        .{ .src = "[1,2,3][item >= 2]", .want = "[2, 3]" },
        .{ .src = "true[true]", .want = "[true]" },
        // A non-list operand acts as a one-element list.
        .{ .src = "true[1]", .want = "true" },
        .{ .src = "100[1]", .want = "100" },
        .{ .src = "\"foo\"[1]", .want = "\"foo\"" },
        .{ .src = "date(\"2018-12-08\")[1]", .want = "2018-12-08" },
        .{ .src = "100[2]", .want = "null" },
    }, .{});
}

test "M7 duration scaling truncation and duration division" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Fractional factors truncate toward zero.
        .{ .src = "-2.5 * @\"P1Y11M\"", .want = "-P4Y9M" },
        .{ .src = "@\"P1Y11M\" * -2.5", .want = "-P4Y9M" },
        .{ .src = "@\"P10Y11M\" / 2.5", .want = "P4Y4M" },
        .{ .src = "@\"P10Y11M\" / -2.5", .want = "-P4Y4M" },
        // Duration / duration of the same kind → numeric ratio.
        .{ .src = "@\"P10Y\" / @\"P5Y\"", .want = "2" },
        .{ .src = "@\"P10D\" / @\"P5D\"", .want = "2" },
        .{ .src = "@\"P1Y\" / @\"P1D\"", .want = "null" }, // kind mixing
        .{ .src = "@\"P1D\" / @\"PT0S\"", .want = "null" }, // div by zero
    }, .{});
}

test "M7 membership option forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Comparison-prefixed options.
        .{ .src = "10 in =10", .want = "true" },
        .{ .src = "10 in =11", .want = "false" },
        .{ .src = "10 in !=11", .want = "true" },
        .{ .src = "10 in (!=10)", .want = "false" },
        .{ .src = "10 in (1, < 5, >=10)", .want = "true" },
        .{ .src = "4 in (1, < 5, >=10)", .want = "true" },
        .{ .src = "7 in (1, < 5, >=10)", .want = "false" },
        // Interval option lists (bracketed and paren-wrapped).
        .{ .src = "1 in [[2..4], [1..3]]", .want = "true" },
        .{ .src = "5 in [[2..4], [1..3]]", .want = "false" },
        // List operands as whole options (not element membership).
        .{ .src = "[1,2,3] in [[1,2,3,4], [1,2,3]]", .want = "true" },
        .{ .src = "[1,2,3] in ([1,2,3,4], [1,2,3])", .want = "true" },
        // Single list-valued option stays element membership.
        .{ .src = "2 in [1, 2, 3]", .want = "true" },
    }, .{});
}

test "M8-D misc semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Regex patterns survive FEEL string escapes.
        .{ .src = "replace(\"0123456789\",\"(\\d{3})(\\d{3})(\\d{4})\",\"($1) $2-$3\")", .want = "\"(012) 345-6789\"" },
        // ym duration truncates toward zero in both directions.
        .{ .src = "years and months duration(date(\"2013-08-24\"),date(\"2011-12-22\"))", .want = "-P1Y8M" },
        .{ .src = "years and months duration(date(\"2024-01-15\"), date(\"2024-03-01\"))", .want = "P1M" },
        // List path projection; missing keys yield null elements.
        .{ .src = "[ { x: 1, y: 2 }, { x: 2, y: 3 } ].y", .want = "[2, 3]" },
        .{ .src = "[ { x: 1 } ].y", .want = "[null]" },
        // Filters exclude non-boolean results instead of null-propagating.
        .{ .src = "[ { x: 1 } ][ y > 1 ]", .want = "[]" },
        // Range component properties.
        .{ .src = "[1..10].start", .want = "1" },
        .{ .src = "(1..10].start included", .want = "false" },
        .{ .src = "(<10).end", .want = "10" },
        .{ .src = "(<10).end included", .want = "false" },
        .{ .src = "(<=10).end included", .want = "true" },
        .{ .src = "5 in (<=5)", .want = "true" },
        .{ .src = "6 in (<10)", .want = "true" },
        // Timezone property.
        .{ .src = "date and time(\"2018-12-10T10:30:00@Etc/UTC\").timezone", .want = "\"Etc/UTC\"" },
        .{ .src = "time(\"10:30:00\").timezone", .want = "null" },
    }, .{});
}

test "M8-C ranges and instance of" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Bare range literals in all bracket forms.
        .{ .src = "[1..3]", .want = "[1..3]" },
        .{ .src = "(1..3]", .want = "]1..3]" },
        .{ .src = "range(\"[18..21]\") = [18..21]", .want = "true" },
        .{ .src = "range(\"(18..21]\") = (18..21]", .want = "true" },
        .{ .src = "range(\"]18..21]\") = ]18..21]", .want = "true" },
        .{ .src = "range(\"[18..21[\") = [18..21[", .want = "true" },
        .{ .src = "range(\"[18..21)\") = [18..21)", .want = "true" },
        .{ .src = "range(\" [ 1 .. 3 ] \") = [1..3]", .want = "true" },
        .{ .src = "range(from: \"[1..3]\") = [1..3]", .want = "true" },
        .{ .src = "range(\"[\\\"a\\\"..\\\"c\\\"]\") = [\"a\"..\"c\"]", .want = "true" },
        .{ .src = "range(\"[1..3]\") = [1..4]", .want = "false" },
        // Membership against range values.
        .{ .src = "2 in range(\"[1..3]\")", .want = "true" },
        .{ .src = "4 in range(\"[1..3]\")", .want = "false" },
        .{ .src = "2 in [1..3]", .want = "true" },
        // instance of.
        .{ .src = "@\"2019-03-31\" instance of date", .want = "true" },
        .{ .src = "@\"2019-03-31\" instance of time", .want = "false" },
        .{ .src = "@\"2018-12-08T10:30:11\" instance of date and time", .want = "true" },
        .{ .src = "@\"10:30:11\" instance of time", .want = "true" },
        .{ .src = "1 instance of number", .want = "true" },
        .{ .src = "\"a\" instance of number", .want = "false" },
        .{ .src = "range(\"[1..3]\") instance of range<number>", .want = "true" },
        .{ .src = "range(\"[1..3]\") instance of range<string>", .want = "false" },
        .{ .src = "range(\"[@\\\"1970-01-01\\\"..@\\\"1970-01-02\\\"]\") instance of range<date>", .want = "true" },
        .{ .src = "range(\"[@\\\"P1D\\\"..@\\\"P2D\\\"]\") instance of range<days and time duration>", .want = "true" },
        .{ .src = "range(\"[@\\\"P1Y\\\"..@\\\"P2Y\\\"]\") instance of range<years and months duration>", .want = "true" },
    }, .{});
}

test "M8-A named timezones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Parse + format with zone names (DST-aware offsets internally).
        .{ .src = "string(@\"2011-12-31T10:15:30@Europe/Paris\")", .want = "\"2011-12-31T10:15:30@Europe/Paris\"" },
        .{ .src = "string(time(\"00:01:00@Asia/Dhaka\"))", .want = "\"00:01:00@Asia/Dhaka\"" },
        .{ .src = "date and time(\"2011-12-31T10:15:30.987@Europe/Paris\")", .want = "2011-12-31T10:15:30.987@Europe/Paris" },
        // Arithmetic carries the zone name.
        .{ .src = "string(@\"2021-01-01T10:10:10@Australia/Melbourne\" + @\"P1M\")", .want = "\"2021-02-01T10:10:10@Australia/Melbourne\"" },
        .{ .src = "string(@\"-2021-01-01T10:10:10@Australia/Melbourne\" + @\"P1Y\")", .want = "\"-2020-01-01T10:10:10@Australia/Melbourne\"" },
        // is(): representation equality — zone names participate.
        .{ .src = "is(@\"23:00:50@Australia/Melbourne\", @\"23:00:50@Australia/Melbourne\")", .want = "true" },
        .{ .src = "is(@\"23:00:50@Australia/Melbourne\", @\"23:00:50@Australia/Sydney\")", .want = "false" },
        .{ .src = "is(@\"23:00:50@Australia/Melbourne\", @\"23:00:50+10:00\")", .want = "false" },
        .{ .src = "is(@\"23:00:50@Etc/GMT\", @\"23:00:50Z\")", .want = "false" },
        // Equality is by instant: Melbourne and Sydney share +10 on
        // 2002-04-02 (historical DST ended 2002-03-31).
        .{ .src = "@\"2002-04-02T12:00:00@Australia/Melbourne\" = @\"2002-04-02T12:00:00@Australia/Sydney\"", .want = "true" },
        .{ .src = "time(\"10:30:00@Europe/Paris\") = time(\"10:30:00@Asia/Dhaka\")", .want = "false" },
        .{ .src = "@\"2002-04-02\" = @\"2002-04-02T00:00:00Z\"", .want = "true" }, // TCK: date = midnight datetime
        .{ .src = "@\"2002-04-02\" = @\"2002-04-02T00:00:00+05:00\"", .want = "false" },
        // Cross-zone subtraction uses resolved offsets.
        .{ .src = "@\"2021-01-02T10:10:10@Europe/Paris\" - @\"1995-01-01T10:10:10@Asia/Dhaka\"", .want = "P9498DT5H" },
        // Unknown zones fail to parse → null.
        .{ .src = "time(\"10:30:00@xyz/abc\")", .want = "null" },
        // DST resolution: Melbourne summer +11, winter +10; Paris
        // summer +02, winter +01 (visible via the time offset property).
        .{ .src = "date and time(\"2021-01-01T10:00:00@Australia/Melbourne\").time offset", .want = "PT11H" },
        .{ .src = "date and time(\"2017-08-10T10:20:00@Australia/Melbourne\").time offset", .want = "PT10H" },
        .{ .src = "date and time(\"2011-08-25T10:00:00@Europe/Paris\").time offset", .want = "PT2H" },
        .{ .src = "date and time(\"2011-12-31T10:00:00@Europe/Paris\").time offset", .want = "PT1H" },
    }, .{});
}

test "M7 named arguments, ranges, multi-binding for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Named arguments map onto builtin parameter names.
        .{ .src = "abs(n: -5)", .want = "5" },
        .{ .src = "round up(n:5.5,scale:0)", .want = "6" },
        .{ .src = "day of year(date: @\"2019-09-17\")", .want = "260" },
        .{ .src = "all(list:[true, false, true])", .want = "false" },
        .{ .src = "is(value1: 1, value2: 2)", .want = "false" },
        .{ .src = "substring(string: \"hello\", start position: 2, length: 3)", .want = "\"ell\"" },
        // Range expressions evaluate to integer lists.
        .{ .src = "for i in 2..4 return i", .want = "[2, 3, 4]" },
        .{ .src = "for i in 4..2 return i", .want = "[4, 3, 2]" },
        .{ .src = "count(1..10)", .want = "10" },
        // Multi-binding for: cartesian product, innermost varies fastest.
        .{ .src = "for i in [1,2,3], j in [4,5] return i + j", .want = "[5, 6, 6, 7, 7, 8]" },
        // Builtin fixes.
        .{ .src = "string join([\"a\",\"b\",\"c\"], null)", .want = "\"abc\"" },
        .{ .src = "string join([\"a\",null,\"c\"])", .want = "\"ac\"" },
        .{ .src = "number(\"1,000,000\", \",\", null)", .want = "1000000" },
        .{ .src = "number(\"1.234,5\", \".\", \",\")", .want = "1234.5" },
        .{ .src = "round up(5.5, 6176)", .want = "5.5" },
        .{ .src = "list replace([1,2,3], -1, 4)", .want = "[1, 2, 4]" },
        .{ .src = "list replace([2,4,7,8], function(item, newItem) item < newItem, 5)", .want = "[5, 5, 7, 8]" },
    }, .{});
}

test "M7 temporal properties, is(), datetime overloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Properties (weekday: 1 = Monday .. 7 = Sunday).
        .{ .src = "date(\"2018-12-10\").weekday", .want = "1" },
        .{ .src = "date(\"2018-12-16\").weekday", .want = "7" },
        .{ .src = "date and time(\"2018-12-10T10:30:01\").weekday", .want = "1" },
        .{ .src = "date and time(\"2018-12-10\").hour", .want = "0" },
        .{ .src = "date and time(\"2018-12-10T10:30:00+05:00\").time offset", .want = "PT5H" },
        .{ .src = "date and time(\"2018-12-10T10:30:00\").time offset", .want = "null" },
        // is(): representation equality, not instant equality.
        .{ .src = "is(@\"23:00:50\", @\"23:00:50Z\")", .want = "false" },
        .{ .src = "is(@\"23:00:50Z\", @\"23:00:50+00:00\")", .want = "true" },
        .{ .src = "is(@\"20:00:50+00:00\", @\"21:00:50+01:00\")", .want = "false" },
        .{ .src = "is(@\"2012-12-25\", @\"2012-12-25\")", .want = "true" },
        // Constructor overloads.
        .{ .src = "date and time(\"2012-12-24\")", .want = "2012-12-24T00:00:00" },
        .{ .src = "time(12, 0, 0, null)", .want = "12:00:00" },
        .{ .src = "date and time(date and time(\"2017-08-14T14:25:00\"), time(\"10:50:00\"))", .want = "2017-08-14T10:50:00" },
        // Sub-millisecond precision ignored in equality (XML Schema).
        .{ .src = "time(\"10:30:00.0001\") = time(\"10:30:00.0002\")", .want = "true" },
    }, .{});
}

test "unary tests evaluation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const input7 = (feel.evaluate(alloc, "7", .{}));
    const input_num: feel.Value = if (input7 == .ok) input7.ok else return error.TestUnexpectedResult;
    const input_s = (feel.evaluate(alloc, "\"b\"", .{}));
    const input_str: feel.Value = if (input_s == .ok) input_s.ok else return error.TestUnexpectedResult;

    const unary = [_]struct { src: []const u8, input: feel.Value, want: []const u8 }{
        .{ .src = "-", .input = input_num, .want = "true" },
        .{ .src = "7", .input = input_num, .want = "true" },
        .{ .src = "8", .input = input_num, .want = "false" },
        .{ .src = "> 5", .input = input_num, .want = "true" },
        .{ .src = "< 5", .input = input_num, .want = "false" },
        .{ .src = "? > 5", .input = input_num, .want = "true" },
        .{ .src = ">= 7", .input = input_num, .want = "true" },
        .{ .src = "between 5 and 10", .input = input_num, .want = "true" },
        .{ .src = "in (6..8)", .input = input_num, .want = "true" },
        .{ .src = "in [1, 7, 9]", .input = input_num, .want = "true" },
        .{ .src = "not(5)", .input = input_num, .want = "true" },
        .{ .src = "not(7)", .input = input_num, .want = "false" },
        .{ .src = "\"b\"", .input = input_str, .want = "true" },
        .{ .src = "\"a\", \"b\"", .input = input_str, .want = "true" },
        .{ .src = "\"a\", \"c\"", .input = input_str, .want = "false" },
        .{ .src = "not(\"a\", \"c\")", .input = input_str, .want = "true" },
        .{ .src = "> 5, < 3", .input = input_num, .want = "true" }, // disjunction
    };
    for (unary) |tc| {
        switch (feel.evalUnaryTests(alloc, tc.src, tc.input, .{})) {
            .ok => |v| {
                const got = feel.value.formatValue(alloc, v) catch return error.TestUnexpectedResult;
                std.testing.expectEqualStrings(tc.want, got) catch |e| {
                    std.debug.print("unary `{s}`: want {s}, got {s}\n", .{ tc.src, tc.want, got });
                    return e;
                };
            },
            .lex_error => |d| {
                std.debug.print("lex error in `{s}`: {s}\n", .{ tc.src, d.message });
                return error.TestUnexpectedResult;
            },
            .parse_error => |d| {
                std.debug.print("parse error in `{s}`: {s}\n", .{ tc.src, d.message });
                return error.TestUnexpectedResult;
            },
            .eval_error => |d| {
                std.debug.print("eval error in `{s}`: {s}\n", .{ tc.src, d.message });
                return error.TestUnexpectedResult;
            },
        }
    }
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
            try std.testing.expect(std.mem.indexOf(u8, d.message, "unknown function 'noSuchFn'") != null);
        },
        else => return error.TestUnexpectedResult,
    }
    // Unknown functions are reported even with null arguments.
    switch (feel.evaluate(arena.allocator(), "noSuchFn(null)", .{})) {
        .eval_error => {},
        else => return error.TestUnexpectedResult,
    }
    // decimal backend: window-exceeding literals are literal errors
    // (f64 backend parses them as inf, a known backend difference).
    if (!feel.num.use_f64) switch (feel.evaluate(arena.allocator(), "1e6145", .{})) {
        .parse_error => |d| {
            try std.testing.expect(std.mem.indexOf(u8, d.message, "invalid number") != null);
        },
        else => return error.TestUnexpectedResult,
    };
}

test "temporal literals and arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Literals and rendering.
        .{ .src = "@\"2024-01-15\"", .want = "2024-01-15" },
        .{ .src = "@\"10:30:00\"", .want = "10:30:00" },
        .{ .src = "@\"10:30:00.500\"", .want = "10:30:00.5" },
        .{ .src = "@\"2024-01-15T10:30:00\"", .want = "2024-01-15T10:30:00" },
        .{ .src = "@\"2024-01-15T10:30:00+02:00\"", .want = "2024-01-15T10:30:00+02:00" },
        .{ .src = "@\"2024-01-15T08:30:00Z\"", .want = "2024-01-15T08:30:00+00:00" },
        .{ .src = "@\"P1Y2M\"", .want = "P1Y2M" },
        .{ .src = "@\"P1DT2H30M\"", .want = "P1DT2H30M" },
        .{ .src = "@\"-P1M\"", .want = "-P1M" },
        // Invalid temporal literals are parse errors.
        // Comparisons.
        .{ .src = "@\"2024-01-15\" < @\"2024-02-01\"", .want = "true" },
        .{ .src = "@\"2024-01-15\" = @\"2024-01-15\"", .want = "true" },
        .{ .src = "@\"10:30:00+02:00\" = @\"08:30:00Z\"", .want = "true" }, // same instant
        .{ .src = "@\"P1Y\" = @\"P12M\"", .want = "true" },
        .{ .src = "@\"P1Y\" < @\"P13M\"", .want = "true" },
        // Cross-type operations are null (date-time mixing is not FEEL).
        .{ .src = "@\"2024-01-15\" = @\"10:30:00\"", .want = "false" },
        .{ .src = "@\"2024-01-15\" < @\"10:30:00\"", .want = "null" },
        .{ .src = "@\"P1Y\" + @\"P1D\"", .want = "null" }, // duration kind mixing
        // Date arithmetic.
        .{ .src = "@\"2024-01-31\" + @\"P1M\"", .want = "2024-02-29" }, // day clamped
        .{ .src = "@\"2024-02-29\" + @\"P1Y\"", .want = "2025-02-28" }, // leap clamped
        .{ .src = "@\"2024-01-15\" + @\"P10D\"", .want = "2024-01-25" },
        .{ .src = "@\"2024-01-15\" - @\"P1M\"", .want = "2023-12-15" },
        .{ .src = "@\"2024-03-15\" - @\"2024-01-15\"", .want = "P60D" },
        .{ .src = "-@\"P1Y2M\"", .want = "-P1Y2M" },
        // Time arithmetic wraps within the day.
        .{ .src = "@\"23:30:00\" + @\"PT1H\"", .want = "00:30:00" },
        .{ .src = "@\"00:30:00\" - @\"PT1H\"", .want = "23:30:00" },
        .{ .src = "@\"10:00:00\" + @\"PT90M\"", .want = "11:30:00" },
        // Date-time arithmetic across offsets.
        .{ .src = "@\"2024-01-15T10:30:00+02:00\" + @\"PT1H\"", .want = "2024-01-15T11:30:00+02:00" },
        .{ .src = "@\"2024-01-15T10:30:00+02:00\" - @\"2024-01-15T08:30:00Z\"", .want = "PT0S" },
        // Constructor functions.
        .{ .src = "date(2024, 1, 15)", .want = "2024-01-15" },
        .{ .src = "date(\"2024-01-15\")", .want = "2024-01-15" },
        .{ .src = "time(10, 30, 0)", .want = "10:30:00" },
        .{ .src = "time(\"10:30:00\")", .want = "10:30:00" },
        .{ .src = "date and time(\"2024-01-15T10:30:00\")", .want = "2024-01-15T10:30:00" },
        .{ .src = "date and time(date(\"2024-01-15\"), time(10, 30, 0))", .want = "2024-01-15T10:30:00" },
        .{ .src = "duration(\"P1Y2M\")", .want = "P1Y2M" },
        .{ .src = "duration(\"PT2H\")", .want = "PT2H" },
        // Component attributes.
        .{ .src = "@\"2024-01-15\".year", .want = "2024" },
        .{ .src = "@\"2024-01-15\".month", .want = "1" },
        .{ .src = "@\"10:30:45\".minute", .want = "30" },
        .{ .src = "@\"10:30:45\".second", .want = "45" },
        .{ .src = "@\"P14M\".years", .want = "1" },
        .{ .src = "@\"P14M\".months", .want = "2" },
        .{ .src = "@\"P1DT2H\".days", .want = "1" },
        .{ .src = "@\"P1DT2H\".hours", .want = "2" },
        .{ .src = "@\"2024-01-15\".hour", .want = "null" }, // attribute not on type
        // null propagation into temporal arithmetic.
        .{ .src = "null + @\"P1D\"", .want = "null" },
        .{ .src = "@\"2024-01-15\" = null", .want = "false" },
    }, .{});
    // Invalid date (Feb 30) is a parse error.
    switch (feel.evaluate(arena.allocator(), "@\"2024-02-30\"", .{})) {
        .parse_error => |d| {
            try std.testing.expect(std.mem.indexOf(u8, d.message, "invalid temporal") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "temporal duration and window edge cases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const mustParseError = struct {
        fn f(a: std.mem.Allocator, src: []const u8) !void {
            switch (feel.evaluate(a, src, .{})) {
                .parse_error => {},
                else => return error.TestUnexpectedResult,
            }
        }
    }.f;
    const mustBeNull = struct {
        fn f(a: std.mem.Allocator, src: []const u8) !void {
            switch (feel.evaluate(a, src, .{})) {
                .ok => |v| try std.testing.expectEqualStrings("null", try feel.value.formatValue(a, v)),
                else => return error.TestUnexpectedResult,
            }
        }
    }.f;
    // Malformed durations: parse errors, never crashes.
    try mustParseError(alloc, "@\"PT200000000000000000000000000000S\"");
    try mustParseError(alloc, "@\"P1000000000000000000Y\"");
    try mustParseError(alloc, "@\"P1M1D\""); // calendar + time units mixed
    try mustParseError(alloc, "@\"P1YT\"");
    try mustParseError(alloc, "@\"P1Y1Y\"");
    try mustParseError(alloc, "@\"10:30:00+23:59\""); // offset beyond 14:00
    // datetime + huge (but parseable) duration -> null, not a crash.
    try mustBeNull(alloc, "@\"2024-01-15T00:00:00\" + @\"PT400000000000000000000000S\"");
    try mustBeNull(alloc, "@\"P4611686018427387904M\" + @\"P4611686018427387904M\"");
    // datetime +/- years-months duration (calendar shift keeps clock).
    try checkCases(alloc, &[_]Case{
        .{ .src = "@\"2024-01-15T10:00:00\" + @\"P1Y\"", .want = "2025-01-15T10:00:00" },
        .{ .src = "@\"2024-02-29T12:00:00\" - @\"P1Y\"", .want = "2023-02-28T12:00:00" },
        .{ .src = "@\"10:30:00+14:00\"", .want = "10:30:00+14:00" }, // max offset
    }, .{});
    // Case-insensitive `date and time(...)` builtin.
    try checkCases(alloc, &[_]Case{
        .{ .src = "DATE AND TIME(\"2024-01-15T10:30:00\")", .want = "2024-01-15T10:30:00" },
    }, .{});
}

test "parser depth limit produces diagnostic not crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var src = feel.peg.GrowList(u8).init(alloc);
    const n: usize = 1500;
    var i: usize = 0;
    while (i < n) : (i += 1) try src.append('(');
    try src.append('1');
    i = 0;
    while (i < n) : (i += 1) try src.append(')');
    switch (feel.evaluate(alloc, src.slice(), .{})) {
        .parse_error => |d| {
            try std.testing.expect(std.mem.indexOf(u8, d.message, "too deep") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "diagnostics render source line with caret" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    switch (feel.evaluate(alloc, "if a then 1", .{})) {
        .parse_error => |d| {
            const rendered = try feel.renderDiagnostic(alloc, d);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "line 1, col 11") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "| if a then 1") != null);
            try std.testing.expect(std.mem.indexOf(u8, rendered, "          ^") != null);
        },
        else => return error.TestUnexpectedResult,
}
}

test "M8 unicode escapes, builtins, named args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // FEEL Unicode escapes: \uXXXX, \UXXXXXX, surrogate pairs.
        .{ .src = "string length(\"\\u0009\")", .want = "1" },
        .{ .src = "string length(\"\\U01F40E\")", .want = "1" },
        .{ .src = "\"\\U01F40E\" = \"\u{1F40E}\"", .want = "true" },
        .{ .src = "string length(\"\\uD83D\\uDCA9\")", .want = "1" },
        // Aggregate functions.
        .{ .src = "mode([6, 3, 9, 6, 6])", .want = "[6]" },
        .{ .src = "mode([3, 6, 1, 9, 6, 1, 3])", .want = "[1, 3, 6]" },
        .{ .src = "stddev([2, 4, 7, 5]) > 2.08 and stddev([2, 4, 7, 5]) < 2.09", .want = "true" },
        // context() conversions and merge of a single list.
        .{ .src = "context({key:\"a\", value:1})", .want = "{a: 1}" },
        .{ .src = "context(entries: [{key:\"a\", value:1, ignored: \"foo\"}])", .want = "{a: 1}" },
        .{ .src = "context merge([{\"a\": 1}])", .want = "{a: 1}" },
        // Day / month names.
        .{ .src = "day of week(@\"2019-09-17\")", .want = "\"Tuesday\"" },
        .{ .src = "month of year(@\"2019-09-17\")", .want = "\"September\"" },
        // ISO week number: year-boundary weeks.
        .{ .src = "week of year(@\"2003-12-29\")", .want = "1" },
        .{ .src = "week of year(@\"2019-09-17\")", .want = "38" },
        // Fractional seconds and 24:00:00.
        .{ .src = "time(12, 59, 1.3)", .want = "12:59:01.3" },
        .{ .src = "@\"2021-01-01T24:00:00\" + @\"PT1S\"", .want = "2021-01-02T00:00:01" },
        // date - date-time (date as midnight UTC) and duration abs.
        .{ .src = "@\"2021-01-02T10:10:10+01:00\" - @\"2021-01-01\"", .want = "P1DT9H10M10S" },
        .{ .src = "abs(duration(\"-P1D\"))", .want = "P1D" },
        // List path projection, filter exclusion, replace fractional pos.
        .{ .src = "[ { x: 1, y: 2 }, { x: 2, y: 3 } ].y", .want = "[2, 3]" },
        .{ .src = "[ { x: 1 } ][ y > 1 ]", .want = "[]" },
        .{ .src = "list replace([1,2,3], 2.5, 4)", .want = "[1, 4, 3]" },
        // Cross-type equality.
        .{ .src = "@\"2002-04-02\" = @\"2002-04-02T00:00:00Z\"", .want = "true" },
        .{ .src = "duration(\"P0D\") = duration(\"P0Y\")", .want = "true" },
        .{ .src = "count = count", .want = "true" },
        .{ .src = "max = mean", .want = "false" },
    }, .{});
}

test "M8-H prefix ranges, offset seconds, backrefs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try checkCases(arena.allocator(), &[_]Case{
        // Comparison-prefix range literals: properties and membership.
        .{ .src = "(>= 10).start included", .want = "true" },
        .{ .src = "(>= 10).start", .want = "10" },
        .{ .src = "(>= 10).end", .want = "null" },
        .{ .src = "(= 10).start", .want = "10" },
        .{ .src = "(= 10).end included", .want = "true" },
        .{ .src = "(!= 10).start included", .want = "false" },
        .{ .src = "5 in (!= 10)", .want = "true" },
        .{ .src = "10 in (!= 10)", .want = "false" },
        .{ .src = "12 in (> 10)", .want = "true" },
        .{ .src = "(< 10) = (null..10)", .want = "false" },
        .{ .src = "(= 10) = [10..10]", .want = "false" },
        .{ .src = "(= 10) = (= 10)", .want = "true" },
        // Offset seconds.
        .{ .src = "string(time(11, 59, 45, duration(\"PT2H45M55S\")))", .want = "\"11:59:45+02:45:55\"" },
        .{ .src = "time(date(\"2017-08-10\"))", .want = "00:00:00+00:00" },
        // Decimal with named args and fractional scale.
        .{ .src = "decimal(n:15/7,scale:3)", .want = "2.143" },
        .{ .src = "decimal(1/3, 2.5)", .want = "0.33" },
        // Date ranges.
        .{ .src = "for i in @\"1980-01-01\"..@\"1980-01-03\" return i", .want = "[1980-01-01, 1980-01-02, 1980-01-03]" },
        .{ .src = "count(@\"1980-01-01\"..@\"1980-01-03\")", .want = "3" },
        // Regex backreferences.
        .{ .src = "matches(\"aA\", \"(a)\\1\", \"i\")", .want = "true" },
        .{ .src = "index of([1, 2, 3], 9)", .want = "null" },
    }, .{});
}
