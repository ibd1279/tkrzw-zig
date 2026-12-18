# Behavioural golden: operation scenarios recorded against upstream tkrzw

This directory checks that the port **behaves** like the official tkrzw library,
one operation at a time: the status code of every call and the data it
returns. The file-format goldens in `tests/golden/` are a separate suite.

| File | Role |
|------|------|
| `spec.txt` | Operation scenarios. Format documented at the top of the file. |
| `record_ops.py` | Runs every scenario on all six backends with the official Python binding and writes `expected.txt`. |
| `expected.txt` | Upstream results, one line per step: `<ext> <scenario> <idx> <op> -> <STATUS> [result]`. Generated; do not edit. |
| `known_divergences.txt` | Allowlist of steps where the port currently differs, one `<ext> <scenario> <idx>  # <tag>: ...` per line. |
| `../../../src/golden_ops_test.zig` | Replays `spec.txt` through `PolyDBM` (part of `zig build test`) and compares with `expected.txt`. |

CI does not need tkrzw installed. Only regenerating `expected.txt` needs it.

## Regenerating expected.txt

After you edit `spec.txt`, re-record the upstream results with the system
Python that has the binding (tkrzw 1.0.34). Do not use the Homebrew Python:

    /usr/bin/python3 tests/golden/ops/record_ops.py

It prints `OK: <scenarios> scenarios x 6 backends, <steps> steps`. Commit
`spec.txt` and `expected.txt` together.

The recorder and `golden_ops_test.zig` must render results the same way. If you
add an op, add it to both files:

- `get` and `remove_get` print `hex:<value>`.
- `pop_first`, `cur_get` and `cur_step` print `hex:<key> hex:<value>`.
- `increment` prints the new value in decimal.
- `count` prints `SUCCESS <n>`.
- A step prints its result only when its status is SUCCESS.

Both sides use the same tuning: `num_buckets=31` for `.tkh` and `.tkmt`, and
the defaults for the other backends.

Two choices in the replay:

- The port has no `RemoveAndGet`, so `remove_get` replays as `get` then
  `remove`. That is equivalent while the replay is single-threaded.
- If `close_reopen` fails, every later step of that scenario is recorded as
  `ABORTED`. This happens upstream with an in-memory DBM whose file holds an
  empty value: reopening it fails with `BROKEN_DATA_ERROR "odd number of
  records"`. The scenario `empty_value_sync` pins this upstream behaviour, and
  the port matches it.

## Working with the allowlist

The test fails in three cases:

1. A step that is not in `known_divergences.txt` differs from upstream. Either
   you introduced a regression, or you found a new divergence. Fix the port,
   or add the step with a tag and a reason.
2. A step in `known_divergences.txt` now matches upstream. Your fix worked, so
   delete that line. This keeps the allowlist shrinking.
3. A step in `known_divergences.txt` does not exist in the spec. The line is
   stale; delete it.

On failure the test prints one `golden ops DIFF <ext> <scenario> <idx>:
upstream ..., port ...` line or one `golden ops FIXED ...` line per step. To
see only this suite:

    zig test -lc --dep tkrzw_zig -Mroot=src/golden_ops_test.zig -Mtkrzw_zig=src/root.zig

## Current divergence tags

- **TREE-10** (fixed): empty-DB / past-end `first`/`last`/`jump*` now return
  `SUCCESS` unpositioned on every backend, as upstream; its 50 allowlist
  entries were removed when the fix landed (and 27 SkipDBM BROKEN_DATA entries
  that shared the same root cause).
- **NEW-HASH-CURSOR-INVALIDATED**: In HashDBM, `clear()` and `rebuild()` orphan
  every live cursor (`iter.dbm = null` in `clearImplWithPolicy`, and the same
  in rebuild). After that, every verb on the cursor, including `first`,
  returns `PRECONDITION_ERROR`. Upstream keeps the cursor usable: after a
  clear or rebuild, `First`/`Get` work on the new content.
- **NEW-SKIP-CURSOR-BROKEN-DATA**: In SkipDBM, `next` on a cursor that is
  unpositioned or at the end returns `BROKEN_DATA_ERROR`; upstream returns
  `NOT_FOUND_ERROR` (`empty_cursor` 3, `cursor_remove_then_moves` 8,
  `cursor_ops_past_end` 2).
