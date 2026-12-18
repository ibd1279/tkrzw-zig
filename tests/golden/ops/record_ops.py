#!/usr/bin/python3
"""Record upstream tkrzw behaviour for the scenarios in spec.txt.

Runs every scenario of spec.txt on every backend of the official tkrzw
library (Python binding, tkrzw 1.0.34) and writes expected.txt. The port-side
replay is src/golden_ops_test.zig, which must render results with exactly the
same format; keep the two in lockstep.

    /usr/bin/python3 tests/golden/ops/record_ops.py

Output line format (one per spec step):
    <ext> <scenario> <idx> <op> -> <STATUS> [result...]
where idx is the 0-based step index within the scenario, STATUS is the tkrzw
status name (same spelling as the Zig `Code` enum), and results are:
    get / remove_get        hex:<value>                (only on SUCCESS)
    pop_first / cur_get / cur_step   hex:<key> hex:<value>  (only on SUCCESS)
    increment               <current value as decimal> (only on SUCCESS)
    count                   <record count as decimal>  (status always SUCCESS)
"""

import os
import sys
import tempfile

import tkrzw

HERE = os.path.dirname(os.path.abspath(__file__))
EXTS = ["tkh", "tkt", "tks", "tkmt", "tkmb", "tkmc"]


def tuning(ext):
    # Small, explicit tuning; mirrored in src/golden_ops_test.zig.
    if ext in ("tkh", "tkmt"):
        return {"num_buckets": 31}
    return {}


def tokenize(line):
    return line.split()


def parse_arg(tok):
    if tok.startswith("hex:"):
        return bytes.fromhex(tok[4:])
    if len(tok) >= 2 and tok[0] == '"' and tok[-1] == '"':
        return tok[1:-1].encode()
    raise ValueError("bad byte argument: " + tok)


def parse_bool(tok):
    if tok == "true":
        return True
    if tok == "false":
        return False
    raise ValueError("bad bool: " + tok)


def parse_spec(path):
    scenarios = []
    with open(path) as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            toks = tokenize(line)
            if toks[0] == "scenario":
                scenarios.append((toks[1], []))
            else:
                scenarios[-1][1].append(toks)
    return scenarios


def hx(b):
    return "hex:" + b.hex()


def code(st):
    return tkrzw.Status.CodeName(st.GetCode())


class Runner:
    def __init__(self, path, ext):
        self.path = path
        self.ext = ext
        self.dbm = tkrzw.DBM()
        st = self.dbm.Open(path, True, truncate=True, **tuning(ext))
        if not st.IsOK():
            raise RuntimeError("open failed: %s %s" % (path, st))
        self.it = self.dbm.MakeIterator()
        self.aborted = False

    def close(self):
        self.it = None
        if self.aborted:
            return
        st = self.dbm.Close()
        if not st.IsOK():
            raise RuntimeError("close failed: %s" % st)

    def run(self, toks):
        op, a = toks[0], toks[1:]
        if self.aborted:
            return ["ABORTED"]
        d, it = self.dbm, self.it
        if op == "set":
            return [code(d.Set(parse_arg(a[0]), parse_arg(a[1]), parse_bool(a[2])))]
        if op == "get":
            st = tkrzw.Status()
            v = d.Get(parse_arg(a[0]), st)
            return [code(st)] + ([hx(v)] if st.IsOK() else [])
        if op == "remove":
            return [code(d.Remove(parse_arg(a[0])))]
        if op == "remove_get":
            st, v = d.RemoveAndGet(parse_arg(a[0]))
            return [code(st)] + ([hx(v)] if st.IsOK() else [])
        if op == "append":
            return [code(d.Append(parse_arg(a[0]), parse_arg(a[1]), parse_arg(a[2])))]
        if op == "cas":
            exp = {"any": tkrzw.DBM.ANY_DATA, "absent": None}.get(a[1]) if a[1] in ("any", "absent") else parse_arg(a[1])
            des = None if a[2] == "remove" else parse_arg(a[2])
            return [code(d.CompareExchange(parse_arg(a[0]), exp, des))]
        if op == "increment":
            st = tkrzw.Status()
            v = d.Increment(parse_arg(a[0]), int(a[1]), int(a[2]), st)
            return [code(st)] + ([str(v)] if st.IsOK() else [])
        if op == "count":
            return ["SUCCESS", str(d.Count())]
        if op == "clear":
            return [code(d.Clear())]
        if op == "sync":
            return [code(d.Synchronize(False))]
        if op == "rebuild":
            return [code(d.Rebuild())]
        if op == "close_reopen":
            self.it = None
            st = d.Close()
            if st.IsOK():
                st = d.Open(self.path, True, **tuning(self.ext))
            if not st.IsOK():
                # Upstream quirk worth pinning (e.g. TinyDBM cannot reload a
                # file holding an empty value). The rest of the scenario is
                # recorded as ABORTED; the port replay applies the same rule.
                self.aborted = True
                return [code(st)]
            self.it = d.MakeIterator()
            return [code(st)]
        if op == "pop_first":
            st = tkrzw.Status()
            r = d.PopFirst(st)
            return [code(st)] + ([hx(r[0]), hx(r[1])] if st.IsOK() else [])
        if op == "cur_first":
            return [code(it.First())]
        if op == "cur_last":
            return [code(it.Last())]
        if op == "cur_jump":
            return [code(it.Jump(parse_arg(a[0])))]
        if op == "cur_jump_lower":
            return [code(it.JumpLower(parse_arg(a[0]), parse_bool(a[1])))]
        if op == "cur_jump_upper":
            return [code(it.JumpUpper(parse_arg(a[0]), parse_bool(a[1])))]
        if op == "cur_next":
            return [code(it.Next())]
        if op == "cur_prev":
            return [code(it.Previous())]
        if op in ("cur_get", "cur_step"):
            st = tkrzw.Status()
            r = it.Get(st) if op == "cur_get" else it.Step(st)
            return [code(st)] + ([hx(r[0]), hx(r[1])] if st.IsOK() else [])
        if op == "cur_set":
            return [code(it.Set(parse_arg(a[0])))]
        if op == "cur_remove":
            return [code(it.Remove())]
        raise ValueError("unknown op: " + op)


def main():
    scenarios = parse_spec(os.path.join(HERE, "spec.txt"))
    out = []
    steps = 0
    with tempfile.TemporaryDirectory() as tmp:
        for ext in EXTS:
            for name, ops in scenarios:
                path = os.path.join(tmp, "%s.%s" % (name, ext))
                r = Runner(path, ext)
                for idx, toks in enumerate(ops):
                    res = r.run(toks)
                    out.append("%s %s %d %s -> %s" % (ext, name, idx, toks[0], " ".join(res)))
                    steps += 1
                r.close()
    with open(os.path.join(HERE, "expected.txt"), "w") as f:
        f.write("# Generated by record_ops.py against tkrzw %s; do not edit.\n" % tkrzw.Utility.VERSION)
        f.write("\n".join(out) + "\n")
    print("OK: %d scenarios x %d backends, %d steps" % (len(scenarios), len(EXTS), steps))


if __name__ == "__main__":
    sys.exit(main())
