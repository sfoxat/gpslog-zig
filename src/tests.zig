//! Automated tests. The Garmin API is fully mocked; no account or network is needed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const io = testing.io;

const context = @import("context.zig");
const transport = @import("transport.zig");
const auth = @import("auth.zig");
const garmin = @import("garmin.zig");
const archive = @import("archive.zig");
const fileval = @import("fileval.zig");
const zip = @import("zip.zig");
const sync = @import("sync.zig");
const Log = @import("log.zig").Log;

test {
    _ = @import("timestamp.zig");
    _ = @import("zip.zig");
    _ = @import("fileval.zig");
    _ = @import("auth.zig");
    _ = @import("garmin.zig");
    _ = @import("transport.zig");
}

const api_key = "TEST-API-KEY-0123456789";
const now: i64 = 1_765_400_000; // fixed clock for all tests

// ---------------------------------------------------------------------------
// Mock Garmin API
// ---------------------------------------------------------------------------

const MockDownload = struct { status: u16 = 200, body: []const u8, cd: ?[]const u8 = null };

const Call = struct { method: transport.Method, path: []u8, auth: ?[]u8 };

const Mock = struct {
    gpa: Allocator,
    // Token endpoint behaviour.
    token_status: u16 = 200,
    token_exp: i64 = now + 86_400,
    issued: std.ArrayList([]u8) = .empty,
    /// Tokens accepted by the API in addition to issued ones (e.g. a cached token).
    extra_accepted: std.ArrayList([]u8) = .empty,
    /// When true the API rejects every token with 401.
    reject_all_tokens: bool = false,
    // Activity list.
    activities_status: u16 = 200,
    activities_body: []const u8 = "[]",
    // Downloads by activity id.
    downloads: std.AutoHashMapUnmanaged(u64, MockDownload) = .empty,
    // Failure injection.
    transient_failures: u32 = 0,
    // Observations.
    calls: std.ArrayList(Call) = .empty,
    in_flight: u32 = 0,
    max_in_flight: u32 = 0,

    fn deinit(m: *Mock) void {
        for (m.issued.items) |t| m.gpa.free(t);
        m.issued.deinit(m.gpa);
        for (m.extra_accepted.items) |t| m.gpa.free(t);
        m.extra_accepted.deinit(m.gpa);
        m.downloads.deinit(m.gpa);
        for (m.calls.items) |c| {
            m.gpa.free(c.path);
            if (c.auth) |a| m.gpa.free(a);
        }
        m.calls.deinit(m.gpa);
    }

    fn transportIface(m: *Mock) transport.Transport {
        return .{ .ctx = m, .sendFn = send };
    }

    fn count(m: *const Mock, prefix: []const u8) usize {
        var n: usize = 0;
        for (m.calls.items) |c| {
            if (std.mem.startsWith(u8, c.path, prefix)) n += 1;
        }
        return n;
    }

    fn downloadOrder(m: *const Mock, gpa: Allocator) ![]u64 {
        var list: std.ArrayList(u64) = .empty;
        for (m.calls.items) |c| if (std.mem.startsWith(u8, c.path, garmin.download_path)) {
            try list.append(gpa, try std.fmt.parseInt(u64, c.path[garmin.download_path.len..], 10));
        };
        return list.toOwnedSlice(gpa);
    }

    fn accepts(m: *const Mock, header: ?[]const u8) bool {
        if (m.reject_all_tokens) return false;
        const h = header orelse return false;
        if (!std.mem.startsWith(u8, h, "Bearer ")) return false;
        const t = h["Bearer ".len..];
        for (m.issued.items) |x| if (std.mem.eql(u8, x, t)) return true;
        for (m.extra_accepted.items) |x| if (std.mem.eql(u8, x, t)) return true;
        return false;
    }

    fn send(ctx: *anyopaque, gpa: Allocator, req: transport.Request) transport.SendError!transport.Response {
        const m: *Mock = @ptrCast(@alignCast(ctx));
        m.in_flight += 1;
        m.max_in_flight = @max(m.max_in_flight, m.in_flight);
        defer m.in_flight -= 1;

        if (!std.mem.startsWith(u8, req.url, base_url)) return error.InvalidUrl;
        const path = req.url[base_url.len..];
        m.calls.append(m.gpa, .{
            .method = req.method,
            .path = m.gpa.dupe(u8, path) catch return error.OutOfMemory,
            .auth = if (req.authorization) |a| (m.gpa.dupe(u8, a) catch return error.OutOfMemory) else null,
        }) catch return error.OutOfMemory;

        if (m.transient_failures > 0) {
            m.transient_failures -= 1;
            return error.TransientNetwork;
        }

        if (std.mem.eql(u8, path, auth.token_path)) {
            if (req.method != .POST) return respond(gpa, 405, "");
            if (req.authorization == null or !std.mem.eql(u8, req.authorization.?, "ApiKey " ++ api_key))
                return respond(gpa, 401, "bad key");
            if (m.token_status != 200) return respond(gpa, m.token_status, "");
            const jwt = auth.makeJwt(m.gpa, m.token_exp) catch return error.OutOfMemory;
            defer m.gpa.free(jwt);
            const tok = std.mem.concat(m.gpa, u8, &.{ jwt, "n", &.{@intCast('a' + m.issued.items.len)} }) catch return error.OutOfMemory;
            m.issued.append(m.gpa, tok) catch return error.OutOfMemory;
            return respond(gpa, 200, tok);
        }

        if (!m.accepts(req.authorization)) return respond(gpa, 401, "");

        if (std.mem.eql(u8, path, garmin.activities_path))
            return respond(gpa, m.activities_status, m.activities_body);

        if (std.mem.startsWith(u8, path, garmin.download_path)) {
            const id = std.fmt.parseInt(u64, path[garmin.download_path.len..], 10) catch return respond(gpa, 400, "");
            const d = m.downloads.get(id) orelse return respond(gpa, 404, "");
            var r = try respond(gpa, d.status, d.body);
            if (d.cd) |cd| r.content_disposition = gpa.dupe(u8, cd) catch return error.OutOfMemory;
            return r;
        }
        return respond(gpa, 404, "");
    }

    fn respond(gpa: Allocator, status: u16, body: []const u8) transport.SendError!transport.Response {
        return .{ .status = status, .body = gpa.dupe(u8, body) catch return error.OutOfMemory };
    }
};

