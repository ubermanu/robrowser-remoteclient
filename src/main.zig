const std = @import("std");
const log = @import("log.zig");
const Client = @import("client.zig").Client;
const Server = @import("server.zig").Server;

const usage =
    \\Serve assets over HTTP for a roBrowser client
    \\
    \\Usage: robrowser-remoteclient [OPTIONS] <CLIENT>
    \\
    \\Arguments:
    \\  <CLIENT>  Path to the Ragnarok client directory
    \\
    \\Options:
    \\  --bind <BIND>  Address to listen on [env: ROBROWSER_REMOTECLIENT_BIND=] [default: 0.0.0.0:8080]
    \\  --cors         Send permissive CORS headers [env: ROBROWSER_REMOTECLIENT_CORS=]
    \\  --search       Answer file name searches, used by the GRF and map viewers [env: ROBROWSER_REMOTECLIENT_SEARCH=]
    \\  -h, --help     Print help
    \\
;

const Args = struct {
    client: []const u8,
    bind: []const u8,
    cors: bool,
    search: bool,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = parseArgs(
        try init.minimal.args.toSlice(init.arena.allocator()),
        init.environ_map,
    ) catch |err| switch (err) {
        error.Help => {
            log.info("{s}", .{usage});
            return;
        },
        error.Usage => {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        },
    };

    const address = std.Io.net.IpAddress.parseLiteral(args.bind) catch {
        log.err("invalid bind address {s}", .{args.bind});
        std.process.exit(2);
    };

    handleSignals();

    var client: Client = try .open(gpa, io, args.client);
    defer client.deinit(io);

    try client.compressFiles(io);

    const server: Server = .{
        .gpa = gpa,
        .io = io,
        .client = &client,
        .options = .{ .cors = args.cors, .search = args.search },
    };

    try server.serve(address);
}

fn parseArgs(argv: []const [:0]const u8, environ: *const std.process.Environ.Map) error{ Help, Usage }!Args {
    var args: Args = .{
        .client = undefined,
        .bind = environ.get("ROBROWSER_REMOTECLIENT_BIND") orelse "0.0.0.0:8080",
        .cors = truthy(environ.get("ROBROWSER_REMOTECLIENT_CORS")),
        .search = truthy(environ.get("ROBROWSER_REMOTECLIENT_SEARCH")),
    };
    var client: ?[]const u8 = null;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return error.Help;
        } else if (std.mem.eql(u8, arg, "--cors")) {
            args.cors = true;
        } else if (std.mem.eql(u8, arg, "--search")) {
            args.search = true;
        } else if (std.mem.eql(u8, arg, "--bind")) {
            i += 1;
            if (i == argv.len) return error.Usage;
            args.bind = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--bind=")) {
            args.bind = arg["--bind=".len..];
        } else if (std.mem.startsWith(u8, arg, "-") or client != null) {
            return error.Usage;
        } else {
            client = arg;
        }
    }

    args.client = client orelse return error.Usage;
    return args;
}

/// Same reading clap gives a flag set through the environment.
fn truthy(value: ?[]const u8) bool {
    const v = value orelse return false;
    for ([_][]const u8{ "", "0", "n", "no", "f", "false", "off" }) |falsy| {
        if (std.ascii.eqlIgnoreCase(v, falsy)) return false;
    }
    return true;
}

/// Exit on Ctrl+C and SIGTERM. The default action would do the same, except
/// as PID 1 in a container, where the kernel ignores signals without a handler.
fn handleSignals() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = exit },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
}

fn exit(_: std.posix.SIG) callconv(.c) void {
    std.process.exit(0);
}

test {
    _ = @import("des.zig");
    _ = @import("regex.zig");
    _ = @import("grf.zig");
    _ = @import("client.zig");
    _ = @import("server.zig");
}

const testing = std.testing;

test "parses flags, values and the client path" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("ROBROWSER_REMOTECLIENT_CORS", "true");

    const args = try parseArgs(&.{ "exe", "--bind=127.0.0.1:1", "/client", "--search" }, &environ);
    try testing.expectEqualStrings("/client", args.client);
    try testing.expectEqualStrings("127.0.0.1:1", args.bind);
    try testing.expect(args.cors);
    try testing.expect(args.search);

    try testing.expectError(error.Usage, parseArgs(&.{"exe"}, &environ));
    try testing.expectError(error.Usage, parseArgs(&.{ "exe", "a", "b" }, &environ));
}

test "reads flags from the environment like clap" {
    try testing.expect(!truthy(null));
    try testing.expect(!truthy("off"));
    try testing.expect(!truthy("False"));
    try testing.expect(truthy("true"));
    try testing.expect(truthy("1"));
}
