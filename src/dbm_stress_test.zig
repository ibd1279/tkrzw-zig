//! Multi-threaded stress suite (TEST-1), run by `zig build test-stress`.
//!
//! Kept out of `zig build test`: each case drives a DBM from four threads and
//! the suite takes ~30 s in a Debug build, which would dominate the default run.
//! Shares the backend capabilities and open helpers with src/dbm_test_common.zig.
const std = @import("std");
const tkrzw = @import("tkrzw_zig");
const common = @import("dbm_test_common");
const testing = std.testing;

const Code = tkrzw.Code;
const Capabilities = common.Capabilities;
const openBackend = common.openBackend;
const removeKey = common.removeKey;
const countOf = common.countOf;

// ---------------------------------------------------------------------------
// Multi-threaded smoke suite (TEST-1).
//
// Four worker threads drive one DBM with interleaved set/get/remove/append/
// increment/cursor-scan (+ synchronize for file backends) on disjoint
// per-thread keys and on shared keys. Nothing here asserts on timing: the
// final checks only use invariants that hold for every interleaving (exact
// per-thread keys, counter == number of increments, appended length ==
// number of appends, overlapping keys hold some writer's value). A deadlock
// shows up as a hang caught by `--test-timeout`; a race or lost update shows
// up as a failed invariant.
//
// The lock-timeout variant sets `setLockTimeoutNs(1_000_000)` and requires
// every unexpected non-OK status to be INFEASIBLE_ERROR, retrying until the
// operation succeeds (the final invariants must still hold exactly, which
// also proves an INFEASIBLE operation had no effect).
// ---------------------------------------------------------------------------

const conc_threads = 4;
/// Operations per thread. File-backed backends do real I/O on every write and
/// SkipDBM rebuilds its file on every synchronize (needed between
/// read-modify-writes), so they get smaller budgets: each test must stay well
/// under the per-test timeout in Debug builds (HashDBM at 160 ops took
/// 14-18 s alone and 25-28 s under load).
fn concIters(comptime caps: Capabilities) usize {
    if (caps.sync_before_read) return 48;
    if (caps.file_backed) return 64;
    return 160;
}
const conc_overlap_keys = 8;
const conc_max_retries = 100_000;

fn polyErrCode(err: anyerror) Code {
    return switch (err) {
        error.NotFound => .NOT_FOUND_ERROR,
        error.Infeasible, error.WouldBlock, error.TimedOut => .INFEASIBLE_ERROR,
        error.Duplication => .DUPLICATION_ERROR,
        error.PreconditionError => .PRECONDITION_ERROR,
        error.BrokenData => .BROKEN_DATA_ERROR,
        error.NotImplemented => .NOT_IMPLEMENTED_ERROR,
        error.InvalidArgument => .INVALID_ARGUMENT_ERROR,
        error.Canceled => .CANCELED_ERROR,
        else => .SYSTEM_ERROR,
    };
}

