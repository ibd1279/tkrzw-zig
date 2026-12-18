// Zig 0.15.2 port of tkrzw HashDBM — file-backed hash table database.
//
// Architecture notes (matches the official tkrzw on-disk layout):
//   - File layout: [128-byte metadata][bucket array][reserved gap with
//     1008-byte FBP section and 16-byte record header][record section,
//     aligned to max(4096, 2^align_pow)].
//   - Hash buckets are stored as an array of file offsets >> align_pow,
//     fixed-width big-endian integers.
//   - Records use a chained hash (linked list per bucket via child_offset field).
//   - On write, new records are always appended (FBP is skipped — always append).
//   - Overwritten records are voided in place; the chain is repaired.
//   - Thread safety: std.Io.RwLock (impl.mutex) guards open/close/clear/rebuild.
//     Per-bucket locking via HashMutex (impl.record_mutex) for processImpl.

const std = @import("std");
const lib_common = @import("lib_common.zig");
const varint = @import("varint.zig");
const hash_util = @import("hash_util.zig");
const thread_util = @import("thread_util.zig");
const str_util = @import("str_util.zig");
const time_util = @import("time_util.zig");
const dbm_mod = @import("dbm.zig");
const file_mod = @import("file.zig");

pub const Status = lib_common.Status;
pub const Code = lib_common.Code;
pub const RecordAction = dbm_mod.RecordAction;
pub const UpdateLogger = dbm_mod.UpdateLogger;
pub const File = file_mod.File;
pub const OpenOptions = file_mod.OpenOptions;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

const METADATA_SIZE: i32 = 128;
const FBP_SECTION_SIZE: i32 = 1008;
const RECORD_BASE_ALIGN: i32 = 4096;
const RECORD_HEADER_SECTION_SIZE: i32 = 16;
const RECORD_HEADER_MAGIC = "TkrzwREC\n";
const BUCKET_BASE_OFFSET: i64 = METADATA_SIZE; // buckets directly follow the metadata
pub const DEFAULT_OFFSET_WIDTH: i32 = 4;
pub const DEFAULT_ALIGN_POW: i32 = 3;
pub const DEFAULT_NUM_BUCKETS: i64 = 1_048_583;
pub const DEFAULT_FBP_CAPACITY: i32 = 2048;
const RECORD_MUTEX_NUM_SLOTS: i32 = 256;
pub const OPAQUE_METADATA_SIZE: usize = 64;
const RECORD_MAGIC_VOID: u8 = 0xC0;
const RECORD_MAGIC_SET: u8 = 0x80;
const RECORD_MAGIC_REMOVE: u8 = 0x40;
const RECORD_MAGIC_ADD: u8 = 0x00;
const PADDING_TOP_MAGIC: u8 = 0xDD;
const CLOSURE_FLAG_CLOSE: u8 = 1;
const PKG_MAJOR_VERSION: u8 = 1;
const PKG_MINOR_VERSION: u8 = 0;
const STATIC_FLAG_UPDATE_IN_PLACE: u8 = 1 << 0;
const STATIC_FLAG_UPDATE_APPENDING: u8 = 1 << 1;
const STATIC_FLAG_RECORD_CRC_8: u8 = 1 << 2;
const STATIC_FLAG_RECORD_CRC_16: u8 = 1 << 3;
const STATIC_FLAG_RECORD_CRC_32: u8 = (1 << 2) | (1 << 3);
const STATIC_FLAG_RECORD_COMP_ZLIB: u8 = 1 << 4;
const STATIC_FLAG_RECORD_COMP_ZSTD: u8 = 1 << 5;
const STATIC_FLAG_RECORD_COMP_LZ4: u8 = (1 << 4) | (1 << 5);
const STATIC_FLAG_RECORD_COMP_LZMA: u8 = 1 << 6;
const STATIC_FLAG_RECORD_COMP_RC4: u8 = (1 << 6) | (1 << 4);
const STATIC_FLAG_RECORD_COMP_AES: u8 = (1 << 6) | (1 << 5);
const STATIC_FLAG_RECORD_COMP_EXTRA: u8 = (1 << 4) | (1 << 5) | (1 << 6);
const MIN_OFFSET_WIDTH: i32 = 3;
const MAX_OFFSET_WIDTH: i32 = 6;
const MAX_ALIGN_POW: i32 = 16;
const MAX_NUM_BUCKETS: i64 = 1_099_511_627_689;
pub const DEFAULT_MIN_READ_SIZE: i32 = 48;
const META_MAGIC: []const u8 = "TkrzwHDB\n";

fn crcWidthFromStaticFlags(sf: u8) i32 {
    return switch (sf & STATIC_FLAG_RECORD_CRC_32) {
        STATIC_FLAG_RECORD_CRC_8 => 1,
        STATIC_FLAG_RECORD_CRC_16 => 2,
        STATIC_FLAG_RECORD_CRC_32 => 4,
        else => 0,
    };
}

fn isCompSupportedFromStaticFlags(sf: u8) bool {
    const comp = sf & STATIC_FLAG_RECORD_COMP_EXTRA;
    return comp == 0 or comp == STATIC_FLAG_RECORD_COMP_ZLIB;
}

fn computeRecordCRC(crc_width: i32, key: []const u8, value: []const u8) u32 {
    return switch (crc_width) {
        1 => hash_util.hashCRC8Continuous(value, true, hash_util.hashCRC8Continuous(key, false, 0)),
        2 => hash_util.hashCRC16Continuous(value, true, hash_util.hashCRC16Continuous(key, false, 0)),
        4 => hash_util.hashCRC32Continuous(value, true, hash_util.hashCRC32Continuous(key, false, 0xFFFFFFFF)),
        else => 0,
    };
}

/// Raw DEFLATE compression matching upstream tkrzw::ZLibCompressor(6, METADATA_NONE).
fn compressZlibRaw(allocator: std.mem.Allocator, plain: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(allocator, @max(@as(usize, 64), plain.len + 16));
    defer aw.deinit();
    const win_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(win_buf);
    const comp = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(comp);
    comp.* = try std.compress.flate.Compress.init(&aw.writer, win_buf, .raw, .default);
    try comp.writer.writeAll(plain);
    try comp.finish();
    return try aw.toOwnedSlice();
}

const MAX_DECOMPRESSED_VALUE_SIZE: usize = 256 * 1024 * 1024; // 256 MiB cap against deflate bombs

/// Raw DEFLATE decompression matching upstream tkrzw::ZLibCompressor(6, METADATA_NONE),
/// bounded to MAX_DECOMPRESSED_VALUE_SIZE to prevent OOM on crafted inputs.
fn decompressZlibRaw(allocator: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var in: std.Io.Reader = .fixed(compressed);
    var decomp: std.compress.flate.Decompress = .init(&in, .raw, &.{});
    var total: usize = 0;
    while (true) {
        const remaining = MAX_DECOMPRESSED_VALUE_SIZE - total;
        const n = decomp.reader.stream(&aw.writer, .limited(remaining + 1)) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.BrokenData,
        };
        total += n;
        if (total > MAX_DECOMPRESSED_VALUE_SIZE) return error.BrokenData;
    }
    return try aw.toOwnedSlice();
}

/// Zeroes `[start_off, end_off)` in fixed 64 KiB stack chunks (O(1) memory, never OOMs).
fn zeroFileRange(file: File, io: std.Io, start_off: i64, end_off: i64) Status {
    const zero_chunk: [65536]u8 = @splat(0);
    var off = start_off;
    while (off < end_off) {
        const n: usize = @intCast(@min(end_off - off, @as(i64, zero_chunk.len)));
        const st = file.write(io, off, zero_chunk[0..n]);
        if (!st.isOk()) return st;
        off += @intCast(n);
    }
    return Status.init(.SUCCESS);
}

// ---------------------------------------------------------------------------
// Helper functions
// ---------------------------------------------------------------------------

fn alignUp(value: i64, align_size: i64) i64 {
    return @divTrunc(value + align_size - 1, align_size) * align_size;
}

fn readOffsetWidth(buf: []const u8, offset_width: i32) i64 {
    // Offsets are stored big-endian (network order) in the tkrzw file format.
    var result: i64 = 0;
    const ow: usize = @intCast(offset_width);
    var i: usize = 0;
    while (i < ow) : (i += 1) {
        result = (result << 8) | buf[i];
    }
    return result;
}

fn writeOffsetWidth(buf: []u8, value: i64, offset_width: i32) void {
    // Offsets are stored big-endian (network order) in the tkrzw file format.
    const ow: usize = @intCast(offset_width);
    var i: usize = 0;
    while (i < ow) : (i += 1) {
        buf[i] = @intCast((value >> @intCast((ow - 1 - i) * 8)) & 0xFF);
    }
}

fn computeMagicChecksum(key: []const u8, value: []const u8) u8 {
    var sum: u64 = 11;
    for (key) |b| sum += b;
    for (value) |b| sum += b;
    return @intCast(sum % 61 + 3);
}

fn recordBaseOffset(num_buckets: i64, offset_width: i32, align_pow: i32) i64 {
    const bucket_region_size = num_buckets * @as(i64, offset_width);
    // Official layout: [metadata 128][buckets][... reserved 1024 (FBP 1008 +
    // record header 16) immediately before the record section]. The record
    // section starts at or after 128 + M*W + 1024, aligned to 4096 and 2^P.
    const min_offset = METADATA_SIZE + bucket_region_size + FBP_SECTION_SIZE + RECORD_HEADER_SECTION_SIZE;
    const align_size: i64 = @max(RECORD_BASE_ALIGN, @as(i64, 1) << @intCast(align_pow));
    return alignUp(min_offset, align_size);
}

fn bucketFileOffset(bucket_index: i64, offset_width: i32) i64 {
    return BUCKET_BASE_OFFSET + bucket_index * @as(i64, offset_width);
}

// ---------------------------------------------------------------------------
// Record I/O helpers
// ---------------------------------------------------------------------------

// Decoded record header (minimal — not yet including key/value data)
const RecordHeader = struct {
    magic: u8,
    op_type: u8, // VOID/SET/REMOVE/ADD
    child_offset: i64,
    key_size: u64,
    value_size: u64,
    padding_size: u64,
    crc_value: u32 = 0,
    header_size: usize, // bytes consumed for header (1 + ow + varints + crc_width)
    extra_padding_size: usize, // ps_bytes - 1 (0 for 1-byte padding_size varint)
    whole_size: usize, // total on-disk record footprint (matches official HashRecord::GetWholeSize)
};

fn readRecordHeader(buf: []const u8, offset_width: i32) ?RecordHeader {
    return readRecordHeaderCore(buf, offset_width, 0, false);
}

fn readRecordHeaderWithCRC(buf: []const u8, offset_width: i32, crc_width: i32) ?RecordHeader {
    return readRecordHeaderCore(buf, offset_width, crc_width, false);
}

/// Scanner-only variant for import/restore repair of legacy v0.1.0-zig0.17.1 files
/// that wrote voided records with bare 0xC0 (checksum 0). Header fields after byte 0
/// are intact, so callers can advance by `whole_size` and omit the voided record.
fn readRecordHeaderAllowLegacyVoid(buf: []const u8, offset_width: i32) ?RecordHeader {
    return readRecordHeaderCore(buf, offset_width, 0, true);
}

fn readRecordHeaderAllowLegacyVoidWithCRC(buf: []const u8, offset_width: i32, crc_width: i32) ?RecordHeader {
    return readRecordHeaderCore(buf, offset_width, crc_width, true);
}

fn readRecordHeaderCore(buf: []const u8, offset_width: i32, crc_width: i32, allow_legacy_void: bool) ?RecordHeader {
    if (buf.len < 1) return null;
    const magic = buf[0];
    if ((magic & 0x3F) < 3) {
        if (!(allow_legacy_void and magic == RECORD_MAGIC_VOID)) return null;
    }
    const op_type: u8 = magic & 0xC0;
    const ow: usize = @intCast(offset_width);
    if (buf.len < 1 + ow) return null;
    const child_raw = readOffsetWidth(buf[1 .. 1 + ow], offset_width);
    var rp: usize = 1 + ow;
    var key_size: u64 = 0;
    const ks_bytes = varint.readVarNum(buf[rp..], &key_size);
    if (ks_bytes == 0) return null;
    rp += ks_bytes;
    var value_size: u64 = 0;
    const vs_bytes = varint.readVarNum(buf[rp..], &value_size);
    if (vs_bytes == 0) return null;
    rp += vs_bytes;
    var padding_size: u64 = 0;
    const ps_bytes = varint.readVarNum(buf[rp..], &padding_size);
    if (ps_bytes == 0) return null;
    rp += ps_bytes;
    var crc_value: u32 = 0;
    if (crc_width > 0) {
        const cw: usize = @intCast(crc_width);
        if (buf.len < rp + cw) return null;
        crc_value = @intCast(readOffsetWidth(buf[rp .. rp + cw], crc_width));
        rp += cw;
    }
    // Official tkrzw HashRecord::ReadMetadataKey:
    //   extra_padding_size = ps_bytes - 1;
    //   whole_size = header_size + key_size + value_size + padding_size - extra_padding_size;
    // padding_size counts from a 1-byte baseline varint, so extra varint bytes
    // of padding_size are absorbed out of the trailing padding area.
    const extra_padding_size: u64 = @intCast(ps_bytes - 1);
    if (padding_size < extra_padding_size) return null;
    const s1 = std.math.add(u64, @as(u64, rp), key_size) catch return null;
    const s2 = std.math.add(u64, s1, value_size) catch return null;
    const total_u64 = std.math.add(u64, s2, padding_size - extra_padding_size) catch return null;
    const whole_size = std.math.cast(usize, total_u64) orelse return null;
    return RecordHeader{
        .magic = magic,
        .op_type = op_type,
        .child_offset = child_raw,
        .key_size = key_size,
        .value_size = value_size,
        .padding_size = padding_size,
        .crc_value = crc_value,
        .header_size = rp,
        .extra_padding_size = @intCast(extra_padding_size),
        .whole_size = whole_size,
    };
}

/// Returns true if `padding_size` (encoded in `ps_bytes` bytes) sits in the
/// legacy `8db376c` varint-width-drop window `[128^k - k, 128^k - 1]` where
/// `8db376c`'s two-step padding subtraction reduced a `(k+1)`-byte padding
/// value down to `k` bytes (e.g. `128 -> 127` for `k = 1`).
fn isLegacyVarintDropPadding(padding_size: u64, ps_bytes: usize) bool {
    if (ps_bytes == 0 or ps_bytes > 8) return false;
    const max_k: u64 = (@as(u64, 1) << @intCast(7 * ps_bytes)) - 1;
    const min_drop: u64 = max_k + 1 - @as(u64, @intCast(ps_bytes));
    return padding_size >= min_drop and padding_size <= max_k;
}

/// Validates whether `next_off` is EOF or the start of a structurally valid
/// HashDBM record (non-zero magic with valid checksum range for non-VOID ops,
/// parseable header, in-bounds payload and child offset, and `PADDING_TOP_MAGIC`
/// at the start of any non-empty trailing padding).
fn isValidNextBoundary(
    file: File,
    io: std.Io,
    next_off: i64,
    end_offset: i64,
    offset_width: i32,
    align_pow: i32,
    crc_width: i32,
) bool {
    if (next_off == end_offset) return true;
    if (next_off < 0 or next_off > end_offset) return false;

    const avail: i64 = end_offset - next_off;
    const read_n: usize = @intCast(@min(64, avail));
    if (read_n == 0) return false;

    var buf: [64]u8 = undefined;
    if (!file.read(io, next_off, buf[0..read_n]).isOk()) return false;
    // Zero-filled padding tail is never a valid record magic byte.
    if (buf[0] == 0) return false;

    const cand = readRecordHeaderWithCRC(buf[0..read_n], offset_width, crc_width) orelse return false;
    if (cand.whole_size == 0) return false;
    // Non-VOID records always store checksum in 3..63 (`sum % 61 + 3`).
    if (cand.op_type != RECORD_MAGIC_VOID and (cand.magic & 0x3F) < 3) return false;

    // Payload must fit within file bounds.
    const p1 = std.math.add(u64, @as(u64, cand.header_size), cand.key_size) catch return false;
    const payload_u64 = std.math.add(u64, p1, cand.value_size) catch return false;
    const payload_i64 = std.math.cast(i64, payload_u64) orelse return false;
    const payload_end = std.math.add(i64, next_off, payload_i64) catch return false;
    if (payload_end > end_offset) return false;

    // Decoded child offset must be 0 or point strictly before EOF.
    const shift: u6 = @intCast(@max(0, align_pow));
    if (cand.child_offset < 0) return false;
    const child_res = @shlWithOverflow(@as(u64, @intCast(cand.child_offset)), shift);
    if (child_res[1] != 0) return false;
    const child_i64 = std.math.cast(i64, child_res[0]) orelse return false;
    if (child_i64 >= end_offset) return false;

    // If the candidate record has trailing padding bytes, the first trailing
    // padding byte must be PADDING_TOP_MAGIC (0xDD).
    if (cand.padding_size > cand.extra_padding_size) {
        if (payload_end >= end_offset) return false;
        var pad_top: [1]u8 = undefined;
        if (!file.read(io, payload_end, &pad_top).isOk()) return false;
        if (pad_top[0] != PADDING_TOP_MAGIC) return false;
    }

    return true;
}

/// Checks that every byte in `[start_off, start_off + len)` is `0x00`
/// (as guaranteed for the tail of a legacy `8db376c` padded slot).
fn rangeIsAllZero(file: File, io: std.Io, start_off: i64, len: usize) bool {
    if (len == 0 or len > 16) return false;
    var buf: [16]u8 = undefined;
    if (!file.read(io, start_off, buf[0..len]).isOk()) return false;
    for (buf[0..len]) |b| {
        if (b != 0) return false;
    }
    return true;
}

/// Resolves the true on-disk record footprint for official-format records
/// (`fe528af` / upstream tkrzw) and the single supported legacy format: files
/// written by `tkrzw-zig` commit `8db376c`, whose `padding_size` varint used a
/// two-step subtraction producing either `+ extra_padding_size` (multi-byte
/// padding) or `+ ps_bytes` (varint-width-drop boundary, e.g. `128 -> 127`).
///
/// Supported legacy set: `8db376c` files only (relies on `8db376c`'s zero-filled
/// trailing padding bytes and validated next-record boundaries; not a general
/// claim of compatibility with arbitrary corrupted or third-party formats).
///
/// Always prefers the official stride whenever it is aligned and lands on a
/// validated record boundary (or EOF) so valid official records (including ADD
/// records whose top two magic bits are 0x00) are never skipped.
///
/// Fast path: before performing any file I/O, checks whether any legacy delta
/// can even produce an aligned in-bounds slot. For official files with
/// `align_pow >= 1`, `official` is already aligned while `official + delta`
/// (with `1 <= delta < align_size`) is never aligned, so official scans pay
/// zero extra preads.
fn resolveRecordWholeSize(
    file: File,
    io: std.Io,
    record_offset: i64,
    end_offset: i64,
    offset_width: i32,
    align_pow: i32,
    hdr: RecordHeader,
) usize {
    return resolveRecordWholeSizeWithCRC(file, io, record_offset, end_offset, offset_width, align_pow, 0, hdr);
}

fn resolveRecordWholeSizeWithCRC(
    file: File,
    io: std.Io,
    record_offset: i64,
    end_offset: i64,
    offset_width: i32,
    align_pow: i32,
    crc_width: i32,
    hdr: RecordHeader,
) usize {
    const official = hdr.whole_size;
    if (crc_width != 0) return official; // legacy 8db376c never wrote CRC records
    const ps_bytes: usize = hdr.extra_padding_size + 1;
    const has_multi_legacy = hdr.extra_padding_size > 0;
    const has_drop_legacy = isLegacyVarintDropPadding(hdr.padding_size, ps_bytes);
    if (!has_multi_legacy and !has_drop_legacy) return official;

    const shift: u6 = @intCast(@max(0, align_pow));
    const align_size: usize = @as(usize, 1) << shift;

    // Collect aligned, in-bounds legacy candidates before doing any file I/O.
    // On official files with align_pow >= 4 (and all realistic align_pow >= 1
    // records), `official % align_size == 0` while `delta < align_size`, so no
    // candidate is aligned and we return immediately with zero extra preads.
    const raw_deltas = [_]?usize{
        if (has_multi_legacy) hdr.extra_padding_size else null,
        if (has_drop_legacy) ps_bytes else null,
    };
    const Candidate = struct { delta: usize, cand_whole: usize, next_cand: i64 };
    var candidates: [2]?Candidate = .{ null, null };
    var has_candidate = false;
    for (raw_deltas, 0..) |maybe_delta, idx| {
        const delta = maybe_delta orelse continue;
        const cand_whole = std.math.add(usize, official, delta) catch continue;
        if ((cand_whole % align_size) != 0) continue;
        const cand_i64 = std.math.cast(i64, cand_whole) orelse continue;
        const next_cand = std.math.add(i64, record_offset, cand_i64) catch continue;
        if (next_cand > end_offset) continue;
        candidates[idx] = .{ .delta = delta, .cand_whole = cand_whole, .next_cand = next_cand };
        has_candidate = true;
    }
    if (!has_candidate) return official;

    const official_i64 = std.math.cast(i64, official) orelse return official;
    const next_official = std.math.add(i64, record_offset, official_i64) catch return official;

    // Prefer official stride whenever it is aligned and lands on EOF or a valid record.
    if ((official % align_size) == 0 and
        isValidNextBoundary(file, io, next_official, end_offset, offset_width, align_pow, crc_width))
    {
        return official;
    }

    // Check aligned legacy candidates: multi-byte padding (+ extra_padding_size)
    // and varint-width-drop (+ ps_bytes, e.g. 128 -> 127).
    for (candidates) |maybe_cand| {
        const cand = maybe_cand orelse continue;
        if (!rangeIsAllZero(file, io, next_official, cand.delta)) continue;
        if (isValidNextBoundary(file, io, cand.next_cand, end_offset, offset_width, align_pow, crc_width)) {
            return cand.cand_whole;
        }
    }

    return official;
}

// Compute child_offset from raw stored value and align_pow.
fn decodeChildOffset(raw: i64, align_pow: i32) i64 {
    return raw << @intCast(align_pow);
}

fn encodeOffset(offset: i64, align_pow: i32) i64 {
    return offset >> @intCast(align_pow);
}

