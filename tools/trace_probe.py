#!/usr/bin/env python3
"""Map qvmdiff logic-trap indices back to raw oracle/native trace lines.

Usage:
  trace_probe.py <trace.jsonl> logic <idx> [window]
  trace_probe.py <trace.jsonl> find <regex> [context]
  trace_probe.py <trace.jsonl> ents <name>      # decode entity numbers for LINK/UNLINK
"""
import re
import sys

STRUCTURAL = {
    "TRAP_MEMCPY", "TRAP_MEMSET", "TRAP_STRNCPY", "TRAP_SIN", "TRAP_COS",
    "TRAP_ATAN2", "TRAP_SQRT", "TRAP_FLOOR", "TRAP_CEIL", "TRAP_ANGLEVECTORS",
    "TRAP_PERPENDICULARVECTOR", "TRAP_MATRIXMULTIPLY",
}

TRAP_RE = re.compile(r"^(\d+) ([A-Z_0-9]+)(.*)$")


def load(path):
    """Return list of (logic_idx_or_None, file_line_no, raw_line, name, args_str)."""
    out = []
    logic = -1
    try:
        with open(path) as fh:
            lines = fh.readlines()
    except OSError as exc:
        print(f"cannot read {path}: {exc}", file=sys.stderr)
        raise SystemExit(1) from exc
    for n, line in enumerate(lines, 1):
        m = TRAP_RE.match(line.rstrip("\n"))
        if not m:
            out.append((None, n, line.rstrip("\n"), None, None))
            continue
        name = m.group(2)
        if name not in STRUCTURAL:
            logic += 1
            out.append((logic, n, line.rstrip("\n"), name, m.group(3).strip()))
        else:
            out.append((None, n, line.rstrip("\n"), name, m.group(3).strip()))
    return out


def main():
    path = sys.argv[1]
    mode = sys.argv[2]
    rows = load(path)

    if mode == "logic":
        try:
            idx = int(sys.argv[3])
            win = int(sys.argv[4]) if len(sys.argv) > 4 else 8
        except (IndexError, ValueError) as exc:
            print(__doc__, file=sys.stderr)
            raise SystemExit(1) from exc
        hits = [r for r in rows if r[0] is not None]
        pos = next((i for i, r in enumerate(hits) if r[0] == idx), None)
        if pos is None:
            print(f"logic idx {idx} not found")
            return
        for r in hits[max(0, pos - win):pos + win + 1]:
            mark = ">>" if r[0] == idx else "  "
            print(f"{mark} logic={r[0]:6d} line={r[1]:6d} {r[3]:32s} {r[4]}")

    elif mode == "find":
        try:
            pat = re.compile(sys.argv[3])
            ctx = int(sys.argv[4]) if len(sys.argv) > 4 else 3
        except (IndexError, ValueError, re.error) as exc:
            print(f"bad pattern: {exc}", file=sys.stderr)
            raise SystemExit(1) from exc
        for i, r in enumerate(rows):
            if pat.search(r[2]):
                for j in range(max(0, i - ctx), min(len(rows), i + ctx + 1)):
                    mark = ">>" if j == i else "  "
                    print(f"{mark} line={rows[j][1]:6d} {rows[j][2]}")
                print("---")

    elif mode == "ents":
        name = sys.argv[3]
        vals = []
        for r in rows:
            if r[3] == name:
                a = r[4].split()
                try:
                    vals.append((r[0], r[1], int(a[0])))
                except (IndexError, ValueError) as exc:  # noqa: PERF203
                    print(f"skip unparsable arg: {exc}", file=sys.stderr)
                    continue
        if not vals:
            print("no hits")
            return
        base = min(v[2] for v in vals)
        print(f"base ptr = {base}")
        for li, ln, ptr in vals:
            print(f"logic={li:6d} line={ln:6d} ptr={ptr} ent=({ptr-base})")


if __name__ == "__main__":
    main()
