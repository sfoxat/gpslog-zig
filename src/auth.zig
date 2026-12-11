//! Personal API authentication with an on-disk access token cache.
//!
//! token.json stores only the access token, its expiration (Unix seconds) and
//! the API base URL. The API key itself is never written anywhere.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Context = @import("context.zig").Context;
const http = @import("http.zig");

pub const token_path = "/personalapitoken-service/personal-api/personal-api-key/token";
pub const cache_file_name = "token.json";
/// Tokens are treated as expired this many seconds early to avoid using a
/// token that expires mid-run.
pub const expiry_skew_s: i64 = 60;

pub const Source = enum { cached, renewed };

pub const Error = error{
    MissingApiKey,
    InvalidApiKey,
    TokenEndpointFailed,
    InvalidTokenResponse,
} || http.Error;

pub const Auth = struct {
    ctx: *const Context,
    token: ?[]u8 = null,
    expires_at: i64 = 0,
    /// "Bearer <token>" header value, kept alongside the token.
    header: ?[]u8 = null,

    pub fn deinit(a: *Auth) void {
        a.clear();
    }

    fn clear(a: *Auth) void {
        const gpa = a.ctx.gpa;
        if (a.token) |t| {
            std.crypto.secureZero(u8, t);
            gpa.free(t);
        }
        if (a.header) |h| {
            std.crypto.secureZero(u8, h);
            gpa.free(h);
        }
        a.token = null;
        a.header = null;
        a.expires_at = 0;
    }

    pub fn isValid(a: *const Auth) bool {
        return a.token != null and a.ctx.clock.now() < a.expires_at - expiry_skew_s;
    }

    /// Ensures a usable token: reuses the cached one while it is valid,
    /// otherwise obtains a new one with the API key.
    pub fn ensure(a: *Auth) Error!Source {
        if (a.isValid()) return .cached;
        if (try a.loadCache()) {
            a.ctx.log.info("Authentication: using cached access token", .{});
            return .cached;
        }
        try a.renew();
        return .renewed;
    }

    /// Exchanges the API key for a new access token and caches it.
    pub fn renew(a: *Auth) Error!void {
        const ctx = a.ctx;
        const key = ctx.api_key orelse {
            ctx.log.fail("no valid cached access token and GARMIN_PERSONAL_API_KEY is not set", .{});
            return error.MissingApiKey;
        };
        const auth_value = try std.mem.concat(ctx.gpa, u8, &.{ "ApiKey ", key });
        defer {
            std.crypto.secureZero(u8, auth_value);
            ctx.gpa.free(auth_value);
        }
        const url = try std.mem.concat(ctx.gpa, u8, &.{ ctx.base_url, token_path });
        defer ctx.gpa.free(url);

        var resp = try http.sendWithRetry(ctx, .{
            .method = .POST,
            .url = url,
            .authorization = auth_value,
            .accept = "*/*",
            .max_body = 64 * 1024,
        }, "token request");
        defer {
            std.crypto.secureZero(u8, resp.body);
            resp.deinit(ctx.gpa);
        }
        if (resp.status == 401 or resp.status == 403) {
            ctx.log.fail("token request rejected (HTTP {d}): check GARMIN_PERSONAL_API_KEY", .{resp.status});
            return error.InvalidApiKey;
        }
        if (!resp.ok()) {
            ctx.log.fail("token request failed with HTTP {d}", .{resp.status});
            return error.TokenEndpointFailed;
        }
        const parsed = parseTokenResponse(ctx.gpa, resp.body, ctx.clock.now()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ctx.log.fail("token endpoint returned an unusable token", .{});
                return error.InvalidTokenResponse;
            },
        };
        try a.set(parsed.token, parsed.expires_at);
        ctx.log.info("Authentication: renewed access token", .{});
        a.saveCache();
    }

    /// Takes ownership of `token`.
    fn set(a: *Auth, token: []u8, expires_at: i64) Allocator.Error!void {
        errdefer a.ctx.gpa.free(token);
        const header = try std.mem.concat(a.ctx.gpa, u8, &.{ "Bearer ", token });
        a.clear();
        a.token = token;
        a.header = header;
        a.expires_at = expires_at;
    }

    /// Returns true if a valid cached token was loaded.
    fn loadCache(a: *Auth) Allocator.Error!bool {
        const ctx = a.ctx;
        const dir_path = ctx.cache_dir orelse return false;
        var dir = Io.Dir.cwd().openDir(ctx.io, dir_path, .{}) catch return false;
        defer dir.close(ctx.io);
        const bytes = dir.readFileAlloc(ctx.io, cache_file_name, ctx.gpa, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return false,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ctx.log.warn("cannot read token cache; obtaining a new token", .{});
                return false;
            },
        };
        defer {
            std.crypto.secureZero(u8, bytes);
            ctx.gpa.free(bytes);
        }
        const CacheFile = struct { access_token: []const u8, expires_at: i64, base_url: []const u8 };
        const parsed = std.json.parseFromSlice(CacheFile, ctx.gpa, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ctx.log.warn("ignoring invalid token cache", .{});
                return false;
            },
        };
        defer parsed.deinit();
        const c = parsed.value;
        if (!isValidToken(c.access_token)) {
            ctx.log.warn("ignoring invalid token cache", .{});
            return false;
        }
        if (!std.mem.eql(u8, c.base_url, ctx.base_url)) {
            ctx.log.info("Authentication: cached token belongs to a different API endpoint", .{});
            return false;
        }
        if (ctx.clock.now() >= c.expires_at - expiry_skew_s) {
            ctx.log.info("Authentication: cached access token expired", .{});
            return false;
        }
        try a.set(try ctx.gpa.dupe(u8, c.access_token), c.expires_at);
        return true;
    }

    /// Best effort: failures are reported as warnings and the in-memory token is used.
    fn saveCache(a: *Auth) void {
        const ctx = a.ctx;
        const dir_path = ctx.cache_dir orelse {
            ctx.log.warn("no cache directory available (HOME unset); token kept in memory only", .{});
            return;
        };
        writeCacheFile(a, dir_path) catch {
            ctx.log.warn("could not write token cache in {s}; continuing with in-memory token", .{dir_path});
        };
    }

    fn writeCacheFile(a: *Auth, dir_path: []const u8) !void {
        const ctx = a.ctx;
        const io = ctx.io;
        _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, .fromMode(0o700));
        var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
        defer dir.close(io);

        const json = try std.json.Stringify.valueAlloc(ctx.gpa, .{
            .access_token = a.token.?,
            .expires_at = a.expires_at,
            .base_url = ctx.base_url,
        }, .{});
        defer {
            std.crypto.secureZero(u8, json);
            ctx.gpa.free(json);
        }

        var rnd: [6]u8 = undefined;
        io.random(&rnd);
        var tmp_buf: [64]u8 = undefined;
        const tmp_name = try std.mem.print(&tmp_buf, ".token.json.tmp-{x}", .{&rnd});
        var file = try dir.createFile(io, tmp_name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        var ok = false;
        defer if (!ok) dir.deleteFile(io, tmp_name) catch {};
        {
            defer file.close(io);
            try file.writeStreamingAll(io, json);
            try file.sync(io);
        }
        try dir.rename(tmp_name, dir, cache_file_name, io);
        ok = true;
    }
};