const base_url = "https://garmin.test";

// ---------------------------------------------------------------------------
// Test harness: temporary working/cache directories and captured logs
// ---------------------------------------------------------------------------

const Harness = struct {
    gpa: Allocator,
    tmp: testing.TmpDir,
    mock: Mock,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    cache_path: []u8,
    archive_name: []const u8 = context.default_archive_name,
    sleeps: std.ArrayList(u64) = .empty,
    api_key: ?[]const u8 = api_key,
    fault: context.Fault = .none,
    activities_json: ?[]u8 = null,
    owned: std.ArrayList([]u8) = .empty,

    fn init(h: *Harness) !void {
        const gpa = testing.allocator;
        h.* = .{
            .gpa = gpa,
            .tmp = testing.tmpDir(.{ .iterate = true }),
            .mock = .{ .gpa = gpa },
            .out = .init(gpa),
            .err = .init(gpa),
            .cache_path = undefined,
        };
        h.cache_path = try gpa.print(".zig-cache/tmp/{s}/cache", .{&h.tmp.sub_path});
    }

    fn deinit(h: *Harness) void {
        h.mock.deinit();
        h.out.deinit();
        h.err.deinit();
        h.gpa.free(h.cache_path);
        h.sleeps.deinit(h.gpa);
        h.tmp.cleanup();
    }

    fn fixedNow(_: ?*anyopaque) i64 {
        return now;
    }

    fn recordSleep(p: ?*anyopaque, ms: u64) void {
        const h: *Harness = @ptrCast(@alignCast(p.?));
        h.sleeps.append(h.gpa, ms) catch {};
    }

    fn makeCtx(h: *Harness) context.Context {
        return .{
            .gpa = h.gpa,
            .io = io,
            .work_dir = h.tmp.dir,
            .archive_name = h.archive_name,
            .cache_dir = h.cache_path,
            .api_key = h.api_key,
            .base_url = base_url,
            .transport = h.mock.transportIface(),
            .log = .{ .out = &h.out.writer, .err = &h.err.writer },
            .clock = .{ .nowFn = fixedNow },
            .sleeper = .{ .ctx = h, .sleepFn = recordSleep },
            .fault = h.fault,
        };
    }

    fn run(h: *Harness) sync.Error!sync.Outcome {
        const c = h.makeCtx();
        const result = sync.run(&c);
        h.expectNoSecretsInLogs() catch @panic("secret leaked into logs");
        return result;
    }

    fn expectNoSecretsInLogs(h: *Harness) !void {
        for ([_][]const u8{ h.out.written(), h.err.written() }) |text| {
            try testing.expect(std.mem.find(u8, text, api_key) == null);
            try testing.expect(std.mem.find(u8, text, "eyJ") == null); // JWT prefix
            for (h.mock.issued.items) |t| try testing.expect(std.mem.find(u8, text, t) == null);
        }
    }

    fn outContains(h: *Harness, s: []const u8) bool {
        return std.mem.find(u8, h.out.written(), s) != null;
    }

    fn errContains(h: *Harness, s: []const u8) bool {
        return std.mem.find(u8, h.err.written(), s) != null;
    }

    /// Activity list JSON from (id, startTimeLocal) pairs.
    fn setActivities(h: *Harness, acts: []const struct { u64, []const u8 }) !void {
        var w: Io.Writer.Allocating = .init(h.gpa);
        defer w.deinit();
        try w.writer.writeAll("[");
        for (acts, 0..) |a, i| {
            if (i > 0) try w.writer.writeAll(",");
            try w.writer.print("{{\"activityId\":{d},\"activityName\":\"Run\",\"startTimeLocal\":\"{s}\",\"startTimeGMT\":\"x\"}}", .{ a[0], a[1] });
        }
        try w.writer.writeAll("]");
        h.activities_json = try w.toOwnedSlice();
        h.mock.activities_body = h.activities_json.?;
    }

    /// Registers a ZIP container download holding one FIT file for `id`.
    fn addFitDownload(h: *Harness, id: u64) !void {
        const fit = try h.fitFor(id);
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "{d}_ACTIVITY.fit", .{id});
        const z = try zip.buildInMemory(h.gpa, &.{.{ name, fit }});
        try h.keep(z);
        try h.mock.downloads.put(h.gpa, id, .{ .body = z });
    }

    fn addRawDownload(h: *Harness, id: u64, body: []const u8, cd: ?[]const u8) !void {
        try h.mock.downloads.put(h.gpa, id, .{ .body = body, .cd = cd });
    }

    fn fitFor(h: *Harness, id: u64) ![]u8 {
        var buf: [64]u8 = undefined;
        const payload = try std.mem.print(&buf, "activity-{d}-records-records-records", .{id});
        const fit = try fileval.makeFit(h.gpa, payload);
        try h.keep(fit);
        return fit;
    }

    fn keep(h: *Harness, b: []u8) !void {
        try h.owned.append(h.gpa, b);
    }

    fn freeOwned(h: *Harness) void {
        for (h.owned.items) |b| h.gpa.free(b);
        h.owned.deinit(h.gpa);
        if (h.activities_json) |j| h.gpa.free(j);
    }

    fn writeArchive(h: *Harness, files: []const struct { []const u8, []const u8 }) !void {
        const z = try zip.buildInMemory(h.gpa, files);
        defer h.gpa.free(z);
        try h.tmp.dir.writeFile(io, .{ .sub_path = h.archive_name, .data = z });
    }

    fn readArchiveBytes(h: *Harness) ![]u8 {
        return h.tmp.dir.readFileAlloc(io, h.archive_name, h.gpa, .limited(64 << 20));
    }

    fn archiveExists(h: *Harness) bool {
        h.tmp.dir.access(io, h.archive_name, .{}) catch return false;
        return true;
    }

    /// Returns sorted entry names of gpslog.zip after a full validation.
    fn archiveNames(h: *Harness) ![][]u8 {
        const bytes = try h.readArchiveBytes();
        defer h.gpa.free(bytes);
        var out_sink: Io.Writer.Allocating = .init(h.gpa);
        defer out_sink.deinit();
        const c = h.makeCtx();
        var v = try archive.validate(&c, .{ .bytes = bytes }, "check");
        defer v.deinit(h.gpa);
        var names: std.ArrayList([]u8) = .empty;
        for (v.zip.entries) |e| try names.append(h.gpa, try h.gpa.dupe(u8, e.name));
        return names.toOwnedSlice(h.gpa);
    }

    fn archiveEntry(h: *Harness, name: []const u8) ![]u8 {
        const bytes = try h.readArchiveBytes();
        defer h.gpa.free(bytes);
        var z = try zip.Archive.open(h.gpa, .{ .bytes = bytes });
        defer z.deinit();
        for (z.entries) |e| if (std.mem.eql(u8, e.name, name)) return zip.readEntry(h.gpa, .{ .bytes = bytes }, e);
        return error.FileNotFound;
    }

    fn expectNoTempFiles(h: *Harness) !void {
        var prefix_buf: [80]u8 = undefined;
        const prefix = try std.mem.print(&prefix_buf, ".{s}.tmp-", .{h.archive_name});
        var it = h.tmp.dir.iterate();
        while (try it.next(io)) |e| {
            try testing.expect(!std.mem.startsWith(u8, e.name, prefix));
        }
    }
};