// True when `list` contains a slice equal to `needle`.
fn listContains(list: []const []u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

// Sort a key list lexicographically and drop adjacent duplicates,
// freeing the dropped slices — the semantics of std::set<std::string>.
fn sortAndDedupeKeys(allocator: std.mem.Allocator, keys: *std.ArrayListUnmanaged([]u8)) !void {
    std.mem.sort([]u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var write: usize = 0;
    var read: usize = 0;
    while (read < keys.items.len) {
        if (write > 0 and std.mem.eql(u8, keys.items[write - 1], keys.items[read])) {
            allocator.free(keys.items[read]);
        } else {
            keys.items[write] = keys.items[read];
            write += 1;
        }
        read += 1;
    }
    keys.shrinkRetainingCapacity(write);
}

// ---------------------------------------------------------------------------
// Header save/load
// ---------------------------------------------------------------------------

fn saveMetadata(
    io: std.Io,
    file: File,
    cyclic_magic: *u8,
    static_flags: u8,
    offset_width: i32,
    align_pow: i32,
    num_buckets: i64,
    num_records: i64,
    eff_data_size: i64,
    file_size: i64,
    timestamp: i64,
    db_type: i32,
    opaque_metadata: []const u8,
    finish: bool,
) Status {
    cyclic_magic.* +%= 1;

    var buf: [METADATA_SIZE]u8 = @splat(0);
    @memcpy(buf[0..9], META_MAGIC);
    buf[9] = cyclic_magic.*;
    buf[10] = 1; // pkg_major
    buf[11] = 0; // pkg_minor
    buf[12] = static_flags;
    buf[13] = @intCast(offset_width);
    buf[14] = @intCast(align_pow);
    buf[15] = if (finish) CLOSURE_FLAG_CLOSE else 0;

    // num_buckets at offset 16 (8 bytes LE)
    std.mem.writeInt(i64, buf[16..24], num_buckets, .big);
    // num_records at offset 24
    std.mem.writeInt(i64, buf[24..32], num_records, .big);
    // eff_data_size at offset 32
    std.mem.writeInt(i64, buf[32..40], eff_data_size, .big);
    // file_size at offset 40
    std.mem.writeInt(i64, buf[40..48], file_size, .big);
    // timestamp at offset 48
    std.mem.writeInt(i64, buf[48..56], timestamp, .big);
    // db_type at offset 56 (2 bytes LE)
    std.mem.writeInt(i16, buf[56..58], @intCast(db_type), .big);
    // opaque_metadata at offset 62 (64 bytes)
    const om_len = @min(opaque_metadata.len, OPAQUE_METADATA_SIZE);
    @memcpy(buf[62 .. 62 + om_len], opaque_metadata[0..om_len]);
    // cyclic_magic_back at offset 127
    buf[127] = cyclic_magic.*;

    return file.write(io, 0, &buf);
}

fn loadMetadata(
    io: std.Io,
    file: File,
    static_flags: *u8,
    offset_width: *i32,
    align_pow: *i32,
    num_buckets: *i64,
    num_records: *i64,
    eff_data_size: *i64,
    file_size_out: *i64,
    timestamp: *i64,
    db_type: *i32,
    opaque_metadata: []u8,
    cyclic_magic: *u8,
    closure_flags: *u8,
    auto_restored: *bool,
) Status {
    var buf: [METADATA_SIZE]u8 = undefined;
    const st = file.read(io, 0, &buf);
    if (!st.isOk()) return st;

    if (!std.mem.eql(u8, buf[0..9], META_MAGIC)) {
        return Status.initMsg(.BROKEN_DATA_ERROR, "bad magic");
    }
    cyclic_magic.* = buf[9];
    // buf[10] = pkg_major, buf[11] = pkg_minor
    static_flags.* = buf[12];
    offset_width.* = buf[13];
    align_pow.* = buf[14];
    const closure_flags_val: u8 = buf[15];
    closure_flags.* = closure_flags_val;
    auto_restored.* = (closure_flags_val & CLOSURE_FLAG_CLOSE) == 0;

    num_buckets.* = std.mem.readInt(i64, buf[16..24], .big);
    num_records.* = std.mem.readInt(i64, buf[24..32], .big);
    eff_data_size.* = std.mem.readInt(i64, buf[32..40], .big);
    file_size_out.* = std.mem.readInt(i64, buf[40..48], .big);
    timestamp.* = std.mem.readInt(i64, buf[48..56], .big);
    db_type.* = std.mem.readInt(i16, buf[56..58], .big);

    const om_copy = @min(opaque_metadata.len, OPAQUE_METADATA_SIZE);
    @memcpy(opaque_metadata[0..om_copy], buf[62 .. 62 + om_copy]);

    return Status.init(.SUCCESS);
}

// ---------------------------------------------------------------------------
// Iterator impl (forward declaration)
// ---------------------------------------------------------------------------

const HashDBMIteratorImpl = struct {
    dbm: ?*HashDBMImpl,
    // Next bucket whose keys have not been loaded yet; -1 = exhausted.
    bucket_index: i64,
    // Keys of the current batch (one bucket's live records), sorted
    // lexicographically and deduplicated — mirroring the official
    // std::set<std::string> keys_. keys[0] is the record the iterator
    // is positioned at.
    keys: std.ArrayListUnmanaged([]u8) = .empty,
    allocator: std.mem.Allocator,

    fn clearKeys(iter: *HashDBMIteratorImpl) void {
        for (iter.keys.items) |k| iter.allocator.free(k);
        iter.keys.clearRetainingCapacity();
    }
};

// ---------------------------------------------------------------------------
// HashDBMImpl
// ---------------------------------------------------------------------------

/// Test hook, null outside tests. The iterator functions behind
/// HashDBM.Cursor (iterFirst, iterJump, iterNext, iterProcess, iterGet) call
/// it on entry, so a test can check which database locks a cursor call holds
/// while it works.
var iter_entry_hook: ?*const fn (impl: *HashDBMImpl) void = null;

fn atIteratorEntry(impl: *HashDBMImpl) void {
    if (@import("builtin").is_test) {
        if (iter_entry_hook) |hook| hook(impl);
    }
}

const HashDBMImpl = struct {
    allocator: std.mem.Allocator,
    file: file_mod.File,
    open: bool = false,
    writable: bool = false,
    healthy: bool = false,
    auto_restored: bool = false,
    open_options: file_mod.OpenOptions = .{},
    path: std.ArrayListUnmanaged(u8) = .empty,
    // Default update mode is in-place, matching official tkrzw; its OpenImpl
    // rejects a static_flags of 0 as "invalid static flags", so fresh files
    // must be created with the in-place flag set.
    static_flags: u8 = STATIC_FLAG_UPDATE_IN_PLACE,
    crc_width: i32 = 0,
    offset_width: i32 = DEFAULT_OFFSET_WIDTH,
    align_pow: i32 = DEFAULT_ALIGN_POW,
    num_buckets: i64 = DEFAULT_NUM_BUCKETS,
    num_records: std.atomic.Value(i64),
    eff_data_size: std.atomic.Value(i64),
    file_size: i64 = 0,
    timestamp: i64 = 0,
    db_type: i32 = 0,
    opaque_metadata: [OPAQUE_METADATA_SIZE]u8 = @splat(0),
    record_base: i64 = 0,
    update_logger: ?*dbm_mod.UpdateLogger = null,
    iterators: std.ArrayListUnmanaged(*HashDBMIteratorImpl) = .empty,
    mutex: std.Io.RwLock = .init,
    lock_timeout_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),
    record_mutex: thread_util.HashMutex,
    cyclic_magic: u8 = 0,
    closure_flags: u8 = 0,

    fn lockPolicy(self: *const HashDBMImpl, io: std.Io) thread_util.LockPolicy {
        return thread_util.LockPolicy.fromTimeoutNs(io, self.lock_timeout_ns.load(.monotonic));
    }

    fn isZlib(self: *const HashDBMImpl) bool {
        return (self.static_flags & STATIC_FLAG_RECORD_COMP_EXTRA) == STATIC_FLAG_RECORD_COMP_ZLIB;
    }

    fn init(file: file_mod.File, num_buckets_hint: i64, align_pow_hint: i32, allocator: std.mem.Allocator) !*HashDBMImpl {
        const nb = if (num_buckets_hint > 0)
            hash_util.getHashBucketSize(@min(num_buckets_hint, MAX_NUM_BUCKETS))
        else
            DEFAULT_NUM_BUCKETS;
        const ap = if (align_pow_hint >= 0) align_pow_hint else DEFAULT_ALIGN_POW;
        const self = try allocator.create(HashDBMImpl);
        errdefer allocator.destroy(self);
        const rm = try thread_util.HashMutex.init(
            RECORD_MUTEX_NUM_SLOTS,
            nb,
            hash_util.primaryHash,
            allocator,
        );
        self.* = HashDBMImpl{
            .allocator = allocator,
            .file = file,
            .num_records = std.atomic.Value(i64).init(0),
            .eff_data_size = std.atomic.Value(i64).init(0),
            .num_buckets = nb,
            .align_pow = ap,
            .record_mutex = rm,
        };
        return self;
    }

    /// As C++ HashDBMImpl::CancelIterators: unposition every live cursor but keep
    /// it registered, so it stays usable (first/jump) after clear, rebuild or a
    /// close followed by a reopen. Only deinit, which frees the DBM, orphans them.
    fn cancelIterators(self: *HashDBMImpl) void {
        for (self.iterators.items) |iter| {
            iter.bucket_index = -1;
            iter.clearKeys();
        }
    }

    fn deinit(self: *HashDBMImpl, io: std.Io) void {
        if (self.open) {
            _ = self.closeImplWithPolicy(io, .blocking);
        }
        // Orphan iterators.
        for (self.iterators.items) |iter| {
            iter.dbm = null;
        }
        self.iterators.deinit(self.allocator);
        self.path.deinit(self.allocator);
        self.record_mutex.deinit();
        self.file.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn openImpl(self: *HashDBMImpl, io: std.Io, path: []const u8, writable: bool, options: file_mod.OpenOptions, params_opt: ?HashDBM.TuningParameters) Status {
        thread_util.acquireRwLock(&self.mutex, io, self.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);

        if (self.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "already open");
        }

        const restore_mode_arg: i32 = if (params_opt) |p| p.restore_mode else 0;
        if (params_opt) |params| {
            if (params.num_buckets >= 0) {
                self.num_buckets = hash_util.getHashBucketSize(@min(params.num_buckets, MAX_NUM_BUCKETS));
            }
            if (params.align_pow >= 0) {
                self.align_pow = @min(params.align_pow, MAX_ALIGN_POW);
            }
            if (params.offset_width >= 0) {
                self.offset_width = @min(@max(params.offset_width, MIN_OFFSET_WIDTH), MAX_OFFSET_WIDTH);
            }
            var sf: u8 = switch (params.update_mode) {
                .appending => STATIC_FLAG_UPDATE_APPENDING,
                .in_place, .default => STATIC_FLAG_UPDATE_IN_PLACE,
            };
            sf |= switch (params.record_crc_mode) {
                .crc_8 => STATIC_FLAG_RECORD_CRC_8,
                .crc_16 => STATIC_FLAG_RECORD_CRC_16,
                .crc_32 => STATIC_FLAG_RECORD_CRC_32,
                .default, .none => 0,
            };
            sf |= switch (params.record_comp_mode) {
                .zlib => STATIC_FLAG_RECORD_COMP_ZLIB,
                .zstd => STATIC_FLAG_RECORD_COMP_ZSTD,
                .lz4 => STATIC_FLAG_RECORD_COMP_LZ4,
                .lzma => STATIC_FLAG_RECORD_COMP_LZMA,
                .rc4 => STATIC_FLAG_RECORD_COMP_RC4,
                .aes => STATIC_FLAG_RECORD_COMP_AES,
                .default, .none => 0,
            };
            self.static_flags = sf;
        }

        const st_open = self.file.open(io, path, writable, options);
        if (!st_open.isOk()) return st_open;

        const file_sz = self.file.getSizeSimple();
        var is_healthy: bool = true;
        var is_auto_restored: bool = false;
        if (file_sz < METADATA_SIZE) {
            // New file — write initial metadata + FBP + bucket array.
            if (!writable) {
                _ = self.file.close(io);
                return Status.initMsg(.BROKEN_DATA_ERROR, "new file opened read-only");
            }
            if (!isCompSupportedFromStaticFlags(self.static_flags)) {
                _ = self.file.close(io);
                return Status.initMsg(.NOT_IMPLEMENTED_ERROR, "unsupported compression");
            }
            self.crc_width = crcWidthFromStaticFlags(self.static_flags);
            self.record_mutex.rehash(self.num_buckets);
            const ts_i64: i64 = std.Io.Clock.real.now(io).toMicroseconds();
            self.timestamp = ts_i64;
            self.num_records.store(0, .release);
            self.eff_data_size.store(0, .release);
            const rb = recordBaseOffset(self.num_buckets, self.offset_width, self.align_pow);
            self.record_base = rb;
            self.file_size = rb;
            self.closure_flags = CLOSURE_FLAG_CLOSE;

            // Write header.
            var cm: u8 = 0;
            const st_meta = saveMetadata(
                io,
                self.file,
                &cm,
                self.static_flags,
                self.offset_width,
                self.align_pow,
                self.num_buckets,
                0,
                0,
                rb,
                ts_i64,
                self.db_type,
                &self.opaque_metadata,
                false,
            );
            if (!st_meta.isOk()) {
                _ = self.file.close(io);
                return st_meta;
            }
            self.cyclic_magic = cm;

            // Zero the bucket array and the reserved gap in fixed 64 KiB chunks first —
            // the FBP and record-header sections below live inside that range and must
            // be written AFTER the fill (official InitializeBuckets order).
            const st_zero = zeroFileRange(self.file, io, BUCKET_BASE_OFFSET, rb);
            if (!st_zero.isOk()) {
                _ = self.file.close(io);
                return st_zero;
            }

            // Write FBP section (zeros) — the 1008 bytes immediately before
            // the record header section at the end of the reserved gap.
            var fbp_buf: [FBP_SECTION_SIZE]u8 = @splat(0);
            const st_fbp = self.file.write(io, rb - FBP_SECTION_SIZE - RECORD_HEADER_SECTION_SIZE, &fbp_buf);
            if (!st_fbp.isOk()) {
                _ = self.file.close(io);
                return st_fbp;
            }

            // Write the record header section ("TkrzwREC\n" + flags), used by
            // official tkrzw to recover records if the main header is broken.
            var rec_hdr: [RECORD_HEADER_SECTION_SIZE]u8 = @splat(0);
            @memcpy(rec_hdr[0..9], RECORD_HEADER_MAGIC);
            rec_hdr[9] = self.static_flags;
            rec_hdr[10] = @intCast(self.offset_width);
            rec_hdr[11] = @intCast(self.align_pow);
            const st_rhdr = self.file.write(io, rb - RECORD_HEADER_SECTION_SIZE, &rec_hdr);
            if (!st_rhdr.isOk()) {
                _ = self.file.close(io);
                return st_rhdr;
            }

            // Truncate to record_base to set logical_size so appends start at the right offset.
            const st_trunc_init = self.file.truncate(io, rb);
            if (!st_trunc_init.isOk()) {
                _ = self.file.close(io);
                return st_trunc_init;
            }
        } else {
            // Existing file — load metadata.
            var auto_restored_flag: bool = false;
            var nr: i64 = 0;
            var eds: i64 = 0;
            var fsz: i64 = 0;
            var ts: i64 = 0;
            const st_load = loadMetadata(
                io,
                self.file,
                &self.static_flags,
                &self.offset_width,
                &self.align_pow,
                &self.num_buckets,
                &nr,
                &eds,
                &fsz,
                &ts,
                &self.db_type,
                &self.opaque_metadata,
                &self.cyclic_magic,
                &self.closure_flags,
                &auto_restored_flag,
            );
            if (!st_load.isOk()) {
                _ = self.file.close(io);
                return st_load;
            }
            const update_bits = self.static_flags & (STATIC_FLAG_UPDATE_IN_PLACE | STATIC_FLAG_UPDATE_APPENDING);
            if (update_bits == 0 or update_bits == (STATIC_FLAG_UPDATE_IN_PLACE | STATIC_FLAG_UPDATE_APPENDING)) {
                _ = self.file.close(io);
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid static flags");
            }
            if (!isCompSupportedFromStaticFlags(self.static_flags)) {
                _ = self.file.close(io);
                return Status.initMsg(.NOT_IMPLEMENTED_ERROR, "unsupported compression");
            }
            if (self.offset_width < MIN_OFFSET_WIDTH or self.offset_width > MAX_OFFSET_WIDTH) {
                _ = self.file.close(io);
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid offset width");
            }
            if (self.align_pow < 0 or self.align_pow > MAX_ALIGN_POW) {
                _ = self.file.close(io);
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid alignment power");
            }
            if (self.num_buckets < 1 or self.num_buckets > MAX_NUM_BUCKETS) {
                _ = self.file.close(io);
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid number of buckets");
            }
            if (nr < 0 or eds < 0 or fsz < METADATA_SIZE) {
                _ = self.file.close(io);
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid header counters");
            }
            self.crc_width = crcWidthFromStaticFlags(self.static_flags);
            self.num_records.store(nr, .release);
            self.eff_data_size.store(eds, .release);
            self.timestamp = ts;
            self.record_base = recordBaseOffset(self.num_buckets, self.offset_width, self.align_pow);
            // Actual file size from OS.
            const act_file_size = self.file.getSizeSimple();
            if (act_file_size < self.record_base) {
                _ = self.file.close(io);
                return Status.initMsg(.BROKEN_DATA_ERROR, "file smaller than record_base");
            }
            self.file_size = act_file_size;
            // Update HashMutex num_buckets in case it differs from init hint.
            self.record_mutex.rehash(self.num_buckets);

            is_healthy = (self.closure_flags & CLOSURE_FLAG_CLOSE) != 0 and fsz >= self.record_base;
            if (fsz != act_file_size) {
                is_healthy = false;
            }

            if (writable) {
                const restore_mode = restore_mode_arg & 0xffff;
                if (is_healthy) {
                    // Mark file as open on disk (closure_flags = 0), matching upstream OpenImpl.
                    var cm = self.cyclic_magic;
                    const st_mark = saveMetadata(
                        io,
                        self.file,
                        &cm,
                        self.static_flags,
                        self.offset_width,
                        self.align_pow,
                        self.num_buckets,
                        nr,
                        eds,
                        act_file_size,
                        ts,
                        self.db_type,
                        &self.opaque_metadata,
                        false,
                    );
                    if (!st_mark.isOk()) {
                        _ = self.file.close(io);
                        return st_mark;
                    }
                    self.cyclic_magic = cm;
                } else if (restore_mode == @backingInt(HashDBM.RestoreMode.restore_read_only)) {
                    is_healthy = false;
                    is_auto_restored = false;
                } else if (restore_mode == @backingInt(HashDBM.RestoreMode.restore_noop)) {
                    is_healthy = true;
                    self.closure_flags |= CLOSURE_FLAG_CLOSE;
                    is_auto_restored = false;
                } else {
                    // Writable open of an unclosed file with restore enabled — mirror upstream HashDBMImpl::Open.
                    const restore_options = restore_mode_arg & 0x7fff0000;
                    const no_shortcuts = (restore_options & HashDBM.RESTORE_NO_SHORTCUTS) != 0;
                    const in_place = (self.static_flags & STATIC_FLAG_UPDATE_IN_PLACE) != 0;
                    var shortcut_ok = false;

                    if (!no_shortcuts and !in_place and fsz == act_file_size) {
                        // Appending shortcut: file size matches header.
                        is_healthy = true;
                        self.closure_flags |= CLOSURE_FLAG_CLOSE;
                        is_auto_restored = false;
                        shortcut_ok = true;
                    } else if (!no_shortcuts and restore_mode == @backingInt(HashDBM.RestoreMode.restore_default) and
                        in_place and fsz <= act_file_size)
                    {
                        var act_count: i64 = 0;
                        var act_eds: i64 = 0;
                        var null_end: i64 = -1;
                        if (self.validateRecordsRange(io, self.record_base, act_file_size, &null_end, &act_count, &act_eds).isOk()) {
                            self.num_records.store(act_count, .release);
                            self.eff_data_size.store(act_eds, .release);
                            if (null_end > 0) {
                                const st_tr = self.file.truncate(io, null_end);
                                if (!st_tr.isOk()) {
                                    _ = self.file.close(io);
                                    return st_tr;
                                }
                                self.file_size = null_end;
                            }
                            is_healthy = true;
                            self.closure_flags |= CLOSURE_FLAG_CLOSE;
                            is_auto_restored = true;
                            shortcut_ok = true;
                        }
                    }

                    if (shortcut_ok) {
                        var cm = self.cyclic_magic;
                        const st_mark = saveMetadata(
                            io,
                            self.file,
                            &cm,
                            self.static_flags,
                            self.offset_width,
                            self.align_pow,
                            self.num_buckets,
                            self.num_records.load(.acquire),
                            self.eff_data_size.load(.acquire),
                            self.file_size,
                            self.timestamp,
                            self.db_type,
                            &self.opaque_metadata,
                            false,
                        );
                        if (!st_mark.isOk()) {
                            _ = self.file.close(io);
                            return st_mark;
                        }
                        self.cyclic_magic = cm;
                    } else {
                        // Full restore via HashDBM.restoreDatabase + unique temp path + atomic rename.
                        // Keep self.file open/locked during restore and rename (POSIX) so concurrent
                        // writable openers cannot race across the restore/replace window.
                        const nonce: u64 = @as(u64, @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(io).nanoseconds)))) ^ @intFromPtr(self);
                        const tmp_path = std.fmt.allocPrint(self.allocator, "{s}.tmp.restore.{x}", .{ path, nonce }) catch {
                            _ = self.file.close(io);
                            return Status.init(.SYSTEM_ERROR);
                        };
                        defer self.allocator.free(tmp_path);
                        _ = file_mod.removeFile(tmp_path);
                        const end_off: i64 = if (restore_mode == @backingInt(HashDBM.RestoreMode.restore_sync)) 0 else -1;
                        const st_res = HashDBM.restoreDatabase(self.allocator, io, path, tmp_path, end_off, "");
                        if (!st_res.isOk()) {
                            _ = file_mod.removeFile(tmp_path);
                            _ = self.file.close(io);
                            return st_res;
                        }
                        const st_ren = file_mod.renameFile(tmp_path, path);
                        if (!st_ren.isOk()) {
                            _ = file_mod.removeFile(tmp_path);
                            _ = self.file.close(io);
                            return st_ren;
                        }
                        _ = self.file.close(io);
                        const st_reopen = self.file.open(io, path, writable, options);
                        if (!st_reopen.isOk()) return st_reopen;
                        var ar2: bool = false;
                        var nr2: i64 = 0;
                        var eds2: i64 = 0;
                        var fsz2: i64 = 0;
                        var ts2: i64 = 0;
                        const st_reload = loadMetadata(
                            io,
                            self.file,
                            &self.static_flags,
                            &self.offset_width,
                            &self.align_pow,
                            &self.num_buckets,
                            &nr2,
                            &eds2,
                            &fsz2,
                            &ts2,
                            &self.db_type,
                            &self.opaque_metadata,
                            &self.cyclic_magic,
                            &self.closure_flags,
                            &ar2,
                        );
                        if (!st_reload.isOk()) {
                            _ = self.file.close(io);
                            return st_reload;
                        }
                        self.crc_width = crcWidthFromStaticFlags(self.static_flags);
                        self.num_records.store(nr2, .release);
                        self.eff_data_size.store(eds2, .release);
                        self.timestamp = ts2;
                        self.record_base = recordBaseOffset(self.num_buckets, self.offset_width, self.align_pow);
                        self.file_size = self.file.getSizeSimple();
                        self.record_mutex.rehash(self.num_buckets);
                        var cm = self.cyclic_magic;
                        const st_mark = saveMetadata(
                            io,
                            self.file,
                            &cm,
                            self.static_flags,
                            self.offset_width,
                            self.align_pow,
                            self.num_buckets,
                            nr2,
                            eds2,
                            self.file_size,
                            ts2,
                            self.db_type,
                            &self.opaque_metadata,
                            false,
                        );
                        if (!st_mark.isOk()) {
                            _ = self.file.close(io);
                            return st_mark;
                        }
                        self.cyclic_magic = cm;
                        is_healthy = true;
                        is_auto_restored = true;
                    }
                }
            } else {
                // Read-only open never restores and never modifies the file.
                is_auto_restored = false;
            }
        }

        self.path.clearRetainingCapacity();
        self.path.appendSlice(self.allocator, path) catch {
            _ = self.file.close(io);
            return Status.init(.SYSTEM_ERROR);
        };
        self.open = true;
        self.writable = writable;
        self.healthy = is_healthy;
        self.auto_restored = is_auto_restored;
        self.open_options = options;
        return Status.init(.SUCCESS);
    }

    fn closeImpl(self: *HashDBMImpl, io: std.Io) Status {
        return self.closeImplWithPolicy(io, self.lockPolicy(io));
    }

    fn closeImplWithPolicy(self: *HashDBMImpl, io: std.Io, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);

        if (!self.open) {
            return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        }

        var status = Status.init(.SUCCESS);

        if (self.writable and self.healthy) {
            self.file_size = self.file.getSizeSimple();
            var cm = self.cyclic_magic;
            const st_meta = saveMetadata(
                io,
                self.file,
                &cm,
                self.static_flags,
                self.offset_width,
                self.align_pow,
                self.num_buckets,
                self.num_records.load(.acquire),
                self.eff_data_size.load(.acquire),
                self.file_size,
                self.timestamp,
                self.db_type,
                &self.opaque_metadata,
                true,
            );
            self.cyclic_magic = cm;
            status.mergeFrom(st_meta);
        }

        status.mergeFrom(self.file.close(io));

        self.cancelIterators();

        self.open = false;
        self.writable = false;
        self.healthy = false;
        self.path.clearRetainingCapacity();
        return status;
    }

    // Read a bucket value (raw encoded offset; 0 = empty).
    fn readBucket(self: *HashDBMImpl, io: std.Io, bucket_index: i64) !i64 {
        const off = bucketFileOffset(bucket_index, self.offset_width);
        var buf: [8]u8 = undefined;
        const ow: usize = @intCast(self.offset_width);
        const st = self.file.read(io, off, buf[0..ow]);
        if (!st.isOk()) return error.IOError;
        return readOffsetWidth(buf[0..ow], self.offset_width);
    }

    // Write a bucket value.
    fn writeBucket(self: *HashDBMImpl, io: std.Io, bucket_index: i64, raw_offset: i64) !void {
        const off = bucketFileOffset(bucket_index, self.offset_width);
        var buf: [8]u8 = @splat(0);
        writeOffsetWidth(buf[0..@intCast(self.offset_width)], raw_offset, self.offset_width);
        const st = self.file.write(io, off, buf[0..@intCast(self.offset_width)]);
        if (!st.isOk()) return error.IOError;
    }

    // Read child offset field from an existing record.
    fn readChildOffset(self: *HashDBMImpl, io: std.Io, record_offset: i64) !i64 {
        var buf: [8]u8 = undefined;
        const ow: usize = @intCast(self.offset_width);
        const st = self.file.read(io, record_offset + 1, buf[0..ow]);
        if (!st.isOk()) return error.IOError;
        const raw = readOffsetWidth(buf[0..ow], self.offset_width);
        return decodeChildOffset(raw, self.align_pow);
    }

    // Write child offset field in an existing record.
    fn writeChildOffset(self: *HashDBMImpl, io: std.Io, record_offset: i64, child_offset: i64) !void {
        var buf: [8]u8 = @splat(0);
        const raw = encodeOffset(child_offset, self.align_pow);
        writeOffsetWidth(buf[0..@intCast(self.offset_width)], raw, self.offset_width);
        const st = self.file.write(io, record_offset + 1, buf[0..@intCast(self.offset_width)]);
        if (!st.isOk()) return error.IOError;
    }

    // Void a record in place, preserving its valid 6-bit magic checksum so
    // official tkrzw HashRecord::ReadMetadataKey accepts the voided record.
    fn voidRecord(self: *HashDBMImpl, io: std.Io, record_offset: i64, orig_magic: u8) !void {
        const chk: u8 = orig_magic & 0x3F;
        const void_magic: u8 = RECORD_MAGIC_VOID | (if (chk >= 3) chk else 3);
        const st = self.file.write(io, record_offset, &[_]u8{void_magic});
        if (!st.isOk()) return error.IOError;
    }

    // Read and parse a full record from file at record_offset.
    // Returns record header + allocates key and value slices.
    const FullRecord = struct {
        header: RecordHeader,
        key: []u8,
        value: []u8,
        raw_value_size: usize,
        allocator: std.mem.Allocator,

        fn deinit(self: *FullRecord) void {
            self.allocator.free(self.key);
            self.allocator.free(self.value);
        }
    };

    // Read just the record header from file at record_offset without allocating key/value.
    fn readRecordHeaderFromFile(self: *HashDBMImpl, io: std.Io, record_offset: i64) !RecordHeader {
        const file_sz = self.file.getSizeSimple();
        if (record_offset < 0 or record_offset >= file_sz) return error.IOError;
        var hdr_buf: [64]u8 = undefined;
        const avail: i64 = file_sz - record_offset;
        const read_n: usize = @intCast(@min(64, avail));
        const st = self.file.read(io, record_offset, hdr_buf[0..read_n]);
        if (!st.isOk()) return error.IOError;
        return readRecordHeaderWithCRC(hdr_buf[0..read_n], self.offset_width, self.crc_width) orelse error.BrokenData;
    }

    fn readFullRecord(self: *HashDBMImpl, allocator: std.mem.Allocator, io: std.Io, record_offset: i64) !FullRecord {
        const hdr = blk: {
            const hdr_raw = try self.readRecordHeaderFromFile(io, record_offset);
            var h = hdr_raw;
            h.child_offset = decodeChildOffset(hdr_raw.child_offset, self.align_pow);
            break :blk h;
        };

        // Phase 2: bounds-check key + value against remaining file size BEFORE allocating.
        const file_sz = self.file.getSizeSimple();
        const data_start: i64 = record_offset + @as(i64, @intCast(hdr.header_size));
        const key_size: usize = std.math.cast(usize, hdr.key_size) orelse return error.BrokenData;
        const value_size: usize = std.math.cast(usize, hdr.value_size) orelse return error.BrokenData;
        const total_data = std.math.add(usize, key_size, value_size) catch return error.BrokenData;
        if (data_start < 0 or data_start > file_sz or total_data > @as(usize, @intCast(file_sz - data_start))) {
            return error.BrokenData;
        }

        const key = try allocator.alloc(u8, key_size);
        errdefer allocator.free(key);
        const raw_value = try allocator.alloc(u8, value_size);
        errdefer allocator.free(raw_value);

        if (total_data > 0) {
            const data_buf = try allocator.alloc(u8, total_data);
            defer allocator.free(data_buf);
            const st = self.file.read(io, data_start, data_buf);
            if (!st.isOk()) return error.IOError;
            @memcpy(key, data_buf[0..key_size]);
            if (value_size > 0) @memcpy(raw_value, data_buf[key_size..]);
        }

        // Verify magic checksum and extra CRC (when enabled) on non-VOID records.
        if (hdr.op_type != RECORD_MAGIC_VOID) {
            if ((hdr.magic & 0x3F) != computeMagicChecksum(key, raw_value)) {
                return error.BrokenData;
            }
            if (self.crc_width > 0 and hdr.crc_value != computeRecordCRC(self.crc_width, key, raw_value)) {
                return error.BrokenData;
            }
        }

        const is_live_val = (hdr.op_type == RECORD_MAGIC_SET or hdr.op_type == RECORD_MAGIC_ADD);
        const final_value: []u8 = if (is_live_val and self.isZlib()) blk: {
            const decomp = try decompressZlibRaw(allocator, raw_value);
            allocator.free(raw_value);
            break :blk decomp;
        } else raw_value;

        return FullRecord{
            .header = hdr,
            .key = key,
            .value = final_value,
            .raw_value_size = value_size,
            .allocator = allocator,
        };
    }

    // Compute the whole_size of a record given key/value sizes and an ideal_whole_size.
    fn computeWholeSize(self: *HashDBMImpl, key_size: usize, value_size: usize, ideal_whole_size: i64) i64 {
        const base_size: i64 = @intCast(
            1 + @as(usize, @intCast(self.offset_width)) +
                varint.sizeVarNum(key_size) +
                varint.sizeVarNum(value_size) +
                1 + // min 1-byte padding varint
                @as(usize, @intCast(self.crc_width)) +
                key_size + value_size,
        );
        const align_size: i64 = @as(i64, 1) << @intCast(self.align_pow);
        const min_size = @max(base_size, ideal_whole_size);
        return alignUp(min_size, align_size);
    }

    // Write a new record to file (appended). `value` is the already-encoded (on-disk) value bytes.
    // Follows official tkrzw HashRecord::SetData + HashRecord::Write exact padding encoding:
    //   base_size = 1 + ow + sizeVarNum(key) + sizeVarNum(val) + 1 + crc_width + key + val
    //   padding_size = whole_size - base_size
    //   trailing padding bytes = padding_size - sizeVarNum(padding_size) + 1
    fn appendRecord(
        self: *HashDBMImpl,
        io: std.Io,
        op_type: u8,
        child_offset: i64,
        key: []const u8,
        value: []const u8,
        ideal_whole_size: i64,
    ) !i64 {
        const key_vsize = varint.sizeVarNum(key.len);
        const val_vsize = varint.sizeVarNum(value.len);
        const cw: usize = @intCast(self.crc_width);
        const base_size: i64 = @intCast(
            1 + @as(usize, @intCast(self.offset_width)) +
                key_vsize + val_vsize + 1 + cw + key.len + value.len,
        );
        const align_size: i64 = @as(i64, 1) << @intCast(self.align_pow);
        const min_size = @max(base_size, ideal_whole_size);
        const whole_size: i64 = alignUp(min_size, align_size);
        const padding_size: u64 = @intCast(whole_size - base_size);

        // Allocate write buffer.
        const buf = try self.allocator.alloc(u8, @intCast(whole_size));
        defer self.allocator.free(buf);
        @memset(buf, 0);

        // Write magic byte.
        const checksum = computeMagicChecksum(key, value);
        buf[0] = op_type | checksum;

        // Write child offset.
        const raw_child = encodeOffset(child_offset, self.align_pow);
        writeOffsetWidth(buf[1..@intCast(1 + self.offset_width)], raw_child, self.offset_width);

        // Write varints, optional CRC, and data.
        var wp: usize = @intCast(1 + self.offset_width);
        wp += varint.writeVarNum(buf[wp..], key.len);
        wp += varint.writeVarNum(buf[wp..], value.len);
        const pad_vsize = varint.writeVarNum(buf[wp..], padding_size);
        wp += pad_vsize;
        if (cw > 0) {
            const crc_val = computeRecordCRC(self.crc_width, key, value);
            writeOffsetWidth(buf[wp .. wp + cw], @intCast(crc_val), self.crc_width);
            wp += cw;
        }
        @memcpy(buf[wp .. wp + key.len], key);
        wp += key.len;
        @memcpy(buf[wp .. wp + value.len], value);
        wp += value.len;
        const trailing_pad: usize = if (padding_size > 0) @intCast(padding_size - pad_vsize + 1) else 0;
        if (trailing_pad > 0) {
            buf[wp] = PADDING_TOP_MAGIC;
        }
        std.debug.assert(wp + trailing_pad == @as(usize, @intCast(whole_size)));

        // Append to file and get offset.
        var new_off: i64 = 0;
        const st = self.file.append(io, buf, &new_off);
        if (!st.isOk()) return error.IOError;
        return new_off;
    }

    // Rewrite an existing record in-place inside its exact on-disk whole_size slot,
    // matching official tkrzw HashRecord::SetData + HashRecord::Write encoding.
    // `new_value` is the already-encoded (on-disk) value bytes.
    fn updateRecordValueInPlace(
        self: *HashDBMImpl,
        io: std.Io,
        record_offset: i64,
        hdr: RecordHeader,
        whole_size: usize,
        new_padding: u64,
        key: []const u8,
        new_value: []const u8,
    ) !void {
        const buf = try self.allocator.alloc(u8, whole_size);
        defer self.allocator.free(buf);
        @memset(buf, 0);

        const checksum = computeMagicChecksum(key, new_value);
        buf[0] = RECORD_MAGIC_SET | checksum;

        const raw_child = encodeOffset(hdr.child_offset, self.align_pow);
        writeOffsetWidth(buf[1..@intCast(1 + self.offset_width)], raw_child, self.offset_width);

        var wp: usize = @intCast(1 + self.offset_width);
        wp += varint.writeVarNum(buf[wp..], key.len);
        wp += varint.writeVarNum(buf[wp..], new_value.len);
        const pad_vsize = varint.writeVarNum(buf[wp..], new_padding);
        wp += pad_vsize;
        const cw: usize = @intCast(self.crc_width);
        if (cw > 0) {
            const crc_val = computeRecordCRC(self.crc_width, key, new_value);
            writeOffsetWidth(buf[wp .. wp + cw], @intCast(crc_val), self.crc_width);
            wp += cw;
        }
        @memcpy(buf[wp .. wp + key.len], key);
        wp += key.len;
        @memcpy(buf[wp .. wp + new_value.len], new_value);
        wp += new_value.len;
        const trailing_pad: usize = if (new_padding > 0) @intCast(new_padding - pad_vsize + 1) else 0;
        if (trailing_pad > 0) {
            buf[wp] = PADDING_TOP_MAGIC;
        }
        std.debug.assert(wp + trailing_pad == whole_size);

        const st = self.file.write(io, record_offset, buf);
        if (!st.isOk()) return error.IOError;
    }

    // Core process implementation — called with bucket mutex already held.
    fn processImpl(self: *HashDBMImpl, io: std.Io, key: []const u8, proc: anytype, writable: bool, bucket_index: i64) Status {
        const in_place = (self.static_flags & STATIC_FLAG_UPDATE_IN_PLACE) != 0;
        // Read first_offset from bucket.
        const first_raw = self.readBucket(io, bucket_index) catch return Status.init(.SYSTEM_ERROR);
        const first_offset: i64 = if (first_raw == 0) 0 else decodeChildOffset(first_raw, self.align_pow);

        var prev_offset: i64 = 0; // 0 = no prev (head of chain)
        var cur_offset: i64 = first_offset;

        while (cur_offset != 0) {
            var rec = self.readFullRecord(self.allocator, io, cur_offset) catch return Status.init(.SYSTEM_ERROR);
            defer rec.deinit();

            if (rec.header.op_type == RECORD_MAGIC_VOID) {
                // Skip void records (defensive; shouldn't normally appear in live chain).
                cur_offset = rec.header.child_offset;
                continue;
            }

            if (!std.mem.eql(u8, rec.key, key)) {
                // Different key — follow chain.
                prev_offset = cur_offset;
                cur_offset = rec.header.child_offset;
                continue;
            }

            // Found matching key — the first record in the chain decides it.
            const old_is_set = (rec.header.op_type == RECORD_MAGIC_SET or rec.header.op_type == RECORD_MAGIC_ADD);
            if (!old_is_set) {
                // Removal tombstone (appending mode): key is absent.
                // Upstream HashDBMImpl::ProcessImpl always returns SUCCESS after
                // invoking proc.processEmpty; the processor records NOT_FOUND_ERROR
                // when appropriate (e.g. ProcessorGet/ProcessorRemove).
                if (!writable) {
                    _ = proc.processEmpty(key);
                    return Status.init(.SUCCESS);
                }
                const action = proc.processEmpty(key);
                switch (action) {
                    .noop, .remove => return Status.init(.SUCCESS),
                    .set => |new_v| {
                        var comp_buf: ?[]u8 = null;
                        defer if (comp_buf) |b| self.allocator.free(b);
                        const stored_v: []const u8 = if (self.isZlib()) blk: {
                            comp_buf = compressZlibRaw(self.allocator, new_v) catch return Status.init(.SYSTEM_ERROR);
                            break :blk comp_buf.?;
                        } else new_v;

                        const new_child = if (in_place or prev_offset == 0) rec.header.child_offset else first_offset;
                        const new_off = self.appendRecord(io, RECORD_MAGIC_ADD, new_child, key, stored_v, 0) catch
                            return Status.init(.SYSTEM_ERROR);
                        if (in_place and prev_offset != 0) {
                            self.writeChildOffset(io, prev_offset, new_off) catch return Status.init(.SYSTEM_ERROR);
                        } else {
                            const raw_new = encodeOffset(new_off, self.align_pow);
                            self.writeBucket(io, bucket_index, raw_new) catch return Status.init(.SYSTEM_ERROR);
                        }
                        if (in_place) {
                            self.voidRecord(io, cur_offset, rec.header.magic) catch return Status.init(.SYSTEM_ERROR);
                        }
                        _ = self.num_records.fetchAdd(1, .monotonic);
                        _ = self.eff_data_size.fetchAdd(@as(i64, @intCast(key.len + stored_v.len)), .monotonic);
                        if (self.update_logger) |ul| {
                            _ = ul.writeSet(key, new_v);
                        }
                        return Status.init(.SUCCESS);
                    },
                }
            }

            if (!writable) {
                const action = proc.processFull(key, rec.value);
                _ = action; // readonly — noop always
                return Status.init(.SUCCESS);
            }

            const action = proc.processFull(key, rec.value);
            switch (action) {
                .noop => return Status.init(.SUCCESS),
                .remove => {
                    if (in_place) {
                        // Void record and unlink from chain.
                        self.voidRecord(io, cur_offset, rec.header.magic) catch return Status.init(.SYSTEM_ERROR);
                        const child = rec.header.child_offset;
                        if (prev_offset == 0) {
                            const raw_child = if (child == 0) @as(i64, 0) else encodeOffset(child, self.align_pow);
                            self.writeBucket(io, bucket_index, raw_child) catch return Status.init(.SYSTEM_ERROR);
                        } else {
                            self.writeChildOffset(io, prev_offset, child) catch return Status.init(.SYSTEM_ERROR);
                        }
                    } else {
                        // Appending mode: append a REMOVE tombstone at the bucket head.
                        const new_child = if (prev_offset == 0) rec.header.child_offset else first_offset;
                        const new_off = self.appendRecord(io, RECORD_MAGIC_REMOVE, new_child, key, "", 0) catch
                            return Status.init(.SYSTEM_ERROR);
                        const raw_new = encodeOffset(new_off, self.align_pow);
                        self.writeBucket(io, bucket_index, raw_new) catch return Status.init(.SYSTEM_ERROR);
                    }
                    _ = self.num_records.fetchSub(1, .monotonic);
                    const eds_delta: i64 = -@as(i64, @intCast(key.len + rec.raw_value_size));
                    _ = self.eff_data_size.fetchAdd(eds_delta, .monotonic);
                    if (self.update_logger) |ul| {
                        _ = ul.writeRemove(key);
                    }
                    return Status.init(.SUCCESS);
                },
                .set => |new_v| {
                    var comp_buf: ?[]u8 = null;
                    defer if (comp_buf) |b| self.allocator.free(b);
                    const stored_v: []const u8 = if (self.isZlib()) blk: {
                        comp_buf = compressZlibRaw(self.allocator, new_v) catch return Status.init(.SYSTEM_ERROR);
                        break :blk comp_buf.?;
                    } else new_v;

                    if (in_place) {
                        // Check if the updated record fits inside the existing on-disk slot
                        // (resolving legacy 8db376c multi-byte/varint-drop strides only on overwrite).
                        const old_whole_size: usize = resolveRecordWholeSizeWithCRC(
                            self.file,
                            io,
                            cur_offset,
                            self.file.getSizeSimple(),
                            self.offset_width,
                            self.align_pow,
                            self.crc_width,
                            rec.header,
                        );
                        const new_base_size: usize = 1 + @as(usize, @intCast(self.offset_width)) +
                            varint.sizeVarNum(key.len) + varint.sizeVarNum(stored_v.len) + 1 +
                            @as(usize, @intCast(self.crc_width)) +
                            key.len + stored_v.len;
                        if (new_base_size <= old_whole_size) {
                            const new_padding: u64 = @intCast(old_whole_size - new_base_size);
                            self.updateRecordValueInPlace(io, cur_offset, rec.header, old_whole_size, new_padding, key, stored_v) catch
                                return Status.init(.SYSTEM_ERROR);
                        } else {
                            const new_off = self.appendRecord(io, RECORD_MAGIC_SET, rec.header.child_offset, key, stored_v, 0) catch
                                return Status.init(.SYSTEM_ERROR);
                            self.voidRecord(io, cur_offset, rec.header.magic) catch return Status.init(.SYSTEM_ERROR);
                            if (prev_offset == 0) {
                                const raw_new = encodeOffset(new_off, self.align_pow);
                                self.writeBucket(io, bucket_index, raw_new) catch return Status.init(.SYSTEM_ERROR);
                            } else {
                                self.writeChildOffset(io, prev_offset, new_off) catch return Status.init(.SYSTEM_ERROR);
                            }
                        }
                    } else {
                        // Appending mode: append a SET record at the bucket head, never mutating the old record.
                        const new_child = if (prev_offset == 0) rec.header.child_offset else first_offset;
                        const new_off = self.appendRecord(io, RECORD_MAGIC_SET, new_child, key, stored_v, 0) catch
                            return Status.init(.SYSTEM_ERROR);
                        const raw_new = encodeOffset(new_off, self.align_pow);
                        self.writeBucket(io, bucket_index, raw_new) catch return Status.init(.SYSTEM_ERROR);
                    }
                    const eds_delta: i64 = @as(i64, @intCast(stored_v.len)) - @as(i64, @intCast(rec.raw_value_size));
                    _ = self.eff_data_size.fetchAdd(eds_delta, .monotonic);
                    if (self.update_logger) |ul| {
                        _ = ul.writeSet(key, new_v);
                    }
                    return Status.init(.SUCCESS);
                },
            }
        }

        // Key not found — call processEmpty.
        // Upstream HashDBMImpl::ProcessImpl returns SUCCESS after calling processEmpty;
        // processors that require a hit (ProcessorGet, ProcessorRemove) set status themselves.
        if (!writable) {
            const action = proc.processEmpty(key);
            _ = action;
            return Status.init(.SUCCESS);
        }

        const action = proc.processEmpty(key);
        switch (action) {
            .noop, .remove => return Status.init(.SUCCESS),
            .set => |new_v| {
                var comp_buf: ?[]u8 = null;
                defer if (comp_buf) |b| self.allocator.free(b);
                const stored_v: []const u8 = if (self.isZlib()) blk: {
                    comp_buf = compressZlibRaw(self.allocator, new_v) catch return Status.init(.SYSTEM_ERROR);
                    break :blk comp_buf.?;
                } else new_v;

                const new_off = self.appendRecord(io, RECORD_MAGIC_ADD, first_offset, key, stored_v, 0) catch
                    return Status.init(.SYSTEM_ERROR);
                const raw_new = encodeOffset(new_off, self.align_pow);
                self.writeBucket(io, bucket_index, raw_new) catch return Status.init(.SYSTEM_ERROR);
                _ = self.num_records.fetchAdd(1, .monotonic);
                _ = self.eff_data_size.fetchAdd(@as(i64, @intCast(key.len + stored_v.len)), .monotonic);
                if (self.update_logger) |ul| {
                    _ = ul.writeSet(key, new_v);
                }
                return Status.init(.SUCCESS);
            },
        }
    }

    fn process(self: *HashDBMImpl, io: std.Io, key: []const u8, proc: anytype, writable: bool) Status {
        const policy = self.lockPolicy(io);
        thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlockShared(io);
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable and !self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (writable and !self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");
        const bucket_index = (if (writable)
            self.record_mutex.lockOneWithPolicy(key, io, policy)
        else
            self.record_mutex.lockOneSharedWithPolicy(key, io, policy)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer if (writable)
            self.record_mutex.unlockOne(bucket_index)
        else
            self.record_mutex.unlockOneShared(bucket_index);
        return self.processImpl(io, key, proc, writable, bucket_index);
    }

    fn processMulti(
        self: *HashDBMImpl,
        io: std.Io,
        comptime P: type,
        keys: []const []const u8,
        procs: []const *P,
        writable: bool,
    ) Status {
        const policy = self.lockPolicy(io);
        thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlockShared(io);
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable and !self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (writable and !self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        const bucket_indices = if (writable)
            self.record_mutex.lockMultiWithPolicy(keys, self.allocator, io, policy) catch |err| switch (err) {
                error.OutOfMemory => return Status.init(.SYSTEM_ERROR),
                error.WouldBlock, error.TimedOut => |le| return thread_util.lockErrorToStatus(le),
            }
        else
            self.record_mutex.lockMultiSharedWithPolicy(keys, self.allocator, io, policy) catch |err| switch (err) {
                error.OutOfMemory => return Status.init(.SYSTEM_ERROR),
                error.WouldBlock, error.TimedOut => |le| return thread_util.lockErrorToStatus(le),
            };
        defer self.allocator.free(bucket_indices);
        defer if (writable)
            self.record_mutex.unlockMulti(bucket_indices)
        else
            self.record_mutex.unlockMultiShared(bucket_indices);

        var status = Status.init(.SUCCESS);
        for (keys, procs, bucket_indices) |key, proc, bucket_index| {
            const st = self.processImpl(io, key, proc, writable, bucket_index);
            status.mergeFrom(st);
        }
        return status;
    }

    fn processFirst(self: *HashDBMImpl, io: std.Io, proc: anytype, writable: bool) Status {
        const policy = self.lockPolicy(io);
        thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlockShared(io);

        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable and !self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (writable and !self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        // Mirrors official HashDBMImpl::ProcessFirst: buckets ascending;
        // within a bucket, the first live record in chain order.
        var dead_keys: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (dead_keys.items) |k| self.allocator.free(k);
            dead_keys.deinit(self.allocator);
        }

        var bucket_index: i64 = 0;
        while (bucket_index < self.num_buckets) : (bucket_index += 1) {
            // Per-bucket record lock, mirroring the official ScopedHashLock:
            // exclusive for writable processing, shared for read-only, held
            // across the chain walk and the ProcessImpl call.
            const locked = (if (writable)
                self.record_mutex.lockOneByIndexWithPolicy(bucket_index, io, policy)
            else
                self.record_mutex.lockOneSharedByIndexWithPolicy(bucket_index, io, policy)) catch |err|
                return thread_util.lockErrorToStatus(err);
            if (!locked) return Status.init(.SYSTEM_ERROR);
            const st = self.processFirstBucket(io, proc, writable, bucket_index, &dead_keys);
            if (writable) {
                self.record_mutex.unlockOne(bucket_index);
            } else {
                self.record_mutex.unlockOneShared(bucket_index);
            }
            if (st.code != .NOT_FOUND_ERROR) return st;
        }
        return Status.init(.NOT_FOUND_ERROR);
    }

    // Walk one bucket's chain for processFirst with the bucket's record lock
    // held. Returns NOT_FOUND when the bucket has no live record to process.
    fn processFirstBucket(
        self: *HashDBMImpl,
        io: std.Io,
        proc: anytype,
        writable: bool,
        bucket_index: i64,
        dead_keys: *std.ArrayListUnmanaged([]u8),
    ) Status {
        const first_raw = self.readBucket(io, bucket_index) catch
            return Status.init(.SYSTEM_ERROR);
        if (first_raw == 0) return Status.init(.NOT_FOUND_ERROR);
        var cur: i64 = decodeChildOffset(first_raw, self.align_pow);
        while (cur != 0) {
            const hdr = self.readRecordHeaderFromFile(io, cur) catch
                return Status.init(.SYSTEM_ERROR);
            const child = decodeChildOffset(hdr.child_offset, self.align_pow);
            const key = self.readRecordKey(self.allocator, io, cur) catch
                return Status.init(.SYSTEM_ERROR);
            defer self.allocator.free(key);
            if (listContains(dead_keys.items, key)) {
                cur = child;
                continue;
            }
            switch (hdr.op_type) {
                RECORD_MAGIC_SET, RECORD_MAGIC_ADD => {
                    return self.processImpl(io, key, proc, writable, bucket_index);
                },
                RECORD_MAGIC_REMOVE => {
                    const key_copy = self.allocator.dupe(u8, key) catch
                        return Status.init(.SYSTEM_ERROR);
                    dead_keys.append(self.allocator, key_copy) catch {
                        self.allocator.free(key_copy);
                        return Status.init(.SYSTEM_ERROR);
                    };
                },
                else => {},
            }
            cur = child;
        }
        return Status.init(.NOT_FOUND_ERROR);
    }

    fn processEach(self: *HashDBMImpl, io: std.Io, proc: anytype, writable: bool) Status {
        const policy = self.lockPolicy(io);
        thread_util.acquireRwLockShared(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlockShared(io);

        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable and !self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (writable and !self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        // Official ProcessEach holds a ScopedHashLock over all record slots
        // for the entire scan (exclusive when writable), so concurrent
        // single-key process() calls cannot interleave chain mutations.
        if (writable) {
            self.record_mutex.lockAllWithPolicy(io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        } else {
            self.record_mutex.lockAllSharedWithPolicy(io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
        }
        defer {
            if (writable) {
                self.record_mutex.unlockAll();
            } else {
                self.record_mutex.unlockAllShared();
            }
        }

        _ = proc.processEmpty("");

        // Mirrors official HashDBMImpl::ProcessEach. The read-only in-place
        // fast path scans records sequentially from the record base in file
        // order; the other paths walk buckets with per-batch sorted keys.
        if (!writable and (self.static_flags & STATIC_FLAG_UPDATE_IN_PLACE) != 0) {
            const end_offset = self.file.getSizeSimple();
            var offset: i64 = self.record_base;
            while (offset < end_offset) {
                const hdr = self.readRecordHeaderFromFile(io, offset) catch
                    return Status.init(.SYSTEM_ERROR);
                if (hdr.op_type == RECORD_MAGIC_SET or hdr.op_type == RECORD_MAGIC_ADD) {
                    var rec = self.readFullRecord(self.allocator, io, offset) catch
                        return Status.init(.SYSTEM_ERROR);
                    defer rec.deinit();
                    _ = proc.processFull(rec.key, rec.value);
                }
                const step: i64 = std.math.cast(i64, resolveRecordWholeSizeWithCRC(
                    self.file,
                    io,
                    offset,
                    end_offset,
                    self.offset_width,
                    self.align_pow,
                    self.crc_width,
                    hdr,
                )) orelse return Status.init(.BROKEN_DATA_ERROR);
                if (step <= 0) return Status.init(.BROKEN_DATA_ERROR);
                offset = std.math.add(i64, offset, step) catch
                    return Status.init(.BROKEN_DATA_ERROR);
            }
            _ = proc.processEmpty("");
            return Status.init(.SUCCESS);
        }

        var bucket_index: i64 = 0;
        while (bucket_index < self.num_buckets) : (bucket_index += 1) {
            const first_raw = self.readBucket(io, bucket_index) catch
                return Status.init(.SYSTEM_ERROR);
            if (first_raw == 0) continue;

            var dead_keys: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (dead_keys.items) |k| self.allocator.free(k);
                dead_keys.deinit(self.allocator);
            }
            var keys: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (keys.items) |k| self.allocator.free(k);
                keys.deinit(self.allocator);
            }

            var cur: i64 = decodeChildOffset(first_raw, self.align_pow);
            while (cur != 0) {
                const hdr = self.readRecordHeaderFromFile(io, cur) catch
                    return Status.init(.SYSTEM_ERROR);
                const child = decodeChildOffset(hdr.child_offset, self.align_pow);
                const key = self.readRecordKey(self.allocator, io, cur) catch
                    return Status.init(.SYSTEM_ERROR);
                if (listContains(keys.items, key) or listContains(dead_keys.items, key)) {
                    self.allocator.free(key);
                    cur = child;
                    continue;
                }
                switch (hdr.op_type) {
                    RECORD_MAGIC_SET, RECORD_MAGIC_ADD => {
                        if (!writable) {
                            var rec = self.readFullRecord(self.allocator, io, cur) catch
                                return Status.init(.SYSTEM_ERROR);
                            defer rec.deinit();
                            _ = proc.processFull(rec.key, rec.value);
                        }
                        keys.append(self.allocator, key) catch {
                            self.allocator.free(key);
                            return Status.init(.SYSTEM_ERROR);
                        };
                    },
                    RECORD_MAGIC_REMOVE => {
                        dead_keys.append(self.allocator, key) catch {
                            self.allocator.free(key);
                            return Status.init(.SYSTEM_ERROR);
                        };
                    },
                    else => self.allocator.free(key),
                }
                cur = child;
            }

            if (writable and keys.items.len > 0) {
                sortAndDedupeKeys(self.allocator, &keys) catch
                    return Status.init(.SYSTEM_ERROR);
                for (keys.items) |k| {
                    const st = self.processImpl(io, k, proc, true, bucket_index);
                    if (!st.isOk()) return st;
                }
            }
        }

        _ = proc.processEmpty("");
        return Status.init(.SUCCESS);
    }

    fn clearImpl(self: *HashDBMImpl, io: std.Io) Status {
        return self.clearImplWithPolicy(io, self.lockPolicy(io));
    }

    fn clearImplWithPolicy(self: *HashDBMImpl, io: std.Io, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);

        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (!self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        if (self.update_logger) |ul| {
            _ = ul.writeClear();
        }

        self.cancelIterators();

        // Zero bucket array in fixed 64 KiB chunks.
        const st = zeroFileRange(self.file, io, BUCKET_BASE_OFFSET, BUCKET_BASE_OFFSET + self.num_buckets * @as(i64, self.offset_width));
        if (!st.isOk()) return st;

        // Truncate file to record_base.
        const st_trunc = self.file.truncate(io, self.record_base);
        if (!st_trunc.isOk()) return st_trunc;

        self.num_records.store(0, .release);
        self.eff_data_size.store(0, .release);
        self.file_size = self.record_base;
        return Status.init(.SUCCESS);
    }

    fn synchronizeImpl(self: *HashDBMImpl, io: std.Io, hard: bool) Status {
        return self.synchronizeImplWithPolicy(io, hard, self.lockPolicy(io));
    }

    fn synchronizeImplWithPolicy(self: *HashDBMImpl, io: std.Io, hard: bool, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);

        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");

        var status = Status.init(.SUCCESS);
        if (self.writable and !self.healthy) {
            return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");
        }
        if (self.writable) {
            if (self.update_logger) |ul| status.mergeFrom(ul.synchronize(hard));
            self.file_size = self.file.getSizeSimple();
            var cm = self.cyclic_magic;
            const st_meta = saveMetadata(
                io,
                self.file,
                &cm,
                self.static_flags,
                self.offset_width,
                self.align_pow,
                self.num_buckets,
                self.num_records.load(.acquire),
                self.eff_data_size.load(.acquire),
                self.file_size,
                self.timestamp,
                self.db_type,
                &self.opaque_metadata,
                false,
            );
            self.cyclic_magic = cm;
            status.mergeFrom(st_meta);
            if (hard) {
                status.mergeFrom(self.file.synchronize(io, true));
            }
        }
        return status;
    }

    fn rebuildImpl(self: *HashDBMImpl, io: std.Io, params: HashDBM.TuningParameters, skip_broken_records: bool, sync_hard: bool) Status {
        return self.rebuildImplWithPolicy(io, params, skip_broken_records, sync_hard, self.lockPolicy(io));
    }

    fn rebuildImplWithPolicy(self: *HashDBMImpl, io: std.Io, params: HashDBM.TuningParameters, skip_broken_records: bool, sync_hard: bool, policy: thread_util.LockPolicy) Status {
        thread_util.acquireRwLock(&self.mutex, io, policy) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.mutex.unlock(io);

        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (!self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        // Resolve target tuning parameters (matching upstream HashDBMImpl::RebuildImpl).
        const old_in_place = (self.static_flags & STATIC_FLAG_UPDATE_IN_PLACE) != 0;
        const old_is_zlib = self.isZlib();
        const old_ow = self.offset_width;
        const old_ap = self.align_pow;
        const old_cw = self.crc_width;
        const old_rb = self.record_base;
        const end_offset = self.file.getSizeSimple();

        var est_num_records = @max(@as(i64, 0), self.num_records.load(.acquire));
        if (est_num_records < DEFAULT_NUM_BUCKETS) {
            const record_section_size = @max(@as(i64, 0), end_offset - old_rb);
            const est_avg_record_size: i64 = 512;
            est_num_records = @max(est_num_records, @divTrunc(record_section_size, est_avg_record_size));
            est_num_records = @min(est_num_records, DEFAULT_NUM_BUCKETS);
        }
        est_num_records = @min(est_num_records, @divTrunc(MAX_NUM_BUCKETS - 1, 2));

        const new_ow: i32 = if (params.offset_width >= 0)
            @min(@max(params.offset_width, MIN_OFFSET_WIDTH), MAX_OFFSET_WIDTH)
        else
            old_ow;
        const new_ap: i32 = if (params.align_pow >= 0)
            @min(params.align_pow, MAX_ALIGN_POW)
        else
            old_ap;
        const new_nb: i64 = if (params.num_buckets >= 0)
            hash_util.getHashBucketSize(@min(params.num_buckets, MAX_NUM_BUCKETS))
        else
            hash_util.getHashBucketSize(@min(est_num_records * 2 + 1, MAX_NUM_BUCKETS));

        var new_sf: u8 = switch (params.update_mode) {
            .in_place => STATIC_FLAG_UPDATE_IN_PLACE,
            .appending => STATIC_FLAG_UPDATE_APPENDING,
            .default => if (old_in_place) STATIC_FLAG_UPDATE_IN_PLACE else STATIC_FLAG_UPDATE_APPENDING,
        };
        new_sf |= switch (params.record_crc_mode) {
            .default => self.static_flags & STATIC_FLAG_RECORD_CRC_32,
            .none => 0,
            .crc_8 => STATIC_FLAG_RECORD_CRC_8,
            .crc_16 => STATIC_FLAG_RECORD_CRC_16,
            .crc_32 => STATIC_FLAG_RECORD_CRC_32,
        };
        new_sf |= switch (params.record_comp_mode) {
            .default => self.static_flags & STATIC_FLAG_RECORD_COMP_EXTRA,
            .none => 0,
            .zlib => STATIC_FLAG_RECORD_COMP_ZLIB,
            .zstd => STATIC_FLAG_RECORD_COMP_ZSTD,
            .lz4 => STATIC_FLAG_RECORD_COMP_LZ4,
            .lzma => STATIC_FLAG_RECORD_COMP_LZMA,
            .rc4 => STATIC_FLAG_RECORD_COMP_RC4,
            .aes => STATIC_FLAG_RECORD_COMP_AES,
        };
        if (!isCompSupportedFromStaticFlags(new_sf)) {
            return Status.initMsg(.NOT_IMPLEMENTED_ERROR, "unsupported compression");
        }
        const new_cw = crcWidthFromStaticFlags(new_sf);

        // Scan the record section sequentially (O(records) reads instead of O(num_buckets)),
        // keeping the latest live value for each key and honouring REMOVE tombstones
        // and VOID slots (including legacy v0.1.0 bare 0xC0 voids).
        var live_map: std.StringArrayHashMapUnmanaged([]u8) = .{};
        defer {
            var it = live_map.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.allocator.free(entry.value_ptr.*);
            }
            live_map.deinit(self.allocator);
        }

        const align_size: i64 = @as(i64, 1) << @intCast(@as(u6, @intCast(@max(0, old_ap))));
        var offset: i64 = old_rb;
        while (offset < end_offset) {
            var hdr_buf: [64]u8 = undefined;
            const avail: i64 = end_offset - offset;
            const read_n: usize = @intCast(@min(64, avail));
            const st_r = self.file.read(io, offset, hdr_buf[0..read_n]);
            if (!st_r.isOk()) {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return st_r;
            }
            const hdr = readRecordHeaderAllowLegacyVoidWithCRC(hdr_buf[0..read_n], old_ow, old_cw) orelse {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "bad record header in rebuild");
            };
            const whole_size: i64 = std.math.cast(i64, resolveRecordWholeSizeWithCRC(
                self.file,
                io,
                offset,
                end_offset,
                old_ow,
                old_ap,
                old_cw,
                hdr,
            )) orelse {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "record size overflow in rebuild");
            };
            if (whole_size <= 0 or whole_size > end_offset - offset) {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid record size in rebuild");
            }

            if (hdr.op_type == RECORD_MAGIC_SET or hdr.op_type == RECORD_MAGIC_ADD) {
                const key_size: usize = std.math.cast(usize, hdr.key_size) orelse return Status.init(.BROKEN_DATA_ERROR);
                const val_size: usize = std.math.cast(usize, hdr.value_size) orelse return Status.init(.BROKEN_DATA_ERROR);
                const kv_total = std.math.add(usize, key_size, val_size) catch return Status.init(.BROKEN_DATA_ERROR);
                const kv_buf = self.allocator.alloc(u8, kv_total) catch return Status.init(.SYSTEM_ERROR);
                defer self.allocator.free(kv_buf);
                if (kv_total > 0) {
                    const st_kv = self.file.read(io, offset + @as(i64, @intCast(hdr.header_size)), kv_buf);
                    if (!st_kv.isOk()) {
                        if (skip_broken_records) {
                            offset += whole_size;
                            continue;
                        }
                        return st_kv;
                    }
                }
                const key_slice = kv_buf[0..key_size];
                const raw_val = kv_buf[key_size..kv_total];
                const chk_ok = ((hdr.magic & 0x3F) == computeMagicChecksum(key_slice, raw_val)) and
                    (old_cw == 0 or hdr.crc_value == computeRecordCRC(old_cw, key_slice, raw_val));
                if (!chk_ok) {
                    if (skip_broken_records) {
                        offset += whole_size;
                        continue;
                    }
                    return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent record checksum in rebuild");
                }
                const plain_val: []u8 = if (old_is_zlib)
                    decompressZlibRaw(self.allocator, raw_val) catch {
                        if (skip_broken_records) {
                            offset += whole_size;
                            continue;
                        }
                        return Status.initMsg(.BROKEN_DATA_ERROR, "decompression failed in rebuild");
                    }
                else
                    self.allocator.dupe(u8, raw_val) catch return Status.init(.SYSTEM_ERROR);

                if (live_map.getEntry(key_slice)) |entry| {
                    self.allocator.free(entry.value_ptr.*);
                    entry.value_ptr.* = plain_val;
                } else {
                    const key_copy = self.allocator.dupe(u8, key_slice) catch {
                        self.allocator.free(plain_val);
                        return Status.init(.SYSTEM_ERROR);
                    };
                    live_map.put(self.allocator, key_copy, plain_val) catch {
                        self.allocator.free(key_copy);
                        self.allocator.free(plain_val);
                        return Status.init(.SYSTEM_ERROR);
                    };
                }
            } else if (hdr.op_type == RECORD_MAGIC_REMOVE) {
                const key_size: usize = std.math.cast(usize, hdr.key_size) orelse return Status.init(.BROKEN_DATA_ERROR);
                const key_buf = self.allocator.alloc(u8, key_size) catch return Status.init(.SYSTEM_ERROR);
                defer self.allocator.free(key_buf);
                if (key_size > 0) {
                    const st_k = self.file.read(io, offset + @as(i64, @intCast(hdr.header_size)), key_buf);
                    if (!st_k.isOk()) {
                        if (skip_broken_records) {
                            offset += whole_size;
                            continue;
                        }
                        return st_k;
                    }
                }
                const rem_chk_ok = ((hdr.magic & 0x3F) == computeMagicChecksum(key_buf, "")) and
                    (old_cw == 0 or hdr.crc_value == computeRecordCRC(old_cw, key_buf, ""));
                if (!rem_chk_ok) {
                    if (skip_broken_records) {
                        offset += whole_size;
                        continue;
                    }
                    return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent remove checksum in rebuild");
                }
                if (live_map.fetchSwapRemove(key_buf)) |removed| {
                    self.allocator.free(removed.key);
                    self.allocator.free(removed.value);
                }
            }
            // OP_VOID: skip.
            offset += whole_size;
        }

        // As C++ HashDBMImpl::RebuildImpl (tkrzw_dbm_hash.cc:1656-1830): write
        // the rebuilt database to "<path>.tmp.rebuild" and rename it over the
        // database file, so an error or a crash before the rename leaves the
        // original file intact. appendRecord/writeBucket/saveMetadata write
        // through self.file, so it points at the temporary file while the new
        // file is built, and is restored (then reopened on the renamed file)
        // afterwards.
        const tmp_path = std.fmt.allocPrint(self.allocator, "{s}.tmp.rebuild", .{self.path.items}) catch
            return Status.init(.SYSTEM_ERROR);
        defer self.allocator.free(tmp_path);
        _ = file_mod.removeFile(tmp_path);
        const tmp_sf = file_mod.StdFile.create(self.allocator) catch return Status.init(.SYSTEM_ERROR);
        var tmp_file = tmp_sf.asFile();
        defer tmp_file.deinit(self.allocator);
        // The temporary path is private to this rebuild, so it is not locked;
        // the database file stays open (and locked) until after the rename.
        const st_tmp_open = tmp_file.open(io, tmp_path, true, .{ .truncate = true, .no_lock = true });
        if (!st_tmp_open.isOk()) return st_tmp_open;
        var tmp_open = true;
        var renamed = false;
        defer {
            if (tmp_open) _ = tmp_file.close(io);
            if (!renamed) _ = file_mod.removeFile(tmp_path);
        }

        // Everything below changes these; until the rename commits the new
        // file, a failure restores them, leaving the handle as it was.
        const orig_file = self.file;
        const old_sf = self.static_flags;
        const old_nb = self.num_buckets;
        const old_nr = self.num_records.load(.acquire);
        const old_eds = self.eff_data_size.load(.acquire);
        const old_fs = self.file_size;
        const old_cm = self.cyclic_magic;
        var committed = false;
        defer if (!committed) {
            self.file = orig_file;
            self.static_flags = old_sf;
            self.crc_width = old_cw;
            self.offset_width = old_ow;
            self.align_pow = old_ap;
            self.num_buckets = old_nb;
            self.record_base = old_rb;
            self.record_mutex.rehash(old_nb);
            self.num_records.store(old_nr, .release);
            self.eff_data_size.store(old_eds, .release);
            self.file_size = old_fs;
            self.cyclic_magic = old_cm;
        };
        self.file = tmp_file;

        // Bucket array + reserved gap (zeros), FBP and TkrzwREC header, in the
        // new geometry.
        const new_rb = recordBaseOffset(new_nb, new_ow, new_ap);
        const st_zero = zeroFileRange(self.file, io, BUCKET_BASE_OFFSET, new_rb);
        if (!st_zero.isOk()) return st_zero;

        var fbp_buf: [FBP_SECTION_SIZE]u8 = @splat(0);
        const st_fbp = self.file.write(io, new_rb - FBP_SECTION_SIZE - RECORD_HEADER_SECTION_SIZE, &fbp_buf);
        if (!st_fbp.isOk()) return st_fbp;

        var rec_hdr: [RECORD_HEADER_SECTION_SIZE]u8 = @splat(0);
        @memcpy(rec_hdr[0..9], RECORD_HEADER_MAGIC);
        rec_hdr[9] = new_sf;
        rec_hdr[10] = @intCast(new_ow);
        rec_hdr[11] = @intCast(new_ap);
        const st_rhdr = self.file.write(io, new_rb - RECORD_HEADER_SECTION_SIZE, &rec_hdr);
        if (!st_rhdr.isOk()) return st_rhdr;

        // Set the logical size to new_rb so records are appended after it.
        const st_trunc = self.file.truncate(io, new_rb);
        if (!st_trunc.isOk()) return st_trunc;

        self.static_flags = new_sf;
        self.crc_width = new_cw;
        self.offset_width = new_ow;
        self.align_pow = new_ap;
        self.num_buckets = new_nb;
        self.record_base = new_rb;
        self.record_mutex.rehash(new_nb);

        self.num_records.store(0, .release);
        self.eff_data_size.store(0, .release);

        var bucket_heads: std.AutoHashMapUnmanaged(i64, i64) = .{};
        defer bucket_heads.deinit(self.allocator);

        var it = live_map.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            var comp_buf: ?[]u8 = null;
            defer if (comp_buf) |b| self.allocator.free(b);
            const stored_v: []const u8 = if (self.isZlib()) blk: {
                comp_buf = compressZlibRaw(self.allocator, v) catch return Status.init(.SYSTEM_ERROR);
                break :blk comp_buf.?;
            } else v;

            const bucket_idx2: i64 = @intCast(hash_util.primaryHash(k, @intCast(new_nb)));
            const first_off2: i64 = bucket_heads.get(bucket_idx2) orelse 0;
            const new_off = self.appendRecord(io, RECORD_MAGIC_ADD, first_off2, k, stored_v, 0) catch
                return Status.init(.SYSTEM_ERROR);
            bucket_heads.put(self.allocator, bucket_idx2, new_off) catch return Status.init(.SYSTEM_ERROR);
            const raw_new = encodeOffset(new_off, new_ap);
            self.writeBucket(io, bucket_idx2, raw_new) catch return Status.init(.SYSTEM_ERROR);
            _ = self.num_records.fetchAdd(1, .monotonic);
            _ = self.eff_data_size.fetchAdd(@as(i64, @intCast(k.len + stored_v.len)), .monotonic);
        }

        self.file_size = self.file.getSizeSimple();
        var cm = self.cyclic_magic;
        const st_meta = saveMetadata(
            io,
            self.file,
            &cm,
            self.static_flags,
            self.offset_width,
            self.align_pow,
            self.num_buckets,
            self.num_records.load(.acquire),
            self.eff_data_size.load(.acquire),
            self.file_size,
            self.timestamp,
            self.db_type,
            &self.opaque_metadata,
            false,
        );
        self.cyclic_magic = cm;
        if (!st_meta.isOk()) return st_meta;
        // As C++: with sync_hard the rebuilt file reaches the device before it
        // replaces the database file.
        if (sync_hard) {
            const st_sync = self.file.synchronize(io, true);
            if (!st_sync.isOk()) return st_sync;
        }

        // Commit. POSIX rename keeps the old file valid while it is still open,
        // so the original stays usable if the rename fails.
        const st_tmp_close = tmp_file.close(io);
        tmp_open = false;
        if (!st_tmp_close.isOk()) return st_tmp_close;
        self.file = orig_file;
        const st_ren = file_mod.renameFile(tmp_path, self.path.items);
        if (!st_ren.isOk()) return st_ren;
        renamed = true;
        committed = true;
        self.cancelIterators();

        // Reopen the handle's own File on the renamed file. The open options are
        // reused for locking, but truncate must not be applied again.
        var status = self.file.close(io);
        var reopen_options = self.open_options;
        reopen_options.truncate = false;
        const st_reopen = self.file.open(io, self.path.items, true, reopen_options);
        if (!st_reopen.isOk()) {
            self.open = false;
            self.writable = false;
            self.healthy = false;
            return st_reopen;
        }
        self.file_size = self.file.getSizeSimple();
        // As C++ (tkrzw_dbm_hash.cc:1802-1811): a hard rebuild also syncs the
        // parent directory so the rename survives a crash. TreeDBM rebuilds
        // through here, as C++ tkrzw_dbm_tree.cc:907. The rebuild has already
        // been committed, so a failure here is reported but not undone.
        if (sync_hard) status.mergeFrom(file_mod.syncParentDirectory(io, self.path.items));
        return status;
    }

    fn checkZeroRegion(self: *HashDBMImpl, io: std.Io, start_off: i64, end_off: i64) Status {
        if (start_off >= end_off) return Status.initMsg(.BROKEN_DATA_ERROR, "empty zero region");
        var buf: [4096]u8 = undefined;
        var off = start_off;
        while (off < end_off) {
            const chunk: usize = @intCast(@min(end_off - off, @as(i64, buf.len)));
            const st = self.file.read(io, off, buf[0..chunk]);
            if (!st.isOk()) return st;
            for (buf[0..chunk]) |b| {
                if (b != 0) return Status.initMsg(.BROKEN_DATA_ERROR, "non-zero region");
            }
            off += @intCast(chunk);
        }
        return Status.init(.SUCCESS);
    }

    fn checkHashChain(self: *HashDBMImpl, io: std.Io, offset: i64, key: []const u8, bucket_index: i64) Status {
        const locked = self.record_mutex.lockOneSharedByIndexWithPolicy(bucket_index, io, self.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        if (!locked) return Status.init(.SYSTEM_ERROR);
        defer self.record_mutex.unlockOneShared(bucket_index);

        const appending = (self.static_flags & STATIC_FLAG_UPDATE_APPENDING) != 0;
        const file_sz = self.file.getSizeSimple();
        const first_raw = self.readBucket(io, bucket_index) catch return Status.init(.SYSTEM_ERROR);
        var chain_offset: i64 = if (first_raw == 0) 0 else decodeChildOffset(first_raw, self.align_pow);
        // Floyd's tortoise-and-hare cycle detection: O(1) memory, works on arbitrarily
        // long appending-mode chains without false-positive step caps.
        var slow_offset: i64 = chain_offset;
        var step_toggle = false;
        while (chain_offset != 0) {
            if (chain_offset < self.record_base or chain_offset >= file_sz) {
                return Status.initMsg(.BROKEN_DATA_ERROR, "out-of-bounds hash chain offset");
            }
            if (chain_offset == offset) return Status.init(.SUCCESS);
            const hdr = self.readRecordHeaderFromFile(io, chain_offset) catch
                return Status.initMsg(.BROKEN_DATA_ERROR, "bad chain record header");
            const chain_key = self.readRecordKey(self.allocator, io, chain_offset) catch
                return Status.init(.SYSTEM_ERROR);
            defer self.allocator.free(chain_key);
            const chain_bidx: i64 = @intCast(hash_util.primaryHash(chain_key, @intCast(self.num_buckets)));
            if (chain_bidx != bucket_index) {
                return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent bucket index");
            }
            if (appending and chain_offset > offset and std.mem.eql(u8, chain_key, key)) {
                return Status.init(.SUCCESS);
            }
            chain_offset = decodeChildOffset(hdr.child_offset, self.align_pow);
            if (step_toggle and slow_offset != 0) {
                const slow_hdr = self.readRecordHeaderFromFile(io, slow_offset) catch
                    return Status.initMsg(.BROKEN_DATA_ERROR, "bad chain record header");
                slow_offset = decodeChildOffset(slow_hdr.child_offset, self.align_pow);
            }
            step_toggle = !step_toggle;
            if (chain_offset != 0 and chain_offset == slow_offset) {
                return Status.initMsg(.BROKEN_DATA_ERROR, "hash chain cycle detected");
            }
        }
        return Status.initMsg(.BROKEN_DATA_ERROR, "record missing from hash chain");
    }

    fn validateRecordsRange(
        self: *HashDBMImpl,
        io: std.Io,
        base: i64,
        end: i64,
        null_end_offset: *i64,
        act_count: *i64,
        act_eff_data_size: *i64,
    ) Status {
        const in_place = (self.static_flags & STATIC_FLAG_UPDATE_IN_PLACE) != 0;
        null_end_offset.* = -1;
        act_count.* = 0;
        act_eff_data_size.* = 0;
        var offset: i64 = base;

        while (offset < end) {
            const hdr = self.readRecordHeaderFromFile(io, offset) catch {
                if (self.checkZeroRegion(io, offset, end).isOk()) {
                    null_end_offset.* = offset;
                    return Status.init(.SUCCESS);
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "record header parse error");
            };
            const whole_size: i64 = std.math.cast(i64, resolveRecordWholeSizeWithCRC(
                self.file,
                io,
                offset,
                end,
                self.offset_width,
                self.align_pow,
                self.crc_width,
                hdr,
            )) orelse return Status.initMsg(.BROKEN_DATA_ERROR, "record size overflow");
            if (whole_size <= 0 or whole_size > end - offset)
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid record size");

            const key_size: usize = std.math.cast(usize, hdr.key_size) orelse
                return Status.initMsg(.BROKEN_DATA_ERROR, "key size overflow");
            const val_size: usize = std.math.cast(usize, hdr.value_size) orelse
                return Status.initMsg(.BROKEN_DATA_ERROR, "value size overflow");
            const kv_total = std.math.add(usize, key_size, val_size) catch
                return Status.initMsg(.BROKEN_DATA_ERROR, "payload size overflow");
            const kv_buf = self.allocator.alloc(u8, kv_total) catch return Status.init(.SYSTEM_ERROR);
            defer self.allocator.free(kv_buf);
            if (kv_total > 0) {
                const st_kv = self.file.read(io, offset + @as(i64, @intCast(hdr.header_size)), kv_buf);
                if (!st_kv.isOk()) return st_kv;
            }
            const key = kv_buf[0..key_size];
            const raw_val = kv_buf[key_size..kv_total];

            const expected_magic_chk = computeMagicChecksum(key, raw_val);
            const crc_ok = ((hdr.magic & 0x3F) == expected_magic_chk) and
                (self.crc_width == 0 or hdr.crc_value == computeRecordCRC(self.crc_width, key, raw_val));
            if (!crc_ok) {
                if (!in_place and offset + whole_size < end and self.checkZeroRegion(io, offset + whole_size, end).isOk()) {
                    null_end_offset.* = offset;
                    return Status.init(.SUCCESS);
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent record checksum");
            }

            if (hdr.op_type != RECORD_MAGIC_VOID) {
                const bucket_index: i64 = @intCast(hash_util.primaryHash(key, @intCast(self.num_buckets)));
                const st_chain = self.checkHashChain(io, offset, key, bucket_index);
                if (!st_chain.isOk()) return st_chain;

                if (hdr.child_offset != 0) {
                    const child_offset = decodeChildOffset(hdr.child_offset, self.align_pow);
                    const act_file_sz = self.file.getSizeSimple();
                    if (child_offset < self.record_base or child_offset >= act_file_sz) {
                        return Status.initMsg(.BROKEN_DATA_ERROR, "out-of-bounds child offset");
                    }
                    const child_key = self.readRecordKey(self.allocator, io, child_offset) catch
                        return Status.initMsg(.BROKEN_DATA_ERROR, "invalid child record");
                    defer self.allocator.free(child_key);
                    const child_bidx: i64 = @intCast(hash_util.primaryHash(child_key, @intCast(self.num_buckets)));
                    if (child_bidx != bucket_index) {
                        return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent bucket index");
                    }
                }

                switch (hdr.op_type) {
                    RECORD_MAGIC_SET => {
                        if (in_place) {
                            act_count.* += 1;
                            act_eff_data_size.* += @intCast(key_size + val_size);
                        }
                    },
                    RECORD_MAGIC_ADD => {
                        act_count.* += 1;
                        act_eff_data_size.* += @intCast(key_size + val_size);
                    },
                    RECORD_MAGIC_REMOVE => {
                        act_count.* -= 1;
                        act_eff_data_size.* -= @intCast(key_size + val_size);
                    },
                    else => {},
                }
            }

            offset += whole_size;
        }

        if (offset != end) {
            return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent end offset");
        }
        return Status.init(.SUCCESS);
    }

    // -----------------------------------------------------------------------
    // Iterator helpers
    // -----------------------------------------------------------------------

    // Read just the key bytes of the record at `offset` (no value body).
    fn readRecordKey(self: *HashDBMImpl, allocator: std.mem.Allocator, io: std.Io, offset: i64) ![]u8 {
        const hdr = try self.readRecordHeaderFromFile(io, offset);
        const file_sz = self.file.getSizeSimple();
        const key_size: usize = std.math.cast(usize, hdr.key_size) orelse return error.BrokenData;
        const data_start: i64 = offset + @as(i64, @intCast(hdr.header_size));
        if (data_start < 0 or data_start > file_sz or key_size > @as(usize, @intCast(file_sz - data_start))) {
            return error.BrokenData;
        }
        const key = try allocator.alloc(u8, key_size);
        errdefer allocator.free(key);
        if (key_size > 0) {
            const st = self.file.read(io, data_start, key);
            if (!st.isOk()) return error.IOError;
        }
        return key;
    }

    // Mirrors official HashDBMImpl::ReadNextBucketRecords: load the next
    // non-empty bucket's live keys into a sorted, deduplicated batch.
    // Records with the REMOVE operation suppress later same-key records,
    // as in the official dead_keys set.
    fn readNextBucketRecords(self: *HashDBMImpl, io: std.Io, iter: *HashDBMIteratorImpl) Status {
        const policy = self.lockPolicy(io);
        while (true) {
            const b = iter.bucket_index;
            if (b < 0 or b >= self.num_buckets) break;

            // Shared record lock while walking the bucket chain, mirroring
            // the official ScopedHashLock: a concurrent writable process()
            // cannot mutate the chain mid-walk.
            const locked = self.record_mutex.lockOneSharedByIndexWithPolicy(b, io, policy) catch |err|
                return thread_util.lockErrorToStatus(err);
            if (!locked) return Status.init(.SYSTEM_ERROR);
            iter.bucket_index = b + 1;
            const st = self.readBucketRecordsLocked(io, iter, b);
            self.record_mutex.unlockOneShared(b);
            if (st.code != .NOT_FOUND_ERROR) return st;
        }

        iter.bucket_index = -1;
        return Status.init(.NOT_FOUND_ERROR);
    }

    // Walk one bucket's chain with its shared record lock held, appending
    // live keys to iter.keys. NOT_FOUND means the bucket yielded no keys.
    fn readBucketRecordsLocked(self: *HashDBMImpl, io: std.Io, iter: *HashDBMIteratorImpl, b: i64) Status {
        var dead_keys: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (dead_keys.items) |k| self.allocator.free(k);
            dead_keys.deinit(self.allocator);
        }

        const first_raw = self.readBucket(io, b) catch return Status.init(.SYSTEM_ERROR);
        if (first_raw == 0) return Status.init(.NOT_FOUND_ERROR);

        var cur: i64 = decodeChildOffset(first_raw, self.align_pow);
        while (cur != 0) {
            const hdr = self.readRecordHeaderFromFile(io, cur) catch
                return Status.init(.SYSTEM_ERROR);
            const child = decodeChildOffset(hdr.child_offset, self.align_pow);
            const key = self.readRecordKey(self.allocator, io, cur) catch
                return Status.init(.SYSTEM_ERROR);
            if (listContains(dead_keys.items, key)) {
                self.allocator.free(key);
                cur = child;
                continue;
            }
            switch (hdr.op_type) {
                RECORD_MAGIC_SET, RECORD_MAGIC_ADD => {
                    iter.keys.append(self.allocator, key) catch {
                        self.allocator.free(key);
                        return Status.init(.SYSTEM_ERROR);
                    };
                },
                RECORD_MAGIC_REMOVE => {
                    dead_keys.append(self.allocator, key) catch {
                        self.allocator.free(key);
                        return Status.init(.SYSTEM_ERROR);
                    };
                },
                else => self.allocator.free(key),
            }
            cur = child;
        }

        if (iter.keys.items.len > 0) {
            sortAndDedupeKeys(self.allocator, &iter.keys) catch
                return Status.init(.SYSTEM_ERROR);
            return Status.init(.SUCCESS);
        }
        return Status.init(.NOT_FOUND_ERROR);
    }

    // Mirrors official HashDBMIteratorImpl::ReadKeys: ensure the batch has
    // a current key, loading the next bucket when the batch is empty.
    fn readKeys(self: *HashDBMImpl, io: std.Io, iter: *HashDBMIteratorImpl) Status {
        if (iter.bucket_index < 0) {
            return Status.init(.NOT_FOUND_ERROR);
        }
        if (iter.keys.items.len == 0) {
            const st = self.readNextBucketRecords(io, iter);
            if (!st.isOk()) return st;
            if (iter.keys.items.len == 0) {
                return Status.init(.NOT_FOUND_ERROR);
            }
        }
        return Status.init(.SUCCESS);
    }

    fn iterFirst(self: *HashDBMImpl, io: std.Io, iter: *HashDBMIteratorImpl) Status {
        atIteratorEntry(self);
        _ = io;
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        iter.bucket_index = 0;
        iter.clearKeys();
        return Status.init(.SUCCESS);
    }

    fn iterJump(self: *HashDBMImpl, io: std.Io, iter: *HashDBMIteratorImpl, key: []const u8) Status {
        atIteratorEntry(self);
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");

        iter.bucket_index = -1;
        iter.clearKeys();
        iter.bucket_index = @intCast(hash_util.primaryHash(key, @intCast(self.num_buckets)));

        const st = self.readNextBucketRecords(io, iter);
        if (!st.isOk()) return st;

        // The batch is sorted; drop everything before the found key.
        var lo: usize = 0;
        var hi: usize = iter.keys.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (std.mem.lessThan(u8, iter.keys.items[mid], key)) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo >= iter.keys.items.len or !std.mem.eql(u8, iter.keys.items[lo], key)) {
            iter.bucket_index = -1;
            iter.clearKeys();
            return Status.init(.NOT_FOUND_ERROR);
        }
        for (iter.keys.items[0..lo]) |k| iter.allocator.free(k);
        std.mem.copyForwards([]u8, iter.keys.items[0 .. iter.keys.items.len - lo], iter.keys.items[lo..]);
        iter.keys.shrinkRetainingCapacity(iter.keys.items.len - lo);
        return Status.init(.SUCCESS);
    }

    fn iterNext(self: *HashDBMImpl, io: std.Io, iter: *HashDBMIteratorImpl) Status {
        atIteratorEntry(self);
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        const st = self.readKeys(io, iter);
        if (!st.isOk()) return st;
        // Consume the current key; the next one becomes current.
        iter.allocator.free(iter.keys.items[0]);
        _ = iter.keys.orderedRemove(0);
        return Status.init(.SUCCESS);
    }

    fn iterProcess(self: *HashDBMImpl, io: std.Io, iter: *HashDBMIteratorImpl, proc: anytype, writable: bool) Status {
        atIteratorEntry(self);
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (writable and !self.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (writable and !self.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        const st = self.readKeys(io, iter);
        if (!st.isOk()) return st;
        const first_key = iter.keys.items[0];
        const bucket_index: i64 = @intCast(hash_util.primaryHash(first_key, @intCast(self.num_buckets)));

        // Wrap the user proc to observe whether the record was removed,
        // mirroring the official ProcWrapper: only ProcessFull is forwarded,
        // and a record that vanished since the batch was read (ProcessFull
        // never called) yields NOT_FOUND_ERROR.
        const Wrapper = struct {
            inner: @TypeOf(proc),
            removed: bool = false,
            full_called: bool = false,
            fn processFull(w: *@This(), key: []const u8, value: []const u8) RecordAction {
                w.full_called = true;
                const action = w.inner.processFull(key, value);
                if (action == .remove) w.removed = true;
                return action;
            }
            fn processEmpty(w: *@This(), key: []const u8) RecordAction {
                _ = w;
                _ = key;
                return .noop;
            }
        };
        var wrapper = Wrapper{ .inner = proc };

        // Per-key record lock around ProcessImpl, mirroring the official
        // ScopedHashLock: exclusive when writable, shared otherwise.
        const policy = self.lockPolicy(io);
        const locked = (if (writable)
            self.record_mutex.lockOneByIndexWithPolicy(bucket_index, io, policy)
        else
            self.record_mutex.lockOneSharedByIndexWithPolicy(bucket_index, io, policy)) catch |err|
            return thread_util.lockErrorToStatus(err);
        if (!locked) return Status.init(.SYSTEM_ERROR);
        const pst = self.processImpl(io, first_key, &wrapper, writable, bucket_index);
        if (writable) {
            self.record_mutex.unlockOne(bucket_index);
        } else {
            self.record_mutex.unlockOneShared(bucket_index);
        }
        if (!pst.isOk()) return pst;
        if (!wrapper.full_called) return Status.init(.NOT_FOUND_ERROR);

        if (wrapper.removed) {
            // The current record was removed; drop its key from the batch
            // so the next record becomes current.
            if (iter.keys.items.len > 0 and std.mem.eql(u8, iter.keys.items[0], first_key)) {
                iter.allocator.free(iter.keys.items[0]);
                _ = iter.keys.orderedRemove(0);
            }
        }
        return Status.init(.SUCCESS);
    }

    fn iterGet(
        self: *HashDBMImpl,
        io: std.Io,
        iter: *HashDBMIteratorImpl,
        key_out: ?*std.ArrayList(u8),
        value_out: ?*std.ArrayList(u8),
    ) Status {
        atIteratorEntry(self);
        if (!self.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");

        const st = self.readKeys(io, iter);
        if (!st.isOk()) return st;
        const first_key = iter.keys.items[0];

        var status = Status.init(.SUCCESS);
        var proc = ProcessorGet{
            .status = &status,
            .value = value_out,
            .allocator = self.allocator,
        };
        const bucket_index: i64 = @intCast(hash_util.primaryHash(first_key, @intCast(self.num_buckets)));
        // Shared record lock around the read, as in iterProcess.
        const locked = self.record_mutex.lockOneSharedByIndexWithPolicy(bucket_index, io, self.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        if (!locked) {
            return Status.init(.SYSTEM_ERROR);
        }
        const pst = self.processImpl(io, first_key, &proc, false, bucket_index);
        self.record_mutex.unlockOneShared(bucket_index);
        if (!pst.isOk()) return pst;
        if (!status.isOk()) return status;
        if (key_out) |ko| {
            ko.clearRetainingCapacity();
            ko.appendSlice(self.allocator, first_key) catch return Status.init(.SYSTEM_ERROR);
        }
        return status;
    }
};

// ---------------------------------------------------------------------------
// Built-in processors
// ---------------------------------------------------------------------------

const ProcessorGet = dbm_mod.ProcessorGet;
const ProcessorSet = dbm_mod.ProcessorSet;
const ProcessorRemove = dbm_mod.ProcessorRemove;
const ProcessorCompareExchange = dbm_mod.ProcessorCompareExchange;
const ProcessorIncrement = dbm_mod.ProcessorIncrement;

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

pub const HashDBM = struct {
    impl: *HashDBMImpl,
    allocator: std.mem.Allocator,

    pub fn init(file: file_mod.File, num_buckets: i64, allocator: std.mem.Allocator) !HashDBM {
        const impl = try HashDBMImpl.init(file, num_buckets, -1, allocator);
        return HashDBM{ .impl = impl, .allocator = allocator };
    }

    /// Like init but also sets the alignment power. Used by TreeDBM which needs non-default
    /// align_pow and num_buckets to match C++ TreeDBM::DEFAULT_* constants.
    pub fn initWithOptions(file: file_mod.File, num_buckets: i64, align_pow: i32, allocator: std.mem.Allocator) !HashDBM {
        const impl = try HashDBMImpl.init(file, num_buckets, align_pow, allocator);
        return HashDBM{ .impl = impl, .allocator = allocator };
    }

    /// Controls how records are written to the hash file. Matches C++ HashDBM::UpdateMode.
    pub const UpdateMode = enum(i32) {
        default = 0,
        in_place = 1,
        appending = 2,
    };

    /// Per-record CRC mode. Matches C++ HashDBM::RecordCRCMode.
    pub const RecordCRCMode = enum(i32) {
        default = 0,
        none = 1,
        crc_8 = 2,
        crc_16 = 3,
        crc_32 = 4,
    };

    /// Per-record compression mode. Matches C++ HashDBM::RecordCompressionMode.
    pub const RecordCompressionMode = enum(i32) {
        default = 0,
        none = 1,
        zlib = 2,
        zstd = 3,
        lz4 = 4,
        lzma = 5,
        rc4 = 6,
        aes = 7,
    };

    /// Crash-recovery mode on open. Matches C++ HashDBM::RestoreMode (same values as SkipDBM).
    pub const RestoreMode = enum(i32) {
        restore_default = 0,
        restore_sync = 1,
        restore_read_only = 2,
        restore_noop = 3,
    };
    pub const RESTORE_NO_SHORTCUTS: i32 = 1 << 16;
    pub const RESTORE_WITH_HARDSYNC: i32 = 1 << 17;

    pub const TuningParameters = struct {
        update_mode: UpdateMode = .default,
        record_crc_mode: RecordCRCMode = .default,
        record_comp_mode: RecordCompressionMode = .default,
        offset_width: i32 = -1,
        align_pow: i32 = -1,
        num_buckets: i64 = -1,
        restore_mode: i32 = 0,
        fbp_capacity: i32 = -1,
        min_read_size: i32 = -1,
        cache_buckets: i32 = -1,
        cipher_key: []const u8 = "",
    };

    pub fn openAdvanced(self: *HashDBM, io: std.Io, path: []const u8, writable: bool, options: file_mod.OpenOptions, params: TuningParameters) Status {
        return self.impl.openImpl(io, path, writable, options, params);
    }

    pub fn deinit(self: *HashDBM, io: std.Io) void {
        self.impl.deinit(io);
    }

    pub fn open(self: *HashDBM, io: std.Io, path: []const u8, writable: bool, options: file_mod.OpenOptions) Status {
        return self.impl.openImpl(io, path, writable, options, null);
    }

    pub fn close(self: *HashDBM, io: std.Io) Status {
        return self.impl.closeImpl(io);
    }

    pub fn get(self: *HashDBM, io: std.Io, key: []const u8, value: ?*std.ArrayList(u8)) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorGet{
            .status = &status,
            .value = value,
            .allocator = self.allocator,
        };
        const st = self.impl.process(io, key, &proc, false);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn getSimple(self: *HashDBM, allocator: std.mem.Allocator, io: std.Io, key: []const u8, default_value: []const u8) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        // get() appends into buf using self.allocator (the DB allocator), so deinit with it.
        defer buf.deinit(self.allocator);
        const st = self.get(io, key, &buf);
        if (st.isOk()) return try allocator.dupe(u8, buf.items);
        return try allocator.dupe(u8, default_value);
    }

    pub fn set(self: *HashDBM, io: std.Io, key: []const u8, value: []const u8, overwrite: bool, old_value: ?*std.ArrayList(u8)) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorSet{
            .status = &status,
            .value = value,
            .overwrite = overwrite,
            .old_value = old_value,
            .allocator = self.allocator,
        };
        const st = self.impl.process(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn remove(self: *HashDBM, io: std.Io, key: []const u8) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorRemove{ .status = &status };
        const st = self.impl.process(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn append(self: *HashDBM, io: std.Io, key: []const u8, value: []const u8, delim: []const u8) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm_mod.ProcessorAppend{
            .status = &status,
            .value = value,
            .delim = delim,
            .allocator = self.allocator,
        };
        defer proc.deinit();
        const st = self.impl.process(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn getMulti(self: *HashDBM, io: std.Io, keys: []const []const u8, records: *std.StringHashMap([]u8)) Status {
        const map_alloc = records.allocator;
        var status = Status.init(.SUCCESS);
        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(self.allocator);
        for (keys) |key| {
            val_buf.clearRetainingCapacity();
            const st = self.get(io, key, &val_buf);
            if (st.isOk()) {
                const duped_key = map_alloc.dupe(u8, key) catch {
                    status.mergeFrom(Status.init(.SYSTEM_ERROR));
                    continue;
                };
                const duped_val = map_alloc.dupe(u8, val_buf.items) catch {
                    map_alloc.free(duped_key);
                    status.mergeFrom(Status.init(.SYSTEM_ERROR));
                    continue;
                };
                records.put(duped_key, duped_val) catch {
                    map_alloc.free(duped_key);
                    map_alloc.free(duped_val);
                    status.mergeFrom(Status.init(.SYSTEM_ERROR));
                    continue;
                };
            } else {
                status.mergeFrom(st);
            }
        }
        return status;
    }

    pub fn setMulti(self: *HashDBM, io: std.Io, records: []const [2][]const u8, overwrite: bool) Status {
        var status = Status.init(.SUCCESS);
        for (records) |r| {
            const st = self.set(io, r[0], r[1], overwrite, null);
            status.mergeFrom(st);
            if (!status.isOk() and status.code != .DUPLICATION_ERROR) break;
        }
        return status;
    }

    pub fn removeMulti(self: *HashDBM, io: std.Io, keys: []const []const u8) Status {
        var status = Status.init(.SUCCESS);
        for (keys) |key| {
            const st = self.remove(io, key);
            status.mergeFrom(st);
            if (!status.isOk() and status.code != .NOT_FOUND_ERROR) break;
        }
        return status;
    }

    pub fn appendMulti(self: *HashDBM, io: std.Io, records: []const [2][]const u8, delim: []const u8) Status {
        var status = Status.init(.SUCCESS);
        for (records) |r| {
            const st = self.append(io, r[0], r[1], delim);
            status.mergeFrom(st);
            if (!status.isOk()) break;
        }
        return status;
    }

    pub fn countInternal(self: *HashDBM) i64 {
        return self.impl.num_records.load(.acquire);
    }

    pub fn getEffectiveDataSize(self: *HashDBM) i64 {
        return self.impl.eff_data_size.load(.acquire);
    }

    pub fn getFileSizeInternal(self: *HashDBM) i64 {
        return self.impl.file.getSizeSimple();
    }

    fn getFilePathInternal(self: *HashDBM) []const u8 {
        return self.impl.path.items;
    }

    pub fn isOrdered(_: *HashDBM) bool {
        return false;
    }

    pub fn getTimestampInternal(self: *HashDBM) f64 {
        return @as(f64, @floatFromInt(self.impl.timestamp)) / 1e6;
    }

    pub fn isOpen(self: *HashDBM) bool {
        return self.impl.open;
    }

    pub fn isWritable(self: *HashDBM) bool {
        return self.impl.writable;
    }

    pub fn isHealthy(self: *HashDBM) bool {
        return self.impl.healthy;
    }

    pub fn isAutoRestored(self: *HashDBM) bool {
        return self.impl.auto_restored;
    }

    /// Returns the total number of hash buckets. Matches C++ HashDBM::CountBuckets().
    pub fn countBuckets(self: *HashDBM) i64 {
        return self.impl.num_buckets;
    }

    /// Returns the number of non-empty hash buckets by scanning the bucket array.
    /// Matches C++ HashDBM::CountUsedBuckets().
    pub fn countUsedBuckets(self: *HashDBM, io: std.Io) i64 {
        if (!self.impl.open) return 0;
        self.impl.mutex.lockSharedUncancelable(io);
        defer self.impl.mutex.unlockShared(io);
        if (!self.impl.open) return 0; // re-check under lock
        var used: i64 = 0;
        var i: i64 = 0;
        while (i < self.impl.num_buckets) : (i += 1) {
            const raw = self.impl.readBucket(io, i) catch continue;
            if (raw != 0) used += 1;
        }
        return used;
    }

    /// Returns the current update mode derived from the file's static_flags.
    /// Matches C++ HashDBM::GetUpdateMode().
    pub fn getUpdateMode(self: *HashDBM) UpdateMode {
        const flags = self.impl.static_flags;
        if (flags & STATIC_FLAG_UPDATE_APPENDING != 0) return .appending;
        if (flags & STATIC_FLAG_UPDATE_IN_PLACE != 0) return .in_place;
        return .default;
    }

    pub fn clearWithPolicy(self: *HashDBM, io: std.Io, policy: thread_util.LockPolicy) Status {
        return self.impl.clearImplWithPolicy(io, policy);
    }

    pub fn synchronizeWithPolicy(self: *HashDBM, io: std.Io, hard: bool, policy: thread_util.LockPolicy) Status {
        return self.impl.synchronizeImplWithPolicy(io, hard, policy);
    }

    pub fn rebuildWithPolicy(self: *HashDBM, io: std.Io, policy: thread_util.LockPolicy) Status {
        return self.impl.rebuildImplWithPolicy(io, .{}, false, false, policy);
    }

    pub fn setLockTimeoutNs(self: *HashDBM, timeout_ns: i64) void {
        self.impl.lock_timeout_ns.store(timeout_ns, .monotonic);
    }

    pub fn getLockTimeoutNs(self: *const HashDBM) i64 {
        return self.impl.lock_timeout_ns.load(.monotonic);
    }

    /// Switches the open database to appending update mode, updating the on-disk header.
    /// Matches C++ HashDBM::SetUpdateModeAppending().
    pub fn setUpdateModeAppending(self: *HashDBM, io: std.Io) Status {
        thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlock(io);
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        if (!self.impl.healthy) return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");
        self.impl.static_flags &= ~@as(u8, STATIC_FLAG_UPDATE_IN_PLACE);
        self.impl.static_flags |= STATIC_FLAG_UPDATE_APPENDING;
        return saveMetadata(
            io,
            self.impl.file,
            &self.impl.cyclic_magic,
            self.impl.static_flags,
            self.impl.offset_width,
            self.impl.align_pow,
            self.impl.num_buckets,
            self.impl.num_records.load(.acquire),
            self.impl.eff_data_size.load(.acquire),
            self.impl.file_size,
            self.impl.timestamp,
            self.impl.db_type,
            &self.impl.opaque_metadata,
            false,
        );
    }

    /// Validates every hash-bucket chain, checking that all record offsets lie within
    /// the valid record area. Matches C++ HashDBM::ValidateHashBuckets().
    pub fn validateHashBuckets(self: *HashDBM, io: std.Io) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        thread_util.acquireRwLockShared(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlockShared(io);
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        const max_chain_len = self.impl.num_records.load(.acquire) + 1;
        var i: i64 = 0;
        while (i < self.impl.num_buckets) : (i += 1) {
            const first_raw = self.impl.readBucket(io, i) catch
                return Status.initMsg(.BROKEN_DATA_ERROR, "bucket read error");
            if (first_raw == 0) continue;
            var cur_offset = decodeChildOffset(first_raw, self.impl.align_pow);
            var chain_len: i64 = 0;
            while (cur_offset != 0) {
                if (cur_offset < self.impl.record_base or cur_offset >= self.impl.file_size) {
                    return Status.initMsg(.BROKEN_DATA_ERROR, "record offset out of range");
                }
                chain_len += 1;
                if (chain_len > max_chain_len) {
                    return Status.initMsg(.BROKEN_DATA_ERROR, "bucket chain cycle detected");
                }
                const hdr = self.impl.readRecordHeaderFromFile(io, cur_offset) catch
                    return Status.initMsg(.BROKEN_DATA_ERROR, "record header read error");
                cur_offset = decodeChildOffset(hdr.child_offset, self.impl.align_pow);
            }
        }
        return Status.init(.SUCCESS);
    }

    /// Scans all records between record_base and end_offset, verifying magic checksum,
    /// extra CRC, bucket chain reachability, child bucket consistency, end offset,
    /// record count, and effective data size. Pass (-1, -1) to validate the whole file.
    /// Matches C++ HashDBM::ValidateRecords().
    pub fn validateRecords(self: *HashDBM, io: std.Io, record_base_arg: i64, end_offset_arg: i64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        thread_util.acquireRwLockShared(&self.impl.mutex, io, self.impl.lockPolicy(io)) catch |err|
            return thread_util.lockErrorToStatus(err);
        defer self.impl.mutex.unlockShared(io);
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");

        const act_file_size = self.impl.file.getSizeSimple();
        const base: i64 = if (record_base_arg < 0)
            self.impl.record_base
        else if (record_base_arg == 0)
            self.impl.file_size
        else
            record_base_arg;
        const raw_end: i64 = if (end_offset_arg < 0)
            std.math.maxInt(i64)
        else if (end_offset_arg == 0)
            self.impl.file_size
        else
            end_offset_arg;
        const end: i64 = @min(raw_end, act_file_size);

        var null_end_offset: i64 = -1;
        var act_count: i64 = 0;
        var act_eff_data_size: i64 = 0;
        const st = self.impl.validateRecordsRange(io, base, end, &null_end_offset, &act_count, &act_eff_data_size);
        if (!st.isOk()) return st;
        if (null_end_offset >= 0) {
            return Status.initMsg(.BROKEN_DATA_ERROR, "trailing zero or truncated record region");
        }

        const in_place = (self.impl.static_flags & STATIC_FLAG_UPDATE_IN_PLACE) != 0;
        if (base == self.impl.record_base and end == act_file_size) {
            if (act_count != self.impl.num_records.load(.acquire)) {
                return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent number of records");
            }
            if (in_place and act_eff_data_size != self.impl.eff_data_size.load(.acquire)) {
                return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent effective data size");
            }
        }
        return Status.init(.SUCCESS);
    }

    /// Returns true when the database would benefit from a rebuild.
    /// Matches C++ ShouldBeRebuilt: fires on bucket overflow or heavy fragmentation.
    pub fn shouldBeRebuiltInternal(self: *HashDBM) bool {
        if (!self.impl.open) return false;
        const nr = self.impl.num_records.load(.acquire);
        if (nr > self.impl.num_buckets) return true;
        const file_sz = self.impl.file.getSizeSimple();
        const record_section = file_sz - self.impl.record_base;
        if (record_section <= 0) return false;
        const min_record: i64 = 1 + @as(i64, self.impl.offset_width) + 3;
        const eds = self.impl.eff_data_size.load(.acquire);
        const total_rec = eds + min_record * nr;
        const aligned_min = (@as(i64, 1) << @intCast(self.impl.align_pow)) * nr;
        const min_total = total_rec + aligned_min;
        if (record_section > min_total * 2) return true;
        return false;
    }

    /// Fills `out` with the number of records. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::Count(int64_t* count).
    pub fn count(self: *HashDBM, out: *i64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.num_records.load(.acquire);
        return Status.init(.SUCCESS);
    }

    /// Fills `out` with the file size in bytes. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetFileSize(int64_t* size).
    pub fn getFileSize(self: *HashDBM, out: *i64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.impl.file.getSizeSimple();
        return Status.init(.SUCCESS);
    }

    /// Appends the file path to `out`. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetFilePath(std::string* path).
    pub fn getFilePath(self: *HashDBM, out: *std.ArrayList(u8)) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.clearRetainingCapacity();
        out.appendSlice(self.allocator, self.impl.path.items) catch return Status.init(.SYSTEM_ERROR);
        return Status.init(.SUCCESS);
    }

    /// Fills `out` with the modification timestamp. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::GetTimestamp(double* timestamp).
    pub fn getTimestamp(self: *HashDBM, out: *f64) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = @as(f64, @floatFromInt(self.impl.timestamp)) / 1e6;
        return Status.init(.SUCCESS);
    }

    /// Sets `out` to whether a rebuild would improve performance. Returns PRECONDITION_ERROR if not open.
    /// Matches C++ DBM::ShouldBeRebuilt(bool* tobe).
    pub fn shouldBeRebuilt(self: *HashDBM, out: *bool) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        out.* = self.shouldBeRebuiltInternal();
        return Status.init(.SUCCESS);
    }

    pub fn getOpaqueMetadata(self: *HashDBM) []const u8 {
        return &self.impl.opaque_metadata;
    }

    pub fn setOpaqueMetadata(self: *HashDBM, data: []const u8) Status {
        if (!self.impl.open) return Status.initMsg(.PRECONDITION_ERROR, "not opened");
        const copy_len = @min(data.len, OPAQUE_METADATA_SIZE);
        @memcpy(self.impl.opaque_metadata[0..copy_len], data[0..copy_len]);
        if (copy_len < OPAQUE_METADATA_SIZE) {
            @memset(self.impl.opaque_metadata[copy_len..], 0);
        }
        return Status.init(.SUCCESS);
    }

    pub fn setUpdateLogger(self: *HashDBM, logger: ?*dbm_mod.UpdateLogger) void {
        self.impl.update_logger = logger;
    }

    pub fn getUpdateLogger(self: *HashDBM) ?*dbm_mod.UpdateLogger {
        return self.impl.update_logger;
    }

    pub fn process(self: *HashDBM, io: std.Io, key: []const u8, proc: anytype, writable: bool) Status {
        return self.impl.process(io, key, proc, writable);
    }

    pub fn processMulti(self: *HashDBM, io: std.Io, comptime P: type, keys: []const []const u8, procs: []const *P, writable: bool) Status {
        return self.impl.processMulti(io, P, keys, procs, writable);
    }

    pub fn processFirst(self: *HashDBM, io: std.Io, proc: anytype, writable: bool) Status {
        return self.impl.processFirst(io, proc, writable);
    }

    pub fn processEach(self: *HashDBM, io: std.Io, proc: anytype, writable: bool) Status {
        return self.impl.processEach(io, proc, writable);
    }

    pub fn synchronize(self: *HashDBM, io: std.Io, hard: bool) Status {
        return self.impl.synchronizeImpl(io, hard);
    }

    pub fn clear(self: *HashDBM, io: std.Io) Status {
        return self.impl.clearImpl(io);
    }

    pub fn rebuild(self: *HashDBM, io: std.Io) Status {
        return self.impl.rebuildImpl(io, .{}, false, false);
    }

    pub fn rebuildAdvanced(self: *HashDBM, io: std.Io, params: TuningParameters, skip_broken_records: bool, sync_hard: bool) Status {
        return self.impl.rebuildImpl(io, params, skip_broken_records, sync_hard);
    }

    pub const Entry = struct {
        /// Borrowed from iterator's internal buffer.
        /// Valid only until the next call to next() or deinit().
        key: []const u8,
        /// Borrowed from iterator's internal buffer.
        /// Valid only until the next call to next() or deinit().
        value: []const u8,
    };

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
            self.key_buf.clearRetainingCapacity();
            self.value_buf.clearRetainingCapacity();
            const st = self.cursor.get(io, &self.key_buf, &self.value_buf);
            if (st.code == .INFEASIBLE_ERROR) return error.Infeasible;
            if (!st.isOk()) {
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

    pub const Cursor = struct {
        impl: *HashDBMIteratorImpl,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Cursor, io: std.Io) void {
            if (self.impl.dbm) |dbm| {
                dbm.mutex.lockUncancelable(io);
                defer dbm.mutex.unlock(io);
                for (0..dbm.iterators.items.len) |i| {
                    if (dbm.iterators.items[i] == self.impl) {
                        _ = dbm.iterators.orderedRemove(i);
                        break;
                    }
                }
            }
            self.impl.clearKeys();
            self.impl.keys.deinit(self.impl.allocator);
            self.allocator.destroy(self.impl);
        }

        // Every cursor call holds the database lock shared, as C++
        // HashDBMIteratorImpl does, so none runs while open, close, clear,
        // synchronize or rebuild holds it exclusively.
        pub fn first(self: *Cursor, io: std.Io) Status {
            const dbm = self.impl.dbm orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm.mutex.unlockShared(io);
            return dbm.iterFirst(io, self.impl);
        }

        pub fn jump(self: *Cursor, io: std.Io, key: []const u8) Status {
            const dbm = self.impl.dbm orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm.mutex.unlockShared(io);
            return dbm.iterJump(io, self.impl, key);
        }

        pub fn next(self: *Cursor, io: std.Io) Status {
            const dbm = self.impl.dbm orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm.mutex.unlockShared(io);
            return dbm.iterNext(io, self.impl);
        }

        pub fn last(self: *Cursor, io: std.Io) Status {
            _ = io;
            _ = self;
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }

        pub fn previous(self: *Cursor, io: std.Io) Status {
            _ = io;
            _ = self;
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }

        pub fn jumpLower(self: *Cursor, io: std.Io, key: []const u8, inclusive: bool) Status {
            _ = io;
            _ = self;
            _ = key;
            _ = inclusive;
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }

        pub fn jumpUpper(self: *Cursor, io: std.Io, key: []const u8, inclusive: bool) Status {
            _ = io;
            _ = self;
            _ = key;
            _ = inclusive;
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }

        pub fn process(self: *Cursor, io: std.Io, proc: anytype, writable: bool) Status {
            const dbm = self.impl.dbm orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm.mutex.unlockShared(io);
            return dbm.iterProcess(io, self.impl, proc, writable);
        }

        pub fn get(self: *Cursor, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
            const dbm = self.impl.dbm orelse return Status.initMsg(.PRECONDITION_ERROR, "orphaned iterator");
            thread_util.acquireRwLockShared(&dbm.mutex, io, dbm.lockPolicy(io)) catch |err|
                return thread_util.lockErrorToStatus(err);
            defer dbm.mutex.unlockShared(io);
            return dbm.iterGet(io, self.impl, key_out, value_out);
        }

        pub fn set(self: *Cursor, io: std.Io, value: []const u8, old_key: ?*std.ArrayList(u8), old_value: ?*std.ArrayList(u8)) Status {
            const SetProc = struct {
                value: []const u8,
                old_key: ?*std.ArrayList(u8),
                old_value: ?*std.ArrayList(u8),
                allocator: std.mem.Allocator,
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
            var proc = SetProc{ .value = value, .old_key = old_key, .old_value = old_value, .allocator = self.allocator };
            const st = self.process(io, &proc, true);
            if (!st.isOk()) return st;
            return proc.status;
        }

        pub fn remove(self: *Cursor, io: std.Io, old_key: ?*std.ArrayList(u8), old_value: ?*std.ArrayList(u8)) Status {
            const RemoveProc = struct {
                old_key: ?*std.ArrayList(u8),
                old_value: ?*std.ArrayList(u8),
                allocator: std.mem.Allocator,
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
            var proc = RemoveProc{ .old_key = old_key, .old_value = old_value, .allocator = self.allocator };
            const st = self.process(io, &proc, true);
            if (!st.isOk()) return st;
            return proc.status;
        }

        pub fn step(self: *Cursor, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
            const st = self.get(io, key_out, value_out);
            if (!st.isOk()) return st;
            // As C++ DBM::Iterator::Step: running off the end is SUCCESS, any other
            // failure to advance (e.g. a lock timeout) is reported.
            const next_st = self.next(io);
            if (next_st.code == .NOT_FOUND_ERROR) return Status.init(.SUCCESS);
            return next_st;
        }
    };

    /// Return a Zig-style iterator positioned at the first record.
    /// The caller must call deinit() when done.
    pub fn iterate(self: *HashDBM, alloc: std.mem.Allocator, io: std.Io) !Iterator {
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
    pub fn iterateFrom(self: *HashDBM, alloc: std.mem.Allocator, io: std.Io, key: []const u8) !Iterator {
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

    pub fn makeCursor(self: *HashDBM, io: std.Io) !Cursor {
        const iter_impl = try self.allocator.create(HashDBMIteratorImpl);
        errdefer self.allocator.destroy(iter_impl);
        iter_impl.* = HashDBMIteratorImpl{
            .dbm = self.impl,
            .bucket_index = -1, // exhausted until first(io) called
            .keys = .empty,
            .allocator = self.allocator,
        };
        try thread_util.acquireRwLock(&self.impl.mutex, io, self.impl.lockPolicy(io));
        defer self.impl.mutex.unlock(io);
        try self.impl.iterators.append(self.allocator, iter_impl);
        return Cursor{ .impl = iter_impl, .allocator = self.allocator };
    }

    pub fn compareExchange(self: *HashDBM, io: std.Io, key: []const u8, expected: dbm_mod.CompareExpected, desired: dbm_mod.CompareDesired, actual_out: ?*std.ArrayList(u8), found_out: ?*bool) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorCompareExchange{
            .status = &status,
            .expected = expected,
            .desired = desired,
            .allocator = self.allocator,
            .actual_out = actual_out,
            .found_out = found_out,
        };
        const st = self.impl.process(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn increment(self: *HashDBM, io: std.Io, key: []const u8, delta: i64, current_out: ?*i64, initial: i64) Status {
        var status = Status.init(.SUCCESS);
        var proc = ProcessorIncrement{
            .status = &status,
            .delta = delta,
            .current_out = current_out,
            .initial = initial,
        };
        const st = self.impl.process(io, key, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn incrementSimple(self: *HashDBM, io: std.Io, key: []const u8, delta: i64, initial: i64) i64 {
        var result: i64 = initial;
        _ = self.increment(io, key, delta, &result, initial);
        return result;
    }

    pub fn popFirst(self: *HashDBM, io: std.Io, key_out: ?*std.ArrayList(u8), value_out: ?*std.ArrayList(u8)) Status {
        var status = Status.init(.SUCCESS);
        var proc = dbm_mod.ProcessorPopFirst{
            .status = &status,
            .key_out = key_out,
            .value_out = value_out,
            .allocator = self.allocator,
        };
        const st = self.impl.processFirst(io, &proc, true);
        if (!st.isOk()) return st;
        return status;
    }

    pub fn pushLast(self: *HashDBM, io: std.Io, value: []const u8, wtime: f64, key_out: ?*std.ArrayList(u8)) Status {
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

    /// Returns a list of property name/value pairs describing the database.
    /// Caller owns the returned list and all strings within it.
    pub fn inspect(self: *HashDBM, allocator: std.mem.Allocator, io: std.Io) !std.ArrayList([2][]u8) {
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
        try add(&list, allocator, "class", "HashDBM");
        if (self.impl.open) {
            const healthy_s = if (self.impl.healthy) "true" else "false";
            try add(&list, allocator, "healthy", healthy_s);
            const ar_s = if (self.impl.auto_restored) "true" else "false";
            try add(&list, allocator, "auto_restored", ar_s);
            try add(&list, allocator, "path", self.impl.path.items);
            const cm = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.cyclic_magic});
            defer allocator.free(cm);
            try add(&list, allocator, "cyclic_magic", cm);
            const pkg_maj = try std.fmt.allocPrint(allocator, "{d}", .{PKG_MAJOR_VERSION});
            defer allocator.free(pkg_maj);
            try add(&list, allocator, "pkg_major_version", pkg_maj);
            const pkg_min = try std.fmt.allocPrint(allocator, "{d}", .{PKG_MINOR_VERSION});
            defer allocator.free(pkg_min);
            try add(&list, allocator, "pkg_minor_version", pkg_min);
            const sf = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.static_flags});
            defer allocator.free(sf);
            try add(&list, allocator, "static_flags", sf);
            const ow = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.offset_width});
            defer allocator.free(ow);
            try add(&list, allocator, "offset_width", ow);
            const ap = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.align_pow});
            defer allocator.free(ap);
            try add(&list, allocator, "align_pow", ap);
            const cf = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.closure_flags});
            defer allocator.free(cf);
            try add(&list, allocator, "closure_flags", cf);
            const nb = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.num_buckets});
            defer allocator.free(nb);
            try add(&list, allocator, "num_buckets", nb);
            const nr = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.num_records.load(.acquire)});
            defer allocator.free(nr);
            try add(&list, allocator, "num_records", nr);
            const eds = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.eff_data_size.load(.acquire)});
            defer allocator.free(eds);
            try add(&list, allocator, "eff_data_size", eds);
            const fsz = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.file_size});
            defer allocator.free(fsz);
            try add(&list, allocator, "file_size", fsz);
            const ts_f: f64 = @as(f64, @floatFromInt(self.impl.timestamp)) / 1_000_000.0;
            const ts = try std.fmt.allocPrint(allocator, "{d:.6}", .{ts_f});
            defer allocator.free(ts);
            try add(&list, allocator, "timestamp", ts);
            const dbt = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.db_type});
            defer allocator.free(dbt);
            try add(&list, allocator, "db_type", dbt);
            const shift_bits: i32 = self.impl.offset_width * 8 + self.impl.align_pow;
            const max_fsz: i64 = if (shift_bits >= 63)
                std.math.maxInt(i64)
            else
                @as(i64, 1) << @intCast(shift_bits);
            const mfs = try std.fmt.allocPrint(allocator, "{d}", .{max_fsz});
            defer allocator.free(mfs);
            try add(&list, allocator, "max_file_size", mfs);
            const rb = try std.fmt.allocPrint(allocator, "{d}", .{self.impl.record_base});
            defer allocator.free(rb);
            try add(&list, allocator, "record_base", rb);
            const update_mode = if (self.impl.static_flags & STATIC_FLAG_UPDATE_IN_PLACE != 0)
                "in-place"
            else if (self.impl.static_flags & STATIC_FLAG_UPDATE_APPENDING != 0)
                "appending"
            else
                "unknown";
            try add(&list, allocator, "update_mode", update_mode);
            const crc_mode = switch (self.impl.static_flags & STATIC_FLAG_RECORD_CRC_32) {
                STATIC_FLAG_RECORD_CRC_8 => "crc-8",
                STATIC_FLAG_RECORD_CRC_16 => "crc-16",
                STATIC_FLAG_RECORD_CRC_32 => "crc-32",
                else => "none",
            };
            try add(&list, allocator, "record_crc_mode", crc_mode);
            const comp_mode = switch (self.impl.static_flags & STATIC_FLAG_RECORD_COMP_EXTRA) {
                STATIC_FLAG_RECORD_COMP_ZLIB => "zlib",
                STATIC_FLAG_RECORD_COMP_ZSTD => "zstd",
                STATIC_FLAG_RECORD_COMP_LZ4 => "lz4",
                STATIC_FLAG_RECORD_COMP_LZMA => "lzma",
                STATIC_FLAG_RECORD_COMP_RC4 => "rc4",
                STATIC_FLAG_RECORD_COMP_AES => "aes",
                else => "none",
            };
            try add(&list, allocator, "record_comp_mode", comp_mode);
        }
        return list;
    }

    /// Returns the internal File handle. Acquires a shared lock. For testing only.
    /// Returns the database type stored in the file header. Matches C++ GetDatabaseType().
    pub fn getDatabaseType(self: *HashDBM) i32 {
        return self.impl.db_type;
    }

    /// Sets the database type in the file header. Persisted on next synchronize/close.
    /// Matches C++ SetDatabaseType(). Returns PRECONDITION_ERROR if the file is not open for writing.
    pub fn setDatabaseType(self: *HashDBM, db_type: u32) Status {
        if (!self.impl.writable) return Status.initMsg(.PRECONDITION_ERROR, "not writable");
        self.impl.db_type = @intCast(db_type);
        return Status.init(.SUCCESS);
    }

    pub fn getInternalFile(self: *HashDBM, io: std.Io) file_mod.File {
        self.impl.mutex.lockSharedUncancelable(io);
        defer self.impl.mutex.unlockShared(io);
        return self.impl.file;
    }

    // -----------------------------------------------------------------------
    // Static methods (Phase 5.1)
    // -----------------------------------------------------------------------

    /// Returns the CRC byte-width encoded in static_flags.
    /// 0=none, 1=crc8, 2=crc16, 4=crc32.
    /// Matches C++ HashDBM::GetCRCWidthFromStaticFlags().
    pub fn getCRCWidthFromStaticFlags(static_flags: i32) i32 {
        return crcWidthFromStaticFlags(@intCast(static_flags & 0xFF));
    }

    /// Reads the 128-byte metadata header from a file.
    /// On success fills all output parameters.
    /// If cyclic magic front != back, sets cyclic_magic_out to -1 but still returns SUCCESS.
    /// Matches C++ HashDBM::ReadMetadata().
    pub fn readMetadata(
        io: std.Io,
        file: File,
        cyclic_magic_out: *i32,
        pkg_major_version_out: *i32,
        pkg_minor_version_out: *i32,
        static_flags_out: *i32,
        offset_width_out: *i32,
        align_pow_out: *i32,
        closure_flags_out: *i32,
        num_buckets_out: *i64,
        num_records_out: *i64,
        eff_data_size_out: *i64,
        file_size_out: *i64,
        timestamp_out: *i64,
        db_type_out: *i32,
        opaque_out: []u8,
    ) Status {
        const file_sz = file.getSizeSimple();
        if (file_sz < METADATA_SIZE) return Status.initMsg(.BROKEN_DATA_ERROR, "too small metadata");
        var buf: [METADATA_SIZE]u8 = undefined;
        const st = file.read(io, 0, &buf);
        if (!st.isOk()) return st;
        if (!std.mem.eql(u8, buf[0..9], META_MAGIC)) return Status.initMsg(.BROKEN_DATA_ERROR, "bad magic data");
        const cm_front: i32 = buf[9];
        pkg_major_version_out.* = buf[10];
        pkg_minor_version_out.* = buf[11];
        static_flags_out.* = buf[12];
        offset_width_out.* = buf[13];
        align_pow_out.* = buf[14];
        closure_flags_out.* = buf[15];
        num_buckets_out.* = std.mem.readInt(i64, buf[16..24], .big);
        num_records_out.* = std.mem.readInt(i64, buf[24..32], .big);
        eff_data_size_out.* = std.mem.readInt(i64, buf[32..40], .big);
        file_size_out.* = std.mem.readInt(i64, buf[40..48], .big);
        timestamp_out.* = std.mem.readInt(i64, buf[48..56], .big);
        db_type_out.* = std.mem.readInt(i16, buf[56..58], .big);
        const copy_len = @min(opaque_out.len, OPAQUE_METADATA_SIZE);
        @memcpy(opaque_out[0..copy_len], buf[62 .. 62 + copy_len]);
        const cm_back: i32 = buf[127];
        cyclic_magic_out.* = if (cm_front == cm_back) cm_front else -1;
        return Status.init(.SUCCESS);
    }

    /// Finds the record base offset and format parameters from a HashDBM file header.
    /// Matches C++ HashDBM::FindRecordBase().
    pub fn findRecordBase(
        io: std.Io,
        file: File,
        record_base_out: *i64,
        static_flags_out: *i32,
        offset_width_out: *i32,
        align_pow_out: *i32,
        last_sync_size_out: *i64,
    ) Status {
        const file_sz = file.getSizeSimple();
        if (file_sz < METADATA_SIZE) return Status.initMsg(.BROKEN_DATA_ERROR, "too small file");
        var buf: [METADATA_SIZE]u8 = undefined;
        const st = file.read(io, 0, &buf);
        if (!st.isOk()) return st;
        if (!std.mem.eql(u8, buf[0..9], META_MAGIC)) return Status.initMsg(.BROKEN_DATA_ERROR, "bad magic data");
        const sf: i32 = buf[12];
        const ow: i32 = buf[13];
        const ap: i32 = buf[14];
        const nb = std.mem.readInt(i64, buf[16..24], .big);
        const fsz = std.mem.readInt(i64, buf[40..48], .big);
        if (ow < MIN_OFFSET_WIDTH or ow > MAX_OFFSET_WIDTH) return Status.initMsg(.BROKEN_DATA_ERROR, "invalid offset width");
        if (ap < 0 or ap > MAX_ALIGN_POW) return Status.initMsg(.BROKEN_DATA_ERROR, "invalid alignment power");
        if (nb < 1 or nb > MAX_NUM_BUCKETS) return Status.initMsg(.BROKEN_DATA_ERROR, "invalid number of buckets");
        const rb = recordBaseOffset(nb, ow, ap);
        if (rb > file_sz) return Status.initMsg(.BROKEN_DATA_ERROR, "file smaller than record_base");
        static_flags_out.* = sf;
        offset_width_out.* = ow;
        align_pow_out.* = ap;
        record_base_out.* = rb;
        const cm_front = buf[9];
        const cm_back = buf[127];
        last_sync_size_out.* = if (cm_front == cm_back) fsz else 0;
        return Status.init(.SUCCESS);
    }

    // -----------------------------------------------------------------------
    // Import instance methods (Phase 5.2)
    // -----------------------------------------------------------------------

    /// Imports records from a HashDBM File object in forward order (first-to-last).
    /// Matches C++ HashDBM::ImportFromFileForward(File*, ...).
    pub fn importFromFileForwardFile(
        self: *HashDBM,
        io: std.Io,
        file: File,
        skip_broken_records: bool,
        record_base: i64,
        end_offset: i64,
    ) Status {
        if (!self.impl.open or !self.impl.writable)
            return Status.initMsg(.PRECONDITION_ERROR, "not open or not writable");
        if (!self.impl.healthy)
            return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        var src_rb: i64 = 0;
        var src_sf: i32 = 0;
        var src_ow: i32 = DEFAULT_OFFSET_WIDTH;
        var src_ap: i32 = DEFAULT_ALIGN_POW;
        var last_sync: i64 = 0;
        {
            const st = HashDBM.findRecordBase(io, file, &src_rb, &src_sf, &src_ow, &src_ap, &last_sync);
            if (!st.isOk()) return st;
        }

        const eff_rb: i64 = if (record_base >= 0) record_base else src_rb;
        const file_sz = file.getSizeSimple();
        var eff_end: i64 = if (end_offset > 0) @min(end_offset, file_sz) else if (end_offset == 0) (if (last_sync > eff_rb) last_sync else file_sz) else file_sz;
        if (eff_end > file_sz) eff_end = file_sz;

        const src_sf_u8: u8 = @intCast(src_sf & 0xFF);
        if (!isCompSupportedFromStaticFlags(src_sf_u8)) {
            return Status.initMsg(.NOT_IMPLEMENTED_ERROR, "unsupported compression");
        }
        const src_cw = crcWidthFromStaticFlags(src_sf_u8);
        const src_is_zlib = (src_sf_u8 & STATIC_FLAG_RECORD_COMP_EXTRA) == STATIC_FLAG_RECORD_COMP_ZLIB;

        const align_size: i64 = @as(i64, 1) << @intCast(@as(u6, @intCast(@max(0, src_ap))));
        var offset: i64 = eff_rb;

        while (offset < eff_end) {
            var hdr_buf: [64]u8 = undefined;
            const avail: i64 = eff_end - offset;
            const read_n: usize = @intCast(@min(64, avail));
            const st_r = file.read(io, offset, hdr_buf[0..read_n]);
            if (!st_r.isOk()) {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return st_r;
            }

            const magic = hdr_buf[0];
            const op = magic & 0xC0;

            const hdr = readRecordHeaderAllowLegacyVoidWithCRC(hdr_buf[0..read_n], src_ow, src_cw) orelse {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "bad record header in import");
            };

            const whole_size: i64 = std.math.cast(i64, resolveRecordWholeSizeWithCRC(file, io, offset, eff_end, src_ow, src_ap, src_cw, hdr)) orelse {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "record size overflow in import");
            };
            if (whole_size <= 0 or whole_size > eff_end - offset) {
                if (skip_broken_records) {
                    offset += align_size;
                    continue;
                }
                return Status.initMsg(.BROKEN_DATA_ERROR, "invalid record size in import");
            }

            if (op == RECORD_MAGIC_SET or op == RECORD_MAGIC_ADD) {
                const kv_size = hdr.key_size + hdr.value_size;
                const kv_buf = self.allocator.alloc(u8, kv_size) catch return Status.init(.SYSTEM_ERROR);
                defer self.allocator.free(kv_buf);
                const kv_off = offset + @as(i64, @intCast(hdr.header_size));
                const st_kv = file.read(io, kv_off, kv_buf);
                if (!st_kv.isOk()) {
                    if (skip_broken_records) {
                        offset += whole_size;
                        continue;
                    }
                    return st_kv;
                }
                const key = kv_buf[0..hdr.key_size];
                const raw_value = kv_buf[hdr.key_size..kv_size];
                const chk_ok = ((hdr.magic & 0x3F) == computeMagicChecksum(key, raw_value)) and
                    (src_cw == 0 or hdr.crc_value == computeRecordCRC(src_cw, key, raw_value));
                if (!chk_ok) {
                    if (skip_broken_records) {
                        offset += whole_size;
                        continue;
                    }
                    return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent record checksum in import");
                }
                var decomp_buf: ?[]u8 = null;
                defer if (decomp_buf) |b| self.allocator.free(b);
                const value: []const u8 = if (src_is_zlib) blk: {
                    decomp_buf = decompressZlibRaw(self.allocator, raw_value) catch {
                        if (skip_broken_records) {
                            offset += whole_size;
                            continue;
                        }
                        return Status.initMsg(.BROKEN_DATA_ERROR, "decompression failed in import");
                    };
                    break :blk decomp_buf.?;
                } else raw_value;
                const st_set = self.set(io, key, value, true, null);
                if (!st_set.isOk()) {
                    if (skip_broken_records) {
                        offset += whole_size;
                        continue;
                    }
                    return st_set;
                }
            } else if (op == RECORD_MAGIC_REMOVE) {
                const key_buf = self.allocator.alloc(u8, hdr.key_size) catch return Status.init(.SYSTEM_ERROR);
                defer self.allocator.free(key_buf);
                if (hdr.key_size > 0) {
                    const key_off = offset + @as(i64, @intCast(hdr.header_size));
                    const st_k = file.read(io, key_off, key_buf);
                    if (!st_k.isOk()) {
                        if (skip_broken_records) {
                            offset += whole_size;
                            continue;
                        }
                        return st_k;
                    }
                }
                const chk_ok = ((hdr.magic & 0x3F) == computeMagicChecksum(key_buf, "")) and
                    (src_cw == 0 or hdr.crc_value == computeRecordCRC(src_cw, key_buf, ""));
                if (!chk_ok) {
                    if (skip_broken_records) {
                        offset += whole_size;
                        continue;
                    }
                    return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent remove checksum in import");
                }
                _ = self.remove(io, key_buf);
            }
            // VOID records: skip

            offset += whole_size;
        }
        return Status.init(.SUCCESS);
    }

    /// Imports records from a HashDBM file by path, in forward order.
    /// Matches C++ HashDBM::ImportFromFileForward(const std::string&, ...).
    pub fn importFromFileForward(
        self: *HashDBM,
        io: std.Io,
        path: []const u8,
        skip_broken_records: bool,
        record_base: i64,
        end_offset: i64,
    ) Status {
        const sf = file_mod.StdFile.create(self.allocator) catch return Status.init(.SYSTEM_ERROR);
        var file = sf.asFile();
        defer file.deinit(self.allocator);
        {
            const st = file.open(io, path, false, .{ .no_lock = true }); // import source; caller ensures no concurrent writes
            if (!st.isOk()) return st;
        }
        defer _ = file.close(io);
        return self.importFromFileForwardFile(io, file, skip_broken_records, record_base, end_offset);
    }

    /// Imports records from a HashDBM File object in backward order (last-to-first).
    /// This ensures the latest record for each key wins, which is correct for
    /// UPDATE_APPENDING mode databases.
    /// Matches C++ HashDBM::ImportFromFileBackward(File*, ...).
    pub fn importFromFileBackwardFile(
        self: *HashDBM,
        io: std.Io,
        file: File,
        skip_broken_records: bool,
        record_base: i64,
        end_offset: i64,
    ) Status {
        if (!self.impl.open or !self.impl.writable)
            return Status.initMsg(.PRECONDITION_ERROR, "not open or not writable");
        if (!self.impl.healthy)
            return Status.initMsg(.PRECONDITION_ERROR, "not healthy database");

        var src_rb: i64 = 0;
        var src_sf: i32 = 0;
        var src_ow: i32 = DEFAULT_OFFSET_WIDTH;
        var src_ap: i32 = DEFAULT_ALIGN_POW;
        var last_sync: i64 = 0;
        {
            const st = HashDBM.findRecordBase(io, file, &src_rb, &src_sf, &src_ow, &src_ap, &last_sync);
            if (!st.isOk()) return st;
        }

        const eff_rb: i64 = if (record_base >= 0) record_base else src_rb;
        const file_sz = file.getSizeSimple();
        var eff_end: i64 = if (end_offset > 0) @min(end_offset, file_sz) else if (end_offset == 0) (if (last_sync > eff_rb) last_sync else file_sz) else file_sz;
        if (eff_end > file_sz) eff_end = file_sz;

        const src_sf_u8: u8 = @intCast(src_sf & 0xFF);
        if (!isCompSupportedFromStaticFlags(src_sf_u8)) {
            return Status.initMsg(.NOT_IMPLEMENTED_ERROR, "unsupported compression");
        }
        const src_cw = crcWidthFromStaticFlags(src_sf_u8);
        const src_is_zlib = (src_sf_u8 & STATIC_FLAG_RECORD_COMP_EXTRA) == STATIC_FLAG_RECORD_COMP_ZLIB;

        const align_size: i64 = @as(i64, 1) << @intCast(@as(u6, @intCast(@max(0, src_ap))));

        // Pass 1: collect all non-VOID record offsets via forward scan.
        var offsets: std.ArrayListUnmanaged(i64) = .empty;
        defer offsets.deinit(self.allocator);

        {
            var offset: i64 = eff_rb;
            while (offset < eff_end) {
                var hdr_buf: [64]u8 = undefined;
                const avail: i64 = eff_end - offset;
                const read_n: usize = @intCast(@min(64, avail));
                const st_r = file.read(io, offset, hdr_buf[0..read_n]);
                if (!st_r.isOk()) {
                    if (skip_broken_records) {
                        offset += align_size;
                        continue;
                    }
                    return st_r;
                }
                const magic = hdr_buf[0];
                const hdr = readRecordHeaderAllowLegacyVoidWithCRC(hdr_buf[0..read_n], src_ow, src_cw) orelse {
                    if (skip_broken_records) {
                        offset += align_size;
                        continue;
                    }
                    return Status.initMsg(.BROKEN_DATA_ERROR, "bad record header");
                };
                const whole_size: i64 = std.math.cast(i64, resolveRecordWholeSizeWithCRC(file, io, offset, eff_end, src_ow, src_ap, src_cw, hdr)) orelse {
                    if (skip_broken_records) {
                        offset += align_size;
                        continue;
                    }
                    return Status.initMsg(.BROKEN_DATA_ERROR, "record size overflow");
                };
                if (whole_size <= 0 or whole_size > eff_end - offset) {
                    if (skip_broken_records) {
                        offset += align_size;
                        continue;
                    }
                    return Status.initMsg(.BROKEN_DATA_ERROR, "invalid record size");
                }
                const op = magic & 0xC0;
                if (op != RECORD_MAGIC_VOID) {
                    offsets.append(self.allocator, offset) catch return Status.init(.SYSTEM_ERROR);
                }
                offset += whole_size;
            }
        }

        // Pass 2: process in reverse order.
        // dead_set tracks keys already handled (either set or deleted by a later record).
        var dead_set: std.StringHashMapUnmanaged(void) = .{};
        defer {
            var it = dead_set.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
            }
            dead_set.deinit(self.allocator);
        }

        var i: usize = offsets.items.len;
        while (i > 0) {
            i -= 1;
            const offset = offsets.items[i];

            var hdr_buf: [64]u8 = undefined;
            const avail: i64 = eff_end - offset;
            const read_n: usize = @intCast(@min(64, avail));
            const st_r2 = file.read(io, offset, hdr_buf[0..read_n]);
            if (!st_r2.isOk()) {
                if (skip_broken_records) continue;
                return st_r2;
            }

            const magic = hdr_buf[0];
            const op = magic & 0xC0;

            const hdr = readRecordHeaderWithCRC(hdr_buf[0..read_n], src_ow, src_cw) orelse continue;

            // Read the key.
            const key_buf = self.allocator.alloc(u8, hdr.key_size) catch return Status.init(.SYSTEM_ERROR);
            defer self.allocator.free(key_buf);
            const key_off = offset + @as(i64, @intCast(hdr.header_size));
            {
                const st_k = file.read(io, key_off, key_buf);
                if (!st_k.isOk()) {
                    if (skip_broken_records) continue;
                    return st_k;
                }
            }
            const key: []const u8 = key_buf;

            if (op == RECORD_MAGIC_SET or op == RECORD_MAGIC_ADD) {
                // Skip if a later record already handled this key.
                if (dead_set.contains(key)) continue;

                // Read value.
                const val_buf = self.allocator.alloc(u8, hdr.value_size) catch return Status.init(.SYSTEM_ERROR);
                defer self.allocator.free(val_buf);
                const val_off = key_off + @as(i64, @intCast(hdr.key_size));
                {
                    const st_v = file.read(io, val_off, val_buf);
                    if (!st_v.isOk()) {
                        if (skip_broken_records) continue;
                        return st_v;
                    }
                }
                const chk_ok = ((hdr.magic & 0x3F) == computeMagicChecksum(key, val_buf)) and
                    (src_cw == 0 or hdr.crc_value == computeRecordCRC(src_cw, key, val_buf));
                if (!chk_ok) {
                    if (skip_broken_records) continue;
                    return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent record checksum in import");
                }
                var decomp_buf: ?[]u8 = null;
                defer if (decomp_buf) |b| self.allocator.free(b);
                const final_val: []const u8 = if (src_is_zlib) blk: {
                    decomp_buf = decompressZlibRaw(self.allocator, val_buf) catch {
                        if (skip_broken_records) continue;
                        return Status.initMsg(.BROKEN_DATA_ERROR, "decompression failed in import");
                    };
                    break :blk decomp_buf.?;
                } else val_buf;

                // overwrite=false so later (already imported) records win over earlier ones.
                const st_set = self.set(io, key, final_val, false, null);
                if (!st_set.isOk() and st_set.code != .DUPLICATION_ERROR) {
                    if (skip_broken_records) continue;
                    return st_set;
                }
                // Mark key as handled so earlier records for this key are skipped.
                const key_copy = self.allocator.dupe(u8, key) catch return Status.init(.SYSTEM_ERROR);
                dead_set.put(self.allocator, key_copy, {}) catch {
                    self.allocator.free(key_copy);
                    return Status.init(.SYSTEM_ERROR);
                };
            } else if (op == RECORD_MAGIC_REMOVE) {
                const rem_chk_ok = ((hdr.magic & 0x3F) == computeMagicChecksum(key, "")) and
                    (src_cw == 0 or hdr.crc_value == computeRecordCRC(src_cw, key, ""));
                if (!rem_chk_ok) {
                    if (skip_broken_records) continue;
                    return Status.initMsg(.BROKEN_DATA_ERROR, "inconsistent remove checksum in import");
                }
                // REMOVE record — if no later SET imported this key, mark dead so earlier ADDs are skipped.
                if (!dead_set.contains(key)) {
                    const key_copy = self.allocator.dupe(u8, key) catch return Status.init(.SYSTEM_ERROR);
                    dead_set.put(self.allocator, key_copy, {}) catch {
                        self.allocator.free(key_copy);
                        return Status.init(.SYSTEM_ERROR);
                    };
                }
            }
        }
        return Status.init(.SUCCESS);
    }

    /// Imports records from a HashDBM file by path, in backward order.
    /// Matches C++ HashDBM::ImportFromFileBackward(const std::string&, ...).
    pub fn importFromFileBackward(
        self: *HashDBM,
        io: std.Io,
        path: []const u8,
        skip_broken_records: bool,
        record_base: i64,
        end_offset: i64,
    ) Status {
        const sf = file_mod.StdFile.create(self.allocator) catch return Status.init(.SYSTEM_ERROR);
        var file = sf.asFile();
        defer file.deinit(self.allocator);
        {
            const st = file.open(io, path, false, .{ .no_lock = true }); // import source; caller ensures no concurrent writes
            if (!st.isOk()) return st;
        }
        defer _ = file.close(io);
        return self.importFromFileBackwardFile(io, file, skip_broken_records, record_base, end_offset);
    }

    /// Restores a broken HashDBM database by creating a new valid copy.
    /// Matches C++ HashDBM::RestoreDatabase().
    pub fn restoreDatabase(
        allocator: std.mem.Allocator,
        io: std.Io,
        old_path: []const u8,
        new_path: []const u8,
        end_offset: i64,
        cipher_key: []const u8,
    ) Status {
        _ = cipher_key; // Zig port does not implement compression/encryption

        // Open old file read-only to inspect format.
        const old_sf = file_mod.StdFile.create(allocator) catch return Status.init(.SYSTEM_ERROR);
        var old_file = old_sf.asFile();
        defer old_file.deinit(allocator);
        {
            const st = old_file.open(io, old_path, false, .{ .no_lock = true }); // restore source; may be broken/unlocked
            if (!st.isOk()) return st;
        }
        defer _ = old_file.close(io);

        // Read format parameters.
        var src_rb: i64 = 0;
        var src_sf_flags: i32 = 0;
        var src_ow: i32 = DEFAULT_OFFSET_WIDTH;
        var src_ap: i32 = DEFAULT_ALIGN_POW;
        var last_sync: i64 = 0;
        const st_rb = HashDBM.findRecordBase(io, old_file, &src_rb, &src_sf_flags, &src_ow, &src_ap, &last_sync);
        if (!st_rb.isOk()) return st_rb;

        // Read full metadata for num_buckets, db_type, opaque, etc.
        var cm: i32 = 0;
        var pmaj: i32 = 0;
        var pmin: i32 = 0;
        var cf: i32 = 0;
        var nb: i64 = DEFAULT_NUM_BUCKETS;
        var nr: i64 = 0;
        var eds: i64 = 0;
        var fsz: i64 = 0;
        var ts: i64 = 0;
        var db_type: i32 = 0;
        var opaque_buf: [OPAQUE_METADATA_SIZE]u8 = @splat(0);
        if (HashDBM.readMetadata(io, old_file, &cm, &pmaj, &pmin, &src_sf_flags, &src_ow, &src_ap, &cf, &nb, &nr, &eds, &fsz, &ts, &db_type, &opaque_buf).isOk()) {
            if (src_ow < MIN_OFFSET_WIDTH or src_ow > MAX_OFFSET_WIDTH) src_ow = DEFAULT_OFFSET_WIDTH;
            if (src_ap < 0 or src_ap > MAX_ALIGN_POW) src_ap = DEFAULT_ALIGN_POW;
            if (nb < 1 or nb > MAX_NUM_BUCKETS) nb = DEFAULT_NUM_BUCKETS;
        }

        const file_sz = old_file.getSizeSimple();
        const eff_end: i64 = if (end_offset < 0) file_sz else if (end_offset == 0) (if (last_sync > src_rb) last_sync else file_sz) else @min(end_offset, file_sz);

        var update_mode: UpdateMode = .default;
        if (src_sf_flags & @as(i32, STATIC_FLAG_UPDATE_IN_PLACE) != 0) {
            update_mode = .in_place;
        } else if (src_sf_flags & @as(i32, STATIC_FLAG_UPDATE_APPENDING) != 0) {
            update_mode = .appending;
        }
        const sf_u8: u8 = @intCast(src_sf_flags & 0xFF);
        const record_crc_mode: RecordCRCMode = switch (sf_u8 & STATIC_FLAG_RECORD_CRC_32) {
            STATIC_FLAG_RECORD_CRC_8 => .crc_8,
            STATIC_FLAG_RECORD_CRC_16 => .crc_16,
            STATIC_FLAG_RECORD_CRC_32 => .crc_32,
            else => .none,
        };
        const record_comp_mode: RecordCompressionMode = switch (sf_u8 & STATIC_FLAG_RECORD_COMP_EXTRA) {
            STATIC_FLAG_RECORD_COMP_ZLIB => .zlib,
            STATIC_FLAG_RECORD_COMP_ZSTD => .zstd,
            STATIC_FLAG_RECORD_COMP_LZ4 => .lz4,
            STATIC_FLAG_RECORD_COMP_LZMA => .lzma,
            STATIC_FLAG_RECORD_COMP_RC4 => .rc4,
            STATIC_FLAG_RECORD_COMP_AES => .aes,
            else => .none,
        };

        // Create new database.
        const new_sf = file_mod.StdFile.create(allocator) catch return Status.init(.SYSTEM_ERROR);
        var new_db = HashDBM.init(new_sf.asFile(), nb, allocator) catch {
            new_sf.asFile().deinit(allocator);
            return Status.init(.SYSTEM_ERROR);
        };
        defer new_db.deinit(io);
        {
            const params = TuningParameters{
                .num_buckets = nb,
                .offset_width = src_ow,
                .align_pow = src_ap,
                .update_mode = update_mode,
                .record_crc_mode = record_crc_mode,
                .record_comp_mode = record_comp_mode,
            };
            const st = new_db.openAdvanced(io, new_path, true, .{ .truncate = true }, params);
            if (!st.isOk()) return st;
        }
        new_db.impl.db_type = db_type;
        @memcpy(&new_db.impl.opaque_metadata, &opaque_buf);

        // Import records using path-based variants (the old file is still open for reading).
        const st_import = if (update_mode == .appending)
            new_db.importFromFileBackward(io, old_path, true, src_rb, eff_end)
        else
            new_db.importFromFileForward(io, old_path, true, src_rb, eff_end);
        if (!st_import.isOk()) return st_import;

        return new_db.close(io);
    }

    // -----------------------------------------------------------------------
    // Phase 6: Base class methods
    // -----------------------------------------------------------------------

    /// Creates a new heap-allocated HashDBM instance.
    pub fn makeDbm(allocator: std.mem.Allocator) !*HashDBM {
        const sf = try file_mod.StdFile.create(allocator);
        const new_dbm = try allocator.create(HashDBM);
        errdefer allocator.destroy(new_dbm);
        new_dbm.* = HashDBM.init(sf.asFile(), 0, allocator) catch |e| {
            // asFile() transfers ownership, so deinit through the File interface.
            sf.asFile().deinit(allocator);
            return e;
        };
        return new_dbm;
    }

    /// Returns the record count or -1 when not open. Matches C++ DBM::CountSimple().
    pub fn countSimple(self: *HashDBM) i64 {
        if (!self.impl.open) return -1;
        return self.countInternal();
    }

    /// Returns the file size in bytes or -1 when not open. Matches C++ DBM::GetFileSizeSimple().
    pub fn getFileSizeSimple(self: *HashDBM) i64 {
        if (!self.impl.open) return -1;
        return self.getFileSizeInternal();
    }

    /// Returns the file path or "" when not open. Matches C++ DBM::GetFilePathSimple().
    pub fn getFilePathSimple(self: *HashDBM) []const u8 {
        if (!self.impl.open) return "";
        return self.getFilePathInternal();
    }

    /// Returns the timestamp or NaN when not open. Matches C++ DBM::GetTimestampSimple().
    pub fn getTimestampSimple(self: *HashDBM) f64 {
        if (!self.impl.open) return std.math.nan(f64);
        return self.getTimestampInternal();
    }

    /// Returns whether a rebuild would improve performance, or false when not open.
    /// Matches C++ DBM::ShouldBeRebuiltSimple().
    pub fn shouldBeRebuiltSimple(self: *HashDBM) bool {
        if (!self.impl.open) return false;
        return self.shouldBeRebuiltInternal();
    }

    /// Copies the database file to dest_path, optionally syncing first.
    pub fn copyFileData(self: *HashDBM, io: std.Io, dest_path: []const u8, sync_hard: bool) Status {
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

    /// Renames a key. Reads the old value, sets it under new_key, then removes old_key
    /// unless copying=true. Fails if new_key already exists and overwrite=false.
    pub fn rekey(self: *HashDBM, io: std.Io, old_key: []const u8, new_key: []const u8, overwrite: bool, copying: bool) Status {
        if (!self.isOpen() or !self.isWritable())
            return Status.initMsg(.PRECONDITION_ERROR, "not writable");

        var value_list: std.ArrayList(u8) = .empty;
        defer value_list.deinit(self.allocator);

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
    pub fn export_(self: *HashDBM, io: std.Io, dest: anytype) Status {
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
        self: *HashDBM,
        io: std.Io,
        expected: []const dbm_mod.CompareExpectedEntry,
        desired: []const dbm_mod.CompareDesiredEntry,
    ) Status {
        // Check all expected conditions first.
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
        // Apply all desired changes.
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
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Test helper: records every (key, value) a processor sees, in order, and
/// compares the sequence with an exact expected list.
const SeqCollector = struct {
    keys: std.ArrayList([]u8) = .empty,
    values: std.ArrayList([]u8) = .empty,
    failed: bool = false,

    pub fn processFull(self: *SeqCollector, k: []const u8, v: []const u8) RecordAction {
        const a = std.testing.allocator;
        const kc = a.dupe(u8, k) catch {
            self.failed = true;
            return .noop;
        };
        const vc = a.dupe(u8, v) catch {
            a.free(kc);
            self.failed = true;
            return .noop;
        };
        self.keys.append(a, kc) catch {
            a.free(kc);
            a.free(vc);
            self.failed = true;
            return .noop;
        };
        self.values.append(a, vc) catch {
            a.free(vc);
            self.failed = true;
        };
        return .noop;
    }
    pub fn processEmpty(_: *SeqCollector, _: []const u8) RecordAction {
        return .noop;
    }
    fn deinit(self: *SeqCollector) void {
        const a = std.testing.allocator;
        for (self.keys.items) |k| a.free(k);
        for (self.values.items) |v| a.free(v);
        self.keys.deinit(a);
        self.values.deinit(a);
    }
    fn expectExactly(self: *const SeqCollector, expected: []const [2][]const u8) !void {
        try std.testing.expect(!self.failed);
        try std.testing.expectEqual(expected.len, self.keys.items.len);
        for (expected, self.keys.items, self.values.items) |e, k, v| {
            try std.testing.expectEqualStrings(e[0], k);
            try std.testing.expectEqualSlices(u8, e[1], v);
        }
    }
};

test "HashDBM.open and close: creates file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    // StdFile ownership transfers to HashDBM via asFile(); db.deinit() frees it.
    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(!db.isOpen());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "test.hash", .{}));

    const st_open = db.open(std.testing.io, full_path, true, .{});
    try std.testing.expect(st_open.isOk());
    try std.testing.expect(db.isOpen());
    try std.testing.expect(db.isWritable());
    _ = try tmp.dir.statFile(std.testing.io, "test.hash", .{});

    const st_close = db.close(std.testing.io);
    try std.testing.expect(st_close.isOk());
    try std.testing.expect(!db.isOpen());
    _ = try tmp.dir.statFile(std.testing.io, "test.hash", .{});
}

