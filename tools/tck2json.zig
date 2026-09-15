//! TCK corpus converter: walks a DMN TCK test-case directory and emits a
//! JSON conformance corpus for the `feel` engine.
//!
//! Per `<testCase>` this extracts:
//!   - input bindings: `<inputNode>` children rendered recursively
//!     (`<component>` → context literal, `<list>/<item>` → list literal,
//!     `<value>` → scalar literal) as FEEL expressions;
//!   - one case per `<resultNode>` that carries an `<expected>` value
//!     (models assert every decision, not just the last), with the
//!     decision's literal expression from the `.dmn` model;
//!   - every other resultNode's expected value bound as an "oracle"
//!     variable, approximating model-level evaluation with single-
//!     expression evaluation.
//!
//! Expected/input values are stored as FEEL literal expressions (kind
//! "feel") so the runner evaluates them through the engine itself and
//! compares structurally. Usage:
//!   zig run tools/tck2json.zig -- <tck-dir> <out.json>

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

pub const Binding = struct {
    name: []const u8,
    kind: []const u8 = "feel",
    raw: []const u8, // FEEL literal expression
};

const Case = struct {
    name: []const u8,
    group: []const u8,
    expr: []const u8,
    want_raw: []const u8,
    kind: []const u8,
    expect_error: bool,
    inputs: []const Binding = &[_]Binding{},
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

    var walk = try tck_dir.walk(alloc);
    defer walk.deinit();
    while (try walk.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".xml")) continue;
        if (std.mem.indexOf(u8, entry.basename, "-test-") == null) continue;
        const sub = std.fs.path.dirname(entry.path) orelse continue;
        const group = try alloc.dupe(u8, sub);
        const base = entry.basename;
        const xml = stripComments(alloc, try tck_dir.readFileAlloc(io, entry.path, alloc, .limited(8 << 20)));

        const dash = std.mem.lastIndexOf(u8, base, "-test-") orelse continue;
        const stem = base[0..dash];
        const model_path = try std.fmt.allocPrint(alloc, "{s}/{s}.dmn", .{ sub, stem });
        const model = stripComments(alloc, try tck_dir.readFileAlloc(io, model_path, alloc, .limited(8 << 20)));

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
        try bw.writeAll("    {\n      \"name\": ");
        try bw.writeAll(jsonStr(alloc, c.name));
        try bw.writeAll(",\n      \"group\": ");
        try bw.writeAll(jsonStr(alloc, c.group));
        try bw.writeAll(",\n      \"expr\": ");
        try bw.writeAll(jsonStr(alloc, c.expr));
        try bw.writeAll(",\n      \"want_raw\": ");
        try bw.writeAll(jsonStr(alloc, c.want_raw));
        try bw.writeAll(",\n      \"kind\": ");
        try bw.writeAll(jsonStr(alloc, c.kind));
        try bw.print(",\n      \"expect_error\": {}", .{c.expect_error});
        if (c.inputs.len > 0) {
            try bw.writeAll(",\n      \"inputs\": [\n");
            for (c.inputs, 0..) |in, ii| {
                try bw.print("        {{\"name\": {s}, \"kind\": {s}, \"raw\": {s}}}{s}\n", .{
                    jsonStr(alloc, in.name),
                    jsonStr(alloc, in.kind),
                    jsonStr(alloc, in.raw),
                    if (ii + 1 < c.inputs.len) "," else "",
                });
            }
            try bw.writeAll("      ]");
        }
        try bw.writeAll("\n    }");
        if (i + 1 < cases.slice().len) try bw.writeAll(",");
        try bw.writeAll("\n");
    }
    try bw.writeAll("\n  ]\n}\n");

    var out_file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, buf.written());

    std.debug.print("extracted {d} cases from {d} model groups -> {s}\n", .{ cases.slice().len, groups.slice().len, out_path });
}

// ---------------------------------------------------------- extraction

