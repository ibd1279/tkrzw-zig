/// TreeDBM — file-backed B+ tree database.
///
/// Physical storage is delegated to an embedded HashDBM whose records hold
/// serialized tree nodes (key = 6-byte big-endian node ID, value = node body).
/// Tree structural metadata lives in the HashDBM's 64-byte opaque_metadata field.
const std = @import("std");
const lib_common = @import("lib_common.zig");
const varint = @import("varint.zig");
const thread_util = @import("thread_util.zig");
const str_util = @import("str_util.zig");
const time_util = @import("time_util.zig");
const dbm = @import("dbm.zig");
const file_mod = @import("file.zig");
const dbm_hash = @import("dbm_hash.zig");

const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayListUnmanaged;
const AutoHashMap = std.AutoHashMapUnmanaged;
const Status = lib_common.Status;
const Code = lib_common.Code;
const KeyComparator = lib_common.KeyComparator;
const RecordAction = dbm.RecordAction;
const UpdateLogger = dbm.UpdateLogger;
const File = file_mod.File;
const OpenOptions = file_mod.OpenOptions;
const HashDBM = dbm_hash.HashDBM;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

/// Width in bytes of serialized node IDs.
const PAGE_ID_WIDTH: usize = 6;

/// First valid leaf node ID.
const LEAF_NODE_ID_BASE: i64 = 1;

/// First valid inner node ID (upper quarter of 48-bit space).
const INNER_NODE_ID_BASE: i64 = (@as(i64, 1) << (8 * PAGE_ID_WIDTH - 2)) * 3; // 211106232532992

/// Number of cache/lock slots.
const NUM_PAGE_SLOTS: usize = 64;

/// Stack buffer size for serializing nodes before writing to HashDBM.
const WRITE_BUFFER_SIZE: usize = 16384;

/// Maximum depth of the B+ tree during traversal.
const TREE_LEVEL_MAX: usize = 32;

/// Stack buffer size for iterator key storage.
const ITER_BUFFER_SIZE: usize = 128;

/// Inverse frequency of cache-adjustment calls inside processImpl.
const ADJUST_CACHES_INV_FREQ: u32 = 4;

/// Fraction of cached pages allocated to inner nodes.
const INNER_PAGE_CACHE_RATIO: f64 = 0.25;

// Opaque metadata field offsets (within HashDBM's 64-byte opaque_metadata).
const META_MAGIC: []const u8 = "TDB";
const META_OFFSET_NUM_RECORDS: usize = 4;
const META_OFFSET_EFF_DATA_SIZE: usize = 10;
const META_OFFSET_ROOT_ID: usize = 16;
const META_OFFSET_FIRST_ID: usize = 22;
const META_OFFSET_LAST_ID: usize = 28;
const META_OFFSET_NUM_LEAF_NODES: usize = 34;
const META_OFFSET_NUM_INNER_NODES: usize = 40;
const META_OFFSET_MAX_PAGE_SIZE: usize = 46;
const META_OFFSET_MAX_BRANCHES: usize = 49;
const META_OFFSET_TREE_LEVEL: usize = 52;
const META_OFFSET_KEY_COMPARATOR: usize = 53;
const META_OFFSET_OPAQUE: usize = 54;

/// Number of user-visible opaque bytes at the end of tree metadata.
pub const OPAQUE_METADATA_SIZE: usize = 10;

// Public tuning-parameter defaults — match C++ TreeDBM static constexpr values.
pub const DEFAULT_OFFSET_WIDTH: i32 = 4;
pub const DEFAULT_ALIGN_POW: i32 = 10;
pub const DEFAULT_NUM_BUCKETS: i64 = 131101;
pub const DEFAULT_FBP_CAPACITY: i32 = 2048;
pub const DEFAULT_MAX_PAGE_SIZE: i32 = 8130;
pub const DEFAULT_MAX_BRANCHES: i32 = 256;
pub const DEFAULT_MAX_CACHED_PAGES: i32 = 10000;

// ---------------------------------------------------------------------------
// Key-comparator type codes (stored in metadata byte 53).
// ---------------------------------------------------------------------------
const KC_LEXICAL: u8 = 1;
const KC_LEXICAL_CASE: u8 = 2;
const KC_DECIMAL: u8 = 3;
const KC_HEXADECIMAL: u8 = 4;
const KC_REAL_NUMBER: u8 = 5;
const KC_SIGNED_BIG_ENDIAN: u8 = 6;
const KC_FLOAT_BIG_ENDIAN: u8 = 7;
const KC_PAIR_LEXICAL: u8 = 101;
const KC_PAIR_LEXICAL_CASE: u8 = 102;
const KC_PAIR_DECIMAL: u8 = 103;
const KC_PAIR_HEXADECIMAL: u8 = 104;
const KC_PAIR_REAL_NUMBER: u8 = 105;
const KC_PAIR_SIGNED_BIG_ENDIAN: u8 = 106;
const KC_PAIR_FLOAT_BIG_ENDIAN: u8 = 107;
const KC_CUSTOM: u8 = 255;

// ---------------------------------------------------------------------------
// Helper: big-endian fixed-width integer read/write
// ---------------------------------------------------------------------------

/// Write `value` into `buf[0..width]` as a big-endian unsigned integer.
/// Negative values are stored as their two's-complement bit pattern.
fn writeFixNum(buf: []u8, value: i64, width: usize) void {
    var v: u64 = @bitCast(value);
    var i: usize = width;
    while (i > 0) {
        i -= 1;
        buf[i] = @intCast(v & 0xFF);
        v >>= 8;
    }
}

/// Read a big-endian unsigned integer from `buf[0..width]` and return as i64.
fn readFixNum(buf: []const u8, width: usize) i64 {
    var v: u64 = 0;
    for (buf[0..width]) |byte| {
        v = (v << 8) | byte;
    }
    return @bitCast(v);
}

// ---------------------------------------------------------------------------
// PageUpdateMode
// ---------------------------------------------------------------------------

pub const PageUpdateMode = enum(i32) {
    /// Use the HashDBM's default update mode.
    default = 0,
    /// Never update on-disk pages immediately (deferred to flush).
    none = 1,
    /// Always write pages through to the HashDBM immediately.
    write = 2,
};

// ---------------------------------------------------------------------------
// TuningParameters
// ---------------------------------------------------------------------------

/// Tuning parameters for TreeDBM. Mirrors C++ TreeDBM::TuningParameters which
/// inherits from HashDBM::TuningParameters. The HashDBM-derived fields control
/// the underlying hash-file storage layer; the remaining fields control the B+ tree.
pub const TuningParameters = struct {
    // --- HashDBM base fields (passed to the underlying HashDBM.openAdvanced) ---
    update_mode: HashDBM.UpdateMode = .default,
    record_crc_mode: HashDBM.RecordCRCMode = .default,
    record_comp_mode: HashDBM.RecordCompressionMode = .default,
    offset_width: i32 = -1,
    align_pow: i32 = -1,
    num_buckets: i64 = -1,
    restore_mode: i32 = 0,
    fbp_capacity: i32 = -1,
    min_read_size: i32 = -1,
    cache_buckets: i32 = -1,
    cipher_key: []const u8 = "",
    // --- TreeDBM-specific fields ---
    /// Maximum serialized byte size of a leaf node's records section (-1 = default/unchanged).
    max_page_size: i32 = -1,
    /// Maximum number of child links in an inner node (-1 = default/unchanged).
    max_branches: i32 = -1,
    /// Maximum total number of pages cached in memory (-1 = default/unchanged).
    max_cached_pages: i32 = -1,
    /// Page update strategy.
    page_update_mode: PageUpdateMode = .default,
    /// Key comparator function (null = use existing/default lexicographic).
    key_comparator: ?KeyComparator = null,
};

// ---------------------------------------------------------------------------
// TreeRecord — a single leaf record
// ---------------------------------------------------------------------------

const TreeRecord = struct {
    key: []u8,
    value: []u8,

    fn create(key: []const u8, value: []const u8, alloc: Allocator) !*TreeRecord {
        const self = try alloc.create(TreeRecord);
        errdefer alloc.destroy(self);
        self.key = try alloc.dupe(u8, key);
        errdefer alloc.free(self.key);
        self.value = try alloc.dupe(u8, value);
        return self;
    }

    fn deinit(self: *TreeRecord, alloc: Allocator) void {
        alloc.free(self.key);
        alloc.free(self.value);
        alloc.destroy(self);
    }

    fn modifyValue(self: *TreeRecord, new_value: []const u8, alloc: Allocator) !void {
        // Allocate the replacement BEFORE freeing self.value so OOM or an aliasing
        // new_value slice never leaves self.value dangling.
        const duped = try alloc.dupe(u8, new_value);
        alloc.free(self.value);
        self.value = duped;
    }

    fn getSerializedSize(self: *const TreeRecord) usize {
        return varint.sizeVarNum(self.key.len) + self.key.len +
            varint.sizeVarNum(self.value.len) + self.value.len;
    }
};

// ---------------------------------------------------------------------------
// TreeLink — a separator key + child pointer in an inner node
// ---------------------------------------------------------------------------

const TreeLink = struct {
    key: []u8,
    child: i64,

    fn create(key: []const u8, child: i64, alloc: Allocator) !*TreeLink {
        const self = try alloc.create(TreeLink);
        errdefer alloc.destroy(self);
        self.key = try alloc.dupe(u8, key);
        self.child = child;
        return self;
    }

    fn deinit(self: *TreeLink, alloc: Allocator) void {
        alloc.free(self.key);
        alloc.destroy(self);
    }

    fn getSerializedSize(self: *const TreeLink) usize {
        return varint.sizeVarNum(self.key.len) + self.key.len + PAGE_ID_WIDTH;
    }
};

// ---------------------------------------------------------------------------
// SimpleCache(T) — per-slot LRU cache
// ---------------------------------------------------------------------------

fn SimpleCache(comptime T: type) type {
    return struct {
        const Self = @This();

        map: AutoHashMap(i64, *T),
        /// LRU order: index 0 = least recently used.
        lru: ArrayList(i64),
        capacity: usize,

        fn init(capacity: usize) Self {
            return .{
                .map = .{},
                .lru = .empty,
                .capacity = capacity,
            };
        }

        fn deinit(self: *Self, alloc: Allocator) void {
            self.map.deinit(alloc);
            self.lru.deinit(alloc);
        }

        fn get(self: *Self, id: i64, promote: bool) ?*T {
            if (self.map.get(id) == null) return null;
            if (promote) {
                // Move to end (MRU position).
                for (self.lru.items, 0..) |lid, i| {
                    if (lid == id) {
                        _ = self.lru.orderedRemove(i);
                        self.lru.appendAssumeCapacity(id);
                        break;
                    }
                }
            }
            return self.map.get(id);
        }

        /// Insert node into cache. Caller guarantees `id` is not already present.
        /// Atomic: on OutOfMemory neither the map nor the LRU list holds `id`.
        fn add(self: *Self, id: i64, node: *T, alloc: Allocator) !void {
            try self.lru.ensureUnusedCapacity(alloc, 1);
            try self.map.put(alloc, id, node);
            self.lru.appendAssumeCapacity(id);
        }

        fn remove(self: *Self, alloc: Allocator, id: i64) ?*T {
            const node = self.map.fetchRemove(id) orelse return null;
            for (self.lru.items, 0..) |lid, i| {
                if (lid == id) {
                    _ = self.lru.orderedRemove(i);
                    break;
                }
            }
            _ = alloc;
            return node.value;
        }

        /// Remove and return the least-recently-used node without freeing it.
        fn removeLRU(self: *Self, alloc: Allocator) ?*T {
            if (self.lru.items.len == 0) return null;
            const id = self.lru.orderedRemove(0);
            const entry = self.map.fetchRemove(id) orelse return null;
            _ = alloc;
            return entry.value;
        }

        /// Over capacity, not counting `kept` pages that a trim has put back
        /// because they are still referenced. Strictly greater, as C++
        /// LRUCache::IsSaturated.
        fn isSaturated(self: *const Self, kept: usize) bool {
            return self.map.count() -| kept > self.capacity;
        }

        fn count(self: *const Self) usize {
            return self.map.count();
        }
    };
}

// ---------------------------------------------------------------------------
// TreeLeafNode
// ---------------------------------------------------------------------------

