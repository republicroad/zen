//! Self-implemented decimal floating point in the spirit of IEEE 754-2008
//! Decimal128: a sign, up to 34 significant decimal digits (i128
//! coefficient) and a base-10 exponent (i32).
//!
//! Deliberate deviations from full IEEE Decimal128 (documented in
//! docs/feel-roadmap.md M3): no subnormals (results below EMIN flush to
//! zero), no NaN/Inf payloads (overflow and invalid operations yield
//! null at the FEEL layer), values are normalized (trailing zeros
//! stripped, so 1.00 == 1.0 and prints as "1").
//!
//! Rounding everywhere is half-even, matching rust_decimal's default so
//! behavior stays aligned with the Rust engine.

const std = @import("std");
const peg = @import("peg.zig");

pub const sig_digits: u32 = 34;
pub const emax: i32 = 6144;
pub const emin: i32 = -6176;

pub const Decimal = struct {
    /// |coef| < 10^34 after normalization; 0 means value zero (exp then 0).
    coef: i128,
    exp: i32,

    pub const zero: Decimal = .{ .coef = 0, .exp = 0 };

    pub fn isZero(self: Decimal) bool {
        return self.coef == 0;
    }
};

const I256 = i256;

fn ipow10(comptime T: type, n: u32) T {
    var r: T = 1;
    var i: u32 = 0;
    while (i < n) : (i += 1) r *%= 10;
    return r;
}

fn digitsOf(comptime T: type, v_in: T) u32 {
    if (v_in == 0) return 1;
    var v = v_in;
    var n: u32 = 0;
    while (v != 0) : (n += 1) v = @divTrunc(v, 10);
    return n;
}

/// Normalize: strip trailing zero digits (preserves the adjusted
/// exponent), flush values outside the exponent window to zero.
/// Window: adjusted exponent (exp + digits - 1) in [emin, emax].
/// Arithmetic overflow must surface as null via roundSig before reaching
/// norm; norm's overflow flush is a safety net only.
fn norm(coef_in: i128, exp_in: i32) Decimal {
    if (coef_in == 0) return .{ .coef = 0, .exp = 0 };
    var coef = coef_in;
    var ex = exp_in;
    while (@rem(coef, 10) == 0) {
        coef = @divTrunc(coef, 10);
        ex += 1;
    }
    const adjusted = ex + @as(i32, @intCast(digitsOf(i128, coef))) - 1;
    if (adjusted > emax or adjusted < emin) return .{ .coef = 0, .exp = 0 };
    return .{ .coef = coef, .exp = ex };
}

/// Round an i256 coefficient to `sig` significant digits, half-even.
/// Returns null when the result overflows the exponent window.
fn roundSig(coef_in: I256, exp_in: i32, sig: u32) ?Decimal {
    const coef = coef_in;
    var ex = exp_in;
    const negative = coef < 0;
    var mag: I256 = if (negative) -coef else coef;

    const want = digitsOf(I256, mag);
    if (want > sig) {
        const k: u32 = want - sig;
        const divisor: I256 = ipow10(I256, k);
        const q = @divTrunc(mag, divisor);
        const r = mag - q * divisor;
        const half = @divTrunc(divisor, 2);
        const last_odd = @rem(q, 2) != 0;
        const round_up = r > half or (r == half and last_odd);
        mag = q + @as(I256, if (round_up) 1 else 0);
        ex += @intCast(k);
        // A rounding carry may add one digit (e.g. 995 -> 100 at sig=2);
        // dropping the extra trailing zero is exact.
        while (mag >= ipow10(I256, sig)) {
            mag = @divTrunc(mag, 10);
            ex += 1;
        }
    }
    const signed: i128 = @intCast(if (negative) -mag else mag);
    if (signed != 0) {
        const adjusted = ex + @as(i32, @intCast(digitsOf(i128, signed))) - 1;
        if (adjusted > emax) return null; // overflow -> null (FEEL)
    }
    return norm(signed, ex);
}

