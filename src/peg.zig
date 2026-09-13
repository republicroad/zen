//! Packrat PEG engine primitives: the memoization table, the set of
//! grammar rules, and a tiny growable list used across the parser.
//!
//! Route A per docs/feel-in-zig.md: grammar rules are written as plain
//! functions over a token cursor and memoized on (rule, token position).

const std = @import("std");
pub const ast = @import("ast.zig");

pub const Rule = enum {
    expression,
    or_expr,
    and_expr,
    comparison,
    additive,
    multiplicative,
    unary,
    power,
    postfix,
    primary,
    interval,
    in_rhs,
    in_item,
    list,
    context,
};

pub const Key = struct {
    rule: Rule,
    pos: u32,
};

pub const Result = struct {
    ok: bool,
    /// Token cursor after a successful match (used to restore on memo hit).
    end_pos: u32,
    node: ?*ast.Node = null,
};

pub const Memo = std.AutoHashMap(Key, Result);

/// Minimal growable array with explicit allocator per append. Written by
/// hand to stay stable across Zig std-lib API revisions (ArrayList's
/// managed/unmanaged split).
pub fn GrowList(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []T = &[_]T{},
        len: usize = 0,
        alloc: std.mem.Allocator,

        pub fn init(alloc: std.mem.Allocator) Self {
            return .{ .alloc = alloc };
        }

        pub fn append(self: *Self, item: T) !void {
            if (self.len == self.items.len) {
                const new_cap: usize = if (self.items.len == 0) 8 else self.items.len * 2;
                const grown = try self.alloc.alloc(T, new_cap);
                @memcpy(grown[0..self.len], self.items[0..self.len]);
                self.items = grown;
            }
            self.items[self.len] = item;
            self.len += 1;
        }

        pub fn appendSlice(self: *Self, items: []const T) !void {
            for (items) |item| try self.append(item);
        }

        pub fn slice(self: *const Self) []T {
            return self.items[0..self.len];
        }
    };
}

test "grow list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gl = GrowList(u32).init(arena.allocator());
    var i: u32 = 0;
    while (i < 20) : (i += 1) try gl.append(i * 3);
    try std.testing.expectEqual(@as(usize, 20), gl.len);
    try std.testing.expectEqual(@as(u32, 57), gl.slice()[19]);
}