fn freeNames(gpa: Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

fn setup(h: *Harness) !void {
    try h.init();
}

fn teardown(h: *Harness) void {
    h.freeOwned();
    h.deinit();
}

const three = [_]struct { u64, []const u8 }{
    .{ 303, "2026-12-10 18:15:00" },
    .{ 302, "2026-12-09 07:30:00" },
    .{ 301, "2026-12-08 06:00:01" },
};

fn addThreeDownloads(h: *Harness) !void {
    for (three) |a| try h.addFitDownload(a[0]);
}

// ---------------------------------------------------------------------------
// Authentication and token cache
// ---------------------------------------------------------------------------

test "token: obtained, cached with 0600, reused without API key" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{});

    try testing.expectEqual(sync.Outcome.no_activities, try h.run());
    try testing.expectEqual(@as(usize, 1), h.mock.count(auth.token_path));
    try testing.expect(h.outContains("Authentication: renewed access token"));

    // token.json exists, is private, contains the token but never the API key.
    var cache = try Io.Dir.cwd().openDir(io, h.cache_path, .{});
    defer cache.close(io);
    const st = try cache.statFile(io, auth.cache_file_name, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    const cached = try cache.readFileAlloc(io, auth.cache_file_name, h.gpa, .limited(65536));
    defer h.gpa.free(cached);
    try testing.expect(std.mem.find(u8, cached, api_key) == null);
    try testing.expect(std.mem.find(u8, cached, h.mock.issued.items[0]) != null);

    // Second run: cached token, no API key in the environment.
    h.api_key = null;
    h.out.clearRetainingCapacity();
    try testing.expectEqual(sync.Outcome.no_activities, try h.run());
    try testing.expectEqual(@as(usize, 1), h.mock.count(auth.token_path));
    try testing.expect(h.outContains("Authentication: using cached access token"));
}