/// Construct from parts, rounding to 34 significant digits. Null on
/// overflow.
pub fn fromParts(coef: i128, ex: i32) ?Decimal {
    return roundSig(coef, ex, sig_digits);
}

// ---------------------------------------------------------------- parse

pub fn parse(text: []const u8) ?Decimal {
    if (text.len == 0) return null;
    var i: usize = 0;
    var negative = false;
    if (text[i] == '+' or text[i] == '-') {
        negative = text[i] == '-';
        i += 1;
    }

    var coef: i128 = 0;
    var digits: u32 = 0;
    var exp_adjust: i32 = 0;
    var seen_digit = false;
    var seen_point = false;
    var dropped_first: ?u8 = null;
    var sticky = false;

    // Integer and fraction digits, streamed at 34 significant digits.
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '.') {
            if (seen_point) return null;
            seen_point = true;
            continue;
        }
        if (!std.ascii.isDigit(c)) break;
        seen_digit = true;
        const d: i128 = c - '0';
        if (digits < sig_digits and !(coef == 0 and d == 0)) {
            coef = coef * 10 + d;
            digits += 1;
            if (seen_point) exp_adjust -= 1;
        } else if (coef == 0 and d == 0) {
            // Leading zero: insignificant, but fraction zeros still shift
            // the exponent.
            if (seen_point) exp_adjust -= 1;
        } else {
            // Beyond 34 significant digits: remember the first dropped
            // digit for half-even; the rest only contributes stickiness.
            // A dropped FRACTION digit is already past the kept scale, but
            // each dropped INTEGER digit shifts the value one place up.
            if (!seen_point) exp_adjust += 1;
            if (dropped_first == null) {
                dropped_first = c;
            } else if (c != '0') {
                sticky = true;
            }
        }
    }
    if (!seen_digit) return null;

    // Optional exponent.
    var exp_part: i32 = 0;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        var exp_negative = false;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) {
            exp_negative = text[i] == '-';
            i += 1;
        }
        var seen = false;
        var ev: i64 = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
            seen = true;
            if (ev < 100000) ev = ev * 10 + (text[i] - '0');
        }
        if (!seen) return null;
        exp_part = @intCast(if (exp_negative) -ev else ev);
    }
    if (i != text.len) return null;

    // Half-even correction for the dropped significant digits.
    if (dropped_first) |df| {
        const round_up = df > '5' or (df == '5' and (sticky or @rem(coef, 2) != 0));
        if (round_up) coef += 1;
    }

    const ex2 = exp_adjust + exp_part;
    if (negative) coef = -coef;
    if (coef != 0) {
        // Window on the adjusted exponent; overflow is an error (null).
        const adjusted = ex2 + @as(i32, @intCast(digitsOf(i128, coef))) - 1;
        if (adjusted > emax) return null;
    }
    return norm(coef, ex2); // underflow flushes to zero inside norm
}

// ---------------------------------------------------------------- format

pub fn format(alloc: std.mem.Allocator, d: Decimal) ![]const u8 {
    if (d.coef == 0) return "0";
    var out = peg.GrowList(u8).init(alloc);
    if (d.coef < 0) try out.append('-');

    var mag: u128 = @intCast(if (d.coef < 0) -d.coef else d.coef);
    var digit_buf: [40]u8 = undefined;
    const ndigits = digitsOf(u128, mag);
    var j: usize = ndigits;
    while (mag != 0) {
        j -= 1;
        digit_buf[j] = @intCast('0' + @rem(mag, 10));
        mag = @divTrunc(mag, 10);
    }
    const digits = digit_buf[j..ndigits];

    const point: i64 = @as(i64, @intCast(ndigits)) + d.exp;
    // Plain notation when compact (<= 64 characters), scientific
    // otherwise; the scientific form parses back through the same grammar.
    const plain_len: i64 = if (point <= 0)
        2 - point + @as(i64, @intCast(ndigits))
    else if (point < ndigits)
        @as(i64, @intCast(ndigits)) + 1
    else
        point;
    if (plain_len > 64) {
        try out.append(digits[0]);
        if (digits.len > 1) {
            try out.append('.');
            try out.appendSlice(digits[1..]);
        }
        try out.append('e');
        const sci_exp = point - 1;
        try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}", .{sci_exp}));
        return out.slice();
    }

    if (point <= 0) {
        try out.appendSlice("0.");
        var z: i64 = 0;
        while (z < -point) : (z += 1) try out.append('0');
        try out.appendSlice(digits);
    } else if (@as(usize, @intCast(point)) >= digits.len) {
        try out.appendSlice(digits);
        var z: usize = digits.len;
        while (z < @as(usize, @intCast(point))) : (z += 1) try out.append('0');
    } else {
        try out.appendSlice(digits[0..@intCast(point)]);
        try out.append('.');
        try out.appendSlice(digits[@intCast(point)..]);
    }
    return out.slice();
}

