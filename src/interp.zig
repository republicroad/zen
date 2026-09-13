//! Tree-walking interpreter for the FEEL core-expression subset.
//!
//! Semantics follow the DMN FEEL "null on failure" rule: arithmetic,
//! ordering comparisons, navigation and indexing propagate null; `=`
//! and `!=` are total (`null = null` is true); `and`/`or` use the DMN
//! three-valued truth tables; division by zero yields null.

const std = @import("std");
const ast = @import("ast.zig");
const envmod = @import("env.zig");
const peg = @import("peg.zig");
const parser = @import("parser.zig");
const value = @import("value.zig");

pub const Env = envmod.Env;
pub const Value = value.Value;

pub const EvalError = error{
    OutOfMemory,
    TooDeep,
    UnknownFunction,
    UnsupportedFeature,
};

pub const Interp = struct {
    alloc: std.mem.Allocator,
    max_depth: u32 = 128,
    depth: u32 = 0,
    /// Name of the function for the last error.UnknownFunction.
    diag_name: []const u8 = "",

    pub fn eval(self: *Interp, node: *const ast.Node, env: Env) EvalError!Value {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > self.max_depth) return error.TooDeep;

        switch (node.kind) {
            .null_lit => return .null_v,
            .true_lit => return .{ .bool_v = true },
            .false_lit => return .{ .bool_v = false },
            .number => |n| return .{ .number = n },
            .string => |s| return .{ .string = s },
            .name => |n| return env.lookup(n) orelse .null_v,
            .temporal_unsupported => return error.UnsupportedFeature,

            .list => |items| {
                const out = try self.alloc.alloc(Value, items.len);
                for (items, 0..) |item, i| {
                    out[i] = try self.eval(item, env);
                }
                return .{ .list = out };
            },

            .context => |entries| {
                // Declare phase: bind every key (to null) up front so that
                // function literals capture slots which later resolve —
                // this is what makes recursion and forward references work.
                var scope = env;
                for (entries) |e| {
                    scope = try scope.with(self.alloc, e.key, .null_v);
                }
                // Evaluate + patch: results become visible to later entries
                // and to the captured slots of already-created functions.
                const out = try self.alloc.alloc(value.Entry, entries.len);
                for (entries, 0..) |e, i| {
                    const v = try self.eval(e.value, scope);
                    out[i] = .{ .key = e.key, .value = v };
                    scope.patch(e.key, v);
                }
                return .{ .context = out };
            },

            .unary => |u| {
                const v = try self.eval(u.operand, env);
                return switch (u.op) {
                    .neg => switch (v) {
                        .number => |n| Value{ .number = -n },
                        else => .null_v,
                    },
                    .pos => switch (v) {
                        .number => v,
                        else => .null_v,
                    },
                };
            },

            .binary => |b| return self.evalBinary(b.op, b.lhs, b.rhs, env),

            .if_expr => |ife| {
                const cond = try self.eval(ife.cond, env);
                const truth = value.isTruthyish(cond) orelse false;
                if (truth) return self.eval(ife.then, env);
                return self.eval(ife.els, env);
            },

            .between => |btw| {
                const v = try self.eval(btw.value, env);
                const lo = try self.eval(btw.lo, env);
                const hi = try self.eval(btw.hi, env);
                const c1 = value.compare(v, lo) orelse return .null_v;
                const c2 = value.compare(v, hi) orelse return .null_v;
                return .{ .bool_v = c1 != .lt and c2 != .gt };
            },

            .in_test => |it| {
                const v = try self.eval(it.value, env);
                var any_null = false;
                for (it.options) |opt| {
                    switch (opt.kind) {
                        .interval => |iv| {
                            const r = try self.evalInInterval(v, iv, env);
                            if (r) |t| {
                                if (t) return .{ .bool_v = true };
                            } else {
                                any_null = true;
                            }
                        },
                        else => {
                            const ov = try self.eval(opt, env);
                            // `x in [a, b, c]`: the parsed option is a list
                            // literal — membership over its elements.
                            if (ov == .list) {
                                for (ov.list) |item| {
                                    if (value.valuesEqual(v, item)) return .{ .bool_v = true };
                                }
                            } else if (value.valuesEqual(v, ov)) {
                                return .{ .bool_v = true };
                            }
                        },
                    }
                }
                if (any_null) return .null_v;
                return .{ .bool_v = false };
            },

            .interval => return .null_v, // only meaningful inside in-tests

            .nav => |nv| {
                const base = try self.eval(nv.base, env);
                if (base != .context) return .null_v;
                // Last-wins, consistent with env lookup for duplicate keys.
                var result: ?Value = null;
                for (base.context) |e| {
                    if (std.mem.eql(u8, e.key, nv.key)) result = e.value;
                }
                return result orelse .null_v;
            },

            .index => |ix| {
                const base = try self.eval(ix.base, env);
                const idx_v = try self.eval(ix.idx, env);
                if (base != .list or idx_v != .number) return .null_v;
                const idx_f = idx_v.number;
                if (std.math.isNan(idx_f) or std.math.isInf(idx_f)) return .null_v;
                if (idx_f < 1.0 or idx_f > 1e9) return .null_v; // FEEL lists are 1-based
                if (@floor(idx_f) != idx_f) return .null_v; // fractional index is invalid
                const idx: usize = @intFromFloat(idx_f);
                if (idx > base.list.len) return .null_v;
                return base.list[idx - 1];
            },

            .call => |c| {
                // Resolve the callee before evaluating arguments: calling a
                // non-function binding yields null without touching them.
                const candidate = env.lookup(c.name);
                if (candidate != null and candidate.? != .function) return .null_v;

                var args = peg.GrowList(Value).init(self.alloc);
                for (c.args) |arg_node| {
                    try args.append(try self.eval(arg_node, env));
                }
                if (candidate) |fv| {
                    if (fv == .function) return self.invoke(fv.function, args.slice());
                }
                return self.callBuiltin(c.name, args.slice());
            },

            .for_expr => |fe| {
                const list_v = try self.eval(fe.list, env);
                if (list_v != .list) return .null_v;
                var out = peg.GrowList(Value).init(self.alloc);
                for (list_v.list) |item| {
                    const item_env = try env.with(self.alloc, fe.var_name, item);
                    try out.append(try self.eval(fe.body, item_env));
                }
                return .{ .list = out.slice() };
            },

            .quantified => |q| {
                const list_v = try self.eval(q.list, env);
                if (list_v != .list) return .null_v;
                var any_null = false;
                for (list_v.list) |item| {
                    const item_env = try env.with(self.alloc, q.var_name, item);
                    const truth = value.isTruthyish(try self.eval(q.condition, item_env));
                    if (truth) |t| {
                        // some: early-exit on first satisfied condition;
                        // every: early-exit on first violated condition.
                        if (q.kind == .some and t) return .{ .bool_v = true };
                        if (q.kind == .every and !t) return .{ .bool_v = false };
                    } else {
                        any_null = true;
                    }
                }
                if (any_null) return .null_v;
                return .{ .bool_v = q.kind == .every }; // empty list: every=true, some=false
            },

            .func_lit => |fl| {
                return .{ .function = .{
                    .params = fl.params,
                    .body = fl.body,
                    .env = env,
                } };
            },

            .invoke => |inv| {
                const callee = try self.eval(inv.callee, env);
                if (callee != .function) return .null_v;
                var args = peg.GrowList(Value).init(self.alloc);
                for (inv.args) |arg_node| {
                    try args.append(try self.eval(arg_node, env));
                }
                return self.invoke(callee.function, args.slice());
            },
        }
    }

    fn evalBinary(self: *Interp, op: ast.BinaryOp, lhs_node: *const ast.Node, rhs_node: *const ast.Node, env: Env) EvalError!Value {
        switch (op) {
            .and_op => {
                const l = value.isTruthyish(try self.eval(lhs_node, env));
                if (l == false) return .{ .bool_v = false };
                const r = value.isTruthyish(try self.eval(rhs_node, env));
                if (r == false) return .{ .bool_v = false };
                if (l == true and r == true) return .{ .bool_v = true };
                return .null_v;
            },
            .or_op => {
                const l = value.isTruthyish(try self.eval(lhs_node, env));
                if (l == true) return .{ .bool_v = true };
                const r = value.isTruthyish(try self.eval(rhs_node, env));
                if (r == true) return .{ .bool_v = true };
                if (l == false and r == false) return .{ .bool_v = false };
                return .null_v;
            },
            else => {},
        }

        const lv = try self.eval(lhs_node, env);
        const rv = try self.eval(rhs_node, env);

        switch (op) {
            .eq => return .{ .bool_v = value.valuesEqual(lv, rv) },
            .neq => return .{ .bool_v = !value.valuesEqual(lv, rv) },
            .lt, .lte, .gt, .gte => {
                const c = value.compare(lv, rv) orelse return .null_v;
                const result = switch (op) {
                    .lt => c == .lt,
                    .lte => c != .gt,
                    .gt => c == .gt,
                    .gte => c != .lt,
                    else => unreachable,
                };
                return .{ .bool_v = result };
            },
            .add => {
                if (lv == .number and rv == .number) return .{ .number = lv.number + rv.number };
                if (lv == .string and rv == .string) {
                    const joined = try std.mem.concat(self.alloc, u8, &[_][]const u8{ lv.string, rv.string });
                    return .{ .string = joined };
                }
                return .null_v;
            },
            .sub => {
                if (lv == .number and rv == .number) return .{ .number = lv.number - rv.number };
                return .null_v;
            },
            .mul => {
                if (lv == .number and rv == .number) return .{ .number = lv.number * rv.number };
                return .null_v;
            },
            .div => {
                if (lv == .number and rv == .number) {
                    if (rv.number == 0) return .null_v; // FEEL: division by zero → null
                    return .{ .number = lv.number / rv.number };
                }
                return .null_v;
            },
            .pow => {
                if (lv == .number and rv == .number) {
                    const r = std.math.pow(f64, lv.number, rv.number);
                    if (std.math.isNan(r)) return .null_v;
                    return .{ .number = r };
                }
                return .null_v;
            },
            .and_op, .or_op => unreachable,
        }
    }

    fn evalInInterval(self: *Interp, v: Value, iv: ast.Interval, env: Env) EvalError!?bool {
        const lo = try self.eval(iv.start, env);
        const hi = try self.eval(iv.end, env);
        if (v == .null_v or lo == .null_v or hi == .null_v) return null;
        if (std.meta.activeTag(v) != std.meta.activeTag(lo)) return null;
        if (std.meta.activeTag(v) != std.meta.activeTag(hi)) return null;

        const c_lo = value.compare(v, lo) orelse return null;
        const c_hi = value.compare(v, hi) orelse return null;
        const lo_ok = if (iv.open_start) c_lo == .gt else c_lo != .lt;
        const hi_ok = if (iv.open_end) c_hi == .lt else c_hi != .gt;
        return lo_ok and hi_ok;
    }

    /// Invoke a user-defined function value: bind parameters over the
    /// captured environment, then evaluate the body.
    fn invoke(self: *Interp, f: value.Function, args: []const Value) EvalError!Value {
        if (args.len != f.params.len) return .null_v; // FEEL: wrong arity → null
        var call_env = f.env;
        for (f.params, args) |param, arg| {
            call_env = try call_env.with(self.alloc, param, arg);
        }
        return self.eval(f.body, call_env);
    }

    fn callBuiltin(self: *Interp, raw_name: []const u8, args: []const Value) EvalError!Value {
        const name = try parser.normalizeName(self.alloc, raw_name);

        // Resolve the function name before null propagation so that
        // unknown functions are reported even with null arguments.
        if (!parser.isBuiltinName(name)) {
            self.diag_name = raw_name;
            return error.UnknownFunction;
        }

        // FEEL builtin functions propagate null arguments to null.
        for (args) |a| {
            if (a == .null_v) return .null_v;
        }

        if (args.len == 1 and args[0] == .number) {
            const x = args[0].number;
            if (std.mem.eql(u8, name, "abs")) return .{ .number = @abs(x) };
            if (std.mem.eql(u8, name, "floor")) return .{ .number = @floor(x) };
            if (std.mem.eql(u8, name, "ceiling")) return .{ .number = @ceil(x) };
            if (std.mem.eql(u8, name, "round")) return .{ .number = @round(x) };
        }

        if (std.mem.eql(u8, name, "not") and args.len == 1) {
            return switch (args[0]) {
                .bool_v => |b| Value{ .bool_v = !b },
                else => .null_v,
            };
        }

        if (std.mem.eql(u8, name, "stringlength") and args.len == 1 and args[0] == .string) {
            // FEEL counts code points, not bytes.
            const count = std.unicode.utf8CountCodepoints(args[0].string) catch return .null_v;
            return .{ .number = @floatFromInt(count) };
        }
        if (std.mem.eql(u8, name, "uppercase") and args.len == 1 and args[0] == .string) {
            const s = changeCase(self.alloc, args[0].string, true) catch return .null_v;
            return .{ .string = s };
        }
        if (std.mem.eql(u8, name, "lowercase") and args.len == 1 and args[0] == .string) {
            const s = changeCase(self.alloc, args[0].string, false) catch return .null_v;
            return .{ .string = s };
        }

        // min / max / sum: over arguments, or over a single list argument.
        const is_min = std.mem.eql(u8, name, "min");
        const is_max = std.mem.eql(u8, name, "max");
        const is_sum = std.mem.eql(u8, name, "sum");
        if (is_min or is_max or is_sum) {
            var numbers = args;
            if (args.len == 1 and args[0] == .list) numbers = args[0].list;
            if (numbers.len == 0) return .null_v;
            for (numbers) |n| {
                if (n != .number) return .null_v;
            }
            if (is_sum) {
                var acc: f64 = 0;
                for (numbers) |n| acc += n.number;
                return .{ .number = acc };
            }
            var best = numbers[0].number;
            for (numbers[1..]) |n| {
                if (is_min) {
                    best = @min(best, n.number);
                } else {
                    best = @max(best, n.number);
                }
            }
            return .{ .number = best };
        }

        // Unreachable for names that passed the builtin pre-check above;
        // FEEL treats a known function invoked with wrong argument types
        // or arity as a null result rather than an error.
        return .null_v;
    }

    fn changeCase(alloc: std.mem.Allocator, s: []const u8, upper: bool) ![]const u8 {
        // ASCII code points are case-mapped; other code points pass
        // through unchanged (std ships no Unicode case tables). Invalid
        // UTF-8 is rejected; the output length may differ from the input.
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        var out = peg.GrowList(u8).init(alloc);
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch unreachable;
            const cp = std.unicode.utf8Decode(s[i .. i + n]) catch unreachable;
            if (cp < 0x80) {
                try out.append(if (upper) std.ascii.toUpper(@intCast(cp)) else std.ascii.toLower(@intCast(cp)));
            } else {
                try out.appendSlice(s[i .. i + n]);
            }
            i += n;
        }
        return out.slice();
    }
};

