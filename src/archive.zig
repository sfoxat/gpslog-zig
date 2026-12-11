//! gpslog.zip semantics: validation of the existing archive and safe updates
//! through a validated temporary archive plus an atomic rename.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Context = @import("context.zig").Context;
const zip = @import("zip.zig");
const timestamp = @import("timestamp.zig");
const fileval = @import("fileval.zig");

pub const archive_name = "gpslog.zip";
pub const temp_prefix = ".gpslog.zip.tmp-";

pub const Error = error{
    ArchiveEmpty,
    ArchiveCorrupt,
    ArchiveUnexpectedEntry,
    ArchiveDuplicateTimestamp,
    ArchiveOpenFailed,
    ArchiveWriteFailed,
    ArchiveVerificationFailed,
    ArchiveReplaceFailed,
    InjectedFailure,
    OutOfMemory,
};

/// A structurally valid, CRC-verified gpslog archive and its activity keys.
pub const Validated = struct {
    zip: zip.Archive,
    /// Extension-less key "YYYY/YYYYMMDD_HHMMSS" -> entry index.
    keys: std.StringHashMapUnmanaged(usize) = .empty,
    file_count: usize = 0,

    pub fn deinit(v: *Validated, gpa: Allocator) void {
        v.keys.deinit(gpa);
        v.zip.deinit();
    }

    pub fn contains(v: *const Validated, key: []const u8) bool {
        return v.keys.contains(key);
    }
};

/// Full integrity validation: ZIP structure, CRC/size of every entry, naming
/// format, timestamp uniqueness (ignoring extensions) and non-emptiness.
pub fn validate(ctx: *const Context, src: zip.Source, label: []const u8) Error!Validated {
    const gpa = ctx.gpa;
    if (src.size() == 0) {
        ctx.log.fail("{s} is empty", .{label});
        return error.ArchiveEmpty;
    }
    const z = zip.Archive.open(gpa, src) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            ctx.log.fail("{s} is corrupted ({t})", .{ label, err });
            return error.ArchiveCorrupt;
        },
    };
    var v: Validated = .{ .zip = z };
    errdefer v.deinit(gpa);

    for (v.zip.entries, 0..) |e, idx| {
        if (e.isDir()) {
            // Only year directories such as "2026/" are allowed.
            const ok = e.name.len == 5 and e.uncompressed_size == 0 and
                for (e.name[0..4]) |c| {
                    if (!std.ascii.isDigit(c)) break false;
                } else true;
            if (!ok) {
                ctx.log.fail("{s} contains unexpected directory entry '{s}'", .{ label, e.name });
                return error.ArchiveUnexpectedEntry;
            }
            continue;
        }
        const parts = timestamp.splitEntryName(e.name) orelse {
            ctx.log.fail("{s} contains entry '{s}' that does not match YYYY/YYYYMMDD_HHMMSS.ext", .{ label, e.name });
            return error.ArchiveUnexpectedEntry;
        };
        const gop = try v.keys.getOrPut(gpa, parts.key);
        if (gop.found_existing) {
            ctx.log.fail("{s} contains multiple files for timestamp {s}: '{s}' and '{s}'", .{
                label, parts.key, v.zip.entries[gop.value_ptr.*].name, e.name,
            });
            return error.ArchiveDuplicateTimestamp;
        }
        gop.value_ptr.* = idx;
        if (e.uncompressed_size == 0) {
            ctx.log.fail("{s} contains empty file '{s}'", .{ label, e.name });
            return error.ArchiveCorrupt;
        }
        zip.verifyEntry(gpa, src, e) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ctx.log.fail("{s} is corrupted: entry '{s}' failed verification ({t})", .{ label, e.name, err });
                return error.ArchiveCorrupt;
            },
        };
        v.file_count += 1;
    }
    if (v.file_count == 0) {
        ctx.log.fail("{s} contains no activity files", .{label});
        return error.ArchiveEmpty;
    }
    return v;
}

pub const Existing = struct {
    file: Io.File,
    src: zip.Source,
    v: Validated,

    pub fn close(e: *Existing, ctx: *const Context) void {
        e.v.deinit(ctx.gpa);
        e.file.close(ctx.io);
        e.* = undefined;
    }
};

/// Opens and validates gpslog.zip. Returns null if it does not exist.
pub fn openExisting(ctx: *const Context) Error!?Existing {
    const file = ctx.work_dir.openFile(ctx.io, archive_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            ctx.log.fail("cannot open {s} ({t})", .{ archive_name, err });
            return error.ArchiveOpenFailed;
        },
    };
    errdefer file.close(ctx.io);
    const src = zip.Source.fromFile(ctx.io, file) catch {
        ctx.log.fail("cannot read {s}", .{archive_name});
        return error.ArchiveOpenFailed;
    };
    const v = try validate(ctx, src, archive_name);
    return .{ .file = file, .src = src, .v = v };
}

pub const NewFile = struct {
    start: timestamp.LocalTime,
    file: fileval.ActivityFile,

    pub fn entryName(n: NewFile, buf: []u8) []const u8 {
        const k = n.start.key();
        return std.mem.print(buf, "{s}.{s}", .{ &k, n.file.ext }) catch unreachable;
    }
};

