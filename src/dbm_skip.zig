// Zig 0.15.2 port of tkrzw SkipDBM — file-backed static skip list database.
//
// Architecture notes:
//   - Records are appended to a flat file starting at byte 128 (METADATA_SIZE).
//   - Skip level is deterministic: computeLevel(index, step_unit, max_level).
//   - Skip pointers are written as zeros, then back-patched into prior records
//     after each new record is appended (in-order append with back-patching).
//   - For random-order inserts, RecordSorter buffers in-memory entries, flushes
//     to tmp files, then merges all sources (existing skip records, flat tmp files)
//     via a priority-queue heap during finishStorage.
//   - Thread safety: std.Io.RwLock protects file access; atomics for record_count.
//   - File header (128 bytes): magic, version, params, metadata, dirty-close markers.

const std = @import("std");
const lib_common = @import("lib_common.zig");
const thread_util = @import("thread_util.zig");
const file_mod = @import("file.zig");
const file_util = @import("file_util.zig");
const str_util = @import("str_util.zig");
const varint = @import("varint.zig");
const time_util = @import("time_util.zig");
const dbm_mod = @import("dbm.zig");

pub const Status = lib_common.Status;
pub const Code = lib_common.Code;
pub const KeyComparator = lib_common.KeyComparator;
pub const lexicalKeyComparator = lib_common.lexicalKeyComparator;
pub const RecordAction = dbm_mod.RecordAction;
pub const UpdateLogger = dbm_mod.UpdateLogger;
pub const File = file_mod.File;
pub const OpenOptions = file_mod.OpenOptions;
pub const StdFile = file_mod.StdFile;
pub const FlatRecord = file_util.FlatRecord;
pub const FlatRecordReader = file_util.FlatRecordReader;
pub const RecordType = file_util.RecordType;

// ---------------------------------------------------------------------------
// Constants (Phase 1)
// ---------------------------------------------------------------------------

const METADATA_SIZE: i64 = 128;
const META_MAGIC_DATA: []const u8 = "TkrzwSDB\n";
const RECORD_MAGIC: u8 = 0xFF;
const CLOSURE_FLAG_NONE: u8 = 0x00;
const CLOSURE_FLAG_CLOSE: u8 = 0x01;
const REMOVING_VALUE: []const u8 = &[_]u8{ 0xDE, 0xAD, 0x00, 0x19, 0x78, 0x02, 0x11 };
const PKG_MAJOR_VERSION: u8 = 1;
const PKG_MINOR_VERSION: u8 = 0;
pub const DEFAULT_OFFSET_WIDTH: u8 = 4;
pub const DEFAULT_STEP_UNIT: u8 = 4;
pub const DEFAULT_MAX_LEVEL: u8 = 14;
pub const DEFAULT_SORT_MEM_SIZE: i64 = 256 * 1024 * 1024;
pub const DEFAULT_MAX_CACHED_RECORDS: i32 = 65536;
const MIN_OFFSET_WIDTH: u8 = 3;
const MAX_OFFSET_WIDTH: u8 = 6;
const MIN_STEP_UNIT: u8 = 2;
const MAX_STEP_UNIT: u8 = 64;
const MIN_MAX_LEVEL: u8 = 1;
const MAX_MAX_LEVEL: u8 = 32;
const MIN_SORT_MEM_SIZE: i64 = 1024;
const MAX_SORT_MEM_SIZE: i64 = 8 * 1024 * 1024 * 1024;
const MIN_MAX_CACHED_RECORDS: i32 = 1;
const MAX_MAX_CACHED_RECORDS: i32 = 16 * 1024 * 1024;
const SKIP_RECORD_READ_BUFFER_SIZE: usize = 256;
const SKIP_RECORD_READ_DATA_SIZE: usize = 32;
pub const OPAQUE_METADATA_SIZE: usize = 64;
const REC_MEM_FOOT: usize = 8;

// ---------------------------------------------------------------------------
// Enums and Type Aliases (Phase 1)
// ---------------------------------------------------------------------------

pub const RestoreMode = enum(i32) {
    restore_default = 0,
    restore_sync = 1,
    restore_read_only = 2,
    restore_noop = 3,
};
/// OR-able modifier: skip shortcut records during restore. Matches C++ RESTORE_NO_SHORTCUTS.
pub const RESTORE_NO_SHORTCUTS: i32 = 1 << 16;
/// OR-able modifier: use hard sync during restore. Matches C++ RESTORE_WITH_HARDSYNC.
pub const RESTORE_WITH_HARDSYNC: i32 = 1 << 17;

/// As C++ SkipDBM::TuningParameters, a negative value (the default) leaves a
/// setting unspecified. Opening a new file then uses DEFAULT_OFFSET_WIDTH,
/// DEFAULT_STEP_UNIT, DEFAULT_MAX_LEVEL, DEFAULT_SORT_MEM_SIZE and
/// DEFAULT_MAX_CACHED_RECORDS (an existing file keeps its own tuning), and
/// a rebuild computes the offset width and maximum level from the records
/// and uses the default step unit. Values given are clamped into range.
pub const TuningParameters = struct {
    offset_width: i32 = -1,
    step_unit: i32 = -1,
    max_level: i32 = -1,
    restore_mode: i32 = 0,
    sort_mem_size: i64 = -1,
    insert_in_order: bool = false,
    /// Unspecified when 0 or negative, as in C++.
    max_cached_records: i32 = -1,
};

pub const ReducerType = *const fn (key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8;

// ---------------------------------------------------------------------------
// Helper Functions
// ---------------------------------------------------------------------------

fn currentTimeMicros(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toMicroseconds();
}

/// base^exp, saturating at the largest i64: with step units up to 64 and
/// up to 32 levels the exact power can pass 2^63, and every caller compares
/// it with a record count or an index, which a saturated value still
/// exceeds. C++ computes these powers in double (ShouldBeRebuilt) or with
/// signed overflow.
fn powI64(base: i64, exp: u8) i64 {
    var result: i64 = 1;
    var i: u8 = 0;
    while (i < exp) : (i += 1) {
        result *|= base;
    }
    return result;
}

fn computeLevel(index: i64, step_unit: u8, max_level: u8) u8 {
    var level: u8 = 0;
    var idx = index;
    while (level < max_level and @mod(idx, @as(i64, step_unit)) == 0) {
        idx = @divTrunc(idx, @as(i64, step_unit));
        level += 1;
    }
    return level;
}

fn saveMetadata(impl: *SkipDBMImpl, io: std.Io, file: File, finish: bool) Status {
    impl.cyclic_magic +%= 1;

    var buf: [METADATA_SIZE]u8 = undefined;
    @memset(&buf, 0);

    @memcpy(buf[0..9], META_MAGIC_DATA);
    buf[9] = impl.cyclic_magic;
    buf[10] = impl.pkg_major_version;
    buf[11] = impl.pkg_minor_version;
    buf[12] = impl.offset_width;
    buf[13] = impl.step_unit;
    buf[14] = impl.max_level;

    if (finish) {
        buf[15] = impl.closure_flags | CLOSURE_FLAG_CLOSE;
    } else {
        buf[15] = 0; // CLOSURE_FLAG_NONE — file is open, not cleanly closed
    }

    var tmp_buf: [8]u8 = undefined;
    const num_rec_bytes = str_util.intToStrBigEndian(@as(u64, @bitCast(impl.num_records)), 8, &tmp_buf);
    @memcpy(buf[24..32], num_rec_bytes);
    const eff_bytes = str_util.intToStrBigEndian(@as(u64, @bitCast(impl.eff_data_size)), 8, &tmp_buf);
    @memcpy(buf[32..40], eff_bytes);
    const file_bytes = str_util.intToStrBigEndian(@as(u64, @bitCast(impl.file_size)), 8, &tmp_buf);
    @memcpy(buf[40..48], file_bytes);
    const ts_bytes = str_util.intToStrBigEndian(@as(u64, @bitCast(impl.timestamp)), 8, &tmp_buf);
    @memcpy(buf[48..56], ts_bytes);
    const db_bytes = str_util.intToStrBigEndian(@as(u64, impl.db_type), 4, &tmp_buf);
    @memcpy(buf[56..60], db_bytes[0..4]);

    @memcpy(buf[62..126], &impl.opaque_metadata);

    buf[127] = impl.cyclic_magic;

    const status = file.write(io, 0, &buf);
    return status;
}

fn loadMetadata(impl: *SkipDBMImpl, io: std.Io, file: File) Status {
    var buf: [METADATA_SIZE]u8 = undefined;
    const read_status = file.read(io, 0, &buf);
    if (!read_status.isOk()) {
        return read_status;
    }

    if (!std.mem.eql(u8, buf[0..9], META_MAGIC_DATA)) {
        return Status.init(.BROKEN_DATA_ERROR);
    }

    const cyclic_front = buf[9];
    const cyclic_back = buf[127];
    impl.dirty_close = (cyclic_front != cyclic_back);
    impl.cyclic_magic = cyclic_front;

    impl.pkg_major_version = buf[10];
    impl.pkg_minor_version = buf[11];
    impl.offset_width = buf[12];
    impl.step_unit = buf[13];
    impl.max_level = buf[14];
    impl.closure_flags = buf[15];

    if (impl.offset_width < MIN_OFFSET_WIDTH or impl.offset_width > MAX_OFFSET_WIDTH) {
        return Status.init(.BROKEN_DATA_ERROR);
    }
    if (impl.step_unit < MIN_STEP_UNIT or impl.step_unit > MAX_STEP_UNIT) {
        return Status.init(.BROKEN_DATA_ERROR);
    }
    if (impl.max_level < MIN_MAX_LEVEL or impl.max_level > MAX_MAX_LEVEL) {
        return Status.init(.BROKEN_DATA_ERROR);
    }

    impl.num_records = @as(i64, @bitCast(str_util.strToIntBigEndian(buf[24..32])));
    impl.eff_data_size = @as(i64, @bitCast(str_util.strToIntBigEndian(buf[32..40])));
    impl.file_size = @as(i64, @bitCast(str_util.strToIntBigEndian(buf[40..48])));
    impl.timestamp = @as(i64, @bitCast(str_util.strToIntBigEndian(buf[48..56])));
    impl.db_type = @as(u32, @intCast(str_util.strToIntBigEndian(buf[56..60])));

    @memcpy(&impl.opaque_metadata, buf[62..126]);

    return Status.init(.SUCCESS);
}

// ---------------------------------------------------------------------------
// CachedBlob
// ---------------------------------------------------------------------------

const CachedBlob = struct {
    data: []u8,
};

// ---------------------------------------------------------------------------
// SkipRecord (Phase 2)
// ---------------------------------------------------------------------------

const SkipRecord = struct {
    file: File,
    offset_width: u8,
    step_unit: u8,
    max_level: u8,
    level: u8,
    offset: i64,
    index: i64,
    whole_size: usize,
    key_size: usize,
    value_size: usize,
    skip_offsets: [MAX_MAX_LEVEL]i64,
    key_ptr: []const u8,
    value_ptr: ?[]const u8,
    body_offset: i64,
    buf: [SKIP_RECORD_READ_BUFFER_SIZE]u8,
    body_buf: ?[]u8,
    allocator: std.mem.Allocator,

    fn init(file: File, offset_width: u8, step_unit: u8, max_level: u8, allocator: std.mem.Allocator) SkipRecord {
        var skip_offsets: [MAX_MAX_LEVEL]i64 = undefined;
        for (0..MAX_MAX_LEVEL) |i| {
            skip_offsets[i] = 0;
        }
        return .{
            .file = file,
            .offset_width = offset_width,
            .step_unit = step_unit,
            .max_level = max_level,
            .level = 0,
            .offset = 0,
            .index = 0,
            .whole_size = 0,
            .key_size = 0,
            .value_size = 0,
            .skip_offsets = skip_offsets,
            .key_ptr = &.{},
            .value_ptr = null,
            .body_offset = 0,
            .buf = undefined,
            .body_buf = null,
            .allocator = allocator,
        };
    }

    fn deinit(self: *SkipRecord) void {
        if (self.body_buf) |buf| {
            self.allocator.free(buf);
        }
    }

    fn setData(self: *SkipRecord, index: i64, key: []const u8, value: []const u8) void {
        self.level = computeLevel(index, self.step_unit, self.max_level);
        self.index = index;
        self.key_ptr = key;
        self.key_size = key.len;
        self.value_ptr = value;
        self.value_size = value.len;

        const key_size_varint = varint.sizeVarNum(@as(u64, key.len));
        const value_size_varint = varint.sizeVarNum(@as(u64, value.len));
        self.whole_size = 1 + self.offset_width * self.level + key_size_varint + value_size_varint + key.len + value.len;
    }

    fn write(self: *SkipRecord, io: std.Io) Status {
        var stack_buf: [4096]u8 = undefined;
        const write_buf = if (self.whole_size <= 4096)
            stack_buf[0..self.whole_size]
        else
            self.allocator.alloc(u8, self.whole_size) catch {
                return Status.init(.SYSTEM_ERROR);
            };
        defer if (self.whole_size > 4096) self.allocator.free(write_buf);

        write_buf[0] = RECORD_MAGIC;

        var offset: usize = 1;
        for (0..self.level) |_| {
            for (0..self.offset_width) |_| {
                write_buf[offset] = 0;
                offset += 1;
            }
        }

        offset += varint.writeVarNum(write_buf[offset..], @as(u64, self.key_size));

        offset += varint.writeVarNum(write_buf[offset..], @as(u64, self.value_size));

        @memcpy(write_buf[offset .. offset + self.key_size], self.key_ptr);
        offset += self.key_size;

        @memcpy(write_buf[offset .. offset + self.value_size], self.value_ptr.?);
        offset += self.value_size;

        var append_offset: i64 = 0;
        if (!self.file.append(io, write_buf, &append_offset).isOk()) {
            return Status.init(.SYSTEM_ERROR);
        }
        self.offset = append_offset;
        return Status.init(.SUCCESS);
    }

    fn readMetadataKey(self: *SkipRecord, io: std.Io, offset: i64, index: i64) Status {
        self.level = computeLevel(index, self.step_unit, self.max_level);
        self.index = index;
        self.offset = offset;

        const min_record_size = 1 + self.offset_width * self.level + 2;
        const read_size = min_record_size + SKIP_RECORD_READ_DATA_SIZE;
        const file_size = self.file.getSizeSimple();

        if (file_size < offset) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        const record_size = @min(read_size, @as(usize, @intCast(file_size - offset)));
        if (record_size < min_record_size) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        const read_status = self.file.read(io, offset, self.buf[0..record_size]);
        if (!read_status.isOk()) {
            return read_status;
        }

        if (self.buf[0] != RECORD_MAGIC) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        for (0..self.level) |i| {
            const slice_start = 1 + i * self.offset_width;
            const slice_end = slice_start + self.offset_width;
            self.skip_offsets[i] = @as(i64, @intCast(str_util.strToIntBigEndian(self.buf[slice_start..slice_end])));
        }

        for (self.level..MAX_MAX_LEVEL) |i| {
            self.skip_offsets[i] = 0;
        }

        var varint_offset: usize = 1 + self.offset_width * self.level;
        var key_size_u64: u64 = 0;
        const ks = varint.readVarNum(self.buf[varint_offset..record_size], &key_size_u64);
        const key_size = key_size_u64;
        if (ks == 0) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        varint_offset += ks;
        if (varint_offset >= record_size) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        var value_size_u64: u64 = 0;
        const vs = varint.readVarNum(self.buf[varint_offset..record_size], &value_size_u64);
        const value_size = value_size_u64;
        if (vs == 0) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        varint_offset += vs;

        const header_size = 1 + self.offset_width * self.level + ks + vs;
        self.whole_size = header_size + key_size + value_size;
        self.body_offset = offset + @as(i64, @intCast(header_size));

        self.key_size = key_size;
        self.value_size = value_size;
        self.value_ptr = null;

        const remaining = record_size - header_size;
        if (remaining >= key_size + value_size) {
            self.key_ptr = self.buf[header_size .. header_size + key_size];
            self.value_ptr = self.buf[header_size + key_size .. header_size + key_size + value_size];
        } else {
            self.key_ptr = &.{};
        }

        if (@as(i64, @intCast(offset + @as(i64, @intCast(self.whole_size)))) > file_size) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        return Status.init(.SUCCESS);
    }

    fn readBody(self: *SkipRecord, io: std.Io) Status {
        const needed_size = self.key_size + self.value_size;

        if (self.body_buf != null and self.body_buf.?.len >= needed_size) {
            // Reuse existing buffer
        } else {
            if (self.body_buf) |buf| {
                self.allocator.free(buf);
            }
            const buf_alloc = self.allocator.alloc(u8, needed_size) catch {
                return Status.init(.SYSTEM_ERROR);
            };
            self.body_buf = buf_alloc;
        }

        // Read only the needed bytes: the reused buffer may be larger than
        // the current record's body (e.g. after a preceding large record),
        // and over-reading past EOF surfaces as a spurious short read.
        const read_status = self.file.read(io, self.body_offset, self.body_buf.?[0..needed_size]);
        if (!read_status.isOk()) {
            return read_status;
        }

        self.key_ptr = self.body_buf.?[0..self.key_size];
        self.value_ptr = self.body_buf.?[self.key_size .. self.key_size + self.value_size];

        return Status.init(.SUCCESS);
    }

    fn updatePastRecords(self: *SkipRecord, io: std.Io, _index: i64, rec_offset: i64, past_offsets: *[MAX_MAX_LEVEL]i64) Status {
        var past_index_diff: i64 = 1;
        for (0..self.level) |i| {
            // Saturates: record 0 has every level, and step_unit^level can
            // pass 2^63 (64^14 = 2^84). Such a distance never reaches a past
            // record, whose offset is then 0 and skipped below; C++ computes
            // the same product with signed overflow.
            past_index_diff *|= @as(i64, self.step_unit);
            const past_offset = past_offsets[i];
            if (past_offset <= 0) continue;

            // Verify the past record actually has a skip slot at level i.
            // The past record is at ordinal (index - past_index_diff); its level is
            // determined by how many times step_unit divides that index.
            var past_index = _index - past_index_diff;
            var past_level: usize = 0;
            while (past_level < self.max_level and @mod(past_index, @as(i64, self.step_unit)) == 0) {
                past_index = @divTrunc(past_index, @as(i64, self.step_unit));
                past_level += 1;
            }
            if (i > past_level) break; // past record doesn't have this level; stop here

            var patch_buf: [8]u8 = undefined;
            _ = str_util.intToStrBigEndian(@as(u64, @intCast(rec_offset)), self.offset_width, &patch_buf);

            const write_offset = past_offset + 1 + @as(i64, @intCast(i)) * @as(i64, self.offset_width);
            const write_status = self.file.write(io, write_offset, patch_buf[0..self.offset_width]);
            if (!write_status.isOk()) {
                return write_status;
            }
        }

        for (0..self.level) |i| {
            past_offsets[i] = rec_offset;
        }

        return Status.init(.SUCCESS);
    }

    fn serialize(self: *SkipRecord, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const offset_size = self.offset_width;
        const level_size = varint.sizeVarNum(@as(u64, self.level));
        const skip_offsets_size = @as(usize, self.level) * 8;
        const key_size_size = varint.sizeVarNum(@as(u64, self.key_size));
        const value_size_size = varint.sizeVarNum(@as(u64, self.value_size));
        const has_value_size: usize = 1;

        const total_size = offset_size + level_size + skip_offsets_size + key_size_size + value_size_size + has_value_size + self.key_size + (if (self.value_ptr != null) self.value_size else 0);

        var blob = try allocator.alloc(u8, total_size);
        var pos: usize = 0;

        var offset_buf: [8]u8 = undefined;
        const offset_bytes = str_util.intToStrBigEndian(@as(u64, @intCast(self.offset)), self.offset_width, &offset_buf);
        @memcpy(blob[pos .. pos + self.offset_width], offset_bytes);
        pos += self.offset_width;

        pos += varint.writeVarNum(blob[pos..], @as(u64, self.level));

        for (0..self.level) |i| {
            std.mem.writeInt(u64, blob[pos..][0..8], @as(u64, @intCast(self.skip_offsets[i])), .big);
            pos += 8;
        }

        pos += varint.writeVarNum(blob[pos..], @as(u64, self.key_size));
        pos += varint.writeVarNum(blob[pos..], @as(u64, self.value_size));

        blob[pos] = if (self.value_ptr != null) 1 else 0;
        pos += 1;

        @memcpy(blob[pos .. pos + self.key_size], self.key_ptr);
        pos += self.key_size;

        if (self.value_ptr) |val| {
            @memcpy(blob[pos .. pos + val.len], val);
            pos += val.len;
        }

        return blob;
    }

    fn deserialize(self: *SkipRecord, index: i64, blob: []const u8) Status {
        self.index = index;
        var pos: usize = 0;

        if (blob.len < self.offset_width) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        self.offset = @as(i64, @intCast(str_util.strToIntBigEndian(blob[pos .. pos + self.offset_width])));
        pos += self.offset_width;

        var level_u64: u64 = 0;
        const level_size = varint.readVarNum(blob[pos..], &level_u64);
        if (level_size == 0) {
            return Status.init(.BROKEN_DATA_ERROR);
        }
        self.level = @as(u8, @intCast(level_u64));
        pos += level_size;

        if (self.level > MAX_MAX_LEVEL) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        for (0..self.level) |i| {
            if (pos + 8 > blob.len) {
                return Status.init(.BROKEN_DATA_ERROR);
            }
            self.skip_offsets[i] = @as(i64, @intCast(str_util.strToIntBigEndian(blob[pos .. pos + 8])));
            pos += 8;
        }

        for (self.level..MAX_MAX_LEVEL) |i| {
            self.skip_offsets[i] = 0;
        }

        var key_size_u64: u64 = 0;
        const key_size_bytes = varint.readVarNum(blob[pos..], &key_size_u64);
        if (key_size_bytes == 0) {
            return Status.init(.BROKEN_DATA_ERROR);
        }
        self.key_size = key_size_u64;
        pos += key_size_bytes;

        var value_size_u64: u64 = 0;
        const value_size_bytes = varint.readVarNum(blob[pos..], &value_size_u64);
        if (value_size_bytes == 0) {
            return Status.init(.BROKEN_DATA_ERROR);
        }
        self.value_size = value_size_u64;
        pos += value_size_bytes;

        if (pos >= blob.len) {
            return Status.init(.BROKEN_DATA_ERROR);
        }
        const has_value = blob[pos] != 0;
        pos += 1;

        const total_body_size = if (has_value) self.key_size + self.value_size else self.key_size;

        // Bug 4 Fix: Check buffer space with correct ordering to prevent overflow
        if (pos + total_body_size <= SKIP_RECORD_READ_BUFFER_SIZE) {
            if (pos + total_body_size > blob.len) {
                return Status.init(.BROKEN_DATA_ERROR);
            }
            @memcpy(self.buf[pos .. pos + total_body_size], blob[pos .. pos + total_body_size]);
            self.key_ptr = self.buf[pos .. pos + self.key_size];
            if (has_value) {
                self.value_ptr = self.buf[pos + self.key_size .. pos + total_body_size];
            } else {
                self.value_ptr = null;
            }
        } else {
            if (self.body_buf) |buf| {
                self.allocator.free(buf);
            }
            const new_buf = self.allocator.alloc(u8, total_body_size) catch {
                return Status.init(.SYSTEM_ERROR);
            };
            if (pos + total_body_size > blob.len) {
                self.allocator.free(new_buf);
                return Status.init(.BROKEN_DATA_ERROR);
            }
            @memcpy(new_buf, blob[pos .. pos + total_body_size]);
            self.body_buf = new_buf;
            self.key_ptr = new_buf[0..self.key_size];
            if (has_value) {
                self.value_ptr = new_buf[self.key_size..total_body_size];
            } else {
                self.value_ptr = null;
            }
        }

        // The sizes of the record as it is on disk, as C++ Deserialize
        // computes them: the serialized form has its own, larger header.
        const header_size: usize = 1 + @as(usize, self.offset_width) * self.level +
            varint.sizeVarNum(@as(u64, self.key_size)) + varint.sizeVarNum(@as(u64, self.value_size));
        self.body_offset = self.offset + @as(i64, @intCast(header_size));
        self.whole_size = header_size + self.key_size + self.value_size;

        return Status.init(.SUCCESS);
    }

    /// Loads the record at `offset`, number `index`: from the cache when it
    /// holds that record, else from the file, adding it to the cache. As C++
    /// Search and SearchByIndex: PrepareRecord, else ReadMetadataKey and Add.
    /// With `need_key` the key is read too when the first read did not reach
    /// it. A record whose key was not read is not cached, since the cache
    /// keeps the key.
    fn loadForSearch(self: *SkipRecord, io: std.Io, cache: ?*SkipRecordCache, offset: i64, index: i64, need_key: bool) Status {
        if (cache) |c| {
            if (c.prepare(index, self)) return Status.init(.SUCCESS);
        }
        const load_status = self.readMetadataKey(io, offset, index);
        if (!load_status.isOk()) return load_status;
        if (need_key and self.key_ptr.len == 0) {
            const body_status = self.readBody(io);
            if (!body_status.isOk()) return body_status;
        }
        if (cache) |c| {
            if (self.key_ptr.len == self.key_size) c.add(self);
        }
        return Status.init(.SUCCESS);
    }

    fn search(self: *SkipRecord, io: std.Io, record_base: i64, cache: ?*SkipRecordCache, key: []const u8, upper: bool) Status {
        var offset = record_base;
        var cur_idx: i64 = 0;
        var end_offset = self.file.getSizeSimple();
        // As C++: after a jump the record is already loaded.
        var rec_ready = false;

        while (offset < end_offset) {
            if (!rec_ready) {
                const load_status = self.loadForSearch(io, cache, offset, cur_idx, true);
                if (!load_status.isOk()) {
                    return load_status;
                }
            }
            rec_ready = false;

            const cmp = std.mem.order(u8, key, self.key_ptr);

            if (cmp == .eq) {
                return Status.init(.SUCCESS);
            } else if (cmp == .lt) {
                break;
            } else {
                var jumped = false;
                var lv: i8 = @as(i8, @intCast(self.level)) - 1;
                while (lv >= 0) {
                    const lv_u = @as(usize, @intCast(lv));
                    const next_off = self.skip_offsets[lv_u];

                    if (next_off == 0 or next_off >= end_offset) {
                        lv -= 1;
                        continue;
                    }

                    var next_rec = SkipRecord.init(self.file, self.offset_width, self.step_unit, self.max_level, self.allocator);
                    defer next_rec.deinit();

                    const next_idx = cur_idx + powI64(@as(i64, self.step_unit), @as(u8, @intCast(lv_u + 1)));
                    const next_status = next_rec.loadForSearch(io, cache, next_off, next_idx, true);
                    if (!next_status.isOk()) {
                        return next_status;
                    }

                    const cmp2 = std.mem.order(u8, key, next_rec.key_ptr);
                    if (cmp2 == .gt) {
                        offset = next_off;
                        cur_idx = next_idx;
                        // Free the outgoing record's heap buffer before the
                        // ownership transfer overwrites the pointer.
                        if (self.body_buf) |old_buf| {
                            self.allocator.free(old_buf);
                        }
                        // When readBody wasn't needed, key_ptr/value_ptr point
                        // into next_rec's INLINE buf, which the struct copy
                        // carries into self.buf — capture the offsets now so
                        // the slices can be repointed and don't dangle once
                        // next_rec goes out of scope.
                        const inline_ptrs = next_rec.body_buf == null and next_rec.key_ptr.len != 0;
                        const key_off = if (inline_ptrs)
                            @intFromPtr(next_rec.key_ptr.ptr) - @intFromPtr(&next_rec.buf)
                        else
                            0;
                        const val_off = if (inline_ptrs and next_rec.value_ptr != null)
                            @intFromPtr(next_rec.value_ptr.?.ptr) - @intFromPtr(&next_rec.buf)
                        else
                            0;
                        self.* = next_rec;
                        // Ownership of next_rec's heap buffers moved into self;
                        // clear them so the deferred deinit doesn't double-free.
                        next_rec.body_buf = null;
                        if (inline_ptrs) {
                            self.key_ptr = self.buf[key_off .. key_off + self.key_size];
                            if (self.value_ptr != null) {
                                self.value_ptr = self.buf[val_off .. val_off + self.value_size];
                            }
                        }
                        jumped = true;
                        rec_ready = true;
                        break;
                    } else if (cmp2 == .lt) {
                        end_offset = next_off;
                    }

                    lv -= 1;
                }

                if (!jumped) {
                    offset += @as(i64, @intCast(self.whole_size));
                    cur_idx += 1;
                }
            }
        }

        if (upper and offset < self.file.getSizeSimple()) {
            return self.loadForSearch(io, cache, offset, cur_idx, false);
        }

        return Status.init(.NOT_FOUND_ERROR);
    }

    fn searchByIndex(self: *SkipRecord, io: std.Io, record_base: i64, cache: ?*SkipRecordCache, target_index: i64) Status {
        var offset = record_base;
        var cur_idx: i64 = 0;
        var end_offset = self.file.getSizeSimple();

        while (cur_idx < target_index and offset < end_offset) {
            const load_status = self.loadForSearch(io, cache, offset, cur_idx, false);
            if (!load_status.isOk()) {
                return load_status;
            }

            var jumped = false;
            var lv: i8 = @as(i8, @intCast(self.level)) - 1;
            while (lv >= 0) {
                const lv_u = @as(usize, @intCast(lv));
                const step = powI64(@as(i64, self.step_unit), @as(u8, @intCast(lv_u + 1)));
                const next_off = self.skip_offsets[lv_u];

                if (next_off != 0 and next_off < end_offset and cur_idx + step <= target_index) {
                    offset = next_off;
                    cur_idx += step;
                    jumped = true;
                    break;
                } else if (next_off != 0 and next_off < end_offset and cur_idx + step > target_index) {
                    end_offset = next_off;
                }

                lv -= 1;
            }

            if (!jumped) {
                offset += @as(i64, @intCast(self.whole_size));
                cur_idx += 1;
            }
        }

        return self.loadForSearch(io, cache, offset, cur_idx, false);
    }
};

// ---------------------------------------------------------------------------
// SkipRecordCache
// ---------------------------------------------------------------------------

/// As C++ SkipRecordCache: holds the records searches visit whose index is a
/// multiple of cache_unit, which grows by step_unit until the cache holds at
/// most max_cached_records. Searches fill it under the shared lock, so each
/// slot is set once with a compare-and-swap; it is replaced whenever the file
/// changes (open, synchronize, clear, rebuild) under the exclusive lock.
const SkipRecordCache = struct {
    cache_unit: i64,
    records: []std.atomic.Value(?*CachedBlob),
    allocator: std.mem.Allocator,

    fn init(step_unit: u8, capacity: i32, num_records: i64, allocator: std.mem.Allocator) !*SkipRecordCache {
        var cache_unit: i64 = 1;
        while (@divTrunc(num_records, cache_unit) > @as(i64, capacity)) {
            cache_unit *= @as(i64, step_unit);
        }

        const size = @max(@divTrunc(num_records, cache_unit), 1);
        const records_arr = try allocator.alloc(std.atomic.Value(?*CachedBlob), @intCast(size));

        for (records_arr) |*slot| {
            slot.* = std.atomic.Value(?*CachedBlob).init(null);
        }

        const self = try allocator.create(SkipRecordCache);
        self.* = .{
            .cache_unit = cache_unit,
            .records = records_arr,
            .allocator = allocator,
        };
        return self;
    }

    fn deinit(self: *SkipRecordCache) void {
        for (self.records) |*slot| {
            const blob = slot.load(.acquire);
            if (blob) |b| {
                self.allocator.free(b.data);
                self.allocator.destroy(b);
            }
        }
        self.allocator.free(self.records);
        self.allocator.destroy(self);
    }

    fn prepare(self: *SkipRecordCache, index: i64, rec: *SkipRecord) bool {
        if (@mod(index, self.cache_unit) != 0) {
            return false;
        }

        const slot_idx = @divTrunc(index, self.cache_unit);
        if (slot_idx >= @as(i64, @intCast(self.records.len))) {
            return false;
        }

        const blob = self.records[@intCast(slot_idx)].load(.acquire);
        if (blob == null) {
            return false;
        }

        const status = rec.deserialize(index, blob.?.data);
        return status.isOk();
    }

    fn add(self: *SkipRecordCache, rec: *SkipRecord) void {
        if (@mod(rec.index, self.cache_unit) != 0) {
            return;
        }

        const slot_idx = @divTrunc(rec.index, self.cache_unit);
        if (slot_idx >= @as(i64, @intCast(self.records.len))) {
            return;
        }

        const blob = self.allocator.create(CachedBlob) catch {
            return;
        };

        blob.data = rec.serialize(self.allocator) catch {
            self.allocator.destroy(blob);
            return;
        };

        // Another search may have cached the record first; keep that one.
        const result = self.records[@intCast(slot_idx)].cmpxchgStrong(null, blob, .acq_rel, .acquire);

        if (result != null) {
            self.allocator.free(blob.data);
            self.allocator.destroy(blob);
        }
    }
};

// ---------------------------------------------------------------------------
// SortEntry and SortSlot
// ---------------------------------------------------------------------------

const SortEntry = struct {
    key: []u8,
    value: []u8,
    seq: u64,
};

fn sortEntryCmp(_ctx: void, a: SortEntry, b: SortEntry) bool {
    _ = _ctx;
    const ord = std.mem.order(u8, a.key, b.key);
    if (ord != .eq) return ord == .lt;
    return a.seq < b.seq;
}

const SortSlot = struct {
    id: usize,
    key: []u8,
    value: []u8,
    flat_reader: ?*FlatRecordReader,
    flat_file: ?File,
    skip_record: ?*SkipRecord,
    offset: i64,
    end_offset: i64,
    allocator: std.mem.Allocator,
};

fn sortSlotLessThan(_ctx: void, a: *SortSlot, b: *SortSlot) std.math.Order {
    _ = _ctx;
    const cmp = std.mem.order(u8, a.key, b.key);
    if (cmp != .eq) return cmp;
    if (a.id < b.id) return .lt;
    if (a.id > b.id) return .gt;
    return .eq;
}

// ---------------------------------------------------------------------------
// RecordSorter (stub for Phase 6)
// ---------------------------------------------------------------------------

const RecordSorter = struct {
    base_path: []const u8,
    max_mem_size: i64,
    current_entries: std.ArrayListUnmanaged(SortEntry) = .empty,
    current_mem_size: i64,
    tmp_paths: std.ArrayListUnmanaged([]u8) = .empty,
    tmp_file_owners: std.ArrayListUnmanaged(File) = .empty,
    /// Files of merged sources (C++ RecordSorter::TakeFileOwnership), freed at deinit.
    owned_files: std.ArrayListUnmanaged(File) = .empty,
    slots: std.ArrayListUnmanaged(SortSlot) = .empty,
    heap: std.PriorityQueue(*SortSlot, void, sortSlotLessThan) = .empty,
    finished: bool,
    tmp_file_counter: u32 = 0,
    next_seq: u64 = 0,
    allocator: std.mem.Allocator,

    fn init(base_path: []const u8, max_mem_size: i64, allocator: std.mem.Allocator) !*RecordSorter {
        // Callers pass a stack buffer (prepareStorageImpl's sorter_path_buf);
        // own a copy so base_path stays valid for the sorter's lifetime.
        const base_path_copy = try allocator.dupe(u8, base_path);
        errdefer allocator.free(base_path_copy);
        const self = try allocator.create(RecordSorter);
        self.* = .{
            .base_path = base_path_copy,
            .max_mem_size = max_mem_size,
            .current_mem_size = 0,
            .finished = false,
            .allocator = allocator,
        };
        return self;
    }

    fn deinit(self: *RecordSorter, io: std.Io) void {
        _ = io;
        const allocator = self.allocator;

        for (self.current_entries.items) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
        self.current_entries.deinit(allocator);

        for (self.slots.items) |slot| {
            allocator.free(slot.key);
            allocator.free(slot.value);
            if (slot.skip_record) |rec| {
                rec.deinit();
                allocator.destroy(rec);
            }
            if (slot.flat_reader) |reader| {
                reader.deinit();
                allocator.destroy(reader);
            }
        }
        self.slots.deinit(allocator);

        for (self.tmp_file_owners.items) |file| {
            file.deinit(allocator);
        }
        self.tmp_file_owners.deinit(allocator);

        // Slots referencing these files were freed above.
        for (self.owned_files.items) |file| {
            file.deinit(allocator);
        }
        self.owned_files.deinit(allocator);

        for (self.tmp_paths.items) |path| {
            _ = file_mod.removeFile(path);
            allocator.free(path);
        }
        self.tmp_paths.deinit(allocator);

        self.heap.deinit(self.allocator);
        allocator.free(self.base_path);
        allocator.destroy(self);
    }

    fn add(self: *RecordSorter, io: std.Io, key: []const u8, value: []const u8) !void {
        const key_dup = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_dup);

        const value_dup = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_dup);

        try self.current_entries.append(self.allocator, .{
            .key = key_dup,
            .value = value_dup,
            .seq = self.next_seq,
        });
        self.next_seq += 1;

        self.current_mem_size += @as(i64, @intCast(key.len + value.len + REC_MEM_FOOT));

        if (self.current_mem_size >= self.max_mem_size) {
            try self.flush(io);
        }
    }

    fn flush(self: *RecordSorter, io: std.Io) !void {
        if (self.current_entries.items.len == 0) {
            return;
        }

        std.sort.heap(SortEntry, self.current_entries.items, {}, sortEntryCmp);

        var tmp_path_buf: [512]u8 = undefined;
        const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}.tmp.sorter.{d}", .{ self.base_path, self.tmp_file_counter });
        self.tmp_file_counter += 1;

        const tmp_path_owned = try self.allocator.dupe(u8, tmp_path);
        const std_file_ptr = try StdFile.create(self.allocator);
        const tmp_file = std_file_ptr.asFile();

        // Ownership bookkeeping: the path, the open file, and the StdFile
        // allocation are ours only until they are registered in tmp_paths /
        // tmp_file_owners, which free/close them at deinit. The flags keep
        // the errdefer from double-freeing or double-closing on error paths.
        var path_ours = true;
        var file_ours = false;
        var std_file_ours = true;
        errdefer {
            if (path_ours) self.allocator.free(tmp_path_owned);
            if (file_ours) _ = tmp_file.close(io);
            if (std_file_ours) self.allocator.destroy(std_file_ptr);
        }

        const open_status = tmp_file.open(io, tmp_path_owned, true, .{ .truncate = true, .no_lock = true }); // process-private temp file
        if (!open_status.isOk()) {
            // vtClose is a no-op on a file that never opened successfully.
            return error.OpenFailed;
        }
        file_ours = true;

        try self.tmp_paths.append(self.allocator, tmp_path_owned);
        path_ours = false;

        try self.tmp_file_owners.append(self.allocator, tmp_file);
        file_ours = false;
        std_file_ours = false;

        // As C++ RecordSorter::Flush: each entry is one flat record holding the
        // serialized key/value pair. Writing key and value as two records would
        // lose a trailing empty value: FlatRecordReader treats a 2-byte record
        // at the end of the file as the end of the stream.
        for (self.current_entries.items) |entry| {
            const pair = try str_util.serializeStrPair(entry.key, entry.value, self.allocator);
            defer self.allocator.free(pair);
            var flat: FlatRecord = .{ .file = tmp_file, .allocator = self.allocator };
            const write_status = flat.write(io, pair, .normal);
            if (!write_status.isOk()) {
                return error.WriteFailed;
            }
        }

        for (self.current_entries.items) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
        self.current_entries.clearRetainingCapacity();
        self.current_mem_size = 0;
    }

    fn addSkipRecord(self: *RecordSorter, io: std.Io, rec: *SkipRecord, record_base: i64) !void {
        // Store skip record source for merge; will be processed in finish()
        // Note: rec is a temporary stack object; we extract its data and file reference

        // As C++ RecordSorter::Finish: an empty source adds nothing, and a
        // source whose first record cannot be read is an error.
        if (record_base >= rec.file.getSizeSimple()) return;
        const meta_status = rec.readMetadataKey(io, record_base, 0);
        if (!meta_status.isOk()) {
            rec.deinit();
            return error.ReadFailed;
        }

        const body_status = rec.readBody(io);
        if (!body_status.isOk()) {
            rec.deinit();
            return error.ReadFailed;
        }

        // Create a new SkipRecord allocated on heap to persist beyond this function
        const new_rec = try self.allocator.create(SkipRecord);
        new_rec.* = rec.*; // Copy all fields including file reference

        const slot = SortSlot{
            .id = self.slots.items.len,
            .key = try self.allocator.dupe(u8, rec.key_ptr),
            .value = try self.allocator.dupe(u8, rec.value_ptr orelse ""),
            .flat_reader = null,
            .flat_file = null,
            .skip_record = new_rec,
            .offset = record_base + @as(i64, @intCast(rec.whole_size)),
            .end_offset = rec.file.getSizeSimple(),
            .allocator = self.allocator,
        };

        try self.slots.append(self.allocator, slot);
    }

    fn finish(self: *RecordSorter, io: std.Io) !void {
        try self.flush(io);

        // Assign monotonic source IDs so equal keys merge in chronological
        // order: existing SkipRecord sources first, then flushed temp files
        // in creation order. Populate all slots before pushing pointers into
        // `self.heap` so `self.slots.append` cannot invalidate heap pointers.
        var id_counter: usize = 0;

        for (self.slots.items) |*slot| {
            if (slot.skip_record != null) {
                slot.id = id_counter;
                id_counter += 1;
            }
        }

        // Add flat file sources to slots
        for (self.tmp_paths.items, 0..) |_, i| {
            const tmp_file = self.tmp_file_owners.items[i];
            var reader = try FlatRecordReader.init(tmp_file, self.allocator, 4096);

            // Read the first serialized key/value pair.
            var first_rec: []const u8 = undefined;
            const read_status = reader.read(io, &first_rec, null);
            if (!read_status.isOk()) {
                reader.deinit();
                continue;
            }
            // The pair borrows the reader's internal buffer: own copies.
            const first_pair = str_util.deserializeStrPair(first_rec);
            const first_key_owned = try self.allocator.dupe(u8, first_pair.first);
            const first_value_owned = self.allocator.dupe(u8, first_pair.second) catch |err| {
                self.allocator.free(first_key_owned);
                reader.deinit();
                return err;
            };

            const slot = SortSlot{
                .id = id_counter,
                .key = first_key_owned,
                .value = first_value_owned,
                .flat_reader = try self.allocator.create(FlatRecordReader),
                .flat_file = null,
                .skip_record = null,
                .offset = 0,
                .end_offset = 0,
                .allocator = self.allocator,
            };
            slot.flat_reader.?.* = reader;

            try self.slots.append(self.allocator, slot);
            id_counter += 1;
        }

        for (self.slots.items) |*slot| {
            try self.heap.push(self.allocator, slot);
        }

        self.finished = true;
    }

    fn get(self: *RecordSorter, io: std.Io, key_out: *[]u8, value_out: *[]u8) !void {
        if (self.heap.count() == 0) {
            return error.NotFound;
        }

        const slot = self.heap.pop().?;
        // Transfer ownership of current key/value to callers before overwriting slot fields.
        key_out.* = slot.key;
        value_out.* = slot.value;

        var found_next = false;

        if (slot.flat_reader) |reader| {
            var next_rec: []const u8 = undefined;
            const read_status = reader.read(io, &next_rec, null);
            if (read_status.isOk()) {
                const pair = str_util.deserializeStrPair(next_rec);
                const new_key = try self.allocator.dupe(u8, pair.first);
                errdefer self.allocator.free(new_key);
                const new_value = try self.allocator.dupe(u8, pair.second);
                // Overwrite slot fields in-place, then push the same pointer back.
                slot.key = new_key;
                slot.value = new_value;
                found_next = true;
            }
        } else if (slot.skip_record) |rec| {
            if (slot.offset < slot.end_offset) {
                // Read the next record in-place. rec IS slot.skip_record — mutated in-place.
                const meta_status = rec.readMetadataKey(io, slot.offset, rec.index + 1);
                if (meta_status.isOk()) {
                    const body_status = rec.readBody(io);
                    if (body_status.isOk()) {
                        const new_key = try self.allocator.dupe(u8, rec.key_ptr);
                        const new_value = if (rec.value_ptr) |vp|
                            try self.allocator.dupe(u8, vp)
                        else
                            try self.allocator.dupe(u8, "");
                        slot.key = new_key;
                        slot.value = new_value;
                        slot.offset += @as(i64, @intCast(rec.whole_size));
                        found_next = true;
                    }
                }
            }
        }

        if (found_next) {
            // Push the same pointer we removed — no dangling stack address.
            try self.heap.push(self.allocator, slot);
        } else {
            // Ownership of key/value transferred to caller; zero lengths so deinit
            // calls allocator.free on a zero-length slice (which is a safe no-op).
            slot.key = slot.key[0..0];
            slot.value = slot.value[0..0];
        }
    }

    fn isUpdated(self: *RecordSorter) bool {
        // As C++ IsUpdated, an added skip record source (a merged database)
        // counts as an update.
        return self.current_entries.items.len > 0 or self.tmp_paths.items.len > 0 or self.slots.items.len > 0;
    }
};