test "token: expired cache is renewed" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{});

    try Io.Dir.cwd().createDirPath(io, h.cache_path);
    var cache = try Io.Dir.cwd().openDir(io, h.cache_path, .{});
    defer cache.close(io);
    const expired = try h.gpa.print("{{\"access_token\":\"old-token\",\"expires_at\":{d},\"base_url\":\"{s}\"}}", .{ now - 10, base_url });
    defer h.gpa.free(expired);
    try cache.writeFile(io, .{ .sub_path = auth.cache_file_name, .data = expired });

    _ = try h.run();
    try testing.expect(h.outContains("cached access token expired"));
    try testing.expectEqual(@as(usize, 1), h.mock.count(auth.token_path));
    const updated = try cache.readFileAlloc(io, auth.cache_file_name, h.gpa, .limited(65536));
    defer h.gpa.free(updated);
    try testing.expect(std.mem.find(u8, updated, "old-token") == null);

    // A token expiring within the safety margin also counts as expired.
    try testing.expect(auth.expiry_skew_s > 0);
}

test "token: expired cache without API key fails cleanly" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{});
    h.api_key = null;
    try testing.expectError(error.MissingApiKey, h.run());
    try testing.expect(h.errContains("GARMIN_PERSONAL_API_KEY is not set"));
    try testing.expectEqual(@as(usize, 0), h.mock.calls.items.len);
}

test "token: invalid cache file is ignored with a warning" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{});
    try Io.Dir.cwd().createDirPath(io, h.cache_path);
    var cache = try Io.Dir.cwd().openDir(io, h.cache_path, .{});
    defer cache.close(io);
    try cache.writeFile(io, .{ .sub_path = auth.cache_file_name, .data = "{not json" });
    try testing.expectEqual(sync.Outcome.no_activities, try h.run());
    try testing.expect(h.errContains("ignoring invalid token cache"));
    try testing.expectEqual(@as(usize, 1), h.mock.count(auth.token_path));
}

test "token: HTTP 401 renews the token and retries exactly once" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{});

    // A cached, unexpired token that the server has revoked.
    try Io.Dir.cwd().createDirPath(io, h.cache_path);
    var cache = try Io.Dir.cwd().openDir(io, h.cache_path, .{});
    defer cache.close(io);
    const c = try h.gpa.print("{{\"access_token\":\"revoked\",\"expires_at\":{d},\"base_url\":\"{s}\"}}", .{ now + 7200, base_url });
    defer h.gpa.free(c);
    try cache.writeFile(io, .{ .sub_path = auth.cache_file_name, .data = c });

    try testing.expectEqual(sync.Outcome.no_activities, try h.run());
    try testing.expect(h.outContains("using cached access token"));
    try testing.expect(h.errContains("HTTP 401, renewing access token"));
    try testing.expectEqual(@as(usize, 1), h.mock.count(auth.token_path));
    try testing.expectEqual(@as(usize, 2), h.mock.count(garmin.activities_path));
}

