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

**Do not read the `ps+4 … ps+32` window as the callee's arguments.**  It is printed at
`OP_CALL` using the *caller's* `ps`, and `OP_ENTER` moves `ps`, so which words a callee
sees through `OP_ARG n` is not established by this window.  It shows the caller's frame —
useful for identifying a function by what the caller has live (that is how the
`eType = id + 19` calibration and the "runs every frame" finding were made, both of which
hold), but it is not the argument list.  An earlier sentence here asserted the opposite
and the claim it supported (the drainer's argument being `g_entities`) is retracted.

**`QVMREC_WPC` wants the store's offset plus one.**  The interpreter advances `pc` before
executing an opcode, so inside the handler `pc` is the *next* instruction's offset.  A
store at `0x6dd82` is caught by `QVMREC_WPC=0x6dd83`, and testing `0x6dd82` reports zero
executions — which reads exactly like "this code never runs".  Three runs were spent on
that before it was caught; cross-check by pointing it at a store you know executes.

To read a callee's actual state, `QVMREC_WPC` prints `ps`, the store address and value,
`ps+60 … ps+168` as both hex and float, and a globals window.  Point it at a store on the
path of interest; note it starts at `ps+60`, so low `OP_ARG` slots are outside it, though
the arg *values* are copied into locals early and show up there.  This is what identified
the drainer's argument (below): two hits, `ps+60 = 6fc66` (the caller's return pc) and
`ps+68 = 18ca0`.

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

### Resolving an `OP_CONST` string operand — verified

`addr -> file[DOFF + addr]`, with `DOFF = 32 + CODELEN`.  Literals are laid out
first and initialised data after them, so the addressable string range is
`LITLEN + DATALEN` — for qagame exactly the tail of the file past `DOFF`
(983300 − 885748 = 97552).  The earlier `DS = (CODELEN + 15) & ~15` base is simply
wrong for addressing; strings are addressed from 0.

Proof by a constant whose text was already known from the trace: `func180796`
loads `OP_CONST 79115`, and `32 + 885716 + 79115` reads back exactly
`print "Cheats are not enabled on this server.\n"` — the payload the oracle sends.
The next constant in the same function, 79067, reads
`print "You must be alive to use this command.\n"`, which identified `func180796`
as the refusal printer and its caller `func181632` as the `give` handler (whose own
constants are `all`, `health`, `ammo`, `weapons`, `items`, `ut_weapon_bomb`).

Use the tool rather than recomputing offsets — `tools/qvm_pc.py --str 79115 78888`.
It refuses anything outside the string range, because the same arithmetic applied
to a handle or bss address (say a `gentity_t` pointer near 34 M) happily prints
plausible-looking junk.

Note the corollary for payloads: the game's message *does* end `\n"` — the recorder
writes the string raw, so the closing quote lands on the following line and reads
as "missing" if you only look at one line.  Match the whole payload, not the first
line.

| module | CODELEN | DATALEN | LITLEN | DOFF = 32+CODELEN |
|---|---|---|---|---|
| qagame | 885716 | 33364 | 64188 | 885748 |
| cgame  | 759988 | 62940 | 57304 | 760020 |

`bss` follows, and it is huge (qagame 36 MB): the game's globals and `g_entities` are at
addresses around 34 M, i.e. far above the literal range — an `OP_CONST` in the 34 M range
is a bss address, never a string.

## 5. Measured facts (qagame, ut4_firingrange ffa run)

* `trap_LinkEntity`'s argument, for the player (`link ent 0`), begins with
  `number/eType/eFlags = 0/1/64` at `+0/+4/+8` ✓.  The rest of the record was pinned by
  dumping 130 words of it (`QVMREC_LINKES=0,0,130`) and reading what is actually nonzero:

  | gentity offset | value seen | field |
  |---|---|---|
  | `+24` | 376.0 | `s.pos.trBase.x` |
  | `+436..+444` | -20, -20, -24 | `r.mins` |
  | `+448..+456` | 20, 20, 32 | `r.maxs` |
  | `+460` | `0x02000000` | `r.contents` = CONTENTS_BODY |
  | `+488..+496` | 376, 696, 33 | `r.currentOrigin` |
  | `+512` | `0x3ff` = 1023 | `r.ownerNum` = ENTITYNUM_NONE |

  Those are exactly the port's own mirror at `208 + {228, 240, 252, 280, 304}` — so the
  port's `SharedEntity` layout is confirmed against the running QVM, and `entityState_t`
  is 208 bytes (`s.origin` at +92, `origin2` +104, `angles2` +128, `otherEntityNum` +140,
  `event` +180; `r.sv_flags` +424, `r.single_client` +428, `r.absmin` +464, `r.absmax` +476).