// ---------------------------------------------------------------------------
// SkipDBMIteratorImpl (stub for Phase 10)
// ---------------------------------------------------------------------------

const SkipDBMIteratorImpl = struct {
    dbm: ?*SkipDBMImpl,
    record_offset: i64,
    record_index: i64,
    record_size: usize,
    allocator: std.mem.Allocator,

    fn init(dbm: *SkipDBMImpl, io: std.Io, allocator: std.mem.Allocator) !*SkipDBMIteratorImpl {
        const self = try allocator.create(SkipDBMIteratorImpl);
        errdefer allocator.destroy(self);
        self.* = SkipDBMIteratorImpl{
            .dbm = dbm,
            .record_offset = -1,
            .record_index = -1,
            .record_size = 0,
            .allocator = allocator,
        };

        try thread_util.acquireRwLock(&dbm.mutex, io, dbm.lockPolicy(io));
        defer dbm.mutex.unlock(io);
        try dbm.iterators.append(allocator, self);

        return self;
    }

    fn deinit(self: *SkipDBMIteratorImpl, io: std.Io) void {
        if (self.dbm) |dbm| {
            dbm.mutex.lockUncancelable(io);
            defer dbm.mutex.unlock(io);
            for (dbm.iterators.items, 0..) |iter, i| {
                if (iter == self) {
                    _ = dbm.iterators.orderedRemove(i);
                    break;
                }
            }
        }

        self.allocator.destroy(self);
    }

    // C++ SkipDBMIteratorImpl methods take shared_lock on the outer mutex.
    // In Zig, the lock is provided by the caller: either by SkipDBM.Iterator public
    // wrappers (for direct user access) or by processFirst/processEach
    // (which hold the outer mutex before calling these methods). Do not add locking
    // here — it would deadlock the process* methods.
    fn first(self: *SkipDBMIteratorImpl) Status {
        if (self.dbm == null or !self.dbm.?.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }

        self.record_offset = METADATA_SIZE;
        self.record_index = 0;
        self.record_size = 0;

        // C++ SkipDBMIteratorImpl::First (tkrzw_dbm_skip.cc 1490-1499): always
        // SUCCESS; on an empty database the position is the end of the file,
        // so Get/Process return NOT_FOUND.
        return Status.init(.SUCCESS);
    }

    /// Unposition the iterator, as C++ SkipDBMIteratorImpl::ClearPosition.
    fn clearPosition(self: *SkipDBMIteratorImpl) void {
        self.record_offset = -1;
        self.record_index = -1;
        self.record_size = 0;
    }

    fn last(self: *SkipDBMIteratorImpl, io: std.Io) Status {
        if (self.dbm == null or !self.dbm.?.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }

        // C++ SkipDBMIteratorImpl::Last (tkrzw_dbm_skip.cc 1501-1521): an
        // empty database is SUCCESS with no record at the position.
        if (self.dbm.?.num_records == 0) {
            self.clearPosition();
            return Status.init(.SUCCESS);
        }

        var rec = SkipRecord.init(self.dbm.?.file, self.dbm.?.offset_width, self.dbm.?.step_unit, self.dbm.?.max_level, self.allocator);
        defer rec.deinit();

        const status = rec.searchByIndex(io, METADATA_SIZE, self.dbm.?.cache, self.dbm.?.num_records - 1);
        if (!status.isOk()) {
            return status;
        }

        self.record_offset = rec.offset;
        self.record_index = self.dbm.?.num_records - 1;
        self.record_size = 0;

        return Status.init(.SUCCESS);
    }

    fn jump(self: *SkipDBMIteratorImpl, io: std.Io, key: []const u8) Status {
        if (self.dbm == null or !self.dbm.?.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }

        var rec = SkipRecord.init(self.dbm.?.file, self.dbm.?.offset_width, self.dbm.?.step_unit, self.dbm.?.max_level, self.allocator);
        defer rec.deinit();

        const status = rec.search(io, METADATA_SIZE, self.dbm.?.cache, key, true);
        if (status.isOk()) {
            self.record_offset = rec.offset;
            self.record_index = rec.index;
            self.record_size = 0;
            return Status.init(.SUCCESS);
        }

        // C++ SkipDBMIteratorImpl::Jump (tkrzw_dbm_skip.cc 1523-1541): past the
        // end is SUCCESS, unpositioned.
        self.clearPosition();
        if (status.code == .NOT_FOUND_ERROR) return Status.init(.SUCCESS);
        return status;
    }

    fn jumpLower(self: *SkipDBMIteratorImpl, io: std.Io, key: []const u8, inclusive: bool) Status {
        if (self.dbm == null or !self.dbm.?.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }

        var rec = SkipRecord.init(self.dbm.?.file, self.dbm.?.offset_width, self.dbm.?.step_unit, self.dbm.?.max_level, self.allocator);
        defer rec.deinit();

        // C++ SkipDBMIteratorImpl::JumpLower (tkrzw_dbm_skip.cc 1543-1587):
        // no record at or after the key means the last record; no record
        // before the key is SUCCESS, unpositioned.
        var status = rec.search(io, METADATA_SIZE, self.dbm.?.cache, key, true);
        if (status.code == .NOT_FOUND_ERROR) {
            if (self.dbm.?.num_records < 1) {
                self.clearPosition();
                return Status.init(.SUCCESS);
            }
            status = rec.searchByIndex(io, METADATA_SIZE, self.dbm.?.cache, self.dbm.?.num_records - 1);
            if (!status.isOk()) return status;
        } else if (!status.isOk()) {
            self.clearPosition();
            return status;
        }

        self.record_offset = rec.offset;
        self.record_index = rec.index;
        self.record_size = 0;
        while (true) {
            const ord = std.mem.order(u8, rec.key_ptr, key);
            if (ord == .lt or (inclusive and ord == .eq)) return Status.init(.SUCCESS);
            if (self.record_index == 0) {
                self.clearPosition();
                return Status.init(.SUCCESS);
            }
            const prev_index = self.record_index - 1;
            status = rec.searchByIndex(io, METADATA_SIZE, self.dbm.?.cache, prev_index);
            if (!status.isOk()) {
                self.clearPosition();
                return status;
            }
            self.record_offset = rec.offset;
            self.record_index = prev_index;
            self.record_size = 0;
        }
    }

    fn jumpUpper(self: *SkipDBMIteratorImpl, io: std.Io, key: []const u8, inclusive: bool) Status {
        if (self.dbm == null or !self.dbm.?.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }

        var rec = SkipRecord.init(self.dbm.?.file, self.dbm.?.offset_width, self.dbm.?.step_unit, self.dbm.?.max_level, self.allocator);
        defer rec.deinit();

        // C++ SkipDBMIteratorImpl::JumpUpper (tkrzw_dbm_skip.cc 1589-1628): no
        // record after the key is SUCCESS, unpositioned.
        const status = rec.search(io, METADATA_SIZE, self.dbm.?.cache, key, true);
        if (!status.isOk()) {
            self.clearPosition();
            if (status.code == .NOT_FOUND_ERROR) return Status.init(.SUCCESS);
            return status;
        }

        self.record_offset = rec.offset;
        self.record_index = rec.index;
        self.record_size = 0;

        if (!inclusive and std.mem.eql(u8, rec.key_ptr, key)) {
            const next_st = self.next(io);
            if (next_st.code == .NOT_FOUND_ERROR) {
                self.clearPosition();
                return Status.init(.SUCCESS);
            }
            return next_st;
        }

        return Status.init(.SUCCESS);
    }

    fn next(self: *SkipDBMIteratorImpl, io: std.Io) Status {
        // As C++ SkipDBMIteratorImpl::Next: an unpositioned cursor, or one at
        // or past the end of the file, reports NOT_FOUND before any read
        // (reading a record at EOF would otherwise surface as BROKEN_DATA).
        if (self.record_offset < 0 or self.record_index < 0 or
            self.record_offset >= self.dbm.?.file.getSizeSimple())
        {
            return Status.init(.NOT_FOUND_ERROR);
        }

        if (self.record_size == 0) {
            var rec = SkipRecord.init(self.dbm.?.file, self.dbm.?.offset_width, self.dbm.?.step_unit, self.dbm.?.max_level, self.allocator);
            defer rec.deinit();

            const status = rec.readMetadataKey(io, self.record_offset, self.record_index);
            if (!status.isOk()) {
                // Upstream ClearPosition()s before returning the read error.
                self.record_offset = -1;
                self.record_index = -1;
                self.record_size = 0;
                return status;
            }

            self.record_size = rec.whole_size;
        }

        self.record_offset += @as(i64, @intCast(self.record_size));
        self.record_index += 1;
        self.record_size = 0;

        if (self.record_offset >= self.dbm.?.file.getSizeSimple()) {
            self.record_offset = -1;
            self.record_index = -1;
            return Status.init(.NOT_FOUND_ERROR);
        }

        return Status.init(.SUCCESS);
    }

    fn previous(self: *SkipDBMIteratorImpl, io: std.Io) Status {
        if (self.record_index <= 0) {
            self.record_offset = -1;
            self.record_index = -1;
            return Status.init(.NOT_FOUND_ERROR);
        }

        var rec = SkipRecord.init(self.dbm.?.file, self.dbm.?.offset_width, self.dbm.?.step_unit, self.dbm.?.max_level, self.allocator);
        defer rec.deinit();

        const status = rec.searchByIndex(io, METADATA_SIZE, self.dbm.?.cache, self.record_index - 1);
        if (!status.isOk()) {
            return status;
        }

        self.record_offset = rec.offset;
        self.record_index = self.record_index - 1;
        self.record_size = 0;

        return Status.init(.SUCCESS);
    }

    fn get(self: *SkipDBMIteratorImpl, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
        // As C++ SkipDBMIteratorImpl::Process: an offset at or past the end
        // of the file (First on an empty database) is NOT_FOUND.
        if (self.record_offset < 0 or self.record_index < 0 or
            self.record_offset >= self.dbm.?.file.getSizeSimple())
        {
            return Status.init(.NOT_FOUND_ERROR);
        }

        var rec = SkipRecord.init(self.dbm.?.file, self.dbm.?.offset_width, self.dbm.?.step_unit, self.dbm.?.max_level, self.allocator);
        defer rec.deinit();

        var status = rec.readMetadataKey(io, self.record_offset, self.record_index);
        if (!status.isOk()) {
            return status;
        }

        status = rec.readBody(io);
        if (!status.isOk()) {
            return status;
        }

        if (key_out) |k| {
            k.clearRetainingCapacity();
            k.appendSlice(self.allocator, rec.key_ptr) catch {
                return Status.init(.SYSTEM_ERROR);
            };
        }

        if (value_out) |v| {
            v.clearRetainingCapacity();
            if (rec.value_ptr) |vp| {
                v.appendSlice(self.allocator, vp) catch {
                    return Status.init(.SYSTEM_ERROR);
                };
            }
        }

        return Status.init(.SUCCESS);
    }

    fn process(self: *SkipDBMIteratorImpl, io: std.Io, comptime P: type, proc: *P, writable: bool) Status {
        const dbm = self.dbm.?;
        if (self.record_offset < 0 or self.record_offset >= dbm.file.getSizeSimple()) {
            return Status.init(.NOT_FOUND_ERROR);
        }

        var rec = SkipRecord.init(dbm.file, dbm.offset_width, dbm.step_unit, dbm.max_level, self.allocator);
        defer rec.deinit();

        var status = rec.readMetadataKey(io, self.record_offset, self.record_index);
        if (!status.isOk()) return status;

        if (rec.value_ptr == null) {
            status = rec.readBody(io);
            if (!status.isOk()) return status;
        }

        self.record_size = rec.whole_size;

        const key = rec.key_ptr;
        const value = rec.value_ptr orelse &[_]u8{};
        const action = proc.processFull(key, value);

        if (writable) {
            switch (action) {
                .noop => {},
                .set => |new_value| {
                    const update_status = updateRecordImpl(dbm, io, key, new_value);
                    if (!update_status.isOk()) return update_status;
                    if (dbm.update_logger) |ul| _ = ul.writeSet(key, new_value);
                },
                .remove => {
                    const update_status = updateRecordImpl(dbm, io, key, REMOVING_VALUE);
                    if (!update_status.isOk()) return update_status;
                    if (dbm.update_logger) |ul| _ = ul.writeRemove(key);
                    self.record_offset += @as(i64, @intCast(self.record_size));
                    self.record_index += 1;
                    self.record_size = 0;
                },
            }
        }

        return Status.init(.SUCCESS);
    }

    fn iterSet(self: *SkipDBMIteratorImpl, io: std.Io, value: []const u8, old_key_out: ?*std.ArrayList(u8), old_value_out: ?*std.ArrayList(u8)) Status {
        const dbm = self.dbm.?;
        if (self.record_offset < 0 or self.record_offset >= dbm.file.getSizeSimple()) {
            return Status.init(.NOT_FOUND_ERROR);
        }

        var rec = SkipRecord.init(dbm.file, dbm.offset_width, dbm.step_unit, dbm.max_level, self.allocator);
        defer rec.deinit();

        var status = rec.readMetadataKey(io, self.record_offset, self.record_index);
        if (!status.isOk()) return status;

        if (old_key_out != null or old_value_out != null) {
            status = rec.readBody(io);
            if (!status.isOk()) return status;
        }

        if (old_key_out) |k| {
            k.clearRetainingCapacity();
            k.appendSlice(self.allocator, rec.key_ptr) catch return Status.init(.SYSTEM_ERROR);
        }
        if (old_value_out) |v| {
            v.clearRetainingCapacity();
            if (rec.value_ptr) |vp| v.appendSlice(self.allocator, vp) catch return Status.init(.SYSTEM_ERROR);
        }

        const key = if (rec.key_ptr.len > 0) rec.key_ptr else blk: {
            status = rec.readBody(io);
            if (!status.isOk()) return status;
            break :blk rec.key_ptr;
        };

        const update_status = updateRecordImpl(dbm, io, key, value);
        if (!update_status.isOk()) return update_status;
        if (dbm.update_logger) |ul| _ = ul.writeSet(key, value);
        return Status.init(.SUCCESS);
    }

    fn iterRemove(self: *SkipDBMIteratorImpl, io: std.Io, old_key_out: ?*std.ArrayList(u8), old_value_out: ?*std.ArrayList(u8)) Status {
        const dbm = self.dbm.?;
        if (self.record_offset < 0 or self.record_offset >= dbm.file.getSizeSimple()) {
            return Status.init(.NOT_FOUND_ERROR);
        }

        var rec = SkipRecord.init(dbm.file, dbm.offset_width, dbm.step_unit, dbm.max_level, self.allocator);
        defer rec.deinit();

        var status = rec.readMetadataKey(io, self.record_offset, self.record_index);
        if (!status.isOk()) return status;

        if (old_key_out != null or old_value_out != null) {
            status = rec.readBody(io);
            if (!status.isOk()) return status;
        }

        if (old_key_out) |k| {
            k.clearRetainingCapacity();
            k.appendSlice(self.allocator, rec.key_ptr) catch return Status.init(.SYSTEM_ERROR);
        }
        if (old_value_out) |v| {
            v.clearRetainingCapacity();
            if (rec.value_ptr) |vp| v.appendSlice(self.allocator, vp) catch return Status.init(.SYSTEM_ERROR);
        }

        const key = if (rec.key_ptr.len > 0) rec.key_ptr else blk: {
            status = rec.readBody(io);
            if (!status.isOk()) return status;
            break :blk rec.key_ptr;
        };

        self.record_size = rec.whole_size;

        const update_status = updateRecordImpl(dbm, io, key, REMOVING_VALUE);
        if (!update_status.isOk()) return update_status;
        if (dbm.update_logger) |ul| _ = ul.writeRemove(key);
        self.record_offset += @as(i64, @intCast(self.record_size));
        self.record_index += 1;
        self.record_size = 0;
        return Status.init(.SUCCESS);
    }
};

// ---------------------------------------------------------------------------
// SkipDBMImpl (stub for Phase 7)
// ---------------------------------------------------------------------------

const SkipDBMImpl = struct {
    open: bool,
    writable: bool,
    healthy: bool,
    auto_restored: bool,
    updated: bool,
    removed: bool,
    dirty_close: bool = false,
    path: std.ArrayListUnmanaged(u8) = .empty,
    cyclic_magic: u8,
    pkg_major_version: u8,
    pkg_minor_version: u8,
    offset_width: u8,
    step_unit: u8,
    max_level: u8,
    closure_flags: u8,
    num_records: i64,
    eff_data_size: i64,
    file_size: i64,
    timestamp: i64,
    db_type: u32,
    opaque_metadata: [OPAQUE_METADATA_SIZE]u8,
    file: File,
    sorted_file: ?File,
    sorted_path: std.ArrayListUnmanaged(u8) = .empty,
    sorter: ?*RecordSorter,
    past_offsets: [MAX_MAX_LEVEL]i64,
    insert_in_order: bool,
    sort_mem_size: i64,
    max_cached_records: i32,
    cache: ?*SkipRecordCache,
    record_index: i64,
    old_num_records: i64,
    old_eff_data_size: i64,
    iterators: std.ArrayListUnmanaged(*SkipDBMIteratorImpl) = .empty,
    mutex: std.Io.RwLock = .init,
    lock_timeout_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),
    update_logger: ?*UpdateLogger,
    allocator: std.mem.Allocator,

    fn lockPolicy(self: *const SkipDBMImpl, io: std.Io) thread_util.LockPolicy {
        return thread_util.LockPolicy.fromTimeoutNs(io, self.lock_timeout_ns.load(.monotonic));
    }
};

// ---------------------------------------------------------------------------
// SkipDBMImpl Helper Functions (Phases 7-9)
// ---------------------------------------------------------------------------

/// As C++ SkipDBMImpl::Open (tkrzw_dbm_skip.cc:219-238): each value that
/// is specified is clamped into range and replaces the current one; an
/// unspecified value keeps it.
fn applyTuningParameters(impl: *SkipDBMImpl, params: TuningParameters) void {
    if (params.offset_width >= 0) {
        impl.offset_width = @intCast(std.math.clamp(params.offset_width, @as(i32, MIN_OFFSET_WIDTH), @as(i32, MAX_OFFSET_WIDTH)));
    }
    if (params.step_unit >= 0) {
        impl.step_unit = @intCast(std.math.clamp(params.step_unit, @as(i32, MIN_STEP_UNIT), @as(i32, MAX_STEP_UNIT)));
    }
    if (params.max_level >= 0) {
        impl.max_level = @intCast(std.math.clamp(params.max_level, @as(i32, MIN_MAX_LEVEL), @as(i32, MAX_MAX_LEVEL)));
    }
    if (params.sort_mem_size >= 0) {
        impl.sort_mem_size = std.math.clamp(params.sort_mem_size, MIN_SORT_MEM_SIZE, MAX_SORT_MEM_SIZE);
    }
    impl.insert_in_order = params.insert_in_order;
    if (params.max_cached_records > 0) {
        impl.max_cached_records = std.math.clamp(params.max_cached_records, MIN_MAX_CACHED_RECORDS, MAX_MAX_CACHED_RECORDS);
    }
}

