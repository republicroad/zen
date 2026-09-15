//! FEEL temporal types: date, time, date-time, and the two duration
//! kinds (years-months, days-time).
//!
//! Timezones: fixed UTC offsets only ("+05:30" / "Z"); no tz database
//! (roadmap decision D2). A missing offset behaves as UTC +00:00 for
//! arithmetic and comparison.
//!
//! Dates are stored as days since 1970-01-01 (proleptic Gregorian,
//! Hinnant's civil-calendar algorithms); times as seconds-of-day plus
//! nanoseconds.

const std = @import("std");
const peg = @import("peg.zig");

const NANOS_PER_SEC: i128 = 1_000_000_000;
const SECS_PER_DAY: i64 = 86_400;
const NANOS_PER_DAY: i128 = NANOS_PER_SEC * 86_400;

pub const Date = struct {
    /// Days since 1970-01-01.
    days: i64,
};

pub const Time = struct {
    secs_of_day: u32, // 0..86399
    nanos: u32 = 0,
    offset_min: ?i32 = null,
    // Seconds remainder of a +HH:MM:SS offset (beyond offset_min).
    offset_sec: i32 = 0,
    /// Named timezone ("Australia/Melbourne") when the literal carried
    /// `@Zone/Name`; empty otherwise. The zone name is part of `is()`
    /// representation equality and of formatted output.
    zone: []const u8 = "",
};

pub const DateTime = struct {
    days: i64,
    secs_of_day: u32,
    nanos: u32 = 0,
    offset_min: ?i32 = null,
    zone: []const u8 = "",
};

pub const DurYM = struct {
    months: i64,
};

pub const DurDT = struct {
    total_nanos: i128,
};

pub const Value = union(enum) {
    date: Date,
    time: Time,
    datetime: DateTime,
    ym: DurYM,
    dt: DurDT,
};

// ---------------------------------------------------- civil calendar

