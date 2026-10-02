const std = @import("std");
const des = @import("des.zig");
const log = @import("log.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

pub const Error = error{InvalidArchive};

pub const Archive = struct {
    /// Stable identity of this archive, used to namespace entry etags. Derived
    /// from the header, the packed file table and the file's mtime and length,
    /// so it survives DATA.INI reordering but changes on any repack.
    id: [16]u8,
    version: u32,
    real_file_count: u64,
    table: []u8,
    index: std.StringHashMapUnmanaged(u32),
    /// Owns the keys of `index`.
    arena: std.heap.ArenaAllocator,
    map: Io.File.MemoryMap,
    file: Io.File,

    fn metaLen(archive: *const Archive) usize {
        return if (archive.version == 0x300) 21 else 17;
    }

    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) !Archive {
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);
        const stat = try file.stat(io);

        var header: [46]u8 = undefined;
        if (try file.readPositionalAll(io, &header, 0) != header.len) {
            log.err("{s}: too short to be a GRF archive", .{path});
            return error.InvalidArchive;
        }

        if (!std.mem.startsWith(u8, &header, "Master of Magic") and
            !std.mem.startsWith(u8, &header, "Event Horizon"))
        {
            log.err("{s}: not a GRF archive, signature is {any}", .{ path, header[0..16] });
            return error.InvalidArchive;
        }

        const version = std.mem.readInt(u32, header[42..46], .little);

        if (version != 0x200 and version != 0x300) {
            log.err("{s}: unsupported GRF version 0x{x}, expected 0x200 or 0x300", .{ path, version });
            return error.InvalidArchive;
        }

        log.info("version: 0x{x}", .{version});

        var table_offset: u64 = undefined;
        var real_file_count: u64 = undefined;

        if (version == 0x200) {
            table_offset = std.mem.readInt(u32, header[30..34], .little);
            const seeds: u64 = std.mem.readInt(u32, header[34..38], .little);
            const file_count: u64 = std.mem.readInt(u32, header[38..42], .little);
            real_file_count = file_count -| seeds -| 7;
        } else {
            table_offset = std.mem.readInt(u64, header[30..38], .little);
            real_file_count = std.mem.readInt(u32, header[38..42], .little);
        }

        if (46 + table_offset > stat.size) {
            log.err("{s}: file table offset {d} lies past the end of a {d}-byte file", .{ path, table_offset, stat.size });
            return error.InvalidArchive;
        }

        const sizes_at = 46 + table_offset + @as(u64, if (version == 0x300) 4 else 0);

        var sizes: [8]u8 = undefined;
        if (try file.readPositionalAll(io, &sizes, sizes_at) != sizes.len) return error.InvalidArchive;

        const pack_size = std.mem.readInt(u32, sizes[0..4], .little);
        const real_size = std.mem.readInt(u32, sizes[4..8], .little);

        if (pack_size == 0 or real_size == 0) {
            log.err("{s}: empty file table, packed {d} bytes and unpacked {d}", .{ path, pack_size, real_size });
            return error.InvalidArchive;
        }

        var t = Io.Timestamp.now(io, .awake);

        const compressed = try gpa.alloc(u8, pack_size);
        defer gpa.free(compressed);
        if (try file.readPositionalAll(io, compressed, sizes_at + 8) != compressed.len) return error.InvalidArchive;

        log.info("read in {f}", .{t.untilNow(io, .awake)});

        const mtime: u64 = @intCast(@max(0, stat.mtime.toSeconds()));

        t = Io.Timestamp.now(io, .awake);

        // Hashing the packed table rather than the inflated one: same coverage,
        // fewer bytes, and it is already in hand. mtime is folded in because the
        // table cannot distinguish an entry patched in place at the same offset
        // and packed length.
        var hasher = std.hash.Fnv1a_64.init();
        hasher.update(&header);
        hasher.update(compressed);
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, mtime)));
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, stat.size)));

        var id: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&id, "{x:0>16}", .{hasher.final()}) catch unreachable;

        log.info("id {s} computed in {f}", .{ &id, t.untilNow(io, .awake) });

        t = Io.Timestamp.now(io, .awake);

        const table = try gpa.alloc(u8, real_size);
        errdefer gpa.free(table);

        const inflated = inflateInto(compressed, table) catch |err| {
            log.err("{s}: file table does not inflate: {t}", .{ path, err });
            return error.InvalidArchive;
        };

        log.info("inflated in {f}", .{t.untilNow(io, .awake)});

        if (inflated != real_size) {
            log.err("{s}: file table inflated to {d} bytes, header promised {d}", .{ path, inflated, real_size });
            return error.InvalidArchive;
        }

        var map: Io.File.MemoryMap = try .create(io, file, .{
            .len = @intCast(stat.size),
            .protection = .{ .read = true, .write = false },
            .populate = false,
        });
        errdefer map.destroy(io);

        log.info("vsize: {d} MB", .{(procStatusKb(io, "VmSize") orelse 0) / 1024});

        var archive: Archive = .{
            .id = id,
            .version = version,
            .real_file_count = real_file_count,
            .table = table,
            .index = .empty,
            .arena = .init(gpa),
            .map = map,
            .file = file,
        };
        errdefer archive.arena.deinit();

        const walked = try archive.buildIndex(io);

        if (walked != archive.real_file_count) {
            log.err("{s}: walked {d} entries, header claims {d}", .{ path, walked, archive.real_file_count });
            return error.InvalidArchive;
        }

        return archive;
    }

    pub fn deinit(archive: *Archive, gpa: Allocator, io: Io) void {
        archive.arena.deinit();
        archive.map.destroy(io);
        archive.file.close(io);
        gpa.free(archive.table);
    }

    fn buildIndex(archive: *Archive, io: Io) Allocator.Error!usize {
        const arena = archive.arena.allocator();
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        try index.ensureTotalCapacity(arena, @intCast(@min(archive.real_file_count, std.math.maxInt(u32))));

        var at: usize = 0;
        var count: usize = 0;

        const t = Io.Timestamp.now(io, .awake);

        while (archive.entryAt(at)) |entry| {
            const offset: u32 = @intCast(at);

            for (entry.name) |byte| {
                if (byte < 0x80) continue;

                try index.put(arena, try normalizeAlloc(arena, try toMojibake(arena, entry.name)), offset);
                if (try decodeCp949(arena, entry.name)) |korean| {
                    try index.put(arena, try normalizeAlloc(arena, korean), offset);
                }
                break;
            }

            try index.put(arena, try normalizeAlloc(arena, entry.name), offset);

            at += entry.name.len + 1 + archive.metaLen();
            count += 1;
        }

        log.info("index built in {f}", .{t.untilNow(io, .awake)});
        log.info("index size: {d}", .{index.count()});
        log.info("rss: {d} MB", .{(procStatusKb(io, "VmRSS") orelse 0) / 1024});

        archive.index = index;

        return count;
    }

    pub fn lookup(archive: *const Archive, normalized: []const u8) ?Entry {
        const at = archive.index.get(normalized) orelse return null;
        return archive.entryAt(at);
    }

    /// Walk the file table, yielding every entry name as stored.
    pub fn names(archive: *const Archive) NameIterator {
        return .{ .archive = archive, .at = 0 };
    }

    pub const NameIterator = struct {
        archive: *const Archive,
        at: usize,

        pub fn next(it: *NameIterator) ?[]const u8 {
            const entry = it.archive.entryAt(it.at) orelse return null;
            it.at += entry.name.len + 1 + it.archive.metaLen();
            return entry.name;
        }
    };

    pub fn entryAt(archive: *const Archive, at: usize) ?Entry {
        if (at >= archive.table.len) return null;
        const rest = archive.table[at..];
        const name_len = std.mem.findScalar(u8, rest, 0) orelse return null;
        const name = rest[0..name_len];

        if (rest.len < name_len + 1 + archive.metaLen()) return null;
        const meta = rest[name_len + 1 ..][0..archive.metaLen()];

        return .{
            .name = name,
            .pack_size = std.mem.readInt(u32, meta[0..4], .little),
            .length_aligned = std.mem.readInt(u32, meta[4..8], .little),
            .real_size = std.mem.readInt(u32, meta[8..12], .little),
            .flags = meta[12],
            .position = if (archive.version == 0x300)
                std.mem.readInt(u64, meta[13..21], .little)
            else
                std.mem.readInt(u32, meta[13..17], .little),
        };
    }

    fn slice(archive: *const Archive, entry: Entry, len: u32) ?[]const u8 {
        const start = std.math.add(u64, entry.position, 46) catch return null;
        const end = std.math.add(u64, start, len) catch return null;
        if (end > archive.map.memory.len) return null;
        return archive.map.memory[@intCast(start)..@intCast(end)];
    }

    /// The entry's stored deflate stream, straight from the mapping. Only for
    /// entries the GRF holds in plain deflate: an encrypted one has to go
    /// through `decrypt` first, so there is no mapped range to hand out.
    pub fn rawIfPlain(archive: *const Archive, entry: Entry) ?[]const u8 {
        if (entry.flags != flag_file) return null;
        return archive.slice(entry, entry.pack_size);
    }

    /// Undo the DES pass an encrypted entry went through, leaving plain
    /// deflate data trimmed back to its packed length.
    fn decrypt(archive: *const Archive, gpa: Allocator, entry: Entry) ![]u8 {
        // Encrypted entries are stored padded out to a whole number of blocks.
        const stored = archive.slice(entry, entry.length_aligned) orelse
            return archive.outOfBounds(entry, entry.length_aligned);

        if (entry.pack_size > stored.len) return archive.outOfBounds(entry, entry.pack_size);

        const data = try gpa.dupe(u8, stored);
        errdefer gpa.free(data);

        switch (entry.flags) {
            flag_encrypt_header => des.decryptHeader(data),
            flag_encrypt_mixed, flag_encrypt_mixed_alt => {
                const c = des.cycle(entry.name, entry.pack_size);
                des.decryptMixed(data, c.cycle, c.is_data_crypted);
            },
            else => |flags| {
                log.err("{s}: entry has flags {d}, which needs a custom decryption key", .{ entry.name, flags });
                return error.Unsupported;
            },
        }

        return data[0..entry.pack_size];
    }

    fn outOfBounds(archive: *const Archive, entry: Entry, len: u32) error{InvalidArchive} {
        _ = archive;
        log.err("{s}: entry data at {d} (+{d} bytes) lies outside the archive", .{ entry.name, entry.position, len });
        return error.InvalidArchive;
    }

    /// Inflate an entry. The caller owns the returned bytes.
    pub fn inflate(archive: *const Archive, gpa: Allocator, entry: Entry) ![]u8 {
        var decrypted: ?[]u8 = null;
        defer if (decrypted) |d| gpa.free(d.ptr[0..entry.length_aligned]);

        const stream = if (entry.flags == flag_file)
            archive.slice(entry, entry.pack_size) orelse return archive.outOfBounds(entry, entry.pack_size)
        else blk: {
            decrypted = try archive.decrypt(gpa, entry);
            break :blk decrypted.?;
        };

        const data = try gpa.alloc(u8, entry.real_size);
        errdefer gpa.free(data);

        const inflated = inflateInto(stream, data) catch |err| {
            log.err("{s}: does not inflate: {t}", .{ entry.name, err });
            return error.InvalidArchive;
        };

        if (inflated != entry.real_size) {
            log.err("{s}: inflated to {d} bytes, entry header promised {d}", .{ entry.name, inflated, entry.real_size });
            return error.InvalidArchive;
        }

        return data;
    }
};