// ------------------------------------------------------------ arithmetic

pub fn neg(a: Decimal) Decimal {
    return .{ .coef = -a.coef, .exp = a.exp };
}

pub fn abs(a: Decimal) Decimal {
    return .{ .coef = if (a.coef < 0) -a.coef else a.coef, .exp = a.exp };
}

pub fn add(a: Decimal, b: Decimal) ?Decimal {
    if (a.coef == 0) return b;
    if (b.coef == 0) return a;
    const e = @min(a.exp, b.exp);
    const da: i32 = a.exp - e; // >= 0
    const db: i32 = b.exp - e; // >= 0
    // Beyond ~38 decades the smaller-magnitude term cannot influence 34
    // significant digits of the larger one (i256 headroom bound).
    if (da > 38) return a;
    if (db > 38) return b;
    const a2: I256 = @as(I256, a.coef) * ipow10(I256, @intCast(da));
    const b2: I256 = @as(I256, b.coef) * ipow10(I256, @intCast(db));
    return roundSig(a2 + b2, e, sig_digits); // null on overflow
}

pub fn sub(a: Decimal, b: Decimal) ?Decimal {
    return add(a, neg(b));
}

pub fn mul(a: Decimal, b: Decimal) ?Decimal {
    const prod: I256 = @as(I256, a.coef) * @as(I256, b.coef);
    const ex = a.exp + b.exp;
    return roundSig(prod, ex, sig_digits); // overflow -> null, underflow -> 0
}

pub fn div(a: Decimal, b: Decimal) ?Decimal {
    if (b.coef == 0) return null; // FEEL: division by zero -> null
    if (a.coef == 0) return .{ .coef = 0, .exp = 0 };
    const negative = (a.coef < 0) != (b.coef < 0);
    const an: I256 = @intCast(if (a.coef < 0) -a.coef else a.coef);
    const bn: I256 = @intCast(if (b.coef < 0) -b.coef else b.coef);

    // Scale so the integer quotient carries ~35 digits (one guard digit):
    // t = an * 10^s < 10^(da + s) <= 10^69, always within i256.
    const da = digitsOf(I256, an);
    const db = digitsOf(I256, bn);
    const s: i32 = @as(i32, @intCast(sig_digits + 1)) - @as(i32, @intCast(da)) + @as(i32, @intCast(db));

    var t: I256 = an;
    var d: I256 = bn;
    if (s >= 0) {
        t *= ipow10(I256, @intCast(s));
    } else {
        d *= ipow10(I256, @intCast(-s));
    }
    var q = @divTrunc(t, d);
    const r = t - q * d;
    const half = @divTrunc(d, 2);
    const round_up = r > half or (r == half and @rem(q, 2) != 0);
    if (round_up) q += 1;

    const ex = a.exp - b.exp - s;
    const res = roundSig(q, ex, sig_digits) orelse return null;
    return if (negative) neg(res) else res;
}

pub fn eql(a: Decimal, b: Decimal) bool {
    return a.coef == b.coef and a.exp == b.exp;
}

