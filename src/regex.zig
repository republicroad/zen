//! Minimal XPath / XML-Schema flavored regular expressions for the DMN
//! `matches` / `replace` builtins (M8-B).
//!
//! Supported: literals, `.`, char classes with ranges, negation and
//! subtraction (`[A-Z-[OI]]`), `\d \D \s \S \w \W`, `\p{IsBasicLatin}`
//! and simple `\p{L}`-style properties, anchors `^ $` (multiline-aware),
//! alternation, capturing and `(?:...)` groups, greedy + lazy quantifiers
//! `* + ? {n} {n,} {n,m}`, and the flags `i s m x q`. Unknown letter
//! escapes (`\1`, `\0`), invalid or duplicate flags make compilation
//! fail — the interpreter maps that to a null result, as the TCK wants.
//!
//! Matching is a backtracking VM over a compiled program; matching units
//! are Unicode code points. Case-insensitivity uses a small fold table
//! (ASCII plus the Kelvin / Angstrom / long-s specials).

const std = @import("std");
const peg = @import("peg.zig");

pub const Error = error{ InvalidPattern, OutOfMemory };

pub const Flags = struct {
    i: bool = false,
    s: bool = false,
    m: bool = false,
    x: bool = false,
    q: bool = false,
};

/// Parses a DMN flags string. Returns null for unknown or duplicate
/// flag letters (the TCK asserts those fail).
pub fn parseFlags(s: []const u8) ?Flags {
    var f = Flags{};
    for (s) |c| {
        const b: ?*bool = switch (c) {
            'i' => &f.i,
            's' => &f.s,
            'm' => &f.m,
            'x' => &f.x,
            'q' => &f.q,
            else => null,
        };
        const p = b orelse return null;
        if (p.*) return null; // duplicate
        p.* = true;
    }
    return f;
}

// ------------------------------------------------------------ char class

const Range = struct { lo: u21, hi: u21 };

pub const Class = struct {
    ranges: []const Range,
    negated: bool = false,

    fn matches(self: Class, cp: u21, icase: bool) bool {
        var hit = contains(self.ranges, cp);
        if (!hit and icase) {
            const f = fold(cp);
            if (f != cp and contains(self.ranges, f)) hit = true;
            if (contains(self.ranges, unfoldUpper(cp))) hit = true;
        }
        return hit != self.negated;
    }
};

fn contains(ranges: []const Range, cp: u21) bool {
    for (ranges) |r| {
        if (cp >= r.lo and cp <= r.hi) return true;
    }
    return false;
}

/// Canonical lowercase fold (ASCII + TCK specials).
fn fold(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    return switch (cp) {
        0x212A => 'k', // KELVIN SIGN
        0x212B => 0xE5, // ANGSTROM SIGN → å
        0x017F => 's', // LATIN SMALL LETTER LONG S
        else => cp,
    };
}

/// Uppercase counterpart of a folded lowercase code point, so class
/// member 'k' matches 'K' (U+212A) under /i.
fn unfoldUpper(cp: u21) u21 {
    if (cp >= 'a' and cp <= 'z') return cp - 32;
    return switch (cp) {
        'k' => 0x212A,
        0xE5 => 0x212B,
        else => cp,
    };
}

// ------------------------------------------------------------ AST

const Ast = union(enum) {
    empty,
    class: Class,
    any,
    bol,
    eol,
    backref: usize,
    group: Group,
    concat: []Ast,
    alt: []Ast,
    quant: Quant,
};

const Group = struct {
    capture: ?usize, // 1-based capture index; null = non-capturing
    child: *Ast,
};

const Quant = struct {
    child: *Ast,
    min: u32,
    max: u32, // maxInt(u32) = unbounded
    lazy: bool = false,
};

// ------------------------------------------------------------ parser