* **`r.absmin`/`r.absmax` are zero for the player**, all 41 links, even though the player
  is linked every frame with real mins/maxs/contents.  Do not assume they are maintained.
* The `g_entities` base and 880-byte stride from the old `break_probe` hack remain
  **unverified**.
* **func152219's first argument is the global struct at `0x18ca0`, not a gentity.**  Two
  `QVMREC_WPC=0x6dda5` hits (the store right after its spawner call) show `ps+68 = 18ca0`,
  in the same window as the interpreter's own globals at `0x18cb8`.  Every offset read of
  that function as a gentity was therefore nonsense, which is how it looked: `origin2.z`
  as an array base, `pos.trDuration` as an origin.  Within the struct, `+108` (`0x18d08`)
  holds **40** — rewritten every frame by pcs `0x7f1bc`, `0x2662a`, `0x2671f`, `0x2258f` —
  and `+464` (`0x18e70`) is **never written at all**.
* **The struct at `0x18ca0` is a fixed-capacity pending-effect queue.**  `+464` (`0x18e70`)
  is a count, walked `0 → 12` in this run by `pc 0x16559`, which is **func30550** — the very
  call func152219 makes after a drain, and the enqueue the port has no equivalent of.
  `+108` (`0x18d08`) holds 40 and is rewritten every frame: a capacity.  `+112` is the entry
  array base, indexed `4 * (*(e+464) & 1)`.
* func152219's body — every one of its six `store4`s, probed with `QVMREC_WPC` at offset+1 —
  executes **exactly twice**, so the guard does gate it, and the earlier claim that "both
  guard operands are constant so the gate must be elsewhere" is withdrawn.  func277695's head
  was then read and is straight-line: allocate via func277165, `*(ent+4) = arg + 19` (the
  `eType = event + 19` calibration, seen in the source rather than inferred), four gentity
  writes at `+536/+540/+568/+572`, a 12-byte vec3 copy truncated component-wise with
  `CVFI/CVIF`, then the origin setter and link.  No branch in it, so no gate there either.
* Still open, and now sharply bounded: **12 enqueues, 2 drains.**  Whatever admits an entry
  to the drain is the actual missing rule, and it is a property of the queue's state, not of
  pmove — which is why no `pm_flags` correlate.  Counting executions at offset+1 is the way
  to bisect any of this.

* **A `head -N` grep is not an absence result** (see the note on `+464` above); and hex
  offsets of *decimal* field numbers bite again here: `+104` is `0x68`, `+108` is `0x6C`,
  so watching `base+0x68` and concluding "the produced index never moves" was wrong.
* **The pc+1 convention applies to `OP_CALL` as well as `OP_STORE4`.**  `QVMREC_CALL`
  reported `pc=0x27474` for a call whose listing offset is `0x27473`; searching the listing
  for the reported value finds nothing, which again reads like a nonexistent instruction.
* **`QVMREC_CALL`'s window *is* the callee's argument list** — an earlier note here said
  otherwise and that was the mistake.  `OP_ARG n` writes at `caller_ps + n`, and the callee
  `OP_ENTER`s its frame size downward, so callee slot `60+n` lands exactly on `caller_ps+n`:
  the printed `+8/+12/+16` are arg0/arg1/arg2.  Verified two ways: the drainer's frame dump
  (`ps+68/72/76`) matches the caller's `+8/+12/+16`, and the values decode as coherent args.
  The same trick answers guard questions reading cannot — copy `arg0` out of the window and
  dereference the guard's offsets at entry, which is how `produced > consumed` was found
  while the operands looked "always equal" in a `head`-truncated histogram.
* **Swallowed build errors look like stale measurements.**  `... | tail -1` hid a
  `u32`/`i32` compile error; two measurement runs then used a binary from an hour earlier
  and their output was internally consistent enough to be believable.  Check the binary's
  mtime (and grep it for a string only the new code prints) before trusting a "measurement".

