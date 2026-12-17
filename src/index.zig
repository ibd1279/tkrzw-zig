// Zig port of tkrzw secondary indices — in-memory MemIndex with BabyDBM backend.
//
// MemIndex stores (key, value) pairs as composite keys in BabyDBM with empty string as the value.
// Thread safety is fully delegated to BabyDBM's internal std.Io.RwLock.

const std = @import("std");
const lib_common = @import("lib_common.zig");
const str_util = @import("str_util.zig");
const dbm_baby = @import("dbm_baby.zig");
const file_mod = @import("file.zig");

pub const Status = lib_common.Status;
pub const Code = lib_common.Code;
pub const KeyComparator = lib_common.KeyComparator;

// Re-export pair comparators.
pub const pairLexicalKeyComparator = lib_common.pairLexicalKeyComparator;
pub const pairLexicalCaseKeyComparator = lib_common.pairLexicalCaseKeyComparator;
pub const pairDecimalKeyComparator = lib_common.pairDecimalKeyComparator;
pub const pairHexadecimalKeyComparator = lib_common.pairHexadecimalKeyComparator;
pub const pairRealNumberKeyComparator = lib_common.pairRealNumberKeyComparator;
pub const pairSignedBigEndianKeyComparator = lib_common.pairSignedBigEndianKeyComparator;
pub const pairFloatBigEndianKeyComparator = lib_common.pairFloatBigEndianKeyComparator;

