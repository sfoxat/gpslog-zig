//! Extraction and validation of downloaded original activity files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zip = @import("zip.zig");
const timestamp = @import("timestamp.zig");

pub const ActivityFile = struct {
    data: []u8,
    /// Original extension, preserved verbatim (without the leading dot).
    ext: []u8,

    pub fn deinit(f: *ActivityFile, gpa: Allocator) void {
        gpa.free(f.data);
        gpa.free(f.ext);
        f.* = undefined;
    }
};

pub const Error = error{
    EmptyDownload,
    ContainerCorrupt,
    ContainerEmpty,
    ContainerMultipleFiles,
    UnknownFileType,
    InvalidExtension,
    EmptyFile,
    InvalidFitFile,
    InvalidXmlFile,
    OutOfMemory,
};

pub fn isZip(body: []const u8) bool {
    return body.len >= 4 and body[0] == 'P' and body[1] == 'K' and
        ((body[2] == 3 and body[3] == 4) or (body[2] == 5 and body[3] == 6));
}

/// Turns a download response body into exactly one validated activity file.
/// ZIP containers must hold exactly one file (directory entries are ignored).
pub fn extract(gpa: Allocator, body: []const u8, content_disposition: ?[]const u8) Error!ActivityFile {
    if (body.len == 0) return error.EmptyDownload;

    var data: []u8 = undefined;
    var name: ?[]const u8 = null;
    var name_buf: []u8 = &.{};
    defer gpa.free(name_buf);

    if (isZip(body)) {
        const src: zip.Source = .{ .bytes = body };
        var ar = zip.Archive.open(gpa, src) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ContainerCorrupt,
        };
        defer ar.deinit();
        var file_entry: ?zip.Entry = null;
        for (ar.entries) |e| {
            if (e.isDir()) continue;
            if (file_entry != null) return error.ContainerMultipleFiles;
            file_entry = e;
        }
        const e = file_entry orelse return error.ContainerEmpty;
        data = zip.readEntry(gpa, src, e) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ContainerCorrupt,
        };
        name_buf = try gpa.dupe(u8, e.name);
        name = name_buf;
    } else {
        data = try gpa.dupe(u8, body);
        if (content_disposition) |cd| name = dispositionFilename(cd);
    }
    errdefer gpa.free(data);

    const ext_slice: []const u8 = blk: {
        if (name) |n| {
            const base = if (std.mem.findScalarLast(u8, n, '/')) |i| n[i + 1 ..] else n;
            if (std.mem.findScalarLast(u8, base, '.')) |dot| {
                const ext = base[dot + 1 ..];
                if (!timestamp.isValidExtension(ext)) return error.InvalidExtension;
                break :blk ext;
            }
        }
        break :blk sniffExtension(data) orelse return error.UnknownFileType;
    };
    const ext = try gpa.dupe(u8, ext_slice);
    errdefer gpa.free(ext);
    try validate(data, ext);
    return .{ .data = data, .ext = ext };
}

/// Extracts `filename` from a Content-Disposition header value.
pub fn dispositionFilename(cd: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, cd, ';');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        if (part.len > 9 and std.ascii.eqlIgnoreCase(part[0..9], "filename=")) {
            const v = std.mem.trim(u8, part[9..], "\"");
            if (v.len > 0) return v;
        }
    }
    return null;
}

fn sniffExtension(data: []const u8) ?[]const u8 {
    if (data.len >= 12 and std.mem.eql(u8, data[8..12], ".FIT")) return "fit";
    const head = data[0..@min(data.len, 4096)];
    if (std.mem.find(u8, head, "<gpx") != null) return "gpx";
    if (std.mem.find(u8, head, "<TrainingCenterDatabase") != null) return "tcx";
    return null;
}