pub fn isValidToken(t: []const u8) bool {
    if (t.len == 0 or t.len > 16 * 1024) return false;
    for (t) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

pub const ParsedToken = struct { token: []u8, expires_at: i64 };

/// Accepts the documented plain JWT body, a JSON string, or a JSON object
/// with `access_token` and `expires_in`/`expires_at`. The expiration comes from
/// the explicit field or the JWT `exp` claim.
pub fn parseTokenResponse(gpa: Allocator, body: []const u8, now: i64) !ParsedToken {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    var token_text: []const u8 = trimmed;
    var expires_at: ?i64 = null;

    var parsed_json: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed_json) |*p| p.deinit();
    if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '"')) {
        parsed_json = try std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{});
        switch (parsed_json.?.value) {
            .string => |s| token_text = s,
            .object => |o| {
                const at = o.get("access_token") orelse o.get("accessToken") orelse return error.InvalidToken;
                if (at != .string) return error.InvalidToken;
                token_text = at.string;
                if (o.get("expires_at")) |v| expires_at = jsonInt(v);
                if (expires_at == null) if (o.get("expires_in")) |v| if (jsonInt(v)) |secs| {
                    expires_at = now + secs;
                };
            },
            else => return error.InvalidToken,
        }
    }
    if (!isValidToken(token_text)) return error.InvalidToken;
    if (expires_at == null) expires_at = try jwtExpiration(gpa, token_text);
    return .{ .token = try gpa.dupe(u8, token_text), .expires_at = expires_at.? };
}

fn jsonInt(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(f) else null,
        .number_string, .string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Reads the `exp` claim of a JWT without verifying its signature.
pub fn jwtExpiration(gpa: Allocator, jwt: []const u8) !i64 {
    var it = std.mem.splitScalar(u8, jwt, '.');
    _ = it.next() orelse return error.InvalidToken;
    const payload_b64 = std.mem.trimEnd(u8, it.next() orelse return error.InvalidToken, "=");
    const dec = std.base64.url_safe_no_pad.Decoder;
    const len = dec.calcSizeForSlice(payload_b64) catch return error.InvalidToken;
    const payload = try gpa.alloc(u8, len);
    defer gpa.free(payload);
    dec.decode(payload, payload_b64) catch return error.InvalidToken;
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, payload, .{}) catch return error.InvalidToken;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidToken;
    const exp = parsed.value.object.get("exp") orelse return error.InvalidToken;
    return jsonInt(exp) orelse error.InvalidToken;
}

/// Builds an unsigned JWT with the given `exp` claim (test helper).
pub fn makeJwt(gpa: Allocator, exp: i64) ![]u8 {
    var payload_buf: [64]u8 = undefined;
    const payload = try std.mem.print(&payload_buf, "{{\"sub\":\"user\",\"exp\":{d}}}", .{exp});
    const enc = std.base64.url_safe_no_pad.Encoder;
    const p64 = try gpa.alloc(u8, enc.calcSize(payload.len));
    defer gpa.free(p64);
    _ = enc.encode(p64, payload);
    return std.mem.concat(gpa, u8, &.{ "eyJhbGciOiJSUzI1NiJ9.", p64, ".c2lnbmF0dXJl" });
}

test "token response parsing" {
    const gpa = std.testing.allocator;
    const jwt = try makeJwt(gpa, 1_900_000_000);
    defer gpa.free(jwt);
    {
        const p = try parseTokenResponse(gpa, jwt, 0);
        defer gpa.free(p.token);
        try std.testing.expectEqual(@as(i64, 1_900_000_000), p.expires_at);
        try std.testing.expectEqualStrings(jwt, p.token);
    }
    {
        const p = try parseTokenResponse(gpa, "{\"access_token\":\"abc\",\"expires_in\":3600}", 1000);
        defer gpa.free(p.token);
        try std.testing.expectEqual(@as(i64, 4600), p.expires_at);
    }
    try std.testing.expectError(error.InvalidToken, parseTokenResponse(gpa, "not a jwt", 0));
    try std.testing.expectError(error.InvalidToken, parseTokenResponse(gpa, "", 0));
}
