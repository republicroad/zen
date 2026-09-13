//! FEEL runtime values and their literal rendering.

const std = @import("std");
const peg = @import("peg.zig");

pub const Entry = struct {
    key: []const u8,
    value: Value,
};

pub const Value = union(enum) {
    null_v,
    bool_v: bool,
    number: f64,
    string: []const u8,
    list: []const Value,
    context: []const Entry,

    pub const null_value: Value = .null_v;
};

pub fn isTruthyish(v: Value) ?bool {
    return switch (v) {
        .bool_v => |b| b,
        else => null,
    };
}

/// FEEL equality: total, never null. `null = null` is true; values of
/// different types are unequal.
pub fn valuesEqual(a: Value, b: Value) bool {
    if (a == .null_v and b == .null_v) return true;
    if (a == .null_v or b == .null_v) return false;
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null_v => true,
        .bool_v => |x| x == b.bool_v,
        .number => |x| x == b.number,
        .string => |x| std.mem.eql(u8, x, b.string),
        .list => |x| listEqual(x, b.list),
        .context => |x| contextEqual(x, b.context),
    };
}

fn listEqual(a: []const Value, b: []const Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!valuesEqual(x, y)) return false;
    }
    return true;
}

fn contextEqual(a: []const Entry, b: []const Entry) bool {
    if (a.len != b.len) return false;
    for (a) |ea| {
        var found = false;
        for (b) |eb| {
            if (std.mem.eql(u8, ea.key, eb.key)) {
                if (!valuesEqual(ea.value, eb.value)) return false;
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// Ordering for `< <= > >=`: null when either side is null or the types
/// are not comparable (numbers with numbers, strings with strings).
pub fn compare(a: Value, b: Value) ?std.math.Order {
    if (a == .number and b == .number) return std.math.order(a.number, b.number);
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    return null;
}

pub fn formatValue(alloc: std.mem.Allocator, v: Value) ![]const u8 {
    var out = peg.GrowList(u8).init(alloc);
    try writeValue(&out, v, 0);
    return out.slice();
}

fn writeNumber(out: *peg.GrowList(u8), n: f64) !void {
    const s = try std.fmt.allocPrint(out.alloc, "{d}", .{n});
    try out.appendSlice(s);
}

fn writeValue(out: *peg.GrowList(u8), v: Value, depth: u32) !void {
    if (depth > 32) {
        try out.appendSlice("...");
        return;
    }
    switch (v) {
        .null_v => try out.appendSlice("null"),
        .bool_v => |b| try out.appendSlice(if (b) "true" else "false"),
        .number => |n| try writeNumber(out, n),
        .string => |s| {
            try out.append('"');
            for (s) |c| {
                switch (c) {
                    '"' => try out.appendSlice("\\\""),
                    '\\' => try out.appendSlice("\\\\"),
                    '\n' => try out.appendSlice("\\n"),
                    '\r' => try out.appendSlice("\\r"),
                    '\t' => try out.appendSlice("\\t"),
                    else => try out.append(c),
                }
            }
            try out.append('"');
        },
        .list => |items| {
            try out.append('[');
            for (items, 0..) |item, i| {
                if (i > 0) try out.appendSlice(", ");
                try writeValue(out, item, depth + 1);
            }
            try out.append(']');
        },
        .context => |entries| {
            try out.append('{');
            for (entries, 0..) |e, i| {
                if (i > 0) try out.appendSlice(", ");
                try out.appendSlice(e.key);
                try out.appendSlice(": ");
                try writeValue(out, e.value, depth + 1);
            }
            try out.append('}');
        },
    }
}

test "value equality and rendering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expect(valuesEqual(.{ .number = 1 }, .{ .number = 1 }));
    try std.testing.expect(valuesEqual(.null_v, .null_v));
    try std.testing.expect(!valuesEqual(.null_v, .{ .number = 0 }));
    const s = try formatValue(alloc, .{ .list = &[_]Value{ .{ .number = 1 }, .{ .string = "a" } } });
    try std.testing.expectEqualStrings("[1, \"a\"]", s);
}