* **Grep hygiene, learned the hard way twice:** "no writes" from `grep ... | head -12` is not
  a result.  The claim that `+464` was never written came from a `head` that cut the matches
  for that address after showing eleven lines for the other one.  Count before concluding:
  `grep -c`, not `grep | head`.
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

## Reference sources: what is and is not available

A partial URT source tree sits at `/tmp/urtsrc` (not in the repo): `code/game/bg_public.h`
and `code/game/g_public.h` only — no `g_local.h`, no `g_weapon.c`, no `bg_classes.c`.  So it
cannot settle field offsets, per-weapon attack intervals, or the spread law.

It is also **older than the shipped 4.3.4 QVM**, and two independent checks prove it:

| | this header | shipped QVM (measured) |
|---|---|---|
| `MASK_SHOT` | `SOLID\|BODY\|CORPSE` = 67108897 | `100663297` = `SOLID \| 0x2000000 \| CORPSE` |
| `ET_EVENTS` | 13 | 19 |

Treat it as naming and orientation only — it explains what a field or mask is *for* — and
never as the source of a constant.  Both numbers above would have introduced real bugs if
copied.  The trap traces remain the authority; see the `ET_EVENTS` note in
`docs/free-for-all-spawn.md` and the `MASK_SHOT` comment in `fireWeapon`.

## The disassembly listing — where it actually is

`extracted/disasm/qagame.qvm.txt` (301,969 lines; the directory is 35 MB and also holds
`cgame.qvm.txt`).  This is the source of every `func<N>` name in these notes;
`tools/qvm_pc.py` parses it, and its `DISASM` constant points here.

## Backup exists (2026-12-27)

`~/backups/urt-extracted-20261227T195411Z.tar.gz` (9.1 MB compressed, sha256 in the sibling `.sha256` file)
holds `extracted/disasm/` (all three listings), `extracted/pk3/vm/` (the three `.qvm` files) and
`extracted/qvm/` (the generated tables). Verified, not assumed: `gzip -t` passes, and
`extracted/disasm/qagame.qvm.txt` was extracted from the archive and compared with `cmp` against
the working copy — byte-identical. Recreate a lost working copy with

```sh
tar xzf ~/backups/urt-extracted-20261227T195411Z.tar.gz -C ~/master/urt
```

This does not make the situation good, only survivable: the listing is still unversioned and still
unreproducible in-tree, so keep the archive out of `/tmp` (which this project has already wiped
once) and consider committing `disasm/` proper if the repo host tolerates 35 MB.

**It is gitignored** (`.gitignore:22 extracted/disasm/`, and `extracted/pk3/` on line 21 takes
the `.qvm` binaries with it), and there is **no disassembler in the repo or on PATH** — I
checked.  So this listing is a single copy on one disk, and if it is lost, every function name
in these documents becomes unverifiable and `qvm_pc.py --tally` stops working.  The `.qvm`
files are reproducible from the URT pk3; the listing is not reproducible at all.  Back it up
outside the repo tree (or drop the gitignore rule for `disasm/`) before doing any more
forensic work.  I wrote "tracked alongside cgame.qvm.txt" here the first time and that was
wrong, which is the same mistake as ever: describing the file instead of looking at it.

Line format, one instruction per line:

```text
217222(035086) 645774(009da8e) OP_DIVI
└─instr index──┘ └─byte offset──┘ └opcode┘  └arg, if any┘
```

Two traps that cost me hours each, three times over:

* **The interpreter's pc is the byte offset (second column), not the index (first).** Feeding
  an index in resolves to unrelated instructions and produces a confident, wrong function name.
* The argument sits after the opcode with **two spaces**, and comments start with `;`
  (`OP_CALL ; > func276208`). A regex anchored on one space silently drops every argument,
  which looks like "this function has no constants" rather than like a parse failure.

Quick shapes worth knowing: a store to `frame+offset` reads `OP_LOCAL n / OP_CONST off /
OP_ADD / OP_LOAD4 or OP_STORE4`, so a field write is three lines, and `OP_CONST` of a small
integer is a struct offset far more often than it is a literal value.

## Watchpoint addressing: two address spaces, and which one `QVMREC_WATCH` sees

`QVMREC_WATCH=<addr>,<len>` compares against the interpreter's raw `r1` at `OP_STORE4`. That
value is in **one of two conventions depending on how the address was formed**:

