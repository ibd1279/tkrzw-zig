//! C API integration tests — Wave 2.
//!
//! These tests call the exported `tkrzw_*` functions directly from Zig,
//! exercising the C-ABI surface without requiring a separate C program.

const std = @import("std");
const c_api = @import("c_api.zig");

/// std.fmt.bufPrintZ replacement (removed in Zig 0.17): print into `buf`
/// and append a NUL sentinel.
fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    const slice = try std.fmt.bufPrint(buf, fmt, args);
    // bufPrint may exactly fill buf, leaving no room for the sentinel.
    if (slice.len >= buf.len) return error.NoSpaceLeft;
    buf[slice.len] = 0;
    return buf[0..slice.len :0];
}

/// A database opened through the C API in a fresh std.testing.tmpDir, with
/// the library initialised for its lifetime. Tests end with `try close()`,
/// which checks tkrzw_close's status; `deinit` (deferred) releases the
/// directory and the library, closing first if a test failed early.
const TestDb = struct {
    tmp: std.testing.TmpDir,
    db: ?*anyopaque,

    /// `name` is the file name; its extension picks the backend. BabyDBM
    /// (.tkmb) by default: in memory, ordered, and without TinyDBM's
    /// ~10^6-bucket array to allocate per test.
    fn open(name: []const u8) !TestDb {
        try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_init());
        errdefer c_api.tkrzw_deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir_len = try tmp.dir.realPath(std.testing.io, &path_buf);
        var db_path_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
        const db_path = try bufPrintZ(&db_path_buf, "{s}/{s}", .{ path_buf[0..dir_len], name });
        const opts = c_api.TkrzwOpenOptions{};
        const db = c_api.tkrzw_open(db_path.ptr, &opts);
        try std.testing.expect(db != null);
        return .{ .tmp = tmp, .db = db };
    }

    fn close(self: *TestDb) !void {
        const db = self.db;
        self.db = null;
        try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_close(db));
    }

    fn deinit(self: *TestDb) void {
        if (self.db != null) _ = c_api.tkrzw_close(self.db);
        self.tmp.cleanup();
        c_api.tkrzw_deinit();
    }

    fn set(self: *TestDb, key: []const u8, value: []const u8) !void {
        try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_set(self.db, key.ptr, key.len, value.ptr, value.len, true));
    }

    /// Expects `key` to be present with `want`.
    fn expectValue(self: *TestDb, key: []const u8, want: []const u8) !void {
        var out: [*c]u8 = null;
        var out_len: usize = 0;
        try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_get(self.db, key.ptr, key.len, &out, &out_len));
        try std.testing.expect(out != null);
        defer std.heap.c_allocator.free(out[0..out_len]);
        try std.testing.expectEqualStrings(want, out[0..out_len]);
    }
};

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

test "init/deinit ref-counting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var db_path_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const db_path = try bufPrintZ(&db_path_buf, "{s}/ref.tkmb", .{path_buf[0..dir_len]});
    const opts = c_api.TkrzwOpenOptions{};

    try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_init());
    try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_init());
    c_api.tkrzw_deinit();
    // One reference left: the library still works.
    const db = c_api.tkrzw_open(db_path.ptr, &opts);
    try std.testing.expect(db != null);
    try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_close(db));
    c_api.tkrzw_deinit();
    // No reference left: calls fail cleanly instead of using a dead executor.
    try std.testing.expect(c_api.tkrzw_open(db_path.ptr, &opts) == null);
}

// ---------------------------------------------------------------------------
// Status name mapping
// ---------------------------------------------------------------------------

test "tkrzw_status_name" {
    try std.testing.expectEqualStrings("SUCCESS", std.mem.span(c_api.tkrzw_status_name(0)));
    try std.testing.expectEqualStrings("NOT_FOUND_ERROR", std.mem.span(c_api.tkrzw_status_name(7)));
    try std.testing.expectEqualStrings("APPLICATION_ERROR", std.mem.span(c_api.tkrzw_status_name(13)));
    try std.testing.expectEqualStrings("UNKNOWN", std.mem.span(c_api.tkrzw_status_name(99)));
    try std.testing.expectEqualStrings("UNKNOWN", std.mem.span(c_api.tkrzw_status_name(-1)));
}

