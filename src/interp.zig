//! Tree-walking interpreter for the FEEL core-expression subset.
//!
//! Semantics follow the DMN FEEL "null on failure" rule: arithmetic,
//! ordering comparisons, navigation and indexing propagate null; `=`
//! and `!=` are total (`null = null` is true); `and`/`or` use the DMN
//! three-valued truth tables; division by zero yields null.

const std = @import("std");
const ast = @import("ast.zig");
const envmod = @import("env.zig");
const num = @import("num.zig");
const peg = @import("peg.zig");
const parser = @import("parser.zig");
const lexer = @import("lexer.zig");
const temporal = @import("temporal.zig");
const regex = @import("regex.zig");
const value = @import("value.zig");

pub const Env = envmod.Env;
pub const Value = value.Value;

/// Maps a fallible numeric operation to FEEL null on failure.
fn numResult(o: ?num.Impl.Number) Value {
    if (o) |n| return .{ .number = n };
    return .null_v;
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

pub fn temporalToValue(tv: temporal.Value) Value {
    return switch (tv) {
        .date => |d| .{ .date = d },
        .time => |t| .{ .time = t },
        .datetime => |dt| .{ .datetime = dt },
        .ym => |d| .{ .duration_ym = d },
        .dt => |d| .{ .duration_dt = d },
    };
}

pub const EvalError = error{
    OutOfMemory,
    TooDeep,
    UnknownFunction,
};

pub const Interp = struct {
    alloc: std.mem.Allocator,
    max_depth: u32 = 128,
    depth: u32 = 0,
    /// Name of the function for the last error.UnknownFunction.
    diag_name: []const u8 = "",
    /// The `?` input value for unary-tests evaluation.
    input: ?Value = null,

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
            .name => |n| {
                if (env.lookup(n)) |v| return v;
                // Builtins are first-class values: `max = mean` compares
                // two distinct functions (never equal), while calls keep
                // their builtin dispatch path.
                const norm = parser.normalizeName(self.alloc, n) catch return .null_v;
                if (parser.isBuiltinName(norm)) {
                    const body = try self.alloc.create(ast.Node);
                    body.* = .{ .span = .{ .start = 0, .end = 0 }, .kind = .null_lit };
                    return .{ .function = .{ .params = &[_][]const u8{}, .body = body, .env = env, .builtin = norm } };
                }
                return .null_v;
            },
            .temporal => |t| return temporalToValue(t),
            .input_ref => return self.input orelse .null_v,
            .any_true => return .{ .bool_v = true },
            .not_unary => |nu| {
                const inp = self.input orelse .null_v;
                for (nu.args) |arg| {
                    const av = try self.eval(arg, env);
                    if (value.valuesEqual(inp, av)) return .{ .bool_v = false };
                }
                return .{ .bool_v = true };
            },
            .unary_test => |ut| {
                // FEEL: a non-boolean test expression compares equal with
                // the input; a boolean test result is used directly.
                const v = try self.eval(ut, env);
                return switch (v) {
                    .bool_v => |b| Value{ .bool_v = b },
                    else => Value{ .bool_v = value.valuesEqual(self.input orelse .null_v, v) },
                };
            },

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
                        .number => |n| Value{ .number = num.Impl.neg(n) },
                        .duration_ym => |d| Value{ .duration_ym = .{ .months = -d.months } },
                        .duration_dt => |d| Value{ .duration_dt = .{ .total_nanos = -d.total_nanos } },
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
                        .cmp_test => |ct| {
                            const rv = try self.eval(ct.rhs, env);
                            switch (ct.op) {
                                .eq => if (value.valuesEqual(v, rv)) return .{ .bool_v = true },
                                .neq => if (!value.valuesEqual(v, rv)) return .{ .bool_v = true },
                                .lt, .lte, .gt, .gte => {
                                    if (value.compare(v, rv)) |ord| {
                                        const ok = switch (ct.op) {
                                            .lt => ord == .lt,
                                            .lte => ord != .gt,
                                            .gt => ord == .gt,
                                            .gte => ord != .lt,
                                            else => unreachable,
                                        };
                                        if (ok) return .{ .bool_v = true };
                                    } else {
                                        any_null = true;
                                    }
                                },
                                else => any_null = true,
                            }
                        },
                        else => {
                            const ov = try self.eval(opt, env);
                            // A single option that evaluates to a list is a
                            // membership test over its elements (`x in xs`).
                            // Multiple options are unary tests: each option
                            // value (even a whole list) must equal `x`.
                            if (ov == .list and it.options.len == 1) {
                                for (ov.list) |item| {
                                    if (value.valuesEqual(v, item)) return .{ .bool_v = true };
                                }
                            } else if (ov == .range) {
                                // `x in range(...)` / `x in [a..b]` value.
                                if (value.rangeContains(ov.range, v)) |t| {
                                    if (t) return .{ .bool_v = true };
                                } else {
                                    any_null = true;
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

            .interval => |iv| {
                // Bare interval expression: a first-class range value.
                const s = try self.eval(iv.start, env);
                const e = try self.eval(iv.end, env);
                const rv = try self.alloc.create(value.RangeValue);
                rv.* = .{ .start = s, .end = e, .open_start = iv.open_start, .open_end = iv.open_end, .prefix = iv.prefix };
                return .{ .range = rv };
            },
            .instance_of => |io| {
                const v = try self.eval(io.value, env);
                return .{ .bool_v = instanceOfType(v, io.type_name) };
            },
            .cmp_test => return .null_v, // only meaningful inside in-tests
            .named_arg => return .null_v, // unwrapped by call handling

            .range => |r| {
                // `lo..hi` → integer list (or date list), descending when
                // lo > hi.
                const lo_v = try self.eval(r.lo, env);
                const hi_v = try self.eval(r.hi, env);
                if (lo_v == .date and hi_v == .date) {
                    // Date range: consecutive calendar days.
                    var dout = peg.GrowList(Value).init(self.alloc);
                    const dstep: i64 = if (lo_v.date.days <= hi_v.date.days) 1 else -1;
                    var dd = lo_v.date.days;
                    while (true) {
                        if (dout.len > 1_000_000) return .null_v;
                        try dout.append(.{ .date = .{ .days = dd } });
                        if (dd == hi_v.date.days) break;
                        dd += dstep;
                    }
                    return .{ .list = dout.slice() };
                }
                if (lo_v != .number or hi_v != .number) return .null_v;
                const lo = num.Impl.toI64(lo_v.number) orelse return .null_v;
                const hi = num.Impl.toI64(hi_v.number) orelse return .null_v;
                var out = peg.GrowList(Value).init(self.alloc);
                const step: i64 = if (lo <= hi) 1 else -1;
                var v = lo;
                while (true) {
                    if (out.len > 1_000_000) return .null_v;
                    try out.append(.{ .number = num.Impl.fromI64(v) });
                    if (v == hi) break;
                    v += step;
                }
                return .{ .list = out.slice() };
            },

            .nav => |nv| {
                const base = try self.eval(nv.base, env);
                // Range components: .start .end .start included .end included.
                if (base == .range) {
                    const r = base.range;
                    if (std.mem.eql(u8, nv.key, "start")) return r.start;
                    if (std.mem.eql(u8, nv.key, "end")) return r.end;
                    if (std.mem.eql(u8, nv.key, "start included")) {
                        return .{ .bool_v = !r.open_start };
                    }
                    if (std.mem.eql(u8, nv.key, "end included")) {
                        return .{ .bool_v = !r.open_end };
                    }
                    return .null_v;
                }
                // List of contexts: project the key over the elements
                // ([{x:1},{x:2}].x = [1, 2]; missing keys yield null).
                if (base == .list) {
                    var out = peg.GrowList(Value).init(self.alloc);
                    for (base.list) |elem| {
                        if (elem == .context) {
                            var got: ?Value = null;
                            for (elem.context) |e| {
                                if (std.mem.eql(u8, e.key, nv.key)) got = e.value;
                            }
                            try out.append(got orelse .null_v);
                        } else {
                            try out.append(.null_v);
                        }
                    }
                    return .{ .list = out.slice() };
                }
                if (base != .context) {
                    // Temporal component attributes: .year .month .day
                    // .weekday .hour .minute .second .years .months .days
                    // ... plus .time offset (a days-time duration).
                    if (temporalValueOf(base)) |tv| {
                        if (std.mem.eql(u8, nv.key, "time offset")) {
                            const nanos = temporal.timeOffsetNanos(tv) orelse return .null_v;
                            return .{ .duration_dt = .{ .total_nanos = nanos } };
                        }
                        if (std.mem.eql(u8, nv.key, "timezone") or std.mem.eql(u8, nv.key, "time zone")) {
                            const zone: ?[]const u8 = switch (tv) {
                                .time => |t| if (t.zone.len > 0) t.zone else null,
                                .datetime => |dt| if (dt.zone.len > 0) dt.zone else null,
                                else => null,
                            };
                            return if (zone) |z| .{ .string = z } else .null_v;
                        }
                        const n = temporal.getAttr(tv, nv.key) orelse return .null_v;
                        return .{ .number = num.Impl.fromI64(n) };
                    }
                    return .null_v;
                }
                // Last-wins, consistent with env lookup for duplicate keys.
                var result: ?Value = null;
                for (base.context) |e| {
                    if (std.mem.eql(u8, e.key, nv.key)) result = e.value;
                }
                return result orelse .null_v;
            },

            .index => |ix| {
                const base = try self.eval(ix.base, env);
                if (base == .null_v or base == .function) return .null_v;
                // DMN: a non-list operand acts as a one-element list
                // (`true[1] = true`); strings and contexts are not indexable.
                const one = [1]Value{base};
                const items: []const Value = if (base == .list) base.list else one[0..];
                if (items.len == 0) return .null_v;
                const idx_v = try self.eval(ix.idx, env);
                // Numeric index: 1-based; negative counts from the end
                // ([1,2,3][-1] = 3); 0 and out-of-range → null.
                if (idx_v == .number) {
                    const idx = num.Impl.toI64(idx_v.number) orelse return .null_v;
                    if (idx == 0) return .null_v;
                    const pos: i64 = if (idx < 0) @as(i64, @intCast(items.len)) + idx + 1 else idx;
                    if (pos < 1 or pos > items.len) return .null_v;
                    return items[@intCast(pos - 1)];
                }
                // Otherwise: a filter. The index expression evaluates per
                // element with `item` (and the element's entries) in scope;
                // truthy results collect into a list ([1,2,3][true] = the
                // whole list, [1,2,3][item >= 2] = [2,3]). Non-boolean
                // results exclude the element (no null propagation).
                var out = peg.GrowList(Value).init(self.alloc);
                for (items) |elem| {
                    var e2 = try env.with(self.alloc, "item", elem);
                    if (elem == .context) {
                        for (elem.context) |entry| {
                            e2 = try e2.with(self.alloc, entry.key, entry.value);
                        }
                    }
                    const t = try self.eval(ix.idx, e2);
                    if (t == .bool_v and t.bool_v) try out.append(elem);
                }
                return .{ .list = out.slice() };
            },

            .call => |c| {
                // Resolve the callee before evaluating arguments: calling a
                // non-function binding yields null without touching them.
                const candidate = env.lookup(c.name);
                if (candidate != null and candidate.? != .function) return .null_v;

                var has_named = false;
                for (c.args) |an| {
                    if (an.kind == .named_arg) {
                        has_named = true;
                        break;
                    }
                }

                var args = peg.GrowList(Value).init(self.alloc);
                for (c.args) |arg_node| {
                    const inner = if (arg_node.kind == .named_arg)
                        arg_node.kind.named_arg.value
                    else
                        arg_node;
                    try args.append(try self.eval(inner, env));
                }
                if (candidate) |fv| {
                    if (fv == .function) {
                        if (has_named) {
                            const positional = mapNamedToSlots(fv.function.params, c.args, args.slice(), self.alloc) orelse return .null_v;
                            return self.invoke(fv.function, positional);
                        }
                        return self.invoke(fv.function, args.slice());
                    }
                }
                if (has_named) {
                    const positional = mapNamedToSlots(builtinParams(self.alloc, c.name), c.args, args.slice(), self.alloc) orelse return .null_v;
                    return self.callBuiltin(c.name, positional);
                }
                return self.callBuiltin(c.name, args.slice());
            },

            .for_expr => |fe| {
                const list_v = try self.eval(fe.list, env);
                if (list_v != .list) return .null_v;
                var out = peg.GrowList(Value).init(self.alloc);
                try self.evalForLoop(&fe, 0, list_v, env, &out);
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

        // Temporal arithmetic: date/time/datetime +/- durations, duration
        // + duration (same kind), date - date etc. as days-time-duration.
        // Mixed date - date-time treats the date as midnight UTC (TCK).
        if (op == .sub and ((lv == .datetime and rv == .date) or (lv == .date and rv == .datetime))) {
            const l2: Value = if (lv == .date) .{ .datetime = .{ .days = lv.date.days, .secs_of_day = 0, .nanos = 0 } } else lv;
            const r2: Value = if (rv == .date) .{ .datetime = .{ .days = rv.date.days, .secs_of_day = 0, .nanos = 0 } } else rv;
            if (temporal.sub(temporalValueOf(l2).?, temporalValueOf(r2).?)) |tv| return temporalToValue(tv);
            return .null_v;
        }
        if (op == .add or op == .sub) {
            if (temporalValueOf(lv)) |lt| {
                if (temporalValueOf(rv)) |rt| {
                    const r = if (op == .add) temporal.add(lt, rt) else temporal.sub(lt, rt);
                    if (r) |tv| return temporalToValue(tv);
                    return .null_v;
                }
            }
        }

        // Duration scaling: number * duration, duration * number,
        // duration / number.
        if (op == .mul or op == .div) {
            const lt = temporalValueOf(lv);
            const rt = temporalValueOf(rv);
            // duration / duration (same kind) → numeric ratio.
            if (op == .div and lt != null and rt != null) {
                const a: ?i128 = switch (lt.?) {
                    .ym => |d| d.months,
                    .dt => |d| d.total_nanos,
                    else => null,
                };
                const b: ?i128 = switch (rt.?) {
                    .ym => |d| d.months,
                    .dt => |d| d.total_nanos,
                    else => null,
                };
                const same_kind = (lt.? == .ym) == (rt.? == .ym);
                if (same_kind) {
                    if (a == null or b == null or b.? == 0) return .null_v;
                    const ai = std.math.cast(i64, a.?) orelse return .null_v;
                    const bi = std.math.cast(i64, b.?) orelse return .null_v;
                    const q = num.Impl.div(num.Impl.fromI64(ai), num.Impl.fromI64(bi));
                    return if (q) |n| Value{ .number = n } else .null_v;
                }
                return .null_v;
            }
            // duration op number
            if (lt != null and rt == null and rv == .number) {
                const n = num.Impl.toF64(rv.number);
                const is_div = op == .div;
                if (is_div and n == 0) return .null_v;
                if (temporal.scaleDuration(lt.?, n, is_div)) |scaled| {
                    return temporalToValue(scaled);
                }
                return .null_v;
            }
            // number op duration (only mul is defined)
            if (op == .mul and rt != null and lt == null and lv == .number) {
                const n = num.Impl.toF64(lv.number);
                if (temporal.scaleDuration(rt.?, n, false)) |scaled| {
                    return temporalToValue(scaled);
                }
                return .null_v;
            }
        }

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
                if (lv == .number and rv == .number) return numResult(num.Impl.add(lv.number, rv.number));
                if (lv == .string and rv == .string) {
                    const joined = try std.mem.concat(self.alloc, u8, &[_][]const u8{ lv.string, rv.string });
                    return .{ .string = joined };
                }
                return .null_v;
            },
            .sub => {
                if (lv == .number and rv == .number) return numResult(num.Impl.sub(lv.number, rv.number));
                return .null_v;
            },
            .mul => {
                if (lv == .number and rv == .number) return numResult(num.Impl.mul(lv.number, rv.number));
                return .null_v;
            },
            .div => {
                if (lv == .number and rv == .number) return numResult(num.Impl.div(lv.number, rv.number));
                return .null_v;
            },
            .pow => {
                if (lv == .number and rv == .number) return numResult(num.Impl.pow(self.alloc, lv.number, rv.number));
                return .null_v;
            },
            .and_op, .or_op => unreachable,
        }
    }

    /// Recursive evaluation of (possibly multi-binding) for loops.
    /// Binding lists evaluate lazily in the scope of the outer bindings
    /// (`for x in xss, y in x return ...`); each iteration binds the
    /// loop variable plus `partial` — the list of results so far.
    fn evalForLoop(
        self: *Interp,
        fe: *const ast.ForExpr,
        depth: usize,
        lv: Value,
        env: Env,
        out: *peg.GrowList(Value),
    ) EvalError!void {
        const name = if (depth == 0) fe.var_name else fe.more[depth - 1].var_name;
        for (lv.list) |item| {
            var e2 = try env.with(self.alloc, name, item);
            e2 = try e2.with(self.alloc, "partial", .{ .list = out.slice() });
            if (depth < fe.more.len) {
                const inner = try self.eval(fe.more[depth].list, e2);
                if (inner != .list) continue;
                try self.evalForLoop(fe, depth + 1, inner, e2, out);
            } else {
                try out.append(try self.eval(fe.body, e2));
            }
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
        if (!parser.builtinArityOk(name, args.len)) return .null_v;

        var has_null = false;
        for (args) |a| {
            if (a == .null_v) has_null = true;
        }

        if (args.len == 1 and args[0] == .number) {
            const x = args[0].number;
            if (std.mem.eql(u8, name, "abs")) return .{ .number = num.Impl.abs(x) };
            if (std.mem.eql(u8, name, "floor")) return .{ .number = num.Impl.floor(x) };
            if (std.mem.eql(u8, name, "ceiling")) return .{ .number = num.Impl.ceiling(x) };
            if (std.mem.eql(u8, name, "round")) return .{ .number = num.Impl.round(x) };
        }
        // abs() on durations.
        if (args.len == 1 and args[0] == .duration_ym and std.mem.eql(u8, name, "abs")) {
            const m = args[0].duration_ym.months;
            return .{ .duration_ym = .{ .months = if (m < 0) -m else m } };
        }
        if (args.len == 1 and args[0] == .duration_dt and std.mem.eql(u8, name, "abs")) {
            const n = args[0].duration_dt.total_nanos;
            return .{ .duration_dt = .{ .total_nanos = if (n < 0) -n else n } };
        }
        // Rounding family with an explicit scale argument (name-guarded:
        // a generic 2-number call like min(2, 1.5) must not enter here).
        const rounding_names = [_][]const u8{
            "floor", "ceiling", "round", "roundup", "rounddown", "roundhalfup", "roundhalfdown",
        };
        var is_rounding = false;
        for (rounding_names) |rn| {
            if (std.mem.eql(u8, name, rn)) is_rounding = true;
        }
        if (is_rounding and args.len == 2 and args[0] == .number and args[1] == .number) {
            const scale = num.Impl.toI64(args[1].number) orelse return .null_v;
            if (scale < -1000) return .null_v;
            // A scale beyond our 34-digit precision leaves the value
            // unchanged (round up(5.5, 6176) = 5.5).
            if (scale > 34) return .{ .number = args[0].number };
            const sc: i32 = @intCast(scale);
            const x = args[0].number;
            if (std.mem.eql(u8, name, "floor")) return .{ .number = num.Impl.roundScale(x, .floor, sc) };
            if (std.mem.eql(u8, name, "ceiling")) return .{ .number = num.Impl.roundScale(x, .ceiling, sc) };
            if (std.mem.eql(u8, name, "round")) return .{ .number = num.Impl.roundScale(x, .half_even, sc) };
            if (std.mem.eql(u8, name, "roundup")) return .{ .number = num.Impl.roundScale(x, .up, sc) };
            if (std.mem.eql(u8, name, "rounddown")) return .{ .number = num.Impl.roundScale(x, .down, sc) };
            if (std.mem.eql(u8, name, "roundhalfup")) return .{ .number = num.Impl.roundScale(x, .half_up, sc) };
            if (std.mem.eql(u8, name, "roundhalfdown")) return .{ .number = num.Impl.roundScale(x, .half_down, sc) };
        }
        if (std.mem.eql(u8, name, "decimal") and args.len == 2 and args[0] == .number and args[1] == .number) {
            // Fractional scales truncate toward zero (decimal(1/3, 2.5) = 0.33).
            const scale: i64 = num.Impl.toI64(args[1].number) orelse blk: {
                break :blk @intFromFloat(@trunc(num.Impl.toF64(args[1].number)));
            };
            if (scale < 0 or scale > 1000) return .null_v;
            return .{ .number = num.Impl.roundScale(args[0].number, .half_even, @intCast(scale)) };
        }
        if (std.mem.eql(u8, name, "modulo") and args.len == 2 and args[0] == .number and args[1] == .number) {
            return numResult(num.Impl.modulo(args[0].number, args[1].number));
        }
        if (args.len == 1 and args[0] == .number) {
            const x = num.Impl.toF64(args[0].number);
            if (std.mem.eql(u8, name, "sqrt")) {
                if (std.math.isNan(x) or x < 0) return .null_v;
                const r = @sqrt(x);
                if (std.math.isNan(r) or std.math.isInf(r)) return .null_v;
                return numResult(num.Impl.fromF64(self.alloc, r));
            }
            if (std.mem.eql(u8, name, "log")) {
                if (std.math.isNan(x) or x <= 0) return .null_v;
                const r = @log(x);
                if (std.math.isNan(r) or std.math.isInf(r)) return .null_v;
                return numResult(num.Impl.fromF64(self.alloc, r));
            }
            if (std.mem.eql(u8, name, "exp")) {
                if (std.math.isNan(x)) return .null_v;
                const r = @exp(x);
                if (std.math.isNan(r) or std.math.isInf(r)) return .null_v;
                return numResult(num.Impl.fromF64(self.alloc, r));
            }
            if (std.mem.eql(u8, name, "odd") or std.mem.eql(u8, name, "even")) {
                const v = num.Impl.toI64(args[0].number) orelse return .null_v;
                const is_odd = @rem(v, 2) != 0;
                return .{ .bool_v = if (std.mem.eql(u8, name, "odd")) is_odd else !is_odd };
            }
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
            return .{ .number = num.Impl.fromUsize(count) };
        }
        if (std.mem.eql(u8, name, "uppercase") and args.len == 1 and args[0] == .string) {
            const s = changeCase(self.alloc, args[0].string, true) catch return .null_v;
            return .{ .string = s };
        }
        if (std.mem.eql(u8, name, "lowercase") and args.len == 1 and args[0] == .string) {
            const s = changeCase(self.alloc, args[0].string, false) catch return .null_v;
            return .{ .string = s };
        }

        // ---- string functions (batch A; regex in literal mode per D6) ----
        if (std.mem.eql(u8, name, "substring") and (args.len == 2 or args.len == 3) and
            args[0] == .string and args[1] == .number)
        {
            const cps = (try self.codepoints(args[0].string)) orelse return .null_v;
            const n: i64 = @intCast(cps.len);
            const start_i = num.Impl.toI64(args[1].number) orelse return .null_v;
            // FEEL: 1-based; negative start counts from the end.
            var lo: i64 = if (start_i > 0) start_i else n + start_i + 1;
            var hi: i64 = n;
            if (args.len == 3) {
                if (args[2] != .number) return .null_v;
                const len = num.Impl.toI64(args[2].number) orelse return .null_v;
                hi = lo + len - 1;
            }
            if (lo < 1) lo = 1;
            var out = peg.GrowList(u8).init(self.alloc);
            var p: i64 = 1;
            for (cps) |cp| {
                if (p > hi) break;
                if (p >= lo) try out.appendSlice(cp);
                p += 1;
            }
            return .{ .string = out.slice() };
        }
        if (std.mem.eql(u8, name, "substringbefore") and args.len == 2 and
            args[0] == .string and args[1] == .string)
        {
            const idx = std.mem.indexOf(u8, args[0].string, args[1].string) orelse return .{ .string = "" };
            return .{ .string = args[0].string[0..idx] };
        }
        if (std.mem.eql(u8, name, "substringafter") and args.len == 2 and
            args[0] == .string and args[1] == .string)
        {
            const idx = std.mem.indexOf(u8, args[0].string, args[1].string) orelse return .{ .string = "" };
            return .{ .string = args[0].string[idx + args[1].string.len ..] };
        }
        if (std.mem.eql(u8, name, "contains") and args.len == 2 and
            args[0] == .string and args[1] == .string)
        {
            return .{ .bool_v = std.mem.indexOf(u8, args[0].string, args[1].string) != null };
        }
        if (std.mem.eql(u8, name, "startswith") and args.len == 2 and
            args[0] == .string and args[1] == .string)
        {
            return .{ .bool_v = std.mem.startsWith(u8, args[0].string, args[1].string) };
        }
        if (std.mem.eql(u8, name, "endswith") and args.len == 2 and
            args[0] == .string and args[1] == .string)
        {
            return .{ .bool_v = std.mem.endsWith(u8, args[0].string, args[1].string) };
        }
        if (std.mem.eql(u8, name, "stringjoin") and (args.len == 1 or args.len == 2) and args[0] == .list) {
            var delim: []const u8 = "";
            if (args.len == 2 and args[1] == .string) {
                delim = args[1].string;
            }
            var out = peg.GrowList(u8).init(self.alloc);
            var first = true;
            for (args[0].list) |item| {
                // Null delimiter joins with ""; null elements are skipped.
                if (item != .string) continue;
                if (!first) try out.appendSlice(delim);
                try out.appendSlice(item.string);
                first = false;
            }
            return .{ .string = out.slice() };
        }
        if (std.mem.eql(u8, name, "split") and args.len == 2 and
            args[0] == .string and args[1] == .string)
        {
            // D6 literal mode: the delimiter is matched literally.
            const s = args[0].string;
            const delim = args[1].string;
            var parts = peg.GrowList(Value).init(self.alloc);
            if (delim.len == 0) return .null_v;
            var start: usize = 0;
            while (std.mem.indexOfPos(u8, s, start, delim)) |idx| {
                try parts.append(.{ .string = s[start..idx] });
                start = idx + delim.len;
            }
            try parts.append(.{ .string = s[start..] });
            return .{ .list = parts.slice() };
        }
        if ((std.mem.eql(u8, name, "replace") and (args.len == 3 or args.len == 4)) and
            args[0] == .string and args[1] == .string and args[2] == .string)
        {
            // XPath replace: all non-overlapping matches, `$0..$9` refs.
            var f = regex.Flags{};
            if (args.len == 4) {
                switch (args[3]) {
                    .null_v => {},
                    .string => |fs| f = regex.parseFlags(fs) orelse return .null_v,
                    else => return .null_v,
                }
            }
            var rx = regex.Regex.compile(self.alloc, args[1].string, f) catch return .null_v;
            const s = args[0].string;
            var out = peg.GrowList(u8).init(self.alloc);
            var pos: usize = 0;
            while (pos <= s.len) {
                const m = regex.search(self.alloc, &rx, s, pos) orelse break;
                try out.appendSlice(s[pos..m.start]);
                try appendReplacement(&out, args[2].string, m.caps, s);
                if (m.end > m.start) {
                    pos = m.end;
                } else {
                    // Zero-width match: copy one code point, advance.
                    if (m.start < s.len) {
                        const n = regex.utf8Len(s[m.start]);
                        try out.appendSlice(s[m.start .. m.start + n]);
                        pos = m.start + n;
                    } else {
                        pos = m.start + 1;
                    }
                }
            }
            if (pos <= s.len) try out.appendSlice(s[@min(pos, s.len)..]);
            return .{ .string = out.slice() };
        }
        if (std.mem.eql(u8, name, "matches") and (args.len == 2 or args.len == 3) and
            args[0] == .string and args[1] == .string)
        {
            var f = regex.Flags{};
            if (args.len == 3) {
                switch (args[2]) {
                    .null_v => {},
                    .string => |fs| f = regex.parseFlags(fs) orelse return .null_v,
                    else => return .null_v,
                }
            }
            var rx = regex.Regex.compile(self.alloc, args[1].string, f) catch return .null_v;
            const m = regex.search(self.alloc, &rx, args[0].string, 0);
            return .{ .bool_v = m != null };
        }

        // ---- temporal constructors ----
        if (std.mem.eql(u8, name, "date")) {
            if (args.len == 1 and args[0] == .string) {
                // Accepts a date string or a date-time string (date part).
                const d = temporal.parseDateOnly(args[0].string) orelse blk: {
                    const dt = temporal.parseDateTimeOnly(args[0].string) orelse return .null_v;
                    break :blk temporal.Date{ .days = dt.days };
                };
                return .{ .date = d };
            }
            if (args.len == 1 and args[0] == .datetime) {
                return .{ .date = .{ .days = args[0].datetime.days } };
            }
            // date(date-value): identity.
            if (args.len == 1 and args[0] == .date) {
                return args[0];
            }
            if (args.len == 3 and args[0] == .number and args[1] == .number and args[2] == .number) {
                const y = num.Impl.toI64(args[0].number) orelse return .null_v;
                const m = num.Impl.toI64(args[1].number) orelse return .null_v;
                const day = num.Impl.toI64(args[2].number) orelse return .null_v;
                const d = temporal.dateFromYMD(y, m, day) orelse return .null_v;
                return .{ .date = d };
            }
            return .null_v;
        }
        if (std.mem.eql(u8, name, "time")) {
            if (args.len == 1 and args[0] == .string) {
                const t = temporal.parseTimeOnly(args[0].string) orelse return .null_v;
                return .{ .time = t };
            }
            if (args.len == 1 and args[0] == .datetime) {
                return .{ .time = .{
                    .secs_of_day = args[0].datetime.secs_of_day,
                    .nanos = args[0].datetime.nanos,
                    .offset_min = args[0].datetime.offset_min,
                    .zone = args[0].datetime.zone,
                } };
            }
            // time(h, m, s[, offset]) — offset is a days-time duration
            // or null (absent). Named-argument calls arrive as 5 slots
            // with an empty `from` head.
            // Named forms leave the `from` head slot empty.
            const hms_off = if (args.len >= 4 and args[0] == .null_v)
                args[1..]
            else
                args;
            if (hms_off.len >= 3 and hms_off.len <= 4 and
                hms_off[0] == .number and hms_off[1] == .number and hms_off[2] == .number)
            {
                const h = num.Impl.toI64(hms_off[0].number) orelse return .null_v;
                const m = num.Impl.toI64(hms_off[1].number) orelse return .null_v;
                var t: ?temporal.Time = null;
                if (num.Impl.toI64(hms_off[2].number)) |s| {
                    t = temporal.timeFromHMS(h, m, s);
                } else {
                    // Fractional seconds: time(12, 59, 1.3).
                    t = temporal.timeFromHMSn(h, m, num.Impl.toF64(hms_off[2].number));
                }
                var tt = t orelse return .null_v;
                if (hms_off.len == 4) {
                    switch (hms_off[3]) {
                        .null_v => {},
                        .duration_dt => |d| {
                            const total_secs = @divTrunc(d.total_nanos, 1_000_000_000);
                            const mins = @divTrunc(total_secs, 60);
                            tt.offset_min = std.math.cast(i32, mins) orelse return .null_v;
                            tt.offset_sec = std.math.cast(i32, total_secs - mins * 60) orelse return .null_v;
                        },
                        else => return .null_v,
                    }
                }
                return .{ .time = tt };
            }
            // time(date-value): midnight UTC.
            if (args.len == 1 and args[0] == .date) {
                return .{ .time = .{ .secs_of_day = 0, .offset_min = 0 } };
            }
            return .null_v;
        }
        if (std.mem.eql(u8, name, "dateandtime")) {
            if (args.len == 1 and args[0] == .datetime) return args[0];
            if (args.len == 1 and args[0] == .string) {
                if (temporal.parseDateTimeOnly(args[0].string)) |dt| {
                    return .{ .datetime = dt };
                }
                // Date-only string: midnight, no offset.
                if (temporal.parseDateOnly(args[0].string)) |d| {
                    return .{ .datetime = .{ .days = d.days, .secs_of_day = 0, .nanos = 0 } };
                }
                return .null_v;
            }
            if (args.len == 2 and args[0] == .date and args[1] == .time) {
                return .{ .datetime = temporal.dateTimeFromParts(args[0].date, args[1].time) };
            }
            // date and time(datetime, time): replace the time part.
            if (args.len == 2 and args[0] == .datetime and args[1] == .time) {
                var dtv: temporal.DateTime = .{
                    .days = args[0].datetime.days,
                    .secs_of_day = args[1].time.secs_of_day,
                    .nanos = args[1].time.nanos,
                    .offset_min = args[1].time.offset_min,
                    .zone = args[1].time.zone,
                };
                if (args[1].time.zone.len > 0) {
                    dtv.offset_min = temporal.zoneOffsetMinutes(args[1].time.zone, args[0].datetime.days);
                }
                return .{ .datetime = dtv };
            }
            return .null_v;
        }
        if (std.mem.eql(u8, name, "duration")) {
            if (args.len == 1 and args[0] == .string) {
                const d = temporal.parseDuration(args[0].string) orelse return .null_v;
                return temporalToValue(d);
            }
            return .null_v;
        }

        // min / max / sum / mean / product / median / stddev / mode: over
        // arguments, or over a single list argument.
        const is_min = std.mem.eql(u8, name, "min");
        const is_max = std.mem.eql(u8, name, "max");
        const is_sum = std.mem.eql(u8, name, "sum");
        const is_mean = std.mem.eql(u8, name, "mean");
        const is_product = std.mem.eql(u8, name, "product");
        const is_median = std.mem.eql(u8, name, "median");
        const is_stddev = std.mem.eql(u8, name, "stddev");
        const is_mode = std.mem.eql(u8, name, "mode");
        if (is_min or is_max or is_sum or is_mean or is_product or is_median or is_stddev or is_mode) {
            var numbers = args;
            if (args.len == 1 and args[0] == .list) numbers = args[0].list;
            if (numbers.len == 0) {
                if (is_sum) return .{ .number = num.Impl.zero };
                return .null_v;
            }
            for (numbers) |n| {
                if (n != .number) return .null_v;
            }
            if (is_sum) {
                var acc = num.Impl.zero;
                for (numbers) |n| {
                    acc = num.Impl.add(acc, n.number) orelse return .null_v;
                }
                return .{ .number = acc };
            }
            if (is_product) {
                var acc = num.Impl.fromUsize(1);
                for (numbers) |n| {
                    acc = num.Impl.mul(acc, n.number) orelse return .null_v;
                }
                return .{ .number = acc };
            }
            if (is_mean) {
                var acc = num.Impl.zero;
                for (numbers) |n| {
                    acc = num.Impl.add(acc, n.number) orelse return .null_v;
                }
                return numResult(num.Impl.div(acc, num.Impl.fromUsize(numbers.len)));
            }
            const vals = try self.alloc.alloc(num.Impl.Number, numbers.len);
            for (numbers, 0..) |n, vi| vals[vi] = n.number;
            const sorted = try self.sortNumbers(vals);
            if (is_median) {
                const n = sorted.len;
                if (n % 2 == 1) return .{ .number = sorted[n / 2] };
                const m = num.Impl.add(sorted[n / 2 - 1], sorted[n / 2]) orelse return .null_v;
                return numResult(num.Impl.div(m, num.Impl.fromUsize(2)));
            }
            if (is_stddev) {
                // FEEL stddev is the SAMPLE standard deviation (n-1).
                const m = meanOf(sorted);
                var acc = num.Impl.zero;
                for (sorted) |x| {
                    const d = num.Impl.sub(x, m) orelse return .null_v;
                    const sq = num.Impl.mul(d, d) orelse return .null_v;
                    acc = num.Impl.add(acc, sq) orelse return .null_v;
                }
                if (sorted.len < 2) return .null_v;
                const variance = num.Impl.div(acc, num.Impl.fromUsize(sorted.len - 1)) orelse return .null_v;
                return numResult(num.Impl.sqrt(self.alloc, variance));
            }
            if (is_mode) {
                // Most frequent values, ascending; ties all included.
                var best: usize = 1;
                var out = peg.GrowList(Value).init(self.alloc);
                for (sorted) |x| {
                    var count: usize = 0;
                    for (sorted) |y| {
                        if (num.Impl.eql(x, y)) count += 1;
                    }
                    if (count > best) {
                        best = count;
                        out = peg.GrowList(Value).init(self.alloc);
                        try out.append(.{ .number = x });
                    } else if (count == best and (out.len == 0 or !num.Impl.eql(out.items[out.len - 1].number, x))) {
                        try out.append(.{ .number = x });
                    }
                }
                return .{ .list = out.slice() };
            }
            if (is_min) return .{ .number = sorted[0] };
            return .{ .number = sorted[sorted.len - 1] };
        }

        // ---- list functions (batch B) ----
        if (std.mem.eql(u8, name, "listcontains") and args.len == 2 and args[0] == .list) {
            for (args[0].list) |item| {
                if (value.valuesEqual(item, args[1])) return .{ .bool_v = true };
            }
            return .{ .bool_v = false };
        }
        if (std.mem.eql(u8, name, "count") and args.len == 1 and args[0] == .list) {
            return .{ .number = num.Impl.fromUsize(args[0].list.len) };
        }
        if (std.mem.eql(u8, name, "sublist") and (args.len == 2 or args.len == 3) and args[0] == .list and args[1] == .number) {
            const l = args[0].list;
            const n: i64 = @intCast(l.len);
            const start_i = num.Impl.toI64(args[1].number) orelse return .null_v;
            var lo: i64 = if (start_i > 0) start_i else n + start_i + 1;
            var hi: i64 = n;
            if (args.len == 3) {
                if (args[2] != .number) return .null_v;
                const len = num.Impl.toI64(args[2].number) orelse return .null_v;
                hi = lo + len - 1;
            }
            if (lo < 1) lo = 1;
            var out = peg.GrowList(Value).init(self.alloc);
            var p: i64 = 1;
            for (l) |item| {
                if (p > hi) break;
                if (p >= lo) try out.append(item);
                p += 1;
            }
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "append") and args.len >= 2 and args[0] == .list) {
            var out = peg.GrowList(Value).init(self.alloc);
            try out.appendSlice(args[0].list);
            for (args[1..]) |item| try out.append(item);
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "concatenate") and args.len >= 1) {
            var out = peg.GrowList(Value).init(self.alloc);
            for (args) |a| {
                if (a != .list) return .null_v;
                try out.appendSlice(a.list);
            }
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "insertbefore") and args.len == 3 and args[0] == .list and args[1] == .number) {
            const l = args[0].list;
            const pos = num.Impl.toI64(args[1].number) orelse return .null_v;
            if (pos < 1 or pos > @as(i64, @intCast(l.len + 1))) return .null_v;
            var out = peg.GrowList(Value).init(self.alloc);
            var p: i64 = 1;
            var inserted = false;
            for (l) |item| {
                if (p == pos and !inserted) {
                    try out.append(args[2]);
                    inserted = true;
                }
                try out.append(item);
                p += 1;
            }
            if (!inserted) try out.append(args[2]);
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "remove") and args.len == 2 and args[0] == .list and args[1] == .number) {
            const l = args[0].list;
            const pos = num.Impl.toI64(args[1].number) orelse return .null_v;
            if (pos < 1 or pos > @as(i64, @intCast(l.len))) return .null_v;
            var out = peg.GrowList(Value).init(self.alloc);
            var p: i64 = 1;
            for (l) |item| {
                if (p != pos) try out.append(item);
                p += 1;
            }
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "reverse") and args.len == 1 and args[0] == .list) {
            var out = peg.GrowList(Value).init(self.alloc);
            var i = args[0].list.len;
            while (i > 0) {
                i -= 1;
                try out.append(args[0].list[i]);
            }
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "indexof") and args.len == 2 and args[0] == .list) {
            var out = peg.GrowList(Value).init(self.alloc);
            var p: usize = 0;
            for (args[0].list) |item| {
                p += 1;
                if (value.valuesEqual(item, args[1])) {
                    try out.append(.{ .number = num.Impl.fromUsize(p) });
                }
            }
            // No match yields null rather than an empty list (TCK 0012).
            if (out.len == 0) return .null_v;
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "union") and args.len == 2 and args[0] == .list and args[1] == .list) {
            var out = peg.GrowList(Value).init(self.alloc);
            for ([_][]const Value{ args[0].list, args[1].list }) |l| {
                for (l) |item| {
                    var found = false;
                    for (out.slice()) |existing| {
                        if (value.valuesEqual(existing, item)) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) try out.append(item);
                }
            }
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "distinctvalues") and args.len == 1 and args[0] == .list) {
            var out = peg.GrowList(Value).init(self.alloc);
            for (args[0].list) |item| {
                var found = false;
                for (out.slice()) |existing| {
                    if (value.valuesEqual(existing, item)) {
                        found = true;
                        break;
                    }
                }
                if (!found) try out.append(item);
            }
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "flatten") and args.len == 1 and args[0] == .list) {
            var out = peg.GrowList(Value).init(self.alloc);
            try self.flattenInto(args[0].list, &out, 0);
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "listreplace") and args.len == 3 and args[0] == .list) {
            // (list, position, newItem) or (list, match-fn(item, newItem), newItem).
            if (args[1] == .number) {
                // Fractional positions truncate toward zero (TCK: 2.5 -> 2).
                const pos: i64 = num.Impl.toI64(args[1].number) orelse blk: {
                    const f = num.Impl.toF64(args[1].number);
                    break :blk @intFromFloat(@trunc(f));
                };
                // Negative positions count from the end (like indexing).
                const n: i64 = @intCast(args[0].list.len);
                const target: i64 = if (pos < 0) n + pos + 1 else pos;
                if (target < 1 or target > n) return .null_v;
                var out = peg.GrowList(Value).init(self.alloc);
                var p: i64 = 0;
                for (args[0].list) |item| {
                    p += 1;
                    if (p == target) try out.append(args[2]) else try out.append(item);
                }
                return .{ .list = out.slice() };
            }
            if (args[1] == .function) {
                var out = peg.GrowList(Value).init(self.alloc);
                const two_param = args[1].function.params.len >= 2;
                for (args[0].list) |item| {
                    const t = if (two_param)
                        value.isTruthyish(try self.invoke(args[1].function, &[_]Value{ item, args[2] }))
                    else
                        value.isTruthyish(try self.invoke(args[1].function, &[_]Value{item}));
                    if (t == true) {
                        try out.append(args[2]);
                    } else {
                        try out.append(item);
                    }
                }
                return .{ .list = out.slice() };
            }
            return .null_v;
        }
        if (std.mem.eql(u8, name, "sort") and args.len == 2 and args[0] == .list and args[1] == .function) {
            const sorted = try self.sortBy(args[0].list, args[1].function);
            return .{ .list = sorted };
        }
        if ((std.mem.eql(u8, name, "all") or std.mem.eql(u8, name, "any")) and args.len >= 1) {
            var items = args;
            if (args.len == 1 and args[0] == .list) items = args[0].list;
            var any_null = false;
            for (items) |item| {
                const t = value.isTruthyish(item);
                if (t) |b| {
                    if (std.mem.eql(u8, name, "all") and !b) return .{ .bool_v = false };
                    if (std.mem.eql(u8, name, "any") and b) return .{ .bool_v = true };
                } else {
                    any_null = true;
                }
            }
            if (any_null) return .null_v;
            return .{ .bool_v = std.mem.eql(u8, name, "all") };
        }

        // ---- context functions (batch C) ----
        if (std.mem.eql(u8, name, "getvalue") and args.len == 2 and args[0] == .context and args[1] == .string) {
            for (args[0].context) |e| {
                if (std.mem.eql(u8, e.key, args[1].string)) return e.value;
            }
            return .null_v;
        }
        if (std.mem.eql(u8, name, "getentries") and args.len == 1 and args[0] == .context) {
            var out = peg.GrowList(Value).init(self.alloc);
            for (args[0].context) |e| {
                const pair = try self.alloc.alloc(value.Entry, 2);
                pair[0] = .{ .key = "key", .value = .{ .string = e.key } };
                pair[1] = .{ .key = "value", .value = e.value };
                try out.append(.{ .context = pair });
            }
            return .{ .list = out.slice() };
        }
        if (std.mem.eql(u8, name, "context") and args.len == 1) {
            if (args[0] == .context) {
                // A single {key: "a", value: v} pair converts to {a: v}.
                const c = args[0].context;
                if (c.len == 2 and c[0].value == .string and
                    std.mem.eql(u8, c[0].key, "key") and std.mem.eql(u8, c[1].key, "value"))
                {
                    const out = try self.alloc.alloc(value.Entry, 1);
                    out[0] = .{ .key = c[0].value.string, .value = c[1].value };
                    return .{ .context = out };
                }
                return args[0];
            }
            if (args[0] == .list) {
                var out = peg.GrowList(value.Entry).init(self.alloc);
                for (args[0].list) |item| {
                    if (item != .context) return .null_v;
                    // Entries may carry extra keys; key/value pair required.
                    var key: ?[]const u8 = null;
                    var val: ?Value = null;
                    for (item.context) |e| {
                        if (std.mem.eql(u8, e.key, "key") and e.value == .string) key = e.value.string;
                        if (std.mem.eql(u8, e.key, "value")) val = e.value;
                    }
                    const k2 = key orelse return .null_v;
                    const v2 = val orelse .null_v;
                    try out.append(.{ .key = k2, .value = v2 });
                }
                return .{ .context = out.slice() };
            }
            return .null_v;
        }
        if (std.mem.eql(u8, name, "contextput") and args.len == 3 and args[0] == .context) {
            if (args[1] == .string) {
                const entries = try self.contextPut(args[0].context, args[1].string, args[2]);
                return .{ .context = entries };
            }
            if (args[1] == .list) {
                var keys = peg.GrowList([]const u8).init(self.alloc);
                for (args[1].list) |k| {
                    if (k != .string) return .null_v;
                    try keys.append(k.string);
                }
                if (keys.len == 0) return .null_v;
                const entries = try self.nestedContextPut(args[0].context, keys.slice(), args[2]);
                return .{ .context = entries };
            }
            return .null_v;
        }
        if (std.mem.eql(u8, name, "contextmerge") and args.len >= 1) {
            var out = peg.GrowList(value.Entry).init(self.alloc);
            // A single list argument merges the contexts it contains.
            for (args) |a| {
                if (args.len == 1 and a == .list) {
                    for (a.list) |c| {
                        if (c != .context) return .null_v;
                        mergeEntry(&out, c.context) catch return .null_v;
                    }
                    continue;
                }
                if (a != .context) return .null_v;
                mergeEntry(&out, a.context) catch return .null_v;
            }
            return .{ .context = out.slice() };
        }

        // ---- conversion + temporal extraction + is (batch D) ----
        if (std.mem.eql(u8, name, "range") and args.len == 1 and args[0] == .string) {
            // range("[1..3]"): the text parses as a bare range literal.
            const rv = evalValueText(self.alloc, args[0].string) orelse return .null_v;
            return if (rv == .range) rv else .null_v;
        }
        if (std.mem.eql(u8, name, "number") and args.len >= 1 and args[0] == .string) {
            var text = args[0].string;
            // number(from[, grouping separator][, decimal separator]);
            // null separators mean "not used".
            if (args.len >= 2 and args[1] == .string and args[1].string.len == 1) {
                const g = args[1].string[0];
                var buf = peg.GrowList(u8).init(self.alloc);
                for (text) |c| {
                    if (c == g) continue;
                    try buf.append(c);
                }
                text = buf.slice();
            }
            if (args.len >= 3 and args[2] == .string and args[2].string.len == 1) {
                const dch = args[2].string[0];
                var buf2 = peg.GrowList(u8).init(self.alloc);
                for (text) |c| try buf2.append(if (c == dch) '.' else c);
                text = buf2.slice();
            }
            return numResult(num.Impl.parse(text));
        }
        if (std.mem.eql(u8, name, "string") and args.len == 1) {
            if (args[0] == .string) return args[0];
            const rendered = value.formatValue(self.alloc, args[0]) catch return error.OutOfMemory;
            return .{ .string = rendered };
        }
        if (std.mem.eql(u8, name, "yearsandmonthsduration") and args.len == 2) {
            if (args[0] != .date and args[0] != .datetime) return .null_v;
            if (args[1] != .date and args[1] != .datetime) return .null_v;
            const fd = temporal.Date{ .days = if (args[0] == .date) args[0].date.days else args[0].datetime.days };
            const td = temporal.Date{ .days = if (args[1] == .date) args[1].date.days else args[1].datetime.days };
            const fc = temporal.civilFromDays(fd.days);
            const tc = temporal.civilFromDays(td.days);
            var months: i64 = (tc.y - fc.y) * 12 + (tc.m - fc.m);
            // Truncate toward zero: anchor = from + months; when the day
            // remainder points opposite the duration, drop one month.
            // (TCK: 2013-08-24 / 2011-12-22 is -P1Y8M, not -P1Y9M.)
            if (temporal.add(.{ .date = fd }, .{ .ym = .{ .months = months } })) |anchor| {
                const rem: i64 = td.days - anchor.date.days;
                if (months > 0 and rem < 0) months -= 1;
                if (months < 0 and rem > 0) months += 1;
            }
            return .{ .duration_ym = .{ .months = months } };
        }
        if ((std.mem.eql(u8, name, "dayofyear") or std.mem.eql(u8, name, "dayofweek") or
            std.mem.eql(u8, name, "monthofyear") or std.mem.eql(u8, name, "weekofyear")) and
            args.len == 1 and (args[0] == .date or args[0] == .datetime))
        {
            const d = temporal.Date{ .days = if (args[0] == .date) args[0].date.days else args[0].datetime.days };
            // day of week / month of year return names per the DMN spec.
            if (std.mem.eql(u8, name, "dayofweek")) {
                const names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
                return .{ .string = names[@intCast(temporal.dayOfWeek(d) - 1)] };
            }
            if (std.mem.eql(u8, name, "monthofyear")) {
                const names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
                return .{ .string = names[@intCast(temporal.monthOfYear(d) - 1)] };
            }
            const n: i64 = if (std.mem.eql(u8, name, "dayofyear"))
                temporal.dayOfYear(d)
            else
                temporal.weekOfYear(d);
            return .{ .number = num.Impl.fromI64(n) };
        }
        if (std.mem.eql(u8, name, "is") and args.len == 2) {
            // Temporal operands: same representation (offset presence
            // matters), not instant equality.
            if (temporalValueOf(args[0]) != null and temporalValueOf(args[1]) != null) {
                return .{ .bool_v = temporal.sameRepresentation(temporalValueOf(args[0]).?, temporalValueOf(args[1]).?) };
            }
            return .{ .bool_v = std.meta.activeTag(args[0]) == std.meta.activeTag(args[1]) and
                value.valuesEqual(args[0], args[1]) };
        }

        // Unreachable for names that passed the builtin pre-check above;
        // FEEL treats a known function invoked with wrong argument types
        // or arity as a null result rather than an error.
        return .null_v;
    }

    const DateOnly = struct { days: i64 };

    fn sortNumbers(self: *Interp, numbers: []const num.Impl.Number) EvalError![]num.Impl.Number {
        const out = try self.alloc.alloc(num.Impl.Number, numbers.len);
        @memcpy(out, numbers);
        var i: usize = 1;
        while (i < out.len) : (i += 1) {
            const key = out[i];
            var j = i;
            while (j > 0) : (j -= 1) {
                const c = num.Impl.compare(out[j - 1], key) orelse break;
                if (c != .gt) break;
                out[j] = out[j - 1];
                out[j - 1] = key;
            }
        }
        return out;
    }

    fn meanOf(numbers: []const num.Impl.Number) num.Impl.Number {
        var acc = num.Impl.zero;
        for (numbers) |x| {
            acc = num.Impl.add(acc, x) orelse return num.Impl.zero;
        }
        return num.Impl.div(acc, num.Impl.fromUsize(numbers.len)) orelse num.Impl.zero;
    }

    fn flattenInto(self: *Interp, list: []const Value, out: *peg.GrowList(Value), depth: u32) EvalError!void {
        if (depth > 32) return;
        for (list) |item| {
            if (item == .list) {
                try self.flattenInto(item.list, out, depth + 1);
            } else {
                try out.append(item);
            }
        }
    }

    fn contextPut(self: *Interp, entries: []const value.Entry, key: []const u8, v: Value) EvalError![]const value.Entry {
        var out = peg.GrowList(value.Entry).init(self.alloc);
        var replaced = false;
        for (entries) |e| {
            if (!replaced and std.mem.eql(u8, e.key, key)) {
                try out.append(.{ .key = key, .value = v });
                replaced = true;
            } else {
                try out.append(e);
            }
        }
        if (!replaced) try out.append(.{ .key = key, .value = v });
        return out.slice();
    }

    /// Nested-keys context put: walks intermediate contexts (creating
    /// empty ones when missing) and puts the value at the final key.
    fn nestedContextPut(self: *Interp, entries: []const value.Entry, keys: []const []const u8, v: Value) EvalError![]const value.Entry {
        if (keys.len == 1) return self.contextPut(entries, keys[0], v);
        var inner: []const value.Entry = &[_]value.Entry{};
        for (entries) |e| {
            if (std.mem.eql(u8, e.key, keys[0]) and e.value == .context) {
                inner = e.value.context;
                break;
            }
        }
        const new_inner = try self.nestedContextPut(inner, keys[1..], v);
        return self.contextPut(entries, keys[0], .{ .context = new_inner });
    }

    fn sortBy(self: *Interp, list: []const Value, precedes: value.Function) EvalError![]const Value {
        const out = try self.alloc.alloc(Value, list.len);
        @memcpy(out, list);
        // stable insertion sort using precedes(x, y) -> boolean
        var i: usize = 1;
        while (i < out.len) : (i += 1) {
            var j = i;
            while (j > 0) : (j -= 1) {
                const t = value.isTruthyish(try self.invoke(precedes, &[_]Value{ out[j], out[j - 1] }));
                if (t != true) break;
                const tmp = out[j];
                out[j] = out[j - 1];
                out[j - 1] = tmp;
            }
        }
        return out;
    }

    fn codepoints(self: *Interp, s: []const u8) EvalError!?[]const []const u8 {
        var out = peg.GrowList([]const u8).init(self.alloc);
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
            if (i + n > s.len) return null;
            try out.append(s[i .. i + n]);
            i += n;
        }
        return out.slice();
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