test "HashDBM.set: overwrite=false returns DUPLICATION_ERROR" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(db.set(std.testing.io, "key", "val1", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "key", "val2", false, null).code == .DUPLICATION_ERROR);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.count and getEffectiveDataSize" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expectEqual(@as(i64, 0), db.countSimple());
    try std.testing.expect(db.set(std.testing.io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "b", "2", true, null).isOk());
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());
    // Upstream C++ gives 4 (tq-hash/oracle_hash.cc, EffSize).
    try std.testing.expectEqual(@as(i64, 4), db.getEffectiveDataSize());
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.processFirst: empty returns NOT_FOUND_ERROR" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    const NoopProc = struct {
        pub fn processFull(self: *@This(), k: []const u8, v: []const u8) RecordAction {
            _ = self;
            _ = k;
            _ = v;
            return .noop;
        }
        pub fn processEmpty(self: *@This(), k: []const u8) RecordAction {
            _ = self;
            _ = k;
            return .noop;
        }
    };
    var proc: NoopProc = .{};
    try std.testing.expect(db.processFirst(std.testing.io, &proc, false).code == .NOT_FOUND_ERROR);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.processEach: visits all records" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(db.set(std.testing.io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "b", "2", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "c", "3", true, null).isOk());

    // A read-only pass scans the file in record order; upstream C++ visits
    // a=1, b=2, c=3 (tq-hash/oracle_hash2.cc).
    var proc = SeqCollector{};
    defer proc.deinit();
    try std.testing.expect(db.processEach(std.testing.io, &proc, false).isOk());
    try proc.expectExactly(&.{ .{ "a", "1" }, .{ "b", "2" }, .{ "c", "3" } });
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.clear: empties database" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(db.set(std.testing.io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "b", "2", true, null).isOk());
    try std.testing.expect(db.clear(std.testing.io).isOk());
    try std.testing.expectEqual(@as(i64, 0), db.countSimple());
    try std.testing.expect(db.get(std.testing.io, "a", null).code == .NOT_FOUND_ERROR);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.synchronize and reopen: data persists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    {
        const std_file = try file_mod.StdFile.create(std.testing.allocator);
        var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
        defer db.deinit(std.testing.io);
        try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
        try std.testing.expect(db.set(std.testing.io, "persist_key", "persist_val", true, null).isOk());
        try std.testing.expect(db.synchronize(std.testing.io, false).isOk());

        // close() flushes too, so look through a second read-only handle
        // while the writer is still open. Upstream C++ sees count 1 there
        // after Synchronize and 0 without it (tq-hash/oracle_hash2.cc).
        const sf_ro = try file_mod.StdFile.create(std.testing.allocator);
        var ro = try HashDBM.init(sf_ro.asFile(), 0, std.testing.allocator);
        defer ro.deinit(std.testing.io);
        try std.testing.expect(ro.open(std.testing.io, full_path, false, .{ .no_lock = true }).isOk());
        try std.testing.expectEqual(@as(i64, 1), ro.countSimple());
        var ro_val: std.ArrayList(u8) = .empty;
        defer ro_val.deinit(std.testing.allocator);
        try std.testing.expect(ro.get(std.testing.io, "persist_key", &ro_val).isOk());
        try std.testing.expectEqualStrings("persist_val", ro_val.items);
        try std.testing.expect(ro.close(std.testing.io).isOk());

        try std.testing.expect(db.close(std.testing.io).isOk());
    }

    {
        const std_file2 = try file_mod.StdFile.create(std.testing.allocator);
        var db2 = try HashDBM.init(std_file2.asFile(), 0, std.testing.allocator);
        defer db2.deinit(std.testing.io);
        try std.testing.expect(db2.open(std.testing.io, full_path, true, .{}).isOk());
        var val: std.ArrayList(u8) = .empty;
        defer val.deinit(std.testing.allocator);
        try std.testing.expect(db2.get(std.testing.io, "persist_key", &val).isOk());
        try std.testing.expectEqualStrings("persist_val", val.items);
        try std.testing.expect(db2.close(std.testing.io).isOk());
    }
}

