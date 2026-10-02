//! Progress goes to stdout, problems to stderr, one line each.

const std = @import("std");

pub fn info(comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(std.Options.debug_io, &buffer);
    writer.interface.print(fmt ++ "\n", args) catch return;
    writer.interface.flush() catch return;
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("warning: " ++ fmt ++ "\n", args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt ++ "\n", args);
}