/// Uniform operation shims over the concrete backends and PolyDBM.
fn ConcOps(comptime Backend: type, comptime caps: Capabilities) type {
    return struct {
        const is_poly = Backend == tkrzw.PolyDBM;
        /// SkipDBM read-modify-write ops (increment/append/processMulti) see only
        /// synchronized records, so concurrent RMW on one key would lose updates
        /// by design. For it, each thread uses its own counter and synchronizes
        /// right after each increment.
        const rmw_needs_sync = caps.sync_before_read;

        fn set(db: *Backend, io: std.Io, k: []const u8, v: []const u8) Code {
            return if (is_poly) db.set(io, k, v, true).code else db.set(io, k, v, true, null).code;
        }

        fn get(db: *Backend, io: std.Io, alloc: std.mem.Allocator, k: []const u8, out: *std.ArrayList(u8)) Code {
            if (is_poly) {
                const v = db.get(alloc, io, k) catch |e| return polyErrCode(e);
                defer alloc.free(v);
                out.clearRetainingCapacity();
                out.appendSlice(alloc, v) catch return .SYSTEM_ERROR;
                return .SUCCESS;
            }
            return db.get(io, k, out).code;
        }

        fn remove(db: *Backend, io: std.Io, k: []const u8) Code {
            return removeKey(db, io, k).code;
        }

        fn append(db: *Backend, io: std.Io, k: []const u8, v: []const u8) Code {
            return db.append(io, k, v, "").code;
        }

        fn increment(db: *Backend, io: std.Io, k: []const u8) Code {
            return db.increment(io, k, 1, null, 0).code;
        }

        fn sync(db: *Backend, io: std.Io) Code {
            if (Backend == tkrzw.SkipDBM) {
                return db.synchronizeAdvanced(io, false, tkrzw.dbm_skip.reduceToLast).code;
            }
            if (is_poly and caps.sync_before_read) {
                return db.getSkipDBM().synchronizeAdvanced(io, false, tkrzw.dbm_skip.reduceToLast).code;
            }
            return db.synchronize(io, false).code;
        }

        fn count(db: *Backend, io: std.Io) i64 {
            return if (is_poly) db.count(io) else countOf(caps, db, io);
        }

        /// Full cursor walk. Returns SUCCESS (and the number of records seen)
        /// or the first status that is neither SUCCESS nor NOT_FOUND_ERROR.
        /// NOT_FOUND_ERROR ends the walk: a concurrent remove/synchronize may
        /// invalidate the cursor position, so counts are not asserted here.
        fn scan(db: *Backend, io: std.Io, alloc: std.mem.Allocator, seen_out: *usize) Code {
            var kb: std.ArrayList(u8) = .empty;
            defer kb.deinit(alloc);
            var vb: std.ArrayList(u8) = .empty;
            defer vb.deinit(alloc);
            var cur = (if (is_poly) tkrzw.PolyCursor.init(db, io) else db.makeCursor(io)) catch |e|
                return polyErrCode(e);
            defer cur.deinit(io);
            var st = cur.first(io).code;
            if (st == .NOT_FOUND_ERROR) return .SUCCESS;
            if (st != .SUCCESS) return st;
            var seen: usize = 0;
            while (seen < 1_000_000) {
                st = if (is_poly) cur.get(alloc, io, &kb, &vb).code else cur.get(io, &kb, &vb).code;
                if (st == .NOT_FOUND_ERROR) break;
                if (st != .SUCCESS) return st;
                seen += 1;
                st = cur.next(io).code;
                if (st == .NOT_FOUND_ERROR) break;
                if (st != .SUCCESS) return st;
            }
            seen_out.* = seen;
            return .SUCCESS;
        }
    };
}

const ConcShared = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    timeout_mode: bool,
    failed: std.atomic.Value(bool) = .init(false),
    infeasible_seen: std.atomic.Value(u64) = .init(0),
    fail_thread: usize = 0,
    fail_op: []const u8 = "",
    fail_code: Code = .SUCCESS,

    fn fail(self: *ConcShared, tid: usize, op: []const u8, code: Code) void {
        if (self.failed.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
            self.fail_thread = tid;
            self.fail_op = op;
            self.fail_code = code;
        }
    }
};

/// Runs `op` until it returns something other than INFEASIBLE_ERROR (only
/// tolerated in lock-timeout mode). Returns null after recording a failure.
fn concRetry(sh: *ConcShared, tid: usize, name: []const u8, comptime f: anytype, args: anytype) ?Code {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const code = @call(.auto, f, args);
        if (code != .INFEASIBLE_ERROR) return code;
        if (!sh.timeout_mode or tries >= conc_max_retries) {
            sh.fail(tid, name, code);
            return null;
        }
        _ = sh.infeasible_seen.fetchAdd(1, .monotonic);
        std.Thread.yield() catch {};
    }
}

fn concExpect(sh: *ConcShared, tid: usize, name: []const u8, code: ?Code, allowed: []const Code) bool {
    const c = code orelse return false;
    for (allowed) |a| if (c == a) return true;
    sh.fail(tid, name, c);
    return false;
}

