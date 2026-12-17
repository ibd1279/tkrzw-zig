//! Golden compatibility tests: files written by upstream tkrzw.
//!
//! tests/golden/ holds database files written by the official tkrzw library
//! (tests/golden/generate_golden.py), each with a `.expect` file in which
//! upstream describes what it reads back from it: the record count, every
//! record in its iteration order (key, value size and SHA-256), what Get
//! returns for each key, keys that must be absent, and selected Inspect
//! values. tests/golden/INDEX lists the fixtures; a fixture for a feature
//! the port does not read yet is marked `parked #<issue>` and not opened.
//!
//! Each readable fixture is opened read-only through PolyDBM, the path
//! production uses, and must match upstream exactly, except for the known
//! divergences listed below with their issues.

const std = @import("std");
const tkrzw = @import("tkrzw_zig");
const PolyDBM = tkrzw.PolyDBM;
const PolyError = tkrzw.dbm_poly.PolyError;

const Sha256 = std.crypto.hash.sha2.Sha256;

const golden_dir = "tests/golden";

const RecordDigest = struct {
    key: []const u8,
    size: usize,
    digest: [Sha256.digest_length]u8,

    fn lessThan(_: void, a: RecordDigest, b: RecordDigest) bool {
        return switch (std.mem.order(u8, a.key, b.key)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, &a.digest, &b.digest) == .lt,
        };
    }

    fn eql(a: RecordDigest, b: RecordDigest) bool {
        return std.mem.eql(u8, a.key, b.key) and a.size == b.size and
            std.mem.eql(u8, &a.digest, &b.digest);
    }
};

const Expectation = struct {
    ordered: bool = false,
    count: i64 = -1,
    records: std.ArrayList(RecordDigest) = .empty,
    gets: std.ArrayList(RecordDigest) = .empty,
    absent: std.ArrayList([]const u8) = .empty,
    inspect: std.ArrayList([2][]const u8) = .empty,

    fn deinit(self: *Expectation, alloc: std.mem.Allocator) void {
        self.records.deinit(alloc);
        self.gets.deinit(alloc);
        self.absent.deinit(alloc);
        self.inspect.deinit(alloc);
    }

    fn inspectValue(self: *const Expectation, name: []const u8) ?[]const u8 {
        for (self.inspect.items) |kv| {
            if (std.mem.eql(u8, kv[0], name)) return kv[1];
        }
        return null;
    }
};

/// Parses a .expect file. Keys are decoded into `arena`.
fn parseExpectation(arena: std.mem.Allocator, alloc: std.mem.Allocator, text: []const u8) !Expectation {
    var exp: Expectation = .{};
    errdefer exp.deinit(alloc);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const tag = fields.next().?;
        if (std.mem.eql(u8, tag, "ordered")) {
            exp.ordered = std.mem.eql(u8, fields.next().?, "1");
        } else if (std.mem.eql(u8, tag, "count")) {
            exp.count = try std.fmt.parseInt(i64, fields.next().?, 10);
        } else if (std.mem.eql(u8, tag, "record") or std.mem.eql(u8, tag, "get")) {
            const key = try decodeHex(arena, fields.next().?);
            const size = try std.fmt.parseInt(usize, fields.next().?, 10);
            var digest: [Sha256.digest_length]u8 = undefined;
            _ = try std.fmt.hexToBytes(&digest, fields.next().?);
            const rec: RecordDigest = .{ .key = key, .size = size, .digest = digest };
            if (tag[0] == 'r') try exp.records.append(alloc, rec) else try exp.gets.append(alloc, rec);
        } else if (std.mem.eql(u8, tag, "absent")) {
            try exp.absent.append(alloc, try decodeHex(arena, fields.next().?));
        } else if (std.mem.eql(u8, tag, "inspect")) {
            const name = fields.next().?;
            try exp.inspect.append(alloc, .{ name, fields.rest() });
        } else {
            return error.UnknownExpectationLine;
        }
    }
    return exp;
}

fn decodeHex(arena: std.mem.Allocator, hex: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, hex.len / 2);
    return std.fmt.hexToBytes(out, hex);
}