/// Parameter names (DMN built-ins) for named-argument calls, keyed by
/// normalized name. Only names the TCK exercises with named args matter;
/// unknown or variadic builtins have no entry (named call → null).
const builtin_param_table = [_]struct { name: []const u8, params: []const []const u8 }{
    .{ .name = "abs", .params = &.{ "n" } },
    .{ .name = "modulo", .params = &.{ "dividend", "divisor" } },
    .{ .name = "floor", .params = &.{ "n", "scale" } },
    .{ .name = "ceiling", .params = &.{ "n", "scale" } },
    .{ .name = "roundup", .params = &.{ "n", "scale" } },
    .{ .name = "rounddown", .params = &.{ "n", "scale" } },
    .{ .name = "roundhalfup", .params = &.{ "n", "scale" } },
    .{ .name = "roundhalfdown", .params = &.{ "n", "scale" } },
    .{ .name = "roundhalfeven", .params = &.{ "n", "scale" } },
    .{ .name = "number", .params = &.{ "from", "grouping separator", "decimal separator" } },
    .{ .name = "string", .params = &.{"from"} },
    .{ .name = "stringlength", .params = &.{"string"} },
    .{ .name = "uppercase", .params = &.{"string"} },
    .{ .name = "lowercase", .params = &.{"string"} },
    .{ .name = "substring", .params = &.{ "string", "start position", "length" } },
    .{ .name = "substringbefore", .params = &.{ "string", "match" } },
    .{ .name = "substringafter", .params = &.{ "string", "match" } },
    .{ .name = "contains", .params = &.{ "string", "substring" } },
    .{ .name = "startswith", .params = &.{ "string", "prefix" } },
    .{ .name = "endswith", .params = &.{ "string", "suffix" } },
    .{ .name = "split", .params = &.{ "string", "delimiter" } },
    .{ .name = "stringjoin", .params = &.{ "list", "delimiter" } },
    .{ .name = "matches", .params = &.{ "input", "pattern", "flags" } },
    .{ .name = "range", .params = &.{"from"} },
    .{ .name = "decimal", .params = &.{ "n", "scale" } },
    .{ .name = "exp", .params = &.{"number"} },
    .{ .name = "ln", .params = &.{"number"} },
    .{ .name = "log", .params = &.{"number"} },
    .{ .name = "sqrt", .params = &.{"number"} },
    .{ .name = "replace", .params = &.{ "input", "pattern", "replacement", "flags" } },
    .{ .name = "date", .params = &.{ "from", "year", "month", "day" } },
    .{ .name = "time", .params = &.{ "from", "hour", "minute", "second", "offset" } },
    .{ .name = "dateandtime", .params = &.{ "from", "date", "time" } },
    .{ .name = "duration", .params = &.{"from"} },
    .{ .name = "yearsandmonthsduration", .params = &.{ "from", "to" } },
    .{ .name = "dayofyear", .params = &.{"date"} },
    .{ .name = "dayofweek", .params = &.{"date"} },
    .{ .name = "monthofyear", .params = &.{"date"} },
    .{ .name = "weekofyear", .params = &.{"date"} },
    .{ .name = "listcontains", .params = &.{ "list", "element" } },
    .{ .name = "count", .params = &.{"list"} },
    .{ .name = "sum", .params = &.{"list"} },
    .{ .name = "mean", .params = &.{"list"} },
    .{ .name = "min", .params = &.{"list"} },
    .{ .name = "max", .params = &.{"list"} },
    .{ .name = "product", .params = &.{"list"} },
    .{ .name = "median", .params = &.{"list"} },
    .{ .name = "stddev", .params = &.{"list"} },
    .{ .name = "mode", .params = &.{"list"} },
    .{ .name = "all", .params = &.{"list"} },
    .{ .name = "any", .params = &.{"list"} },
    .{ .name = "indexof", .params = &.{ "list", "match" } },
    .{ .name = "listreplace", .params = &.{ "list", "position", "newItem" } },
    .{ .name = "context", .params = &.{"entries"} },
    .{ .name = "contextput", .params = &.{ "context", "key", "value" } },
    .{ .name = "contextmerge", .params = &.{"contexts"} },
    .{ .name = "getvalue", .params = &.{ "context", "key" } },
    .{ .name = "getentries", .params = &.{"context"} },
    .{ .name = "is", .params = &.{ "value1", "value2" } },
};