pub const Regex = struct {
    prog: []Inst = &[_]Inst{},
    n_groups: usize = 0,
    icase: bool,
    multi: bool,
    dotall: bool,

    alloc: std.mem.Allocator,
    pat: []const u8 = "",
    pos: usize = 0,
    n_captures: usize = 0,

    /// Parses and compiles. With the `q` flag the pattern is a literal.
    pub fn compile(alloc: std.mem.Allocator, pattern: []const u8, flags: Flags) Error!Regex {
        var rx = Regex{
            .icase = flags.i,
            .multi = flags.m,
            .dotall = flags.s,
            .alloc = alloc,
            .pat = pattern,
        };

        var body: Ast = .{ .empty = {} };
        if (flags.q) {
            const items = try alloc.alloc(Ast, countCodepoints(pattern));
            var i: usize = 0;
            for (items) |*it| {
                const cp = decodeAt(pattern, &i);
                it.* = try rx.literalNode(cp);
            }
            body = .{ .concat = items };
        } else {
            if (flags.x) rx.pat = try rx.stripFreeSpace(pattern);
            if (rx.pat.len != 0) body = try rx.parseAlt();
        }

        var g = Compiler.init(alloc);
        // The overall match capture bookends the program; emitted first so
        // all jump targets are final (no post-wrap relocations).
        try g.prog.append(.{ .save = 0 });
        try g.emitNode(&body);
        try g.prog.append(.{ .save = 1 });
        try g.prog.append(.{ .m = {} });
        rx.prog = g.prog.slice();
        rx.n_groups = rx.n_captures;
        return rx;
    }

    fn atEnd(self: *Regex) bool {
        return self.pos >= self.pat.len;
    }

    /// x flag: whitespace and `#` comments are ignored outside classes.
    /// A whitespace byte right after a backslash is stripped too, so the
    /// pair `\ s` collapses to the `\s` class escape (TCK K2-MatchesFunc-1).
    fn stripFreeSpace(self: *Regex, s: []const u8) Error![]const u8 {
        var out = peg.GrowList(u8).init(self.alloc);
        var i: usize = 0;
        var in_class = false;
        while (i < s.len) {
            const c = s[i];
            if (!in_class and (c == ' ' or c == '\t' or c == '\n' or c == '\r')) {
                i += 1;
                continue;
            }
            if (!in_class and c == '#') {
                while (i < s.len and s[i] != '\n') i += 1;
                continue;
            }
            if (c == '[' and !in_class) in_class = true;
            if (c == ']' and in_class) in_class = false;
            try out.append(c);
            i += 1;
        }
        return out.slice();
    }

    // ---- recursive-descent parsing ----

    fn parseAlt(self: *Regex) Error!Ast {
        var branches = peg.GrowList(Ast).init(self.alloc);
        try branches.append(try self.parseConcat());
        while (!self.atEnd() and self.peek() == '|') {
            self.pos += 1;
            try branches.append(try self.parseConcat());
        }
        if (branches.len == 1) return branches.items[0];
        return .{ .alt = branches.slice() };
    }

    fn parseConcat(self: *Regex) Error!Ast {
        var items = peg.GrowList(Ast).init(self.alloc);
        while (!self.atEnd() and self.peek() != '|' and self.peek() != ')') {
            const atom = try self.parseAtom();
            const with_quant = try self.parseQuantifier(atom);
            try items.append(with_quant);
        }
        if (items.len == 0) return .{ .empty = {} };
        if (items.len == 1) return items.items[0];
        return .{ .concat = items.slice() };
    }

    fn parseQuantifier(self: *Regex, atom: Ast) Error!Ast {
        if (self.atEnd()) return atom;
        var min: u32 = 0;
        var max: u32 = 0;
        switch (self.peek()) {
            '*' => {
                min = 0;
                max = std.math.maxInt(u32);
                self.pos += 1;
            },
            '+' => {
                min = 1;
                max = std.math.maxInt(u32);
                self.pos += 1;
            },
            '?' => {
                min = 0;
                max = 1;
                self.pos += 1;
            },
            '{' => {
                const save = self.pos;
                self.pos += 1;
                const n = self.readNumber() orelse {
                    self.pos = save;
                    return atom; // literal '{'
                };
                if (self.peek() == '}') {
                    self.pos += 1;
                    min = n;
                    max = n;
                } else if (self.peek() == ',') {
                    self.pos += 1;
                    if (self.peek() == '}') {
                        self.pos += 1;
                        min = n;
                        max = std.math.maxInt(u32);
                    } else {
                        const m = self.readNumber() orelse return Error.InvalidPattern;
                        if (self.peek() != '}') return Error.InvalidPattern;
                        self.pos += 1;
                        if (m < n) return Error.InvalidPattern;
                        min = n;
                        max = m;
                    }
                } else return Error.InvalidPattern;
                if (min > 1000 or max > 1000) return Error.InvalidPattern;
            },
            else => return atom,
        }
        var lazy = false;
        if (!self.atEnd() and self.peek() == '?') {
            lazy = true;
            self.pos += 1;
        }
        const child = try self.alloc.create(Ast);
        child.* = atom;
        return .{ .quant = .{ .child = child, .min = min, .max = max, .lazy = lazy } };
    }

    fn readNumber(self: *Regex) ?u32 {
        var v: u32 = 0;
        var n: usize = 0;
        while (!self.atEnd() and std.ascii.isDigit(self.pat[self.pos])) {
            v = v * 10 + (self.pat[self.pos] - '0');
            if (v > 100000) return null;
            self.pos += 1;
            n += 1;
        }
        return if (n == 0) null else v;
    }

    fn parseAtom(self: *Regex) Error!Ast {
        const c = self.peek();
        switch (c) {
            '(' => {
                self.pos += 1;
                var capture: ?usize = null;
                if (self.peek() == '?') {
                    if (self.pos + 1 < self.pat.len and self.pat[self.pos + 1] == ':') {
                        self.pos += 2;
                    } else return Error.InvalidPattern;
                } else {
                    self.n_captures += 1;
                    if (self.n_captures > 99) return Error.InvalidPattern;
                    capture = self.n_captures;
                }
                const child = try self.alloc.create(Ast);
                child.* = try self.parseAlt();
                if (self.peek() != ')') return Error.InvalidPattern;
                self.pos += 1;
                return .{ .group = .{ .capture = capture, .child = child } };
            },
            '[' => return self.parseClass(),
            '.' => {
                self.pos += 1;
                return .{ .any = {} };
            },
            '^' => {
                self.pos += 1;
                return .{ .bol = {} };
            },
            '$' => {
                self.pos += 1;
                return .{ .eol = {} };
            },
            '\\' => {
                // Backreferences \1..\9 (the TCK asserts they work).
                if (self.pos + 1 < self.pat.len and std.ascii.isDigit(self.pat[self.pos + 1]) and
                    self.pat[self.pos + 1] != '0')
                {
                    self.pos += 2;
                    const g: usize = self.pat[self.pos - 1] - '1' + 1;
                    return Ast{ .backref = g };
                }
                return self.parseEscape();
            },
            '*', '+', '?' => return Error.InvalidPattern, // nothing to repeat
            else => {
                self.pos += 1;
                return self.literalNode(c);
            },
        }
    }

    fn literalNode(self: *Regex, cp: u21) Error!Ast {
        const ranges = try self.alloc.alloc(Range, 1);
        ranges[0] = .{ .lo = cp, .hi = cp };
        return .{ .class = .{ .ranges = ranges } };
    }

    fn parseEscape(self: *Regex) Error!Ast {
        var cb = try ClassBuilder.init(self.alloc);
        try self.parseEscapeInto(&cb);
        return .{ .class = .{ .ranges = cb.ranges.slice() } };
    }

    /// Parses one escape sequence into class ranges.
    fn parseEscapeInto(self: *Regex, cb: *ClassBuilder) Error!void {
        self.pos += 1; // backslash
        if (self.atEnd()) return Error.InvalidPattern;
        const c = self.pat[self.pos];
        self.pos += 1;
        switch (c) {
            'd' => try cb.addRange('0', '9'),
            'D' => try cb.addComplement(&[_]Range{.{ .lo = '0', .hi = '9' }}),
            's' => try cb.addWs(),
            'S' => {
                var tmp = try ClassBuilder.init(self.alloc);
                try tmp.addWs();
                try cb.addComplement(tmp.ranges.slice());
            },
            'w' => try cb.addWord(),
            'W' => {
                var tmp = try ClassBuilder.init(self.alloc);
                try tmp.addWord();
                try cb.addComplement(tmp.ranges.slice());
            },
            'n' => try cb.addByte('\n'),
            'r' => try cb.addByte('\r'),
            't' => try cb.addByte('\t'),
            'p', 'P' => {
                const negate = c == 'P';
                if (self.peek() != '{') return Error.InvalidPattern;
                self.pos += 1;
                const start = self.pos;
                while (!self.atEnd() and self.pat[self.pos] != '}') self.pos += 1;
                if (self.atEnd()) return Error.InvalidPattern;
                var name = self.pat[start..self.pos];
                self.pos += 1;
                if (std.mem.startsWith(u8, name, "Is")) name = name[2..];
                const set = propertyRanges(name) orelse return Error.InvalidPattern;
                if (negate) {
                    try cb.addComplement(set);
                } else {
                    for (set) |r| try cb.addRange(r.lo, r.hi);
                }
            },
            else => {
                // Punctuation escapes to itself; letter escapes not in
                // the table (incl. `\0` and backrefs `\1..`) are invalid.
                if (std.ascii.isAlphanumeric(c)) return Error.InvalidPattern;
                try cb.addByte(c);
            },
        }
    }

    fn parseClass(self: *Regex) Error!Ast {
        var cb = try ClassBuilder.init(self.alloc);
        self.pos += 1; // '['
        if (self.peek() == '^') {
            cb.negated = true;
            self.pos += 1;
        }
        try self.parseClassItems(&cb);
        if (self.peek() != ']') return Error.InvalidPattern;
        self.pos += 1;
        return .{ .class = .{ .ranges = cb.ranges.slice(), .negated = cb.negated } };
    }

    /// Class members until `]`, with one subtraction level
    /// (`[a-z-[aeiou]]` subtracts the nested class).
    fn parseClassItems(self: *Regex, cb: *ClassBuilder) Error!void {
        while (!self.atEnd() and self.peek() != ']') {
            if (self.peek() == '-' and self.pos + 1 < self.pat.len and self.pat[self.pos + 1] == '[') {
                self.pos += 1;
                var sub = try ClassBuilder.init(self.alloc);
                self.pos += 1; // '['
                if (self.peek() == '^') {
                    sub.negated = true;
                    self.pos += 1;
                }
                try self.parseClassItems(&sub);
                if (self.peek() != ']') return Error.InvalidPattern;
                self.pos += 1;
                try cb.subtract(sub.ranges.slice());
                continue;
            }
            const lo = try self.classChar();
            if (self.peek() == '-' and self.pos + 1 < self.pat.len and
                self.pat[self.pos + 1] != ']' and self.pat[self.pos + 1] != '[')
            {
                self.pos += 1;
                const hi = try self.classChar();
                if (hi < lo) return Error.InvalidPattern;
                try cb.addRange(lo, hi);
            } else {
                try cb.addRange(lo, lo);
            }
        }
    }

    /// A single class member character (or single-char escape).
    fn classChar(self: *Regex) Error!u21 {
        if (self.peek() == '\\') {
            var cb = try ClassBuilder.init(self.alloc);
            try self.parseEscapeInto(&cb);
            const rs = cb.ranges.slice();
            if (rs.len == 1 and rs[0].lo == rs[0].hi) return rs[0].lo;
            return Error.InvalidPattern; // multi-char escape in a range set
        }
        const cp = self.peek();
        self.pos += 1;
        return cp;
    }

    fn peek(self: *Regex) u8 {
        if (self.atEnd()) return 0;
        return self.pat[self.pos];
    }
};

