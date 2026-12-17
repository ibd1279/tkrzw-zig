# tkrzw-zig Project Guidelines

## Project Overview

This is a pure-Zig port of the tkrzw key-value database library, providing **six database implementations** plus a **unified wrapper**:

### In-Memory Databases
- **TinyDBM**: Hash-table based with optional persistence
- **BabyDBM**: B+ tree based with ordered iteration
- **CacheDBM**: Hash-table based with LRU eviction

### File-Backed Databases
- **HashDBM**: Hash-table based with crash-safe updates
- **TreeDBM**: B+ tree based with ordered iteration
- **SkipDBM**: Skip list based with ordered iteration

### Unified Wrapper
- **PolyDBM**: Type-erased wrapper with automatic backend selection from file extension

### Sharding Wrapper
- **ShardDBM**: Horizontal sharding across multiple PolyDBM instances

The port focuses on functional correctness and maintaining the original API surface while leveraging Zig's memory safety guarantees.

## Development Guidelines

### Code Organization

- **src/root.zig** — Main library entry point and public API
- **src/dbm.zig** — Common DBM interface and types
- **src/dbm_poly.zig** — PolyDBM type-erased wrapper
- **src/dbm_shard.zig** — ShardDBM sharding wrapper
- **src/dbm_tiny.zig** — TinyDBM implementation
- **src/dbm_baby.zig** — BabyDBM implementation
- **src/dbm_cache.zig** — CacheDBM implementation
- **src/dbm_hash.zig** — HashDBM implementation
- **src/dbm_tree.zig** — TreeDBM implementation
- **src/dbm_skip.zig** — SkipDBM implementation
- **src/lib_common.zig** — Status types and result codes
- **src/file.zig** — File I/O abstraction and implementations
- **src/\*_util.zig** — Utility modules (hash, string, time, thread, varint, vector)
- **src/dbm_vector.zig** — Exact brute-force KNN search (`searchSimilar`) and byte-exact lookup (`findByVector`, `findByVectorBytes`) over `PolyDBM`
- **src/knn_test.zig** / **src/knn_test_util.zig** — Oracle-based KNN test harness across all six backends (wired into `zig build test`; `knn_test_util.zig` is test-only and not imported by `src/root.zig`)
- **src/c_api.zig** — C ABI wrapper exposing PolyDBM to C callers; all `export fn tkrzw_*` symbols live here; uses `std.heap.c_allocator` for all malloc-backed outputs so callers can call plain `free()`
- **src/c_api_test.zig** — In-process Zig tests for the C API surface (wired into `zig build test`)
- **include/tkrzw.h** — Authoritative C header with all type definitions, opaque handles, enums, and function declarations for the C API

### Testing

- Unit tests are embedded in source files with `test` blocks
- Run all tests with `zig build test --summary all --test-timeout 30s`. Always pass
  `--test-timeout`, with a tight value: the tests do not time out on their own, so
  a deadlock in a lock change would hang the run until something else killed it.
  The limit is per test, not per run. The slowest test takes about 10 s in a cold
  debug build of the whole suite and the whole suite about 50 s, so 30s leaves
  about three times the slowest test's budget and still ends a hang quickly.
- Run demo with `zig build run`
- Integration tests validate all DBM implementations against common scenarios
- Use `std.testing.tmpDir()` for tests that create files

### Memory Management

- Use arena allocators for request-scoped work (standard pattern for void-returning operations)
- All allocations must be explicitly freed or tied to allocator lifetimes
- File-backed databases must properly deinit resources
- Use defer for cleanup guaranteed to run

### API Design

- Maintain compatibility with original tkrzw API surface
- Return Status with Code enums for core DBM operations (matching C++ tkrzw); allocating or owned-result high-level APIs (e.g., `PolyDBM.open`/`get`/`iterate`, `ShardDBM.get`, `BloomFilter`, `dbm_vector`) return Zig error unions
- Support optional UpdateLogger for write-ahead logging
- Allow custom File implementations for pluggable backends
- Optional parameters use null for "not provided"
- PolyDBM provides type erasure via tagged union (not vtables)

### Performance Considerations

- Hash tables use configurable bucket counts for TinyDBM/HashDBM
- B+ tree maintains balance for BabyDBM/TreeDBM
- Skip list maintains skip levels for SkipDBM
- LRU eviction for CacheDBM
- Mutex protection is standard; read-write locks optional
- Avoid allocations in hot paths where possible
- Benchmark critical paths (get/set operations)

### Threading Safety

- All DBMs use mutex protection for concurrent access
- **Lock timeout policy**: Every DBM, `PolyDBM`, `ShardDBM`, `BloomFilter`, `MemIndex`, and the C API (`tkrzw_set_lock_timeout_ns` / `tkrzw_get_lock_timeout_ns`) supports `setLockTimeoutNs(ns)` (`<0` blocking, `0` try once, `>0` monotonic deadline in ns), returning `Code.INFEASIBLE_ERROR` / `PolyError.Infeasible` on DBMs/wrappers and `LockError` (`WouldBlock` / `TimedOut`) on `BloomFilter`/`MemIndex` (see `docs/adr-lock-policy.md`).
- **Deadlock avoidance**: During import, do not re-acquire global mutex if already held
- Use `processImplForImport()` pattern when importing records during open
- Leaf-level locks are acquired after global lock, never before

### Documentation

- Include doc comments for public APIs
- Keep README.md current with API changes
- Code examples should compile and run successfully
- License headers maintain original attribution

## Build

```bash
zig build                 # Default build; also produces:
                          #   zig-out/lib/libtkrzw.a        (static library)
                          #   zig-out/lib/libtkrzw.dylib    (shared library, macOS)
                          #   zig-out/include/tkrzw.h       (installed C header)
zig build test --summary all --test-timeout 30s   # Run tests (always with a timeout)
zig build run             # Run demo
```

## Notes for Contributors

- When porting features from original tkrzw, check C++ implementation for edge cases
- Coordinate file format compatibility (snapshot and WAL formats)
- Test both in-memory and file-backed scenarios
- Maintain mutex safety without introducing deadlocks
- **Import deadlock pattern**: If holding `self.mutex` exclusively, use `processImplForImport()` instead of `processImpl()` to avoid recursive lock deadlock
- File extension mapping for PolyDBM: `.tkh`, `.tkt`, `.tks`, `.tkmt`, `.tkmb`, `.tkmc`
- **Vector storage convention**: vectors are packed IEEE-754 little-endian `float32` blobs with no header or padding (`dim = bytes.len / 4`); `SkipDBM` only scans synchronized records.
- **HashDBM legacy stride compatibility**: `resolveRecordWholeSize` in `src/dbm_hash.zig` supports official tkrzw / `fe528af` files plus legacy files written by commit `8db376c` only (multi-byte padding and varint-width-drop boundaries such as `128 -> 127`); keep it off the keyed `get` hot path.

### C API history / fixed bugs

- `PolyDBM.isOpen` and `PolyDBM.isWritable` require an `io: Io` argument (as of the current implementation). The C API wrappers in `src/c_api.zig` pass `g_io` accordingly.
- `CompareExpectedEntry` and `CompareDesiredEntry` are now named types exported from `src/root.zig` (via `src/dbm.zig`). Earlier anonymous-struct usage caused cross-module type-identity failures in `tkrzw_compare_exchange_multi`; switching to these named types fixed the issue.