fn openAdvancedImpl(impl: *SkipDBMImpl, io: std.Io, path: []const u8, writable: bool, options: OpenOptions, params: TuningParameters) Status {
    thread_util.acquireRwLock(&impl.mutex, io, impl.lockPolicy(io)) catch |err|
        return thread_util.lockErrorToStatus(err);
    defer impl.mutex.unlock(io);

    if (impl.open) {
        return Status.initMsg(.PRECONDITION_ERROR, "already open");
    }

    applyTuningParameters(impl, params);

    impl.path.clearRetainingCapacity();
    impl.path.appendSlice(impl.allocator, path) catch {
        return Status.init(.SYSTEM_ERROR);
    };

    const open_status = impl.file.open(io, path, writable, options);
    if (!open_status.isOk()) {
        return open_status;
    }
    // From this point forward, all error return sites must explicitly close the file.

    const file_size = impl.file.getSizeSimple();

    if (file_size == 0 and writable) {
        impl.pkg_major_version = PKG_MAJOR_VERSION;
        impl.pkg_minor_version = PKG_MINOR_VERSION;
        impl.closure_flags = CLOSURE_FLAG_CLOSE;
        impl.file_size = METADATA_SIZE;
        impl.timestamp = currentTimeMicros(io);
        impl.num_records = 0;
        impl.eff_data_size = 0;

        const truncate_status = impl.file.truncate(io, @as(i64, METADATA_SIZE));
        if (!truncate_status.isOk()) {
            _ = impl.file.close(io);
            return truncate_status;
        }

        const save_status = saveMetadata(impl, io, impl.file, true);
        if (!save_status.isOk()) {
            _ = impl.file.close(io);
            return save_status;
        }
    }

    const load_status = loadMetadata(impl, io, impl.file);
    if (!load_status.isOk()) {
        _ = impl.file.close(io);
        return load_status;
    }

    const is_dirty = impl.dirty_close;
    if (is_dirty) {
        impl.file_size = std.math.maxInt(i64);
    }

    impl.healthy = (impl.closure_flags & CLOSURE_FLAG_CLOSE) != 0;
    const actual_size = impl.file.getSizeSimple();

    if (actual_size > impl.file_size) {
        impl.healthy = false;
    } else if (actual_size < impl.file_size) {
        if (actual_size >= 0) {
            const padding_start = actual_size;
            const padding_len = impl.file_size - actual_size;
            if (padding_len > 1048576) {
                impl.healthy = false;
            } else {
                var padding_buf: [1048576]u8 = undefined;
                const read_status = impl.file.read(io, padding_start, padding_buf[0..@as(usize, @intCast(padding_len))]);
                if (read_status.isOk()) {
                    for (padding_buf[0..@as(usize, @intCast(padding_len))]) |byte| {
                        if (byte != 0) {
                            impl.healthy = false;
                            break;
                        }
                    }
                }
            }

            if (impl.healthy) {
                const trunc_status = impl.file.truncate(io, actual_size);
                if (!trunc_status.isOk()) {
                    impl.healthy = false;
                }
            }
        }
    }

    if (!impl.healthy and writable and params.restore_mode != @backingInt(RestoreMode.restore_read_only) and params.restore_mode != @backingInt(RestoreMode.restore_noop)) {
        var restore_path_buf: [512]u8 = undefined;
        const restore_path = std.fmt.bufPrint(&restore_path_buf, "{s}.tmp.restore", .{path}) catch {
            _ = impl.file.close(io);
            return Status.init(.SYSTEM_ERROR);
        };

        const restore_status = restoreDatabaseImpl(impl.allocator, io, path, restore_path);
        if (restore_status.isOk()) {
            const rename_status = file_mod.renameFile(restore_path, path);
            if (rename_status.isOk()) {
                _ = impl.file.close(io);
                const reopen_status = impl.file.open(io, path, writable, options);
                if (reopen_status.isOk()) {
                    const reload_status = loadMetadata(impl, io, impl.file);
                    if (reload_status.isOk()) {
                        impl.healthy = true;
                        impl.auto_restored = true;
                    }
                }
            }
        }
    }

    if (impl.healthy and writable) {
        const save_status = saveMetadata(impl, io, impl.file, false);
        if (!save_status.isOk()) {
            impl.healthy = false;
        }
    }

    const prep_status = prepareStorageImpl(impl, io);
    if (!prep_status.isOk()) {
        _ = impl.file.close(io);
        return prep_status;
    }

    if (impl.max_cached_records > 0) {
        impl.cache = SkipRecordCache.init(impl.step_unit, impl.max_cached_records, impl.num_records, impl.allocator) catch null;
    }

    impl.open = true;
    impl.writable = writable;

    return Status.init(.SUCCESS);
}

fn closeImplImpl(impl: *SkipDBMImpl, io: std.Io) Status {
    return closeImplWithPolicy(impl, io, impl.lockPolicy(io));
}

fn closeImplWithPolicy(impl: *SkipDBMImpl, io: std.Io, policy: thread_util.LockPolicy) Status {
    thread_util.acquireRwLock(&impl.mutex, io, policy) catch |err|
        return thread_util.lockErrorToStatus(err);
    defer impl.mutex.unlock(io);

    if (!impl.open) {
        return Status.initMsg(.PRECONDITION_ERROR, "not opened");
    }

    cancelIteratorsImpl(impl);

    if (impl.writable and impl.healthy) {
        if (impl.updated) {
            const finish_status = finishStorageImpl(impl, io, null, RecordFormat.of(impl));
            if (!finish_status.isOk()) {
                impl.healthy = false;
            }
        } else {
            discardStorageImpl(impl, io);
            impl.file_size = impl.file.getSizeSimple();
            impl.timestamp = currentTimeMicros(io);
            const save_status = saveMetadata(impl, io, impl.file, true);
            if (!save_status.isOk()) {
                impl.healthy = false;
            }
        }
    }

    _ = impl.file.close(io);

    // A read-only or unhealthy database still holds the sorter (and, with
    // insert_in_order, the sorted file) of prepareStorageImpl: release them
    // as C++ Close's record_sorter_.reset does, so a reopen does not leak.
    if (impl.sorted_file) |sf| {
        _ = sf.close(io);
        _ = file_mod.removeFile(impl.sorted_path.items);
        sf.deinit(impl.allocator);
        impl.sorted_file = null;
    }
    if (impl.sorter) |sorter| {
        sorter.deinit(io);
        impl.sorter = null;
    }
    if (impl.cache) |cache| {
        cache.deinit();
        impl.cache = null;
    }

    // As C++ SkipDBMImpl::Close (tkrzw_dbm_skip.cc:374-399): forget the
    // closed file so a reopen of this instance (or a new file) starts from
    // the defaults. max_cached_records is kept, as upstream keeps it.
    impl.open = false;
    impl.writable = false;
    impl.healthy = false;
    impl.auto_restored = false;
    impl.updated = false;
    impl.removed = false;
    impl.path.clearRetainingCapacity();
    impl.sorted_path.clearRetainingCapacity();
    impl.pkg_major_version = 0;
    impl.pkg_minor_version = 0;
    impl.offset_width = DEFAULT_OFFSET_WIDTH;
    impl.step_unit = DEFAULT_STEP_UNIT;
    impl.max_level = DEFAULT_MAX_LEVEL;
    impl.closure_flags = CLOSURE_FLAG_NONE;
    impl.num_records = 0;
    impl.eff_data_size = 0;
    impl.file_size = 0;
    impl.timestamp = 0;
    impl.db_type = 0;
    @memset(&impl.opaque_metadata, 0);
    impl.sort_mem_size = DEFAULT_SORT_MEM_SIZE;
    impl.insert_in_order = false;
    @memset(&impl.past_offsets, 0);
    impl.old_num_records = 0;
    impl.old_eff_data_size = 0;

    return Status.init(.SUCCESS);
}

/// Test-only: when set, prepareStorageImpl calls it first, so a test can check
/// which locks are held while storage is prepared. Never set outside tests.
var prepare_storage_hook: ?*const fn (impl: *SkipDBMImpl) void = null;

fn prepareStorageImpl(impl: *SkipDBMImpl, io: std.Io) Status {
    if (@import("builtin").is_test) {
        if (prepare_storage_hook) |hook| hook(impl);
    }
    var sorter_path_buf: [512]u8 = undefined;
    const sorter_path = std.fmt.bufPrint(&sorter_path_buf, "{s}.tmp.sorter_base", .{impl.path.items}) catch {
        return Status.init(.SYSTEM_ERROR);
    };

    // Like C++ PrepareStorage, which overwrites the unique_ptr members, release
    // the previous sorter and sorted file instead of leaking them.
    if (impl.sorter) |old_sorter| {
        old_sorter.deinit(io);
        impl.sorter = null;
    }
    if (impl.sorted_file) |old_sorted| {
        _ = old_sorted.close(io);
        _ = file_mod.removeFile(impl.sorted_path.items);
        old_sorted.deinit(impl.allocator);
        impl.sorted_file = null;
    }

    impl.sorter = RecordSorter.init(sorter_path, impl.sort_mem_size, impl.allocator) catch {
        return Status.init(.SYSTEM_ERROR);
    };

    if (impl.insert_in_order) {
        var sorted_path_buf: [512]u8 = undefined;
        const sorted_path = std.fmt.bufPrint(&sorted_path_buf, "{s}.tmp.sorted", .{impl.path.items}) catch {
            return Status.init(.SYSTEM_ERROR);
        };

        impl.sorted_path.clearRetainingCapacity();
        impl.sorted_path.appendSlice(impl.allocator, sorted_path) catch {
            return Status.init(.SYSTEM_ERROR);
        };

        const std_file_ptr = StdFile.create(impl.allocator) catch {
            return Status.init(.SYSTEM_ERROR);
        };

        const sorted_file = std_file_ptr.asFile();
        const open_status = sorted_file.open(io, impl.sorted_path.items, true, .{ .truncate = true, .no_lock = true }); // process-private auxiliary sort file
        if (!open_status.isOk()) {
            _ = sorted_file.close(io);
            impl.allocator.destroy(std_file_ptr);
            return Status.init(.SYSTEM_ERROR);
        }

        impl.sorted_file = sorted_file;

        const trunc_status = impl.sorted_file.?.truncate(io, METADATA_SIZE);
        if (!trunc_status.isOk()) {
            return Status.init(.SYSTEM_ERROR);
        }

        for (0..MAX_MAX_LEVEL) |i| {
            impl.past_offsets[i] = 0;
        }
        impl.record_index = 0;
    }

    impl.old_num_records = impl.num_records;
    impl.old_eff_data_size = impl.eff_data_size;

    return Status.init(.SUCCESS);
}

fn discardStorageImpl(impl: *SkipDBMImpl, io: std.Io) void {
    if (impl.sorted_file) |file| {
        _ = file.close(io);
        _ = file_mod.removeFile(impl.sorted_path.items);
        file.deinit(impl.allocator);
        impl.sorted_file = null;
    }

    if (impl.sorter) |sorter| {
        sorter.deinit(io);
        impl.sorter = null;
    }

    impl.num_records = impl.old_num_records;
    impl.eff_data_size = impl.old_eff_data_size;
    impl.updated = false;
    impl.removed = false;
}

/// The record layout of a file: SkipRecord cannot parse a record without it.
const RecordFormat = struct {
    offset_width: u8,
    step_unit: u8,
    max_level: u8,

    fn of(impl: *const SkipDBMImpl) RecordFormat {
        return .{ .offset_width = impl.offset_width, .step_unit = impl.step_unit, .max_level = impl.max_level };
    }

    /// The format a rebuild writes, as C++ SkipDBMImpl::Rebuild resolves it
    /// (tkrzw_dbm_skip.cc:728-755): a step unit out of range is the default;
    /// a maximum level out of range is the smallest that covers the records,
    /// ceil(log(num_records + 1) / log(step_unit)); an offset width below 1
    /// is the smallest from MIN_OFFSET_WIDTH whose reach covers the expected
    /// file size with a fifth to spare. The temporary database C++ opens with
    /// those values clamps each into its range, so this does too.
    ///
    /// The level is computed in integers. C++ divides two floating-point
    /// logarithms, and where num_records + 1 is an exact power of the step
    /// unit the host's libm can round the quotient above the integer: on
    /// FreeBSD 15.1 that gives one level more in 22 of the 18.9 million cases
    /// checked (step unit 2..64, 0..300000 records; none with step unit 2 or
    /// the default 4). The integer value is the one the formula means, and it
    /// does not depend on the platform.
    fn forRebuild(params: TuningParameters, num_records: i64, eff_data_size: i64) RecordFormat {
        var step_unit: i32 = params.step_unit;
        if (step_unit < MIN_STEP_UNIT or step_unit > MAX_STEP_UNIT) step_unit = DEFAULT_STEP_UNIT;
        const step: i64 = step_unit;

        var max_level: i32 = params.max_level;
        if (max_level < MIN_MAX_LEVEL or max_level > MAX_MAX_LEVEL) {
            // Smallest level with step^level >= num_records + 1.
            var level: i32 = 0;
            var reach: i64 = 1;
            while (reach < num_records + 1) : (level += 1) reach *|= step;
            max_level = std.math.clamp(level, MIN_MAX_LEVEL, MAX_MAX_LEVEL);
        }

        var offset_width: i32 = params.offset_width;
        if (offset_width < 1) {
            var num_links: i64 = 0;
            var stride: i64 = 1;
            var level: i32 = 1;
            while (level <= max_level) : (level += 1) {
                stride *|= step;
                num_links += @divTrunc(num_records, stride) + 1;
            }
            offset_width = MIN_OFFSET_WIDTH;
            while (offset_width < MAX_OFFSET_WIDTH) : (offset_width += 1) {
                // (1 << (8 * width)) * 0.8, as C++ computes it in double.
                const reach: f64 = @floatFromInt(@as(i64, 1) << @intCast(8 * offset_width));
                const max_file_size: i64 = @intFromFloat(reach * 0.8);
                const expected_file_size = METADATA_SIZE + num_records * 6 + num_links * offset_width + eff_data_size;
                if (expected_file_size < max_file_size) break;
            }
        }

        return .{
            .offset_width = @intCast(std.math.clamp(offset_width, MIN_OFFSET_WIDTH, MAX_OFFSET_WIDTH)),
            .step_unit = @intCast(std.math.clamp(step_unit, MIN_STEP_UNIT, MAX_STEP_UNIT)),
            .max_level = @intCast(std.math.clamp(max_level, MIN_MAX_LEVEL, MAX_MAX_LEVEL)),
        };
    }
};

/// Test hook, null outside tests. Fired inside updateRecordImpl and finishStorageImpl
/// so single-threaded tests can prove impl.mutex is held exclusively (#38).
var write_lock_hook: ?*const fn (impl: *SkipDBMImpl) void = null;

fn atWriteOrMerge(impl: *SkipDBMImpl) void {
    if (@import("builtin").is_test) {
        if (write_lock_hook) |hook| hook(impl);
    }
}

/// Merges the file, the sorted file and the sorter into a new file written in
/// the database's current format. `source` is the format the existing file
/// and sorted file were written in; it differs from the current one only when
/// rebuild changes the tuning.
fn finishStorageImpl(impl: *SkipDBMImpl, io: std.Io, reducer: ?ReducerType, source: RecordFormat) Status {
    atWriteOrMerge(impl);
    // Build merged_path = path + ".tmp.merged"
    var merged_path_buf: [512]u8 = undefined;
    const merged_path = std.fmt.bufPrint(&merged_path_buf, "{s}.tmp.merged", .{impl.path.items}) catch {
        return Status.init(.SYSTEM_ERROR);
    };

    const sorted_path_items = impl.sorted_path.items;

    // Fast path: no reducer, sorted_file exists, main file is empty,
    // sorter is empty, and the format is unchanged: the sorted file becomes the
    // database as it is (matching upstream FinishStorage).
    if (reducer == null and impl.sorted_file != null and
        impl.file.getSizeSimple() == METADATA_SIZE and !impl.sorter.?.isUpdated() and
        std.meta.eql(source, RecordFormat.of(impl)))
    {
        impl.sorted_file.?.deinit(impl.allocator);
        impl.sorted_file = null;

        const rename_status = file_mod.renameFile(sorted_path_items, impl.path.items);
        if (!rename_status.isOk()) {
            return rename_status;
        }

        // Close the empty main file before reopening (it now points to the renamed sorted_file).
        _ = impl.file.close(io);

        // Reopen main file. Use no_lock because sorted_file still holds LOCK_EX on this
        // inode (it was renamed here but not yet closed); relocking would deadlock.
        const reopen_status = impl.file.open(io, impl.path.items, true, .{ .no_lock = true });
        if (!reopen_status.isOk()) {
            return reopen_status;
        }

        // Update file_size to the actual size of the renamed sorted_file.
        impl.file_size = impl.file.getSizeSimple();
        impl.timestamp = currentTimeMicros(io);

        const meta_status = saveMetadata(impl, io, impl.file, true);
        if (!meta_status.isOk()) {
            return meta_status;
        }

        // Preparing storage for the next write cycle is the caller's job
        // (synchronize, clear, rebuild), as in C++ FinishStorage.
        impl.updated = false;
        impl.removed = false;
        return Status.init(.SUCCESS);
    }

    // Add existing file to sorter (if non-empty)
    if (impl.file.getSizeSimple() > METADATA_SIZE) {
        var src_rec = SkipRecord.init(impl.file, source.offset_width, source.step_unit, source.max_level, impl.allocator);
        impl.sorter.?.addSkipRecord(io, &src_rec, METADATA_SIZE) catch {
            return Status.init(.SYSTEM_ERROR);
        };
    }

    // Add sorted_file to sorter (if exists and non-empty)
    if (impl.sorted_file != null and impl.sorted_path.items.len > 0) {
        if (impl.sorted_file.?.getSizeSimple() > METADATA_SIZE) {
            var src_rec = SkipRecord.init(impl.sorted_file.?, source.offset_width, source.step_unit, source.max_level, impl.allocator);
            impl.sorter.?.addSkipRecord(io, &src_rec, METADATA_SIZE) catch {
                return Status.init(.SYSTEM_ERROR);
            };
        }
    }

    // Call sorter.finish() to build merge heap
    impl.sorter.?.finish(io) catch {
        return Status.init(.SYSTEM_ERROR);
    };

    // Create and open merged_file
    const merged_file_ptr = StdFile.create(impl.allocator) catch {
        return Status.init(.SYSTEM_ERROR);
    };
    var merged_file = merged_file_ptr.asFile();
    defer merged_file.deinit(impl.allocator);

    const merged_open_status = merged_file.open(io, merged_path, true, .{ .truncate = true, .no_lock = true }); // process-private merge staging file
    if (!merged_open_status.isOk()) {
        return merged_open_status;
    }
    defer _ = merged_file.close(io);

    // Truncate merged_file to METADATA_SIZE
    const truncate_status = merged_file.truncate(io, METADATA_SIZE);
    if (!truncate_status.isOk()) {
        return truncate_status;
    }

    // Reset write state
    impl.num_records = 0;
    impl.eff_data_size = 0;
    impl.record_index = 0;
    @memset(&impl.past_offsets, 0);

    const emitGroup = struct {
        fn run(
            im: *SkipDBMImpl,
            io2: std.Io,
            mf: File,
            red: ?ReducerType,
            grp_key: []const u8,
            grp_vals: []const []u8,
        ) Status {
            // Apply ReduceRemove first when any removal occurred, matching upstream FinishStorage.
            var live_buf: std.ArrayList([]const u8) = .empty;
            defer live_buf.deinit(im.allocator);
            const live_vals: []const []const u8 = if (im.removed) blk: {
                for (grp_vals) |v| {
                    if (std.mem.eql(u8, v, REMOVING_VALUE)) {
                        live_buf.clearRetainingCapacity();
                    } else {
                        live_buf.append(im.allocator, v) catch return Status.init(.SYSTEM_ERROR);
                    }
                }
                break :blk live_buf.items;
            } else grp_vals;

            if (live_vals.len == 0) return Status.init(.SUCCESS);

            if (red) |rfn| {
                // Convert []const []const u8 to [][]u8 view expected by ReducerType.
                var mut_views = im.allocator.alloc([]u8, live_vals.len) catch return Status.init(.SYSTEM_ERROR);
                defer im.allocator.free(mut_views);
                for (live_vals, 0..) |v, idx| mut_views[idx] = @constCast(v);
                const reduced = rfn(grp_key, mut_views, im.allocator) catch return Status.init(.SYSTEM_ERROR);
                defer {
                    for (reduced) |rv| im.allocator.free(rv);
                    im.allocator.free(reduced);
                }
                for (reduced) |rv| {
                    const ws = writeRecordImpl(im, io2, mf, grp_key, rv);
                    if (!ws.isOk()) return ws;
                }
            } else {
                // No reducer: keep every surviving value in write order (upstream FinishStorage).
                for (live_vals) |lv| {
                    const ws = writeRecordImpl(im, io2, mf, grp_key, lv);
                    if (!ws.isOk()) return ws;
                }
            }
            return Status.init(.SUCCESS);
        }
    }.run;

    // Merge loop (apply ReduceRemove and optional reducer, matching upstream FinishStorage)
    var current_key: ?[]u8 = null;
    var values: std.ArrayList([]u8) = .empty;
    defer {
        if (current_key) |k| impl.allocator.free(k);
        for (values.items) |v| impl.allocator.free(v);
        values.deinit(impl.allocator);
    }

    while (true) {
        var key: []u8 = undefined;
        var value: []u8 = undefined;

        // Try to get next record from sorter
        impl.sorter.?.get(io, &key, &value) catch {
            // No more records; flush final key group.
            if (current_key != null and values.items.len > 0) {
                const st = emitGroup(impl, io, merged_file, reducer, current_key.?, values.items);
                if (!st.isOk()) return st;
            }
            break;
        };

        // Fast path when no reducer and no removals: write each record intact.
        if (reducer == null and !impl.removed) {
            defer impl.allocator.free(key);
            defer impl.allocator.free(value);
            const ws = writeRecordImpl(impl, io, merged_file, key, value);
            if (!ws.isOk()) return ws;
            continue;
        }

        // Check if key changed
        if (current_key == null or std.mem.order(u8, current_key.?, key) != .eq) {
            if (current_key != null and values.items.len > 0) {
                const st = emitGroup(impl, io, merged_file, reducer, current_key.?, values.items);
                if (!st.isOk()) {
                    impl.allocator.free(key);
                    impl.allocator.free(value);
                    return st;
                }
            }

            // Clear old values and transfer ownership of `key` into `current_key`
            // directly (no redundant dupe, no double-free on OOM).
            for (values.items) |v| impl.allocator.free(v);
            values.clearRetainingCapacity();

            if (current_key) |old_k| {
                impl.allocator.free(old_k);
                current_key = null;
            }
            current_key = key;
        } else {
            impl.allocator.free(key);
        }

        // Add value to accumulator
        values.append(impl.allocator, value) catch {
            impl.allocator.free(value);
            return Status.init(.SYSTEM_ERROR);
        };
    }

    // Save metadata to merged_file
    impl.file_size = merged_file.getSizeSimple();
    impl.timestamp = currentTimeMicros(io);
    const meta_status = saveMetadata(impl, io, merged_file, true);
    if (!meta_status.isOk()) {
        return meta_status;
    }

    // Close and free sorted_file if exists
    if (impl.sorted_file != null) {
        impl.sorted_file.?.deinit(impl.allocator);
        impl.sorted_file = null;
    }

    // Close the main file before renaming over it and reopening.
    _ = impl.file.close(io);

    // Rename merged_file → main file
    const rename_status = file_mod.renameFile(merged_path, impl.path.items);
    if (!rename_status.isOk()) {
        return rename_status;
    }

    // Remove sorted_path if exists
    if (sorted_path_items.len > 0) {
        _ = file_mod.removeFile(sorted_path_items);
    }

    // Reopen main file. Use no_lock: the merge temp file still holds LOCK_EX on
    // the renamed inode (not yet closed); relocking would deadlock.
    const reopen_status = impl.file.open(io, impl.path.items, true, .{ .no_lock = true });
    if (!reopen_status.isOk()) {
        return reopen_status;
    }

    impl.updated = false;
    impl.removed = false;

    return Status.init(.SUCCESS);
}

/// Rewrites the already-sorted main SkipDBM file directly from `source` format
/// into the current format on `impl`, without invoking RecordSorter or an
/// intermediate prepareStorageImpl (#32). Matches C++ SkipDBMImpl::Rebuild.
fn rebuildFileDirectImpl(impl: *SkipDBMImpl, io: std.Io, source: RecordFormat, sync_hard: bool) Status {
    var rebuild_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const rebuild_path = std.fmt.bufPrint(&rebuild_path_buf, "{s}.tmp.rebuild", .{impl.path.items}) catch {
        return Status.init(.SYSTEM_ERROR);
    };

    const new_file_ptr = StdFile.create(impl.allocator) catch return Status.init(.SYSTEM_ERROR);
    var new_file = new_file_ptr.asFile();
    defer new_file.deinit(impl.allocator);

    const open_st = new_file.open(io, rebuild_path, true, .{ .truncate = true, .no_lock = true });
    if (!open_st.isOk()) return open_st;
    var new_file_open = true;
    var renamed = false;
    defer {
        if (new_file_open) _ = new_file.close(io);
        if (!renamed) _ = file_mod.removeFile(rebuild_path);
    }

    const trunc_st = new_file.truncate(io, METADATA_SIZE);
    if (!trunc_st.isOk()) return trunc_st;

    const end_offset = impl.file.getSizeSimple();
    const saved_num_records = impl.num_records;
    const saved_eff_data_size = impl.eff_data_size;
    const saved_record_index = impl.record_index;
    const saved_past_offsets = impl.past_offsets;
    const saved_file_size = impl.file_size;
    const saved_timestamp = impl.timestamp;
    var committed = false;
    defer if (!committed) {
        impl.num_records = saved_num_records;
        impl.eff_data_size = saved_eff_data_size;
        impl.record_index = saved_record_index;
        impl.past_offsets = saved_past_offsets;
        impl.file_size = saved_file_size;
        impl.timestamp = saved_timestamp;
    };

    impl.num_records = 0;
    impl.eff_data_size = 0;
    impl.record_index = 0;
    @memset(&impl.past_offsets, 0);

    var src_rec = SkipRecord.init(impl.file, source.offset_width, source.step_unit, source.max_level, impl.allocator);
    defer src_rec.deinit();

    var offset: i64 = METADATA_SIZE;
    var index: i64 = 0;
    while (offset < end_offset) {
        const read_st = src_rec.readMetadataKey(io, offset, index);
        if (!read_st.isOk()) return read_st;
        if (src_rec.value_ptr == null) {
            const body_st = src_rec.readBody(io);
            if (!body_st.isOk()) return body_st;
        }
        const ws = writeRecordImpl(impl, io, new_file, src_rec.key_ptr, src_rec.value_ptr.?);
        if (!ws.isOk()) return ws;
        offset += @as(i64, @intCast(src_rec.whole_size));
        index += 1;
    }

    impl.file_size = new_file.getSizeSimple();
    impl.timestamp = currentTimeMicros(io);
    const meta_st = saveMetadata(impl, io, new_file, true);
    if (!meta_st.isOk()) return meta_st;

    // As C++ Rebuild: with sync_hard, the rebuilt file reaches the device
    // before it replaces the database file.
    if (sync_hard) {
        const sync_st = new_file.synchronize(io, true);
        if (!sync_st.isOk()) return sync_st;
    }

    // Close new_file cleanly before atomic rename over impl.path (POSIX rename
    // keeps impl.file valid if rename fails, so impl.file stays open on error).
    _ = new_file.close(io);
    new_file_open = false;

    const rename_st = file_mod.renameFile(rebuild_path, impl.path.items);
    if (!rename_st.isOk()) return rename_st;
    renamed = true;
    // On-disk file is now in the new format — never roll back in-memory format/counters.
    committed = true;

    if (impl.sorted_file != null) {
        impl.sorted_file.?.deinit(impl.allocator);
        impl.sorted_file = null;
    }
    if (impl.sorted_path.items.len > 0) {
        _ = file_mod.removeFile(impl.sorted_path.items);
    }
    _ = impl.file.close(io);
    const reopen_st = impl.file.open(io, impl.path.items, true, .{ .no_lock = true });
    if (!reopen_st.isOk()) {
        impl.open = false;
        return reopen_st;
    }

    impl.updated = false;
    impl.removed = false;
    return Status.init(.SUCCESS);
}

fn cancelIteratorsImpl(impl: *SkipDBMImpl) void {
    for (impl.iterators.items) |iter| {
        iter.record_offset = -1;
        iter.record_index = -1;
    }
}

fn restoreDatabaseImpl(allocator: std.mem.Allocator, io: std.Io, old_path: []const u8, new_path: []const u8) Status {
    const old_file_ptr = StdFile.create(allocator) catch {
        return Status.init(.SYSTEM_ERROR);
    };
    var old_file = old_file_ptr.asFile();
    defer old_file.deinit(allocator);

    const old_open_status = old_file.open(io, old_path, false, .{ .no_lock = true }); // restore source; may be broken/unlocked
    if (!old_open_status.isOk()) {
        return old_open_status;
    }
    defer _ = old_file.close(io);

    const new_file_ptr = StdFile.create(allocator) catch {
        return Status.init(.SYSTEM_ERROR);
    };
    var new_file = new_file_ptr.asFile();
    defer new_file.deinit(allocator);

    const new_open_status = new_file.open(io, new_path, true, .{ .truncate = true, .no_lock = true }); // fresh restore output file
    if (!new_open_status.isOk()) {
        _ = new_file.close(io);
        return new_open_status;
    }
    defer _ = new_file.close(io);

    // Copy metadata from old to new
    var metadata_buf: [METADATA_SIZE]u8 = undefined;
    const read_status = old_file.read(io, 0, &metadata_buf);
    if (!read_status.isOk()) return read_status;
    const write_status = new_file.write(io, 0, &metadata_buf);
    if (!write_status.isOk()) return write_status;

    // Read parameters from old file's metadata; fall back to defaults if broken.
    var scan_offset_width: u8 = DEFAULT_OFFSET_WIDTH;
    var scan_step_unit: u8 = DEFAULT_STEP_UNIT;
    var scan_max_level: u8 = DEFAULT_MAX_LEVEL;
    {
        // Use a temporary impl with safe defaults; loadMetadata only writes to it.
        // Fields with struct-level defaults (dirty_close, path, sorted_path, iterators, mutex)
        // are omitted here and take their default values automatically.
        var meta_impl = SkipDBMImpl{
            .open = false,
            .writable = false,
            .healthy = false,
            .auto_restored = false,
            .updated = false,
            .removed = false,
            .cyclic_magic = 0,
            .pkg_major_version = PKG_MAJOR_VERSION,
            .pkg_minor_version = PKG_MINOR_VERSION,
            .offset_width = DEFAULT_OFFSET_WIDTH,
            .step_unit = DEFAULT_STEP_UNIT,
            .max_level = DEFAULT_MAX_LEVEL,
            .closure_flags = 0,
            .num_records = 0,
            .eff_data_size = 0,
            .file_size = 0,
            .timestamp = 0,
            .db_type = 0,
            .opaque_metadata = @splat(0),
            .file = file_mod.NullFile,
            .sorted_file = null,
            .sorter = null,
            .past_offsets = @splat(0),
            .insert_in_order = false,
            .sort_mem_size = DEFAULT_SORT_MEM_SIZE,
            .max_cached_records = DEFAULT_MAX_CACHED_RECORDS,
            .cache = null,
            .record_index = 0,
            .old_num_records = 0,
            .old_eff_data_size = 0,
            .update_logger = null,
            .allocator = allocator,
        };
        if (loadMetadata(&meta_impl, io, old_file).isOk()) {
            scan_offset_width = meta_impl.offset_width;
            scan_step_unit = meta_impl.step_unit;
            scan_max_level = meta_impl.max_level;
        }
    }

    // Scan old file for valid records; write to new
    var offset: i64 = METADATA_SIZE;
    var record_index: i64 = 0;
    var record_count: i64 = 0;
    var eff_data_size: i64 = 0;
    var past_offsets: [MAX_MAX_LEVEL]i64 = @splat(0);

    while (offset < old_file.getSizeSimple()) {
        var rec = SkipRecord.init(old_file, scan_offset_width, scan_step_unit, scan_max_level, allocator);
        defer rec.deinit();

        const read_status_key = rec.readMetadataKey(io, offset, record_index);
        if (!read_status_key.isOk()) break;

        const read_status_body = rec.readBody(io);
        if (!read_status_body.isOk()) break;

        // Write record to new file with new parameters
        rec.file = new_file;
        const write_status_rec = rec.write(io);
        if (!write_status_rec.isOk()) break;

        const update_status = rec.updatePastRecords(io, record_index, rec.offset, &past_offsets);
        if (!update_status.isOk()) break;

        record_count += 1;
        eff_data_size += @as(i64, @intCast(rec.key_size + rec.value_size));
        offset += @as(i64, @intCast(rec.whole_size));
        record_index += 1;
    }

    // Update metadata in new file
    var impl: SkipDBMImpl = undefined;
    impl.file = new_file;
    impl.num_records = record_count;
    impl.eff_data_size = eff_data_size;
    impl.file_size = new_file.getSizeSimple();
    impl.timestamp = currentTimeMicros(io);
    impl.offset_width = scan_offset_width;
    impl.step_unit = scan_step_unit;
    impl.max_level = scan_max_level;
    impl.cyclic_magic = 1;
    impl.pkg_major_version = PKG_MAJOR_VERSION;
    impl.pkg_minor_version = PKG_MINOR_VERSION;
    impl.closure_flags = CLOSURE_FLAG_CLOSE;
    impl.db_type = 0;
    @memset(&impl.opaque_metadata, 0);

    return saveMetadata(&impl, io, new_file, true);
}