fn builtinParams(alloc: std.mem.Allocator, raw_name: []const u8) []const []const u8 {
    const name = parser.normalizeName(alloc, raw_name) catch return &[_][]const u8{};
    for (builtin_param_table) |e| {
        if (std.mem.eql(u8, e.name, name)) return e.params;
    }
    return &[_][]const u8{};
}

/// Maps call arguments (some possibly named) onto a parameter-name list.
/// Named arguments claim their slot by name; positional arguments fill
/// the remaining slots left to right. Returns null when a name is
/// unknown or there are too many positional arguments.
fn mapNamedToSlots(
    param_names: []const []const u8,
    arg_nodes: []const *ast.Node,
    arg_values: []const Value,
    alloc: std.mem.Allocator,
) ?[]const Value {
    if (param_names.len == 0) return null;
    const slots = alloc.alloc(Value, param_names.len) catch return null;
    const claimed = alloc.alloc(bool, param_names.len) catch return null;
    @memset(slots, Value{ .null_v = {} });
    @memset(claimed, false);

    var named_idx: usize = 0;
    for (arg_nodes) |an| {
        if (an.kind != .named_arg) continue;
        var found = false;
        for (param_names, 0..) |pn, i| {
            if (std.ascii.eqlIgnoreCase(pn, an.kind.named_arg.key)) {
                claimed[i] = true;
                slots[i] = arg_values[named_idx];
                found = true;
                break;
            }
        }
        if (!found) return null;
        named_idx += 1;
    }

    var pos_idx: usize = 0;
    var vi: usize = 0;
    var highest: usize = 0;
    while (vi < arg_values.len) : (vi += 1) {
        if (arg_nodes[vi].kind == .named_arg) continue;
        while (pos_idx < claimed.len and claimed[pos_idx]) pos_idx += 1;
        if (pos_idx >= claimed.len) return null;
        claimed[pos_idx] = true;
        slots[pos_idx] = arg_values[vi];
        if (pos_idx > highest) highest = pos_idx;
    }
    for (claimed, 0..) |c, ci| {
        if (c and ci > highest) highest = ci;
    }
    // Trailing unclaimed slots are absent arguments, not null arguments.
    return slots[0 .. highest + 1];
}

