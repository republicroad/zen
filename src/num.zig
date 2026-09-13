//! Numeric backend selection.
//!
//! Default: self-implemented decimal128 (`dec128.zig`) matching FEEL's
//! decimal semantics. Build with `-Duse-f64-numbers=true` to swap in a
//! plain f64 backend kept as a performance/behavior reference.
//!
//! Both implementations expose the same surface; all operations that can
//! fail (division by zero, overflow, NaN) return null, which the
//! interpreter maps to FEEL null.

const std = @import("std");
const build_options = @import("build_options");
pub const dec128 = @import("dec128.zig");

pub const use_f64 = build_options.use_f64_numbers;

/// Rounding modes shared by both numeric backends (DMN rounding modes).
pub const RoundMode = enum {
    floor, // toward -inf
    ceiling, // toward +inf
    half_even, // ties to even (IEEE default)
    up, // away from zero
    down, // toward zero
    half_up, // ties away from zero
    half_down, // ties toward zero
};

pub const F64Impl = struct {
    pub const Number = f64;
    pub const zero: Number = 0;

    pub fn parse(text: []const u8) ?Number {
        return std.fmt.parseFloat(f64, text) catch null;
    }

    pub fn format(alloc: std.mem.Allocator, v: Number) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{d}", .{v});
    }

    pub fn add(a: Number, b: Number) ?Number {
        return a + b;
    }
    pub fn sub(a: Number, b: Number) ?Number {
        return a - b;
    }
    pub fn mul(a: Number, b: Number) ?Number {
        return a * b;
    }
    pub fn div(a: Number, b: Number) ?Number {
        if (b == 0) return null;
        return a / b;
    }
    pub fn pow(alloc: std.mem.Allocator, a: Number, b: Number) ?Number {
        _ = alloc;
        const r = std.math.pow(f64, a, b);
        if (std.math.isNan(r) or std.math.isInf(r)) return null;
        return r;
    }
    pub fn neg(a: Number) Number {
        return -a;
    }
    pub fn abs(a: Number) Number {
        return @abs(a);
    }
    pub fn eql(a: Number, b: Number) bool {
        return a == b;
    }
    pub fn compare(a: Number, b: Number) ?std.math.Order {
        if (std.math.isNan(a) or std.math.isNan(b)) return null;
        return std.math.order(a, b);
    }
    pub fn floor(a: Number) Number {
        return @floor(a);
    }
    pub fn ceiling(a: Number) Number {
        return @ceil(a);
    }
    pub fn round(a: Number) Number {
        return @round(a);
    }
    pub fn sqrt(alloc: std.mem.Allocator, a: Number) ?Number {
        _ = alloc;
        if (std.math.isNan(a) or a < 0) return null;
        const r = @sqrt(a);
        if (std.math.isNan(r) or std.math.isInf(r)) return null;
        return r;
    }
    pub fn log(alloc: std.mem.Allocator, a: Number) ?Number {
        _ = alloc;
        if (std.math.isNan(a) or a <= 0) return null;
        const r = @log(a);
        if (std.math.isNan(r) or std.math.isInf(r)) return null;
        return r;
    }
    pub fn exp(alloc: std.mem.Allocator, a: Number) ?Number {
        _ = alloc;
        if (std.math.isNan(a)) return null;
        const r = @exp(a);
        if (std.math.isNan(r) or std.math.isInf(r)) return null;
        return r;
    }
    pub fn modulo(a: Number, b: Number) ?Number {
        if (b == 0) return null;
        const r = @rem(a, b); // trunc remainder, sign of the dividend
        // FEEL modulo: result takes the sign of the divisor.
        if (r != 0 and ((r < 0) != (b < 0))) return r + b;
        return r;
    }
    pub fn isInteger(v: Number) bool {
        return std.math.isFinite(v) and v == @floor(v);
    }
    pub fn toIndex(v: Number) ?usize {
        if (!isInteger(v)) return null;
        if (v < 1.0 or v > 1e9) return null;
        return @intFromFloat(v);
    }
    pub fn fromUsize(n: usize) Number {
        return @floatFromInt(n);
    }
    pub fn fromI64(n: i64) Number {
        return @floatFromInt(n);
    }
    pub fn fromF64(alloc: std.mem.Allocator, v: f64) ?Number {
        _ = alloc;
        if (!std.math.isFinite(v)) return null;
        return v;
    }
    pub fn toI64(v: Number) ?i64 {
        if (!std.math.isFinite(v)) return null;
        if (v != @floor(v)) return null;
        if (v < -9.2233720368547748e18 or v >= 9.2233720368547748e18) return null;
        return @intFromFloat(v);
    }
    pub fn roundScale(x: Number, mode: RoundMode, scale: i32) Number {
        const factor = std.math.pow(f64, 10, @floatFromInt(scale));
        const scaled = x * factor;
        if (!std.math.isFinite(scaled)) return x;
        const r: f64 = switch (mode) {
            .floor => @floor(scaled),
            .ceiling => @ceil(scaled),
            .half_even => blk: {
                const fl = @floor(scaled);
                const d = scaled - fl;
                const half: f64 = 0.5;
                break :blk if (d > half) fl + 1 else if (d < half) fl else (if (@mod(fl, 2) == 0) fl else fl + 1);
            },
            .up => if (scaled >= 0) @ceil(scaled) else @floor(scaled),
            .down => @trunc(scaled),
            .half_up => @round(scaled),
            .half_down => blk: {
                const t = @trunc(scaled);
                const d = @abs(scaled - t);
                const half: f64 = 0.5;
                break :blk if (d > half) (if (scaled >= 0) t + 1 else t - 1) else t;
            },
        };
        return r / factor;
    }
    pub fn toF64(v: Number) Number {
        return v;
    }
};

