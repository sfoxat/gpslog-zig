//! The synchronization procedure. Everything runs sequentially.

const std = @import("std");
const Context = @import("context.zig").Context;
const auth = @import("auth.zig");
const garmin = @import("garmin.zig");
const archive = @import("archive.zig");
const fileval = @import("fileval.zig");
const timestamp = @import("timestamp.zig");

pub const Outcome = enum { no_activities, up_to_date, created, updated };

pub const Error = error{
    DuplicateTimestamps,
    ContinuityBroken,
    DownloadFailed,
} || garmin.Error || archive.Error;

pub fn run(ctx: *const Context) Error!Outcome {
    const gpa = ctx.gpa;
    const log = ctx.log;

    // 1. Authentication (cached token or renewal).
    var a: auth.Auth = .{ .ctx = ctx };
    defer a.deinit();
    _ = try a.ensure();
    var client: garmin.Client = .{ .ctx = ctx, .auth = &a };

    // 2. Latest 20 activities, in API order.
    const acts = try client.latestActivities();
    defer gpa.free(acts);
    log.info("Activities retrieved: {d}", .{acts.len});
    if (acts.len == 0) {
        log.info("No new activities", .{});
        return .no_activities;
    }

    // 3. Timestamp uniqueness across distinct activity IDs.
    const conflicts = try garmin.findConflicts(gpa, acts);
    defer gpa.free(conflicts);
    if (conflicts.len > 0) {
        for (conflicts) |c| {
            log.fail("activities {d} ({s}) and {d} ({s}) conflict on local start timestamp", .{
                c.a.id, &c.a.start.display(), c.b.id, &c.b.start.display(),
            });
        }
        return error.DuplicateTimestamps;
    }
    log.info("Timestamp uniqueness: OK", .{});

    // 4. Archive integrity and continuity.
    var existing_storage = try archive.openExisting(ctx);
    defer if (existing_storage) |*e| e.close(ctx);
    const existing: ?*archive.Existing = if (existing_storage) |*e| e else null;

    var missing: std.ArrayList(garmin.Activity) = .empty;
    defer missing.deinit(gpa);
    var archived: usize = 0;
    outer: for (acts) |act| {
        if (existing) |e| if (e.v.contains(&act.key)) {
            archived += 1;
            continue;
        };
        for (missing.items) |m| if (m.id == act.id) continue :outer; // repeated list entry
        try missing.append(gpa, act);
    }

    if (existing) |e| {
        log.info("Archive {s}: valid, {d} activities", .{ archive.archive_name, e.v.file_count });
        if (archived == 0) {
            log.fail("continuity check failed: none of the {d} activities returned by Garmin exist in {s} " ++
                "(gap between archive and Garmin); refusing to download", .{ acts.len, archive.archive_name });
            return error.ContinuityBroken;
        }
        log.info("Continuity: OK ({d} of {d} returned activities already archived)", .{ archived, acts.len });
    } else {
        log.info("Archive {s} not found: initial synchronization", .{archive.archive_name});
    }
    log.info("Existing: {d}, missing: {d}", .{ archived, missing.items.len });

    if (missing.items.len == 0) {
        log.info("All activities already archived; {s} unchanged", .{archive.archive_name});
        return .up_to_date;
    }

    // 5. Sequential download and validation of all missing files.
    var files: std.ArrayList(archive.NewFile) = .empty;
    defer {
        for (files.items) |*f| f.file.deinit(gpa);
        files.deinit(gpa);
    }
    try files.ensureTotalCapacity(gpa, missing.items.len);
    for (missing.items, 1..) |act, n| {
        log.info("Downloading {d}/{d}: activity {d} ({s})", .{ n, missing.items.len, act.id, &act.start.display() });
        var resp = try client.downloadOriginal(act.id);
        defer resp.deinit(gpa);
        const f = fileval.extract(gpa, resp.body, resp.content_disposition) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.fail("activity {d}: invalid download ({t})", .{ act.id, err });
                return error.DownloadFailed;
            },
        };
        files.appendAssumeCapacity(.{ .start = act.start, .file = f });
        log.info("  ok: {s}.{s} ({d} bytes)", .{ &act.key, f.ext, f.data.len });
    }
    log.info("Downloaded: {d}", .{files.items.len});

    // 6. Safe archive update.
    const total = try archive.writeUpdated(ctx, existing, files.items);
    if (existing != null) {
        log.info("ZIP update: {s} updated, {d} activities (+{d})", .{ archive.archive_name, total, files.items.len });
        return .updated;
    }
    log.info("ZIP update: {s} created, {d} activities", .{ archive.archive_name, total });
    return .created;
}
