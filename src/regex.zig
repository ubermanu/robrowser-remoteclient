//! A small byte-oriented regex engine for the search endpoint. Always case
//! insensitive (ASCII only), with leftmost-first semantics like the `regex`
//! crate. Matching runs on a Pike VM, so time stays linear in the input.
//!
//! Supported: literals, `.`, classes with ranges and negation, `\d \w \s` and
//! their negations, `\xHH`, `\0`, `\n \r \t \f \v`, groups `(...)` and
//! `(?:...)`, `|`, `* + ? {n} {n,} {n,m}` with lazy variants, `^` and `$`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ByteSet = std.StaticBitSet(256);

/// Caps the compiled program, since counted repetitions are expanded.
const max_program_len = 1 << 16;
const max_repeat = 1000;

pub const Error = error{InvalidRegex} || Allocator.Error;

const Inst = union(enum) {
    set: ByteSet,
    /// Try `x` first, then `y`.
    split: struct { x: u32, y: u32 },
    jmp: u32,
    assert_start,
    assert_end,
    match,
};

pub const Match = struct { start: usize, end: usize };

pub const Regex = struct {
    program: []const Inst,
    /// Bytes a match can start with, or null when it may be empty.
    first: ?ByteSet,
    /// Scratch space for the VM, sized to the program.
    current: Threads,
    next: Threads,
    stack: []u32,

    pub fn compile(gpa: Allocator, pattern: []const u8) Error!Regex {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        var parser: Parser = .{ .arena = arena.allocator(), .pattern = pattern };
        const node = try parser.parse();

        var compiler: Compiler = .{ .gpa = gpa };
        errdefer compiler.program.deinit(gpa);
        try compiler.emitNode(node);
        _ = try compiler.emit(.match);

        const program = try compiler.program.toOwnedSlice(gpa);
        errdefer gpa.free(program);

        var regex: Regex = .{
            .program = program,
            .first = null,
            .current = try .init(gpa, program.len),
            .next = undefined,
            .stack = undefined,
        };
        errdefer regex.current.deinit(gpa);
        regex.next = try .init(gpa, program.len);
        errdefer regex.next.deinit(gpa);
        // Each pc pushes at most two others, and only on its first visit.
        regex.stack = try gpa.alloc(u32, 2 * program.len + 1);

        regex.first = regex.firstBytes();

        return regex;
    }

    pub fn deinit(regex: *Regex, gpa: Allocator) void {
        gpa.free(regex.stack);
        regex.next.deinit(gpa);
        regex.current.deinit(gpa);
        gpa.free(regex.program);
    }

    /// Iterate over the successive non-overlapping matches in `input`.
    pub fn iterator(regex: *Regex, input: []const u8) Iterator {
        return .{ .regex = regex, .input = input, .at = 0 };
    }

    pub const Iterator = struct {
        regex: *Regex,
        input: []const u8,
        at: usize,

        pub fn next(it: *Iterator) ?[]const u8 {
            if (it.at > it.input.len) return null;
            const found = it.regex.find(it.input, it.at) orelse {
                it.at = it.input.len + 1;
                return null;
            };
            it.at = if (found.end == found.start) found.end + 1 else found.end;
            return it.input[found.start..found.end];
        }
    };

    /// Leftmost-first match starting the search at `from`.
    pub fn find(regex: *Regex, input: []const u8, from: usize) ?Match {
        var matched: ?Match = null;
        var current = &regex.current;
        var next = &regex.next;
        current.clear();

        var pos = from;
        while (pos <= input.len) : (pos += 1) {
            if (matched == null) {
                if (current.len == 0) {
                    if (regex.first) |first| {
                        while (pos < input.len and !first.isSet(input[pos])) pos += 1;
                        if (pos == input.len) break;
                    }
                }
                regex.addThread(current, 0, pos, input.len, pos);
            }

            if (current.len == 0) break;

            next.clear();

            for (current.pcs[0..current.len]) |pc| {
                const start = current.starts[pc];
                switch (regex.program[pc]) {
                    .set => |set| if (pos < input.len and set.isSet(input[pos])) {
                        regex.addThread(next, pc + 1, pos + 1, input.len, start);
                    },
                    .match => {
                        matched = .{ .start = start, .end = pos };
                        break;
                    },
                    else => unreachable,
                }
            }

            std.mem.swap(*Threads, &current, &next);
        }

        return matched;
    }

    /// Follow every empty transition from `pc`, adding the threads that wait
    /// on a byte (or match) in priority order.
    fn addThread(regex: *Regex, list: *Threads, pc: u32, pos: usize, len: usize, start: usize) void {
        var top: usize = 0;
        regex.stack[top] = pc;
        top += 1;

        while (top > 0) {
            top -= 1;
            const at = regex.stack[top];
            if (list.contains(at)) continue;
            list.add(at, start);

            switch (regex.program[at]) {
                .jmp => |target| {
                    regex.stack[top] = target;
                    top += 1;
                },
                .split => |split| {
                    regex.stack[top] = split.y;
                    regex.stack[top + 1] = split.x;
                    top += 2;
                },
                .assert_start => if (pos == 0) {
                    regex.stack[top] = at + 1;
                    top += 1;
                },
                .assert_end => if (pos == len) {
                    regex.stack[top] = at + 1;
                    top += 1;
                },
                .set, .match => list.keep(at),
            }
        }
    }

    fn firstBytes(regex: *Regex) ?ByteSet {
        var first: ByteSet = .initEmpty();
        var top: usize = 0;
        regex.stack[top] = 0;
        top += 1;
        var visited = std.bit_set.ArrayBitSet(usize, max_program_len).initEmpty();

        while (top > 0) {
            top -= 1;
            const at = regex.stack[top];
            if (visited.isSet(at)) continue;
            visited.set(at);

            switch (regex.program[at]) {
                .jmp => |target| {
                    regex.stack[top] = target;
                    top += 1;
                },
                .split => |split| {
                    regex.stack[top] = split.y;
                    regex.stack[top + 1] = split.x;
                    top += 2;
                },
                .assert_start, .assert_end, .match => return null,
                .set => |set| first.setUnion(set),
            }
        }

        return first;
    }
};