fn getImpl(impl: *SkipDBMImpl, io: std.Io, key: []const u8, value_out: ?*std.ArrayList(u8)) Status {
    var rec = SkipRecord.init(impl.file, impl.offset_width, impl.step_unit, impl.max_level, impl.allocator);
    defer rec.deinit();

    const status = rec.search(io, METADATA_SIZE, impl.cache, key, false);
    if (!status.isOk()) {
        return status;
    }

    // As C++ ProcessImpl: the body is read only when the search did not
    // bring the value, from the file or from the cache.
    if (rec.value_ptr == null) {
        const body_status = rec.readBody(io);
        if (!body_status.isOk()) {
            return body_status;
        }
    }

    if (value_out) |v| {
        v.clearRetainingCapacity();
        if (rec.value_ptr) |vp| {
            v.appendSlice(impl.allocator, vp) catch {
                return Status.init(.SYSTEM_ERROR);
            };
        }
    }

    return Status.init(.SUCCESS);
}

fn setImpl(impl: *SkipDBMImpl, io: std.Io, key: []const u8, value: []const u8, overwrite: bool) Status {
    var rec = SkipRecord.init(impl.file, impl.offset_width, impl.step_unit, impl.max_level, impl.allocator);
    defer rec.deinit();

    const search_status = rec.search(io, METADATA_SIZE, impl.cache, key, false);
    if (search_status.code == .SUCCESS) {
        if (!overwrite) {
            return Status.init(.DUPLICATION_ERROR);
        }
    } else if (search_status.code != .NOT_FOUND_ERROR) {
        return search_status;
    }

    const status = updateRecordImpl(impl, io, key, value);
    if (status.isOk()) {
        if (impl.update_logger) |ul| {
            _ = ul.writeSet(key, value);
        }
    }
    return status;
}

fn removeImpl(impl: *SkipDBMImpl, io: std.Io, key: []const u8) Status {
    const status = updateRecordImpl(impl, io, key, REMOVING_VALUE);
    if (status.isOk()) {
        if (impl.update_logger) |ul| {
            _ = ul.writeRemove(key);
        }
    }
    return status;
}

/// Applies a processor's action to `key` as C++ SkipDBMImpl::UpdateRecord does:
/// a non-NOOP update is first written to the update logger (whose error is
/// returned before the record is touched), then buffered.
fn applyActionImpl(impl: *SkipDBMImpl, io: std.Io, key: []const u8, action: RecordAction) Status {
    switch (action) {
        .noop => return Status.init(.SUCCESS),
        .set => |new_value| {
            if (impl.update_logger) |ul| {
                const log_status = ul.writeSet(key, new_value);
                if (!log_status.isOk()) return log_status;
            }
            return updateRecordImpl(impl, io, key, new_value);
        },
        .remove => {
            if (impl.update_logger) |ul| {
                const log_status = ul.writeRemove(key);
                if (!log_status.isOk()) return log_status;
            }
            return updateRecordImpl(impl, io, key, REMOVING_VALUE);
        },
    }
}

fn updateRecordImpl(impl: *SkipDBMImpl, io: std.Io, key: []const u8, value: []const u8) Status {
    atWriteOrMerge(impl);
    const status = blk: {
        if (impl.sorter != null and !impl.insert_in_order) {
            impl.sorter.?.add(io, key, value) catch break :blk Status.init(.SYSTEM_ERROR);
            break :blk Status.init(.SUCCESS);
        } else if (impl.sorted_file != null) {
            break :blk writeRecordImpl(impl, io, impl.sorted_file.?, key, value);
        } else {
            break :blk writeRecordImpl(impl, io, impl.file, key, value);
        }
    };
    if (status.isOk()) {
        impl.updated = true;
        if (std.mem.eql(u8, value, REMOVING_VALUE)) impl.removed = true;
    }
    return status;
}

fn writeRecordImpl(impl: *SkipDBMImpl, io: std.Io, file: File, key: []const u8, value: []const u8) Status {
    var rec = SkipRecord.init(file, impl.offset_width, impl.step_unit, impl.max_level, impl.allocator);
    defer rec.deinit();

    rec.setData(impl.record_index, key, value);

    const write_status = rec.write(io);
    if (!write_status.isOk()) {
        return write_status;
    }

    const update_status = rec.updatePastRecords(io, impl.record_index, rec.offset, &impl.past_offsets);
    if (!update_status.isOk()) {
        return update_status;
    }

    impl.num_records += 1;
    impl.eff_data_size += @as(i64, @intCast(key.len + value.len));
    impl.record_index += 1;

    return Status.init(.SUCCESS);
}

// ---------------------------------------------------------------------------
// Processors for atomic and queue operations (compareExchange, increment, popFirst)
// ---------------------------------------------------------------------------

pub const ProcessorCompareExchange = dbm_mod.ProcessorCompareExchange;
pub const ProcessorIncrement = dbm_mod.ProcessorIncrement;
pub const ProcessorPopFirst = dbm_mod.ProcessorPopFirst;

// ---------------------------------------------------------------------------
// Public SkipDBM Wrapper and Iterator (Phase 15 stubs)
// ---------------------------------------------------------------------------

pub const SkipDBM = struct {
    impl: *SkipDBMImpl,
    allocator: std.mem.Allocator,

    pub const Cursor = struct {
        impl: *SkipDBMIteratorImpl,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Cursor, io: std.Io) void {
            // impl.deinit() acquires the exclusive mutex and uses orderedRemove,
            // matching C++ ~SkipDBMIteratorImpl lock_guard behavior.
            self.impl.deinit(io);
        }

        // C++ SkipDBMIteratorImpl methods take shared_lock. The lock is provided here at
        // the public Cursor boundary rather than inside impl methods, because the impl
        // methods are also called from processFirst/processEach which already
        // hold the outer mutex.
        pub fn first(self: *Cursor, io: std.Io) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.first();
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn last(self: *Cursor, io: std.Io) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.last(io);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn jump(self: *Cursor, io: std.Io, key: []const u8) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.jump(io, key);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn jumpLower(self: *Cursor, io: std.Io, key: []const u8, inclusive: bool) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.jumpLower(io, key, inclusive);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn jumpUpper(self: *Cursor, io: std.Io, key: []const u8, inclusive: bool) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.jumpUpper(io, key, inclusive);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn next(self: *Cursor, io: std.Io) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.next(io);
            }
            return Status.init(.NOT_FOUND_ERROR);
        }

        pub fn previous(self: *Cursor, io: std.Io) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.previous(io);
            }
            return Status.init(.NOT_FOUND_ERROR);
        }

        pub fn get(self: *Cursor, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.get(io, key_out, value_out);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn process(self: *Cursor, io: std.Io, comptime P: type, proc: *P, writable: bool) Status {
            if (self.impl.dbm) |dbm| {
                const policy = dbm.lockPolicy(io);
                if (writable) {
                    thread_util.acquireRwLock(&dbm.mutex, io, policy) catch |err| return thread_util.lockErrorToStatus(err);
                    defer dbm.mutex.unlock(io);
                    return self.impl.process(io, P, proc, true);
                }
                thread_util.acquireRwLockShared(&dbm.mutex, io, policy) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlockShared(io);
                return self.impl.process(io, P, proc, false);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn set(self: *Cursor, io: std.Io, value: []const u8, old_key: ?*std.ArrayList(u8), old_value: ?*std.ArrayList(u8)) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLock(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlock(io);
                return self.impl.iterSet(io, value, old_key, old_value);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        pub fn remove(self: *Cursor, io: std.Io, old_key: ?*std.ArrayList(u8), old_value: ?*std.ArrayList(u8)) Status {
            if (self.impl.dbm) |dbm| {
                thread_util.acquireRwLock(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err| return thread_util.lockErrorToStatus(err);
                defer dbm.mutex.unlock(io);
                return self.impl.iterRemove(io, old_key, old_value);
            }
            return Status.initMsg(.PRECONDITION_ERROR, "orphaned cursor");
        }

        /// As C++ DBM::Iterator::Step: Get, then Next; Next's NOT_FOUND
        /// (stepping off the last record) is SUCCESS, other errors are returned.
        pub fn step(self: *Cursor, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
            const st = self.get(io, key_out, value_out);
            if (!st.isOk()) return st;
            const next_st = self.next(io);
            if (next_st.code == .NOT_FOUND_ERROR) return Status.init(.SUCCESS);
            return next_st;
        }
    };

    /// Entry returned by the Zig-style Iterator.
    /// Both slices point into the iterator's internal buffers and are invalidated
    /// on the next call to next() or deinit().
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

        pub const Error = dbm_mod.IteratorError;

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
                oom: bool = false,
                pub fn processFull(p: *@This(), key: []const u8, val: []const u8) RecordAction {
                    p.key_buf.clearRetainingCapacity();
                    p.key_buf.appendSlice(p.alloc, key) catch {
                        p.oom = true;
                        return .noop;
                    };
                    p.val_buf.clearRetainingCapacity();
                    p.val_buf.appendSlice(p.alloc, val) catch {
                        p.oom = true;
                        return .noop;
                    };
                    return .noop;
                }
                pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
                    return .noop;
                }
            };
            var proc = Proc{
                .key_buf = &self.key_buf,
                .val_buf = &self.value_buf,
                .alloc = self.alloc,
            };
            const proc_st = self.cursor.process(io, Proc, &proc, false);
            if (proc.oom) return error.OutOfMemory;
            if (proc_st.isOk()) filled = true;

            if (!filled) {
                // Only NOT_FOUND is the end of the iteration; any other
                // status is an error, not a silently truncated result set.
                if (proc_st.code != .NOT_FOUND_ERROR) return iterStatusToError(proc_st.code);
                self.done = true;
                return null;
            }

            // Advance cursor. If it reaches the end, mark done so the next
            // call returns null rather than re-reading the last record.
            const next_st = self.cursor.next(io);
            if (!next_st.isOk()) {
                if (next_st.code != .NOT_FOUND_ERROR) return iterStatusToError(next_st.code);
                self.done = true;
            }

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

    /// Maps a non-OK, non-NOT_FOUND cursor status to the iterator error set
    /// shared by every backend (dbm_mod.iteratorStep).
    fn iterStatusToError(code: Code) Iterator.Error {
        std.debug.assert(code != .SUCCESS and code != .NOT_FOUND_ERROR);
        _ = dbm_mod.iteratorStep(Status.init(code)) catch |err| return err;
        unreachable;
    }

    pub fn init(file: File, allocator: std.mem.Allocator, params: TuningParameters) std.mem.Allocator.Error!SkipDBM {
        const impl = try allocator.create(SkipDBMImpl);
        errdefer allocator.destroy(impl);

        impl.allocator = allocator;
        impl.path = .empty;
        impl.file = file;
        impl.writable = true;
        impl.healthy = true;
        impl.open = false;
        impl.updated = false;
        impl.removed = false;
        impl.auto_restored = false;
        impl.mutex = .init;
        impl.lock_timeout_ns = std.atomic.Value(i64).init(-1);

        // The C++ constructor starts from the defaults; init then applies
        // what `params` specifies, as an open would.
        impl.offset_width = DEFAULT_OFFSET_WIDTH;
        impl.step_unit = DEFAULT_STEP_UNIT;
        impl.max_level = DEFAULT_MAX_LEVEL;
        impl.sort_mem_size = DEFAULT_SORT_MEM_SIZE;
        impl.max_cached_records = DEFAULT_MAX_CACHED_RECORDS;
        applyTuningParameters(impl, params);

        impl.num_records = 0;
        impl.eff_data_size = 0;
        impl.file_size = @as(i64, METADATA_SIZE);
        impl.timestamp = 0; // placeholder; overwritten by open()
        impl.db_type = 0;
        impl.pkg_major_version = PKG_MAJOR_VERSION;
        impl.pkg_minor_version = PKG_MINOR_VERSION;
        impl.cyclic_magic = 1;
        impl.closure_flags = CLOSURE_FLAG_CLOSE;
        impl.dirty_close = false;
        @memset(&impl.opaque_metadata, 0);

        impl.record_index = 0;
        impl.old_num_records = 0;
        impl.old_eff_data_size = 0;
        @memset(&impl.past_offsets, 0);
        impl.sorted_file = null;
        impl.sorted_path = .empty;
        impl.update_logger = null;

        impl.iterators = .empty;

        // Cache and sorter are created by openAdvancedImpl when the database is opened.
        // Creating them here would cause a double-allocation and leak when open() overwrites them.
        impl.cache = null;
        impl.sorter = null;

        return SkipDBM{ .impl = impl, .allocator = allocator };
    }

    pub fn deinit(self: *SkipDBM, io: std.Io) void {
        // Close cleanly (flushing pending sorted writes and closure flag) if still open,
        // matching HashDBMImpl.deinit and TreeDBMImpl.deinit.
        if (self.impl.open) {
            _ = closeImplWithPolicy(self.impl, io, .blocking);
        }

        if (self.impl.cache) |cache| {
            cache.deinit();
            self.impl.cache = null;
        }

        if (self.impl.sorter) |sorter| {
            sorter.deinit(io);
            self.impl.sorter = null;
        }

        if (self.impl.sorted_file) |sf| {
            sf.deinit(self.allocator);
            self.impl.sorted_file = null;
        }

        // Orphan any remaining caller-owned cursors instead of destroying them.
        for (self.impl.iterators.items) |iter| {
            iter.dbm = null;
            iter.record_offset = -1;
            iter.record_index = -1;
        }
        self.impl.iterators.deinit(self.allocator);

        self.impl.path.deinit(self.allocator);
        self.impl.sorted_path.deinit(self.allocator);

        // deinit frees the File implementation.
        self.impl.file.deinit(self.allocator);
        self.allocator.destroy(self.impl);
        // SkipDBM is a stack value; do not destroy(self).
    }

    pub fn open(self: *SkipDBM, io: std.Io, path: []const u8, writable: bool, options: OpenOptions) Status {
        const default_params = TuningParameters{};
        return openAdvancedImpl(self.impl, io, path, writable, options, default_params);
    }

    pub fn openAdvanced(self: *SkipDBM, io: std.Io, path: []const u8, writable: bool, options: OpenOptions, params: TuningParameters) Status {
        return openAdvancedImpl(self.impl, io, path, writable, options, params);
    }

    pub fn setLockTimeoutNs(self: *SkipDBM, timeout_ns: i64) void {
        self.impl.lock_timeout_ns.store(timeout_ns, .monotonic);
    }

    pub fn getLockTimeoutNs(self: *const SkipDBM) i64 {
        return self.impl.lock_timeout_ns.load(.monotonic);
    }

    pub fn close(self: *SkipDBM, io: std.Io) Status {
        return closeImplImpl(self.impl, io);
    }

    pub fn get(self: *SkipDBM, io: std.Io, key: []const u8, value_out: ?*std.ArrayList(u8)) Status {
        thread_util.acquireRwLockShared(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlockShared(io);
        return getImpl(self.impl, io, key, value_out);
    }

    pub fn set(self: *SkipDBM, io: std.Io, key: []const u8, value: []const u8, overwrite: bool, old_value: ?*std.ArrayList(u8)) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);
        if (old_value != null) _ = getImpl(self.impl, io, key, old_value);
        return setImpl(self.impl, io, key, value, overwrite);
    }

    pub fn remove(self: *SkipDBM, io: std.Io, key: []const u8, old_value: ?*std.ArrayList(u8)) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);
        // As C++ SkipDBM::Remove: without old_value, insert a tombstone blindly;
        // with old_value, fall back to DBM::Remove, which looks the record up and
        // returns NOT_FOUND_ERROR (writing nothing) when it is absent.
        if (old_value != null) {
            const get_st = getImpl(self.impl, io, key, old_value);
            if (!get_st.isOk()) return get_st;
        }
        return removeImpl(self.impl, io, key);
    }

    pub fn append(self: *SkipDBM, io: std.Io, key: []const u8, value: []const u8, delim: []const u8) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);

        var existing_buf: std.ArrayList(u8) = .empty;
        defer existing_buf.deinit(self.impl.allocator);

        const get_status = getImpl(self.impl, io, key, &existing_buf);

        var new_value: std.ArrayList(u8) = .empty;
        defer new_value.deinit(self.impl.allocator);

        if (get_status.isOk()) {
            new_value.appendSlice(self.impl.allocator, existing_buf.items) catch
                return Status.init(.SYSTEM_ERROR);
            new_value.appendSlice(self.impl.allocator, delim) catch
                return Status.init(.SYSTEM_ERROR);
            new_value.appendSlice(self.impl.allocator, value) catch
                return Status.init(.SYSTEM_ERROR);
        } else if (get_status.code == .NOT_FOUND_ERROR) {
            new_value.appendSlice(self.impl.allocator, value) catch
                return Status.init(.SYSTEM_ERROR);
        } else {
            return get_status;
        }

        const status = updateRecordImpl(self.impl, io, key, new_value.items);
        if (status.isOk()) {
            if (self.impl.update_logger) |ul| {
                _ = ul.writeSet(key, new_value.items);
            }
        }
        return status;
    }

    /// Fetches values for each key in `keys`, inserting found entries into `records`.
    ///
    /// Both the key and value are duped into `records.allocator`. The caller is responsible
    /// for freeing the duped slices when the map is done.  The return value is SUCCESS if all
    /// keys were found, or the last non-SUCCESS status if any key was missing.  Iteration is
    /// never stopped early — the C++ `|=` semantics are preserved via Status.mergeFrom.
    pub fn getMulti(
        self: *SkipDBM,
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
        self: *SkipDBM,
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
    pub fn removeMulti(self: *SkipDBM, io: std.Io, keys: []const []const u8) Status {
        var status = Status.init(.SUCCESS);
        for (keys) |key| {
            const st = self.remove(io, key, null);
            status.mergeFrom(st);
            if (!status.isOk() and status.code != .NOT_FOUND_ERROR) break;
        }
        return status;
    }

    /// Appends to each key/value pair in `records` using `delim` as separator.
    ///
    /// Stops on the first error (matching C++ AppendMulti semantics).
    pub fn appendMulti(
        self: *SkipDBM,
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

    fn countInternal(self: *SkipDBM) i64 {
        return self.impl.num_records;
    }

    fn getFileSizeInternal(self: *SkipDBM) i64 {
        return self.impl.file_size;
    }

    fn getFilePathInternal(self: *SkipDBM) []const u8 {
        return self.impl.path.items;
    }

    fn getTimestampInternal(self: *SkipDBM) f64 {
        return @as(f64, @floatFromInt(self.impl.timestamp)) / 1_000_000.0;
    }

    /// Fills `out` with the number of records. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::Count(int64_t* count).
    pub fn count(self: *SkipDBM, out: *i64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.num_records;
        return Status.init(.SUCCESS);
    }

    /// Fills `out` with the file size in bytes. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetFileSize(int64_t* size).
    pub fn getFileSize(self: *SkipDBM, out: *i64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.file_size;
        return Status.init(.SUCCESS);
    }

    /// Appends the file path to `out`. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetFilePath(std::string* path).
    pub fn getFilePath(self: *SkipDBM, out: *std.ArrayList(u8)) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.clearRetainingCapacity();
        out.appendSlice(self.allocator, self.impl.path.items) catch return Status.init(.SYSTEM_ERROR);
        return Status.init(.SUCCESS);
    }

    /// Fills `out` with the modification timestamp. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetTimestamp(double* timestamp).
    pub fn getTimestamp(self: *SkipDBM, out: *f64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = @as(f64, @floatFromInt(self.impl.timestamp)) / 1_000_000.0;
        return Status.init(.SUCCESS);
    }

    pub fn getEffectiveDataSize(self: *SkipDBM) i64 {
        return self.impl.eff_data_size;
    }

    pub fn getDatabaseType(self: *SkipDBM) u32 {
        return self.impl.db_type;
    }

    pub fn setDatabaseType(self: *SkipDBM, io: std.Io, db_type: u32) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        self.impl.db_type = db_type;
        return Status.init(.SUCCESS);
    }

    pub fn getOpaqueMetadata(self: *SkipDBM) []const u8 {
        return self.impl.opaque_metadata[0..];
    }

    pub fn setOpaqueMetadata(self: *SkipDBM, opaque_data: []const u8) Status {
        const size = @min(opaque_data.len, OPAQUE_METADATA_SIZE);
        @memcpy(self.impl.opaque_metadata[0..size], opaque_data[0..size]);
        if (size < OPAQUE_METADATA_SIZE) {
            @memset(self.impl.opaque_metadata[size..OPAQUE_METADATA_SIZE], 0);
        }
        self.impl.updated = true;
        return Status.init(.SUCCESS);
    }

    pub fn isOpen(self: *SkipDBM) bool {
        return self.impl.open;
    }

    pub fn isWritable(self: *SkipDBM) bool {
        return self.impl.writable;
    }

    pub fn isHealthy(self: *SkipDBM) bool {
        return self.impl.healthy;
    }

    pub fn isAutoRestored(self: *SkipDBM) bool {
        return self.impl.auto_restored;
    }

    pub fn isOrdered(self: *SkipDBM) bool {
        _ = self;
        return true;
    }

    /// Scans all skip records from the beginning of the record area to the end of file,
    /// verifying each record's magic byte, size fields, and that no record extends
    /// past the end of file. Matches C++ SkipDBM::ValidateRecords().
    pub fn validateRecords(self: *SkipDBM, io: std.Io) Status {
        thread_util.acquireRwLockShared(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlockShared(io);
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        const file_sz = self.impl.file.getSizeSimple();
        var offset: i64 = METADATA_SIZE;
        var record_count: i64 = 0;
        while (offset < file_sz) {
            var rec = SkipRecord.init(self.impl.file, self.impl.offset_width, self.impl.step_unit, self.impl.max_level, self.impl.allocator);
            defer rec.deinit();
            const st = rec.readMetadataKey(io, offset, record_count);
            if (!st.isOk()) return Status.initMsg(.BROKEN_DATA_ERROR, "skip record header unreadable");
            if (rec.whole_size == 0) return Status.initMsg(.BROKEN_DATA_ERROR, "skip record size zero");
            offset += @as(i64, @intCast(rec.whole_size));
            record_count += 1;
        }
        return Status.init(.SUCCESS);
    }

    pub fn isUpdated(self: *SkipDBM) bool {
        return self.impl.updated;
    }

    pub fn clear(self: *SkipDBM, io: std.Io) Status {
        return self.clearWithPolicy(io, self.impl.lockPolicy(io));
    }

    pub fn clearWithPolicy(self: *SkipDBM, io: std.Io, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);

        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");

        // WAL clear entry written before any mutation (mirrors C++ order).
        if (self.impl.update_logger) |ul| {
            const ul_status = ul.writeClear();
            if (!ul_status.isOk()) return ul_status;
        }

        // Commit any in-progress sort before wiping the file.
        if (self.impl.updated) {
            const finish_status = finishStorageImpl(self.impl, io, null, RecordFormat.of(self.impl));
            if (!finish_status.isOk()) return finish_status;
        }

        // Discard any residual sorter or sorted_file (finishStorageImpl frees
        // both; discardStorageImpl also rolls the counters back).
        _ = discardStorageImpl(self.impl, io);

        cancelIteratorsImpl(self.impl);

        const truncate_status = self.impl.file.truncate(io, METADATA_SIZE);
        if (!truncate_status.isOk()) return truncate_status;

        self.impl.num_records = 0;
        self.impl.eff_data_size = 0;
        self.impl.file_size = METADATA_SIZE;
        self.impl.timestamp = currentTimeMicros(io);
        self.impl.record_index = 0;
        self.impl.removed = false;
        @memset(&self.impl.past_offsets, 0);

        const save_status = saveMetadata(self.impl, io, self.impl.file, false);
        if (!save_status.isOk()) return save_status;

        const prep_status = prepareStorageImpl(self.impl, io);
        if (!prep_status.isOk()) return prep_status;

        if (self.impl.cache) |old_cache| old_cache.deinit();
        self.impl.cache = SkipRecordCache.init(
            self.impl.step_unit,
            self.impl.max_cached_records,
            0,
            self.impl.allocator,
        ) catch null;

        return Status.init(.SUCCESS);
    }

    /// As C++ Rebuild with default parameters: the step unit is the default,
    /// the offset width and maximum level are computed from the records.
    pub fn rebuild(self: *SkipDBM, io: std.Io) Status {
        return self.rebuildAdvanced(io, .{}, false, false);
    }

    pub fn rebuildWithPolicy(self: *SkipDBM, io: std.Io, policy: thread_util.LockPolicy) Status {
        return self.rebuildAdvancedWithPolicy(io, .{}, false, false, policy);
    }

    pub fn rebuildAdvanced(self: *SkipDBM, io: std.Io, params: TuningParameters, skip_broken: bool, sync_hard: bool) Status {
        return self.rebuildAdvancedWithPolicy(io, params, skip_broken, sync_hard, self.impl.lockPolicy(io));
    }

    pub fn rebuildAdvancedWithPolicy(self: *SkipDBM, io: std.Io, params: TuningParameters, skip_broken: bool, sync_hard: bool, policy: thread_util.LockPolicy) Status {
        _ = skip_broken;
        var dir_sync_status = Status.init(.SUCCESS);
        {
            thread_util.acquireRwLock(&self.impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer self.impl.mutex.unlock(io);

            if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
            // C++ Rebuild refuses a read-only database before touching any file.
            if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable database");

            // As C++: pending updates are merged first, in the current format,
            // so the record count and data size the new tuning is derived from
            // are those of the file being rebuilt. No intermediate prepareStorage
            // is needed because the rebuild copies the already-sorted main file
            // directly into the rebuilt file (#32).
            const had_pending = self.impl.updated;
            if (had_pending) {
                const flush_status = finishStorageImpl(self.impl, io, null, RecordFormat.of(self.impl));
                if (!flush_status.isOk()) return flush_status;
            }

            const old_format = RecordFormat.of(self.impl);
            const new_format = RecordFormat.forRebuild(params, self.impl.num_records, self.impl.eff_data_size);
            self.impl.offset_width = new_format.offset_width;
            self.impl.step_unit = new_format.step_unit;
            self.impl.max_level = new_format.max_level;

            const rebuild_status = rebuildFileDirectImpl(self.impl, io, old_format, sync_hard);
            if (!rebuild_status.isOk()) {
                if (self.impl.open) {
                    self.impl.offset_width = old_format.offset_width;
                    self.impl.step_unit = old_format.step_unit;
                    self.impl.max_level = old_format.max_level;
                    if (had_pending) {
                        // finishStorageImpl already replaced self.impl.file: invalidate cursors
                        // and cache, restore open-state metadata, and re-prepare storage.
                        cancelIteratorsImpl(self.impl);
                        if (self.impl.cache) |old_cache| old_cache.deinit();
                        self.impl.cache = SkipRecordCache.init(
                            self.impl.step_unit,
                            self.impl.max_cached_records,
                            self.impl.num_records,
                            self.impl.allocator,
                        ) catch null;
                        _ = saveMetadata(self.impl, io, self.impl.file, false);
                        _ = prepareStorageImpl(self.impl, io);
                    }
                }
                return rebuild_status;
            }

            // Cursors hold offsets into the old file. C++ Rebuild clears their
            // positions (CancelIterators), so a cursor reports NOT_FOUND until
            // it is positioned again instead of reading the new file at an old
            // offset.
            cancelIteratorsImpl(self.impl);

            // As C++ SkipDBMImpl::Rebuild (tkrzw_dbm_skip.cc:825-834): with
            // sync_hard, after the rename the parent directory is synchronized
            // too, so the new directory entry reaches the device. The rebuild
            // is already committed, so as upstream's `status |=` a failure is
            // reported but the database is still made ready below.
            if (sync_hard) dir_sync_status = file_mod.syncParentDirectory(io, self.impl.path.items);

            // The merge wrote the metadata of a closed file. The database is
            // still open, so as C++ Rebuild (SaveMetadata(file_, false)) and
            // synchronize do, mark it open again: a crash before the next
            // synchronize or close must reopen as not cleanly closed.
            const meta_status = saveMetadata(self.impl, io, self.impl.file, false);
            if (!meta_status.isOk()) return meta_status;

            // Prepare storage for the next write cycle under the same lock, as
            // C++ Rebuild does: it replaces the sorter that writers append to.
            const prep_status = prepareStorageImpl(self.impl, io);
            if (!prep_status.isOk()) return prep_status;

            // The cached records describe the old file: their offsets, links
            // and sizes are wrong for the new one. C++ Rebuild makes a new
            // cache sized for the new file, as synchronize does here.
            if (self.impl.cache) |old_cache| old_cache.deinit();
            self.impl.cache = SkipRecordCache.init(
                self.impl.step_unit,
                self.impl.max_cached_records,
                self.impl.num_records,
                self.impl.allocator,
            ) catch null;
        }
        // The hard sync of sync_hard (file and directory) happened under the
        // same lock hold as the rebuild (as C++ Rebuild), so a completed
        // rebuild is never reported as a lock failure.
        return dir_sync_status;
    }

    /// Lock-free: reads only integer fields that are stable during normal operation.
    fn shouldBeRebuiltInternal(self: *SkipDBM) bool {
        const pow_threshold = powI64(@as(i64, self.impl.step_unit), self.impl.max_level + 1);
        if (self.impl.num_records > pow_threshold) {
            return true;
        }

        if (self.impl.offset_width > MIN_OFFSET_WIDTH) {
            const pow_offset = powI64(256, self.impl.offset_width - 1);
            if (self.impl.file_size * 2 < pow_offset) {
                return true;
            }
        }

        return false;
    }

    /// Sets `out` to whether a rebuild would improve performance. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::ShouldBeRebuilt(bool* tobe).
    pub fn shouldBeRebuilt(self: *SkipDBM, out: *bool) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.shouldBeRebuiltInternal();
        return Status.init(.SUCCESS);
    }

    pub fn synchronize(self: *SkipDBM, io: std.Io, hard: bool) Status {
        return self.synchronizeAdvanced(io, hard, null);
    }

    pub fn synchronizeWithPolicy(self: *SkipDBM, io: std.Io, hard: bool, policy: thread_util.LockPolicy) Status {
        return self.synchronizeAdvancedWithPolicy(io, hard, null, policy);
    }

    pub fn synchronizeAdvanced(self: *SkipDBM, io: std.Io, hard: bool, reducer: ?ReducerType) Status {
        return self.synchronizeAdvancedWithPolicy(io, hard, reducer, self.impl.lockPolicy(io));
    }

    pub fn synchronizeAdvancedWithPolicy(self: *SkipDBM, io: std.Io, hard: bool, reducer: ?ReducerType, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);

        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (!self.impl.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy");

        cancelIteratorsImpl(self.impl);

        // WAL sync before finish so the log reflects all writes before the merge. (C++ order)
        if (self.impl.update_logger) |ul| {
            _ = ul.synchronize(hard);
        }

        if (self.impl.updated) {
            const finish_status = finishStorageImpl(self.impl, io, reducer, RecordFormat.of(self.impl));
            if (!finish_status.isOk()) return finish_status;
        }

        if (hard) {
            const file_status = self.impl.file.synchronize(io, true);
            if (!file_status.isOk()) return file_status;
        }

        // Write open-state metadata header and reinitialize sorter for the next write cycle.
        const save_status = saveMetadata(self.impl, io, self.impl.file, false);
        if (!save_status.isOk()) return save_status;

        const prep_status = prepareStorageImpl(self.impl, io);
        if (!prep_status.isOk()) return prep_status;

        if (self.impl.cache) |old_cache| old_cache.deinit();
        self.impl.cache = SkipRecordCache.init(
            self.impl.step_unit,
            self.impl.max_cached_records,
            self.impl.num_records,
            self.impl.allocator,
        ) catch null;

        return Status.init(.SUCCESS);
    }

    /// Discards the updates since the last synchronize. As C++ SkipDBMImpl::Revert
    /// (DiscardStorage() | PrepareStorage()), storage is prepared again so later
    /// writes are buffered in the new sorter and merged in order.
    pub fn revert(self: *SkipDBM, io: std.Io) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);

        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (!self.impl.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy");

        discardStorageImpl(self.impl, io);
        return prepareStorageImpl(self.impl, io);
    }

    pub fn getByIndex(self: *SkipDBM, io: std.Io, index: i64, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);

        // As C++ SkipDBMImpl::GetByIndex, checked under the lock.
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");

        if (index < 0 or index >= self.impl.num_records) {
            return Status.init(.NOT_FOUND_ERROR);
        }

        var rec = SkipRecord.init(self.impl.file, self.impl.offset_width, self.impl.step_unit, self.impl.max_level, self.impl.allocator);
        defer rec.deinit();

        const search_status = rec.searchByIndex(io, METADATA_SIZE, self.impl.cache, index);
        if (!search_status.isOk()) {
            return search_status;
        }

        const body_status = rec.readBody(io);
        if (!body_status.isOk()) {
            return body_status;
        }

        if (key_out) |k| {
            k.clearRetainingCapacity();
            k.appendSlice(self.impl.allocator, rec.key_ptr) catch {
                return Status.init(.SYSTEM_ERROR);
            };
        }

        if (value_out) |v| {
            v.clearRetainingCapacity();
            if (rec.value_ptr) |vp| {
                v.appendSlice(self.impl.allocator, vp) catch {
                    return Status.init(.SYSTEM_ERROR);
                };
            }
        }

        return Status.init(.SUCCESS);
    }

    pub fn processFirst(self: *SkipDBM, io: std.Io, comptime P: type, proc: *P, writable: bool) Status {
        const policy = self.impl.lockPolicy(io);
        if (writable) {
            thread_util.acquireRwLock(&self.impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        } else {
            thread_util.acquireRwLockShared(&self.impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        }
        defer {
            if (writable) {
                self.impl.mutex.unlock(io);
            } else {
                self.impl.mutex.unlockShared(io);
            }
        }

        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable) {
            if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
            if (!self.impl.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy");
        }
        if (self.impl.file.getSizeSimple() <= METADATA_SIZE) return Status.init(.NOT_FOUND_ERROR);

        var rec = SkipRecord.init(self.impl.file, self.impl.offset_width, self.impl.step_unit, self.impl.max_level, self.impl.allocator);
        defer rec.deinit();

        var status = rec.readMetadataKey(io, METADATA_SIZE, 0);
        if (!status.isOk()) return status;
        if (rec.value_ptr == null) {
            status = rec.readBody(io);
            if (!status.isOk()) return status;
        }

        const action = proc.processFull(rec.key_ptr, rec.value_ptr.?);
        if (!writable) return Status.init(.SUCCESS);
        return applyActionImpl(self.impl, io, rec.key_ptr, action);
    }

    pub fn processEach(self: *SkipDBM, io: std.Io, comptime P: type, proc: *P, writable: bool) Status {
        const policy = self.impl.lockPolicy(io);
        if (writable) {
            thread_util.acquireRwLock(&self.impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        } else {
            thread_util.acquireRwLockShared(&self.impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        }
        defer {
            if (writable) {
                self.impl.mutex.unlock(io);
            } else {
                self.impl.mutex.unlockShared(io);
            }
        }

        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable) {
            if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
            if (!self.impl.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy");
        }

        _ = proc.processEmpty(""); // C++ ProcessEach sentinel: fired once before the record loop
        const end_offset = self.impl.file.getSizeSimple();
        var offset: i64 = METADATA_SIZE;
        var index: i64 = 0;

        var rec = SkipRecord.init(self.impl.file, self.impl.offset_width, self.impl.step_unit, self.impl.max_level, self.impl.allocator);
        defer rec.deinit();

        while (offset < end_offset) {
            var status = rec.readMetadataKey(io, offset, index);
            if (!status.isOk()) return status;
            if (rec.value_ptr == null) {
                status = rec.readBody(io);
                if (!status.isOk()) return status;
            }

            const action = proc.processFull(rec.key_ptr, rec.value_ptr.?);
            if (writable) {
                status = applyActionImpl(self.impl, io, rec.key_ptr, action);
                if (!status.isOk()) return status;
            }

            offset += @as(i64, @intCast(rec.whole_size));
            index += 1;
        }
        _ = proc.processEmpty(""); // C++ ProcessEach sentinel: fired once after the record loop
        return Status.init(.SUCCESS);
    }

    pub fn processMulti(self: *SkipDBM, io: std.Io, comptime P: type, keys: []const []const u8, procs: []const *P, writable: bool) Status {
        const policy = self.impl.lockPolicy(io);
        if (writable) {
            thread_util.acquireRwLock(&self.impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        } else {
            thread_util.acquireRwLockShared(&self.impl.mutex, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        }
        defer {
            if (writable) {
                self.impl.mutex.unlock(io);
            } else {
                self.impl.mutex.unlockShared(io);
            }
        }

        // As C++ SkipDBMImpl::ProcessMulti: state is checked under the lock.
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable) {
            if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
            if (!self.impl.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy");
        }

        for (keys, procs) |key, proc| {
            var rec = SkipRecord.init(self.impl.file, self.impl.offset_width, self.impl.step_unit, self.impl.max_level, self.impl.allocator);
            defer rec.deinit();

            const search_status = rec.search(io, METADATA_SIZE, self.impl.cache, key, false);
            if (!search_status.isOk()) {
                if (search_status.code != .NOT_FOUND_ERROR) return search_status;
                // As C++ ProcessImpl, an absent record's action goes through
                // UpdateRecord too (a remove is logged and buffered).
                const action = proc.processEmpty(key);
                if (writable) {
                    const update_status = applyActionImpl(self.impl, io, key, action);
                    if (!update_status.isOk()) return update_status;
                }
                continue;
            }

            if (rec.value_ptr == null) {
                const body_status = rec.readBody(io);
                if (!body_status.isOk()) {
                    return body_status;
                }
            }

            // C++ ProcessImpl calls ProcessFull whenever the record exists,
            // including when its value is empty.
            const action = proc.processFull(key, rec.value_ptr orelse "");

            if (writable) {
                const update_status = applyActionImpl(self.impl, io, key, action);
                if (!update_status.isOk()) return update_status;
            }
        }

        return Status.init(.SUCCESS);
    }

    pub fn inspect(self: *SkipDBM, allocator: std.mem.Allocator, io: std.Io) !std.ArrayList([2][]u8) {
        try thread_util.acquireRwLockShared(&self.impl.mutex, io, self.impl.lockPolicy(io));
        defer self.impl.mutex.unlockShared(io);

        var result: std.ArrayList([2][]u8) = .empty;
        errdefer {
            for (result.items) |pair| {
                allocator.free(pair[0]);
                allocator.free(pair[1]);
            }
            result.deinit(allocator);
        }
        try result.ensureTotalCapacity(allocator, 24);

        const appendPair = struct {
            fn f(arr: *std.ArrayList([2][]u8), alloc: std.mem.Allocator, k: []const u8, v: []const u8) !void {
                const key_copy = try alloc.dupe(u8, k);
                errdefer alloc.free(key_copy);
                const val_copy = try alloc.dupe(u8, v);
                errdefer alloc.free(val_copy);
                arr.appendAssumeCapacity(.{ key_copy, val_copy });
            }
        };

        try appendPair.f(&result, allocator, "class", "SkipDBM");

        if (self.impl.open) {
            try appendPair.f(&result, allocator, "healthy", if (self.impl.healthy) "true" else "false");
            try appendPair.f(&result, allocator, "auto_restored", if (self.impl.auto_restored) "true" else "false");
            try appendPair.f(&result, allocator, "updated", if (self.impl.updated) "true" else "false");
            try appendPair.f(&result, allocator, "removed", if (self.impl.removed) "true" else "false");
            try appendPair.f(&result, allocator, "path", self.impl.path.items);

            const cm_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.cyclic_magic});
            defer allocator.free(cm_str);
            try appendPair.f(&result, allocator, "cyclic_magic", cm_str);

            const pmaj_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.pkg_major_version});
            defer allocator.free(pmaj_str);
            try appendPair.f(&result, allocator, "pkg_major_version", pmaj_str);

            const pmin_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.pkg_minor_version});
            defer allocator.free(pmin_str);
            try appendPair.f(&result, allocator, "pkg_minor_version", pmin_str);

            const ow_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.offset_width});
            defer allocator.free(ow_str);
            try appendPair.f(&result, allocator, "offset_width", ow_str);

            const su_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.step_unit});
            defer allocator.free(su_str);
            try appendPair.f(&result, allocator, "step_unit", su_str);

            const ml_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.max_level});
            defer allocator.free(ml_str);
            try appendPair.f(&result, allocator, "max_level", ml_str);

            const cf_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.closure_flags});
            defer allocator.free(cf_str);
            try appendPair.f(&result, allocator, "closure_flags", cf_str);

            const num_rec_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.num_records});
            defer allocator.free(num_rec_str);
            try appendPair.f(&result, allocator, "num_records", num_rec_str);

            const eff_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.eff_data_size});
            defer allocator.free(eff_str);
            try appendPair.f(&result, allocator, "eff_data_size", eff_str);

            const file_size = self.impl.file.getSizeSimple();
            const file_size_str = try std.fmt.allocPrint(allocator, "{d}", .{file_size});
            defer allocator.free(file_size_str);
            try appendPair.f(&result, allocator, "file_size", file_size_str);

            const ts_f = @as(f64, @floatFromInt(self.impl.timestamp)) / 1_000_000.0;
            const ts_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{ts_f});
            defer allocator.free(ts_str);
            try appendPair.f(&result, allocator, "timestamp", ts_str);

            const dt_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.db_type});
            defer allocator.free(dt_str);
            try appendPair.f(&result, allocator, "db_type", dt_str);

            const sms_str = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.sort_mem_size});
            defer allocator.free(sms_str);
            try appendPair.f(&result, allocator, "sort_mem_size", sms_str);

            // max_file_size mirrors C++: 1LL << (offset_width_ * 8)
            const max_file_size: i64 = @as(i64, 1) << @intCast(self.impl.offset_width * 8);
            const mfs_str = try std.fmt.allocPrint(allocator, "{d}", .{max_file_size});
            defer allocator.free(mfs_str);
            try appendPair.f(&result, allocator, "max_file_size", mfs_str);

            try appendPair.f(&result, allocator, "insert_in_order", if (self.impl.insert_in_order) "true" else "false");

            // record_base is always METADATA_SIZE
            const rb_str = try std.fmt.allocPrint(allocator, "{d}", .{METADATA_SIZE});
            defer allocator.free(rb_str);
            try appendPair.f(&result, allocator, "record_base", rb_str);
        }

        return result;
    }

    /// Merges the records of another SkipDBM file at the next synchronize, as
    /// C++ SkipDBMImpl::MergeSkipDatabase: the source is opened to learn its
    /// record format, then added to the sorter as a source read in that format.
    pub fn mergeSkipDatabase(self: *SkipDBM, io: std.Io, src_path: []const u8) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);

        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (!self.impl.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy");

        // Open the source as a database to validate it and read its format.
        var src_format: RecordFormat = undefined;
        {
            const probe_file = StdFile.create(self.allocator) catch return Status.init(.SYSTEM_ERROR);
            var src_dbm = SkipDBM.init(probe_file.asFile(), self.allocator, .{}) catch {
                probe_file.asFile().deinit(self.allocator);
                return Status.init(.SYSTEM_ERROR);
            };
            defer src_dbm.deinit(io);
            const probe_status = src_dbm.open(io, src_path, false, .{});
            if (!probe_status.isOk()) return probe_status;
            src_format = RecordFormat.of(src_dbm.impl);
            const close_status = src_dbm.close(io);
            if (!close_status.isOk()) return close_status;
        }

        const src_file_ptr = StdFile.create(self.allocator) catch {
            return Status.init(.SYSTEM_ERROR);
        };
        const src_file = src_file_ptr.asFile();
        var file_owned = true;
        defer if (file_owned) src_file.deinit(self.allocator);

        const open_status = src_file.open(io, src_path, false, .{ .no_lock = true });
        if (!open_status.isOk()) {
            return open_status;
        }

        // Reserve first so the source cannot be added without its file being owned.
        self.impl.sorter.?.owned_files.ensureUnusedCapacity(self.allocator, 1) catch {
            _ = src_file.close(io);
            return Status.init(.SYSTEM_ERROR);
        };
        var src_rec = SkipRecord.init(src_file, src_format.offset_width, src_format.step_unit, src_format.max_level, self.allocator);
        self.impl.sorter.?.addSkipRecord(io, &src_rec, METADATA_SIZE) catch |err| {
            _ = src_file.close(io);
            return switch (err) {
                error.ReadFailed => Status.initMsg(.BROKEN_DATA_ERROR, "unreadable source record"),
                else => Status.init(.SYSTEM_ERROR),
            };
        };
        // As C++ TakeFileOwnership: the sorter keeps the file open until it is
        // released, after the merge at the next synchronize.
        self.impl.sorter.?.owned_files.appendAssumeCapacity(src_file);
        file_owned = false;
        self.impl.updated = true;
        return Status.init(.SUCCESS);
    }

    pub fn iterate(self: *SkipDBM, alloc: std.mem.Allocator, io: std.Io) !Iterator {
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
        if (!st.isOk()) {
            if (st.code != .NOT_FOUND_ERROR) return iterStatusToError(st.code);
            iter.done = true;
        }
        return iter;
    }

    pub fn iterateFrom(self: *SkipDBM, alloc: std.mem.Allocator, io: std.Io, key: []const u8) !Iterator {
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
        if (!st.isOk()) {
            if (st.code != .NOT_FOUND_ERROR) return iterStatusToError(st.code);
            iter.done = true;
        }
        return iter;
    }

    pub fn makeCursor(self: *SkipDBM, io: std.Io) !Cursor {
        // SkipDBMIteratorImpl.init registers self in dbm.iterators under the mutex;
        // no second append here.
        const iter_impl = try SkipDBMIteratorImpl.init(self.impl, io, self.allocator);
        return Cursor{ .impl = iter_impl, .allocator = self.allocator };
    }

    pub fn getUpdateLogger(self: *SkipDBM) ?*UpdateLogger {
        return self.impl.update_logger;
    }

    pub fn setUpdateLogger(self: *SkipDBM, logger: ?*UpdateLogger) void {
        self.impl.update_logger = logger;
    }

    pub fn getInternalFile(_self: *SkipDBM) File {
        return _self.impl.file;
    }

    pub fn readMetadata(file: File, allocator: std.mem.Allocator, io: std.Io) Status {
        _ = allocator;
        // Read and validate metadata from a closed file
        var metadata_buf: [METADATA_SIZE]u8 = undefined;
        const read_status = file.read(io, 0, &metadata_buf);
        if (!read_status.isOk()) return read_status;

        // Check magic
        if (!std.mem.eql(u8, metadata_buf[0..9], META_MAGIC_DATA)) {
            return Status.init(.BROKEN_DATA_ERROR);
        }

        return Status.init(.SUCCESS);
    }

    pub fn restoreDatabase(_allocator: std.mem.Allocator, io: std.Io, _old_path: []const u8, _new_path: []const u8) Status {
        return restoreDatabaseImpl(_allocator, io, _old_path, _new_path);
    }

    /// Atomically compare and conditionally exchange the value for a key.
    pub fn compareExchange(
        self: *SkipDBM,
        io: std.Io,
        key: []const u8,
        expected: dbm_mod.CompareExpected,
        desired: dbm_mod.CompareDesired,
        actual_out: ?*std.ArrayList(u8),
        found_out: ?*bool,
    ) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorCompareExchange{
            .status = &status,
            .expected = expected,
            .desired = desired,
            .actual_out = actual_out,
            .found_out = found_out,
            .allocator = self.allocator,
        };
        const multi_status = self.processMulti(io, ProcessorCompareExchange, &[_][]const u8{key}, &[_]*ProcessorCompareExchange{&proc}, true);
        if (!multi_status.isOk()) return multi_status;
        return status;
    }

    /// Atomically increment a stored i64 value by delta, returning the new value.
    pub fn increment(
        self: *SkipDBM,
        io: std.Io,
        key: []const u8,
        delta: i64,
        current_out: ?*i64,
        initial: i64,
    ) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorIncrement{
            .status = &status,
            .delta = delta,
            .current_out = current_out,
            .initial = initial,
        };
        const multi_status = self.processMulti(io, ProcessorIncrement, &[_][]const u8{key}, &[_]*ProcessorIncrement{&proc}, true);
        if (!multi_status.isOk()) return multi_status;
        return status;
    }

    pub fn incrementSimple(self: *SkipDBM, io: std.Io, key: []const u8, delta: i64, initial: i64) i64 {
        var result: i64 = initial;
        _ = self.increment(io, key, delta, &result, initial);
        return result;
    }

    pub fn getSimple(self: *SkipDBM, allocator: std.mem.Allocator, io: std.Io, key: []const u8, default_value: []const u8) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        const st = self.get(io, key, &buf);
        if (st.isOk()) return try allocator.dupe(u8, buf.items);
        return try allocator.dupe(u8, default_value);
    }

    /// Remove and return the first record in the database (lexicographic first on ordered SkipDBM).
    pub fn popFirst(
        self: *SkipDBM,
        io: std.Io,
        key_out: ?*std.ArrayList(u8),
        value_out: ?*std.ArrayList(u8),
    ) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorPopFirst{
            .status = &status,
            .key_out = key_out,
            .value_out = value_out,
            .allocator = self.allocator,
        };
        const st = self.processFirst(io, ProcessorPopFirst, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    /// Push a value at the lexicographic end using a timestamp-based key.
    /// wtime < 0 uses the current wall clock time; otherwise uses the provided time.
    /// Key is returned in key_out if non-null.
    pub fn pushLast(
        self: *SkipDBM,
        io: std.Io,
        value: []const u8,
        wtime: f64,
        key_out: ?*std.ArrayList(u8),
    ) Status {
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
                    ko.appendSlice(self.allocator, key) catch return Status.init(.SYSTEM_ERROR);
                }
                return st;
            }
        }
    }

    // -----------------------------------------------------------------------
    // Phase 6: Base class methods
    // -----------------------------------------------------------------------

    /// Creates a new heap-allocated SkipDBM instance.
    pub fn makeDbm(allocator: std.mem.Allocator) !*SkipDBM {
        const sf = try file_mod.StdFile.create(allocator);
        const new_dbm = try allocator.create(SkipDBM);
        errdefer allocator.destroy(new_dbm);
        new_dbm.* = SkipDBM.init(sf.asFile(), allocator, .{}) catch |e| {
            // asFile() transfers ownership, so deinit through the File interface.
            sf.asFile().deinit(allocator);
            return e;
        };
        return new_dbm;
    }

    /// Returns the record count or -1 when not open. Matches C++ DBM::CountSimple().
    pub fn countSimple(self: *SkipDBM) i64 {
        if (!self.impl.open) return -1;
        return self.impl.num_records;
    }

    /// Returns the file size in bytes or -1 when not open. Matches C++ DBM::GetFileSizeSimple().
    pub fn getFileSizeSimple(self: *SkipDBM) i64 {
        if (!self.impl.open) return -1;
        return self.impl.file_size;
    }

    /// Returns the file path or "" when not open. Matches C++ DBM::GetFilePathSimple().
    pub fn getFilePathSimple(self: *SkipDBM) []const u8 {
        if (!self.impl.open) return "";
        return self.impl.path.items;
    }

    /// Returns the timestamp or NaN when not open. Matches C++ DBM::GetTimestampSimple().
    pub fn getTimestampSimple(self: *SkipDBM) f64 {
        if (!self.impl.open) return std.math.nan(f64);
        return @as(f64, @floatFromInt(self.impl.timestamp)) / 1_000_000.0;
    }

    /// Returns whether a rebuild would improve performance, or false when not open.
    /// Matches C++ DBM::ShouldBeRebuiltSimple().
    pub fn shouldBeRebuiltSimple(self: *SkipDBM) bool {
        if (!self.impl.open) return false;
        return self.shouldBeRebuiltInternal();
    }

    /// Copies the database file to dest_path, optionally syncing first.
    pub fn copyFileData(self: *SkipDBM, io: std.Io, dest_path: []const u8, sync_hard: bool) Status {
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
    pub fn rekey(self: *SkipDBM, io: std.Io, old_key: []const u8, new_key: []const u8, overwrite: bool, copying: bool) Status {
        if (!self.isOpen() or !self.isWritable())
            return Status.initMsg(.PRECONDITION_ERROR, "not writable");

        var value_list: std.ArrayList(u8) = .empty;
        defer value_list.deinit(self.allocator);

        const st_get = self.get(io, old_key, &value_list);
        if (!st_get.isOk()) return st_get;

        const st_set = self.set(io, new_key, value_list.items, overwrite, null);
        if (!st_set.isOk()) return st_set;

        if (!copying) {
            _ = self.remove(io, old_key, null);
        }
        return Status.init(.SUCCESS);
    }

    /// Exports all records from this DBM to dest (any DBM with a set() method).
    pub fn export_(self: *SkipDBM, io: std.Io, dest: anytype) Status {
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
            defer key_list.deinit(self.allocator);
            var val_list: std.ArrayList(u8) = .empty;
            defer val_list.deinit(self.allocator);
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
        self: *SkipDBM,
        io: std.Io,
        expected: []const dbm_mod.CompareExpectedEntry,
        desired: []const dbm_mod.CompareDesiredEntry,
    ) Status {
        for (expected) |cond| {
            var val_list: std.ArrayList(u8) = .empty;
            defer val_list.deinit(self.allocator);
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
                    const st = self.remove(io, change.key, null);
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
};

// ---------------------------------------------------------------------------
// Reducer Functions (Phase 13)
// ---------------------------------------------------------------------------

pub fn reduceRemove(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    var result: std.ArrayList([]const u8) = .empty;

    for (values) |val| {
        if (!std.mem.eql(u8, val, REMOVING_VALUE)) {
            const val_copy = try allocator.dupe(u8, val);
            try result.append(allocator, val_copy);
        }
    }
    return result.toOwnedSlice(allocator);
}

pub fn reduceToFirst(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    const first_copy = try allocator.dupe(u8, values[0]);
    return allocator.dupe([]const u8, &.{first_copy});
}

pub fn reduceToLast(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    const last_copy = try allocator.dupe(u8, values[values.len - 1]);
    return allocator.dupe([]const u8, &.{last_copy});
}

pub fn reduceToSecond(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    const idx: usize = if (values.len >= 2) 1 else 0;
    const idx_copy = try allocator.dupe(u8, values[idx]);
    return allocator.dupe([]const u8, &.{idx_copy});
}

pub fn reduceConcat(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    var total: usize = 0;
    for (values) |v| total += v.len;
    const result_str = try allocator.alloc(u8, total);
    var pos: usize = 0;
    for (values) |v| {
        @memcpy(result_str[pos .. pos + v.len], v);
        pos += v.len;
    }
    return allocator.dupe([]const u8, &.{result_str});
}

pub fn reduceConcatWithNull(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    var total = if (values.len > 0) values.len - 1 else 0;
    for (values) |v| total += v.len;
    const result_str = try allocator.alloc(u8, total);
    var pos: usize = 0;
    for (values, 0..) |v, i| {
        @memcpy(result_str[pos .. pos + v.len], v);
        pos += v.len;
        if (i < values.len - 1) {
            result_str[pos] = 0x00;
            pos += 1;
        }
    }
    return allocator.dupe([]const u8, &.{result_str});
}

pub fn reduceConcatWithTab(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    var total = if (values.len > 0) values.len - 1 else 0;
    for (values) |v| total += v.len;
    const result_str = try allocator.alloc(u8, total);
    var pos: usize = 0;
    for (values, 0..) |v, i| {
        @memcpy(result_str[pos .. pos + v.len], v);
        pos += v.len;
        if (i < values.len - 1) {
            result_str[pos] = '\t';
            pos += 1;
        }
    }
    return allocator.dupe([]const u8, &.{result_str});
}

pub fn reduceConcatWithLine(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    var total = if (values.len > 0) values.len - 1 else 0;
    for (values) |v| total += v.len;
    const result_str = try allocator.alloc(u8, total);
    var pos: usize = 0;
    for (values, 0..) |v, i| {
        @memcpy(result_str[pos .. pos + v.len], v);
        pos += v.len;
        if (i < values.len - 1) {
            result_str[pos] = '\n';
            pos += 1;
        }
    }
    return allocator.dupe([]const u8, &.{result_str});
}

pub fn reduceToTotal(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    var sum: i64 = 0;
    for (values) |v| {
        sum += str_util.strToInt(v, 0);
    }
    const sum_str = try std.fmt.allocPrint(allocator, "{d}", .{sum});
    return allocator.dupe([]const u8, &.{sum_str});
}

pub fn reduceToTotalBigEndian(key: []const u8, values: []const []const u8, allocator: std.mem.Allocator) std.mem.Allocator.Error![][]const u8 {
    _ = key;
    var sum: u64 = 0;
    for (values) |v| {
        sum +%= str_util.strToIntBigEndian(v);
    }
    var buf: [8]u8 = undefined;
    _ = str_util.intToStrBigEndian(sum, 8, &buf);
    const buf_copy = try allocator.dupe(u8, &buf);
    return allocator.dupe([]const u8, &.{buf_copy});
}

// ---------------------------------------------------------------------------
// Tests (Phase 1-2)
// ---------------------------------------------------------------------------

test "SkipDBM Phase 1: Constants defined" {
    // File format constants, as upstream tkrzw_dbm_skip.cc:32-33 and
    // tkrzw_dbm_skip_impl.cc (RECORD_MAGIC).
    try std.testing.expect(METADATA_SIZE == 128);
    try std.testing.expectEqualStrings("TkrzwSDB\n", META_MAGIC_DATA);
    try std.testing.expect(RECORD_MAGIC == 0xFF);
    try std.testing.expect(DEFAULT_OFFSET_WIDTH == 4);
    try std.testing.expect(DEFAULT_STEP_UNIT == 4);
    try std.testing.expect(DEFAULT_MAX_LEVEL == 14);
}

test "SkipDBM Phase 1: TuningParameters defaults" {
    // As C++: every numeric setting is unspecified (-1) by default.
    const tp = TuningParameters{};
    try std.testing.expect(tp.offset_width == -1);
    try std.testing.expect(tp.step_unit == -1);
    try std.testing.expect(tp.max_level == -1);
    try std.testing.expect(tp.sort_mem_size == -1);
    try std.testing.expect(tp.max_cached_records == -1);
    try std.testing.expect(!tp.insert_in_order);
}

test "SkipDBM Phase 2: computeLevel basic" {
    // Record 0 divides evenly by every step indefinitely; the loop stops at max_level (not max_level-1).
    try std.testing.expect(computeLevel(0, 4, 8) == 8);
    try std.testing.expect(computeLevel(1, 4, 8) == 0);
    try std.testing.expect(computeLevel(4, 4, 8) == 1);
    try std.testing.expect(computeLevel(16, 4, 8) == 2);
    try std.testing.expect(computeLevel(64, 4, 8) == 3);
}

test "SkipDBM Phase 2: powI64" {
    try std.testing.expect(powI64(4, 0) == 1);
    try std.testing.expect(powI64(4, 1) == 4);
    try std.testing.expect(powI64(4, 2) == 16);
    try std.testing.expect(powI64(4, 3) == 64);
    // Past 2^63 the power saturates (its documented contract: callers only
    // compare it with counts and indexes); 2^62 is still exact.
    try std.testing.expectEqual(@as(i64, 1) << 62, powI64(2, 62));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), powI64(2, 63));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), powI64(64, 15));
}

