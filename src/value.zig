//! FEEL runtime values, the variable environment, and literal rendering.
//! Env lives here (not in env.zig) so that function values can capture it
//! without a circular type dependency.

const std = @import("std");
const ast = @import("ast.zig");
const num = @import("num.zig");
const temporal = @import("temporal.zig");
const peg = @import("peg.zig");

pub const Number = num.Impl.Number;

pub const Entry = struct {
    key: []const u8,
    value: Value,
};

/// Immutable slice-of-bindings environment, extended by copying
/// (persistent style). `patch` exists for the two-phase context-literal
/// evaluation: function literals capture a copy of the same backing
/// slice, so in-place slot updates become visible to them.
pub const Env = struct {
    entries: []const Entry = &[_]Entry{},

    /// Last-wins lookup (consistent with duplicate-key handling everywhere).
    pub fn lookup(self: Env, key: []const u8) ?Value {
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            const e = self.entries[i];
            if (std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn with(self: Env, alloc: std.mem.Allocator, key: []const u8, val: Value) !Env {
        const entries = try alloc.alloc(Entry, self.entries.len + 1);
        @memcpy(entries[0..self.entries.len], self.entries);
        entries[self.entries.len] = .{ .key = key, .value = val };
        return .{ .entries = entries };
    }

    /// In-place update of the last binding for `key`. Only used on slots
    /// created by `with` during the declare phase of a context literal.
    pub fn patch(self: Env, key: []const u8, val: Value) void {
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.entries[i].key, key)) {
                const slot: *Entry = @constCast(&self.entries[i]);
                slot.value = val;
                return;
            }
        }
    }
};

/// A user-defined function value: parameters, the body AST (arena-owned,
/// immutable) and the captured definition environment.
pub const Function = struct {
    params: []const []const u8,
    body: *const ast.Node,
    env: Env,
    // Set for references to builtin functions; equality compares the
    // name so `count = count` holds while `max = mean` does not.
    builtin: []const u8 = "",
};

pub const Value = union(enum) {
    null_v,
    bool_v: bool,
    number: Number,
    string: []const u8,
    list: []const Value,
    context: []const Entry,
    function: Function,
    date: temporal.Date,
    time: temporal.Time,
    datetime: temporal.DateTime,
    duration_ym: temporal.DurYM,
    duration_dt: temporal.DurDT,
    range: *const RangeValue,

    pub const null_value: Value = .null_v;
};

/// First-class FEEL range (`[18..21]`, `(a..b]`, …) — open flags choose
/// the bracket forms; `]a..b]` and `[a..b[` are the alt-notation pairs.
pub const RangeValue = struct {
    start: Value,
    end: Value,
    open_start: bool,
    open_end: bool,
    // Comparison-prefix origin ((<10), (=x), ...); none for bracket forms.
    prefix: ast.Prefix = .none,
};

/// membership of `v` in a range value; null when incomparable.
pub fn rangeContains(r: *const RangeValue, v: Value) ?bool {
    // (!=x): everything except the bound itself.
    if (r.prefix == .neq) return !valuesEqual(v, r.start);
    var lo_ok = true;
    if (r.start != .null_v) {
        const c = compare(v, r.start) orelse return null;
        lo_ok = if (r.open_start) c == .gt else c != .lt;
    }
    var hi_ok = true;
    if (r.end != .null_v) {
        const c = compare(r.end, v) orelse return null;
        hi_ok = if (r.open_end) c == .gt else c != .lt;
    }
    return lo_ok and hi_ok;
}

pub fn isTruthyish(v: Value) ?bool {
    return switch (v) {
        .bool_v => |b| b,
        else => null,
    };
}

/// FEEL equality: total, never null. `null = null` is true; values of
/// different types are unequal. Function values never compare equal.
/// Midnight (no nanos) with absent or zero offset.
fn dateEqDatetimeMidnight(d: temporal.Date, dt: temporal.DateTime) bool {
    return dt.days == d.days and dt.secs_of_day == 0 and dt.nanos == 0 and
        (dt.offset_min == null or dt.offset_min.? == 0);
}