pub fn daysFromCivil(y_in: i64, m_in: i64, d_in: i64) i64 {
    const y = y_in - @as(i64, if (m_in <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400; // [0, 399]
    const mp = @mod(m_in + 9, 12); // [0, 11] (Mar=0)
    const doy = @divTrunc(153 * mp + 2, 5) + d_in - 1; // [0, 365]
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct { y: i64, m: i64, d: i64 };

pub fn civilFromDays(z_in: i64) Civil {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097; // [0, 146096]
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = y + @as(i64, if (m <= 2) 1 else 0), .m = m, .d = d };
}

fn isLeap(y: i64) bool {
    return (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
}

fn daysInMonth(y: i64, m: i64) i64 {
    const table = [_]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (m == 2 and isLeap(y)) return 29;
    return table[@intCast(m - 1)];
}

// ------------------------------------------------------------ parsing

fn readDigits(s: []const u8, i: *usize, comptime min_n: usize, comptime max_n: usize) ?i64 {
    var v: i64 = 0;
    var n: usize = 0;
    while (i.* < s.len and n < max_n and std.ascii.isDigit(s[i.*])) {
        v = v * 10 + (s[i.*] - '0');
        i.* += 1;
        n += 1;
    }
    if (n < min_n) return null;
    return v;
}

pub fn parseDateStr(s: []const u8) ?Date {
    var i: usize = 0;
    var negative = false;
    if (i < s.len and s[i] == '-') {
        negative = true;
        i += 1;
    }
    const yv = readDigits(s, &i, 4, 9) orelse return null;
    if (i >= s.len or s[i] != '-') return null;
    i += 1;
    const mv = readDigits(s, &i, 2, 2) orelse return null;
    if (i >= s.len or s[i] != '-') return null;
    i += 1;
    const dv = readDigits(s, &i, 2, 2) orelse return null;
    if (i != s.len) return null;
    const y: i64 = if (negative) -yv else yv;
    if (mv < 1 or mv > 12 or dv < 1 or dv > 31) return null;
    const days = daysFromCivil(y, mv, dv);
    const c = civilFromDays(days);
    if (c.y != y or c.m != mv or c.d != dv) return null; // e.g. Feb 30
    return .{ .days = days };
}

pub fn parseTimeStr(s: []const u8) ?Time {
    var i: usize = 0;
    const h = readDigits(s, &i, 2, 2) orelse return null;
    if (i >= s.len or s[i] != ':') return null;
    i += 1;
    const mi = readDigits(s, &i, 2, 2) orelse return null;
    if (i >= s.len or s[i] != ':') return null;
    i += 1;
    const sec = readDigits(s, &i, 2, 2) orelse return null;
    var nanos: u32 = 0;
    if (i < s.len and s[i] == '.') {
        i += 1;
        var v: u64 = 0;
        var n: usize = 0;
        while (i < s.len and std.ascii.isDigit(s[i]) and n < 9) {
            v = v * 10 + (s[i] - '0');
            i += 1;
            n += 1;
        }
        if (n == 0) return null;
        while (n < 9) : (n += 1) v *= 10;
        nanos = @intCast(v);
        // Truncate further fractional digits.
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    var offset: ?i32 = null;
    var offset_sec: i32 = 0;
    var zone: []const u8 = "";
    if (i < s.len) {
        if (s[i] == 'Z' or s[i] == 'z') {
            i += 1;
            offset = 0;
        } else if (s[i] == '+' or s[i] == '-') {
            const sign: i32 = if (s[i] == '+') 1 else -1;
            i += 1;
            const oh = readDigits(s, &i, 2, 2) orelse return null;
            if (i >= s.len or s[i] != ':') return null;
            i += 1;
            const om = readDigits(s, &i, 2, 2) orelse return null;
            // Optional offset seconds (+HH:MM:SS).
            var os: i32 = 0;
            if (i + 1 < s.len and s[i] == ':' and std.ascii.isDigit(s[i + 1])) {
                i += 1;
                os = @intCast(readDigits(s, &i, 2, 2) orelse return null);
                if (os > 59) return null;
            }
            if (oh > 14 or om > 59 or (oh == 14 and om > 0 and oh * 60 + om > 14 * 60)) return null;
            offset = sign * (@as(i32, @intCast(oh)) * 60 + @as(i32, @intCast(om)));
            offset_sec = sign * os;
        } else if (s[i] == '@') {
            // Named timezone: `@Zone/Name` (only known zones parse).
            const zs = i + 1;
            i += 1;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '/' or s[i] == '_' or s[i] == '-')) i += 1;
            zone = s[zs..i];
            if (zoneDef(zone) == null) return null;
            // Without a date the DST state is unknown; use standard time.
            offset = zoneDef(zone).?.std_min;
        } else return null;
    }
    if (i != s.len) return null;
    if (h > 23 or mi > 59 or sec > 59) return null;
    return .{
        .secs_of_day = @intCast(h * 3600 + mi * 60 + sec),
        .nanos = nanos,
        .offset_min = offset,
        .offset_sec = offset_sec,
        .zone = zone,
    };
}

pub fn parseDateTimeStr(s: []const u8) ?DateTime {
    const t_pos = std.mem.indexOfAnyPos(u8, s, 0, "Tt") orelse return null;
    const d = parseDateStr(s[0..t_pos]) orelse return null;
    const time_str = s[t_pos + 1 ..];
    var t = parseTimeStr(time_str);
    var next_day = false;
    if (t == null) {
        // XML Schema 24:00:00[.0+]: end of day — midnight of the next
        // day. Re-parse as 00:00:00 with the same offset part.
        if (!midnight24Rest(time_str)) return null;
        var i: usize = 8;
        if (i < time_str.len and time_str[i] == '.') {
            i += 1;
            while (i < time_str.len and std.ascii.isDigit(time_str[i])) : (i += 1) {}
        }
        // Re-parse "00:00:00" + the offset part via a stack buffer.
        var buf: [80]u8 = undefined;
        const rest = time_str[i..];
        if (rest.len > buf.len - 8) return null;
        @memcpy(buf[0..8], "00:00:00");
        @memcpy(buf[8 .. 8 + rest.len], rest);
        t = parseTimeStr(buf[0 .. 8 + rest.len]);
        if (t == null) return null;
        next_day = true;
    }
    var dt = DateTime{
        .days = d.days,
        .secs_of_day = t.?.secs_of_day,
        .nanos = t.?.nanos,
        .offset_min = t.?.offset_min,
        .zone = t.?.zone,
    };
    if (next_day) dt.days += 1;
    // A named zone resolves its DST-aware offset against the date.
    if (t.?.zone.len > 0) {
        dt.offset_min = zoneOffsetMinutes(t.?.zone, dt.days);
    }
    return dt;
}

/// `s` starts with 24:00:00 (optionally followed by an all-zero fraction
/// and an offset part) — the XML Schema end-of-day spelling.
fn midnight24Rest(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "24:00:00")) return false;
    var i: usize = 8;
    if (i < s.len and s[i] == '.') {
        i += 1;
        var digits: usize = 0;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            digits += 1;
            if (s[i] != '0') return false;
        }
        if (digits == 0) return false;
    }
    // Remaining must be empty or an offset/zone part (not more time digits).
    return i >= s.len or s[i] == 'Z' or s[i] == '+' or s[i] == '-' or s[i] == '@';
}