const TreeLeafNode = struct {
    id: i64,
    prev_id: i64,
    next_id: i64,
    /// Sorted records; owned by this node.
    records: ArrayList(*TreeRecord),
    /// Serialized byte size of the records portion (excludes 12-byte header).
    page_size: i32,
    dirty: bool,
    on_disk: bool,
    ref_count: std.atomic.Value(i32),
    mutex: std.Io.RwLock = .init,
    allocator: Allocator,

    fn deinit(self: *TreeLeafNode) void {
        for (self.records.items) |rec| rec.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// TreeInnerNode
// ---------------------------------------------------------------------------

const TreeInnerNode = struct {
    id: i64,
    /// ID of the leftmost child (not covered by any link key).
    heir_id: i64,
    /// Sorted separator links; owned by this node.
    links: ArrayList(*TreeLink),
    dirty: bool,
    on_disk: bool,
    ref_count: std.atomic.Value(i32),
    allocator: Allocator,

    fn deinit(self: *TreeInnerNode) void {
        for (self.links.items) |lnk| lnk.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// Slot structures
// ---------------------------------------------------------------------------

const LeafSlot = struct {
    cache: SimpleCache(TreeLeafNode),
    mutex: std.Io.RwLock = .init,
};

const InnerSlot = struct {
    cache: SimpleCache(TreeInnerNode),
    mutex: std.Io.RwLock = .init,
};

// ---------------------------------------------------------------------------
// TreeDBMIteratorImpl — forward declaration (referenced by TreeDBMImpl)
// ---------------------------------------------------------------------------

const TreeDBMIteratorImpl = struct {
    dbm_impl: ?*TreeDBMImpl,
    /// Short-key stack buffer.
    key_buf: [ITER_BUFFER_SIZE]u8,
    /// Heap buffer for keys longer than ITER_BUFFER_SIZE (owned).
    key_heap: ?[]u8,
    key_size: usize,
    leaf_id: i64,
    allocator: Allocator,

    fn keySlice(self: *const TreeDBMIteratorImpl) ?[]const u8 {
        if (self.leaf_id == 0) return null;
        if (self.key_heap) |h| return h[0..self.key_size];
        return self.key_buf[0..self.key_size];
    }

    fn setPosition(self: *TreeDBMIteratorImpl, leaf_id: i64, key: []const u8) !void {
        // Allocate first so a failure leaves the old position intact.
        if (key.len > ITER_BUFFER_SIZE and (self.key_heap == null or self.key_heap.?.len < key.len)) {
            const buf = try self.allocator.alloc(u8, key.len);
            if (self.key_heap) |h| self.allocator.free(h);
            self.key_heap = buf;
        }
        self.leaf_id = leaf_id;
        self.key_size = key.len;
        if (key.len <= ITER_BUFFER_SIZE) {
            if (self.key_heap) |h| {
                self.allocator.free(h);
                self.key_heap = null;
            }
            @memcpy(self.key_buf[0..key.len], key);
        } else {
            @memcpy(self.key_heap.?[0..key.len], key);
        }
    }

    fn clearPosition(self: *TreeDBMIteratorImpl) void {
        self.leaf_id = 0;
        self.key_size = 0;
        if (self.key_heap) |h| {
            self.allocator.free(h);
            self.key_heap = null;
        }
    }

    fn deinit(self: *TreeDBMIteratorImpl) void {
        if (self.key_heap) |h| self.allocator.free(h);
        self.allocator.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// TreeDBMImpl
// ---------------------------------------------------------------------------

/// Leaves waiting to be divided or merged, each with a key of that leaf to
/// trace down to it. Guarded by its own spin lock: a writer inserts under the
/// shared database lock, so several threads can insert at once. C++
/// TreeDBMImpl::reorg_ids_ is an AtomicSet for the same reason.
const ReorgQueue = struct {
    mutex: std.atomic.Mutex = .unlocked,
    map: AutoHashMap(i64, ArrayList(u8)) = .{},

    const Entry = struct { id: i64, key: ArrayList(u8) };

    fn lock(self: *ReorgQueue) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlock(self: *ReorgQueue) void {
        self.mutex.unlock();
    }

    fn deinit(self: *ReorgQueue, allocator: Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(allocator);
        self.map.deinit(allocator);
    }

    fn count(self: *ReorgQueue) usize {
        self.lock();
        defer self.unlock();
        return self.map.count();
    }

    /// Adds the leaf, unless it is queued already.
    fn insert(self: *ReorgQueue, allocator: Allocator, leaf_id: i64, first_key: []const u8) !void {
        var key_copy = ArrayList(u8).empty;
        errdefer key_copy.deinit(allocator);
        try key_copy.appendSlice(allocator, first_key);
        self.lock();
        defer self.unlock();
        if (self.map.contains(leaf_id)) {
            key_copy.deinit(allocator);
            return;
        }
        beforeReorgQueueInsert(self);
        try self.map.put(allocator, leaf_id, key_copy);
    }

    /// Removes and returns the queued leaf with the lowest ID, matching
    /// upstream AtomicSet<std::pair<int64_t, std::string>> ascending order (#34).
    /// The caller owns entry.key.
    fn popFirst(self: *ReorgQueue) ?Entry {
        self.lock();
        defer self.unlock();
        var it = self.map.iterator();
        const first = it.next() orelse return null;
        var min_id = first.key_ptr.*;
        while (it.next()) |entry| {
            if (entry.key_ptr.* < min_id) min_id = entry.key_ptr.*;
        }
        return .{ .id = min_id, .key = self.map.fetchRemove(min_id).?.value };
    }

    fn clear(self: *ReorgQueue, allocator: Allocator) void {
        self.lock();
        defer self.unlock();
        var it = self.map.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(allocator);
        self.map.clearRetainingCapacity();
    }
};

/// Test hook, null outside tests. divideNodes and mergeNodes release an inner
/// page and go on using it, which is safe only while the exclusive lock keeps
/// every page eviction out. Called with that lock held, right after such a
/// release, so a test can park the reorganising thread there.
pub var reorg_release_hook: ?*const fn (impl: *TreeDBMImpl) void = null;

fn afterInnerReleaseInReorg(self: *TreeDBMImpl) void {
    if (@import("builtin").is_test) {
        if (reorg_release_hook) |hook| hook(self);
    }
}

/// Test hook, null outside tests. Iterator moves call it with each leaf right
/// before they read that leaf's records, so a test can check which locks are
/// held at that point.
var leaf_read_hook: ?*const fn (leaf: *TreeLeafNode) void = null;

fn beforeLeafRead(leaf: *TreeLeafNode) void {
    if (@import("builtin").is_test) {
        if (leaf_read_hook) |hook| hook(leaf);
    }
}

/// Test hook, null outside tests. ReorgQueue.insert calls it right before it
/// adds a leaf to the queue, so a test can check that the queue's own lock is
/// held there.
var reorg_insert_hook: ?*const fn (queue: *ReorgQueue) void = null;

fn beforeReorgQueueInsert(queue: *ReorgQueue) void {
    if (@import("builtin").is_test) {
        if (reorg_insert_hook) |hook| hook(queue);
    }
}

/// Test hook, null outside tests. releaseInnerNode calls it with every id it
/// is given, so a test can check that only page ids are released.
var inner_release_hook: ?*const fn (impl: *TreeDBMImpl, id: i64) void = null;

/// Test hook, null outside tests. mergeNodes calls it after it merges an
/// underfull inner page into a sibling under the same parent, with whether
/// the sibling was the next one, so a test can check which merges ran.
var inner_merge_hook: ?*const fn (with_next: bool) void = null;

fn afterInnerMerge(with_next: bool) void {
    if (@import("builtin").is_test) {
        if (inner_merge_hook) |hook| hook(with_next);
    }
}

/// Test hook, null outside tests. flushLeafCacheOne and flushInnerCacheOne
/// call it on entry, with whether the slot is a leaf slot, so a test can check
/// that every flush runs under the exclusive database lock.
var cache_flush_hook: ?*const fn (impl: *TreeDBMImpl, leaf: bool) void = null;

fn beforeCacheFlush(self: *TreeDBMImpl, leaf: bool) void {
    if (@import("builtin").is_test) {
        if (cache_flush_hook) |hook| hook(self, leaf);
    }
}

const TreeDBMImpl = struct {
    allocator: Allocator,
    hash_dbm: *HashDBM,
    open: bool,
    writable: bool,
    healthy: bool,
    auto_restored: bool,
    path: ArrayList(u8),
    num_records: std.atomic.Value(i64),
    eff_data_size: std.atomic.Value(i64),
    root_id: i64,
    first_id: i64,
    last_id: i64,
    num_leaf_nodes: i64,
    num_inner_nodes: i64,
    tree_level: i32,
    max_page_size: i32,
    max_branches: i32,
    max_cached_pages: i32,
    page_update_mode: PageUpdateMode,
    key_comparator: KeyComparator,
    update_logger: ?*UpdateLogger,
    mini_opaque: ArrayList(u8),
    /// Leaf IDs queued for divide/merge; value = first key snapshot.
    reorg_ids: ReorgQueue,
    iterators: ArrayList(*TreeDBMIteratorImpl),
    leaf_slots: [NUM_PAGE_SLOTS]LeafSlot,
    inner_slots: [NUM_PAGE_SLOTS]InnerSlot,
    proc_clock: std.atomic.Value(u32),
    mutex: std.Io.RwLock = .init,
    lock_timeout_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),

    fn lockPolicy(self: *const TreeDBMImpl, io: std.Io) thread_util.LockPolicy {
        return thread_util.LockPolicy.fromTimeoutNs(io, self.lock_timeout_ns.load(.monotonic));
    }

    fn leafSlotIndex(id: i64) usize {
        return @intCast(@mod(id, NUM_PAGE_SLOTS));
    }

    fn innerSlotIndex(id: i64) usize {
        return @intCast(@mod(id - INNER_NODE_ID_BASE, NUM_PAGE_SLOTS));
    }

    fn serializeLeafNode(self: *TreeDBMImpl, node: *const TreeLeafNode, buf: *ArrayList(u8)) !void {
        buf.clearRetainingCapacity();
        var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
        writeFixNum(&id_buf, node.prev_id, PAGE_ID_WIDTH);
        try buf.appendSlice(self.allocator, &id_buf);
        writeFixNum(&id_buf, node.next_id, PAGE_ID_WIDTH);
        try buf.appendSlice(self.allocator, &id_buf);
        for (node.records.items) |rec| {
            var vbuf: [16]u8 = undefined;
            const kl = varint.writeVarNum(&vbuf, rec.key.len);
            try buf.appendSlice(self.allocator, vbuf[0..kl]);
            try buf.appendSlice(self.allocator, rec.key);
            const vl = varint.writeVarNum(&vbuf, rec.value.len);
            try buf.appendSlice(self.allocator, vbuf[0..vl]);
            try buf.appendSlice(self.allocator, rec.value);
        }
    }

    fn deserializeLeafNode(self: *TreeDBMImpl, id: i64, data: []const u8) PageLoadError!*TreeLeafNode {
        if (data.len < PAGE_ID_WIDTH * 2) return PageLoadError.BrokenData;
        const node = try self.allocator.create(TreeLeafNode);
        node.* = .{
            .id = id,
            .prev_id = 0,
            .next_id = 0,
            .records = .empty,
            .page_size = 0,
            .dirty = false,
            .on_disk = true,
            .ref_count = std.atomic.Value(i32).init(0),
            .mutex = .init,
            .allocator = self.allocator,
        };
        errdefer node.deinit();
        node.prev_id = readFixNum(data[0..PAGE_ID_WIDTH], PAGE_ID_WIDTH);
        node.next_id = readFixNum(data[PAGE_ID_WIDTH .. PAGE_ID_WIDTH * 2], PAGE_ID_WIDTH);
        var pos: usize = PAGE_ID_WIDTH * 2;
        var page_size: i32 = 0;
        while (pos < data.len) {
            var key_len: u64 = 0;
            const kl_bytes = varint.readVarNum(data[pos..], &key_len);
            if (kl_bytes == 0) return PageLoadError.BrokenData;
            pos += kl_bytes;
            if (key_len > data.len - pos) return PageLoadError.BrokenData;
            const klen: usize = @intCast(key_len);
            const key = data[pos .. pos + klen];
            pos += klen;
            var val_len: u64 = 0;
            const vl_bytes = varint.readVarNum(data[pos..], &val_len);
            if (vl_bytes == 0) return PageLoadError.BrokenData;
            pos += vl_bytes;
            if (val_len > data.len - pos) return PageLoadError.BrokenData;
            const vlen: usize = @intCast(val_len);
            const val = data[pos .. pos + vlen];
            pos += vlen;
            const rec = try TreeRecord.create(key, val, self.allocator);
            errdefer rec.deinit(self.allocator);
            try node.records.append(self.allocator, rec);
            page_size += @intCast(varint.sizeVarNum(key_len) + klen + varint.sizeVarNum(val_len) + vlen);
        }
        node.page_size = page_size;
        return node;
    }

    fn serializeInnerNode(self: *TreeDBMImpl, node: *const TreeInnerNode, buf: *ArrayList(u8)) !void {
        buf.clearRetainingCapacity();
        var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
        writeFixNum(&id_buf, node.heir_id, PAGE_ID_WIDTH);
        try buf.appendSlice(self.allocator, &id_buf);
        for (node.links.items) |lnk| {
            var vbuf: [16]u8 = undefined;
            const kl = varint.writeVarNum(&vbuf, lnk.key.len);
            try buf.appendSlice(self.allocator, vbuf[0..kl]);
            try buf.appendSlice(self.allocator, lnk.key);
            writeFixNum(&id_buf, lnk.child, PAGE_ID_WIDTH);
            try buf.appendSlice(self.allocator, &id_buf);
        }
    }

    fn deserializeInnerNode(self: *TreeDBMImpl, id: i64, data: []const u8) PageLoadError!*TreeInnerNode {
        if (data.len < PAGE_ID_WIDTH) return PageLoadError.BrokenData;
        const node = try self.allocator.create(TreeInnerNode);
        node.* = .{
            .id = id,
            .heir_id = 0,
            .links = .empty,
            .dirty = false,
            .on_disk = true,
            .ref_count = std.atomic.Value(i32).init(0),
            .allocator = self.allocator,
        };
        errdefer node.deinit();
        node.heir_id = readFixNum(data[0..PAGE_ID_WIDTH], PAGE_ID_WIDTH);
        var pos: usize = PAGE_ID_WIDTH;
        while (pos < data.len) {
            var key_len: u64 = 0;
            const kl_bytes = varint.readVarNum(data[pos..], &key_len);
            if (kl_bytes == 0) return PageLoadError.BrokenData;
            pos += kl_bytes;
            const remaining = data.len - pos;
            if (remaining < PAGE_ID_WIDTH or key_len > remaining - PAGE_ID_WIDTH) {
                return PageLoadError.BrokenData;
            }
            const klen: usize = @intCast(key_len);
            const key = data[pos .. pos + klen];
            pos += klen;
            const child = readFixNum(data[pos .. pos + PAGE_ID_WIDTH], PAGE_ID_WIDTH);
            pos += PAGE_ID_WIDTH;
            const lnk = try TreeLink.create(key, child, self.allocator);
            errdefer lnk.deinit(self.allocator);
            try node.links.append(self.allocator, lnk);
        }
        return node;
    }

    fn keyComparatorCode(kc: KeyComparator) u8 {
        if (kc == lib_common.lexicalKeyComparator) return KC_LEXICAL;
        if (kc == lib_common.lexicalCaseKeyComparator) return KC_LEXICAL_CASE;
        if (kc == lib_common.decimalKeyComparator) return KC_DECIMAL;
        if (kc == lib_common.hexadecimalKeyComparator) return KC_HEXADECIMAL;
        if (kc == lib_common.realNumberKeyComparator) return KC_REAL_NUMBER;
        if (kc == lib_common.signedBigEndianKeyComparator) return KC_SIGNED_BIG_ENDIAN;
        if (kc == lib_common.floatBigEndianKeyComparator) return KC_FLOAT_BIG_ENDIAN;
        return KC_CUSTOM;
    }

    fn keyComparatorFromCode(code: u8) ?KeyComparator {
        return switch (code) {
            KC_LEXICAL => lib_common.lexicalKeyComparator,
            KC_LEXICAL_CASE => lib_common.lexicalCaseKeyComparator,
            KC_DECIMAL => lib_common.decimalKeyComparator,
            KC_HEXADECIMAL => lib_common.hexadecimalKeyComparator,
            KC_REAL_NUMBER => lib_common.realNumberKeyComparator,
            KC_SIGNED_BIG_ENDIAN => lib_common.signedBigEndianKeyComparator,
            KC_FLOAT_BIG_ENDIAN => lib_common.floatBigEndianKeyComparator,
            else => null,
        };
    }

    fn saveMetadata(self: *TreeDBMImpl) Status {
        var meta: [64]u8 = @splat(0);
        @memcpy(meta[0..3], META_MAGIC);
        meta[3] = 0;
        writeFixNum(meta[META_OFFSET_NUM_RECORDS..], self.num_records.load(.acquire), 6);
        writeFixNum(meta[META_OFFSET_EFF_DATA_SIZE..], self.eff_data_size.load(.acquire), 6);
        writeFixNum(meta[META_OFFSET_ROOT_ID..], self.root_id, 6);
        writeFixNum(meta[META_OFFSET_FIRST_ID..], self.first_id, 6);
        writeFixNum(meta[META_OFFSET_LAST_ID..], self.last_id, 6);
        writeFixNum(meta[META_OFFSET_NUM_LEAF_NODES..], self.num_leaf_nodes, 6);
        writeFixNum(meta[META_OFFSET_NUM_INNER_NODES..], self.num_inner_nodes, 6);
        writeFixNum(meta[META_OFFSET_MAX_PAGE_SIZE..], self.max_page_size, 3);
        writeFixNum(meta[META_OFFSET_MAX_BRANCHES..], self.max_branches, 3);
        // On-disk convention (official tkrzw): the tree level is the total
        // height including the leaf level, and must be >= 1 — the official
        // reader rejects 0 as "invalid tree level". Internally, tree_level
        // counts inner-node layers above the leaves (0 = root-is-leaf), so
        // translate +1 on the way out.
        meta[META_OFFSET_TREE_LEVEL] = @intCast(@max(1, self.tree_level + 1));
        meta[META_OFFSET_KEY_COMPARATOR] = keyComparatorCode(self.key_comparator);
        const opaque_src = self.mini_opaque.items;
        const copy_len = @min(opaque_src.len, OPAQUE_METADATA_SIZE);
        @memcpy(meta[META_OFFSET_OPAQUE .. META_OFFSET_OPAQUE + copy_len], opaque_src[0..copy_len]);
        return self.hash_dbm.setOpaqueMetadata(&meta);
    }

    fn loadMetadata(self: *TreeDBMImpl) Status {
        const meta = self.hash_dbm.getOpaqueMetadata();
        if (meta.len < META_OFFSET_OPAQUE or !std.mem.eql(u8, meta[0..3], META_MAGIC)) {
            return Status.init(.BROKEN_DATA_ERROR);
        }
        self.num_records.store(readFixNum(meta[META_OFFSET_NUM_RECORDS..], 6), .release);
        self.eff_data_size.store(readFixNum(meta[META_OFFSET_EFF_DATA_SIZE..], 6), .release);
        self.root_id = readFixNum(meta[META_OFFSET_ROOT_ID..], 6);
        self.first_id = readFixNum(meta[META_OFFSET_FIRST_ID..], 6);
        self.last_id = readFixNum(meta[META_OFFSET_LAST_ID..], 6);
        self.num_leaf_nodes = readFixNum(meta[META_OFFSET_NUM_LEAF_NODES..], 6);
        self.num_inner_nodes = readFixNum(meta[META_OFFSET_NUM_INNER_NODES..], 6);
        self.max_page_size = @intCast(readFixNum(meta[META_OFFSET_MAX_PAGE_SIZE..], 3));
        self.max_branches = @intCast(readFixNum(meta[META_OFFSET_MAX_BRANCHES..], 3));
        // Inverse of the +1 translation in saveMetadata: the on-disk level
        // includes the leaf level, the internal one does not.
        const on_disk_level = meta[META_OFFSET_TREE_LEVEL];
        self.tree_level = if (on_disk_level > 1) @as(i32, on_disk_level) - 1 else 0;
        const kc_code = meta[META_OFFSET_KEY_COMPARATOR];
        if (kc_code != KC_CUSTOM) {
            if (keyComparatorFromCode(kc_code)) |kc| self.key_comparator = kc;
        }
        const opaque_len = @min(meta.len - META_OFFSET_OPAQUE, OPAQUE_METADATA_SIZE);
        self.mini_opaque.clearRetainingCapacity();
        self.mini_opaque.appendSlice(self.allocator, meta[META_OFFSET_OPAQUE .. META_OFFSET_OPAQUE + opaque_len]) catch {
            return Status.init(.SYSTEM_ERROR);
        };
        if (self.root_id < LEAF_NODE_ID_BASE or
            self.first_id < LEAF_NODE_ID_BASE or
            self.last_id < LEAF_NODE_ID_BASE or
            self.max_page_size < 1 or
            self.max_branches < 2)
        {
            return Status.init(.BROKEN_DATA_ERROR);
        }
        return Status.init(.SUCCESS);
    }

    fn initializePageCache(self: *TreeDBMImpl) void {
        const max_cached: usize = @intCast(@max(self.max_cached_pages, 1));
        const inner_cap: usize = @max(1, @as(usize, @trunc(@as(f64, @floatFromInt(max_cached)) * INNER_PAGE_CACHE_RATIO)));
        const leaf_cap = @max(@as(usize, 1), max_cached - inner_cap);
        const leaf_per_slot = @max(@as(usize, 1), leaf_cap / NUM_PAGE_SLOTS);
        const inner_per_slot = @max(@as(usize, 1), inner_cap / NUM_PAGE_SLOTS);
        // Replacing a slot's cache frees the old one and any page left in it,
        // as C++ InitializePageCache's unique_ptr reset: on a reopen of this
        // instance the old map/LRU storage would otherwise leak. Runs under
        // the exclusive database lock with no page referenced.
        for (&self.leaf_slots) |*slot| {
            while (slot.cache.removeLRU(self.allocator)) |node| node.deinit();
            slot.cache.deinit(self.allocator);
            slot.cache = SimpleCache(TreeLeafNode).init(leaf_per_slot);
            slot.mutex = .init;
        }
        for (&self.inner_slots) |*slot| {
            while (slot.cache.removeLRU(self.allocator)) |node| node.deinit();
            slot.cache.deinit(self.allocator);
            slot.cache = SimpleCache(TreeInnerNode).init(inner_per_slot);
            slot.mutex = .init;
        }
    }

    fn newLeafNode(self: *TreeDBMImpl, id: i64) !*TreeLeafNode {
        const node = try self.allocator.create(TreeLeafNode);
        node.* = .{
            .id = id,
            .prev_id = 0,
            .next_id = 0,
            .records = .empty,
            .page_size = 0,
            .dirty = true,
            .on_disk = false,
            .ref_count = std.atomic.Value(i32).init(0),
            .mutex = .init,
            .allocator = self.allocator,
        };
        return node;
    }

    fn newInnerNode(self: *TreeDBMImpl, id: i64) !*TreeInnerNode {
        const node = try self.allocator.create(TreeInnerNode);
        node.* = .{
            .id = id,
            .heir_id = 0,
            .links = .empty,
            .dirty = true,
            .on_disk = false,
            .ref_count = std.atomic.Value(i32).init(0),
            .allocator = self.allocator,
        };
        return node;
    }

    const PageLoadError = error{
        OutOfMemory,
        BrokenData,
        SystemError,
    };

    fn pageLoadErrorToStatus(err: PageLoadError) Status {
        return switch (err) {
            error.BrokenData => Status.init(.BROKEN_DATA_ERROR),
            error.SystemError, error.OutOfMemory => Status.init(.SYSTEM_ERROR),
        };
    }

    fn loadLeafNode(self: *TreeDBMImpl, io: std.Io, id: i64, promote: bool) PageLoadError!*TreeLeafNode {
        const slot_idx = leafSlotIndex(id);
        const slot = &self.leaf_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        if (slot.cache.get(id, promote)) |node| {
            _ = node.ref_count.fetchAdd(1, .acq_rel);
            slot.mutex.unlock(io);
            return node;
        }
        // Cache miss — load from HashDBM while holding the slot lock to avoid races.
        var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
        writeFixNum(&id_buf, id, PAGE_ID_WIDTH);
        var loaded_data = ArrayList(u8).empty;
        defer loaded_data.deinit(self.allocator);
        const get_st = self.hash_dbm.get(io, &id_buf, &loaded_data);
        if (!get_st.isOk()) {
            slot.mutex.unlock(io);
            return switch (get_st.code) {
                .NOT_FOUND_ERROR, .BROKEN_DATA_ERROR => PageLoadError.BrokenData,
                else => PageLoadError.SystemError,
            };
        }
        const node = self.deserializeLeafNode(id, loaded_data.items) catch |err| {
            slot.mutex.unlock(io);
            return err;
        };
        _ = node.ref_count.fetchAdd(1, .acq_rel);
        slot.cache.add(id, node, self.allocator) catch {
            node.deinit();
            slot.mutex.unlock(io);
            return PageLoadError.OutOfMemory;
        };
        slot.mutex.unlock(io);
        return node;
    }

    fn releaseLeafNode(self: *TreeDBMImpl, io: std.Io, id: i64) void {
        const slot_idx = leafSlotIndex(id);
        const slot = &self.leaf_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        if (slot.cache.get(id, false)) |node| {
            _ = node.ref_count.fetchSub(1, .acq_rel);
        }
    }

    fn saveLeafNodeImpl(self: *TreeDBMImpl, io: std.Io, node: *TreeLeafNode) Status {
        var buf = ArrayList(u8).empty;
        defer buf.deinit(self.allocator);
        self.serializeLeafNode(node, &buf) catch return Status.init(.SYSTEM_ERROR);
        var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
        writeFixNum(&id_buf, node.id, PAGE_ID_WIDTH);
        const st = self.hash_dbm.set(io, &id_buf, buf.items, true, null);
        if (st.isOk()) {
            node.dirty = false;
            node.on_disk = true;
        }
        return st;
    }

    fn removeLeafNode(self: *TreeDBMImpl, io: std.Io, node: *TreeLeafNode) Status {
        const id = node.id;
        const slot_idx = leafSlotIndex(id);
        const slot = &self.leaf_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        _ = slot.cache.remove(self.allocator, id);
        if (node.on_disk) {
            var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
            writeFixNum(&id_buf, id, PAGE_ID_WIDTH);
            const st = self.hash_dbm.remove(io, &id_buf);
            node.deinit();
            return st;
        }
        node.deinit();
        return Status.init(.SUCCESS);
    }

    /// Writes every dirty leaf page of one slot and evicts the slot, as C++
    /// TreeDBMImpl::FlushLeafCacheOne. A page that is still referenced is
    /// written and kept; with `empty` (close) the reference is also reported
    /// as an error. A page whose write fails stays cached so its data is not
    /// lost (C++ drops it). Every page is visited once: a kept page goes back
    /// to the MRU end, behind the pages not yet visited.
    ///
    /// The caller holds self.mutex exclusively. That is what makes writing a
    /// referenced page safe and what keeps reorganizeTree, which uses pages
    /// after releasing them, from running concurrently.
    fn flushLeafCacheOne(self: *TreeDBMImpl, io: std.Io, empty: bool, slot_idx: usize) Status {
        beforeCacheFlush(self, true);
        const slot = &self.leaf_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        var st = Status.init(.SUCCESS);
        var remaining = slot.cache.count();
        while (remaining > 0) : (remaining -= 1) {
            const node = slot.cache.removeLRU(self.allocator) orelse break;
            var keep = node.ref_count.load(.acquire) > 0;
            if (keep and empty) st.mergeFrom(Status.initMsg(.UNKNOWN_ERROR, "unexpected reference"));
            if (node.dirty) {
                const save_st = self.saveLeafNodeImpl(io, node);
                if (!save_st.isOk()) {
                    st.mergeFrom(save_st);
                    keep = true;
                }
            }
            if (keep) {
                slot.cache.add(node.id, node, self.allocator) catch st.mergeFrom(Status.init(.SYSTEM_ERROR));
            } else {
                node.deinit();
            }
        }
        return st;
    }

    fn flushLeafCacheAll(self: *TreeDBMImpl, io: std.Io, empty: bool) Status {
        var st = Status.init(.SUCCESS);
        for (0..NUM_PAGE_SLOTS) |i| {
            st.mergeFrom(self.flushLeafCacheOne(io, empty, i));
        }
        return st;
    }

    /// Memory-pressure eviction of one leaf slot, as the leaf half of C++
    /// TreeDBMImpl::AdjustCaches: while the slot is over capacity, write the
    /// least recently used page if dirty and evict it; a referenced page is
    /// put back unwritten. The caller holds self.mutex, at least shared.
    fn trimLeafCacheOne(self: *TreeDBMImpl, io: std.Io, slot_idx: usize) Status {
        const slot = &self.leaf_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        var kept: usize = 0;
        var remaining = slot.cache.count();
        while (remaining > 0 and slot.cache.isSaturated(kept)) : (remaining -= 1) {
            const node = slot.cache.removeLRU(self.allocator) orelse break;
            if (node.ref_count.load(.acquire) > 0) {
                slot.cache.add(node.id, node, self.allocator) catch return Status.init(.SYSTEM_ERROR);
                kept += 1;
                continue;
            }
            if (node.dirty) {
                const save_st = self.saveLeafNodeImpl(io, node);
                if (!save_st.isOk()) {
                    slot.cache.add(node.id, node, self.allocator) catch {};
                    return save_st;
                }
            }
            node.deinit();
        }
        return Status.init(.SUCCESS);
    }

    fn discardLeafCache(self: *TreeDBMImpl, io: std.Io) void {
        for (&self.leaf_slots) |*slot| {
            slot.mutex.lockUncancelable(io);
            defer slot.mutex.unlock(io);
            while (slot.cache.removeLRU(self.allocator)) |node| node.deinit();
        }
    }

    fn loadInnerNode(self: *TreeDBMImpl, io: std.Io, id: i64, promote: bool) PageLoadError!*TreeInnerNode {
        const slot_idx = innerSlotIndex(id);
        const slot = &self.inner_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        if (slot.cache.get(id, promote)) |node| {
            _ = node.ref_count.fetchAdd(1, .acq_rel);
            slot.mutex.unlock(io);
            return node;
        }
        var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
        writeFixNum(&id_buf, id, PAGE_ID_WIDTH);
        var loaded_data = ArrayList(u8).empty;
        defer loaded_data.deinit(self.allocator);
        const get_st = self.hash_dbm.get(io, &id_buf, &loaded_data);
        if (!get_st.isOk()) {
            slot.mutex.unlock(io);
            return switch (get_st.code) {
                .NOT_FOUND_ERROR, .BROKEN_DATA_ERROR => PageLoadError.BrokenData,
                else => PageLoadError.SystemError,
            };
        }
        const node = self.deserializeInnerNode(id, loaded_data.items) catch |err| {
            slot.mutex.unlock(io);
            return err;
        };
        _ = node.ref_count.fetchAdd(1, .acq_rel);
        slot.cache.add(id, node, self.allocator) catch {
            node.deinit();
            slot.mutex.unlock(io);
            return PageLoadError.OutOfMemory;
        };
        slot.mutex.unlock(io);
        return node;
    }

    fn releaseInnerNode(self: *TreeDBMImpl, io: std.Io, id: i64) void {
        if (@import("builtin").is_test) {
            if (inner_release_hook) |hook| hook(self, id);
        }
        const slot_idx = innerSlotIndex(id);
        const slot = &self.inner_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        if (slot.cache.get(id, false)) |node| {
            _ = node.ref_count.fetchSub(1, .acq_rel);
        }
    }

    fn saveInnerNode(self: *TreeDBMImpl, io: std.Io, node: *TreeInnerNode) Status {
        var buf = ArrayList(u8).empty;
        defer buf.deinit(self.allocator);
        self.serializeInnerNode(node, &buf) catch return Status.init(.SYSTEM_ERROR);
        var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
        writeFixNum(&id_buf, node.id, PAGE_ID_WIDTH);
        const st = self.hash_dbm.set(io, &id_buf, buf.items, true, null);
        if (st.isOk()) {
            node.dirty = false;
            node.on_disk = true;
        }
        return st;
    }

    fn removeInnerNode(self: *TreeDBMImpl, io: std.Io, node: *TreeInnerNode) Status {
        const id = node.id;
        const slot_idx = innerSlotIndex(id);
        const slot = &self.inner_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        _ = slot.cache.remove(self.allocator, id);
        if (node.on_disk) {
            var id_buf: [PAGE_ID_WIDTH]u8 = undefined;
            writeFixNum(&id_buf, id, PAGE_ID_WIDTH);
            const st = self.hash_dbm.remove(io, &id_buf);
            node.deinit();
            return st;
        }
        node.deinit();
        return Status.init(.SUCCESS);
    }

    /// Inner-page counterpart of flushLeafCacheOne (C++ FlushInnerCacheOne).
    fn flushInnerCacheOne(self: *TreeDBMImpl, io: std.Io, empty: bool, slot_idx: usize) Status {
        beforeCacheFlush(self, false);
        const slot = &self.inner_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        var st = Status.init(.SUCCESS);
        var remaining = slot.cache.count();
        while (remaining > 0) : (remaining -= 1) {
            const node = slot.cache.removeLRU(self.allocator) orelse break;
            var keep = node.ref_count.load(.acquire) > 0;
            if (keep and empty) st.mergeFrom(Status.initMsg(.UNKNOWN_ERROR, "unexpected reference"));
            if (node.dirty) {
                const save_st = self.saveInnerNode(io, node);
                if (!save_st.isOk()) {
                    st.mergeFrom(save_st);
                    keep = true;
                }
            }
            if (keep) {
                slot.cache.add(node.id, node, self.allocator) catch st.mergeFrom(Status.init(.SYSTEM_ERROR));
            } else {
                node.deinit();
            }
        }
        return st;
    }

    fn flushInnerCacheAll(self: *TreeDBMImpl, io: std.Io, empty: bool) Status {
        var st = Status.init(.SUCCESS);
        for (0..NUM_PAGE_SLOTS) |i| {
            st.mergeFrom(self.flushInnerCacheOne(io, empty, i));
        }
        return st;
    }

    /// Inner-page counterpart of trimLeafCacheOne.
    fn trimInnerCacheOne(self: *TreeDBMImpl, io: std.Io, slot_idx: usize) Status {
        const slot = &self.inner_slots[slot_idx];
        slot.mutex.lockUncancelable(io);
        defer slot.mutex.unlock(io);
        var kept: usize = 0;
        var remaining = slot.cache.count();
        while (remaining > 0 and slot.cache.isSaturated(kept)) : (remaining -= 1) {
            const node = slot.cache.removeLRU(self.allocator) orelse break;
            if (node.ref_count.load(.acquire) > 0) {
                slot.cache.add(node.id, node, self.allocator) catch return Status.init(.SYSTEM_ERROR);
                kept += 1;
                continue;
            }
            if (node.dirty) {
                const save_st = self.saveInnerNode(io, node);
                if (!save_st.isOk()) {
                    slot.cache.add(node.id, node, self.allocator) catch {};
                    return save_st;
                }
            }
            node.deinit();
        }
        return Status.init(.SUCCESS);
    }

    fn discardInnerCache(self: *TreeDBMImpl, io: std.Io) void {
        for (&self.inner_slots) |*slot| {
            slot.mutex.lockUncancelable(io);
            defer slot.mutex.unlock(io);
            while (slot.cache.removeLRU(self.allocator)) |node| node.deinit();
        }
    }

    // -----------------------------------------------------------------------
    // Tree search
    // -----------------------------------------------------------------------

    /// Walk inner nodes from root to leaf; returns a loaded+retained leaf node.
    fn searchTree(self: *TreeDBMImpl, io: std.Io, key: []const u8) !*TreeLeafNode {
        var node_id = self.root_id;
        while (node_id >= INNER_NODE_ID_BASE) {
            const inner = try self.loadInnerNode(io, node_id, true);
            var child = inner.heir_id;
            for (inner.links.items) |lnk| {
                if (self.key_comparator(key, lnk.key) == .lt) break;
                child = lnk.child;
            }
            const next_id = child;
            self.releaseInnerNode(io, node_id);
            node_id = next_id;
        }
        return self.loadLeafNode(io, node_id, true);
    }

    /// Like searchTree but records each inner node ID into hist[]. The key must
    /// lead to `expected_leaf_id`: on a consistent tree it always does, and a
    /// mismatch means the tree is already damaged, so the caller must not add
    /// links to the parent it reached. As C++ TreeDBMImpl::TraceTree, which
    /// returns BROKEN_DATA_ERROR "inconsistent path to a leaf node".
    fn traceTree(
        self: *TreeDBMImpl,
        io: std.Io,
        key: []const u8,
        leaf_id_out: *i64,
        hist: []i64,
        hist_len: *usize,
        expected_leaf_id: i64,
    ) !void {
        var node_id = self.root_id;
        var depth: usize = 0;
        while (node_id >= INNER_NODE_ID_BASE) {
            if (depth < hist.len) {
                hist[depth] = node_id;
                depth += 1;
            }
            const inner = try self.loadInnerNode(io, node_id, true);
            var child = inner.heir_id;
            for (inner.links.items) |lnk| {
                if (self.key_comparator(key, lnk.key) == .lt) break;
                child = lnk.child;
            }
            const next_id = child;
            self.releaseInnerNode(io, node_id);
            node_id = next_id;
        }
        leaf_id_out.* = node_id;
        hist_len.* = depth;
        if (node_id != expected_leaf_id) return error.BrokenData;
    }

    // -----------------------------------------------------------------------
    // Binary search helpers
    // -----------------------------------------------------------------------

    /// Index of first record whose key >= key (lower bound).
    fn lowerBoundRecords(self: *TreeDBMImpl, records: []*TreeRecord, key: []const u8) usize {
        var lo: usize = 0;
        var hi: usize = records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.key_comparator(records[mid].key, key) == .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    /// Index of first link whose key > key (upper bound).
    fn upperBoundLinks(self: *TreeDBMImpl, links: []*TreeLink, key: []const u8) usize {
        var lo: usize = 0;
        var hi: usize = links.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.key_comparator(key, links[mid].key) != .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    // -----------------------------------------------------------------------
    // Reorg queue
    // -----------------------------------------------------------------------

    /// Called with the database lock held, shared or exclusive.
    fn queueReorg(self: *TreeDBMImpl, leaf_id: i64, first_key: []const u8) void {
        self.reorg_ids.insert(self.allocator, leaf_id, first_key) catch {};
    }

    fn checkLeafNodeToDivide(self: *TreeDBMImpl, node: *const TreeLeafNode) bool {
        return node.page_size > self.max_page_size and node.records.items.len > 1;
    }

    /// As C++ CheckLeafNodeToMerge: any underfull leaf but the root, the
    /// first leaf and an empty leaf included.
    fn checkLeafNodeToMerge(self: *TreeDBMImpl, node: *const TreeLeafNode) bool {
        return node.id != self.root_id and
            node.page_size < @divTrunc(self.max_page_size, 2);
    }

    // -----------------------------------------------------------------------
    // Inner node structural helpers
    // -----------------------------------------------------------------------

    fn addLinkToInnerNode(self: *TreeDBMImpl, inner: *TreeInnerNode, key: []const u8, child: i64) !void {
        const pos = self.upperBoundLinks(inner.links.items, key);
        const lnk = try TreeLink.create(key, child, self.allocator);
        inner.links.insert(self.allocator, pos, lnk) catch {
            lnk.deinit(self.allocator);
            return error.OutOfMemory;
        };
        inner.dirty = true;
    }

    /// Remove the link whose child == child_id from the inner node.
    fn joinPrevLinkInInnerNode(_: *TreeDBMImpl, inner: *TreeInnerNode, child_id: i64) void {
        for (inner.links.items, 0..) |lnk, i| {
            if (lnk.child == child_id) {
                lnk.deinit(inner.allocator);
                _ = inner.links.orderedRemove(i);
                inner.dirty = true;
                return;
            }
        }
    }

    /// Absorb the next sibling link into this child's coverage.
    fn joinNextLinkInInnerNode(_: *TreeDBMImpl, inner: *TreeInnerNode, child_id: i64, next_id: i64) void {
        if (inner.heir_id == child_id) {
            inner.heir_id = next_id;
            if (inner.links.items.len > 0) {
                inner.links.items[0].deinit(inner.allocator);
                _ = inner.links.orderedRemove(0);
            }
            inner.dirty = true;
            return;
        }
        for (inner.links.items, 0..) |lnk, i| {
            if (lnk.child == child_id) {
                lnk.child = next_id;
                if (i + 1 < inner.links.items.len) {
                    inner.links.items[i + 1].deinit(inner.allocator);
                    _ = inner.links.orderedRemove(i + 1);
                }
                inner.dirty = true;
                return;
            }
        }
    }

    // -----------------------------------------------------------------------
    // Divide / merge
    // -----------------------------------------------------------------------

    fn divideNodes(self: *TreeDBMImpl, io: std.Io, leaf: *TreeLeafNode, node_key: []const u8) !Status {
        const mid = leaf.records.items.len / 2;

        // Allocate the sibling ID from the ever-increasing num_leaf_nodes counter
        // (same as C++: id = num_leaf_nodes_++ + LEAF_NODE_ID_BASE).
        const sibling_id = self.num_leaf_nodes + LEAF_NODE_ID_BASE;
        self.num_leaf_nodes += 1;
        const sibling = try self.newLeafNode(sibling_id);

        // Separator = first key of the upper half.
        const sep_key = try self.allocator.dupe(u8, leaf.records.items[mid].key);
        defer self.allocator.free(sep_key);

        // Move upper half of records into sibling.
        var sib_page_size: i32 = 0;
        for (leaf.records.items[mid..]) |rec| {
            sib_page_size += @intCast(rec.getSerializedSize());
            sibling.records.append(self.allocator, rec) catch {
                sibling.deinit();
                self.num_leaf_nodes -= 1;
                return Status.init(.SYSTEM_ERROR);
            };
        }
        sibling.page_size = sib_page_size;
        leaf.records.items.len = mid;
        var leaf_page: i32 = 0;
        for (leaf.records.items) |r| leaf_page += @intCast(r.getSerializedSize());
        leaf.page_size = leaf_page;

        sibling.prev_id = leaf.id;
        sibling.next_id = leaf.next_id;
        sibling.dirty = true;
        leaf.next_id = sibling_id;
        leaf.dirty = true;

        if (sibling.next_id == 0) {
            self.last_id = sibling_id;
        } else {
            if (self.loadLeafNode(io, sibling.next_id, false)) |next_leaf| {
                next_leaf.prev_id = sibling_id;
                next_leaf.dirty = true;
                self.releaseLeafNode(io, next_leaf.id);
            } else |_| {}
        }

        // Insert sibling into leaf cache.
        {
            const slot_idx = leafSlotIndex(sibling_id);
            const slot = &self.leaf_slots[slot_idx];
            slot.mutex.lockUncancelable(io);
            defer slot.mutex.unlock(io);
            slot.cache.add(sibling_id, sibling, self.allocator) catch return Status.init(.SYSTEM_ERROR);
        }

        // Propagate separator up through inner node history.
        var hist: [TREE_LEVEL_MAX]i64 = undefined;
        var hist_len: usize = 0;
        var leaf_id_found: i64 = 0;
        try self.traceTree(io, node_key, &leaf_id_found, &hist, &hist_len, leaf.id);

        var child_id = sibling_id;
        var heir_id = leaf.id; // left child when growing a new root; updated on inner overflow
        var prop_key = try self.allocator.dupe(u8, sep_key);
        defer self.allocator.free(prop_key);

        var level = hist_len;
        while (true) {
            if (level == 0) {
                // Grow a new root (id = num_inner_nodes + BASE, same as C++ constructor).
                const new_root_id = INNER_NODE_ID_BASE + self.num_inner_nodes;
                const new_root = try self.newInnerNode(new_root_id);
                new_root.heir_id = heir_id;
                // TreeLink.create dups the key, so prop_key is still ours to free.
                const lnk = TreeLink.create(prop_key, child_id, self.allocator) catch {
                    new_root.deinit();
                    return Status.init(.SYSTEM_ERROR);
                };
                new_root.links.append(self.allocator, lnk) catch {
                    lnk.deinit(self.allocator);
                    new_root.deinit();
                    return Status.init(.SYSTEM_ERROR);
                };
                new_root.dirty = true;
                self.root_id = new_root_id;
                self.tree_level += 1;
                self.num_inner_nodes += 1;
                const inner_slot_idx = innerSlotIndex(new_root_id);
                const inner_slot = &self.inner_slots[inner_slot_idx];
                inner_slot.mutex.lockUncancelable(io);
                defer inner_slot.mutex.unlock(io);
                inner_slot.cache.add(new_root_id, new_root, self.allocator) catch {
                    new_root.deinit();
                    return Status.init(.SYSTEM_ERROR);
                };
                break;
            }
            level -= 1;
            const parent_id = hist[level];
            const parent = try self.loadInnerNode(io, parent_id, false);
            // addLinkToInnerNode dups the key; prop_key is still ours.
            try self.addLinkToInnerNode(parent, prop_key, child_id);
            self.releaseInnerNode(io, parent_id);
            afterInnerReleaseInReorg(self);

            if (parent.links.items.len <= @as(usize, @intCast(self.max_branches))) break;

            // Inner overflow — split this inner node too.
            const inner_mid = parent.links.items.len / 2;
            const new_inner_id = INNER_NODE_ID_BASE + self.num_inner_nodes;
            self.num_inner_nodes += 1;
            const new_inner = try self.newInnerNode(new_inner_id);
            const pushed_lnk = parent.links.items[inner_mid];
            new_inner.heir_id = pushed_lnk.child;

            // The pushed separator becomes the new prop_key; free the old one first.
            self.allocator.free(prop_key);
            prop_key = try self.allocator.dupe(u8, pushed_lnk.key);
            pushed_lnk.deinit(self.allocator);
            _ = parent.links.orderedRemove(inner_mid);

            // Move links above split point into new_inner.
            for (parent.links.items[inner_mid..]) |lnk| {
                new_inner.links.append(self.allocator, lnk) catch {
                    new_inner.deinit();
                    return Status.init(.SYSTEM_ERROR);
                };
            }
            parent.links.items.len = inner_mid;
            parent.dirty = true;
            new_inner.dirty = true;

            const new_inner_slot_idx = innerSlotIndex(new_inner_id);
            const new_inner_slot = &self.inner_slots[new_inner_slot_idx];
            new_inner_slot.mutex.lockUncancelable(io);
            defer new_inner_slot.mutex.unlock(io);
            new_inner_slot.cache.add(new_inner_id, new_inner, self.allocator) catch {
                new_inner.deinit();
                return Status.init(.SYSTEM_ERROR);
            };
            heir_id = parent_id;
            child_id = new_inner_id;
        }

        // Relocate iterators whose saved key is in the upper half.
        for (self.iterators.items) |it| {
            if (it.leaf_id == leaf.id) {
                if (it.keySlice()) |ik| {
                    if (self.key_comparator(ik, sep_key) != .lt) {
                        it.leaf_id = sibling_id;
                    }
                }
            }
        }

        if (self.page_update_mode == .write) {
            var st = self.saveLeafNodeImpl(io, leaf);
            st.mergeFrom(self.saveLeafNodeImpl(io, sibling));
            return st;
        }
        return Status.init(.SUCCESS);
    }

    fn mergeNodes(self: *TreeDBMImpl, io: std.Io, leaf: *TreeLeafNode, node_key: []const u8) !Status {
        if (leaf.id == self.root_id) return Status.init(.SUCCESS);

        var hist: [TREE_LEVEL_MAX]i64 = undefined;
        var hist_len: usize = 0;
        var leaf_id_found: i64 = 0;
        try self.traceTree(io, node_key, &leaf_id_found, &hist, &hist_len, leaf.id);
        if (hist_len == 0) return Status.init(.SUCCESS);

        // The merge partner is a sibling under the same parent inner node, as in
        // C++ TreeDBMImpl::MergeNodes. The leaf chain is not a substitute: the
        // chain predecessor of a parent's heir (leftmost child) belongs to
        // another parent once tree_level >= 2, and merging into it leaves this
        // parent's heir_id naming the removed page.
        var prev_id: i64 = 0;
        var next_id: i64 = 0;
        {
            const parent_id = hist[hist_len - 1];
            const parent = self.loadInnerNode(io, parent_id, false) catch |err| return pageLoadErrorToStatus(err);
            defer self.releaseInnerNode(io, parent_id);
            if (parent.heir_id == leaf.id) {
                if (parent.links.items.len > 0) next_id = parent.links.items[0].child;
            } else {
                for (parent.links.items, 0..) |lnk, i| {
                    if (lnk.child != leaf.id) continue;
                    prev_id = if (i == 0) parent.heir_id else parent.links.items[i - 1].child;
                    if (i + 1 < parent.links.items.len) next_id = parent.links.items[i + 1].child;
                    break;
                }
            }
        }
        if (prev_id == 0 and next_id == 0) return Status.init(.SUCCESS);

        var prev_sib: ?*TreeLeafNode = null;
        if (prev_id != 0) {
            prev_sib = self.loadLeafNode(io, prev_id, false) catch |err| return pageLoadErrorToStatus(err);
        }
        defer if (prev_sib != null) self.releaseLeafNode(io, prev_id);
        var next_sib: ?*TreeLeafNode = null;
        if (next_id != 0) {
            next_sib = self.loadLeafNode(io, next_id, false) catch |err| return pageLoadErrorToStatus(err);
        }
        defer if (next_sib != null) self.releaseLeafNode(io, next_id);

        // Like C++, merge into the smaller neighbour, the previous one on a tie.
        const merge_with_prev = prev_sib != null and
            (next_sib == null or prev_sib.?.page_size <= next_sib.?.page_size);
        const sibling_id = if (merge_with_prev) prev_id else next_id;
        const sibling = if (merge_with_prev) prev_sib.? else next_sib.?;

        if (merge_with_prev) {
            // Append this leaf's records onto sibling (which precedes it).
            for (leaf.records.items) |rec| {
                sibling.page_size += @intCast(rec.getSerializedSize());
                sibling.records.append(self.allocator, rec) catch return Status.init(.SYSTEM_ERROR);
            }
            leaf.records.items.len = 0;
            sibling.next_id = leaf.next_id;
            sibling.dirty = true;
            if (leaf.next_id != 0) {
                if (self.loadLeafNode(io, leaf.next_id, false)) |next_leaf| {
                    next_leaf.prev_id = sibling_id;
                    next_leaf.dirty = true;
                    self.releaseLeafNode(io, next_leaf.id);
                } else |_| {}
            }
            if (self.last_id == leaf.id) self.last_id = sibling_id;
        } else {
            // Prepend sibling's records before this leaf's (sibling is next).
            var combined = ArrayList(*TreeRecord).empty;
            combined.appendSlice(self.allocator, leaf.records.items) catch {
                combined.deinit(self.allocator);
                return Status.init(.SYSTEM_ERROR);
            };
            combined.appendSlice(self.allocator, sibling.records.items) catch {
                combined.deinit(self.allocator);
                return Status.init(.SYSTEM_ERROR);
            };
            // Sibling now owns all records; clear leaf.records without freeing them.
            leaf.records.items.len = 0;
            sibling.records.deinit(self.allocator);
            sibling.records = combined;
            var ps: i32 = 0;
            for (sibling.records.items) |r| ps += @intCast(r.getSerializedSize());
            sibling.page_size = ps;
            sibling.prev_id = leaf.prev_id;
            sibling.dirty = true;
            if (leaf.prev_id != 0) {
                if (self.loadLeafNode(io, leaf.prev_id, false)) |prev_leaf| {
                    prev_leaf.next_id = sibling_id;
                    prev_leaf.dirty = true;
                    self.releaseLeafNode(io, prev_leaf.id);
                } else |_| {}
            }
            if (self.first_id == leaf.id) self.first_id = sibling_id;
        }

        // Redirect any iterators from the removed leaf.
        for (self.iterators.items) |it| {
            if (it.leaf_id == leaf.id) it.leaf_id = sibling_id;
        }

        // Save leaf.id before removeLeafNode — that call frees the leaf via
        // node.deinit(), so any subsequent access to leaf.id is use-after-free.
        const removed_leaf_id = leaf.id;

        // Drop the removed leaf's link from its parent, then walk up: an inner
        // page with fewer than max_branches / 2 links is merged into its smaller
        // sibling under the same parent, the previous one on a tie, and a root
        // with no links collapses into its heir. As C++
        // TreeDBMImpl::MergeNodes.
        var st = self.removeLeafNode(io, leaf);
        // Do not decrement num_leaf_nodes — it is a monotonic counter used for
        // ID allocation, matching C++ behaviour (num_leaf_nodes_++ in constructor).

        const half: usize = @intCast(@divTrunc(self.max_branches, 2));
        var inner_level: usize = hist_len - 1;
        var inner_id = hist[inner_level];
        {
            const parent = self.loadInnerNode(io, inner_id, false) catch |err| {
                st.mergeFrom(pageLoadErrorToStatus(err));
                return st;
            };
            defer self.releaseInnerNode(io, inner_id);
            if (merge_with_prev) {
                self.joinPrevLinkInInnerNode(parent, removed_leaf_id);
            } else {
                self.joinNextLinkInInnerNode(parent, removed_leaf_id, sibling_id);
            }
        }
        afterInnerReleaseInReorg(self);

        while (true) {
            const cur_inner_id = inner_id;
            const inner = self.loadInnerNode(io, cur_inner_id, false) catch |err| {
                st.mergeFrom(pageLoadErrorToStatus(err));
                return st;
            };
            defer self.releaseInnerNode(io, cur_inner_id);
            if (inner.links.items.len >= half) {
                break;
            }
            if (inner_level == 0) {
                // The root is not merged; it collapses when it has no links.
                if (inner.links.items.len == 0) {
                    self.root_id = inner.heir_id;
                    self.tree_level -= 1;
                    st.mergeFrom(self.removeInnerNode(io, inner));
                    // Do not decrement num_inner_nodes — it is a monotonic ID counter.
                }
                break;
            }
            const parent_id = hist[inner_level - 1];
            const parent = self.loadInnerNode(io, parent_id, false) catch |err| {
                st.mergeFrom(pageLoadErrorToStatus(err));
                return st;
            };
            defer self.releaseInnerNode(io, parent_id);

            var iprev_id: i64 = 0;
            var inext_id: i64 = 0;
            var inner_key: []const u8 = "";
            var next_key: []const u8 = "";
            if (parent.heir_id == inner_id) {
                if (parent.links.items.len > 0) {
                    inext_id = parent.links.items[0].child;
                    next_key = parent.links.items[0].key;
                }
            } else {
                for (parent.links.items, 0..) |lnk, i| {
                    if (lnk.child != inner_id) continue;
                    iprev_id = if (i == 0) parent.heir_id else parent.links.items[i - 1].child;
                    inner_key = lnk.key;
                    if (i + 1 < parent.links.items.len) {
                        inext_id = parent.links.items[i + 1].child;
                        next_key = parent.links.items[i + 1].key;
                    }
                    break;
                }
            }
            if (iprev_id == 0 and inext_id == 0) {
                // An only child: nothing to merge with, so go up one level.
                inner_level -= 1;
                inner_id = parent_id;
                continue;
            }
            var prev_inner: ?*TreeInnerNode = null;
            if (iprev_id != 0) {
                prev_inner = self.loadInnerNode(io, iprev_id, false) catch |err| {
                    st.mergeFrom(pageLoadErrorToStatus(err));
                    return st;
                };
            }
            defer if (prev_inner != null) self.releaseInnerNode(io, iprev_id);

            var next_inner: ?*TreeInnerNode = null;
            if (inext_id != 0) {
                next_inner = self.loadInnerNode(io, inext_id, false) catch |err| {
                    st.mergeFrom(pageLoadErrorToStatus(err));
                    return st;
                };
            }
            defer if (next_inner != null) self.releaseInnerNode(io, inext_id);

            const merge_inner_with_prev = prev_inner != null and
                (next_inner == null or prev_inner.?.links.items.len <= next_inner.?.links.items.len);
            if (merge_inner_with_prev) {
                const prev = prev_inner.?;
                const extra: usize = inner.links.items.len + @as(usize, if (inner.heir_id > 0) 1 else 0);
                prev.links.ensureUnusedCapacity(self.allocator, extra) catch return Status.init(.SYSTEM_ERROR);
                const heir_lnk: ?*TreeLink = if (inner.heir_id > 0)
                    TreeLink.create(inner_key, inner.heir_id, self.allocator) catch return Status.init(.SYSTEM_ERROR)
                else
                    null;
                // All allocations succeeded — perform the merge atomically.
                if (heir_lnk) |lnk| prev.links.appendAssumeCapacity(lnk);
                prev.links.appendSliceAssumeCapacity(inner.links.items);
                inner.links.items.len = 0;
                prev.dirty = true;
                self.joinPrevLinkInInnerNode(parent, inner_id);
                st.mergeFrom(self.removeInnerNode(io, inner));
                afterInnerMerge(false);
            } else {
                const nxt = next_inner.?;
                const extra: usize = nxt.links.items.len + @as(usize, if (nxt.heir_id > 0) 1 else 0);
                inner.links.ensureUnusedCapacity(self.allocator, extra) catch return Status.init(.SYSTEM_ERROR);
                const heir_lnk: ?*TreeLink = if (nxt.heir_id > 0)
                    TreeLink.create(next_key, nxt.heir_id, self.allocator) catch return Status.init(.SYSTEM_ERROR)
                else
                    null;
                // All allocations succeeded — perform the merge atomically.
                if (heir_lnk) |lnk| inner.links.appendAssumeCapacity(lnk);
                inner.links.appendSliceAssumeCapacity(nxt.links.items);
                nxt.links.items.len = 0;
                inner.dirty = true;
                self.joinPrevLinkInInnerNode(parent, nxt.id);
                st.mergeFrom(self.removeInnerNode(io, nxt));
                afterInnerMerge(true);
            }
            // defers release inext_id, iprev_id, parent_id, and inner_id by id.
            inner_level -= 1;
            inner_id = parent_id;
        }
        return st;
    }

    /// Divides and merges the queued leaves. The caller holds self.mutex
    /// exclusively: divideNodes and mergeNodes keep using inner pages after
    /// releasing them, which is safe only because every path that evicts a
    /// page (flush*CacheOne under the exclusive lock, trim*CacheOne under at
    /// least the shared lock) is excluded while this runs.
    fn reorganizeTree(self: *TreeDBMImpl, io: std.Io) Status {
        if (self.reorg_ids.count() == 0) return Status.init(.SUCCESS);
        var st = Status.init(.SUCCESS);
        while (self.reorg_ids.popFirst()) |entry| {
            var e = entry;
            defer e.key.deinit(self.allocator);
            const leaf = self.loadLeafNode(io, e.id, false) catch continue;
            defer self.releaseLeafNode(io, e.id);
            if (self.checkLeafNodeToDivide(leaf)) {
                const div_st = self.divideNodes(io, leaf, e.key.items) catch |err|
                    if (err == error.BrokenData) Status.init(.BROKEN_DATA_ERROR) else Status.init(.SYSTEM_ERROR);
                st.mergeFrom(div_st);
            } else if (self.checkLeafNodeToMerge(leaf)) {
                const merge_st = self.mergeNodes(io, leaf, e.key.items) catch |err|
                    if (err == error.BrokenData) Status.init(.BROKEN_DATA_ERROR) else Status.init(.SYSTEM_ERROR);
                st.mergeFrom(merge_st);
            }
        }
        return st;
    }

    // -----------------------------------------------------------------------
    // processLeaf — apply processor to a record in an already-locked leaf
    // -----------------------------------------------------------------------

    fn processLeaf(
        self: *TreeDBMImpl,
        leaf: *TreeLeafNode,
        key: []const u8,
        proc: anytype,
        writable: bool,
    ) Status {
        const idx = self.lowerBoundRecords(leaf.records.items, key);
        const exists = idx < leaf.records.items.len and
            self.key_comparator(leaf.records.items[idx].key, key) == .eq;
        const action: RecordAction = if (exists)
            proc.processFull(key, leaf.records.items[idx].value)
        else
            proc.processEmpty(key);

        if (!writable) return Status.init(.SUCCESS);
        switch (action) {
            .noop => {},
            .remove => {
                if (exists) {
                    const rec = leaf.records.items[idx];
                    leaf.page_size -= @intCast(rec.getSerializedSize());
                    _ = self.num_records.fetchSub(1, .acq_rel);
                    _ = self.eff_data_size.fetchSub(@intCast(rec.key.len + rec.value.len), .acq_rel);
                    rec.deinit(self.allocator);
                    _ = leaf.records.orderedRemove(idx);
                    leaf.dirty = true;
                    if (self.update_logger) |ul| _ = ul.writeRemove(key);
                    if (self.checkLeafNodeToMerge(leaf)) {
                        const first_key = if (leaf.records.items.len > 0) leaf.records.items[0].key else key;
                        self.queueReorg(leaf.id, first_key);
                    }
                }
            },
            .set => |new_val| {
                // As in C++ ProcessImpl, only a change that can push the page
                // past a threshold queues a reorganisation: an insert or a
                // longer value may overflow it, a shorter value may underfill
                // it, and a same-length overwrite does neither.
                var grew = true;
                var shrank = false;
                if (exists) {
                    const rec = leaf.records.items[idx];
                    const old_sz: i32 = @intCast(rec.getSerializedSize());
                    const old_val_len: i64 = @intCast(rec.value.len);
                    grew = new_val.len > rec.value.len;
                    shrank = new_val.len < rec.value.len;
                    rec.modifyValue(new_val, self.allocator) catch return Status.init(.SYSTEM_ERROR);
                    leaf.page_size += @as(i32, @intCast(rec.getSerializedSize())) - old_sz;
                    _ = self.eff_data_size.fetchAdd(@as(i64, @intCast(rec.value.len)) - old_val_len, .acq_rel);
                } else {
                    const rec = TreeRecord.create(key, new_val, self.allocator) catch return Status.init(.SYSTEM_ERROR);
                    leaf.records.insert(self.allocator, idx, rec) catch {
                        rec.deinit(self.allocator);
                        return Status.init(.SYSTEM_ERROR);
                    };
                    leaf.page_size += @intCast(rec.getSerializedSize());
                    _ = self.num_records.fetchAdd(1, .acq_rel);
                    _ = self.eff_data_size.fetchAdd(@intCast(rec.key.len + rec.value.len), .acq_rel);
                }
                leaf.dirty = true;
                if (self.update_logger) |ul| _ = ul.writeSet(key, new_val);
                if ((grew and self.checkLeafNodeToDivide(leaf)) or (shrank and self.checkLeafNodeToMerge(leaf))) {
                    const first_key = if (leaf.records.items.len > 0) leaf.records.items[0].key else key;
                    self.queueReorg(leaf.id, first_key);
                }
            },
        }
        return Status.init(.SUCCESS);
    }

    // -----------------------------------------------------------------------
    // processImpl
    // -----------------------------------------------------------------------

    fn processImpl(self: *TreeDBMImpl, io: std.Io, key: []const u8, proc: anytype, writable: bool) Status {
        const policy = self.lockPolicy(io);
        if (writable and self.reorg_ids.count() > 0) {
            thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) {
                self.mutex.unlock(io);
                return pre_st;
            }
            const reorg_st = self.reorganizeTree(io);
            self.mutex.unlock(io);
            if (!reorg_st.isOk()) return reorg_st;
        }
        thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlockShared(io);
        if (writable) {
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
        } else if (!self.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }
        const leaf = self.searchTree(io, key) catch |err| {
            return pageLoadErrorToStatus(err);
        };
        defer self.releaseLeafNode(io, leaf.id);
        if (writable) {
            thread_util.acquireRwLock(&leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        } else {
            thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        }
        const st = self.processLeaf(leaf, key, proc, writable);
        if (writable) leaf.mutex.unlock(io) else leaf.mutex.unlockShared(io);
        // Under the shared lock, as C++ Process: an eviction must not run
        // while reorganizeTree holds the exclusive lock.
        const adjust_st = self.adjustCaches(io);
        if (!st.isOk()) return st;
        return adjust_st;
    }

    fn processFirstImpl(self: *TreeDBMImpl, io: std.Io, proc: anytype, writable: bool) Status {
        const policy = self.lockPolicy(io);
        // As C++: a writing call first runs the reorganisations queued by
        // earlier writes, under the exclusive lock.
        if (writable and self.reorg_ids.count() > 0) {
            thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) {
                self.mutex.unlock(io);
                return pre_st;
            }
            const reorg_st = self.reorganizeTree(io);
            self.mutex.unlock(io);
            if (!reorg_st.isOk()) return reorg_st;
        }
        thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlockShared(io);
        // As C++: a writing call needs a writable, healthy database; read-only needs open.
        if (writable) {
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
        } else if (!self.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }
        var node_id = self.first_id;
        while (node_id != 0) {
            const leaf = self.loadLeafNode(io, node_id, true) catch |err| return pageLoadErrorToStatus(err);
            // leaf.id, not node_id: node_id moves to the next leaf before this
            // defer runs at the end of the iteration.
            defer self.releaseLeafNode(io, leaf.id);
            // The leaf lock is taken before the records are read at all, as in
            // C++ ProcessFirst.
            var found = false;
            if (writable) {
                thread_util.acquireRwLock(&leaf.mutex, io, policy) catch |err|
                    return thread_util.lockErrorToStatus(err);
            } else {
                thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
                    return thread_util.lockErrorToStatus(err);
            }
            defer if (writable) leaf.mutex.unlock(io) else leaf.mutex.unlockShared(io);
            if (leaf.records.items.len > 0) {
                found = true;
                // As C++ ProcessFirst: copy the first key, then run the shared
                // record processing (processLeaf, C++ ProcessImpl) so a write
                // is logged to the UpdateLogger and queues a reorganisation
                // the same way as any other write. The copy outlives a
                // removal, which frees the record's own key.
                var key_stack: [ITER_BUFFER_SIZE]u8 = undefined;
                const first_key = leaf.records.items[0].key;
                const key_heap: ?[]u8 = if (first_key.len > key_stack.len)
                    (self.allocator.dupe(u8, first_key) catch return Status.init(.SYSTEM_ERROR))
                else
                    null;
                defer if (key_heap) |h| self.allocator.free(h);
                const key = key_heap orelse blk: {
                    @memcpy(key_stack[0..first_key.len], first_key);
                    break :blk key_stack[0..first_key.len];
                };
                const st = self.processLeaf(leaf, key, proc, writable);
                if (!st.isOk()) return st;
            }
            if (found) return Status.init(.SUCCESS);
            node_id = leaf.next_id;
            // Per leaf step, as C++ ProcessFirst.
            const adjust_st = self.adjustCaches(io);
            if (!adjust_st.isOk()) return adjust_st;
        }
        return Status.init(.NOT_FOUND_ERROR);
    }

    fn processEachImpl(self: *TreeDBMImpl, io: std.Io, proc: anytype, writable: bool) Status {
        const policy = self.lockPolicy(io);
        // As C++: a writing call first runs the reorganisations queued by
        // earlier writes, under the exclusive lock.
        if (writable and self.reorg_ids.count() > 0) {
            thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) {
                self.mutex.unlock(io);
                return pre_st;
            }
            const reorg_st = self.reorganizeTree(io);
            self.mutex.unlock(io);
            if (!reorg_st.isOk()) return reorg_st;
        }
        thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlockShared(io);
        // As C++: a writing call needs a writable, healthy database; read-only needs open.
        if (writable) {
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
        } else if (!self.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }
        // Signal begin.
        _ = proc.processEmpty("");
        var node_id = self.first_id;
        while (node_id != 0) {
            const leaf = self.loadLeafNode(io, node_id, false) catch |err| return pageLoadErrorToStatus(err);
            if (writable) {
                thread_util.acquireRwLock(&leaf.mutex, io, policy) catch |err| {
                    self.releaseLeafNode(io, leaf.id);
                    return thread_util.lockErrorToStatus(err);
                };
            } else {
                thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err| {
                    self.releaseLeafNode(io, leaf.id);
                    return thread_util.lockErrorToStatus(err);
                };
            }
            var i: usize = 0;
            while (i < leaf.records.items.len) {
                const rec = leaf.records.items[i];
                const rec_key = rec.key;
                const action = proc.processFull(rec.key, rec.value);
                if (writable) {
                    switch (action) {
                        .noop => {
                            i += 1;
                        },
                        .remove => {
                            if (self.update_logger) |ul| {
                                _ = ul.writeRemove(rec_key);
                            }
                            leaf.page_size -= @intCast(rec.getSerializedSize());
                            _ = self.num_records.fetchSub(1, .acq_rel);
                            _ = self.eff_data_size.fetchSub(@intCast(rec.key.len + rec.value.len), .acq_rel);
                            _ = leaf.records.orderedRemove(i);
                            leaf.dirty = true;
                            if (self.checkLeafNodeToMerge(leaf)) {
                                // The removed record's key still leads to this leaf.
                                const first_key = if (leaf.records.items.len > 0) leaf.records.items[0].key else rec_key;
                                self.queueReorg(leaf.id, first_key);
                            }
                            rec.deinit(self.allocator);
                        },
                        .set => |new_val| {
                            const old_sz: i32 = @intCast(rec.getSerializedSize());
                            const old_val_len: i64 = @intCast(rec.value.len);
                            rec.modifyValue(new_val, self.allocator) catch {
                                leaf.mutex.unlock(io);
                                self.releaseLeafNode(io, node_id);
                                return Status.init(.SYSTEM_ERROR);
                            };
                            if (self.update_logger) |ul| {
                                _ = ul.writeSet(rec_key, rec.value);
                            }
                            leaf.page_size += @as(i32, @intCast(rec.getSerializedSize())) - old_sz;
                            _ = self.eff_data_size.fetchAdd(@as(i64, @intCast(rec.value.len)) - old_val_len, .acq_rel);
                            leaf.dirty = true;
                            if (self.checkLeafNodeToDivide(leaf)) self.queueReorg(leaf.id, rec.key);
                            i += 1;
                        },
                    }
                } else {
                    i += 1;
                }
            }
            if (writable) leaf.mutex.unlock(io) else leaf.mutex.unlockShared(io);
            const next = leaf.next_id;
            self.releaseLeafNode(io, node_id);
            // Per leaf step, as C++ ProcessEach.
            const adjust_st = self.adjustCaches(io);
            if (!adjust_st.isOk()) return adjust_st;
            node_id = next;
        }
        // Signal end.
        _ = proc.processEmpty("");
        return Status.init(.SUCCESS);
    }

    /// Every ADJUST_CACHES_INV_FREQ calls, trims the next leaf slot and inner
    /// slot back to capacity, round robin (C++ TreeDBMImpl::AdjustCaches).
    /// The caller holds self.mutex, at least shared.
    fn adjustCaches(self: *TreeDBMImpl, io: std.Io) Status {
        const clock = self.proc_clock.fetchAdd(1, .acq_rel);
        if (clock % ADJUST_CACHES_INV_FREQ != 0) return Status.init(.SUCCESS);
        const slot_idx: usize = (clock / ADJUST_CACHES_INV_FREQ) % NUM_PAGE_SLOTS;
        const st = self.trimLeafCacheOne(io, slot_idx);
        if (!st.isOk()) return st;
        return self.trimInnerCacheOne(io, slot_idx);
    }

    // -----------------------------------------------------------------------
    // clear / rebuild / synchronize
    // -----------------------------------------------------------------------

    fn clearImpl(self: *TreeDBMImpl, io: std.Io) Status {
        return self.clearImplWithPolicy(io, self.lockPolicy(io));
    }

    fn clearImplWithPolicy(self: *TreeDBMImpl, io: std.Io, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);
        const pre_st = self.checkWritable();
        if (!pre_st.isOk()) return pre_st;
        if (self.update_logger) |ul| {
            const log_st = ul.writeClear();
            if (!log_st.isOk()) return log_st;
        }
        // As C++ Clear: every page goes, so no cursor position survives.
        for (self.iterators.items) |it| it.clearPosition();
        self.discardLeafCache(io);
        self.discardInnerCache(io);
        self.reorg_ids.clear(self.allocator);
        const st = self.hash_dbm.clear(io);
        if (!st.isOk()) return st;
        self.num_records.store(0, .release);
        self.eff_data_size.store(0, .release);
        self.num_leaf_nodes = 0;
        self.num_inner_nodes = 0;
        self.tree_level = 0;
        const root_id = LEAF_NODE_ID_BASE;
        const root_leaf = self.newLeafNode(root_id) catch return Status.init(.SYSTEM_ERROR);
        self.root_id = root_id;
        self.first_id = root_id;
        self.last_id = root_id;
        self.num_leaf_nodes = 1;
        const slot_idx = leafSlotIndex(root_id);
        {
            const slot = &self.leaf_slots[slot_idx];
            slot.mutex.lockUncancelable(io);
            defer slot.mutex.unlock(io);
            slot.cache.add(root_id, root_leaf, self.allocator) catch return Status.init(.SYSTEM_ERROR);
        }
        return self.saveMetadata();
    }

    fn checkWritable(self: *TreeDBMImpl) Status {
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
        if (!self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable database");
        if (!self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");
        return Status.init(.SUCCESS);
    }

    /// Writes every cached page one slot at a time, taking the exclusive lock
    /// per slot so other callers get in between slots — the first pass of
    /// C++ Synchronize and Rebuild. Nothing here runs without the lock.
    fn flushCachesBySlot(self: *TreeDBMImpl, io: std.Io, policy: thread_util.LockPolicy) Status {
        var i: usize = NUM_PAGE_SLOTS;
        while (i > 0) {
            i -= 1;
            thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer self.mutex.unlock(io);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
            const st = self.flushLeafCacheOne(io, false, i);
            if (!st.isOk()) return st;
        }
        i = NUM_PAGE_SLOTS;
        while (i > 0) {
            i -= 1;
            thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer self.mutex.unlock(io);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
            const st = self.flushInnerCacheOne(io, false, i);
            if (!st.isOk()) return st;
        }
        return Status.init(.SUCCESS);
    }

    /// C++ TreeDBMImpl::Rebuild, without its rebuild_mutex_: the tree is
    /// written out under the lock, then the hash file is rebuilt.
    fn rebuildImpl(self: *TreeDBMImpl, io: std.Io, params: TuningParameters, skip_broken_records: bool, sync_hard: bool) Status {
        return self.rebuildImplWithPolicy(io, params, skip_broken_records, sync_hard, self.lockPolicy(io));
    }

    fn rebuildImplWithPolicy(self: *TreeDBMImpl, io: std.Io, params: TuningParameters, skip_broken_records: bool, sync_hard: bool, policy: thread_util.LockPolicy) Status {
        {
            thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer self.mutex.unlock(io);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
            const reorg_st = self.reorganizeTree(io);
            if (!reorg_st.isOk()) return reorg_st;
        }
        const pass_st = self.flushCachesBySlot(io, policy);
        if (!pass_st.isOk()) return pass_st;
        {
            thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer self.mutex.unlock(io);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
            if (params.max_page_size > 0) self.max_page_size = params.max_page_size;
            if (params.max_branches > 1) self.max_branches = params.max_branches;
            if (params.max_cached_pages > 0) self.max_cached_pages = params.max_cached_pages;
            if (params.page_update_mode != .default) self.page_update_mode = params.page_update_mode;
            var st = self.flushLeafCacheAll(io, false);
            st.mergeFrom(self.flushInnerCacheAll(io, false));
            st.mergeFrom(self.saveMetadata());
            if (!st.isOk()) return st;
        }
        const hash_params = HashDBM.TuningParameters{
            .update_mode = params.update_mode,
            .record_crc_mode = params.record_crc_mode,
            .record_comp_mode = params.record_comp_mode,
            .offset_width = params.offset_width,
            .align_pow = params.align_pow,
            .num_buckets = params.num_buckets,
            .restore_mode = params.restore_mode,
            .fbp_capacity = params.fbp_capacity,
            .min_read_size = params.min_read_size,
            .cache_buckets = params.cache_buckets,
            .cipher_key = params.cipher_key,
        };
        return self.hash_dbm.rebuildAdvanced(io, hash_params, skip_broken_records, sync_hard);
    }

    /// C++ TreeDBMImpl::Synchronize. On SUCCESS every page dirty when the
    /// call began, and the tree metadata naming them, are in the file; with
    /// `hard` the file is also synchronized to the device.
    fn synchronizeImpl(self: *TreeDBMImpl, io: std.Io, hard: bool) Status {
        return self.synchronizeImplWithPolicy(io, hard, self.lockPolicy(io));
    }

    fn synchronizeImplWithPolicy(self: *TreeDBMImpl, io: std.Io, hard: bool, policy: thread_util.LockPolicy) Status {
        {
            thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer self.mutex.unlockShared(io);
            const pre_st = self.checkWritable();
            if (!pre_st.isOk()) return pre_st;
        }
        const pass_st = self.flushCachesBySlot(io, policy);
        if (!pass_st.isOk()) return pass_st;
        thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);
        const pre_st = self.checkWritable();
        if (!pre_st.isOk()) return pre_st;
        var st = Status.init(.SUCCESS);
        if (self.update_logger) |ul| {
            st.mergeFrom(ul.synchronize(hard));
        }
        st.mergeFrom(self.reorganizeTree(io));
        st.mergeFrom(self.flushLeafCacheAll(io, false));
        st.mergeFrom(self.flushInnerCacheAll(io, false));
        st.mergeFrom(self.saveMetadata());
        st.mergeFrom(self.hash_dbm.synchronize(io, hard));
        return st;
    }

    // -----------------------------------------------------------------------
    // open / close
    // -----------------------------------------------------------------------

    fn openImpl(self: *TreeDBMImpl, io: std.Io, path: []const u8, writable: bool, opts: OpenOptions, params: TuningParameters) Status {
        thread_util.acquireRwLock(&self.mutex, io, self.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);
        if (self.open) return Status.initMsg(.PRECONDITION_ERROR, "already open");

        const hash_params = HashDBM.TuningParameters{
            .update_mode = params.update_mode,
            .record_crc_mode = params.record_crc_mode,
            .record_comp_mode = params.record_comp_mode,
            .offset_width = params.offset_width,
            .align_pow = params.align_pow,
            .num_buckets = params.num_buckets,
            .restore_mode = params.restore_mode,
            .fbp_capacity = params.fbp_capacity,
            .min_read_size = params.min_read_size,
            .cache_buckets = params.cache_buckets,
            .cipher_key = params.cipher_key,
        };
        const hash_st = self.hash_dbm.openAdvanced(io, path, writable, opts, hash_params);
        if (!hash_st.isOk()) return hash_st;
        self.writable = writable;
        self.path.clearRetainingCapacity();
        self.path.appendSlice(self.allocator, path) catch {
            _ = self.hash_dbm.close(io);
            return Status.init(.SYSTEM_ERROR);
        };
        if (params.max_page_size > 0) self.max_page_size = params.max_page_size;
        if (params.max_branches > 0) self.max_branches = params.max_branches;
        if (params.max_cached_pages > 0) self.max_cached_pages = params.max_cached_pages;
        if (params.page_update_mode != .default) self.page_update_mode = params.page_update_mode;
        if (params.key_comparator) |kc| self.key_comparator = kc;
        self.initializePageCache();
        self.healthy = self.hash_dbm.isHealthy();
        self.auto_restored = self.hash_dbm.isAutoRestored();
        const is_new = self.hash_dbm.countInternal() == 0;
        if (is_new) {
            // As C++ Open on an empty file.
            self.num_records.store(0, .release);
            self.eff_data_size.store(0, .release);
            self.num_inner_nodes = 0;
            self.tree_level = 0;
            self.mini_opaque.clearRetainingCapacity();
            const root_id = LEAF_NODE_ID_BASE;
            const root_leaf = self.newLeafNode(root_id) catch {
                _ = self.hash_dbm.close(io);
                return Status.init(.SYSTEM_ERROR);
            };
            self.root_id = root_id;
            self.first_id = root_id;
            self.last_id = root_id;
            self.num_leaf_nodes = 1;
            const slot_idx = leafSlotIndex(root_id);
            {
                const slot = &self.leaf_slots[slot_idx];
                slot.mutex.lockUncancelable(io);
                defer slot.mutex.unlock(io);
                slot.cache.add(root_id, root_leaf, self.allocator) catch {
                    root_leaf.deinit();
                    _ = self.hash_dbm.close(io);
                    return Status.init(.SYSTEM_ERROR);
                };
            }
            const meta_st = if (writable) self.saveMetadata() else Status.init(.SUCCESS);
            if (!meta_st.isOk()) {
                self.discardLeafCache(io);
                _ = self.hash_dbm.close(io);
                return meta_st;
            }
            self.open = true;
            return Status.init(.SUCCESS);
        }
        const load_st = self.loadMetadata();
        if (!load_st.isOk()) {
            _ = self.hash_dbm.close(io);
            return load_st;
        }
        self.open = true;
        return Status.init(.SUCCESS);
    }

    /// Everything under the exclusive lock, as C++ TreeDBMImpl::Close.
    fn closeImpl(self: *TreeDBMImpl, io: std.Io) Status {
        return self.closeImplWithPolicy(io, self.lockPolicy(io));
    }

    fn closeImplWithPolicy(self: *TreeDBMImpl, io: std.Io, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        for (self.iterators.items) |it| {
            // As C++ Close: ClearPosition on every iterator.
            it.clearPosition();
            it.dbm_impl = null;
        }
        self.iterators.clearRetainingCapacity();
        var st = Status.init(.SUCCESS);
        if (self.writable) {
            st.mergeFrom(self.reorganizeTree(io));
            st.mergeFrom(self.flushLeafCacheAll(io, true));
            st.mergeFrom(self.flushInnerCacheAll(io, true));
            st.mergeFrom(self.saveMetadata());
        } else {
            self.discardLeafCache(io);
            self.discardInnerCache(io);
        }
        st.mergeFrom(self.hash_dbm.close(io));
        // As C++ TreeDBMImpl::Close: forget the closed file entirely so a
        // reopen (or a new file) on this instance starts from defaults.
        // key_comparator is kept, as C++ keeps key_comparator_ (a custom
        // comparator must survive reopening a file that records code 255).
        self.open = false;
        self.writable = false;
        self.healthy = false;
        self.auto_restored = false;
        self.path.clearRetainingCapacity();
        self.num_records.store(0, .release);
        self.eff_data_size.store(0, .release);
        self.root_id = 0;
        self.first_id = 0;
        self.last_id = 0;
        self.num_leaf_nodes = 0;
        self.num_inner_nodes = 0;
        self.tree_level = 0;
        self.max_page_size = DEFAULT_MAX_PAGE_SIZE;
        self.max_branches = DEFAULT_MAX_BRANCHES;
        self.max_cached_pages = DEFAULT_MAX_CACHED_PAGES;
        self.page_update_mode = .default;
        self.mini_opaque.clearRetainingCapacity();
        self.reorg_ids.clear(self.allocator);
        self.proc_clock.store(0, .release);
        return st;
    }

    fn deinit(self: *TreeDBMImpl, io: std.Io) void {
        if (self.open) {
            _ = self.closeImplWithPolicy(io, .blocking);
        }
        // Orphan, never free: each Cursor owns its TreeDBMIteratorImpl and
        // frees it in Cursor.deinit, as C++ ~TreeDBMImpl only sets
        // iterator->dbm_ = nullptr.
        for (self.iterators.items) |it| {
            it.clearPosition();
            it.dbm_impl = null;
        }
        self.iterators.deinit(self.allocator);
        self.discardLeafCache(io);
        self.discardInnerCache(io);
        for (&self.leaf_slots) |*slot| slot.cache.deinit(self.allocator);
        for (&self.inner_slots) |*slot| slot.cache.deinit(self.allocator);
        {}
        self.reorg_ids.deinit(self.allocator);
        self.mini_opaque.deinit(self.allocator);
        self.path.deinit(self.allocator);
        self.hash_dbm.deinit(io);
        self.allocator.destroy(self.hash_dbm);
        self.allocator.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// TreeDBMIteratorImpl — methods
// ---------------------------------------------------------------------------

const IteratorStatus = enum { ok, not_found };

// Every iterator move that reads a leaf's records does so under that leaf's
// lock, shared: a writer holds the database lock shared plus the leaf's lock
// exclusively while it changes leaf.records, and frees a removed record. C++
// TreeDBMIteratorImpl (SetPositionFirst, SetPositionLast, NextImpl,
// PreviousImpl, SyncPosition) holds std::shared_lock on the leaf for the same
// reads. The leaf lock is taken after the page is loaded and released before
// the page is released.

/// Helpers on the impl struct that need TreeDBMImpl to be fully defined.
/// (The struct declaration and basic helpers are earlier in the file.)
fn iterSetPositionFirst(io: std.Io, it: *TreeDBMIteratorImpl, policy: thread_util.LockPolicy) !Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    var node_id = impl.first_id;
    while (node_id != 0) {
        const cur_id = node_id;
        const leaf = impl.loadLeafNode(io, cur_id, true) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
        defer impl.releaseLeafNode(io, cur_id);
        {
            // A writer changes leaf.records under the exclusive leaf lock, so the
            // records are read under it shared, as in C++.
            thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer leaf.mutex.unlockShared(io);
            beforeLeafRead(leaf);
            if (leaf.records.items.len > 0) {
                try it.setPosition(cur_id, leaf.records.items[0].key);
                return Status.init(.SUCCESS);
            }
        }
        node_id = leaf.next_id;
        // Per leaf step, as C++ TreeDBMIteratorImpl::SetPositionFirst,
        // ::SetPositionLast, ::Next and ::Previous.
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    // C++ TreeDBMIteratorImpl::First (tkrzw_dbm_tree.cc 2142-2153): no record
    // is SUCCESS with the iterator unpositioned.
    it.clearPosition();
    return Status.init(.SUCCESS);
}

fn iterSetPositionLast(io: std.Io, it: *TreeDBMIteratorImpl, policy: thread_util.LockPolicy) !Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    var node_id = impl.last_id;
    while (node_id != 0) {
        const cur_id = node_id;
        const leaf = impl.loadLeafNode(io, cur_id, true) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
        defer impl.releaseLeafNode(io, cur_id);
        {
            thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer leaf.mutex.unlockShared(io);
            beforeLeafRead(leaf);
            if (leaf.records.items.len > 0) {
                const last_rec = leaf.records.items[leaf.records.items.len - 1];
                try it.setPosition(cur_id, last_rec.key);
                return Status.init(.SUCCESS);
            }
        }
        node_id = leaf.prev_id;
        // Per leaf step, as C++ TreeDBMIteratorImpl::SetPositionFirst,
        // ::SetPositionLast, ::Next and ::Previous.
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    // C++ TreeDBMIteratorImpl::Last (tkrzw_dbm_tree.cc 2155-2166): no record
    // is SUCCESS with the iterator unpositioned.
    it.clearPosition();
    return Status.init(.SUCCESS);
}

fn iterNext(io: std.Io, it: *TreeDBMIteratorImpl, policy: thread_util.LockPolicy) !Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    const cur_key = it.keySlice() orelse return Status.init(.NOT_FOUND_ERROR);
    var node_id = it.leaf_id;
    while (node_id != 0) {
        const cur_id = node_id;
        const leaf = impl.loadLeafNode(io, cur_id, true) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
        defer impl.releaseLeafNode(io, cur_id);
        {
            thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer leaf.mutex.unlockShared(io);
            beforeLeafRead(leaf);
            const idx = impl.lowerBoundRecords(leaf.records.items, cur_key);
            // If we found the current key, advance past it.
            const start = if (idx < leaf.records.items.len and
                impl.key_comparator(leaf.records.items[idx].key, cur_key) == .eq)
                idx + 1
            else
                idx;
            if (start < leaf.records.items.len) {
                try it.setPosition(cur_id, leaf.records.items[start].key);
                return Status.init(.SUCCESS);
            }
        }
        node_id = leaf.next_id;
        // Per leaf step, as C++ TreeDBMIteratorImpl::SetPositionFirst,
        // ::SetPositionLast, ::Next and ::Previous.
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    it.clearPosition();
    return Status.init(.SUCCESS);
}

fn iterPrevious(io: std.Io, it: *TreeDBMIteratorImpl, policy: thread_util.LockPolicy) !Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    const cur_key = it.keySlice() orelse return Status.init(.NOT_FOUND_ERROR);
    var node_id = it.leaf_id;
    while (node_id != 0) {
        const cur_id = node_id;
        const leaf = impl.loadLeafNode(io, cur_id, true) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
        defer impl.releaseLeafNode(io, cur_id);
        {
            thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer leaf.mutex.unlockShared(io);
            beforeLeafRead(leaf);
            const idx = impl.lowerBoundRecords(leaf.records.items, cur_key);
            if (idx > 0) {
                try it.setPosition(cur_id, leaf.records.items[idx - 1].key);
                return Status.init(.SUCCESS);
            }
        }
        node_id = leaf.prev_id;
        // Per leaf step, as C++ TreeDBMIteratorImpl::SetPositionFirst,
        // ::SetPositionLast, ::Next and ::Previous.
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    it.clearPosition();
    return Status.init(.SUCCESS);
}

fn iterJump(io: std.Io, it: *TreeDBMIteratorImpl, key: []const u8, policy: thread_util.LockPolicy) !Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    const leaf = impl.searchTree(io, key) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
    defer impl.releaseLeafNode(io, leaf.id);
    {
        thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer leaf.mutex.unlockShared(io);
        beforeLeafRead(leaf);
        const idx = impl.lowerBoundRecords(leaf.records.items, key);
        if (idx < leaf.records.items.len) {
            try it.setPosition(leaf.id, leaf.records.items[idx].key);
            return Status.init(.SUCCESS);
        }
    }
    // Key is beyond this leaf — advance to the next leaf's first record.
    var node_id = leaf.next_id;
    while (node_id != 0) {
        const cur_id = node_id;
        const next_leaf = impl.loadLeafNode(io, cur_id, true) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
        defer impl.releaseLeafNode(io, cur_id);
        {
            thread_util.acquireRwLockShared(&next_leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer next_leaf.mutex.unlockShared(io);
            beforeLeafRead(next_leaf);
            if (next_leaf.records.items.len > 0) {
                try it.setPosition(cur_id, next_leaf.records.items[0].key);
                return Status.init(.SUCCESS);
            }
        }
        node_id = next_leaf.next_id;
        // Per leaf step, as C++ TreeDBMIteratorImpl::SetPositionFirst,
        // ::SetPositionLast, ::Next and ::Previous.
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    // C++ TreeDBMIteratorImpl::Jump (tkrzw_dbm_tree.cc 2168-2176): past the
    // end is SUCCESS with the iterator unpositioned.
    it.clearPosition();
    return Status.init(.SUCCESS);
}

fn iterJumpLower(io: std.Io, it: *TreeDBMIteratorImpl, key: []const u8, inclusive: bool, policy: thread_util.LockPolicy) !Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    const leaf = impl.searchTree(io, key) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
    defer impl.releaseLeafNode(io, leaf.id);
    {
        thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer leaf.mutex.unlockShared(io);
        beforeLeafRead(leaf);
        const idx = impl.lowerBoundRecords(leaf.records.items, key);
        // Find the last record that is strictly less than (or equal to, if inclusive) key.
        var found_idx: ?usize = null;
        var found_leaf_id: i64 = 0;
        var found_key: []const u8 = "";
        if (inclusive and idx < leaf.records.items.len and
            impl.key_comparator(leaf.records.items[idx].key, key) == .eq)
        {
            found_idx = idx;
            found_leaf_id = leaf.id;
            found_key = leaf.records.items[idx].key;
        } else if (idx > 0) {
            found_idx = idx - 1;
            found_leaf_id = leaf.id;
            found_key = leaf.records.items[idx - 1].key;
        }
        if (found_idx != null) {
            try it.setPosition(found_leaf_id, found_key);
            return Status.init(.SUCCESS);
        }
    }
    // Search previous leaves.
    var node_id = leaf.prev_id;
    while (node_id != 0) {
        const cur_id = node_id;
        const prev_leaf = impl.loadLeafNode(io, cur_id, true) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
        defer impl.releaseLeafNode(io, cur_id);
        {
            thread_util.acquireRwLockShared(&prev_leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer prev_leaf.mutex.unlockShared(io);
            beforeLeafRead(prev_leaf);
            if (prev_leaf.records.items.len > 0) {
                const last_rec = prev_leaf.records.items[prev_leaf.records.items.len - 1];
                try it.setPosition(cur_id, last_rec.key);
                return Status.init(.SUCCESS);
            }
        }
        node_id = prev_leaf.prev_id;
        // Per leaf step, as C++ TreeDBMIteratorImpl::SetPositionFirst,
        // ::SetPositionLast, ::Next and ::Previous.
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    // C++ TreeDBMIteratorImpl::JumpLower (tkrzw_dbm_tree.cc 2178-2213): no
    // record before the key is SUCCESS with the iterator unpositioned.
    it.clearPosition();
    return Status.init(.SUCCESS);
}

fn iterJumpUpper(io: std.Io, it: *TreeDBMIteratorImpl, key: []const u8, inclusive: bool, policy: thread_util.LockPolicy) !Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    const leaf = impl.searchTree(io, key) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
    defer impl.releaseLeafNode(io, leaf.id);
    {
        thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer leaf.mutex.unlockShared(io);
        beforeLeafRead(leaf);
        const idx = impl.lowerBoundRecords(leaf.records.items, key);
        var start: usize = idx;
        if (!inclusive and idx < leaf.records.items.len and
            impl.key_comparator(leaf.records.items[idx].key, key) == .eq)
        {
            start = idx + 1;
        }
        if (start < leaf.records.items.len) {
            try it.setPosition(leaf.id, leaf.records.items[start].key);
            return Status.init(.SUCCESS);
        }
    }
    var node_id = leaf.next_id;
    while (node_id != 0) {
        const cur_id = node_id;
        const next_leaf = impl.loadLeafNode(io, cur_id, true) catch |err| return TreeDBMImpl.pageLoadErrorToStatus(err);
        defer impl.releaseLeafNode(io, cur_id);
        {
            thread_util.acquireRwLockShared(&next_leaf.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer next_leaf.mutex.unlockShared(io);
            beforeLeafRead(next_leaf);
            if (next_leaf.records.items.len > 0) {
                try it.setPosition(cur_id, next_leaf.records.items[0].key);
                return Status.init(.SUCCESS);
            }
        }
        node_id = next_leaf.next_id;
        // Per leaf step, as C++ TreeDBMIteratorImpl::SetPositionFirst,
        // ::SetPositionLast, ::Next and ::Previous.
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    // C++ TreeDBMIteratorImpl::JumpUpper (tkrzw_dbm_tree.cc 2215-2245): no
    // record after the key is SUCCESS with the iterator unpositioned.
    it.clearPosition();
    return Status.init(.SUCCESS);
}

/// C++ Iterator::Get: Process(read-only) with a processor copying the record.
fn iterGetCurrent(io: std.Io, it: *TreeDBMIteratorImpl, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8), policy: thread_util.LockPolicy) Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    const GetProc = struct {
        key_out: ?*std.ArrayList(u8),
        value_out: ?*std.ArrayList(u8),
        allocator: Allocator,
        status: Status = Status.init(.SUCCESS),
        pub fn processFull(p: *@This(), key: []const u8, val: []const u8) RecordAction {
            if (p.key_out) |k| {
                k.clearRetainingCapacity();
                k.appendSlice(p.allocator, key) catch {
                    p.status = Status.init(.SYSTEM_ERROR);
                    return .noop;
                };
            }
            if (p.value_out) |v| {
                v.clearRetainingCapacity();
                v.appendSlice(p.allocator, val) catch {
                    p.status = Status.init(.SYSTEM_ERROR);
                    return .noop;
                };
            }
            return .noop;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var proc = GetProc{ .key_out = key_out, .value_out = value_out, .allocator = impl.allocator };
    const st = iterProcess(io, it, &proc, false, policy);
    if (!st.isOk()) return st;
    return proc.status;
}

/// As C++ TreeDBMIteratorImpl::ProcessImpl: the record processed is the first
/// one at or after the cursor's key — the cursor's own record if it still
/// exists, else the next one, in this leaf or a following leaf — and the
/// cursor moves to it. Only when no record remains is the position cleared and
/// NOT_FOUND returned. So `first(); while (remove().isOk()) {}` empties the
/// database, and a scan survives removal of the record under the cursor.
fn iterProcess(io: std.Io, it: *TreeDBMIteratorImpl, proc: anytype, writable: bool, policy: thread_util.LockPolicy) Status {
    const impl = it.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
    const cur_key = it.keySlice() orelse return Status.init(.NOT_FOUND_ERROR);
    var node_id = it.leaf_id;
    var first_leaf = true;
    while (node_id != 0) {
        const cur_id = node_id;
        const leaf = impl.loadLeafNode(io, cur_id, true) catch |err| {
            // As C++: only a failure to load the cursor's own leaf clears it.
            if (first_leaf) it.clearPosition();
            return TreeDBMImpl.pageLoadErrorToStatus(err);
        };
        defer impl.releaseLeafNode(io, cur_id);
        {
            if (writable) {
                thread_util.acquireRwLock(&leaf.mutex, io, policy) catch |err|
                    return thread_util.lockErrorToStatus(err);
            } else {
                thread_util.acquireRwLockShared(&leaf.mutex, io, policy) catch |err|
                    return thread_util.lockErrorToStatus(err);
            }
            defer if (writable) leaf.mutex.unlock(io) else leaf.mutex.unlockShared(io);
            beforeLeafRead(leaf);
            // cur_key is read only here, before setPosition overwrites it.
            const idx = if (first_leaf) impl.lowerBoundRecords(leaf.records.items, cur_key) else 0;
            if (idx < leaf.records.items.len) {
                it.setPosition(cur_id, leaf.records.items[idx].key) catch return Status.init(.SYSTEM_ERROR);
                // The key handed on is the cursor's own copy, as C++ passes
                // key_ptr_: a removal frees the record's key.
                return impl.processLeaf(leaf, it.keySlice().?, proc, writable);
            }
        }
        node_id = leaf.next_id;
        first_leaf = false;
        const adjust_st = impl.adjustCaches(io);
        if (!adjust_st.isOk()) return adjust_st;
    }
    it.clearPosition();
    return Status.init(.NOT_FOUND_ERROR);
}

// ---------------------------------------------------------------------------
// Public TreeDBM
// ---------------------------------------------------------------------------

pub const TreeDBM = struct {
    impl: *TreeDBMImpl,

    /// Create a TreeDBM with a caller-supplied File backend (matches C++ TreeDBM(unique_ptr<File>)).
    /// For the common case of a standard file, use `StdFile.create(allocator)` and pass `.asFile()`.
    pub fn init(file: File, allocator: Allocator) !TreeDBM {
        const hash_dbm = try allocator.create(HashDBM);
        hash_dbm.* = try HashDBM.initWithOptions(
            file,
            131101, // C++ TreeDBM::DEFAULT_NUM_BUCKETS
            10, // C++ TreeDBM::DEFAULT_ALIGN_POW
            allocator,
        );
        const impl = try allocator.create(TreeDBMImpl);
        impl.* = TreeDBMImpl{
            .allocator = allocator,
            .hash_dbm = hash_dbm,
            .open = false,
            .writable = false,
            .healthy = false,
            .auto_restored = false,
            .path = .empty,
            .num_records = std.atomic.Value(i64).init(0),
            .eff_data_size = std.atomic.Value(i64).init(0),
            .root_id = LEAF_NODE_ID_BASE,
            .first_id = LEAF_NODE_ID_BASE,
            .last_id = LEAF_NODE_ID_BASE,
            .num_leaf_nodes = 0,
            .num_inner_nodes = 0,
            .tree_level = 0,
            .max_page_size = DEFAULT_MAX_PAGE_SIZE,
            .max_branches = DEFAULT_MAX_BRANCHES,
            .max_cached_pages = DEFAULT_MAX_CACHED_PAGES,
            .page_update_mode = .default,
            .key_comparator = lib_common.lexicalKeyComparator,
            .update_logger = null,
            .mini_opaque = .empty,
            .reorg_ids = .{},
            .iterators = .empty,
            .leaf_slots = undefined,
            .inner_slots = undefined,
            .proc_clock = std.atomic.Value(u32).init(0),
            .mutex = .init,
        };
        // Zero-init slots.
        for (&impl.leaf_slots) |*slot| {
            slot.cache = SimpleCache(TreeLeafNode).init(1);
            slot.mutex = .init;
        }
        for (&impl.inner_slots) |*slot| {
            slot.cache = SimpleCache(TreeInnerNode).init(1);
            slot.mutex = .init;
        }
        return .{ .impl = impl };
    }

    pub fn deinit(self: *TreeDBM, io: std.Io) void {
        self.impl.deinit(io);
    }

    pub fn open(self: *TreeDBM, io: std.Io, path: []const u8, writable: bool, opts: OpenOptions) Status {
        return self.openAdvanced(io, path, writable, opts, .{});
    }

    pub fn openAdvanced(self: *TreeDBM, io: std.Io, path: []const u8, writable: bool, opts: OpenOptions, params: TuningParameters) Status {
        return self.impl.openImpl(io, path, writable, opts, params);
    }

    pub fn close(self: *TreeDBM, io: std.Io) Status {
        return self.impl.closeImpl(io);
    }

    pub fn get(self: *TreeDBM, io: std.Io, key: []const u8, value_out: ?*std.ArrayList(u8)) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm.ProcessorGet{
            .status = &status,
            .value = value_out,
            .allocator = self.impl.allocator,
        };
        const st = self.impl.processImpl(io, key, &proc, false);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn set(self: *TreeDBM, io: std.Io, key: []const u8, value: []const u8, overwrite: bool, old_value: ?*ArrayList(u8)) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm.ProcessorSet{
            .status = &status,
            .value = value,
            .overwrite = overwrite,
            .old_value = old_value,
            .allocator = self.impl.allocator,
        };
        const st = self.impl.processImpl(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn remove(self: *TreeDBM, io: std.Io, key: []const u8) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm.ProcessorRemove{ .status = &status };
        const st = self.impl.processImpl(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn process(self: *TreeDBM, io: std.Io, key: []const u8, proc: anytype, writable: bool) Status {
        return self.impl.processImpl(io, key, proc, writable);
    }

    pub fn processFirst(self: *TreeDBM, io: std.Io, proc: anytype, writable: bool) Status {
        return self.impl.processFirstImpl(io, proc, writable);
    }

    pub fn processEach(self: *TreeDBM, io: std.Io, proc: anytype, writable: bool) Status {
        return self.impl.processEachImpl(io, proc, writable);
    }

    fn countInternal(self: *TreeDBM) i64 {
        return self.impl.num_records.load(.acquire);
    }

    pub fn getEffectiveDataSize(self: *TreeDBM) i64 {
        return self.impl.eff_data_size.load(.acquire);
    }

    pub fn isOpen(self: *TreeDBM) bool {
        return self.impl.open;
    }

    pub fn isWritable(self: *TreeDBM) bool {
        return self.impl.writable;
    }

    pub fn isHealthy(self: *TreeDBM) bool {
        return self.impl.healthy;
    }

    pub fn isAutoRestored(self: *TreeDBM) bool {
        return self.impl.auto_restored;
    }

    pub fn synchronize(self: *TreeDBM, io: std.Io, hard: bool) Status {
        return self.impl.synchronizeImpl(io, hard);
    }

    pub fn rebuild(self: *TreeDBM, io: std.Io) Status {
        return self.impl.rebuildImpl(io, .{}, false, false);
    }

    pub fn rebuildAdvanced(self: *TreeDBM, io: std.Io, params: TuningParameters, skip_broken_records: bool, sync_hard: bool) Status {
        return self.impl.rebuildImpl(io, params, skip_broken_records, sync_hard);
    }

    pub fn clear(self: *TreeDBM, io: std.Io) Status {
        return self.impl.clearImpl(io);
    }

    pub fn getOpaqueMetadata(self: *TreeDBM) []const u8 {
        return self.impl.mini_opaque.items;
    }

    pub fn setOpaqueMetadata(self: *TreeDBM, data: []const u8) Status {
        const copy_len = @min(data.len, OPAQUE_METADATA_SIZE);
        self.impl.mini_opaque.clearRetainingCapacity();
        self.impl.mini_opaque.appendSlice(self.impl.allocator, data[0..copy_len]) catch return Status.init(.SYSTEM_ERROR);
        return Status.init(.SUCCESS);
    }

    pub fn setUpdateLogger(self: *TreeDBM, logger: ?*UpdateLogger) void {
        self.impl.update_logger = logger;
    }

    pub fn getUpdateLogger(self: *TreeDBM) ?*UpdateLogger {
        return self.impl.update_logger;
    }

    fn getFilePathInternal(self: *TreeDBM) []const u8 {
        return self.impl.path.items;
    }

    fn getTimestampInternal(self: *TreeDBM) f64 {
        return self.impl.hash_dbm.getTimestampInternal();
    }

    fn getFileSizeInternal(self: *TreeDBM) i64 {
        return self.impl.hash_dbm.getFileSizeInternal();
    }

    fn shouldBeRebuiltInternal(self: *TreeDBM) bool {
        return self.impl.hash_dbm.shouldBeRebuiltInternal();
    }

    /// Fills `out` with the number of records. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::Count(int64_t* count).
    pub fn count(self: *TreeDBM, out: *i64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.num_records.load(.acquire);
        return Status.init(.SUCCESS);
    }

    /// Fills `out` with the file size in bytes. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetFileSize(int64_t* size).
    pub fn getFileSize(self: *TreeDBM, out: *i64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.hash_dbm.getFileSizeInternal();
        return Status.init(.SUCCESS);
    }

    /// Appends the file path to `out`. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetFilePath(std::string* path).
    pub fn getFilePath(self: *TreeDBM, out: *std.ArrayList(u8)) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.clearRetainingCapacity();
        out.appendSlice(self.impl.allocator, self.impl.path.items) catch return Status.init(.SYSTEM_ERROR);
        return Status.init(.SUCCESS);
    }

    /// Fills `out` with the modification timestamp. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetTimestamp(double* timestamp).
    pub fn getTimestamp(self: *TreeDBM, out: *f64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.hash_dbm.getTimestampInternal();
        return Status.init(.SUCCESS);
    }

    /// Sets `out` to whether a rebuild would improve performance. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::ShouldBeRebuilt(bool* tobe).
    pub fn shouldBeRebuilt(self: *TreeDBM, out: *bool) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.hash_dbm.shouldBeRebuiltInternal();
        return Status.init(.SUCCESS);
    }

    pub fn getInternalFile(self: *TreeDBM) File {
        return self.impl.hash_dbm.getInternalFile();
    }

    /// Returns the database type stored in the underlying HashDBM header.
    pub fn getDatabaseType(self: *TreeDBM) i32 {
        return self.impl.hash_dbm.getDatabaseType();
    }

    /// Sets the database type in the underlying HashDBM header.
    pub fn setDatabaseType(self: *TreeDBM, db_type: u32) Status {
        return self.impl.hash_dbm.setDatabaseType(db_type);
    }

    pub fn isOrdered(_: *TreeDBM) bool {
        return true;
    }

    pub fn getKeyComparator(self: *TreeDBM) KeyComparator {
        return self.impl.key_comparator;
    }

    /// Validates every hash-bucket chain in the underlying HashDBM storage.
    /// Matches C++ TreeDBM::ValidateHashBuckets().
    pub fn validateHashBuckets(self: *TreeDBM, io: std.Io) Status {
        return self.impl.hash_dbm.validateHashBuckets(io);
    }

    /// Scans all underlying HashDBM records for structural integrity.
    /// Pass record_base=-1 and end_offset=-1 to scan the entire record area.
    /// Matches C++ TreeDBM::ValidateRecords().
    pub fn validateRecords(self: *TreeDBM, io: std.Io, record_base: i64, end_offset: i64) Status {
        return self.impl.hash_dbm.validateRecords(io, record_base, end_offset);
    }

    pub fn append(self: *TreeDBM, io: std.Io, key: []const u8, value: []const u8, delim: []const u8) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm.ProcessorAppend{
            .status = &status,
            .value = value,
            .delim = delim,
            .allocator = self.impl.allocator,
        };
        defer proc.deinit();
        const st = self.impl.processImpl(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    /// Fetches values for each key in `keys`, inserting found entries into `records`.
    ///
    /// Both the key and value are duped into `records.allocator`. The caller is responsible
    /// for freeing the duped slices when the map is done.  The return value is SUCCESS if all
    /// keys were found, or the last non-SUCCESS status if any key was missing.  Iteration is
    /// never stopped early — the C++ `|=` semantics are preserved via Status.mergeFrom.
    pub fn getMulti(
        self: *TreeDBM,
        io: std.Io,
        keys: []const []const u8,
        records: *std.StringHashMap([]u8),
    ) Status {
        var status = Status.init(.SUCCESS);
        for (keys) |key| {
            var val_buf: std.ArrayList(u8) = .empty;
            defer val_buf.deinit(self.impl.allocator);
            const st = self.get(io, key, &val_buf);
            if (st.isOk()) {
                const duped_key = records.allocator.dupe(u8, key) catch
                    return Status.init(.SYSTEM_ERROR);
                const duped_val = records.allocator.dupe(u8, val_buf.items) catch {
                    records.allocator.free(duped_key);
                    return Status.init(.SYSTEM_ERROR);
                };
                records.put(duped_key, duped_val) catch {
                    records.allocator.free(duped_key);
                    records.allocator.free(duped_val);
                    return Status.init(.SYSTEM_ERROR);
                };
            } else {
                status.mergeFrom(st);
            }
        }
        return status;
    }

    /// Sets each key/value pair in `records`.
    ///
    /// Stops early on any error other than DUPLICATION_ERROR (matching C++ SetMulti semantics).
    pub fn setMulti(
        self: *TreeDBM,
        io: std.Io,
        records: []const [2][]const u8,
        overwrite: bool,
    ) Status {
        var status = Status.init(.SUCCESS);
        for (records) |r| {
            const st = self.set(io, r[0], r[1], overwrite, null);
            status.mergeFrom(st);
            if (!status.isOk() and status.code != .DUPLICATION_ERROR) break;
        }
        return status;
    }

    /// Removes each key in `keys`.
    ///
    /// Stops early on any error other than NOT_FOUND_ERROR (matching C++ RemoveMulti semantics).
    pub fn removeMulti(self: *TreeDBM, io: std.Io, keys: []const []const u8) Status {
        var status = Status.init(.SUCCESS);
        for (keys) |key| {
            const st = self.remove(io, key);
            status.mergeFrom(st);
            if (!status.isOk() and status.code != .NOT_FOUND_ERROR) break;
        }
        return status;
    }

    /// Appends to each key/value pair in `records` using `delim` as separator.
    ///
    /// Stops on the first error (matching C++ AppendMulti semantics).
    pub fn appendMulti(
        self: *TreeDBM,
        io: std.Io,
        records: []const [2][]const u8,
        delim: []const u8,
    ) Status {
        var status = Status.init(.SUCCESS);
        for (records) |r| {
            const st = self.append(io, r[0], r[1], delim);
            status.mergeFrom(st);
            if (!status.isOk()) break;
        }
        return status;
    }

    pub fn compareExchange(
        self: *TreeDBM,
        io: std.Io,
        key: []const u8,
        expected: dbm.CompareExpected,
        desired: dbm.CompareDesired,
        actual_out: ?*std.ArrayList(u8),
        found_out: ?*bool,
    ) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm.ProcessorCompareExchange{
            .status = &status,
            .expected = expected,
            .desired = desired,
            .actual_out = actual_out,
            .found_out = found_out,
            .allocator = self.impl.allocator,
        };
        const st = self.impl.processImpl(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn increment(self: *TreeDBM, io: std.Io, key: []const u8, delta: i64, current_out: ?*i64, initial: i64) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm.ProcessorIncrement{
            .status = &status,
            .delta = delta,
            .current_out = current_out,
            .initial = initial,
        };
        const st = self.impl.processImpl(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn incrementSimple(self: *TreeDBM, io: std.Io, key: []const u8, delta: i64, initial: i64) i64 {
        var result: i64 = initial;
        _ = self.increment(io, key, delta, &result, initial);
        return result;
    }

    pub fn popFirst(self: *TreeDBM, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm.ProcessorPopFirst{
            .status = &status,
            .key_out = key_out,
            .value_out = value_out,
            .allocator = self.impl.allocator,
        };
        const st = self.impl.processFirstImpl(io, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn pushLast(self: *TreeDBM, io: std.Io, value: []const u8, wtime: f64, key_out: ?*std.ArrayList(u8)) Status {
        const base: u64 = time_util.pushLastKeyBase(wtime, io);
        var seq: u64 = 0;
        while (true) : (seq += 1) {
            const ts: u64 = base +% seq;
            var key_buf: [8]u8 = undefined;
            const key = str_util.intToStrBigEndian(ts, 8, &key_buf);
            const st = self.set(io, key, value, false, null);
            if (st.code != .DUPLICATION_ERROR) {
                if (key_out) |ko| {
                    ko.clearRetainingCapacity();
                    ko.appendSlice(self.impl.allocator, key) catch return Status.init(.SYSTEM_ERROR);
                }
                return st;
            }
        }
    }

    pub fn processMulti(
        self: *TreeDBM,
        io: std.Io,
        comptime P: type,
        keys: []const []const u8,
        procs: []const *P,
        writable: bool,
    ) Status {
        var status = Status.init(.SUCCESS);
        for (keys, procs) |key, proc| {
            status.mergeFrom(self.impl.processImpl(io, key, proc, writable));
        }
        return status;
    }

    pub fn setLockTimeoutNs(self: *TreeDBM, timeout_ns: i64) void {
        // Keep private embedded hash_dbm blocking: TreeDBMImpl.mutex + leaf.mutex
        // are the externally contended locks; failing internal page loads/flushes
        // inside hash_dbm would abort tree reorganization or close mid-mutation.
        self.impl.lock_timeout_ns.store(timeout_ns, .monotonic);
    }

    pub fn getLockTimeoutNs(self: *const TreeDBM) i64 {
        return self.impl.lock_timeout_ns.load(.monotonic);
    }

    pub fn clearWithPolicy(self: *TreeDBM, io: std.Io, policy: thread_util.LockPolicy) Status {
        return self.impl.clearImplWithPolicy(io, policy);
    }

    pub fn synchronizeWithPolicy(self: *TreeDBM, io: std.Io, hard: bool, policy: thread_util.LockPolicy) Status {
        return self.impl.synchronizeImplWithPolicy(io, hard, policy);
    }

    pub fn rebuildWithPolicy(self: *TreeDBM, io: std.Io, policy: thread_util.LockPolicy) Status {
        return self.impl.rebuildImplWithPolicy(io, .{}, false, false, policy);
    }

    pub fn inspect(self: *TreeDBM, allocator: std.mem.Allocator, io: std.Io) !std.ArrayList([2][]u8) {
        try thread_util.acquireRwLockShared(&self.impl.mutex, io, self.impl.lockPolicy(io));
        defer self.impl.mutex.unlockShared(io);

        var list: std.ArrayList([2][]u8) = .empty;
        errdefer {
            for (list.items) |pair| {
                allocator.free(pair[0]);
                allocator.free(pair[1]);
            }
            list.deinit(allocator);
        }
        const add = struct {
            fn call(lst: *std.ArrayList([2][]u8), alloc: std.mem.Allocator, k: []const u8, v: []const u8) !void {
                const kd = try alloc.dupe(u8, k);
                errdefer alloc.free(kd);
                const vd = try alloc.dupe(u8, v);
                errdefer alloc.free(vd);
                try lst.append(alloc, .{ kd, vd });
            }
        }.call;
        try add(&list, allocator, "class", "TreeDBM");
        if (self.impl.open) {
            try add(&list, allocator, "healthy", if (self.impl.healthy) "true" else "false");
            try add(&list, allocator, "auto_restored", if (self.impl.auto_restored) "true" else "false");
            try add(&list, allocator, "path", self.impl.path.items);
            const nr = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.num_records.load(.acquire)});
            defer allocator.free(nr);
            try add(&list, allocator, "num_records", nr);
            const eds = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.eff_data_size.load(.acquire)});
            defer allocator.free(eds);
            try add(&list, allocator, "eff_data_size", eds);
            const root_id_s = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.root_id});
            defer allocator.free(root_id_s);
            try add(&list, allocator, "root_id", root_id_s);
            const first_id_s = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.first_id});
            defer allocator.free(first_id_s);
            try add(&list, allocator, "first_id", first_id_s);
            const last_id_s = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.last_id});
            defer allocator.free(last_id_s);
            try add(&list, allocator, "last_id", last_id_s);
            const nl = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.num_leaf_nodes});
            defer allocator.free(nl);
            try add(&list, allocator, "num_leaf_nodes", nl);
            const ni = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.num_inner_nodes});
            defer allocator.free(ni);
            try add(&list, allocator, "num_inner_nodes", ni);
            const tl = try std.fmt.allocPrint(allocator, "{d}", .{@max(@as(i32, 1), self.impl.tree_level + 1)});
            defer allocator.free(tl);
            try add(&list, allocator, "tree_level", tl);
            const mps = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.max_page_size});
            defer allocator.free(mps);
            try add(&list, allocator, "max_page_size", mps);
            const mb = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.max_branches});
            defer allocator.free(mb);
            try add(&list, allocator, "max_branches", mb);
            const mcp = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.max_cached_pages});
            defer allocator.free(mcp);
            try add(&list, allocator, "max_cached_pages", mcp);
            const kc_name: []const u8 = if (self.impl.key_comparator == lib_common.lexicalKeyComparator)
                "LexicalKeyComparator"
            else if (self.impl.key_comparator == lib_common.lexicalCaseKeyComparator)
                "LexicalCaseKeyComparator"
            else if (self.impl.key_comparator == lib_common.decimalKeyComparator)
                "DecimalKeyComparator"
            else if (self.impl.key_comparator == lib_common.hexadecimalKeyComparator)
                "HexadecimalKeyComparator"
            else if (self.impl.key_comparator == lib_common.realNumberKeyComparator)
                "RealNumberKeyComparator"
            else if (self.impl.key_comparator == lib_common.signedBigEndianKeyComparator)
                "SignedBigEndianKeyComparator"
            else if (self.impl.key_comparator == lib_common.floatBigEndianKeyComparator)
                "FloatBigEndianKeyComparator"
            else if (self.impl.key_comparator == lib_common.pairLexicalKeyComparator)
                "PairLexicalKeyComparator"
            else if (self.impl.key_comparator == lib_common.pairLexicalCaseKeyComparator)
                "PairLexicalCaseKeyComparator"
            else if (self.impl.key_comparator == lib_common.pairDecimalKeyComparator)
                "PairDecimalKeyComparator"
            else if (self.impl.key_comparator == lib_common.pairHexadecimalKeyComparator)
                "PairHexadecimalKeyComparator"
            else if (self.impl.key_comparator == lib_common.pairRealNumberKeyComparator)
                "PairRealNumberKeyComparator"
            else if (self.impl.key_comparator == lib_common.pairSignedBigEndianKeyComparator)
                "PairSignedBigEndianKeyComparator"
            else if (self.impl.key_comparator == lib_common.pairFloatBigEndianKeyComparator)
                "PairFloatBigEndianKeyComparator"
            else
                "custom";
            try add(&list, allocator, "key_comparator", kc_name);

            // Append renamed entries from the underlying HashDBM inspect output.
            var hash_list = try self.impl.hash_dbm.inspect(allocator, io);
            defer {
                for (hash_list.items) |pair| {
                    allocator.free(pair[0]);
                    allocator.free(pair[1]);
                }
                hash_list.deinit(allocator);
            }
            for (hash_list.items) |pair| {
                const hk = pair[0];
                const hv = pair[1];
                const renamed: ?[]const u8 = if (std.mem.eql(u8, hk, "class"))
                    null
                else if (std.mem.eql(u8, hk, "path"))
                    null
                else if (std.mem.eql(u8, hk, "num_buckets"))
                    "hash_num_buckets"
                else if (std.mem.eql(u8, hk, "num_records"))
                    "hash_num_records"
                else if (std.mem.eql(u8, hk, "eff_data_size"))
                    "hash_eff_data_size"
                else
                    hk;
                if (renamed) |rk| {
                    try add(&list, allocator, rk, hv);
                }
            }
        }
        return list;
    }

    /// Make a cursor; caller must call `cursor.deinit()` when done.
    pub fn makeCursor(self: *TreeDBM, io: std.Io) !Cursor {
        const it = try self.impl.allocator.create(TreeDBMIteratorImpl);
        errdefer self.impl.allocator.destroy(it);
        it.* = .{
            .dbm_impl = self.impl,
            .key_buf = undefined,
            .key_heap = null,
            .key_size = 0,
            .leaf_id = 0,
            .allocator = self.impl.allocator,
        };
        try thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io));
        defer self.impl.mutex.unlock(io);
        try self.impl.iterators.append(self.impl.allocator, it);
        return Cursor{ .impl = it, .dbm_impl = self.impl };
    }

    // -----------------------------------------------------------------------
    // Static methods (Phase 5.3)
    // -----------------------------------------------------------------------

    /// Parses tree structural metadata from the HashDBM opaque_metadata field.
    /// meta_buf must be at least HashDBM.OPAQUE_METADATA_SIZE (64) bytes.
    /// Matches C++ TreeDBM::ParseMetadata().
    pub fn parseMetadata(
        meta_buf: []const u8,
        num_records_out: *i64,
        eff_data_size_out: *i64,
        root_id_out: *i64,
        first_id_out: *i64,
        last_id_out: *i64,
        num_leaf_nodes_out: *i64,
        num_inner_nodes_out: *i64,
        max_page_size_out: *i32,
        max_branches_out: *i32,
        tree_level_out: *i32,
        key_comp_type_out: *i32,
        mini_opaque_out: *[OPAQUE_METADATA_SIZE]u8,
    ) Status {
        if (meta_buf.len < dbm_hash.OPAQUE_METADATA_SIZE)
            return Status.initMsg(.BROKEN_DATA_ERROR, "missing metadata");
        if (!std.mem.eql(u8, meta_buf[0..3], META_MAGIC))
            return Status.initMsg(.BROKEN_DATA_ERROR, "bad magic data");
        num_records_out.* = readFixNum(meta_buf[META_OFFSET_NUM_RECORDS..], 6);
        eff_data_size_out.* = readFixNum(meta_buf[META_OFFSET_EFF_DATA_SIZE..], 6);
        root_id_out.* = readFixNum(meta_buf[META_OFFSET_ROOT_ID..], 6);
        first_id_out.* = readFixNum(meta_buf[META_OFFSET_FIRST_ID..], 6);
        last_id_out.* = readFixNum(meta_buf[META_OFFSET_LAST_ID..], 6);
        num_leaf_nodes_out.* = readFixNum(meta_buf[META_OFFSET_NUM_LEAF_NODES..], 6);
        num_inner_nodes_out.* = readFixNum(meta_buf[META_OFFSET_NUM_INNER_NODES..], 6);
        max_page_size_out.* = @intCast(readFixNum(meta_buf[META_OFFSET_MAX_PAGE_SIZE..], 3));
        max_branches_out.* = @intCast(readFixNum(meta_buf[META_OFFSET_MAX_BRANCHES..], 3));
        tree_level_out.* = meta_buf[META_OFFSET_TREE_LEVEL];
        key_comp_type_out.* = meta_buf[META_OFFSET_KEY_COMPARATOR];
        const avail = meta_buf.len - META_OFFSET_OPAQUE;
        const mini_len = @min(OPAQUE_METADATA_SIZE, avail);
        @memset(mini_opaque_out, 0);
        @memcpy(mini_opaque_out[0..mini_len], meta_buf[META_OFFSET_OPAQUE .. META_OFFSET_OPAQUE + mini_len]);
        return Status.init(.SUCCESS);
    }

    /// Restores a broken TreeDBM by rebuilding from a (possibly restored) source file.
    /// Matches C++ TreeDBM::RestoreDatabase().
    pub fn restoreDatabase(
        allocator: std.mem.Allocator,
        io: std.Io,
        old_path: []const u8,
        new_path: []const u8,
        end_offset: i64,
        cipher_key: []const u8,
    ) Status {
        _ = cipher_key;
        // Use sentinel values to distinguish "skip hash restore" from normal end_offset.
        const min_i64 = std.math.minInt(i64);
        const max_i64 = std.math.maxInt(i64);
        const skip_hash_restore = (end_offset == min_i64 or end_offset == max_i64);

        if (!skip_hash_restore) {
            // First restore the hash layer to a temporary path, then rebuild the tree from it.
            const tmp_path = allocator.alloc(u8, new_path.len + 16) catch return Status.init(.SYSTEM_ERROR);
            defer allocator.free(tmp_path);
            const filled = std.fmt.bufPrint(tmp_path, "{s}.tmp.restore", .{new_path}) catch
                return Status.init(.SYSTEM_ERROR);
            const hash_end: i64 = end_offset;
            const st = HashDBM.restoreDatabase(allocator, io, old_path, filled, hash_end, "");
            if (!st.isOk()) return st;
            const st2 = rebuildTreeFromHashFile(allocator, io, filled, new_path);
            // Clean up temp file regardless of rebuild outcome.
            file_mod.deleteFileAbsolute(filled);
            return st2;
        }

        return rebuildTreeFromHashFile(allocator, io, old_path, new_path);
    }

    fn rebuildTreeFromHashFile(
        allocator: std.mem.Allocator,
        io: std.Io,
        src_path: []const u8,
        new_path: []const u8,
    ) Status {
        // Open source as a TreeDBM to iterate user-visible records.
        const src_sf = file_mod.StdFile.create(allocator) catch return Status.init(.SYSTEM_ERROR);
        var src_db = TreeDBM.init(src_sf.asFile(), allocator) catch {
            src_sf.asFile().deinit(allocator);
            return Status.init(.SYSTEM_ERROR);
        };
        defer src_db.deinit(io);
        {
            const st = src_db.open(io, src_path, false, .{ .no_lock = true }); // restore source; may be broken/unlocked
            if (!st.isOk()) return st;
        }

        // Read tuning parameters from source metadata.
        const src_opaque = src_db.impl.hash_dbm.getOpaqueMetadata();
        var nr: i64 = 0;
        var eds: i64 = 0;
        var root_id: i64 = 0;
        var first_id: i64 = 0;
        var last_id: i64 = 0;
        var nleaf: i64 = 0;
        var ninner: i64 = 0;
        var max_page: i32 = DEFAULT_MAX_PAGE_SIZE;
        var max_branches: i32 = DEFAULT_MAX_BRANCHES;
        var tree_level: i32 = 0;
        var kc_type: i32 = 0;
        var mini_op: [OPAQUE_METADATA_SIZE]u8 = @splat(0);
        var opaque_buf: [dbm_hash.OPAQUE_METADATA_SIZE]u8 = @splat(0);
        @memcpy(opaque_buf[0..@min(src_opaque.len, dbm_hash.OPAQUE_METADATA_SIZE)], src_opaque[0..@min(src_opaque.len, dbm_hash.OPAQUE_METADATA_SIZE)]);
        _ = TreeDBM.parseMetadata(&opaque_buf, &nr, &eds, &root_id, &first_id, &last_id, &nleaf, &ninner, &max_page, &max_branches, &tree_level, &kc_type, &mini_op);

        // Create destination TreeDBM.
        const new_sf = file_mod.StdFile.create(allocator) catch return Status.init(.SYSTEM_ERROR);
        var new_db = TreeDBM.init(new_sf.asFile(), allocator) catch {
            new_sf.asFile().deinit(allocator);
            return Status.init(.SYSTEM_ERROR);
        };
        defer new_db.deinit(io);
        {
            const params = TuningParameters{
                .max_page_size = if (max_page > 0) max_page else DEFAULT_MAX_PAGE_SIZE,
                .max_branches = if (max_branches > 0) max_branches else DEFAULT_MAX_BRANCHES,
            };
            const st = new_db.openAdvanced(io, new_path, true, .{ .truncate = true }, params);
            if (!st.isOk()) return st;
        }

        // Copy all user records from source to destination.
        var iter = src_db.makeCursor(io) catch return Status.init(.SYSTEM_ERROR);
        defer iter.deinit(io);
        _ = iter.first(io);
        while (true) {
            var key_list: std.ArrayList(u8) = .empty;
            defer key_list.deinit(allocator);
            var val_list: std.ArrayList(u8) = .empty;
            defer val_list.deinit(allocator);
            const st_get = iter.get(io, &key_list, &val_list);
            if (!st_get.isOk()) break;
            _ = new_db.set(io, key_list.items, val_list.items, true, null);
            _ = iter.next(io);
        }

        return new_db.close(io);
    }

    // -----------------------------------------------------------------------
    // Phase 6: Base class methods
    // -----------------------------------------------------------------------

    /// Creates a new heap-allocated TreeDBM instance.
    pub fn makeDbm(allocator: std.mem.Allocator) !*TreeDBM {
        const sf = try file_mod.StdFile.create(allocator);
        const new_dbm = try allocator.create(TreeDBM);
        errdefer allocator.destroy(new_dbm);
        new_dbm.* = TreeDBM.init(sf.asFile(), allocator) catch |e| {
            // asFile() transfers ownership, so deinit through the File interface.
            sf.asFile().deinit(allocator);
            return e;
        };
        return new_dbm;
    }

    /// Returns the record count or -1 when not open. Matches C++ DBM::CountSimple().
    pub fn countSimple(self: *TreeDBM) i64 {
        if (!self.impl.open) return -1;
        return self.impl.num_records.load(.acquire);
    }

    /// Returns the file size in bytes or -1 when not open. Matches C++ DBM::GetFileSizeSimple().
    pub fn getFileSizeSimple(self: *TreeDBM) i64 {
        if (!self.impl.open) return -1;
        return self.impl.hash_dbm.getFileSizeInternal();
    }

    /// Returns the file path or "" when not open. Matches C++ DBM::GetFilePathSimple().
    pub fn getFilePathSimple(self: *TreeDBM) []const u8 {
        if (!self.impl.open) return "";
        return self.impl.path.items;
    }

    /// Returns the timestamp or NaN when not open. Matches C++ DBM::GetTimestampSimple().
    pub fn getTimestampSimple(self: *TreeDBM) f64 {
        if (!self.impl.open) return std.math.nan(f64);
        return self.impl.hash_dbm.getTimestampInternal();
    }

    /// Returns whether a rebuild would improve performance, or false when not open.
    /// Matches C++ DBM::ShouldBeRebuiltSimple().
    pub fn shouldBeRebuiltSimple(self: *TreeDBM) bool {
        if (!self.impl.open) return false;
        return self.impl.hash_dbm.shouldBeRebuiltInternal();
    }

    /// Copies the database file to dest_path, optionally syncing first.
    pub fn copyFileData(self: *TreeDBM, io: std.Io, dest_path: []const u8, sync_hard: bool) Status {
        if (!self.isOpen()) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (sync_hard) {
            const st = self.synchronize(io, true);
            if (!st.isOk()) return st;
        }
        const src_path = self.getFilePathInternal();
        if (src_path.len == 0) return Status.initMsg(.PRECONDITION_ERROR, "no file path");
        file_mod.copyFileAbsolute(src_path, dest_path) catch
            return Status.initMsg(.SYSTEM_ERROR, "copy file failed");
        return Status.init(.SUCCESS);
    }

    /// Renames a key. Reads old value, sets under new_key, removes old_key unless copying=true.
    pub fn rekey(self: *TreeDBM, io: std.Io, old_key: []const u8, new_key: []const u8, overwrite: bool, copying: bool) Status {
        if (!self.isOpen() or !self.isWritable())
            return Status.initMsg(.PRECONDITION_ERROR, "not writable");

        var value_list: std.ArrayList(u8) = .empty;
        defer value_list.deinit(self.impl.allocator);

        const st_get = self.get(io, old_key, &value_list);
        if (!st_get.isOk()) return st_get;

        const st_set = self.set(io, new_key, value_list.items, overwrite, null);
        if (!st_set.isOk()) return st_set;

        if (!copying) {
            _ = self.remove(io, old_key);
        }
        return Status.init(.SUCCESS);
    }

    /// Exports all records from this DBM to dest (any DBM with a set() method).
    pub fn export_(self: *TreeDBM, io: std.Io, dest: anytype) Status {
        var iter = self.makeCursor(io) catch |err| return switch (err) {
            error.WouldBlock, error.TimedOut => |le| thread_util.lockErrorToStatus(le),
            else => Status.init(.SYSTEM_ERROR),
        };
        defer iter.deinit(io);
        var st = iter.first(io);
        if (st.code == .NOT_FOUND_ERROR) return Status.init(.SUCCESS);
        if (!st.isOk()) return st;
        while (true) {
            var key_list: std.ArrayList(u8) = .empty;
            defer key_list.deinit(self.impl.allocator);
            var val_list: std.ArrayList(u8) = .empty;
            defer val_list.deinit(self.impl.allocator);
            const st_get = iter.get(io, &key_list, &val_list);
            if (st_get.code == .NOT_FOUND_ERROR) break;
            if (!st_get.isOk()) return st_get;
            const st_set = dest.set(io, key_list.items, val_list.items, true, null);
            if (!st_set.isOk()) return st_set;
            st = iter.next(io);
            if (st.code == .NOT_FOUND_ERROR) break;
            if (!st.isOk()) return st;
        }
        return Status.init(.SUCCESS);
    }

    /// Checks multiple expected conditions then applies multiple desired changes.
    pub fn compareExchangeMulti(
        self: *TreeDBM,
        io: std.Io,
        expected: []const dbm.CompareExpectedEntry,
        desired: []const dbm.CompareDesiredEntry,
    ) Status {
        for (expected) |cond| {
            var val_list: std.ArrayList(u8) = .empty;
            defer val_list.deinit(self.impl.allocator);
            const get_st = self.get(io, cond.key, &val_list);
            switch (cond.value) {
                .absent => {
                    if (get_st.isOk()) return Status.init(.INFEASIBLE_ERROR);
                    if (get_st.code != .NOT_FOUND_ERROR) return get_st;
                },
                .any => {
                    if (get_st.code == .NOT_FOUND_ERROR) return Status.init(.INFEASIBLE_ERROR);
                    if (!get_st.isOk()) return get_st;
                },
                .exact => |exp_val| {
                    if (get_st.code == .NOT_FOUND_ERROR) return Status.init(.INFEASIBLE_ERROR);
                    if (!get_st.isOk()) return get_st;
                    if (!std.mem.eql(u8, val_list.items, exp_val)) return Status.init(.INFEASIBLE_ERROR);
                },
            }
        }
        for (desired) |change| {
            switch (change.value) {
                .remove => {
                    const st = self.remove(io, change.key);
                    if (!st.isOk() and st.code != .NOT_FOUND_ERROR) return st;
                },
                .set => |new_val| {
                    const st = self.set(io, change.key, new_val, true, null);
                    if (!st.isOk()) return st;
                },
                .noop => {},
            }
        }
        return Status.init(.SUCCESS);
    }

    // -----------------------------------------------------------------------
    // Cursor (public wrapper around TreeDBMIteratorImpl)
    // -----------------------------------------------------------------------

    pub const Cursor = struct {
        impl: *TreeDBMIteratorImpl,
        dbm_impl: *TreeDBMImpl,

        pub fn deinit(self: *Cursor, io: std.Io) void {
            // If close() has run on the DBM, it nulled `impl.dbm_impl` and
            // cleared the iterators list. In that case we must NOT touch
            // `self.dbm_impl.iterators` (which may be mid-teardown in
            // TreeDBMImpl.deinit, or freed if the DBM has been deinited),
            // we only need to free the impl.
            if (self.impl.dbm_impl != null) {
                self.dbm_impl.mutex.lockUncancelable(io);
                // Unregister from dbm_impl's iterator list.
                for (self.dbm_impl.iterators.items, 0..) |it, i| {
                    if (it == self.impl) {
                        _ = self.dbm_impl.iterators.orderedRemove(i);
                        break;
                    }
                }
                self.dbm_impl.mutex.unlock(io);
            }
            self.impl.deinit();
        }

        pub fn first(self: *Cursor, io: std.Io) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
            return iterSetPositionFirst(io, self.impl, policy) catch Status.init(.SYSTEM_ERROR);
        }

        pub fn last(self: *Cursor, io: std.Io) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
            return iterSetPositionLast(io, self.impl, policy) catch Status.init(.SYSTEM_ERROR);
        }

        pub fn jump(self: *Cursor, io: std.Io, key: []const u8) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
            return iterJump(io, self.impl, key, policy) catch Status.init(.SYSTEM_ERROR);
        }

        pub fn jumpLower(self: *Cursor, io: std.Io, key: []const u8, inclusive: bool) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
            return iterJumpLower(io, self.impl, key, inclusive, policy) catch Status.init(.SYSTEM_ERROR);
        }

        pub fn jumpUpper(self: *Cursor, io: std.Io, key: []const u8, inclusive: bool) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
            return iterJumpUpper(io, self.impl, key, inclusive, policy) catch Status.init(.SYSTEM_ERROR);
        }

        pub fn next(self: *Cursor, io: std.Io) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            // As C++ Next/Previous: an unpositioned cursor is NOT_FOUND; a
            // positioned one needs an open database.
            if (self.impl.keySlice() == null) return Status.init(.NOT_FOUND_ERROR);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
            return iterNext(io, self.impl, policy) catch Status.init(.SYSTEM_ERROR);
        }

        pub fn previous(self: *Cursor, io: std.Io) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            // As C++ Next/Previous: an unpositioned cursor is NOT_FOUND; a
            // positioned one needs an open database.
            if (self.impl.keySlice() == null) return Status.init(.NOT_FOUND_ERROR);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened database");
            return iterPrevious(io, self.impl, policy) catch Status.init(.SYSTEM_ERROR);
        }

        pub fn get(self: *Cursor, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            return iterGetCurrent(io, self.impl, key_out, value_out, policy);
        }

        pub fn set(self: *Cursor, io: std.Io, value: []const u8, old_key: ?*std.ArrayList(u8), old_value: ?*std.ArrayList(u8)) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const SetProc = struct {
                value: []const u8,
                old_key: ?*std.ArrayList(u8),
                old_value: ?*std.ArrayList(u8),
                allocator: Allocator,
                status: Status = Status.init(.SUCCESS),
                pub fn processFull(p: *@This(), key: []const u8, val: []const u8) RecordAction {
                    if (p.old_key) |ok| {
                        ok.clearRetainingCapacity();
                        ok.appendSlice(p.allocator, key) catch {
                            p.status = Status.init(.SYSTEM_ERROR);
                            return .noop;
                        };
                    }
                    if (p.old_value) |ov| {
                        ov.clearRetainingCapacity();
                        ov.appendSlice(p.allocator, val) catch {
                            p.status = Status.init(.SYSTEM_ERROR);
                            return .noop;
                        };
                    }
                    return RecordAction{ .set = p.value };
                }
                pub fn processEmpty(p: *@This(), _: []const u8) RecordAction {
                    p.status = Status.init(.NOT_FOUND_ERROR);
                    return .noop;
                }
            };
            const alloc = dbm_impl.allocator;
            var proc = SetProc{ .value = value, .old_key = old_key, .old_value = old_value, .allocator = alloc };
            const st = self.process(io, &proc, true);
            if (!st.isOk()) return st;
            return proc.status;
        }

        pub fn remove(self: *Cursor, io: std.Io, old_key: ?*std.ArrayList(u8), old_value: ?*std.ArrayList(u8)) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const RemoveProc = struct {
                old_key: ?*std.ArrayList(u8),
                old_value: ?*std.ArrayList(u8),
                allocator: Allocator,
                status: Status = Status.init(.SUCCESS),
                pub fn processFull(p: *@This(), key: []const u8, val: []const u8) RecordAction {
                    if (p.old_key) |ok| {
                        ok.clearRetainingCapacity();
                        ok.appendSlice(p.allocator, key) catch {
                            p.status = Status.init(.SYSTEM_ERROR);
                            return .noop;
                        };
                    }
                    if (p.old_value) |ov| {
                        ov.clearRetainingCapacity();
                        ov.appendSlice(p.allocator, val) catch {
                            p.status = Status.init(.SYSTEM_ERROR);
                            return .noop;
                        };
                    }
                    return .remove;
                }
                pub fn processEmpty(p: *@This(), _: []const u8) RecordAction {
                    p.status = Status.init(.NOT_FOUND_ERROR);
                    return .noop;
                }
            };
            const alloc = dbm_impl.allocator;
            var proc = RemoveProc{ .old_key = old_key, .old_value = old_value, .allocator = alloc };
            const st = self.process(io, &proc, true);
            if (!st.isOk()) return st;
            return proc.status;
        }

        /// As C++ DBM::Iterator::Step: get the current record, then move on.
        /// A NOT_FOUND from the move is success; any other failure (e.g.
        /// INFEASIBLE under a lock timeout) is returned, so a step loop does
        /// not silently re-read the same record.
        pub fn step(self: *Cursor, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
            const st = self.get(io, key_out, value_out);
            if (!st.isOk()) return st;
            const next_st = self.next(io);
            if (next_st.code == .NOT_FOUND_ERROR) return Status.init(.SUCCESS);
            return next_st;
        }

        pub fn process(self: *Cursor, io: std.Io, proc: anytype, writable: bool) Status {
            const dbm_impl = self.impl.dbm_impl orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            const policy = dbm_impl.lockPolicy(io);
            // Each lock is held in the branch that calls iterProcess: a defer
            // inside an if-block runs when that block ends, not at return.
            if (writable) {
                // As in C++ TreeDBMIteratorImpl::Process: reorganisations queued
                // by earlier writes run first, under the exclusive lock.
                if (dbm_impl.reorg_ids.count() > 0) {
                    thread_util.acquireRwLock(&dbm_impl.mutex, io, policy) catch |err|
                        return thread_util.lockErrorToStatus(err);
                    const pre_st = dbm_impl.checkWritable();
                    if (!pre_st.isOk()) {
                        dbm_impl.mutex.unlock(io);
                        return pre_st;
                    }
                    const reorg_st = dbm_impl.reorganizeTree(io);
                    dbm_impl.mutex.unlock(io);
                    if (!reorg_st.isOk()) return reorg_st;
                }
                // Shared, as C++: the reorganisation queue guards itself.
                thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                    return thread_util.lockErrorToStatus(err);
                defer dbm_impl.mutex.unlockShared(io);
                const pre_st = dbm_impl.checkWritable();
                if (!pre_st.isOk()) return pre_st;
                return iterProcess(io, self.impl, proc, true, policy);
            }
            thread_util.acquireRwLockShared(&dbm_impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm_impl.mutex.unlockShared(io);
            if (!dbm_impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
            return iterProcess(io, self.impl, proc, false, policy);
        }
    };

    /// Entry returned by the Zig-style iterator.
    /// Both slices point into internal buffers and are invalidated on the next
    /// call to next() or deinit(). Copy them if you need the data to outlive this call.
    pub const Entry = struct {
        /// Borrowed from iterator's internal buffer.
        /// Valid only until the next call to next() or deinit().
        key: []const u8,
        /// Borrowed from iterator's internal buffer.
        /// Valid only until the next call to next() or deinit().
        value: []const u8,
    };

    /// Zig-style iterator composed on top of Cursor.
    pub const Iterator = struct {
        cursor: Cursor,
        alloc: std.mem.Allocator,
        key_buf: std.ArrayList(u8),
        value_buf: std.ArrayList(u8),
        done: bool,

        /// Advance and return the current entry, or null when exhausted.
        ///
        /// The returned slices point into internal buffers and are invalidated
        /// on the next call to next() or deinit(). Copy them if you need the
        /// data to outlive this call.
        pub fn next(self: *Iterator, io: std.Io) !?Entry {
            if (self.done) return null;

            // Fill internal buffers from the current cursor position.
            var filled = false;
            const Proc = struct {
                key_buf: *std.ArrayList(u8),
                val_buf: *std.ArrayList(u8),
                alloc: std.mem.Allocator,
                filled: *bool,

                oom: bool = false,
                pub fn processFull(p: *@This(), key: []const u8, val: []const u8) RecordAction {
                    p.key_buf.clearRetainingCapacity();
                    p.val_buf.clearRetainingCapacity();
                    p.key_buf.appendSlice(p.alloc, key) catch {
                        p.oom = true;
                        return .noop;
                    };
                    p.val_buf.appendSlice(p.alloc, val) catch {
                        p.oom = true;
                        return .noop;
                    };
                    p.filled.* = true;
                    return .noop;
                }

                pub fn processEmpty(p: *@This(), _: []const u8) RecordAction {
                    _ = p;
                    return .noop;
                }
            };
            var proc = Proc{
                .key_buf = &self.key_buf,
                .val_buf = &self.value_buf,
                .alloc = self.alloc,
                .filled = &filled,
            };
            const st = self.cursor.process(io, &proc, false);
            if (proc.oom) return error.OutOfMemory;
            if (st.code == .INFEASIBLE_ERROR) return error.Infeasible;
            if (!st.isOk() and st.code != .NOT_FOUND_ERROR) return error.SystemError;

            if (!filled) {
                self.done = true;
                return null;
            }

            // Advance cursor. If it reaches the end, mark done so the next
            // call returns null rather than re-reading the last record.
            const next_st = self.cursor.next(io);
            if (next_st.code == .INFEASIBLE_ERROR) return error.Infeasible;
            if (!next_st.isOk()) self.done = true;

            return Entry{
                .key = self.key_buf.items,
                .value = self.value_buf.items,
            };
        }

        /// Release internal buffers and the underlying cursor.
        pub fn deinit(self: *Iterator, io: std.Io) void {
            self.key_buf.deinit(self.alloc);
            self.value_buf.deinit(self.alloc);
            self.cursor.deinit(io);
        }
    };

    /// Return a Zig-style iterator positioned at the first record.
    /// The caller must call deinit() when done.
    pub fn iterate(self: *TreeDBM, alloc: std.mem.Allocator, io: std.Io) !Iterator {
        var cursor = try self.makeCursor(io);
        errdefer cursor.deinit(io);
        var iter = Iterator{
            .cursor = cursor,
            .alloc = alloc,
            .key_buf = .empty,
            .value_buf = .empty,
            .done = false,
        };
        const st = iter.cursor.first(io);
        if (st.code == .INFEASIBLE_ERROR) return error.Infeasible;
        if (!st.isOk()) iter.done = true;
        return iter;
    }

    /// Return a Zig-style iterator positioned at the first record >= key.
    /// The caller must call deinit() when done.
    pub fn iterateFrom(self: *TreeDBM, alloc: std.mem.Allocator, io: std.Io, key: []const u8) !Iterator {
        var cursor = try self.makeCursor(io);
        errdefer cursor.deinit(io);
        var iter = Iterator{
            .cursor = cursor,
            .alloc = alloc,
            .key_buf = .empty,
            .value_buf = .empty,
            .done = false,
        };
        const st = iter.cursor.jump(io, key);
        if (st.code == .INFEASIBLE_ERROR) return error.Infeasible;
        if (!st.isOk()) iter.done = true;
        return iter;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn openTestDB(tmp_path: []const u8, params: TuningParameters) !TreeDBM {
    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    errdefer db.deinit(std.testing.io);
    const st = db.openAdvanced(std.testing.io, tmp_path, true, .{ .truncate = true }, params);
    try testing.expect(st.isOk());
    return db;
}

test "TreeDBM: overwrite and duplication" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "overwrite.tkt");
    var db = try openTestDB(tmp, .{});
    defer db.deinit(std.testing.io);

    try testing.expect(db.set(std.testing.io, "k", "v1", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "k", "v2", true, null).isOk());

    var val = ArrayList(u8).empty;
    defer val.deinit(testing.allocator);
    try testing.expect(db.get(std.testing.io, "k", &val).isOk());
    try testing.expectEqualStrings("v2", val.items);

    try testing.expectEqual(Code.DUPLICATION_ERROR, db.set(std.testing.io, "k", "v3", false, null).code);
    try testing.expect(db.get(std.testing.io, "k", &val).isOk());
    try testing.expectEqualStrings("v2", val.items);
}