fn digestOf(key: []const u8, value: []const u8) RecordDigest {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(value, &digest, .{});
    return .{ .key = key, .size = value.len, .digest = digest };
}

/// Inspect of the backend PolyDBM opened, as name/value pairs, or null
/// where the port cannot inspect it.
fn inspectBackend(db: *PolyDBM, alloc: std.mem.Allocator, io: std.Io) !?std.ArrayList([2][]u8) {
    return switch (db.backend) {
        .hash => |*b| try b.inspect(alloc, io),
        // TreeDBM.inspect does not compile; see #27.
        .tree => null,
        .skip => |*b| try b.inspect(alloc, io),
        .tiny => |*b| try b.inspect(alloc, io),
        .baby => |*b| try b.inspect(alloc, io),
        .cache => |*b| try b.inspect(alloc, io),
    };
}

/// Known differences from upstream, each tracked by an open issue. A
/// listed check is not counted as a failure for that fixture, and must
/// still differ: once the issue is fixed the test fails until the entry is
/// removed.
const Known = struct { fixture: []const u8, check: []const u8, issue: []const u8 };
const known_divergences = [_]Known{
    .{ .fixture = "hash-appending.tkh", .check = "absent", .issue = "#28" },
    .{ .fixture = "hash-unclosed.tkh", .check = "healthy", .issue = "#29" },
    .{ .fixture = "hash-unclosed.tkh", .check = "inspect auto_restored", .issue = "#29" },
    .{ .fixture = "skip-history.tks", .check = "get", .issue = "#30" },
};

fn isKnown(fixture: []const u8, check: []const u8) bool {
    for (known_divergences) |k| {
        if (std.mem.eql(u8, k.fixture, fixture) and std.mem.eql(u8, k.check, check)) return true;
    }
    return false;
}

/// What differs between upstream's reading of one fixture and the port's,
/// by check: "count", "record", "get", "absent", "healthy", "inspect <name>"
/// or "open". Empty when they agree.
const Mismatches = struct {
    list: std.ArrayList(Mismatch) = .empty,

    const Mismatch = struct { check: []const u8, text: []const u8 };

    fn add(self: *Mismatches, arena: std.mem.Allocator, check: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try self.list.append(arena, .{ .check = check, .text = try std.fmt.allocPrint(arena, fmt, args) });
    }

    fn has(self: *const Mismatches, check: []const u8) bool {
        for (self.list.items) |m| {
            if (std.mem.eql(u8, m.check, check)) return true;
        }
        return false;
    }
};

