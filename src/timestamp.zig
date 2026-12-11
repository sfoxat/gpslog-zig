//! Local activity start timestamps and archive keys.
//!
//! An archive key is the extension-less entry path `YYYY/YYYYMMDD_HHMMSS`.
//! It is the sole identity of an activity inside gpslog.zip.

const std = @import("std");

pub const key_len = 20; // "YYYY/YYYYMMDD_HHMMSS"
pub const Key = [key_len]u8;

pub const LocalTime = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,

    /// Parses Garmin's `startTimeLocal`, e.g. "2026-12-09 07:30:00",
    /// "2026-12-09T07:30:00" or "2026-12-09 07:30:00.0". Fractions are ignored.
    pub fn parse(text: []const u8) error{InvalidTimestamp}!LocalTime {
        const s = std.mem.trim(u8, text, " ");
        if (s.len < 19) return error.InvalidTimestamp;
        if (s[4] != '-' or s[7] != '-' or (s[10] != ' ' and s[10] != 'T') or s[13] != ':' or s[16] != ':')
            return error.InvalidTimestamp;
        if (s.len > 19) {
            // Only a fractional seconds suffix is accepted.
            if (s[19] != '.' or s.len == 20) return error.InvalidTimestamp;
            for (s[20..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidTimestamp;
        }
        const t: LocalTime = .{
            .year = try digits(u16, s[0..4]),
            .month = try digits(u8, s[5..7]),
            .day = try digits(u8, s[8..10]),
            .hour = try digits(u8, s[11..13]),
            .minute = try digits(u8, s[14..16]),
            .second = try digits(u8, s[17..19]),
        };
        try t.validate();
        return t;
    }

    /// Parses the extension-less archive key `YYYY/YYYYMMDD_HHMMSS`.
    pub fn fromKey(k: []const u8) error{InvalidTimestamp}!LocalTime {
        if (k.len != key_len or k[4] != '/' or k[13] != '_') return error.InvalidTimestamp;
        if (!std.mem.eql(u8, k[0..4], k[5..9])) return error.InvalidTimestamp;
        const t: LocalTime = .{
            .year = try digits(u16, k[5..9]),
            .month = try digits(u8, k[9..11]),
            .day = try digits(u8, k[11..13]),
            .hour = try digits(u8, k[14..16]),
            .minute = try digits(u8, k[16..18]),
            .second = try digits(u8, k[18..20]),
        };
        try t.validate();
        return t;
    }

    fn validate(t: LocalTime) error{InvalidTimestamp}!void {
        if (t.year < 1980 or t.year > 2999) return error.InvalidTimestamp;
        if (t.month < 1 or t.month > 12) return error.InvalidTimestamp;
        if (t.day < 1 or t.day > daysInMonth(t.year, t.month)) return error.InvalidTimestamp;
        if (t.hour > 23 or t.minute > 59 or t.second > 59) return error.InvalidTimestamp;
    }

    pub fn key(t: LocalTime) Key {
        var out: Key = undefined;
        _ = std.mem.print(&out, "{d:0>4}/{d:0>4}{d:0>2}{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{
            t.year, t.year, t.month, t.day, t.hour, t.minute, t.second,
        }) catch unreachable;
        return out;
    }

    /// Human readable form used in log messages: "2026-12-09 07:30:00".
    pub fn display(t: LocalTime) [19]u8 {
        var out: [19]u8 = undefined;
        _ = std.mem.print(&out, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
            t.year, t.month, t.day, t.hour, t.minute, t.second,
        }) catch unreachable;
        return out;
    }

    /// MS-DOS date/time used in ZIP headers (2-second resolution).
    pub fn dosTime(t: LocalTime) u16 {
        return (@as(u16, t.hour) << 11) | (@as(u16, t.minute) << 5) | (@as(u16, t.second) / 2);
    }

    pub fn dosDate(t: LocalTime) u16 {
        return ((t.year - 1980) << 9) | (@as(u16, t.month) << 5) | @as(u16, t.day);
    }
};

fn digits(comptime T: type, s: []const u8) error{InvalidTimestamp}!T {
    var v: T = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidTimestamp;
        v = v * 10 + @as(T, @intCast(c - '0'));
    }
    return v;
}

fn isLeap(y: u16) bool {
    return (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
}

fn daysInMonth(y: u16, m: u8) u8 {
    return switch (m) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeap(y)) 29 else 28,
        else => 0,
    };
}

/// Splits an archive entry name `YYYY/YYYYMMDD_HHMMSS.ext` into its key and
/// extension. Returns null if the name does not follow the required format.
pub fn splitEntryName(name: []const u8) ?struct { key: []const u8, ext: []const u8 } {
    if (name.len < key_len + 2 or name[key_len] != '.') return null;
    const k = name[0..key_len];
    _ = LocalTime.fromKey(k) catch return null;
    const ext = name[key_len + 1 ..];
    if (!isValidExtension(ext)) return null;
    return .{ .key = k, .ext = ext };
}

/// Extensions are preserved verbatim but must be short and alphanumeric so
/// they can never alter the archive layout (no '/', '.', or control chars).
pub fn isValidExtension(ext: []const u8) bool {
    if (ext.len == 0 or ext.len > 16) return false;
    for (ext) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

test "parse Garmin local timestamps" {
    const t = try LocalTime.parse("2026-12-09 07:30:00");
    try std.testing.expectEqualStrings("2026/20261209_073000", &t.key());
    try std.testing.expectEqualStrings("2026-12-09 07:30:00", &t.display());
    _ = try LocalTime.parse("2026-12-09T07:30:00");
    _ = try LocalTime.parse("2026-12-09 07:30:00.0");
    _ = try LocalTime.parse("2024-02-29 23:59:59");
    try std.testing.expectError(error.InvalidTimestamp, LocalTime.parse("2025-02-29 10:00:00"));
    try std.testing.expectError(error.InvalidTimestamp, LocalTime.parse("2026-13-01 10:00:00"));
    try std.testing.expectError(error.InvalidTimestamp, LocalTime.parse("2026-12-09"));
    try std.testing.expectError(error.InvalidTimestamp, LocalTime.parse("2026-12-09 24:00:00"));
    try std.testing.expectError(error.InvalidTimestamp, LocalTime.parse("2026-12-09 07:30:00Z"));
}

test "split archive entry names" {
    const s = splitEntryName("2026/20261209_073000.fit").?;
    try std.testing.expectEqualStrings("2026/20261209_073000", s.key);
    try std.testing.expectEqualStrings("fit", s.ext);
    try std.testing.expect(splitEntryName("2026/20261209_073000.FIT") != null);
    try std.testing.expect(splitEntryName("2026/20261209_073000") == null);
    try std.testing.expect(splitEntryName("2026/20261209_073000.") == null);
    try std.testing.expect(splitEntryName("2025/20261209_073000.fit") == null);
    try std.testing.expect(splitEntryName("2026/20261309_073000.fit") == null);
    try std.testing.expect(splitEntryName("2026/20261209_073000.f/t") == null);
    try std.testing.expect(splitEntryName("readme.txt") == null);
}
