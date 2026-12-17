const std = @import("std");
const hash_util = @import("hash_util.zig");
const lib_common = @import("lib_common.zig");

/// Error returned when a non-blocking or timed lock acquisition cannot proceed.
pub const LockError = error{
    /// Non-blocking (`try_once`) acquisition encountered contention.
    WouldBlock,
    /// Timed (`deadline_ns`) acquisition exceeded its monotonic deadline.
    TimedOut,
};

/// Locking policy shared across `std.Io.RwLock`, `SpinSharedMutex`, and `HashMutex`.
///
/// Blocking calls and try/timed calls share the same acquisition helpers so
/// production blocking code exercises the same path as policy-aware callers.
pub const LockPolicy = union(enum) {
    blocking,
    try_once,
    /// Monotonic clock deadline in nanoseconds (`std.Io.Clock.awake`).
    deadline_ns: i96,

    /// Build a `LockPolicy` from a relative timeout in nanoseconds:
    ///   timeout_ns < 0  -> .blocking
    ///   timeout_ns == 0 -> .try_once
    ///   timeout_ns > 0  -> .deadline_ns (now + timeout_ns)
    pub fn fromTimeoutNs(io: std.Io, timeout_ns: i64) LockPolicy {
        if (timeout_ns < 0) return .blocking;
        if (timeout_ns == 0) return .try_once;
        const now_ns: i96 = std.Io.Clock.awake.now(io).nanoseconds;
        return .{ .deadline_ns = now_ns +| @as(i96, timeout_ns) };
    }
};

/// Map a `LockError` to the standardized `tkrzw.Status` (`Code.INFEASIBLE_ERROR`).
pub fn lockErrorToStatus(err: LockError) lib_common.Status {
    return switch (err) {
        error.WouldBlock => lib_common.Status.initMsg(.INFEASIBLE_ERROR, "lock busy"),
        error.TimedOut => lib_common.Status.initMsg(.INFEASIBLE_ERROR, "lock timeout"),
    };
}

const MIN_BACKOFF_NS: i96 = 50_000; // 50 us
const MAX_BACKOFF_NS: i96 = 2_000_000; // 2 ms

fn sleepBackoff(io: std.Io, deadline_ns: i96, backoff_ns: *i96) LockError!void {
    const now_ns: i96 = std.Io.Clock.awake.now(io).nanoseconds;
    if (now_ns >= deadline_ns) return error.TimedOut;
    const remaining: i96 = deadline_ns -| now_ns;
    const wait_ns: i96 = @min(backoff_ns.*, remaining);
    io.sleep(std.Io.Duration.fromNanoseconds(wait_ns), .awake) catch {
        std.Thread.yield() catch {};
    };
    backoff_ns.* = @min(backoff_ns.* * 2, MAX_BACKOFF_NS);
}

/// Acquire an exclusive `std.Io.RwLock` according to `policy`.
pub fn acquireRwLock(lock: *std.Io.RwLock, io: std.Io, policy: LockPolicy) LockError!void {
    switch (policy) {
        .blocking => {
            lock.lockUncancelable(io);
            return;
        },
        .try_once => {
            if (lock.tryLock(io)) return;
            return error.WouldBlock;
        },
        .deadline_ns => |deadline_ns| {
            var backoff_ns: i96 = MIN_BACKOFF_NS;
            while (true) {
                if (lock.tryLock(io)) return;
                try sleepBackoff(io, deadline_ns, &backoff_ns);
            }
        },
    }
}

/// Acquire a shared `std.Io.RwLock` according to `policy`.
pub fn acquireRwLockShared(lock: *std.Io.RwLock, io: std.Io, policy: LockPolicy) LockError!void {
    switch (policy) {
        .blocking => {
            lock.lockSharedUncancelable(io);
            return;
        },
        .try_once => {
            if (lock.tryLockShared(io)) return;
            return error.WouldBlock;
        },
        .deadline_ns => |deadline_ns| {
            var backoff_ns: i96 = MIN_BACKOFF_NS;
            while (true) {
                if (lock.tryLockShared(io)) return;
                try sleepBackoff(io, deadline_ns, &backoff_ns);
            }
        },
    }
}

/// The sentinel value used for an exclusive (writer) lock.
/// Matches C++ INT32MAX = 2147483647.
pub const WRITER_LOCK: u32 = std.math.maxInt(i32);

// ---------------------------------------------------------------------------
// SpinSharedMutex
// ---------------------------------------------------------------------------