fn concWorker(comptime Backend: type, comptime caps: Capabilities, db: *Backend, sh: *ConcShared, tid: usize) void {
    const O = ConcOps(Backend, caps);
    const io = sh.io;
    const alloc = sh.alloc;
    const ok = [_]Code{.SUCCESS};
    const ok_nf = [_]Code{ .SUCCESS, .NOT_FOUND_ERROR };
    var vb: std.ArrayList(u8) = .empty;
    defer vb.deinit(alloc);
    var kbuf: [32]u8 = undefined;
    var kbuf2: [32]u8 = undefined;
    var valbuf: [32]u8 = undefined;
    const me = std.fmt.bufPrint(&valbuf, "t{d}", .{tid}) catch unreachable;
    var mebuf: [8]u8 = undefined;
    @memcpy(mebuf[0..me.len], me);
    const my_tag = mebuf[0..me.len];

    var i: usize = 0;
    while (i < concIters(caps) and !sh.failed.load(.acquire)) : (i += 1) {
        // Disjoint keys: only this thread touches "w{tid}-{i}".
        const k = std.fmt.bufPrint(&kbuf, "w{d}-{d:0>4}", .{ tid, i }) catch unreachable;
        const v = std.fmt.bufPrint(&valbuf, "v{d}-{d}", .{ tid, i }) catch unreachable;
        if (!concExpect(sh, tid, "set own", concRetry(sh, tid, "set own", O.set, .{ db, io, k, v }), &ok)) return;
        if (!caps.sync_before_read) {
            // Read-your-own-write on a key nobody else touches.
            if (!concExpect(sh, tid, "get own", concRetry(sh, tid, "get own", O.get, .{ db, io, alloc, k, &vb }), &ok)) return;
            if (!std.mem.eql(u8, vb.items, v)) {
                sh.fail(tid, "get own value", .BROKEN_DATA_ERROR);
                return;
            }
        }
        if (i % 4 == 3) {
            const pk = std.fmt.bufPrint(&kbuf2, "w{d}-{d:0>4}", .{ tid, i - 1 }) catch unreachable;
            // The key exists and only this thread removes it: must be SUCCESS.
            if (!concExpect(sh, tid, "remove own", concRetry(sh, tid, "remove own", O.remove, .{ db, io, pk }), &ok)) return;
        }

        // Overlapping keys: every thread writes/removes/reads "ov-{0..7}".
        const ok_key = std.fmt.bufPrint(&kbuf, "ov-{d}", .{i % conc_overlap_keys}) catch unreachable;
        if (!concExpect(sh, tid, "set overlap", concRetry(sh, tid, "set overlap", O.set, .{ db, io, ok_key, my_tag }), &ok)) return;
        if (i % 5 == 0) {
            const rk = std.fmt.bufPrint(&kbuf, "ov-{d}", .{(i + 3) % conc_overlap_keys}) catch unreachable;
            if (!concExpect(sh, tid, "remove overlap", concRetry(sh, tid, "remove overlap", O.remove, .{ db, io, rk }), &ok_nf)) return;
        }
        const gk = std.fmt.bufPrint(&kbuf, "ov-{d}", .{(i + 1) % conc_overlap_keys}) catch unreachable;
        const gc = concRetry(sh, tid, "get overlap", O.get, .{ db, io, alloc, gk, &vb });
        if (!concExpect(sh, tid, "get overlap", gc, &ok_nf)) return;
        if (gc.? == .SUCCESS and !(vb.items.len == 2 and vb.items[0] == 't' and vb.items[1] >= '0' and vb.items[1] < '0' + conc_threads)) {
            sh.fail(tid, "get overlap value", .BROKEN_DATA_ERROR);
            return;
        }

        // Shared read-modify-write: counter and append log.
        if (O.rmw_needs_sync) {
            if (i % 4 == 0) {
                const ck = std.fmt.bufPrint(&kbuf, "ctr-{d}", .{tid}) catch unreachable;
                if (!concExpect(sh, tid, "increment", concRetry(sh, tid, "increment", O.increment, .{ db, io, ck }), &ok)) return;
                if (!concExpect(sh, tid, "sync after increment", concRetry(sh, tid, "sync", O.sync, .{ db, io }), &ok)) return;
            }
        } else {
            if (!concExpect(sh, tid, "increment", concRetry(sh, tid, "increment", O.increment, .{ db, io, @as([]const u8, "ctr") }), &ok)) return;
            if (i % 2 == 0) {
                if (!concExpect(sh, tid, "append", concRetry(sh, tid, "append", O.append, .{ db, io, @as([]const u8, "log"), @as([]const u8, "x") }), &ok)) return;
            }
        }

        if (i % 16 == 5) {
            var seen: usize = 0;
            if (!concExpect(sh, tid, "scan", concRetry(sh, tid, "scan", O.scan, .{ db, io, alloc, &seen }), &ok)) return;
        }
        if (caps.file_backed and i % 16 == 13) {
            if (!concExpect(sh, tid, "synchronize", concRetry(sh, tid, "synchronize", O.sync, .{ db, io }), &ok)) return;
        }
    }
}