pub fn compare(a: Decimal, b: Decimal) ?std.math.Order {
    if (a.coef == 0 and b.coef == 0) return .eq;
    if (a.coef == 0) return if (b.coef > 0) .lt else .gt;
    if (b.coef == 0) return if (a.coef > 0) .gt else .lt;
    const a_negative = a.coef < 0;
    if (a_negative != (b.coef < 0)) return if (a_negative) .lt else .gt;

    // Same sign: compare magnitudes, flip for negatives.
    const an: I256 = @intCast(if (a.coef < 0) -a.coef else a.coef);
    const bn: I256 = @intCast(if (b.coef < 0) -b.coef else b.coef);
    var order = compareMag(an, a.exp, bn, b.exp);
    if (a_negative) order = switch (order) {
        .lt => .gt,
        .gt => .lt,
        .eq => .eq,
    };
    return order;
}

fn compareMag(an: I256, a_exp: i32, bn: I256, b_exp: i32) std.math.Order {
    const lo = @min(a_exp, b_exp);
    const da: i32 = a_exp - lo;
    const db: i32 = b_exp - lo;
    // Beyond 38 decades of alignment the larger-exponent side dominates.
    if (da > 38) return .gt;
    if (db > 38) return .lt;
    const a2: I256 = an * ipow10(I256, @intCast(da));
    const b2: I256 = bn * ipow10(I256, @intCast(db));
    if (a2 < b2) return .lt;
    if (a2 > b2) return .gt;
    return .eq;
}

pub fn isInteger(d: Decimal) bool {
    if (d.coef == 0 or d.exp >= 0) return true;
    // Normalized values never have trailing zero digits, so a negative
    // exponent implies a fractional part.
    return false;
}

/// 1-based, FEEL-list-index eligible integers: 1 .. 1e9.
pub fn toIndex(d: Decimal) ?usize {
    if (!isInteger(d)) return null;
    if (d.exp > 9) return null;
    const v: i128 = d.coef * ipow10(i128, @intCast(@max(d.exp, 0)));
    if (v < 1 or v > 1_000_000_000) return null;
    return @intCast(v);
}

pub fn fromUsize(n: usize) Decimal {
    return norm(@intCast(n), 0);
}

pub fn fromI64(n: i64) Decimal {
    return norm(n, 0);
}

pub fn toF64(d: Decimal) f64 {
    const base: f64 = @floatFromInt(d.coef);
    if (d.exp == 0) return base;
    return base * std.math.pow(f64, 10, @floatFromInt(d.exp));
}

pub fn zero() Decimal {
    return .{ .coef = 0, .exp = 0 };
}

/// Decimal modulo: remainder of floor division (sign of the divisor).
/// Requires operands within 38 decades of each other for exact alignment;
/// wildly different magnitudes return null (documented).
pub fn modulo(a: Decimal, b: Decimal) ?Decimal {
    if (b.coef == 0) return null;
    if (a.coef == 0) return .{ .coef = 0, .exp = 0 };
    const e = @min(a.exp, b.exp);
    const da: i32 = a.exp - e;
    const db: i32 = b.exp - e;
    if (da > 38 or db > 38) {
        // Magnitudes differ by more than 38 decades.
        if (da > 38) {
            // a dominates: q = a/b (34-digit) then r = a - b*q. For
            // opposite signs floor(a/b) = trunc(a/b) - 1.
            const q = div(a, b) orelse return null;
            const product = mul(b, q) orelse return null;
            const opposite = (a.coef < 0) != (b.coef < 0);
            if (opposite) {
                const one = fromI64(-1);
                const adj = mul(b, one) orelse return null;
                return add(a, add(adj, product) orelse return null);
            }
            return sub(a, product);
        }
        // b dominates: floor(a/b) is 0 (same sign) or -1 (opposite signs).
        const opposite = (a.coef < 0) != (b.coef < 0);
        if (opposite) return add(a, b);
        return a;
    }
    const a2: I256 = @as(I256, a.coef) * ipow10(I256, @intCast(da));
    const b2: I256 = @as(I256, b.coef) * ipow10(I256, @intCast(db));
    if (b2 == 0) return null;
    const q = @divFloor(a2, b2);
    const r = a2 - q * b2; // sign of divisor
    return roundSig(r, e, sig_digits);
}

