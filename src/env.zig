//! Variable environment: an immutable slice of bindings, extended by
//! copying (persistent style). Cheap at CLI scale and free of hash-map
//! API churn.

const std = @import("std");
const value = @import("value.zig");

pub const Env = struct {
    entries: []const value.Entry = &[_]value.Entry{},

    pub fn lookup(self: Env, key: []const u8) ?value.Value {
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            const e = self.entries[i];
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn with(self: Env, alloc: std.mem.Allocator, key: []const u8, val: value.Value) !Env {
        const entries = try alloc.alloc(value.Entry, self.entries.len + 1);
        @memcpy(entries[0..self.entries.len], self.entries);
        entries[self.entries.len] = .{ .key = key, .value = val };
        return .{ .entries = entries };
    }
};

test "env lookup and extension" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const e0 = Env{};
    try std.testing.expectEqual(@as(?value.Value, null), e0.lookup("x"));
    const e1 = try e0.with(alloc, "x", .{ .number = 1 });
    const e2 = try e1.with(alloc, "x", .{ .number = 2 });
    try std.testing.expectEqual(@as(f64, 2), e2.lookup("x").?.number);
    try std.testing.expectEqual(@as(f64, 1), e1.lookup("x").?.number);
}