// ------------------------------------------------------------ class builder

const ClassBuilder = struct {
    alloc: std.mem.Allocator,
    ranges: peg.GrowList(Range),
    negated: bool = false,

    fn init(alloc: std.mem.Allocator) Error!ClassBuilder {
        return .{ .alloc = alloc, .ranges = peg.GrowList(Range).init(alloc) };
    }

    fn addRange(self: *ClassBuilder, lo: u21, hi: u21) Error!void {
        try self.ranges.append(.{ .lo = lo, .hi = hi });
    }
    fn addByte(self: *ClassBuilder, c: u8) Error!void {
        try self.addRange(c, c);
    }
    fn addWs(self: *ClassBuilder) Error!void {
        try self.addByte('\t');
        try self.addByte('\n');
        try self.addByte('\r');
        try self.addByte(' ');
    }
    fn addWord(self: *ClassBuilder) Error!void {
        try self.addRange('a', 'z');
        try self.addRange('A', 'Z');
        try self.addRange('0', '9');
        try self.addByte('_');
    }
    /// Complement of a range set appended as explicit ranges.
    fn addComplement(self: *ClassBuilder, set: []const Range) Error!void {
        const sorted = try sortRanges(self.alloc, set);
        var next: u33 = 0;
        for (sorted) |r| {
            if (r.lo > next) {
                try self.addRange(@intCast(next), @intCast(r.lo - 1));
            }
            if (r.hi + 1 > next) next = @as(u33, r.hi) + 1;
        }
        if (next <= 0x10FFFF) try self.addRange(@intCast(next), 0x10FFFF);
    }
    fn subtract(self: *ClassBuilder, set: []const Range) Error!void {
        const cur = try self.alloc.dupe(Range, self.ranges.slice());
        self.ranges = peg.GrowList(Range).init(self.alloc);
        for (cur) |r| try self.subtractOne(r, set);
    }
    fn subtractOne(self: *ClassBuilder, r: Range, set: []const Range) Error!void {
        const sorted = try sortRanges(self.alloc, set);
        var start: u33 = r.lo;
        for (sorted) |s| {
            if (s.hi < start) continue;
            if (s.lo > r.hi) break;
            if (s.lo > start) {
                try self.addRange(@intCast(start), @intCast(@min(s.lo - 1, r.hi)));
            }
            if (s.hi >= r.hi) {
                start = @as(u33, r.hi) + 1;
                break;
            }
            start = @as(u33, s.hi) + 1;
        }
        if (start <= r.hi) try self.addRange(@intCast(start), r.hi);
    }
};

