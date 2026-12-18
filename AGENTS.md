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

### Test files

All of these are wired into `zig build test`:

- **src/dbm_test_common.zig** — Generic comptime contract suite run against every backend, PolyDBM and ShardDBM (a port of upstream `tkrzw_dbm_test_common.h`, including `IteratorBoundTest`)
- **src/dbm_stress_test.zig** — Multi-threaded stress suite: 4 threads per backend, blocking and 1 ms lock-timeout modes. It is compiled into three test binaries, split by test-name filters in `build.zig`, so it runs in parallel with the rest; every test name must match exactly one shard
- **src/golden_compat_test.zig** — File-format golden: reads the upstream-written fixtures in `tests/golden/` (`generate_golden.py`)
- **src/golden_ops_test.zig** — Behavioural golden: replays `tests/golden/ops/spec.txt` through PolyDBM on all six backends and compares every step's status and result with `expected.txt`, which was recorded from upstream tkrzw 1.0.34 (see `tests/golden/ops/README.md`)
- **src/file_lock_test.zig** + **tests/lock_holder.zig** — Cross-process `no_wait` file-lock tests (helper executable built by `build.zig`)
- **src/kill_writer_test.zig** + **tests/kill_writer.zig** — Crash-after-synchronize recovery test (helper executable)
- **src/knn_test.zig** — KNN oracle harness (see above)

### Testing

- Unit tests are embedded in source files with `test` blocks
- Run all tests with `zig build test --summary all --test-timeout 30s`. Always pass
  `--test-timeout`, with a tight value: the tests do not time out on their own, so
  a deadlock in a lock change would hang the run until something else killed it.
  The limit is per test, not per run. The full suite (about 527 tests, stress tests
  included) takes about 20 s, and the slowest single test about 2-3 s, so 30s
  leaves a wide margin and still ends a hang quickly.
- `zig build test-stress --summary all --test-timeout 30s` runs only the
  multi-threaded stress shards. `zig build test` already includes them.
- `zig build test` caches passing results, and an edited input file does not always
  invalidate them. To force a real re-run, change a source file (for example,
  append a throwaway comment to `src/root.zig` and revert it afterwards). A run
  that finishes in about a second did not run the tests.
- Prefer deterministic tests: prove locking and ordering with test-only hooks
  (`?*const fn` variables that are `null` outside tests, for example
  `write_lock_hook`, `append_reserved_hook`, `cross_shard_policy_hook`) rather than
  sleeps, wall-clock bounds or thread interleaving. Thread-based tests belong in
  `src/dbm_stress_test.zig`, and their assertions must hold for any interleaving.
- Behaviour must match upstream tkrzw. When you change a status code or a
  semantic, check the C++ source (github.com/estraier/tkrzw), and extend
  `tests/golden/ops/spec.txt` and re-record `expected.txt` with
  `/usr/bin/python3 tests/golden/ops/record_ops.py` (needs the tkrzw Python
  binding; Homebrew Python lacks it). A step that differs from upstream must
  either be fixed or be listed in `tests/golden/ops/known_divergences.txt`; the
  test also fails when a listed step starts matching, so keep the list current.
- Reverse golden (port writes, official tkrzw reads), run manually because it
  needs the tkrzw binding:
  `zig build-exe src/golden_reverse_writer.zig -lc -femit-bin=/tmp/grw && /tmp/grw /tmp/revgolden && /usr/bin/python3 tests/golden/verify_reverse.py /tmp/revgolden`
  (expects 16 PASS lines). Run it after any change to on-disk writers.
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
- Cursor semantics follow upstream: `first`/`last`/`jump*` on an empty database or past the end return SUCCESS with the cursor unpositioned, and the next `get`/`process` returns NOT_FOUND_ERROR; `step` maps NOT_FOUND from its internal `next` to SUCCESS. Hash-family `jump` to a missing key returns NOT_FOUND, as upstream. `clear`/`rebuild`/`close` in HashDBM and TreeDBM cancel (unposition) live cursors rather than orphaning them, as upstream; only `deinit` orphans (other backends: check before relying on it).
- Zig-style iterators (`iterate`/`iterateFrom`/`Iterator.next`) map cursor statuses through the shared `dbm.iteratorStep` / `dbm.IteratorError`: NOT_FOUND ends iteration, and every other non-SUCCESS status is an error, never a silent early end. `PolyDBM.count`, `ShardDBM.count` and `tkrzw_count` return -1 when the count cannot be determined (upstream `CountSimple`)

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
zig build test --summary all --test-timeout 30s   # Run all tests, stress included (always with a timeout)
zig build test-stress --summary all --test-timeout 30s   # Only the multi-threaded stress tests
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