fn checkFixture(arena: std.mem.Allocator, alloc: std.mem.Allocator, io: std.Io, name: []const u8, mism: *Mismatches) !void {
    const expect_path = try std.fmt.allocPrint(arena, golden_dir ++ "/{s}.expect", .{name});
    const text = try std.Io.Dir.cwd().readFileAlloc(io, expect_path, arena, .unlimited);
    var exp = try parseExpectation(arena, alloc, text);
    defer exp.deinit(alloc);

    const rel = try std.fmt.allocPrint(arena, golden_dir ++ "/{s}", .{name});
    // The file layer takes absolute paths.
    const path = try std.Io.Dir.cwd().realPathFileAlloc(io, rel, arena);
    var db = try PolyDBM.open(path, .{ .writable = false }, io, alloc);
    defer db.deinit(io);

    const count = db.count(io);
    if (count != exp.count) try mism.add(arena, "count", "count {d}, upstream {d}", .{ count, exp.count });

    // Every record: in upstream's order for ordered backends, as a multiset
    // for the others.
    var got: std.ArrayList(RecordDigest) = .empty;
    defer got.deinit(alloc);
    var iter = try db.iterate(alloc, io);
    defer iter.deinit(io);
    while (try iter.next(io)) |entry| {
        try got.append(alloc, digestOf(try arena.dupe(u8, entry.key), entry.value));
    }
    if (!exp.ordered) {
        std.mem.sort(RecordDigest, got.items, {}, RecordDigest.lessThan);
        std.mem.sort(RecordDigest, exp.records.items, {}, RecordDigest.lessThan);
    }
    if (got.items.len != exp.records.items.len)
        try mism.add(arena, "record", "iterated {d} records, upstream {d}", .{ got.items.len, exp.records.items.len });
    const common = @min(got.items.len, exp.records.items.len);
    for (got.items[0..common], exp.records.items[0..common], 0..) |g, e, i| {
        if (!g.eql(e)) {
            try mism.add(arena, "record", "record {d}: key {x} ({d} bytes), upstream key {x} ({d} bytes)", .{ i, g.key, g.size, e.key, e.size });
        }
    }

    for (exp.gets.items) |e| {
        const value = db.get(alloc, io, e.key) catch |err| {
            try mism.add(arena, "get", "get {x}: {t}, upstream {d} bytes", .{ e.key, err, e.size });
            continue;
        };
        defer alloc.free(value);
        if (!digestOf(e.key, value).eql(e)) {
            try mism.add(arena, "get", "get {x}: {d} bytes, upstream {d} bytes with another digest", .{ e.key, value.len, e.size });
        }
    }
    for (exp.absent.items) |key| {
        if (db.get(alloc, io, key)) |value| {
            alloc.free(value);
            try mism.add(arena, "absent", "get {x}: found, upstream absent", .{key});
        } else |err| {
            if (err != PolyError.NotFound) try mism.add(arena, "absent", "get {x}: {t}, upstream absent", .{ key, err });
        }
    }

    // Inspect values the port reports must equal upstream's.
    if (exp.inspectValue("healthy")) |healthy| {
        const want = std.mem.eql(u8, healthy, "true");
        if (db.isHealthy() != want) try mism.add(arena, "healthy", "healthy {}, upstream {s}", .{ db.isHealthy(), healthy });
    }
    var props = (try inspectBackend(&db, alloc, io)) orelse return;
    defer {
        for (props.items) |kv| {
            alloc.free(kv[0]);
            alloc.free(kv[1]);
        }
        props.deinit(alloc);
    }
    for (props.items) |kv| {
        if (std.mem.eql(u8, kv[0], "healthy")) continue;
        const want = exp.inspectValue(kv[0]) orelse continue;
        if (!std.mem.eql(u8, kv[1], want)) {
            const check = try std.fmt.allocPrint(arena, "inspect {s}", .{kv[0]});
            try mism.add(arena, check, "inspect {s} = {s}, upstream {s}", .{ kv[0], kv[1], want });
        }
    }
}

test "files written by upstream tkrzw read back as upstream reads them" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const index = try std.Io.Dir.cwd().readFileAlloc(io, golden_dir ++ "/INDEX", arena, .unlimited);
    var checked: usize = 0;
    var parked: usize = 0;
    var failed: usize = 0;
    var lines = std.mem.splitScalar(u8, index, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const name = fields.next().?;
        const status = fields.next().?;
        if (std.mem.eql(u8, status, "parked")) {
            // A parked fixture names the issue that tracks it.
            const issue = fields.next() orelse "";
            try std.testing.expect(issue.len > 1 and issue[0] == '#');
            parked += 1;
            continue;
        }
        try std.testing.expectEqualStrings("read", status);
        var mism: Mismatches = .{};
        checkFixture(arena, alloc, io, name, &mism) catch |err| {
            try mism.add(arena, "open", "error {t}", .{err});
        };
        var reported: usize = 0;
        for (mism.list.items) |m| {
            if (isKnown(name, m.check)) continue;
            if (reported == 0) std.debug.print("{s} differs from upstream:\n", .{name});
            if (reported < 20) std.debug.print("  {s}\n", .{m.text});
            reported += 1;
        }
        for (known_divergences) |k| {
            if (!std.mem.eql(u8, k.fixture, name) or mism.has(k.check)) continue;
            std.debug.print("{s}: {s} now matches upstream; close {s} and remove it from known_divergences\n", .{ name, k.check, k.issue });
            reported += 1;
        }
        if (reported > 0) failed += 1;
        checked += 1;
    }
    // INDEX must not silently shrink.
    try std.testing.expectEqual(@as(usize, 22), checked);
    try std.testing.expectEqual(@as(usize, 2), parked);
    try std.testing.expectEqual(@as(usize, 0), failed);
}
