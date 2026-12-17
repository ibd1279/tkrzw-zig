#!/usr/bin/env python3
"""Generate golden databases with the OFFICIAL tkrzw library.

Every fixture is written by upstream tkrzw (through its Python bindings),
then read back with upstream tkrzw to produce `<fixture>.expect`: what the
port must find in that file, in upstream's own words. The Zig test
(src/golden_compat_test.zig) opens each fixture read-only through PolyDBM,
the production path, and compares it with the .expect file.

The fixtures cover the layouts the port claims to read: every backend with
default tuning (the production profile), plus non-default tunings and
histories that change the on-disk layout: hash collision chains, removed
and overwritten records (free blocks, void records), appending mode, other
offset widths and alignments, a rebuilt file, a file that was not closed,
multi-level trees with merged pages, other key comparators, tuned skip
lists, and record and key sizes at varint boundaries. Fixtures for features
the port does not implement yet are generated too, and listed in INDEX with
the issue that tracks them.

Requirements: upstream tkrzw built with its compressors, and the tkrzw
Python bindings built against it. On FreeBSD, without root:

    cd tkrzw-1.0.34 && ./configure --prefix=$PREFIX --enable-zlib \
        --enable-zstd --enable-lz4 --enable-lzma && gmake && gmake install
    uv venv venv --python python3
    # setup.py appends to LD_LIBRARY_PATH without a separator: end it with ':'
    PATH=$PREFIX/bin:$PATH LD_LIBRARY_PATH=$PREFIX/lib: \
        LDFLAGS=-Wl,-rpath,$PREFIX/lib uv pip install --python venv/bin/python \
        <tkrzw-python source>

Run from the repository root:

    venv/bin/python tests/golden/generate_golden.py

tests/golden/verify_reverse.py checks the other direction (files written by
the port, read by upstream); it needs $PREFIX/bin on PATH and
LD_LIBRARY_PATH=$PREFIX/lib for tkrzw_dbm_util.

Output: tests/golden/*.tk*, *.expect and INDEX. The files are committed so
the test runs everywhere; regenerate them only when the dataset changes.
"""

import hashlib
import os
import shutil
import sys

import tkrzw

HERE = os.path.dirname(os.path.abspath(__file__))

# --------------------------------------------------------------------------
# Datasets
# --------------------------------------------------------------------------

# Production-like records: dotted keys, JSON values.
PROD_LIKE = [
    (b"queue.msg.000001", b'{"room": "R0ABC", "user": "U1", "text": "standup notes", "ts": 1764000100.0}'),
    (b"queue.msg.000002", b'{"room": "R0ABC", "user": "U2", "text": "deploy finished", "ts": 1764000200.0}'),
    (b"schedule.event.000001", b'{"title": "1:1", "start": 1764036000.0, "duration": 1800}'),
    (b"inbox.mail.000001", b'{"from": "a@example.com", "subject": "Re: build", "ts": 1764040000.0}'),
    (b"json-doc", b'{"id": "sig-001", "ts": 1764000000.0, "text": "hello \xf0\x9f\x8c\x8d", "tags": ["queue", "memo"], "n": 42}'),
]

# Edge cases: empty key and value, NUL and 0xFF bytes, keys that differ only
# in a trailing NUL or in bytes above 0x7F (ordering is unsigned), UTF-8,
# and key and value sizes on both sides of the varint boundaries (127/128,
# 16383/16384) plus a value larger than 64 KiB.
EDGE = [
    (b"", b"value-for-empty-key"),
    (b"empty-value", b""),
    (b"bin\x00key", b"bin\x00\xff\xfevalue"),
    (b"a", b"1"),
    (b"a\x00", b"2"),
    (b"ab", b"3"),
    (b"\x7f", b"del"),
    (b"\x80", b"high"),
    (b"\xff", b"ff"),
    (b"\xff\xff", b"ffff"),
    ("unicode-\U0001f511".encode("utf-8"), "valeur-\u00e7a-\u00e9\U0001f511".encode("utf-8")),
    (b"k" * 127, b"key of 127 bytes"),
    (b"K" * 128, b"key of 128 bytes"),
    (b"v127", bytes(range(127))),
    (b"v128", bytes(i % 256 for i in range(128))),
    (b"v16383", b"x" * 16383),
    (b"v16384", b"y" * 16384),
    (b"v70000", bytes((i * 7) % 251 for i in range(70000))),
    (b"large", b"A" * 4096 + b"B" * 123),
]


