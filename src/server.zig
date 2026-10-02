const std = @import("std");
const log = @import("log.zig");
const Client = @import("client.zig").Client;
const Regex = @import("regex.zig").Regex;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const net = Io.net;

const cache_policy = "public, max-age=3600, stale-while-revalidate=86400";

/// Same cap axum puts on a buffered request body.
const max_body_len = 2 * 1024 * 1024;

pub const Options = struct {
    /// Send permissive CORS headers.
    cors: bool,
    /// Answer `POST /` file name searches.
    search: bool,
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    client: *const Client,
    options: Options,

    pub fn serve(server: *const Server, address: net.IpAddress) !void {
        const io = server.io;

        var listener = try address.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);

        log.info("listening on {f}", .{listener.socket.address});

        var group: Io.Group = .init;
        defer group.cancel(io);

        while (true) {
            const stream = listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ConnectionAborted => continue,
                else => {
                    log.err("failed to accept a connection: {t}", .{err});
                    continue;
                },
            };

            group.concurrent(io, connection, .{ server, stream }) catch |err| {
                log.err("failed to spawn a connection handler: {t}", .{err});
                stream.close(io);
            };
        }
    }

    fn connection(server: *const Server, stream: net.Stream) void {
        const io = server.io;
        defer stream.close(io);

        var recv_buffer: [8192]u8 = undefined;
        var send_buffer: [8192]u8 = undefined;
        var reader = stream.reader(io, &recv_buffer);
        var writer = stream.writer(io, &send_buffer);
        var http_server: http.Server = .init(&reader.interface, &writer.interface);

        while (true) {
            var request = http_server.receiveHead() catch return;
            server.handle(&request) catch |err| switch (err) {
                error.WriteFailed, error.ReadFailed => return,
                else => {
                    log.err("{t}", .{err});
                    return;
                },
            };
        }
    }

    fn handle(server: *const Server, request: *http.Server.Request) !void {
        var accept_encoding: ?[]const u8 = null;
        var if_none_match: ?[]const u8 = null;
        var preflight = false;

        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "accept-encoding")) {
                accept_encoding = header.value;
            } else if (std.ascii.eqlIgnoreCase(header.name, "if-none-match")) {
                if_none_match = header.value;
            } else if (std.ascii.eqlIgnoreCase(header.name, "access-control-request-method")) {
                preflight = true;
            }
        }

        const target = request.head.target;
        const path = target[0 .. std.mem.findAny(u8, target, "?#") orelse target.len];

        if (server.options.cors and preflight and request.head.method == .OPTIONS) {
            return request.respond("", .{ .extra_headers = &.{
                .{ .name = "access-control-allow-origin", .value = "*" },
                .{
                    .name = "access-control-allow-methods",
                    .value = if (server.options.search) "GET,HEAD,POST" else "GET,HEAD",
                },
                .{ .name = "access-control-allow-headers", .value = "x-application" },
            } });
        }

        if (server.options.search and request.head.method == .POST and std.mem.eql(u8, path, "/")) {
            return server.search(request);
        }

        return server.file(request, path, accept_encoding, if_none_match);
    }

    /// `POST /` with a `filter=<regex>` body: run the regex over every file name
    /// and answer with the matches, one per line.
    fn search(server: *const Server, request: *http.Server.Request) !void {
        var arena_state: std.heap.ArenaAllocator = .init(server.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var headers: Headers = .{};
        server.cors(&headers);

        var body_buffer: [4096]u8 = undefined;
        const body_reader = try request.readerExpectContinue(&body_buffer);
        const body = body_reader.allocRemaining(arena, .limited(max_body_len)) catch |err| switch (err) {
            error.StreamTooLong => return request.respond("", .{
                .status = .payload_too_large,
                .extra_headers = headers.slice(),
            }),
            else => return err,
        };

        const source = formValue(body, "filter") orelse
            return request.respond("", .{ .status = .bad_request, .extra_headers = headers.slice() });

        var filter = Regex.compile(server.gpa, source) catch |err| {
            log.err("invalid search filter {s}: {t}", .{ source, err });
            return request.respond("", .{ .status = .bad_request, .extra_headers = headers.slice() });
        };
        defer filter.deinit(server.gpa);

        const names = try server.client.search(arena, &filter);

        var out: std.ArrayList(u8) = .empty;
        for (names, 0..) |name, index| {
            if (index > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, name);
        }

        headers.add("content-type", "text/plain");
        headers.add("cache-control", "no-store");

        return request.respond(out.items, .{ .extra_headers = headers.slice() });
    }

    fn file(
        server: *const Server,
        request: *http.Server.Request,
        path: []const u8,
        accept_encoding: ?[]const u8,
        if_none_match: ?[]const u8,
    ) !void {
        const io = server.io;

        var headers: Headers = .{};
        server.cors(&headers);

        const decoded = try server.gpa.dupe(u8, std.mem.trimStart(u8, path, "/"));
        defer server.gpa.free(decoded);
        const name = percentDecode(decoded);

        const located = server.client.locate(name) orelse
            return request.respond("", .{ .status = .not_found, .extra_headers = headers.slice() });

        const raw = if (acceptsDeflate(accept_encoding orelse ""))
            server.client.deflatedLocated(io, located)
        else
            null;

        var core_buffer: [64]u8 = undefined;
        var etag_buffer: [80]u8 = undefined;
        const etag: ?[]const u8 = if (server.client.etag(io, located, &core_buffer)) |core|
            std.fmt.bufPrint(&etag_buffer, "\"{s}{s}\"", .{ core, if (raw != null) "-deflate" else "" }) catch null
        else
            null;

        headers.add("content-type", contentType(name));
        headers.add("cache-control", cache_policy);
        headers.add("vary", "Accept-Encoding");
        if (raw != null) headers.add("content-encoding", "deflate");
        if (etag) |value| headers.add("etag", value);

        if (if_none_match) |candidate| {
            if (std.mem.eql(u8, candidate, "*") or (etag != null and std.mem.eql(u8, candidate, etag.?))) {
                return request.respond("", .{ .status = .not_modified, .extra_headers = headers.slice() });
            }
        }

        if (raw) |bytes| return request.respond(bytes, .{ .extra_headers = headers.slice() });

        const data = server.client.readLocated(io, server.gpa, located) catch |err| {
            log.err("{s}: {t}", .{ name, err });
            var plain: Headers = .{};
            server.cors(&plain);
            return request.respond("", .{ .status = .internal_server_error, .extra_headers = plain.slice() });
        };
        defer server.gpa.free(data);

        return request.respond(data, .{ .extra_headers = headers.slice() });
    }

    fn cors(server: *const Server, headers: *Headers) void {
        if (server.options.cors) headers.add("access-control-allow-origin", "*");
    }
};