// --------------------------------------------------- integral rounding

pub const RoundMode = enum {
    floor, // toward -inf
    ceiling, // toward +inf
    half_even, // ties to even (IEEE default)
    up, // away from zero
    down, // toward zero
    half_up, // ties away from zero
    half_down, // ties toward zero
};

/// Round to an integer in the given mode.
pub fn roundToInt(d: Decimal, mode: RoundMode) Decimal {
    if (d.coef == 0 or d.exp >= 0) return d;
    const k: u32 = @intCast(-d.exp);
    const dc = digitsOf(i128, d.coef);
    const negative = d.coef < 0;
    const mag: i128 = @intCast(if (negative) -d.coef else d.coef);

    // |value| < 1: the integral part is zero except where floor/ceiling/up
    // crosses zero.
    if (k >= dc) {
        const half: i128 = 5 * ipow10(i128, dc - 1);
        return switch (mode) {
            .floor => if (negative) norm(-1, 0) else Decimal.zero,
            .ceiling => if (negative) Decimal.zero else norm(1, 0),
            .up => if (negative) norm(-1, 0) else norm(1, 0),
            .down => Decimal.zero,
            .half_even, .half_down => Decimal.zero,
            .half_up => if (k == dc and mag >= half) (if (negative) norm(-1, 0) else norm(1, 0)) else Decimal.zero,
        };
    }

    const divisor = ipow10(i128, k);
    var q = @divTrunc(mag, divisor);
    const r = mag - q * divisor;
    switch (mode) {
        .floor => if (r != 0 and negative) {
            q += 1; // toward -inf: magnitude grows before re-applying sign
        },
        .ceiling => if (r != 0 and !negative) {
            q += 1;
        },
        .half_even => {
            const half = @divTrunc(divisor, 2);
            if (r > half or (r == half and @rem(q, 2) != 0)) q += 1;
        },
        .up => if (r != 0) {
            q += 1;
        },
        .half_up => if (r * 2 >= divisor) {
            q += 1;
        },
        .half_down => if (r * 2 > divisor) {
            q += 1;
        },
        .down => {},
    }
    const signed: i128 = if (negative) -q else q;
    return norm(signed, 0);
}

/// Round to `scale` decimal places in the given mode.
pub fn roundScale(d: Decimal, mode: RoundMode, scale: i32) Decimal {
    if (d.coef == 0) return d;
    const scaled = Decimal{ .coef = d.coef, .exp = d.exp + scale };
    const r = roundToInt(scaled, mode);
    return norm(r.coef, r.exp - scale);
}

pub fn floor(d: Decimal) Decimal {
    return roundToInt(d, .floor);
}

pub fn ceiling(d: Decimal) Decimal {
    return roundToInt(d, .ceiling);
}

pub fn round(d: Decimal) Decimal {
    return roundToInt(d, .half_even);
}

// ------------------------------------------------------------------ pow

pub fn pow(alloc: std.mem.Allocator, a: Decimal, b: Decimal) ?Decimal {
    // Integer exponents: binary exponentiation, each multiply rounded to
    // 34 significant digits. Non-integer exponents are irrational in
    // general: computed through f64 and re-quantized (documented).
    if (isInteger(b)) {
        if (b.exp > 18) return null; // absurdly large integer exponent
        const v: i128 = b.coef * ipow10(i128, @intCast(@max(b.exp, 0)));
        if (v > 4096 or v < -4096) return null; // overflow territory
        const negative_exp = v < 0;
        var e: u32 = @intCast(if (negative_exp) -v else v);
        var base = a;
        if (negative_exp) {
            if (base.coef == 0) return null; // 0^-n = 1/0 -> null
            base = div(fromUsize(1), base) orelse return null;
        }
        var acc = fromUsize(1);
        while (e > 0) {
            if (e & 1 == 1) acc = mul(acc, base) orelse return null;
            e >>= 1;
            if (e > 0) base = mul(base, base) orelse return null;
        }
        return acc;
    }
    const r = std.math.pow(f64, toF64(a), toF64(b));
    if (std.math.isNan(r) or std.math.isInf(r)) return null;
    const text = std.fmt.allocPrint(alloc, "{d}", .{r}) catch return null;
    return parse(text);
}

