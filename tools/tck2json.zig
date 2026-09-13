//! TCK corpus converter: walks a DMN TCK test-case directory and emits a
//! JSON conformance corpus for the `feel` engine.
//!
//! For each `<sub>/yyy-test-NN.xml` + `yyy.dmn` pair it extracts, per
//! `<testCase>`: the referenced decision's FEEL literal expression (from
//! the model) and the expected value (from the test XML), emitting:
//!
//!   {"source", "cases": [{"name","group","expr","want_raw","kind","expect_error"}]}
//!
//! Decisions without a literal expression (e.g. decision tables) are
//! skipped. Usage:
//!   zig run tools/tck2json.zig -- <tck-dir> <out.json>
//!
//! Uses the Zig 0.16 std.Io API (openDir/walk/readFileAlloc take `io`).

const std = @import("std");

fn GrowList(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []T = &[_]T{},
        len: usize = 0,
        alloc: std.mem.Allocator,

        fn init(alloc: std.mem.Allocator) Self {
            return .{ .alloc = alloc };
        }
        fn append(self: *Self, item: T) !void {
            if (self.len == self.items.len) {
                const cap: usize = if (self.items.len == 0) 8 else self.items.len * 2;
                const grown = try self.alloc.alloc(T, cap);
                @memcpy(grown[0..self.len], self.items[0..self.len]);
                self.items = grown;
            }
            self.items[self.len] = item;
            self.len += 1;
        }
        fn appendSlice(self: *Self, items: []const T) !void {
            for (items) |x| try self.append(x);
        }
        fn slice(self: *const Self) []T {
            return self.items[0..self.len];
        }
    };
}

const Case = struct {
    name: []const u8,
    group: []const u8,
    expr: []const u8,
    want_raw: []const u8,
    kind: []const u8,
    expect_error: bool,
};

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    var iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    _ = iter.next() orelse return error.Usage; // argv0
    const tck_dir_path = (iter.next() orelse return error.Usage);
    const out_path = (iter.next() orelse return error.Usage);

    var cases = GrowList(Case).init(alloc);
    var groups = GrowList([]const u8).init(alloc);

    var tck_dir = try std.Io.Dir.cwd().openDir(io, tck_dir_path, .{ .iterate = true });
    defer tck_dir.close(io);

    // A TCK dir may be the compliance-level dir (subdirs per model) or
    // directly contain test XMLs — the walk handles both.
    var walk = try tck_dir.walk(alloc);
    defer walk.deinit();
    while (try walk.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".xml")) continue;
        if (std.mem.indexOf(u8, entry.basename, "-test-") == null) continue;
        const sub = std.fs.path.dirname(entry.path) orelse continue;
        const group = try alloc.dupe(u8, sub);
        const base = entry.basename;
        const xml = try tck_dir.readFileAlloc(io, entry.path, alloc, .limited(8 << 20));

        // Model: `<sub>/<stem>.dmn` next to the test XML.
        const dash = std.mem.lastIndexOf(u8, base, "-test-") orelse continue;
        const stem = base[0..dash];
        const model_path = try std.fmt.allocPrint(alloc, "{s}/{s}.dmn", .{ sub, stem });
        const model = try tck_dir.readFileAlloc(io, model_path, alloc, .limited(8 << 20));

        try extractCases(alloc, &cases, group, xml, model);
        var seen = false;
        for (groups.slice()) |g| {
            if (std.mem.eql(u8, g, group)) seen = true;
        }
        if (!seen) try groups.append(group);
    }

    var buf = std.Io.Writer.Allocating.init(alloc);
    const bw = &buf.writer;
    try bw.writeAll("{\n  \"source\": \"DMN TCK\",\n  \"cases\": [\n");
    for (cases.slice(), 0..) |c, i| {
        try bw.print("    {{\n      \"name\": {s},\n      \"group\": {s},\n      \"expr\": {s},\n      \"want_raw\": {s},\n      \"kind\": {s},\n      \"expect_error\": {}\n    }}{s}\n", .{
            jsonStr(alloc, c.name),
            jsonStr(alloc, c.group),
            jsonStr(alloc, c.expr),
            jsonStr(alloc, c.want_raw),
            jsonStr(alloc, c.kind),
            c.expect_error,
            if (i + 1 < cases.slice().len) "," else "",
        });
    }
    try bw.writeAll("\n  ]\n}\n");

    var out_file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, buf.written());

    std.debug.print("extracted {d} cases from {d} model groups -> {s}\n", .{ cases.slice().len, groups.slice().len, out_path });
}

