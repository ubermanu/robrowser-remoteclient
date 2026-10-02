const std = @import("std");
const grf = @import("grf.zig");
const log = @import("log.zig");
const Regex = @import("regex.zig").Regex;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

/// Loose files are compressed once and kept, so the expensive setting is the
/// right one: level 9 costs ~25x the CPU of level 1 for ~30% fewer bytes, which
/// only pays off when the result is reused.
const disk_compression: flate.Compress.Options = .level_9;

/// Below this, framing overhead eats the gain.
const min_compressed_size = 256;

/// Cap on the deflated copies held in memory. Files past it are left
/// uncompressed rather than evicting earlier ones: the table is built once at
/// startup over a mostly static client, so there is nothing to age out.
const cache_budget = 256 * 1024 * 1024;

/// Already-compressed payloads, where deflate spends CPU to gain nothing.
const incompressible = [_][]const u8{
    "jpg", "jpeg", "png", "gif", "webp", "mp3", "ogg", "wav", "zip", "gz", "grf", "rgz",
};

pub const Client = struct {
    gpa: Allocator,
    root: Io.Dir,
    archives: []grf.Archive,
    /// Normalized name to the loose file it points at.
    files: std.StringHashMapUnmanaged(DiskFile),
    /// Owns the keys and paths of `files`.
    arena: std.heap.ArenaAllocator,

    pub fn open(gpa: Allocator, io: Io, path: []const u8) !Client {
        const root = try Io.Dir.cwd().openDir(io, path, .{});
        errdefer root.close(io);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();

        const text = root.readFileAlloc(io, "DATA.INI", gpa, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => blk: {
                log.warn("{s}/DATA.INI does not exist, no archives will be served", .{path});
                break :blk try gpa.dupe(u8, "");
            },
            else => return err,
        };
        defer gpa.free(text);

        const entries = try parseDataIni(gpa, text);
        defer gpa.free(entries);

        log.info("{s}/DATA.INI: {d} archive(s) listed", .{ path, entries.len });

        var archives: std.ArrayList(grf.Archive) = .empty;
        errdefer {
            for (archives.items) |*archive| archive.deinit(gpa, io);
            archives.deinit(gpa);
        }

        for (entries) |entry| {
            log.info("opening {s} (priority {d})", .{ entry.name, entry.index });
            try archives.append(gpa, try .open(gpa, io, root, entry.name));
        }

        const t = Io.Timestamp.now(io, .awake);

        var files: std.StringHashMapUnmanaged(DiskFile) = .empty;

        for ([_][]const u8{ "data", "BGM", "System", "AI" }) |name| {
            var dir = root.openDir(io, name, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            defer dir.close(io);
            try indexDir(arena.allocator(), io, dir, name, &files);
        }

        log.info("disk files indexed in {f}", .{t.untilNow(io, .awake)});

        return .{
            .gpa = gpa,
            .root = root,
            .archives = try archives.toOwnedSlice(gpa),
            .files = files,
            .arena = arena,
        };
    }

    pub fn deinit(client: *Client, io: Io) void {
        var values = client.files.valueIterator();
        while (values.next()) |file| if (file.deflated) |d| client.gpa.free(d.bytes);
        for (client.archives) |*archive| archive.deinit(client.gpa, io);
        client.gpa.free(client.archives);
        client.arena.deinit();
        client.root.close(io);
    }

    /// Find where a path lives, without touching the filesystem: loose files
    /// win over the archives, and lower DATA.INI priority wins among those.
    /// `path` is normalized in place.
    pub fn locate(client: *const Client, path: []u8) ?Located {
        grf.normalize(path);

        if (client.files.getPtr(path)) |file| return .{ .disk = file };

        for (client.archives, 0..) |*archive, index| {
            if (archive.lookup(path)) |entry| return .{ .archive = .{ .index = index, .entry = entry } };
        }

        return null;
    }

    /// Apply a regex to every known file name, in the backslash-separated form
    /// the client uses, and return the matched substrings, sorted and without
    /// duplicates. This is what the GRF and map viewers call to list a
    /// directory. Everything is allocated in `arena`.
    pub fn search(client: *const Client, arena: Allocator, filter: *Regex) Allocator.Error![]const []const u8 {
        var found: std.StringHashMapUnmanaged(void) = .empty;

        for (client.archives) |*archive| {
            var names = archive.names();
            while (names.next()) |name| {
                var matches = filter.iterator(name);
                while (matches.next()) |m| try found.put(arena, m, {});
            }
        }

        var values = client.files.valueIterator();
        while (values.next()) |file| {
            const name = try arena.dupe(u8, file.path);
            std.mem.replaceScalar(u8, name, '/', '\\');

            var matches = filter.iterator(name);
            while (matches.next()) |m| try found.put(arena, m, {});
        }

        const out = try arena.alloc([]const u8, found.count());
        var keys = found.keyIterator();
        var i: usize = 0;
        while (keys.next()) |key| : (i += 1) out[i] = key.*;

        std.mem.sort([]const u8, out, {}, lessThan);

        return out;
    }

    /// Read a located file whole. The caller owns the returned bytes.
    pub fn readLocated(client: *const Client, io: Io, gpa: Allocator, located: Located) ![]u8 {
        return switch (located) {
            .disk => |file| client.root.readFileAlloc(io, file.path, gpa, .unlimited),
            .archive => |a| client.archives[a.index].inflate(gpa, a.entry),
        };
    }

    /// Deflated bytes for a located file, or null to send it as it is. Both
    /// arms are lookups, never work: archive entries hand over the stream the
    /// GRF already stores, and loose files answer from what `compressFiles`
    /// kept at startup. A file it missed goes out as it is.
    pub fn deflatedLocated(client: *const Client, io: Io, located: Located) ?[]const u8 {
        switch (located) {
            .archive => |a| return client.archives[a.index].rawIfPlain(a.entry),
            .disk => |file| {
                const deflated = file.deflated orelse return null;
                const key = client.cacheKey(io, file.path) orelse return null;
                if (!std.meta.eql(key, deflated.key)) return null;
                return deflated.bytes;
            },
        }
    }

    /// Compress every loose file under the served directories, with the same
    /// zlib stream a GRF stores, and keep the results in memory.
    ///
    /// Archives are left alone on purpose: their entries are already deflated at
    /// full strength -- recompressing them at level 9 measures out at +1% on a
    /// `.gnd` and -1% on a `.gat` -- so the only files with something to gain are
    /// the loose ones, which sit on disk uncompressed.
    ///
    /// Runs to completion before the server starts listening, so a request never
    /// races a half-filled table.
    pub fn compressFiles(client: *Client, io: Io) !void {
        var candidates: std.ArrayList(*DiskFile) = .empty;
        defer candidates.deinit(client.gpa);

        var values = client.files.valueIterator();
        while (values.next()) |file| {
            if (client.isCompressible(io, file.path)) try candidates.append(client.gpa, file);
        }

        const total = candidates.items.len;
        if (total == 0) return;

        const threads = @max(1, (std.Thread.getCpuCount() catch 1) -| 2);

        log.info("compressing {d} disk file(s) on {d} thread(s)", .{ total, threads });

        var job: CompressJob = .{
            .client = client,
            .io = io,
            .candidates = candidates.items,
        };

        const t = Io.Timestamp.now(io, .awake);

        const workers = try client.gpa.alloc(std.Thread, threads);
        defer client.gpa.free(workers);

        var spawned: usize = 0;
        defer for (workers[0..spawned]) |worker| worker.join();

        for (workers) |*worker| {
            worker.* = try std.Thread.spawn(.{}, CompressJob.run, .{&job});
            spawned += 1;
        }

        for (workers[0..spawned]) |worker| worker.join();
        spawned = 0;

        log.info("compressed {d} of {d} file(s) into {d:.1} MB in {f} ({d} not worth it)", .{
            job.compressed.load(.monotonic),
            total,
            @as(f64, @floatFromInt(job.bytes)) / 1048576.0,
            t.untilNow(io, .awake),
            job.skipped.load(.monotonic),
        });

        const dropped = job.over_budget.load(.monotonic);

        if (dropped > 0) {
            log.warn("{d} file(s) left uncompressed, the {d} MB budget was reached", .{ dropped, cache_budget / 1048576 });
        }
    }

    pub fn etag(client: *const Client, io: Io, located: Located, buffer: []u8) ?[]const u8 {
        return switch (located) {
            .disk => |file| blk: {
                const key = client.cacheKey(io, file.path) orelse break :blk null;
                break :blk std.fmt.bufPrint(buffer, "{x}-{x}", .{ key.mtime, key.size }) catch null;
            },
            .archive => |a| std.fmt.bufPrint(buffer, "{s}-{x}-{x}", .{
                &client.archives[a.index].id,
                a.entry.position,
                a.entry.real_size,
            }) catch null,
        };
    }

    /// The mtime and length make the cache self-invalidating: a file edited
    /// while the server runs no longer matches its entry, so it falls back to
    /// being served uncompressed instead of serving the stale copy.
    fn cacheKey(client: *const Client, io: Io, path: []const u8) ?CacheKey {
        const stat = client.root.statFile(io, path, .{}) catch return null;
        return .{ .mtime = @intCast(@max(0, stat.mtime.toSeconds())), .size = stat.size };
    }

    /// Whether a loose file is worth offering to the compressor at all: not an
    /// already-packed format, and big enough for the framing to pay for itself.
    fn isCompressible(client: *const Client, io: Io, path: []const u8) bool {
        const extension = std.fs.path.extension(path);
        if (extension.len > 1) {
            for (incompressible) |packed_extension| {
                if (std.ascii.eqlIgnoreCase(extension[1..], packed_extension)) return false;
            }
        }

        const key = client.cacheKey(io, path) orelse return false;
        return key.size >= min_compressed_size;
    }
};

pub const DiskFile = struct {
    /// Relative to the client root, as found on disk.
    path: []const u8,
    deflated: ?Deflated = null,
};

const Deflated = struct {
    key: CacheKey,
    bytes: []u8,
};

const CacheKey = struct { mtime: u64, size: u64 };

pub const Located = union(enum) {
    disk: *const DiskFile,
    archive: struct { index: usize, entry: grf.Entry },
};

const CompressJob = struct {
    client: *Client,
    io: Io,
    candidates: []*DiskFile,
    next: std.atomic.Value(usize) = .init(0),
    compressed: std.atomic.Value(usize) = .init(0),
    skipped: std.atomic.Value(usize) = .init(0),
    over_budget: std.atomic.Value(usize) = .init(0),
    mutex: Io.Mutex = .init,
    /// Guarded by `mutex`.
    bytes: usize = 0,

    fn run(job: *CompressJob) void {
        const gpa = job.client.gpa;

        while (true) {
            const i = job.next.fetchAdd(1, .monotonic);
            if (i >= job.candidates.len) return;
            const file = job.candidates[i];

            const deflated = deflateFile(gpa, job.io, job.client, file.path) orelse {
                _ = job.skipped.fetchAdd(1, .monotonic);
                continue;
            };

            job.mutex.lockUncancelable(job.io);
            defer job.mutex.unlock(job.io);

            if (job.bytes + deflated.bytes.len > cache_budget) {
                gpa.free(deflated.bytes);
                _ = job.over_budget.fetchAdd(1, .monotonic);
                continue;
            }

            job.bytes += deflated.bytes.len;
            file.deflated = deflated;
            _ = job.compressed.fetchAdd(1, .monotonic);
        }
    }
};

/// Compress one loose file. Null if it cannot be read or barely shrank, in
/// which case sending it as it is costs less than the round trip through zlib.
fn deflateFile(gpa: Allocator, io: Io, client: *const Client, path: []const u8) ?Deflated {
    const key = client.cacheKey(io, path) orelse return null;
    const plain = client.root.readFileAlloc(io, path, gpa, .unlimited) catch return null;
    defer gpa.free(plain);

    const bytes = deflate(gpa, plain) catch return null;

    if (bytes.len * 10 > plain.len * 9) {
        gpa.free(bytes);
        return null;
    }

    return .{ .key = key, .bytes = bytes };
}

/// Zlib-compress `plain`. The caller owns the returned bytes.
pub fn deflate(gpa: Allocator, plain: []const u8) ![]u8 {
    var output: Io.Writer.Allocating = try .initCapacity(gpa, plain.len / 2 + 64);
    defer output.deinit();

    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);

    // Large enough to live on the heap rather than a worker's stack.
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);

    compress.* = try .init(&output.writer, window, .zlib, disk_compression);
    try compress.writer.writeAll(plain);
    try compress.finish();

    return output.toOwnedSlice();
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const IniEntry = struct { index: u32, name: []const u8 };

