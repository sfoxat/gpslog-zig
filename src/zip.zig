//! Minimal, strict ZIP reader/verifier and writer.
//!
//! Only what gpslog.zip needs is supported: single-disk archives, no ZIP64,
//! no encryption, STORE and DEFLATE compression. Every structural field is
//! cross-checked, and `verifyEntry` decompresses entries and checks CRC-32 and
//! sizes, so a corrupted archive is always rejected instead of being extended.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

pub const method_store: u16 = 0;
pub const method_deflate: u16 = 8;

const local_sig = [4]u8{ 'P', 'K', 3, 4 };
const central_sig = [4]u8{ 'P', 'K', 1, 2 };
const end_sig = [4]u8{ 'P', 'K', 5, 6 };
const local_header_len = 30;
const central_header_len = 46;
const end_record_len = 22;

/// Upper bound for a single uncompressed entry (activity files are far smaller).
pub const max_entry_size: u64 = 1 << 30;

pub const Error = error{
    ZipNoEndRecord,
    ZipMultiDisk,
    Zip64Unsupported,
    ZipBadCentralDirectory,
    ZipBadLocalHeader,
    ZipOverlappingEntries,
    ZipEncrypted,
    ZipUnsupportedCompression,
    ZipBadEntryName,
    ZipDuplicateEntryName,
    ZipCorruptData,
    ZipCrcMismatch,
    ZipSizeMismatch,
    ZipTruncated,
    ZipEntryTooLarge,
    ZipTooLarge,
    ReadFailed,
    WriteFailed,
} || Allocator.Error;

/// Random-access byte source: an in-memory buffer or an open file.
pub const Source = union(enum) {
    bytes: []const u8,
    file: struct { file: Io.File, io: Io, size: u64 },

    pub fn fromFile(io: Io, file: Io.File) error{ReadFailed}!Source {
        const len = file.length(io) catch return error.ReadFailed;
        return .{ .file = .{ .file = file, .io = io, .size = len } };
    }

    pub fn size(s: Source) u64 {
        return switch (s) {
            .bytes => |b| b.len,
            .file => |f| f.size,
        };
    }

    /// Fills `buf` completely from `offset` or fails with ZipTruncated.
    pub fn readAt(s: Source, buf: []u8, offset: u64) error{ ZipTruncated, ReadFailed }!void {
        if (offset > s.size() or buf.len > s.size() - offset) return error.ZipTruncated;
        switch (s) {
            .bytes => |b| @memcpy(buf, b[@intCast(offset)..][0..buf.len]),
            .file => |f| {
                const n = f.file.readPositionalAll(f.io, buf, offset) catch return error.ReadFailed;
                if (n != buf.len) return error.ZipTruncated;
            },
        }
    }
};

pub const Entry = struct {
    name: []const u8,
    version_made_by: u16,
    flags: u16,
    method: u16,
    dos_time: u16,
    dos_date: u16,
    crc32: u32,
    compressed_size: u32,
    uncompressed_size: u32,
    external_attrs: u32,
    local_header_offset: u32,
    /// Offset of the (compressed) entry data, derived from the local header.
    data_offset: u64,

    pub fn isDir(e: Entry) bool {
        return e.name.len > 0 and e.name[e.name.len - 1] == '/';
    }
};