// ---------------------------------------------------------------------------
// Open / set / get / close round-trip
// ---------------------------------------------------------------------------

test "open, set, get, close round-trip" {
    // TinyDBM here, so one test still goes through the C API's default
    // hash backend.
    var db = try TestDb.open("test.tkmt");
    defer db.deinit();
    try db.set("hello", "world");
    try db.expectValue("hello", "world");
    try db.close();
}

// ---------------------------------------------------------------------------
// Miss path
// ---------------------------------------------------------------------------

test "get miss returns NOT_FOUND_ERROR and null out" {
    var db = try TestDb.open("miss.tkmb");
    defer db.deinit();

    var value_out: [*c]u8 = null;
    var value_len: usize = 0;
    const missing_key = "missing";
    const rc = c_api.tkrzw_get(db.db, missing_key.ptr, missing_key.len, &value_out, &value_len);
    try std.testing.expectEqual(@as(i32, 7), rc); // NOT_FOUND_ERROR
    try std.testing.expect(value_out == null);
    try db.close();
}

// ---------------------------------------------------------------------------
// Duplicate-key rejection
// ---------------------------------------------------------------------------

test "set overwrite=false returns DUPLICATION_ERROR" {
    var db = try TestDb.open("dup.tkmb");
    defer db.deinit();

    const k = "k";
    const v2 = "v2";
    try db.set(k, "v1");
    const rc = c_api.tkrzw_set(db.db, k.ptr, k.len, v2.ptr, v2.len, false);
    try std.testing.expectEqual(@as(i32, 10), rc); // DUPLICATION_ERROR
    try db.expectValue(k, "v1");
    try db.close();
}

// ---------------------------------------------------------------------------
// Null-handle sentinels
// ---------------------------------------------------------------------------

test "null handle calls return sentinel" {
    // Must init first so g_io is valid inside c_api.
    _ = c_api.tkrzw_init();
    defer c_api.tkrzw_deinit();

    try std.testing.expectEqual(@as(i64, 0), c_api.tkrzw_count(null));
    try std.testing.expectEqual(false, c_api.tkrzw_is_open(null));
    try std.testing.expectEqual(false, c_api.tkrzw_is_writable(null));
    try std.testing.expectEqual(@as(i64, 0), c_api.tkrzw_file_size(null));
}

// ---------------------------------------------------------------------------
// Wave 5: callback-driven ops
// ---------------------------------------------------------------------------

const ProcessCounter = struct {
    calls: usize = 0,
    last_key: [64]u8 = undefined,
    last_key_len: usize = 0,
    last_value: [64]u8 = undefined,
    last_value_len: usize = 0,
    last_value_was_null: bool = false,
};

fn noopCountingCallback(
    key: [*c]const u8,
    key_len: usize,
    value: [*c]const u8,
    value_len: usize,
    user_data: ?*anyopaque,
    new_value_out: *[*c]const u8,
    new_value_len_out: *usize,
) callconv(.c) i32 {
    _ = new_value_out;
    _ = new_value_len_out;
    const state: *ProcessCounter = @ptrCast(@alignCast(user_data.?));
    state.calls += 1;
    if (key != null and key_len <= state.last_key.len) {
        @memcpy(state.last_key[0..key_len], key[0..key_len]);
        state.last_key_len = key_len;
    }
    state.last_value_was_null = (value == null);
    if (value != null and value_len <= state.last_value.len) {
        @memcpy(state.last_value[0..value_len], value[0..value_len]);
        state.last_value_len = value_len;
    } else {
        state.last_value_len = 0;
    }
    return 0; // NOOP
}