test "TreeDBM: sequential insertion and forward scan" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "seq.tkt");
    var db = try openTestDB(tmp, .{ .max_page_size = 512, .max_branches = 4 });
    defer db.deinit(std.testing.io);

    const N = 200;
    var key_buf: [32]u8 = undefined;
    var val_buf: [32]u8 = undefined;
    for (0..N) |i| {
        const k = std.fmt.bufPrint(&key_buf, "key{d:04}", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&val_buf, "val{d:04}", .{i}) catch unreachable;
        try testing.expect(db.set(std.testing.io, k, v, true, null).isOk());
    }
    try testing.expectEqual(@as(i64, N), db.countSimple());

    // Every record in key order, across the leaves of a two-level tree.
    var it = try db.makeCursor(std.testing.io);
    defer it.deinit(std.testing.io);
    try testing.expect(it.first(std.testing.io).isOk());
    var k = ArrayList(u8).empty;
    defer k.deinit(testing.allocator);
    var v = ArrayList(u8).empty;
    defer v.deinit(testing.allocator);
    for (0..N) |i| {
        try testing.expect(it.get(std.testing.io, &k, &v).isOk());
        try testing.expectEqualStrings(std.fmt.bufPrint(&key_buf, "key{d:04}", .{i}) catch unreachable, k.items);
        try testing.expectEqualStrings(std.fmt.bufPrint(&val_buf, "val{d:04}", .{i}) catch unreachable, v.items);
        const st = it.next(std.testing.io);
        if (i + 1 < N) try testing.expect(st.isOk());
    }
    try testing.expectEqual(Code.NOT_FOUND_ERROR, it.get(std.testing.io, null, null).code);
}