/// Removes <!-- ... --> comments: some TCK files carry commented-out
/// expected values that would otherwise be picked up as wants.
fn stripComments(alloc: std.mem.Allocator, src: []const u8) []const u8 {
    if (std.mem.indexOf(u8, src, "<!--") == null) return src;
    var out = GrowList(u8).init(alloc);
    var i: usize = 0;
    while (i < src.len) {
        if (std.mem.startsWith(u8, src[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, src, i, "-->") orelse break;
            i = end + 3;
            continue;
        }
        out.append(src[i]) catch return src;
        i += 1;
    }
    return out.slice();
}

/// One `<tag name="X" ...>inner</tag>` block found at the top level of a
/// region (nested occurrences are consumed by the outer scan).
const Block = struct {
    name: []const u8,
    inner: []const u8,
};

/// Scans `inner` for balanced top-level `<tag ...>...</tag>` (or
/// self-closing `<tag .../>`) blocks, returning their name attr + inner
/// text. Depth-counting keeps nested same-tag blocks inside the parent.
fn scanBlocks(alloc: std.mem.Allocator, inner: []const u8, tag: []const u8) ![]const Block {
    var out = GrowList(Block).init(alloc);
    const open = try std.fmt.allocPrint(alloc, "<{s}", .{tag});
    const close = try std.fmt.allocPrint(alloc, "</{s}>", .{tag});
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, inner, pos, open)) |p| {
        // Word boundary: `<component` must not match `<componentX`.
        const after = inner[p + open.len ..];
        if (after.len > 0 and after[0] != ' ' and after[0] != '>' and after[0] != '\t' and after[0] != '\n' and after[0] != '\r') {
            pos = p + open.len;
            continue;
        }
        const tag_close = std.mem.indexOfScalarPos(u8, inner, p, '>') orelse break;
        const self_closing = inner[tag_close - 1] == '/';
        const attrs = inner[p .. tag_close + 1];
        const name = attrOf(attrs, "name") orelse "";
        var block_inner: []const u8 = "";
        var end: usize = undefined;
        if (self_closing) {
            end = tag_close + 1;
        } else {
            var depth: usize = 1;
            var q = tag_close + 1;
            var close_at: ?usize = null;
            while (depth > 0) {
                const no = std.mem.indexOfPos(u8, inner, q, open);
                const nc = std.mem.indexOfPos(u8, inner, q, close);
                if (nc) |c| {
                    if (no != null and no.? < c) {
                        const na = inner[no.? + open.len ..];
                        if (na.len > 0 and na[0] != ' ' and na[0] != '>' and na[0] != '\t' and na[0] != '\n' and na[0] != '\r') {
                            q = c;
                            continue;
                        }
                        depth += 1;
                        q = no.? + open.len;
                    } else {
                        depth -= 1;
                        if (depth == 0) close_at = c;
                        q = c + close.len;
                    }
                } else break;
            }
            const c = close_at orelse break;
            block_inner = inner[tag_close + 1 .. c];
            end = c + close.len;
        }
        try out.append(.{ .name = name, .inner = block_inner });
        pos = end;
    }
    return out.slice();
}

/// Renders the children of an element (a mix of `<value>`, `<component>`,
/// `<list>`, `<item>`) as a FEEL expression. Empty content → `null`.
///
/// Dispatch is by the *first* wrapper tag appearing in the content: a
/// `<list>` wins over the `<component>`s nested inside its items, and a
/// `<component>` wins over `<value>`s nested inside it.
fn renderChildren(alloc: std.mem.Allocator, inner: []const u8) std.mem.Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, inner, " \t\r\n");
    if (trimmed.len == 0) return "null";

    const first = firstWrapper(inner) orelse return "null";
    return switch (first) {
        .component => blk: {
            const components = try scanBlocks(alloc, inner, "component");
            break :blk if (components.len > 0) try renderContext(alloc, components) else "null";
        },
        .list => blk: {
            const lists = try scanBlocks(alloc, inner, "list");
            break :blk if (lists.len > 0) try renderList(alloc, lists[0].inner) else "null";
        },
        .item => blk: {
            const items = try scanBlocks(alloc, inner, "item");
            break :blk try renderItems(alloc, items);
        },
        .value => try renderScalarChild(alloc, inner),
    };
}

const Wrapper = enum { component, list, item, value };

fn firstWrapper(inner: []const u8) ?Wrapper {
    var best: ?Wrapper = null;
    var best_pos: usize = std.math.maxInt(usize);
    const candidates = [_]struct { tag: []const u8, w: Wrapper }{
        .{ .tag = "<component", .w = .component },
        .{ .tag = "<list", .w = .list },
        .{ .tag = "<item", .w = .item },
        .{ .tag = "<value", .w = .value },
    };
    for (candidates) |c| {
        if (std.mem.indexOf(u8, inner, c.tag)) |p| {
            if (p < best_pos) {
                best_pos = p;
                best = c.w;
            }
        }
    }
    return best;
}

fn renderContext(alloc: std.mem.Allocator, components: []const Block) std.mem.Allocator.Error![]const u8 {
    var out = GrowList(u8).init(alloc);
    try out.appendSlice("{");
    for (components, 0..) |c, i| {
        if (i > 0) try out.appendSlice(", ");
        const key = try xmlDecode(alloc, c.name);
        try out.appendSlice(quoteKey(alloc, key));
        try out.appendSlice(": ");
        try out.appendSlice(try renderChildren(alloc, c.inner));
    }
    try out.appendSlice("}");
    return out.slice();
}

