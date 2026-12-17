//! Generic comptime common DBM test suite mirroring upstream tkrzw_dbm_test_common.h (#38, #41).
//!
//! Runs one uniform contract suite across all 6 concrete backends (TinyDBM,
//! BabyDBM, CacheDBM, HashDBM, TreeDBM, SkipDBM) plus PolyDBM (all 6
//! extensions) and ShardDBM (4-shard HashDBM & TreeDBM).
const std = @import("std");
const tkrzw = @import("tkrzw_zig");
const testing = std.testing;

const Status = tkrzw.Status;
const Code = tkrzw.Code;
const RecordAction = tkrzw.RecordAction;

const Capabilities = struct {
    ordered: bool,
    file_backed: bool,
    /// SkipDBM buffers writes until synchronize() before reads/cursors see them.
    sync_before_read: bool = false,
    /// SkipDBM does not support compareExchangeMulti (returns NOT_IMPLEMENTED_ERROR).
    has_compare_exchange_multi: bool = true,
    /// Some backends expose countSimple(io) vs countSimple().
    count_takes_io: bool = false,
    /// CacheDBM.setUpdateLogger/getUpdateLogger take `io`.
    logger_takes_io: bool = false,
    /// TinyDBM/BabyDBM/CacheDBM popFirst returns `!Status` instead of `Status`.
    pop_returns_err: bool = false,
    /// SkipDBM supports set/remove/compareExchange/increment via synchronized storage.
    supports_live_atomic_ops: bool = true,
    /// Filename extension for file-backed DBMs.
    ext: []const u8 = "",
};

const LoggerSpy = struct {
    sets: usize = 0,
    removes: usize = 0,
    clears: usize = 0,
    syncs: usize = 0,

    fn asLogger(self: *LoggerSpy) tkrzw.UpdateLogger {
        return .{
            .ctx = self,
            .vtable = &.{
                .writeSet = writeSet,
                .writeRemove = writeRemove,
                .writeClear = writeClear,
                .synchronize = synchronize,
            },
        };
    }

    fn writeSet(ctx: *anyopaque, _: []const u8, _: []const u8) Status {
        const self: *LoggerSpy = @ptrCast(@alignCast(ctx));
        self.sets += 1;
        return Status.init(.SUCCESS);
    }

    fn writeRemove(ctx: *anyopaque, _: []const u8) Status {
        const self: *LoggerSpy = @ptrCast(@alignCast(ctx));
        self.removes += 1;
        return Status.init(.SUCCESS);
    }

    fn writeClear(ctx: *anyopaque) Status {
        const self: *LoggerSpy = @ptrCast(@alignCast(ctx));
        self.clears += 1;
        return Status.init(.SUCCESS);
    }

    fn synchronize(ctx: *anyopaque, _: bool) Status {
        const self: *LoggerSpy = @ptrCast(@alignCast(ctx));
        self.syncs += 1;
        return Status.init(.SUCCESS);
    }
};

fn openBackend(
    comptime Backend: type,
    comptime caps: Capabilities,
    io: std.Io,
    alloc: std.mem.Allocator,
    dir_path: []const u8,
    stem: []const u8,
) !Backend {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}{s}", .{ dir_path, stem, caps.ext });

    if (Backend == tkrzw.TinyDBM) {
        return try tkrzw.TinyDBM.init(tkrzw.file.NullFile, 31, alloc);
    } else if (Backend == tkrzw.BabyDBM) {
        return try tkrzw.BabyDBM.init(tkrzw.file.NullFile, tkrzw.lexicalKeyComparator, alloc);
    } else if (Backend == tkrzw.CacheDBM) {
        return try tkrzw.CacheDBM.init(tkrzw.file.NullFile, 1000, 10_000_000, alloc);
    } else if (Backend == tkrzw.HashDBM) {
        const sf = try tkrzw.StdFile.create(alloc);
        var db = try tkrzw.HashDBM.init(sf.asFile(), 31, alloc);
        errdefer db.deinit(io);
        try testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
        return db;
    } else if (Backend == tkrzw.TreeDBM) {
        const sf = try tkrzw.StdFile.create(alloc);
        var db = try tkrzw.TreeDBM.init(sf.asFile(), alloc);
        errdefer db.deinit(io);
        try testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
        return db;
    } else if (Backend == tkrzw.SkipDBM) {
        const sf = try tkrzw.StdFile.create(alloc);
        var db = try tkrzw.SkipDBM.init(sf.asFile(), alloc, .{ .step_unit = 4, .max_level = 8 });
        errdefer db.deinit(io);
        try testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
        return db;
    } else {
        @compileError("Unsupported backend");
    }
}