/// Sparse set of program counters, iterated in insertion order.
const Threads = struct {
    /// Every pc visited while following empty transitions, to stop loops.
    visited: []u32,
    visited_len: usize,
    dense_index: []u32,
    /// Threads waiting on a byte, in priority order.
    pcs: []u32,
    len: usize,
    starts: []usize,

    fn init(gpa: Allocator, size: usize) Allocator.Error!Threads {
        const visited = try gpa.alloc(u32, size);
        errdefer gpa.free(visited);
        const dense_index = try gpa.alloc(u32, size);
        errdefer gpa.free(dense_index);
        const pcs = try gpa.alloc(u32, size);
        errdefer gpa.free(pcs);
        const starts = try gpa.alloc(usize, size);
        return .{
            .visited = visited,
            .visited_len = 0,
            .dense_index = dense_index,
            .pcs = pcs,
            .len = 0,
            .starts = starts,
        };
    }

    fn deinit(t: *Threads, gpa: Allocator) void {
        gpa.free(t.starts);
        gpa.free(t.pcs);
        gpa.free(t.dense_index);
        gpa.free(t.visited);
    }

    fn clear(t: *Threads) void {
        t.visited_len = 0;
        t.len = 0;
    }

    fn contains(t: *const Threads, pc: u32) bool {
        const i = t.dense_index[pc];
        return i < t.visited_len and t.visited[i] == pc;
    }

    fn add(t: *Threads, pc: u32, start: usize) void {
        t.dense_index[pc] = @intCast(t.visited_len);
        t.visited[t.visited_len] = pc;
        t.visited_len += 1;
        t.starts[pc] = start;
    }

    fn keep(t: *Threads, pc: u32) void {
        t.pcs[t.len] = pc;
        t.len += 1;
    }
};

const Node = union(enum) {
    empty,
    set: ByteSet,
    assert_start,
    assert_end,
    concat: []const Node,
    alternation: []const Node,
    repeat: Repeat,

    const Repeat = struct {
        node: *const Node,
        min: u32,
        max: ?u32,
        greedy: bool,
    };
};