test "TreeDBM: reverse scan" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "rev.tkt");
    var db = try openTestDB(tmp, .{ .max_page_size = 512, .max_branches = 4 });
    defer db.deinit(std.testing.io);

    const N = 50;
    var key_buf: [32]u8 = undefined;
    var val_buf: [32]u8 = undefined;
    for (0..N) |i| {
        const k = std.fmt.bufPrint(&key_buf, "key{d:04}", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&val_buf, "val{d:04}", .{i}) catch unreachable;
        try testing.expect(db.set(std.testing.io, k, v, true, null).isOk());
    }

    // Every record in reverse key order.
    var it = try db.makeCursor(std.testing.io);
    defer it.deinit(std.testing.io);
    try testing.expect(it.last(std.testing.io).isOk());
    var k = ArrayList(u8).empty;
    defer k.deinit(testing.allocator);
    var v = ArrayList(u8).empty;
    defer v.deinit(testing.allocator);
    var i: usize = N;
    while (i > 0) {
        i -= 1;
        try testing.expect(it.get(std.testing.io, &k, &v).isOk());
        try testing.expectEqualStrings(std.fmt.bufPrint(&key_buf, "key{d:04}", .{i}) catch unreachable, k.items);
        try testing.expectEqualStrings(std.fmt.bufPrint(&val_buf, "val{d:04}", .{i}) catch unreachable, v.items);
        const st = it.previous(std.testing.io);
        if (i > 0) try testing.expect(st.isOk());
    }
    try testing.expectEqual(Code.NOT_FOUND_ERROR, it.get(std.testing.io, null, null).code);
}