test "token: persistent 401 aborts after one renewal" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{});
    h.mock.reject_all_tokens = true;
    try testing.expectError(error.Unauthorized, h.run());
    // initial token + one renewal; two list attempts.
    try testing.expectEqual(@as(usize, 2), h.mock.count(auth.token_path));
    try testing.expectEqual(@as(usize, 2), h.mock.count(garmin.activities_path));
}

test "token: rejected API key is a fatal error" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    h.api_key = "WRONG-KEY";
    try testing.expectError(error.InvalidApiKey, h.run());
}

test "token: cache write failure is only a warning" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    // Make the cache directory path unusable: a regular file sits in its place.
    try h.tmp.dir.writeFile(io, .{ .sub_path = "cache", .data = "x" });

    try testing.expectEqual(sync.Outcome.created, try h.run());
    try testing.expect(h.errContains("could not write token cache"));
    try testing.expect(h.archiveExists());
}

// ---------------------------------------------------------------------------
// Activity retrieval and validation
// ---------------------------------------------------------------------------

test "empty Garmin response exits successfully without touching the archive" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{});
    // A corrupted archive would fail validation if it were accessed.
    try h.tmp.dir.writeFile(io, .{ .sub_path = context.default_archive_name, .data = "garbage" });
    try testing.expectEqual(sync.Outcome.no_activities, try h.run());
    try testing.expect(h.outContains("No new activities"));
    const bytes = try h.readArchiveBytes();
    defer h.gpa.free(bytes);
    try testing.expectEqualStrings("garbage", bytes);
}

test "duplicate activity timestamps abort before archive access and downloads" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{
        .{ 501, "2026-12-10 18:15:00" },
        .{ 502, "2026-12-09 07:30:00" },
        .{ 503, "2026-12-09 07:30:00" },
    });
    try testing.expectError(error.DuplicateTimestamps, h.run());
    try testing.expect(h.errContains("activities 502 (2026-12-09 07:30:00) and 503 (2026-12-09 07:30:00)"));
    try testing.expectEqual(@as(usize, 0), h.mock.count(garmin.download_path));
    try testing.expect(!h.archiveExists());
}

test "same activity listed twice is not a conflict" {
    const gpa = testing.allocator;
    const acts = try garmin.parseActivities(gpa,
        \\[{"activityId":7,"startTimeLocal":"2026-12-09 07:30:00"},{"activityId":7,"startTimeLocal":"2026-12-09 07:30:00"}]
    );
    defer gpa.free(acts);
    const c = try garmin.findConflicts(gpa, acts);
    defer gpa.free(c);
    try testing.expectEqual(@as(usize, 0), c.len);
}

test "malformed activity list aborts" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    h.mock.activities_body = "[{\"activityId\":1}]";
    try testing.expectError(error.InvalidActivityList, h.run());
}

// ---------------------------------------------------------------------------
// Archive states
// ---------------------------------------------------------------------------

test "missing archive: initial synchronization creates gpslog.zip" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);

    try testing.expectEqual(sync.Outcome.created, try h.run());
    const names = try h.archiveNames();
    defer freeNames(h.gpa, names);
    try testing.expectEqual(@as(usize, 3), names.len);
    // Added in chronological order.
    try testing.expectEqualStrings("2026/20261208_060001.fit", names[0]);
    try testing.expectEqualStrings("2026/20261209_073000.fit", names[1]);
    try testing.expectEqualStrings("2026/20261210_181500.fit", names[2]);
    // Contents are the original bytes.
    const data = try h.archiveEntry("2026/20261209_073000.fit");
    defer h.gpa.free(data);
    try testing.expectEqualSlices(u8, try h.fitFor(302), data);
    try testing.expect(h.outContains("initial synchronization"));
    try testing.expect(h.outContains("ZIP update: gpslog.zip created, 3 activities"));
    try h.expectNoTempFiles();
}

test "custom archive name is created and updated" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    h.archive_name = "activities.zip";
    try h.setActivities(&.{ three[1], three[2] });
    try addThreeDownloads(&h);

    try testing.expectEqual(sync.Outcome.created, try h.run());
    try testing.expect(h.archiveExists());
    try testing.expect(h.outContains("ZIP update: activities.zip created, 2 activities"));
    // The default archive is not touched.
    try testing.expectError(error.FileNotFound, h.tmp.dir.access(io, context.default_archive_name, .{}));

    h.gpa.free(h.activities_json.?);
    h.activities_json = null;
    try h.setActivities(&three);
    try testing.expectEqual(sync.Outcome.updated, try h.run());
    try testing.expect(h.outContains("ZIP update: activities.zip updated, 3 activities (+1)"));
    const names = try h.archiveNames();
    defer freeNames(h.gpa, names);
    try testing.expectEqual(@as(usize, 3), names.len);
    try h.expectNoTempFiles();
}