const Parser = struct {
    arena: Allocator,
    pattern: []const u8,
    at: usize = 0,

    fn parse(p: *Parser) Error!Node {
        const node = try p.parseAlternation();
        if (p.at != p.pattern.len) return error.InvalidRegex;
        return node;
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.at < p.pattern.len) p.pattern[p.at] else null;
    }

    fn eat(p: *Parser, c: u8) bool {
        if (p.peek() == c) {
            p.at += 1;
            return true;
        }
        return false;
    }

    fn parseAlternation(p: *Parser) Error!Node {
        var branches: std.ArrayList(Node) = .empty;
        try branches.append(p.arena, try p.parseConcat());

        while (p.eat('|')) {
            try branches.append(p.arena, try p.parseConcat());
        }

        if (branches.items.len == 1) return branches.items[0];
        return .{ .alternation = branches.items };
    }

    fn parseConcat(p: *Parser) Error!Node {
        var items: std.ArrayList(Node) = .empty;

        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            try items.append(p.arena, try p.parseRepeat());
        }

        return switch (items.items.len) {
            0 => .empty,
            1 => items.items[0],
            else => .{ .concat = items.items },
        };
    }

    fn parseRepeat(p: *Parser) Error!Node {
        var node = try p.parseAtom();

        while (p.peek()) |c| {
            var min: u32 = undefined;
            var max: ?u32 = undefined;

            switch (c) {
                '*' => {
                    p.at += 1;
                    min = 0;
                    max = null;
                },
                '+' => {
                    p.at += 1;
                    min = 1;
                    max = null;
                },
                '?' => {
                    p.at += 1;
                    min = 0;
                    max = 1;
                },
                '{' => {
                    const saved = p.at;
                    p.at += 1;
                    if (!try p.parseCounts(&min, &max)) {
                        // Not a counted repetition: a literal brace.
                        p.at = saved;
                        break;
                    }
                },
                else => break,
            }

            if (node == .assert_start or node == .assert_end or node == .empty) {
                return error.InvalidRegex;
            }

            const greedy = !p.eat('?');
            const inner = try p.arena.create(Node);
            inner.* = node;
            node = .{ .repeat = .{ .node = inner, .min = min, .max = max, .greedy = greedy } };
        }

        return node;
    }

    fn parseCounts(p: *Parser, min: *u32, max: *?u32) Error!bool {
        min.* = p.parseNumber() orelse return false;
        if (p.eat('}')) {
            max.* = min.*;
        } else if (p.eat(',')) {
            if (p.eat('}')) {
                max.* = null;
            } else {
                max.* = p.parseNumber() orelse return false;
                if (!p.eat('}')) return false;
            }
        } else {
            return false;
        }

        if (min.* > max_repeat) return error.InvalidRegex;
        if (max.*) |m| if (m > max_repeat or m < min.*) return error.InvalidRegex;
        return true;
    }

    fn parseNumber(p: *Parser) ?u32 {
        const start = p.at;
        while (p.peek()) |c| {
            if (!std.ascii.isDigit(c)) break;
            p.at += 1;
        }
        return std.fmt.parseInt(u32, p.pattern[start..p.at], 10) catch null;
    }

    fn parseAtom(p: *Parser) Error!Node {
        const c = p.peek() orelse return error.InvalidRegex;
        p.at += 1;

        switch (c) {
            '(' => {
                if (p.eat('?')) {
                    if (!p.eat(':')) return error.InvalidRegex;
                }
                const inner = try p.parseAlternation();
                if (!p.eat(')')) return error.InvalidRegex;
                return inner;
            },
            '[' => return .{ .set = try p.parseClass() },
            '.' => {
                var set: ByteSet = .initFull();
                set.unset('\n');
                return .{ .set = set };
            },
            '^' => return .assert_start,
            '$' => return .assert_end,
            '\\' => return .{ .set = try p.parseEscape() },
            '*', '+', '?', ')' => return error.InvalidRegex,
            else => return .{ .set = literal(c) },
        }
    }

    fn parseEscape(p: *Parser) Error!ByteSet {
        const c = p.peek() orelse return error.InvalidRegex;
        p.at += 1;

        return switch (c) {
            'd' => digits(),
            'D' => complement(digits()),
            'w' => word(),
            'W' => complement(word()),
            's' => space(),
            'S' => complement(space()),
            else => literal(try p.escapedByte(c)),
        };
    }

    fn escapedByte(p: *Parser, c: u8) Error!u8 {
        return switch (c) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'f' => 0x0c,
            'v' => 0x0b,
            '0' => 0,
            'x' => {
                if (p.at + 2 > p.pattern.len) return error.InvalidRegex;
                const byte = std.fmt.parseInt(u8, p.pattern[p.at .. p.at + 2], 16) catch
                    return error.InvalidRegex;
                p.at += 2;
                return byte;
            },
            else => if (std.ascii.isAlphanumeric(c)) error.InvalidRegex else c,
        };
    }

    fn parseClass(p: *Parser) Error!ByteSet {
        const negated = p.eat('^');
        var set: ByteSet = .initEmpty();
        var first = true;

        while (true) {
            const c = p.peek() orelse return error.InvalidRegex;
            if (c == ']' and !first) {
                p.at += 1;
                break;
            }
            first = false;
            p.at += 1;

            var low: u8 = c;
            if (c == '\\') {
                const e = p.peek() orelse return error.InvalidRegex;
                p.at += 1;
                switch (e) {
                    'd', 'D', 'w', 'W', 's', 'S' => {
                        p.at -= 1;
                        set.setUnion(try p.parseEscape());
                        continue;
                    },
                    else => low = try p.escapedByte(e),
                }
            }

            var high = low;
            if (p.peek() == '-' and p.at + 1 < p.pattern.len and p.pattern[p.at + 1] != ']') {
                p.at += 1;
                const h = p.peek().?;
                p.at += 1;
                high = if (h == '\\') blk: {
                    const e = p.peek() orelse return error.InvalidRegex;
                    p.at += 1;
                    break :blk try p.escapedByte(e);
                } else h;
                if (high < low) return error.InvalidRegex;
            }

            set.setRangeValue(.{ .start = low, .end = @as(usize, high) + 1 }, true);
        }

        fold(&set);
        return if (negated) complement(set) else set;
    }
};

