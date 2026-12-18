#!/usr/bin/env bash
# Reverse-direction golden check: files written by the Zig port must be read
# correctly by the official tkrzw library (point gets, iteration, Validate,
# Rebuild, RestoreDatabase, and `tkrzw_dbm_util inspect --validate`).
#
# Not part of `zig build test` or CI, because it needs the official tkrzw Python
# binding. Run it after any change to an on-disk writer (record encoding,
# metadata, rebuild, synchronize, void/remove records).
#
# Usage: scripts/reverse_golden.sh [output-dir]
#   output-dir  where the port writes its files; default: a fresh temp dir,
#               deleted afterwards unless KEEP=1.
# Environment:
#   PYTHON  Python interpreter that has `import tkrzw` (default: auto-detect,
#           preferring /usr/bin/python3; the Homebrew python3 usually lacks it).
#   KEEP=1  keep the output directory for inspection.
#
# Exit status: 0 if every check passes, 1 if any check fails, 2 on setup error.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

# Pick a Python that can import the official binding.
python="${PYTHON:-}"
if [[ -z "$python" ]]; then
  for candidate in /usr/bin/python3 python3; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import tkrzw' >/dev/null 2>&1; then
      python="$candidate"
      break
    fi
  done
fi
if [[ -z "$python" ]] || ! "$python" -c 'import tkrzw' >/dev/null 2>&1; then
  echo "reverse_golden: no Python with the tkrzw binding found (set PYTHON=...)" >&2
  exit 2
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/tkrzw-revgolden.XXXXXX")"
out_dir="${1:-$work/out}"
cleanup() {
  if [[ "${KEEP:-0}" == "1" ]]; then
    echo "reverse_golden: kept $work"
  else
    rm -rf "$work"
  fi
}
trap cleanup EXIT

# The writer appends to existing files on some backends, so always start empty.
if [[ -e "$out_dir" ]]; then
  if [[ -n "$(ls -A "$out_dir" 2>/dev/null)" ]]; then
    echo "reverse_golden: $out_dir is not empty; pass a new directory" >&2
    exit 2
  fi
fi
mkdir -p "$out_dir"

writer="$work/golden_reverse_writer"
echo "reverse_golden: building the port-side writer"
zig build-exe src/golden_reverse_writer.zig -lc --cache-dir .zig-cache -femit-bin="$writer"

echo "reverse_golden: writing port files to $out_dir"
"$writer" "$out_dir" >/dev/null

echo "reverse_golden: verifying with official tkrzw ($("$python" -c 'import tkrzw, os; print(os.path.basename(tkrzw.__file__))'))"
set +e
"$python" tests/golden/verify_reverse.py "$out_dir"
status=$?
set -e

if [[ $status -eq 0 ]]; then
  echo "reverse_golden: OK"
else
  echo "reverse_golden: FAILED (exit $status)" >&2
  status=1
fi
exit $status