def base_records():
    out = {}
    for i in range(100):
        out[b"key_%03d" % i] = b"val_%03d_" % i + b"x" * (i % 17)
    for k, v in PROD_LIKE + EDGE:
        out[k] = v
    return out


def mutate(dbm):
    """A fixed history of removals and overwrites over base_records().

    In in-place mode a shorter value is rewritten in place, a longer one
    moves and leaves a free block; in appending mode every change appends
    a record. Removed keys are listed as absent in the .expect file.
    """
    for i in range(0, 100, 5):
        check(dbm.Remove(b"key_%03d" % i), "remove")
    for i in range(1, 100, 7):
        check(dbm.Set(b"key_%03d" % i, b"longer-" * 20 + b"%03d" % i, True), "set")
    for i in range(2, 100, 11):
        check(dbm.Set(b"key_%03d" % i, b"s", True), "set")
    for i in range(0, 100, 15):
        check(dbm.Set(b"key_%03d" % i, b"back-%03d" % i, True), "set")
    check(dbm.Remove(b"v16384"), "remove")
    check(dbm.Set(b"v70000", b"shrunk", True), "set")


def deep_records():
    """3000 records: enough for several tree levels with small pages."""
    return {b"deep_%05d" % i: b"value-%05d-" % i + b"z" * (i % 23) for i in range(3000)}


def deep_mutate(dbm):
    """Remove a contiguous third, so leaves and inner pages merge."""
    for i in range(1000, 2000):
        check(dbm.Remove(b"deep_%05d" % i), "remove")
    for i in range(0, 3000, 97):
        check(dbm.Set(b"deep_%05d" % i, b"updated-%05d" % i, True), "set")


def decimal_records():
    """Keys whose decimal order differs from their byte order."""
    return {str(n).encode(): b"n=%d" % n for n in [1, 2, 9, 10, 11, 99, 100, 101, 1000, 12345, -5, -40]}


def skip_records():
    return {b"skip_%05d" % i: b"sv-%05d-" % i + b"q" * (i % 13) for i in range(1500)}


def skip_mutate(dbm):
    check(dbm.Synchronize(False, reducer="ReduceToLast"), "sync")
    for i in range(0, 1500, 3):
        check(dbm.Remove(b"skip_%05d" % i), "remove")
    for i in range(1, 1500, 10):
        check(dbm.Set(b"skip_%05d" % i, b"second-generation-%05d" % i, True), "set")
    for i in range(1500, 1600):
        check(dbm.Set(b"skip_%05d" % i, b"late-%05d" % i, True), "set")


# --------------------------------------------------------------------------
# Fixtures: (file name, tuning, records, history, options, description)
#   options: "rebuild" rebuilds after the history; "unclosed" copies the file
#   after Synchronize while still open; "parked" names the issue that tracks
#   a feature the port does not read yet.
# --------------------------------------------------------------------------