/// A spin-based shared mutex with reader/writer semantics.
///
/// The internal `count` field encodes lock state:
///   0              — unlocked
///   1..WRITER_LOCK-1 — N shared readers hold the lock
///   WRITER_LOCK    — an exclusive writer holds the lock
///
/// This is a faithful port of tkrzw's SpinSharedMutex.
/// Private — only used internally by HashMutex for per-bucket slot locking.
/// Not part of the public API; use std.Io.RwLock for application-level locking.
const SpinSharedMutex = struct {
    count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Acquire an exclusive (writer) lock. Spins until the lock is free.
    pub fn lock(self: *SpinSharedMutex) void {
        var old_value: u32 = 0;
        // Fast path: attempt a weak CAS from 0 → WRITER_LOCK.
        while (self.count.cmpxchgWeak(old_value, WRITER_LOCK, .acquire, .monotonic) != null) {
            old_value = 0;
            // Strong CAS retry before yielding — avoids spurious yield on the
            // first contended attempt.
            if (self.count.cmpxchgStrong(old_value, WRITER_LOCK, .acquire, .monotonic) == null) break;
            std.Thread.yield() catch {};
            old_value = 0;
        }
    }

    /// Attempt to acquire an exclusive (writer) lock without spinning.
    /// Returns true if the lock was acquired.
    pub fn tryLock(self: *SpinSharedMutex) bool {
        const old_value: u32 = 0;
        return self.count.cmpxchgStrong(old_value, WRITER_LOCK, .acquire, .monotonic) == null;
    }

    /// Release an exclusive (writer) lock.
    pub fn unlock(self: *SpinSharedMutex) void {
        self.count.store(0, .release);
    }

    /// Acquire a shared (reader) lock. Spins if an exclusive writer holds the lock.
    pub fn lockShared(self: *SpinSharedMutex) void {
        while (self.count.fetchAdd(1, .acquire) >= WRITER_LOCK) {
            // A writer holds the lock (or count overflowed past WRITER_LOCK).
            // Try to correct the count back to WRITER_LOCK, then yield.
            const old_value: u32 = self.count.load(.monotonic);
            if (old_value > WRITER_LOCK) {
                _ = self.count.cmpxchgWeak(old_value, WRITER_LOCK, .monotonic, .monotonic);
            }
            std.Thread.yield() catch {};
        }
    }

    /// Attempt to acquire a shared (reader) lock without spinning.
    /// Returns true if the lock was acquired.
    pub fn tryLockShared(self: *SpinSharedMutex) bool {
        if (self.count.fetchAdd(1, .acquire) < WRITER_LOCK) return true;
        // A writer holds the lock. Correct any overshoot back to WRITER_LOCK
        // so the count does not drift unboundedly.  The writer releases with
        // store(0), so the exact value while locked does not matter for
        // correctness; this only keeps counts tidy.
        const old_value: u32 = self.count.load(.monotonic);
        if (old_value > WRITER_LOCK) {
            _ = self.count.cmpxchgWeak(old_value, WRITER_LOCK, .monotonic, .monotonic);
        }
        return false;
    }

    /// Release a shared (reader) lock.
    pub fn unlockShared(self: *SpinSharedMutex) void {
        _ = self.count.fetchSub(1, .release);
    }

    /// Attempt to upgrade a shared (reader) lock to an exclusive (writer) lock.
    ///
    /// Spins while a concurrent writer holds the lock (count == WRITER_LOCK).
    /// Returns false immediately if count != 1 and count != WRITER_LOCK
    /// (i.e. other readers are present, so the upgrade cannot proceed).
    ///
    /// The `wait` parameter is accepted for API compatibility but the loop
    /// behaviour matches the C++ reference implementation, which always retries
    /// when a writer is detected regardless of `wait`.
    ///
    /// Returns true on success.
    pub fn tryUpgrade(self: *SpinSharedMutex, wait: bool) bool {
        _ = wait;
        while (true) {
            const old_value: u32 = 1;
            // cmpxchgStrong returns null on success, or the current value on failure.
            if (self.count.cmpxchgStrong(old_value, WRITER_LOCK, .acquire, .monotonic)) |current| {
                // CAS failed. current holds the actual value that was observed.
                if (current < WRITER_LOCK) return false;
                // current == WRITER_LOCK: a writer holds the lock — retry.
                std.Thread.yield() catch {};
            } else {
                // CAS succeeded.
                return true;
            }
        }
    }

    /// Acquire an exclusive (writer) lock according to `policy`.
    pub fn lockWithPolicy(self: *SpinSharedMutex, io: ?std.Io, policy: LockPolicy) LockError!void {
        switch (policy) {
            .blocking => {
                self.lock();
                return;
            },
            .try_once => {
                if (self.tryLock()) return;
                return error.WouldBlock;
            },
            .deadline_ns => |deadline_ns| {
                var backoff_ns: i96 = MIN_BACKOFF_NS;
                while (true) {
                    if (self.tryLock()) return;
                    if (io) |i| {
                        try sleepBackoff(i, deadline_ns, &backoff_ns);
                    } else {
                        return error.TimedOut;
                    }
                }
            },
        }
    }

    /// Acquire a shared (reader) lock according to `policy`.
    pub fn lockSharedWithPolicy(self: *SpinSharedMutex, io: ?std.Io, policy: LockPolicy) LockError!void {
        switch (policy) {
            .blocking => {
                self.lockShared();
                return;
            },
            .try_once => {
                if (self.tryLockShared()) return;
                return error.WouldBlock;
            },
            .deadline_ns => |deadline_ns| {
                var backoff_ns: i96 = MIN_BACKOFF_NS;
                while (true) {
                    if (self.tryLockShared()) return;
                    if (io) |i| {
                        try sleepBackoff(i, deadline_ns, &backoff_ns);
                    } else {
                        return error.TimedOut;
                    }
                }
            },
        }
    }

    /// Downgrade an exclusive (writer) lock to a shared (reader) lock.
    pub fn downgrade(self: *SpinSharedMutex) void {
        self.count.store(1, .release);
    }
};

// ---------------------------------------------------------------------------
// HashMutex
// ---------------------------------------------------------------------------