/// In-memory secondary index backed by BabyDBM (B+ tree).
/// Stores (primary_key, secondary_key) pairs as composite keys in the tree.
/// Thread-safe; all locking is delegated to BabyDBM.
pub const MemIndex = struct {
    dbm: dbm_baby.BabyDBM,
    allocator: std.mem.Allocator,

    pub const Cursor = struct {
        it: dbm_baby.BabyDBM.Cursor,
        allocator: std.mem.Allocator,

        /// Destructor. Call when done iterating.
        pub fn deinit(self: *Cursor, io: std.Io) void {
            self.it.deinit(io);
        }

        /// Move iterator to first record.
        pub fn first(self: *Cursor, io: std.Io) void {
            _ = self.it.first(io);
        }

        /// Move iterator to last record.
        pub fn last(self: *Cursor, io: std.Io) void {
            _ = self.it.last(io);
        }

        /// Jump to the first record with the given (key, value) pair.
        /// If exact match doesn't exist, jumps to the next entry in order.
        pub fn jump(self: *Cursor, io: std.Io, key: []const u8, value: []const u8) !void {
            const composite = try str_util.serializeStrPair(key, value, self.allocator);
            defer self.allocator.free(composite);
            const status = self.it.jump(io, composite);
            try MemIndex.mapLockStatus(status);
        }

        /// Move iterator to next record.
        pub fn next(self: *Cursor, io: std.Io) void {
            _ = self.it.next(io);
        }

        /// Move iterator to previous record.
        pub fn previous(self: *Cursor, io: std.Io) void {
            _ = self.it.previous(io);
        }

        /// Get the key and value of the current record.
        /// Returns false if iterator is exhausted. Allocates into key_out and value_out.
        pub fn get(
            self: *Cursor,
            io: std.Io,
            key_out: ?*std.ArrayList(u8),
            value_out: ?*std.ArrayList(u8),
        ) !bool {
            var record_buf: std.ArrayList(u8) = .empty;
            defer record_buf.deinit(self.allocator);
            const st = self.it.get(io, &record_buf, null);
            try MemIndex.mapLockStatus(st);
            if (!st.isOk()) return false;

            const pair = str_util.deserializeStrPair(record_buf.items);
            if (key_out) |k| {
                try k.appendSlice(self.allocator, pair.first);
            }
            if (value_out) |v| {
                try v.appendSlice(self.allocator, pair.second);
            }
            return true;
        }
    };

    /// Initialize a MemIndex with the given key comparator.
    /// Default comparator is pairLexicalKeyComparator.
    pub fn init(key_comparator: KeyComparator, allocator: std.mem.Allocator) !MemIndex {
        const dbm = try dbm_baby.BabyDBM.init(file_mod.NullFile, key_comparator, allocator);
        return MemIndex{ .dbm = dbm, .allocator = allocator };
    }

    /// Destructor. Must be called when done.
    pub fn deinit(self: *MemIndex, io: std.Io) void {
        self.dbm.deinit(io);
    }

    pub fn setLockTimeoutNs(self: *MemIndex, timeout_ns: i64) void {
        self.dbm.setLockTimeoutNs(timeout_ns);
    }

    pub fn getLockTimeoutNs(self: *const MemIndex) i64 {
        return self.dbm.getLockTimeoutNs();
    }

    fn mapLockStatus(st: Status) !void {
        if (st.code == .INFEASIBLE_ERROR) {
            if (st.message) |m| {
                if (std.mem.eql(u8, m, "lock busy")) return error.WouldBlock;
                if (std.mem.eql(u8, m, "lock timeout")) return error.TimedOut;
            }
            return error.TimedOut;
        }
    }

    /// Check whether a (key, value) pair exists in the index.
    pub fn check(self: *MemIndex, io: std.Io, key: []const u8, value: []const u8) !bool {
        const composite = try str_util.serializeStrPair(key, value, self.allocator);
        defer self.allocator.free(composite);
        const st = self.dbm.get(io, composite, null);
        try mapLockStatus(st);
        return st.isOk();
    }

    /// Get all values for a given key, optionally limiting the count.
    /// Returns an owned list; caller must free each entry and call .deinit(allocator).
    pub fn getValues(self: *MemIndex, io: std.Io, key: []const u8, max: usize) !std.ArrayList([]u8) {

        var values: std.ArrayList([]u8) = .empty;
        errdefer {
            for (values.items) |v| self.allocator.free(v);
            values.deinit(self.allocator);
        }

        var iter = try self.makeCursor(io);
        defer iter.deinit(io);

        // Jump to the first entry for this key.
        try iter.jump(io, key, "");

        // Iterate forward, collecting values while the key matches.
        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(self.allocator);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(self.allocator);

        while (true) {
            if (max > 0 and values.items.len >= max) break;

            key_buf.clearRetainingCapacity();
            val_buf.clearRetainingCapacity();
            if (!(try iter.get(io, &key_buf, &val_buf))) break;

            if (!std.mem.eql(u8, key_buf.items, key)) break;

            const value_copy = try self.allocator.dupe(u8, val_buf.items);
            values.append(self.allocator, value_copy) catch |err| {
                self.allocator.free(value_copy);
                return err;
            };

            const st_next = iter.it.next(io);
            try mapLockStatus(st_next);
            if (!st_next.isOk()) break;
        }

        return values;
    }

    /// Add a (key, value) pair to the index. Idempotent (duplicate adds are silently no-ops).
    pub fn add(self: *MemIndex, io: std.Io, key: []const u8, value: []const u8) !void {
        const composite = try str_util.serializeStrPair(key, value, self.allocator);
        defer self.allocator.free(composite);
        const status = self.dbm.set(io, composite, "", true, null);
        try mapLockStatus(status);
    }

    /// Remove a (key, value) pair from the index. Silently succeeds if not found.
    pub fn remove(self: *MemIndex, io: std.Io, key: []const u8, value: []const u8) !void {
        const composite = try str_util.serializeStrPair(key, value, self.allocator);
        defer self.allocator.free(composite);
        const status = self.dbm.remove(io, composite);
        try mapLockStatus(status);
    }

    /// Return the total number of pairs in the index.
    pub fn count(self: *MemIndex) usize {
        return @intCast(self.dbm.countSimple());
    }

    /// Remove all pairs from the index.
    pub fn clear(self: *MemIndex, io: std.Io) void {
        const status = self.dbm.clear(io);
        _ = status;  // C++ returns void; we discard status.
    }

    /// Returns a pointer to the underlying BabyDBM. Matches C++ GetInternalDBM().
    pub fn getInternalDBM(self: *MemIndex) *dbm_baby.BabyDBM {
        return &self.dbm;
    }

    /// Create an iterator for the index.
    pub fn makeCursor(self: *MemIndex, io: std.Io) !Cursor {
        const it = try self.dbm.makeCursor(io);
        return Cursor{ .it = it, .allocator = self.allocator };
    }

};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "MemIndex add and check" {
    const allocator = std.testing.allocator;
    var index = try MemIndex.init(pairLexicalKeyComparator, allocator);
    defer index.deinit(std.testing.io);

    try index.add(std.testing.io, "key1", "value1");
    try std.testing.expect(try index.check(std.testing.io, "key1", "value1"));
    try std.testing.expect(!(try index.check(std.testing.io, "key1", "value2")));
    try std.testing.expect(!(try index.check(std.testing.io, "key2", "value1")));
}

test "MemIndex remove" {
    const allocator = std.testing.allocator;
    var index = try MemIndex.init(pairLexicalKeyComparator, allocator);
    defer index.deinit(std.testing.io);

    try index.add(std.testing.io, "key1", "value1");
    try std.testing.expect(try index.check(std.testing.io, "key1", "value1"));

    try index.remove(std.testing.io, "key1", "value1");
    try std.testing.expect(!(try index.check(std.testing.io, "key1", "value1")));
}

test "MemIndex count" {
    const allocator = std.testing.allocator;
    var index = try MemIndex.init(pairLexicalKeyComparator, allocator);
    defer index.deinit(std.testing.io);

    try std.testing.expectEqual(@as(usize, 0), index.count());
    try index.add(std.testing.io, "key1", "value1");
    try std.testing.expectEqual(@as(usize, 1), index.count());
    try index.add(std.testing.io, "key1", "value2");
    try std.testing.expectEqual(@as(usize, 2), index.count());
    try index.remove(std.testing.io, "key1", "value1");
    try std.testing.expectEqual(@as(usize, 1), index.count());
}