FIXTURES = [
    ("golden.tkh", {}, base_records, None, {}, "HashDBM, default tuning: the production profile"),
    ("golden.tkt", {}, base_records, None, {}, "TreeDBM, default tuning"),
    ("golden.tks", {}, base_records, None, {}, "SkipDBM, default tuning"),
    ("golden.tkmt", {}, base_records, None, {}, "TinyDBM flat file"),
    ("golden.tkmb", {}, base_records, None, {}, "BabyDBM flat file"),
    ("golden.tkmc", {}, base_records, None, {}, "CacheDBM flat file"),
    ("hash-history.tkh", {"num_buckets": 7}, base_records, mutate, {},
     "HashDBM, 7 buckets (long chains), removals and overwrites in place"),
    ("hash-appending.tkh", {"num_buckets": 7, "update_mode": "UPDATE_APPENDING"}, base_records, mutate, {},
     "HashDBM, appending mode: superseded and removal records stay in the file"),
    ("hash-ow3-ap0.tkh", {"num_buckets": 101, "offset_width": 3, "align_pow": 0}, base_records, mutate, {},
     "HashDBM, 3-byte offsets, no alignment"),
    ("hash-ow5-ap8.tkh", {"num_buckets": 101, "offset_width": 5, "align_pow": 8}, base_records, mutate, {},
     "HashDBM, 5-byte offsets, 256-byte alignment"),
    ("hash-rebuilt.tkh", {"num_buckets": 7}, base_records, mutate, {"rebuild": {"num_buckets": 31}},
     "HashDBM after the history, rebuilt with 31 buckets"),
    ("hash-unclosed.tkh", {"num_buckets": 101}, base_records, mutate, {"unclosed": True},
     "HashDBM copied after Synchronize while still open (not closed cleanly)"),
    ("hash-crc32.tkh", {"num_buckets": 101, "record_crc_mode": "RECORD_CRC_32"}, base_records, mutate,
     {"parked": "#26"}, "HashDBM with 32-bit record checksums"),
    ("hash-zlib.tkh", {"num_buckets": 101, "record_comp_mode": "RECORD_COMP_ZLIB"}, base_records, mutate,
     {"parked": "#26"}, "HashDBM with zlib-compressed records"),
    ("tree-history.tkt", {"num_buckets": 101}, base_records, mutate, {},
     "TreeDBM, removals and overwrites"),
    ("tree-deep.tkt", {"max_page_size": 512, "max_branches": 4, "num_buckets": 101}, deep_records, deep_mutate, {},
     "TreeDBM, 512-byte pages, 4 branches: several levels, a third removed so pages merge"),
    ("tree-decimal.tkt", {"key_comparator": "DecimalKeyComparator", "num_buckets": 101}, decimal_records, None, {},
     "TreeDBM ordered by DecimalKeyComparator"),
    ("skip-history.tks", {}, base_records, mutate, {},
     "SkipDBM, removals and overwrites merged without a reducer: every value written is kept"),
    ("skip-reduced.tks", {}, base_records, mutate, {"sync": {"reducer": "ReduceToLast"}},
     "SkipDBM, removals and overwrites merged with ReduceToLast"),
    ("skip-tuned.tks", {"step_unit": 2, "max_level": 5, "offset_width": 3}, skip_records, skip_mutate,
     {"sync": {"reducer": "ReduceToLast"}}, "SkipDBM, step 2, 5 levels, 3-byte offsets, two merge generations"),
    ("skip-in-order.tks", {"insert_in_order": True}, skip_records, None, {},
     "SkipDBM written in insert_in_order mode"),
    ("tiny-history.tkmt", {}, base_records, mutate, {}, "TinyDBM flat file after removals and overwrites"),
    ("baby-history.tkmb", {}, base_records, mutate, {}, "BabyDBM flat file after removals and overwrites"),
    ("cache-history.tkmc", {}, base_records, mutate, {}, "CacheDBM flat file after removals and overwrites"),
]

ORDERED = (".tkt", ".tks", ".tkmb")
INSPECT_KEYS = (
    "class", "num_records", "eff_data_size", "healthy", "auto_restored",
    "num_buckets", "offset_width", "align_pow", "update_mode",
    "record_crc_mode", "record_comp_mode", "max_page_size", "max_branches",
    "tree_level", "key_comparator", "step_unit", "max_level",
)


def check(status, what):
    if not status.IsOK():
        print("FAIL %s: %s" % (what, status), file=sys.stderr)
        sys.exit(1)