fn renderList(alloc: std.mem.Allocator, list_inner: []const u8) std.mem.Allocator.Error![]const u8 {
    const items = try scanBlocks(alloc, list_inner, "item");
    return renderItems(alloc, items);
}

fn renderItems(alloc: std.mem.Allocator, items: []const Block) std.mem.Allocator.Error![]const u8 {
    var out = GrowList(u8).init(alloc);
    try out.appendSlice("[");
    for (items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(", ");
        try out.appendSlice(try renderChildren(alloc, item.inner));
    }
    try out.appendSlice("]");
    return out.slice();
}

fn renderScalarChild(alloc: std.mem.Allocator, inner: []const u8) ![]const u8 {
    const v_tag = std.mem.indexOf(u8, inner, "<value") orelse return "null";
    const v_body_start = (std.mem.indexOfScalarPos(u8, inner, v_tag, '>') orelse return "null") + 1;
    const attrs = inner[v_tag..v_body_start];
    const self_closing = inner[v_body_start - 2] == '/';
    if (self_closing or std.mem.indexOf(u8, attrs, "nil") != null) return "null";
    const v_end = std.mem.indexOf(u8, inner, "</value>") orelse inner.len;
    const raw = std.mem.trim(u8, inner[v_body_start..v_end], " \t\r\n");
    const decoded = try xmlDecode(alloc, raw);
    var xsd_type: ?[]const u8 = null;
    if (attrOf(attrs, "xsi:type")) |t| {
        xsd_type = if (std.mem.startsWith(u8, t, "xsd:")) t[4..] else t;
    }
    return scalarToFeel(alloc, xsd_type, decoded);
}

/// Renders one scalar as a FEEL literal, by xsi:type or inference.
fn scalarToFeel(alloc: std.mem.Allocator, xsd_type: ?[]const u8, raw: []const u8) []const u8 {
    if (xsd_type) |t| {
        if (std.mem.eql(u8, t, "string") or std.mem.eql(u8, t, "normalizedString")) return feelString(alloc, raw);
        if (std.mem.eql(u8, t, "boolean")) return if (std.mem.eql(u8, raw, "true")) "true" else "false";
        if (std.mem.eql(u8, t, "date") or std.mem.eql(u8, t, "time") or std.mem.eql(u8, t, "dateTime") or
            std.mem.eql(u8, t, "dayTimeDuration") or std.mem.eql(u8, t, "yearMonthDuration") or std.mem.eql(u8, t, "duration"))
        {
            return atLiteral(alloc, raw);
        }
        // Numeric types (int, decimal, double, ...) carry the raw text.
        if (std.mem.indexOf(u8, t, "nteger") != null or std.mem.eql(u8, t, "decimal") or
            std.mem.eql(u8, t, "double") or std.mem.eql(u8, t, "float") or std.mem.eql(u8, t, "int") or
            std.mem.eql(u8, t, "long") or std.mem.eql(u8, t, "short") or std.mem.eql(u8, t, "byte") or
            std.mem.startsWith(u8, t, "unsigned") or std.mem.eql(u8, t, "nonNegativeInteger") or
            std.mem.eql(u8, t, "nonPositiveInteger"))
        {
            return raw;
        }
    }
    return inferScalar(alloc, raw);
}

fn inferScalar(alloc: std.mem.Allocator, raw: []const u8) []const u8 {
    // Date / dateTime / time / duration shaped text.
    if (raw.len >= 10 and isDigits(raw[0..4]) and raw[4] == '-' and isDigits(raw[5..7]) and raw[7] == '-' and isDigits(raw[8..10])) {
        return atLiteral(alloc, raw);
    }
    if (raw.len >= 5 and isDigits(raw[0..2]) and raw[2] == ':' and isDigits(raw[3..5])) {
        return atLiteral(alloc, raw);
    }
    if (raw.len >= 2 and (raw[0] == 'P' or (raw[0] == '-' and raw.len > 1 and raw[1] == 'P'))) {
        return atLiteral(alloc, raw);
    }
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false")) return raw;
    if (looksNumeric(raw)) return raw;
    return feelString(alloc, raw);
}

fn isDigits(s: []const u8) bool {
    for (s) |c| if (c < '0' or c > '9') return false;
    return s.len > 0;
}

fn looksNumeric(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    var digits: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) digits += 1;
    if (digits == 0) return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
    }
    return i == s.len;
}