test "SkipDBM Phase 2: REMOVING_VALUE constant" {
    // The tombstone is stored in files, so every byte must be upstream's
    // (tkrzw_dbm_skip.cc:1761: "\xDE\xAD\x00\x19\x78\x02\x11").
    try std.testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0x00, 0x19, 0x78, 0x02, 0x11 }, REMOVING_VALUE);
}

// --------------------------------------------------------------------------
// Test helpers
// --------------------------------------------------------------------------

/// Open a SkipDBM backed by a real file for writing.
/// Uses insert_in_order=true so that num_records is incremented during writes.
/// NOTE: writes are buffered to sorted_file and only flushed to the main file on close().
/// Tests that need to read back values must call close()+deinit(), then reopen with openSkipDB.
fn openSkipDB(alloc: std.mem.Allocator, path: []const u8) !SkipDBM {
    const std_file = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(std_file.asFile(), alloc, .{});
    const st = db.openAdvanced(std.testing.io, path, true, .{}, .{ .insert_in_order = true });
    if (!st.isOk()) {
        db.deinit(std.testing.io);
        return error.OpenFailed;
    }
    return db;
}

// --------------------------------------------------------------------------
// SkipDBM tests
// --------------------------------------------------------------------------

test "SkipDBM init with NullFile and deinit" {
    const alloc = std.testing.allocator;
    var db = try SkipDBM.init(file_mod.NullFile, alloc, .{});
    db.deinit(std.testing.io);
}

test "SkipDBM.append concatenation with delimiter" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/append.skm", .{tmp_path});
    defer alloc.free(file_path);

    // Write phase 1: set initial value and flush to disk.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "key1", "hello", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Write phase 2: append reads "hello" from main file, writes "hello world" to sorted_file.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.append(std.testing.io, "key1", "world", " ").isOk());
        // Upstream merges without a reducer keep every record of a key and
        // Get returns the oldest; the port keeps the last one. ReduceToLast
        // leaves only the new value in both, as upstream documents for
        // replacing values.
        try std.testing.expect(db.synchronizeAdvanced(std.testing.io, false, reduceToLast).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Read phase: verify concatenated value (upstream C++: "hello world";
    // scratch/tq-skip/oracle_crud2.cc).
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try std.testing.expect(db.get(std.testing.io, "key1", &buf).isOk());
        try std.testing.expectEqualStrings("hello world", buf.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.append creates new record when missing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/append_new.skm", .{tmp_path});
    defer alloc.free(file_path);

    // Write phase: append to a key that doesn't exist yet.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.append(std.testing.io, "newkey", "first", "-").isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Read phase: verify the record was created.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try std.testing.expect(db.get(std.testing.io, "newkey", &buf).isOk());
        try std.testing.expectEqualStrings("first", buf.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.processFirst invokes processor on first record" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/pf.skm", .{tmp_path});
    defer alloc.free(file_path);

    // Write phase: insert records in sorted order so first = "aaa".
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "val_a", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "val_b", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "val_c", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Process phase: reopen and invoke processFirst.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var visited_key: [32]u8 = undefined;
        var visited_key_len: usize = 0;
        var call_count: i32 = 0;

        const Proc = struct {
            key_buf: *[32]u8,
            key_len: *usize,
            count: *i32,

            pub fn processFull(self: @This(), key: []const u8, _val: []const u8) RecordAction {
                _ = _val;
                self.count.* += 1;
                const n = @min(key.len, 32);
                @memcpy(self.key_buf[0..n], key[0..n]);
                self.key_len.* = n;
                return .noop;
            }
            pub fn processEmpty(self: @This(), _key: []const u8) RecordAction {
                _ = self;
                _ = _key;
                return .noop;
            }
        };

        var proc: Proc = .{ .key_buf = &visited_key, .key_len = &visited_key_len, .count = &call_count };
        const st = db.processFirst(std.testing.io, Proc, &proc, false);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqual(@as(i32, 1), call_count);
        // insert_in_order=true + sorted insertion → first record = "aaa"
        try std.testing.expectEqualStrings("aaa", visited_key[0..visited_key_len]);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.processEach visits all records" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/pe.skm", .{tmp_path});
    defer alloc.free(file_path);

    // Write phase.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "k1", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "k2", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "k3", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Process phase. Upstream C++ ProcessEach, read-only and writable alike:
    // ProcessEmpty, ProcessFull for k1, k2, k3 in order, ProcessEmpty
    // (tkrzw_dbm_skip.cc:577-604; scratch/tq-skip/oracle_crud.cc). The key
    // of the two ProcessEmpty calls is upstream's NOOP marker, not checked.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        for ([_]bool{ false, true }) |writable| {
            var proc: TestEventProc = .{};
            defer proc.events.deinit(alloc);
            const st = db.processEach(std.testing.io, TestEventProc, &proc, writable);
            try std.testing.expect(st.isOk());
            try std.testing.expectEqualStrings("E;F k1=v1;F k2=v2;F k3=v3;E;", proc.events.items);
        }

        _ = db.close(std.testing.io);
    }
}

/// Test helper: a processor that records its calls as "F key=value;" and
/// "E;" (ProcessEmpty), or "E key;" when `empty_keys` is set.
const TestEventProc = struct {
    events: std.ArrayList(u8) = .empty,
    empty_keys: bool = false,

    pub fn processFull(self: *TestEventProc, key: []const u8, value: []const u8) RecordAction {
        self.events.print(std.testing.allocator, "F {s}={s};", .{ key, value }) catch @panic("OOM");
        return .noop;
    }
    pub fn processEmpty(self: *TestEventProc, key: []const u8) RecordAction {
        if (self.empty_keys) {
            self.events.print(std.testing.allocator, "E {s};", .{key}) catch @panic("OOM");
        } else {
            self.events.appendSlice(std.testing.allocator, "E;") catch @panic("OOM");
        }
        return .noop;
    }
};

test "SkipDBM.processMulti processes multiple keys" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/pm.skm", .{tmp_path});
    defer alloc.free(file_path);

    // Write phase.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "x1", "val1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "x2", "val2", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Process phase: each key goes to its own processor. Upstream C++
    // ProcessMulti on the same pairs: x1 -> ProcessFull x1=val1, missing ->
    // ProcessEmpty missing, x2 -> ProcessFull x2=val2, status SUCCESS
    // (scratch/tq-skip/oracle_crud.cc).
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var procs = [_]TestEventProc{ .{ .empty_keys = true }, .{ .empty_keys = true }, .{ .empty_keys = true } };
        defer for (&procs) |*p| p.events.deinit(alloc);
        const keys = [_][]const u8{ "x1", "missing", "x2" };
        const proc_ptrs = [_]*TestEventProc{ &procs[0], &procs[1], &procs[2] };
        const st = db.processMulti(std.testing.io, TestEventProc, &keys, &proc_ptrs, false);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqualStrings("F x1=val1;", procs[0].events.items);
        try std.testing.expectEqualStrings("E missing;", procs[1].events.items);
        try std.testing.expectEqualStrings("F x2=val2;", procs[2].events.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.get: null value buffer returns SUCCESS on found key" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        _ = db.set(std.testing.io, "exists", "hello", true, null);
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        // null value = existence check only
        const present = db.get(std.testing.io, "exists", null);
        try std.testing.expect(present.isOk());

        const absent = db.get(std.testing.io, "missing", null);
        try std.testing.expect(absent.code == .NOT_FOUND_ERROR);

        _ = db.close(std.testing.io);
    }
}