/// Content validation by extension. FIT files are fully CRC-checked.
pub fn validate(data: []const u8, ext: []const u8) Error!void {
    if (data.len == 0) return error.EmptyFile;
    if (std.ascii.eqlIgnoreCase(ext, "fit")) return validateFit(data);
    if (std.ascii.eqlIgnoreCase(ext, "gpx") or std.ascii.eqlIgnoreCase(ext, "tcx") or
        std.ascii.eqlIgnoreCase(ext, "kml") or std.ascii.eqlIgnoreCase(ext, "xml"))
    {
        var s = data;
        if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
        s = std.mem.trimStart(u8, s, " \t\r\n");
        if (s.len == 0 or s[0] != '<') return error.InvalidXmlFile;
        return;
    }
    // Other original formats are accepted as long as they are non-empty.
}

/// Validates a FIT file (or chained FIT files): header, signature, declared
/// data size, optional header CRC and the mandatory file CRC.
pub fn validateFit(data: []const u8) Error!void {
    var rest = data;
    while (rest.len > 0) {
        if (rest.len < 14) return error.InvalidFitFile;
        const header_size = rest[0];
        if (header_size != 12 and header_size != 14) return error.InvalidFitFile;
        if (!std.mem.eql(u8, rest[8..12], ".FIT")) return error.InvalidFitFile;
        const data_size = std.mem.readInt(u32, rest[4..8], .little);
        if (header_size == 14) {
            const hcrc = std.mem.readInt(u16, rest[12..14], .little);
            if (hcrc != 0 and hcrc != fitCrc(rest[0..12])) return error.InvalidFitFile;
        }
        const body_end = @as(u64, header_size) + data_size;
        if (body_end + 2 > rest.len) return error.InvalidFitFile;
        const end: usize = @intCast(body_end);
        const file_crc = std.mem.readInt(u16, rest[end..][0..2], .little);
        if (file_crc != fitCrc(rest[0..end])) return error.InvalidFitFile;
        rest = rest[end + 2 ..];
    }
}

pub fn fitCrc(bytes: []const u8) u16 {
    const table = [16]u16{
        0x0000, 0xCC01, 0xD801, 0x1400, 0xF001, 0x3C00, 0x2800, 0xE401,
        0xA001, 0x6C00, 0x7800, 0xB401, 0x5000, 0x9C01, 0x8801, 0x4400,
    };
    var crc: u16 = 0;
    for (bytes) |b| {
        var tmp = table[crc & 0xF];
        crc = (crc >> 4) & 0x0FFF;
        crc = crc ^ tmp ^ table[b & 0xF];
        tmp = table[crc & 0xF];
        crc = (crc >> 4) & 0x0FFF;
        crc = crc ^ tmp ^ table[(b >> 4) & 0xF];
    }
    return crc;
}

/// Builds a minimal valid FIT file whose payload is `payload` (test helper).
pub fn makeFit(gpa: Allocator, payload: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, 14 + payload.len + 2);
    out[0] = 14;
    out[1] = 0x20;
    std.mem.writeInt(u16, out[2..4], 2132, .little);
    std.mem.writeInt(u32, out[4..8], @intCast(payload.len), .little);
    @memcpy(out[8..12], ".FIT");
    std.mem.writeInt(u16, out[12..14], fitCrc(out[0..12]), .little);
    @memcpy(out[14..][0..payload.len], payload);
    std.mem.writeInt(u16, out[14 + payload.len ..][0..2], fitCrc(out[0 .. 14 + payload.len]), .little);
    return out;
}

test "FIT validation" {
    const gpa = std.testing.allocator;
    const fit = try makeFit(gpa, "some record data");
    defer gpa.free(fit);
    try validateFit(fit);
    fit[20] ^= 1;
    try std.testing.expectError(error.InvalidFitFile, validateFit(fit));
    try std.testing.expectError(error.InvalidFitFile, validateFit("garbage garbage garbage"));
    // CRC-16 check value for "123456789" (CRC-16/ARC) is 0xBB3D.
    try std.testing.expectEqual(@as(u16, 0xBB3D), fitCrc("123456789"));
}

test "content disposition filename" {
    try std.testing.expectEqualStrings("123_ACTIVITY.fit", dispositionFilename("attachment; filename=\"123_ACTIVITY.fit\"").?);
    try std.testing.expect(dispositionFilename("inline") == null);
}
