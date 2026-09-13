//! CLI: `feel "<expression>" [--set key=value]...`
//! Prints the FEEL literal rendering of the result to stdout.
//! Targets the Zig 0.16 std.Io API.

const std = @import("std");
const feel = @import("feel.zig");

pub fn main(init: std.process.Init) u8 {
    // Process-permanent arena: the evaluator allocates throughout its
    // lifetime and everything is reclaimed wholesale on exit.
    const alloc = init.arena.allocator();
    const io = init.io;

    var iter = std.process.Args.Iterator.initAllocator(init.minimal.args, alloc) catch
        return fatal("out of memory");
    defer iter.deinit();

    // First item is the executable path.
    _ = iter.next() orelse return fatal("missing argv[0]");

    var expr: ?[]const u8 = null;
    var env = feel.Env{};

    while (iter.next()) |a| {
        if (std.mem.eql(u8, a, "--set")) {
            const kv = iter.next() orelse return fatal("missing key=value after --set");
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse
                return fatal("expected key=value after --set");
            const key = kv[0..eq];
            const raw = kv[eq + 1 ..];
            switch (feel.evaluate(alloc, raw, env)) {
                .ok => |v| {
                    env = env.with(alloc, key, v) catch return fatal("out of memory");
                },
                .lex_error => |d| return reportDiag(alloc, "lex error", d),
                .parse_error => |d| return reportDiag(alloc, "parse error", d),
                .eval_error => |d| return reportDiag(alloc, "eval error", d),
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
            const out = std.Io.File.stdout();
            out.writeStreamingAll(io, rendered) catch {};
            out.writeStreamingAll(io, "\n") catch {};
            return 0;
        },
        .lex_error => |d| return reportDiag(alloc, "lex error", d),
        .parse_error => |d| return reportDiag(alloc, "parse error", d),
        .eval_error => |d| return reportDiag(alloc, "eval error", d),
    }
}

fn reportDiag(alloc: std.mem.Allocator, label: []const u8, d: feel.Diagnostic) u8 {
    const rendered = feel.renderDiagnostic(alloc, d) catch d.message;
    std.debug.print("{s}: {s}\n", .{ label, rendered });
    return 1;
}

fn fatal(msg: []const u8) u8 {
    std.debug.print("error: {s}\n", .{msg});
    return 1;
}