fn setValueCallback(
    key: [*c]const u8,
    key_len: usize,
    value: [*c]const u8,
    value_len: usize,
    user_data: ?*anyopaque,
    new_value_out: *[*c]const u8,
    new_value_len_out: *usize,
) callconv(.c) i32 {
    _ = key;
    _ = key_len;
    _ = value;
    _ = value_len;
    const new_val: *const []const u8 = @ptrCast(@alignCast(user_data.?));
    new_value_out.* = new_val.ptr;
    new_value_len_out.* = new_val.len;
    return 2; // SET
}

fn removeCallback(
    key: [*c]const u8,
    key_len: usize,
    value: [*c]const u8,
    value_len: usize,
    user_data: ?*anyopaque,
    new_value_out: *[*c]const u8,
    new_value_len_out: *usize,
) callconv(.c) i32 {
    _ = key;
    _ = key_len;
    _ = value;
    _ = value_len;
    _ = user_data;
    _ = new_value_out;
    _ = new_value_len_out;
    return 1; // REMOVE
}

test "tkrzw_process_each with no-op callback visits every record" {
    var db = try TestDb.open("proc_each.tkmb");
    defer db.deinit();
    try db.set("a", "1");
    try db.set("b", "2");

    var state = ProcessCounter{};
    const rc = c_api.tkrzw_process_each(db.db, noopCountingCallback, &state, false);
    try std.testing.expectEqual(@as(i32, 0), rc);
    // Must be called exactly once per real record — no boundary sentinels.
    try std.testing.expectEqual(@as(usize, 2), state.calls);
    try db.close();
}

test "tkrzw_process SET writes new value" {
    var db = try TestDb.open("proc_set.tkmb");
    defer db.deinit();

    const k = "key";
    try db.set(k, "old");
    const new_val: []const u8 = "new";
    const rc = c_api.tkrzw_process(db.db, k.ptr, k.len, setValueCallback, @ptrCast(@constCast(&new_val)), true);
    try std.testing.expectEqual(@as(i32, 0), rc);
    try db.expectValue(k, "new");
    try db.close();
}

test "tkrzw_process REMOVE deletes the record" {
    var db = try TestDb.open("proc_rm.tkmb");
    defer db.deinit();

    const k = "key";
    try db.set(k, "val");
    try db.expectValue(k, "val"); // precondition: there is something to remove
    const rc = c_api.tkrzw_process(db.db, k.ptr, k.len, removeCallback, null, true);
    try std.testing.expectEqual(@as(i32, 0), rc);

    var out: [*c]u8 = null;
    var out_len: usize = 0;
    const get_rc = c_api.tkrzw_get(db.db, k.ptr, k.len, &out, &out_len);
    try std.testing.expectEqual(@as(i32, 7), get_rc); // NOT_FOUND_ERROR
    try db.close();
}

// ---------------------------------------------------------------------------
// Wave 4: cursor round-trip + cursor_free safety
// ---------------------------------------------------------------------------

test "tkrzw_cursor_free(null) is a no-op" {
    // No tkrzw_init required — null should be handled before any IO access.
    c_api.tkrzw_cursor_free(null);
    // Reaching here without a crash is the pass condition.
}

test "cursor iteration round-trip" {
    // BabyDBM is ordered, so the cursor's exact sequence is known. The
    // cursor is freed before close, which also covers tkrzw_cursor_free on
    // a live cursor (deregistration from the database).
    var db = try TestDb.open("cursor.tkmb");
    defer db.deinit();

    // Inserted out of order.
    try db.set("gamma", "3");
    try db.set("alpha", "1");
    try db.set("beta", "2");

    const cur = c_api.tkrzw_cursor_make(db.db);
    try std.testing.expect(cur != null);
    defer c_api.tkrzw_cursor_free(cur);

    try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_first(cur));
    const want = [_][2][]const u8{ .{ "alpha", "1" }, .{ "beta", "2" }, .{ "gamma", "3" } };
    for (want) |w| {
        var key_out: [*c]u8 = null;
        var key_len: usize = 0;
        var val_out: [*c]u8 = null;
        var val_len: usize = 0;
        try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_get(cur, &key_out, &key_len, &val_out, &val_len));
        defer std.heap.c_allocator.free(key_out[0..key_len]);
        defer std.heap.c_allocator.free(val_out[0..val_len]);
        try std.testing.expectEqualStrings(w[0], key_out[0..key_len]);
        try std.testing.expectEqualStrings(w[1], val_out[0..val_len]);
        try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_next(cur));
    }
    // Past the last record there is nothing left to read.
    var key_out: [*c]u8 = null;
    var key_len: usize = 0;
    try std.testing.expectEqual(@as(i32, 7), c_api.tkrzw_cursor_get(cur, &key_out, &key_len, null, null));
}

