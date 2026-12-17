# Changelog

## v0.1.2

### Highlights
- **Full upstream C++ `tkrzw 1.0.34` parity across all six DBM backends, `PolyDBM`, `ShardDBM`, `MemIndex`, `File`, and utilities (PR #39, closes #2–#12 and #14–#37).**
- **24/24 upstream `tkrzw 1.0.34` golden fixtures passing** (`0` parked, `0` known divergences) plus **16/16 official reverse compatibility checks** (`iterate`, `tkrzw_dbm_util inspect --validate`, `Rebuild`, `RestoreDatabase`).
- **GitHub Actions CI** on Ubuntu and macOS (`zig build` + `zig build test --summary all` with step timeout and Linux libc linkage fix in `build.zig`).

### Fixes
- **TreeDBM & BabyDBM**: Thread-safe reorganisation queues, leaf-locked iterators, full inner-page merging with OOM safety (`FailingAllocator`-verified), `TreeDBM.inspect` / `loadMetadata` parity (unconditional bounds-checked load, 10-byte `mini_opaque` NUL preservation, 1-based `tree_level`), explicit `num_buckets` handling and `rebuildAdvanced` forwarding, `processEach` `UpdateLogger`, `ReorgQueue` ascending merge order, killed-writer durability test, and `BabyDBM` cursor lower-bound / past-end parity.
- **HashDBM**: CRC-8/16/32 (`src/hash_util.zig`) and raw-DEFLATE Zlib compression (256 MiB cap), appending-mode writes & `OP_REMOVE` tombstones, O(records) deduplicating `rebuildImpl` with prime bucket rounding and O(1)-memory chunked zeroing, strict `validateRecords` with Floyd cycle detection and header/record bounds checks, read-only unclosed handling (`healthy=false, auto_restored=false`), and writable auto-restore.
- **SkipDBM**: Fixed `Cursor.process` lock lifetime, `SkipRecord.search` error propagation and duplicate-key first-value lookup (matching upstream's 16 cold reads on 2000 records), `finishStorageImpl` merge/reducer/`insert_in_order` semantics, single-prepare `rebuildFileDirectImpl` with rollback, and `setUpdateLogger`/`getUpdateLogger`.
- **CacheDBM**: Upstream O(1) `getMemoryUsage` formula and post-insert `cap_mem_size` eviction, cross-slot OOM-atomic `rebuild`, cursor locking and `jump`/`get`/cancellation fixes, and unopened `rebuild`/`synchronize`.
- **ShardDBM, File, MemIndex, Utilities**: Oldest timestamp across shards, explicit/auto-detected `num_shards`, `getNumberOfShards` `error.NotFound`, `processEach` `processEmpty` forwarding, `File` excessive-read (`INFEASIBLE_ERROR`) and `no_wait` (`SYSTEM_ERROR`) status codes, 4-byte f32 / <4-byte NaN in `floatBigEndianKeyComparator`, `strToInt` control-byte trimming, and `MemIndex.getValues` pair reading.

## v0.1.1

### Fixes
- **HashDBM in-place update & multi-byte padding accounting (`fe528af`)**: Fixed `updateRecordValueInPlace` to rewrite the magic checksum, `value_size`, `padding_size`, payload, and `PADDING_TOP_MAGIC` (`0xDD`) inside the exact `whole_size`, and fixed multi-byte `padding_size` (`>= 128`) accounting (`extra_padding_size = ps_bytes - 1`) across `readRecordHeader`, `appendRecord`, `updateRecordValueInPlace`, and sequential scans.
- **HashDBM `voidRecord` checksum & `0xDD` scanner collision (`12549ec`)**: Fixed `voidRecord` to preserve the valid 6-bit magic checksum (`>= 3`) instead of writing bare `0xC0`, removed the colliding `magic == 0xDD` skip branch in sequential scanners (which collided with valid VOID records whose checksum is 29), widened `computeMagicChecksum` accumulator to `u64`, and added varint 10-byte / overflow bounds checks.
- **Legacy `v0.1.0-zig0.17.1` file repair path**: Files written by `v0.1.0-zig0.17.1` (commit `8db376c`) or `fe528af` that performed deletes or out-of-place grows contain bare `0xC0` VOID magic bytes, which fail official `tkrzw` `Rebuild`, `ValidateRecords`, and `RestoreDatabase`. `HashDBM.rebuild()` and the sequential import/restore scanners (`importFromFileForward*`, `importFromFileBackward*`) now accept legacy bare `0xC0` VOID records and rewrite a fully compliant file; `readRecordHeader` and `validateRecords` remain strict (`(magic & 0x3F) >= 3`).
- **Reverse golden cross-implementation checks**: Extended `src/golden_reverse_writer.zig` and `tests/golden/verify_reverse.py` to test HashDBM deletes (including `0xDD` checksum-29 voids), in-place shrinks, and grow-relocates across `align_pow` 3, 4, and 10 against official `tkrzw` (`tkrzw_dbm_util inspect --validate`, `Rebuild()`, and `RestoreDatabase()`).

## v0.1.0-zig0.17.1
- Initial Zig 0.17.1 port of Tkrzw DBM formats.
