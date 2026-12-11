//! Bounded retries with exponential backoff for transient failures.

const std = @import("std");
const Context = @import("context.zig").Context;
const transport = @import("transport.zig");

pub const Error = error{
    NetworkFailure,
    InvalidUrl,
    ResponseTooLarge,
    OutOfMemory,
    Canceled,
};

fn isTransientStatus(status: u16) bool {
    return status == 408 or status == 429 or status == 500 or status == 502 or
        status == 503 or status == 504;
}

/// Sends `req`, retrying transient network errors and HTTP 408/429/5xx up to
/// `ctx.retry.max_attempts` times. Returns the final response (which may still
/// be a non-2xx status) or an error. `what` is a log label, never a secret.
pub fn sendWithRetry(ctx: *const Context, req: transport.Request, what: []const u8) Error!transport.Response {
    const max = @max(ctx.retry.max_attempts, 1);
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        const result = ctx.transport.send(ctx.gpa, req);
        if (result) |resp| {
            var r = resp;
            if (!isTransientStatus(r.status) or attempt >= max) return r;
            ctx.log.warn("{s}: HTTP {d} (attempt {d}/{d}), retrying", .{ what, r.status, attempt, max });
            r.deinit(ctx.gpa);
        } else |err| switch (err) {
            error.TransientNetwork => {
                if (attempt >= max) {
                    ctx.log.fail("{s}: network error after {d} attempts", .{ what, max });
                    return error.NetworkFailure;
                }
                ctx.log.warn("{s}: network error (attempt {d}/{d}), retrying", .{ what, attempt, max });
            },
            error.InvalidUrl => {
                ctx.log.fail("{s}: invalid URL", .{what});
                return error.InvalidUrl;
            },
            error.ResponseTooLarge => {
                ctx.log.fail("{s}: response too large", .{what});
                return error.ResponseTooLarge;
            },
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
        }
        const shift: u6 = @intCast(@min(attempt - 1, 20));
        ctx.sleeper.sleep(ctx.retry.base_backoff_ms << shift);
    }
}