pub const Archive = struct {
    entries: []Entry,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(a: *Archive) void {
        a.arena.deinit();
        a.* = undefined;
    }

    /// Parses and structurally validates the archive (end record, central
    /// directory, every local header). Does not decompress entry data.
    pub fn open(gpa: Allocator, src: Source) Error!Archive {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const ar = arena.allocator();

        const total = src.size();
        if (total < end_record_len) return error.ZipNoEndRecord;

        // Locate the end-of-central-directory record (may be followed by a comment).
        const tail_len: usize = @intCast(@min(total, end_record_len + 0xffff));
        const tail = try ar.alloc(u8, tail_len);
        try src.readAt(tail, total - tail_len);
        var eocd_rel: ?usize = null;
        var i: usize = tail_len - end_record_len + 1;
        while (i > 0) {
            i -= 1;
            if (!std.mem.eql(u8, tail[i..][0..4], &end_sig)) continue;
            const comment_len = le16(tail[i + 20 ..][0..2]);
            if (i + end_record_len + comment_len == tail_len) {
                eocd_rel = i;
                break;
            }
        }
        const er = eocd_rel orelse return error.ZipNoEndRecord;
        const eocd = tail[er..][0..end_record_len];
        const eocd_pos: u64 = total - tail_len + er;

        const disk = le16(eocd[4..6]);
        const cd_disk = le16(eocd[6..8]);
        const count_disk = le16(eocd[8..10]);
        const count_total = le16(eocd[10..12]);
        const cd_size = le32(eocd[12..16]);
        const cd_offset = le32(eocd[16..20]);
        if (count_total == 0xffff or cd_size == 0xffffffff or cd_offset == 0xffffffff)
            return error.Zip64Unsupported;
        if (disk != 0 or cd_disk != 0 or count_disk != count_total) return error.ZipMultiDisk;
        if (@as(u64, cd_offset) + cd_size != eocd_pos) return error.ZipBadCentralDirectory;

        const cd = try ar.alloc(u8, cd_size);
        try src.readAt(cd, cd_offset);

        const entries = try ar.alloc(Entry, count_total);
        var pos: usize = 0;
        for (entries) |*e| {
            if (cd.len - pos < central_header_len) return error.ZipBadCentralDirectory;
            const h = cd[pos..][0..central_header_len];
            if (!std.mem.eql(u8, h[0..4], &central_sig)) return error.ZipBadCentralDirectory;
            const name_len = le16(h[28..30]);
            const extra_len = le16(h[30..32]);
            const comment_len = le16(h[32..34]);
            const var_len = @as(usize, name_len) + extra_len + comment_len;
            if (cd.len - pos - central_header_len < var_len) return error.ZipBadCentralDirectory;
            if (le16(h[34..36]) != 0) return error.ZipMultiDisk;
            const name = cd[pos + central_header_len ..][0..name_len];
            e.* = .{
                .name = name,
                .version_made_by = le16(h[4..6]),
                .flags = le16(h[8..10]),
                .method = le16(h[10..12]),
                .dos_time = le16(h[12..14]),
                .dos_date = le16(h[14..16]),
                .crc32 = le32(h[16..20]),
                .compressed_size = le32(h[20..24]),
                .uncompressed_size = le32(h[24..28]),
                .external_attrs = le32(h[38..42]),
                .local_header_offset = le32(h[42..46]),
                .data_offset = 0,
            };
            if (e.compressed_size == 0xffffffff or e.uncompressed_size == 0xffffffff or
                e.local_header_offset == 0xffffffff) return error.Zip64Unsupported;
            if (e.flags & 1 != 0) return error.ZipEncrypted;
            if (e.method != method_store and e.method != method_deflate) return error.ZipUnsupportedCompression;
            if (e.method == method_store and e.compressed_size != e.uncompressed_size) return error.ZipSizeMismatch;
            if (e.uncompressed_size > max_entry_size) return error.ZipEntryTooLarge;
            try validateName(name);
            pos += central_header_len + var_len;
        }
        if (pos != cd.len) return error.ZipBadCentralDirectory;

        // Validate local headers and compute data offsets.
        for (entries) |*e| {
            var lh: [local_header_len]u8 = undefined;
            src.readAt(&lh, e.local_header_offset) catch |err| return switch (err) {
                error.ZipTruncated => error.ZipBadLocalHeader,
                else => |x| x,
            };
            if (!std.mem.eql(u8, lh[0..4], &local_sig)) return error.ZipBadLocalHeader;
            if (le16(lh[8..10]) != e.method) return error.ZipBadLocalHeader;
            if (le16(lh[6..8]) & 1 != 0) return error.ZipEncrypted;
            const n = le16(lh[26..28]);
            const x = le16(lh[28..30]);
            if (n != e.name.len) return error.ZipBadLocalHeader;
            const lname = try ar.alloc(u8, n);
            src.readAt(lname, e.local_header_offset + local_header_len) catch return error.ZipBadLocalHeader;
            if (!std.mem.eql(u8, lname, e.name)) return error.ZipBadLocalHeader;
            // Without a data descriptor the local header must agree with the central directory.
            if (e.flags & 0x8 == 0) {
                if (le32(lh[14..18]) != e.crc32 or le32(lh[18..22]) != e.compressed_size or
                    le32(lh[22..26]) != e.uncompressed_size) return error.ZipBadLocalHeader;
            }
            e.data_offset = @as(u64, e.local_header_offset) + local_header_len + n + x;
            if (e.data_offset + e.compressed_size > cd_offset) return error.ZipTruncated;
        }

        // Entries must not overlap each other.
        const order = try ar.alloc(usize, entries.len);
        for (order, 0..) |*o, idx| o.* = idx;
        std.mem.sort(usize, order, entries, struct {
            fn lt(es: []Entry, a: usize, b: usize) bool {
                return es[a].local_header_offset < es[b].local_header_offset;
            }
        }.lt);
        var prev_end: u64 = 0;
        for (order) |idx| {
            const e = entries[idx];
            if (e.local_header_offset < prev_end) return error.ZipOverlappingEntries;
            prev_end = e.data_offset + e.compressed_size;
        }

        // Entry names must be unique.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |e| {
            const gop = try seen.getOrPut(ar, e.name);
            if (gop.found_existing) return error.ZipDuplicateEntryName;
        }

        return .{ .entries = entries, .arena = arena };
    }
};