// ---------------------------------------------------------- extraction

fn extractCases(alloc: std.mem.Allocator, cases: *GrowList(Case), group: []const u8, xml: []const u8, model: []const u8) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, xml, pos, "<testCase")) |tc_start| {
        const tc_end = std.mem.indexOfPos(u8, xml, tc_start, "</testCase>") orelse break;
        const block = xml[tc_start..tc_end];
        pos = tc_end + 1;

        // The decision this case asserts on: first <resultNode name="X".
        const rn = std.mem.indexOf(u8, block, "<resultNode") orelse continue;
        const decision = attrOf(block[rn..], "name") orelse continue;
        const expect_error = attrOf(block[rn..], "errorResult") != null;

        // Expected value: <value ...>text</value> or <value xsi:nil="true"/>.
        var want_raw: []const u8 = "";
        var kind: []const u8 = "nil";
        if (std.mem.indexOf(u8, block, "<value")) |v_tag| {
            const v_body_start = (std.mem.indexOfScalarPos(u8, block, v_tag, '>') orelse continue) + 1;
            const attr_slice = block[v_tag..v_body_start];
            const v_end = std.mem.indexOf(u8, block, "</value>") orelse block.len;
            const raw = std.mem.trim(u8, block[v_body_start..v_end], " \t\r\n");
            if (std.mem.indexOf(u8, attr_slice, "nil") != null) {
                kind = "nil";
                want_raw = "";
            } else {
                if (attrOf(attr_slice, "xsi:type")) |t| {
                    kind = if (std.mem.startsWith(u8, t, "xsd:")) t[4..] else t;
                }
                want_raw = raw;
            }
        }

        // The FEEL expression: the decision's literal expression text.
        const expr = (decisionExpr(model, decision) catch continue) orelse continue;
        try cases.append(.{
            .name = try alloc.dupe(u8, decision),
            .group = group,
            .expr = try xmlDecode(alloc, expr),
            .want_raw = try xmlDecode(alloc, want_raw),
            .kind = kind,
            .expect_error = expect_error,
        });
    }
}

/// Extracts the first <text>...</text> inside the named <decision> block.
fn decisionExpr(model: []const u8, decision: []const u8) !?[]const u8 {
    var buf: [256]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "<decision name=\"{s}\"", .{decision}) catch return null;
    const start = std.mem.indexOf(u8, model, needle) orelse return null;
    const end = std.mem.indexOfPos(u8, model, start, "</decision>") orelse return null;
    const block = model[start..end];
    const t = std.mem.indexOf(u8, block, "<text>") orelse return null;
    const close = std.mem.indexOf(u8, block, "</text>") orelse return null;
    return block[t + 6 .. close];
}

fn attrOf(tag: []const u8, name: []const u8) ?[]const u8 {
    var buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "{s}=\"", .{name}) catch return null;
    const idx = std.mem.indexOf(u8, tag, needle) orelse return null;
    const after = tag[idx + needle.len ..];
    const close = std.mem.indexOfScalar(u8, after, '"') orelse return null;
    return after[0..close];
}

fn xmlDecode(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out = GrowList(u8).init(alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            const rest = s[i..];
            if (std.mem.startsWith(u8, rest, "&lt;")) {
                try out.appendSlice("<");
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "&gt;")) {
                try out.appendSlice(">");
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "&quot;")) {
                try out.appendSlice("\"");
                i += 6;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "&apos;")) {
                try out.appendSlice("'");
                i += 6;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "&amp;")) {
                try out.appendSlice("&");
                i += 5;
                continue;
            }
        }
        try out.append(s[i]);
        i += 1;
    }
    return out.slice();
}

fn jsonStr(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    var out = GrowList(u8).init(alloc);
    out.appendSlice("\"") catch return "\"\"";
    for (s) |ch| {
        switch (ch) {
            '"' => out.appendSlice("\\\"") catch {},
            '\\' => out.appendSlice("\\\\") catch {},
            '\n' => out.appendSlice("\\n") catch {},
            '\r' => out.appendSlice("\\r") catch {},
            '\t' => out.appendSlice("\\t") catch {},
            else => out.append(ch) catch {},
        }
    }
    out.appendSlice("\"") catch {};
    return out.slice();
}