const Headers = struct {
    items: [8]http.Header = undefined,
    len: usize = 0,

    fn add(h: *Headers, name: []const u8, value: []const u8) void {
        h.items[h.len] = .{ .name = name, .value = value };
        h.len += 1;
    }

    fn slice(h: *const Headers) []const http.Header {
        return h.items[0..h.len];
    }
};

fn acceptsDeflate(value: []const u8) bool {
    var tokens = std.mem.splitScalar(u8, value, ',');
    while (tokens.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, token, "deflate") or std.mem.startsWith(u8, token, "deflate;")) return true;
    }
    return false;
}

/// Decode `%XX` escapes in place. A `%` not followed by two hex digits is
/// kept as it is.
fn percentDecode(bytes: []u8) []u8 {
    var out: usize = 0;
    var i: usize = 0;

    while (i < bytes.len) : (out += 1) {
        if (bytes[i] == '%' and i + 2 < bytes.len) {
            if (std.fmt.parseInt(u8, bytes[i + 1 .. i + 3], 16)) |byte| {
                bytes[out] = byte;
                i += 3;
                continue;
            } else |_| {}
        }
        bytes[out] = bytes[i];
        i += 1;
    }

    return bytes[0..out];
}

/// Pull a field out of an `application/x-www-form-urlencoded` body. `+` is left
/// alone: the client encodes with `encodeURIComponent`, which spares it, and a
/// regex is far more likely to want a quantifier than a space. Decodes in
/// place.
fn formValue(body: []u8, field: []const u8) ?[]u8 {
    var start: usize = 0;

    while (start <= body.len) {
        const end = std.mem.findScalarPos(u8, body, start, '&') orelse body.len;
        const pair = body[start..end];

        if (std.mem.findScalar(u8, pair, '=')) |eq| {
            if (std.mem.eql(u8, pair[0..eq], field)) return percentDecode(pair[eq + 1 ..]);
        }

        start = end + 1;
    }

    return null;
}

fn contentType(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    if (extension.len < 2) return "application/octet-stream";

    const types = [_]struct { []const u8, []const u8 }{
        .{ "bmp", "image/bmp" },
        .{ "jpg", "image/jpeg" },
        .{ "jpeg", "image/jpeg" },
        .{ "gif", "image/gif" },
        .{ "png", "image/png" },
        .{ "webp", "image/webp" },
        .{ "mp3", "audio/mpeg" },
        .{ "wav", "audio/wav" },
        .{ "otf", "font/otf" },
        .{ "ttf", "font/ttf" },
        .{ "xml", "text/xml" },
        .{ "txt", "text/plain" },
        .{ "lua", "text/plain" },
    };

    for (types) |entry| {
        if (std.ascii.eqlIgnoreCase(extension[1..], entry[0])) return entry[1];
    }

    return "application/octet-stream";
}

const testing = std.testing;

test "decodes percent escapes and keeps broken ones" {
    var buffer = "data%5Ctexture%2f%zz%4".*;
    try testing.expectEqualStrings("data\\texture/%zz%4", percentDecode(&buffer));
}

test "finds a form field" {
    var body = "a=1&filter=data%5C%5C%5B%5E%5C0%5D%2B&b=2".*;
    try testing.expectEqualStrings("data\\\\[^\\0]+", formValue(&body, "filter").?);

    var missing = "filters=x".*;
    try testing.expectEqual(null, formValue(&missing, "filter"));
}

test "accepts deflate among other encodings" {
    try testing.expect(acceptsDeflate("gzip, deflate, br"));
    try testing.expect(acceptsDeflate("deflate;q=0.5"));
    try testing.expect(!acceptsDeflate("gzip, deflate-x"));
}

test "maps extensions to content types" {
    try testing.expectEqualStrings("image/bmp", contentType("data/texture/foo.BMP"));
    try testing.expectEqualStrings("text/plain", contentType("data/luafiles514/x.lua"));
    try testing.expectEqualStrings("application/octet-stream", contentType("data/foo.gat"));
    try testing.expectEqualStrings("application/octet-stream", contentType("data/.png"));
}
