# ADR: Try and Timed Locking Policy (`#13`, `#43`)

## Context

All locking operations across `tkrzw-zig` previously blocked indefinitely (`std.Io.RwLock.lockUncancelable` / `lockSharedUncancelable`, `SpinSharedMutex.lock` / `lockShared`, and `HashMutex.lockOne` / `lockMulti` / `lockAll`). Upstream C++ `tkrzw` exposes no try/timed lock variants; this ADR defines the non-breaking Zig and C API extension requested in `#13`.

## Decisions

### 1. `LockPolicy` representation (`src/thread_util.zig`)

```zig
pub const LockError = error{
    WouldBlock,
    TimedOut,
};

pub const LockPolicy = union(enum) {
    blocking,
    try_once,
    /// Monotonic clock deadline in nanoseconds (`std.Io.Clock.awake`).
    deadline_ns: i96,

    /// Build a `LockPolicy` from a relative timeout in nanoseconds:
    ///   timeout_ns < 0  -> .blocking
    ///   timeout_ns == 0 -> .try_once
    ///   timeout_ns > 0  -> .deadline_ns (now +| timeout_ns, saturating)
    pub fn fromTimeoutNs(io: std.Io, timeout_ns: i64) LockPolicy { ... }
};
```

Computing a single monotonic deadline once at API entry bounds total wait across multi-lock chains (e.g., `TreeDBM` DB -> leaf locks, `HashDBM`/`TinyDBM` DB -> bucket locks, `ShardDBM` cross-shard `clear`/`synchronize`/`rebuild`) without multiplying the timeout by lock or shard count.

### 2. Timed `RwLock` and `HashMutex` strategy

- **`std.Io.RwLock`**: Preserve zero overhead on `.blocking` by calling `lockUncancelable` / `lockSharedUncancelable` directly inside `acquireRwLock(lock, io, policy)` and `acquireRwLockShared(lock, io, policy)`. For `.try_once`, call `tryLock` / `tryLockShared` once and return `LockError.WouldBlock` on contention. For `.deadline_ns`, loop `tryLock` / `tryLockShared` with bounded exponential backoff (`50 us` up to `2 ms` via `io.sleep`) until `Clock.awake.now(io).nanoseconds >= deadline_ns`, returning `LockError.TimedOut`.
- **`SpinSharedMutex` & `HashMutex`**: Implement `lockWithPolicy` / `lockSharedWithPolicy` on `SpinSharedMutex`, and `*WithPolicy` on `HashMutex` (`lockOne`, `lockOneShared`, `lockOneByIndex`, `lockOneSharedByIndex`, `lockAll`, `lockAllShared`, `lockMulti`, `lockMultiShared`). Existing blocking methods delegate directly to `*WithPolicy(.blocking)` so there is strictly one code path.
- **Multi-slot rollback**: If `lockAllWithPolicy` or `lockMultiWithPolicy` fails on slot `k`, every previously acquired slot (including the slot-0 guard in `lockMultiWithPolicy`) is unlocked in reverse order and any temporary allocation is freed before returning `LockError`.
- **`TreeDBM` private storage**: `TreeDBM`'s embedded `HashDBM` is privately owned and never contended externally; `TreeDBM.setLockTimeoutNs` applies to `TreeDBMImpl.mutex` and leaf locks while keeping the embedded `HashDBM` blocking so internal page loads/flushes during reorganization or close never abort mid-mutation.

### 3. Status code on contention / timeout

- Both `LockError.WouldBlock` and `LockError.TimedOut` map to `Status.Code.INFEASIBLE_ERROR` (`9`, with messages `"lock busy"` / `"lock timeout"`), and `PolyError.Infeasible` in error-union wrappers (`PolyDBM`, `ShardDBM`, `dbm_vector`).
- This preserves 100% enum compatibility with upstream C++ `tkrzw::Status::Code` and the C ABI `TkrzwStatusCode`.

### 4. Public API surface (single code path, no method explosion)

- Each concrete DBM (`TinyDBM`, `BabyDBM`, `CacheDBM`, `HashDBM`, `TreeDBM`, `SkipDBM`), `BloomFilter`, and `ShardDBM` stores an atomic `lock_timeout_ns: std.atomic.Value(i64)` initialized to `-1` (blocking). `PolyDBM` and `MemIndex` forward directly to their underlying DBM's atomic timeout.
- Public handle methods:
  - `setLockTimeoutNs(timeout_ns: i64) void` (`< 0`: blocking, `0`: try once, `> 0`: relative timeout in nanoseconds)
  - `getLockTimeoutNs() i64`
- C ABI (`src/c_api.zig`, `include/tkrzw.h`):
  - `tkrzw_set_lock_timeout_ns(TkrzwDBM *db, int64_t timeout_ns)`
  - `tkrzw_get_lock_timeout_ns(const TkrzwDBM *db)`
  - Note: `tkrzw_close` unconditionally destroys the C handle and therefore resets to blocking close before freeing `db`, preventing callers from retrying on a freed handle.
- `BloomFilter`: fallible methods (`add`, `serialize`) honor `lock_timeout_ns`; non-error-returning read accessors (`mightContain`, `count`, `layerCount`, `estimatedFalsePositiveRate`, `serializedSize`) remain blocking for API compatibility, with `mightContainWithPolicy(io, key, policy)` provided for policy-aware lookups.
- `MemIndex`: fallible methods (`add`, `remove`, `check`, `getValues`, `makeCursor`, `Cursor.jump`, `Cursor.get`) propagate `LockError` (`WouldBlock` / `TimedOut`); void methods (`clear`, `Cursor.first`/`last`/`next`/`previous`) preserve their existing `void` signatures.

### 5. Atomicity & partial-work guarantees

- **Single-key ops** (`get`, `set`, `remove`, `append`, `compareExchange`, `increment`, `process`): Strictly atomic — timeout during lock acquisition leaves the database unmodified and healthy.
- **`processMulti`**: On `HashDBM`, `TinyDBM`, `BabyDBM`, `CacheDBM`, and `SkipDBM`, all target bucket/leaf/slot locks are acquired before mutating records and timeout rolls back all held locks with zero side effects. On `TreeDBM`, `processMulti` executes per-key `processImpl` sequentially (earlier key mutations remain committed if a later key times out).
- **Maintenance ops** (`clear`, `rebuild`, `synchronize`, `close`): Lock acquisition occurs strictly before on-disk or structural mutation; timeout leaves `healthy` unchanged and on-disk files untouched.
- **Multi-step / cross-shard ops** (`compareExchangeMulti`, `processEach`, `ShardDBM` cross-shard `clear`/`synchronize`/`rebuild`):
  - `compareExchangeMulti` checks all expected conditions first (propagating lock errors rather than misclassifying them as absent/mismatch), then applies desired mutations sequentially; a timeout on a later desired write does not roll back earlier desired writes.
  - `processEach` keeps upstream's lock granularity (`CacheDBM` one slot at a time, `BabyDBM`/`TreeDBM` one leaf at a time) rather than locking the whole database up front, so blocking-mode concurrency matches C++. With a try/timed policy, a slot/leaf lock that cannot be acquired mid-scan stops the scan with `INFEASIBLE_ERROR`: records already visited stay processed (writes committed), and the closing `processEmpty` sentinel is invoked only when the scan completes. Callers that need all-or-nothing behaviour should use the blocking policy for `processEach`.
  - `ShardDBM` `clear`/`synchronize`/`rebuild` pass one shared monotonic `LockPolicy` by value across all shards (without mutating per-shard timeout atomics); if a later shard times out, earlier shards are not rolled back.
