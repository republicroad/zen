//! Packrat PEG parser for the FEEL core-expression subset.
//!
//! Every rule is a plain function over a token cursor, memoized on
//! (rule, token position) by `rule()`. Discipline: on any internal
//! mismatch a rule restores the cursor to its entry position and returns
//! null; failures record the deepest expectation for diagnostics.

const std = @import("std");
const tok = @import("token.zig");
const ast = @import("ast.zig");
const num = @import("num.zig");
const peg = @import("peg.zig");
const temporal = @import("temporal.zig");

const Token = tok.Token;
const Kind = tok.Kind;
const Node = ast.Node;

pub const ParseError = error{ OutOfMemory, SyntaxError };

/// Normalized (lowercased, space-stripped) names of the builtin functions
/// implemented by the interpreter. Multi-word FEEL names such as
/// "string length" normalize to "stringlength".
/// Builtin function registry: normalized name + accepted arity range.
/// Single source of truth for name membership and arity pre-checks.
pub const BuiltinDef = struct {
    name: []const u8,
    min_args: u8,
    max_args: u8,
};

pub const builtin_defs = [_]BuiltinDef{
    // numeric
    .{ .name = "abs", .min_args = 1, .max_args = 1 },
    .{ .name = "min", .min_args = 1, .max_args = 99 },
    .{ .name = "max", .min_args = 1, .max_args = 99 },
    .{ .name = "sum", .min_args = 1, .max_args = 99 },
    .{ .name = "mean", .min_args = 1, .max_args = 99 },
    .{ .name = "product", .min_args = 1, .max_args = 99 },
    .{ .name = "median", .min_args = 1, .max_args = 99 },
    .{ .name = "stddev", .min_args = 1, .max_args = 99 },
    .{ .name = "mode", .min_args = 1, .max_args = 99 },
    .{ .name = "floor", .min_args = 1, .max_args = 2 },
    .{ .name = "ceiling", .min_args = 1, .max_args = 2 },
    .{ .name = "round", .min_args = 1, .max_args = 2 },
    .{ .name = "roundup", .min_args = 2, .max_args = 2 },
    .{ .name = "rounddown", .min_args = 2, .max_args = 2 },
    .{ .name = "roundhalfup", .min_args = 2, .max_args = 2 },
    .{ .name = "roundhalfdown", .min_args = 2, .max_args = 2 },
    .{ .name = "decimal", .min_args = 2, .max_args = 2 },
    .{ .name = "modulo", .min_args = 2, .max_args = 2 },
    .{ .name = "sqrt", .min_args = 1, .max_args = 1 },
    .{ .name = "log", .min_args = 1, .max_args = 1 },
    .{ .name = "exp", .min_args = 1, .max_args = 1 },
    .{ .name = "odd", .min_args = 1, .max_args = 1 },
    .{ .name = "even", .min_args = 1, .max_args = 1 },
    // boolean
    .{ .name = "not", .min_args = 1, .max_args = 1 },
    // string
    .{ .name = "stringlength", .min_args = 1, .max_args = 1 },
    .{ .name = "uppercase", .min_args = 1, .max_args = 1 },
    .{ .name = "lowercase", .min_args = 1, .max_args = 1 },
    .{ .name = "substring", .min_args = 2, .max_args = 3 },
    .{ .name = "substringbefore", .min_args = 2, .max_args = 2 },
    .{ .name = "substringafter", .min_args = 2, .max_args = 2 },
    .{ .name = "contains", .min_args = 2, .max_args = 2 },
    .{ .name = "startswith", .min_args = 2, .max_args = 2 },
    .{ .name = "endswith", .min_args = 2, .max_args = 2 },
    .{ .name = "stringjoin", .min_args = 1, .max_args = 2 },
    .{ .name = "split", .min_args = 2, .max_args = 2 },
    .{ .name = "replace", .min_args = 3, .max_args = 4 },
    .{ .name = "matches", .min_args = 2, .max_args = 3 },
    .{ .name = "range", .min_args = 1, .max_args = 1 },
    // list
    .{ .name = "listcontains", .min_args = 2, .max_args = 2 },
    .{ .name = "count", .min_args = 1, .max_args = 1 },
    .{ .name = "sublist", .min_args = 2, .max_args = 3 },
    .{ .name = "append", .min_args = 2, .max_args = 99 },
    .{ .name = "concatenate", .min_args = 1, .max_args = 99 },
    .{ .name = "insertbefore", .min_args = 3, .max_args = 3 },
    .{ .name = "remove", .min_args = 2, .max_args = 2 },
    .{ .name = "reverse", .min_args = 1, .max_args = 1 },
    .{ .name = "indexof", .min_args = 2, .max_args = 2 },
    .{ .name = "union", .min_args = 2, .max_args = 2 },
    .{ .name = "distinctvalues", .min_args = 1, .max_args = 1 },
    .{ .name = "flatten", .min_args = 1, .max_args = 1 },
    .{ .name = "listreplace", .min_args = 3, .max_args = 3 },
    .{ .name = "sort", .min_args = 2, .max_args = 2 },
    .{ .name = "all", .min_args = 1, .max_args = 99 },
    .{ .name = "any", .min_args = 1, .max_args = 99 },
    // context
    .{ .name = "getvalue", .min_args = 2, .max_args = 2 },
    .{ .name = "getentries", .min_args = 1, .max_args = 1 },
    .{ .name = "context", .min_args = 1, .max_args = 1 },
    .{ .name = "contextput", .min_args = 3, .max_args = 3 },
    .{ .name = "contextmerge", .min_args = 1, .max_args = 99 },
    // conversion
    .{ .name = "number", .min_args = 1, .max_args = 3 },
    .{ .name = "string", .min_args = 1, .max_args = 1 },
    .{ .name = "yearsandmonthsduration", .min_args = 2, .max_args = 2 },
    .{ .name = "date", .min_args = 1, .max_args = 3 },
    .{ .name = "time", .min_args = 1, .max_args = 5 }, // 5 = named-arg slots (from,h,m,s,offset)
    .{ .name = "dateandtime", .min_args = 1, .max_args = 3 },
    .{ .name = "duration", .min_args = 1, .max_args = 1 },
    // temporal extraction / identity
    .{ .name = "dayofyear", .min_args = 1, .max_args = 1 },
    .{ .name = "dayofweek", .min_args = 1, .max_args = 1 },
    .{ .name = "monthofyear", .min_args = 1, .max_args = 1 },
    .{ .name = "weekofyear", .min_args = 1, .max_args = 1 },
    .{ .name = "is", .min_args = 2, .max_args = 2 },
};

pub fn isBuiltinName(normalized: []const u8) bool {
    inline for (builtin_defs) |d| {
        if (std.mem.eql(u8, d.name, normalized)) return true;
    }
    return false;
}

pub fn builtinArityOk(normalized: []const u8, n: usize) bool {
    inline for (builtin_defs) |d| {
        if (std.mem.eql(u8, d.name, normalized)) return n >= d.min_args and n <= d.max_args;
    }
    return false;
}