fn validateName(name: []const u8) Error!void {
    if (name.len == 0 or name[0] == '/') return error.ZipBadEntryName;
    for (name) |c| if (c == 0 or c == '\\') return error.ZipBadEntryName;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return error.ZipBadEntryName;
}

/// Decompresses an entry, verifying CRC-32 and both sizes. Caller owns result.
pub fn readEntry(gpa: Allocator, src: Source, e: Entry) Error![]u8 {
    const compressed = try gpa.alloc(u8, e.compressed_size);
    defer gpa.free(compressed);
    try src.readAt(compressed, e.data_offset);

    const data: []u8 = switch (e.method) {
        method_store => try gpa.dupe(u8, compressed),
        method_deflate => blk: {
            var in: Io.Reader = .fixed(compressed);
            const window = try gpa.alloc(u8, flate.max_window_len);
            defer gpa.free(window);
            var d: flate.Decompress = .init(&in, .raw, window);
            break :blk d.reader.allocRemaining(gpa, .limited(e.uncompressed_size)) catch |err| switch (err) {
                error.StreamTooLong => return error.ZipSizeMismatch,
                error.ReadFailed => return error.ZipCorruptData,
                error.OutOfMemory => return error.OutOfMemory,
            };
        },
        else => return error.ZipUnsupportedCompression,
    };
    errdefer gpa.free(data);
    if (data.len != e.uncompressed_size) return error.ZipSizeMismatch;
    if (Crc32.hash(data) != e.crc32) return error.ZipCrcMismatch;
    return data;
}

/// Verifies one entry's data integrity without keeping the contents.
pub fn verifyEntry(gpa: Allocator, src: Source, e: Entry) Error!void {
    const data = try readEntry(gpa, src, e);
    gpa.free(data);
}

