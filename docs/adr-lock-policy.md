# ADR: Try and Timed Locking Policy (`#13`, `#43`)

## Context

All locking operations across `tkrzw-zig` currently block indefinitely (`std.Io.RwLock.lockUncancelable` / `lockSharedUncancelable`, `SpinSharedMutex.lock` / `lockShared`, and `HashMutex.lockOne` / `lockMulti` / `lockAll`). Upstream C++ `tkrzw` exposes no try/timed lock variants; this ADR defines the non-breaking Zig and C API extension requested in `#13`.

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
    deadline_ns: i64,

    /// Convert a handle-level timeout into a concrete `LockPolicy`:
    ///   timeout_ns < 0  -> .blocking
    ///   timeout_ns == 0 -> .try_once
    ///   timeout_ns > 0  -> .deadline_ns (now + timeout_ns, saturating)
    pub fn fromTimeoutNs(io: std.Io, timeout_ns: i64) LockPolicy { ... }
};
```

Using a single monotonic deadline computed once at API entry bounds total wait across multi-level lock chains (`TreeDBM`: DB -> cache slot -> leaf -> inner `HashDBM`; `ShardDBM`: across `N` shards) rather than multiplying the timeout by the number of locks or shards.

### 2. Timed `RwLock` and `HashMutex` strategy

- **`std.Io.RwLock`**: Preserve zero overhead on `.blocking` by calling `lockUncancelable` / `lockSharedUncancelable` directly inside `acquireRwLock(lock, io, mode, policy)`. For `.try_once`, call `tryLock` / `tryLockShared` once and return `LockError.WouldBlock` on contention. For `.deadline_ns`, loop `tryLock` / `tryLockShared` with bounded exponential backoff (`50 us` up to `2 ms` via `io.sleep`) until `Clock.awake.now(io).nanoseconds >= deadline_ns`, returning `LockError.TimedOut`.
- **`SpinSharedMutex` & `HashMutex`**: Implement `lockWithPolicy` / `lockSharedWithPolicy` on `SpinSharedMutex`, and `*WithPolicy` on `HashMutex` (`lockOne`, `lockOneShared`, `lockOneByIndex`, `lockOneSharedByIndex`, `lockAll`, `lockAllShared`, `lockMulti`, `lockMultiShared`). Existing blocking methods delegate directly to `*WithPolicy(.blocking)` so there is strictly one code path.
- **Multi-slot rollback**: If `lockAllWithPolicy` or `lockMultiWithPolicy` fails on slot `k`, every previously acquired slot (including the slot-0 guard in `lockMultiWithPolicy`) is unlocked in reverse order and any temporary allocation is freed before returning `LockError`.

### 3. Status code on contention / timeout

- Both `LockError.WouldBlock` and `LockError.TimedOut` map to `Status.Code.INFEASIBLE_ERROR` (with messages `"lock busy"` / `"lock timeout"`).
- This preserves 100% enum compatibility with upstream C++ `tkrzw::Status::Code` and the C ABI `TkrzwStatusCode` without introducing new enum discriminants.

### 4. Public API surface (single code path, no method explosion)

- Each DBM backend (`TinyDBM`, `BabyDBM`, `CacheDBM`, `HashDBM`, `TreeDBM`, `SkipDBM`), `BloomFilter`, `MemIndex`, `PolyDBM`, and `ShardDBM` stores an atomic `lock_timeout_ns: std.atomic.Value(i64)` initialized to `-1` (blocking).
- Public handle methods:
  - `setLockTimeoutNs(timeout_ns: i64) void` (`< 0`: blocking, `0`: try once, `> 0`: relative timeout in nanoseconds)
  - `getLockTimeoutNs() i64`
- C ABI (`src/c_api.zig`, `include/tkrzw.h`):
  - `tkrzw_dbm_set_lock_timeout_ns(TkrzwDBM *db, int64_t timeout_ns)`
  - `tkrzw_dbm_get_lock_timeout_ns(const TkrzwDBM *db)`
- Every public operation computes `LockPolicy.fromTimeoutNs(io, timeout_ns)` once at entry and passes it through the single production locking path. Existing blocking callers pay only one relaxed atomic load and hit the `.blocking` fast path directly.

### 5. Atomicity & partial-work guarantees

- **Single-key ops** (`get`, `set`, `remove`, `append`, `compareExchange`, `increment`, `process`): Strictly atomic — timeout during lock acquisition leaves the database unmodified and healthy.
- **Multi-key single-DBM ops** (`processMulti`, `compareExchangeMulti`): All locks are acquired before mutating records; timeout rolls back all held locks with zero side effects.
- **Maintenance ops** (`clear`, `rebuild`, `synchronize`, `close`): Lock acquisition occurs strictly before on-disk or structural mutation; timeout leaves `healthy` unchanged and on-disk files untouched.
- **Cross-shard / scan ops** (`processEach`, `ShardDBM` multi-shard writes): A shared monotonic deadline is passed across iterations/shards; if a later shard or bucket times out after an earlier mutation already succeeded, prior mutations are **not** rolled back (documented explicitly).

## Rollout Sequence

1. `#44` — `LockPolicy`, `acquireRwLock`, `SpinSharedMutex` & `HashMutex` `*WithPolicy` + rollback tests (`src/thread_util.zig`).
2. `#45` — In-memory backends (`TinyDBM`, `BabyDBM`, `CacheDBM`, `BloomFilter`, `MemIndex`).
3. `#46` — File-backed backends (`HashDBM`, `TreeDBM`, `SkipDBM`).
4. `#47` — Wrappers & C ABI (`PolyDBM`, `ShardDBM`, `dbm_vector`, `src/c_api.zig`, `include/tkrzw.h`, docs).