pub const DecImpl = struct {
    pub const Number = dec128.Decimal;
    pub const zero: Number = dec128.Decimal.zero;

    pub fn parse(text: []const u8) ?Number {
        return dec128.parse(text);
    }
    pub fn format(alloc: std.mem.Allocator, v: Number) ![]const u8 {
        return dec128.format(alloc, v);
    }
    pub fn add(a: Number, b: Number) ?Number {
        return dec128.add(a, b);
    }
    pub fn sub(a: Number, b: Number) ?Number {
        return dec128.sub(a, b);
    }
    pub fn mul(a: Number, b: Number) ?Number {
        return dec128.mul(a, b);
    }
    pub fn div(a: Number, b: Number) ?Number {
        return dec128.div(a, b);
    }
    pub fn pow(alloc: std.mem.Allocator, a: Number, b: Number) ?Number {
        return dec128.pow(alloc, a, b);
    }
    pub fn neg(a: Number) Number {
        return dec128.neg(a);
    }
    pub fn abs(a: Number) Number {
        return dec128.abs(a);
    }
    pub fn eql(a: Number, b: Number) bool {
        return dec128.eql(a, b);
    }
    pub fn compare(a: Number, b: Number) ?std.math.Order {
        return dec128.compare(a, b);
    }
    pub fn floor(a: Number) Number {
        return dec128.floor(a);
    }
    pub fn ceiling(a: Number) Number {
        return dec128.ceiling(a);
    }
    pub fn round(a: Number) Number {
        return dec128.round(a);
    }
    pub fn sqrt(alloc: std.mem.Allocator, a: Number) ?Number {
        return dec128.sqrt(alloc, a);
    }
    pub fn log(alloc: std.mem.Allocator, a: Number) ?Number {
        return dec128.log(alloc, a);
    }
    pub fn exp(alloc: std.mem.Allocator, a: Number) ?Number {
        return dec128.exp(alloc, a);
    }
    pub fn modulo(a: Number, b: Number) ?Number {
        return dec128.modulo(a, b);
    }
    pub fn isInteger(v: Number) bool {
        return dec128.isInteger(v);
    }
    pub fn toIndex(v: Number) ?usize {
        return dec128.toIndex(v);
    }
    pub fn fromUsize(n: usize) Number {
        return dec128.fromUsize(n);
    }
    pub fn fromI64(n: i64) Number {
        return dec128.fromParts(n, 0) orelse dec128.Decimal.zero;
    }
    pub fn fromF64(alloc: std.mem.Allocator, v: f64) ?Number {
        if (std.math.isNan(v) or std.math.isInf(v)) return null;
        const text = std.fmt.allocPrint(alloc, "{d}", .{v}) catch return null;
        return dec128.parse(text);
    }
    pub fn toI64(v: Number) ?i64 {
        if (!dec128.isInteger(v)) return null;
        if (v.exp < 0 or v.exp > 18) return null;
        var scaled: i256 = @as(i256, v.coef);
        var k: i32 = 0;
        while (k < v.exp) : (k += 1) scaled *= 10;
        if (scaled < std.math.minInt(i64) or scaled > std.math.maxInt(i64)) return null;
        return @intCast(scaled);
    }
    pub fn roundScale(x: Number, mode: RoundMode, scale: i32) Number {
        return dec128.roundScale(x, switch (mode) {
            .floor => .floor,
            .ceiling => .ceiling,
            .half_even => .half_even,
            .up => .up,
            .down => .down,
            .half_up => .half_up,
            .half_down => .half_down,
        }, scale);
    }
    pub fn toF64(v: Number) f64 {
        return dec128.toF64(v);
    }
};

pub const Impl = if (use_f64) F64Impl else DecImpl;