/// Streaming ZIP writer. Entries are written sequentially to `out`; the
/// central directory and end record are emitted by `finish`.
pub const Writer = struct {
    gpa: Allocator,
    out: *Io.Writer,
    offset: u64 = 0,
    central: std.ArrayList(u8) = .empty,
    count: usize = 0,

    pub fn init(gpa: Allocator, out: *Io.Writer) Writer {
        return .{ .gpa = gpa, .out = out };
    }

    pub fn deinit(w: *Writer) void {
        w.central.deinit(w.gpa);
    }

    const Meta = struct {
        name: []const u8,
        method: u16,
        dos_time: u16,
        dos_date: u16,
        crc32: u32,
        compressed_size: u32,
        uncompressed_size: u32,
        external_attrs: u32,
    };

    fn writeLocalHeader(w: *Writer, m: Meta) Error!u32 {
        if (w.offset > 0xfffffffe or w.count >= 0xffff) return error.ZipTooLarge;
        const header_offset: u32 = @intCast(w.offset);
        var h: [local_header_len]u8 = undefined;
        @memcpy(h[0..4], &local_sig);
        put16(h[4..6], 20); // version needed: 2.0 (deflate)
        put16(h[6..8], 0); // flags: sizes/CRC known up front, no data descriptor
        put16(h[8..10], m.method);
        put16(h[10..12], m.dos_time);
        put16(h[12..14], m.dos_date);
        put32(h[14..18], m.crc32);
        put32(h[18..22], m.compressed_size);
        put32(h[22..26], m.uncompressed_size);
        put16(h[26..28], @intCast(m.name.len));
        put16(h[28..30], 0);
        try w.out.writeAll(&h);
        try w.out.writeAll(m.name);
        w.offset += local_header_len + m.name.len;

        var c: [central_header_len]u8 = undefined;
        @memcpy(c[0..4], &central_sig);
        put16(c[4..6], (3 << 8) | 20); // made by: UNIX, spec 2.0
        put16(c[6..8], 20);
        put16(c[8..10], 0);
        put16(c[10..12], m.method);
        put16(c[12..14], m.dos_time);
        put16(c[14..16], m.dos_date);
        put32(c[16..20], m.crc32);
        put32(c[20..24], m.compressed_size);
        put32(c[24..28], m.uncompressed_size);
        put16(c[28..30], @intCast(m.name.len));
        put16(c[30..32], 0);
        put16(c[32..34], 0);
        put16(c[34..36], 0);
        put16(c[36..38], 0);
        put32(c[38..42], m.external_attrs);
        put32(c[42..46], header_offset);
        try w.central.appendSlice(w.gpa, &c);
        try w.central.appendSlice(w.gpa, m.name);
        w.count += 1;
        return header_offset;
    }

    /// Copies an existing entry byte-for-byte (compressed data is not re-encoded).
    pub fn copyEntry(w: *Writer, src: Source, e: Entry) Error!void {
        if (e.name.len > 0xffff) return error.ZipBadEntryName;
        _ = try w.writeLocalHeader(.{
            .name = e.name,
            .method = e.method,
            .dos_time = e.dos_time,
            .dos_date = e.dos_date,
            .crc32 = e.crc32,
            .compressed_size = e.compressed_size,
            .uncompressed_size = e.uncompressed_size,
            .external_attrs = e.external_attrs,
        });
        var buf: [64 * 1024]u8 = undefined;
        var remaining: u64 = e.compressed_size;
        var off = e.data_offset;
        while (remaining > 0) {
            const n: usize = @intCast(@min(remaining, buf.len));
            try src.readAt(buf[0..n], off);
            try w.out.writeAll(buf[0..n]);
            off += n;
            remaining -= n;
        }
        w.offset += e.compressed_size;
    }

    /// Adds a regular file, DEFLATE-compressed unless storing is smaller.
    pub fn addFile(w: *Writer, name: []const u8, data: []const u8, dos_time: u16, dos_date: u16) Error!void {
        try validateName(name);
        if (name.len > 0xffff) return error.ZipBadEntryName;
        if (data.len > max_entry_size) return error.ZipEntryTooLarge;

        var compressed: Io.Writer.Allocating = .init(w.gpa);
        defer compressed.deinit();
        try compressed.ensureTotalCapacity(64);
        {
            const window = try w.gpa.alloc(u8, flate.max_window_len);
            defer w.gpa.free(window);
            var c = flate.Compress.init(&compressed.writer, window, .raw, .default) catch return error.OutOfMemory;
            c.writer.writeAll(data) catch return error.OutOfMemory;
            c.finish() catch return error.OutOfMemory;
        }
        const use_deflate = compressed.written().len < data.len;
        const payload = if (use_deflate) compressed.written() else data;
        _ = try w.writeLocalHeader(.{
            .name = name,
            .method = if (use_deflate) method_deflate else method_store,
            .dos_time = dos_time,
            .dos_date = dos_date,
            .crc32 = Crc32.hash(data),
            .compressed_size = @intCast(payload.len),
            .uncompressed_size = @intCast(data.len),
            .external_attrs = @as(u32, 0o100644) << 16,
        });
        try w.out.writeAll(payload);
        w.offset += payload.len;
    }

    /// Writes the central directory and end record. Does not flush `out`.
    pub fn finish(w: *Writer) Error!void {
        if (w.offset > 0xfffffffe or w.central.items.len > 0xfffffffe or w.count > 0xfffe)
            return error.ZipTooLarge;
        const cd_offset: u32 = @intCast(w.offset);
        try w.out.writeAll(w.central.items);
        var e: [end_record_len]u8 = undefined;
        @memcpy(e[0..4], &end_sig);
        put16(e[4..6], 0);
        put16(e[6..8], 0);
        put16(e[8..10], @intCast(w.count));
        put16(e[10..12], @intCast(w.count));
        put32(e[12..16], @intCast(w.central.items.len));
        put32(e[16..20], cd_offset);
        put16(e[20..22], 0);
        try w.out.writeAll(&e);
        w.offset += w.central.items.len + end_record_len;
    }
};