fn literal(c: u8) ByteSet {
    var set: ByteSet = .initEmpty();
    set.set(c);
    fold(&set);
    return set;
}

/// Add the other ASCII case of every letter in the set.
fn fold(set: *ByteSet) void {
    for ('a'..'z' + 1) |lower| {
        const upper = lower - ('a' - 'A');
        if (set.isSet(lower) or set.isSet(upper)) {
            set.set(lower);
            set.set(upper);
        }
    }
}

fn complement(set: ByteSet) ByteSet {
    var out = set;
    out.toggleAll();
    return out;
}

fn digits() ByteSet {
    var set: ByteSet = .initEmpty();
    set.setRangeValue(.{ .start = '0', .end = '9' + 1 }, true);
    return set;
}

fn word() ByteSet {
    var set = digits();
    set.setRangeValue(.{ .start = 'a', .end = 'z' + 1 }, true);
    set.setRangeValue(.{ .start = 'A', .end = 'Z' + 1 }, true);
    set.set('_');
    return set;
}

fn space() ByteSet {
    var set: ByteSet = .initEmpty();
    for ([_]u8{ ' ', '\t', '\n', '\r', 0x0b, 0x0c }) |c| set.set(c);
    return set;
}

const Compiler = struct {
    gpa: Allocator,
    program: std.ArrayList(Inst) = .empty,

    fn emit(c: *Compiler, inst: Inst) Error!u32 {
        if (c.program.items.len >= max_program_len) return error.InvalidRegex;
        try c.program.append(c.gpa, inst);
        return @intCast(c.program.items.len - 1);
    }

    fn pc(c: *const Compiler) u32 {
        return @intCast(c.program.items.len);
    }

    fn emitNode(c: *Compiler, node: Node) Error!void {
        switch (node) {
            .empty => {},
            .set => |set| _ = try c.emit(.{ .set = set }),
            .assert_start => _ = try c.emit(.assert_start),
            .assert_end => _ = try c.emit(.assert_end),
            .concat => |items| for (items) |item| try c.emitNode(item),
            .alternation => |branches| {
                var jumps: std.ArrayList(u32) = .empty;
                defer jumps.deinit(c.gpa);

                for (branches, 0..) |branch, i| {
                    if (i + 1 < branches.len) {
                        const split = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
                        c.program.items[split].split.x = c.pc();
                        try c.emitNode(branch);
                        try jumps.append(c.gpa, try c.emit(.{ .jmp = 0 }));
                        c.program.items[split].split.y = c.pc();
                    } else {
                        try c.emitNode(branch);
                    }
                }

                for (jumps.items) |jump| c.program.items[jump] = .{ .jmp = c.pc() };
            },
            .repeat => |r| {
                for (0..r.min) |_| try c.emitNode(r.node.*);

                if (r.max) |max| {
                    for (r.min..max) |_| {
                        const split = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
                        try c.emitNode(r.node.*);
                        c.setSplit(split, split + 1, c.pc(), r.greedy);
                    }
                } else {
                    const split = try c.emit(.{ .split = .{ .x = 0, .y = 0 } });
                    try c.emitNode(r.node.*);
                    _ = try c.emit(.{ .jmp = split });
                    c.setSplit(split, split + 1, c.pc(), r.greedy);
                }
            },
        }
    }

    fn setSplit(c: *Compiler, at: u32, body: u32, out: u32, greedy: bool) void {
        c.program.items[at] = .{ .split = if (greedy)
            .{ .x = body, .y = out }
        else
            .{ .x = out, .y = body } };
    }
};

