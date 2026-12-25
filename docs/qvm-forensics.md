# QVM forensics — recipes and measured facts

How to answer "which bytecode issued this trap / wrote this value", using only the
replay harness.  No engine session, no display; every recipe below ran headless.

## 0. Build the recorder without the JIT

The pc tracer, the call tracer and the watchpoint all live in the interpreter
(`src/vm/interp.zig`), so they print **nothing** in the default build, which runs the
QVM through the JIT:

```sh
zig build qvmrec -Dqvm-jit=false          # instrumented
zig build qvmrec qvmdiff                  # restore afterwards — the JIT build is ~10x faster
```

Rebuild with the JIT when finished, or every later sweep silently runs slow.

## 1. Name the author of a trap

```sh
QVMREC_PC=1 ./zig-out/bin/qvmrec extracted/pk3/vm/qagame.qvm /tmp/o.jsonl ffa ut4_firingrange 2>/tmp/pc.log
python3 tools/qvm_pc.py 0xc9594            # pc -> funcN   (pc is a *byte offset* into code)
```

`TRAP <n> pc=<hex>` lines.  Two traps:

* The pc stream contains libc traps (`TRAP 106`, `TRAP_SQRT`) that the oracle jsonl does
  not record, so it aligns with the oracle **neither by line number nor by its raw
  counter**.  Match a local signature of trap numbers, or avoid alignment entirely with
  `QVMREC_CALL` (§2).
* A constant-looking pc is usually an *offset*, not an index; `qvm_pc.py` reports both
  readings — "as-index -> None" means the offset reading is the right one.

## 2. Name the caller, and the arguments

```sh
QVMREC_CALL=<funcIndex> ... 2>/tmp/call.log     # CALL <fn> from pc=<hex> ps=<hex> +4:.. +8:..
```

The `ps+4 … ps+32` window is the caller's frame: the callee's `OP_ARG` slots are written
at `ps + offset`, so this window names the *pointers and values* a traced function is
handed.  Knowing who called is not enough when the discriminator is an argument — that
window is what produced both the `eType = id + 19` calibration and the discovery that a
function believed to run twice in the run actually runs every frame.

Calibrate an unknown convention by tracing a function whose arguments you already know.

## 3. Watchpoint: who writes this address

```sh
QVMREC_WATCH=<addr>[,len]                      # default len 4
# output: W ms=<clock> pc=<hex> addr=<hex> <old> -> <new>
```

Covers `OP_STORE4` (and has a block-copy branch) — **not** `store2`/`store1`.  A field
with no hits is therefore "never written by a 4-byte store", not "never written".  Values
are printed in hex: decimal 52 is `34`, 88 is `58`, 71 is `47`, 107 is `6b`; greping for
the wrong decimal-vs-hex pair is a fast way to conclude "nothing writes it" wrongly.
Watch a wide window rather than one address when the struct layout is uncertain; 616 KB
of `g_entities` cost 192 KB of log and ~4 minutes.

## 4. Read the QVM's own strings and constants

Segment math, from the disassembly's `HEADER` block (`CODELEN`, `DATALEN`, `LITLEN`):

```python
DS   = (CODELEN + 15) & ~15          # data-segment base address (CODEOFF is NOT added)
DOFF = 32 + CODELEN                  # in the file: code follows the 32-byte header
lit  = f[DOFF+DATALEN : DOFF+DATALEN+LITLEN]   # literal segment, laid first in memory
dat  = f[DOFF : DOFF+DATALEN]
addr -> lit[addr-DS]                 if 0 <= addr-DS <  LITLEN
addr -> dat[addr-DS-LITLEN]          if LITLEN <= addr-DS < LITLEN+DATALEN
```

Verified against cgame: it resolves `wallslide` sound paths.  Measured sizes:

| module | CODELEN | DATALEN | LITLEN | DS |
|---|---|---|---|---|
| qagame | 885716 | 33364 | 64188 | 885728 |
| cgame  | 759988 | 62940 | 57304 | 760000 |

`bss` follows, and it is huge (qagame 36 MB): the game's globals and `g_entities` are at
addresses around 34 M, i.e. far above the literal range — an `OP_CONST` in the 34 M range
is a bss address, never a string.

## 5. Measured facts (qagame, ut4_firingrange ffa run)

* `g_entities` = **0x2083168**, player at **index 0**.  `trap_LinkEntity`'s argument is
  the gentity, and `+0/+4/+8` read back as `number / eType / eFlags` (player link dumps
  `0, 1, 64`), consistent with `gentity_t` beginning with its `entityState_t`.
* The **880-byte stride used by the old `break_probe` hack is unverified**: addresses the
  game writes (e.g. `0x2092630`) are not whole multiples of 880 past that base.  Do not
  index `g_entities` with it.
* **`ET_EVENTS` is 19 in the shipped QVM**, while this checkout's
  `code/game/bg_public.h` says 13 (its `entityType_t` has 13 real entries, and its
  `entityEvent_t` stops at `EV_TAUNT_PATROL = 82`).  Independently confirmed in cgame:
  `func99933` is the only function computing `x - 19` and it guards on `eType <= 19`,
  i.e. it is the freestanding-event handler.  Any `ET_EVENTS + eventNum` arithmetic must
  use 19.  `code/game/g_local.h` is absent entirely.
* Consequence for reading disassembly: **field offsets in the game structs cannot be
  named from this tree**, so an offset found by lifting bytecode stays anonymous until it
  is corroborated dynamically.

## 6. Dead ends, so they are not repeated

* `OP_CONST 58` in qagame is ASCII `:` inside a character classifier (func36489); the
  five `OP_CONST 94` sites are ids passed to a 32 KB-buffer logging helper (func70386).
  Neither is an event number.
* In cgame func94578, `OP_CONST 52` is a **table stride** (`* 52` into a bss table) and
  `OP_CONST 88` occurs 18 times as arithmetic.  func94578 is *not* the event switch, and
  the event numbers do not appear as literals in it — the dispatch is not a literal
  compare chain, so naming event 52/88 needs URT's own headers.
* The offsets read out of func152219 as `+108`, `+112`, `+128`, `+464` receive **no
  4-byte stores anywhere in the run**, so the branch lifted as "the guard" is not the
  guard (a never-changing comparison cannot explain a per-frame call making only four
  spawner calls).  func152219 needs re-lifting with the struct layout pinned down, not
  more differential measurement.
* Fitting constants from plateaus: a range of inputs that saturates identically proves
  only a bound, never the multiplier (see `slide_accel`, `docs/free-for-all-spawn.md`).
