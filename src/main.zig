//! gpslog-sync: downloads original Garmin activity files via the Garmin
//! Connect Personal API and maintains ./gpslog.zip.

const std = @import("std");
const Io = std.Io;
const context = @import("context.zig");
const transport = @import("transport.zig");
const sync = @import("sync.zig");
const Log = @import("log.zig").Log;

const version = "1.0.0";
const usage =
    \\Usage: gpslog-sync [--help] [--version]
    \\
    \\Downloads the original files of your latest 20 Garmin activities and adds
    \\missing ones to ./gpslog.zip (YYYY/YYYYMMDD_HHMMSS.ext).
    \\
    \\Environment:
    \\  GARMIN_PERSONAL_API_KEY       Personal API key (needed when no valid cached token exists)
    \\  GARMIN_PERSONAL_API_BASE_URL  API base URL (default https://personal.connectapi.garmin.com)
    \\  XDG_CACHE_HOME                Token cache location (default ~/.cache)
    \\
;

pub fn main(init: std.process.Init) u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    var out_buf: [4096]u8 = undefined;
    var out_fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_fw: Io.File.Writer = .init(.stderr(), io, &err_buf);
    const log: Log = .{ .out = &out_fw.interface, .err = &err_fw.interface };

    const args = init.minimal.args.toSlice(arena) catch {
        log.fail("cannot read command line", .{});
        return 2;
    };
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            log.info("{s}", .{usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--version")) {
            log.info("gpslog-sync {s}", .{version});
            return 0;
        } else {
            log.fail("unknown argument '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
    }

    const env = init.environ_map;
    const api_key: ?[]const u8 = if (env.get("GARMIN_PERSONAL_API_KEY")) |k| blk: {
        const t = std.mem.trim(u8, k, " \t\r\n");
        break :blk if (t.len == 0) null else t;
    } else null;
    const base_url: []const u8 = if (env.get("GARMIN_PERSONAL_API_BASE_URL")) |u|
        std.mem.trimEnd(u8, u, "/")
    else
        context.default_base_url;
    const cache_dir = cacheDir(arena, env) catch null;

    var http: transport.HttpTransport = .init(gpa, io);
    defer http.deinit();
    http.client.initDefaultProxies(arena, env) catch {
        log.warn("ignoring invalid proxy environment variables", .{});
    };

    var io_copy = io;
    const ctx: context.Context = .{
        .gpa = gpa,
        .io = io,
        .work_dir = .cwd(),
        .cache_dir = cache_dir,
        .api_key = api_key,
        .base_url = base_url,
        .transport = http.transport(),
        .log = log,
        .clock = .{ .ctx = &io_copy, .nowFn = realNow },
        .sleeper = .{ .ctx = &io_copy, .sleepFn = realSleep },
    };

    _ = sync.run(&ctx) catch |err| {
        log.fail("synchronization aborted ({t}); gpslog.zip was not modified", .{err});
        return 1;
    };
    return 0;
}

/// $XDG_CACHE_HOME/gpslog-sync, or $HOME/.cache/gpslog-sync.
fn cacheDir(arena: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("XDG_CACHE_HOME")) |x| if (x.len > 0 and x[0] == '/')
        return try std.fs.path.join(arena, &.{ x, "gpslog-sync" });
    if (env.get("HOME")) |h| if (h.len > 0)
        return try std.fs.path.join(arena, &.{ h, ".cache", "gpslog-sync" });
    return null;
}

fn realNow(ctx: ?*anyopaque) i64 {
    const io: *Io = @ptrCast(@alignCast(ctx.?));
    return Io.Clock.real.now(io.*).toSeconds();
}

fn realSleep(ctx: ?*anyopaque, ms: u64) void {
    const io: *Io = @ptrCast(@alignCast(ctx.?));
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}