fn maybeSync(comptime caps: Capabilities, db: anytype, io: std.Io) !void {
    if (caps.sync_before_read) {
        try testing.expect(db.synchronize(io, false).isOk());
    }
}

fn countOf(comptime caps: Capabilities, db: anytype, io: std.Io) i64 {
    return if (caps.count_takes_io) db.countSimple(io) else db.countSimple();
}

fn runCoreSuite(comptime Backend: type, comptime caps: Capabilities) !void {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);

    var db = try openBackend(Backend, caps, io, alloc, dir_path, "common");
    defer db.deinit(io);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    var kbuf: std.ArrayList(u8) = .empty;
    defer kbuf.deinit(alloc);

    // 1. UpdateLogger wiring & basic CRUD (including empty & binary NUL payloads).
    var spy = LoggerSpy{};
    var logger = spy.asLogger();
    if (caps.logger_takes_io) {
        db.setUpdateLogger(io, &logger);
        try testing.expectEqual(@as(?*tkrzw.UpdateLogger, &logger), db.getUpdateLogger(io));
    } else {
        db.setUpdateLogger(&logger);
        try testing.expectEqual(@as(?*tkrzw.UpdateLogger, &logger), db.getUpdateLogger());
    }

    try testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "missing", &buf).code);
    try testing.expect(db.set(io, "k1", "v1", true, null).isOk());
    try testing.expect(db.set(io, "", "empty-key-val", true, null).isOk());
    try testing.expect(db.set(io, "empty-val", "", true, null).isOk());
    try testing.expect(db.set(io, "bin\x00key", "bin\x00val\xff", true, null).isOk());
    try maybeSync(caps, &db, io);

    try testing.expectEqual(@as(i64, 4), countOf(caps, &db, io));
    try testing.expect(db.get(io, "k1", &buf).isOk());
    try testing.expectEqualStrings("v1", buf.items);
    try testing.expect(db.get(io, "", &buf).isOk());
    try testing.expectEqualStrings("empty-key-val", buf.items);
    try testing.expect(db.get(io, "empty-val", &buf).isOk());
    try testing.expectEqualStrings("", buf.items);
    try testing.expect(db.get(io, "bin\x00key", &buf).isOk());
    try testing.expectEqualStrings("bin\x00val\xff", buf.items);

    if (caps.supports_live_atomic_ops) {
        // overwrite = false rejects duplicate, captures old value, preserves existing.
        try testing.expectEqual(Code.DUPLICATION_ERROR, db.set(io, "k1", "v2", false, &buf).code);
        try testing.expectEqualStrings("v1", buf.items);
        try testing.expect(db.set(io, "k1", "v2", true, &buf).isOk());
        try testing.expectEqualStrings("v1", buf.items);
        try testing.expect(db.get(io, "k1", &buf).isOk());
        try testing.expectEqualStrings("v2", buf.items);

        // remove hit & miss.
        try testing.expect(db.remove(io, "k1").isOk());
        try testing.expectEqual(Code.NOT_FOUND_ERROR, db.remove(io, "k1").code);
        try testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "k1", &buf).code);
    }

    // 2. Append (missing + existing, empty and non-empty delimiter).
    if (caps.supports_live_atomic_ops) {
        try testing.expect(db.append(io, "app", "one", ",").isOk());
        try testing.expect(db.append(io, "app", "two", ",").isOk());
        try testing.expect(db.append(io, "app", "three", "").isOk());
        try testing.expect(db.get(io, "app", &buf).isOk());
        try testing.expectEqualStrings("one,twothree", buf.items);
    }

    // 3. CompareExchange (absent -> set, mismatch -> INFEASIBLE + actual_out, exact -> remove).
    if (caps.supports_live_atomic_ops) {
        var found = true;
        try buf.appendSlice(alloc, "stale");
        try testing.expect(db.compareExchange(io, "cas", .absent, .{ .set = "init" }, &buf, &found).isOk());
        try testing.expect(!found);
        try testing.expectEqualStrings("", buf.items);

        try testing.expectEqual(
            Code.INFEASIBLE_ERROR,
            db.compareExchange(io, "cas", .{ .exact = "wrong" }, .{ .set = "nope" }, &buf, &found).code,
        );
        try testing.expect(found);
        try testing.expectEqualStrings("init", buf.items);

        try testing.expect(db.compareExchange(io, "cas", .{ .exact = "init" }, .remove, &buf, &found).isOk());
        try testing.expect(found);
        try testing.expectEqualStrings("init", buf.items);
        try testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "cas", &buf).code);
    }

    // 4. CompareExchangeMulti (atomic commit & atomic rollback).
    if (caps.has_compare_exchange_multi) {
        const exp_ok = [_]tkrzw.CompareExpectedEntry{
            .{ .key = "mx1", .value = .absent },
            .{ .key = "mx2", .value = .absent },
        };
        const des_ok = [_]tkrzw.CompareDesiredEntry{
            .{ .key = "mx1", .value = .{ .set = "a" } },
            .{ .key = "mx2", .value = .{ .set = "b" } },
        };
        try testing.expect(db.compareExchangeMulti(io, &exp_ok, &des_ok).isOk());

        const exp_fail = [_]tkrzw.CompareExpectedEntry{
            .{ .key = "mx1", .value = .{ .exact = "a" } },
            .{ .key = "mx2", .value = .{ .exact = "wrong" } },
        };
        const des_fail = [_]tkrzw.CompareDesiredEntry{
            .{ .key = "mx1", .value = .{ .set = "mutated" } },
            .{ .key = "mx2", .value = .{ .set = "mutated" } },
        };
        try testing.expectEqual(Code.INFEASIBLE_ERROR, db.compareExchangeMulti(io, &exp_fail, &des_fail).code);
        try testing.expect(db.get(io, "mx1", &buf).isOk());
        try testing.expectEqualStrings("a", buf.items);
    }

    // 5. Increment (fresh, existing, negative delta, INT64MIN read-only probe).
    if (caps.supports_live_atomic_ops) {
        var cur: i64 = 0;
        try testing.expect(db.increment(io, "cnt", 5, &cur, 100).isOk());
        try testing.expectEqual(@as(i64, 105), cur);
        try testing.expect(db.increment(io, "cnt", -10, &cur, 0).isOk());
        try testing.expectEqual(@as(i64, 95), cur);
        try testing.expect(db.increment(io, "cnt", tkrzw.lib_common.INT64MIN, &cur, 0).isOk());
        try testing.expectEqual(@as(i64, 95), cur);
        // Probe on missing key does not create it.
        try testing.expect(db.increment(io, "cnt_missing", tkrzw.lib_common.INT64MIN, &cur, 42).isOk());
        try testing.expectEqual(@as(i64, 42), cur);
        try testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "cnt_missing", &buf).code);
    }

    // 6. Clear, pushLast / popFirst, processEach, rebuild, and cursor traversal.
    try testing.expect(db.clear(io).isOk());
    try maybeSync(caps, &db, io);
    try testing.expectEqual(@as(i64, 0), countOf(caps, &db, io));
    try testing.expect(spy.sets >= 4);
    try testing.expect(spy.clears >= 1);

    if (caps.supports_live_atomic_ops) {
        const empty_pop = if (caps.pop_returns_err) try db.popFirst(io, &kbuf, &buf) else db.popFirst(io, &kbuf, &buf);
        try testing.expectEqual(Code.NOT_FOUND_ERROR, empty_pop.code);
        try testing.expect(db.pushLast(io, "first-msg", 1.0, &kbuf).isOk());
        try testing.expectEqual(@as(usize, 8), kbuf.items.len);
        try testing.expect(db.pushLast(io, "second-msg", 2.0, null).isOk());
        const pop_st = if (caps.pop_returns_err) try db.popFirst(io, &kbuf, &buf) else db.popFirst(io, &kbuf, &buf);
        try testing.expect(pop_st.isOk());
        if (caps.ordered) {
            try testing.expectEqualStrings("first-msg", buf.items);
        }
        try testing.expect(db.clear(io).isOk());
    }

    // Populate sorted keys for cursor + processEach + rebuild checks.
    const keys = [_][]const u8{ "b", "d", "a", "e", "c" };
    for (keys) |k| {
        try testing.expect(db.set(io, k, k, true, null).isOk());
    }
    try maybeSync(caps, &db, io);
    try testing.expectEqual(@as(i64, 5), countOf(caps, &db, io));

    // processEach read-only visit count.
    const CounterProc = struct {
        n: usize = 0,
        pub fn processFull(p: *@This(), _: []const u8, _: []const u8) RecordAction {
            p.n += 1;
            return .noop;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var counter = CounterProc{};
    if (Backend == tkrzw.TinyDBM) {
        try testing.expect((try db.processEach(io, CounterProc, &counter, false)).isOk());
    } else if (Backend == tkrzw.SkipDBM or Backend == tkrzw.BabyDBM) {
        try testing.expect(db.processEach(io, CounterProc, &counter, false).isOk());
    } else {
        try testing.expect(db.processEach(io, &counter, false).isOk());
    }
    try testing.expectEqual(@as(usize, 5), counter.n);

    // Cursor forward scan + ordered checks.
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try testing.expect(cur.first(io).isOk());
    var seen: usize = 0;
    var prev_key: std.ArrayList(u8) = .empty;
    defer prev_key.deinit(alloc);
    while (true) {
        const st = cur.get(io, &kbuf, &buf);
        if (st.code == .NOT_FOUND_ERROR) break;
        try testing.expect(st.isOk());
        try testing.expectEqualStrings(kbuf.items, buf.items);
        if (caps.ordered and seen > 0) {
            try testing.expect(std.mem.order(u8, prev_key.items, kbuf.items) == .lt);
        }
        prev_key.clearRetainingCapacity();
        try prev_key.appendSlice(alloc, kbuf.items);
        seen += 1;
        _ = cur.next(io);
    }
    try testing.expectEqual(@as(usize, 5), seen);

    if (caps.ordered) {
        try testing.expect(cur.last(io).isOk());
        try testing.expect(cur.get(io, &kbuf, &buf).isOk());
        try testing.expectEqualStrings("e", kbuf.items);

        try testing.expect(cur.jumpLower(io, "c", false).isOk());
        try testing.expect(cur.get(io, &kbuf, &buf).isOk());
        try testing.expectEqualStrings("b", kbuf.items);

        try testing.expect(cur.jumpUpper(io, "c", false).isOk());
        try testing.expect(cur.get(io, &kbuf, &buf).isOk());
        try testing.expectEqualStrings("d", kbuf.items);
    }

    // Rebuild preserves all records cleanly.
    try testing.expect(db.rebuild(io).isOk());
    try testing.expectEqual(@as(i64, 5), countOf(caps, &db, io));
    for (keys) |k| {
        try testing.expect(db.get(io, k, &buf).isOk());
        try testing.expectEqualStrings(k, buf.items);
    }

    if (caps.logger_takes_io) {
        db.setUpdateLogger(io, null);
        try testing.expectEqual(@as(?*tkrzw.UpdateLogger, null), db.getUpdateLogger(io));
    } else {
        db.setUpdateLogger(null);
        try testing.expectEqual(@as(?*tkrzw.UpdateLogger, null), db.getUpdateLogger());
    }
    if (caps.file_backed) {
        try testing.expect(db.close(io).isOk());
    }
}

test "common DBM suite: TinyDBM" {
    try runCoreSuite(tkrzw.TinyDBM, .{
        .ordered = false,
        .file_backed = false,
        .pop_returns_err = true,
    });
}

test "common DBM suite: BabyDBM" {
    try runCoreSuite(tkrzw.BabyDBM, .{
        .ordered = true,
        .file_backed = false,
    });
}

test "common DBM suite: CacheDBM" {
    try runCoreSuite(tkrzw.CacheDBM, .{
        .ordered = false,
        .file_backed = false,
        .count_takes_io = true,
        .logger_takes_io = true,
    });
}

test "common DBM suite: HashDBM" {
    try runCoreSuite(tkrzw.HashDBM, .{
        .ordered = false,
        .file_backed = true,
        .ext = ".tkh",
    });
}

test "common DBM suite: TreeDBM" {
    try runCoreSuite(tkrzw.TreeDBM, .{
        .ordered = true,
        .file_backed = true,
        .ext = ".tkt",
    });
}

test "common DBM suite: SkipDBM" {
    try runCoreSuite(tkrzw.SkipDBM, .{
        .ordered = true,
        .file_backed = true,
        .sync_before_read = true,
        .has_compare_exchange_multi = false,
        .supports_live_atomic_ops = false,
        .ext = ".tks",
    });
}

test "common DBM suite: PolyDBM across all 6 backend extensions" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);

    const exts = [_][]const u8{ ".tkmt", ".tkmb", ".tkmc", ".tkh", ".tkt", ".tks" };
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (exts) |ext| {
        const path = try std.fmt.bufPrint(&path_buf, "{s}/poly{s}", .{ dir_path, ext });
        var db = try tkrzw.PolyDBM.open(path, .{ .writable = true, .file_options = .{ .truncate = true } }, io, alloc);
        defer db.deinit(io);

        try testing.expect(db.set(io, "alpha", "1", true).isOk());
        try testing.expect(db.set(io, "beta", "2", true).isOk());
        if (std.mem.eql(u8, ext, ".tks")) {
            try testing.expect(db.synchronize(io, false).isOk());
        }
        try testing.expectEqual(@as(i64, 2), db.count(io));

        const v = try db.get(alloc, io, "alpha");
        defer alloc.free(v);
        try testing.expectEqualStrings("1", v);

        var it = try db.iterate(alloc, io);
        defer it.deinit(io);
        var count: usize = 0;
        while (try it.next(io)) |_| {
            count += 1;
        }
        try testing.expectEqual(@as(usize, 2), count);

        try testing.expect(db.rebuild(io).isOk());
        try testing.expectEqual(@as(i64, 2), db.count(io));
        try testing.expect(db.clear(io).isOk());
        try testing.expectEqual(@as(i64, 0), db.count(io));
        try testing.expect(db.close(io).isOk());
    }
}

