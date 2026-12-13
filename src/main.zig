//! gpslog-sync: downloads original Garmin activity files via the Garmin
//! Connect Personal API and maintains a ZIP archive (default ./gpslog.zip).

const std = @import("std");
const Io = std.Io;
const context = @import("context.zig");
const transport = @import("transport.zig");
const sync = @import("sync.zig");
const Log = @import("log.zig").Log;

const version = "1.0.0";
const usage =
    \\Usage: gpslog-sync [--archive <path>] [--help] [--version]
    \\
    \\Downloads the original files of your latest 20 Garmin activities and adds
    \\missing ones to the ZIP archive (YYYY/YYYYMMDD_HHMMSS.ext).
    \\
    \\Options:
    \\  -a, --archive <path>  Archive to update (default: gpslog.zip in the current directory)
    \\  -h, --help            Show this help
    \\  --version             Show the version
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
    var archive_path: []const u8 = context.default_archive_name;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            log.info("{s}", .{usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--version")) {
            log.info("gpslog-sync {s}", .{version});
            return 0;
        } else if (std.mem.eql(u8, arg, "--archive") or std.mem.eql(u8, arg, "-a")) {
            i += 1;
            if (i >= args.len) {
                log.fail("missing path after '{s}'\n{s}", .{ arg, usage });
                return 2;
            }
            archive_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--archive=")) {
            archive_path = arg["--archive=".len..];
        } else {
            log.fail("unknown argument '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
    }

    const archive_name = std.fs.path.basename(archive_path);
    if (archive_name.len == 0) {
        log.fail("invalid archive path '{s}'", .{archive_path});
        return 2;
    }
    var work_dir: Io.Dir = .cwd();
    var work_dir_opened = false;
    if (std.fs.path.dirname(archive_path)) |dir| {
        work_dir = if (std.fs.path.isAbsolute(dir))
            Io.Dir.openDirAbsolute(io, dir, .{}) catch |err| {
                log.fail("cannot open archive directory '{s}' ({t})", .{ dir, err });
                return 2;
            }
        else
            Io.Dir.cwd().openDir(io, dir, .{}) catch |err| {
                log.fail("cannot open archive directory '{s}' ({t})", .{ dir, err });
                return 2;
            };
        work_dir_opened = true;
    }
    defer if (work_dir_opened) work_dir.close(io);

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
        .work_dir = work_dir,
        .archive_name = archive_name,
        .cache_dir = cache_dir,
        .api_key = api_key,
        .base_url = base_url,
        .transport = http.transport(),
        .log = log,
        .clock = .{ .ctx = &io_copy, .nowFn = realNow },
        .sleeper = .{ .ctx = &io_copy, .sleepFn = realSleep },
    };

    _ = sync.run(&ctx) catch |err| {
        log.fail("synchronization aborted ({t}); {s} was not modified", .{ err, archive_name });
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