fn sortRanges(alloc: std.mem.Allocator, set: []const Range) Error![]Range {
    const sorted = try alloc.dupe(Range, set);
    std.mem.sort(Range, sorted, {}, struct {
        fn lt(_: void, a: Range, b: Range) bool {
            return a.lo < b.lo;
        }
    }.lt);
    return sorted;
}

fn propertyRanges(name: []const u8) ?[]const Range {
    const basic_latin = [_]Range{.{ .lo = 0x00, .hi = 0x7F }};
    const latin1 = [_]Range{.{ .lo = 0x00, .hi = 0xFF }};
    const letters = [_]Range{
        .{ .lo = 'A', .hi = 'Z' },
        .{ .lo = 'a', .hi = 'z' },
        .{ .lo = 0xC0, .hi = 0x24F },
    };
    const digits = [_]Range{.{ .lo = '0', .hi = '9' }};
    if (std.ascii.eqlIgnoreCase(name, "BasicLatin")) return &basic_latin;
    if (std.ascii.eqlIgnoreCase(name, "Latin-1Supplement")) return &latin1;
    if (std.mem.eql(u8, name, "L")) return &letters;
    if (std.mem.eql(u8, name, "N") or std.mem.eql(u8, name, "Nd")) return &digits;
    return null;
}

