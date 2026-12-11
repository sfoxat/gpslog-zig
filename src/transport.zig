//! HTTP transport abstraction. Production uses `HttpTransport` (std.http.Client
//! with TLS); tests plug in a mock that serves canned Garmin responses.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Method = enum { GET, POST };

pub const Request = struct {
    method: Method,
    url: []const u8,
    /// Full Authorization header value. Never logged.
    authorization: ?[]const u8 = null,
    accept: []const u8 = "application/json",
    max_body: usize = 64 * 1024 * 1024,
};

pub const Response = struct {
    status: u16,
    body: []u8,
    content_disposition: ?[]u8 = null,
    content_type: ?[]u8 = null,

    pub fn deinit(r: *Response, gpa: Allocator) void {
        gpa.free(r.body);
        if (r.content_disposition) |c| gpa.free(c);
        if (r.content_type) |c| gpa.free(c);
        r.* = undefined;
    }

    pub fn ok(r: Response) bool {
        return r.status >= 200 and r.status < 300;
    }
};

pub const SendError = error{
    /// Connection, DNS, TLS or I/O failure that may succeed on retry.
    TransientNetwork,
    /// Malformed URL or unsupported scheme; retrying cannot help.
    InvalidUrl,
    ResponseTooLarge,
    OutOfMemory,
    Canceled,
};

pub const Transport = struct {
    ctx: *anyopaque,
    sendFn: *const fn (ctx: *anyopaque, gpa: Allocator, req: Request) SendError!Response,

    pub fn send(t: Transport, gpa: Allocator, req: Request) SendError!Response {
        return t.sendFn(t.ctx, gpa, req);
    }
};

/// Real transport based on std.http.Client. Requests are strictly synchronous.
pub const HttpTransport = struct {
    client: std.http.Client,

    pub fn init(gpa: Allocator, io: Io) HttpTransport {
        return .{ .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(t: *HttpTransport) void {
        t.client.deinit();
    }

    pub fn transport(t: *HttpTransport) Transport {
        return .{ .ctx = t, .sendFn = send };
    }

    fn send(ctx: *anyopaque, gpa: Allocator, req: Request) SendError!Response {
        const t: *HttpTransport = @ptrCast(@alignCast(ctx));
        return t.sendInner(gpa, req) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.StreamTooLong => error.ResponseTooLarge,
            error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName, error.InvalidUrl, error.TooManyHttpRedirects => error.InvalidUrl,
            else => error.TransientNetwork,
        };
    }

    fn sendInner(t: *HttpTransport, gpa: Allocator, req: Request) !Response {
        // Redirects are followed manually so the Authorization header is only
        // ever sent to the origin of the original request URL.
        const origin = urlOrigin(req.url) orelse return error.InvalidUrl;
        var url: []u8 = try gpa.dupe(u8, req.url);
        defer gpa.free(url);
        var redirects: usize = 0;
        while (true) {
            const same_origin = if (urlOrigin(url)) |o| std.ascii.eqlIgnoreCase(o, origin) else false;
            switch (try t.sendOnce(gpa, req, url, same_origin)) {
                .response => |r| return r,
                .redirect => |location| {
                    defer gpa.free(location);
                    redirects += 1;
                    if (req.method != .GET or redirects > 5) return error.TooManyHttpRedirects;
                    const next = if (std.mem.startsWith(u8, location, "/"))
                        try std.mem.concat(gpa, u8, &.{ urlOrigin(url).?, location })
                    else if (urlOrigin(location) != null)
                        try gpa.dupe(u8, location)
                    else
                        return error.InvalidUrl;
                    gpa.free(url);
                    url = next;
                },
            }
        }
    }

    const Outcome = union(enum) { response: Response, redirect: []u8 };

    fn sendOnce(t: *HttpTransport, gpa: Allocator, req: Request, url: []const u8, send_auth: bool) !Outcome {
        const uri = std.Uri.parse(url) catch return error.InvalidUrl;
        const extra = [_]std.http.Header{.{ .name = "Accept", .value = req.accept }};
        const auth_header: std.http.Client.Request.Headers.Value = if (send_auth and req.authorization != null)
            .{ .override = req.authorization.? }
        else
            .omit;

        var r = try t.client.request(if (req.method == .GET) .GET else .POST, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{ .authorization = auth_header, .user_agent = .{ .override = "gpslog-sync/1.0" } },
            .extra_headers = &extra,
        });
        defer r.deinit();

        if (req.method == .GET) {
            try r.sendBodiless();
        } else {
            r.transfer_encoding = .{ .content_length = 0 };
            var body = try r.sendBodyUnflushed(&.{});
            try body.end();
            try r.connection.?.flush();
        }

        var response = try r.receiveHead(&.{});
        const status: u16 = @backingInt(response.head.status);
        if (req.method == .GET and (status == 301 or status == 302 or status == 303 or status == 307 or status == 308)) {
            const loc = response.head.location orelse return error.InvalidUrl;
            return .{ .redirect = try gpa.dupe(u8, loc) };
        }

        const cd: ?[]u8 = if (response.head.content_disposition) |v| try gpa.dupe(u8, v) else null;
        errdefer if (cd) |v| gpa.free(v);
        const ct: ?[]u8 = if (response.head.content_type) |v| try gpa.dupe(u8, v) else null;
        errdefer if (ct) |v| gpa.free(v);

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.TransientNetwork,
        };
        defer gpa.free(decompress_buf);
        var transfer_buf: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        const body = reader.allocRemaining(gpa, .limited(req.max_body)) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };
        return .{ .response = .{ .status = status, .body = body, .content_disposition = cd, .content_type = ct } };
    }
};

/// "scheme://authority" prefix of an absolute http(s) URL.
pub fn urlOrigin(url: []const u8) ?[]const u8 {
    const sep = std.mem.find(u8, url, "://") orelse return null;
    const scheme = url[0..sep];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return null;
    const rest = url[sep + 3 ..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    if (end == 0) return null;
    return url[0 .. sep + 3 + end];
}

test "url origin" {
    try std.testing.expectEqualStrings("https://a.b:8443", urlOrigin("https://a.b:8443/x/y?z").?);
    try std.testing.expectEqualStrings("http://h", urlOrigin("http://h").?);
    try std.testing.expect(urlOrigin("/relative") == null);
    try std.testing.expect(urlOrigin("ftp://h/x") == null);
}