test "empty archive file is rejected" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    try h.tmp.dir.writeFile(io, .{ .sub_path = context.default_archive_name, .data = "" });
    try testing.expectError(error.ArchiveEmpty, h.run());
    try testing.expectEqual(@as(usize, 0), h.mock.count(garmin.download_path));
}

test "archive without entries is rejected" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try h.writeArchive(&.{});
    try testing.expectError(error.ArchiveEmpty, h.run());
    try testing.expectEqual(@as(usize, 0), h.mock.count(garmin.download_path));
}

test "corrupted archives are rejected and preserved" {
    const cases = [_]enum { garbage, truncated, crc }{ .garbage, .truncated, .crc };
    for (cases) |case| {
        var h: Harness = undefined;
        try setup(&h);
        defer teardown(&h);
        try h.setActivities(&three);
        try addThreeDownloads(&h);
        const fit = try h.fitFor(302);
        const good = try zip.buildInMemory(h.gpa, &.{.{ "2026/20261209_073000.fit", fit }});
        defer h.gpa.free(good);
        const bad: []u8 = switch (case) {
            .garbage => try h.gpa.dupe(u8, "PK\x03\x04 this is not really a zip archive"),
            .truncated => try h.gpa.dupe(u8, good[0 .. good.len - 10]),
            .crc => blk: {
                const b = try h.gpa.dupe(u8, good);
                b[30 + 24 + 1] ^= 0x55; // inside the entry data
                break :blk b;
            },
        };
        defer h.gpa.free(bad);
        try h.tmp.dir.writeFile(io, .{ .sub_path = context.default_archive_name, .data = bad });

        try testing.expectError(error.ArchiveCorrupt, h.run());
        try testing.expectEqual(@as(usize, 0), h.mock.count(garmin.download_path));
        const after = try h.readArchiveBytes();
        defer h.gpa.free(after);
        try testing.expectEqualSlices(u8, bad, after);
        try h.expectNoTempFiles();
    }
}

test "archive with duplicate timestamps (different extensions) is rejected" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    const fit = try h.fitFor(302);
    try h.writeArchive(&.{ .{ "2026/20261209_073000.fit", fit }, .{ "2026/20261209_073000.gpx", "<gpx/>" } });
    try testing.expectError(error.ArchiveDuplicateTimestamp, h.run());
}

test "archive with foreign entries is rejected" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try h.writeArchive(&.{.{ "notes.txt", "hello" }});
    try testing.expectError(error.ArchiveUnexpectedEntry, h.run());
}

// ---------------------------------------------------------------------------
// Continuity and duplicate detection
// ---------------------------------------------------------------------------

test "continuity success: only missing activities are downloaded" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    const old = try h.fitFor(301);
    try h.writeArchive(&.{ .{ "2026/20261201_120000.fit", "x" ++ "" }, .{ "2026/20261208_060001.fit", old } });

    try testing.expectEqual(sync.Outcome.updated, try h.run());
    try testing.expect(h.outContains("Continuity: OK (1 of 3"));
    try testing.expect(h.outContains("Existing: 1, missing: 2"));
    try testing.expect(h.outContains("Downloaded: 2"));
    const order = try h.mock.downloadOrder(h.gpa);
    defer h.gpa.free(order);
    try testing.expectEqualSlices(u64, &.{ 303, 302 }, order);

    const names = try h.archiveNames();
    defer freeNames(h.gpa, names);
    try testing.expectEqual(@as(usize, 4), names.len);
    try testing.expectEqualStrings("2026/20261201_120000.fit", names[0]);
    try testing.expectEqualStrings("2026/20261208_060001.fit", names[1]);
    try testing.expectEqualStrings("2026/20261209_073000.fit", names[2]);
    try testing.expectEqualStrings("2026/20261210_181500.fit", names[3]);
}

test "continuity failure aborts before downloading" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    try h.writeArchive(&.{.{ "2025/20250101_100000.fit", "old" }});
    const before = try h.readArchiveBytes();
    defer h.gpa.free(before);

    try testing.expectError(error.ContinuityBroken, h.run());
    try testing.expect(h.errContains("continuity check failed"));
    try testing.expectEqual(@as(usize, 0), h.mock.count(garmin.download_path));
    const after = try h.readArchiveBytes();
    defer h.gpa.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