// ---------------------------------------------------------------------------
// Tests: compareExchange, increment, popFirst, pushLast
// ---------------------------------------------------------------------------

test "SkipDBM.compareExchange: match and exchange" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        try std.testing.expect(db.set(std.testing.io, "key", "foo", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var actual_buf: std.ArrayList(u8) = .empty;
        defer actual_buf.deinit(alloc);
        var found: bool = false;

        const st = db.compareExchange(std.testing.io, "key", .{ .exact = "foo" }, .{ .set = "bar" }, &actual_buf, &found);
        try std.testing.expect(st.isOk());
        try std.testing.expect(found == true);
        try std.testing.expectEqualStrings("foo", actual_buf.items);
        // Upstream merges without a reducer keep every record of a key and
        // Get returns the oldest; the port keeps the last one. ReduceToLast
        // leaves only the new value in both, as upstream documents for
        // replacing values.
        try std.testing.expect(db.synchronizeAdvanced(std.testing.io, false, reduceToLast).isOk());

        _ = db.close(std.testing.io);
    }

    {
        // Upstream C++: "bar" (scratch/tq-skip/oracle_crud2.cc).
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        const st = db.get(std.testing.io, "key", &val_buf);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqualStrings("bar", val_buf.items);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.compareExchange: mismatch returns INFEASIBLE_ERROR" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        try std.testing.expect(db.set(std.testing.io, "key", "old", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var actual_buf: std.ArrayList(u8) = .empty;
        defer actual_buf.deinit(alloc);
        var found: bool = false;

        const st = db.compareExchange(std.testing.io, "key", .{ .exact = "wrong" }, .{ .set = "new" }, &actual_buf, &found);
        try std.testing.expectEqual(Code.INFEASIBLE_ERROR, st.code);
        try std.testing.expect(found == true);
        try std.testing.expectEqualStrings("old", actual_buf.items);

        _ = db.close(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        const st = db.get(std.testing.io, "key", &val_buf);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqualStrings("old", val_buf.items);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.compareExchange: absent creates record" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        var found: bool = false;
        const st = db.compareExchange(std.testing.io, "newkey", .absent, .{ .set = "v" }, null, &found);
        try std.testing.expect(st.isOk());
        try std.testing.expect(found == false);
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        const st = db.get(std.testing.io, "newkey", &val_buf);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqualStrings("v", val_buf.items);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.compareExchange: absent noop on missing key" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        var found: bool = false;
        const st = db.compareExchange(std.testing.io, "missing", .absent, .noop, null, &found);
        try std.testing.expect(st.isOk());
        try std.testing.expect(found == false);
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        const st = db.get(std.testing.io, "missing", null);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, st.code);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.compareExchange: any probe reads without writing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        try std.testing.expect(db.set(std.testing.io, "key", "val", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var actual_buf: std.ArrayList(u8) = .empty;
        defer actual_buf.deinit(alloc);
        var found: bool = false;

        const st = db.compareExchange(std.testing.io, "key", .any, .noop, &actual_buf, &found);
        try std.testing.expect(st.isOk());
        try std.testing.expect(found == true);
        try std.testing.expectEqualStrings("val", actual_buf.items);

        _ = db.close(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        const st = db.get(std.testing.io, "key", &val_buf);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqualStrings("val", val_buf.items);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.compareExchange: desired remove deletes record" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        try std.testing.expect(db.set(std.testing.io, "key", "foo", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        const st = db.compareExchange(std.testing.io, "key", .{ .exact = "foo" }, .remove, null, null);
        try std.testing.expect(st.isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        const st = db.get(std.testing.io, "key", null);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, st.code);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.compareExchange: absent fails when key exists" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        try std.testing.expect(db.set(std.testing.io, "key", "x", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var actual_buf: std.ArrayList(u8) = .empty;
        defer actual_buf.deinit(alloc);
        var found: bool = false;

        const st = db.compareExchange(std.testing.io, "key", .absent, .{ .set = "y" }, &actual_buf, &found);
        try std.testing.expectEqual(Code.INFEASIBLE_ERROR, st.code);
        try std.testing.expect(found == true);
        try std.testing.expectEqualStrings("x", actual_buf.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.increment: fresh key uses initial+delta" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        var current: i64 = 0;
        const st = db.increment(std.testing.io, "counter", 3, &current, 10);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqual(@as(i64, 13), current);
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        const st = db.get(std.testing.io, "counter", &val_buf);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqual(@as(usize, 8), val_buf.items.len);
        const decoded = @as(i64, @bitCast(str_util.strToIntBigEndian(val_buf.items)));
        try std.testing.expectEqual(@as(i64, 13), decoded);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.increment: existing key adds delta" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        var buf: [8]u8 = undefined;
        const enc = str_util.intToStrBigEndian(@as(u64, @bitCast(@as(i64, 10))), 8, &buf);
        try std.testing.expect(db.set(std.testing.io, "counter", enc, true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var current: i64 = 0;
        const st = db.increment(std.testing.io, "counter", 5, &current, 0);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqual(@as(i64, 15), current);
        // Upstream merges without a reducer keep every record of a key and
        // Get returns the oldest; the port keeps the last one. ReduceToLast
        // leaves only the new value in both, as upstream documents for
        // replacing values.
        try std.testing.expect(db.synchronizeAdvanced(std.testing.io, false, reduceToLast).isOk());

        _ = db.close(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        const st = db.get(std.testing.io, "counter", &val_buf);
        try std.testing.expect(st.isOk());
        // Upstream C++: 00 00 00 00 00 00 00 0f (scratch/tq-skip/oracle_crud2.cc).
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 15 }, val_buf.items);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.increment: INT64MIN probe reads without writing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        var buf: [8]u8 = undefined;
        const enc = str_util.intToStrBigEndian(@as(u64, @bitCast(@as(i64, 7))), 8, &buf);
        try std.testing.expect(db.set(std.testing.io, "counter", enc, true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var current: i64 = 0;
        const st = db.increment(std.testing.io, "counter", lib_common.INT64MIN, &current, 0);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqual(@as(i64, 7), current);

        _ = db.close(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        const st = db.get(std.testing.io, "counter", &val_buf);
        try std.testing.expect(st.isOk());
        const decoded = @as(i64, @bitCast(str_util.strToIntBigEndian(val_buf.items)));
        try std.testing.expectEqual(@as(i64, 7), decoded);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.increment: INT64MIN probe on missing key returns initial" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        var current: i64 = 0;
        const st = db.increment(std.testing.io, "missing", lib_common.INT64MIN, &current, 42);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqual(@as(i64, 42), current);
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        const st = db.get(std.testing.io, "missing", null);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, st.code);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.popFirst: returns and removes first record" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        try std.testing.expect(db.set(std.testing.io, "a", "val_a", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "b", "val_b", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "c", "val_c", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(alloc);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);

        const st = db.popFirst(std.testing.io, &key_buf, &val_buf);
        try std.testing.expect(st.isOk());
        // After opening existing DB, first should be lexicographically first
        try std.testing.expectEqualStrings("a", key_buf.items);
        try std.testing.expectEqualStrings("val_a", val_buf.items);

        _ = db.close(std.testing.io);
    }

    // Without a value buffer only the key is returned.
    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(alloc);
        try std.testing.expect(db.popFirst(std.testing.io, &key_buf, null).isOk());
        try std.testing.expectEqualStrings("b", key_buf.items);
        _ = db.close(std.testing.io);
    }

    // Upstream C++ on these steps pops a=val_a, then b; a and b are then
    // NOT_FOUND and c is "val_c" (scratch/tq-skip/oracle_crud2.cc).
    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(std.testing.io, "a", null).code);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(std.testing.io, "b", null).code);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        try std.testing.expect(db.get(std.testing.io, "c", &val_buf).isOk());
        try std.testing.expectEqualStrings("val_c", val_buf.items);
        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.popFirst: empty returns NOT_FOUND_ERROR" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        const st = db.popFirst(std.testing.io, null, null);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, st.code);
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }
}

test "SkipDBM.pushLast: two pushes generate different keys" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    var key1_data: [8]u8 = undefined;
    var key2_data: [8]u8 = undefined;

    {
        var db = try openSkipDB(alloc, full_path);
        var key1: std.ArrayList(u8) = .empty;
        defer key1.deinit(alloc);
        var key2: std.ArrayList(u8) = .empty;
        defer key2.deinit(alloc);

        const st1 = db.pushLast(std.testing.io, "a", 1000.0, &key1);
        const st2 = db.pushLast(std.testing.io, "b", 2000.0, &key2);

        try std.testing.expect(st1.isOk());
        try std.testing.expect(st2.isOk());
        // Upstream C++ PushLast at 1000.0 and 2000.0 s gives these keys
        // (scratch/tq-skip/oracle_crud2.cc).
        try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x17, 0x48, 0x76, 0xe8, 0x00 }, key1.items);
        try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x2e, 0x90, 0xed, 0xd0, 0x00 }, key2.items);

        @memcpy(key1_data[0..8], key1.items[0..8]);
        @memcpy(key2_data[0..8], key2.items[0..8]);

        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var val1: std.ArrayList(u8) = .empty;
        defer val1.deinit(alloc);
        var val2: std.ArrayList(u8) = .empty;
        defer val2.deinit(alloc);

        const st1 = db.get(std.testing.io, &key1_data, &val1);
        const st2 = db.get(std.testing.io, &key2_data, &val2);

        try std.testing.expect(st1.isOk());
        try std.testing.expect(st2.isOk());
        try std.testing.expectEqualStrings("a", val1.items);
        try std.testing.expectEqualStrings("b", val2.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.pushLast: pop-after-push round-trips value" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(path);
    const full_path = try std.fmt.allocPrint(alloc, "{s}/test.skip", .{path});
    defer alloc.free(full_path);

    {
        var db = try openSkipDB(alloc, full_path);
        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(alloc);

        const st = db.pushLast(std.testing.io, "round-trip", -1, &key_buf);
        try std.testing.expect(st.isOk());

        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, full_path);
        defer db.deinit(std.testing.io);

        var key_buf: std.ArrayList(u8) = .empty;
        defer key_buf.deinit(alloc);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);

        const st = db.popFirst(std.testing.io, &key_buf, &val_buf);
        try std.testing.expect(st.isOk());
        try std.testing.expectEqualStrings("round-trip", val_buf.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM: the default write mode runs updates and removals through the sorter" {
    // The other CRUD tests open with insert_in_order; here the default mode
    // queues every update in the record sorter. Upstream C++ on the same
    // sessions (scratch/tq-skip/oracle_crud2.cc, "default write mode"):
    // 1) compareExchange absent -> v1, increment ctr +5 from 10 gives 15,
    //    append "x", pushLast "hello" at 1000.0 s gives key
    //    000000174876e800; 2) compareExchange v1 -> v2 finds v1, increment +2
    //    gives 17, append "y"; 3) compareExchange rm "gone" -> remove. The
    //    file then holds exactly 000000174876e800=hello, ap=x,y,
    //    ctr=00..11, cx=v2, and rm is NOT_FOUND. Session 2 ends with
    //    ReduceToLast (without it upstream keeps every record of a key, the
    //    port only the last).
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/default-mode.tks", .{tmp_path});
    defer alloc.free(path);
    const Db = struct {
        fn open(p: []const u8, writable: bool, truncate: bool) !SkipDBM {
            const sf = try file_mod.StdFile.create(std.testing.allocator);
            var db = try SkipDBM.init(sf.asFile(), std.testing.allocator, .{});
            errdefer db.deinit(std.testing.io);
            try std.testing.expect(db.openAdvanced(std.testing.io, p, writable, .{ .truncate = truncate }, .{}).isOk());
            return db;
        }
    };
    var current: i64 = 0;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    var found = false;
    {
        var db = try Db.open(path, true, true);
        defer db.deinit(io);
        try std.testing.expect(db.compareExchange(io, "cx", .absent, .{ .set = "v1" }, null, null).isOk());
        try std.testing.expect(db.increment(io, "ctr", 5, &current, 10).isOk());
        try std.testing.expectEqual(@as(i64, 15), current);
        try std.testing.expect(db.append(io, "ap", "x", ",").isOk());
        try std.testing.expect(db.pushLast(io, "hello", 1000.0, &buf).isOk());
        try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x17, 0x48, 0x76, 0xe8, 0x00 }, buf.items);
        try std.testing.expect(db.set(io, "rm", "gone", true, null).isOk());
        try std.testing.expect(db.close(io).isOk());
    }
    {
        var db = try Db.open(path, true, false);
        defer db.deinit(io);
        try std.testing.expect(db.compareExchange(io, "cx", .{ .exact = "v1" }, .{ .set = "v2" }, &buf, &found).isOk());
        try std.testing.expect(found);
        try std.testing.expectEqualStrings("v1", buf.items);
        try std.testing.expect(db.increment(io, "ctr", 2, &current, 0).isOk());
        try std.testing.expectEqual(@as(i64, 17), current);
        try std.testing.expect(db.append(io, "ap", "y", ",").isOk());
        try std.testing.expect(db.synchronizeAdvanced(io, false, reduceToLast).isOk());
        try std.testing.expect(db.close(io).isOk());
    }
    {
        var db = try Db.open(path, true, false);
        defer db.deinit(io);
        try std.testing.expect(db.compareExchange(io, "rm", .{ .exact = "gone" }, .remove, null, null).isOk());
        try std.testing.expect(db.close(io).isOk());
    }
    var db = try Db.open(path, false, false);
    defer db.deinit(io);
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(alloc);
    var iter = try db.iterate(alloc, io);
    defer iter.deinit(io);
    while (try iter.next(io)) |entry| {
        try seen.print(alloc, "{x}={x};", .{ entry.key, entry.value });
        if (seen.items.len > 256) break;
    }
    try std.testing.expectEqualStrings(
        "000000174876e800=68656c6c6f;6170=782c79;637472=0000000000000011;6378=7632;",
        seen.items,
    );
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "rm", null).code);
    try std.testing.expectEqual(@as(i64, 4), db.countSimple());
    try std.testing.expect(db.close(io).isOk());
}

// ---------------------------------------------------------------------------
// SkipDBM lifecycle, CRUD, iterator, and UpdateLogger tests
// ---------------------------------------------------------------------------

test "SkipDBM: open/close lifecycle and isOpen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/lifecycle.tks", .{dir_path});
    defer alloc.free(file_path);

    const sf = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{});
    defer db.deinit(std.testing.io);

    try std.testing.expect(!db.isOpen());
    try std.testing.expect(db.open(std.testing.io, file_path, true, .{}).isOk());
    try std.testing.expect(db.isOpen());
    try std.testing.expect(db.close(std.testing.io).isOk());
    try std.testing.expect(!db.isOpen());
}

test "SkipDBM: set, get, remove, countSimple" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/crud.tks", .{dir_path});
    defer alloc.free(file_path);

    // SkipDBM is append-only / log-structured. Writes go to sorted_file and are
    // flushed to the main file only on close(). get() reads from the main file, so
    // values are visible only after a close+reopen cycle. remove() appends a tombstone;
    // countSimple reflects in-memory record count during the open session.
    // Upstream C++ on these steps: count 2 and "missing" NOT_FOUND in the
    // first session; alpha "one" and beta "two" after reopening, remove alpha
    // SUCCESS; after reopening alpha and "missing" NOT_FOUND, beta "two",
    // count 1 (scratch/tq-skip/oracle_crud2.cc). The removal has a session
    // of its own: insert_in_order needs the keys in order, and upstream
    // applies no removal in the first cycle of an insert_in_order file.

    // Write phase: insert two records and verify in-memory count.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "alpha", "one", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "beta", "two", true, null).isOk());
        try std.testing.expectEqual(@as(i64, 2), db.countSimple());
        // missing key is not found even before the merge.
        try std.testing.expect(db.get(std.testing.io, "missing", null).code == .NOT_FOUND_ERROR);
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);

    // Read and remove phase.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);
        try std.testing.expect(db.get(std.testing.io, "alpha", &val).isOk());
        try std.testing.expectEqualStrings("one", val.items);
        try std.testing.expect(db.get(std.testing.io, "beta", &val).isOk());
        try std.testing.expectEqualStrings("two", val.items);
        try std.testing.expect(db.remove(std.testing.io, "alpha", null).isOk());
        try std.testing.expect(db.close(std.testing.io).isOk());
    }

    // Read phase: reopen after close to verify the merge result.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(std.testing.io, "alpha", null).code);
        try std.testing.expect(db.get(std.testing.io, "beta", &val).isOk());
        try std.testing.expectEqualStrings("two", val.items);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(std.testing.io, "missing", null).code);
        try std.testing.expectEqual(@as(i64, 1), db.countSimple());

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM: iterator forward traversal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/iter.tks", .{dir_path});
    defer alloc.free(file_path);

    // Write phase: insert three records in lexicographic order, then close to flush.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Read phase: reopen and iterate.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var iter = try db.makeCursor(std.testing.io);
        defer iter.deinit(std.testing.io);
        try std.testing.expect(iter.first(std.testing.io).isOk());

        // Upstream C++ First/Get/Next: aaa=v1, bbb=v2, ccc=v3, then
        // NOT_FOUND_ERROR (scratch/tq-skip/oracle_crud2.cc).
        var seen: std.ArrayList(u8) = .empty;
        defer seen.deinit(alloc);
        var key: std.ArrayList(u8) = .empty;
        defer key.deinit(alloc);
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(alloc);
        for (0..4) |_| {
            const st = iter.get(std.testing.io, &key, &value);
            if (st.code == .NOT_FOUND_ERROR) break;
            try std.testing.expect(st.isOk());
            try seen.print(alloc, "{s}={s};", .{ key.items, value.items });
            _ = iter.next(std.testing.io);
        }
        try std.testing.expectEqualStrings("aaa=v1;bbb=v2;ccc=v3;", seen.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM: Zig-style Iterator iterate()" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/iter_zig.tks", .{dir_path});
    defer alloc.free(file_path);

    // Write phase: insert records and flush.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Read phase: use Zig-style iterator.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var iter = try db.iterate(alloc, std.testing.io);
        defer iter.deinit(std.testing.io);

        // Upstream C++ from First: aaa=v1, bbb=v2, ccc=v3.
        var seen: std.ArrayList(u8) = .empty;
        defer seen.deinit(alloc);
        while (try iter.next(std.testing.io)) |entry| {
            try seen.print(alloc, "{s}={s};", .{ entry.key, entry.value });
            if (seen.items.len > 64) break;
        }
        try std.testing.expectEqualStrings("aaa=v1;bbb=v2;ccc=v3;", seen.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM: Zig-style Iterator iterateFrom starts at the key" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/iter_from.tks", .{dir_path});
    defer alloc.free(file_path);

    // Write phase: insert records and flush.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Read phase: iterateFrom "bbb". Upstream C++ Jump("bbb") then Get/Next:
    // bbb=v2, ccc=v3, end (scratch/tq-skip/oracle_crud2.cc).
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var iter = try db.iterateFrom(alloc, std.testing.io, "bbb");
        defer iter.deinit(std.testing.io);

        var seen: std.ArrayList(u8) = .empty;
        defer seen.deinit(alloc);
        while (try iter.next(std.testing.io)) |entry| {
            try seen.print(alloc, "{s}={s};", .{ entry.key, entry.value });
            if (seen.items.len > 64) break;
        }
        try std.testing.expectEqualStrings("bbb=v2;ccc=v3;", seen.items);

        _ = db.close(std.testing.io);
    }
}

// Mock UpdateLogger shared by SkipDBM logger tests.
// Note: SkipDBM.setUpdateLogger and getUpdateLogger are no-op stubs that do
// not wire through to impl.update_logger, while upstream wires them
// (tkrzw_dbm_skip.cc:950-958); see #16. Tests set impl.update_logger
// directly so that the internal writeSet/writeRemove/writeClear call sites
// are exercised.
const SkipMockLoggerCtx = struct {
    writeSet_count: i32 = 0,
    writeRemove_count: i32 = 0,
    writeClear_count: i32 = 0,
};

fn skipMockWriteSet(ctx: *anyopaque, _: []const u8, _: []const u8) Status {
    const mock: *SkipMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.writeSet_count += 1;
    return Status.init(.SUCCESS);
}

fn skipMockWriteRemove(ctx: *anyopaque, _: []const u8) Status {
    const mock: *SkipMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.writeRemove_count += 1;
    return Status.init(.SUCCESS);
}

fn skipMockWriteClear(ctx: *anyopaque) Status {
    const mock: *SkipMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.writeClear_count += 1;
    return Status.init(.SUCCESS);
}

test "SkipDBM: UpdateLogger integration" {
    // Upstream C++ with a counting logger set through SetUpdateLogger
    // (scratch/tq-skip/oracle_crud.cc), as writeSet/writeRemove/writeClear
    // counts: after set 1/0/0, after append 2/0/0, after remove 2/1/0, close
    // SUCCESS; reopened with a fresh logger, set then clear give 1/0/1,
    // close SUCCESS, and the file reopens with no record.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/logger.tks", .{dir_path});
    defer alloc.free(file_path);

    const Counts = struct {
        fn of(c: SkipMockLoggerCtx) [3]i32 {
            return .{ c.writeSet_count, c.writeRemove_count, c.writeClear_count };
        }
    };

    // Phase 1: one writeSet per set or append, one writeRemove per remove.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var mock_ctx: SkipMockLoggerCtx = .{};
        var mock_logger: UpdateLogger = .{
            .ctx = @ptrCast(@alignCast(&mock_ctx)),
            .vtable = &.{
                .writeSet = skipMockWriteSet,
                .writeRemove = skipMockWriteRemove,
                .writeClear = skipMockWriteClear,
            },
        };
        try std.testing.expect(db.getUpdateLogger() == null);
        db.setUpdateLogger(&mock_logger);
        try std.testing.expect(db.getUpdateLogger() == &mock_logger);

        try std.testing.expect(db.set(std.testing.io, "key1", "val1", true, null).isOk());
        try std.testing.expectEqual([3]i32{ 1, 0, 0 }, Counts.of(mock_ctx));
        try std.testing.expect(db.append(std.testing.io, "key1", "x", ",").isOk());
        try std.testing.expectEqual([3]i32{ 2, 0, 0 }, Counts.of(mock_ctx));
        try std.testing.expect(db.remove(std.testing.io, "key1", null).isOk());
        try std.testing.expectEqual([3]i32{ 2, 1, 0 }, Counts.of(mock_ctx));

        try std.testing.expect(db.close(std.testing.io).isOk());
    }

    // Phase 2: writeClear, on the same file reopened.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var mock_ctx: SkipMockLoggerCtx = .{};
        var mock_logger: UpdateLogger = .{
            .ctx = @ptrCast(@alignCast(&mock_ctx)),
            .vtable = &.{
                .writeSet = skipMockWriteSet,
                .writeRemove = skipMockWriteRemove,
                .writeClear = skipMockWriteClear,
            },
        };
        db.impl.update_logger = &mock_logger;

        try std.testing.expect(db.set(std.testing.io, "key2", "val2", true, null).isOk());
        try std.testing.expect(db.clear(std.testing.io).isOk());
        try std.testing.expectEqual([3]i32{ 1, 0, 1 }, Counts.of(mock_ctx));
        try std.testing.expect(db.close(std.testing.io).isOk());
    }
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);
        try std.testing.expectEqual(@as(i64, 0), db.countSimple());
        try std.testing.expect(db.close(std.testing.io).isOk());
    }
}

test "SkipDBM.*Multi: bulk set/get/remove/append" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/multi.tks", .{tmp_path});
    defer alloc.free(file_path);

    const pairs = [_][2][]const u8{
        .{ "key1", "val1" },
        .{ "key2", "val2" },
        .{ "key3", "val3" },
    };

    // Write phase: setMulti then close to flush to main file.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.setMulti(std.testing.io, &pairs, true).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Read phase: getMulti — two found, one missing.
    {
        var db = try openSkipDB(alloc, file_path);

        var records = std.StringHashMap([]u8).init(alloc);
        defer {
            var it = records.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                alloc.free(e.value_ptr.*);
            }
            records.deinit();
        }
        // Upstream C++: NOT_FOUND_ERROR with key1=val1 and key2=val2
        // (scratch/tq-skip/oracle_crud2.cc).
        const get_st = db.getMulti(std.testing.io, &.{ "key1", "key2", "missing" }, &records);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, get_st.code);
        try std.testing.expectEqual(@as(usize, 2), records.count());
        try std.testing.expectEqualStrings("val1", records.get("key1").?);
        try std.testing.expectEqualStrings("val2", records.get("key2").?);

        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Remove phase: removeMulti then close to flush tombstones.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.removeMulti(std.testing.io, &.{ "key1", "key2" }).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Append phase: the removed keys are gone (upstream C++: key1 and key2
    // NOT_FOUND, key3 "val3"), then appendMulti and close to flush.
    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(std.testing.io, "key1", null).code);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(std.testing.io, "key2", null).code);
        var key3: std.ArrayList(u8) = .empty;
        defer key3.deinit(alloc);
        try std.testing.expect(db.get(std.testing.io, "key3", &key3).isOk());
        try std.testing.expectEqualStrings("val3", key3.items);
        const app = [_][2][]const u8{.{ "key3", "_appended" }};
        try std.testing.expect(db.appendMulti(std.testing.io, &app, "").isOk());
        // Upstream merges without a reducer keep every record of a key and
        // Get returns the oldest; the port keeps the last one. ReduceToLast
        // leaves only the new value in both, as upstream documents for
        // replacing values.
        try std.testing.expect(db.synchronizeAdvanced(std.testing.io, false, reduceToLast).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    // Verify phase: reopen and read back key3.
    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(alloc);
        // Upstream C++: key3 "val3_appended" is the only record.
        try std.testing.expect(db.get(std.testing.io, "key3", &val_buf).isOk());
        try std.testing.expectEqualStrings("val3_appended", val_buf.items);
        try std.testing.expectEqual(@as(i64, 1), db.countSimple());

        _ = db.close(std.testing.io);
    }
}

// --------------------------------------------------------------------------
// Cursor navigation tests (file-backed) — exercise io threading through
// SkipRecord.search / readMetadataKey / readBody on real file I/O.
// --------------------------------------------------------------------------

test "SkipDBM.Cursor: jump to specific key" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/cur_jump.tks", .{dir_path});
    defer alloc.free(file_path);

    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var cur = try db.makeCursor(std.testing.io);
        defer cur.deinit(std.testing.io);

        try std.testing.expect(cur.jump(std.testing.io, "bbb").isOk());

        var key: std.ArrayList(u8) = .empty;
        defer key.deinit(alloc);
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(alloc);
        try std.testing.expect(cur.get(std.testing.io, &key, &value).isOk());
        try std.testing.expectEqualStrings("bbb", key.items);
        try std.testing.expectEqualStrings("v2", value.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.Cursor: jumpLower inclusive and exclusive" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/cur_jl.tks", .{dir_path});
    defer alloc.free(file_path);

    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        // inclusive=true on existing key returns that key
        var cur = try db.makeCursor(std.testing.io);
        defer cur.deinit(std.testing.io);
        try std.testing.expect(cur.jumpLower(std.testing.io, "bbb", true).isOk());
        var key: std.ArrayList(u8) = .empty;
        defer key.deinit(alloc);
        try std.testing.expect(cur.get(std.testing.io, &key, null).isOk());
        try std.testing.expectEqualStrings("bbb", key.items);

        // inclusive=false on existing key returns the previous key
        var cur2 = try db.makeCursor(std.testing.io);
        defer cur2.deinit(std.testing.io);
        try std.testing.expect(cur2.jumpLower(std.testing.io, "bbb", false).isOk());
        var key2: std.ArrayList(u8) = .empty;
        defer key2.deinit(alloc);
        try std.testing.expect(cur2.get(std.testing.io, &key2, null).isOk());
        try std.testing.expectEqualStrings("aaa", key2.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.Cursor: jumpUpper inclusive and exclusive" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/cur_ju.tks", .{dir_path});
    defer alloc.free(file_path);

    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        // inclusive=true on existing key returns that key
        var cur = try db.makeCursor(std.testing.io);
        defer cur.deinit(std.testing.io);
        try std.testing.expect(cur.jumpUpper(std.testing.io, "bbb", true).isOk());
        var key: std.ArrayList(u8) = .empty;
        defer key.deinit(alloc);
        try std.testing.expect(cur.get(std.testing.io, &key, null).isOk());
        try std.testing.expectEqualStrings("bbb", key.items);

        // inclusive=false on existing key returns the next key
        var cur2 = try db.makeCursor(std.testing.io);
        defer cur2.deinit(std.testing.io);
        try std.testing.expect(cur2.jumpUpper(std.testing.io, "bbb", false).isOk());
        var key2: std.ArrayList(u8) = .empty;
        defer key2.deinit(alloc);
        try std.testing.expect(cur2.get(std.testing.io, &key2, null).isOk());
        try std.testing.expectEqualStrings("ccc", key2.items);

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM.Cursor: previous traversal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/cur_prev.tks", .{dir_path});
    defer alloc.free(file_path);

    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(std.testing.io, "aaa", "v1", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "bbb", "v2", true, null).isOk());
        try std.testing.expect(db.set(std.testing.io, "ccc", "v3", true, null).isOk());
        _ = db.close(std.testing.io);
        db.deinit(std.testing.io);
    }

    {
        var db = try openSkipDB(alloc, file_path);
        defer db.deinit(std.testing.io);

        var cur = try db.makeCursor(std.testing.io);
        defer cur.deinit(std.testing.io);

        try std.testing.expect(cur.last(std.testing.io).isOk());

        const expected = [_][]const u8{ "ccc", "bbb", "aaa" };
        for (expected) |expect_key| {
            var key: std.ArrayList(u8) = .empty;
            defer key.deinit(alloc);
            try std.testing.expect(cur.get(std.testing.io, &key, null).isOk());
            try std.testing.expectEqualStrings(expect_key, key.items);
            _ = cur.previous(std.testing.io);
        }

        _ = db.close(std.testing.io);
    }
}

test "SkipDBM: rebuild prepares the next write cycle under the database lock" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/rebuild-lock.tks", .{tmp_path});
    defer alloc.free(path);

    var db = try openSkipDB(alloc, path);
    defer db.deinit(io);
    _ = db.set(io, "one", "1", true, null);
    _ = db.set(io, "two", "2", true, null);
    // No pending updates, so the rebuild prepares storage only once, after
    // the merge, as upstream Rebuild calls PrepareStorage once
    // (tkrzw_dbm_skip.cc:843). The port also prepares after merging pending
    // updates first, which upstream does not.
    try std.testing.expect(db.synchronize(io, false).isOk());

    const Probe = struct {
        var calls: usize = 0;
        var unlocked: usize = 0;
        fn check(impl: *SkipDBMImpl) void {
            calls += 1;
            // Succeeds only if nobody holds the database lock.
            if (impl.mutex.tryLock(std.testing.io)) {
                unlocked += 1;
                impl.mutex.unlock(std.testing.io);
            }
        }
    };
    Probe.calls = 0;
    Probe.unlocked = 0;
    prepare_storage_hook = &Probe.check;
    defer prepare_storage_hook = null;
    try std.testing.expect(db.rebuild(io).isOk());
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expectEqual(@as(usize, 0), Probe.unlocked);
    try std.testing.expect(db.close(io).isOk());
}

test "SkipDBM: Cursor.process holds the database lock while the processor runs" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    const file_path = try std.fmt.allocPrint(alloc, "{s}/cursor-lock.tks", .{dir_path});
    defer alloc.free(file_path);

    {
        var db = try openSkipDB(alloc, file_path);
        try std.testing.expect(db.set(io, "k", "v", true, null).isOk());
        try std.testing.expect(db.synchronize(io, false).isOk());
        var cur = try db.makeCursor(io);
        try std.testing.expect(cur.jump(io, "k").isOk());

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
            try std.testing.expect(cur.process(io, Probe, &probe, writable).isOk());
            try std.testing.expect(!probe.found_free);
        }
        cur.deinit(io);
        _ = db.close(io);
        db.deinit(io);
    }
}

// ---------------------------------------------------------------------------
// Red tests for defects found in review that predate fix/tree-cxx-parity.
// Expected values were checked against upstream C++ Tkrzw 1.0.34 running the
// same scenario.
// ---------------------------------------------------------------------------