test "HashDBM.getOpaqueMetadata and setOpaqueMetadata: roundtrip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    const meta_data = "my_custom_meta_data";
    try std.testing.expect(db.setOpaqueMetadata(meta_data).isOk());
    const got = db.getOpaqueMetadata();
    try std.testing.expectEqualStrings(meta_data, got[0..meta_data.len]);
    try std.testing.expect(db.close(std.testing.io).isOk());

    // After a reopen upstream C++ returns 64 bytes: the data, then zeros
    // (tq-hash/oracle_hash2.cc).
    try std.testing.expect(db.open(std.testing.io, full_path, false, .{}).isOk());
    const reread = db.getOpaqueMetadata();
    try std.testing.expectEqual(@as(usize, 64), reread.len);
    try std.testing.expectEqualStrings(meta_data, reread[0..meta_data.len]);
    const zeros: [64 - meta_data.len]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &zeros, reread[meta_data.len..]);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.Cursor: jump to key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(db.set(std.testing.io, "alpha", "A", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "beta", "B", true, null).isOk());

    var iter = try db.makeCursor(std.testing.io);
    defer iter.deinit(std.testing.io);

    try std.testing.expect(iter.jump(std.testing.io, "alpha").isOk());
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(std.testing.allocator);
    try std.testing.expect(iter.get(std.testing.io, null, &v).isOk());
    try std.testing.expectEqualStrings("A", v.items);

    try std.testing.expect(iter.jump(std.testing.io, "missing").code == .NOT_FOUND_ERROR);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.Cursor: close cancels, reopen reuses (upstream CancelIterators)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(db.set(std.testing.io, "k", "v", true, null).isOk());

    var iter = try db.makeCursor(std.testing.io);
    defer iter.deinit(std.testing.io);
    try std.testing.expect(iter.first(std.testing.io).isOk());
    try std.testing.expect(db.close(std.testing.io).isOk());
    // Closed: cursor verbs report PRECONDITION_ERROR (upstream checks open_).
    try std.testing.expect(iter.first(std.testing.io).code == .PRECONDITION_ERROR);
    // As C++ HashDBMImpl::CancelIterators, close only unpositions the cursor;
    // after a reopen the same cursor works again.
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(iter.first(std.testing.io).isOk());
    var k: std.ArrayList(u8) = .empty;
    defer k.deinit(std.testing.allocator);
    try std.testing.expect(iter.get(std.testing.io, &k, null).isOk());
    try std.testing.expectEqualStrings("k", k.items);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.compareExchange: success and mismatch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(db.set(std.testing.io, "ce_key", "old", true, null).isOk());

    // Values read back after each call are upstream C++'s
    // (tq-hash/oracle_hash3.cc): new, still new, created; count 2.
    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(std.testing.allocator);

    // Correct expected value — should succeed.
    try std.testing.expect(db.compareExchange(std.testing.io, "ce_key", .{ .exact = "old" }, .{ .set = "new" }, null, null).isOk());
    try std.testing.expect(db.get(std.testing.io, "ce_key", &val).isOk());
    try std.testing.expectEqualStrings("new", val.items);

    // Wrong expected value — should fail and leave the record alone.
    try std.testing.expect(db.compareExchange(std.testing.io, "ce_key", .{ .exact = "old" }, .{ .set = "newer" }, null, null).code == .INFEASIBLE_ERROR);
    try std.testing.expect(db.get(std.testing.io, "ce_key", &val).isOk());
    try std.testing.expectEqualStrings("new", val.items);

    // Absent key — correct expected absent.
    try std.testing.expect(db.compareExchange(std.testing.io, "absent", .absent, .{ .set = "created" }, null, null).isOk());
    try std.testing.expect(db.get(std.testing.io, "absent", &val).isOk());
    try std.testing.expectEqualStrings("created", val.items);
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.increment: with initial value" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    var current: i64 = 0;
    try std.testing.expect(db.increment(std.testing.io, "counter", 5, &current, 100).isOk());
    try std.testing.expectEqual(@as(i64, 105), current);
    try std.testing.expect(db.increment(std.testing.io, "counter", 3, &current, 0).isOk());
    try std.testing.expectEqual(@as(i64, 108), current);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.popFirst and pushLast" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    // A fixed time: upstream C++ PushLast("payload1", 1000.0) uses the key
    // 1000 * 1e8 as 8 big-endian bytes (tq-hash/oracle_hash3.cc).
    const upstream_key = "\x00\x00\x00\x17\x48\x76\xe8\x00";
    var push_key: std.ArrayList(u8) = .empty;
    defer push_key.deinit(std.testing.allocator);
    try std.testing.expect(db.pushLast(std.testing.io, "payload1", 1000.0, &push_key).isOk());
    try std.testing.expectEqualSlices(u8, upstream_key, push_key.items);
    try std.testing.expect(db.countSimple() == 1);

    var key_out: std.ArrayList(u8) = .empty;
    defer key_out.deinit(std.testing.allocator);
    var val_out: std.ArrayList(u8) = .empty;
    defer val_out.deinit(std.testing.allocator);
    try std.testing.expect(db.popFirst(std.testing.io, &key_out, &val_out).isOk());
    try std.testing.expectEqualSlices(u8, upstream_key, key_out.items);
    try std.testing.expectEqualStrings("payload1", val_out.items);
    try std.testing.expectEqual(@as(i64, 0), db.countSimple());

    try std.testing.expect(db.popFirst(std.testing.io, null, null).code == .NOT_FOUND_ERROR);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.append: with delimiter" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try std.testing.expect(db.append(std.testing.io, "list", "a", ",").isOk());
    try std.testing.expect(db.append(std.testing.io, "list", "b", ",").isOk());
    try std.testing.expect(db.append(std.testing.io, "list", "c", ",").isOk());

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(std.testing.allocator);
    try std.testing.expect(db.get(std.testing.io, "list", &val).isOk());
    try std.testing.expectEqualStrings("a,b,c", val.items);
    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.rebuild: drops removed and superseded records, keeps every live one" {
    // Sizes, counts and values are upstream C++'s for the same operations on
    // a 16-bucket file (tq-hash/oracle_hash.cc, Rebuild in-place). Upstream's
    // rebuild picks a new bucket count (11 here) where the port keeps 16; the
    // record section starts at 4096 either way, so the file sizes agree.
    // Few buckets keep the rebuild fast (it reads buckets one by one, #17).
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 16, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.open(io, full_path, true, .{}).isOk());

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var k_buf: [16]u8 = undefined;
        var v_buf: [16]u8 = undefined;
        const k = try std.fmt.bufPrint(&k_buf, "key{d}", .{i});
        const v = try std.fmt.bufPrint(&v_buf, "val{d}", .{i});
        try std.testing.expect(db.set(io, k, v, true, null).isOk());
    }
    try std.testing.expectEqual(@as(i64, 4256), db.getFileSizeSimple());
    try std.testing.expectEqual(@as(i64, 10), db.countSimple());
    try std.testing.expectEqual(@as(i64, 80), db.getEffectiveDataSize());

    // A longer value no longer fits key0's slot, so it moves to the end.
    try std.testing.expect(db.set(io, "key0", "VAL0-updated", true, null).isOk());
    i = 1;
    while (i < 10) : (i += 2) {
        var k_buf: [16]u8 = undefined;
        try std.testing.expect(db.remove(io, try std.fmt.bufPrint(&k_buf, "key{d}", .{i})).isOk());
    }
    try std.testing.expectEqual(@as(i64, 4280), db.getFileSizeSimple());
    try std.testing.expectEqual(@as(i64, 5), db.countSimple());
    try std.testing.expectEqual(@as(i64, 48), db.getEffectiveDataSize());

    try std.testing.expect(db.rebuild(io).isOk());
    try std.testing.expectEqual(@as(i64, 4184), db.getFileSizeSimple());
    try std.testing.expectEqual(@as(i64, 5), db.countSimple());
    try std.testing.expectEqual(@as(i64, 48), db.getEffectiveDataSize());

    const want = [_]?[]const u8{ "VAL0-updated", null, "val2", null, "val4", null, "val6", null, "val8", null };
    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);
    for (want, 0..) |w, n| {
        var k_buf: [16]u8 = undefined;
        const k = try std.fmt.bufPrint(&k_buf, "key{d}", .{n});
        const st = db.get(io, k, &val);
        if (w) |expected| {
            try std.testing.expect(st.isOk());
            try std.testing.expectEqualStrings(expected, val.items);
        } else {
            try std.testing.expectEqual(Code.NOT_FOUND_ERROR, st.code);
        }
    }
    try std.testing.expect(db.close(io).isOk());
}