test "duplicate detection ignores file extensions" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    // Same timestamps archived with different extensions.
    try h.writeArchive(&.{
        .{ "2026/20261208_060001.gpx", "<gpx/>" },
        .{ "2026/20261209_073000.TCX", "<TrainingCenterDatabase/>" },
        .{ "2026/20261210_181500.fit", try h.fitFor(303) },
    });
    const before = try h.readArchiveBytes();
    defer h.gpa.free(before);
    try testing.expectEqual(sync.Outcome.up_to_date, try h.run());
    try testing.expect(h.outContains("All activities already archived"));
    try testing.expectEqual(@as(usize, 0), h.mock.count(garmin.download_path));
    const after = try h.readArchiveBytes();
    defer h.gpa.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

// ---------------------------------------------------------------------------
// Downloads
// ---------------------------------------------------------------------------

test "original raw files keep their bytes and extension" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{ .{ 11, "2026-03-01 10:00:00" }, .{ 12, "2026-02-01 09:00:00" } });
    const fit = try h.fitFor(11);
    try h.addRawDownload(11, fit, "attachment; filename=\"11_ACTIVITY.fit\"");
    const gpx = "<?xml version=\"1.0\"?>\n<gpx version=\"1.1\"><trk/></gpx>\n";
    try h.addRawDownload(12, gpx, "attachment; filename=12.gpx");

    try testing.expectEqual(sync.Outcome.created, try h.run());
    const a = try h.archiveEntry("2026/20260301_100000.fit");
    defer h.gpa.free(a);
    try testing.expectEqualSlices(u8, fit, a);
    const b = try h.archiveEntry("2026/20260201_090000.gpx");
    defer h.gpa.free(b);
    try testing.expectEqualSlices(u8, gpx, b);
}

test "download container with one file (plus directory entry) is accepted" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{.{ 21, "2026-05-05 05:05:05" }});
    const fit = try h.fitFor(21);
    const z = try zip.buildInMemory(h.gpa, &.{ .{ "dir/", "" }, .{ "dir/21_ACTIVITY.FIT", fit } });
    try h.keep(z);
    try h.mock.downloads.put(h.gpa, 21, .{ .body = z });
    try testing.expectEqual(sync.Outcome.created, try h.run());
    const names = try h.archiveNames();
    defer freeNames(h.gpa, names);
    try testing.expectEqualStrings("2026/20260505_050505.FIT", names[0]);
}

test "download container with zero files aborts" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{.{ 31, "2026-05-05 05:05:05" }});
    const z = try zip.buildInMemory(h.gpa, &.{});
    try h.keep(z);
    try h.mock.downloads.put(h.gpa, 31, .{ .body = z });
    try testing.expectError(error.DownloadFailed, h.run());
    try testing.expect(h.errContains("ContainerEmpty"));
    try testing.expect(!h.archiveExists());
    try h.expectNoTempFiles();
}

test "download container with multiple files aborts" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&.{.{ 41, "2026-05-05 05:05:05" }});
    const fit = try h.fitFor(41);
    const z = try zip.buildInMemory(h.gpa, &.{ .{ "41_ACTIVITY.fit", fit }, .{ "41_extra.fit", fit } });
    try h.keep(z);
    try h.mock.downloads.put(h.gpa, 41, .{ .body = z });
    try testing.expectError(error.DownloadFailed, h.run());
    try testing.expect(h.errContains("ContainerMultipleFiles"));
    try testing.expect(!h.archiveExists());
}

test "invalid downloaded files abort synchronization" {
    const bodies = [_][]const u8{ "", "\x0e\x10\x00\x00\x10\x00\x00\x00.FIT broken", "random bytes" };
    for (bodies) |body| {
        var h: Harness = undefined;
        try setup(&h);
        defer teardown(&h);
        try h.setActivities(&.{.{ 51, "2026-05-05 05:05:05" }});
        try h.addRawDownload(51, body, if (body.len > 0 and body[8] == '.') "attachment; filename=a.fit" else null);
        try testing.expectError(error.DownloadFailed, h.run());
        try testing.expect(!h.archiveExists());
    }
}

test "downloads are sequential, in API order, and all precede the archive write" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    // The last download fails: nothing may be written.
    h.mock.downloads.getPtr(301).?.status = 404;
    try testing.expectError(error.ApiRequestFailed, h.run());
    try testing.expectEqual(@as(u32, 1), h.mock.max_in_flight);
    const order = try h.mock.downloadOrder(h.gpa);
    defer h.gpa.free(order);
    try testing.expectEqualSlices(u64, &.{ 303, 302, 301 }, order);
    try testing.expect(!h.archiveExists());
    try h.expectNoTempFiles();
}

test "transient network errors are retried with bounded backoff" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    h.mock.transient_failures = 2;
    try testing.expectEqual(sync.Outcome.created, try h.run());
    try testing.expectEqualSlices(u64, &.{ 1000, 2000 }, h.sleeps.items);
}