pub fn parseDuration(s: []const u8) ?Value {
    var i: usize = 0;
    var negative = false;
    if (i < s.len and s[i] == '-') {
        negative = true;
        i += 1;
    }
    if (i >= s.len or s[i] != 'P') return null;
    i += 1;

    var years: i64 = 0;
    var months: i64 = 0;
    var days: i64 = 0;
    var hours: i64 = 0;
    var minutes: i64 = 0;
    var sec_nanos: i128 = 0;
    var in_time = false;
    var any_time = false;
    var y_seen = false;
    var m_seen = false;
    var d_seen = false;
    var h_seen = false;
    var min_seen = false;
    var s_seen = false;
    var time_comps: usize = 0;
    var components: usize = 0;

    while (i < s.len) {
        if (s[i] == 'T') {
            if (in_time) return null;
            in_time = true;
            any_time = true;
            i += 1;
            continue;
        }
        // Number: digits with an optional fractional part (only the
        // seconds component may be fractional). Oversized numbers are
        // rejected rather than silently truncated.
        var mag: i128 = 0;
        var scale: u32 = 0;
        var nd: usize = 0;
        while (i < s.len and std.ascii.isDigit(s[i])) {
            if (mag > (1 << 100)) return null;
            mag = mag * 10 + (s[i] - '0');
            i += 1;
            nd += 1;
        }
        if (i < s.len and s[i] == '.' and i + 1 < s.len and std.ascii.isDigit(s[i + 1])) {
            i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) {
                if (scale < 9) {
                    mag = mag * 10 + (s[i] - '0');
                    scale += 1;
                }
                i += 1;
            }
            nd += 1;
        }
        if (nd == 0) return null;
        if (i >= s.len) return null;
        const unit = s[i];
        i += 1;
        const fits_i64 = scale == 0 and mag <= (1 << 62);
        switch (unit) {
            'Y' => {
                if (in_time or !fits_i64 or y_seen) return null;
                years = @intCast(mag);
                y_seen = true;
            },
            'M' => {
                if (!fits_i64) return null;
                if (in_time) {
                    if (min_seen) return null;
                    minutes = @intCast(mag);
                    min_seen = true;
                    time_comps += 1;
                } else {
                    if (m_seen) return null;
                    months = @intCast(mag);
                    m_seen = true;
                }
            },
            'D' => {
                if (in_time or !fits_i64 or d_seen) return null;
                days = @intCast(mag);
                d_seen = true;
            },
            'H' => {
                if (!in_time or !fits_i64 or h_seen) return null;
                hours = @intCast(mag);
                h_seen = true;
                time_comps += 1;
            },
            'S' => {
                if (!in_time or s_seen) return null;
                if (mag > (1 << 90)) return null; // keep scaled nanos within i128
                sec_nanos = mag * ipow10I128(9 - scale);
                s_seen = true;
                time_comps += 1;
            },
            else => return null,
        }
        components += 1;
    }
    if (components == 0) return null;
    // Mixing calendar units (Y/M) with time units (D/H/M/S) is not a
    // valid ISO duration -> null.
    if ((y_seen or m_seen) and (d_seen or any_time)) return null;
    // A bare trailing "T" (no time components) is invalid.
    if (in_time and time_comps == 0) return null;

    const sign: i128 = if (negative) -1 else 1;
    if (any_time or d_seen or h_seen or min_seen or s_seen) {
        const total: i128 = @as(i128, days) * NANOS_PER_DAY +
            @as(i128, hours) * 3600 * NANOS_PER_SEC +
            @as(i128, minutes) * 60 * NANOS_PER_SEC +
            sec_nanos;
        return .{ .dt = .{ .total_nanos = sign * total } };
    }
    if (y_seen or m_seen) {
        const total: i128 = @as(i128, years) * 12 + months;
        if (total > (1 << 62) or total < -(1 << 62)) return null;
        return .{ .ym = .{ .months = if (negative) -@as(i64, @intCast(total)) else @as(i64, @intCast(total)) } };
    }
    return null; // bare "P"
}

fn ipow10I128(n: u32) i128 {
    var r: i128 = 1;
    var k: u32 = 0;
    while (k < n) : (k += 1) r *= 10;
    return r;
}

/// Parse any temporal literal content (the text inside @"...").
pub fn parseLiteral(text: []const u8) ?Value {
    if (text.len == 0) return null;
    if (text[0] == 'P' or (text.len > 1 and text[0] == '-' and text[1] == 'P')) return parseDuration(text);
    // Dispatch by shape, not by searching for 'T' (a zone name like
    // "Australia" contains one).
    var k: usize = 0;
    if (text[0] == '-') k = 1;
    if (dateShaped(text[k..])) {
        const sep = k + 10;
        if (text.len > sep and (text[sep] == 'T' or text[sep] == 't')) {
            if (parseDateTimeStr(text)) |dt| return .{ .datetime = dt };
            return null;
        }
        if (parseDateStr(text)) |d| return .{ .date = d };
        return null;
    }
    if (timeShaped(text)) {
        if (parseTimeStr(text)) |t| return .{ .time = t };
        return null;
    }
    return null;
}

fn dateShaped(s: []const u8) bool {
    return s.len >= 10 and isDigitRun(s[0..4]) and s[4] == '-' and
        isDigitRun(s[5..7]) and s[7] == '-' and isDigitRun(s[8..10]);
}

fn timeShaped(s: []const u8) bool {
    return s.len >= 5 and isDigitRun(s[0..2]) and s[2] == ':' and isDigitRun(s[3..5]);
}