test "HashDBM.getDatabaseType and setDatabaseType" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    // Default type is 0.
    try std.testing.expectEqual(@as(i32, 0), db.getDatabaseType());

    // Set and read back.
    try std.testing.expect(db.setDatabaseType(42).isOk());
    try std.testing.expectEqual(@as(i32, 42), db.getDatabaseType());

    // Persists across close + reopen.
    try std.testing.expect(db.close(std.testing.io).isOk());

    const std_file2 = try file_mod.StdFile.create(std.testing.allocator);
    var db2 = try HashDBM.init(std_file2.asFile(), 0, std.testing.allocator);
    defer db2.deinit(std.testing.io);
    try std.testing.expect(db2.open(std.testing.io, full_path, false, .{}).isOk());
    try std.testing.expectEqual(@as(i32, 42), db2.getDatabaseType());
    _ = db2.close(std.testing.io);
}

test "HashDBM: read-only rejects setDatabaseType" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/test.hash", .{path});

    // Create the file first.
    const std_file = try file_mod.StdFile.create(std.testing.allocator);
    var db = try HashDBM.init(std_file.asFile(), 1024, std.testing.allocator);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());
    try std.testing.expect(db.close(std.testing.io).isOk());

    // Reopen read-only: setDatabaseType must fail.
    const std_file2 = try file_mod.StdFile.create(std.testing.allocator);
    var db2 = try HashDBM.init(std_file2.asFile(), 0, std.testing.allocator);
    defer db2.deinit(std.testing.io);
    try std.testing.expect(db2.open(std.testing.io, full_path, false, .{}).isOk());
    try std.testing.expectEqual(lib_common.Code.PRECONDITION_ERROR, db2.setDatabaseType(1).code);
    _ = db2.close(std.testing.io);
}