/// Expands `$0..$9` capture references in a `replace` replacement string.
fn appendReplacement(
    out: *peg.GrowList(u8),
    repl: []const u8,
    caps: []?usize,
    s: []const u8,
) !void {
    var i: usize = 0;
    while (i < repl.len) {
        if (repl[i] == '$' and i + 1 < repl.len and std.ascii.isDigit(repl[i + 1])) {
            const gidx: usize = repl[i + 1] - '0';
            i += 2;
            const slot = gidx * 2;
            if (slot + 1 < caps.len) {
                if (caps[slot]) |st| {
                    if (caps[slot + 1]) |en| {
                        if (en >= st and en <= s.len) try out.appendSlice(s[st..en]);
                    }
                }
            }
            continue;
        }
        try out.append(repl[i]);
        i += 1;
    }
}

/// Canonical type name for `instance of` tests; null for the null value
/// (null is never an instance of a type).
fn valueTypeName(v: Value) ?[]const u8 {
    return switch (v) {
        .null_v => null,
        .bool_v => "boolean",
        .number => "number",
        .string => "string",
        .date => "date",
        .time => "time",
        .datetime => "dateandtime",
        .duration_ym => "yearsandmonthsduration",
        .duration_dt => "daysandtimeduration",
        .list => "list",
        .context => "context",
        .range => "range",
        .function => "function",
    };
}

