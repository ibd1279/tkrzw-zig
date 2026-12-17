const std = @import("std");

/// Returns the number of bytes required to encode num in variable-length
/// big-endian 7-bit encoding (MSB = continuation bit).
pub fn sizeVarNum(num: u64) usize {
    if (num < (1 << 7)) return 1;
    if (num < (1 << 14)) return 2;
    if (num < (1 << 21)) return 3;
    if (num < (1 << 28)) return 4;
    if (num < (1 << 35)) return 5;
    if (num < (1 << 42)) return 6;
    if (num < (1 << 49)) return 7;
    if (num < (1 << 56)) return 8;
    if (num < (1 << 63)) return 9;
    return 10;
}

/// Encodes num into buf using variable-length 7-bit big-endian encoding.
///
/// Each byte holds 7 bits of the value. The MSB of every byte except the last
/// is set to 1 as a continuation flag. The most-significant groups are written
/// first, matching the tkrzw C++ WriteVarNum encoding.
///
/// Returns the number of bytes written.
/// Asserts that buf is large enough (buf.len >= sizeVarNum(num)).
pub fn writeVarNum(buf: []u8, num: u64) usize {
    const needed = sizeVarNum(num);
    std.debug.assert(buf.len >= needed);

    var wp: usize = 0;
    if (num < (1 << 7)) {
        buf[wp] = @intCast(num);
        wp += 1;
    } else if (num < (1 << 14)) {
        buf[wp] = @intCast((num >> 7) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else if (num < (1 << 21)) {
        buf[wp] = @intCast((num >> 14) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else if (num < (1 << 28)) {
        buf[wp] = @intCast((num >> 21) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 14) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else if (num < (1 << 35)) {
        buf[wp] = @intCast((num >> 28) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 21) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 14) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else if (num < (1 << 42)) {
        buf[wp] = @intCast((num >> 35) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 28) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 21) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 14) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else if (num < (1 << 49)) {
        buf[wp] = @intCast((num >> 42) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 35) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 28) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 21) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 14) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else if (num < (1 << 56)) {
        buf[wp] = @intCast((num >> 49) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 42) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 35) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 28) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 21) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 14) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else if (num < (1 << 63)) {
        buf[wp] = @intCast((num >> 56) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 49) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 42) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 35) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 28) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 21) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 14) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    } else {
        // Full 64-bit value: 10 bytes.
        buf[wp] = @intCast((num >> 63) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 56) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 49) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 42) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 35) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 28) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 21) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 14) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(((num >> 7) & 0x7f) | 0x80);
        wp += 1;
        buf[wp] = @intCast(num & 0x7f);
        wp += 1;
    }

    return wp;
}

/// Decodes a variable-length integer from buf with bounds and u64-overflow checking.
///
/// Writes the decoded value into np. Returns the number of bytes consumed,
/// or 0 if buf is too short to contain a complete encoding, exceeds the 10-byte
/// canonical u64 encoding limit, or overflows u64 (np is set to 0).
pub fn readVarNum(buf: []const u8, np: *u64) usize {
    var num: u64 = 0;
    var rp: usize = 0;
    while (true) {
        if (rp >= buf.len or rp >= 10) {
            np.* = 0;
            return 0;
        }
        if ((num >> 57) != 0) {
            np.* = 0;
            return 0;
        }
        const c: u64 = buf[rp];
        rp += 1;
        num = (num << 7) + (c & 0x7f);
        if (c < 0x80) break;
    }
    np.* = num;
    return rp;
}

/// Decodes a variable-length integer from a pointer with no bounds checking.
///
/// The caller must guarantee that buf points to a complete, valid encoding.
/// Returns the number of bytes consumed and writes the decoded value into np.
pub fn readVarNumUnsafe(buf: [*]const u8, np: *u64) usize {
    var num: u64 = 0;
    var rp: usize = 0;
    while (true) {
        const c: u64 = buf[rp];
        rp += 1;
        num = (num << 7) + (c & 0x7f);
        if (c < 0x80) break;
    }
    np.* = num;
    return rp;
}

test "sizeVarNum boundary values" {
    try std.testing.expectEqual(@as(usize, 1), sizeVarNum(0));
    try std.testing.expectEqual(@as(usize, 1), sizeVarNum(127));
    try std.testing.expectEqual(@as(usize, 2), sizeVarNum(128));
    try std.testing.expectEqual(@as(usize, 2), sizeVarNum(16383));
    try std.testing.expectEqual(@as(usize, 3), sizeVarNum(16384));
    try std.testing.expectEqual(@as(usize, 10), sizeVarNum(std.math.maxInt(u64)));
}