pub const Entry = struct {
    name: []const u8,
    pack_size: u32,
    length_aligned: u32,
    real_size: u32,
    flags: u8,
    position: u64,
};

/// Stored compressed only, no DES.
const flag_file = 1;

/// DES over the first 20 blocks only.
const flag_encrypt_header = 2;

/// DES over the header blocks, then one block in every cycle.
const flag_encrypt_mixed = 3;

/// Same as `flag_encrypt_mixed`, seen on older archives.
const flag_encrypt_mixed_alt = 5;

/// Inflate a zlib stream into `out`, returning how many bytes it produced. A
/// stream longer than `out` is an error, a shorter one is for the caller to
/// judge.
fn inflateInto(compressed: []const u8, out: []u8) !usize {
    var input: Io.Reader = .fixed(compressed);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&input, .zlib, &window);
    var output: Io.Writer = .fixed(out);

    const n = decompress.reader.streamRemaining(&output) catch |err| switch (err) {
        error.ReadFailed => return decompress.err.?,
        error.WriteFailed => return error.StreamTooLong,
    };
    return n;
}

fn procStatusKb(io: Io, field: []const u8) ?u64 {
    var buffer: [4096]u8 = undefined;
    const status = Io.Dir.cwd().readFile(io, "/proc/self/status", &buffer) catch return null;

    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, field)) continue;
        const rest = line[field.len..];
        if (rest.len == 0 or rest[0] != ':') continue;
        var words = std.mem.tokenizeAny(u8, rest[1..], " \t");
        return std.fmt.parseInt(u64, words.next() orelse return null, 10) catch null;
    }

    return null;
}

