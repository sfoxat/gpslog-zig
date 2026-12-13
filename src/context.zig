//! Everything the synchronization needs from the outside world. Production
//! wiring lives in main.zig; tests substitute a mock transport, a fixed clock,
//! a recording sleeper and temporary directories.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Transport = @import("transport.zig").Transport;
const Log = @import("log.zig").Log;

pub const default_base_url = "https://personal.connectapi.garmin.com";
pub const default_archive_name = "gpslog.zip";

pub const Clock = struct {
    ctx: ?*anyopaque = null,
    nowFn: *const fn (ctx: ?*anyopaque) i64,

    pub fn now(c: Clock) i64 {
        return c.nowFn(c.ctx);
    }
};

pub const Sleeper = struct {
    ctx: ?*anyopaque = null,
    sleepFn: *const fn (ctx: ?*anyopaque, ms: u64) void,

    pub fn sleep(s: Sleeper, ms: u64) void {
        s.sleepFn(s.ctx, ms);
    }
};

pub const RetryPolicy = struct {
    /// Total attempts per request, including the first one.
    max_attempts: u32 = 4,
    /// Backoff before retry n is base_backoff_ms * 2^(n-1): 1 s, 2 s, 4 s.
    base_backoff_ms: u64 = 1000,
};

/// Deterministic failure injection used only by the automated tests to prove
/// that the existing archive survives late failures.
pub const Fault = enum { none, fail_before_replace, corrupt_temp_archive };

pub const Context = struct {
    gpa: Allocator,
    io: Io,
    /// Directory containing the archive (the current working directory).
    work_dir: Io.Dir,
    /// Archive file name relative to work_dir (default gpslog.zip).
    archive_name: []const u8 = default_archive_name,
    /// Directory for token.json; null disables the on-disk cache.
    cache_dir: ?[]const u8,
    /// GARMIN_PERSONAL_API_KEY. Never logged or persisted.
    api_key: ?[]const u8,
    base_url: []const u8 = default_base_url,
    transport: Transport,
    log: Log,
    clock: Clock,
    sleeper: Sleeper,
    retry: RetryPolicy = .{},
    fault: Fault = .none,
};