fn atLiteral(alloc: std.mem.Allocator, raw: []const u8) []const u8 {
    return std.fmt.allocPrint(alloc, "@\"{s}\"", .{raw}) catch "null";
}

/// FEEL string literal with escapes.
fn feelString(alloc: std.mem.Allocator, s: []const u8) []const u8 {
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

/// Context / binding key: bare when a plain identifier, otherwise a
/// quoted string (our context syntax accepts both).
fn quoteKey(alloc: std.mem.Allocator, key: []const u8) []const u8 {
    if (key.len == 0) return feelString(alloc, key);
    if (!(key[0] >= 'a' and key[0] <= 'z') and !(key[0] >= 'A' and key[0] <= 'Z') and key[0] != '_') {
        return feelString(alloc, key);
    }
    for (key) |c| {
        if (!(c >= 'a' and c <= 'z') and !(c >= 'A' and c <= 'Z') and !(c >= '0' and c <= '9') and c != '_') {
            return feelString(alloc, key);
        }
    }
    return key;
}

/// Extracts `<inputNode name="X">children</inputNode>` bindings and the
/// expected values of all other resultNodes (oracle bindings).
fn extractInputs(alloc: std.mem.Allocator, block: []const u8, skip_decision: ?[]const u8) ![]const Binding {
    var out = GrowList(Binding).init(alloc);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, block, pos, "<inputNode name=\"")) |in_start| {
        const name_start = in_start + "<inputNode name=\"".len;
        const name_end = std.mem.indexOfScalarPos(u8, block, name_start, '"') orelse break;
        const name = block[name_start..name_end];
        const block_end = std.mem.indexOfPos(u8, block, in_start, "</inputNode>") orelse break;
        const inner = block[name_end..block_end];
        try out.append(.{
            .name = try xmlDecode(alloc, name),
            .raw = try renderChildren(alloc, inner),
        });
        pos = block_end + 1;
    }
    // Oracle bindings: sibling decisions' expected values. The decision
    // under test is skipped so its expression must compute the value.
    var rpos: usize = 0;
    while (std.mem.indexOfPos(u8, block, rpos, "<resultNode")) |rn| {
        const rn_end = std.mem.indexOfPos(u8, block, rn, "</resultNode>") orelse break;
        const rn_block = block[rn..rn_end];
        rpos = rn_end + 1;
        const dname = attrOf(rn_block[0..@min(rn_block.len, 256)], "name") orelse continue;
        if (skip_decision) |sd| {
            if (std.mem.eql(u8, sd, dname)) continue;
        }
        const exp = std.mem.indexOf(u8, rn_block, "<expected") orelse continue;
        const exp_end = std.mem.indexOf(u8, rn_block, "</expected>") orelse continue;
        const raw = try renderChildren(alloc, rn_block[exp..exp_end]);
        if (std.mem.eql(u8, raw, "null")) continue; // nil expected: not usable as an oracle
        try out.append(.{
            .name = try xmlDecode(alloc, dname),
            .raw = raw,
        });
    }
    return out.slice();
}

fn extractCases(alloc: std.mem.Allocator, cases: *GrowList(Case), group: []const u8, xml: []const u8, model: []const u8) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, xml, pos, "<testCase")) |tc_start| {
        const tc_end = std.mem.indexOfPos(u8, xml, tc_start, "</testCase>") orelse break;
        const block = xml[tc_start..tc_end];
        pos = tc_end + 1;

        // One case per resultNode that carries an expected value.
        var rpos: usize = 0;
        while (std.mem.indexOfPos(u8, block, rpos, "<resultNode")) |rn| {
            const rn_end = std.mem.indexOfPos(u8, block, rn, "</resultNode>") orelse break;
            const rn_block = block[rn..rn_end];
            rpos = rn_end + 1;

            const decision = attrOf(rn_block[0..@min(rn_block.len, 256)], "name") orelse continue;
            const expect_error = attrOf(rn_block, "errorResult") != null;

            const exp = std.mem.indexOf(u8, rn_block, "<expected") orelse continue;
            const exp_end = std.mem.indexOf(u8, rn_block, "</expected>") orelse rn_block.len;
            const want = try renderChildren(alloc, rn_block[exp..exp_end]);

            // The FEEL expression: the decision's literal expression text.
            const expr = ((decisionExpr(alloc, model, decision) catch continue) orelse continue);
            const inputs = try extractInputs(alloc, block, decision);
            try cases.append(.{
                .name = try alloc.dupe(u8, decision),
                .group = group,
                .expr = try xmlDecode(alloc, expr),
                .want_raw = want,
                .kind = "feel",
                .expect_error = expect_error,
                .inputs = inputs,
            });
        }
    }
}

