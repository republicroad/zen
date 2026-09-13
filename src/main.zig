//! CLI: `feel "<expression>" [--set key=value]...`
//! Prints the FEEL literal rendering of the result to stdout.

const std = @import("std");
const feel = @import("feel.zig");

pub fn main() u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const args = std.process.argsAlloc(alloc) catch return fatal("out of memory");
    defer std.process.argsFree(alloc, args);

    var expr: ?[]const u8 = null;
    var env = feel.Env{};

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--set")) {
            i += 1;
            if (i >= args.len) return fatal("missing key=value after --set");
            const kv = args[i];
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse
                return fatal("expected key=value after --set");
            const key = kv[0..eq];
            const raw = kv[eq + 1 ..];
            switch (feel.evaluate(alloc, raw, env)) {
                .ok => |v| {
                    env = env.with(alloc, key, v) catch return fatal("out of memory");
                },
                .lex_error => |d| return reportDiag("lex error", d),
                .parse_error => |d| return reportDiag("parse error", d),
                .eval_error => |d| return reportDiag("eval error", d),
            }
        } else if (expr == null) {
            expr = a;
        } else {
            return fatal("unexpected extra argument");
        }
    }

    const src = expr orelse
        return fatal("missing expression; usage: feel \"<expression>\" [--set key=value]...");

    switch (feel.evaluate(alloc, src, env)) {
        .ok => |v| {
            const rendered = feel.value.formatValue(alloc, v) catch return fatal("out of memory");
            const out = std.fs.File.stdout();
            out.writeAll(rendered) catch {};
            out.writeAll("\n") catch {};
            return 0;
        },
        .lex_error => |d| return reportDiag("lex error", d),
        .parse_error => |d| return reportDiag("parse error", d),
        .eval_error => |d| return reportDiag("eval error", d),
    }
}

fn reportDiag(label: []const u8, d: feel.Diagnostic) u8 {
    std.debug.print("{s}: {s} (at byte {d})\n", .{ label, d.message, d.byte });
    return 1;
}

fn fatal(msg: []const u8) u8 {
    std.debug.print("error: {s}\n", .{msg});
    return 1;
}
