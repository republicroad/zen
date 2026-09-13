//! FEEL token kinds and spans.

const std = @import("std");

pub const Span = struct {
    start: u32,
    end: u32,
};

pub const Kind = enum {
    number,
    string,
    name,
    at_string,

    kw_if,
    kw_then,
    kw_else,
    kw_and,
    kw_or,
    kw_not,
    kw_in,
    kw_between,
    kw_true,
    kw_false,
    kw_null,
    kw_function,
    kw_for,
    kw_return,
    kw_some,
    kw_every,
    kw_satisfies,

    plus,
    minus,
    star,
    slash,
    pow,
    eq,
    neq,
    lt,
    lte,
    gt,
    gte,
    dotdot,

    lparen,
    rparen,
    lbracket,
    rbracket,
    lbrace,
    rbrace,
    comma,
    dot,
    colon,
    question,

    eof,
    invalid,
};

pub const Token = struct {
    kind: Kind,
    /// Raw source slice for most tokens; decoded content for string and
    /// back-quoted names.
    text: []const u8,
    span: Span,
};

pub fn keywordFor(text: []const u8) ?Kind {
    const table = .{
        .{ "if", Kind.kw_if },
        .{ "then", Kind.kw_then },
        .{ "else", Kind.kw_else },
        .{ "and", Kind.kw_and },
        .{ "or", Kind.kw_or },
        .{ "not", Kind.kw_not },
        .{ "in", Kind.kw_in },
        .{ "between", Kind.kw_between },
        .{ "true", Kind.kw_true },
        .{ "false", Kind.kw_false },
        .{ "null", Kind.kw_null },
        .{ "function", Kind.kw_function },
        .{ "for", Kind.kw_for },
        .{ "return", Kind.kw_return },
        .{ "some", Kind.kw_some },
        .{ "every", Kind.kw_every },
        .{ "satisfies", Kind.kw_satisfies },
    };
    inline for (table) |entry| {
        if (std.mem.eql(u8, entry[0], text)) return entry[1];
    }
    return null;
}

test "keywords" {
    try std.testing.expectEqual(Kind.kw_if, keywordFor("if").?);
    try std.testing.expectEqual(Kind.kw_between, keywordFor("between").?);
    try std.testing.expectEqual(@as(?Kind, null), keywordFor("iffy"));
}