test "TreeDBM: jump iterator" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "jump.tkt");
    var db = try openTestDB(tmp, .{});
    defer db.deinit(std.testing.io);

    try testing.expect(db.set(std.testing.io, "a", "1", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "c", "3", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "e", "5", true, null).isOk());

    var it = try db.makeCursor(std.testing.io);
    defer it.deinit(std.testing.io);

    try testing.expect(it.jump(std.testing.io, "c").isOk());
    var key = ArrayList(u8).empty;
    defer key.deinit(testing.allocator);
    try testing.expect(it.get(std.testing.io, &key, null).isOk());
    try testing.expectEqualStrings("c", key.items);

    // Jump to key between existing records.
    try testing.expect(it.jump(std.testing.io, "b").isOk());
    key.clearRetainingCapacity();
    try testing.expect(it.get(std.testing.io, &key, null).isOk());
    try testing.expectEqualStrings("c", key.items);
}

test "TreeDBM: jumpLower / jumpUpper" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "bound.tkt");
    var db = try openTestDB(tmp, .{});
    defer db.deinit(std.testing.io);

    for ([_][]const u8{ "a", "c", "e", "g" }) |k| {
        try testing.expect(db.set(std.testing.io, k, k, true, null).isOk());
    }

    var it = try db.makeCursor(std.testing.io);
    defer it.deinit(std.testing.io);
    var key = ArrayList(u8).empty;
    defer key.deinit(testing.allocator);

    // jumpLower inclusive of "c" → "c"
    try testing.expect(it.jumpLower(std.testing.io, "c", true).isOk());
    key.clearRetainingCapacity();
    try testing.expect(it.get(std.testing.io, &key, null).isOk());
    try testing.expectEqualStrings("c", key.items);

    // jumpLower exclusive of "c" → "a"
    try testing.expect(it.jumpLower(std.testing.io, "c", false).isOk());
    key.clearRetainingCapacity();
    try testing.expect(it.get(std.testing.io, &key, null).isOk());
    try testing.expectEqualStrings("a", key.items);

    // jumpUpper inclusive of "c" → "c"
    try testing.expect(it.jumpUpper(std.testing.io, "c", true).isOk());
    key.clearRetainingCapacity();
    try testing.expect(it.get(std.testing.io, &key, null).isOk());
    try testing.expectEqualStrings("c", key.items);

    // jumpUpper exclusive of "c" → "e"
    try testing.expect(it.jumpUpper(std.testing.io, "c", false).isOk());
    key.clearRetainingCapacity();
    try testing.expect(it.get(std.testing.io, &key, null).isOk());
    try testing.expectEqualStrings("e", key.items);
}