pub fn normalizeName(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var w: usize = 0;
    const buf = try alloc.alloc(u8, name.len);
    for (name) |ch| {
        if (ch == ' ') continue;
        buf[w] = std.ascii.toLower(ch);
        w += 1;
    }
    return buf[0..w];
}

pub const Parser = struct {
    alloc: std.mem.Allocator,
    tokens: []const Token,
    pos: u32 = 0,
    memo: peg.Memo,
    deepest_pos: u32 = 0,
    deepest_byte: u32 = 0,
    deepest_msg: []const u8 = "expression expected",

    /// Set while an `in`-membership paren list is being parsed; bare
    /// interval items (`x in (1..3, 7..9)`) are only valid inside it and
    /// inherit open boundaries from the wrapping parentheses.
    paren_list_open: bool = false,
    depth: u32 = 0,
    max_depth: u32 = 256,
    /// DMN names that may contain spaces or hyphens ("decision A 1",
    /// "Pre-bureauRiskCategory"). When provided, the parser merges name
    /// token runs whose joined form matches one of these.
    known_names: []const []const u8 = &[_][]const u8{},
    /// Unary-tests mode: enables `?` input references, operator-first
    /// comparisons and `not(a, b)` list-negation at expression start.
    unary_mode: bool = false,

    pub fn init(alloc: std.mem.Allocator, tokens: []const Token) Parser {
        return .{ .alloc = alloc, .tokens = tokens, .memo = peg.Memo.init(alloc) };
    }

    pub fn parse(self: *Parser) ParseError!*Node {
        const node = (try self.rule(.expression)) orelse return error.SyntaxError;
        if (!self.atKind(.eof)) {
            self.fail("unexpected input after expression");
            return error.SyntaxError;
        }
        return node;
    }

    /// Unary-tests entry point: comma-separated positive unary tests
    /// (disjunction), `-` meaning "any input", implicit `?` input.
    pub fn parseUnaryTests(self: *Parser) ParseError!*Node {
        self.unary_mode = true;
        if (self.atKind(.eof)) {
            // Empty unary test: no tokens consumed, so build the node
            // directly (mkNode would read tokens[pos - 1] out of bounds).
            const node = try self.alloc.create(Node);
            node.* = .{ .span = .{ .start = 0, .end = 0 }, .kind = .any_true };
            return node;
        }
        // `-` (followed by end or comma) means "any input value".
        if (self.atKind(.minus) and (self.tokens[self.pos + 1].kind == .eof or
            self.tokens[self.pos + 1].kind == .comma))
        {
            const start_byte = self.peekTok().span.start;
            const end_byte = self.peekTok().span.end;
            self.pos += 1;
            const node = try self.alloc.create(Node);
            node.* = .{ .span = .{ .start = start_byte, .end = end_byte }, .kind = .any_true };
            return node;
        }
        var lhs = (try self.rule(.expression)) orelse return error.SyntaxError;
        lhs = try self.mkNode(lhs.span.start, .{ .unary_test = lhs });
        while (self.atKind(.comma)) {
            const save = self.pos;
            self.pos += 1;
            const rhs = (try self.rule(.expression)) orelse {
                self.fail("expected unary test after ','");
                self.pos = save;
                return error.SyntaxError;
            };
            const wrapped = try self.mkNode(rhs.span.start, .{ .unary_test = rhs });
            lhs = try self.mkNode(lhs.span.start, .{ .binary = .{ .op = .or_op, .lhs = lhs, .rhs = wrapped } });
        }
        if (!self.atKind(.eof)) {
            self.fail("unexpected input after unary test");
            return error.SyntaxError;
        }
        return lhs;
    }

    fn peekTok(self: *const Parser) Token {
        return self.tokens[self.pos];
    }

    fn atKind(self: *const Parser, k: Kind) bool {
        return self.tokens[self.pos].kind == k;
    }

    fn eatKind(self: *Parser, k: Kind) bool {
        if (self.tokens[self.pos].kind == k) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    /// Records the deepest expectation for diagnostics. Callers discard
    /// the result and explicitly return their own failure value.
    fn fail(self: *Parser, msg: []const u8) void {
        // >= so that a more specific message at the same position wins.
        if (self.pos >= self.deepest_pos) {
            self.deepest_pos = self.pos;
            self.deepest_byte = self.tokens[self.pos].span.start;
            self.deepest_msg = msg;
        }
    }

    fn mkNode(self: *Parser, start_byte: u32, kind: ast.Kind) ParseError!*Node {
        const node = try self.alloc.create(Node);
        const end_byte = self.tokens[self.pos - 1].span.end;
        node.* = .{ .span = .{ .start = start_byte, .end = end_byte }, .kind = kind };
        return node;
    }

    pub fn rule(self: *Parser, r: peg.Rule) ParseError!?*Node {
        const key = peg.Key{ .rule = r, .pos = self.pos };
        if (self.memo.get(key)) |hit| {
            if (!hit.ok) return null;
            self.pos = hit.end_pos;
            return hit.node.?;
        }
        const result = try self.ruleImpl(r);
        try self.memo.put(key, .{
            .ok = result != null,
            .end_pos = self.pos,
            .node = result,
        });
        return result;
    }

    fn ruleImpl(self: *Parser, r: peg.Rule) ParseError!?*Node {
        switch (r) {
            .expression => return self.exprRule(),
            .or_expr => return self.binaryChainRule(.and_expr, .kw_or, "expression after 'or'"),
            .and_expr => return self.binaryChainRule(.comparison, .kw_and, "expression after 'and'"),
            .comparison => return self.comparisonRule(),
            .additive => return self.arithChainRule(.additive),
            .multiplicative => return self.arithChainRule(.multiplicative),
            .unary => return self.unaryRule(),
            .power => return self.powerRule(),
            .postfix => return self.postfixRule(),
            .primary => return self.primaryRule(),
            .interval => return self.intervalRule(),
            .in_rhs => return self.inRhsRule(),
            .in_item => return self.inItemRule(),
            .list => return self.listRule(),
            .context => return self.contextRule(),
        }
    }

    fn exprRule(self: *Parser) ParseError!?*Node {
        // Unary-tests: comparison/`in`/`between` with implicit input (`?`).
        if (self.unary_mode) {
            if (self.atKind(.eq) or self.atKind(.neq) or self.atKind(.lt) or
                self.atKind(.lte) or self.atKind(.gt) or self.atKind(.gte) or
                self.atKind(.kw_in) or self.atKind(.kw_between) or self.isInstanceKw())
            {
                const start_byte = self.peekTok().span.start;
                // The implicit-input node spans the operator token, which
                // has not been consumed yet — build it directly.
                const inp = try self.alloc.create(Node);
                inp.* = .{ .span = .{ .start = start_byte, .end = start_byte + 1 }, .kind = .input_ref };
                if (self.isInstanceKw()) {
                    self.pos += 2;
                    const tn = try self.parseTypeName();
                    return try self.mkNode(start_byte, .{ .instance_of = .{ .value = inp, .type_name = tn } });
                }
                if (self.atKind(.kw_in)) {
                    self.pos += 1;
                    const options = (try self.rule(.in_rhs)) orelse {
                        self.fail("expected membership test after 'in'");
                        return null;
                    };
                    return try self.mkNode(start_byte, .{ .in_test = .{
                        .value = inp,
                        .options = options.kind.list,
                    } });
                }
                if (self.atKind(.kw_between)) {
                    self.pos += 1;
                    const lo = (try self.rule(.additive)) orelse {
                        self.fail("expected lower bound after 'between'");
                        return null;
                    };
                    if (!self.eatKind(.kw_and)) {
                        self.fail("expected 'and' in between-expression");
                        return null;
                    }
                    const hi = (try self.rule(.additive)) orelse {
                        self.fail("expected upper bound in between-expression");
                        return null;
                    };
                    return try self.mkNode(start_byte, .{ .between = .{
                        .value = inp,
                        .lo = lo,
                        .hi = hi,
                    } });
                }
                const op: ast.BinaryOp = switch (self.peekTok().kind) {
                    .eq => .eq,
                    .neq => .neq,
                    .lt => .lt,
                    .lte => .lte,
                    .gt => .gt,
                    .gte => .gte,
                    else => unreachable,
                };
                self.pos += 1;
                const rhs = (try self.rule(.additive)) orelse {
                    self.fail("expected expression after comparison operator");
                    return null;
                };
                return try self.mkNode(start_byte, .{ .binary = .{ .op = op, .lhs = inp, .rhs = rhs } });
            }
        }
        // Nesting guard: each bracket/quantifier level re-enters here.
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > self.max_depth) {
            // Lock the diagnostic: later same-position failures must not
            // overwrite the real cause (deepest_pos = sentinel).
            self.deepest_pos = std.math.maxInt(u32);
            self.deepest_byte = self.tokens[self.pos].span.start;
            self.deepest_msg = "expression nesting too deep";
            return null;
        }
        if (self.atKind(.kw_if)) {
            const start_pos = self.pos;
            const start_byte = self.peekTok().span.start;
            self.pos += 1;
            const cond = (try self.rule(.expression)) orelse {
                self.pos = start_pos;
                return null;
            };
            if (!self.eatKind(.kw_then)) {
                self.fail("expected 'then'");
                self.pos = start_pos;
                return null;
            }
            const then_node = (try self.rule(.expression)) orelse {
                self.pos = start_pos;
                return null;
            };
            if (!self.eatKind(.kw_else)) {
                self.fail("expected 'else' (required in FEEL if-expressions)");
                self.pos = start_pos;
                return null;
            }
            const els = (try self.rule(.expression)) orelse {
                self.pos = start_pos;
                return null;
            };
            return try self.mkNode(start_byte, .{ .if_expr = .{
                .cond = cond,
                .then = then_node,
                .els = els,
            } });
        }
        if (self.atKind(.kw_for)) return self.forRule();
        if (self.atKind(.kw_some) or self.atKind(.kw_every)) return self.quantifiedRule();
        return self.rule(.or_expr);
    }

    /// `for x in <list> return <body>`
    fn forRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;
        self.pos += 1;
        if (!self.atKind(.name)) {
            self.fail("expected variable name after 'for'");
            self.pos = start_pos;
            return null;
        }
        const var_name = self.tokens[self.pos].text;
        self.pos += 1;
        if (!self.eatKind(.kw_in)) {
            self.fail("expected 'in' after loop variable");
            self.pos = start_pos;
            return null;
        }
        const list = (try self.rule(.expression)) orelse {
            self.pos = start_pos;
            return null;
        };
        // Additional bindings: `for i in xs, j in ys return ...`.
        var more = peg.GrowList(ast.MoreBind).init(self.alloc);
        while (self.atKind(.comma)) {
            const save = self.pos;
            self.pos += 1;
            if (!self.atKind(.name)) {
                self.pos = save;
                break;
            }
            const m_name = self.tokens[self.pos].text;
            self.pos += 1;
            if (!self.eatKind(.kw_in)) {
                self.fail("expected 'in' after loop variable");
                self.pos = start_pos;
                return null;
            }
            const m_list = (try self.rule(.expression)) orelse {
                self.pos = start_pos;
                return null;
            };
            try more.append(.{ .var_name = m_name, .list = m_list });
        }
        if (!self.eatKind(.kw_return)) {
            self.fail("expected 'return' in for-expression");
            self.pos = start_pos;
            return null;
        }
        const body = (try self.rule(.expression)) orelse {
            self.pos = start_pos;
            return null;
        };
        return try self.mkNode(start_byte, .{ .for_expr = .{
            .var_name = var_name,
            .list = list,
            .body = body,
            .more = more.slice(),
        } });
    }

    /// `some x in <list> satisfies <cond>` / `every x in <list> satisfies <cond>`
    fn quantifiedRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;
        const kind: ast.QuantKind = if (self.atKind(.kw_some)) .some else .every;
        self.pos += 1;
        if (!self.atKind(.name)) {
            self.fail("expected variable name after quantifier");
            self.pos = start_pos;
            return null;
        }
        const var_name = self.tokens[self.pos].text;
        self.pos += 1;
        if (!self.eatKind(.kw_in)) {
            self.fail("expected 'in' after quantifier variable");
            self.pos = start_pos;
            return null;
        }
        const list = (try self.rule(.expression)) orelse {
            self.pos = start_pos;
            return null;
        };
        if (!self.eatKind(.kw_satisfies)) {
            self.fail("expected 'satisfies' in quantified expression");
            self.pos = start_pos;
            return null;
        }
        const condition = (try self.rule(.expression)) orelse {
            self.pos = start_pos;
            return null;
        };
        return try self.mkNode(start_byte, .{ .quantified = .{
            .kind = kind,
            .var_name = var_name,
            .list = list,
            .condition = condition,
        } });
    }

    /// or_expr / and_expr: `sub (kw sub)*` left-associative chains.
    fn binaryChainRule(self: *Parser, sub: peg.Rule, op_kind: Kind, missing_msg: []const u8) ParseError!?*Node {
        var lhs = (try self.rule(sub)) orelse return null;
        const op: ast.BinaryOp = if (op_kind == .kw_or) .or_op else .and_op;
        while (true) {
            const save = self.pos;
            if (!self.eatKind(op_kind)) break;
            const rhs = (try self.rule(sub)) orelse {
                self.fail(missing_msg);
                self.pos = save;
                break;
            };
            lhs = try self.mkNode(lhs.span.start, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    /// Converts a parsed `lo..hi` range expression node into an interval
    /// (first-class range value) node with the given bracket forms.
    fn rangeToInterval(self: *Parser, r: *Node, open_start: bool, open_end: bool, start_byte: u32) ParseError!*Node {
        return self.mkNode(start_byte, .{ .interval = .{
            .start = r.kind.range.lo,
            .end = r.kind.range.hi,
            .open_start = open_start,
            .open_end = open_end,
        } });
    }

    /// Collects the tokens of a type expression (`date and time`,
    /// `range<number>`, `years and months duration`) and normalizes to a
    /// lowercase, whitespace-free name.
    fn parseTypeName(self: *Parser) ParseError![]const u8 {
        var buf = peg.GrowList(u8).init(self.alloc);
        while (!self.atKind(.eof)) {
            const t = self.tokens[self.pos];
            if (t.kind == .name or t.kind == .kw_and) {
                try buf.appendSlice(t.text);
                try buf.append(' ');
                self.pos += 1;
            } else if (t.kind == .lt) {
                try buf.append('<');
                self.pos += 1;
            } else if (t.kind == .gt) {
                try buf.append('>');
                self.pos += 1;
            } else break;
        }
        var out = peg.GrowList(u8).init(self.alloc);
        for (buf.slice()) |c| {
            if (c == ' ') continue;
            try out.append(std.ascii.toLower(c));
        }
        return out.slice();
    }

    fn isInstanceKw(self: *Parser) bool {
        return self.atKind(.name) and std.mem.eql(u8, self.peekTok().text, "instance") and
            self.pos + 1 < self.tokens.len and self.tokens[self.pos + 1].kind == .name and
            std.mem.eql(u8, self.tokens[self.pos + 1].text, "of");
    }

    fn comparisonRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const lhs = (try self.rule(.additive)) orelse return null;

        // `x instance of T` type test.
        if (self.isInstanceKw()) {
            self.pos += 2;
            const tn = try self.parseTypeName();
            return try self.mkNode(lhs.span.start, .{ .instance_of = .{ .value = lhs, .type_name = tn } });
        }

        // Range expression `2..4` — an integer list.
        if (self.atKind(.dotdot)) {
            self.pos += 1;
            const hi = (try self.rule(.additive)) orelse {
                self.fail("expected range end");
                self.pos = start_pos;
                return null;
            };
            return try self.mkNode(lhs.span.start, .{ .range = .{ .lo = lhs, .hi = hi } });
        }

        const Pair = struct { k: Kind, op: ast.BinaryOp };
        const simples = [_]Pair{
            .{ .k = .eq, .op = .eq },
            .{ .k = .neq, .op = .neq },
            .{ .k = .lt, .op = .lt },
            .{ .k = .lte, .op = .lte },
            .{ .k = .gt, .op = .gt },
            .{ .k = .gte, .op = .gte },
        };
        inline for (simples) |pair| {
            if (self.atKind(pair.k)) {
                self.pos += 1;
                const rhs = (try self.rule(.additive)) orelse {
                    self.fail("expected expression after comparison operator");
                    self.pos = start_pos;
                    return null;
                };
                return try self.mkNode(lhs.span.start, .{ .binary = .{ .op = pair.op, .lhs = lhs, .rhs = rhs } });
            }
        }

        if (self.atKind(.kw_between)) {
            self.pos += 1;
            const lo = (try self.rule(.additive)) orelse {
                self.fail("expected lower bound after 'between'");
                self.pos = start_pos;
                return null;
            };
            if (!self.eatKind(.kw_and)) {
                self.fail("expected 'and' in between-expression");
                self.pos = start_pos;
                return null;
            }
            const hi = (try self.rule(.additive)) orelse {
                self.fail("expected upper bound in between-expression");
                self.pos = start_pos;
                return null;
            };
            return try self.mkNode(lhs.span.start, .{ .between = .{ .value = lhs, .lo = lo, .hi = hi } });
        }

        if (self.atKind(.kw_in)) {
            self.pos += 1;

            // `in <= expr` / `in >= expr` / `in < expr` / `in > expr`:
            // comparison operator acts as an open-ended interval test.
            const cmp_ops = [_]struct { k: Kind, op: ast.BinaryOp }{
                .{ .k = .lte, .op = .lte },
                .{ .k = .lt, .op = .lt },
                .{ .k = .gte, .op = .gte },
                .{ .k = .gt, .op = .gt },
            };
            var is_cmp = false;
            inline for (cmp_ops) |co| {
                if (self.atKind(co.k)) {
                    is_cmp = true;
                    self.pos += 1;
                    const rhs = (try self.rule(.additive)) orelse {
                        self.fail("expected expression after comparison in 'in'");
                        self.pos = start_pos;
                        return null;
                    };
                    return try self.mkNode(lhs.span.start, .{ .binary = .{ .op = co.op, .lhs = lhs, .rhs = rhs } });
                }
            }

            const options = (try self.rule(.in_rhs)) orelse {
                self.fail("expected membership test after 'in'");
                self.pos = start_pos;
                return null;
            };
            return try self.mkNode(lhs.span.start, .{ .in_test = .{
                .value = lhs,
                .options = options.kind.list,
            } });
        }

        return lhs;
    }

    /// additive (+ -) and multiplicative (* /) chains, left-associative.
    fn arithChainRule(self: *Parser, level: peg.Rule) ParseError!?*Node {
        const sub: peg.Rule = if (level == .additive) .multiplicative else .unary;
        var lhs = (try self.rule(sub)) orelse return null;
        while (true) {
            const save = self.pos;
            const op: ast.BinaryOp = if (level == .additive)
                switch (self.peekTok().kind) {
                    .plus => .add,
                    .minus => .sub,
                    else => break,
                }
            else
                switch (self.peekTok().kind) {
                    .star => .mul,
                    .slash => .div,
                    else => break,
                };
            self.pos += 1;
            const rhs = (try self.rule(sub)) orelse {
                self.fail("expected expression after operator");
                self.pos = save;
                break;
            };
            lhs = try self.mkNode(lhs.span.start, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn unaryRule(self: *Parser) ParseError!?*Node {
        if (self.atKind(.minus) or self.atKind(.plus)) {
            const start_pos = self.pos;
            const start_byte = self.peekTok().span.start;
            const op: ast.UnaryOp = if (self.atKind(.minus)) .neg else .pos;
            self.pos += 1;
            const operand = (try self.rule(.unary)) orelse {
                self.fail("expected expression after unary operator");
                self.pos = start_pos;
                return null;
            };
            return try self.mkNode(start_byte, .{ .unary = .{ .op = op, .operand = operand } });
        }
        return self.rule(.power);
    }

    fn powerRule(self: *Parser) ParseError!?*Node {
        const base = (try self.rule(.postfix)) orelse return null;
        if (!self.atKind(.pow)) return base;
        const save = self.pos;
        self.pos += 1;
        // Right-associative: exponent parses back through unary → power.
        const exp = (try self.rule(.unary)) orelse {
            self.fail("expected exponent after '**'");
            self.pos = save;
            return base;
        };
        return try self.mkNode(base.span.start, .{ .binary = .{ .op = .pow, .lhs = base, .rhs = exp } });
    }

    fn postfixRule(self: *Parser) ParseError!?*Node {
        var base = (try self.rule(.primary)) orelse return null;
        while (true) {
            if (self.atKind(.dot)) {
                const save = self.pos;
                self.pos += 1;
                if (self.atKind(.name)) {
                    var key = self.tokens[self.pos].text;
                    self.pos += 1;
                    // Multi-word property names (`.time offset`): merge a
                    // name token separated by a small whitespace gap.
                    if (self.atKind(.name)) {
                        const prev = self.tokens[self.pos - 1];
                        const next = self.tokens[self.pos];
                        const gap = next.span.start - prev.span.end;
                        if (gap >= 1 and gap <= 4) {
                            key = std.fmt.allocPrint(self.alloc, "{s} {s}", .{ key, next.text }) catch key;
                            self.pos += 1;
                        }
                    }
                    base = try self.mkNode(base.span.start, .{ .nav = .{ .base = base, .key = key } });
                } else {
                    self.fail("expected name after '.'");
                    self.pos = save;
                    break;
                }
            } else if (self.atKind(.lbracket)) {
                const save = self.pos;
                self.pos += 1;
                const idx = (try self.rule(.expression)) orelse {
                    self.fail("expected index expression");
                    self.pos = save;
                    break;
                };
                if (!self.eatKind(.rbracket)) {
                    self.fail("expected ']'");
                    self.pos = save;
                    break;
                }
                base = try self.mkNode(base.span.start, .{ .index = .{ .base = base, .idx = idx } });
            } else if (self.atKind(.lparen)) {
                // Invoke a function-typed value: `ctx.f(3)`, `(function(x) x)(5)`.
                const save = self.pos;
                self.pos += 1;
                var args = peg.GrowList(*Node).init(self.alloc);
                if (!self.atKind(.rparen)) {
                    var matched = true;
                    while (true) {
                        const arg = (try self.rule(.expression)) orelse {
                            _ = self.fail("expected argument expression");
                            matched = false;
                            break;
                        };
                        try args.append(arg);
                        if (self.eatKind(.comma)) continue;
                        if (self.eatKind(.rparen)) break;
                        _ = self.fail("expected ',' or ')' in arguments");
                        matched = false;
                        break;
                    }
                    if (!matched) {
                        self.pos = save;
                        break;
                    }
                } else {
                    self.pos += 1;
                }
                base = try self.mkNode(base.span.start, .{ .invoke = .{ .callee = base, .args = args.slice() } });
            } else break;
        }
        return base;
    }

    fn primaryRule(self: *Parser) ParseError!?*Node {
        const t = self.peekTok();
        switch (t.kind) {
            .number => {
                self.pos += 1;
                const v = num.Impl.parse(t.text) orelse {
                    self.pos -= 1;
                    self.fail("invalid number");
                    return null;
                };
                return try self.mkNode(t.span.start, .{ .number = v });
            },
            .string => {
                self.pos += 1;
                return try self.mkNode(t.span.start, .{ .string = t.text });
            },
            .at_string => {
                self.pos += 1;
                const tv = temporal.parseLiteral(t.text) orelse {
                    self.fail("invalid temporal literal");
                    self.pos -= 1;
                    return null;
                };
                return try self.mkNode(t.span.start, .{ .temporal = tv });
            },
            .kw_true => {
                self.pos += 1;
                return try self.mkNode(t.span.start, .true_lit);
            },
            .kw_false => {
                self.pos += 1;
                return try self.mkNode(t.span.start, .false_lit);
            },
            .kw_null => {
                self.pos += 1;
                return try self.mkNode(t.span.start, .null_lit);
            },
            .name => return self.nameOrCall(),
            .question => {
                self.pos += 1;
                return try self.mkNode(t.span.start, .input_ref);
            },
            .kw_not => {
                // Unary-tests semantics: `not(a, b, ...)` is true when the
                // input matches none of the arguments.
                if (self.unary_mode) {
                    const ustart_pos = self.pos;
                    self.pos += 1; // 'not'
                    if (!self.eatKind(.lparen)) {
                        self.fail("expected '(' after 'not'");
                        self.pos = ustart_pos;
                        return null;
                    }
                    var nargs = peg.GrowList(*Node).init(self.alloc);
                    if (!self.atKind(.rparen)) {
                        while (true) {
                            const arg = (try self.rule(.expression)) orelse {
                                self.fail("expected argument expression");
                                self.pos = ustart_pos;
                                return null;
                            };
                            try nargs.append(arg);
                            if (self.eatKind(.comma)) continue;
                            if (self.eatKind(.rparen)) break;
                            self.fail("expected ',' or ')' in not-arguments");
                            self.pos = ustart_pos;
                            return null;
                        }
                    } else {
                        self.pos += 1;
                    }
                    return try self.mkNode(t.span.start, .{ .not_unary = .{ .args = nargs.slice() } });
                }
                // Standard FEEL: `not(bool) -> bool`.
                const nstart_pos = self.pos;
                self.pos += 1;
                if (!self.eatKind(.lparen)) {
                    self.fail("expected '(' after 'not'");
                    self.pos = nstart_pos;
                    return null;
                }
                const arg = (try self.rule(.expression)) orelse {
                    self.fail("expected argument expression");
                    self.pos = nstart_pos;
                    return null;
                };
                if (!self.eatKind(.rparen)) {
                    self.fail("expected ')' after not-argument");
                    self.pos = nstart_pos;
                    return null;
                }
                var one = peg.GrowList(*Node).init(self.alloc);
                try one.append(arg);
                return try self.mkNode(t.span.start, .{ .call = .{ .name = "not", .args = one.slice() } });
            },
            .lparen => {
                const start_pos = self.pos;
                self.pos += 1;
                // `(<10)` / `(<=10)` / `(>1)` / `(>=1)` — open-ended range
                // literals with a comparison-prefix bound.
                if (self.atKind(.lt) or self.atKind(.lte) or self.atKind(.gt) or
                    self.atKind(.gte) or self.atKind(.eq) or self.atKind(.neq))
                {
                    // Comparison-prefix range literals: (<10), (<=10),
                    // (>10), (>=10), (=10), (!=10). Property semantics per
                    // DMN 1.5: the bound sits on its operator's side; the
                    // other side is unbounded (=/!= place it on both).
                    const kind: ast.Prefix = switch (self.peekTok().kind) {
                        .lt => .lt,
                        .lte => .lte,
                        .gt => .gt,
                        .gte => .gte,
                        .eq => .eq,
                        .neq => .neq,
                        else => .none,
                    };
                    const above = kind == .lt or kind == .lte; // bounds from above
                    const exclusive = kind == .lt or kind == .gt or kind == .neq;
                    self.pos += 1;
                    const bound = (try self.rule(.additive)) orelse {
                        self.fail("expected range bound");
                        self.pos = start_pos;
                        return null;
                    };
                    if (!self.eatKind(.rparen)) {
                        self.fail("expected ')'");
                        self.pos = start_pos;
                        return null;
                    }
                    const null_node = try self.mkNode(bound.span.start, .{ .null_lit = {} });
                    const lo = if (above) null_node else bound;
                    const hi = if (above) bound else null_node;
                    // For =/!= the bound is both start and end.
                    const both = kind == .eq or kind == .neq;
                    return self.mkNode(start_pos, .{ .interval = .{
                        .start = if (both) bound else lo,
                        .end = if (both) bound else hi,
                        .open_start = exclusive,
                        .open_end = exclusive,
                        .prefix = kind,
                    } });
                }
                const inner = (try self.rule(.expression)) orelse {
                    self.fail("expected expression");
                    self.pos = start_pos;
                    return null;
                };
                // `(a..b)` / `(a..b]` — bare range literal, open start.
                if (inner.kind == .range and (self.atKind(.rparen) or self.atKind(.rbracket))) {
                    const open_end = self.atKind(.rparen);
                    self.pos += 1;
                    return self.rangeToInterval(inner, true, open_end, inner.span.start);
                }
                if (!self.eatKind(.rparen)) {
                    self.fail("expected ')'");
                    self.pos = start_pos;
                    return null;
                }
                return inner;
            },
            .rbracket => {
                // `]a..b]` / `]a..b[` — alt-notation range literal.
                const start_pos = self.pos;
                self.pos += 1;
                const inner = (try self.rule(.expression)) orelse {
                    self.fail("expected expression");
                    self.pos = start_pos;
                    return null;
                };
                if (inner.kind != .range) {
                    self.fail("expected range literal after ']'");
                    self.pos = start_pos;
                    return null;
                }
                if (self.eatKind(.rbracket)) return self.rangeToInterval(inner, true, false, start_pos);
                if (self.eatKind(.lbracket) or self.eatKind(.rparen)) return self.rangeToInterval(inner, true, true, start_pos);
                self.fail("expected range close");
                self.pos = start_pos;
                return null;
            },
            .lbracket => return self.rule(.list),
            .lbrace => return self.rule(.context),
            .kw_function => return self.funcLitRule(),
            .kw_for, .kw_return, .kw_some, .kw_every, .kw_satisfies => {
                _ = self.fail("reserved FEEL feature (not supported in this build)");
                return null;
            },
            else => {
                self.fail("expected expression");
                return null;
            },
        }
    }

    /// `function(a, b) <body>` — a function literal.
    fn funcLitRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;
        self.pos += 1; // 'function'
        if (!self.eatKind(.lparen)) {
            self.fail("expected '(' after 'function'");
            self.pos = start_pos;
            return null;
        }
        var params = peg.GrowList([]const u8).init(self.alloc);
        if (!self.atKind(.rparen)) {
            while (true) {
                if (!self.atKind(.name)) {
                    self.fail("expected parameter name");
                    self.pos = start_pos;
                    return null;
                }
                try params.append(self.tokens[self.pos].text);
                self.pos += 1;
                if (self.eatKind(.comma)) continue;
                if (self.eatKind(.rparen)) break;
                self.fail("expected ',' or ')' in parameters");
                self.pos = start_pos;
                return null;
            }
        } else {
            self.pos += 1;
        }
        const body = (try self.rule(.expression)) orelse {
            _ = self.fail("expected function body");
            self.pos = start_pos;
            return null;
        };
        return try self.mkNode(start_byte, .{ .func_lit = .{
            .params = params.slice(),
            .body = body,
        } });
    }

    /// A name in primary position: plain variable, function call, or a
    /// multi-word builtin name such as `string length(s)` merged from
    /// consecutive name tokens.
    fn nameOrCall(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;

        var run: u32 = 0;
        while (run < 3 and self.tokens[start_pos + run].kind == .name) run += 1;

        var k: u32 = run;
        while (k >= 1) : (k -= 1) {
            const joined = try self.joinNames(start_pos, k);
            if (isBuiltinName(joined) and self.tokens[start_pos + k].kind == .lparen) {
                return self.finishCall(start_byte, joined, start_pos + k + 1);
            }
        }

        // Multi-word builtin `date and time(...)`: the only call whose
        // name is split by the `and` keyword. Case-insensitive, matching
        // FEEL function-name resolution.
        if (start_pos + 3 < self.tokens.len and
            self.tokens[start_pos].kind == .name and
            std.ascii.eqlIgnoreCase(self.tokens[start_pos].text, "date") and
            self.tokens[start_pos + 1].kind == .kw_and and
            self.tokens[start_pos + 2].kind == .name and
            std.ascii.eqlIgnoreCase(self.tokens[start_pos + 2].text, "time") and
            self.tokens[start_pos + 3].kind == .lparen)
        {
            return self.finishCall(start_byte, "dateandtime", start_pos + 4);
        }

        // Multi-word builtin `years and months duration(...)`: the second
        // call whose name is split by the `and` keyword.
        if (start_pos + 4 < self.tokens.len and
            self.tokens[start_pos].kind == .name and
            std.ascii.eqlIgnoreCase(self.tokens[start_pos].text, "years") and
            self.tokens[start_pos + 1].kind == .kw_and and
            self.tokens[start_pos + 2].kind == .name and
            std.ascii.eqlIgnoreCase(self.tokens[start_pos + 2].text, "months") and
            self.tokens[start_pos + 3].kind == .name and
            std.ascii.eqlIgnoreCase(self.tokens[start_pos + 3].text, "duration") and
            self.tokens[start_pos + 4].kind == .lparen)
        {
            return self.finishCall(start_byte, "yearsandmonthsduration", start_pos + 5);
        }

        if (self.tokens[start_pos + 1].kind == .lparen) {
            return self.finishCall(start_byte, self.tokens[start_pos].text, start_pos + 2);
        }

        // Known DMN names with spaces or hyphens ("decision A 1",
        // "Pre-bureauRiskCategory"): merge the token run into one name.
        if (self.known_names.len > 0) {
            if (try self.mergeKnownName(start_pos)) |n| return n;
        }

        self.pos = start_pos + 1;
        return try self.mkNode(start_byte, .{ .name = self.tokens[start_pos].text });
    }

    /// Tries to consume a run of name/minus tokens whose joined text
    /// matches a known name; longest match wins. Null when nothing
    /// matches (the caller falls back to the plain single name).
    fn mergeKnownName(self: *Parser, start: u32) ParseError!?*Node {
        var count: u32 = 0;
        while (true) {
            const idx = start + count;
            const cur = self.tokens[idx];
            if (cur.kind == .name or cur.kind == .number) {
                count += 1;
                const nxt = self.tokens[idx + 1];
                if (nxt.kind == .name or nxt.kind == .number) continue; // space-joined
                if (nxt.kind == .minus and (self.tokens[idx + 2].kind == .name or self.tokens[idx + 2].kind == .number)) {
                    count += 2; // hyphen-joined
                    continue;
                }
                break;
            }
            break;
        }
        var take = count;
        while (take >= 2) : (take -= 1) {
            if (self.tokens[start + take - 1].kind != .name and self.tokens[start + take - 1].kind != .number) continue; // must end on a name/number
            const joined = try self.joinKnown(start, take);
            for (self.known_names) |kn| {
                if (std.mem.eql(u8, kn, joined)) {
                    self.pos = start + take;
                    return try self.mkNode(self.tokens[start].span.start, .{ .name = joined });
                }
            }
        }
        return null;
    }

    /// Joins a token run back into its written form: space gaps between
    /// adjacent names, `-` for minus separators.
    fn joinKnown(self: *Parser, start: u32, count: u32) ParseError![]const u8 {
        var out = peg.GrowList(u8).init(self.alloc);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const t = self.tokens[start + i];
            if (t.kind == .minus) {
                try out.append('-');
                continue;
            }
            if (i > 0 and self.tokens[start + i - 1].kind == .name) {
                try out.append(' ');
            }
            try out.appendSlice(t.text);
        }
        return out.slice();
    }

    fn joinNames(self: *Parser, start: u32, count: u32) ParseError![]const u8 {
        var len: usize = 0;
        var i: u32 = 0;
        while (i < count) : (i += 1) len += self.tokens[start + i].text.len;
        const buf = try self.alloc.alloc(u8, len);
        var w: usize = 0;
        i = 0;
        while (i < count) : (i += 1) {
            for (self.tokens[start + i].text) |ch| {
                buf[w] = std.ascii.toLower(ch);
                w += 1;
            }
        }
        return buf;
    }

    /// `cursor` points just past the opening '('.
    fn finishCall(self: *Parser, start_byte: u32, name: []const u8, cursor: u32) ParseError!?*Node {
        const open_pos = cursor - 1;
        self.pos = cursor;
        var args = peg.GrowList(*Node).init(self.alloc);
        if (self.atKind(.rparen)) {
            self.pos += 1;
            return try self.mkNode(start_byte, .{ .call = .{ .name = name, .args = args.slice() } });
        }
        while (true) {
            // Named argument: `round up(n: 5.5, scale: 0)`. The parameter
            // name may be multi-word (`start position:`).
            if (self.atKind(.name)) {
                var j = self.pos;
                var key = self.tokens[j].text;
                while (j + 2 < self.tokens.len and self.tokens[j + 1].kind == .name and
                    self.tokens[j + 2].kind == .colon)
                {
                    const gap = self.tokens[j + 1].span.start - self.tokens[j].span.end;
                    if (gap < 1 or gap > 4) break;
                    key = std.fmt.allocPrint(self.alloc, "{s} {s}", .{ key, self.tokens[j + 1].text }) catch key;
                    j += 1;
                }
                if (j + 1 < self.tokens.len and self.tokens[j + 1].kind == .colon) {
                    self.pos = j + 2; // past name(s) and ':'
                    const val = (try self.rule(.expression)) orelse {
                        self.fail("expected named argument value");
                        self.pos = open_pos;
                        return null;
                    };
                    try args.append(try self.mkNode(val.span.start, .{ .named_arg = .{ .key = key, .value = val } }));
                    if (self.eatKind(.comma)) continue;
                    if (self.eatKind(.rparen)) break;
                    self.fail("expected ',' or ')' in function arguments");
                    self.pos = open_pos;
                    return null;
                }
            }
            const arg = (try self.rule(.expression)) orelse {
                self.fail("expected argument expression");
                self.pos = open_pos;
                return null;
            };
            try args.append(arg);
            if (self.eatKind(.comma)) continue;
            if (self.eatKind(.rparen)) break;
            self.fail("expected ',' or ')' in function arguments");
            self.pos = open_pos;
            return null;
        }
        return try self.mkNode(start_byte, .{ .call = .{ .name = name, .args = args.slice() } });
    }

    fn listRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;
        self.pos += 1; // '['
        // Bare range literal: `[a..b]` / `[a..b[` / `[a..b)`.
        if (!self.atKind(.rbracket)) {
            const save = self.pos;
            if (try self.rule(.expression)) |first| {
                if (first.kind == .range) {
                    if (self.atKind(.rbracket)) {
                        self.pos += 1;
                        return self.rangeToInterval(first, false, false, start_byte);
                    }
                    if (self.atKind(.lbracket) or self.atKind(.rparen)) {
                        self.pos += 1;
                        return self.rangeToInterval(first, false, true, start_byte);
                    }
                }
            }
            self.pos = save;
        }
        var items = peg.GrowList(*Node).init(self.alloc);
        if (!self.atKind(.rbracket)) {
            while (true) {
                const item = (try self.rule(.expression)) orelse {
                    self.fail("expected list element");
                    self.pos = start_pos;
                    return null;
                };
                try items.append(item);
                if (self.eatKind(.comma)) continue;
                if (self.eatKind(.rbracket)) break;
                self.fail("expected ',' or ']' in list");
                self.pos = start_pos;
                return null;
            }
        } else {
            self.pos += 1;
        }
        return try self.mkNode(start_byte, .{ .list = items.slice() });
    }

    fn contextRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;
        self.pos += 1; // '{'
        var entries = peg.GrowList(ast.Entry).init(self.alloc);
        if (!self.atKind(.rbrace)) {
            while (true) {
                if (!self.atKind(.name) and !self.atKind(.string)) {
                    self.fail("expected context key");
                    self.pos = start_pos;
                    return null;
                }
                const key = self.tokens[self.pos].text;
                self.pos += 1;
                if (!self.eatKind(.colon)) {
                    self.fail("expected ':' after context key");
                    self.pos = start_pos;
                    return null;
                }
                const val = (try self.rule(.expression)) orelse {
                    self.fail("expected context entry value");
                    self.pos = start_pos;
                    return null;
                };
                try entries.append(.{ .key = key, .value = val });
                if (self.eatKind(.comma)) continue;
                if (self.eatKind(.rbrace)) break;
                self.fail("expected ',' or '}' in context");
                self.pos = start_pos;
                return null;
            }
        } else {
            self.pos += 1;
        }
        return try self.mkNode(start_byte, .{ .context = entries.slice() });
    }

    fn intervalRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;
        var open_start = false;
        if (self.eatKind(.lparen)) {
            open_start = true;
        } else if (self.eatKind(.lbracket)) {
            open_start = false;
        } else return null;

        const lo = (try self.rule(.additive)) orelse {
            self.fail("expected interval start expression");
            self.pos = start_pos;
            return null;
        };
        if (!self.eatKind(.dotdot)) {
            self.fail("expected '..' in interval");
            self.pos = start_pos;
            return null;
        }
        const hi = (try self.rule(.additive)) orelse {
            self.fail("expected interval end expression");
            self.pos = start_pos;
            return null;
        };
        var open_end = false;
        if (self.eatKind(.rparen)) {
            open_end = true;
        } else if (self.eatKind(.rbracket)) {
            open_end = false;
        } else {
            self.fail("expected ')' or ']' to close interval");
            self.pos = start_pos;
            return null;
        }
        return try self.mkNode(start_byte, .{ .interval = .{
            .start = lo,
            .end = hi,
            .open_start = open_start,
            .open_end = open_end,
        } });
    }

    /// Produces a synthetic `.list` node holding the membership options.
    fn inRhsRule(self: *Parser) ParseError!?*Node {
        const start_pos = self.pos;
        const start_byte = self.peekTok().span.start;

        // Direct comparison prefix: `x in =10`, `x in < 5`.
        if (self.peekTok().kind == .eq or self.peekTok().kind == .neq or
            self.peekTok().kind == .lt or self.peekTok().kind == .lte or
            self.peekTok().kind == .gt or self.peekTok().kind == .gte)
        {
            if (try self.inPrefixTest()) |ct| {
                var one = peg.GrowList(*Node).init(self.alloc);
                try one.append(ct);
                return try self.mkNode(start_byte, .{ .list = one.slice() });
            }
            self.pos = start_pos;
        }

        if (self.atKind(.lparen) or self.atKind(.lbracket)) {
            if (try self.rule(.interval)) |iv| {
                var one = peg.GrowList(*Node).init(self.alloc);
                try one.append(iv);
                return try self.mkNode(start_byte, .{ .list = one.slice() });
            }
        }

        // Bracketed option list: `x in [[2..4],[1..3]]`, `x in ["a","b"]`.
        if (self.atKind(.lbracket)) {
            const save = self.pos;
            self.pos += 1;
            var items = peg.GrowList(*Node).init(self.alloc);
            var matched = true;
            while (true) {
                const item = (try self.rule(.in_item)) orelse {
                    matched = false;
                    break;
                };
                try items.append(item);
                if (self.eatKind(.comma)) continue;
                if (self.eatKind(.rbracket)) break;
                matched = false;
                break;
            }
            if (matched and items.len > 0) {
                return try self.mkNode(start_byte, .{ .list = items.slice() });
            }
            self.pos = save;
        }

        if (self.atKind(.lparen)) {
            const save = self.pos;
            const saved_flag = self.paren_list_open;
            self.paren_list_open = true;
            self.pos += 1;
            var items = peg.GrowList(*Node).init(self.alloc);
            var matched = true;
            while (true) {
                const item = (try self.rule(.in_item)) orelse {
                    matched = false;
                    break;
                };
                try items.append(item);
                if (self.eatKind(.comma)) continue;
                if (self.eatKind(.rparen)) break;
                matched = false;
                break;
            }
            self.paren_list_open = saved_flag;
            if (matched) {
                return try self.mkNode(start_byte, .{ .list = items.slice() });
            }
            self.pos = save;
            self.paren_list_open = saved_flag;
        }

        const single = (try self.rule(.expression)) orelse {
            self.fail("expected membership test");
            self.pos = start_pos;
            return null;
        };
        var one = peg.GrowList(*Node).init(self.alloc);
        try one.append(single);
        return try self.mkNode(start_byte, .{ .list = one.slice() });
    }

    /// Parses a comparison-prefixed option (`= e`, `!= e`, `< e`, `<= e`,
    /// `> e`, `>= e`) into a `.cmp_test` node; null when no prefix present.
    fn inPrefixTest(self: *Parser) ParseError!?*Node {
        const start_byte = self.peekTok().span.start;
        const op: ast.BinaryOp = switch (self.peekTok().kind) {
            .eq => .eq,
            .neq => .neq,
            .lt => .lt,
            .lte => .lte,
            .gt => .gt,
            .gte => .gte,
            else => return null,
        };
        self.pos += 1;
        const rhs = (try self.rule(.additive)) orelse {
            self.fail("expected expression after comparison prefix");
            return null;
        };
        return try self.mkNode(start_byte, .{ .cmp_test = .{ .op = op, .rhs = rhs } });
    }

    fn inItemRule(self: *Parser) ParseError!?*Node {
        if (self.atKind(.lparen) or self.atKind(.lbracket)) {
            if (try self.rule(.interval)) |iv| return iv;
        }
        // Comparison-prefixed items: `x in (1, < 5, >=10, =7, !=8)`.
        if (try self.inPrefixTest()) |ct| return ct;
        // Bare interval item without its own brackets: `x in (1..3, 7..9)`.
        // Boundaries are open, inherited from the wrapping parentheses.
        const item_start = self.pos;
        const lo = (try self.rule(.additive)) orelse return null;
        if (!self.atKind(.dotdot) or !self.paren_list_open) {
            self.pos = item_start;
            return self.rule(.expression);
        }
        self.pos += 1; // '..'
        const hi = (try self.rule(.additive)) orelse {
            self.fail("expected interval end expression");
            self.pos = item_start;
            return null;
        };
        return try self.mkNode(lo.span.start, .{ .interval = .{
            .start = lo,
            .end = hi,
            .open_start = true,
            .open_end = true,
        } });
    }
};