// ------------------------------------------------------------ program

const Inst = union(enum) {
    class: Class,
    any: void,
    split: struct { a: usize, b: usize },
    jmp: usize,
    save: usize, // capture slot (0/1 = overall match)
    bol: void,
    eol: void,
    backref: usize, // 1-based group index
    m: void, // match
};

const Compiler = struct {
    alloc: std.mem.Allocator,
    prog: peg.GrowList(Inst),

    fn init(alloc: std.mem.Allocator) Compiler {
        return .{ .alloc = alloc, .prog = peg.GrowList(Inst).init(alloc) };
    }

    fn emitNode(self: *Compiler, node: *const Ast) Error!void {
        switch (node.*) {
            .empty => {},
            .class => |cl| try self.prog.append(.{ .class = cl }),
            .any => try self.prog.append(.{ .any = {} }),
            .bol => try self.prog.append(.{ .bol = {} }),
            .eol => try self.prog.append(.{ .eol = {} }),
            .backref => |g| try self.prog.append(.{ .backref = g }),
            .group => |gr| {
                if (gr.capture) |idx| try self.prog.append(.{ .save = idx * 2 });
                try self.emitNode(gr.child);
                if (gr.capture) |idx| try self.prog.append(.{ .save = idx * 2 + 1 });
            },
            .concat => |items| for (items) |*it| try self.emitNode(it),
            .alt => |branches| try self.emitAlt(branches),
            .quant => |q| try self.emitQuant(q),
        }
    }

    fn emitAlt(self: *Compiler, branches: []const Ast) Error!void {
        var jmps = peg.GrowList(usize).init(self.alloc);
        for (branches, 0..) |*br, i| {
            if (i + 1 < branches.len) {
                const split_at = self.prog.len;
                try self.prog.append(.{ .split = .{ .a = split_at + 1, .b = 0 } });
                try self.emitNode(br);
                try jmps.append(self.prog.len);
                try self.prog.append(.{ .jmp = 0 });
                self.prog.items[split_at].split.b = self.prog.len;
            } else {
                try self.emitNode(br);
            }
        }
        const end = self.prog.len;
        for (jmps.slice()) |slot| self.prog.items[slot].jmp = end;
    }

    fn emitQuant(self: *Compiler, q: Quant) Error!void {
        var i: u32 = 0;
        while (i < q.min) : (i += 1) try self.emitNode(q.child);
        if (q.max == std.math.maxInt(u32)) {
            // Star: L1: split(body, end) — lazy prefers end.
            const l1 = self.prog.len;
            try self.prog.append(.{ .split = .{ .a = 0, .b = 0 } });
            const body = self.prog.len;
            try self.emitNode(q.child);
            try self.prog.append(.{ .jmp = l1 });
            const end = self.prog.len;
            if (q.lazy) {
                self.prog.items[l1].split.a = end;
                self.prog.items[l1].split.b = body;
            } else {
                self.prog.items[l1].split.a = body;
                self.prog.items[l1].split.b = end;
            }
            return;
        }
        // {n,m} optional tail: chained splits, each jumping to end.
        var slots = peg.GrowList(usize).init(self.alloc);
        var bodies = peg.GrowList(usize).init(self.alloc);
        var opt = q.min;
        while (opt < q.max) : (opt += 1) {
            const s = self.prog.len;
            try self.prog.append(.{ .split = .{ .a = 0, .b = 0 } });
            try slots.append(s);
            try bodies.append(self.prog.len);
            try self.emitNode(q.child);
        }
        const end = self.prog.len;
        for (slots.slice(), 0..) |slot, k| {
            if (q.lazy) {
                self.prog.items[slot].split.a = end;
                self.prog.items[slot].split.b = bodies.items[k];
            } else {
                self.prog.items[slot].split.a = bodies.items[k];
                self.prog.items[slot].split.b = end;
            }
        }
    }
};