test "HashDBM enums match the C++ integer constants" {
    // tkrzw_dbm_hash.h:171-227.
    try std.testing.expectEqual(@as(i32, 0), @backingInt(HashDBM.UpdateMode.default));
    try std.testing.expectEqual(@as(i32, 1), @backingInt(HashDBM.UpdateMode.in_place));
    try std.testing.expectEqual(@as(i32, 2), @backingInt(HashDBM.UpdateMode.appending));

    try std.testing.expectEqual(@as(i32, 0), @backingInt(HashDBM.RecordCRCMode.default));
    try std.testing.expectEqual(@as(i32, 4), @backingInt(HashDBM.RecordCRCMode.crc_32));

    try std.testing.expectEqual(@as(i32, 0), @backingInt(HashDBM.RecordCompressionMode.default));
    try std.testing.expectEqual(@as(i32, 7), @backingInt(HashDBM.RecordCompressionMode.aes));

    try std.testing.expectEqual(@as(i32, 0), @backingInt(HashDBM.RestoreMode.restore_default));
    try std.testing.expectEqual(@as(i32, 2), @backingInt(HashDBM.RestoreMode.restore_read_only));
    try std.testing.expectEqual(@as(i32, 3), @backingInt(HashDBM.RestoreMode.restore_noop));

    const params = HashDBM.TuningParameters{};
    try std.testing.expectEqual(HashDBM.UpdateMode.default, params.update_mode);
    // No check of the num_buckets default: upstream's is -1 ("keep the
    // current or default value", tkrzw_dbm_hash.h:276), the port's is
    // DEFAULT_NUM_BUCKETS.
}

// ---------------------------------------------------------------------------
// HashDBM lifecycle, CRUD, iterator, and UpdateLogger tests
// ---------------------------------------------------------------------------

test "HashDBM: set, get, remove, countSimple" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/crud.tkh", .{dir_path});

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 1024, alloc);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try std.testing.expect(db.set(std.testing.io, "alpha", "one", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "beta", "two", true, null).isOk());
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);
    try std.testing.expect(db.get(std.testing.io, "alpha", &val).isOk());
    try std.testing.expectEqualStrings("one", val.items);

    try std.testing.expect(db.get(std.testing.io, "missing", null).code == .NOT_FOUND_ERROR);

    try std.testing.expect(db.remove(std.testing.io, "alpha").isOk());
    try std.testing.expect(db.get(std.testing.io, "alpha", null).code == .NOT_FOUND_ERROR);
    try std.testing.expectEqual(@as(i64, 1), db.countSimple());
    try std.testing.expect(db.remove(std.testing.io, "alpha").code == .NOT_FOUND_ERROR);
    try std.testing.expectEqual(@as(i64, 1), db.countSimple());
    try std.testing.expect(db.get(std.testing.io, "beta", &val).isOk());
    try std.testing.expectEqualStrings("two", val.items);

    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM: iterator forward traversal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/iter.tkh", .{dir_path});

    // 1031 buckets: upstream rounds a bucket count up to a prime
    // (GetHashBucketSize) and the port does not, so 1031 gives both the same
    // table and the same iteration order.
    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 1031, alloc);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try std.testing.expect(db.set(std.testing.io, "key1", "val1", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "key2", "val2", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "key3", "val3", true, null).isOk());

    var iter = try db.makeCursor(std.testing.io);
    defer iter.deinit(std.testing.io);
    try std.testing.expect(iter.first(std.testing.io).isOk());

    // Upstream C++ visits key2, key1, key3 (tq-hash/oracle_hash2.cc).
    const expected = [_][2][]const u8{ .{ "key2", "val2" }, .{ "key1", "val1" }, .{ "key3", "val3" } };
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(alloc);
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(alloc);
    for (expected) |kv| {
        try std.testing.expect(iter.get(std.testing.io, &key, &value).isOk());
        try std.testing.expectEqualStrings(kv[0], key.items);
        try std.testing.expectEqualStrings(kv[1], value.items);
        try std.testing.expect(iter.next(std.testing.io).isOk());
    }
    try std.testing.expectEqual(lib_common.Code.NOT_FOUND_ERROR, iter.get(std.testing.io, &key, &value).code);

    try std.testing.expect(db.close(std.testing.io).isOk());
}

// Mock UpdateLogger shared by HashDBM logger tests: records every call as
// text, e.g. " set(k,v) remove(k) clear()".
const HashMockLoggerCtx = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn add(self: *HashMockLoggerCtx, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch return;
        self.len += out.len;
    }
    fn log(self: *const HashMockLoggerCtx) []const u8 {
        return self.buf[0..self.len];
    }
};

fn hashMockWriteSet(ctx: *anyopaque, key: []const u8, value: []const u8) Status {
    const mock: *HashMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.add(" set({s},{s})", .{ key, value });
    return Status.init(.SUCCESS);
}

fn hashMockWriteRemove(ctx: *anyopaque, key: []const u8) Status {
    const mock: *HashMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.add(" remove({s})", .{key});
    return Status.init(.SUCCESS);
}

fn hashMockWriteClear(ctx: *anyopaque) Status {
    const mock: *HashMockLoggerCtx = @ptrCast(@alignCast(ctx));
    mock.add(" clear()", .{});
    return Status.init(.SUCCESS);
}

test "HashDBM: UpdateLogger integration" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/logger.tkh", .{dir_path});

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 1024, alloc);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    var mock_ctx: HashMockLoggerCtx = .{};
    var mock_logger: UpdateLogger = .{
        .ctx = @ptrCast(@alignCast(&mock_ctx)),
        .vtable = &.{
            .writeSet = hashMockWriteSet,
            .writeRemove = hashMockWriteRemove,
            .writeClear = hashMockWriteClear,
        },
    };
    db.setUpdateLogger(&mock_logger);

    // Upstream C++ logs exactly these calls after each step
    // (tq-hash/oracle_hash3.cc); removing a missing key logs nothing.
    try std.testing.expect(db.set(std.testing.io, "key1", "val1", true, null).isOk());
    try std.testing.expectEqualStrings(" set(key1,val1)", mock_ctx.log());
    try std.testing.expect(db.remove(std.testing.io, "key1").isOk());
    try std.testing.expectEqualStrings(" set(key1,val1) remove(key1)", mock_ctx.log());
    try std.testing.expect(db.remove(std.testing.io, "key1").code == .NOT_FOUND_ERROR);
    try std.testing.expectEqualStrings(" set(key1,val1) remove(key1)", mock_ctx.log());
    try std.testing.expect(db.set(std.testing.io, "key2", "val2", true, null).isOk());
    try std.testing.expect(db.clear(std.testing.io).isOk());
    try std.testing.expectEqualStrings(" set(key1,val1) remove(key1) set(key2,val2) clear()", mock_ctx.log());

    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.*Multi: bulk set/get/remove/append" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/multi.tkh", .{dir_path});

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 1024, alloc);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    // setMulti: insert 3 keys
    const pairs = [_][2][]const u8{
        .{ "key1", "val1" }, .{ "key2", "val2" }, .{ "key3", "val3" },
    };
    try std.testing.expect(db.setMulti(std.testing.io, &pairs, true).isOk());

    // getMulti: 2 existing + 1 missing → NOT_FOUND_ERROR, 2 entries in map
    var records = std.StringHashMap([]u8).init(alloc);
    defer {
        var it = records.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        records.deinit();
    }
    // Upstream C++ gives NOT_FOUND_ERROR with key1=val1 and key2=val2, then
    // count 1 after removeMulti, then "val3_appended" (tq-hash/oracle_hash3.cc).
    const get_st = db.getMulti(std.testing.io, &.{ "key1", "key2", "missing" }, &records);
    try std.testing.expectEqual(lib_common.Code.NOT_FOUND_ERROR, get_st.code);
    try std.testing.expectEqual(@as(usize, 2), records.count());
    try std.testing.expectEqualStrings("val1", records.get("key1").?);
    try std.testing.expectEqualStrings("val2", records.get("key2").?);

    // removeMulti: remove 2 existing keys
    try std.testing.expect(db.removeMulti(std.testing.io, &.{ "key1", "key2" }).isOk());
    try std.testing.expectEqual(@as(i64, 1), db.countSimple());
    try std.testing.expect(db.get(std.testing.io, "key1", null).code == .NOT_FOUND_ERROR);
    try std.testing.expect(db.get(std.testing.io, "key2", null).code == .NOT_FOUND_ERROR);

    // appendMulti: append to remaining key3
    const app = [_][2][]const u8{.{ "key3", "_appended" }};
    try std.testing.expect(db.appendMulti(std.testing.io, &app, "").isOk());
    const got = try db.getSimple(alloc, std.testing.io, "key3", "");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("val3_appended", got);

    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.Iterator: iterate() from beginning" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/iter2.tkh", .{dir_path});

    // 1031 buckets, a prime, so upstream and the port use the same table.
    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 1031, alloc);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try std.testing.expect(db.set(std.testing.io, "a", "1", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "b", "2", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "c", "3", true, null).isOk());

    var iter = try db.iterate(alloc, std.testing.io);
    defer iter.deinit(std.testing.io);

    // Upstream C++ iterates a=1, b=2, c=3 (tq-hash/oracle_hash2.cc).
    for ([_][2][]const u8{ .{ "a", "1" }, .{ "b", "2" }, .{ "c", "3" } }) |kv| {
        const entry = (try iter.next(std.testing.io)).?;
        try std.testing.expectEqualStrings(kv[0], entry.key);
        try std.testing.expectEqualStrings(kv[1], entry.value);
    }
    try std.testing.expect((try iter.next(std.testing.io)) == null);

    try std.testing.expect(db.close(std.testing.io).isOk());
}