test "MemIndex clear" {
    const allocator = std.testing.allocator;
    var index = try MemIndex.init(pairLexicalKeyComparator, allocator);
    defer index.deinit(std.testing.io);

    try index.add(std.testing.io, "key1", "value1");
    try index.add(std.testing.io, "key2", "value2");
    try std.testing.expectEqual(@as(usize, 2), index.count());

    index.clear(std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), index.count());
}

/// Reads the cursor's records into "key=value" strings, stepping with
/// `forward` true (next) or false (previous), until get reports the end.
fn collectRecords(
    allocator: std.mem.Allocator,
    iter: *MemIndex.Cursor,
    forward: bool,
) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    var key_buf: std.ArrayList(u8) = .empty;
    defer key_buf.deinit(allocator);
    var value_buf: std.ArrayList(u8) = .empty;
    defer value_buf.deinit(allocator);
    while (try iter.get(std.testing.io, &key_buf, &value_buf)) {
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}={s}", .{ key_buf.items, value_buf.items }));
        key_buf.clearRetainingCapacity();
        value_buf.clearRetainingCapacity();
        if (forward) iter.next(std.testing.io) else iter.previous(std.testing.io);
    }
    return out;
}

fn expectRecords(allocator: std.mem.Allocator, want: []const []const u8, got: *std.ArrayList([]u8)) !void {
    defer {
        for (got.items) |s| allocator.free(s);
        got.deinit(allocator);
    }
    try std.testing.expectEqual(want.len, got.items.len);
    for (want, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "MemIndex iterator" {
    const allocator = std.testing.allocator;
    var index = try MemIndex.init(pairLexicalKeyComparator, allocator);
    defer index.deinit(std.testing.io);

    // Added out of order. "ab" < "b" by key, but the serialized pairs
    // ("\x02ab..." vs "\x01b...") sort the other way, so the order below
    // also shows the pair comparator is the one in use.
    try index.add(std.testing.io, "key2", "value3");
    try index.add(std.testing.io, "b", "a");
    try index.add(std.testing.io, "key1", "value2");
    try index.add(std.testing.io, "ab", "c");
    try index.add(std.testing.io, "key1", "value1");

    var iter = try index.makeCursor(std.testing.io);
    defer iter.deinit(std.testing.io);

    // Upstream MemIndex gives these sequences
    // (/var/db/hermes/cache/scratch/tq-small/memindex.cc).
    iter.first(std.testing.io);
    var fwd = try collectRecords(allocator, &iter, true);
    try expectRecords(allocator, &.{ "ab=c", "b=a", "key1=value1", "key1=value2", "key2=value3" }, &fwd);

    iter.last(std.testing.io);
    var bwd = try collectRecords(allocator, &iter, false);
    try expectRecords(allocator, &.{ "key2=value3", "key1=value2", "key1=value1", "b=a", "ab=c" }, &bwd);

    try iter.jump(std.testing.io, "key1", "value15");
    var jumped = try collectRecords(allocator, &iter, true);
    try expectRecords(allocator, &.{ "key1=value2", "key2=value3" }, &jumped);
}

test "MemIndex.getValues returns sorted values with optional max cap (#38)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var index = try MemIndex.init(pairLexicalKeyComparator, allocator);
    defer index.deinit(io);

    try index.add(io, "k1", "v3");
    try index.add(io, "k1", "v1");
    try index.add(io, "k1", "v2");
    try index.add(io, "k2", "other");

    // Unlimited (max = 0) returns all 3 sorted values for k1.
    var all = try index.getValues(io, "k1", 0);
    defer {
        for (all.items) |v| allocator.free(v);
        all.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 3), all.items.len);
    try std.testing.expectEqualStrings("v1", all.items[0]);
    try std.testing.expectEqualStrings("v2", all.items[1]);
    try std.testing.expectEqualStrings("v3", all.items[2]);

    // Capped (max = 2) returns only the first 2 values.
    var capped = try index.getValues(io, "k1", 2);
    defer {
        for (capped.items) |v| allocator.free(v);
        capped.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), capped.items.len);
    try std.testing.expectEqualStrings("v1", capped.items[0]);
    try std.testing.expectEqualStrings("v2", capped.items[1]);

    // Missing key returns empty list.
    var missing = try index.getValues(io, "absent", 0);
    defer missing.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), missing.items.len);
}

test "MemIndex: LockPolicy forwards lock timeout to underlying BabyDBM (#13, #45)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var index = try MemIndex.init(pairLexicalKeyComparator, allocator);
    defer index.deinit(io);

    index.setLockTimeoutNs(0);
    try std.testing.expectEqual(@as(i64, 0), index.getLockTimeoutNs());

    index.dbm.impl.mutex.lockUncancelable(io);
    try std.testing.expectError(error.WouldBlock, index.add(io, "k1", "v1"));
    try std.testing.expectError(error.WouldBlock, index.remove(io, "k1", "v1"));
    try std.testing.expectError(error.WouldBlock, index.check(io, "k1", "v1"));
    try std.testing.expectError(error.WouldBlock, index.getValues(io, "k1", 0));
    index.dbm.impl.mutex.unlock(io);

    try index.add(io, "k1", "v1");
    try std.testing.expect(try index.check(io, "k1", "v1"));
}