pub fn valuesEqual(a: Value, b: Value) bool {
    if (a == .function and b == .function) {
        // Builtin references compare by name; user functions never equal.
        const ba = a.function.builtin;
        const bb = b.function.builtin;
        if (ba.len > 0 and bb.len > 0) return std.mem.eql(u8, ba, bb);
        return false;
    }
    if (a == .function or b == .function) return false;
    if (a == .null_v and b == .null_v) return true;
    if (a == .null_v or b == .null_v) return false;
    // date == date-time at midnight with no/zero offset (TCK 0068).
    if (a == .date and b == .datetime) return dateEqDatetimeMidnight(a.date, b.datetime);
    if (a == .datetime and b == .date) return dateEqDatetimeMidnight(b.date, a.datetime);
    // Zero durations are equal across kinds (P0D = P0Y).
    if ((a == .duration_ym and b == .duration_dt) or (a == .duration_dt and b == .duration_ym)) {
        const az = if (a == .duration_ym) a.duration_ym.months == 0 else a.duration_dt.total_nanos == 0;
        const bz = if (b == .duration_ym) b.duration_ym.months == 0 else b.duration_dt.total_nanos == 0;
        return az and bz;
    }
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    if (temporalValueOf(a) != null) return temporal.eql(temporalValueOf(a).?, temporalValueOf(b).?);
    return switch (a) {
        .null_v => true,
        .bool_v => |x| x == b.bool_v,
        .number => |x| num.Impl.eql(x, b.number),
        .string => |x| std.mem.eql(u8, x, b.string),
        .list => |x| listEqual(x, b.list),
        .context => |x| contextEqual(x, b.context),
        .range => |x| {
            const r = b.range;
            return x.prefix == r.prefix and x.open_start == r.open_start and
                x.open_end == r.open_end and
                valuesEqual(x.start, r.start) and valuesEqual(x.end, r.end);
        },
        .function => false,
        .date, .time, .datetime, .duration_ym, .duration_dt => unreachable,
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

/// Ordering for `< <= > >=`: null when either side is null, not
/// comparable (numbers with numbers, strings with strings), or NaN.
pub fn compare(a: Value, b: Value) ?std.math.Order {
    if (a == .number and b == .number) return num.Impl.compare(a.number, b.number);
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    if (temporalValueOf(a) != null and temporalValueOf(b) != null) {
        return temporal.compare(temporalValueOf(a).?, temporalValueOf(b).?);
    }
    return null;
}

fn temporalValueOf(v: Value) ?temporal.Value {
    return switch (v) {
        .date => |d| .{ .date = d },
        .time => |t| .{ .time = t },
        .datetime => |dt| .{ .datetime = dt },
        .duration_ym => |d| .{ .ym = d },
        .duration_dt => |d| .{ .dt = d },
        else => null,
    };
}

pub fn formatValue(alloc: std.mem.Allocator, v: Value) ![]const u8 {
    var out = peg.GrowList(u8).init(alloc);
    try writeValue(&out, v, 0);
    return out.slice();
}

fn writeNumber(out: *peg.GrowList(u8), n: Number) !void {
    const s = try num.Impl.format(out.alloc, n);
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
        .function => try out.appendSlice("function"),
        .date => |d| try out.appendSlice(try temporal.formatDate(out.alloc, d)),
        .time => |t| try out.appendSlice(try temporal.formatTime(out.alloc, t)),
        .datetime => |dt| try out.appendSlice(try temporal.formatDateTime(out.alloc, dt)),
        .duration_ym => |d| try out.appendSlice(try temporal.formatYM(out.alloc, d)),
        .duration_dt => |d| try out.appendSlice(try temporal.formatDT(out.alloc, d)),
        .range => |r| {
            // Canonical rendering: [a..b] / ]a..b] / [a..b) / ]a..b).
            try out.append(if (r.open_start) ']' else '[');
            try writeValue(out, r.start, depth + 1);
            try out.appendSlice("..");
            try writeValue(out, r.end, depth + 1);
            try out.append(if (r.open_end) ')' else ']');
        },
    }
}

test "value equality and rendering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const one = num.Impl.fromUsize(1);
    try std.testing.expect(valuesEqual(.{ .number = one }, .{ .number = one }));
    try std.testing.expect(valuesEqual(.null_v, .null_v));
    try std.testing.expect(!valuesEqual(.null_v, .{ .number = num.Impl.zero }));
    const s = try formatValue(alloc, .{ .list = &[_]Value{ .{ .number = one }, .{ .string = "a" } } });
    try std.testing.expectEqualStrings("[1, \"a\"]", s);
    const f = try formatValue(alloc, .{ .function = .{
        .params = &[_][]const u8{"x"},
        .body = undefined,
        .env = .{},
    } });
    try std.testing.expectEqualStrings("function", f);
}

test "env lookup, extension, patch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const e0 = Env{};
    try std.testing.expectEqual(@as(?Value, null), e0.lookup("x"));
    const e1 = try e0.with(alloc, "x", .{ .number = num.Impl.fromUsize(1) });
    const e2 = try e1.with(alloc, "x", .{ .number = num.Impl.fromUsize(2) });
    try std.testing.expect(valuesEqual(e2.lookup("x").?, .{ .number = num.Impl.fromUsize(2) }));
    try std.testing.expect(valuesEqual(e1.lookup("x").?, .{ .number = num.Impl.fromUsize(1) }));
    e2.patch("x", .{ .number = num.Impl.fromUsize(9) });
    try std.testing.expect(valuesEqual(e2.lookup("x").?, .{ .number = num.Impl.fromUsize(9) }));
}