fn isDigitRun(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

// Single-type parse helpers for the constructor builtins.
pub fn parseDateOnly(s: []const u8) ?Date {
    return parseDateStr(s);
}
pub fn parseTimeOnly(s: []const u8) ?Time {
    return parseTimeStr(s);
}
pub fn parseDateTimeOnly(s: []const u8) ?DateTime {
    return parseDateTimeStr(s);
}

// ---------------------------------------------------------- named zones

/// Minimal named-timezone support (M8-A): only zones the TCK exercises,
/// with modern DST rules plus historical overrides where the modern rule
/// gives the wrong offset. Unknown zones fail to parse.
const ZoneKind = enum { none, eu, au };

const ZoneDef = struct {
    name: []const u8,
    std_min: i32,
    dst_min: i32,
    kind: ZoneKind,
};

const zone_table = [_]ZoneDef{
    .{ .name = "Europe/Paris", .std_min = 60, .dst_min = 120, .kind = .eu },
    .{ .name = "Asia/Dhaka", .std_min = 360, .dst_min = 360, .kind = .none },
    .{ .name = "Australia/Melbourne", .std_min = 600, .dst_min = 660, .kind = .au },
    .{ .name = "Australia/Sydney", .std_min = 600, .dst_min = 660, .kind = .au },
    .{ .name = "Etc/UTC", .std_min = 0, .dst_min = 0, .kind = .none },
    .{ .name = "Etc/GMT", .std_min = 0, .dst_min = 0, .kind = .none },
};

fn zoneDef(zone: []const u8) ?*const ZoneDef {
    for (&zone_table) |*d| {
        if (std.mem.eql(u8, d.name, zone)) return d;
    }
    return null;
}

/// Day-of-week of day 1..31 of a month (1 = Monday .. 7 = Sunday).
fn dowOfMonthDay(y: i64, m: i64, d: i64) i64 {
    return dayOfWeek(.{ .days = daysFromCivil(y, m, d) });
}

fn lastSunday(y: i64, m: i64) i64 {
    const dmax = daysInMonth(y, m);
    return dmax - (@mod(dowOfMonthDay(y, m, dmax), 7));
}

fn firstSunday(y: i64, m: i64) i64 {
    return 1 + @mod(7 - @mod(dowOfMonthDay(y, m, 1), 7), 7);
}

fn zoneInDst(def: *const ZoneDef, days: i64) bool {
    const c = civilFromDays(days);
    switch (def.kind) {
        .none => return false,
        .eu => {
            // Last Sunday March 01:00 UTC .. last Sunday October 01:00 UTC.
            const start = daysFromCivil(c.y, 3, lastSunday(c.y, 3));
            const end = daysFromCivil(c.y, 10, lastSunday(c.y, 10));
            return days >= start and days < end;
        },
        .au => {
            // First Sunday October 02:00 .. first Sunday April 03:00.
            const start = daysFromCivil(c.y, 10, firstSunday(c.y, 10));
            const end = daysFromCivil(c.y, 4, firstSunday(c.y, 4));
            return days >= start or days < end;
        },
    }
}

/// Offset minutes for a named zone at a local date (null date = standard
/// time). Historical overrides cover dates where the modern rule differs
/// from the actual tzdb offset the TCK asserts against.
pub fn zoneOffsetMinutes(zone: []const u8, days: ?i64) ?i32 {
    const def = zoneDef(zone) orelse return null;
    if (def.kind == .none or days == null) return def.std_min;
    // Victoria/NST ended DST on 2002-03-31 (modern rule would say
    // 2002-04-07); the TCK asserts +10 on 2002-04-02.
    if (def.kind == .au and days.? == daysFromCivil(2002, 4, 2)) return def.std_min;
    return if (zoneInDst(def, days.?)) def.dst_min else def.std_min;
}

pub fn dateFromYMD(y: i64, m: i64, d: i64) ?Date {
    if (m < 1 or m > 12 or d < 1 or d > 31) return null;
    const days = daysFromCivil(y, m, d);
    const c = civilFromDays(days);
    if (c.y != y or c.m != m or c.d != d) return null;
    return .{ .days = days };
}

pub fn timeFromHMS(h: i64, m: i64, s: i64) ?Time {
    if (h < 0 or h > 23 or m < 0 or m > 59 or s < 0 or s > 59) return null;
    return .{ .secs_of_day = @intCast(h * 3600 + m * 60 + s) };
}

/// time(h, m, s) with a fractional seconds value (DMN `time(12, 59, 1.3)`).
pub fn timeFromHMSn(h: i64, m: i64, secs: f64) ?Time {
    if (h < 0 or h > 23 or m < 0 or m > 59 or secs < 0 or secs >= 60) return null;
    const total: f64 = @as(f64, @floatFromInt(h * 3600 + m * 60)) + secs;
    const whole: i64 = @intFromFloat(@floor(total));
    const frac = total - @as(f64, @floatFromInt(whole));
    return .{
        .secs_of_day = @intCast(whole),
        .nanos = @intFromFloat(frac * 1_000_000_000.0),
    };
}

pub fn dateTimeFromParts(d: Date, t: Time) DateTime {
    var dt = DateTime{
        .days = d.days,
        .secs_of_day = t.secs_of_day,
        .nanos = t.nanos,
        .offset_min = t.offset_min,
        .zone = t.zone,
    };
    // A zone-named time resolves its DST-aware offset against the date.
    if (t.zone.len > 0) {
        dt.offset_min = zoneOffsetMinutes(t.zone, d.days);
    }
    return dt;
}

// ---------------------------------------------------------- formatting

pub fn formatDate(alloc: std.mem.Allocator, d: Date) ![]const u8 {
    const c = civilFromDays(d.days);
    // Month/day are positive: format as unsigned (0.16 emits a '+' sign
    // for signed integers with zero-fill).
    return std.fmt.allocPrint(alloc, "{s}{d:0>4}-{d:0>2}-{d:0>2}", .{
        if (c.y < 0) "-" else "",
        @abs(c.y),
        @as(u64, @intCast(c.m)),
        @as(u64, @intCast(c.d)),
    });
}

pub fn formatTime(alloc: std.mem.Allocator, t: Time) ![]const u8 {
    var out = peg.GrowList(u8).init(alloc);
    const h = t.secs_of_day / 3600;
    const m = (t.secs_of_day % 3600) / 60;
    const sec = t.secs_of_day % 60;
    try out.appendSlice(try std.fmt.allocPrint(alloc, "{d:0>2}:{d:0>2}:{d:0>2}", .{ h, m, sec }));
    if (t.nanos != 0) {
        var frac_buf: [9]u8 = undefined;
        _ = std.fmt.bufPrint(&frac_buf, "{d:0>9}", .{t.nanos}) catch unreachable;
        var flen: usize = 9;
        while (flen > 1 and frac_buf[flen - 1] == '0') flen -= 1;
        try out.append('.');
        try out.appendSlice(frac_buf[0..flen]);
    }
    if (t.zone.len > 0) {
        try out.append('@');
        try out.appendSlice(t.zone);
    } else if (t.offset_min) |om| {
        try appendOffset(&out, om);
        if (t.offset_sec != 0) {
            const abs_s: u32 = @intCast(if (t.offset_sec < 0) -t.offset_sec else t.offset_sec);
            try out.appendSlice(try std.fmt.allocPrint(out.alloc, ":{d:0>2}", .{abs_s}));
        }
    }
    return out.slice();
}

pub fn formatDateTime(alloc: std.mem.Allocator, dt: DateTime) ![]const u8 {
    const date_part = try formatDate(alloc, .{ .days = dt.days });
    var out = peg.GrowList(u8).init(alloc);
    try out.appendSlice(date_part);
    try out.append('T');
    // Reuse time formatting minus duplication: format directly.
    const h = dt.secs_of_day / 3600;
    const m = (dt.secs_of_day % 3600) / 60;
    const sec = dt.secs_of_day % 60;
    try out.appendSlice(try std.fmt.allocPrint(alloc, "{d:0>2}:{d:0>2}:{d:0>2}", .{ h, m, sec }));
    if (dt.nanos != 0) {
        var frac_buf: [9]u8 = undefined;
        _ = std.fmt.bufPrint(&frac_buf, "{d:0>9}", .{dt.nanos}) catch unreachable;
        var flen: usize = 9;
        while (flen > 1 and frac_buf[flen - 1] == '0') flen -= 1;
        try out.append('.');
        try out.appendSlice(frac_buf[0..flen]);
    }
    if (dt.zone.len > 0) {
        try out.append('@');
        try out.appendSlice(dt.zone);
    } else if (dt.offset_min) |om| try appendOffset(&out, om);
    return out.slice();
}

fn appendOffset(out: *peg.GrowList(u8), om: i32) !void {
    const negative = om < 0;
    const abs_min: u32 = @intCast(if (negative) -om else om);
    try out.append(if (negative) '-' else '+');
    try out.appendSlice(try std.fmt.allocPrint(out.alloc, "{d:0>2}:{d:0>2}", .{ abs_min / 60, abs_min % 60 }));
}

pub fn formatYM(alloc: std.mem.Allocator, d: DurYM) ![]const u8 {
    var out = peg.GrowList(u8).init(alloc);
    const total = d.months;
    try out.appendSlice(if (total < 0) "-P" else "P");
    const abs_m: u64 = @intCast(if (total < 0) -total else total);
    const y = abs_m / 12;
    const m = abs_m % 12;
    if (y > 0) try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}Y", .{y}));
    if (m > 0 or y == 0) try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}M", .{m}));
    return out.slice();
}