// ------------------------------------------------------------ matching

pub const Match = struct {
    start: usize,
    end: usize,
    caps: []?usize, // [start0,end0, start1,end1, ...]
};

/// Leftmost match at or after `from`.
pub fn search(alloc: std.mem.Allocator, rx: *const Regex, input: []const u8, from: usize) ?Match {
    var pos = from;
    while (pos <= input.len) {
        const caps = alloc.alloc(?usize, (rx.n_groups + 1) * 2) catch return null;
        @memset(caps, null);
        var st = VmState{
            .input = input,
            .prog = rx.prog,
            .caps = caps,
            .icase = rx.icase,
            .multi = rx.multi,
            .dotall = rx.dotall,
        };
        if (st.run(0, pos) != null) {
            return .{ .start = caps[0].?, .end = caps[1].?, .caps = caps };
        }
        if (pos >= input.len) break;
        pos += utf8Len(input[pos]);
    }
    return null;
}

const VmState = struct {
    input: []const u8,
    prog: []const Inst,
    caps: []?usize,
    icase: bool,
    multi: bool,
    dotall: bool,
    steps: u32 = 0,
    depth: u32 = 0,

    const max_steps: u32 = 1_000_000;
    // Native-stack guard: backtracking recursion per attempt is bounded
    // well below this for any realistic pattern/input pair.
    const max_depth: u32 = 20_000;

    fn run(self: *VmState, pc: usize, sp: usize) ?usize {
        self.steps += 1;
        if (self.steps > max_steps) return null;
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return null;
        const s = self.input;
        switch (self.prog[pc]) {
            .m => return sp,
            .jmp => |t| return self.run(t, sp),
            .save => |slot| {
                const old = self.caps[slot];
                self.caps[slot] = sp;
                if (self.run(pc + 1, sp)) |r| return r;
                self.caps[slot] = old;
                return null;
            },
            .bol => {
                const ok = sp == 0 or (self.multi and s[sp - 1] == '\n');
                return if (ok) self.run(pc + 1, sp) else null;
            },
            .eol => {
                const ok = sp == s.len or (self.multi and s[sp] == '\n');
                return if (ok) self.run(pc + 1, sp) else null;
            },
            .backref => |g| {
                // Match the text captured by group `g` (fold-aware under /i).
                const slot = g * 2;
                if (slot + 1 >= self.caps.len) return null;
                const st = self.caps[slot] orelse return null;
                const en = self.caps[slot + 1] orelse return null;
                if (en < st) return null;
                const n: usize = @intCast(en - st);
                if (sp + n > s.len) return null;
                if (self.icase) {
                    var k: usize = 0;
                    while (k < n) {
                        const a = decode(s[st + k ..]);
                        const b = decode(s[sp + k ..]);
                        if (!(a == b or fold(a) == fold(b))) return null;
                        k += utf8Len(s[sp + k]);
                    }
                } else if (!std.mem.eql(u8, s[st .. st + n], s[sp .. sp + n])) {
                    return null;
                }
                return self.run(pc + 1, sp + n);
            },
            .any => {
                if (sp >= s.len) return null;
                const n = utf8Len(s[sp]);
                if (sp + n > s.len) return null;
                const cp = decode(s[sp .. sp + n]);
                if (!self.dotall and cp == '\n') return null;
                return self.run(pc + 1, sp + n);
            },
            .class => |cl| {
                if (sp >= s.len) return null;
                const n = utf8Len(s[sp]);
                if (sp + n > s.len) return null;
                const cp = decode(s[sp .. sp + n]);
                if (!cl.matches(cp, self.icase)) return null;
                return self.run(pc + 1, sp + n);
            },
            .split => |t| {
                if (self.run(t.a, sp)) |r| return r;
                return self.run(t.b, sp);
            },
        }
    }
};