/// The `[Data]` section of DATA.INI, as `index=name` pairs sorted by index.
/// Names point into `text`.
fn parseDataIni(gpa: Allocator, text: []const u8) Allocator.Error![]IniEntry {
    var entries: std.ArrayList(IniEntry) = .empty;
    errdefer entries.deinit(gpa);

    var in_data = false;
    var lines = std.mem.splitScalar(u8, text, '\n');

    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == ';') continue;
        if (line[0] == '[') {
            in_data = std.ascii.eqlIgnoreCase(std.mem.trim(u8, line, "[]"), "data");
            continue;
        }
        if (!in_data) continue;

        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const index = std.fmt.parseInt(u32, std.mem.trim(u8, line[0..eq], " \t"), 10) catch continue;
        try entries.append(gpa, .{ .index = index, .name = std.mem.trim(u8, line[eq + 1 ..], " \t") });
    }

    std.sort.insertion(IniEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: IniEntry, b: IniEntry) bool {
            return a.index < b.index;
        }
    }.lessThan);

    return entries.toOwnedSlice(gpa);
}

fn indexDir(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    prefix: []const u8,
    files: *std.StringHashMapUnmanaged(DiskFile),
) !void {
    var walker = try dir.walk(arena);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;

        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.path });
        const key = try grf.normalizeAlloc(arena, path);

        const result = try files.getOrPut(arena, key);
        if (result.found_existing) {
            log.warn("{s} is shadowed by another file with the same case-insensitive name", .{result.value_ptr.path});
        }
        result.value_ptr.* = .{ .path = path };
    }
}

const testing = std.testing;

test "reads the data section of DATA.INI in priority order" {
    const entries = try parseDataIni(testing.allocator,
        \\; comment
        \\[Other]
        \\0=skip.grf
        \\[Data]
        \\2 = c.grf
        \\0=a.grf
        \\x=bad.grf
        \\1=b.grf
    ++ "\r\n");
    defer testing.allocator.free(entries);

    try testing.expectEqual(3, entries.len);
    try testing.expectEqualStrings("a.grf", entries[0].name);
    try testing.expectEqualStrings("b.grf", entries[1].name);
    try testing.expectEqualStrings("c.grf", entries[2].name);
}

test "deflate round-trips" {
    const plain = "hello hello hello hello hello hello hello hello";
    const deflated = try deflate(testing.allocator, plain);
    defer testing.allocator.free(deflated);

    try testing.expect(deflated.len < plain.len);

    var input: Io.Reader = .fixed(deflated);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&input, .zlib, &window);
    const out = try decompress.reader.allocRemaining(testing.allocator, .unlimited);
    defer testing.allocator.free(out);

    try testing.expectEqualStrings(plain, out);
}