/// Lowercase ASCII and turn `\` into `/`, in place.
pub fn normalize(name: []u8) void {
    for (name) |*b| {
        b.* = if (b.* == '\\') '/' else std.ascii.toLower(b.*);
    }
}

pub fn normalizeAlloc(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    const out = try gpa.dupe(u8, name);
    normalize(out);
    return out;
}

/// WHATWG `index-euc-kr`: the code point for each pointer, as little-endian
/// u16, 0 where there is none.
const euc_kr_index = @embedFile("euc_kr.bin");

/// Decode an EUC-KR (CP949) name to UTF-8, or null if it is not valid.
fn decodeCp949(gpa: Allocator, name: []const u8) Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, name.len * 3 / 2);
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i < name.len) : (i += 1) {
        const lead = name[i];
        if (lead < 0x80) {
            try out.append(gpa, lead);
            continue;
        }
        if (lead == 0x80 or lead == 0xff or i + 1 == name.len) {
            out.deinit(gpa);
            return null;
        }

        i += 1;
        const trail = name[i];
        if (trail < 0x41 or trail == 0xff) {
            out.deinit(gpa);
            return null;
        }

        const pointer = (@as(usize, lead) - 0x81) * 190 + (trail - 0x41);
        const code_point = std.mem.readInt(u16, euc_kr_index[pointer * 2 ..][0..2], .little);
        if (code_point == 0) {
            out.deinit(gpa);
            return null;
        }

        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(code_point, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..len]);
    }

    return try out.toOwnedSlice(gpa);
}

