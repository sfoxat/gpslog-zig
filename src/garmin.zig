//! Garmin Connect Personal API calls used by the synchronizer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Context = @import("context.zig").Context;
const auth = @import("auth.zig");
const http = @import("http.zig");
const transport = @import("transport.zig");
const timestamp = @import("timestamp.zig");

pub const activities_path = "/activitylist-service/activities/search/activities?start=0&limit=20";
pub const download_path = "/download-service/files/activity/";
pub const activity_limit = 20;

pub const Activity = struct {
    id: u64,
    start: timestamp.LocalTime,
    key: timestamp.Key,
};

pub const Error = error{
    Unauthorized,
    ApiRequestFailed,
    InvalidActivityList,
} || auth.Error;

pub const Client = struct {
    ctx: *const Context,
    auth: *auth.Auth,

    /// GET with bearer token. On HTTP 401 the token is renewed once and the
    /// request repeated once.
    fn authorizedGet(c: *Client, path: []const u8, accept: []const u8, max_body: usize, what: []const u8) Error!transport.Response {
        const ctx = c.ctx;
        const url = try std.mem.concat(ctx.gpa, u8, &.{ ctx.base_url, path });
        defer ctx.gpa.free(url);
        var renewed = false;
        while (true) {
            _ = try c.auth.ensure();
            var resp = try http.sendWithRetry(ctx, .{
                .method = .GET,
                .url = url,
                .authorization = c.auth.header.?,
                .accept = accept,
                .max_body = max_body,
            }, what);
            if (resp.status == 401) {
                resp.deinit(ctx.gpa);
                if (renewed) {
                    ctx.log.fail("{s}: still unauthorized (HTTP 401) after renewing the access token", .{what});
                    return error.Unauthorized;
                }
                ctx.log.warn("{s}: HTTP 401, renewing access token and retrying once", .{what});
                try c.auth.renew();
                renewed = true;
                continue;
            }
            if (!resp.ok()) {
                ctx.log.fail("{s}: HTTP {d}", .{ what, resp.status });
                resp.deinit(ctx.gpa);
                return error.ApiRequestFailed;
            }
            return resp;
        }
    }

    /// Latest 20 activities in API order. Caller owns the slice.
    pub fn latestActivities(c: *Client) Error![]Activity {
        const ctx = c.ctx;
        var resp = try c.authorizedGet(activities_path, "application/json", 16 * 1024 * 1024, "activity list");
        defer resp.deinit(ctx.gpa);
        return parseActivities(ctx.gpa, resp.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ctx.log.fail("activity list response is not valid ({t})", .{err});
                return error.InvalidActivityList;
            },
        };
    }

    /// Downloads the original activity file (usually a ZIP container).
    pub fn downloadOriginal(c: *Client, id: u64) Error!transport.Response {
        var buf: [64]u8 = undefined;
        const path = std.mem.print(&buf, download_path ++ "{d}", .{id}) catch unreachable;
        return c.authorizedGet(path, "application/zip, application/x-zip-compressed, application/octet-stream", 512 * 1024 * 1024, "activity download");
    }
};

/// Parses the activity search response: a JSON array of objects with
/// `activityId` and `startTimeLocal`. API order is preserved.
pub fn parseActivities(gpa: Allocator, body: []const u8) ![]Activity {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedJson,
    };
    defer parsed.deinit();
    const items = switch (parsed.value) {
        .array => |a| a.items,
        .object => |o| blk: {
            // Tolerate a wrapper object such as {"activityList":[...]}.
            const inner = o.get("activityList") orelse o.get("activities") orelse return error.NotAnArray;
            if (inner != .array) return error.NotAnArray;
            break :blk inner.array.items;
        },
        else => return error.NotAnArray,
    };
    if (items.len > activity_limit) return error.TooManyActivities;
    const out = try gpa.alloc(Activity, items.len);
    errdefer gpa.free(out);
    for (items, out) |item, *a| {
        if (item != .object) return error.ActivityNotAnObject;
        const id_v = item.object.get("activityId") orelse return error.MissingActivityId;
        const id: u64 = switch (id_v) {
            .integer => |i| if (i > 0) @intCast(i) else return error.InvalidActivityId,
            .number_string, .string => |s| std.fmt.parseInt(u64, s, 10) catch return error.InvalidActivityId,
            else => return error.InvalidActivityId,
        };
        if (id == 0) return error.InvalidActivityId;
        const ts_v = item.object.get("startTimeLocal") orelse return error.MissingStartTimeLocal;
        if (ts_v != .string) return error.InvalidStartTimeLocal;
        const start = timestamp.LocalTime.parse(ts_v.string) catch return error.InvalidStartTimeLocal;
        a.* = .{ .id = id, .start = start, .key = start.key() };
    }
    return out;
}

pub const Conflict = struct { a: Activity, b: Activity };

/// Returns the first pair of distinct activity IDs sharing a local start
/// timestamp, or null if all timestamps are unique. Repeated entries with the
/// same ID and timestamp are not conflicts. Same ID with different timestamps
/// is reported as a conflict as well (inconsistent API data).
pub fn findConflicts(gpa: Allocator, acts: []const Activity) Allocator.Error![]Conflict {
    var list: std.ArrayList(Conflict) = .empty;
    errdefer list.deinit(gpa);
    for (acts, 0..) |a, i| {
        for (acts[i + 1 ..]) |b| {
            const same_key = std.mem.eql(u8, &a.key, &b.key);
            if ((same_key and a.id != b.id) or (!same_key and a.id == b.id))
                try list.append(gpa, .{ .a = a, .b = b });
        }
    }
    return list.toOwnedSlice(gpa);
}

test "parse activity list" {
    const gpa = std.testing.allocator;
    const acts = try parseActivities(gpa,
        \\[{"activityId": 222, "startTimeLocal": "2026-12-09 07:30:00", "activityName": "Run"},
        \\ {"activityId": "111", "startTimeLocal": "2026-12-08 18:00:05"}]
    );
    defer gpa.free(acts);
    try std.testing.expectEqual(@as(usize, 2), acts.len);
    try std.testing.expectEqual(@as(u64, 222), acts[0].id);
    try std.testing.expectEqualStrings("2026/20261208_180005", &acts[1].key);
    try std.testing.expectError(error.MissingStartTimeLocal, parseActivities(gpa, "[{\"activityId\":1}]"));
    try std.testing.expectError(error.MalformedJson, parseActivities(gpa, "[{"));
}