test "TreeDBM: processFirst and processEach" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "process.tkt");
    var db = try openTestDB(tmp, .{});
    defer db.deinit(std.testing.io);

    try testing.expect(db.set(std.testing.io, "k1", "v1", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "k2", "v2", true, null).isOk());

    const GetFirst = struct {
        key: ArrayList(u8),
        pub fn processFull(p: *@This(), k: []const u8, _: []const u8) RecordAction {
            p.key.clearRetainingCapacity();
            p.key.appendSlice(testing.allocator, k) catch {};
            return .noop;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var gf = GetFirst{ .key = ArrayList(u8).empty };
    defer gf.key.deinit(testing.allocator);
    try testing.expect(db.processFirst(std.testing.io, &gf, false).isOk());
    try testing.expectEqualStrings("k1", gf.key.items);

    var record_count: usize = 0;
    const Counter = struct {
        count: *usize,
        pub fn processFull(p: *@This(), _: []const u8, _: []const u8) RecordAction {
            p.count.* += 1;
            return .noop;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var counter = Counter{ .count = &record_count };
    try testing.expect(db.processEach(std.testing.io, &counter, false).isOk());
    try testing.expectEqual(@as(usize, 2), record_count);
}

test "TreeDBM: clear" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "clear.tkt");
    var db = try openTestDB(tmp, .{});
    defer db.deinit(std.testing.io);

    try testing.expect(db.set(std.testing.io, "x", "y", true, null).isOk());
    try testing.expectEqual(@as(i64, 1), db.countSimple());
    try testing.expect(db.clear(std.testing.io).isOk());
    try testing.expectEqual(@as(i64, 0), db.countSimple());
}

test "TreeDBM: synchronize and reopen" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "sync.tkt");
    {
        var db = try openTestDB(tmp, .{});
        defer db.deinit(std.testing.io);
        try testing.expect(db.set(std.testing.io, "persist", "yes", true, null).isOk());
        try testing.expect(db.synchronize(std.testing.io, false).isOk());
    }
    {
        const sf2 = try file_mod.StdFile.create(testing.allocator);
        var db = try TreeDBM.init(sf2.asFile(), testing.allocator);
        defer db.deinit(std.testing.io);
        try testing.expect(db.open(std.testing.io, tmp, false, .{}).isOk());
        var val = ArrayList(u8).empty;
        defer val.deinit(testing.allocator);
        try testing.expect(db.get(std.testing.io, "persist", &val).isOk());
        try testing.expectEqualStrings("yes", val.items);
    }
}

test "TreeDBM: rebuild" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "rebuild.tkt");
    // Upstream C++ on this scenario (tq-tree/oracle.cc): Rebuild succeeds and
    // all 50 records read back, before and after reopening.
    const Check = struct {
        fn records(db: *TreeDBM) !void {
            var k: [8]u8 = undefined;
            var val = ArrayList(u8).empty;
            defer val.deinit(testing.allocator);
            for (0..50) |i| {
                const ks = std.fmt.bufPrint(&k, "k{d:04}", .{i}) catch unreachable;
                try testing.expect(db.get(std.testing.io, ks, &val).isOk());
                try testing.expectEqualStrings("v", val.items);
            }
            try testing.expectEqual(@as(i64, 50), db.countSimple());
        }
    };
    {
        var db = try openTestDB(tmp, .{});
        defer db.deinit(std.testing.io);
        for (0..50) |i| {
            var k: [8]u8 = undefined;
            const ks = std.fmt.bufPrint(&k, "k{d:04}", .{i}) catch unreachable;
            try testing.expect(db.set(std.testing.io, ks, "v", true, null).isOk());
        }
        try testing.expect(db.rebuild(std.testing.io).isOk());
        try Check.records(&db);
        try testing.expect(db.close(std.testing.io).isOk());
    }
    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(std.testing.io);
    try testing.expect(db.open(std.testing.io, tmp, false, .{}).isOk());
    try Check.records(&db);
}

test "TreeDBM: large values trigger splits" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "split.tkt");
    var db = try openTestDB(tmp, .{ .max_page_size = 256, .max_branches = 4 });
    defer db.deinit(std.testing.io);

    const long_val: *const [64]u8 = &@as([64]u8, @splat('x'));
    var key_buf: [16]u8 = undefined;
    for (0..30) |i| {
        const k = std.fmt.bufPrint(&key_buf, "key{d:03}", .{i}) catch unreachable;
        try testing.expect(db.set(std.testing.io, k, long_val, true, null).isOk());
    }
    try testing.expectEqual(@as(i64, 30), db.countSimple());
    // Verify all keys are retrievable.
    var val = ArrayList(u8).empty;
    defer val.deinit(testing.allocator);
    for (0..30) |i| {
        const k = std.fmt.bufPrint(&key_buf, "key{d:03}", .{i}) catch unreachable;
        try testing.expect(db.get(std.testing.io, k, &val).isOk());
        try testing.expectEqualStrings(long_val, val.items);
    }
}

test "TreeDBM: getDatabaseType and setDatabaseType" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "dbtype.tkt");
    {
        var db = try openTestDB(tmp, .{});
        defer db.deinit(std.testing.io);
        try testing.expectEqual(@as(i32, 0), db.getDatabaseType());
        try testing.expect(db.setDatabaseType(99).isOk());
        try testing.expectEqual(@as(i32, 99), db.getDatabaseType());
        try testing.expect(db.synchronize(std.testing.io, false).isOk());
    }
    {
        const sf2 = try file_mod.StdFile.create(testing.allocator);
        var db = try TreeDBM.init(sf2.asFile(), testing.allocator);
        defer db.deinit(std.testing.io);
        try testing.expect(db.open(std.testing.io, tmp, false, .{}).isOk());
        try testing.expectEqual(@as(i32, 99), db.getDatabaseType());
    }
}

test "TreeDBM: opaque metadata" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try tmpDbPath(&tmp_dir, &path_buf, "opaque.tkt");
    {
        var db = try openTestDB(tmp, .{});
        defer db.deinit(std.testing.io);
        try testing.expect(db.setOpaqueMetadata("hello").isOk());
        try testing.expectEqualStrings("hello", db.getOpaqueMetadata());
        try testing.expect(db.synchronize(std.testing.io, false).isOk());
    }
    {
        const sf2 = try file_mod.StdFile.create(testing.allocator);
        var db = try TreeDBM.init(sf2.asFile(), testing.allocator);
        defer db.deinit(std.testing.io);
        try testing.expect(db.open(std.testing.io, tmp, false, .{}).isOk());
        try testing.expectEqualStrings("hello\x00\x00\x00\x00\x00", db.getOpaqueMetadata());
    }
    {
        const sf3 = try file_mod.StdFile.create(testing.allocator);
        var db = try TreeDBM.init(sf3.asFile(), testing.allocator);
        defer db.deinit(std.testing.io);
        try testing.expect(db.open(std.testing.io, tmp, true, .{}).isOk());
        const ten_with_nuls = "a\x00b\x00c\x00\x00\x00\x00\x00";
        try testing.expect(db.setOpaqueMetadata(ten_with_nuls).isOk());
        try testing.expect(db.close(std.testing.io).isOk());
    }
    {
        const sf4 = try file_mod.StdFile.create(testing.allocator);
        var db = try TreeDBM.init(sf4.asFile(), testing.allocator);
        defer db.deinit(std.testing.io);
        try testing.expect(db.open(std.testing.io, tmp, false, .{}).isOk());
        try testing.expectEqualStrings("a\x00b\x00c\x00\x00\x00\x00\x00", db.getOpaqueMetadata());
    }
}

// ---------------------------------------------------------------------------
// TreeDBM lifecycle, CRUD, iterator, and UpdateLogger tests
// ---------------------------------------------------------------------------

test "TreeDBM: open/close lifecycle and isOpen" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/lifecycle.tkt", .{dir_path});

    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(std.testing.io);

    try testing.expect(!db.isOpen());
    try testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try testing.expect(db.isOpen());
    try testing.expect(db.close(std.testing.io).isOk());
    try testing.expect(!db.isOpen());
}

test "TreeDBM: set, get, remove, countSimple" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/crud.tkt", .{dir_path});

    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(std.testing.io);
    try testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try testing.expect(db.set(std.testing.io, "alpha", "one", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "beta", "two", true, null).isOk());
    try testing.expectEqual(@as(i64, 2), db.countSimple());

    var val = ArrayList(u8).empty;
    defer val.deinit(testing.allocator);
    try testing.expect(db.get(std.testing.io, "alpha", &val).isOk());
    try testing.expectEqualStrings("one", val.items);

    try testing.expect(db.get(std.testing.io, "missing", null).code == .NOT_FOUND_ERROR);

    try testing.expect(db.remove(std.testing.io, "alpha").isOk());
    try testing.expect(db.get(std.testing.io, "alpha", null).code == .NOT_FOUND_ERROR);
    try testing.expectEqual(@as(i64, 1), db.countSimple());

    try testing.expect(db.close(std.testing.io).isOk());
}

test "TreeDBM: iterator forward traversal" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/iter.tkt", .{dir_path});

    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(std.testing.io);
    try testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    // Insert keys in lexicographic order so TreeDBM preserves the sequence.
    try testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());

    var iter = try db.makeCursor(std.testing.io);
    defer iter.deinit(std.testing.io);
    try testing.expect(iter.first(std.testing.io).isOk());

    var key = ArrayList(u8).empty;
    defer key.deinit(testing.allocator);
    var value = ArrayList(u8).empty;
    defer value.deinit(testing.allocator);

    // First record.
    try testing.expect(iter.get(std.testing.io, &key, &value).isOk());
    try testing.expectEqualStrings("aaa", key.items);
    try testing.expectEqualStrings("v1", value.items);

    // Advance to second.
    try testing.expect(iter.next(std.testing.io).isOk());
    key.clearRetainingCapacity();
    value.clearRetainingCapacity();
    try testing.expect(iter.get(std.testing.io, &key, &value).isOk());
    try testing.expectEqualStrings("bbb", key.items);

    // Advance to third.
    try testing.expect(iter.next(std.testing.io).isOk());
    key.clearRetainingCapacity();
    try testing.expect(iter.get(std.testing.io, &key, null).isOk());
    try testing.expectEqualStrings("ccc", key.items);

    // Past end.
    _ = iter.next(std.testing.io);
    try testing.expect(iter.get(std.testing.io, null, null).code == .NOT_FOUND_ERROR);

    try testing.expect(db.close(std.testing.io).isOk());
}

// Mock UpdateLogger shared by TreeDBM logger tests: records every call with
// its arguments.
const TreeMockLoggerCtx = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn add(mock: *TreeMockLoggerCtx, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(mock.buf[mock.len..], fmt, args) catch @panic("mock logger buffer full");
        mock.len += out.len;
    }

    fn calls(mock: *const TreeMockLoggerCtx) []const u8 {
        return mock.buf[0..mock.len];
    }
};

fn treeMockWriteSet(ctx: *anyopaque, key: []const u8, value: []const u8) Status {
    const mock: *TreeMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.add("set({s},{s});", .{ key, value });
    return Status.init(.SUCCESS);
}

fn treeMockWriteRemove(ctx: *anyopaque, key: []const u8) Status {
    const mock: *TreeMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.add("remove({s});", .{key});
    return Status.init(.SUCCESS);
}

fn treeMockWriteClear(ctx: *anyopaque) Status {
    const mock: *TreeMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.add("clear();", .{});
    return Status.init(.SUCCESS);
}

test "TreeDBM: UpdateLogger integration" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/logger.tkt", .{dir_path});

    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(std.testing.io);
    try testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    var mock_ctx: TreeMockLoggerCtx = .{};
    var mock_logger: UpdateLogger = .{
        .ctx = @ptrCast(@alignCast(&mock_ctx)),
        .vtable = &.{
            .writeSet = treeMockWriteSet,
            .writeRemove = treeMockWriteRemove,
            .writeClear = treeMockWriteClear,
        },
    };
    db.setUpdateLogger(&mock_logger);

    // Upstream C++ on this sequence (tq-tree/oracle.cc) logs exactly
    // WriteSet(key1, val1), WriteRemove(key1), WriteSet(key2, val2) and
    // WriteClear(): nothing for the refused overwrite or the missing key.
    try testing.expect(db.set(std.testing.io, "key1", "val1", true, null).isOk());
    try testing.expectEqualStrings("set(key1,val1);", mock_ctx.calls());
    try testing.expectEqual(Code.DUPLICATION_ERROR, db.set(std.testing.io, "key1", "other", false, null).code);
    try testing.expectEqualStrings("set(key1,val1);", mock_ctx.calls());
    try testing.expect(db.remove(std.testing.io, "key1").isOk());
    try testing.expectEqualStrings("set(key1,val1);remove(key1);", mock_ctx.calls());
    try testing.expectEqual(Code.NOT_FOUND_ERROR, db.remove(std.testing.io, "missing").code);
    try testing.expectEqualStrings("set(key1,val1);remove(key1);", mock_ctx.calls());
    try testing.expect(db.set(std.testing.io, "key2", "val2", true, null).isOk());
    try testing.expect(db.clear(std.testing.io).isOk());
    try testing.expectEqualStrings("set(key1,val1);remove(key1);set(key2,val2);clear();", mock_ctx.calls());

    try testing.expect(db.close(std.testing.io).isOk());
}

test "TreeDBM.*Multi: bulk set/get/remove/append" {
    const alloc = testing.allocator;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/multi.tkt", .{dir_path});

    const sf = try file_mod.StdFile.create(alloc);
    var db = try TreeDBM.init(sf.asFile(), alloc);
    defer db.deinit(std.testing.io);
    try testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    // setMulti: insert three records.
    const pairs = [_][2][]const u8{
        .{ "key1", "val1" },
        .{ "key2", "val2" },
        .{ "key3", "val3" },
    };
    try testing.expect(db.setMulti(std.testing.io, &pairs, true).isOk());
    try testing.expectEqual(@as(i64, 3), db.countSimple());

    // getMulti: two found, one missing — status reflects the missing key.
    var records = std.StringHashMap([]u8).init(alloc);
    defer {
        var it = records.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        records.deinit();
    }
    // Upstream C++ GetMulti on the same keys: NOT_FOUND_ERROR with
    // key1=val1 and key2=val2 (tq-tree/oracle.cc).
    const get_st = db.getMulti(std.testing.io, &.{ "key1", "key2", "missing" }, &records);
    try testing.expectEqual(lib_common.Code.NOT_FOUND_ERROR, get_st.code);
    try testing.expectEqual(@as(usize, 2), records.count());
    try testing.expectEqualStrings("val1", records.get("key1") orelse "(absent)");
    try testing.expectEqualStrings("val2", records.get("key2") orelse "(absent)");

    // removeMulti: removes key1 and key2.
    try testing.expect(db.removeMulti(std.testing.io, &.{ "key1", "key2" }).isOk());
    try testing.expectEqual(@as(i64, 1), db.countSimple());

    // appendMulti: append to key3.
    const app = [_][2][]const u8{.{ "key3", "_appended" }};
    try testing.expect(db.appendMulti(std.testing.io, &app, "").isOk());

    // Verify the appended value.
    var val_buf: ArrayList(u8) = .empty;
    defer val_buf.deinit(alloc);
    try testing.expect(db.get(std.testing.io, "key3", &val_buf).isOk());
    try testing.expectEqualStrings("val3_appended", val_buf.items);

    try testing.expect(db.close(std.testing.io).isOk());
}

test "TreeDBM: Zig-style iterator iterate()" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/iter_zig.tkt", .{dir_path});

    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(std.testing.io);
    try testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try testing.expect(db.set(std.testing.io, "a", "1", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "b", "2", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "c", "3", true, null).isOk());

    var iter = try db.iterate(testing.allocator, testing.io);
    defer iter.deinit(std.testing.io);

    var count: usize = 0;
    while (try iter.next(std.testing.io)) |entry| {
        count += 1;
        if (count == 1) {
            try testing.expectEqualStrings("a", entry.key);
            try testing.expectEqualStrings("1", entry.value);
        } else if (count == 2) {
            try testing.expectEqualStrings("b", entry.key);
            try testing.expectEqualStrings("2", entry.value);
        } else if (count == 3) {
            try testing.expectEqualStrings("c", entry.key);
            try testing.expectEqualStrings("3", entry.value);
        }
    }
    try testing.expectEqual(@as(usize, 3), count);
}

test "TreeDBM: Zig-style iterator iterateFrom" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp_dir.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/iter_from_zig.tkt", .{dir_path});

    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(std.testing.io);
    try testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try testing.expect(db.set(std.testing.io, "a", "1", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "b", "2", true, null).isOk());
    try testing.expect(db.set(std.testing.io, "c", "3", true, null).isOk());

    var iter = try db.iterateFrom(testing.allocator, std.testing.io, "b");
    defer iter.deinit(std.testing.io);

    const first = try iter.next(std.testing.io);
    try testing.expect(first != null);
    try testing.expectEqualStrings("b", first.?.key);
    try testing.expectEqualStrings("2", first.?.value);

    // Demonstrate lifetime contract: copy before next() invalidates.
    const key_copy = try testing.allocator.dupe(u8, first.?.key);
    defer testing.allocator.free(key_copy);

    const second = try iter.next(std.testing.io);
    try testing.expect(second != null);
    try testing.expectEqualStrings("c", second.?.key);

    // first.?.key is now invalid, but key_copy is safe.
    try testing.expectEqualStrings("b", key_copy);

    const third = try iter.next(std.testing.io);
    try testing.expect(third == null);
}

// ---------------------------------------------------------------------------
// Tree structure and reorganisation regressions
// ---------------------------------------------------------------------------

fn tmpDbPath(tmp: *std.testing.TmpDir, buf: []u8, name: []const u8) ![]const u8 {
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &dir_buf)];
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name });
}

const TreeAudit = struct {
    /// Heir or link children that do not load.
    dangling: usize = 0,
    /// Leaves reachable from the root.
    tree_leaves: usize = 0,
    /// Leaves on the first_id..next_id chain.
    chain_leaves: usize = 0,
    /// Chain leaves that the root does not reach.
    chain_only: usize = 0,
    /// Leaves whose records exceed max_page_size.
    oversized: usize = 0,
    /// Leaves reachable from the root that hold no record.
    empty_leaves: usize = 0,
    max_leaf_page: i32 = 0,

    fn isConsistent(a: TreeAudit) bool {
        return a.dangling == 0 and a.chain_only == 0 and a.tree_leaves == a.chain_leaves;
    }
};

/// Walks every inner page from the root and the leaf chain from first_id, and
/// checks that they describe the same set of leaves.
fn auditTree(db: *TreeDBM) !TreeAudit {
    const impl = db.impl;
    const io = std.testing.io;
    const alloc = testing.allocator;
    var out = TreeAudit{};
    var seen: AutoHashMap(i64, void) = .{};
    defer seen.deinit(alloc);
    var stack = ArrayList(i64).empty;
    defer stack.deinit(alloc);
    try stack.append(alloc, impl.root_id);
    while (stack.pop()) |id| {
        if (id >= INNER_NODE_ID_BASE) {
            const inner = impl.loadInnerNode(io, id, false) catch {
                out.dangling += 1;
                continue;
            };
            defer impl.releaseInnerNode(io, id);
            try stack.append(alloc, inner.heir_id);
            for (inner.links.items) |lnk| try stack.append(alloc, lnk.child);
        } else {
            const leaf = impl.loadLeafNode(io, id, false) catch {
                out.dangling += 1;
                continue;
            };
            defer impl.releaseLeafNode(io, id);
            out.tree_leaves += 1;
            if (leaf.records.items.len == 0) out.empty_leaves += 1;
            out.max_leaf_page = @max(out.max_leaf_page, leaf.page_size);
            if (leaf.page_size > impl.max_page_size) out.oversized += 1;
            try seen.put(alloc, id, {});
        }
    }
    var id = impl.first_id;
    while (id != 0 and out.chain_leaves <= out.tree_leaves) {
        const leaf = impl.loadLeafNode(io, id, false) catch {
            out.dangling += 1;
            break;
        };
        const next = leaf.next_id;
        impl.releaseLeafNode(io, id);
        out.chain_leaves += 1;
        if (!seen.contains(id)) out.chain_only += 1;
        id = next;
    }
    return out;
}

fn levelTwoKey(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key{d:06}", .{i}) catch unreachable;
}

fn expectLevelTwoContents(db: *TreeDBM, n: usize, value: []const u8) !void {
    var kb: [16]u8 = undefined;
    var val = ArrayList(u8).empty;
    defer val.deinit(testing.allocator);
    for (0..n) |i| {
        const st = db.get(std.testing.io, levelTwoKey(&kb, i), &val);
        if (i % 3 == 0) {
            try testing.expectEqual(Code.NOT_FOUND_ERROR, st.code);
        } else {
            try testing.expect(st.isOk());
            try testing.expectEqualStrings(value, val.items);
        }
    }
}

/// Inserts n records, overwrites each in key order with a same-length value,
/// removes every third key, then checks the contents through the writing
/// handle, the tree structure, and the contents again after close and reopen.
/// No synchronize: this pins the reorganisation alone.
fn exerciseLevelTwoStore(path: []const u8, n: usize, params: TuningParameters) !void {
    const io = std.testing.io;
    const va = "value-a-000000-padding-padding";
    const vb = "value-b-000000-padding-padding";
    var kb: [16]u8 = undefined;
    {
        var db = try openTestDB(path, params);
        defer db.deinit(io);
        for (0..n) |i| try testing.expect(db.set(io, levelTwoKey(&kb, i), va, true, null).isOk());
        // Inner pages with an inner parent: a parent's heir has a chain
        // predecessor under a different parent only from here on.
        try testing.expect(db.impl.tree_level >= 2);
        for (0..n) |i| try testing.expect(db.set(io, levelTwoKey(&kb, i), vb, true, null).isOk());
        for (0..n) |i| {
            if (i % 3 == 0) try testing.expect(db.remove(io, levelTwoKey(&kb, i)).isOk());
        }
        try expectLevelTwoContents(&db, n, vb);
        try testing.expect((try auditTree(&db)).isConsistent());
        try testing.expect(db.close(io).isOk());
    }
    const sf = try file_mod.StdFile.create(testing.allocator);
    var reader = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer reader.deinit(io);
    try testing.expect(reader.open(io, path, false, .{}).isOk());
    try expectLevelTwoContents(&reader, n, vb);
    try testing.expect((try auditTree(&reader)).isConsistent());
}

test "TreeDBM: tree_level>=2 store survives overwrite and removal (small pages)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // 300 records at 512-byte pages and 8 branches reach tree_level 2, where a
    // merge that takes the leaf-chain neighbour instead of a sibling under
    // the same parent corrupts the tree.
    try exerciseLevelTwoStore(try tmpDbPath(&tmp, &pb, "level2-small.tkt"), 300, .{ .max_page_size = 512, .max_branches = 8 });
}

test "TreeDBM: only a size change queues a reorganisation (C++ ProcessImpl)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Small pages give many leaves from few records; the tuning does not
    // change which writes queue a reorganisation.
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "reorg-queue.tkt"), .{ .max_page_size = 512 });
    defer db.deinit(io);
    const n: usize = 300;
    var kb: [16]u8 = undefined;
    for (0..n) |i| try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-a-000000-padding-padding", true, null).isOk());
    const after_insert = try auditTree(&db);

    // A same-length overwrite changes no page size, so the layout must not
    // move: no merge cascade folding neighbours into oversized leaves.
    for (0..n) |i| try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-b-000000-padding-padding", true, null).isOk());
    const after_overwrite = try auditTree(&db);
    try testing.expect(after_overwrite.isConsistent());
    try testing.expectEqual(after_insert.tree_leaves, after_overwrite.tree_leaves);
    try testing.expectEqual(after_insert.max_leaf_page, after_overwrite.max_leaf_page);

    // Shorter values underfill pages, which must still be merged.
    for (0..n) |i| try testing.expect(db.set(io, levelTwoKey(&kb, i), "v", true, null).isOk());
    try testing.expect(db.synchronize(io, false).isOk());
    const after_shrink = try auditTree(&db);
    try testing.expect(after_shrink.isConsistent());
    try testing.expect(after_shrink.tree_leaves < after_overwrite.tree_leaves);
    var val = ArrayList(u8).empty;
    defer val.deinit(testing.allocator);
    for (0..n) |i| {
        try testing.expect(db.get(io, levelTwoKey(&kb, i), &val).isOk());
        try testing.expectEqualStrings("v", val.items);
    }
}