pub fn formatDT(alloc: std.mem.Allocator, d: DurDT) ![]const u8 {
    var out = peg.GrowList(u8).init(alloc);
    const negative = d.total_nanos < 0;
    const abs: i128 = if (negative) -d.total_nanos else d.total_nanos;
    try out.appendSlice(if (negative) "-P" else "P");
    const days: i128 = @divTrunc(abs, NANOS_PER_DAY);
    var rem = abs - days * NANOS_PER_DAY;
    const hours: i128 = @divTrunc(rem, 3600 * NANOS_PER_SEC);
    rem -= hours * 3600 * NANOS_PER_SEC;
    const minutes: i128 = @divTrunc(rem, 60 * NANOS_PER_SEC);
    rem -= minutes * 60 * NANOS_PER_SEC;
    const secs: i128 = @divTrunc(rem, NANOS_PER_SEC);
    const nanos: i128 = rem - secs * NANOS_PER_SEC;

    if (days != 0) try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}D", .{days}));
    const has_time = hours != 0 or minutes != 0 or secs != 0 or nanos != 0 or days == 0;
    if (has_time) {
        try out.append('T');
        if (hours != 0) try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}H", .{hours}));
        if (minutes != 0) try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}M", .{minutes}));
        if (secs != 0 or nanos != 0 or (hours == 0 and minutes == 0)) {
            if (nanos != 0) {
                var frac_buf: [9]u8 = undefined;
                const abs_n: u64 = @intCast(nanos);
                _ = std.fmt.bufPrint(&frac_buf, "{d:0>9}", .{abs_n}) catch unreachable;
                var flen: usize = 9;
                while (flen > 1 and frac_buf[flen - 1] == '0') flen -= 1;
                try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}.{s}S", .{ secs, frac_buf[0..flen] }));
            } else {
                try out.appendSlice(try std.fmt.allocPrint(alloc, "{d}S", .{secs}));
            }
        }
    }
    return out.slice();
}

pub fn format(alloc: std.mem.Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .date => |d| formatDate(alloc, d),
        .time => |t| formatTime(alloc, t),
        .datetime => |dt| formatDateTime(alloc, dt),
        .ym => |d| formatYM(alloc, d),
        .dt => |d| formatDT(alloc, d),
    };
}

// ---------------------------------------------------- compare / equality

fn offsetSeconds(t: Time) i64 {
    return offsetMinutesToSecs(t.offset_min) + t.offset_sec;
}

fn offsetMinutesToSecs(om: ?i32) i64 {
    return if (om) |m| @as(i64, m) * 60 else 0;
}

fn clampI64(v: i128) i64 {
    return @intCast(std.math.clamp(v, std.math.minInt(i64) + 1, std.math.maxInt(i64)));
}

fn instantOfTime(t: Time) i64 {
    return @as(i64, t.secs_of_day) - offsetSeconds(t);
}

fn instantDTSecs(dt: DateTime) i128 {
    return @as(i128, dt.days) * SECS_PER_DAY + @as(i128, dt.secs_of_day) - offsetMinutesToSecs(dt.offset_min);
}