// ---------------------------------------------------------------------------
// Wave 3: compareExchange
// ---------------------------------------------------------------------------

test "compareExchange ABSENT to SET" {
    var db = try TestDb.open("cmpex.tkmb");
    defer db.deinit();

    const key = "cmpkey";
    const new_val = "newval";

    var found_out: bool = true; // pre-set to true so we verify it's flipped
    // exp_mode=0 (ABSENT), des_mode=2 (SET)
    const rc = c_api.tkrzw_compare_exchange(
        db.db,
        key.ptr,
        key.len,
        0, // TKRZW_EXPECTED_ABSENT
        null,
        0,
        2, // TKRZW_DESIRED_SET
        new_val.ptr,
        new_val.len,
        null,
        null, // do not request actual_out
        &found_out,
    );
    try std.testing.expectEqual(@as(i32, 0), rc); // SUCCESS
    try std.testing.expectEqual(false, found_out); // key was absent
    try db.expectValue(key, "newval");
    try db.close();
}

// ---------------------------------------------------------------------------
// Wave 5 (extra): processEach SET persists
// ---------------------------------------------------------------------------

test "processEach SET writes new value" {
    var db = try TestDb.open("each_set.tkmb");
    defer db.deinit();

    const k = "k";
    try db.set(k, "old");
    // Run processEach with writable=true, replacing every value with "new".
    const new_val: []const u8 = "new";
    const rc = c_api.tkrzw_process_each(db.db, setValueCallback, @ptrCast(@constCast(&new_val)), true);
    try std.testing.expectEqual(@as(i32, 0), rc);
    try db.expectValue(k, "new");
    try db.close();
}

test "tkrzw_process with null callback returns INVALID_ARGUMENT_ERROR" {
    var db = try TestDb.open("proc_null.tkmb");
    defer db.deinit();

    const k = "k";
    const rc = c_api.tkrzw_process(db.db, k.ptr, k.len, null, null, false);
    try std.testing.expectEqual(@as(i32, 5), rc); // INVALID_ARGUMENT_ERROR
    try db.close();
}

test "tkrzw_cursor_free deregisters cursor from parent DBM (#38)" {
    var db = try TestDb.open("cur_dereg.tkmb");
    defer db.deinit();

    try db.set("a", "1");
    const tkrzw_mod = @import("tkrzw_zig");
    const poly: *tkrzw_mod.PolyDBM = @ptrCast(@alignCast(db.db));
    try std.testing.expectEqual(@as(usize, 0), poly.backend.baby.impl.iterators.items.len);

    const cur = c_api.tkrzw_cursor_make(db.db) orelse return error.NullCursor;
    try std.testing.expectEqual(@as(usize, 1), poly.backend.baby.impl.iterators.items.len);

    c_api.tkrzw_cursor_free(cur);
    try std.testing.expectEqual(@as(usize, 0), poly.backend.baby.impl.iterators.items.len);
    try db.close();
}