test "SkipDBM: rebuild on a read-only database is refused" {
    // C++ SkipDBMImpl::Rebuild (tkrzw_dbm_skip.cc:719) returns
    // PRECONDITION_ERROR "not writable database" before touching the file.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/ro-rebuild.tks", .{tmp_path});
    defer alloc.free(path);
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, path, true, .{}, .{}).isOk());
        try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
        try std.testing.expect(db.close(io).isOk());
    }
    const before = try tmp.dir.readFileAlloc(io, "ro-rebuild.tks", alloc, .unlimited);
    defer alloc.free(before);
    const files_before = try countDirEntries(tmp.dir, io);

    const sf = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, path, false, .{}, .{}).isOk());
    const st = db.rebuild(io);
    _ = db.close(io);
    const after = try tmp.dir.readFileAlloc(io, "ro-rebuild.tks", alloc, .unlimited);
    defer alloc.free(after);
    const files_after = try countDirEntries(tmp.dir, io);
    try std.testing.expectEqual(@as(@TypeOf(st.code), .PRECONDITION_ERROR), st.code);
    try std.testing.expectEqualSlices(u8, before, after);
    try std.testing.expectEqual(files_before, files_after);
}

fn countDirEntries(dir: std.Io.Dir, io: std.Io) !usize {
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

test "SkipDBM: rebuild with new tuning keeps every record" {
    // C++ RebuildAdvanced with these parameters keeps all 20 records, reads
    // every value back (0 wrong reads before and after, upstream C++), a
    // cursor jumping to k000005 then walks k000005..k000019 in order, and
    // the reopened file reports offset_width 5, step_unit 2, max_level 12
    // (scratch/tq-skip/oracle_skip.cc, mode "every"). The reads before the
    // rebuild fill the record cache, which C++ Rebuild replaces: reads and
    // the walk must find every record in the new file.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/rebuild-tuning.tks", .{tmp_path});
    defer alloc.free(path);
    const n = 20;
    const Check = struct {
        fn wrongReads(db: *SkipDBM, got: *std.ArrayList(u8)) !usize {
            var kb: [16]u8 = undefined;
            var vb: [32]u8 = undefined;
            var wrong: usize = 0;
            for (0..n) |i| {
                const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
                const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
                got.clearRetainingCapacity();
                if (!db.get(std.testing.io, k, got).isOk() or !std.mem.eql(u8, v, got.items)) wrong += 1;
            }
            return wrong;
        }
    };
    var got = std.ArrayList(u8).empty;
    defer got.deinit(alloc);

    const sf = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, .{}).isOk());
    var kb: [16]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
        const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
        try std.testing.expect(db.set(io, k, v, true, null).isOk());
    }
    try std.testing.expect(db.synchronize(io, false).isOk());
    const wrong_before = try Check.wrongReads(&db, &got);
    const rebuild_st = db.rebuildAdvanced(io, .{ .offset_width = 5, .step_unit = 2, .max_level = 12 }, false, false);
    const count_after = db.countSimple();
    const wrong_after = try Check.wrongReads(&db, &got);
    var walk: std.ArrayList(u8) = .empty;
    defer walk.deinit(alloc);
    {
        var cur = try db.makeCursor(io);
        defer cur.deinit(io);
        var key = std.ArrayList(u8).empty;
        defer key.deinit(alloc);
        var st = cur.jump(io, "k000005");
        while (st.isOk() and walk.items.len < 16 * n) : (st = cur.next(io)) {
            key.clearRetainingCapacity();
            if (!cur.get(io, &key, null).isOk()) break;
            try walk.print(alloc, "{s};", .{key.items});
        }
    }
    try std.testing.expect(db.close(io).isOk());

    const sf2 = try file_mod.StdFile.create(alloc);
    var re = try SkipDBM.init(sf2.asFile(), alloc, .{});
    defer re.deinit(io);
    try std.testing.expect(re.openAdvanced(io, path, false, .{}, .{}).isOk());
    const count_reopened = re.countSimple();
    const wrong_reopened = try Check.wrongReads(&re, &got);
    const tuning_reopened = [3]i64{ re.impl.offset_width, re.impl.step_unit, re.impl.max_level };
    _ = re.close(io);

    try std.testing.expectEqual(@as(usize, 0), wrong_before);
    try std.testing.expect(rebuild_st.isOk());
    std.testing.expectEqual(@as(i64, n), count_after) catch |err| {
        std.debug.print("after rebuild: count {d}, wrong reads {d}; reopened: count {d}, wrong reads {d}\n", .{ count_after, wrong_after, count_reopened, wrong_reopened });
        return err;
    };
    try std.testing.expectEqual(@as(usize, 0), wrong_after);
    var want_walk: std.ArrayList(u8) = .empty;
    defer want_walk.deinit(alloc);
    for (5..n) |i| try want_walk.print(alloc, "k{d:0>6};", .{i});
    try std.testing.expectEqualStrings(want_walk.items, walk.items);
    try std.testing.expectEqual(@as(i64, n), count_reopened);
    try std.testing.expectEqual(@as(usize, 0), wrong_reopened);
    // The rebuild applied the new tuning rather than keeping the old one.
    try std.testing.expectEqualSlices(i64, &.{ 5, 2, 12 }, &tuning_reopened);
}

test "SkipDBM: rebuild with new tuning keeps the records not yet merged" {
    // Records set since the last synchronize sit in the sorter, or, with
    // insert_in_order, in the sorted file, written in the old format. Upstream
    // C++ on this scenario (20 records, no synchronize, rebuild with
    // offset_width 5, step_unit 2, max_level 12): count 20 and every record
    // reads back, before and after reopening, in both modes
    // (scratch/tq-skip/oracle_skip.cc, mode "pending").
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const n = 20;
    var count_after: [2]i64 = .{ 0, 0 };
    var wrong_after: [2]usize = .{ 0, 0 };
    var count_reopened: [2]i64 = .{ 0, 0 };
    var wrong_reopened: [2]usize = .{ 0, 0 };
    var statuses: [2]@TypeOf(Status.init(.SUCCESS).code) = .{ .SUCCESS, .SUCCESS };
    inline for (.{ false, true }, 0..) |in_order, m| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
        defer alloc.free(tmp_path);
        const path = try std.fmt.allocPrint(alloc, "{s}/rebuild-pending.tks", .{tmp_path});
        defer alloc.free(path);
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        const Check = struct {
            fn wrongReads(db: *SkipDBM, buf: *std.ArrayList(u8)) !usize {
                var kb: [16]u8 = undefined;
                var vb: [32]u8 = undefined;
                var wrong: usize = 0;
                for (0..n) |i| {
                    const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
                    const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
                    buf.clearRetainingCapacity();
                    if (!db.get(std.testing.io, k, buf).isOk() or !std.mem.eql(u8, v, buf.items)) wrong += 1;
                }
                return wrong;
            }
        };
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, .{ .insert_in_order = in_order }).isOk());
        var kb: [16]u8 = undefined;
        var vb: [32]u8 = undefined;
        for (0..n) |i| {
            const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
            const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
            try std.testing.expect(db.set(io, k, v, true, null).isOk());
        }
        statuses[m] = db.rebuildAdvanced(io, .{ .offset_width = 5, .step_unit = 2, .max_level = 12 }, false, false).code;
        count_after[m] = db.countSimple();
        wrong_after[m] = try Check.wrongReads(&db, &got);
        _ = db.close(io);
        const sf2 = try file_mod.StdFile.create(alloc);
        var re = try SkipDBM.init(sf2.asFile(), alloc, .{});
        defer re.deinit(io);
        try std.testing.expect(re.openAdvanced(io, path, false, .{}, .{}).isOk());
        count_reopened[m] = re.countSimple();
        wrong_reopened[m] = try Check.wrongReads(&re, &got);
        _ = re.close(io);
    }
    for (statuses) |c| try std.testing.expectEqual(@as(@TypeOf(c), .SUCCESS), c);
    try std.testing.expectEqualSlices(i64, &.{ n, n }, &count_after);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0 }, &wrong_after);
    try std.testing.expectEqualSlices(i64, &.{ n, n }, &count_reopened);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0 }, &wrong_reopened);
}

test "SkipDBM: rebuild clears the position of open cursors" {
    // Upstream C++ on this scenario (20 records): the cursor at k000010
    // reports NOT_FOUND_ERROR after RebuildAdvanced(offset_width 5,
    // step_unit 2, max_level 12), and First then Get gives k000000
    // (scratch/tq-skip/oracle_skip.cc, mode "cursor").
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/rebuild-cursor.tks", .{tmp_path});
    defer alloc.free(path);
    const sf = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, .{}).isOk());
    var kb: [16]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..20) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
        const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
        try std.testing.expect(db.set(io, k, v, true, null).isOk());
    }
    try std.testing.expect(db.synchronize(io, false).isOk());
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    var key = std.ArrayList(u8).empty;
    defer key.deinit(alloc);
    try std.testing.expect(cur.jump(io, "k000010").isOk());
    // Precondition: the cursor is on a record before the rebuild.
    try std.testing.expect(cur.get(io, &key, null).isOk());
    try std.testing.expectEqualStrings("k000010", key.items);

    try std.testing.expect(db.rebuildAdvanced(io, .{ .offset_width = 5, .step_unit = 2, .max_level = 12 }, false, false).isOk());
    key.clearRetainingCapacity();
    const after = cur.get(io, &key, null);
    try std.testing.expectEqual(@as(@TypeOf(after.code), .NOT_FOUND_ERROR), after.code);
    try std.testing.expect(cur.first(io).isOk());
    key.clearRetainingCapacity();
    try std.testing.expect(cur.get(io, &key, null).isOk());
    try std.testing.expectEqualStrings("k000000", key.items);
    try std.testing.expect(db.close(io).isOk());
}

/// Test helper: fills a new database at `path` with `n` records k000000.. (value
/// "value-" ++ key) under `tp` and synchronizes it.
fn fillRebuildFixture(db: *SkipDBM, path: []const u8, tp: TuningParameters, n: usize) !void {
    const io = std.testing.io;
    try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, tp).isOk());
    var kb: [16]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
        const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
        try std.testing.expect(db.set(io, k, v, true, null).isOk());
    }
    try std.testing.expect(db.synchronize(io, false).isOk());
}

/// Test helper: how many of the fixture's first `n` records do not read back.
fn countWrongFixtureReads(db: *SkipDBM, n: usize) !usize {
    var kb: [16]u8 = undefined;
    var vb: [32]u8 = undefined;
    var got = std.ArrayList(u8).empty;
    defer got.deinit(std.testing.allocator);
    var wrong: usize = 0;
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
        const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
        got.clearRetainingCapacity();
        if (!db.get(std.testing.io, k, &got).isOk() or !std.mem.eql(u8, v, got.items)) wrong += 1;
    }
    return wrong;
}

test "SkipDBM: rebuild resolves out-of-range tuning as C++ does" {
    // Each case is {requested offset_width, step_unit, max_level} and the
    // tuning upstream C++ RebuildAdvanced gives on the same 20 records:
    // a step unit out of range is the default, a maximum level out of range
    // is computed from the record count, an offset width below 1 is computed
    // from the expected file size, and 1..2 or above 6 are clamped. In every
    // case C++ reopens the file with all 20 records
    // (scratch/rv1/oracle_rv1.cc, argument 20).
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const n = 20;
    const Case = struct { req: [3]i32, want: [3]u8 };
    const cases = [_]Case{
        .{ .req = .{ 0, 4, 14 }, .want = .{ 3, 4, 14 } },
        .{ .req = .{ 4, 1, 14 }, .want = .{ 4, 4, 14 } },
        .{ .req = .{ 4, 4, 0 }, .want = .{ 4, 4, 3 } },
        .{ .req = .{ 2, 4, 14 }, .want = .{ 3, 4, 14 } },
        .{ .req = .{ 1, 4, 14 }, .want = .{ 3, 4, 14 } },
        .{ .req = .{ 9, 4, 14 }, .want = .{ 6, 4, 14 } },
        .{ .req = .{ 4, 99, 14 }, .want = .{ 4, 4, 14 } },
        .{ .req = .{ 4, 4, 99 }, .want = .{ 4, 4, 3 } },
        .{ .req = .{ -1, 4, 14 }, .want = .{ 3, 4, 14 } },
        .{ .req = .{ 4, 0, -1 }, .want = .{ 4, 4, 3 } },
        .{ .req = .{ -1, 2, -1 }, .want = .{ 3, 2, 5 } },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/rebuild-range.tks", .{tmp_path});
    defer alloc.free(path);

    var failures: usize = 0;
    for (cases) |c| {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try fillRebuildFixture(&db, path, .{}, n);
        const st = db.rebuildAdvanced(io, .{ .offset_width = c.req[0], .step_unit = c.req[1], .max_level = c.req[2] }, false, false);
        const got = [3]u8{ db.impl.offset_width, db.impl.step_unit, db.impl.max_level };
        const wrong = try countWrongFixtureReads(&db, n);
        _ = db.close(io);

        const sf2 = try file_mod.StdFile.create(alloc);
        var re = try SkipDBM.init(sf2.asFile(), alloc, .{});
        defer re.deinit(io);
        const ost = re.openAdvanced(io, path, false, .{}, .{});
        const re_count: i64 = if (ost.isOk()) re.countSimple() else -1;
        const re_wrong: usize = if (ost.isOk()) try countWrongFixtureReads(&re, n) else n;
        const re_got = [3]u8{ re.impl.offset_width, re.impl.step_unit, re.impl.max_level };
        if (ost.isOk()) _ = re.close(io);

        const ok = st.isOk() and std.mem.eql(u8, &c.want, &got) and wrong == 0 and
            ost.isOk() and re_count == n and re_wrong == 0 and std.mem.eql(u8, &c.want, &re_got);
        if (!ok) failures += 1;
        if (!ok) std.debug.print("{d}/{d}/{d}: rebuild {any} tuning {d}/{d}/{d} (C++ {d}/{d}/{d}) wrong {d}; reopen {any} count {d} wrong {d}{s}\n", .{
            c.req[0], c.req[1], c.req[2], st.code,  got[0],                          got[1], got[2], c.want[0], c.want[1], c.want[2],
            wrong,    ost.code, re_count, re_wrong, if (ok) "" else "  <-- differs",
        });
    }
    try std.testing.expectEqual(@as(usize, 0), failures);

    // The computed values come from the records after the pending updates
    // are merged: with k000000..k000009 synchronized and k000010..k000019
    // pending, C++ gives 3/2/5 for {-1, 2, -1} (from 10 records the level
    // would be 4).
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, .{}).isOk());
        var kb: [16]u8 = undefined;
        var vb: [32]u8 = undefined;
        for (0..n) |i| {
            if (i == n / 2) try std.testing.expect(db.synchronize(io, false).isOk());
            const k = try std.fmt.bufPrint(&kb, "k{d:0>6}", .{i});
            const v = try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{i});
            try std.testing.expect(db.set(io, k, v, true, null).isOk());
        }
        try std.testing.expect(db.rebuildAdvanced(io, .{ .offset_width = -1, .step_unit = 2, .max_level = -1 }, false, false).isOk());
        const got = [3]u8{ db.impl.offset_width, db.impl.step_unit, db.impl.max_level };
        try std.testing.expectEqualSlices(u8, &.{ 3, 2, 5 }, &got);
        try std.testing.expectEqual(@as(i64, n), db.countSimple());
        try std.testing.expectEqual(@as(usize, 0), try countWrongFixtureReads(&db, n));
        try std.testing.expect(db.close(io).isOk());
    }

    // The computed offset width moves from 3 to 4 bytes where the expected
    // file size reaches 0.8 * 2^24 bytes. C++ on one record with a value of
    // 13421000 bytes gives width 3, with 13421700 bytes width 4.
    for ([_][2]usize{ .{ 13421000, 3 }, .{ 13421700, 4 } }) |c| {
        const value = try alloc.alloc(u8, c[0]);
        defer alloc.free(value);
        @memset(value, 'v');
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, .{}).isOk());
        try std.testing.expect(db.set(io, "k000000", value, true, null).isOk());
        try std.testing.expect(db.synchronize(io, false).isOk());
        try std.testing.expect(db.rebuildAdvanced(io, .{ .offset_width = -1, .step_unit = 4, .max_level = -1 }, false, false).isOk());
        try std.testing.expectEqual(@as(u8, @intCast(c[1])), db.impl.offset_width);
        try std.testing.expect(db.close(io).isOk());
    }
}

test "SkipDBM: unspecified tuning takes the defaults on open and is computed by rebuild" {
    // Upstream C++ on the same steps: a new file opened with default
    // parameters is 4/4/14 (offset_width/step_unit/max_level), with only
    // step_unit 2 it is 4/2/14. With 20 records, RebuildAdvanced with
    // default parameters gives 3/4/3, with only step_unit 2 3/2/5, with only
    // offset_width 5 5/4/3; Rebuild() on a file tuned 5/2/12 gives 3/4/3
    // (scratch/tq-skip/oracle_skip.cc, mode "defaults").
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const n = 20;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/defaults.tks", .{tmp_path});
    defer alloc.free(path);
    const Tuning = struct {
        fn of(db: *const SkipDBM) [3]u8 {
            return .{ db.impl.offset_width, db.impl.step_unit, db.impl.max_level };
        }
    };
    var steps: [6][3]u8 = undefined;
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, .{}).isOk());
        steps[0] = Tuning.of(&db);
        try std.testing.expect(db.close(io).isOk());
    }
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try fillRebuildFixture(&db, path, .{ .step_unit = 2 }, n);
        steps[1] = Tuning.of(&db);
        try std.testing.expect(db.rebuildAdvanced(io, .{}, false, false).isOk());
        steps[2] = Tuning.of(&db);
        try std.testing.expect(db.rebuildAdvanced(io, .{ .step_unit = 2 }, false, false).isOk());
        steps[3] = Tuning.of(&db);
        try std.testing.expect(db.rebuildAdvanced(io, .{ .offset_width = 5 }, false, false).isOk());
        steps[4] = Tuning.of(&db);
        try std.testing.expectEqual(@as(usize, 0), try countWrongFixtureReads(&db, n));
        try std.testing.expect(db.close(io).isOk());
    }
    var reopened: [3]u8 = undefined;
    var re_count: i64 = 0;
    var re_wrong: usize = 0;
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try fillRebuildFixture(&db, path, .{ .offset_width = 5, .step_unit = 2, .max_level = 12 }, n);
        try std.testing.expect(db.rebuild(io).isOk());
        steps[5] = Tuning.of(&db);
        try std.testing.expect(db.close(io).isOk());
        const sf2 = try file_mod.StdFile.create(alloc);
        var re = try SkipDBM.init(sf2.asFile(), alloc, .{});
        defer re.deinit(io);
        try std.testing.expect(re.openAdvanced(io, path, false, .{}, .{}).isOk());
        reopened = Tuning.of(&re);
        re_count = re.countSimple();
        re_wrong = try countWrongFixtureReads(&re, n);
        try std.testing.expect(re.close(io).isOk());
    }
    const want = [6][3]u8{ .{ 4, 4, 14 }, .{ 4, 2, 14 }, .{ 3, 4, 3 }, .{ 3, 2, 5 }, .{ 5, 4, 3 }, .{ 3, 4, 3 } };
    const labels = [6][]const u8{ "open, defaults", "open, step_unit 2", "rebuildAdvanced, defaults", "rebuildAdvanced, step_unit 2", "rebuildAdvanced, offset_width 5", "rebuild() of 5/2/12" };
    for (steps, want, labels) |got, w, label| {
        std.testing.expectEqualSlices(u8, &w, &got) catch |err| {
            std.debug.print("{s}: {d}/{d}/{d} (C++ {d}/{d}/{d})\n", .{ label, got[0], got[1], got[2], w[0], w[1], w[2] });
            return err;
        };
    }
    try std.testing.expectEqualSlices(u8, &.{ 3, 4, 3 }, &reopened);
    try std.testing.expectEqual(@as(i64, n), re_count);
    try std.testing.expectEqual(@as(usize, 0), re_wrong);
}

test "SkipDBM: rebuild leaves the file marked open until close" {
    // Byte 15 of the metadata holds the closure flags; 1 means closed
    // cleanly. Upstream C++ on this scenario (20 records, synchronize,
    // RebuildAdvanced with new tuning, then Rebuild()): the byte is 0 after
    // each rebuild while the database is open, and 1 after close
    // (scratch/tq-skip/oracle_skip.cc, mode "closure").
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/closure.tks", .{tmp_path});
    defer alloc.free(path);
    const Flags = struct {
        fn read(dir: std.Io.Dir) !u8 {
            var head: [16]u8 = undefined;
            const f = try dir.openFile(std.testing.io, "closure.tks", .{});
            defer f.close(std.testing.io);
            const got = try f.readPositionalAll(std.testing.io, &head, 0);
            try std.testing.expectEqual(@as(usize, 16), got);
            return head[15];
        }
    };
    const sf = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{});
    defer db.deinit(io);
    try fillRebuildFixture(&db, path, .{}, 20);
    const after_sync = try Flags.read(tmp.dir);
    try std.testing.expect(db.rebuildAdvanced(io, .{ .offset_width = 5, .step_unit = 2, .max_level = 12 }, false, false).isOk());
    const after_tuned = try Flags.read(tmp.dir);
    try std.testing.expect(db.rebuild(io).isOk());
    const after_plain = try Flags.read(tmp.dir);
    try std.testing.expect(db.close(io).isOk());
    const after_close = try Flags.read(tmp.dir);
    try std.testing.expectEqual(@as(u8, 0), after_sync);
    try std.testing.expectEqual(@as(u8, 0), after_tuned);
    try std.testing.expectEqual(@as(u8, 0), after_plain);
    try std.testing.expectEqual(@as(u8, 1), after_close);
}

/// Test helper: a File that counts the reads made through it and forwards
/// everything to a StdFile. Owned by the database it is given to.
const CountingTestFile = struct {
    inner: File,
    reads: std.atomic.Value(usize) = .init(0),

    const vtable = File.VTable{
        .open = open,
        .close = close,
        .read = read,
        .write = write,
        .append = append,
        .truncate = truncate,
        .synchronize = synchronize,
        .getSize = getSize,
        .makeFile = makeFile,
        .deinit = deinit,
    };

    fn create(allocator: std.mem.Allocator) !*CountingTestFile {
        const inner = try file_mod.StdFile.create(allocator);
        const self = try allocator.create(CountingTestFile);
        self.* = .{ .inner = inner.asFile() };
        return self;
    }
    fn asFile(self: *CountingTestFile) File {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn cast(ctx: *anyopaque) *CountingTestFile {
        return @ptrCast(@alignCast(ctx));
    }
    fn open(ctx: *anyopaque, io: std.Io, path: []const u8, writable: bool, options: OpenOptions) Status {
        return cast(ctx).inner.open(io, path, writable, options);
    }
    fn close(ctx: *anyopaque, io: std.Io) Status {
        return cast(ctx).inner.close(io);
    }
    fn read(ctx: *anyopaque, io: std.Io, off: i64, buf: []u8) Status {
        _ = cast(ctx).reads.fetchAdd(1, .monotonic);
        return cast(ctx).inner.read(io, off, buf);
    }
    fn write(ctx: *anyopaque, io: std.Io, off: i64, data: []const u8) Status {
        return cast(ctx).inner.write(io, off, data);
    }
    fn append(ctx: *anyopaque, io: std.Io, data: []const u8, off: ?*i64) Status {
        return cast(ctx).inner.append(io, data, off);
    }
    fn truncate(ctx: *anyopaque, io: std.Io, size: i64) Status {
        return cast(ctx).inner.truncate(io, size);
    }
    fn synchronize(ctx: *anyopaque, io: std.Io, hard: bool) Status {
        return cast(ctx).inner.synchronize(io, hard);
    }
    fn getSize(ctx: *anyopaque, out: *i64) Status {
        return cast(ctx).inner.getSize(out);
    }
    fn makeFile(ctx: *anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error!*File {
        return cast(ctx).inner.makeFile(allocator);
    }
    fn deinit(ctx: *anyopaque, allocator: std.mem.Allocator) void {
        const self = cast(ctx);
        self.inner.deinit(allocator);
        allocator.destroy(self);
    }
};

test "SkipDBM: repeated reads are served from the record cache" {
    // Upstream C++ with a read-counting file on 20 synchronized records,
    // reopened read-only: the first get of k000010 reads the file 7 times,
    // the second not at all; getting all 20 keys then reads it 13 times,
    // doing it again not at all (scratch/tq-skip/oracle_skip.cc, mode
    // "cache"). The 20 reads in total are one per record: each record is
    // read once and then served from the cache.
    // At 2000 records C++ reads 16 times for k001000 and the port 13: the
    // port's search also jumps to a skip target whose key equals the one
    // searched for, where C++ walks down to it through the lower levels.
    // Both then read 2000 times in total.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/cache.tks", .{tmp_path});
    defer alloc.free(path);
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try fillRebuildFixture(&db, path, .{}, 20);
        try std.testing.expect(db.close(io).isOk());
    }
    const cf = try CountingTestFile.create(alloc);
    var db = try SkipDBM.init(cf.asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, path, false, .{}, .{}).isOk());
    var got = std.ArrayList(u8).empty;
    defer got.deinit(alloc);

    var reads: [4]usize = undefined;
    cf.reads.store(0, .monotonic);
    try std.testing.expect(db.get(io, "k000010", &got).isOk());
    reads[0] = cf.reads.swap(0, .monotonic);
    got.clearRetainingCapacity();
    try std.testing.expect(db.get(io, "k000010", &got).isOk());
    reads[1] = cf.reads.swap(0, .monotonic);
    try std.testing.expectEqualStrings("value-k000010", got.items);
    const wrong_first = try countWrongFixtureReads(&db, 20);
    reads[2] = cf.reads.swap(0, .monotonic);
    const wrong_second = try countWrongFixtureReads(&db, 20);
    reads[3] = cf.reads.swap(0, .monotonic);
    try std.testing.expectEqualSlices(usize, &.{ 7, 0, 13, 0 }, &reads);
    try std.testing.expectEqual(@as(usize, 0), wrong_first);
    try std.testing.expectEqual(@as(usize, 0), wrong_second);
    try std.testing.expect(db.close(io).isOk());
}

test "SkipDBM: step units whose powers pass 2^63 work as in C++" {
    // Record 0 has every level, so with step_unit 64 and max_level 14 its
    // top level spans 64^14 = 2^84 records; 70 records give record 64 a
    // first level with step 64. Upstream C++ on 70 records with offset
    // width 3 for each tuning below: synchronize succeeds, every record
    // reads back, GetByIndex(69) gives k000069, a cursor walks k000000..
    // k000069 with their values, and ShouldBeRebuilt answers false
    // (scratch/tq-skip/oracle_skip.cc, mode "step" 70 3). With offset width
    // 3 the answer depends only on step_unit^(max_level+1) exceeding the
    // record count, so a power that wraps negative answers true.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/big-step.tks", .{tmp_path});
    defer alloc.free(path);
    const n = 70;
    for ([_][2]i32{ .{ 64, 14 }, .{ 64, 32 }, .{ 16, 32 }, .{ 2, 32 } }) |c| {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try fillRebuildFixture(&db, path, .{ .offset_width = 3, .step_unit = c[0], .max_level = c[1] }, n);
        const wrong = try countWrongFixtureReads(&db, n);
        var key = std.ArrayList(u8).empty;
        defer key.deinit(alloc);
        const by_index = db.getByIndex(io, n - 1, &key, null);
        var cur = try db.makeCursor(io);
        defer cur.deinit(io);
        var walked: usize = 0;
        var st = cur.first(io);
        var ck = std.ArrayList(u8).empty;
        defer ck.deinit(alloc);
        var cv = std.ArrayList(u8).empty;
        defer cv.deinit(alloc);
        var kb: [16]u8 = undefined;
        var vb: [32]u8 = undefined;
        while (st.isOk()) : (st = cur.next(io)) {
            ck.clearRetainingCapacity();
            cv.clearRetainingCapacity();
            if (!cur.get(io, &ck, &cv).isOk()) break;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&kb, "k{d:0>6}", .{walked}), ck.items);
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&vb, "value-k{d:0>6}", .{walked}), cv.items);
            walked += 1;
        }
        var tobe = true;
        try std.testing.expect(db.shouldBeRebuilt(&tobe).isOk());
        try std.testing.expectEqual(@as(usize, 0), wrong);
        try std.testing.expect(by_index.isOk());
        try std.testing.expectEqualStrings("k000069", key.items);
        try std.testing.expectEqual(@as(usize, n), walked);
        try std.testing.expect(!tobe);
        try std.testing.expect(db.close(io).isOk());
    }
}

test "SkipDBM: search returns read error on corrupted skip target (#14)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/corrupt-skip.tks", .{tmp_path});
    defer alloc.free(path);

    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try fillRebuildFixture(&db, path, .{ .step_unit = 4, .max_level = 4 }, 40);
        try std.testing.expect(db.close(io).isOk());
    }

    // Read record 0's level-1 skip offset (at file offset 128 + 1 + 4 = 133, 4-byte BE)
    // and corrupt the magic byte at that target record.
    {
        const rf = try file_mod.StdFile.create(alloc);
        var f = rf.asFile();
        defer f.deinit(alloc);
        try std.testing.expect(f.open(io, path, true, .{}).isOk());
        var off_buf: [4]u8 = undefined;
        try std.testing.expect(f.read(io, 128 + 1 + 4, &off_buf).isOk());
        const target_off: i64 = @intCast(std.mem.readInt(u32, &off_buf, .big));
        try std.testing.expect(target_off > 128);
        try std.testing.expect(f.write(io, target_off, &[_]u8{0x00}).isOk());
        try std.testing.expect(f.close(io).isOk());
    }

    const sf = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, path, false, .{}, .{}).isOk());
    var got = std.ArrayList(u8).empty;
    defer got.deinit(alloc);
    // Getting a key past the corrupted target must report BROKEN_DATA_ERROR, twice in a row.
    try std.testing.expectEqual(Code.BROKEN_DATA_ERROR, db.get(io, "k000035", &got).code);
    try std.testing.expectEqual(Code.BROKEN_DATA_ERROR, db.get(io, "k000035", &got).code);
    try std.testing.expect(db.close(io).isOk());
}

test "SkipDBM: merge semantics without reducer and with reducer after removal (#31)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);

    // 1. Without a reducer, duplicates are preserved in write order and get returns the first.
    {
        const path = try std.fmt.allocPrint(alloc, "{s}/dups.tks", .{tmp_path});
        defer alloc.free(path);
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
        try std.testing.expect(db.set(io, "a", "first", true, null).isOk());
        try std.testing.expect(db.set(io, "a", "second", true, null).isOk());
        try std.testing.expect(db.set(io, "a", "third", true, null).isOk());
        try std.testing.expect(db.synchronize(io, false).isOk());
        try std.testing.expectEqual(@as(i64, 3), db.countSimple());
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "a", &got).isOk());
        try std.testing.expectEqualStrings("first", got.items);
        try std.testing.expect(db.close(io).isOk());
    }

    // 2. With a reducer after a removal, ReduceRemove runs first so REMOVING_VALUE is not returned.
    {
        const path = try std.fmt.allocPrint(alloc, "{s}/reduce-remove.tks", .{tmp_path});
        defer alloc.free(path);
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
        try std.testing.expect(db.set(io, "x", "v1", true, null).isOk());
        try std.testing.expect(db.remove(io, "x", null).isOk());
        try std.testing.expect(db.set(io, "y", "y1", true, null).isOk());
        try std.testing.expect(db.remove(io, "y", null).isOk());
        try std.testing.expect(db.set(io, "y", "y2", true, null).isOk());
        try std.testing.expect(db.synchronizeAdvanced(io, false, reduceToLast).isOk());
        try std.testing.expectEqual(@as(i64, 1), db.countSimple());
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "x", &got).code);
        try std.testing.expect(db.get(io, "y", &got).isOk());
        try std.testing.expectEqualStrings("y2", got.items);
        try std.testing.expect(db.close(io).isOk());
    }
}

test "SkipDBM: set and synchronize hold the database lock exclusively (#38)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);
    const path = try std.fmt.allocPrint(alloc, "{s}/lock-probe.tks", .{tmp_path});
    defer alloc.free(path);

    const Probe = struct {
        var calls: usize = 0;
        var not_exclusive: usize = 0;
        fn check(impl: *SkipDBMImpl) void {
            calls += 1;
            const tio = std.testing.io;
            if (impl.mutex.tryLockShared(tio)) {
                not_exclusive += 1;
                impl.mutex.unlockShared(tio);
            }
        }
    };

    const sf = try file_mod.StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());

    Probe.calls = 0;
    Probe.not_exclusive = 0;
    write_lock_hook = &Probe.check;
    defer write_lock_hook = null;

    try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expectEqual(@as(usize, 0), Probe.not_exclusive);

    try std.testing.expect(db.synchronize(io, false).isOk());
    try std.testing.expectEqual(@as(usize, 2), Probe.calls);
    try std.testing.expectEqual(@as(usize, 0), Probe.not_exclusive);

    write_lock_hook = null;
    try std.testing.expect(db.close(io).isOk());
}

