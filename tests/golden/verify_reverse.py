#!/usr/bin/env python3
"""Reverse-direction check: read port-written files with OFFICIAL tkrzw.

Companion to src/golden_reverse_writer.zig (run that first). Usage:

    python3 tests/golden/verify_reverse.py [dir-containing-rev.tk*-files]
"""

import os
import shutil
import subprocess
import sys

import tkrzw

HERE = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tkrzw-revgolden"

SPECIAL_RECORDS = [
    (b"", b"value-for-empty-key"),
    (b"bin\x00key", b"bin\x00\xff\xfevalue"),
    (b"empty-value", b""),
    (b"large", b"A" * 4096 + b"B" * 123),
    ("unicode-🔑".encode("utf-8"), "valeur-ça-é🔑".encode("utf-8")),
    (b"json-doc", b'{"id": "sig-001", "ts": 1764000000.0, "text": "hello \xf0\x9f\x8c\x8d", "tags": ["queue", "memo"], "n": 42}'),
]

PROD_LIKE = [
    (b"queue.msg.000001", b'{"room": "R0ABC", "user": "U1", "text": "standup notes", "ts": 1764000100.0}'),
    (b"queue.msg.000002", b'{"room": "R0ABC", "user": "U2", "text": "deploy finished", "ts": 1764000200.0}'),
    (b"schedule.event.000001", b'{"title": "1:1", "start": 1764036000.0, "duration": 1800}'),
    (b"inbox.mail.000001", b'{"from": "a@example.com", "subject": "Re: build", "ts": 1764040000.0}'),
]


def make_records():
    out = {}
    for i in range(100):
        key = b"key_%03d" % i
        out[key] = b"val_%03d_" % i + b"x" * (i % 17)
    for k, v in PROD_LIKE + SPECIAL_RECORDS:
        out[k] = v
    return out


ORDERED = {".tkt", ".tks", ".tkmb"}


def main():
    expected = make_records()
    total_failures = 0
    for name in ["rev.tkh", "rev.tkt", "rev.tks", "rev.tkmt", "rev.tkmb", "rev.tkmc"]:
        path = os.path.join(HERE, name)
        ordered = os.path.splitext(name)[1] in ORDERED
        file_failures = 0

        dbm = tkrzw.DBM()
        status = dbm.Open(path, False)
        if not status.IsOK():
            print("FAIL open %s: %s" % (name, status))
            total_failures += 1
            continue

        count = dbm.Count()
        if count != len(expected):
            print("FAIL %s: count %d != %d" % (name, count, len(expected)))
            file_failures += 1

        # Every record byte-for-byte.
        bad = 0
        for k, v in expected.items():
            got = dbm.Get(k)
            if got != v:
                print("FAIL %s: get(%r) len %s, want len %d" % (
                    name, k[:20], len(got or b""), len(v)))
                bad += 1
                if bad >= 3:
                    break
        file_failures += bad

        # Missing key must be absent.
        if dbm.Get(b"__missing__") is not None:
            print("FAIL %s: missing key returned data" % name)
            file_failures += 1

        # Full iteration: each key exactly once, ordered files sorted.
        seen = {}
        sorted_expected = sorted(expected.keys())
        si = 0
        sort_ok = True
        iter_api = dbm.MakeIterator()
        st = iter_api.First()
        while st.IsOK():
            rec = iter_api.Get()
            if rec is None:
                break
            k, v = rec
            if k in seen:
                print("FAIL %s: duplicate key %r in iteration" % (name, k[:20]))
                file_failures += 1
                break
            seen[k] = v
            if ordered:
                if si < len(sorted_expected) and k != sorted_expected[si]:
                    sort_ok = False
                si += 1
            st = iter_api.Next()
        if len(seen) != len(expected):
            print("FAIL %s: iterated %d != %d" % (name, len(seen), len(expected)))
            file_failures += 1
        else:
            for k in seen:
                if seen[k] != expected[k]:
                    print("FAIL %s: iteration value mismatch for %r" % (name, k[:20]))
                    file_failures += 1
                    break
            if ordered and not sort_ok:
                print("FAIL %s: iteration not in sorted order" % name)
                file_failures += 1

        dbm.Close()
        if file_failures == 0:
            print("PASS %-9s count=%d gets OK iteration OK%s" % (
                name, count, " (sorted)" if ordered else ""))
        total_failures += file_failures

    total_failures += verify_mutation_hash_files(os.path.abspath(HERE))
    sys.exit(1 if total_failures else 0)