test "parse number and arithmetic precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var lx = @import("lexer.zig").Lexer.init("1 + 2 * 3");
    const tokens = try lx.tokenize(alloc);
    var p = Parser.init(alloc, tokens);
    const node = try p.parse();
    try std.testing.expect(node.kind == .binary);
    try std.testing.expectEqual(ast.BinaryOp.add, node.kind.binary.op);
    try std.testing.expect(node.kind.binary.lhs.kind == .number);
    try std.testing.expect(node.kind.binary.rhs.kind == .binary); // 2*3 grouped
}

test "parse if expression requires else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var lx = @import("lexer.zig").Lexer.init("if a then 1");
    const tokens = try lx.tokenize(alloc);
    var p = Parser.init(alloc, tokens);
    try std.testing.expectError(error.SyntaxError, p.parse());
    try std.testing.expect(std.mem.indexOf(u8, p.deepest_msg, "'else'") != null);
}

test "parse in with interval and list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "x in (1..5]", "x in [1, 2, 3]", "x in (1..3, 5..7)" }) |src| {
        var lx = @import("lexer.zig").Lexer.init(src);
        const tokens = try lx.tokenize(alloc);
        var p = Parser.init(alloc, tokens);
        const node = try p.parse();
        try std.testing.expect(node.kind == .in_test);
    }
}

test "parse multiword builtin call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var lx = @import("lexer.zig").Lexer.init("string length(name)");
    const tokens = try lx.tokenize(alloc);
    var p = Parser.init(alloc, tokens);
    const node = try p.parse();
    try std.testing.expect(node.kind == .call);
    try std.testing.expectEqualStrings("stringlength", node.kind.call.name);
}

test "parse temporal literal produces temporal node" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var lx = @import("lexer.zig").Lexer.init("@\"2024-01-15\"");
    const tokens = try lx.tokenize(alloc);
    var p = Parser.init(alloc, tokens);
    const node = try p.parse();
    try std.testing.expect(node.kind == .temporal);
}