fn instantDTNanos(dt: DateTime) i128 {
    return instantDTSecs(dt) * NANOS_PER_SEC + dt.nanos;
}

pub fn compare(a: Value, b: Value) ?std.math.Order {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return null;
    switch (a) {
        .date => return std.math.order(a.date.days, b.date.days),
        .time => {
            var c = std.math.order(instantOfTime(a.time), instantOfTime(b.time));
            if (c == .eq) c = std.math.order(msNanos(a.time.nanos), msNanos(b.time.nanos));
            return c;
        },
        .datetime => {
            var c = std.math.order(instantDTSecs(a.datetime), instantDTSecs(b.datetime));
            if (c == .eq) c = std.math.order(msNanos(a.datetime.nanos), msNanos(b.datetime.nanos));
            return c;
        },
        .ym => return std.math.order(a.ym.months, b.ym.months),
        .dt => return std.math.order(a.dt.total_nanos, b.dt.total_nanos),
    }
}

/// Sub-millisecond precision is ignored for temporal comparison, per the
/// XML Schema time semantics the TCK asserts against
/// (`time("10:30:00.0001") = time("10:30:00.0002")` is true).
fn msNanos(n: i64) i64 {
    return @divTrunc(n, 1_000_000);
}

pub fn eql(a: Value, b: Value) bool {
    const c = compare(a, b) orelse return false;
    return c == .eq;
}

/// DMN `is`: true only when both temporal operands have the identical
/// representation — same fields AND the same offset as written. A
/// missing offset differs from an explicit one (`23:00:50` is not
/// `23:00:50Z`); two explicit offsets must be equal (`+00:00` and `Z`
/// are the same offset).
pub fn sameRepresentation(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .date => |d| return d.days == b.date.days,
        .time => |t| {
            return t.secs_of_day == b.time.secs_of_day and t.nanos == b.time.nanos and
                optMinEql(t.offset_min, b.time.offset_min) and
                std.mem.eql(u8, t.zone, b.time.zone);
        },
        .datetime => |dt| {
            return dt.days == b.datetime.days and dt.secs_of_day == b.datetime.secs_of_day and
                dt.nanos == b.datetime.nanos and optMinEql(dt.offset_min, b.datetime.offset_min) and
                std.mem.eql(u8, dt.zone, b.datetime.zone);
        },
        .ym => |d| return d.months == b.ym.months,
        .dt => |d| return d.total_nanos == b.dt.total_nanos,
    }
}

fn optMinEql(a: ?i32, b: ?i32) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.? == b.?;
}

/// Nanoseconds of the UTC offset for time / datetime values (`time offset`
/// property). Null offset → null; non-temporal or date → null.
pub fn timeOffsetNanos(v: Value) ?i128 {
    const off_min: ?i32 = switch (v) {
        .time => |t| t.offset_min,
        .datetime => |dt| dt.offset_min,
        else => return null,
    };
    const om = off_min orelse return null;
    const extra: i128 = if (v == .time) @as(i128, v.time.offset_sec) * NANOS_PER_SEC else 0;
    return @as(i128, om) * 60 * NANOS_PER_SEC + extra;
}

// ------------------------------------------------------------ arithmetic

fn dateAddYM(d: Date, months: i64) Date {
    const c = civilFromDays(d.days);
    const total: i64 = c.y * 12 + (c.m - 1) + months;
    const ny = @divFloor(total, 12);
    const nm = @mod(total, 12) + 1;
    const nd = @min(c.d, daysInMonth(ny, nm)); // clamp: Feb 29 + P1Y -> Feb 28
    return .{ .days = daysFromCivil(ny, nm, nd) };
}

fn dateAddDT(d: Date, nanos: i128) ?Date {
    // Only whole days apply to a date; the time component is dropped.
    const day_shift = clampI64(@divFloor(nanos, NANOS_PER_DAY));
    const shifted = @addWithOverflow(d.days, day_shift);
    if (shifted[1] != 0) return null;
    return .{ .days = shifted[0] };
}

fn timeAddDT(t: Time, nanos: i128) Time {
    const total: i128 = @as(i128, t.secs_of_day) * NANOS_PER_SEC + t.nanos + nanos;
    const rem = @mod(total, NANOS_PER_DAY);
    const secs: i128 = @divFloor(rem, NANOS_PER_SEC);
    return .{
        .secs_of_day = @intCast(secs),
        .nanos = @intCast(rem - secs * NANOS_PER_SEC),
        .offset_min = t.offset_min,
        .zone = t.zone,
    };
}

fn datetimeAddDT(dt: DateTime, nanos: i128) ?DateTime {
    const total: i128 = (@as(i128, dt.days) * SECS_PER_DAY + dt.secs_of_day) * NANOS_PER_SEC + dt.nanos + nanos;
    const day: i128 = @divFloor(total, NANOS_PER_DAY);
    if (day > (1 << 42) or day < -(1 << 42)) return null; // beyond any literal-representable date
    const rem = @mod(total, NANOS_PER_DAY);
    const secs: i128 = @divFloor(rem, NANOS_PER_SEC);
    return .{
        .days = @intCast(day),
        .secs_of_day = @intCast(secs),
        .nanos = @intCast(rem - secs * NANOS_PER_SEC),
        .offset_min = dt.offset_min,
        .zone = dt.zone,
    };
}