fn le16(b: *const [2]u8) u16 {
    return std.mem.readInt(u16, b, .little);
}
fn le32(b: *const [4]u8) u32 {
    return std.mem.readInt(u32, b, .little);
}
fn put16(b: *[2]u8, v: u16) void {
    std.mem.writeInt(u16, b, v, .little);
}
fn put32(b: *[4]u8, v: u32) void {
    std.mem.writeInt(u32, b, v, .little);
}

/// Builds an in-memory ZIP from (name, data) pairs. Used by tests and helpers.
pub fn buildInMemory(gpa: Allocator, files: []const struct { []const u8, []const u8 }) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var zw: Writer = .init(gpa, &out.writer);
    defer zw.deinit();
    for (files) |f| try zw.addFile(f[0], f[1], 0, (2026 - 1980) << 9 | 1 << 5 | 1);
    try zw.finish();
    return out.toOwnedSlice();
}

test "zip round trip with deflate and store" {
    const gpa = std.testing.allocator;
    const big: [4096]u8 = @splat('A');
    const bytes = try buildInMemory(gpa, &.{ .{ "a/one.txt", &big }, .{ "b.bin", "\x01\x02" } });
    defer gpa.free(bytes);
    var ar = try Archive.open(gpa, .{ .bytes = bytes });
    defer ar.deinit();
    try std.testing.expectEqual(@as(usize, 2), ar.entries.len);
    try std.testing.expectEqual(method_deflate, ar.entries[0].method);
    try std.testing.expectEqual(method_store, ar.entries[1].method);
    const d0 = try readEntry(gpa, .{ .bytes = bytes }, ar.entries[0]);
    defer gpa.free(d0);
    try std.testing.expectEqualSlices(u8, &big, d0);
    const d1 = try readEntry(gpa, .{ .bytes = bytes }, ar.entries[1]);
    defer gpa.free(d1);
    try std.testing.expectEqualSlices(u8, "\x01\x02", d1);
}

test "zip corruption is detected" {
    const gpa = std.testing.allocator;
    const bytes = try buildInMemory(gpa, &.{.{ "x.txt", "hello hello hello hello hello hello" }});
    defer gpa.free(bytes);
    // Flip a byte inside the compressed data.
    const bad = try gpa.dupe(u8, bytes);
    defer gpa.free(bad);
    bad[local_header_len + "x.txt".len + 2] ^= 0xff;
    var ar = try Archive.open(gpa, .{ .bytes = bad });
    defer ar.deinit();
    const r = verifyEntry(gpa, .{ .bytes = bad }, ar.entries[0]);
    try std.testing.expect(std.meta.isError(r));
    // Truncation destroys the end record.
    try std.testing.expectError(error.ZipNoEndRecord, Archive.open(gpa, .{ .bytes = bytes[0 .. bytes.len - 5] }));
    try std.testing.expectError(error.ZipNoEndRecord, Archive.open(gpa, .{ .bytes = "not a zip file at all, definitely" }));
}