test "SkipDBM: #31 insert_in_order first cycle and #32 rebuild single prepareStorage + 2000-record cold read count" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(tmp_path);

    // 1. #31 insert_in_order first cycle with remove matches upstream C++ oracle (count=4, get("b")="2").
    {
        const path = try std.fmt.allocPrint(alloc, "{s}/iio-first.tks", .{tmp_path});
        defer alloc.free(path);
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{ .insert_in_order = true });
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, path, true, .{ .truncate = true }, .{ .insert_in_order = true }).isOk());
        try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
        try std.testing.expect(db.set(io, "b", "2", true, null).isOk());
        try std.testing.expect(db.remove(io, "b", null).isOk());
        try std.testing.expect(db.set(io, "c", "3", true, null).isOk());
        try std.testing.expect(db.synchronize(io, false).isOk());
        try std.testing.expectEqual(@as(i64, 4), db.countSimple());
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "b", &got).isOk());
        try std.testing.expectEqualStrings("2", got.items);
        try std.testing.expect(db.close(io).isOk());
    }

    // 2. #32 rebuild with pending updates calls prepareStorageImpl only ONCE (not twice).
    {
        const path = try std.fmt.allocPrint(alloc, "{s}/reb-prep-once.tks", .{tmp_path});
        defer alloc.free(path);
        const PrepCounter = struct {
            var count: usize = 0;
            fn onPrep(_: *SkipDBMImpl) void {
                count += 1;
            }
        };
        const sf = try file_mod.StdFile.create(alloc);
        var db = try SkipDBM.init(sf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
        try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());
        try std.testing.expect(db.set(io, "k2", "v2", true, null).isOk());
        PrepCounter.count = 0;
        prepare_storage_hook = &PrepCounter.onPrep;
        defer prepare_storage_hook = null;
        try std.testing.expect(db.rebuild(io).isOk());
        prepare_storage_hook = null;
        try std.testing.expectEqual(@as(usize, 1), PrepCounter.count);
        try std.testing.expect(db.close(io).isOk());
    }

    // 3. #32 at 2000 records, cold get of k001000 reads the file 16 times, matching upstream C++.
    {
        const path = try std.fmt.allocPrint(alloc, "{s}/reads2000.tks", .{tmp_path});
        defer alloc.free(path);
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try SkipDBM.init(sf.asFile(), alloc, .{});
            defer db.deinit(io);
            try fillRebuildFixture(&db, path, .{}, 2000);
            try std.testing.expect(db.close(io).isOk());
        }
        const cf = try CountingTestFile.create(alloc);
        var db = try SkipDBM.init(cf.asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, path, false, .{}, .{}).isOk());
        cf.reads.store(0, .monotonic);
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "k001000", &got).isOk());
        try std.testing.expectEqual(@as(usize, 16), cf.reads.load(.monotonic));
        try std.testing.expectEqualStrings("value-k001000", got.items);
        try std.testing.expect(db.close(io).isOk());
    }
}

test "SkipDBM: LockPolicy returns INFEASIBLE_ERROR on contended DB lock (#13, #46)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);
    const db_path = try std.fmt.allocPrint(alloc, "{s}/lock_policy.tks", .{dir_path});
    defer alloc.free(db_path);

    const sf = try StdFile.create(alloc);
    var db = try SkipDBM.init(sf.asFile(), alloc, .{ .step_unit = 4, .max_level = 8 });
    defer db.deinit(io);
    try std.testing.expect(db.open(io, db_path, true, .{ .truncate = true }).isOk());
    // Newly initialized SkipDBM must default to -1 (blocking), never uninitialized heap memory.
    try std.testing.expectEqual(@as(i64, -1), db.getLockTimeoutNs());
    try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());

    db.setLockTimeoutNs(0);
    try std.testing.expectEqual(@as(i64, 0), db.getLockTimeoutNs());

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);

    db.impl.mutex.lockUncancelable(io);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.get(io, "k1", &val).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.set(io, "k2", "v2", true, null).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.remove(io, "k1", null).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.clear(io).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.rebuild(io).code);
    try std.testing.expectError(error.WouldBlock, db.makeCursor(io));
    db.setLockTimeoutNs(2_000_000);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.synchronize(io, false).code);
    db.impl.mutex.unlock(io);

    db.setLockTimeoutNs(0);
    try std.testing.expect(db.isHealthy());
    try std.testing.expect(db.get(io, "k1", &val).isOk());
    try std.testing.expectEqualStrings("v1", val.items);
    try std.testing.expect(db.close(io).isOk());
}

fn skipTestPath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", alloc);
    defer alloc.free(dir_path);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, name });
}

test "SkipDBM: revert discards pending updates and later writes stay ordered" {
    // C++ SkipDBMImpl::Revert is DiscardStorage() | PrepareStorage(): the
    // sorter is replaced, so writes after a revert are buffered and merged
    // in order at the next synchronize.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "revert.tks");
    defer alloc.free(p);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "m", "1", true, null).isOk());
    try std.testing.expect(db.set(io, "z", "1", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());
    try std.testing.expect(db.set(io, "q", "1", true, null).isOk());
    try std.testing.expect(db.revert(io).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());

    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expectEqual(Code.SUCCESS, db.get(io, "a", &v).code);
    try std.testing.expectEqual(Code.SUCCESS, db.get(io, "m", &v).code);
    try std.testing.expectEqual(Code.SUCCESS, db.get(io, "z", &v).code);
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "q", &v).code);
    var n: i64 = 0;
    try std.testing.expect(db.count(&n).isOk());
    try std.testing.expectEqual(@as(i64, 3), n);
    try std.testing.expect(db.validateRecords(io).isOk());
}

test "SkipDBM: revert requires an open, writable database" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "revert_pre.tks");
    defer alloc.free(p);
    {
        var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.revert(io).code);
        try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
        try std.testing.expect(db.close(io).isOk());
        try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.revert(io).code);
    }
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, false, .{}).isOk());
    try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.revert(io).code);
    try std.testing.expect(db.close(io).isOk());
}

test "SkipDBM: a record with an empty value survives synchronize" {
    // C++ RecordSorter::Flush writes each key/value as one serialized pair, so
    // an empty value at the end of a sorter temp file is still read back.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(p);
    const path = try std.fmt.allocPrint(alloc, "{s}/empty_value.tks", .{p});
    defer alloc.free(path);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(io, "k", "", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());
    var n: i64 = 0;
    try std.testing.expect(db.count(&n).isOk());
    try std.testing.expectEqual(@as(i64, 2), n);
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expect(db.get(io, "k", &v).isOk());
    try std.testing.expectEqualStrings("", v.items);
    try std.testing.expect(db.get(io, "a", &v).isOk());
    try std.testing.expectEqualStrings("1", v.items);
}

test "SkipDBM: processMulti passes an existing empty value to processFull" {
    // C++ ProcessImpl calls ProcessFull whenever the search finds the record,
    // whatever the length of its value.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "multi_empty.tks");
    defer alloc.free(p);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "k", "", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());

    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.compareExchange(io, "k", .absent, .{ .set = "y" }, null, null).code);
    var found = false;
    try std.testing.expectEqual(Code.SUCCESS, db.compareExchange(io, "k", .{ .exact = "" }, .{ .set = "x" }, null, &found).code);
    try std.testing.expect(found);
    // Without a reducer both records of "k" are kept (as upstream); keep the last.
    try std.testing.expect(db.synchronizeAdvanced(io, false, reduceToLast).isOk());
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expect(db.get(io, "k", &v).isOk());
    try std.testing.expectEqualStrings("x", v.items);
}

test "SkipDBM: processMulti refuses writes to a read-only database" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "multi_ro.tks");
    defer alloc.free(p);
    {
        var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
        defer db.deinit(io);
        try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
        try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
        try std.testing.expect(db.close(io).isOk());
    }
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, false, .{}).isOk());
    var cur: i64 = 0;
    try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.increment(io, "c", 5, &cur, 0).code);
    try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.compareExchange(io, "d", .absent, .{ .set = "v" }, null, null).code);
    // Reads through processMulti still work on a read-only database.
    const Reader = struct {
        full: usize = 0,
        empty: usize = 0,
        pub fn processFull(r: *@This(), _: []const u8, _: []const u8) RecordAction {
            r.full += 1;
            return .noop;
        }
        pub fn processEmpty(r: *@This(), _: []const u8) RecordAction {
            r.empty += 1;
            return .noop;
        }
    };
    var reader: Reader = .{};
    try std.testing.expect(db.processMulti(io, Reader, &[_][]const u8{ "a", "zz" }, &[_]*Reader{ &reader, &reader }, false).isOk());
    try std.testing.expectEqual(@as(usize, 1), reader.full);
    try std.testing.expectEqual(@as(usize, 1), reader.empty);
    try std.testing.expect(db.close(io).isOk());
}

test "SkipDBM: processMulti on a closed database is a precondition error" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "multi_closed.tks");
    defer alloc.free(p);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.close(io).isOk());
    var cur: i64 = 0;
    try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.increment(io, "c", 5, &cur, 0).code);
    try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.compareExchange(io, "d", .absent, .{ .set = "v" }, null, null).code);
}

fn skipFailingWriteSet(_: *anyopaque, _: []const u8, _: []const u8) Status {
    return Status.init(.SYSTEM_ERROR);
}

fn skipFailingWriteRemove(_: *anyopaque, _: []const u8) Status {
    return Status.init(.SYSTEM_ERROR);
}

test "SkipDBM: processMulti, processFirst and processEach log their updates" {
    // C++ routes every update of ProcessImpl/ProcessFirst/ProcessEach through
    // UpdateRecord, which calls WriteSet or WriteRemove for non-NOOP results.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "proc_log.tks");
    defer alloc.free(p);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(io, "b", "2", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());

    var mock_ctx: SkipMockLoggerCtx = .{};
    var mock_logger: UpdateLogger = .{
        .ctx = @ptrCast(@alignCast(&mock_ctx)),
        .vtable = &.{ .writeSet = skipMockWriteSet, .writeRemove = skipMockWriteRemove, .writeClear = skipMockWriteClear },
    };
    db.setUpdateLogger(&mock_logger);

    var cur: i64 = 0;
    try std.testing.expect(db.increment(io, "c", 5, &cur, 0).isOk());
    try std.testing.expect(db.compareExchange(io, "d", .absent, .{ .set = "v" }, null, null).isOk());
    try std.testing.expect(db.compareExchange(io, "a", .{ .exact = "1" }, .remove, null, null).isOk());
    try std.testing.expectEqual(@as(i32, 2), mock_ctx.writeSet_count);
    try std.testing.expectEqual(@as(i32, 1), mock_ctx.writeRemove_count);

    const Setter = struct {
        pub fn processFull(_: *@This(), _: []const u8, _: []const u8) RecordAction {
            return .{ .set = "x" };
        }
        pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    var setter: Setter = .{};
    try std.testing.expect(db.processFirst(io, Setter, &setter, true).isOk());
    try std.testing.expectEqual(@as(i32, 3), mock_ctx.writeSet_count);
    // The file holds "a" and "b" (pending updates are not merged yet).
    try std.testing.expect(db.processEach(io, Setter, &setter, true).isOk());
    try std.testing.expectEqual(@as(i32, 5), mock_ctx.writeSet_count);
    try std.testing.expectEqual(@as(i32, 1), mock_ctx.writeRemove_count);
}

test "SkipDBM: processMulti does not apply an update the logger rejects" {
    // C++ UpdateRecord returns the logger's error before touching the record.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "proc_log_fail.tks");
    defer alloc.free(p);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());

    var dummy: u8 = 0;
    var failing_logger: UpdateLogger = .{
        .ctx = @ptrCast(&dummy),
        .vtable = &.{ .writeSet = skipFailingWriteSet, .writeRemove = skipFailingWriteRemove, .writeClear = skipMockWriteClear },
    };
    db.setUpdateLogger(&failing_logger);
    var cur: i64 = 0;
    try std.testing.expectEqual(Code.SYSTEM_ERROR, db.increment(io, "c", 5, &cur, 0).code);
    try std.testing.expectEqual(Code.SYSTEM_ERROR, db.compareExchange(io, "a", .{ .exact = "1" }, .remove, null, null).code);
    db.setUpdateLogger(null);

    try std.testing.expect(db.synchronize(io, false).isOk());
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "c", &v).code);
    try std.testing.expect(db.get(io, "a", &v).isOk());
    try std.testing.expectEqualStrings("1", v.items);
}

fn skipWriteMergeSource(alloc: std.mem.Allocator, path: []const u8, params: TuningParameters, first: usize, count: usize, step: usize) !void {
    const io = std.testing.io;
    var s = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer s.deinit(io);
    try std.testing.expect(s.openAdvanced(io, path, true, .{ .truncate = true }, params).isOk());
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var kb: [16]u8 = undefined;
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{first + i * step});
        try std.testing.expect(s.set(io, k, k, true, null).isOk());
    }
    try std.testing.expect(s.close(io).isOk());
}

test "SkipDBM: mergeSkipDatabase reads the source in its own record format" {
    // C++ MergeSkipDatabase opens the source to learn its offset width, step
    // unit and max level, and the sorter reads the source with those.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const src = try skipTestPath(alloc, &tmp, "merge_src.tks");
    defer alloc.free(src);
    const dst = try skipTestPath(alloc, &tmp, "merge_dst.tks");
    defer alloc.free(dst);
    // Source keys are the odd numbers 1..39, destination keys the even 0..38.
    try skipWriteMergeSource(alloc, src, .{ .offset_width = 3, .step_unit = 2, .max_level = 5 }, 1, 20, 2);

    var d = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer d.deinit(io);
    try std.testing.expect(d.open(io, dst, true, .{ .truncate = true }).isOk());
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        var kb: [16]u8 = undefined;
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i * 2});
        try std.testing.expect(d.set(io, k, k, true, null).isOk());
    }
    try std.testing.expect(d.mergeSkipDatabase(io, src).isOk());
    try std.testing.expect(d.synchronize(io, false).isOk());

    var n: i64 = 0;
    try std.testing.expect(d.count(&n).isOk());
    try std.testing.expectEqual(@as(i64, 40), n);
    try std.testing.expect(d.validateRecords(io).isOk());
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    i = 0;
    while (i < 40) : (i += 1) {
        var kb: [16]u8 = undefined;
        const k = try std.fmt.bufPrint(&kb, "k{d:0>4}", .{i});
        try std.testing.expectEqual(Code.SUCCESS, d.get(io, k, &v).code);
        try std.testing.expectEqualStrings(k, v.items);
    }
}

test "SkipDBM: mergeSkipDatabase into an insert-in-order database keeps records ordered" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const src = try skipTestPath(alloc, &tmp, "merge_io_src.tks");
    defer alloc.free(src);
    const dst = try skipTestPath(alloc, &tmp, "merge_io_dst.tks");
    defer alloc.free(dst);
    try skipWriteMergeSource(alloc, src, .{}, 0, 10, 2);

    var d = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer d.deinit(io);
    try std.testing.expect(d.openAdvanced(io, dst, true, .{ .truncate = true }, .{ .insert_in_order = true }).isOk());
    try std.testing.expect(d.set(io, "k0005", "k0005", true, null).isOk());
    try std.testing.expect(d.mergeSkipDatabase(io, src).isOk());
    try std.testing.expect(d.synchronize(io, false).isOk());
    var n: i64 = 0;
    try std.testing.expect(d.count(&n).isOk());
    try std.testing.expectEqual(@as(i64, 11), n);
    try std.testing.expect(d.validateRecords(io).isOk());
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expect(d.get(io, "k0005", &v).isOk());
    try std.testing.expect(d.get(io, "k0018", &v).isOk());
}

test "SkipDBM: mergeSkipDatabase reports a missing or invalid source" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing = try skipTestPath(alloc, &tmp, "missing.tks");
    defer alloc.free(missing);
    const garbage = try skipTestPath(alloc, &tmp, "garbage.tks");
    defer alloc.free(garbage);
    const dst = try skipTestPath(alloc, &tmp, "merge_err_dst.tks");
    defer alloc.free(dst);
    try tmp.dir.writeFile(io, .{ .sub_path = "garbage.tks", .data = "this file is not a skip database, just some bytes long enough to be read as a header" });

    var d = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer d.deinit(io);
    try std.testing.expect(d.open(io, dst, true, .{ .truncate = true }).isOk());
    try std.testing.expect(!d.mergeSkipDatabase(io, missing).isOk());
    try std.testing.expect(!d.mergeSkipDatabase(io, garbage).isOk());
    try std.testing.expect(d.synchronize(io, false).isOk());
    var n: i64 = 0;
    try std.testing.expect(d.count(&n).isOk());
    try std.testing.expectEqual(@as(i64, 0), n);
}

test "SkipDBM: getByIndex on a closed database is a precondition error" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "index_closed.tks");
    defer alloc.free(p);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    var k: std.ArrayList(u8) = .empty;
    defer k.deinit(alloc);
    try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.getByIndex(io, 0, &k, null).code);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());
    try std.testing.expect(db.getByIndex(io, 0, &k, null).isOk());
    try std.testing.expectEqualStrings("a", k.items);
    try std.testing.expect(db.close(io).isOk());
    try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.getByIndex(io, 0, &k, null).code);
}

test "SkipDBM: rebuild with sync_hard syncs inside the same lock hold" {
    // C++ SkipDBMImpl::Rebuild holds one lock_guard for the whole rebuild,
    // synchronizes the rebuilt file there when sync_hard is set, and prepares
    // storage once. Releasing the lock and calling synchronize let another
    // locker in between and could report INFEASIBLE after a finished rebuild.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "rebuild_sync.tks");
    defer alloc.free(p);

    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(io, "b", "2", true, null).isOk());

    const PrepCounter = struct {
        var count: usize = 0;
        fn onPrep(_: *SkipDBMImpl) void {
            count += 1;
        }
    };
    PrepCounter.count = 0;
    prepare_storage_hook = &PrepCounter.onPrep;
    defer prepare_storage_hook = null;
    try std.testing.expect(db.rebuildAdvancedWithPolicy(io, .{}, false, true, .try_once).isOk());
    prepare_storage_hook = null;

    // One prepareStorage: the rebuild's own. A second would mean a separate
    // synchronize ran after the lock was released.
    try std.testing.expectEqual(@as(usize, 1), PrepCounter.count);

    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expect(db.get(io, "b", &v).isOk());
    try std.testing.expectEqualStrings("2", v.items);
    try std.testing.expect(db.set(io, "c", "3", true, null).isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());
    try std.testing.expectEqual(@as(i64, 3), db.countSimple());
}

/// Test helper: forwards to a StdFile, but once `reads` reaches `fail_from`
/// every read returns `fail_code`. Owned by the database it is given to.
const FailingReadFile = struct {
    inner: File,
    reads: usize = 0,
    fail_from: usize = std.math.maxInt(usize),
    fail_code: Code = .SYSTEM_ERROR,

    const vtable = File.VTable{
        .open = open,
        .close = close,
        .read = read,
        .write = write,
        .append = append,
        .truncate = truncate,
        .synchronize = synchronize,
        .getSize = getSize,
        .makeFile = makeFile,
        .deinit = deinit,
    };

    fn create(allocator: std.mem.Allocator) !*FailingReadFile {
        const inner = try file_mod.StdFile.create(allocator);
        const self = try allocator.create(FailingReadFile);
        self.* = .{ .inner = inner.asFile() };
        return self;
    }
    fn asFile(self: *FailingReadFile) File {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn cast(ctx: *anyopaque) *FailingReadFile {
        return @ptrCast(@alignCast(ctx));
    }
    fn open(ctx: *anyopaque, io: std.Io, path: []const u8, writable: bool, options: OpenOptions) Status {
        return cast(ctx).inner.open(io, path, writable, options);
    }
    fn close(ctx: *anyopaque, io: std.Io) Status {
        return cast(ctx).inner.close(io);
    }
    fn read(ctx: *anyopaque, io: std.Io, off: i64, buf: []u8) Status {
        const self = cast(ctx);
        defer self.reads += 1;
        if (self.reads >= self.fail_from) return Status.init(self.fail_code);
        return self.inner.read(io, off, buf);
    }
    fn write(ctx: *anyopaque, io: std.Io, off: i64, data: []const u8) Status {
        return cast(ctx).inner.write(io, off, data);
    }
    fn append(ctx: *anyopaque, io: std.Io, data: []const u8, off: ?*i64) Status {
        return cast(ctx).inner.append(io, data, off);
    }
    fn truncate(ctx: *anyopaque, io: std.Io, size: i64) Status {
        return cast(ctx).inner.truncate(io, size);
    }
    fn synchronize(ctx: *anyopaque, io: std.Io, hard: bool) Status {
        return cast(ctx).inner.synchronize(io, hard);
    }
    fn getSize(ctx: *anyopaque, out: *i64) Status {
        return cast(ctx).inner.getSize(out);
    }
    fn makeFile(ctx: *anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error!*File {
        return cast(ctx).inner.makeFile(allocator);
    }
    fn deinit(ctx: *anyopaque, allocator: std.mem.Allocator) void {
        const self = cast(ctx);
        self.inner.deinit(allocator);
        allocator.destroy(self);
    }
};

fn openFailingReadSkipDB(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8, num_records: usize) !struct { db: SkipDBM, file: *FailingReadFile } {
    const io = std.testing.io;
    const p = try skipTestPath(alloc, tmp, name);
    defer alloc.free(p);
    const f = try FailingReadFile.create(alloc);
    var db = try SkipDBM.init(f.asFile(), alloc, .{});
    errdefer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    var i: usize = 0;
    while (i < num_records) : (i += 1) {
        var kb: [16]u8 = undefined;
        const k = try std.fmt.bufPrint(&kb, "k{d:0>3}", .{i});
        try std.testing.expect(db.set(io, k, "v", true, null).isOk());
    }
    try std.testing.expect(db.synchronize(io, false).isOk());
    return .{ .db = db, .file = f };
}

test "SkipDBM: Iterator.next maps read errors instead of ending early" {
    // NOT_FOUND ends the iteration; any other cursor error is returned.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { code: Code, err: anyerror }{
        .{ .code = .SYSTEM_ERROR, .err = error.SystemError },
        .{ .code = .BROKEN_DATA_ERROR, .err = error.BrokenData },
        .{ .code = .PRECONDITION_ERROR, .err = error.PreconditionError },
        .{ .code = .INFEASIBLE_ERROR, .err = error.Infeasible },
        .{ .code = .APPLICATION_ERROR, .err = error.SystemError },
    };
    for (cases, 0..) |c, ci| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "iter_err{d}.tks", .{ci});
        var h = try openFailingReadSkipDB(alloc, &tmp, name, 3);
        defer h.db.deinit(io);
        var iter = try h.db.iterate(alloc, io);
        defer iter.deinit(io);
        const e0 = (try iter.next(io)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("k000", e0.key);
        h.file.fail_code = c.code;
        h.file.fail_from = h.file.reads;
        try std.testing.expectError(c.err, iter.next(io));
    }
}

test "SkipDBM: iterate on a closed database is a precondition error" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try openFailingReadSkipDB(alloc, &tmp, "iter_closed.tks", 2);
    defer h.db.deinit(io);
    try std.testing.expect(h.db.close(io).isOk());
    try std.testing.expectError(error.PreconditionError, h.db.iterate(alloc, io));
    try std.testing.expectError(error.PreconditionError, h.db.iterateFrom(alloc, io, "k001"));
}

test "SkipDBM: iterateFrom past the last key is an empty iteration" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try openFailingReadSkipDB(alloc, &tmp, "iter_from_end.tks", 2);
    defer h.db.deinit(io);
    var iter = try h.db.iterateFrom(alloc, io, "zzz");
    defer iter.deinit(io);
    try std.testing.expect((try iter.next(io)) == null);
}

test "SkipDBM: Cursor.step follows DBM::Iterator::Step" {
    // Step is Get then Next; Next's NOT_FOUND becomes SUCCESS, any other
    // error of Next is returned.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = try openFailingReadSkipDB(alloc, &tmp, "step.tks", 2);
    defer h.db.deinit(io);
    var cur = try h.db.makeCursor(io);
    defer cur.deinit(io);
    var k: std.ArrayList(u8) = .empty;
    defer k.deinit(alloc);

    // Reads one get takes from the first record.
    try std.testing.expect(cur.first(io).isOk());
    const before_get = h.file.reads;
    try std.testing.expect(cur.get(io, &k, null).isOk());
    const get_reads = h.file.reads - before_get;

    // The get of the step succeeds and the next of the step fails.
    try std.testing.expect(cur.first(io).isOk());
    h.file.fail_from = h.file.reads + get_reads;
    try std.testing.expectEqual(Code.SYSTEM_ERROR, cur.step(io, &k, null).code);
    try std.testing.expectEqualStrings("k000", k.items);
    h.file.fail_from = std.math.maxInt(usize);

    // Stepping off the last record is a success; the step after that is not.
    try std.testing.expect(cur.jump(io, "k001").isOk());
    try std.testing.expectEqual(Code.SUCCESS, cur.step(io, &k, null).code);
    try std.testing.expectEqualStrings("k001", k.items);
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, cur.step(io, &k, null).code);
}

test "SkipDBM: reopening the same instance frees the previous record cache" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "reopen.tks");
    defer alloc.free(p);

    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(io, "b", "2", true, null).isOk());
    try std.testing.expect(db.close(io).isOk());

    // Reopen without truncation: data intact.
    try std.testing.expect(db.open(io, p, true, .{}).isOk());
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expect(db.get(io, "b", &v).isOk());
    try std.testing.expectEqualStrings("2", v.items);
    try std.testing.expect(db.close(io).isOk());

    // Read-only reopen and close, then reopen writable.
    try std.testing.expect(db.open(io, p, false, .{}).isOk());
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());
    try std.testing.expect(db.close(io).isOk());
    try std.testing.expect(db.open(io, p, true, .{}).isOk());
    try std.testing.expect(db.close(io).isOk());
    // testing.allocator reports any leaked record cache or sorter.
}

test "SkipDBM: close resets counters, metadata and tuning as C++ Close" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "reset.tks");
    defer alloc.free(p);
    const p2 = try skipTestPath(alloc, &tmp, "reset2.tks");
    defer alloc.free(p2);

    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, p, true, .{ .truncate = true }, .{
        .offset_width = 5,
        .step_unit = 8,
        .max_level = 6,
        .sort_mem_size = 4096,
        .insert_in_order = true,
    }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(io, "b", "22", true, null).isOk());
    try std.testing.expect(db.setDatabaseType(io, 7).isOk());
    try std.testing.expect(db.setOpaqueMetadata("opaque").isOk());
    try std.testing.expect(db.close(io).isOk());

    const impl = db.impl;
    try std.testing.expectEqual(@as(i64, 0), impl.num_records);
    try std.testing.expectEqual(@as(i64, 0), impl.eff_data_size);
    try std.testing.expectEqual(@as(i64, 0), impl.file_size);
    try std.testing.expectEqual(@as(i64, 0), impl.timestamp);
    try std.testing.expectEqual(@as(u32, 0), impl.db_type);
    try std.testing.expectEqual(@as(u8, 0), impl.closure_flags);
    try std.testing.expectEqual(@as(u8, 0), impl.pkg_major_version);
    try std.testing.expect(std.mem.allEqual(u8, &impl.opaque_metadata, 0));
    try std.testing.expectEqual(DEFAULT_OFFSET_WIDTH, impl.offset_width);
    try std.testing.expectEqual(DEFAULT_STEP_UNIT, impl.step_unit);
    try std.testing.expectEqual(DEFAULT_MAX_LEVEL, impl.max_level);
    try std.testing.expectEqual(DEFAULT_SORT_MEM_SIZE, impl.sort_mem_size);
    try std.testing.expect(!impl.insert_in_order);
    try std.testing.expectEqual(@as(usize, 0), impl.path.items.len);
    try std.testing.expect(impl.cache == null and impl.sorter == null and impl.sorted_file == null);
    try std.testing.expect(!impl.writable and !impl.healthy and !impl.auto_restored);

    // Truncating reopen of the same file starts from zero.
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expectEqual(@as(i64, 0), db.countSimple());
    try std.testing.expectEqual(@as(i64, 0), db.getEffectiveDataSize());
    try std.testing.expectEqual(@as(u32, 0), db.getDatabaseType());
    try std.testing.expect(std.mem.allEqual(u8, db.getOpaqueMetadata(), 0));
    try std.testing.expect(db.close(io).isOk());

    // A fresh file opened on the same instance does not inherit tuning.
    try std.testing.expect(db.open(io, p2, true, .{ .truncate = true }).isOk());
    try std.testing.expectEqual(DEFAULT_OFFSET_WIDTH, db.impl.offset_width);
    try std.testing.expectEqual(DEFAULT_STEP_UNIT, db.impl.step_unit);
    try std.testing.expectEqual(DEFAULT_MAX_LEVEL, db.impl.max_level);
    try std.testing.expect(db.close(io).isOk());
}

test "SkipDBM: hard rebuild synchronizes the parent directory, as C++ Rebuild" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "hardsync.tks");
    defer alloc.free(p);

    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(io, "b", "2", true, null).isOk());

    const before = file_mod.test_dir_sync_count.load(.monotonic);
    try std.testing.expect(db.rebuildAdvanced(io, .{}, false, false).isOk());
    try std.testing.expectEqual(before, file_mod.test_dir_sync_count.load(.monotonic));
    try std.testing.expect(db.rebuildAdvanced(io, .{}, false, true).isOk());
    try std.testing.expectEqual(before + 1, file_mod.test_dir_sync_count.load(.monotonic));

    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expect(db.get(io, "b", &v).isOk());
    try std.testing.expectEqualStrings("2", v.items);
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());
    try std.testing.expect(db.close(io).isOk());
}

// Upstream tkrzw_dbm_test_common.h CommonDBMTest::IteratorBoundTest (1434-1442)
// and tkrzw_dbm_skip.cc SkipDBMIteratorImpl::First/Last/Jump/JumpLower/JumpUpper
// (1490-1628): on an empty database or past either end the move returns
// SUCCESS and leaves no record at the cursor; Get then returns NOT_FOUND.
test "SkipDBM: cursor first/last/jump* succeed unpositioned on an empty database and past the ends (C++ IteratorBoundTest)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try skipTestPath(alloc, &tmp, "itbound.tks");
    defer alloc.free(p);
    var db = try SkipDBM.init((try StdFile.create(alloc)).asFile(), alloc, .{});
    defer db.deinit(io);
    try std.testing.expect(db.open(io, p, true, .{ .truncate = true }).isOk());
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    const NF = Code.NOT_FOUND_ERROR;
    const OK = Code.SUCCESS;
    try std.testing.expectEqual(OK, cur.first(io).code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    try std.testing.expectEqual(OK, cur.last(io).code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    try std.testing.expectEqual(OK, cur.jump(io, "").code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    try std.testing.expectEqual(OK, cur.jumpLower(io, "", true).code);
    try std.testing.expectEqual(OK, cur.jumpLower(io, "", false).code);
    try std.testing.expectEqual(OK, cur.jumpUpper(io, "", true).code);
    try std.testing.expectEqual(OK, cur.jumpUpper(io, "", false).code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    var kb: [4]u8 = undefined;
    for (1..9) |i| {
        const k = try std.fmt.bufPrint(&kb, "{d}", .{i});
        try std.testing.expect(db.set(io, k, k, false, null).isOk());
    }
    try std.testing.expect(db.synchronize(io, false).isOk());
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(alloc);
    try std.testing.expectEqual(OK, cur.jump(io, "9").code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    try std.testing.expectEqual(OK, cur.jumpUpper(io, "8", false).code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    try std.testing.expectEqual(OK, cur.jumpLower(io, "1", false).code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    try std.testing.expectEqual(OK, cur.jumpLower(io, "0", true).code);
    try std.testing.expectEqual(NF, cur.get(io, null, null).code);
    // No record at or after the key: JumpLower lands on the last record.
    try std.testing.expectEqual(OK, cur.jumpLower(io, "9", true).code);
    try std.testing.expect(cur.get(io, &key, null).isOk());
    try std.testing.expectEqualStrings("8", key.items);
    try std.testing.expectEqual(OK, cur.jumpLower(io, "5", false).code);
    try std.testing.expect(cur.get(io, &key, null).isOk());
    try std.testing.expectEqualStrings("4", key.items);
    try std.testing.expectEqual(OK, cur.jumpUpper(io, "8", true).code);
    try std.testing.expect(cur.get(io, &key, null).isOk());
    try std.testing.expectEqualStrings("8", key.items);
    try std.testing.expect(db.close(io).isOk());
}
