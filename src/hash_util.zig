const std = @import("std");

/// 128-bit hash result, returned by `hashMurmur3_128`.
///
/// `h1` is suitable for selecting a block (e.g. `h1 % num_blocks`) and `h2`
/// can serve as the base of a Kirsch-Mitzenmacher derivation
/// (`h2 +% i *% h1`) when multiple independent hash values are needed.
pub const Hash128 = struct { h1: u64, h2: u64 };

/// MurmurHash3_x64_128 (Austin Appleby), 128-bit variant for 64-bit platforms.
///
/// This is a non-cryptographic, deterministic hash. It is used for the
/// blocked bloom filter; it is intentionally NOT used by any DBM module.
/// The legacy MurmurHash2 (`hashMurmur` below) is retained unchanged because
/// it is wired into the existing tkrzw on-disk file formats.
///
/// **Security note**: MurmurHash3 is not HashDoS-resistant. When called with
/// a fixed seed (as `BloomFilter` does, seed=0), an adversary who controls
/// the input keys can craft collisions that degrade filter accuracy. Do not
/// use with adversarially controlled keys in security-sensitive contexts.
///
/// Reference: https://github.com/aappleby/smhasher/blob/master/src/MurmurHash3.cpp
pub fn hashMurmur3_128(data: []const u8, seed: u64) Hash128 {
    // Constants from Austin Appleby's smhasher reference implementation.
    const c1: u64 = 0x87c37b91114253d5;
    const c2: u64 = 0x4cf5ad432745937f;

    var h1: u64 = seed;
    var h2: u64 = seed;

    var rp: usize = 0;
    var remaining: usize = data.len;

    // Body: process 16-byte blocks.
    while (remaining >= 16) : ({
        rp += 16;
        remaining -= 16;
    }) {
        var k1: u64 = std.mem.readInt(u64, data[rp..][0..8], .little);
        var k2: u64 = std.mem.readInt(u64, data[rp + 8 ..][0..8], .little);

        k1 *%= c1;
        k1 = std.math.rotl(u64, k1, 31);
        k1 *%= c2;
        h1 ^= k1;

        h1 = std.math.rotl(u64, h1, 27);
        h1 +%= h2;
        h1 = h1 *% 5 +% 0x52dce729;

        k2 *%= c2;
        k2 = std.math.rotl(u64, k2, 33);
        k2 *%= c1;
        h2 ^= k2;

        h2 = std.math.rotl(u64, h2, 31);
        h2 +%= h1;
        h2 = h2 *% 5 +% 0x38495ab5;
    }

    // Tail: 0..15 trailing bytes. Zig has no switch fall-through, so each
    // case accumulates every applicable byte explicitly. Bytes at indices
    // 0..7 contribute to k1; bytes at indices 8..15 contribute to k2.
    var k1: u64 = 0;
    var k2: u64 = 0;
    switch (remaining) {
        15 => {
            k2 ^= @as(u64, data[rp + 14]) << 48;
            k2 ^= @as(u64, data[rp + 13]) << 40;
            k2 ^= @as(u64, data[rp + 12]) << 32;
            k2 ^= @as(u64, data[rp + 11]) << 24;
            k2 ^= @as(u64, data[rp + 10]) << 16;
            k2 ^= @as(u64, data[rp + 9]) << 8;
            k2 ^= @as(u64, data[rp + 8]);
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        14 => {
            k2 ^= @as(u64, data[rp + 13]) << 40;
            k2 ^= @as(u64, data[rp + 12]) << 32;
            k2 ^= @as(u64, data[rp + 11]) << 24;
            k2 ^= @as(u64, data[rp + 10]) << 16;
            k2 ^= @as(u64, data[rp + 9]) << 8;
            k2 ^= @as(u64, data[rp + 8]);
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        13 => {
            k2 ^= @as(u64, data[rp + 12]) << 32;
            k2 ^= @as(u64, data[rp + 11]) << 24;
            k2 ^= @as(u64, data[rp + 10]) << 16;
            k2 ^= @as(u64, data[rp + 9]) << 8;
            k2 ^= @as(u64, data[rp + 8]);
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        12 => {
            k2 ^= @as(u64, data[rp + 11]) << 24;
            k2 ^= @as(u64, data[rp + 10]) << 16;
            k2 ^= @as(u64, data[rp + 9]) << 8;
            k2 ^= @as(u64, data[rp + 8]);
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        11 => {
            k2 ^= @as(u64, data[rp + 10]) << 16;
            k2 ^= @as(u64, data[rp + 9]) << 8;
            k2 ^= @as(u64, data[rp + 8]);
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        10 => {
            k2 ^= @as(u64, data[rp + 9]) << 8;
            k2 ^= @as(u64, data[rp + 8]);
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        9 => {
            k2 ^= @as(u64, data[rp + 8]);
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        8 => {
            k1 ^= @as(u64, data[rp + 7]) << 56;
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        7 => {
            k1 ^= @as(u64, data[rp + 6]) << 48;
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        6 => {
            k1 ^= @as(u64, data[rp + 5]) << 40;
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        5 => {
            k1 ^= @as(u64, data[rp + 4]) << 32;
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        4 => {
            k1 ^= @as(u64, data[rp + 3]) << 24;
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        3 => {
            k1 ^= @as(u64, data[rp + 2]) << 16;
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        2 => {
            k1 ^= @as(u64, data[rp + 1]) << 8;
            k1 ^= @as(u64, data[rp + 0]);
        },
        1 => {
            k1 ^= @as(u64, data[rp + 0]);
        },
        else => {},
    }

    if (remaining > 8) {
        k2 *%= c2;
        k2 = std.math.rotl(u64, k2, 33);
        k2 *%= c1;
        h2 ^= k2;
    }
    if (remaining > 0) {
        k1 *%= c1;
        k1 = std.math.rotl(u64, k1, 31);
        k1 *%= c2;
        h1 ^= k1;
    }

    // Finalization.
    h1 ^= @as(u64, data.len);
    h2 ^= @as(u64, data.len);

    h1 +%= h2;
    h2 +%= h1;

    h1 = fmix64(h1);
    h2 = fmix64(h2);

    h1 +%= h2;
    h2 +%= h1;

    return Hash128{ .h1 = h1, .h2 = h2 };
}

/// MurmurHash3 64-bit finalization mixer.
fn fmix64(k_in: u64) u64 {
    var k = k_in;
    k ^= k >> 33;
    k *%= 0xff51afd7ed558ccd;
    k ^= k >> 33;
    k *%= 0xc4ceb9fe1a85ec53;
    k ^= k >> 33;
    return k;
}

/// MurmurHash2 64-bit, matching tkrzw::HashMurmur.
///
/// Uses wrapping arithmetic throughout to replicate C++ unsigned overflow.
pub fn hashMurmur(data: []const u8, seed: u64) u64 {
    const mul: u64 = 0xc6a4a7935bd1e995;
    const rtt: u6 = 47;

    var hash: u64 = seed ^ (@as(u64, data.len) *% mul);
    var rp: usize = 0;
    var remaining: usize = data.len;

    while (remaining >= 8) : ({
        rp += 8;
        remaining -= 8;
    }) {
        var num: u64 =
            (@as(u64, data[rp + 0])) |
            (@as(u64, data[rp + 1]) << 8) |
            (@as(u64, data[rp + 2]) << 16) |
            (@as(u64, data[rp + 3]) << 24) |
            (@as(u64, data[rp + 4]) << 32) |
            (@as(u64, data[rp + 5]) << 40) |
            (@as(u64, data[rp + 6]) << 48) |
            (@as(u64, data[rp + 7]) << 56);
        num = num *% mul;
        num ^= num >> rtt;
        num = num *% mul;
        hash = hash *% mul;
        hash ^= num;
    }

    // Handle the trailing bytes using fall-through accumulation.
    // Each case adds the contribution of one byte at successively lower shifts,
    // then falls through to handle the bytes below it. This mirrors the C++
    // switch fall-through exactly.
    switch (remaining) {
        7 => {
            hash ^= @as(u64, data[rp + 6]) << 48;
            hash ^= @as(u64, data[rp + 5]) << 40;
            hash ^= @as(u64, data[rp + 4]) << 32;
            hash ^= @as(u64, data[rp + 3]) << 24;
            hash ^= @as(u64, data[rp + 2]) << 16;
            hash ^= @as(u64, data[rp + 1]) << 8;
            hash ^= @as(u64, data[rp + 0]);
            hash = hash *% mul;
        },
        6 => {
            hash ^= @as(u64, data[rp + 5]) << 40;
            hash ^= @as(u64, data[rp + 4]) << 32;
            hash ^= @as(u64, data[rp + 3]) << 24;
            hash ^= @as(u64, data[rp + 2]) << 16;
            hash ^= @as(u64, data[rp + 1]) << 8;
            hash ^= @as(u64, data[rp + 0]);
            hash = hash *% mul;
        },
        5 => {
            hash ^= @as(u64, data[rp + 4]) << 32;
            hash ^= @as(u64, data[rp + 3]) << 24;
            hash ^= @as(u64, data[rp + 2]) << 16;
            hash ^= @as(u64, data[rp + 1]) << 8;
            hash ^= @as(u64, data[rp + 0]);
            hash = hash *% mul;
        },
        4 => {
            hash ^= @as(u64, data[rp + 3]) << 24;
            hash ^= @as(u64, data[rp + 2]) << 16;
            hash ^= @as(u64, data[rp + 1]) << 8;
            hash ^= @as(u64, data[rp + 0]);
            hash = hash *% mul;
        },
        3 => {
            hash ^= @as(u64, data[rp + 2]) << 16;
            hash ^= @as(u64, data[rp + 1]) << 8;
            hash ^= @as(u64, data[rp + 0]);
            hash = hash *% mul;
        },
        2 => {
            hash ^= @as(u64, data[rp + 1]) << 8;
            hash ^= @as(u64, data[rp + 0]);
            hash = hash *% mul;
        },
        1 => {
            hash ^= @as(u64, data[rp + 0]);
            hash = hash *% mul;
        },
        else => {},
    }

    hash ^= hash >> rtt;
    hash = hash *% mul;
    hash ^= hash >> rtt;
    return hash;
}

/// FNV-1a 64-bit hash, matching tkrzw::HashFNV.
pub fn hashFNV(data: []const u8) u64 {
    var hash: u64 = 14695981039346656037;
    for (data) |byte| {
        // Multiplier matches tkrzw HashFNV verbatim. (The canonical FNV-1a
        // 64-bit prime is 1099511628211; tkrzw uses this variant intentionally.)
        hash = (hash ^ @as(u64, byte)) *% 109951162811;
    }
    return hash;
}

/// Returns true iff num is prime.
pub fn isPrimeNumber(num: u64) bool {
    if (num < 2) return false;
    if (num == 2) return true;
    if (num % 2 == 0) return false;
    var i: u64 = 3;
    // Use i <= num / i to avoid overflow when i*i would exceed u64 max.
    while (i <= num / i) : (i += 2) {
        if (num % i == 0) return false;
    }
    return true;
}

/// Returns the bucket size to use for a hash table.
///
/// For min_size <= 100 returns max(min_size, 1). Otherwise returns the
/// smallest prime >= min_size, matching tkrzw::GetHashBucketSize.
pub fn getHashBucketSize(min_size: i64) i64 {
    if (min_size <= 100) return @max(min_size, 1);
    var num: i64 = min_size;
    while (num < std.math.maxInt(i64)) {
        if (isPrimeNumber(@intCast(num))) return num;
        num += 1;
    }
    return min_size;
}

/// FNV-1a hash with shard folding, matching tkrzw::SecondaryHash.
///
/// When num_shards fits in a u32, the 64-bit FNV hash is folded to improve
/// distribution across the narrower shard range, matching the C++
/// implementation in tkrzw_dbm_common_impl.h.
pub fn secondaryHash(data: []const u8, num_shards: u64) u64 {
    var hash = hashFNV(data);
    if (num_shards <= std.math.maxInt(u32)) {
        // Official fold: (([32,47]<<16)|[48,63]) ^ (([0,15]<<16)|[16,31])
        const upper: u64 = (((hash >> 32) & 0xFFFF) << 16) | (hash >> 48);
        const lower: u64 = ((hash & 0xFFFF) << 16) | ((hash >> 16) & 0xFFFF);
        hash = upper ^ lower;
    }
    return hash % num_shards;
}

/// MurmurHash with bucket folding, matching tkrzw::PrimaryHash.
///
/// When num_buckets fits in a u32, the 64-bit hash is folded by XOR of the
/// greater and lower 32 bits as (([32,47]<<16)|[48,63]) ^ (([0,15]<<16)|[16,31]),
/// per the official HashDBM file-format specification.
pub fn primaryHash(data: []const u8, num_buckets: u64) u64 {
    const seed: u64 = 19780211;
    var hash = hashMurmur(data, seed);
    if (num_buckets <= std.math.maxInt(u32)) {
        // Official fold: (([32,47]<<16)|[48,63]) ^ (([0,15]<<16)|[16,31])
        const upper: u64 = (((hash >> 32) & 0xFFFF) << 16) | (hash >> 48);
        const lower: u64 = ((hash & 0xFFFF) << 16) | ((hash >> 16) & 0xFFFF);
        hash = upper ^ lower;
    }
    return hash % num_buckets;
}

const crc8_table: [256]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u8 = undefined;
    for (0..256) |i| {
        var c: u8 = @intCast(i);
        for (0..8) |_| {
            c = (c << 1) ^ (if ((c & 0x80) != 0) @as(u8, 0x07) else 0);
        }
        t[i] = c;
    }
    break :blk t;
};

const crc16_table: [256]u16 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u16 = undefined;
    for (0..256) |i| {
        var c: u16 = @as(u16, @intCast(i)) << 8;
        for (0..8) |_| {
            c = if ((c & 0x8000) != 0) (0x1021 ^ (c << 1)) else (c << 1);
        }
        t[i] = c;
    }
    break :blk t;
};

const crc32_table: [256]u32 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| {
            c = if ((c & 1) != 0) (0xEDB88320 ^ (c >> 1)) else (c >> 1);
        }
        t[i] = c;
    }
    break :blk t;
};

/// Continuous CRC-8 matching tkrzw::HashCRC8Continuous (poly 0x07, default seed 0).
pub fn hashCRC8Continuous(data: []const u8, finish: bool, seed: u32) u32 {
    _ = finish;
    var crc: u8 = @intCast(seed & 0xFF);
    for (data) |b| {
        crc = crc8_table[crc ^ b];
    }
    return crc;
}

/// Continuous CRC-16 matching tkrzw::HashCRC16Continuous (CCITT poly 0x1021, default seed 0).
pub fn hashCRC16Continuous(data: []const u8, finish: bool, seed: u32) u32 {
    var crc: u16 = @intCast(seed & 0xFFFF);
    _ = finish;
    for (data) |b| {
        crc = crc16_table[((crc >> 8) ^ b) & 0xFF] ^ (crc << 8);
    }
    return crc;
}

/// Continuous CRC-32 matching tkrzw::HashCRC32Continuous (IEEE 802.3, default seed 0xFFFFFFFF).
pub fn hashCRC32Continuous(data: []const u8, finish: bool, seed: u32) u32 {
    var crc: u32 = seed;
    for (data) |b| {
        crc = (crc >> 8) ^ crc32_table[(crc & 0xFF) ^ b];
    }
    if (finish) {
        crc ^= 0xFFFFFFFF;
    }
    return crc;
}

// Expected values in the hashMurmur, hashFNV, primaryHash and secondaryHash
// tests come from upstream libtkrzw.a (HashMurmur, HashFNV, PrimaryHash,
// SecondaryHash); oracle program:
// /var/db/hermes/cache/scratch/tq-small/oracle.cc. These hashes place
// records in HashDBM buckets and ShardDBM shards, so they are file format.

/// "abcdefghijklmnopq": prefixes of length 0..17 run every MurmurHash2 tail
/// length (0..7) with zero, one and two 8-byte blocks in front.
const hash_alpha = "abcdefghijklmnopq";

test "hashMurmur matches upstream HashMurmur" {
    try std.testing.expectEqual(@as(u64, 0x1e68d17c457bf117), hashMurmur("hello", 0));
    try std.testing.expectEqual(@as(u64, 0x55b11e5415198c8d), hashMurmur("", 19780211));
    try std.testing.expectEqual(@as(u64, 0x2f4a8724618f4c63), hashMurmur("test", 0));
    try std.testing.expectEqual(@as(u64, 0x16777dd5c8886774), hashMurmur("test", 1));
    // Upstream HashMurmur(hash_alpha[0..n], 0) for n = 0..17.
    const expected = [_]u64{
        0x0000000000000000, 0x071717d2d36b6b11, 0x62be85b2fe53d1f8, 0x9cc9c33498a95efb,
        0xec1044c45cc5097a, 0x1182974836d6dbb7, 0xb78e3425fc996779, 0x241aa52b0a62005d,
        0xd8af1439131683cf, 0x4d8d312b7bbade2b, 0x69b1f8a6f7101032, 0xae63a0029c9fda09,
        0xdb344e16fb40b59b, 0x3f64ad962a8fb8c2, 0xed12b3ba6d1b8fb9, 0xf73c30aa9d446f50,
        0x03387d9d7cfe4ff8, 0x00c4fd7c24f4c164,
    };
    for (expected, 0..) |want, n| {
        try std.testing.expectEqual(want, hashMurmur(hash_alpha[0..n], 0));
    }
}

test "hashFNV matches upstream HashFNV" {
    try std.testing.expectEqual(@as(u64, 0x822a6b2163b0fe1b), hashFNV("hello"));
    // Upstream HashFNV(hash_alpha[0..n]) for n = 0..3 and 17.
    try std.testing.expectEqual(@as(u64, 0xcbf29ce484222325), hashFNV(""));
    try std.testing.expectEqual(@as(u64, 0x38ddff03a3a766ac), hashFNV(hash_alpha[0..1]));
    try std.testing.expectEqual(@as(u64, 0xc8e75a1326d7367a), hashFNV(hash_alpha[0..2]));
    try std.testing.expectEqual(@as(u64, 0x18815c99447a7543), hashFNV(hash_alpha[0..3]));
    try std.testing.expectEqual(@as(u64, 0x4199b7e124444eec), hashFNV(hash_alpha));
}

test "primaryHash matches upstream PrimaryHash on both sides of the fold limit" {
    try std.testing.expectEqual(@as(u64, 83), primaryHash("somekey", 1000));
    // 0xFFFFFFFF buckets is the largest count that still folds.
    try std.testing.expectEqual(@as(u64, 2862885121), primaryHash("anotherkey", 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u64, 687773028), primaryHash("anotherkey", 0x1_0000_0001));
}

test "secondaryHash matches upstream SecondaryHash on both sides of the fold limit" {
    try std.testing.expectEqual(@as(u64, 949), secondaryHash("somekey", 1000));
    try std.testing.expectEqual(@as(u64, 740690027), secondaryHash("shardkey", 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u64, 4274326374), secondaryHash("largeshardkey", 0x1_0000_0001));
    // One shard: everything goes to shard 0.
    try std.testing.expectEqual(@as(u64, 0), secondaryHash("somekey", 1));
}

test "getHashBucketSize small values" {
    // Upstream GetHashBucketSize gives 1, 1, 50, 100 (oracle.cc).
    try std.testing.expectEqual(@as(i64, 1), getHashBucketSize(0));
    try std.testing.expectEqual(@as(i64, 1), getHashBucketSize(1));
    try std.testing.expectEqual(@as(i64, 50), getHashBucketSize(50));
    try std.testing.expectEqual(@as(i64, 100), getHashBucketSize(100));
}

test "getHashBucketSize returns next prime above 100" {
    // Upstream GetHashBucketSize gives 101, 103 and 1009 (oracle.cc).
    // 101 is prime, so min_size=101 should return 101.
    try std.testing.expectEqual(@as(i64, 101), getHashBucketSize(101));
    // 102 is not prime; next prime is 103.
    try std.testing.expectEqual(@as(i64, 103), getHashBucketSize(102));
    try std.testing.expectEqual(@as(i64, 1009), getHashBucketSize(1000));
}

test "isPrimeNumber correctness" {
    try std.testing.expect(!isPrimeNumber(0));
    try std.testing.expect(!isPrimeNumber(1));
    try std.testing.expect(isPrimeNumber(2));
    try std.testing.expect(isPrimeNumber(3));
    try std.testing.expect(!isPrimeNumber(4));
    try std.testing.expect(isPrimeNumber(101));
    try std.testing.expect(!isPrimeNumber(100));
}

// Verified against smhasher MurmurHash3_x64_128 (Austin Appleby).
test "hashMurmur3_128: reference vector empty seed=0" {
    const r = hashMurmur3_128("", 0);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), r.h1);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), r.h2);
}

test "hashMurmur3_128: reference vector hello seed=0" {
    // 5-byte input exercises the pure-tail (no full block) path.
    const r = hashMurmur3_128("hello", 0);
    try std.testing.expectEqual(@as(u64, 0xcbd8a7b341bd9b02), r.h1);
    try std.testing.expectEqual(@as(u64, 0x5b1e906a48ae1d19), r.h2);
}

test "hashMurmur3_128: reference vector 15 bytes seed=0" {
    // Maximum-length tail (15 bytes, all k2+k1 tail branches active).
    const r = hashMurmur3_128("aaaaaaaaaaaaaaa", 0);
    try std.testing.expectEqual(@as(u64, 0x7d07a8dbfd2e7fbc), r.h1);
    try std.testing.expectEqual(@as(u64, 0x8fa8044aa85ff959), r.h2);
}

test "hashMurmur3_128: reference vector 16 bytes seed=0" {
    // Exactly one 16-byte block, no tail bytes.
    const r = hashMurmur3_128("aaaaaaaaaaaaaaaa", 0);
    try std.testing.expectEqual(@as(u64, 0xf2c1180d62aaa6ce), r.h1);
    try std.testing.expectEqual(@as(u64, 0x6af6f3032bb23942), r.h2);
}

test "hashMurmur3_128: reference vector 32 bytes seed=0" {
    // Two full 16-byte blocks, no tail bytes.
    const r = hashMurmur3_128("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 0);
    try std.testing.expectEqual(@as(u64, 0xe5f99e2780696aed), r.h1);
    try std.testing.expectEqual(@as(u64, 0x77ced13066ddfb5b), r.h2);
}

test "hashMurmur3_128: non-uniform inputs pin byte order in the block loop" {
    // The all-'a' vectors above read the same bytes in any order. These do
    // not. Values from the mmh3 package (Appleby's smhasher C code); script:
    // /var/db/hermes/cache/scratch/tq-small/mmh3_ref.py. The first is the
    // published MurmurHash3_x64_128 vector for this sentence.
    const Case = struct { data: []const u8, seed: u64, h1: u64, h2: u64 };
    const bytes32: [32]u8 = std.simd.iota(u8, 32);
    const cases = [_]Case{
        // 43 bytes: two blocks and an 11-byte tail.
        .{ .data = "The quick brown fox jumps over the lazy dog", .seed = 0, .h1 = 0xe34bbc7bbc071b6c, .h2 = 0x7a433ca9c49a9347 },
        // 0x00..0x1f: two blocks, no tail.
        .{ .data = &bytes32, .seed = 0, .h1 = 0xc66d9022b62f500f, .h2 = 0x1c050a6e34c31151 },
        // 17 bytes: one block and a 1-byte tail.
        .{ .data = "abcdefghijklmnopq", .seed = 0, .h1 = 0x7564747f88bda657, .h2 = 0xecda499da1110de4 },
        // Non-zero seed.
        .{ .data = "deterministic", .seed = 42, .h1 = 0x8af6aa9f56dda5af, .h2 = 0xf59dd6af838852d1 },
    };
    for (cases) |c| {
        const r = hashMurmur3_128(c.data, c.seed);
        try std.testing.expectEqual(c.h1, r.h1);
        try std.testing.expectEqual(c.h2, r.h2);
    }
}

test "hashMurmur3_128: all tail lengths 1..15 produce distinct hashes" {
    var results: [15]Hash128 = undefined;
    for (1..16) |len| {
        var buf: [15]u8 = undefined;
        @memset(buf[0..len], 'a');
        const r = hashMurmur3_128(buf[0..len], 0);
        // Each result must be deterministic.
        const r2 = hashMurmur3_128(buf[0..len], 0);
        try std.testing.expectEqual(r.h1, r2.h1);
        try std.testing.expectEqual(r.h2, r2.h2);
        results[len - 1] = r;
    }
    // All 15 results must be pairwise distinct.
    for (0..15) |i| {
        for (i + 1..15) |j| {
            try std.testing.expect(
                results[i].h1 != results[j].h1 or results[i].h2 != results[j].h2,
            );
        }
    }
}

test "hashMurmur3_128: byte order sensitivity" {
    // Guards against accidental native-endian reads instead of little-endian.
    const a = hashMurmur3_128(&[_]u8{ 0x01, 0x02 }, 0);
    const b = hashMurmur3_128(&[_]u8{ 0x02, 0x01 }, 0);
    try std.testing.expect(a.h1 != b.h1);
}

test "hashMurmur3_128: seed sensitivity" {
    const r0 = hashMurmur3_128("test", 0);
    const r1 = hashMurmur3_128("test", 1);
    try std.testing.expect(r0.h1 != r1.h1);
}

test "hashMurmur3_128: tail boundary length 8 vs 9" {
    // Exercises the if (remaining > 8) guard that mixes k2.
    // remaining==8: k2 must NOT be mixed; remaining==9: k2 MUST be mixed.
    // Vectors verified against the C reference (MurmurHash3.cpp, seed=0).
    const r8 = hashMurmur3_128("abcdefgh", 0);
    const r9 = hashMurmur3_128("abcdefghi", 0);
    try std.testing.expectEqual(@as(u64, 0xcc8a0ab037ef8c02), r8.h1);
    try std.testing.expectEqual(@as(u64, 0x48890d60eb6940a1), r8.h2);
    try std.testing.expectEqual(@as(u64, 0x0547c0cff13c7964), r9.h1);
    try std.testing.expectEqual(@as(u64, 0x79b53df5b741e033), r9.h2);
    // Also confirm the two must differ (guards against collapsed k2-mix logic).
    try std.testing.expect(r8.h1 != r9.h1 or r8.h2 != r9.h2);
    // Determinism at the boundary.
    try std.testing.expectEqual(r8.h1, hashMurmur3_128("abcdefgh", 0).h1);
    try std.testing.expectEqual(r9.h1, hashMurmur3_128("abcdefghi", 0).h1);
}

test "hashMurmur3_128: avalanche" {
    const key: []const u8 = &[_]u8{ 'h', 'e', 'l', 'l', 'o' };
    const modified: []const u8 = &[_]u8{ 'h' ^ 1, 'e', 'l', 'l', 'o' };
    const ra = hashMurmur3_128(key, 0);
    const rb = hashMurmur3_128(modified, 0);
    const diff_bits: usize =
        @as(usize, @popCount(ra.h1 ^ rb.h1)) +
        @as(usize, @popCount(ra.h2 ^ rb.h2));
    // Require >=48/128 bits to differ (37.5%) — generous but catches a
    // severely broken or missing finalization step.
    try std.testing.expect(diff_bits >= 48);
}