test "HashDBM.Iterator: iterateFrom starts at the given key" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/iter3.tkh", .{dir_path});

    // 1031 buckets, a prime, so upstream and the port use the same table.
    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 1031, alloc);
    defer db.deinit(std.testing.io);
    try std.testing.expect(db.open(std.testing.io, full_path, true, .{}).isOk());

    try std.testing.expect(db.set(std.testing.io, "alpha", "one", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "beta", "two", true, null).isOk());
    try std.testing.expect(db.set(std.testing.io, "gamma", "three", true, null).isOk());

    // Upstream C++ iterates alpha, gamma, beta; from a jump to "gamma" it
    // visits gamma, beta (tq-hash/oracle_hash2.cc).
    var iter = try db.iterateFrom(alloc, std.testing.io, "gamma");
    defer iter.deinit(std.testing.io);
    for ([_][2][]const u8{ .{ "gamma", "three" }, .{ "beta", "two" } }) |kv| {
        const entry = (try iter.next(std.testing.io)).?;
        try std.testing.expectEqualStrings(kv[0], entry.key);
        try std.testing.expectEqualStrings(kv[1], entry.value);
    }
    try std.testing.expect((try iter.next(std.testing.io)) == null);
    try std.testing.expect(db.close(std.testing.io).isOk());

    // With one bucket all three keys form one sorted batch, and the jump
    // must drop the keys before "beta": upstream visits beta, gamma.
    const one_path = try std.fmt.bufPrint(&full_path_buf, "{s}/iter3-one.tkh", .{dir_path});
    const one_file = try file_mod.StdFile.create(alloc);
    var one = try HashDBM.init(one_file.asFile(), 1, alloc);
    defer one.deinit(std.testing.io);
    try std.testing.expect(one.open(std.testing.io, one_path, true, .{}).isOk());
    try std.testing.expect(one.set(std.testing.io, "alpha", "one", true, null).isOk());
    try std.testing.expect(one.set(std.testing.io, "beta", "two", true, null).isOk());
    try std.testing.expect(one.set(std.testing.io, "gamma", "three", true, null).isOk());
    var it1 = try one.iterateFrom(alloc, std.testing.io, "beta");
    defer it1.deinit(std.testing.io);
    for ([_][2][]const u8{ .{ "beta", "two" }, .{ "gamma", "three" } }) |kv| {
        const entry = (try it1.next(std.testing.io)).?;
        try std.testing.expectEqualStrings(kv[0], entry.key);
        try std.testing.expectEqualStrings(kv[1], entry.value);
    }
    try std.testing.expect((try it1.next(std.testing.io)) == null);
    try std.testing.expect(one.close(std.testing.io).isOk());
}

test "HashDBM in-place shrink updates value_size and preserves adjacent records (multi-byte padding)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/shrink_align10.tkh", .{dir_path});

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 128, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, full_path, true, .{}, .{ .align_pow = 10, .num_buckets = 128 }).isOk());

    // Two adjacent records with align_pow=10 (multi-byte padding_size >= 128).
    const big_v_arr: [300]u8 = @splat('A');
    const shrunk_v_arr: [200]u8 = @splat('B'); // same 2-byte value_size varint width, smaller length
    const tiny_v_arr: [5]u8 = @splat('C'); // 1-byte value_size varint width, still fits in-place
    const neighbor_v_arr: [400]u8 = @splat('N');
    const big_v: []const u8 = &big_v_arr;
    const shrunk_v: []const u8 = &shrunk_v_arr;
    const tiny_v: []const u8 = &tiny_v_arr;
    const neighbor_v: []const u8 = &neighbor_v_arr;

    try std.testing.expect(db.set(io, "k1", big_v, true, null).isOk());
    try std.testing.expect(db.set(io, "k2", neighbor_v, true, null).isOk());

    // Shrink k1 in-place (same varint width) — must not append NULs or clobber k2's magic byte.
    try std.testing.expect(db.set(io, "k1", shrunk_v, true, null).isOk());
    {
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "k1", &got).isOk());
        try std.testing.expectEqualStrings(shrunk_v, got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings(neighbor_v, got.items);
    }

    // Shrink k1 further across varint width boundary (2-byte -> 1-byte value_size).
    try std.testing.expect(db.set(io, "k1", tiny_v, true, null).isOk());
    {
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "k1", &got).isOk());
        try std.testing.expectEqualStrings(tiny_v, got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings(neighbor_v, got.items);
    }

    // Read-only processEach sequential scan must traverse multi-byte padded records accurately.
    try std.testing.expect(db.close(io).isOk());
    try std.testing.expect(db.open(io, full_path, false, .{}).isOk());
    var seq = SeqCollector{};
    defer seq.deinit();
    try std.testing.expect(db.processEach(io, &seq, false).isOk());
    try seq.expectExactly(&.{ .{ "k1", tiny_v }, .{ "k2", neighbor_v } });
    try std.testing.expect(db.close(io).isOk());
}

test "HashDBM reads, scans, updates, and rebuilds legacy 8db376c multi-byte padded files (align_pow=10)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_path_buf, "{s}/legacy_align10.tkh", .{dir_path});

    // 1. Create a valid align_pow=10 file with two records using current HashDBM.
    var rec_base: i64 = 0;
    var ow: i32 = 4;
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 128, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, full_path, true, .{}, .{ .align_pow = 10, .num_buckets = 128 }).isOk());
        try std.testing.expect(db.set(io, "k1", "value_one", true, null).isOk());
        try std.testing.expect(db.set(io, "k2", "value_two", true, null).isOk());
        rec_base = db.impl.record_base;
        ow = db.impl.offset_width;
        try std.testing.expect(db.close(io).isOk());
    }

    // 2. Patch both 1024-byte records on disk to the legacy 8db376c padding_size encoding
    //    (actual_padding = official_padding - (pad_vsize - 1), i.e., 1 byte smaller for 2-byte varint).
    {
        const sf = try file_mod.StdFile.create(alloc);
        defer sf.asFile().deinit(alloc);
        try std.testing.expect(sf.asFile().open(io, full_path, true, .{}).isOk());
        defer _ = sf.asFile().close(io);

        var off: i64 = rec_base;
        for (0..2) |_| {
            var buf: [64]u8 = undefined;
            try std.testing.expect(sf.asFile().read(io, off, &buf).isOk());
            const hdr = readRecordHeader(&buf, ow).?;
            try std.testing.expect(hdr.extra_padding_size == 1);
            try std.testing.expectEqual(@as(usize, 1024), hdr.whole_size);

            // Rewrite padding_size varint in place with legacy value (padding_size - 1).
            const pad_pos = hdr.header_size - (hdr.extra_padding_size + 1);
            const legacy_pad = hdr.padding_size - hdr.extra_padding_size;
            var new_pad_bytes: [8]u8 = undefined;
            const n = varint.writeVarNum(&new_pad_bytes, legacy_pad);
            try std.testing.expectEqual(hdr.extra_padding_size + 1, n);
            try std.testing.expect(sf.asFile().write(io, off + @as(i64, @intCast(pad_pos)), new_pad_bytes[0..n]).isOk());

            off += 1024;
        }
    }

    // 3. Reopen with current reader: keyed get, sequential processEach scan,
    //    in-place update of k1, and rebuild must all succeed cleanly.
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 128, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, full_path, true, .{}).isOk());

        // Keyed reads.
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "k1", &got).isOk());
        try std.testing.expectEqualStrings("value_one", got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings("value_two", got.items);

        // processEach(writable=false) on the in-place file scans it in
        // record order.
        var c1 = SeqCollector{};
        defer c1.deinit();
        try std.testing.expect(db.processEach(io, &c1, false).isOk());
        try c1.expectExactly(&.{ .{ "k1", "value_one" }, .{ "k2", "value_two" } });

        // Update k1 in place (migrates k1's slot to official format while k2 stays legacy).
        try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k1", &got).isOk());
        try std.testing.expectEqualStrings("v1", got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings("value_two", got.items);

        var c2 = SeqCollector{};
        defer c2.deinit();
        try std.testing.expect(db.processEach(io, &c2, false).isOk());
        try c2.expectExactly(&.{ .{ "k1", "v1" }, .{ "k2", "value_two" } });

        // Rebuild migrates entire file cleanly. The rebuilt record order
        // follows the port's bucket walk, so check the records by key.
        try std.testing.expect(db.rebuild(io).isOk());
        var c3 = SeqCollector{};
        defer c3.deinit();
        try std.testing.expect(db.processEach(io, &c3, false).isOk());
        try std.testing.expectEqual(@as(usize, 2), c3.keys.items.len);
        try std.testing.expectEqual(@as(i64, 2), db.countSimple());
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k1", &got).isOk());
        try std.testing.expectEqualStrings("v1", got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings("value_two", got.items);
        try std.testing.expect(db.close(io).isOk());
    }
}

test "HashDBM align_pow=0 offset_width=3 padded slot before an ADD record: bytes match upstream, scan and restore see all 3 records" {
    // One bucket, so r3 (ADD) chains to r2, which an in-place shrink left as
    // a padded slot whose padding_size (199) takes a 2-byte varint. With
    // align_pow=0 every stride is aligned, so the scanners must take r2's
    // official whole size (210) and not the legacy 8db376c one (211).
    // A 100-byte r1 fails on the same mutants as the former 4 MiB one, which
    // only made r3's child offset start with 0x40.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    const db_path = try std.fmt.allocPrint(alloc, "{s}/padded_add.tkh", .{dir_path});
    defer alloc.free(db_path);
    const restored_path = try std.fmt.allocPrint(alloc, "{s}/padded_add_restored.tkh", .{dir_path});
    defer alloc.free(restored_path);

    const r1_val: [100]u8 = @splat('X');
    const r2_big: [200]u8 = @splat('Y');
    const r2_small = "s2";
    const r3_val = "v3";

    var rec_base: i64 = 0;
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 1, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, db_path, true, .{}, .{
            .align_pow = 0,
            .offset_width = 3,
            .num_buckets = 1,
        }).isOk());
        try std.testing.expect(db.set(io, "r1", &r1_val, true, null).isOk());
        try std.testing.expect(db.set(io, "r2", &r2_big, true, null).isOk());
        try std.testing.expect(db.set(io, "r2", r2_small, true, null).isOk());
        try std.testing.expect(db.set(io, "r3", r3_val, true, null).isOk());
        rec_base = db.impl.record_base;
        try std.testing.expect(db.close(io).isOk());
    }

    // Upstream C++ writes exactly these record bytes from offset 4096 for the
    // same operations (tq-hash/oracle_hash.cc, PaddedAdd): r1 ADD (109 bytes),
    // r2 SET with padding_size 199 = varint 81 47 (210 bytes), r3 ADD whose
    // child is r2 at 4205 (11 bytes).
    const expected = comptime blk: {
        const r1_head = "\x0a\x00\x00\x00\x02\x64\x00r1";
        const r2_head = "\xa6\x00\x10\x00\x02\x02\x81\x47r2s2\xdd";
        const r3 = "\x2b\x00\x10\x6d\x02\x02\x00r3v3";
        var b: [109 + 210 + 11]u8 = @splat(0);
        @memcpy(b[0..r1_head.len], r1_head);
        @memset(b[r1_head.len..109], 'X');
        @memcpy(b[109 .. 109 + r2_head.len], r2_head);
        @memcpy(b[319..], r3);
        break :blk b;
    };
    {
        try std.testing.expectEqual(@as(i64, 4096), rec_base);
        const sf = try file_mod.StdFile.create(alloc);
        var f = sf.asFile();
        defer f.deinit(alloc);
        try std.testing.expect(f.open(io, db_path, false, .{}).isOk());
        defer _ = f.close(io);
        try std.testing.expectEqual(@as(i64, 4096 + expected.len), f.getSizeSimple());
        var got: [expected.len]u8 = undefined;
        try std.testing.expect(f.read(io, rec_base, &got).isOk());
        try std.testing.expectEqualSlices(u8, &expected, &got);
    }

    // Read-only sequential scan visits the records in file order.
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 1, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, db_path, false, .{}).isOk());
        var col = SeqCollector{};
        defer col.deinit();
        try std.testing.expect(db.processEach(io, &col, false).isOk());
        try col.expectExactly(&.{ .{ "r1", &r1_val }, .{ "r2", r2_small }, .{ "r3", r3_val } });
        try std.testing.expect(db.close(io).isOk());
    }

    // restoreDatabase preserves all 3 exact records.
    try std.testing.expect(HashDBM.restoreDatabase(alloc, io, db_path, restored_path, -1, "").isOk());
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 1, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, restored_path, false, .{}).isOk());
        try std.testing.expectEqual(@as(i64, 3), db.countSimple());
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "r1", &got).isOk());
        try std.testing.expectEqualSlices(u8, &r1_val, got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "r2", &got).isOk());
        try std.testing.expectEqualStrings(r2_small, got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "r3", &got).isOk());
        try std.testing.expectEqualStrings(r3_val, got.items);
        try std.testing.expect(db.close(io).isOk());
    }
}

test "HashDBM legacy 8db376c 128->127 padding-varint transition scans, imports, and restores exact records" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    const legacy_path = try std.fmt.allocPrint(alloc, "{s}/legacy_128_127.tkh", .{dir_path});
    defer alloc.free(legacy_path);
    const imported_path = try std.fmt.allocPrint(alloc, "{s}/legacy_128_127_imported.tkh", .{dir_path});
    defer alloc.free(imported_path);
    const restored_path = try std.fmt.allocPrint(alloc, "{s}/legacy_128_127_restored.tkh", .{dir_path});
    defer alloc.free(restored_path);

    // Choose key/value sizes so official padding_size == 128 in a 1024-byte slot (align_pow=10, ow=4):
    //   1 (magic) + 4 (ow) + 1 (ks=2) + 2 (vs=885) + 1 (baseline pad) + 2 + 885 = 896
    //   official padding_size = 1024 - 896 = 128 (2-byte varint).
    // Legacy 8db376c wrote actual_padding = 1024 - (896 - 1 + 2) = 127 (1-byte varint 0x7F!),
    // leaving 128 trailing bytes (0xDD + 127 zeroes) inside the 1024-byte slot!
    const v1_arr: [885]u8 = @splat('A');
    const v1: []const u8 = &v1_arr;
    const v2 = "second_value_exact";

    var rec_base: i64 = 0;
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 64, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, legacy_path, true, .{}, .{
            .align_pow = 10,
            .offset_width = 4,
            .num_buckets = 64,
        }).isOk());
        try std.testing.expect(db.set(io, "k1", v1, true, null).isOk());
        try std.testing.expect(db.set(io, "k2", v2, true, null).isOk());
        rec_base = db.impl.record_base;
        try std.testing.expect(db.close(io).isOk());
    }

    // Rewrite record 1 at rec_base into exact 8db376c 128->127 on-disk bytes.
    {
        const sf = try file_mod.StdFile.create(alloc);
        defer sf.asFile().deinit(alloc);
        try std.testing.expect(sf.asFile().open(io, legacy_path, true, .{}).isOk());
        defer _ = sf.asFile().close(io);

        var orig: [1024]u8 = undefined;
        try std.testing.expect(sf.asFile().read(io, rec_base, &orig).isOk());
        const orig_hdr = readRecordHeader(&orig, 4).?;
        try std.testing.expectEqual(@as(u64, 128), orig_hdr.padding_size);
        try std.testing.expectEqual(@as(usize, 1024), orig_hdr.whole_size);

        var legacy_slot: [1024]u8 = @splat(0);
        legacy_slot[0] = orig[0]; // magic + checksum
        @memcpy(legacy_slot[1..5], orig[1..5]); // child_offset
        var wp: usize = 5;
        wp += varint.writeVarNum(legacy_slot[wp..], 2); // key_size = 2
        wp += varint.writeVarNum(legacy_slot[wp..], v1.len); // value_size = 885
        wp += varint.writeVarNum(legacy_slot[wp..], 127); // legacy 128->127 1-byte varint!
        @memcpy(legacy_slot[wp .. wp + 2], "k1");
        wp += 2;
        @memcpy(legacy_slot[wp .. wp + v1.len], v1);
        wp += v1.len;
        legacy_slot[wp] = PADDING_TOP_MAGIC;
        // Total slot written is 1024 bytes; header+k+v+127 = 1023, final byte at [1023] is 0x00.
        try std.testing.expectEqual(@as(usize, 896), wp);
        try std.testing.expect(sf.asFile().write(io, rec_base, &legacy_slot).isOk());
    }

    // 1. Read-only processEach scan must recover BOTH exact keys and exact values.
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 64, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, legacy_path, false, .{}).isOk());

        const Checker = struct {
            seen_k1: bool = false,
            seen_k2: bool = false,
            count: usize = 0,
            mismatch: bool = false,
            exp_v1: []const u8,
            pub fn processFull(self: *@This(), k: []const u8, v: []const u8) RecordAction {
                self.count += 1;
                if (std.mem.eql(u8, k, "k1")) {
                    self.seen_k1 = true;
                    if (!std.mem.eql(u8, v, self.exp_v1)) self.mismatch = true;
                } else if (std.mem.eql(u8, k, "k2")) {
                    self.seen_k2 = true;
                    if (!std.mem.eql(u8, v, v2)) self.mismatch = true;
                } else {
                    self.mismatch = true;
                }
                return .noop;
            }
            pub fn processEmpty(_: *@This(), _: []const u8) RecordAction {
                return .noop;
            }
        };
        var chk = Checker{ .exp_v1 = v1 };
        try std.testing.expect(db.processEach(io, &chk, false).isOk());
        try std.testing.expectEqual(@as(usize, 2), chk.count);
        try std.testing.expect(chk.seen_k1 and chk.seen_k2 and !chk.mismatch);
        try std.testing.expect(db.close(io).isOk());
    }

    // Forward import must preserve both records.
    {
        const sf = try file_mod.StdFile.create(alloc);
        var dst = try HashDBM.init(sf.asFile(), 64, alloc);
        defer dst.deinit(io);
        try std.testing.expect(dst.open(io, imported_path, true, .{ .truncate = true }).isOk());
        try std.testing.expect(dst.importFromFileForward(io, legacy_path, false, -1, -1).isOk());

        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(dst.get(io, "k1", &got).isOk());
        try std.testing.expectEqualSlices(u8, v1, got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(dst.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings(v2, got.items);
        try std.testing.expectEqual(@as(i64, 2), dst.countSimple());
        try std.testing.expect(dst.close(io).isOk());
    }

    // restoreDatabase in in-place mode (forward import) preserves both records.
    try std.testing.expect(HashDBM.restoreDatabase(alloc, io, legacy_path, restored_path, -1, "").isOk());
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 64, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, restored_path, false, .{}).isOk());
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "k1", &got).isOk());
        try std.testing.expectEqualSlices(u8, v1, got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings(v2, got.items);
        try std.testing.expect(db.close(io).isOk());
    }

    // restoreDatabase in appending mode (backward import) preserves latest values and deletes.
    const append_src = try std.fmt.allocPrint(alloc, "{s}/append_src.tkh", .{dir_path});
    defer alloc.free(append_src);
    const append_dst = try std.fmt.allocPrint(alloc, "{s}/append_restored.tkh", .{dir_path});
    defer alloc.free(append_dst);
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 64, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, append_src, true, .{}, .{
            .update_mode = .appending,
            .align_pow = 10,
            .num_buckets = 64,
        }).isOk());
        try std.testing.expect(db.set(io, "k1", "old_v1", true, null).isOk());
        try std.testing.expect(db.set(io, "k1", "new_v1", true, null).isOk());
        try std.testing.expect(db.set(io, "k2", v2, true, null).isOk());
        try std.testing.expect(db.set(io, "k3", "gone", true, null).isOk());
        try std.testing.expect(db.remove(io, "k3").isOk());
        try std.testing.expect(db.close(io).isOk());
    }
    try std.testing.expect(HashDBM.restoreDatabase(alloc, io, append_src, append_dst, -1, "").isOk());
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 64, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, append_dst, false, .{}).isOk());
        var got = std.ArrayList(u8).empty;
        defer got.deinit(alloc);
        try std.testing.expect(db.get(io, "k1", &got).isOk());
        try std.testing.expectEqualStrings("new_v1", got.items);
        got.clearRetainingCapacity();
        try std.testing.expect(db.get(io, "k2", &got).isOk());
        try std.testing.expectEqualStrings(v2, got.items);
        got.clearRetainingCapacity();
        try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "k3", &got).code);
        try std.testing.expectEqual(@as(i64, 2), db.countSimple());
        try std.testing.expect(db.close(io).isOk());
    }
}

test "resolveRecordWholeSize performs zero file reads for official align_pow=10 multi-byte padded records" {
    const io = std.testing.io;

    const CountingFile = struct {
        reads: usize = 0,

        fn open(_: *anyopaque, _: std.Io, _: []const u8, _: bool, _: file_mod.OpenOptions) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn close(_: *anyopaque, _: std.Io) Status {
            return Status.init(.SUCCESS);
        }
        fn read(ctx: *anyopaque, _: std.Io, _: i64, _: []u8) Status {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reads += 1;
            return Status.init(.SYSTEM_ERROR);
        }
        fn write(_: *anyopaque, _: std.Io, _: i64, _: []const u8) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn append(_: *anyopaque, _: std.Io, _: []const u8, _: ?*i64) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn truncate(_: *anyopaque, _: std.Io, _: i64) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn synchronize(_: *anyopaque, _: std.Io, _: bool) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn getSize(_: *anyopaque, out: *i64) Status {
            out.* = 8192;
            return Status.init(.SUCCESS);
        }
        fn makeFile(_: *anyopaque, _: std.mem.Allocator) std.mem.Allocator.Error!*File {
            unreachable;
        }
        fn deinit(_: *anyopaque, _: std.mem.Allocator) void {}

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
    };

    var cf = CountingFile{};
    const f = File{ .ctx = &cf, .vtable = &CountingFile.vtable };

    // Official align_pow=10 record: key 2 bytes, value 9 bytes, padding_size
    // 1005 as the 2-byte varint 87 6D (extra_padding_size = 1). Upstream
    // HashRecord::ReadMetadataKey gives whole size 1024 for these bytes
    // (tq-hash/oracle_hash2.cc, multi_1005).
    const multi_hdr = readRecordHeader(&[_]u8{ RECORD_MAGIC_SET | 3, 0, 0, 0, 0, 2, 9, 0x87, 0x6D }, 4).?;
    try std.testing.expectEqual(@as(usize, 1), multi_hdr.extra_padding_size);
    try std.testing.expectEqual(@as(usize, 1024), resolveRecordWholeSize(f, io, 4096, 8192, 4, 10, multi_hdr));
    try std.testing.expectEqual(@as(usize, 0), cf.reads);

    // Official align_pow=10 record with padding_size = 127 (1-byte varint, in
    // the 8db376c drop window): value 886 bytes (varint 86 76). Upstream gives
    // whole size 1024 (oracle_hash2.cc, drop_127).
    const drop_hdr = readRecordHeader(&[_]u8{ RECORD_MAGIC_SET | 3, 0, 0, 0, 0, 2, 0x86, 0x76, 0x7F }, 4).?;
    try std.testing.expectEqual(@as(u64, 127), drop_hdr.padding_size);
    try std.testing.expectEqual(@as(usize, 1024), resolveRecordWholeSize(f, io, 4096, 8192, 4, 10, drop_hdr));
    try std.testing.expectEqual(@as(usize, 0), cf.reads);
}

test "resolveRecordWholeSize takes a legacy 8db376c stride only after a zero gap and an invalid official boundary" {
    // Crafted bytes at align_pow=0 (every stride aligned), offset_width=4.
    // R1 at 0: SET, key "k", value "v", padding_size 128 as the 2-byte varint
    // 81 00, then 0xDD and zeros. Upstream HashRecord::ReadMetadataKey gives
    // its whole size as 138 (tq-hash/oracle_hash.cc, r1_pad128); an 8db376c
    // writer would have used 139 bytes for the same header, so 139 is the
    // legacy candidate. What follows R1 decides which stride is right.
    const MemFile = struct {
        data: []const u8,
        size: i64,

        // Bytes past `data` read as zeros up to `size` (a sparse file).
        fn read(ctx: *anyopaque, _: std.Io, off: i64, buf: []u8) Status {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (off < 0 or off + @as(i64, @intCast(buf.len)) > self.size) return Status.init(.BROKEN_DATA_ERROR);
            for (buf, 0..) |*b, i| {
                const pos: usize = @intCast(off + @as(i64, @intCast(i)));
                b.* = if (pos < self.data.len) self.data[pos] else 0;
            }
            return Status.init(.SUCCESS);
        }
        fn getSize(ctx: *anyopaque, out: *i64) Status {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            out.* = self.size;
            return Status.init(.SUCCESS);
        }
        fn open(_: *anyopaque, _: std.Io, _: []const u8, _: bool, _: file_mod.OpenOptions) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn close(_: *anyopaque, _: std.Io) Status {
            return Status.init(.SUCCESS);
        }
        fn write(_: *anyopaque, _: std.Io, _: i64, _: []const u8) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn append(_: *anyopaque, _: std.Io, _: []const u8, _: ?*i64) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn truncate(_: *anyopaque, _: std.Io, _: i64) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn synchronize(_: *anyopaque, _: std.Io, _: bool) Status {
            return Status.init(.NOT_IMPLEMENTED_ERROR);
        }
        fn makeFile(_: *anyopaque, _: std.mem.Allocator) std.mem.Allocator.Error!*File {
            unreachable;
        }
        fn deinit(_: *anyopaque, _: std.mem.Allocator) void {}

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

        fn resolve(data: []const u8, size: i64) usize {
            var mf: @This() = .{ .data = data, .size = size };
            const f = File{ .ctx = &mf, .vtable = &vtable };
            const hdr = readRecordHeader(data[0..64], 4).?;
            return resolveRecordWholeSize(f, std.testing.io, 0, size, 4, 0, hdr);
        }
    };

    const r1 = comptime blk: {
        var b: [138]u8 = @splat(0);
        const head = [_]u8{ RECORD_MAGIC_SET | 3, 0, 0, 0, 0, 1, 1, 0x81, 0x00, 'k', 'v', PADDING_TOP_MAGIC };
        @memcpy(b[0..head.len], &head);
        break :blk b;
    };
    // A valid record (SET, key "a", empty value, checksum 50), 9 bytes.
    const rec_a = [_]u8{ RECORD_MAGIC_SET | 50, 0, 0, 0, 0, 1, 0, 0, 'a' };

    // (a) An official record at 138 whose bytes from 139 also parse as a
    // valid record (rec_a): its magic is SET with checksum 14 (key "", value
    // "\x00") and its child offset is rec_a's first four bytes, 0xB2000000,
    // in range for a 4 GiB file. Both boundaries are valid; the official one
    // must win. Fails if both the official-stride preference and the
    // zero-gap guard are removed.
    {
        const data = r1 ++ [_]u8{RECORD_MAGIC_SET | 14} ++ rec_a;
        try std.testing.expectEqual(@as(usize, 138), MemFile.resolve(&data, @as(i64, 1) << 32));
    }
    // (b) A byte that is no record at 138 (checksum 1), a valid record at 139.
    // The gap byte is not zero, so this is not an 8db376c slot: keep the
    // official stride, as upstream always does. Fails without the zero-gap
    // guard.
    {
        const data = r1 ++ [_]u8{0x01} ++ rec_a;
        try std.testing.expectEqual(@as(usize, 138), MemFile.resolve(&data, data.len));
    }
    // (c) Control: an 8db376c slot, its last padding byte zero, then a valid
    // record at 139. The legacy stride must be taken.
    {
        const data = r1 ++ [_]u8{0x00} ++ rec_a;
        try std.testing.expectEqual(@as(usize, 139), MemFile.resolve(&data, data.len));
    }
}

test "HashDBM repairs legacy v0.1.0 bare 0xC0 void records via rebuild and importFromFileForward" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPathFile(io, ".", &path_buf);
    const src_path = try std.fmt.allocPrint(alloc, "{s}/legacy_c0.tkh", .{path_buf[0..tmp_len]});
    defer alloc.free(src_path);
    const dst_path = try std.fmt.allocPrint(alloc, "{s}/imported.tkh", .{path_buf[0..tmp_len]});
    defer alloc.free(dst_path);

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 128, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, src_path, true, .{ .truncate = true }, .{ .align_pow = 4, .num_buckets = 128 }).isOk());
    try std.testing.expect(db.set(io, "victim", "val", true, null).isOk());
    try std.testing.expect(db.set(io, "keep1", "one", true, null).isOk());
    try std.testing.expect(db.set(io, "keep2", "two", true, null).isOk());
    try std.testing.expect(db.remove(io, "victim").isOk());
    const rec_base = db.impl.record_base;
    try std.testing.expect(db.close(io).isOk());

    // Patch the first record's magic byte (victim's VOID record) to legacy bare 0xC0.
    const raw_f = try file_mod.StdFile.create(alloc);
    var rf = raw_f.asFile();
    defer rf.deinit(alloc);
    try std.testing.expect(rf.open(io, src_path, true, .{}).isOk());
    try std.testing.expect(rf.write(io, rec_base, &[_]u8{RECORD_MAGIC_VOID}).isOk());
    try std.testing.expect(rf.close(io).isOk());

    // Strict validateRecords must reject the un-repaired bare 0xC0 file.
    try std.testing.expect(db.open(io, src_path, true, .{}).isOk());
    try std.testing.expect(!db.validateRecords(io, -1, -1).isOk());

    // importFromFileForward must accept bare 0xC0 legacy void and recover all live keys.
    const imp_file = try file_mod.StdFile.create(alloc);
    var imp_db = try HashDBM.init(imp_file.asFile(), 128, alloc);
    defer imp_db.deinit(io);
    try std.testing.expect(imp_db.openAdvanced(io, dst_path, true, .{ .truncate = true }, .{ .align_pow = 4, .num_buckets = 128 }).isOk());
    try std.testing.expect(imp_db.importFromFileForward(io, src_path, false, -1, -1).isOk());
    try std.testing.expect(imp_db.validateRecords(io, -1, -1).isOk());
    try std.testing.expectEqual(@as(i64, 2), imp_db.countSimple());
    var got = std.ArrayList(u8).empty;
    defer got.deinit(alloc);
    try std.testing.expect(imp_db.get(io, "keep1", &got).isOk());
    try std.testing.expectEqualStrings("one", got.items);
    got.clearRetainingCapacity();
    try std.testing.expect(imp_db.get(io, "keep2", &got).isOk());
    try std.testing.expectEqualStrings("two", got.items);
    try std.testing.expect(!imp_db.get(io, "victim", &got).isOk());
    try std.testing.expect(imp_db.close(io).isOk());

    // Zig rebuild() repairs src_path in-place so validateRecords now passes;
    // the records are checked directly too (#25).
    try std.testing.expect(db.rebuild(io).isOk());
    try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());
    got.clearRetainingCapacity();
    try std.testing.expect(db.get(io, "keep1", &got).isOk());
    try std.testing.expectEqualStrings("one", got.items);
    got.clearRetainingCapacity();
    try std.testing.expect(db.get(io, "keep2", &got).isOk());
    try std.testing.expectEqualStrings("two", got.items);
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "victim", &got).code);
    try std.testing.expect(db.close(io).isOk());
}