/// Extracts the decision's expression as FEEL text. Handles the three
/// DMN literal-ish forms:
///   - plain `<literalExpression><text>` → the text;
///   - `<context>` with `<contextEntry>`s → synthesized `{name: text}`;
///   - `<invocation>` → synthesized `Func(arg1, arg2, ...)` from the
///     function name + ordered bindings.
/// Decision tables / relations / nested function bodies return null.
fn decisionExpr(alloc: std.mem.Allocator, model: []const u8, decision: []const u8) !?[]const u8 {
    var buf: [256]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "<decision name=\"{s}\"", .{decision}) catch return null;
    const start = std.mem.indexOf(u8, model, needle) orelse return null;
    const end = std.mem.indexOfPos(u8, model, start, "</decision>") orelse return null;
    const block = model[start..end];

    // DMN context expression → `{entryName: entryText, ...}`.
    const ctx = std.mem.indexOf(u8, block, "<context>") orelse std.mem.indexOf(u8, block, "<context ");
    const inv = std.mem.indexOf(u8, block, "<invocation>");
    if (ctx != null and (inv == null or ctx.? < inv.?)) {
        const ctx_end = std.mem.indexOfPos(u8, block, ctx.?, "</context>") orelse return null;
        return try synthesizeContext(alloc, block[ctx.?..ctx_end]);
    }
    if (inv) |i| {
        const inv_end = std.mem.indexOfPos(u8, block, i, "</invocation>") orelse return null;
        return try synthesizeInvocation(alloc, block[i..inv_end]);
    }
    // Decision tables are model-level semantics (COLLECT etc.):
    // single-expression evaluation cannot reproduce them - skip.
    if (std.mem.indexOf(u8, block, "<decisionTable") != null) return null;
    // DMN list expression -> `[text1, text2, ...]`.
    const list_pos = std.mem.indexOf(u8, block, "<list>") orelse std.mem.indexOf(u8, block, "<list ");
    if (list_pos) |lp| {
        const le = std.mem.indexOfPos(u8, block, lp, "</list>") orelse return null;
        const exprs = try scanBlocks(alloc, block[lp..le], "literalExpression");
        var out = GrowList(u8).init(alloc);
        try out.appendSlice("[");
        for (exprs, 0..) |e, i| {
            const text = firstText(e.inner) orelse return null;
            if (i > 0) try out.appendSlice(", ");
            try out.appendSlice(try xmlDecode(alloc, text));
        }
        try out.appendSlice("]");
        return out.slice();
    }

    const t = std.mem.indexOf(u8, block, "<text>") orelse return null;
    const close = std.mem.indexOf(u8, block, "</text>") orelse return null;
    return block[t + 6 .. close];
}

fn synthesizeContext(alloc: std.mem.Allocator, ctx_block: []const u8) !?[]const u8 {
    const entries = try scanBlocks(alloc, ctx_block, "contextEntry");
    if (entries.len == 0) return null;
    var out = GrowList(u8).init(alloc);
    try out.appendSlice("{");
    for (entries, 0..) |e, i| {
        const name = attrOf(e.inner[0..@min(e.inner.len, 256)], "name") orelse return null; // unnamed entry: not expressible
        const text = firstText(e.inner) orelse return null;
        if (i > 0) try out.appendSlice(", ");
        try out.appendSlice(quoteKey(alloc, try xmlDecode(alloc, name)));
        try out.appendSlice(": ");
        try out.appendSlice(try xmlDecode(alloc, text));
    }
    try out.appendSlice("}");
    return out.slice();
}

fn synthesizeInvocation(alloc: std.mem.Allocator, inv_block: []const u8) !?[]const u8 {
    // Function name: the literalExpression before the first binding.
    const first_binding = std.mem.indexOf(u8, inv_block, "<binding>") orelse inv_block.len;
    const fname = (firstText(inv_block[0..first_binding]) orelse return null);
    const bindings = try scanBlocks(alloc, inv_block, "binding");
    var out = GrowList(u8).init(alloc);
    try out.appendSlice(try xmlDecode(alloc, fname));
    try out.appendSlice("(");
    for (bindings, 0..) |b, i| {
        if (i > 0) try out.appendSlice(", ");
        const arg = firstText(b.inner) orelse return null;
        try out.appendSlice(try xmlDecode(alloc, arg));
    }
    try out.appendSlice(")");
    return out.slice();
}

fn firstText(block: []const u8) ?[]const u8 {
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