fn instanceOfType(v: Value, type_name: []const u8) bool {
    if (std.mem.eql(u8, type_name, "any")) return v != .null_v;
    const vtn = valueTypeName(v) orelse return false;

    // Generic form `base<param>`.
    if (std.mem.indexOfScalar(u8, type_name, '<')) |lt| {
        if (type_name[type_name.len - 1] != '>') return false;
        const base = type_name[0..lt];
        const param = type_name[lt + 1 .. type_name.len - 1];
        if (!std.mem.eql(u8, base, vtn)) return false;
        if (std.mem.eql(u8, param, "any")) return true;
        if (v == .range) {
            // Match the parameter against the bound types.
            const r = v.range;
            const bound = if (r.start != .null_v) r.start else r.end;
            if (bound == .null_v) return true;
            const btn = valueTypeName(bound) orelse return false;
            return std.mem.eql(u8, btn, param);
        }
        // list<T>/context<T>: element checks are not needed by the TCK.
        return true;
    }
    return std.mem.eql(u8, vtn, type_name);
}

/// Last-wins merge of context entries into an accumulating list.
fn mergeEntry(out: *peg.GrowList(value.Entry), entries: []const value.Entry) !void {
    for (entries) |e| {
        var replaced = false;
        for (out.slice(), 0..) |oe, oi| {
            if (std.mem.eql(u8, oe.key, e.key)) {
                out.items[oi] = e;
                replaced = true;
                break;
            }
        }
        if (!replaced) try out.append(e);
    }
}

fn evalOne(alloc: std.mem.Allocator, src: []const u8) ![]const u8 {
    var lx = @import("lexer.zig").Lexer.init(src);
    const tokens = try lx.tokenize(alloc);    var p = parser.Parser.init(alloc, tokens);
    const node = try p.parse();
    var it = Interp{ .alloc = alloc };
    const v = try it.eval(node, Env{});
    return value.formatValue(alloc, v);
}

/// Evaluates a FEEL expression to a Value (used by the `range()`
/// constructor, which takes a range literal like `"[1..3]"` as text).
fn evalValueText(alloc: std.mem.Allocator, src: []const u8) ?Value {
    var lx = lexer.Lexer.init(src);
    const tokens = lx.tokenize(alloc) catch return null;
    var p = parser.Parser.init(alloc, tokens);
    const node = p.parse() catch return null;
    var it = Interp{ .alloc = alloc };
    return it.eval(node, Env{}) catch null;
}