fn runConcurrentOn(comptime Backend: type, comptime caps: Capabilities, db: *Backend, timeout_mode: bool) !void {
    const O = ConcOps(Backend, caps);
    const io = testing.io;
    const alloc = testing.allocator;
    if (timeout_mode) db.setLockTimeoutNs(1_000_000);

    var sh = ConcShared{ .io = io, .alloc = alloc, .timeout_mode = timeout_mode };
    var threads: [conc_threads]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    for (0..conc_threads) |tid| {
        threads[tid] = try std.Thread.spawn(.{}, concWorker, .{ Backend, caps, db, &sh, tid });
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;

    if (sh.failed.load(.acquire)) {
        std.debug.print("concurrent {s} (timeout_mode={}): thread {d} op '{s}' -> {s}\n", .{
            @typeName(Backend), timeout_mode, sh.fail_thread, sh.fail_op, tkrzw.lib_common.codeName(sh.fail_code),
        });
        return error.TestUnexpectedResult;
    }

    // Back to blocking for the single-threaded verification.
    db.setLockTimeoutNs(-1);
    if (caps.file_backed) try testing.expectEqual(Code.SUCCESS, O.sync(db, io));

    var vb: std.ArrayList(u8) = .empty;
    defer vb.deinit(alloc);
    var kbuf: [32]u8 = undefined;
    var valbuf: [32]u8 = undefined;
    var expected: i64 = 0;

    // Disjoint keys: exact final state.
    for (0..conc_threads) |tid| {
        for (0..concIters(caps)) |i| {
            const k = try std.fmt.bufPrint(&kbuf, "w{d}-{d:0>4}", .{ tid, i });
            const removed = i % 4 == 2 and i + 1 < concIters(caps);
            const code = O.get(db, io, alloc, k, &vb);
            if (removed) {
                try testing.expectEqual(Code.NOT_FOUND_ERROR, code);
            } else {
                try testing.expectEqual(Code.SUCCESS, code);
                try testing.expectEqualStrings(try std.fmt.bufPrint(&valbuf, "v{d}-{d}", .{ tid, i }), vb.items);
                expected += 1;
            }
        }
    }

    // Read-modify-write totals equal the number of successful operations.
    if (O.rmw_needs_sync) {
        for (0..conc_threads) |tid| {
            const ck = try std.fmt.bufPrint(&kbuf, "ctr-{d}", .{tid});
            try testing.expectEqual(Code.SUCCESS, O.get(db, io, alloc, ck, &vb));
            try testing.expectEqual(@as(usize, 8), vb.items.len);
            try testing.expectEqual(@as(u64, (concIters(caps) + 3) / 4), std.mem.readInt(u64, vb.items[0..8], .big));
            expected += 1;
        }
    } else {
        try testing.expectEqual(Code.SUCCESS, O.get(db, io, alloc, "ctr", &vb));
        try testing.expectEqual(@as(usize, 8), vb.items.len);
        try testing.expectEqual(@as(u64, conc_threads * concIters(caps)), std.mem.readInt(u64, vb.items[0..8], .big));
        try testing.expectEqual(Code.SUCCESS, O.get(db, io, alloc, "log", &vb));
        try testing.expectEqual(@as(usize, conc_threads * ((concIters(caps) + 1) / 2)), vb.items.len);
        for (vb.items) |c| try testing.expectEqual(@as(u8, 'x'), c);
        expected += 2;
    }

    // Overlapping keys: absent or holding one writer's tag.
    for (0..conc_overlap_keys) |j| {
        const k = try std.fmt.bufPrint(&kbuf, "ov-{d}", .{j});
        const code = O.get(db, io, alloc, k, &vb);
        if (code == .NOT_FOUND_ERROR) continue;
        try testing.expectEqual(Code.SUCCESS, code);
        try testing.expectEqual(@as(usize, 2), vb.items.len);
        try testing.expect(vb.items[0] == 't' and vb.items[1] >= '0' and vb.items[1] < '0' + conc_threads);
        expected += 1;
    }

    try testing.expectEqual(expected, O.count(db, io));
    var seen: usize = 0;
    try testing.expectEqual(Code.SUCCESS, O.scan(db, io, alloc, &seen));
    try testing.expectEqual(@as(usize, @intCast(expected)), seen);
}

fn openConcBackend(comptime Backend: type, comptime caps: Capabilities, io: std.Io, alloc: std.mem.Allocator, dir_path: []const u8) !Backend {
    return openBackend(Backend, caps, io, alloc, dir_path, "conc");
}

fn runConcurrentSuite(comptime Backend: type, comptime caps: Capabilities, timeout_mode: bool) !void {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);

    var db = try openConcBackend(Backend, caps, io, alloc, dir_path);
    defer db.deinit(io);
    try runConcurrentOn(Backend, caps, &db, timeout_mode);
    if (caps.file_backed) try testing.expect(db.close(io).isOk());
}