test "common DBM suite: ShardDBM (HashDBM and TreeDBM, 4 shards)" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);

    const exts = [_][]const u8{ ".tkh", ".tkt" };
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (exts) |ext| {
        const path = try std.fmt.bufPrint(&path_buf, "{s}/sharded{s}", .{ dir_path, ext });
        const db = try tkrzw.ShardDBM.init(alloc);
        defer db.deinit(io);

        try testing.expect(db.open(alloc, io, path, 4, true, .{ .writable = true, .file_options = .{ .truncate = true } }).isOk());
        for (0..20) |i| {
            var kb: [16]u8 = undefined;
            var vb: [16]u8 = undefined;
            const k = try std.fmt.bufPrint(&kb, "sk-{d:0>3}", .{i});
            const v = try std.fmt.bufPrint(&vb, "sv-{d:0>3}", .{i});
            try testing.expect(db.set(io, k, v, true).isOk());
        }
        try testing.expectEqual(@as(i64, 20), db.count(io));

        try testing.expect(db.append(io, "sk-000", "tail", ":").isOk());
        const got = try db.get(alloc, io, "sk-000");
        defer alloc.free(got);
        try testing.expectEqualStrings("sv-000:tail", got);

        var it = try db.iterate(alloc, io);
        defer it.deinit(io);
        var seen: usize = 0;
        while (try it.next(io)) |_| {
            seen += 1;
        }
        try testing.expectEqual(@as(usize, 20), seen);

        try testing.expect(db.rebuild(io).isOk());
        try testing.expectEqual(@as(i64, 20), db.count(io));
        try testing.expect(db.clear(io).isOk());
        try testing.expectEqual(@as(i64, 0), db.count(io));
        try testing.expect(db.close(io).isOk());
    }
}