// ------------------------------------------------------------ helpers

pub fn countCodepoints(s: []const u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        i += utf8Len(s[i]);
        n += 1;
    }
    return n;
}

pub fn decodeAt(s: []const u8, i: *usize) u21 {
    const cp = decode(s[i.*..]);
    i.* += utf8Len(s[i.*]);
    return cp;
}

pub fn utf8Len(b: u8) usize {
    if (b < 0x80) return 1;
    if (b & 0xE0 == 0xC0) return 2;
    if (b & 0xF0 == 0xE0) return 3;
    if (b & 0xF8 == 0xF0) return 4;
    return 1;
}

pub fn decode(s: []const u8) u21 {
    const n = utf8Len(s[0]);
    if (s.len < n) return s[0];
    return switch (n) {
        1 => s[0],
        2 => (@as(u21, s[0] & 0x1F) << 6) | (s[1] & 0x3F),
        3 => (@as(u21, s[0] & 0x0F) << 12) | (@as(u21, s[1] & 0x3F) << 6) | (s[2] & 0x3F),
        4 => (@as(u21, s[0] & 0x07) << 18) | (@as(u21, s[1] & 0x3F) << 12) | (@as(u21, s[2] & 0x3F) << 6) | (s[3] & 0x3F),
        else => s[0],
    };
}

