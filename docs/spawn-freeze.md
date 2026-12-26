# The spawn freeze is ~350 ms, and the port says 1100 ms

Found while chasing the 208-trap gap in the `wpn` scenario.  It turned out to be
almost entirely this one number — and it cannot be fixed on its own.

## Measurement

Traces per usercmd frame, from the oracle (`G_GET_USERCMD` count = frame index):

```
live, serverTime advancing : 0 0 0 0 0 0 0 18 9 11 2 2 2 2 2 2 ...
wpn                        : 0 0 0 0 0 0 0 18 9 11 2 2 2 2 2 2 2 2 2 2 ...
```

Identical.  The spawn-sweep burst runs frames 8–10 and continuous move traces start
at frame 8 of a 50 ms run, so the freeze is **~350 ms**.  The port uses
`pm_time = 1100`, i.e. frame 22 — 14 frames of live client thinks short, which at
two-plus traps per frame is the whole 208.

Confirming it from the other side: with `QVMREC_NOFREEZE=1` (port-side experiment
flag, default off) the `wpn` diff goes **208 missing → 1 missing**, on firingrange
and mandolin alike.

## Why the value cannot just be shortened

Setting `pm_time = 350` alone:

```
wpn   : 208 missing  →  58 missing        (better)
live  : 0 value-diff → 470 value-diff     (broken)
move  : 0 value-diff → 470 value-diff     (broken)
dmg   : 21 value-diff → 3313               (broken)
```

Trap counts stay identical (`0 missing, 0 extra`); only the values diverge, i.e. the
port's *positions* do.  Reason: the game derives pmove's frametime from the command
(`cmd->serverTime - ps->commandTime`), the port steps a fixed 50 ms.  Under the old
harness every usercmd carried `serverTime = 0`, so the game moved the player nowhere
— and the port, frozen until frame 22, emitted nothing in those frames either.  Two
wrong facts cancelling exactly, which is how a 750 ms error survived every scenario
in the suite.

With a 350 ms freeze the port starts live thinks 14 frames early *and* steps them at
a fixed 50 ms while the game stands still.  Hence: land both together.

## The fix, as one change

1. Compute pmove frametime from `cmd.serverTime - ps.commandTime` (the port already
   parses the usercmd; `readUsercmd` simply drops the first word).
2. Then cut the freeze to ~350 ms and re-baseline every scenario.

Order matters for diagnosis: doing (1) first should be close to a no-op on the
current scenarios (their oracles have `serverTime = 0`, so pmove stops moving — which
will itself show up as value diffs, and *that* is the signal that the msec path is
live), then (2) restores the traces at the right frames.

## Ruled out on the way, all by measurement

For the `wpn` gap, none of these mattered — each was a plausible story until measured:

| suspected cause | test | result |
|---|---|---|
| `give` of a real weapon | `give ut_weapon_m4` vs an invalid name | identical traces |
| held attack button | `QVMREC_NOATTACK=1` | identical traces |
| extra client command ending the freeze | `QVMREC_CMD` = `status` / `frobnicate` / `say hello` / `give knife` in the live scenario | identical traces |
| `sv_cheats` | with and without `QVMREC_CHEATS` | identical traces |
| pmove running twice (`sv_pmoveDual`?) | snapvector count per frame; the cvar does not exist in this module | no such cvar, one pass per frame |

## Harness note this uncovered

Oracle files are tied to the record *encoding*.  After payloads started being
flattened onto one line (`\\n` escapes instead of a raw newline), the previously
recorded oracles began reporting 669–3313 "value diffs" across every scenario,
including `boot`, where no player exists.  Not a regression: re-record the oracles
whenever the recorder's output format changes.