/// Upstream WriteVarNum output (libtkrzw.a, oracle program
/// /var/db/hermes/cache/scratch/tq-small/oracle.cc). Covers every group
/// boundary used by the tests plus non-uniform values in the 4-, 9- and
/// 10-byte branches.
const upstream_varnums = [_]struct { num: u64, bytes: []const u8 }{
    .{ .num = 0, .bytes = &.{0x00} },
    .{ .num = 1, .bytes = &.{0x01} },
    .{ .num = 127, .bytes = &.{0x7f} },
    .{ .num = 128, .bytes = &.{ 0x81, 0x00 } },
    .{ .num = 16383, .bytes = &.{ 0xff, 0x7f } },
    .{ .num = 16384, .bytes = &.{ 0x81, 0x80, 0x00 } },
    .{ .num = 2097151, .bytes = &.{ 0xff, 0xff, 0x7f } },
    .{ .num = 2097152, .bytes = &.{ 0x81, 0x80, 0x80, 0x00 } },
    .{ .num = 0x1234567, .bytes = &.{ 0x89, 0x8d, 0x8a, 0x67 } },
    .{ .num = 0x123456789ABCDEF0, .bytes = &.{ 0x92, 0x9a, 0x95, 0xcf, 0x89, 0xd5, 0xf3, 0xbd, 0x70 } },
    .{ .num = 1 << 63, .bytes = &.{ 0x81, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 } },
    .{ .num = std.math.maxInt(u64), .bytes = &.{ 0x81, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f } },
};

test "writeVarNum writes upstream bytes" {
    var buf: [10]u8 = undefined;
    for (upstream_varnums) |c| {
        const written = writeVarNum(&buf, c.num);
        try std.testing.expectEqualSlices(u8, c.bytes, buf[0..written]);
        try std.testing.expectEqual(c.bytes.len, sizeVarNum(c.num));
    }
}

test "readVarNum decodes upstream bytes" {
    for (upstream_varnums) |c| {
        var decoded: u64 = 0;
        const read = readVarNum(c.bytes, &decoded);
        try std.testing.expectEqual(c.bytes.len, read);
        try std.testing.expectEqual(c.num, decoded);
    }
}

test "readVarNumUnsafe decodes upstream bytes" {
    for (upstream_varnums) |c| {
        var decoded: u64 = 0;
        const read = readVarNumUnsafe(c.bytes.ptr, &decoded);
        try std.testing.expectEqual(c.bytes.len, read);
        try std.testing.expectEqual(c.num, decoded);
    }
}

test "readVarNum returns 0 on truncated input" {
    // 128 encodes as 2 bytes: [0x81, 0x00]. Feeding only 1 byte should fail.
    var buf: [10]u8 = undefined;
    _ = writeVarNum(&buf, 128);
    var decoded: u64 = 0xdeadbeef;
    const read = readVarNum(buf[0..1], &decoded);
    try std.testing.expectEqual(@as(usize, 0), read);
    try std.testing.expectEqual(@as(u64, 0), decoded);
}

test "readVarNum rejects u64 overflow and overlong encodings" {
    var val: u64 = 99;
    // 2^64 -> overflows u64.
    const pow2_64 = [_]u8{ 0x82, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 };
    try std.testing.expectEqual(@as(usize, 0), readVarNum(&pow2_64, &val));
    try std.testing.expectEqual(@as(u64, 0), val);

    // 2^64 + 4 overflows u64 and must be rejected.
    const pow2_64_plus_4 = [_]u8{ 0x82, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x04 };
    try std.testing.expectEqual(@as(usize, 0), readVarNum(&pow2_64_plus_4, &val));
    try std.testing.expectEqual(@as(u64, 0), val);

    // 11-byte overlong leading-zero encoding of 4 -> rejected.
    const overlong = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x04 };
    try std.testing.expectEqual(@as(usize, 0), readVarNum(&overlong, &val));
    try std.testing.expectEqual(@as(u64, 0), val);

    // maxInt(u64) (canonical 10 bytes) still decodes cleanly.
    var buf: [10]u8 = undefined;
    const n = writeVarNum(&buf, std.math.maxInt(u64));
    try std.testing.expectEqual(@as(usize, 10), n);
    try std.testing.expectEqual(@as(usize, 10), readVarNum(buf[0..n], &val));
    try std.testing.expectEqual(std.math.maxInt(u64), val);
}
