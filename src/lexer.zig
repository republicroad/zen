//! Hand-written single-pass lexer. Zero-copy: tokens borrow slices of the
//! source; only decoded string contents are allocated.

const std = @import("std");
const tok = @import("token.zig");
const peg = @import("peg.zig");

pub const Token = tok.Token;
pub const Kind = tok.Kind;

pub const LexError = error{ OutOfMemory, LexFailed };

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    /// Diagnostics for the last LexError (valid when tokenize failed).
    err_msg: []const u8 = "invalid character",
    err_byte: usize = 0,

    pub fn init(src: []const u8) Lexer {
        return .{ .src = src };
    }

    fn eof(self: *const Lexer) bool {
        return self.pos >= self.src.len;
    }

    fn peekChar(self: *const Lexer) ?u8 {
        if (self.eof()) return null;
        return self.src[self.pos];
    }

    fn peekCharAt(self: *const Lexer, off: usize) ?u8 {
        if (self.pos + off >= self.src.len) return null;
        return self.src[self.pos + off];
    }

    fn skipTrivia(self: *Lexer) void {
        while (!self.eof()) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
                continue;
            }
            if (c == '/' and self.peekCharAt(1) == '/') {
                while (!self.eof() and self.src[self.pos] != '\n') self.pos += 1;
                continue;
            }
            if (c == '/' and self.peekCharAt(1) == '*') {
                self.pos += 2;
                while (!self.eof()) {
                    if (self.src[self.pos] == '*' and self.peekCharAt(1) == '/') {
                        self.pos += 2;
                        break;
                    }
                    self.pos += 1;
                }
                continue;
            }
            break;
        }
    }

    pub fn tokenize(self: *Lexer, alloc: std.mem.Allocator) LexError![]Token {
        var out = peg.GrowList(Token).init(alloc);
        while (true) {
            self.skipTrivia();
            if (self.eof()) {
                try out.append(.{
                    .kind = .eof,
                    .text = "",
                    .span = .{ .start = @intCast(self.src.len), .end = @intCast(self.src.len) },
                });
                return out.slice();
            }
            const t = try self.next(alloc);
            try out.append(t);
        }
    }

    fn fail(self: *Lexer, msg: []const u8) LexError {
        self.err_msg = msg;
        self.err_byte = self.pos;
        return error.LexFailed;
    }

    fn next(self: *Lexer, alloc: std.mem.Allocator) LexError!Token {
        const start = self.pos;
        const c = self.src[self.pos];

        if (std.ascii.isDigit(c)) return self.lexNumber();
        if (c == '"' or c == '\'') return self.lexString(alloc);
        if (c == '@') return self.lexAtString(alloc);
        if (c == '`') return self.lexQuotedName(alloc);
        if (std.ascii.isAlphabetic(c) or c == '_') return self.lexName();

        // Two-character operators first.
        if (c == '.' and self.peekCharAt(1) == '.') {
            self.pos += 2;
            return self.token(.dotdot, start);
        }
        if (c == '<' and self.peekCharAt(1) == '=') {
            self.pos += 2;
            return self.token(.lte, start);
        }
        if (c == '>' and self.peekCharAt(1) == '=') {
            self.pos += 2;
            return self.token(.gte, start);
        }
        if (c == '!' and self.peekCharAt(1) == '=') {
            self.pos += 2;
            return self.token(.neq, start);
        }
        if (c == '*' and self.peekCharAt(1) == '*') {
            self.pos += 2;
            return self.token(.pow, start);
        }

        self.pos += 1;
        const kind: Kind = switch (c) {
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '=' => .eq,
            '<' => .lt,
            '>' => .gt,
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbracket,
            ']' => .rbracket,
            '{' => .lbrace,
            '}' => .rbrace,
            ',' => .comma,
            '.' => .dot,
            ':' => .colon,
            '?' => .question,
            else => {
                // Report at the offending character, not past it.
                self.pos = start;
                return self.fail("invalid character");
            },
        };
        return self.token(kind, start);
    }

    fn token(self: *Lexer, kind: Kind, start: usize) Token {
        return .{
            .kind = kind,
            .text = self.src[start..self.pos],
            .span = .{ .start = @intCast(start), .end = @intCast(self.pos) },
        };
    }

    fn lexNumber(self: *Lexer) LexError!Token {
        const start = self.pos;
        while (!self.eof() and std.ascii.isDigit(self.src[self.pos])) self.pos += 1;
        if (self.peekChar() == '.' and self.peekCharAt(1) != null and std.ascii.isDigit(self.peekCharAt(1).?)) {
            self.pos += 1; // '.'
            while (!self.eof() and std.ascii.isDigit(self.src[self.pos])) self.pos += 1;
        }
        if (self.peekChar() == 'e' or self.peekChar() == 'E') {
            const save = self.pos;
            self.pos += 1;
            if (self.peekChar() == '+' or self.peekChar() == '-') self.pos += 1;
            if (!self.eof() and std.ascii.isDigit(self.src[self.pos])) {
                while (!self.eof() and std.ascii.isDigit(self.src[self.pos])) self.pos += 1;
            } else {
                self.pos = save;
            }
        }
        return self.token(.number, start);
    }

    fn lexString(self: *Lexer, alloc: std.mem.Allocator) LexError!Token {
        const start = self.pos;
        const quote = self.src[self.pos];
        self.pos += 1;
        var buf = peg.GrowList(u8).init(alloc);
        while (true) {
            if (self.eof()) return self.fail("unterminated string");
            const c = self.src[self.pos];
            if (c == quote) {
                self.pos += 1;
                return .{
                    .kind = .string,
                    .text = buf.slice(),
                    .span = .{ .start = @intCast(start), .end = @intCast(self.pos) },
                };
            }
            if (c == '\n') return self.fail("unterminated string");
            if (c == '\\') {
                self.pos += 1;
                if (self.eof()) return self.fail("unterminated escape");
                const esc = self.src[self.pos];
                self.pos += 1;
                switch (esc) {
                    'n' => try buf.append('\n'),
                    'r' => try buf.append('\r'),
                    't' => try buf.append('\t'),
                    '\\' => try buf.append('\\'),
                    '"' => try buf.append('"'),
                    '\'' => try buf.append('\''),
                    else => {
                        // Unknown escapes pass through verbatim: the TCK
                        // carries regex patterns like "\\d{3}" in FEEL
                        // strings, which must reach the regex engine
                        // with the backslash intact.
                        try buf.append('\\');
                        try buf.append(esc);
                    },
                }
                continue;
            }
            try buf.append(c);
            self.pos += 1;
        }
    }

    fn lexAtString(self: *Lexer, alloc: std.mem.Allocator) LexError!Token {
        const start = self.pos;
        self.pos += 1; // '@'
        // Temporal literal: @"..." — lexed so the parser can report a clean
        // "unsupported feature" diagnostic instead of a plain syntax error.
        const inner = try self.lexString(alloc);
        return .{
            .kind = .at_string,
            .text = inner.text,
            .span = .{ .start = @intCast(start), .end = inner.span.end },
        };
    }

    fn lexQuotedName(self: *Lexer, alloc: std.mem.Allocator) LexError!Token {
        const start = self.pos;
        self.pos += 1; // '`'
        var buf = peg.GrowList(u8).init(alloc);
        while (true) {
            if (self.eof()) return self.fail("unterminated quoted name");
            const c = self.src[self.pos];
            if (c == '`') {
                self.pos += 1;
                if (buf.len == 0) return self.fail("empty quoted name");
                return .{
                    .kind = .name,
                    .text = buf.slice(),
                    .span = .{ .start = @intCast(start), .end = @intCast(self.pos) },
                };
            }
            try buf.append(c);
            self.pos += 1;
        }
    }

    fn lexName(self: *Lexer) LexError!Token {
        const start = self.pos;
        while (!self.eof()) {
            const c = self.src[self.pos];
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                self.pos += 1;
            } else break;
        }
        const text = self.src[start..self.pos];
        const kind = tok.keywordFor(text) orelse .name;
        return self.token(kind, start);
    }
};