| how the address arises | what `r1` holds | example |
|---|---|---|
| `OP_CONST <small>` global access | data-segment-relative offset | the RNG state at **21044**, which is literally the `OP_CONST 21044` in `func36717` |
| arithmetic on a pointer received/passed through a trap | the **trap-visible** address, `0x2000000`-biased | `g_entities` at **34091368** = `0x208C008`, from `func180796`'s `(ent - 34091368) / 880` |

So watching `[573448, 574328)` — i.e. `34091368 − 0x2000000`, "the same place" — catches nothing
relevant: it is a different set of bytes in the first convention. The probe returned 96 writes
across 96 distinct addresses and none carried the player's known origin `(376, 696, 23.125)` or
the spawn view pitch, which is the tell that the base was wrong rather than that the field is
never written. For a struct reached through a pointer, watch `34091368 + off`, not the
subtract-the-bias form.

Practical consequence for the next attempt at the view-angle model: locating `client->ps`
(`viewangles` reportedly at `ps + 152`) needs the gclient array base, not the gentity base —
`ent->client` points elsewhere, and `ent` itself is only where `r.currentOrigin` lives. Deriving
that base from the disassembly (the `level.clients`/gclient array allocation, reachable by
looking at what `func180796`'s callers pass as `ent`) is the cheap way; a blind wide-range watch
is not, because a full 16 MB window over a 120-frame run is unusable noise.

Also worth keeping: `OP_CONST` values that are really float bit patterns (150.0 is
`1125515264`, 0.5 is `1056964608`, `1.0f/32767` is `939524352`) only look like large integers,
and hand-decoding them is unreliable — I got two of five wrong. Decode with
`struct.unpack('<f', struct.pack('<I', v))` in the same script that reads the listing.

## Instrumentation that does *not* work for the shot path (five attempts, so it is worth listing)

The goal was to find which routine perturbs the bullet's direction in `fire`. The approaches
that produced nothing, and why — recorded so the next session does not repeat them:

1. **`QVMREC_WATCH` on a trap-visible struct range works** (gentity+24/+28 gave the player's
   origin ✓), but it only sees *stores*, so it cannot reveal a field that is only ever read
   after being written once during spawn.
2. **`QVMREC_WPC=<pc>` produced zero `WPD` lines** for four candidate values: the byte offset of
   a store (`0xd3538`), the same store's listing index (`291854`), and two straight-line stores
   before the shot's conditional (`291874`, `291892`). The check at `src/vm/interp.zig:303` sits
   at the top of the single `.store4` case, so it is the right handler; the reason it never fires
   for this code is **not established**. Do not assume the knob works — verify it fires on some
   path first (nothing in the current tree demonstrates it on a store in `func291641`).
3. **`QVMREC_WB=<frame>` (which sets `store_trace_on`, printing `WS pc addr val` for every
   `OP_STORE4`) produced zero `WS` lines** for frame 42, a frame that definitely contains a shot.
   So either the trigger's frame comparison never matches, or the env name/parse differs from the
   call site at `tools/qvmrec/main.zig:1003`. Unresolved; a knob that silently prints nothing is
   worse than no knob, because it reads as "no stores happened".
4. **`QVMREC_FIND` runs at the end of the recording only**, so it can locate only values that
   *survive* to that moment. It succeeded for `ps` (the player's origin 376/696/23.125 is still
   there, and `viewangles[0]` was readable and unchanged — the fact that falsified my view-model
   claim), and failed for the muzzle point: scanning for the shot's `61.0` start z gave zero hits,
   because the muzzle and end vectors live in a buffer that later traces overwrite. Finding a
   transient buffer needs either a mid-run trigger or a store trace (see 2 and 3).
5. **Reading the shot's instruction window** shows only the *consumer*: `func291641` passes its
   vectors by address (pointer locals 152/156/160/164), so the perturbing code is elsewhere.

What is left, in order of promise: make the store trace fire and use its `pc` column directly
(that also settles the numbering question, since it prints `pc` unmodified); or read
`func291641` end-to-end tracking which local becomes the two vector buffers, then search the
listing for stores through those offsets; or, cheapest and most reliable, get the URT sources —
which would end this whole class of archaeology, at the cost of only matching the shipped QVM
where the 4.3.4 sources and the binary agree (see the pre-4.3 `bg_public.h` disagreement:
`MASK_SHOT` and `ET_EVENTS` were both different, so sources are guidance, not truth).