test "tkrzw_set_lock_timeout_ns returns INFEASIBLE_ERROR on contended lock (#13, #47)" {
    var db = try TestDb.open("lock_timeout.tkmb");
    defer db.deinit();

    try db.set("k1", "v1");
    try std.testing.expectEqual(@as(i64, -1), c_api.tkrzw_get_lock_timeout_ns(db.db));
    try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_set_lock_timeout_ns(db.db, 0));
    try std.testing.expectEqual(@as(i64, 0), c_api.tkrzw_get_lock_timeout_ns(db.db));
    try std.testing.expectEqual(@as(i32, 5), c_api.tkrzw_set_lock_timeout_ns(null, 0));
    try std.testing.expectEqual(@as(i64, -1), c_api.tkrzw_get_lock_timeout_ns(null));

    const tkrzw_mod = @import("tkrzw_zig");
    const infeasible: i32 = @backingInt(tkrzw_mod.Code.INFEASIBLE_ERROR);
    const poly: *tkrzw_mod.PolyDBM = @ptrCast(@alignCast(db.db));
    const io = std.testing.io;
    {
        poly.backend.baby.impl.mutex.lockUncancelable(io);
        defer poly.backend.baby.impl.mutex.unlock(io);

        var val_ptr: ?[*]u8 = null;
        var val_len: usize = 0;
        const k = "k1";
        const v = "v2";
        try std.testing.expectEqual(infeasible, c_api.tkrzw_get(db.db, k.ptr, k.len, &val_ptr, &val_len));
        try std.testing.expectEqual(infeasible, c_api.tkrzw_set(db.db, k.ptr, k.len, v.ptr, v.len, true));
        // Contended cursor creation returns null and leaves no iterator
        // registered with the backend (BabyDBM registers in makeCursor, under
        // the DB lock). The PolyCursor shell itself comes from c_allocator,
        // which std.testing does not leak-track; its error-path destroy is
        // not verified here.
        try std.testing.expectEqual(@as(usize, 0), poly.backend.baby.impl.iterators.items.len);
        try std.testing.expect(c_api.tkrzw_cursor_make(db.db) == null);
        try std.testing.expectEqual(@as(usize, 0), poly.backend.baby.impl.iterators.items.len);
    }

    // Once uncontended, cursor creation registers exactly one iterator and
    // freeing it deregisters it, so the failed attempt left nothing behind.
    const cur = c_api.tkrzw_cursor_make(db.db) orelse return error.NullCursor;
    try std.testing.expectEqual(@as(usize, 1), poly.backend.baby.impl.iterators.items.len);
    c_api.tkrzw_cursor_free(cur);
    try std.testing.expectEqual(@as(usize, 0), poly.backend.baby.impl.iterators.items.len);

    try db.expectValue("k1", "v1");
    try db.close();
}

test "cursor first/last/jump on an empty database follow upstream (IteratorBoundTest)" {
    // Upstream tkrzw_dbm_test_common.h IteratorBoundTest (1434-1442) through
    // tkrzw_langc.cc tkrzw_dbm_iter_first (1540-1550): First on an empty
    // database is SUCCESS and the next Get is NOT_FOUND. Last/JumpLower/
    // JumpUpper and an empty-key Jump are SUCCESS on ordered backends; hash
    // backends do not support Last (NOT_IMPLEMENTED) and their Jump on a
    // missing key is NOT_FOUND (upstream HashDBMIteratorImpl::Jump 2308-2333).
    const names = [_][]const u8{ "eb.tkt", "eb.tks", "eb.tkmb", "eb.tkh", "eb.tkmt", "eb.tkmc" };
    for (names, 0..) |name, i| {
        const ordered = i < 3;
        var db = try TestDb.open(name);
        defer db.deinit();
        const cur = c_api.tkrzw_cursor_make(db.db);
        try std.testing.expect(cur != null);
        defer c_api.tkrzw_cursor_free(cur);
        var key_out: [*c]u8 = null;
        var key_len: usize = 0;
        try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_first(cur));
        try std.testing.expectEqual(@as(i32, 7), c_api.tkrzw_cursor_get(cur, &key_out, &key_len, null, null));
        if (ordered) {
            try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_last(cur));
            try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_jump(cur, null, 0));
            try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_jump_lower(cur, null, 0, true));
            try std.testing.expectEqual(@as(i32, 0), c_api.tkrzw_cursor_jump_upper(cur, null, 0, false));
            try std.testing.expectEqual(@as(i32, 7), c_api.tkrzw_cursor_get(cur, &key_out, &key_len, null, null));
        } else {
            try std.testing.expectEqual(@as(i32, 7), c_api.tkrzw_cursor_jump(cur, "x", 1));
        }
    }
}