const Case = struct { src: []const u8, want: []const u8 };

test "core semantics table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cases = [_]Case{
        .{ .src = "1 + 2 * 3", .want = "7" },
        .{ .src = "(1 + 2) * 3", .want = "9" },
        .{ .src = "2 ** 10", .want = "1024" },
        .{ .src = "1 / 0", .want = "null" },
        .{ .src = "null + 1", .want = "null" },
        .{ .src = "\"a\" + \"b\"", .want = "\"ab\"" },
        .{ .src = "1 < 2", .want = "true" },
        .{ .src = "null < 2", .want = "null" },
        .{ .src = "null = null", .want = "true" },
        .{ .src = "null != 1", .want = "true" },
        .{ .src = "true and null", .want = "null" },
        .{ .src = "false and null", .want = "false" },
        .{ .src = "true or null", .want = "true" },
        .{ .src = "not(false)", .want = "true" },
        .{ .src = "if 1 > 2 then \"y\" else \"n\"", .want = "\"n\"" },
        .{ .src = "if null then 1 else 2", .want = "2" },
        .{ .src = "5 in (1..5)", .want = "false" },
        .{ .src = "5 in [1..5]", .want = "true" },
        .{ .src = "3 in [1, 3, 7]", .want = "true" },
        .{ .src = "4 between 1 and 5", .want = "true" },
        .{ .src = "{a: 1, b: a + 1}.b", .want = "2" },
        .{ .src = "[10, 20, 30][2]", .want = "20" },
        .{ .src = "[10, 20, 30][0]", .want = "null" },
        .{ .src = "min(3, 1, 2)", .want = "1" },
        .{ .src = "sum([1, 2, 3])", .want = "6" },
        .{ .src = "string length(\"abcd\")", .want = "4" },
        .{ .src = "upper case(\"ab\")", .want = "\"AB\"" },
        .{ .src = "missing_var", .want = "null" },
    };

    for (cases) |tc| {
        const got = evalOne(alloc, tc.src) catch |e| {
            std.debug.print("case `{s}` failed with {s}\n", .{ tc.src, @errorName(e) });
            return e;
        };
        std.testing.expectEqualStrings(tc.want, got) catch |e| {
            std.debug.print("case `{s}`: want {s}, got {s}\n", .{ tc.src, tc.want, got });
            return e;
        };
    }
}

fn evalOne(alloc: std.mem.Allocator, src: []const u8) ![]const u8 {
    var lx = @import("lexer.zig").Lexer.init(src);
    const tokens = try lx.tokenize(alloc);
    var p = parser.Parser.init(alloc, tokens);
    const node = try p.parse();
    var it = Interp{ .alloc = alloc };
    const v = try it.eval(node, Env{});
    return value.formatValue(alloc, v);
}