const testing = std.testing;

fn expectMatches(pattern: []const u8, input: []const u8, expected: []const []const u8) !void {
    var regex = try Regex.compile(testing.allocator, pattern);
    defer regex.deinit(testing.allocator);

    var it = regex.iterator(input);
    for (expected) |want| {
        const got = it.next() orelse return error.TestExpectedMoreMatches;
        try testing.expectEqualStrings(want, got);
    }
    try testing.expectEqual(null, it.next());
}

test "matches literals case-insensitively" {
    try expectMatches("data", "DATA\\Data\\x", &.{ "DATA", "Data" });
}

test "lists a directory the way the viewers ask" {
    try expectMatches("data\\\\[^\\0]+", "data\\texture\\foo.bmp", &.{"data\\texture\\foo.bmp"});
    try expectMatches("data\\\\texture\\\\[^\\\\]+", "data\\texture\\foo\\bar.bmp", &.{"data\\texture\\foo"});
}

test "is leftmost-first" {
    try expectMatches("a|ab", "ab", &.{"a"});
    try expectMatches("ab|a", "ab", &.{"ab"});
    try expectMatches("a+?", "aaa", &.{ "a", "a", "a" });
    try expectMatches("a+", "aaa", &.{"aaa"});
}

test "supports classes, escapes and anchors" {
    try expectMatches("[a-c]+", "xxABCabcd", &.{"ABCabc"});
    try expectMatches("[^a]", "aAb", &.{"b"});
    try expectMatches("\\d{2,3}", "1 12 12345", &.{ "12", "123", "45" });
    try expectMatches("\\.bmp$", "a.bmp.bmp", &.{".bmp"});
    try expectMatches("^a", "aa", &.{"a"});
    try expectMatches("\\x41", "a", &.{"a"});
    try expectMatches("(?:ab)*c", "ababc c", &.{ "ababc", "c" });
    try expectMatches("a{,", "a{,", &.{"a{,"});
}

test "matches bytes past ASCII" {
    try expectMatches("[^\\0]+", "\xb3\xb2.imf", &.{"\xb3\xb2.imf"});
    try expectMatches(".", "\xff", &.{"\xff"});
}

test "reports empty matches once per position" {
    try expectMatches("x*", "ab", &.{ "", "", "" });
}

test "rejects malformed patterns" {
    try testing.expectError(error.InvalidRegex, Regex.compile(testing.allocator, "("));
    try testing.expectError(error.InvalidRegex, Regex.compile(testing.allocator, "[a"));
    try testing.expectError(error.InvalidRegex, Regex.compile(testing.allocator, "*"));
    try testing.expectError(error.InvalidRegex, Regex.compile(testing.allocator, "\\q"));
    try testing.expectError(error.InvalidRegex, Regex.compile(testing.allocator, "a{1001}"));
}
