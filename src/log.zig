//! Concise progress logging. Progress goes to `out`, warnings/errors to `err`.
//! Callers must never pass credentials or access tokens to these functions.

const std = @import("std");
const Io = std.Io;

pub const Log = struct {
    out: *Io.Writer,
    err: *Io.Writer,

    pub fn info(l: Log, comptime fmt: []const u8, args: anytype) void {
        l.out.print(fmt ++ "\n", args) catch {};
        l.out.flush() catch {};
    }

    pub fn warn(l: Log, comptime fmt: []const u8, args: anytype) void {
        l.out.flush() catch {};
        l.err.print("warning: " ++ fmt ++ "\n", args) catch {};
        l.err.flush() catch {};
    }

    pub fn fail(l: Log, comptime fmt: []const u8, args: anytype) void {
        l.out.flush() catch {};
        l.err.print("error: " ++ fmt ++ "\n", args) catch {};
        l.err.flush() catch {};
    }
};