test "TreeDBM: Cursor.process holds the database lock while the processor runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "cursor-lock.tkt"), .{});
    defer db.deinit(io);
    try testing.expect(db.set(io, "k", "v", true, null).isOk());
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try testing.expect(cur.first(io).isOk());
    // A held lock, shared or exclusive, refuses tryLock.
    const Probe = struct {
        lock: *std.Io.RwLock,
        found_free: bool = false,
        pub fn processFull(p: *@This(), _: []const u8, _: []const u8) RecordAction {
            if (p.lock.tryLock(std.testing.io)) {
                p.found_free = true;
                p.lock.unlock(std.testing.io);
            }
            return .noop;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    for ([_]bool{ true, false }) |writable| {
        var probe = Probe{ .lock = &db.impl.mutex };
        try testing.expect(cur.process(io, &probe, writable).isOk());
        try testing.expect(!probe.found_free);
    }
}

// ---------------------------------------------------------------------------
// synchronize / page cache regressions
// ---------------------------------------------------------------------------

/// Opens `path` read-only beside a writer that still holds it (hence no_lock)
/// and checks that it holds exactly keys 0..n with generation `gen` values.
fn expectSecondHandleSees(path: []const u8, n: usize, gen: u8) !void {
    const io = std.testing.io;
    const sf = try file_mod.StdFile.create(testing.allocator);
    var r = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer r.deinit(io);
    try testing.expect(r.open(io, path, false, .{ .no_lock = true }).isOk());
    var kb: [16]u8 = undefined;
    var vb: [48]u8 = undefined;
    var val = ArrayList(u8).empty;
    defer val.deinit(testing.allocator);
    for (0..n) |i| {
        try testing.expect(r.get(io, levelTwoKey(&kb, i), &val).isOk());
        const v = std.fmt.bufPrint(&vb, "value-{c}-{d:06}-padding-padding", .{ gen, i }) catch unreachable;
        try testing.expectEqualStrings(v, val.items);
    }
    try testing.expectEqual(@as(i64, @intCast(n)), r.countSimple());
}

fn writeGeneration(w: *TreeDBM, n: usize, gen: u8) !void {
    var kb: [16]u8 = undefined;
    var vb: [48]u8 = undefined;
    for (0..n) |i| {
        const v = std.fmt.bufPrint(&vb, "value-{c}-{d:06}-padding-padding", .{ gen, i }) catch unreachable;
        try testing.expect(w.set(std.testing.io, levelTwoKey(&kb, i), v, true, null).isOk());
    }
}

test "TreeDBM: synchronize makes writes readable by a second handle while the writer stays open" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ false, true }) |hard| {
        var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try tmpDbPath(&tmp, &pb, if (hard) "sync-hard.tkt" else "sync-soft.tkt");
        // Default page cache: no slot fills up, so a flush that only writes
        // full slots writes nothing. Small pages spread the store over many
        // leaves under inner pages.
        var w = try openTestDB(path, .{ .max_page_size = 512 });
        defer w.deinit(io);

        // A fresh store: its root leaf has never been written.
        try writeGeneration(&w, 1, 'a');
        try testing.expect(w.synchronize(io, hard).isOk());
        try expectSecondHandleSees(path, 1, 'a');

        try writeGeneration(&w, 50, 'a');
        try testing.expect(w.impl.tree_level >= 1);
        try testing.expect(w.synchronize(io, hard).isOk());
        try expectSecondHandleSees(path, 50, 'a');

        // Pages the previous synchronize wrote, dirtied again.
        try writeGeneration(&w, 50, 'b');
        try testing.expect(w.synchronize(io, hard).isOk());
        try expectSecondHandleSees(path, 50, 'b');
    }
}

test "TreeDBM: synchronize writes a referenced page; close reports the reference" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "sync-ref.tkt");
    {
        var w = try openTestDB(path, .{});
        defer w.deinit(io);
        try writeGeneration(&w, 1, 'a');
        // A reference that outlives every operation.
        const root_id = w.impl.root_id;
        const leaf = try w.impl.loadLeafNode(io, root_id, false);
        try testing.expect(leaf.dirty);
        // As C++ Synchronize: the referenced page is written and kept cached.
        try testing.expect(w.synchronize(io, false).isOk());
        try testing.expect(!leaf.dirty);
        try expectSecondHandleSees(path, 1, 'a');
        // As C++ Close: the page is written and the reference is an error.
        try writeGeneration(&w, 1, 'b');
        try testing.expectEqual(Code.UNKNOWN_ERROR, w.close(io).code);
        w.impl.releaseLeafNode(io, root_id);
    }
    const sf = try file_mod.StdFile.create(testing.allocator);
    var r = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer r.deinit(io);
    try testing.expect(r.open(io, path, false, .{}).isOk());
    var val = ArrayList(u8).empty;
    defer val.deinit(testing.allocator);
    try testing.expect(r.get(io, "key000000", &val).isOk());
    try testing.expectEqualStrings("value-b-000000-padding-padding", val.items);
}

test "TreeDBM: synchronize, rebuild and close flush every page slot under the exclusive database lock" {
    // reorganizeTree uses inner pages after releasing them, which is safe only
    // while no page is flushed and evicted under it. C++ Synchronize, Rebuild
    // and Close (tkrzw_dbm_tree.cc:919-955, 846-890, 511-530) hold mutex_
    // exclusively around every FlushLeafCacheOne and FlushInnerCacheOne. A
    // hook on entry to each flush tries the database lock shared from the same
    // thread: that must fail. Single-threaded, no waiting. With the hook test
    // on queued reorganisations below, this proves that a flush and a
    // reorganisation exclude each other.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "flush-lock.tkt"), .{});
    defer db.deinit(io);
    const Probe = struct {
        var leaf_flushes: usize = 0;
        var inner_flushes: usize = 0;
        var unlocked: usize = 0;
        fn check(impl: *TreeDBMImpl, leaf: bool) void {
            if (leaf) leaf_flushes += 1 else inner_flushes += 1;
            if (impl.mutex.tryLockShared(std.testing.io)) {
                unlocked += 1;
                impl.mutex.unlockShared(std.testing.io);
            }
        }
    };
    const Op = enum { synchronize, rebuild, close };
    var statuses: [3]Code = undefined;
    var leaf_flushes: [3]usize = undefined;
    var inner_flushes: [3]usize = undefined;
    var unlocked: [3]usize = undefined;
    inline for (@typeInfo(Op).@"enum".field_values, 0..) |value, i| {
        const op: Op = @fromBackingInt(@intCast(value));
        try writeGeneration(&db, 10, 'a' + @as(u8, i));
        Probe.leaf_flushes = 0;
        Probe.inner_flushes = 0;
        Probe.unlocked = 0;
        cache_flush_hook = &Probe.check;
        const st = switch (op) {
            .synchronize => db.synchronize(io, false),
            .rebuild => db.rebuild(io),
            .close => db.close(io),
        };
        cache_flush_hook = null;
        statuses[i] = st.code;
        leaf_flushes[i] = Probe.leaf_flushes;
        inner_flushes[i] = Probe.inner_flushes;
        unlocked[i] = Probe.unlocked;
    }
    try testing.expectEqualSlices(Code, &.{ .SUCCESS, .SUCCESS, .SUCCESS }, &statuses);
    // Precondition: every flush was seen. Synchronize and Rebuild flush each
    // slot once in the pass slot by slot and once in Flush*CacheAll; Close
    // only in Flush*CacheAll.
    const n = NUM_PAGE_SLOTS;
    try testing.expectEqualSlices(usize, &.{ 2 * n, 2 * n, n }, &leaf_flushes);
    try testing.expectEqualSlices(usize, &.{ 2 * n, 2 * n, n }, &inner_flushes);
    try testing.expectEqualSlices(usize, &.{ 0, 0, 0 }, &unlocked);
}

test "TreeDBM: synchronize refuses a read-only database (C++ Synchronize)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "sync-ro.tkt");
    {
        var w = try openTestDB(path, .{});
        defer w.deinit(io);
        try writeGeneration(&w, 1, 'a');
    }
    const sf = try file_mod.StdFile.create(testing.allocator);
    var r = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer r.deinit(io);
    try testing.expect(r.open(io, path, false, .{}).isOk());
    try testing.expectEqual(Code.PRECONDITION_ERROR, r.synchronize(io, false).code);
}

test "TreeDBM: a tiny page cache keeps a tree_level>=2 store intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // One page per slot. Four branches give this store far more inner pages
    // than the 64 inner slots hold, so inner pages are evicted as well as
    // leaves (with the default 256 branches there are fewer inner pages than
    // slots and no inner page is ever evicted).
    try exerciseLevelTwoStore(try tmpDbPath(&tmp, &pb, "tiny-cache.tkt"), 1000, .{ .max_page_size = 512, .max_branches = 4, .max_cached_pages = 8 });
}

test "TreeDBM: reorganising a leaf refuses a key that leads to another leaf" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "trace-mismatch.tkt"), .{ .max_page_size = 512, .max_branches = 4 });
    defer db.deinit(io);

    var kb: [16]u8 = undefined;
    for (0..300) |i| {
        try testing.expect(db.set(io, levelTwoKey(&kb, i), "value", true, null).isOk());
    }
    try testing.expect(db.impl.tree_level >= 2);
    const impl = db.impl;

    // The queued key of the first leaf leads back to it.
    {
        impl.mutex.lockUncancelable(io);
        defer impl.mutex.unlock(io);
        const leaf = try impl.loadLeafNode(io, impl.first_id, false);
        defer impl.releaseLeafNode(io, leaf.id);
        try testing.expect((try impl.divideNodes(io, leaf, leaf.records.items[0].key)).isOk());
    }
    try testing.expect((try auditTree(&db)).isConsistent());

    // A key outside the leaf leads elsewhere: the tree is damaged, so the
    // reorganisation must stop instead of adding a link to the wrong parent.
    {
        impl.mutex.lockUncancelable(io);
        defer impl.mutex.unlock(io);
        const leaf = try impl.loadLeafNode(io, impl.first_id, false);
        defer impl.releaseLeafNode(io, leaf.id);
        try testing.expectError(error.BrokenData, impl.divideNodes(io, leaf, "zzzz"));
    }
}

test "TreeDBM: iterator moves read leaf records under the leaf lock" {
    // A writer reorders leaf.records under the exclusive leaf lock while it
    // holds the database lock only shared, so C++ TreeDBMIteratorImpl reads a
    // leaf's records under std::shared_lock on the leaf. A hook runs where
    // each move reads a leaf's records and tries to take the leaf lock
    // exclusively: that must fail. Single-threaded, no waiting.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "iter-leaf-lock.tkt"), .{});
    defer db.deinit(io);
    for ([_][]const u8{ "a", "b", "c", "d", "e" }) |k| {
        try testing.expect(db.set(io, k, "v", true, null).isOk());
    }
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);

    const Probe = struct {
        var reads: usize = 0;
        var unlocked: usize = 0;
        fn check(leaf: *TreeLeafNode) void {
            reads += 1;
            if (leaf.mutex.tryLock(std.testing.io)) {
                unlocked += 1;
                leaf.mutex.unlock(std.testing.io);
            }
        }
    };
    const Move = enum { first, last, next, previous, jump, jump_lower, jump_upper };
    var reads: [7]usize = @splat(0);
    var unlocked: [7]usize = @splat(0);
    inline for (@typeInfo(Move).@"enum".field_values, 0..) |value, i| {
        const move: Move = @fromBackingInt(@intCast(value));
        try testing.expect(cur.jump(io, "c").isOk());
        Probe.reads = 0;
        Probe.unlocked = 0;
        leaf_read_hook = &Probe.check;
        const st = switch (move) {
            .first => cur.first(io),
            .last => cur.last(io),
            .next => cur.next(io),
            .previous => cur.previous(io),
            .jump => cur.jump(io, "c"),
            .jump_lower => cur.jumpLower(io, "c", true),
            .jump_upper => cur.jumpUpper(io, "c", true),
        };
        leaf_read_hook = null;
        try testing.expect(st.isOk());
        reads[i] = Probe.reads;
        unlocked[i] = Probe.unlocked;
    }
    for (std.enums.values(Move), 0..) |move, i| {
        if (reads[i] == 0 or unlocked[i] != 0) std.debug.print("{s}: {d} leaf reads, {d} without the leaf lock\n", .{ @tagName(move), reads[i], unlocked[i] });
    }
    for (reads) |r| try testing.expect(r > 0);
    const none: [7]usize = @splat(0);
    try testing.expectEqualSlices(usize, &none, &unlocked);
}

test "TreeDBM: a read-only scan keeps the leaf cache within its capacity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // One page per slot, so a scan of the whole file must evict as it goes.
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "scan-cache.tkt"), .{ .max_page_size = 512, .max_cached_pages = 8 });
    defer db.deinit(io);
    // 3000 records fill 333 leaves, above the 4 * NUM_PAGE_SLOTS = 256 pages
    // the cache may hold after the scan.
    var kb: [16]u8 = undefined;
    for (0..3000) |i| {
        try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-0123456789", true, null).isOk());
    }
    const impl = db.impl;
    const Counter = struct {
        n: usize = 0,
        fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
        fn processFull(self: *@This(), _: []const u8, _: []const u8) RecordAction {
            self.n += 1;
            return .noop;
        }
    };
    var counter = Counter{};
    try testing.expect(db.processEach(io, &counter, false).isOk());
    try testing.expectEqual(@as(usize, 3000), counter.n);

    var cached: usize = 0;
    for (&impl.leaf_slots) |*slot| cached += slot.cache.count();
    // Every leaf of the file was loaded by the scan; a cache with one page per
    // slot must not have kept them all. adjustCaches trims one slot every
    // ADJUST_CACHES_INV_FREQ leaf steps, so a slot holds the pages it took since
    // its last trim on top of its one page.
    try testing.expect((try auditTree(&db)).tree_leaves > 4 * NUM_PAGE_SLOTS);
    try testing.expect(cached <= 4 * NUM_PAGE_SLOTS);
}

test "TreeDBM: reorganisations are queued under the queue's own lock" {
    // Writers queue reorganisations while they hold the database lock only
    // shared, so several can insert at once; C++ keeps reorg_ids_ in an
    // AtomicSet for that reason. A hook runs right before each insertion and
    // tries the queue's lock: that must fail. Single-threaded, no waiting.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "queue-lock.tkt"), .{ .max_page_size = 512, .max_branches = 8 });
    defer db.deinit(io);
    const Probe = struct {
        var inserts: usize = 0;
        var unlocked: usize = 0;
        fn check(queue: *ReorgQueue) void {
            inserts += 1;
            if (queue.mutex.tryLock()) {
                unlocked += 1;
                queue.mutex.unlock();
            }
        }
    };
    Probe.inserts = 0;
    Probe.unlocked = 0;
    reorg_insert_hook = &Probe.check;
    defer reorg_insert_hook = null;
    // Small pages: the writes divide leaves, and each division is queued.
    var kb: [16]u8 = undefined;
    for (0..200) |i| {
        try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-0123456789", true, null).isOk());
    }
    try testing.expect(db.close(io).isOk());
    try testing.expect(Probe.inserts > 0);
    try testing.expectEqual(@as(usize, 0), Probe.unlocked);
}

test "TreeDBM: removals through processEach queue a reorganisation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "each-reorg.tkt"), .{ .max_page_size = 512 });
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..400) |i| {
        try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-0123456789", true, null).isOk());
    }
    // Upstream C++ stores this as 44 leaf pages (tq-tree/oracle.cc, counted
    // in the file after Synchronize).
    const leaves_before = (try auditTree(&db)).tree_leaves;
    try testing.expectEqual(@as(usize, 44), leaves_before);

    // Remove nine of every ten records.
    const Remover = struct {
        n: usize = 0,
        removed: usize = 0,
        fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
        fn processFull(self: *@This(), _: []const u8, _: []const u8) RecordAction {
            self.n += 1;
            if (self.n % 10 == 0) return .noop;
            self.removed += 1;
            return .remove;
        }
    };
    var remover = Remover{};
    try testing.expect(db.processEach(io, &remover, true).isOk());
    try testing.expectEqual(@as(usize, 360), remover.removed);

    // Queued leaves are reorganised by the next write. Upstream C++ ends with
    // 4 leaf pages here and this port with 3 (a divergence reported for
    // triage, not pinned), so only the bound is asserted.
    for (0..3) |i| {
        const k = std.fmt.bufPrint(&kb, "zz-{d}", .{i}) catch unreachable;
        try testing.expect(db.set(io, k, "v", true, null).isOk());
    }
    const leaves_after = (try auditTree(&db)).tree_leaves;
    if (leaves_after >= @divTrunc(leaves_before, 2)) std.debug.print("leaves before={d} after={d}\n", .{ leaves_before, leaves_after });
    try testing.expect(leaves_after < @divTrunc(leaves_before, 2));
    try testing.expect((try auditTree(&db)).isConsistent());
    try testing.expectEqual(@as(i64, 43), db.countSimple());
}

test "TreeDBM: underfull inner pages are merged after removals" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const params: TuningParameters = .{ .max_page_size = 512, .max_branches = 8 };
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "inner-merge.tkt"), params);
    defer db.deinit(io);
    // 1500 records already give tree_level 3.
    const n = 1500;
    var kb: [16]u8 = undefined;
    for (0..n) |i| {
        try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-0123456789", true, null).isOk());
    }
    const level_full = db.impl.tree_level;
    try testing.expect(level_full >= 3);

    // Keep one key in twenty.
    for (0..n) |i| {
        if (i % 20 == 0) continue;
        try testing.expect(db.remove(io, levelTwoKey(&kb, i)).isOk());
    }
    try testing.expect(db.synchronize(io, false).isOk());
    try testing.expect((try auditTree(&db)).isConsistent());
    try testing.expectEqual(@as(i64, n / 20), db.countSimple());

    const impl = db.impl;
    const half: usize = @intCast(@divTrunc(params.max_branches, 2));
    // Walk the inner pages from the root.
    var stack = ArrayList(i64).empty;
    defer stack.deinit(std.testing.allocator);
    try stack.append(std.testing.allocator, impl.root_id);
    while (stack.pop()) |id| {
        const node = try impl.loadInnerNode(io, id, false);
        defer impl.releaseInnerNode(io, id);
        if (node.links.items.len < half) {
            // Allowed only for the root or for a page that is the only child
            // of its parent.
            if (id != impl.root_id) {
                // Find its parent to prove it is an only child.
                var is_only_child = false;
                var ps = ArrayList(i64).empty;
                defer ps.deinit(std.testing.allocator);
                try ps.append(std.testing.allocator, impl.root_id);
                while (ps.pop()) |pid| {
                    const p = try impl.loadInnerNode(io, pid, false);
                    defer impl.releaseInnerNode(io, pid);
                    if (p.heir_id == id) {
                        is_only_child = p.links.items.len == 0;
                        break;
                    }
                    if (p.heir_id >= INNER_NODE_ID_BASE) try ps.append(std.testing.allocator, p.heir_id);
                    for (p.links.items) |lnk| if (lnk.child >= INNER_NODE_ID_BASE) try ps.append(std.testing.allocator, lnk.child);
                }
                try testing.expect(is_only_child);
            }
        }
        if (node.heir_id >= INNER_NODE_ID_BASE) try stack.append(std.testing.allocator, node.heir_id);
        for (node.links.items) |lnk| if (lnk.child >= INNER_NODE_ID_BASE) try stack.append(std.testing.allocator, lnk.child);
    }
    // With n / 20 records left the tree is shallower than the full one.
    try testing.expect(impl.tree_level < level_full);
}

test "TreeDBM: merging inner pages releases only page ids" {
    // mergeNodes merges an underfull inner page into its previous sibling,
    // or into its next one (always when it is its parent's heir), and the
    // page merged away is freed. Every id handed to releaseInnerNode must
    // still be an inner page id, since one read from a freed page is
    // whatever the allocator left there, and every sibling that stays must
    // be released, or close reports it as still referenced. Removing most
    // keys of the middle third of the tree runs both kinds of merge, with
    // pages on both sides.
    const io = std.testing.io;
    const Probe = struct {
        var released: usize = 0;
        var bad: usize = 0;
        var first_bad: i64 = 0;
        var merged_with_prev: usize = 0;
        var merged_with_next: usize = 0;
        fn release(impl: *TreeDBMImpl, id: i64) void {
            released += 1;
            const valid = id >= INNER_NODE_ID_BASE and id <= INNER_NODE_ID_BASE + impl.num_inner_nodes;
            if (!valid) {
                if (bad == 0) first_bad = id;
                bad += 1;
            }
        }
        fn merge(with_next: bool) void {
            if (with_next) merged_with_next += 1 else merged_with_prev += 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const params: TuningParameters = .{ .max_page_size = 512, .max_branches = 8 };
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "inner-release.tkt"), params);
    defer db.deinit(io);
    // 1500 records already give tree_level 3.
    const n = 1500;
    var kb: [16]u8 = undefined;
    for (0..n) |i| {
        try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-0123456789", true, null).isOk());
    }
    try testing.expect(db.impl.tree_level >= 3);

    inner_release_hook = &Probe.release;
    inner_merge_hook = &Probe.merge;
    var removed: i64 = 0;
    var remove_failures: usize = 0;
    for (n / 3..2 * n / 3) |i| {
        if (i % 20 == 0) continue;
        if (!db.remove(io, levelTwoKey(&kb, i)).isOk()) remove_failures += 1;
        removed += 1;
    }
    inner_release_hook = null;
    inner_merge_hook = null;
    if (Probe.merged_with_prev == 0 or Probe.merged_with_next == 0 or Probe.bad != 0) {
        std.debug.print("inner merges: {d} into the previous page, {d} into the next; {d} releases, {d} not a page id (first 0x{x})\n", .{
            Probe.merged_with_prev, Probe.merged_with_next, Probe.released, Probe.bad, @as(u64, @bitCast(Probe.first_bad)),
        });
    }
    try testing.expectEqual(@as(usize, 0), remove_failures);
    // Precondition: both kinds of merge ran.
    try testing.expect(Probe.merged_with_prev > 0);
    try testing.expect(Probe.merged_with_next > 0);
    try testing.expectEqual(@as(usize, 0), Probe.bad);
    try testing.expect((try auditTree(&db)).isConsistent());
    try testing.expectEqual(@as(i64, n) - removed, db.countSimple());
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: queued reorganisations run under the exclusive database lock" {
    // divideNodes and mergeNodes use an inner page after releasing it, which
    // is safe only while the exclusive lock keeps every flush and eviction
    // out. C++ runs ReorganizeTree under std::lock_guard on mutex_ in Process,
    // ProcessFirst, ProcessEach, Synchronize and Close (tkrzw_dbm_tree.cc:553,
    // 657, 714, 919, 511). reorg_release_hook
    // runs right after such a release and tries the database lock shared from
    // the same thread: that must fail. Single-threaded, no waiting.
    const io = std.testing.io;
    const Probe = struct {
        var hits: usize = 0;
        var unlocked: usize = 0;
        fn check(impl: *TreeDBMImpl) void {
            hits += 1;
            if (impl.mutex.tryLockShared(std.testing.io)) {
                unlocked += 1;
                impl.mutex.unlockShared(std.testing.io);
            }
        }
    };
    const Op = enum { set, process_first, process_each, synchronize, close };
    var statuses: [5]Code = undefined;
    var hits: [5]usize = undefined;
    var unlocked: [5]usize = undefined;
    inline for (@typeInfo(Op).@"enum".field_values, 0..) |value, op_index| {
        const op: Op = @fromBackingInt(@intCast(value));
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var db = try openTestDB(try tmpDbPath(&tmp, &pb, "reorg-lock.tkt"), .{ .max_page_size = 512, .max_branches = 8 });
        defer db.deinit(io);
        // Write until a leaf under an inner page is queued for division; the
        // next writing call runs the queue.
        var kb: [16]u8 = undefined;
        var i: usize = 0;
        while (db.impl.tree_level < 1 or db.impl.reorg_ids.count() == 0) : (i += 1) {
            try testing.expect(db.set(io, levelTwoKey(&kb, i), "value-0123456789", true, null).isOk());
        }
        Probe.hits = 0;
        Probe.unlocked = 0;
        reorg_release_hook = &Probe.check;
        var noop = NoopProc{};
        const st = switch (op) {
            .set => db.set(io, levelTwoKey(&kb, i), "value-0123456789", true, null),
            .process_first => db.processFirst(io, &noop, true),
            .process_each => db.processEach(io, &noop, true),
            .synchronize => db.synchronize(io, false),
            .close => db.close(io),
        };
        reorg_release_hook = null;
        statuses[op_index] = st.code;
        hits[op_index] = Probe.hits;
        unlocked[op_index] = Probe.unlocked;
    }
    try testing.expectEqualSlices(Code, &.{ .SUCCESS, .SUCCESS, .SUCCESS, .SUCCESS, .SUCCESS }, &statuses);
    // Precondition: each call ran a reorganisation that reached the hook.
    for (hits) |h| try testing.expect(h > 0);
    try testing.expectEqualSlices(usize, &.{ 0, 0, 0, 0, 0 }, &unlocked);
}

test "TreeDBM: processFirst over emptied leaves releases each page once" {
    // A writing processEach empties the leaves at the front. The read-only
    // processFirst that follows runs no queued reorganisation (C++
    // ProcessFirst only does so for a writing call), so it steps over every
    // empty leaf before it reaches a record, loading and releasing each one.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "first-over-empty.tkt"), .{ .max_page_size = 512, .max_branches = 4 });
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..2000) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
        try testing.expect(db.set(io, k, "v", true, null).isOk());
    }
    const Remover = struct {
        pub fn processFull(_: *@This(), key: []const u8, _: []const u8) RecordAction {
            return if (std.mem.order(u8, key, "k001500") == .lt) .remove else .noop;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var remover = Remover{};
    try testing.expect(db.processEach(io, &remover, true).isOk());

    // Precondition: the walk starts on empty leaves.
    var empty_in_front: usize = 0;
    var id = db.impl.first_id;
    while (id != 0) {
        const leaf = try db.impl.loadLeafNode(io, id, false);
        defer db.impl.releaseLeafNode(io, leaf.id);
        if (leaf.records.items.len > 0) break;
        empty_in_front += 1;
        id = leaf.next_id;
    }
    try testing.expect(empty_in_front > 1);

    const Reader = struct {
        key: [16]u8 = undefined,
        len: usize = 0,
        pub fn processFull(r: *@This(), key: []const u8, _: []const u8) RecordAction {
            @memcpy(r.key[0..key.len], key);
            r.len = key.len;
            return .noop;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    for (0..3) |_| {
        var reader = Reader{};
        try testing.expect(db.processFirst(io, &reader, false).isOk());
        try testing.expectEqualStrings("k001500", reader.key[0..reader.len]);
    }
    // Every page that was loaded has been released exactly once.
    var held: usize = 0;
    var over_released: usize = 0;
    for (&db.impl.leaf_slots) |*slot| {
        var it = slot.cache.map.iterator();
        while (it.next()) |e| {
            const rc = e.value_ptr.*.ref_count.load(.acquire);
            if (rc > 0) held += 1;
            if (rc < 0) over_released += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), held);
    try testing.expectEqual(@as(usize, 0), over_released);
    try testing.expect(db.close(io).isOk());
}

// ---------------------------------------------------------------------------
// Red tests for defects found in review that predate fix/tree-cxx-parity.
// Expected values were checked against upstream C++ Tkrzw 1.0.34 running the
// same scenario.
// ---------------------------------------------------------------------------

fn fillSmallPages(db: *TreeDBM, n: usize) !void {
    var kb: [16]u8 = undefined;
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
        try testing.expect(db.set(std.testing.io, k, "v", true, null).isOk());
    }
}

/// Counts the keys k000000..k(n-1) that do not read back as "v" although
/// they are outside [gone_lo, gone_hi), or that read back although inside.
fn wrongReads(db: *TreeDBM, n: usize, gone_lo: usize, gone_hi: usize) !usize {
    var kb: [16]u8 = undefined;
    var got = std.ArrayList(u8).empty;
    defer got.deinit(testing.allocator);
    var wrong: usize = 0;
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
        got.clearRetainingCapacity();
        const found = db.get(std.testing.io, k, &got).isOk();
        const kept = i < gone_lo or i >= gone_hi;
        if (found != kept or (kept and !std.mem.eql(u8, "v", got.items))) wrong += 1;
    }
    return wrong;
}

fn leafInChain(db: *TreeDBM, wanted: i64) !bool {
    const io = std.testing.io;
    var id = db.impl.first_id;
    while (id != 0) {
        if (id == wanted) return true;
        const leaf = try db.impl.loadLeafNode(io, id, false);
        defer db.impl.releaseLeafNode(io, leaf.id);
        id = leaf.next_id;
    }
    return false;
}

const RemoveRange = struct {
    lo: []const u8,
    hi: []const u8,
    pub fn processFull(p: *@This(), key: []const u8, _: []const u8) RecordAction {
        const inside = std.mem.order(u8, key, p.lo) != .lt and std.mem.order(u8, key, p.hi) == .lt;
        return if (inside) .remove else .noop;
    }
    pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
        return .noop;
    }
};

const NoopProc = struct {
    pub fn processFull(_: *@This(), _: []const u8, _: []const u8) RecordAction {
        return .noop;
    }
    pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
        return .noop;
    }
};

const CountProc = struct {
    n: usize = 0,
    pub fn processFull(p: *@This(), _: []const u8, _: []const u8) RecordAction {
        p.n += 1;
        return .noop;
    }
    pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
        return .noop;
    }
};

test "TreeDBM: leaves emptied by processEach are merged at the next write" {
    // C++ CheckLeafNodeToMerge (tkrzw_dbm_tree.cc:1663) merges any non-root
    // leaf under half a page; it has no exception for an empty leaf. The
    // removed range starts after the first leaf, so the first-leaf exclusion
    // (tested separately) plays no part. Upstream C++ on this scenario, built
    // without libc++ hardening: count 501, every record reads back, 20 leaf
    // pages, none empty. With FreeBSD's default hardening it traps instead:
    // its ProcessImpl calls records.front() on the emptied leaf (undefined
    // behaviour; unhardened it reads the removed record's key, which is what
    // this port's fallback key does).
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "each-drain.tkt"), .{ .max_page_size = 512, .max_branches = 4 });
    defer db.deinit(io);
    try fillSmallPages(&db, 2000);
    var proc = RemoveRange{ .lo = "k000100", .hi = "k001600" };
    try testing.expect(db.processEach(io, &proc, true).isOk());
    // Precondition: the pass emptied leaves, and not the first one.
    const emptied = try auditTree(&db);
    try testing.expect(emptied.empty_leaves > 1);
    {
        const first = try db.impl.loadLeafNode(io, db.impl.first_id, false);
        defer db.impl.releaseLeafNode(io, first.id);
        try testing.expect(first.records.items.len > 0);
    }
    // A plain write runs every queued reorganisation.
    try testing.expect(db.set(io, "z", "v", true, null).isOk());
    const after = try auditTree(&db);
    const wrong = try wrongReads(&db, 2000, 100, 1600);
    const count = db.countSimple();
    try testing.expect(db.close(io).isOk());
    if (after.empty_leaves != 0 or !after.isConsistent() or count != 501 or wrong != 0) {
        std.debug.print("empty leaves {d} -> {d}; consistent={}; count={d}; wrong reads={d}\n", .{ emptied.empty_leaves, after.empty_leaves, after.isConsistent(), count, wrong });
    }
    try testing.expectEqual(@as(usize, 0), after.empty_leaves);
    try testing.expect(after.isConsistent());
    try testing.expectEqual(@as(i64, 501), count);
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "TreeDBM: the first leaf is merged when it falls under half a page" {
    // C++ CheckLeafNodeToMerge excludes only the root. Upstream C++ on this
    // scenario: first_id goes from 1 to 2, the leaf pages go from 80 to 79,
    // and every remaining record reads back.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var db = try openTestDB(try tmpDbPath(&tmp, &pb, "first-leaf.tkt"), .{ .max_page_size = 512, .max_branches = 4 });
    defer db.deinit(io);
    try fillSmallPages(&db, 2000);
    try testing.expect(db.set(io, "z", "v", true, null).isOk());
    const first_before = db.impl.first_id;
    const before = try auditTree(&db);
    try testing.expect(db.remove(io, "k000000").isOk());
    // Precondition: one removal takes the first leaf under half a page. It is
    // checked before the next write, which may already merge the leaf.
    {
        const first = try db.impl.loadLeafNode(io, first_before, false);
        defer db.impl.releaseLeafNode(io, first.id);
        if (first.page_size >= @divTrunc(db.impl.max_page_size, 2)) {
            std.debug.print("first leaf: {d} bytes after one removal, half a page is {d}\n", .{ first.page_size, @divTrunc(db.impl.max_page_size, 2) });
        }
        try testing.expect(first.page_size < @divTrunc(db.impl.max_page_size, 2));
    }
    for ([_][]const u8{ "k000001", "k000002" }) |k| try testing.expect(db.remove(io, k).isOk());
    // An overwrite with a value of the same size runs the queued
    // reorganisation and neither grows nor shrinks a leaf.
    try testing.expect(db.set(io, "k000500", "v", true, null).isOk());
    const after = try auditTree(&db);
    const first_after = db.impl.first_id;
    const wrong = try wrongReads(&db, 2000, 0, 3);
    try testing.expect(db.close(io).isOk());
    try testing.expect(first_after != first_before);
    try testing.expectEqual(before.tree_leaves - 1, after.tree_leaves);
    try testing.expect(after.isConsistent());
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "TreeDBM: writing processFirst and processEach run the queued reorganisation first" {
    // C++ ProcessFirst and ProcessEach (tkrzw_dbm_tree.cc:658-664, 715-721)
    // run ReorganizeTree under the exclusive lock before a writable call, so
    // a writable call whose processor changes nothing still merges the leaf
    // that was queued, and leaves the queue empty.
    const io = std.testing.io;
    var queued_after_op = [2]usize{ 0, 0 };
    var still_in_chain = [2]bool{ false, false };
    for ([_]bool{ true, false }, 0..) |use_first, op_index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var db = try openTestDB(try tmpDbPath(&tmp, &pb, "reorg-first.tkt"), .{ .max_page_size = 512, .max_branches = 4 });
        defer db.deinit(io);
        try fillSmallPages(&db, 2000);
        // Remove records until a removal leaves its leaf under half a page and
        // queues it (each remove first runs what was queued before it).
        var kb: [16]u8 = undefined;
        var i: usize = 1000;
        while (db.impl.reorg_ids.count() == 0 and i < 1100) : (i += 1) {
            const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
            try testing.expect(db.remove(io, k).isOk());
        }
        // Precondition: exactly one leaf is queued, and it is in the tree.
        try testing.expectEqual(@as(usize, 1), db.impl.reorg_ids.count());
        var keys = db.impl.reorg_ids.map.keyIterator();
        const queued_id = keys.next().?.*;
        try testing.expect(try leafInChain(&db, queued_id));
        var noop = NoopProc{};
        const st = if (use_first) db.processFirst(io, &noop, true) else db.processEach(io, &noop, true);
        queued_after_op[op_index] = db.impl.reorg_ids.count();
        still_in_chain[op_index] = try leafInChain(&db, queued_id);
        const audit = try auditTree(&db);
        const wrong = try wrongReads(&db, 2000, 1000, i);
        try testing.expect(db.close(io).isOk());
        try testing.expect(st.isOk());
        try testing.expect(audit.isConsistent());
        try testing.expectEqual(@as(usize, 0), wrong);
        if (still_in_chain[op_index] or queued_after_op[op_index] != 0) {
            std.debug.print("{s}: queued leaf {d} still in the tree={}, {d} queued after\n", .{ if (use_first) "processFirst" else "processEach", queued_id, still_in_chain[op_index], queued_after_op[op_index] });
        }
    }
    try testing.expectEqualSlices(bool, &.{ false, false }, &still_in_chain);
    try testing.expectEqualSlices(usize, &.{ 0, 0 }, &queued_after_op);
}