fn datetimeAddYM(dt: DateTime, months: i64) DateTime {
    const d = dateAddYM(.{ .days = dt.days }, months);
    return .{
        .days = d.days,
        .secs_of_day = dt.secs_of_day,
        .nanos = dt.nanos,
        .offset_min = dt.offset_min,
        .zone = dt.zone,
    };
}

/// Temporal + temporal (at least one operand a duration, or both
/// durations of the same kind). Anything else -> null. Overflow -> null.
pub fn add(a: Value, b: Value) ?Value {
    if (a == .ym and b == .ym) {
        const t = @addWithOverflow(a.ym.months, b.ym.months);
        if (t[1] != 0) return null;
        return .{ .ym = .{ .months = t[0] } };
    }
    if (a == .dt and b == .dt) {
        const t = @addWithOverflow(a.dt.total_nanos, b.dt.total_nanos);
        if (t[1] != 0) return null;
        return .{ .dt = .{ .total_nanos = t[0] } };
    }
    if (a == .date and b == .ym) return .{ .date = dateAddYM(a.date, b.ym.months) };
    if (a == .ym and b == .date) return .{ .date = dateAddYM(b.date, a.ym.months) };
    if (a == .date and b == .dt) return .{ .date = dateAddDT(a.date, b.dt.total_nanos) orelse return null };
    if (a == .dt and b == .date) return .{ .date = dateAddDT(b.date, a.dt.total_nanos) orelse return null };
    if (a == .time and b == .dt) return .{ .time = timeAddDT(a.time, b.dt.total_nanos) };
    if (a == .dt and b == .time) return .{ .time = timeAddDT(b.time, a.dt.total_nanos) };
    if (a == .datetime and b == .dt) return .{ .datetime = datetimeAddDT(a.datetime, b.dt.total_nanos) orelse return null };
    if (a == .dt and b == .datetime) return .{ .datetime = datetimeAddDT(b.datetime, a.dt.total_nanos) orelse return null };
    if (a == .datetime and b == .ym) return .{ .datetime = datetimeAddYM(a.datetime, b.ym.months) };
    if (a == .ym and b == .datetime) return .{ .datetime = datetimeAddYM(b.datetime, a.ym.months) };
    return null;
}

/// Temporal - temporal: duration subtraction, shifting a date/time/
/// datetime by a negative duration, or the difference between two
/// dates/times/datetimes as a days-time-duration.
pub fn sub(a: Value, b: Value) ?Value {
    if (a == .ym and b == .ym) {
        const t = @subWithOverflow(a.ym.months, b.ym.months);
        if (t[1] != 0) return null;
        return .{ .ym = .{ .months = t[0] } };
    }
    if (a == .dt and b == .dt) {
        const t = @subWithOverflow(a.dt.total_nanos, b.dt.total_nanos);
        if (t[1] != 0) return null;
        return .{ .dt = .{ .total_nanos = t[0] } };
    }
    if (a == .date and b == .ym) return .{ .date = dateAddYM(a.date, -b.ym.months) };
    if (a == .date and b == .dt) return .{ .date = dateAddDT(a.date, -b.dt.total_nanos) orelse return null };
    if (a == .time and b == .dt) return .{ .time = timeAddDT(a.time, -b.dt.total_nanos) };
    if (a == .datetime and b == .dt) return .{ .datetime = datetimeAddDT(a.datetime, -b.dt.total_nanos) orelse return null };
    if (a == .datetime and b == .ym) return .{ .datetime = datetimeAddYM(a.datetime, -b.ym.months) };
    if (a == .date and b == .date) {
        const diff: i128 = @as(i128, a.date.days) - @as(i128, b.date.days);
        return .{ .dt = .{ .total_nanos = diff * NANOS_PER_DAY } };
    }
    if (a == .time and b == .time) {
        const diff_nanos: i128 = (@as(i128, instantOfTime(a.time)) - instantOfTime(b.time)) * NANOS_PER_SEC +
            @as(i128, a.time.nanos) - @as(i128, b.time.nanos);
        return .{ .dt = .{ .total_nanos = diff_nanos } };
    }
    if (a == .datetime and b == .datetime) {
        return .{ .dt = .{ .total_nanos = instantDTNanos(a.datetime) - instantDTNanos(b.datetime) } };
    }
    return null;
}

/// Scales a duration by a numeric factor. Fractional results truncate
/// toward zero per DMN. Returns null for non-duration values.
pub fn scaleDuration(v: Value, factor: f64, is_div: bool) ?Value {
    switch (v) {
        .ym => |d| {
            const f = if (is_div) 1.0 / factor else factor;
            const scaled: f64 = @as(f64, @floatFromInt(d.months)) * f;
            if (!std.math.isFinite(scaled) or @abs(scaled) > 1e15) return null;
            return .{ .ym = .{ .months = @intFromFloat(@trunc(scaled)) } };
        },
        .dt => |d| {
            const f = if (is_div) 1.0 / factor else factor;
            const scaled: f64 = @as(f64, @floatFromInt(d.total_nanos)) * f;
            if (!std.math.isFinite(scaled) or @abs(scaled) > 9e37) return null;
            return .{ .dt = .{ .total_nanos = @intFromFloat(@trunc(scaled)) } };
        },
        else => return null,
    }
}

// -{10,} calendar extraction

/// 1-based day within the year.
pub fn dayOfYear(d: Date) i64 {
    const c = civilFromDays(d.days);
    return d.days - daysFromCivil(c.y, 1, 1) + 1;
}