fn runConcurrentPoly(comptime caps: Capabilities, timeout_mode: bool) !void {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/conc{s}", .{ dir_path, caps.ext });
    // 31 buckets, as openBackend gives HashDBM. With the default 1,048,583
    // every .tkh synchronize/rebuild walks a ~5 MiB bucket array, which made
    // each .tkh run take 8-9 s instead of ~2 s.
    var db = try tkrzw.PolyDBM.open(path, .{
        .writable = true,
        .num_buckets = 31,
        .file_options = .{ .truncate = true },
    }, io, alloc);
    defer db.deinit(io);
    try runConcurrentOn(tkrzw.PolyDBM, caps, &db, timeout_mode);
    try testing.expect(db.close(io).isOk());
}

const conc_caps = struct {
    const tiny: Capabilities = .{ .ordered = false, .file_backed = false, .pop_returns_err = true };
    const baby: Capabilities = .{ .ordered = true, .file_backed = false };
    const cache: Capabilities = .{ .ordered = false, .file_backed = false, .count_takes_io = true, .logger_takes_io = true };
    const hash: Capabilities = .{ .ordered = false, .file_backed = true, .ext = ".tkh" };
    const tree: Capabilities = .{ .ordered = true, .file_backed = true, .ext = ".tkt" };
    const skip: Capabilities = .{ .ordered = true, .file_backed = true, .sync_before_read = true, .blind_remove = true, .ext = ".tks" };
    const poly = [_]Capabilities{
        .{ .ordered = false, .file_backed = false, .ext = ".tkmt" },
        .{ .ordered = true, .file_backed = false, .ext = ".tkmb" },
        .{ .ordered = false, .file_backed = false, .ext = ".tkmc" },
        .{ .ordered = false, .file_backed = true, .ext = ".tkh" },
        .{ .ordered = true, .file_backed = true, .ext = ".tkt" },
        .{ .ordered = true, .file_backed = true, .sync_before_read = true, .blind_remove = true, .ext = ".tks" },
    };
};

