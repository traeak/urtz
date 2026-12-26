#!/usr/bin/env python3
"""Decode a QVM system-call pc (as `QVMREC_PC=1` prints it) into a function.

The interpreter's pc is a BYTE OFFSET into the code segment, not an
instruction index.  Reading it as an index silently resolves to unrelated
instructions -- which is how a `TRAP 24 pc=27a1c` line came to be attributed
to a botlib routine.  This tool keeps the two columns straight: it walks the
disassembly, records where each `OP_ENTER` sits, and answers either way.

  tools/qvm_pc.py 27a1c 219e4 1f04d          # one pc per argument
  tools/qvm_pc.py --tally /tmp/pc.log        # every `TRAP n pc=X` line, counted
  tools/qvm_pc.py --entry 57714              # byte offset of a function's ENTER

Function names follow the disassembly's own convention: `func<N>` where N is
the instruction index of its OP_ENTER.  Cross-check before trusting anything:
`--entry 57714` should print the offset whose window holds the bit-11 (0x800)
store the pmove port cites at 0x29a19, and the raised-hull stuck-check sites
should land in func42838.
"""
import bisect
import collections
import os
import re
import sys

DISASM = os.path.join(os.path.dirname(__file__), "..", "extracted", "disasm", "qagame.qvm.txt")
QVM = os.path.join(os.path.dirname(__file__), "..", "extracted", "pk3", "vm", "qagame.qvm")
# DOFF = 32-byte qvm header + the code segment; data (where literals live) follows.
# CODELEN/DATALEN are qagame's, from the disassembly HEADER block (see
# docs/qvm-forensics.md); cgame and ui differ, so pass path= and fix these.
CODELEN = 885716
DATALEN = 33364
LITLEN = 64188
DOFF = 32 + CODELEN
# Literals are laid out first, initialised data after them, so the addressable
# string range is LITLEN + DATALEN -- which is also exactly the file's tail past
# DOFF (983300 - 885748 = 97552).  Using DATALEN alone would reject real strings
# such as 78881 ("health").
STRLIM = LITLEN + DATALEN
LINE = re.compile(r"^(\d+)\((\w+)\)\s+(\d+)\((\w+)\)\s+OP_(\w+)\s*(.*)$")
TRAP_LINE = re.compile(r"TRAP (\d+) pc=([0-9a-fA-F]+)")


class Decode:
    """pc (byte offset) -> function, from the disassembly's ENTER markers."""

    def __init__(self, path=DISASM):
        self.enters = []  # (offset, func name), ascending
        self.instr_offsets = []  # every instruction's byte offset, ascending
        try:
            with open(path, errors="replace") as fh:
                for raw in fh:
                    m = LINE.match(raw.strip())
                    if not m:
                        continue
                    self.instr_offsets.append(int(m.group(3)))
                    if m.group(5) == "ENTER":
                        s = re.search(r"START func(\d+)", m.group(6))
                        name = f"func{s.group(1)}" if s else f"func@{m.group(1)}"
                        self.enters.append((int(m.group(3)), name))
        except OSError as err:
            raise SystemExit(f"{path}: {err}\nhint: extract the qagame disassembly first") from err

    def func_of_offset(self, off):
        k = bisect.bisect_right([e[0] for e in self.enters], off) - 1
        return self.enters[k][1] if k >= 0 else None

    def func_of_index(self, index):
        """Interpret the number as an instruction index instead (usually wrong)."""
        if index >= len(self.instr_offsets):
            return None
        return self.func_of_offset(self.instr_offsets[index])

    def entry_of(self, name):
        target = name if name.startswith("func") else f"func{name}"
        for off, n in self.enters:
            if n == target:
                return off
        return None



def resolve_string(addr, path=None):
    """VM data address -> the C string it holds.

    VERIFIED, unlike the earlier guess in docs/qvm-forensics.md: literals are
    addressed from 0, so `file[DOFF + addr]` is the bytes, with
    DOFF = 32 + CODELEN.  The proof is a constant whose text was already known
    from the trace: func180796 loads OP_CONST 79115, and 32+885716+79115 reads
    back exactly `print "Cheats are not enabled on this server.` -- the message
    the oracle sends.  A second constant in the same function (79067) reads
    `print "You must be alive to use this command`: func180796 is the refusal
    printer, and its caller func181632 is the `give` handler (its own constants
    are `all`, `health`, `ammo`, `weapons`, `items`, `ut_weapon_bomb`).

    Raises ValueError for an address outside the data segment -- a bss/handle
    address such as a gentity pointer is not a string, and saying so beats
    printing whatever bytes happen to sit at that offset.
    """
    if not 0 <= addr < STRLIM:
        raise ValueError(
            f"{addr} ({hex(addr)}) is outside the string range (0..{STRLIM}); "
            "handles and bss addresses are not strings"
        )
    qvm = path or QVM
    try:
        with open(qvm, "rb") as fh:
            fh.seek(DOFF + addr)
            raw = fh.read(256)
    except OSError as err:
        raise SystemExit(
            f"{qvm}: {err}\nhint: the qvm lives in extracted/pk3/vm/; pass path= "
            "to read another module"
        ) from err
    raw = raw.split(b"\x00")[0]
    text = raw.decode("latin1", "replace")
    # An in-range address is not necessarily a string: the same arithmetic on a
    # float pool entry or a data word returns bytes that look like noise, which
    # is worse than saying nothing.  Flag anything that is not mostly printable.
    if raw and sum(1 for b in raw if 0x20 <= b < 0x7F) * 2 < len(raw):
        return f"<not text: {raw[:12].hex()} ({len(raw)} bytes)>"
    return text


def cmd_strings(argv):
    """Print the string each VM data address points at."""
    if not argv:
        sys.stderr.write("usage: qvm_pc.py --str <addr> [addr ...]\n")
        return 2
    rc = 0
    for a in argv:
        try:
            addr = int(a, 0)
            text = resolve_string(addr)
        except ValueError as err:
            sys.stderr.write(f"{a}: {err}\n")
            rc = 1
            continue
        print(f"{addr:>9} ({hex(addr)})  {text!r}")
    return rc


def main(argv):
    if not argv:
        sys.stdout.write(__doc__ or "")
        return 2
    try:
        d = Decode()
    except SystemExit as err:
        sys.stderr.write(f"{err}\n")
        return 1

    if argv[0] == "--str":
        return cmd_strings(argv[1:])
    if argv[0] == "--tally":
        counts = collections.Counter()
        try:
            with open(argv[1], errors="replace") as fh:
                for line in fh:
                    m = TRAP_LINE.match(line.strip())
                    if m:
                        counts[(int(m.group(1)), d.func_of_offset(int(m.group(2), 16)))] += 1
        except OSError as err:
            sys.stderr.write(f"{err}\n")
            return 1
        for (trap, func), n in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])):
            print(f"{n:7d}  trap {trap:<3} {func}")
        return 0

    if argv[0] == "--entry":
        off = d.entry_of(argv[1])
        name = argv[1] if argv[1].startswith("func") else f"func{argv[1]}"
        print(f"{name} ENTER at code offset 0x{off:x}" if off is not None else f"{name}: not found")
        return 0

    for a in argv:
        try:
            off = int(a, 16)
        except ValueError:
            sys.stderr.write(f"not a hex pc: {a}\n")
            return 2
        print(f"pc 0x{off:05x}  as-offset -> {d.func_of_offset(off)}   as-index -> {d.func_of_index(off)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