// ------------------------------------------------------------ tests

test "regex basics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { input: []const u8, pattern: []const u8, flags: []const u8, want: ?bool }{
        .{ .input = "abracadabra", .pattern = "bra", .flags = "", .want = true },
        .{ .input = "abc", .pattern = "def", .flags = "", .want = false },
        .{ .input = "abc", .pattern = "ABC", .flags = "i", .want = true },
        .{ .input = "abc", .pattern = "ABC", .flags = "", .want = false },
        .{ .input = "abZ", .pattern = "[A-Z]*", .flags = "i", .want = true },
        .{ .input = "a ", .pattern = "a[^b]", .flags = "", .want = true },
        .{ .input = "a", .pattern = "a[^b]", .flags = "", .want = false },
        .{ .input = "abracadabra", .pattern = "a.*a", .flags = "", .want = true },
        .{ .input = "reluctant", .pattern = "r.*?t", .flags = "", .want = true },
        .{ .input = "0123456789", .pattern = "(\\d{3}){2}", .flags = "", .want = true },
        .{ .input = "X", .pattern = "[A-Z-[OI]]", .flags = "", .want = true },
        .{ .input = "O", .pattern = "[A-Z-[OI]]", .flags = "", .want = false },
        .{ .input = "Q", .pattern = "[^Q]", .flags = "", .want = false },
        .{ .input = "hello world", .pattern = "he ll o[ ]worl d", .flags = "x", .want = true },
        .{ .input = "hello world", .pattern = "\\p{ IsBasicLatin }+", .flags = "x", .want = true },
        .{ .input = "\u{212A}", .pattern = "k", .flags = "i", .want = true },
        .{ .input = "a\nb", .pattern = "^b", .flags = "m", .want = true },
        .{ .input = "a\nb", .pattern = "^b", .flags = "", .want = false },
        .{ .input = "x[Y-z]", .pattern = "X[y-Z]", .flags = "qi", .want = true },
    };
    for (cases) |tc| {
        const flags = parseFlags(tc.flags) orelse unreachable;
        var rx = try Regex.compile(a, tc.pattern, flags);
        std.debug.print("running: {s} / {s} / {s}\n", .{ tc.input, tc.pattern, tc.flags });
        const m = search(a, &rx, tc.input, 0);
        if ((m != null) != tc.want.?) std.debug.print("case failed: input={s} pattern={s} flags={s}\n", .{ tc.input, tc.pattern, tc.flags });
        try std.testing.expectEqual(tc.want.?, m != null);
    }
    // Invalid flag 'p' → parseFlags null.
    try std.testing.expectEqual(@as(?Flags, null), parseFlags("p"));
    // Backref-style escape → InvalidPattern.
    // A never-captured backreference fails to match.
    {
        var rx3 = try Regex.compile(a, "\\3", .{});
        try std.testing.expect(search(a, &rx3, "input", 0) == null);
    }
}