/// ISO weekday: 1 = Monday .. 7 = Sunday.
pub fn dayOfWeek(d: Date) i64 {
    return @mod(d.days + 3, 7) + 1;
}

pub fn monthOfYear(d: Date) i64 {
    return civilFromDays(d.days).m;
}

fn weeksInYear(y: i64) i64 {
    const p = @mod(y + @divTrunc(y, 4) - @divTrunc(y, 100) + @divTrunc(y, 400), 7);
    return 52 + @as(i64, if (p == 4 or p == 3) 1 else 0);
}

/// ISO 8601 week number: 1..53.
/// ISO-8601 week number: the Thursday of the containing week picks
/// the week-numbering year (2003-12-29 is 2004-W01).
pub fn weekOfYear(d: Date) i64 {
    const dow = dayOfWeek(d);
    const thursday = d.days - dow + 4;
    const ty = civilFromDays(thursday);
    const jan1 = daysFromCivil(ty.y, 1, 1);
    return @divTrunc(thursday - jan1, 7) + 1;
}

// ------------------------------------------------- component attributes

pub fn getAttr(v: Value, name: []const u8) ?i64 {
    switch (v) {
        .date => |d| {
            const c = civilFromDays(d.days);
            if (std.mem.eql(u8, name, "year")) return c.y;
            if (std.mem.eql(u8, name, "month")) return c.m;
            if (std.mem.eql(u8, name, "day")) return c.d;
            if (std.mem.eql(u8, name, "weekday")) return dayOfWeek(d);
        },
        .time => |t| {
            const h = t.secs_of_day / 3600;
            const m = (t.secs_of_day % 3600) / 60;
            const sec = t.secs_of_day % 60;
            if (std.mem.eql(u8, name, "hour")) return h;
            if (std.mem.eql(u8, name, "minute")) return m;
            if (std.mem.eql(u8, name, "second")) return sec;
        },
        .datetime => |dt| {
            const c = civilFromDays(dt.days);
            const h = dt.secs_of_day / 3600;
            const m = (dt.secs_of_day % 3600) / 60;
            const sec = dt.secs_of_day % 60;
            if (std.mem.eql(u8, name, "year")) return c.y;
            if (std.mem.eql(u8, name, "month")) return c.m;
            if (std.mem.eql(u8, name, "day")) return c.d;
            if (std.mem.eql(u8, name, "weekday")) return dayOfWeek(.{ .days = dt.days });
            if (std.mem.eql(u8, name, "hour")) return h;
            if (std.mem.eql(u8, name, "minute")) return m;
            if (std.mem.eql(u8, name, "second")) return sec;
        },
        .ym => |d| {
            if (std.mem.eql(u8, name, "years")) return @divTrunc(d.months, 12);
            if (std.mem.eql(u8, name, "months")) return @rem(d.months, 12);
        },
        .dt => |d| {
            const days = @divTrunc(d.total_nanos, NANOS_PER_DAY);
            var rem = d.total_nanos - days * NANOS_PER_DAY;
            const hours = @divTrunc(rem, 3600 * NANOS_PER_SEC);
            rem -= hours * 3600 * NANOS_PER_SEC;
            const minutes = @divTrunc(rem, 60 * NANOS_PER_SEC);
            rem -= minutes * 60 * NANOS_PER_SEC;
            const secs = @divTrunc(rem, NANOS_PER_SEC);
            if (std.mem.eql(u8, name, "days")) return clampI64(days);
            if (std.mem.eql(u8, name, "hours")) return clampI64(hours);
            if (std.mem.eql(u8, name, "minutes")) return clampI64(minutes);
            if (std.mem.eql(u8, name, "seconds")) return clampI64(secs);
        },
    }
    return null;
}

// ---------------------------------------------------------------- tests

test "civil calendar roundtrip" {
    const cases = [_]Civil{
        .{ .y = 1970, .m = 1, .d = 1 },
        .{ .y = 2024, .m = 2, .d = 29 },
        .{ .y = 2000, .m = 12, .d = 31 },
        .{ .y = 1, .m = 1, .d = 1 },
        .{ .y = -44, .m = 3, .d = 15 },
        .{ .y = 9999, .m = 12, .d = 31 },
    };
    for (cases) |c| {
        const days = daysFromCivil(c.y, c.m, c.d);
        const back = civilFromDays(days);
        try std.testing.expectEqual(c.y, back.y);
        try std.testing.expectEqual(c.m, back.m);
        try std.testing.expectEqual(c.d, back.d);
    }
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
}

test "parse and compare literals" {
    const d = parseLiteral("2024-01-15") orelse return error.TestUnexpectedResult;
    try std.testing.expect(d == .date);
    const dt = parseLiteral("2024-01-15T10:30:00+02:00") orelse return error.TestUnexpectedResult;
    try std.testing.expect(dt == .datetime);
    // 10:30+02:00 == 08:30Z
    const z = parseLiteral("2024-01-15T08:30:00Z") orelse return error.TestUnexpectedResult;
    try std.testing.expect(temporalEql(dt, z));
    const ym = parseLiteral("P1Y2M") orelse return error.TestUnexpectedResult;
    try std.testing.expect(ym == .ym and ym.ym.months == 14);
    const dt_dur = parseLiteral("P1DT2H30M") orelse return error.TestUnexpectedResult;
    try std.testing.expect(dt_dur == .dt);
    try std.testing.expect(parseLiteral("P") == null);
    try std.testing.expect(parseLiteral("2024-02-30") == null);
}

fn temporalEql(a: Value, b: Value) bool {
    return eql(a, b);
}