/// Writes a temporary archive containing all existing entries plus `new`,
/// validates it, and atomically replaces gpslog.zip. On any failure the
/// existing archive is untouched and the temporary file is removed.
/// Returns the number of activity files in the new archive.
pub fn writeUpdated(ctx: *const Context, existing: ?*Existing, new: []NewFile) Error!usize {
    const gpa = ctx.gpa;
    const io = ctx.io;

    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    var name_buf: [64]u8 = undefined;
    const tmp_name = std.mem.print(&name_buf, temp_prefix ++ "{x}", .{&rnd}) catch unreachable;

    // New entries are appended in chronological order.
    std.mem.sort(NewFile, new, {}, struct {
        fn lt(_: void, a: NewFile, b: NewFile) bool {
            return std.mem.order(u8, &a.start.key(), &b.start.key()) == .lt;
        }
    }.lt);

    const file = ctx.work_dir.createFile(io, tmp_name, .{ .exclusive = true }) catch |err| {
        ctx.log.fail("cannot create temporary archive in working directory ({t})", .{err});
        return error.ArchiveWriteFailed;
    };
    var tmp_present = true;
    defer if (tmp_present) ctx.work_dir.deleteFile(io, tmp_name) catch {
        ctx.log.warn("could not remove temporary file {s}", .{tmp_name});
    };

    {
        defer file.close(io);
        var buf: [64 * 1024]u8 = undefined;
        var fw = file.writer(io, &buf);
        var zw: zip.Writer = .init(gpa, &fw.interface);
        defer zw.deinit();
        writeEntries(&zw, existing, new) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ctx.log.fail("writing temporary archive failed ({t})", .{err});
                return error.ArchiveWriteFailed;
            },
        };
        fw.interface.flush() catch {
            ctx.log.fail("writing temporary archive failed", .{});
            return error.ArchiveWriteFailed;
        };
        file.sync(io) catch {
            ctx.log.fail("syncing temporary archive failed", .{});
            return error.ArchiveWriteFailed;
        };
    }

    if (ctx.fault == .corrupt_temp_archive) corruptForTest(ctx, tmp_name);

    try verifyTemp(ctx, tmp_name, existing, new);
    const total = (if (existing) |e| e.v.file_count else 0) + new.len;

    if (ctx.fault == .fail_before_replace) {
        ctx.log.fail("injected failure before replacing {s}", .{archive_name});
        return error.InjectedFailure;
    }

    ctx.work_dir.rename(tmp_name, ctx.work_dir, archive_name, io) catch |err| {
        ctx.log.fail("atomic replace of {s} failed ({t})", .{ archive_name, err });
        return error.ArchiveReplaceFailed;
    };
    tmp_present = false;
    // Persist the rename itself (best effort).
    _ = std.os.linux.fsync(ctx.work_dir.handle);
    return total;
}

fn writeEntries(zw: *zip.Writer, existing: ?*Existing, new: []const NewFile) zip.Error!void {
    if (existing) |e| for (e.v.zip.entries) |entry| try zw.copyEntry(e.src, entry);
    for (new) |n| {
        var nb: [64]u8 = undefined;
        try zw.addFile(n.entryName(&nb), n.file.data, n.start.dosTime(), n.start.dosDate());
    }
    try zw.finish();
}

/// Re-opens the closed temporary archive and checks integrity, completeness
/// and timestamp uniqueness before it may replace gpslog.zip.
fn verifyTemp(ctx: *const Context, tmp_name: []const u8, existing: ?*Existing, new: []const NewFile) Error!void {
    const gpa = ctx.gpa;
    const io = ctx.io;
    const file = ctx.work_dir.openFile(io, tmp_name, .{}) catch {
        ctx.log.fail("cannot reopen temporary archive for verification", .{});
        return error.ArchiveVerificationFailed;
    };
    defer file.close(io);
    const src = zip.Source.fromFile(io, file) catch return error.ArchiveVerificationFailed;
    var v = validate(ctx, src, "temporary archive") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ArchiveVerificationFailed,
    };
    defer v.deinit(gpa);

    const old_count = if (existing) |e| e.v.file_count else 0;
    const old_entries = if (existing) |e| e.v.zip.entries.len else 0;
    if (v.file_count != old_count + new.len or v.zip.entries.len != old_entries + new.len) {
        ctx.log.fail("temporary archive is incomplete ({d} files, expected {d})", .{ v.file_count, old_count + new.len });
        return error.ArchiveVerificationFailed;
    }
    // Every existing entry must be carried over unchanged.
    if (existing) |e| for (e.v.zip.entries, v.zip.entries[0..old_entries]) |old, cur| {
        if (!std.mem.eql(u8, old.name, cur.name) or old.crc32 != cur.crc32 or
            old.uncompressed_size != cur.uncompressed_size)
        {
            ctx.log.fail("temporary archive entry '{s}' does not match the original", .{old.name});
            return error.ArchiveVerificationFailed;
        }
    };
    // Every new file must be present with identical content.
    for (new) |n| {
        const k = n.start.key();
        const idx = v.keys.get(&k) orelse {
            ctx.log.fail("temporary archive is missing {s}", .{&k});
            return error.ArchiveVerificationFailed;
        };
        const entry = v.zip.entries[idx];
        var nb: [64]u8 = undefined;
        if (!std.mem.eql(u8, entry.name, n.entryName(&nb))) return error.ArchiveVerificationFailed;
        const data = zip.readEntry(gpa, src, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ArchiveVerificationFailed,
        };
        defer gpa.free(data);
        if (!std.mem.eql(u8, data, n.file.data)) {
            ctx.log.fail("temporary archive content mismatch for {s}", .{entry.name});
            return error.ArchiveVerificationFailed;
        }
    }
}

fn corruptForTest(ctx: *const Context, tmp_name: []const u8) void {
    const file = ctx.work_dir.openFile(ctx.io, tmp_name, .{ .mode = .read_write }) catch return;
    defer file.close(ctx.io);
    // Damage the first entry's data (just after its 30-byte header and name).
    file.writePositionalAll(ctx.io, "\xde\xad\xbe\xef", 30 + 24 + 2) catch {};
}