def _dump_str(path):
    db = tkrzw.DBM()
    st = db.Open(path, False)
    if not st.IsOK():
        return None, str(st)
    recs = {}
    it = db.MakeIterator()
    st = it.First()
    while st.IsOK():
        rec = it.Get()
        if rec is None:
            break
        recs[rec[0].decode("utf-8")] = rec[1].decode("utf-8")
        st = it.Next()
    db.Close()
    return recs, None


def verify_mutation_hash_files(base_dir):
    expected = {f"keep{i}": "value-keep" for i in range(50) if i != 3}
    expected.update({"survivor": "ok", "shrinkme": "short", "grow": "y" * 400})
    fails = 0
    names = [
        "rev_mut_ap3.tkh",
        "rev_mut_ap4.tkh",
        "rev_mut_ap10.tkh",
        "rev_appending.tkh",
        "rev_crc8.tkh",
        "rev_crc16.tkh",
        "rev_crc32.tkh",
        "rev_zlib.tkh",
        "rev_rebuilt.tkh",
    ]
    for name in names:
        path = os.path.join(base_dir, name)
        file_fails = 0

        recs, err = _dump_str(path)
        if err is not None or recs != expected:
            print(f"FAIL {name}: iterate mismatch (err={err}, count={len(recs or {})})")
            file_fails += 1
        elif "k00c" in recs or "keep3" in recs:
            print(f"FAIL {name}: voided keys still present")
            file_fails += 1

        util_res = subprocess.run(
            ["tkrzw_dbm_util", "inspect", "--validate", path],
            capture_output=True, text=True,
        )
        if util_res.returncode != 0:
            print(f"FAIL {name}: tkrzw_dbm_util inspect --validate rc={util_res.returncode}: {util_res.stderr.strip()}")
            file_fails += 1

        work = path + ".work.tkh"
        shutil.copy(path, work)
        db = tkrzw.DBM()
        st_open = db.Open(work, True)
        st_reb = db.Rebuild() if st_open.IsOK() else st_open
        if st_open.IsOK():
            db.Close()
        if not st_reb.IsOK():
            print(f"FAIL {name}: official Rebuild(): {st_reb}")
            file_fails += 1
        else:
            reb_recs, rerr = _dump_str(work)
            if rerr is not None or reb_recs != expected:
                print(f"FAIL {name}: post-Rebuild contents mismatch (err={rerr})")
                file_fails += 1

        restored = path + ".restored.tkh"
        if os.path.exists(restored):
            os.unlink(restored)
        st_res = tkrzw.DBM.RestoreDatabase(path, restored, "HashDBM", -1)
        if not st_res.IsOK():
            print(f"FAIL {name}: official RestoreDatabase(): {st_res}")
            file_fails += 1
        else:
            res_recs, reserr = _dump_str(restored)
            if reserr is not None or res_recs != expected:
                print(f"FAIL {name}: post-RestoreDatabase contents mismatch (err={reserr})")
                file_fails += 1

        if file_fails == 0:
            print(f"PASS {name:<18} iterate+validate+Rebuild+RestoreDatabase OK ({len(expected)} recs)")
        fails += file_fails

    # Verify TreeDBM with explicit num_buckets + rebuild (#33).
    tree_path = os.path.join(base_dir, "rev_tree_nb1000.tkt")
    if not os.path.exists(tree_path):
        print("FAIL rev_tree_nb1000.tkt: missing fixture")
        fails += 1
    else:
        util_res = subprocess.run(
            ["tkrzw_dbm_util", "inspect", "--validate", tree_path],
            capture_output=True, text=True,
        )
        if util_res.returncode != 0:
            print(f"FAIL rev_tree_nb1000.tkt: inspect --validate rc={util_res.returncode}: {util_res.stderr.strip()}")
            fails += 1
        else:
            db = tkrzw.DBM()
            st = db.Open(tree_path, False)
            expected_tree = make_records()
            if not st.IsOK() or db.Count() != len(expected_tree):
                print(f"FAIL rev_tree_nb1000.tkt: open={st} count={db.Count()}")
                fails += 1
            else:
                bad = sum(1 for k, v in expected_tree.items() if db.Get(k) != v)
                if bad:
                    print(f"FAIL rev_tree_nb1000.tkt: {bad} value mismatches")
                    fails += 1
                else:
                    print(f"PASS {'rev_tree_nb1000.tkt':<18} inspect --validate + gets OK ({len(expected_tree)} recs)")
            if st.IsOK():
                db.Close()
    return fails


if __name__ == "__main__":
    main()