test "TreeDBM: writing processFirst and processEach are refused on a read-only database" {
    // C++ ProcessFirst and ProcessEach return PRECONDITION_ERROR "not
    // writable database" for a writable call on a read-only handle, and
    // serve read-only calls. Upstream C++ on this scenario (PopFirst, and
    // ProcessEach removing every record) leaves the count at 501.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "ro-process.tkt");
    {
        var db = try openTestDB(path, .{ .max_page_size = 512, .max_branches = 4 });
        defer db.deinit(io);
        try fillSmallPages(&db, 501);
        try testing.expect(db.close(io).isOk());
    }
    const sf = try file_mod.StdFile.create(testing.allocator);
    var db = try TreeDBM.init(sf.asFile(), testing.allocator);
    defer db.deinit(io);
    try testing.expect(db.openAdvanced(io, path, false, .{}, .{}).isOk());
    // Control: read-only calls on the read-only handle still work.
    var each_reader = CountProc{};
    const read_each_st = db.processEach(io, &each_reader, false);
    var first_reader = CountProc{};
    const read_first_st = db.processFirst(io, &first_reader, false);

    const pop_st = db.popFirst(io, null, null);
    const count_after_pop = db.countSimple();
    var proc = RemoveRange{ .lo = "k000000", .hi = "k001000" };
    const each_st = db.processEach(io, &proc, true);
    const count_after_each = db.countSimple();
    _ = db.close(io);
    if (!read_each_st.isOk() or each_reader.n != 501 or !read_first_st.isOk() or first_reader.n != 1 or
        pop_st.code != .PRECONDITION_ERROR or count_after_pop != 501 or each_st.code != .PRECONDITION_ERROR or count_after_each != 501)
    {
        std.debug.print("read-only reads: processEach {any} visited {d}, processFirst {any} visited {d}; popFirst: {any}, count 501 -> {d}; processEach: {any}, count -> {d}\n", .{ read_each_st.code, each_reader.n, read_first_st.code, first_reader.n, pop_st.code, count_after_pop, each_st.code, count_after_each });
    }
    try testing.expect(read_each_st.isOk());
    try testing.expectEqual(@as(usize, 501), each_reader.n);
    try testing.expect(read_first_st.isOk());
    try testing.expectEqual(@as(usize, 1), first_reader.n);
    try testing.expectEqual(@as(@TypeOf(pop_st.code), .PRECONDITION_ERROR), pop_st.code);
    try testing.expectEqual(@as(i64, 501), count_after_pop);
    try testing.expectEqual(@as(@TypeOf(each_st.code), .PRECONDITION_ERROR), each_st.code);
    try testing.expectEqual(@as(i64, 501), count_after_each);
}

test "TreeDBM: explicit num_buckets works across synchronize, rebuild, and reopen (#33)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for ([_]i64{ 1000, 1024, 4096, 65536 }) |nb| {
        const name = try std.fmt.allocPrint(testing.allocator, "nb-{d}.tkt", .{nb});
        defer testing.allocator.free(name);
        const path = try tmpDbPath(&tmp, &pb, name);
        {
            var db = try openTestDB(path, .{
                .num_buckets = nb,
                .max_page_size = 512,
                .max_branches = 8,
            });
            defer db.deinit(io);
            try fillSmallPages(&db, 80);
            try testing.expect(db.synchronize(io, false).isOk());
            try testing.expect(db.rebuild(io).isOk());
            try testing.expect(db.validateRecords(io, -1, -1).isOk());
            try testing.expect(db.close(io).isOk());
        }
        {
            const sf = try file_mod.StdFile.create(testing.allocator);
            var db = try TreeDBM.init(sf.asFile(), testing.allocator);
            defer db.deinit(io);
            try testing.expect(db.open(io, path, false, .{}).isOk());
            try testing.expectEqual(@as(i64, 80), db.countSimple());
            var val = ArrayList(u8).empty;
            defer val.deinit(testing.allocator);
            var kb: [16]u8 = undefined;
            for (0..80) |i| {
                val.clearRetainingCapacity();
                const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
                try testing.expect(db.get(io, k, &val).isOk());
                try testing.expectEqualStrings("v", val.items);
            }
            var props = try db.inspect(testing.allocator, io);
            defer {
                for (props.items) |kv| {
                    testing.allocator.free(kv[0]);
                    testing.allocator.free(kv[1]);
                }
                props.deinit(testing.allocator);
            }
            try testing.expect(props.items.len > 10);
            try testing.expect(db.close(io).isOk());
        }
    }
}

test "TreeDBM: #34 parity (processEach UpdateLogger + cursor next/previous past end)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "parity34.tkt");

    const LogState = struct {
        sets: usize = 0,
        removes: usize = 0,
        fn onSet(ctx: *anyopaque, _: []const u8, _: []const u8) Status {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sets += 1;
            return Status.init(.SUCCESS);
        }
        fn onRemove(ctx: *anyopaque, _: []const u8) Status {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.removes += 1;
            return Status.init(.SUCCESS);
        }
        fn onClear(_: *anyopaque) Status {
            return Status.init(.SUCCESS);
        }
    };
    var log_state: LogState = .{};
    var logger: UpdateLogger = .{
        .ctx = @ptrCast(@alignCast(&log_state)),
        .vtable = &.{
            .writeSet = LogState.onSet,
            .writeRemove = LogState.onRemove,
            .writeClear = LogState.onClear,
        },
    };

    var db = try openTestDB(path, .{});
    defer db.deinit(io);
    try testing.expect(db.set(io, "a", "1", true, null).isOk());
    try testing.expect(db.set(io, "b", "2", true, null).isOk());

    // Cursor next/previous past the end returns SUCCESS, and the following get returns NOT_FOUND.
    {
        var cur = try db.makeCursor(io);
        defer cur.deinit(io);
        try testing.expect(cur.last(io).isOk());
        try testing.expect(cur.next(io).isOk());
        try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
        try testing.expect(cur.first(io).isOk());
        try testing.expect(cur.previous(io).isOk());
        try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    }

    // Writing processEach calls UpdateLogger for both set and remove.
    db.setUpdateLogger(&logger);
    const EachMut = struct {
        pub fn processFull(_: *@This(), k: []const u8, _: []const u8) RecordAction {
            if (std.mem.eql(u8, k, "a")) return .{ .set = "updated" };
            return .remove;
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var mut = EachMut{};
    try testing.expect(db.processEach(io, &mut, true).isOk());
    try testing.expectEqual(@as(usize, 1), log_state.sets);
    try testing.expectEqual(@as(usize, 1), log_state.removes);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: CRC-32 and Zlib compression round-trip through underlying HashDBM (#26)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "tree-crc-zlib.tkt");
    {
        var db = try openTestDB(path, .{
            .record_crc_mode = .crc_32,
            .record_comp_mode = .zlib,
            .max_page_size = 512,
            .max_branches = 8,
        });
        defer db.deinit(io);
        try fillSmallPages(&db, 60);
        try testing.expect(db.synchronize(io, false).isOk());
        try testing.expect(db.validateRecords(io, -1, -1).isOk());
        try testing.expect(db.close(io).isOk());
    }
    {
        const sf = try file_mod.StdFile.create(testing.allocator);
        var db = try TreeDBM.init(sf.asFile(), testing.allocator);
        defer db.deinit(io);
        try testing.expect(db.open(io, path, false, .{}).isOk());
        try testing.expectEqual(@as(i64, 60), db.countSimple());
        try testing.expect(db.validateRecords(io, -1, -1).isOk());
        var val = ArrayList(u8).empty;
        defer val.deinit(testing.allocator);
        try testing.expect(db.get(io, "k000030", &val).isOk());
        try testing.expectEqualStrings("v", val.items);
        try testing.expect(db.close(io).isOk());
    }
}

test "TreeDBM: allocation failure inside inner-page merge leaves no leaked page refs or duplicate links (#15)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_path = try tmpDbPath(&tmp, &pb, "oom-base.tkt");

    // Prepare a tree_level >= 3 store on disk once.
    {
        var db = try openTestDB(base_path, .{ .max_page_size = 256, .max_branches = 4 });
        defer db.deinit(io);
        try fillSmallPages(&db, 400);
        try testing.expect(db.impl.tree_level >= 2);
        try testing.expect(db.close(io).isOk());
    }

    // Fail at each of the first 25 allocations during the heavy removal pass that
    // triggers inner-page merges. After each run, close must succeed with no page
    // left referenced, auditTree must stay consistent, and every surviving key must reopen.
    for (0..25) |fail_idx| {
        var cp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const name = try std.fmt.allocPrint(testing.allocator, "oom-{d}.tkt", .{fail_idx});
        defer testing.allocator.free(name);
        const run_path = try tmpDbPath(&tmp, &cp_buf, name);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, base_path, testing.allocator, .unlimited);
        defer testing.allocator.free(bytes);
        {
            const f = try std.Io.Dir.cwd().createFile(io, run_path, .{});
            defer f.close(io);
            try f.writeStreamingAll(io, bytes);
        }

        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        const fa = failing.allocator();
        const sf = try file_mod.StdFile.create(fa);
        var db = try TreeDBM.init(sf.asFile(), fa);
        defer db.deinit(io);
        try testing.expect(db.openAdvanced(io, run_path, true, .{}, .{ .max_page_size = 256, .max_branches = 4 }).isOk());

        // Remove keys 100..250 with failing armed right before the merge-triggering removals.
        var kb: [16]u8 = undefined;
        var expected_surviving: i64 = 400;
        for (100..250) |i| {
            const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
            if (i == 160) {
                failing.alloc_index = 0;
                failing.has_induced_failure = false;
                failing.fail_index = fail_idx;
            }
            const st = db.remove(io, k);
            if (st.isOk()) expected_surviving -= 1 else break;
        }
        // Disarm FailingAllocator so audit and close can allocate cleanly and prove
        // no page reference was leaked and no child is linked twice.
        failing.fail_index = std.math.maxInt(usize);
        try testing.expect(failing.has_induced_failure);
        const audit = try auditTree(&db);
        try testing.expect(audit.isConsistent());
        try testing.expect(db.close(io).isOk());

        // Reopen and verify exact record count matches what succeeded.
        const sf2 = try file_mod.StdFile.create(testing.allocator);
        var db2 = try TreeDBM.init(sf2.asFile(), testing.allocator);
        defer db2.deinit(io);
        try testing.expect(db2.open(io, run_path, false, .{}).isOk());
        try testing.expectEqual(expected_surviving, db2.countSimple());
        try testing.expect(db2.close(io).isOk());
    }
}

test "TreeDBM: LockPolicy returns INFEASIBLE_ERROR on contended DB and leaf locks without refcount leaks (#13, #46)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);
    const db_path = try std.fmt.allocPrint(alloc, "{s}/lock_policy.tkt", .{dir_path});
    defer alloc.free(db_path);

    const sf = try file_mod.StdFile.create(alloc);
    var db = try TreeDBM.init(sf.asFile(), alloc);
    defer db.deinit(io);
    try std.testing.expect(db.open(io, db_path, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());

    db.setLockTimeoutNs(0);
    try std.testing.expectEqual(@as(i64, 0), db.getLockTimeoutNs());
    // Embedded hash_dbm stays blocking so internal page loads/flushes never corrupt tree state.
    try std.testing.expectEqual(@as(i64, -1), db.impl.hash_dbm.getLockTimeoutNs());

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);

    // 1. Contended outer DB mutex.
    db.impl.mutex.lockUncancelable(io);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.get(io, "k1", &val).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.set(io, "k2", "v2", true, null).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.remove(io, "k1").code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.clear(io).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.rebuild(io).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.synchronize(io, false).code);
    db.impl.mutex.unlock(io);

    // 2. Contended leaf mutex (must release leaf refcount cleanly so close succeeds).
    const leaf = try db.impl.loadLeafNode(io, db.impl.first_id, true);
    leaf.mutex.lockUncancelable(io);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.get(io, "k1", &val).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.set(io, "k1", "v2", true, null).code);
    db.setLockTimeoutNs(2_000_000);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.remove(io, "k1").code);
    leaf.mutex.unlock(io);
    db.impl.releaseLeafNode(io, leaf.id);

    // 3. Database remains healthy, untouched, and closes with 0 leaked page refs.
    db.setLockTimeoutNs(0);
    try std.testing.expect(db.isHealthy());
    try std.testing.expect(db.get(io, "k1", &val).isOk());
    try std.testing.expectEqualStrings("v1", val.items);
    try std.testing.expect(db.close(io).isOk());
}

test "TreeDBM: a cursor outliving its never-opened or closed database is orphaned, not freed" {
    const io = std.testing.io;
    // Never opened: deinit must leave the cursor's impl to the cursor.
    {
        const sf = try file_mod.StdFile.create(testing.allocator);
        var db = try TreeDBM.init(sf.asFile(), testing.allocator);
        var cur = try db.makeCursor(io);
        db.deinit(io);
        try testing.expectEqual(Code.PRECONDITION_ERROR, cur.first(io).code);
        cur.deinit(io);
    }
    // Cursor registered after close(): same.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try tmpDbPath(&tmp, &pb, "orphan.tkt");
        var db = try openTestDB(path, .{});
        try testing.expect(db.set(io, "a", "1", true, null).isOk());
        try testing.expect(db.close(io).isOk());
        var cur = try db.makeCursor(io);
        db.deinit(io);
        try testing.expectEqual(Code.PRECONDITION_ERROR, cur.get(io, null, null).code);
        cur.deinit(io);
    }
}

test "TreeDBM: cursor remove loop from first() removes every record across leaves (C++ ProcessImpl)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "rmloop.tkt");
    var db = try openTestDB(path, .{ .max_page_size = 64 });
    defer db.deinit(io);
    const n = 200;
    var kb: [16]u8 = undefined;
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i});
        try testing.expect(db.set(io, k, "vvvvvvvvvv", true, null).isOk());
    }
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try testing.expect(cur.first(io).isOk());
    var removed: usize = 0;
    var old_key: std.ArrayList(u8) = .empty;
    defer old_key.deinit(testing.allocator);
    while (true) {
        const st = cur.remove(io, &old_key, null);
        if (!st.isOk()) {
            try testing.expectEqual(Code.NOT_FOUND_ERROR, st.code);
            break;
        }
        const want = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{removed});
        try testing.expectEqualStrings(want, old_key.items);
        removed += 1;
    }
    try testing.expectEqual(@as(usize, n), removed);
    try testing.expectEqual(@as(i64, 0), db.countSimple());
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: cursor get/set/remove move to the next record when the current one is gone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "gone.tkt");
    var db = try openTestDB(path, .{ .max_page_size = 64 });
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..200) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i});
        try testing.expect(db.set(io, k, "vvvvvvvvvv", true, null).isOk());
    }
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(testing.allocator);
    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(testing.allocator);
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);

    // get: the record under the cursor and the rest of its leaf (and more)
    // vanish; get moves on to the next remaining record in a later leaf.
    try testing.expect(cur.jump(io, "k0050").isOk());
    for (50..80) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i});
        try testing.expect(db.remove(io, k).isOk());
    }
    try testing.expect(cur.get(io, &key, &val).isOk());
    try testing.expectEqualStrings("k0080", key.items);

    // set: operates on the next record, as C++ Iterator::Set.
    try testing.expect(db.remove(io, "k0080").isOk());
    try testing.expect(cur.set(io, "new", &key, null).isOk());
    try testing.expectEqualStrings("k0081", key.items);
    try testing.expect(db.get(io, "k0081", &val).isOk());
    try testing.expectEqualStrings("new", val.items);

    // remove: removes the next record.
    try testing.expect(db.remove(io, "k0081").isOk());
    try testing.expect(cur.remove(io, &key, null).isOk());
    try testing.expectEqualStrings("k0082", key.items);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "k0082", null).code);

    // Past the end: NOT_FOUND and the position is cleared.
    try testing.expect(cur.jump(io, "k0199").isOk());
    try testing.expect(db.remove(io, "k0199").isOk());
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, &key, null).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.next(io).code);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: iterate() continues past a record removed under the cursor" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "itrm.tkt");
    var db = try openTestDB(path, .{});
    defer db.deinit(io);
    try testing.expect(db.set(io, "a", "1", true, null).isOk());
    try testing.expect(db.set(io, "b", "2", true, null).isOk());
    try testing.expect(db.set(io, "c", "3", true, null).isOk());
    var it = try db.iterate(testing.allocator, io);
    defer it.deinit(io);
    var seen: [4]u8 = undefined;
    var n: usize = 0;
    while (try it.next(io)) |e| {
        seen[n] = e.key[0];
        n += 1;
        // The cursor now points at "b"; removing it must not end the scan.
        if (e.key[0] == 'a') try testing.expect(db.remove(io, "b").isOk());
    }
    try testing.expectEqualStrings("ac", seen[0..n]);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: reopening the same instance frees the previous page caches" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "reopen.tkt");
    var db = try openTestDB(path, .{});
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..50) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d}", .{i});
        try testing.expect(db.set(io, k, "v", true, null).isOk());
    }
    try testing.expect(db.close(io).isOk());
    try testing.expect(db.open(io, path, true, .{}).isOk());
    try testing.expectEqual(@as(i64, 50), db.countSimple());
    try testing.expect(db.close(io).isOk());
    // testing.allocator reports any leaked cache map/LRU storage.
}

test "TreeDBM: close resets counters, metadata and tuning as C++ Close" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "reset.tkt");
    var pb2: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path2 = try tmpDbPath(&tmp, &pb2, "reset2.tkt");
    var db = try openTestDB(path, .{ .max_page_size = 64, .max_branches = 4, .max_cached_pages = 50 });
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..300) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i});
        try testing.expect(db.set(io, k, "vvvvvvvvvv", true, null).isOk());
    }
    try testing.expect(db.setOpaqueMetadata("opaque").isOk());
    try testing.expect(db.impl.tree_level > 0);
    try testing.expect(db.close(io).isOk());

    const impl = db.impl;
    try testing.expectEqual(@as(i64, 0), impl.num_records.load(.acquire));
    try testing.expectEqual(@as(i64, 0), impl.eff_data_size.load(.acquire));
    try testing.expectEqual(@as(i64, 0), impl.root_id);
    try testing.expectEqual(@as(i64, 0), impl.first_id);
    try testing.expectEqual(@as(i64, 0), impl.last_id);
    try testing.expectEqual(@as(i64, 0), impl.num_leaf_nodes);
    try testing.expectEqual(@as(i64, 0), impl.num_inner_nodes);
    try testing.expectEqual(@as(i32, 0), impl.tree_level);
    try testing.expectEqual(@as(usize, 0), impl.mini_opaque.items.len);
    try testing.expectEqual(@as(usize, 0), impl.reorg_ids.count());
    try testing.expectEqual(@as(usize, 0), impl.path.items.len);
    try testing.expectEqual(@as(i32, 8130), impl.max_page_size);
    try testing.expectEqual(@as(i32, 256), impl.max_branches);
    try testing.expectEqual(@as(i32, 10000), impl.max_cached_pages);
    try testing.expect(!impl.writable and !impl.healthy and !impl.auto_restored);

    // Truncating reopen of the same file starts from zero.
    try testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
    try testing.expectEqual(@as(i64, 0), db.countSimple());
    try testing.expectEqual(@as(i64, 0), db.getEffectiveDataSize());
    try testing.expectEqual(@as(usize, 0), db.getOpaqueMetadata().len);
    try testing.expect(db.close(io).isOk());

    // A fresh file opened on the same instance does not inherit tuning.
    try testing.expect(db.open(io, path2, true, .{ .truncate = true }).isOk());
    try testing.expectEqual(@as(i32, 8130), db.impl.max_page_size);
    try testing.expectEqual(@as(i32, 256), db.impl.max_branches);
    try testing.expectEqual(@as(i32, 0), db.impl.tree_level);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: SimpleCache.add leaves no entry behind when it runs out of memory" {
    // Fail each allocation add makes in turn; a failed add must leave the
    // cache without the node, or callers that free the node on error leave
    // a dangling pointer in the map.
    var fail_index: usize = 0;
    while (fail_index < 4) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const a = fa.allocator();
        var cache = SimpleCache(u32).init(4);
        defer cache.deinit(a);
        var x: u32 = 7;
        cache.add(5, &x, a) catch {
            try testing.expect(cache.map.get(5) == null);
            try testing.expectEqual(@as(usize, 0), cache.count());
            try testing.expectEqual(@as(usize, 0), cache.lru.items.len);
            continue;
        };
        try testing.expect(cache.get(5, true) == &x);
        try testing.expectEqual(@as(usize, 1), cache.lru.items.len);
    }
}

test "TreeDBM: writing processFirst and popFirst write to the UpdateLogger (C++ ProcessFirst)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "poplog.tkt");
    var db = try openTestDB(path, .{});
    defer db.deinit(io);
    try testing.expect(db.set(io, "a", "1", true, null).isOk());
    try testing.expect(db.set(io, "b", "2", true, null).isOk());
    var mock_ctx: TreeMockLoggerCtx = .{};
    var mock_logger: UpdateLogger = .{
        .ctx = @ptrCast(@alignCast(&mock_ctx)),
        .vtable = &.{ .writeSet = treeMockWriteSet, .writeRemove = treeMockWriteRemove, .writeClear = treeMockWriteClear },
    };
    db.setUpdateLogger(&mock_logger);
    const SetFirst = struct {
        pub fn processFull(_: *@This(), _: []const u8, _: []const u8) RecordAction {
            return .{ .set = "x" };
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var set_first: SetFirst = .{};
    try testing.expect(db.processFirst(io, &set_first, true).isOk());
    try testing.expect(db.popFirst(io, null, null).isOk());
    try testing.expectEqual(@as(i64, 1), db.countSimple());
    try testing.expectEqualStrings("set(a,x);remove(a);", mock_ctx.calls());
    db.setUpdateLogger(null);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: Cursor.step reports a failed move instead of SUCCESS (C++ Iterator::Step)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "step.tkt");
    var db = try openTestDB(path, .{ .max_page_size = 64 });
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..200) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i});
        try testing.expect(db.set(io, k, "vvvvvvvvvv", true, null).isOk());
    }
    try testing.expect(db.synchronize(io, false).isOk());
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);

    // Put the cursor on the last record of the first leaf.
    try testing.expect(cur.first(io).isOk());
    const first_leaf = try db.impl.loadLeafNode(io, cur.impl.leaf_id, false);
    const next_id = first_leaf.next_id;
    const last_key = try testing.allocator.dupe(u8, first_leaf.records.items[first_leaf.records.items.len - 1].key);
    defer testing.allocator.free(last_key);
    db.impl.releaseLeafNode(io, first_leaf.id);
    try testing.expect(next_id != 0);
    try testing.expect(cur.jump(io, last_key).isOk());

    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(testing.allocator);
    {
        // Hold the next leaf so the move past this leaf cannot lock it.
        const next_leaf = try db.impl.loadLeafNode(io, next_id, false);
        defer db.impl.releaseLeafNode(io, next_id);
        next_leaf.mutex.lockUncancelable(io);
        defer next_leaf.mutex.unlock(io);
        db.setLockTimeoutNs(0);
        defer db.setLockTimeoutNs(-1);
        try testing.expectEqual(Code.INFEASIBLE_ERROR, cur.step(io, &key, null).code);
        try testing.expectEqualStrings(last_key, key.items);
    }

    // At the last record, the move off the end is not an error.
    try testing.expect(cur.last(io).isOk());
    try testing.expect(cur.step(io, &key, null).isOk());
    try testing.expectEqualStrings("k0199", key.items);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.step(io, &key, null).code);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: clear() resets the position of live cursors (C++ Clear)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "clearcur.tkt");
    var db = try openTestDB(path, .{ .max_page_size = 64 });
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..200) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i});
        try testing.expect(db.set(io, k, "vvvvvvvvvv", true, null).isOk());
    }
    try testing.expect(db.synchronize(io, false).isOk());
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try testing.expect(cur.jump(io, "k0150").isOk());
    // The cursor sits on a leaf that clear() deletes.
    try testing.expect(cur.impl.leaf_id != LEAF_NODE_ID_BASE);
    try testing.expect(db.clear(io).isOk());
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.next(io).code);
    // A new record after clear() is reachable from a fresh positioning.
    try testing.expect(db.set(io, "z", "1", true, null).isOk());
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(testing.allocator);
    try testing.expect(cur.first(io).isOk());
    try testing.expect(cur.get(io, &key, null).isOk());
    try testing.expectEqualStrings("z", key.items);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: cursor moves on a closed database return PRECONDITION_ERROR (C++ First/Last/Jump*)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "closedcur.tkt");
    var db = try openTestDB(path, .{});
    defer db.deinit(io);
    try testing.expect(db.set(io, "a", "1", true, null).isOk());
    try testing.expect(db.close(io).isOk());
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try testing.expectEqual(Code.PRECONDITION_ERROR, cur.first(io).code);
    try testing.expectEqual(Code.PRECONDITION_ERROR, cur.last(io).code);
    try testing.expectEqual(Code.PRECONDITION_ERROR, cur.jump(io, "a").code);
    try testing.expectEqual(Code.PRECONDITION_ERROR, cur.jumpLower(io, "a", true).code);
    try testing.expectEqual(Code.PRECONDITION_ERROR, cur.jumpUpper(io, "a", true).code);
    // Unpositioned, as C++ Next/Previous: NOT_FOUND.
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.next(io).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.previous(io).code);
    // Reopened, the same cursor works.
    try testing.expect(db.open(io, path, true, .{}).isOk());
    try testing.expect(cur.first(io).isOk());
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(testing.allocator);
    try testing.expect(cur.get(io, &key, null).isOk());
    try testing.expectEqualStrings("a", key.items);
    try testing.expect(db.close(io).isOk());
}

test "TreeDBM: hard rebuild synchronizes the parent directory through HashDBM" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "hardsync.tkt");
    var db = try openTestDB(path, .{});
    defer db.deinit(io);
    var kb: [16]u8 = undefined;
    for (0..50) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d}", .{i});
        try testing.expect(db.set(io, k, "v", true, null).isOk());
    }
    const before = file_mod.test_dir_sync_count.load(.monotonic);
    try testing.expect(db.rebuildAdvanced(io, .{}, false, true).isOk());
    try testing.expectEqual(before + 1, file_mod.test_dir_sync_count.load(.monotonic));
    try testing.expectEqual(@as(i64, 50), db.countSimple());
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(testing.allocator);
    try testing.expect(db.get(io, "k42", &v).isOk());
    try testing.expectEqualStrings("v", v.items);
    try testing.expect(db.close(io).isOk());
}

// Upstream tkrzw_dbm_test_common.h CommonDBMTest::IteratorBoundTest (1434-1442)
// and tkrzw_dbm_tree.cc TreeDBMIteratorImpl::First/Last/Jump/JumpLower/JumpUpper
// (2142-2245): on an empty database or past either end the move returns
// SUCCESS and leaves the cursor unpositioned; Get then returns NOT_FOUND.
test "TreeDBM: cursor first/last/jump* succeed unpositioned on an empty database and past the ends (C++ IteratorBoundTest)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tmpDbPath(&tmp, &pb, "itbound.tkt");
    var db = try openTestDB(path, .{});
    defer db.deinit(io);
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try testing.expectEqual(Code.SUCCESS, cur.first(io).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.SUCCESS, cur.last(io).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.SUCCESS, cur.jump(io, "").code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.SUCCESS, cur.jumpLower(io, "", true).code);
    try testing.expectEqual(Code.SUCCESS, cur.jumpLower(io, "", false).code);
    try testing.expectEqual(Code.SUCCESS, cur.jumpUpper(io, "", true).code);
    try testing.expectEqual(Code.SUCCESS, cur.jumpUpper(io, "", false).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    var kb: [4]u8 = undefined;
    for (1..9) |i| {
        const k = try std.fmt.bufPrint(&kb, "{d}", .{i});
        try testing.expect(db.set(io, k, k, false, null).isOk());
    }
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(testing.allocator);
    // Past the end: SUCCESS, unpositioned.
    try testing.expectEqual(Code.SUCCESS, cur.jump(io, "9").code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.SUCCESS, cur.jumpUpper(io, "8", false).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.SUCCESS, cur.jumpLower(io, "1", false).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.SUCCESS, cur.jumpLower(io, "0", true).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    // Inside the range the moves still position.
    try testing.expectEqual(Code.SUCCESS, cur.jumpUpper(io, "8", true).code);
    try testing.expect(cur.get(io, &key, null).isOk());
    try testing.expectEqualStrings("8", key.items);
    // After removing every record, first/last are SUCCESS and unpositioned.
    for (1..9) |i| {
        const k = try std.fmt.bufPrint(&kb, "{d}", .{i});
        try testing.expect(db.remove(io, k).isOk());
    }
    try testing.expectEqual(Code.SUCCESS, cur.first(io).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expectEqual(Code.SUCCESS, cur.last(io).code);
    try testing.expectEqual(Code.NOT_FOUND_ERROR, cur.get(io, null, null).code);
    try testing.expect(db.close(io).isOk());
}
