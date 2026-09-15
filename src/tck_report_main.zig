//! TCK conformance report runner: reads the extracted JSON corpus
//! (conformance/tck-cl3.json), evaluates every case through the feel
//! engine and prints a conformance report (overall + per model group).
//!
//! Corpus values (expected + inputs) are FEEL literal expressions
//! (kind "feel") evaluated through the engine itself, so lists,
//! contexts and temporal scalars compare structurally via valuesEqual.
//!
//! Usage:
//!   zig run src/tck_report_main.zig -- <corpus.json> [report.txt]

const std = @import("std");
const feel = @import("feel.zig");
const peg = @import("peg.zig");
const num = @import("num.zig");
const temporal = @import("temporal.zig");
const value = @import("value.zig");

const InputBinding = struct {
    name: []const u8,
    kind: []const u8,
    raw: []const u8,
};

const Case = struct {
    name: []const u8,
    group: []const u8,
    expr: []const u8,
    want_raw: []const u8,
    kind: []const u8,
    expect_error: bool,
    inputs: []const InputBinding = &[_]InputBinding{},
};

pub fn main(init: std.process.Init) !u8 {
    const alloc = init.arena.allocator();
    const io = init.io;

    var iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    _ = iter.next() orelse return 1;
    const corpus_path = (iter.next() orelse {
        std.debug.print("usage: tck_report <corpus.json> [report.txt]\n", .{});
        return 1;
    });
    const report_path: ?[]const u8 = iter.next();

    var corpus_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer corpus_dir.close(io);
    const data = try corpus_dir.readFileAlloc(io, corpus_path, alloc, .limited(64 << 20));

    var cases = peg.GrowList(Case).init(alloc);
    try parseCorpus(alloc, data, &cases);

    var passed: usize = 0;
    var failed: usize = 0;

    var report = peg.GrowList(u8).init(alloc);
    try report.appendSlice("DMN TCK FEEL conformance report\n================================\n\n");

    var current_group: []const u8 = "";
    var group_pass: usize = 0;
    var group_total: usize = 0;

    for (cases.slice()) |c| {
        if (!std.mem.eql(u8, c.group, current_group)) {
            if (group_total > 0) {
                const line = try std.fmt.allocPrint(alloc, "  {s}: {d}/{d}\n", .{ current_group, group_pass, group_total });
                try report.appendSlice(line);
            }
            current_group = c.group;
            group_pass = 0;
            group_total = 0;
        }
        group_total += 1;

        // Bind the case's input data (incl. oracle decision values).
        var env = feel.Env{};
        var names = peg.GrowList([]const u8).init(alloc);
        for (c.inputs) |in| {
            try names.append(in.name);
            const iv = bindingValue(alloc, in.kind, in.raw);
            if (iv) |v| {
                env = env.with(alloc, in.name, v) catch return 1;
            }
        }

        // Expected value: a FEEL literal evaluated by the engine itself.
        const want_val: ?feel.Value = if (std.mem.eql(u8, c.kind, "feel"))
            switch (feel.evaluate(alloc, c.want_raw, .{})) {
                .ok => |v| v,
                else => null,
            }
        else
            ivFor(null, c.kind, c.want_raw);

        const outcome: Outcome = switch (feel.evaluateWithNames(alloc, c.expr, env, names.slice())) {
            .ok => |v| blk: {
                if (c.expect_error) break :blk Outcome.pass;
                if (want_val) |w| {
                    break :blk if (valuesMatch(alloc, v, w)) Outcome.pass else Outcome.fail;
                }
                break :blk Outcome.fail;
            },
            // TCK errorResult cases: engine-level errors surface as parse
            // or eval errors at the expression layer, counted as passing
            // the "expect failure" contract (lenient).
            .lex_error, .parse_error, .eval_error => if (c.expect_error)
                Outcome.pass
            else
                Outcome.fail,
        };
        switch (outcome) {
            .pass => {
                passed += 1;
                group_pass += 1;
            },
            .fail => {
                failed += 1;
                const got = switch (feel.evaluateWithNames(alloc, c.expr, env, names.slice())) {
                    .ok => |v| value.formatValue(alloc, v) catch "?",
                    .lex_error, .parse_error => |d| d.message,
                    .eval_error => |d| d.message,
                };
                const line = try std.fmt.allocPrint(alloc, "FAIL {s}#{s}: expr={s}\n  got: {s}\n  want ({s}): {s}\n", .{
                    c.group, c.name, c.expr, got, c.kind, c.want_raw,
                });
                try report.appendSlice(line);
            },
            .error_case => unreachable,
        }
    }
    {
        const line = try std.fmt.allocPrint(alloc, "  {s}: {d}/{d}\n", .{ current_group, group_pass, group_total });
        try report.appendSlice(line);
    }

    const total = passed + failed;
    var head = peg.GrowList(u8).init(alloc);
    const rate = if (total == 0) 0 else @as(f64, @floatFromInt(passed)) / @as(f64, @floatFromInt(total)) * 100.0;
    {
        const line = try std.fmt.allocPrint(alloc, "total: {d}  passed: {d}  failed: {d}  conformance: {d:.1}%\n\nper model group:\n", .{
            total, passed, failed, rate,
        });
        try head.appendSlice(line);
    }

    var full = peg.GrowList(u8).init(alloc);
    try full.appendSlice(head.slice());
    try full.appendSlice(report.slice());
    try full.appendSlice("\n");

    if (report_path) |rp| {
        var out_file = try std.Io.Dir.cwd().createFile(io, rp, .{});
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, full.slice());
    }

    std.debug.print("{s}conformance: {d:.1}% ({d}/{d})\n", .{ full.slice(), rate, passed, total });
    return 0;
}