test "HashDBM scanners advance past 0xDD void slots by whole_size, not align_size" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Invalid magic checksum must return null, never panic.
    const bad_magic = [_]u8{ RECORD_MAGIC_VOID, 0, 0, 0, 0, 1, 1, 0 }; // checksum 0 < 3
    try std.testing.expect(readRecordHeader(&bad_magic, 4) == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPathFile(io, ".", &path_buf);
    const src_path = try std.fmt.allocPrint(alloc, "{s}/dd_void.tkh", .{path_buf[0..tmp_len]});
    defer alloc.free(src_path);
    const dst_path = try std.fmt.allocPrint(alloc, "{s}/dd_import.tkh", .{path_buf[0..tmp_len]});
    defer alloc.free(dst_path);

    // 40-byte value at align_pow=4 -> whole_size 64 > align_size 16. Find a key
    // whose magic checksum is 29, so the voided magic is 0xC0|29 == 0xDD ==
    // PADDING_TOP_MAGIC at a slot boundary.
    const long_v: [40]u8 = @splat('A');
    var key_29: [4]u8 = .{ 'm', '0', '0', 'M' };
    while (computeMagicChecksum(&key_29, &long_v) != 29) {
        key_29[3] +%= 1;
        if (key_29[3] == 0) key_29[2] +%= 1;
    }

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 128, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, src_path, true, .{ .truncate = true }, .{ .align_pow = 4, .num_buckets = 128 }).isOk());
    try std.testing.expect(db.set(io, &key_29, &long_v, true, null).isOk());
    try std.testing.expect(db.set(io, "survivor", "ok", true, null).isOk());
    const rec_base = db.impl.record_base;
    try std.testing.expect(db.remove(io, &key_29).isOk());
    try std.testing.expect(db.close(io).isOk());

    // The voided slot must start with the 0xDD collision byte. The writer holds
    // an exclusive file lock, so read the byte only after closing the DB.
    const raw_f = try file_mod.StdFile.create(alloc);
    var rf = raw_f.asFile();
    defer rf.deinit(alloc);
    try std.testing.expect(rf.open(io, src_path, true, .{}).isOk());
    var magic_buf: [1]u8 = undefined;
    try std.testing.expect(rf.read(io, rec_base, &magic_buf).isOk());
    try std.testing.expect(rf.close(io).isOk());
    try std.testing.expectEqual(@as(u8, 0xDD), magic_buf[0]);

    // Reopen and verify the scanners advance past the 0xDD void by whole_size:
    // validateRecords and the read-only file scan must see exactly the survivor.
    try std.testing.expect(db.open(io, src_path, false, .{}).isOk());
    try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
    {
        var seq = SeqCollector{};
        defer seq.deinit();
        try std.testing.expect(db.processEach(io, &seq, false).isOk());
        try seq.expectExactly(&.{.{ "survivor", "ok" }});
    }
    try std.testing.expect(db.close(io).isOk());
    try std.testing.expect(db.open(io, src_path, true, .{}).isOk());

    // Forward import over the still-voided file must recover the survivor.
    const imp_file = try file_mod.StdFile.create(alloc);
    var imp_db = try HashDBM.init(imp_file.asFile(), 128, alloc);
    defer imp_db.deinit(io);
    try std.testing.expect(imp_db.openAdvanced(io, dst_path, true, .{ .truncate = true }, .{ .align_pow = 4, .num_buckets = 128 }).isOk());
    try std.testing.expect(imp_db.importFromFileForward(io, src_path, false, -1, -1).isOk());
    try std.testing.expectEqual(@as(i64, 1), imp_db.countSimple());
    var got = std.ArrayList(u8).empty;
    defer got.deinit(alloc);
    try std.testing.expect(imp_db.get(io, "survivor", &got).isOk());
    try std.testing.expectEqualStrings("ok", got.items);
    try std.testing.expect(!imp_db.get(io, &key_29, &got).isOk());
    try std.testing.expect(imp_db.close(io).isOk());

    // In-place rebuild over the 0xDD void must also succeed.
    try std.testing.expect(db.rebuild(io).isOk());
    try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
    try std.testing.expectEqual(@as(i64, 1), db.countSimple());
    got.clearRetainingCapacity();
    try std.testing.expect(db.get(io, "survivor", &got).isOk());
    try std.testing.expectEqualStrings("ok", got.items);
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, &key_29, &got).code);
    try std.testing.expect(db.close(io).isOk());
}

// ---------------------------------------------------------------------------
// Red test for a defect found in review that predates fix/tree-cxx-parity.
// ---------------------------------------------------------------------------

test "HashDBM.Cursor: moves and reads take the database lock shared" {
    // C++ HashDBMIteratorImpl::First, Jump, Next and Process
    // (tkrzw_dbm_hash.cc:2298-2345) each take std::shared_lock on the
    // database mutex, and Iterator::Get goes through Process, so none of
    // them can run while Open, Close, Clear or Rebuild holds it exclusively.
    // A hook runs as each cursor call enters the iterator code and tries the
    // database lock: exclusively must fail (the call holds it) and shared
    // must succeed (it holds it only shared). Single-threaded, no waiting.
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/cursor-lock.tkh", .{dir});

    const std_file = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(std_file.asFile(), 1024, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.open(io, full_path, true, .{}).isOk());
    for ([_][]const u8{ "a", "b", "c", "d" }) |k| try std.testing.expect(db.set(io, k, "v", true, null).isOk());

    const Reader = struct {
        fn processFull(_: *@This(), _: []const u8, _: []const u8) RecordAction {
            return .noop;
        }
        fn processEmpty(_: *@This(), _: []const u8) RecordAction {
            return .noop;
        }
    };
    const Probe = struct {
        var calls: usize = 0;
        var unlocked: usize = 0;
        var exclusive: usize = 0;
        fn check(impl: *HashDBMImpl) void {
            calls += 1;
            const tio = std.testing.io;
            if (impl.mutex.tryLock(tio)) {
                unlocked += 1;
                impl.mutex.unlock(tio);
            } else if (impl.mutex.tryLockShared(tio)) {
                impl.mutex.unlockShared(tio);
            } else {
                exclusive += 1;
            }
        }
    };
    const Op = enum { first, jump, next, get, process };
    var calls: [5]usize = @splat(0);
    var unlocked: [5]usize = @splat(0);
    var exclusive: [5]usize = @splat(0);
    inline for (comptime std.enums.values(Op), 0..) |op, i| {
        var cur = try db.makeCursor(io);
        defer cur.deinit(io);
        try std.testing.expect(cur.first(io).isOk());
        Probe.calls = 0;
        Probe.unlocked = 0;
        Probe.exclusive = 0;
        iter_entry_hook = &Probe.check;
        var r = Reader{};
        const st = switch (op) {
            .first => cur.first(io),
            .jump => cur.jump(io, "c"),
            .next => cur.next(io),
            .get => cur.get(io, null, null),
            .process => cur.process(io, &r, false),
        };
        iter_entry_hook = null;
        try std.testing.expect(st.isOk());
        calls[i] = Probe.calls;
        unlocked[i] = Probe.unlocked;
        exclusive[i] = Probe.exclusive;
    }
    try std.testing.expect(db.close(io).isOk());
    for (std.enums.values(Op), 0..) |op, i| {
        if (calls[i] == 0 or unlocked[i] != 0 or exclusive[i] != 0) std.debug.print("{s}: {d} calls, {d} without the lock, {d} with it exclusive\n", .{ @tagName(op), calls[i], unlocked[i], exclusive[i] });
    }
    for (calls) |n| try std.testing.expect(n > 0);
    const none: [5]usize = @splat(0);
    try std.testing.expectEqualSlices(usize, &none, &unlocked);
    try std.testing.expectEqualSlices(usize, &none, &exclusive);
}

test "HashDBM: appending mode write, get after remove, and rebuild (#28, #35)" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/append.tkh", .{dir_path});

    const sf = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(sf.asFile(), 16, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.openAdvanced(io, full_path, true, .{ .truncate = true }, .{
        .num_buckets = 16,
        .update_mode = .appending,
    }).isOk());

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var kb: [16]u8 = undefined;
        var vb: [16]u8 = undefined;
        try std.testing.expect(db.set(io, try std.fmt.bufPrint(&kb, "key{d}", .{i}), try std.fmt.bufPrint(&vb, "val{d}", .{i}), true, null).isOk());
    }
    try std.testing.expect(db.set(io, "key0", "VAL0-updated", true, null).isOk());
    i = 1;
    while (i < 10) : (i += 2) {
        var kb: [16]u8 = undefined;
        try std.testing.expect(db.remove(io, try std.fmt.bufPrint(&kb, "key{d}", .{i})).isOk());
    }
    // Upstream appending mode produces 4360 bytes (4280 in-place + 5 * 16B REMOVE records).
    try std.testing.expectEqual(@as(i64, 4360), db.getFileSizeSimple());
    try std.testing.expectEqual(@as(i64, 5), db.countSimple());
    try std.testing.expect(db.validateRecords(io, -1, -1).isOk());

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "key1", &val).code);
    try std.testing.expect(db.get(io, "key0", &val).isOk());
    try std.testing.expectEqualStrings("VAL0-updated", val.items);

    // Rebuild must drop removed and superseded records, keeping only the 5 live ones.
    try std.testing.expect(db.rebuild(io).isOk());
    try std.testing.expectEqual(@as(i64, 5), db.countSimple());
    try std.testing.expectEqual(@as(i64, 11), db.countBuckets());
    try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "key1", &val).code);
    val.clearRetainingCapacity();
    try std.testing.expect(db.get(io, "key0", &val).isOk());
    try std.testing.expectEqualStrings("VAL0-updated", val.items);
    try std.testing.expect(db.close(io).isOk());
}

test "HashDBM: rebuildAdvanced bucket resize, prime rounding, and O(records) reads (#17, #36)" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/resize.tkh", .{dir_path});

    // Prime rounding: 1024 -> 1031.
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 16, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, full_path, true, .{ .truncate = true }, .{ .num_buckets = 16 }).isOk());
        try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());
        try std.testing.expect(db.set(io, "k2", "v2", true, null).isOk());
        try std.testing.expect(db.set(io, "k3", "v3", true, null).isOk());

        // Resize 16 -> 64 -> 4096 (rounds to 4099) -> 1024 (rounds to 1031).
        for ([_][2]i64{ .{ 64, 64 }, .{ 4096, 4099 }, .{ 1024, 1031 } }) |pair| {
            try std.testing.expect(db.rebuildAdvanced(io, .{ .num_buckets = pair[0] }, false, false).isOk());
            try std.testing.expectEqual(pair[1], db.countBuckets());
            try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
            var val: std.ArrayList(u8) = .empty;
            defer val.deinit(alloc);
            for ([_][2][]const u8{ .{ "k1", "v1" }, .{ "k2", "v2" }, .{ "k3", "v3" } }) |kv| {
                val.clearRetainingCapacity();
                try std.testing.expect(db.get(io, kv[0], &val).isOk());
                try std.testing.expectEqualStrings(kv[1], val.items);
            }
        }
        try std.testing.expect(db.close(io).isOk());
    }
    // Reopen and verify all records persisted after bucket resizes.
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 16, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, full_path, false, .{}).isOk());
        try std.testing.expectEqual(@as(i64, 1031), db.countBuckets());
        try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
        var val: std.ArrayList(u8) = .empty;
        defer val.deinit(alloc);
        try std.testing.expect(db.get(io, "k2", &val).isOk());
        try std.testing.expectEqualStrings("v2", val.items);
        try std.testing.expect(db.close(io).isOk());
    }

    // #17: rebuilding a default-bucket (1,048,583) store with 3 records must not scan all buckets.
    const ReadCounter = struct {
        inner: file_mod.File,
        reads: usize = 0,
        fn cast(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn open(ctx: *anyopaque, io2: std.Io, p: []const u8, w: bool, o: file_mod.OpenOptions) Status {
            return cast(ctx).inner.open(io2, p, w, o);
        }
        fn close(ctx: *anyopaque, io2: std.Io) Status {
            return cast(ctx).inner.close(io2);
        }
        fn read(ctx: *anyopaque, io2: std.Io, off: i64, buf: []u8) Status {
            cast(ctx).reads += 1;
            return cast(ctx).inner.read(io2, off, buf);
        }
        fn write(ctx: *anyopaque, io2: std.Io, off: i64, buf: []const u8) Status {
            return cast(ctx).inner.write(io2, off, buf);
        }
        fn append(ctx: *anyopaque, io2: std.Io, buf: []const u8, off: ?*i64) Status {
            return cast(ctx).inner.append(io2, buf, off);
        }
        fn truncate(ctx: *anyopaque, io2: std.Io, sz: i64) Status {
            return cast(ctx).inner.truncate(io2, sz);
        }
        fn synchronize(ctx: *anyopaque, io2: std.Io, hard: bool) Status {
            return cast(ctx).inner.synchronize(io2, hard);
        }
        fn getSize(ctx: *anyopaque, out: *i64) Status {
            return cast(ctx).inner.getSize(out);
        }
        fn makeFile(ctx: *anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error!*file_mod.File {
            return cast(ctx).inner.makeFile(a);
        }
        fn deinit(ctx: *anyopaque, a: std.mem.Allocator) void {
            const self = cast(ctx);
            self.inner.deinit(a);
            a.destroy(self);
        }
        const vtable = file_mod.File.VTable{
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
    };
    const big_path = try std.fmt.bufPrint(&full_buf, "{s}/default-buckets.tkh", .{dir_path});
    const rc = try alloc.create(ReadCounter);
    const inner_sf = try file_mod.StdFile.create(alloc);
    rc.* = .{ .inner = inner_sf.asFile() };
    var big_db = try HashDBM.init(file_mod.File{ .ctx = rc, .vtable = &ReadCounter.vtable }, 0, alloc);
    defer big_db.deinit(io);
    try std.testing.expect(big_db.open(io, big_path, true, .{ .truncate = true }).isOk());
    try std.testing.expect(big_db.set(io, "a", "1", true, null).isOk());
    try std.testing.expect(big_db.set(io, "b", "2", true, null).isOk());
    try std.testing.expect(big_db.set(io, "c", "3", true, null).isOk());
    rc.reads = 0;
    try std.testing.expect(big_db.rebuild(io).isOk());
    try std.testing.expect(rc.reads < 32);
    try std.testing.expectEqual(@as(i64, 3), big_db.countSimple());
    try std.testing.expect(big_db.close(io).isOk());
}

test "HashDBM: CRC-8/16/32, Zlib, unsupported compression rejection, and strict validateRecords (#25, #26)" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    // Unsupported compressors must return NOT_IMPLEMENTED_ERROR.
    for ([_]HashDBM.RecordCompressionMode{ .zstd, .lz4, .lzma, .rc4, .aes }) |cm| {
        const p = try std.fmt.bufPrint(&full_buf, "{s}/unsup-{s}.tkh", .{ dir_path, @tagName(cm) });
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 16, alloc);
        defer db.deinit(io);
        try std.testing.expectEqual(
            Code.NOT_IMPLEMENTED_ERROR,
            db.openAdvanced(io, p, true, .{ .truncate = true }, .{ .num_buckets = 16, .record_comp_mode = cm }).code,
        );
    }

    // CRC-32 + Zlib round-trip, validation, and corruption detection.
    const crc_path = try std.fmt.bufPrint(&full_buf, "{s}/crc-zlib.tkh", .{dir_path});
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 16, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.openAdvanced(io, crc_path, true, .{ .truncate = true }, .{
            .num_buckets = 16,
            .record_crc_mode = .crc_32,
            .record_comp_mode = .zlib,
        }).isOk());
        try std.testing.expect(db.set(io, "alpha", "repeated repeated repeated payload", true, null).isOk());
        try std.testing.expect(db.set(io, "beta", "short", true, null).isOk());
        try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
        // (0, 0) validates empty range [file_size, file_size) per upstream.
        try std.testing.expect(db.validateRecords(io, 0, 0).isOk());
        var val: std.ArrayList(u8) = .empty;
        defer val.deinit(alloc);
        try std.testing.expect(db.get(io, "alpha", &val).isOk());
        try std.testing.expectEqualStrings("repeated repeated repeated payload", val.items);
        try std.testing.expect(db.close(io).isOk());
    }

    // Corrupt one byte of record payload; validateRecords(-1, -1) must catch it.
    {
        const rf = try file_mod.StdFile.create(alloc);
        var f = rf.asFile();
        defer f.deinit(alloc);
        try std.testing.expect(f.open(io, crc_path, true, .{}).isOk());
        var b: [1]u8 = undefined;
        try std.testing.expect(f.read(io, 4096 + 14, &b).isOk());
        b[0] ^= 0xFF;
        try std.testing.expect(f.write(io, 4096 + 14, &b).isOk());
        try std.testing.expect(f.close(io).isOk());
    }
    {
        const sf = try file_mod.StdFile.create(alloc);
        var db = try HashDBM.init(sf.asFile(), 16, alloc);
        defer db.deinit(io);
        try std.testing.expect(db.open(io, crc_path, false, .{}).isOk());
        try std.testing.expectEqual(Code.BROKEN_DATA_ERROR, db.validateRecords(io, -1, -1).code);
        try std.testing.expect(db.close(io).isOk());
    }

    // #25: validateRecords(-1, -1) must also catch (b) unlinked record and (c) tampered num_records.
    {
        const val_path = try std.fmt.bufPrint(&full_buf, "{s}/val-checks.tkh", .{dir_path});
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.openAdvanced(io, val_path, true, .{ .truncate = true }, .{ .num_buckets = 16 }).isOk());
            try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());
            try std.testing.expect(db.set(io, "k2", "v2", true, null).isOk());
            try std.testing.expect(db.close(io).isOk());
        }
        // (b) Unlink k1 by zeroing its bucket slot.
        const bidx = hash_util.primaryHash("k1", 16);
        const b_off = bucketFileOffset(@intCast(bidx), 4);
        var saved_bucket: [4]u8 = undefined;
        {
            const rf = try file_mod.StdFile.create(alloc);
            var f = rf.asFile();
            defer f.deinit(alloc);
            try std.testing.expect(f.open(io, val_path, true, .{}).isOk());
            try std.testing.expect(f.read(io, b_off, &saved_bucket).isOk());
            try std.testing.expect(f.write(io, b_off, &[_]u8{ 0, 0, 0, 0 }).isOk());
            try std.testing.expect(f.close(io).isOk());
        }
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.open(io, val_path, false, .{}).isOk());
            try std.testing.expect(!db.validateRecords(io, -1, -1).isOk());
            try std.testing.expect(db.close(io).isOk());
        }
        // Restore bucket, then (c) tamper num_records at header offset 24 (2 -> 99).
        {
            const rf = try file_mod.StdFile.create(alloc);
            var f = rf.asFile();
            defer f.deinit(alloc);
            try std.testing.expect(f.open(io, val_path, true, .{}).isOk());
            try std.testing.expect(f.write(io, b_off, &saved_bucket).isOk());
            var nr_buf: [8]u8 = undefined;
            std.mem.writeInt(i64, &nr_buf, 99, .big);
            try std.testing.expect(f.write(io, 24, &nr_buf).isOk());
            try std.testing.expect(f.close(io).isOk());
        }
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.open(io, val_path, false, .{}).isOk());
            try std.testing.expectEqual(Code.BROKEN_DATA_ERROR, db.validateRecords(io, -1, -1).code);
            try std.testing.expect(db.close(io).isOk());
        }
        // #26: on-disk header with unsupported compression flag (ZSTD) must return NOT_IMPLEMENTED_ERROR.
        {
            const rf = try file_mod.StdFile.create(alloc);
            var f = rf.asFile();
            defer f.deinit(alloc);
            try std.testing.expect(f.open(io, val_path, true, .{}).isOk());
            try std.testing.expect(f.write(io, 12, &[_]u8{STATIC_FLAG_UPDATE_IN_PLACE | STATIC_FLAG_RECORD_COMP_ZSTD}).isOk());
            try std.testing.expect(f.close(io).isOk());
        }
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expectEqual(Code.NOT_IMPLEMENTED_ERROR, db.open(io, val_path, false, .{}).code);
        }
    }

    // #29: unclosed file with trailing garbage — read-only reports unhealthy/not auto-restored,
    // writable open actually auto-restores and recovers all live records.
    {
        const unc_path = try std.fmt.bufPrint(&full_buf, "{s}/unclosed-tail.tkh", .{dir_path});
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.openAdvanced(io, unc_path, true, .{ .truncate = true }, .{ .num_buckets = 16 }).isOk());
            try std.testing.expect(db.set(io, "alive1", "one", true, null).isOk());
            try std.testing.expect(db.set(io, "alive2", "two", true, null).isOk());
            try std.testing.expect(db.close(io).isOk());
        }
        // Clear CLOSURE_FLAG_CLOSE (offset 15) and append trailing garbage bytes.
        {
            const rf = try file_mod.StdFile.create(alloc);
            var f = rf.asFile();
            defer f.deinit(alloc);
            try std.testing.expect(f.open(io, unc_path, true, .{}).isOk());
            try std.testing.expect(f.write(io, 15, &[_]u8{0}).isOk());
            var off: i64 = 0;
            try std.testing.expect(f.append(io, &[_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 }, &off).isOk());
            try std.testing.expect(f.close(io).isOk());
        }
        // Read-only open: healthy=false, auto_restored=false.
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.open(io, unc_path, false, .{}).isOk());
            try std.testing.expect(!db.isHealthy());
            try std.testing.expect(!db.isAutoRestored());
            try std.testing.expect(db.close(io).isOk());
        }
        // Writable open: triggers full auto-restore, repairs file, recovers both live records.
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.open(io, unc_path, true, .{}).isOk());
            try std.testing.expect(db.isHealthy());
            try std.testing.expect(db.isAutoRestored());
            try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
            try std.testing.expectEqual(@as(i64, 2), db.countSimple());
            var val: std.ArrayList(u8) = .empty;
            defer val.deinit(alloc);
            try std.testing.expect(db.get(io, "alive1", &val).isOk());
            try std.testing.expectEqualStrings("one", val.items);
            val.clearRetainingCapacity();
            try std.testing.expect(db.get(io, "alive2", &val).isOk());
            try std.testing.expectEqualStrings("two", val.items);
            try std.testing.expect(db.close(io).isOk());
        }
    }

    // Code-review regression checks:
    // (a) corrupt last record in appending mode must fail validateRecords(-1, -1);
    // (b) restore_read_only on an unhealthy DB must reject writes with PRECONDITION_ERROR;
    // (c) invalid on-disk offset_width (> MAX_OFFSET_WIDTH) must be rejected on open.
    {
        const ap_path = try std.fmt.bufPrint(&full_buf, "{s}/app-corrupt-last.tkh", .{dir_path});
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.openAdvanced(io, ap_path, true, .{ .truncate = true }, .{
                .num_buckets = 16,
                .update_mode = .appending,
            }).isOk());
            try std.testing.expect(db.set(io, "k1", "val1", true, null).isOk());
            try std.testing.expect(db.close(io).isOk());
        }
        // Corrupt last byte of payload in the only (last) record.
        {
            const rf = try file_mod.StdFile.create(alloc);
            var f = rf.asFile();
            defer f.deinit(alloc);
            try std.testing.expect(f.open(io, ap_path, true, .{}).isOk());
            var b: [1]u8 = undefined;
            try std.testing.expect(f.read(io, 4096 + 10, &b).isOk());
            b[0] ^= 0xFF;
            try std.testing.expect(f.write(io, 4096 + 10, &b).isOk());
            try std.testing.expect(f.close(io).isOk());
        }
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.open(io, ap_path, false, .{}).isOk());
            try std.testing.expectEqual(Code.BROKEN_DATA_ERROR, db.validateRecords(io, -1, -1).code);
            try std.testing.expect(db.close(io).isOk());
        }
        // Clear CLOSURE_FLAG_CLOSE and open with restore_read_only: writes must return PRECONDITION_ERROR.
        {
            const rf = try file_mod.StdFile.create(alloc);
            var f = rf.asFile();
            defer f.deinit(alloc);
            try std.testing.expect(f.open(io, ap_path, true, .{}).isOk());
            try std.testing.expect(f.write(io, 15, &[_]u8{0}).isOk());
            try std.testing.expect(f.close(io).isOk());
        }
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expect(db.openAdvanced(io, ap_path, true, .{}, .{
                .restore_mode = @backingInt(HashDBM.RestoreMode.restore_read_only),
            }).isOk());
            try std.testing.expect(!db.isHealthy());
            try std.testing.expectEqual(Code.PRECONDITION_ERROR, db.set(io, "k2", "v2", true, null).code);
            try std.testing.expect(db.close(io).isOk());
        }
        // Corrupt offset_width (offset 13) to 9 (> MAX_OFFSET_WIDTH): open must reject with BROKEN_DATA_ERROR.
        {
            const rf = try file_mod.StdFile.create(alloc);
            var f = rf.asFile();
            defer f.deinit(alloc);
            try std.testing.expect(f.open(io, ap_path, true, .{}).isOk());
            try std.testing.expect(f.write(io, 13, &[_]u8{9}).isOk());
            try std.testing.expect(f.close(io).isOk());
        }
        {
            const sf = try file_mod.StdFile.create(alloc);
            var db = try HashDBM.init(sf.asFile(), 16, alloc);
            defer db.deinit(io);
            try std.testing.expectEqual(Code.BROKEN_DATA_ERROR, db.open(io, ap_path, false, .{}).code);
        }
    }
}

test "HashDBM: LockPolicy returns INFEASIBLE_ERROR on contended DB and bucket locks (#13, #46)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);
    const db_path = try std.fmt.allocPrint(alloc, "{s}/lock_policy.tkh", .{dir_path});
    defer alloc.free(db_path);

    const sf = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(sf.asFile(), 31, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.open(io, db_path, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());

    db.setLockTimeoutNs(0);
    try std.testing.expectEqual(@as(i64, 0), db.getLockTimeoutNs());

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);

    // 1. Contended outer DB mutex (including makeCursor zero-leak and compareExchangeMulti .absent safety).
    db.impl.mutex.lockUncancelable(io);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.get(io, "k1", &val).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.set(io, "k2", "v2", true, null).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.remove(io, "k1").code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.clear(io).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.rebuild(io).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.synchronize(io, false).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.validateRecords(io, -1, -1).code);
    try std.testing.expectError(error.WouldBlock, db.makeCursor(io));
    const exp_abs = [_]dbm_mod.CompareExpectedEntry{.{ .key = "k1", .value = .absent }};
    const des_set = [_]dbm_mod.CompareDesiredEntry{.{ .key = "k1", .value = .{ .set = "corrupted" } }};
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.compareExchangeMulti(io, &exp_abs, &des_set).code);
    db.impl.mutex.unlock(io);

    // 2. Contended bucket slot lock (HashMutex), including Cursor.get leaving key_out clean.
    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try std.testing.expect(cur.first(io).isOk());
    const held_bucket = db.impl.record_mutex.lockOne("k1");
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.get(io, "k1", &val).code);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.set(io, "k1", "v2", true, null).code);
    var kout: std.ArrayList(u8) = .empty;
    defer kout.deinit(alloc);
    try kout.appendSlice(alloc, "untouched");
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, cur.get(io, &kout, &val).code);
    try std.testing.expectEqualStrings("untouched", kout.items);
    db.setLockTimeoutNs(2_000_000);
    try std.testing.expectEqual(Code.INFEASIBLE_ERROR, db.remove(io, "k1").code);
    db.impl.record_mutex.unlockOne(held_bucket);

    // 3. Cursor.set on concurrently deleted key must return NOT_FOUND_ERROR (not SUCCESS).
    try std.testing.expect(db.set(io, "delme", "x", true, null).isOk());
    try std.testing.expect(cur.jump(io, "delme").isOk());
    try std.testing.expect(db.remove(io, "delme").isOk());
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, cur.set(io, "y", null, null).code);

    // 3. Database remains healthy and untouched.
    db.setLockTimeoutNs(0);
    try std.testing.expect(db.isHealthy());
    try std.testing.expect(db.get(io, "k1", &val).isOk());
    try std.testing.expectEqualStrings("v1", val.items);
    try std.testing.expect(db.close(io).isOk());
}

test "HashDBM.Cursor.process on a record removed since the cursor read it returns NOT_FOUND" {
    // As C++ HashDBMIteratorImpl::Process: ProcWrapper only forwards ProcessFull,
    // and a missing record yields NOT_FOUND_ERROR without calling the user's ProcessEmpty.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);
    const db_path = try std.fmt.allocPrint(alloc, "{s}/cursor_removed.tkh", .{dir_path});
    defer alloc.free(db_path);
    const sf = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(sf.asFile(), 31, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.open(io, db_path, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "a", "1", true, null).isOk());

    var cur = try db.makeCursor(io);
    defer cur.deinit(io);
    try std.testing.expect(cur.first(io).isOk());
    var kb: std.ArrayList(u8) = .empty;
    defer kb.deinit(alloc);
    try std.testing.expect(cur.get(io, &kb, null).isOk());
    try std.testing.expect(db.remove(io, "a").isOk());

    const P = struct {
        full: usize = 0,
        empty: usize = 0,
        pub fn processFull(p: *@This(), _: []const u8, _: []const u8) RecordAction {
            p.full += 1;
            return .noop;
        }
        pub fn processEmpty(p: *@This(), _: []const u8) RecordAction {
            p.empty += 1;
            return .{ .set = "resurrected" };
        }
    };
    var p = P{};
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, cur.process(io, &p, true).code);
    try std.testing.expectEqual(@as(usize, 0), p.full);
    try std.testing.expectEqual(@as(usize, 0), p.empty);
    // A writable processEmpty must not have re-created the record.
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "a", null).code);
    try std.testing.expect(db.close(io).isOk());
}

test "HashDBM: hard rebuild synchronizes the parent directory, as C++ RebuildImpl" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &path_buf)];
    var full_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const full_path = try std.fmt.bufPrint(&full_buf, "{s}/hardsync.tkh", .{dir_path});

    const sf = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(sf.asFile(), 16, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.open(io, full_path, true, .{ .truncate = true }).isOk());
    try std.testing.expect(db.set(io, "k1", "v1", true, null).isOk());
    try std.testing.expect(db.set(io, "k2", "v2", true, null).isOk());

    const before = file_mod.test_dir_sync_count.load(.monotonic);
    try std.testing.expect(db.rebuildAdvanced(io, .{}, false, false).isOk());
    try std.testing.expectEqual(before, file_mod.test_dir_sync_count.load(.monotonic));
    try std.testing.expect(db.rebuildAdvanced(io, .{}, false, true).isOk());
    try std.testing.expectEqual(before + 1, file_mod.test_dir_sync_count.load(.monotonic));

    var val: std.ArrayList(u8) = .empty;
    defer val.deinit(alloc);
    try std.testing.expect(db.get(io, "k2", &val).isOk());
    try std.testing.expectEqualStrings("v2", val.items);
    try std.testing.expectEqual(@as(i64, 2), db.countSimple());
    try std.testing.expect(db.close(io).isOk());
}

test "HashDBM.rebuild writes a temporary file and renames it, leaving the original intact on failure (upstream RebuildImpl)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", alloc);
    defer alloc.free(dir_path);
    const db_path = try std.fmt.allocPrint(alloc, "{s}/rebuild_tmp.tkh", .{dir_path});
    defer alloc.free(db_path);
    const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp.rebuild", .{db_path});
    defer alloc.free(tmp_path);

    const sf = try file_mod.StdFile.create(alloc);
    var db = try HashDBM.init(sf.asFile(), 31, alloc);
    defer db.deinit(io);
    try std.testing.expect(db.open(io, db_path, true, .{ .truncate = true }).isOk());
    var i: usize = 0;
    var kb: [16]u8 = undefined;
    while (i < 50) : (i += 1) {
        const k = try std.fmt.bufPrint(&kb, "key{d:0>3}", .{i});
        try std.testing.expect(db.set(io, k, k, true, null).isOk());
    }
    try std.testing.expect(db.remove(io, "key007").isOk());
    try std.testing.expect(db.synchronize(io, false).isOk());
    const size_before = db.impl.file.getSizeSimple();

    // 1. A rebuild that cannot create its temporary file fails without touching
    //    the database: put a directory where the temp file must go.
    try std.Io.Dir.cwd().createDirPath(io, tmp_path);
    try std.testing.expect(!db.rebuildAdvanced(io, .{ .num_buckets = 101 }, false, false).isOk());
    try std.Io.Dir.cwd().deleteTree(io, tmp_path);
    try std.testing.expect(db.isHealthy());
    try std.testing.expectEqual(size_before, db.impl.file.getSizeSimple());
    try std.testing.expectEqual(@as(i64, 31), db.impl.num_buckets);
    var c: i64 = 0;
    try std.testing.expect(db.count(&c).isOk());
    try std.testing.expectEqual(@as(i64, 49), c);
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(alloc);
    try std.testing.expect(db.get(io, "key042", &v).isOk());
    try std.testing.expectEqualStrings("key042", v.items);

    // 2. A successful rebuild replaces the file via rename: the temp file is
    //    gone, the new geometry is in effect, and every record survives the
    //    handle's reopen of the renamed file and a full close/reopen.
    try std.testing.expect(db.rebuildAdvanced(io, .{ .num_buckets = 101 }, false, true).isOk());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp_path, .{}));
    try std.testing.expect(db.impl.num_buckets != 31);
    try std.testing.expect(db.isHealthy());
    try std.testing.expect(db.count(&c).isOk());
    try std.testing.expectEqual(@as(i64, 49), c);
    try std.testing.expect(db.set(io, "after", "rebuild", true, null).isOk());
    try std.testing.expect(db.close(io).isOk());
    try std.testing.expect(db.open(io, db_path, false, .{}).isOk());
    try std.testing.expect(db.count(&c).isOk());
    try std.testing.expectEqual(@as(i64, 50), c);
    try std.testing.expectEqual(Code.NOT_FOUND_ERROR, db.get(io, "key007", &v).code);
    try std.testing.expect(db.get(io, "after", &v).isOk());
    try std.testing.expectEqualStrings("rebuild", v.items);
    try std.testing.expect(db.validateRecords(io, -1, -1).isOk());
    try std.testing.expect(db.close(io).isOk());
}