/// Read each byte as a Latin-1 character, which is how names come out of a
/// client that guessed the wrong encoding.
fn toMojibake(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, name.len * 2);
    for (name) |b| {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(b, &buf) catch unreachable;
        out.appendSliceAssumeCapacity(buf[0..len]);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn expectNormalized(input: []const u8, expected: []const u8) !void {
    const out = try normalizeAlloc(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualSlices(u8, expected, out);
}

test "lowercases and flips separators" {
    try expectNormalized("DATA\\Texture\\FOO.BMP", "data/texture/foo.bmp");
}

test "leaves high bytes untouched" {
    try expectNormalized(&.{ 'A', 0xC0, 0xAF }, &.{ 'a', 0xC0, 0xAF });
}

test "is idempotent" {
    const once = try normalizeAlloc(testing.allocator, "DATA\\Foo.BMP");
    defer testing.allocator.free(once);
    try expectNormalized(once, once);
}

test "lowercases bytes that may be cp949 trail bytes" {
    try expectNormalized(&.{ 0xB0, 0x41 }, &.{ 0xB0, 0x61 });
}

test "decodes cp949 names" {
    const out = (try decodeCp949(testing.allocator, "\xc7\xc1\xb7\xd0\xc5\xd7\xb6\xf3\xc0\xfc\xc1\xfd01.txt")).?;
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("프론테라전집01.txt", out);
}

test "passes ascii through" {
    const out = (try decodeCp949(testing.allocator, "data/foo.txt")).?;
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("data/foo.txt", out);
}

test "rejects invalid cp949" {
    try testing.expectEqual(null, try decodeCp949(testing.allocator, &.{0x80}));
    try testing.expectEqual(null, try decodeCp949(testing.allocator, &.{0xb0}));
}

test "reinterprets bytes as latin1" {
    const out = try toMojibake(testing.allocator, "\xc7\xc1\xb7\xd0\xc5\xd7\xb6\xf3\xc0\xfc\xc1\xfd01.txt");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ÇÁ·ÐÅ×¶óÀüÁý01.txt", out);
}

test "inflates a zlib stream and refuses one that overflows" {
    const compressed = [_]u8{ 0x78, 0x9c, 0x4b, 0x4c, 0x4a, 0x06, 0x00, 0x02, 0x4d, 0x01, 0x27 };
    var out: [3]u8 = undefined;
    try testing.expectEqual(3, try inflateInto(&compressed, &out));
    try testing.expectEqualStrings("abc", &out);

    var short: [2]u8 = undefined;
    try testing.expectError(error.StreamTooLong, inflateInto(&compressed, &short));
}