pub fn sqrt(alloc: std.mem.Allocator, a: Decimal) ?Decimal {
    const x = toF64(a);
    if (std.math.isNan(x) or x < 0) return null;
    const r = @sqrt(x);
    if (std.math.isNan(r) or std.math.isInf(r)) return null;
    const text = std.fmt.allocPrint(alloc, "{d}", .{r}) catch return null;
    return parse(text);
}

pub fn log(alloc: std.mem.Allocator, a: Decimal) ?Decimal {
    const x = toF64(a);
    if (std.math.isNan(x) or x <= 0) return null;
    const r = @log(x);
    if (std.math.isNan(r) or std.math.isInf(r)) return null;
    const text = std.fmt.allocPrint(alloc, "{d}", .{r}) catch return null;
    return parse(text);
}

pub fn exp(alloc: std.mem.Allocator, a: Decimal) ?Decimal {
    const x = toF64(a);
    if (std.math.isNan(x)) return null;
    const r = @exp(x);
    if (std.math.isNan(r) or std.math.isInf(r)) return null;
    const text = std.fmt.allocPrint(alloc, "{d}", .{r}) catch return null;
    return parse(text);
}

// ---------------------------------------------------------------- tests

test "parse and format basics" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = parse("0.1").?;
    const b = parse("0.2").?;
    try std.testing.expectEqualStrings("0.3", try format(arena.allocator(), add(a, b).?));
    try std.testing.expectEqualStrings("0.30000000000000004", try format(arena.allocator(), parse("0.30000000000000004").?));
    try std.testing.expectEqualStrings("1000", try format(arena.allocator(), parse("1e3").?));
    try std.testing.expectEqualStrings("1", try format(arena.allocator(), parse("1.00").?));
    try std.testing.expectEqualStrings("0.000001", try format(arena.allocator(), parse("0.000001").?));
    try std.testing.expectEqualStrings("-2.5", try format(arena.allocator(), parse("-2.5").?));
    try std.testing.expectEqual(Decimal.zero, parse("1e-9999") orelse Decimal.zero);
    try std.testing.expect(parse("1e9999") == null);
}

test "arithmetic and rounding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const a = parse("2").?;
    const b = parse("3").?;
    try std.testing.expectEqualStrings("6", try format(alloc, mul(a, b).?));
    const one = parse("1").?;
    const three = parse("3").?;
    const third = div(one, three).?;
    const s = try format(alloc, third);
    try std.testing.expect(s.len == 36); // "0." + 34 digits
    try std.testing.expect(std.mem.startsWith(u8, s, "0.3333333333333333333333333333333333"));
    try std.testing.expectEqual(parse("2").?, round(parse("2.5").?)); // half-even: tie -> even
    try std.testing.expectEqual(parse("4").?, round(parse("3.5").?));
    try std.testing.expectEqual(parse("-2").?, round(parse("-2.5").?));
    try std.testing.expectEqual(parse("-3").?, floor(parse("-2.1").?));
    try std.testing.expectEqualStrings("0.6666666666666666666666666666666667", try format(alloc, div(parse("2").?, three).?));
}

test "compare" {
    try std.testing.expectEqual(std.math.Order.eq, compare(parse("0.1") orelse unreachable, parse("0.10") orelse unreachable));
    try std.testing.expectEqual(std.math.Order.lt, compare(parse("-2") orelse unreachable, parse("1") orelse unreachable));
    try std.testing.expectEqual(std.math.Order.gt, compare(parse("1e3") orelse unreachable, parse("999") orelse unreachable));
}