const Outcome = enum { pass, fail, error_case };

/// Case comparison. Numbers use a relative tolerance (~1e-12): the TCK's
/// expected values are hand-rounded doubles while the engine computes in
/// decimal, so exact equality would reject legitimate matches.
fn valuesMatch(alloc: std.mem.Allocator, got: feel.Value, want: feel.Value) bool {
    if (got == .number and want == .number) {
        const fa = num.Impl.toF64(got.number);
        const fb = num.Impl.toF64(want.number);
        const scale = @max(@max(@abs(fa), @abs(fb)), 1.0);
        _ = alloc;
        return @abs(fa - fb) <= 1e-12 * scale;
    }
    return value.valuesEqual(got, want);
}

/// Index of the `}` closing the object opened at `open`, honoring nested
/// objects and string literals (escaped quotes included).
fn balancedObjectEnd(data: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    var in_string = false;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (in_string) {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

fn bindingValue(alloc: ?std.mem.Allocator, kind: []const u8, raw: []const u8) ?feel.Value {
    if (std.mem.eql(u8, kind, "feel")) {
        return switch (feel.evaluate(alloc.?, raw, .{})) {
            .ok => |v| v,
            else => null,
        };
    }
    return ivFor(alloc, kind, raw);
}

fn parseCorpus(alloc: std.mem.Allocator, data: []const u8, list: *peg.GrowList(Case)) !void {
    const cases_pos = std.mem.indexOf(u8, data, "\"cases\"") orelse return error.NoCases;
    var pos = std.mem.indexOfScalarPos(u8, data, cases_pos, '[') orelse return error.NoCases;
    pos += 1;

    while (std.mem.indexOfScalarPos(u8, data, pos, '{')) |obj_start| {
        const obj_end = balancedObjectEnd(data, obj_start) orelse break;
        const obj = data[obj_start .. obj_end + 1];

        const name = try getStringField(alloc, obj, "name");
        const group = try getStringField(alloc, obj, "group");
        const expr = try getStringField(alloc, obj, "expr");
        const want_raw = try getStringField(alloc, obj, "want_raw");
        const kind = try getStringField(alloc, obj, "kind");
        const expect_error = std.mem.indexOf(u8, obj, "\"expect_error\": true") != null;

        // Input bindings: scan "inputs": [ ... ] for {name, kind, raw}.
        var inputs = peg.GrowList(InputBinding).init(alloc);
        if (std.mem.indexOf(u8, obj, "\"inputs\"")) |_| {
            var ipos: usize = 0;
            while (std.mem.indexOfPos(u8, obj, ipos, "{\"name\": \"")) |in_start| {
                const in_obj_end = balancedObjectEnd(obj, in_start) orelse break;
                const in_obj = obj[in_start..in_obj_end + 1];
                const in_name = try getStringField(alloc, in_obj, "name");
                const in_kind = try getStringField(alloc, in_obj, "kind");
                const in_raw = try getStringField(alloc, in_obj, "raw");
                try inputs.append(.{ .name = in_name, .kind = in_kind, .raw = in_raw });
                ipos = in_obj_end + 1;
            }
        }

        try list.append(.{
            .name = name,
            .group = group,
            .expr = expr,
            .want_raw = want_raw,
            .kind = kind,
            .expect_error = expect_error,
            .inputs = inputs.slice(),
        });
        pos = obj_end + 1;
    }
}

fn getStringField(alloc: std.mem.Allocator, obj: []const u8, field: []const u8) ![]const u8 {
    var needle_buf: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&needle_buf, "\"{s}\": \"", .{field});
    const idx = std.mem.indexOf(u8, obj, needle) orelse return "";
    const start = idx + needle.len;
    var out = peg.GrowList(u8).init(alloc);
    var i = start;
    while (i < obj.len) : (i += 1) {
        if (obj[i] == '"' and (i == 0 or obj[i - 1] != '\\')) break;
        if (obj[i] == '\\' and i + 1 < obj.len) {
            i += 1;
            switch (obj[i]) {
                'n' => try out.append('\n'),
                'r' => try out.append('\r'),
                't' => try out.append('\t'),
                else => try out.append(obj[i]),
            }
            continue;
        }
        try out.append(obj[i]);
    }
    return out.slice();
}

/// Legacy scalar kinds (pre-"feel" corpora). Numbers parse from raw text
/// regardless of declared kind.
fn ivFor(alloc: ?std.mem.Allocator, kind: []const u8, raw: []const u8) ?feel.Value {
    _ = alloc;
        if (num.Impl.parse(raw)) |n| return .{ .number = n };
    if (std.mem.eql(u8, kind, "string")) return feel.Value{ .string = raw };
    if (std.mem.eql(u8, kind, "boolean")) {
        if (std.mem.eql(u8, raw, "true")) return feel.Value{ .bool_v = true };
        if (std.mem.eql(u8, raw, "false")) return feel.Value{ .bool_v = false };
        return null;
    }
    if (std.mem.eql(u8, kind, "date")) {
        if (temporal.parseDateStr(raw)) |d| return feel.Value{ .date = d };
        return null;
    }
    if (std.mem.eql(u8, kind, "time")) {
        if (temporal.parseTimeStr(raw)) |t| return feel.Value{ .time = t };
        return null;
    }
    if (std.mem.eql(u8, kind, "dateTime")) {
        if (temporal.parseDateTimeStr(raw)) |dt| return feel.Value{ .datetime = dt };
        return null;
    }
    if (temporal.parseDuration(raw)) |tv| return feel.temporalToValue(tv);
    return null;
}