test "lex arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lx = Lexer.init("1 + 2.5 * x");
    const tokens = try lx.tokenize(arena.allocator());
    try std.testing.expectEqual(Kind.number, tokens[0].kind);
    try std.testing.expectEqualStrings("1", tokens[0].text);
    try std.testing.expectEqual(Kind.plus, tokens[1].kind);
    try std.testing.expectEqual(Kind.number, tokens[2].kind);
    try std.testing.expectEqual(Kind.star, tokens[3].kind);
    try std.testing.expectEqual(Kind.name, tokens[4].kind);
    try std.testing.expectEqual(Kind.eof, tokens[5].kind);
}

test "lex string escape and comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lx = Lexer.init("\"a\\n\" // trailing");
    const tokens = try lx.tokenize(arena.allocator());
    try std.testing.expectEqual(Kind.string, tokens[0].kind);
    try std.testing.expectEqualStrings("a\n", tokens[0].text);
}

test "lex multi-word name run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lx = Lexer.init("string length(s)");
    const tokens = try lx.tokenize(arena.allocator());
    try std.testing.expectEqual(Kind.name, tokens[0].kind);
    try std.testing.expectEqualStrings("string", tokens[0].text);
    try std.testing.expectEqual(Kind.name, tokens[1].kind);
    try std.testing.expectEqual(Kind.lparen, tokens[2].kind);
}