test "persistent server errors give up after max attempts and keep the archive" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    try h.writeArchive(&.{.{ "2026/20261208_060001.fit", try h.fitFor(301) }});
    const before = try h.readArchiveBytes();
    defer h.gpa.free(before);
    h.mock.downloads.getPtr(302).?.status = 503;

    try testing.expectError(error.ApiRequestFailed, h.run());
    try testing.expectEqualSlices(u64, &.{ 1000, 2000, 4000 }, h.sleeps.items);
    const after = try h.readArchiveBytes();
    defer h.gpa.free(after);
    try testing.expectEqualSlices(u8, before, after);
    try h.expectNoTempFiles();
}

// ---------------------------------------------------------------------------
// ZIP updates, integrity, atomic replacement, failure recovery
// ---------------------------------------------------------------------------

test "incremental updates preserve existing entries byte for byte" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    // Run 1: two activities.
    try h.setActivities(&.{ three[1], three[2] });
    try addThreeDownloads(&h);
    try testing.expectEqual(sync.Outcome.created, try h.run());
    const first = try h.readArchiveBytes();
    defer h.gpa.free(first);

    // Run 2: a new activity appears at the top of the list.
    h.gpa.free(h.activities_json.?);
    h.activities_json = null;
    try h.setActivities(&three);
    try testing.expectEqual(sync.Outcome.updated, try h.run());
    const second = try h.readArchiveBytes();
    defer h.gpa.free(second);
    // The old archive's entry region is reproduced exactly (raw copy).
    var z1 = try zip.Archive.open(h.gpa, .{ .bytes = first });
    defer z1.deinit();
    const cd_start = z1.entries[z1.entries.len - 1].data_offset + z1.entries[z1.entries.len - 1].compressed_size;
    try testing.expectEqualSlices(u8, first[0..@intCast(cd_start)], second[0..@intCast(cd_start)]);

    const names = try h.archiveNames();
    defer freeNames(h.gpa, names);
    try testing.expectEqual(@as(usize, 3), names.len);
    try testing.expect(h.outContains("ZIP update: gpslog.zip updated, 3 activities (+1)"));

    // Run 3: nothing new, archive untouched.
    try testing.expectEqual(sync.Outcome.up_to_date, try h.run());
    const third = try h.readArchiveBytes();
    defer h.gpa.free(third);
    try testing.expectEqualSlices(u8, second, third);
}

test "archive is replaced atomically (old handle still sees the old file)" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    try h.writeArchive(&.{.{ "2026/20261208_060001.fit", try h.fitFor(301) }});
    const before = try h.readArchiveBytes();
    defer h.gpa.free(before);
    const old_handle = try h.tmp.dir.openFile(io, context.default_archive_name, .{});
    defer old_handle.close(io);

    try testing.expectEqual(sync.Outcome.updated, try h.run());
    // The previously opened inode is untouched: replacement happened by rename.
    const buf = try h.gpa.alloc(u8, before.len + 16);
    defer h.gpa.free(buf);
    const n = try old_handle.readPositionalAll(io, buf, 0);
    try testing.expectEqualSlices(u8, before, buf[0..n]);
    try h.expectNoTempFiles();
}

test "failure before replacement preserves the archive and removes the temp file" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    try h.writeArchive(&.{.{ "2026/20261208_060001.fit", try h.fitFor(301) }});
    const before = try h.readArchiveBytes();
    defer h.gpa.free(before);

    h.fault = .fail_before_replace;
    try testing.expectError(error.InjectedFailure, h.run());
    const after = try h.readArchiveBytes();
    defer h.gpa.free(after);
    try testing.expectEqualSlices(u8, before, after);
    try h.expectNoTempFiles();
}

test "corrupted temporary archive is never installed" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    try h.writeArchive(&.{.{ "2026/20261208_060001.fit", try h.fitFor(301) }});
    const before = try h.readArchiveBytes();
    defer h.gpa.free(before);

    h.fault = .corrupt_temp_archive;
    try testing.expectError(error.ArchiveVerificationFailed, h.run());
    const after = try h.readArchiveBytes();
    defer h.gpa.free(after);
    try testing.expectEqualSlices(u8, before, after);
    try h.expectNoTempFiles();
}

test "failed initial synchronization leaves no archive behind" {
    var h: Harness = undefined;
    try setup(&h);
    defer teardown(&h);
    try h.setActivities(&three);
    try addThreeDownloads(&h);
    h.fault = .corrupt_temp_archive;
    try testing.expectError(error.ArchiveVerificationFailed, h.run());
    try testing.expect(!h.archiveExists());
    try h.expectNoTempFiles();
}