/// A striped mutex that maps keys to a fixed set of slots via a hash function.
///
/// Equivalent to tkrzw's HashMutex template, specialised for runtime-determined
/// `num_slots` and `num_buckets`.
pub const HashMutex = struct {
    slots: []SpinSharedMutex,
    num_buckets: std.atomic.Value(i64),
    hash_func: *const fn ([]const u8, u64) u64,
    allocator: std.mem.Allocator,

    /// Initialise a HashMutex.
    ///
    /// `num_slots`   — number of mutex slots (striping factor).
    /// `num_buckets` — initial number of hash buckets.
    /// `hash_func`   — key → bucket-index function.
    /// `allocator`   — used to allocate the slots slice.
    pub fn init(
        num_slots: i32,
        num_buckets_init: i64,
        hash_func: *const fn ([]const u8, u64) u64,
        allocator: std.mem.Allocator,
    ) !HashMutex {
        const n: usize = @intCast(num_slots);
        const slots = try allocator.alloc(SpinSharedMutex, n);
        for (slots) |*s| s.* = .{};
        return HashMutex{
            .slots = slots,
            .num_buckets = std.atomic.Value(i64).init(num_buckets_init),
            .hash_func = hash_func,
            .allocator = allocator,
        };
    }

    /// Free the slots slice.
    pub fn deinit(self: *HashMutex) void {
        self.allocator.free(self.slots);
    }

    /// Return the number of mutex slots.
    pub fn getNumSlots(self: *const HashMutex) i32 {
        return @intCast(self.slots.len);
    }

    /// Return the current number of hash buckets.
    pub fn getNumBuckets(self: *const HashMutex) i64 {
        return self.num_buckets.load(.monotonic);
    }

    /// Atomically update the number of hash buckets (rehash).
    pub fn rehash(self: *HashMutex, new_num_buckets: i64) void {
        self.num_buckets.store(new_num_buckets, .release);
    }

    /// Compute the bucket index for `data` given the current `num_buckets`.
    pub fn getBucketIndex(self: *const HashMutex, data: []const u8) i64 {
        const nb: u64 = @intCast(self.num_buckets.load(.monotonic));
        return @intCast(self.hash_func(data, nb));
    }

    /// Map a bucket index to a slot index.
    fn slotIndexFor(self: *const HashMutex, bucket_index: i64) usize {
        return @intCast(@mod(bucket_index, @as(i64, @intCast(self.slots.len))));
    }

    // --- exclusive single-key operations ---

    /// Lock the slot for `data` exclusively.
    /// Returns the bucket index. Retries if `num_buckets` changes while locking.
    pub fn lockOne(self: *HashMutex, data: []const u8) i64 {
        return self.lockOneWithPolicy(data, null, .blocking) catch unreachable;
    }

    /// Lock the slot for `bucket_index` exclusively.
    /// Returns false if `bucket_index` is out of range.
    pub fn lockOneByIndex(self: *HashMutex, bucket_index: i64) bool {
        return self.lockOneByIndexWithPolicy(bucket_index, null, .blocking) catch unreachable;
    }

    /// Unlock the slot for `bucket_index` (exclusive).
    pub fn unlockOne(self: *HashMutex, bucket_index: i64) void {
        const slot_index = self.slotIndexFor(bucket_index);
        self.slots[slot_index].unlock();
    }

    // --- shared single-key operations ---

    /// Lock the slot for `data` in shared (reader) mode.
    /// Returns the bucket index. Retries if `num_buckets` changes while locking.
    pub fn lockOneShared(self: *HashMutex, data: []const u8) i64 {
        return self.lockOneSharedWithPolicy(data, null, .blocking) catch unreachable;
    }

    /// Lock the slot for `bucket_index` in shared (reader) mode.
    /// Returns false if `bucket_index` is out of range.
    pub fn lockOneSharedByIndex(self: *HashMutex, bucket_index: i64) bool {
        return self.lockOneSharedByIndexWithPolicy(bucket_index, null, .blocking) catch unreachable;
    }

    /// Unlock the slot for `bucket_index` (shared).
    pub fn unlockOneShared(self: *HashMutex, bucket_index: i64) void {
        const slot_index = self.slotIndexFor(bucket_index);
        self.slots[slot_index].unlockShared();
    }

    // --- all-slots operations ---

    /// Lock all slots exclusively (in index order).
    pub fn lockAll(self: *HashMutex) void {
        self.lockAllWithPolicy(null, .blocking) catch unreachable;
    }

    /// Unlock all slots (exclusive), in reverse index order.
    pub fn unlockAll(self: *HashMutex) void {
        var i: usize = self.slots.len;
        while (i > 0) {
            i -= 1;
            self.slots[i].unlock();
        }
    }

    /// Lock all slots in shared (reader) mode (in index order).
    pub fn lockAllShared(self: *HashMutex) void {
        self.lockAllSharedWithPolicy(null, .blocking) catch unreachable;
    }

    /// Unlock all slots (shared), in reverse index order.
    pub fn unlockAllShared(self: *HashMutex) void {
        var i: usize = self.slots.len;
        while (i > 0) {
            i -= 1;
            self.slots[i].unlockShared();
        }
    }

    // --- multi-key exclusive operations ---

    /// Lock the slots for all keys in `data_list` exclusively.
    pub fn lockMulti(self: *HashMutex, data_list: []const []const u8, allocator: std.mem.Allocator) ![]i64 {
        return self.lockMultiWithPolicy(data_list, allocator, null, .blocking) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
    }

    /// Unlock the slots for the given bucket indices (exclusive).
    ///
    /// `bucket_indices` must be the slice returned by `lockMulti`.
    /// Unlocks in reverse order of unique slot indices (mirrors C++).
    pub fn unlockMulti(self: *HashMutex, bucket_indices: []const i64) void {
        const num_slots_i64: i64 = @intCast(self.slots.len);
        // Boolean presence array: after modulo, slot indices are in [0, slots.len).
        // This handles any number of keys without truncation — after modulo reduction
        // there are at most slots.len unique slot indices regardless of key count.
        var seen: [512]bool = undefined;
        @memset(&seen, false);
        std.debug.assert(self.slots.len <= seen.len);
        for (bucket_indices) |bi| {
            seen[@intCast(@mod(bi, num_slots_i64))] = true;
        }
        // Unlock in reverse order of slot index.
        var i: usize = self.slots.len;
        while (i > 0) {
            i -= 1;
            if (seen[i]) self.slots[i].unlock();
        }
    }

    // --- multi-key shared operations ---

    /// Lock the slots for all keys in `data_list` in shared (reader) mode.
    ///
    /// Same semantics as `lockMulti` but acquires shared locks.
    pub fn lockMultiShared(self: *HashMutex, data_list: []const []const u8, allocator: std.mem.Allocator) ![]i64 {
        return self.lockMultiSharedWithPolicy(data_list, allocator, null, .blocking) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
    }

    // --- policy-aware operations (single code path for blocking/try/timed) ---

    pub fn lockOneWithPolicy(self: *HashMutex, data: []const u8, io: ?std.Io, policy: LockPolicy) LockError!i64 {
        while (true) {
            const nb: u64 = @intCast(self.num_buckets.load(.monotonic));
            const bucket_index: i64 = @intCast(self.hash_func(data, nb));
            const slot_index = self.slotIndexFor(bucket_index);
            try self.slots[slot_index].lockWithPolicy(io, policy);
            if (self.num_buckets.load(.monotonic) == @as(i64, @intCast(nb))) {
                return bucket_index;
            }
            self.slots[slot_index].unlock();
            switch (policy) {
                .blocking => std.Thread.yield() catch {},
                .try_once => return error.WouldBlock,
                .deadline_ns => |deadline_ns| {
                    if (io) |i| {
                        if (std.Io.Clock.awake.now(i).nanoseconds >= deadline_ns) return error.TimedOut;
                        std.Thread.yield() catch {};
                    } else {
                        return error.TimedOut;
                    }
                },
            }
        }
    }

    pub fn lockOneByIndexWithPolicy(self: *HashMutex, bucket_index: i64, io: ?std.Io, policy: LockPolicy) LockError!bool {
        if (bucket_index < 0 or bucket_index >= self.num_buckets.load(.monotonic)) return false;
        const slot_index = self.slotIndexFor(bucket_index);
        try self.slots[slot_index].lockWithPolicy(io, policy);
        return true;
    }

    pub fn lockOneSharedWithPolicy(self: *HashMutex, data: []const u8, io: ?std.Io, policy: LockPolicy) LockError!i64 {
        while (true) {
            const nb: u64 = @intCast(self.num_buckets.load(.monotonic));
            const bucket_index: i64 = @intCast(self.hash_func(data, nb));
            const slot_index = self.slotIndexFor(bucket_index);
            try self.slots[slot_index].lockSharedWithPolicy(io, policy);
            if (self.num_buckets.load(.monotonic) == @as(i64, @intCast(nb))) {
                return bucket_index;
            }
            self.slots[slot_index].unlockShared();
            switch (policy) {
                .blocking => std.Thread.yield() catch {},
                .try_once => return error.WouldBlock,
                .deadline_ns => |deadline_ns| {
                    if (io) |i| {
                        if (std.Io.Clock.awake.now(i).nanoseconds >= deadline_ns) return error.TimedOut;
                        std.Thread.yield() catch {};
                    } else {
                        return error.TimedOut;
                    }
                },
            }
        }
    }

    pub fn lockOneSharedByIndexWithPolicy(self: *HashMutex, bucket_index: i64, io: ?std.Io, policy: LockPolicy) LockError!bool {
        if (bucket_index < 0 or bucket_index >= self.num_buckets.load(.monotonic)) return false;
        const slot_index = self.slotIndexFor(bucket_index);
        try self.slots[slot_index].lockSharedWithPolicy(io, policy);
        return true;
    }

    pub fn lockAllWithPolicy(self: *HashMutex, io: ?std.Io, policy: LockPolicy) LockError!void {
        var acquired: usize = 0;
        errdefer {
            var j: usize = acquired;
            while (j > 0) {
                j -= 1;
                self.slots[j].unlock();
            }
        }
        for (self.slots) |*s| {
            try s.lockWithPolicy(io, policy);
            acquired += 1;
        }
    }

    pub fn lockAllSharedWithPolicy(self: *HashMutex, io: ?std.Io, policy: LockPolicy) LockError!void {
        var acquired: usize = 0;
        errdefer {
            var j: usize = acquired;
            while (j > 0) {
                j -= 1;
                self.slots[j].unlockShared();
            }
        }
        for (self.slots) |*s| {
            try s.lockSharedWithPolicy(io, policy);
            acquired += 1;
        }
    }

    pub fn lockMultiWithPolicy(
        self: *HashMutex,
        data_list: []const []const u8,
        allocator: std.mem.Allocator,
        io: ?std.Io,
        policy: LockPolicy,
    ) (LockError || std.mem.Allocator.Error)![]i64 {
        const n = data_list.len;

        const bucket_indices = try allocator.alloc(i64, n);
        errdefer allocator.free(bucket_indices);
        if (n == 0) return bucket_indices;

        const slot_buf = try allocator.alloc(i64, n);
        defer allocator.free(slot_buf);

        // Acquire slot 0 as a guard while we compute bucket and slot indices.
        try self.slots[0].lockWithPolicy(io, policy);
        errdefer self.slots[0].unlock();

        const nb: u64 = @intCast(self.num_buckets.load(.monotonic));
        const num_slots_i64: i64 = @intCast(self.slots.len);

        for (data_list, 0..) |data, i| {
            const bucket_index: i64 = @intCast(self.hash_func(data, nb));
            bucket_indices[i] = bucket_index;
            slot_buf[i] = @mod(bucket_index, num_slots_i64);
        }

        std.sort.pdq(i64, slot_buf, {}, std.sort.asc(i64));
        const unique_slots = deduplicateSorted(i64, slot_buf);

        var has_zero = false;
        var acquired: usize = 0;
        errdefer {
            var j: usize = acquired;
            while (j > 0) {
                j -= 1;
                const s = unique_slots[j];
                if (s != 0) self.slots[@intCast(s)].unlock();
            }
        }
        for (unique_slots) |slot_index| {
            if (slot_index == 0) {
                has_zero = true;
            } else {
                try self.slots[@intCast(slot_index)].lockWithPolicy(io, policy);
            }
            acquired += 1;
        }

        if (!has_zero) self.slots[0].unlock();

        return bucket_indices;
    }

    pub fn lockMultiSharedWithPolicy(
        self: *HashMutex,
        data_list: []const []const u8,
        allocator: std.mem.Allocator,
        io: ?std.Io,
        policy: LockPolicy,
    ) (LockError || std.mem.Allocator.Error)![]i64 {
        const n = data_list.len;

        const bucket_indices = try allocator.alloc(i64, n);
        errdefer allocator.free(bucket_indices);
        if (n == 0) return bucket_indices;

        const slot_buf = try allocator.alloc(i64, n);
        defer allocator.free(slot_buf);

        try self.slots[0].lockSharedWithPolicy(io, policy);
        errdefer self.slots[0].unlockShared();

        const nb: u64 = @intCast(self.num_buckets.load(.monotonic));
        const num_slots_i64: i64 = @intCast(self.slots.len);

        for (data_list, 0..) |data, i| {
            const bucket_index: i64 = @intCast(self.hash_func(data, nb));
            bucket_indices[i] = bucket_index;
            slot_buf[i] = @mod(bucket_index, num_slots_i64);
        }

        std.sort.pdq(i64, slot_buf, {}, std.sort.asc(i64));
        const unique_slots = deduplicateSorted(i64, slot_buf);

        var has_zero = false;
        var acquired: usize = 0;
        errdefer {
            var j: usize = acquired;
            while (j > 0) {
                j -= 1;
                const s = unique_slots[j];
                if (s != 0) self.slots[@intCast(s)].unlockShared();
            }
        }
        for (unique_slots) |slot_index| {
            if (slot_index == 0) {
                has_zero = true;
            } else {
                try self.slots[@intCast(slot_index)].lockSharedWithPolicy(io, policy);
            }
            acquired += 1;
        }

        if (!has_zero) self.slots[0].unlockShared();

        return bucket_indices;
    }

    /// Unlock the slots for the given bucket indices (shared).
    ///
    /// `bucket_indices` must be the slice returned by `lockMultiShared`.
    /// Unlocks in reverse order of unique slot indices.
    pub fn unlockMultiShared(self: *HashMutex, bucket_indices: []const i64) void {
        const num_slots_i64: i64 = @intCast(self.slots.len);
        var seen: [512]bool = undefined;
        @memset(&seen, false);
        std.debug.assert(self.slots.len <= seen.len);
        for (bucket_indices) |bi| {
            seen[@intCast(@mod(bi, num_slots_i64))] = true;
        }
        var i: usize = self.slots.len;
        while (i > 0) {
            i -= 1;
            if (seen[i]) self.slots[i].unlockShared();
        }
    }
};

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