test "concurrent DBM suite: TinyDBM (blocking)" {
    try runConcurrentSuite(tkrzw.TinyDBM, conc_caps.tiny, false);
}
test "concurrent DBM suite: TinyDBM (1 ms lock timeout)" {
    try runConcurrentSuite(tkrzw.TinyDBM, conc_caps.tiny, true);
}
test "concurrent DBM suite: BabyDBM (blocking)" {
    try runConcurrentSuite(tkrzw.BabyDBM, conc_caps.baby, false);
}
test "concurrent DBM suite: BabyDBM (1 ms lock timeout)" {
    try runConcurrentSuite(tkrzw.BabyDBM, conc_caps.baby, true);
}
test "concurrent DBM suite: CacheDBM (blocking)" {
    try runConcurrentSuite(tkrzw.CacheDBM, conc_caps.cache, false);
}
test "concurrent DBM suite: CacheDBM (1 ms lock timeout)" {
    try runConcurrentSuite(tkrzw.CacheDBM, conc_caps.cache, true);
}
test "concurrent DBM suite: HashDBM (blocking)" {
    try runConcurrentSuite(tkrzw.HashDBM, conc_caps.hash, false);
}
test "concurrent DBM suite: HashDBM (1 ms lock timeout)" {
    try runConcurrentSuite(tkrzw.HashDBM, conc_caps.hash, true);
}
test "concurrent DBM suite: TreeDBM (blocking)" {
    try runConcurrentSuite(tkrzw.TreeDBM, conc_caps.tree, false);
}
test "concurrent DBM suite: TreeDBM (1 ms lock timeout)" {
    try runConcurrentSuite(tkrzw.TreeDBM, conc_caps.tree, true);
}
test "concurrent DBM suite: SkipDBM (blocking)" {
    try runConcurrentSuite(tkrzw.SkipDBM, conc_caps.skip, false);
}
test "concurrent DBM suite: SkipDBM (1 ms lock timeout)" {
    try runConcurrentSuite(tkrzw.SkipDBM, conc_caps.skip, true);
}
test "concurrent DBM suite: PolyDBM in-memory (blocking)" {
    inline for (conc_caps.poly[0..3]) |caps| try runConcurrentPoly(caps, false);
}
test "concurrent DBM suite: PolyDBM in-memory (1 ms lock timeout)" {
    inline for (conc_caps.poly[0..3]) |caps| try runConcurrentPoly(caps, true);
}
// One test per file-backed extension: each runs a full multi-threaded workload
// with real file I/O, so bundling them would push one test past the 30 s
// per-test timeout under load.
test "concurrent DBM suite: PolyDBM .tkh (blocking)" {
    try runConcurrentPoly(conc_caps.poly[3], false);
}
test "concurrent DBM suite: PolyDBM .tkt (blocking)" {
    try runConcurrentPoly(conc_caps.poly[4], false);
}
test "concurrent DBM suite: PolyDBM .tks (blocking)" {
    try runConcurrentPoly(conc_caps.poly[5], false);
}
test "concurrent DBM suite: PolyDBM .tkh (1 ms lock timeout)" {
    try runConcurrentPoly(conc_caps.poly[3], true);
}
test "concurrent DBM suite: PolyDBM .tkt (1 ms lock timeout)" {
    try runConcurrentPoly(conc_caps.poly[4], true);
}
test "concurrent DBM suite: PolyDBM .tks (1 ms lock timeout)" {
    try runConcurrentPoly(conc_caps.poly[5], true);
}

// ---------------------------------------------------------------------------
// StdFile concurrent appends. The deterministic, hook-driven form of this
// race (a second append between reserve and write) is in src/file.zig; this
// is the free-running thread version.
// ---------------------------------------------------------------------------

test "StdFile append reserves disjoint offsets across threads" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);
    const file_name = try std.fmt.allocPrint(alloc, "{s}/append_mt.bin", .{dir_path});
    defer alloc.free(file_name);

    const sf = try tkrzw.StdFile.create(alloc);
    var f = sf.asFile();
    defer f.deinit(alloc);
    try testing.expect(f.open(io, file_name, true, .{}).isOk());

    // As C++ PositionalParallelFileImpl::Append, each append owns a distinct
    // region: N threads x M appends of 8 bytes cover [0, N*M*8) exactly once.
    const N = 4;
    const M = 200;
    const Worker = struct {
        fn run(file: tkrzw.File, tag: u8, offs: *[M]i64) void {
            var rec: [8]u8 = @splat(tag);
            for (offs) |*o| {
                if (!file.append(testing.io, &rec, o).isOk()) o.* = -1;
            }
        }
    };
    var offs: [N][M]i64 = undefined;
    var threads: [N]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Worker.run, .{ f, @as(u8, @intCast('a' + i)), &offs[i] });
    for (threads) |t| t.join();

    try testing.expectEqual(@as(i64, N * M * 8), f.getSizeSimple());
    var seen: [N * M]bool = @splat(false);
    for (offs, 0..) |row, i| for (row) |o| {
        try testing.expect(o >= 0 and @rem(o, 8) == 0);
        const slot: usize = @intCast(@divExact(o, 8));
        try testing.expect(!seen[slot]);
        seen[slot] = true;
        var got: [8]u8 = undefined;
        try testing.expect(f.read(io, o, &got).isOk());
        try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(@as(u8, @intCast('a' + i))))), &got);
    };
    try testing.expect(f.close(io).isOk());
}