def write_fixture(name, tuning, records_fn, history, options):
    path = os.path.join(HERE, name)
    for p in (path, path + ".expect"):
        if os.path.exists(p):
            os.remove(p)
    records = records_fn()
    dbm = tkrzw.DBM()
    check(dbm.Open(path, True, truncate=True, **tuning), "open %s" % name)
    for k, v in records.items():
        check(dbm.Set(k, v, True), "set in %s" % name)
    if history is not None:
        history(dbm)
    if "rebuild" in options:
        check(dbm.Rebuild(**options["rebuild"]), "rebuild %s" % name)
    # SkipDBM writes its records only on Synchronize or Close.
    check(dbm.Synchronize(False, **options.get("sync", {})), "sync %s" % name)
    if options.get("unclosed"):
        shutil.copyfile(path, path + ".tmp")
        check(dbm.Close(), "close %s" % name)
        os.replace(path + ".tmp", path)
    else:
        check(dbm.Close(), "close %s" % name)
    return records


def expect_for(name, candidates):
    """Reads the fixture back with upstream and writes <name>.expect."""
    path = os.path.join(HERE, name)
    dbm = tkrzw.DBM()
    check(dbm.Open(path, False), "reopen %s" % name)
    inspect = dict(dbm.Inspect())
    lines = ["# Upstream tkrzw %s read of %s" % (tkrzw.Utility.VERSION, name)]
    lines.append("ordered %d" % (1 if name.endswith(ORDERED) else 0))
    lines.append("count %d" % dbm.Count())
    for key in INSPECT_KEYS:
        if key in inspect:
            lines.append("inspect %s %s" % (key, inspect[key]))
    # Every record in upstream's iteration order. A SkipDBM synchronized
    # without a reducer keeps every value written for a key, so a key can
    # appear more than once.
    it = dbm.MakeIterator()
    it.First()
    seen = []
    while True:
        rec = it.Get()
        if rec is None:
            break
        k, v = rec
        seen.append(k)
        lines.append("record %s %d %s" % (k.hex(), len(v), hashlib.sha256(v).hexdigest()))
        it.Next()
    if len(seen) != dbm.Count():
        print("FAIL %s: iterated %d of %d" % (name, len(seen), dbm.Count()), file=sys.stderr)
        sys.exit(1)
    # What Get returns for each key, which for a duplicated key is one of
    # its values.
    for k in sorted(set(seen)):
        v = dbm.Get(k)
        lines.append("get %s %d %s" % (k.hex(), len(v), hashlib.sha256(v).hexdigest()))
    for k in sorted(candidates - set(seen)):
        if dbm.Get(k) is not None:
            print("FAIL %s: %r neither iterated nor absent" % (name, k), file=sys.stderr)
            sys.exit(1)
        lines.append("absent %s" % k.hex())
    lines.append("absent %s" % b"no-such-key".hex())
    dbm.Close()
    with open(path + ".expect", "w") as f:
        f.write("\n".join(lines) + "\n")
    return len(seen), len(candidates - set(seen))


def main():
    index = ["# fixture status description (status: read, or parked <issue>)"]
    for name, tuning, records_fn, history, options, description in FIXTURES:
        records = write_fixture(name, tuning, records_fn, history, options)
        count, absent = expect_for(name, set(records.keys()))
        status = "parked %s" % options["parked"] if "parked" in options else "read"
        index.append("%s %s %s" % (name, status, description))
        size = os.path.getsize(os.path.join(HERE, name))
        print("%-20s %-12s records=%-5d absent=%-4d size=%d" % (name, status, count, absent, size))
    with open(os.path.join(HERE, "INDEX"), "w") as f:
        f.write("\n".join(index) + "\n")
    print("OK: %d fixtures written and read back with tkrzw %s" % (len(FIXTURES), tkrzw.Utility.VERSION))


if __name__ == "__main__":
    main()