/// Return the deduplicated prefix of a sorted slice (in-place).
/// Equivalent to std::unique on a sorted range.
fn deduplicateSorted(comptime T: type, slice: []T) []T {
    if (slice.len == 0) return slice;
    var write: usize = 1;
    for (slice[1..]) |v| {
        if (v != slice[write - 1]) {
            slice[write] = v;
            write += 1;
        }
    }
    return slice[0..write];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "SpinSharedMutex: lock and unlock" {
    var mu: SpinSharedMutex = .{};
    mu.lock();
    try std.testing.expectEqual(WRITER_LOCK, mu.count.load(.monotonic));
    mu.unlock();
    try std.testing.expectEqual(@as(u32, 0), mu.count.load(.monotonic));
}

test "SpinSharedMutex: lockShared and unlockShared" {
    var mu: SpinSharedMutex = .{};
    mu.lockShared();
    mu.lockShared();
    try std.testing.expectEqual(@as(u32, 2), mu.count.load(.monotonic));
    mu.unlockShared();
    try std.testing.expectEqual(@as(u32, 1), mu.count.load(.monotonic));
    mu.unlockShared();
    try std.testing.expectEqual(@as(u32, 0), mu.count.load(.monotonic));
}

test "SpinSharedMutex: tryLock succeeds on unlocked, fails on locked" {
    var mu: SpinSharedMutex = .{};
    try std.testing.expect(mu.tryLock());
    try std.testing.expectEqual(WRITER_LOCK, mu.count.load(.monotonic));
    try std.testing.expect(!mu.tryLock());
    mu.unlock();
    try std.testing.expect(mu.tryLock());
    mu.unlock();
}

test "SpinSharedMutex: tryLockShared succeeds unless a writer holds the lock" {
    var mu: SpinSharedMutex = .{};
    try std.testing.expect(mu.tryLockShared());
    try std.testing.expect(mu.tryLockShared());
    try std.testing.expectEqual(@as(u32, 2), mu.count.load(.monotonic));
    try std.testing.expect(!mu.tryLock());
    mu.unlockShared();
    mu.unlockShared();
    mu.lock();
    try std.testing.expect(!mu.tryLockShared());
    // The failed attempt takes back its increment.
    try std.testing.expectEqual(WRITER_LOCK, mu.count.load(.monotonic));
    mu.unlock();
    try std.testing.expect(mu.tryLockShared());
    mu.unlockShared();
    try std.testing.expectEqual(@as(u32, 0), mu.count.load(.monotonic));
}

test "SpinSharedMutex: tryUpgrade and downgrade" {
    var mu: SpinSharedMutex = .{};
    // Acquire a shared lock first.
    mu.lockShared();
    try std.testing.expectEqual(@as(u32, 1), mu.count.load(.monotonic));
    // Upgrade to exclusive — should succeed because we are the only reader.
    try std.testing.expect(mu.tryUpgrade(false));
    try std.testing.expectEqual(WRITER_LOCK, mu.count.load(.monotonic));
    // Downgrade back to shared.
    mu.downgrade();
    try std.testing.expectEqual(@as(u32, 1), mu.count.load(.monotonic));
    mu.unlockShared();
    try std.testing.expectEqual(@as(u32, 0), mu.count.load(.monotonic));
}

test "SpinSharedMutex: tryUpgrade fails when multiple readers" {
    var mu: SpinSharedMutex = .{};
    mu.lockShared();
    mu.lockShared();
    try std.testing.expectEqual(@as(u32, 2), mu.count.load(.monotonic));
    // Cannot upgrade: count is 2, not 1.
    try std.testing.expect(!mu.tryUpgrade(false));
    mu.unlockShared();
    mu.unlockShared();
}

test "HashMutex: init and basic properties" {
    var hm = try HashMutex.init(16, 1000, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();
    try std.testing.expectEqual(@as(i32, 16), hm.getNumSlots());
    try std.testing.expectEqual(@as(i64, 1000), hm.getNumBuckets());
}

test "HashMutex: lockAll and unlockAll round-trip" {
    var hm = try HashMutex.init(8, 500, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();
    hm.lockAll();
    for (hm.slots) |s| {
        try std.testing.expectEqual(WRITER_LOCK, s.count.load(.monotonic));
    }
    hm.unlockAll();
    for (hm.slots) |s| {
        try std.testing.expectEqual(@as(u32, 0), s.count.load(.monotonic));
    }
}

// The HashMutex tests below probe every slot from the test's own thread:
// tryLock fails on a slot held in either mode, tryLockShared fails only on
// one held exclusively. Bucket indices are upstream PrimaryHash values
// (scratch/tq-small/slots.cc): with 1000 buckets "key0" -> 152, "key1" ->
// 390, "key2" -> 255, "key4" -> 406, "somekey" -> 83; with 2000 buckets
// "key4" -> 1406.

const SlotState = enum { free, shared, exclusive };

/// Reads each slot's state with tryLock/tryLockShared, undoing whatever the
/// probe acquires, and compares it with `want`.
fn expectSlotStates(hm: *HashMutex, want: []const SlotState) !void {
    try std.testing.expectEqual(want.len, hm.slots.len);
    var ok = true;
    for (hm.slots, want, 0..) |*s, w, i| {
        const got: SlotState = if (s.tryLock()) blk: {
            s.unlock();
            break :blk .free;
        } else if (s.tryLockShared()) blk: {
            s.unlockShared();
            break :blk .shared;
        } else .exclusive;
        if (got != w) {
            std.debug.print("slot {d}: want {s}, got {s}\n", .{ i, @tagName(w), @tagName(got) });
            ok = false;
        }
    }
    try std.testing.expect(ok);
}

/// Slot states with every slot free except those listed.
fn slotStates(comptime n: usize, held: []const usize, state: SlotState) [n]SlotState {
    var out: [n]SlotState = @splat(.free);
    for (held) |i| out[i] = state;
    return out;
}

test "HashMutex: getBucketIndex follows rehash" {
    var hm = try HashMutex.init(16, 1000, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();
    try std.testing.expectEqual(@as(i64, 83), hm.getBucketIndex("somekey"));
    try std.testing.expectEqual(@as(i64, 406), hm.getBucketIndex("key4"));
    hm.rehash(2000);
    try std.testing.expectEqual(@as(i64, 2000), hm.getNumBuckets());
    try std.testing.expectEqual(@as(i64, 1406), hm.getBucketIndex("key4"));
}

test "HashMutex: lockOne holds only the key's slot, exclusively" {
    var hm = try HashMutex.init(16, 1000, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();
    const bucket = hm.lockOne("somekey");
    try std.testing.expectEqual(@as(i64, 83), bucket);
    try expectSlotStates(&hm, &slotStates(16, &.{83 % 16}, .exclusive));
    hm.unlockOne(bucket);
    try expectSlotStates(&hm, &slotStates(16, &.{}, .free));
}

test "HashMutex: lockOneShared holds only the key's slot, shared" {
    var hm = try HashMutex.init(16, 1000, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();
    const bucket = hm.lockOneShared("somekey");
    try std.testing.expectEqual(@as(i64, 83), bucket);
    try expectSlotStates(&hm, &slotStates(16, &.{83 % 16}, .shared));
    hm.unlockOneShared(bucket);
    try expectSlotStates(&hm, &slotStates(16, &.{}, .free));
}

test "HashMutex: ByIndex locks check the bucket range" {
    var hm = try HashMutex.init(16, 1000, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();
    try std.testing.expect(!hm.lockOneByIndex(1000));
    try std.testing.expect(!hm.lockOneSharedByIndex(1000));
    try expectSlotStates(&hm, &slotStates(16, &.{}, .free));

    try std.testing.expect(hm.lockOneByIndex(999));
    try expectSlotStates(&hm, &slotStates(16, &.{999 % 16}, .exclusive));
    hm.unlockOne(999);
    try std.testing.expect(hm.lockOneSharedByIndex(999));
    try expectSlotStates(&hm, &slotStates(16, &.{999 % 16}, .shared));
    hm.unlockOneShared(999);
    try expectSlotStates(&hm, &slotStates(16, &.{}, .free));
}

/// Test double for HashMutex.hash_func: rehashes `rehash_target` to 2000
/// buckets during its first call, i.e. between lockOne's read of
/// num_buckets and its lock, then behaves as primaryHash.
const RehashDuringHash = struct {
    var rehash_target: ?*HashMutex = null;
    var calls: usize = 0;

    fn hash(data: []const u8, num_buckets: u64) u64 {
        calls += 1;
        if (calls == 1) rehash_target.?.rehash(2000);
        return hash_util.primaryHash(data, num_buckets);
    }
};

test "HashMutex: lockOne and lockOneShared retry after a concurrent rehash" {
    inline for (.{ false, true }) |shared| {
        var hm = try HashMutex.init(16, 1000, RehashDuringHash.hash, std.testing.allocator);
        defer hm.deinit();
        RehashDuringHash.rehash_target = &hm;
        RehashDuringHash.calls = 0;
        defer RehashDuringHash.rehash_target = null;

        // "key4": bucket 406 (slot 6) before the rehash, 1406 (slot 14) after.
        const bucket = if (shared) hm.lockOneShared("key4") else hm.lockOne("key4");
        try std.testing.expectEqual(@as(usize, 2), RehashDuringHash.calls);
        try std.testing.expectEqual(@as(i64, 1406), bucket);
        // The slot taken for the stale bucket was given back.
        try expectSlotStates(&hm, &slotStates(16, &.{14}, if (shared) .shared else .exclusive));
        if (shared) hm.unlockOneShared(bucket) else hm.unlockOne(bucket);
        try expectSlotStates(&hm, &slotStates(16, &.{}, .free));
    }
}

test "HashMutex: deduplicateSorted keeps one of each value" {
    var values = [_]i64{ 0, 2, 2, 3, 3, 3, 7 };
    try std.testing.expectEqualSlices(i64, &.{ 0, 2, 3, 7 }, deduplicateSorted(i64, &values));
    var single = [_]i64{5};
    try std.testing.expectEqualSlices(i64, &.{5}, deduplicateSorted(i64, &single));
}

test "HashMutex: lockMulti and lockMultiShared hold each key's slot once" {
    // 4 slots, 1000 buckets: "key1" -> slot 2, "key4" -> slot 2 (same slot
    // twice), "key2" -> slot 3, "key0" -> slot 0.
    const Case = struct { keys: []const []const u8, buckets: []const i64, slots: []const usize };
    const cases = [_]Case{
        // Slot 0 not among the keys: the slot-0 guard must be released.
        .{ .keys = &.{ "key1", "key4", "key2" }, .buckets = &.{ 390, 406, 255 }, .slots = &.{ 2, 3 } },
        // Slot 0 among the keys: the guard is kept as the key's lock.
        .{ .keys = &.{ "key0", "key1", "key4" }, .buckets = &.{ 152, 390, 406 }, .slots = &.{ 0, 2 } },
    };
    // Shared first: a lockMulti that locks a slot twice spins forever on
    // its own lock, while lockMultiShared fails the slot check instead.
    inline for (.{ true, false }) |shared| {
        for (cases) |c| {
            var hm = try HashMutex.init(4, 1000, hash_util.primaryHash, std.testing.allocator);
            defer hm.deinit();
            const buckets = if (shared)
                try hm.lockMultiShared(c.keys, std.testing.allocator)
            else
                try hm.lockMulti(c.keys, std.testing.allocator);
            defer std.testing.allocator.free(buckets);
            try std.testing.expectEqualSlices(i64, c.buckets, buckets);
            try expectSlotStates(&hm, &slotStates(4, c.slots, if (shared) .shared else .exclusive));
            if (shared) hm.unlockMultiShared(buckets) else hm.unlockMulti(buckets);
            try expectSlotStates(&hm, &slotStates(4, &.{}, .free));
        }
    }
}

test "LockPolicy: acquireRwLock and acquireRwLockShared cover blocking, try_once, and deadline" {
    const io = std.testing.io;
    var rw: std.Io.RwLock = .init;

    // Uncontended blocking / try_once / deadline all succeed.
    try acquireRwLock(&rw, io, .blocking);
    rw.unlock(io);
    try acquireRwLock(&rw, io, .try_once);
    try std.testing.expectError(error.WouldBlock, acquireRwLock(&rw, io, .try_once));
    try std.testing.expectError(error.WouldBlock, acquireRwLockShared(&rw, io, .try_once));
    try std.testing.expectError(error.TimedOut, acquireRwLock(&rw, io, LockPolicy.fromTimeoutNs(io, 2_000_000)));
    try std.testing.expectError(error.TimedOut, acquireRwLockShared(&rw, io, LockPolicy.fromTimeoutNs(io, 2_000_000)));
    rw.unlock(io);

    // Shared lock allows concurrent shared, rejects exclusive.
    try acquireRwLockShared(&rw, io, .try_once);
    try acquireRwLockShared(&rw, io, .try_once);
    try std.testing.expectError(error.WouldBlock, acquireRwLock(&rw, io, .try_once));
    rw.unlockShared(io);
    rw.unlockShared(io);

    // Contended deadline succeeds when holder releases before deadline.
    rw.lockUncancelable(io);
    const Releaser = struct {
        rw: *std.Io.RwLock,
        io: std.Io,
        fn run(ctx: *@This()) void {
            ctx.io.sleep(std.Io.Duration.fromMilliseconds(15), .awake) catch {};
            ctx.rw.unlock(ctx.io);
        }
    };
    var ctx = Releaser{ .rw = &rw, .io = io };
    const t = try std.Thread.spawn(.{}, Releaser.run, .{&ctx});
    defer t.join();
    try acquireRwLock(&rw, io, LockPolicy.fromTimeoutNs(io, 500_000_000));
    rw.unlock(io);

    try std.testing.expectEqual(lib_common.Code.INFEASIBLE_ERROR, lockErrorToStatus(error.WouldBlock).code);
    try std.testing.expectEqual(lib_common.Code.INFEASIBLE_ERROR, lockErrorToStatus(error.TimedOut).code);
}

test "LockPolicy: HashMutex lockOne/lockOneShared handle contention and rehash timeout" {
    const io = std.testing.io;
    var hm = try HashMutex.init(16, 1000, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();

    // "somekey" -> bucket 83 -> slot 3.
    const b = try hm.lockOneWithPolicy("somekey", io, .try_once);
    try std.testing.expectEqual(@as(i64, 83), b);
    try std.testing.expectError(error.WouldBlock, hm.lockOneWithPolicy("somekey", io, .try_once));
    try std.testing.expectError(error.WouldBlock, hm.lockOneSharedWithPolicy("somekey", io, .try_once));
    try std.testing.expectError(
        error.TimedOut,
        hm.lockOneWithPolicy("somekey", io, LockPolicy.fromTimeoutNs(io, 2_000_000)),
    );
    hm.unlockOne(b);
    try expectSlotStates(&hm, &slotStates(16, &.{}, .free));

    // Shared allows concurrent shared, rejects exclusive.
    const bs = try hm.lockOneSharedWithPolicy("somekey", io, .try_once);
    const bs2 = try hm.lockOneSharedWithPolicy("somekey", io, .try_once);
    try std.testing.expectEqual(bs, bs2);
    try std.testing.expectError(error.WouldBlock, hm.lockOneWithPolicy("somekey", io, .try_once));
    hm.unlockOneShared(bs);
    hm.unlockOneShared(bs2);
    try expectSlotStates(&hm, &slotStates(16, &.{}, .free));

    // Rehash-retry branch honors .try_once (WouldBlock) and expired .deadline_ns (TimedOut).
    {
        var hm2 = try HashMutex.init(16, 1000, RehashDuringHash.hash, std.testing.allocator);
        defer hm2.deinit();
        RehashDuringHash.rehash_target = &hm2;
        RehashDuringHash.calls = 0;
        defer RehashDuringHash.rehash_target = null;

        try std.testing.expectError(error.WouldBlock, hm2.lockOneWithPolicy("key4", io, .try_once));
        try expectSlotStates(&hm2, &slotStates(16, &.{}, .free));

        hm2.rehash(1000);
        RehashDuringHash.calls = 0;
        const past_deadline: i96 = std.Io.Clock.awake.now(io).nanoseconds - 1;
        try std.testing.expectError(error.TimedOut, hm2.lockOneSharedWithPolicy("key4", io, .{ .deadline_ns = past_deadline }));
        try expectSlotStates(&hm2, &slotStates(16, &.{}, .free));

        hm2.rehash(1000);
        RehashDuringHash.calls = 0;
        try std.testing.expectError(error.TimedOut, hm2.lockOneWithPolicy("key4", null, .{ .deadline_ns = past_deadline }));
        try expectSlotStates(&hm2, &slotStates(16, &.{}, .free));
    }
}

test "LockPolicy: HashMutex lockAll and lockAllShared roll back earlier slots on contention" {
    const io = std.testing.io;
    var hm = try HashMutex.init(8, 500, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();

    // Hold slot 5 exclusively; lockAllWithPolicy acquires 0..4 then fails on 5 and must roll back 0..4.
    hm.slots[5].lock();
    try std.testing.expectError(error.WouldBlock, hm.lockAllWithPolicy(io, .try_once));
    try expectSlotStates(&hm, &slotStates(8, &.{5}, .exclusive));

    try std.testing.expectError(error.TimedOut, hm.lockAllSharedWithPolicy(io, LockPolicy.fromTimeoutNs(io, 2_000_000)));
    try expectSlotStates(&hm, &slotStates(8, &.{5}, .exclusive));
    hm.slots[5].unlock();
    try expectSlotStates(&hm, &slotStates(8, &.{}, .free));

    // Uncontended lockAllWithPolicy / lockAllSharedWithPolicy succeed.
    try hm.lockAllWithPolicy(io, .try_once);
    try expectSlotStates(&hm, &slotStates(8, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, .exclusive));
    hm.unlockAll();
    try expectSlotStates(&hm, &slotStates(8, &.{}, .free));
}

test "LockPolicy: HashMutex lockMulti and lockMultiShared roll back slot 0 guard and partial slots" {
    const io = std.testing.io;
    // 4 slots, 1000 buckets: "key1" -> slot 2, "key2" -> slot 3, "key0" -> slot 0.
    var hm = try HashMutex.init(4, 1000, hash_util.primaryHash, std.testing.allocator);
    defer hm.deinit();

    // Case 1: slot 3 held; lockMulti("key1", "key2") takes slot 0 guard + slot 2, fails on slot 3,
    // and must release BOTH slot 2 and slot 0 guard (and free allocations).
    hm.slots[3].lock();
    try std.testing.expectError(
        error.WouldBlock,
        hm.lockMultiWithPolicy(&.{ "key1", "key2" }, std.testing.allocator, io, .try_once),
    );
    try expectSlotStates(&hm, &slotStates(4, &.{3}, .exclusive));

    try std.testing.expectError(
        error.TimedOut,
        hm.lockMultiSharedWithPolicy(&.{ "key1", "key2" }, std.testing.allocator, io, LockPolicy.fromTimeoutNs(io, 2_000_000)),
    );
    try expectSlotStates(&hm, &slotStates(4, &.{3}, .exclusive));
    hm.slots[3].unlock();

    // Case 2: slot 0 guard itself is held.
    hm.slots[0].lock();
    try std.testing.expectError(
        error.WouldBlock,
        hm.lockMultiWithPolicy(&.{ "key1", "key2" }, std.testing.allocator, io, .try_once),
    );
    try expectSlotStates(&hm, &slotStates(4, &.{0}, .exclusive));
    hm.slots[0].unlock();
    try expectSlotStates(&hm, &slotStates(4, &.{}, .free));
}
