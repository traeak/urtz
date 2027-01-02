Engine notes
============

How the parts of the engine work, how each was tested against the original C,
and where it differs. How to build and play is in the [README](../README.md).

## The QVM layer

QVM layer (`src/vm/`), all Zig: the loader (`vm.zig`), the interpreter
(`interp.zig`) and the JIT (`jit.zig`, with an x86-64 backend for System V
and Windows, `jit_x64.zig`, and an arm64 one, `jit_a64.zig`). `vm_t`'s
layout is shared with the C engine (`types.zig`, offsets checked against
the C header in a test). `-Dqvm-jit=false` runs QVMs in the interpreter.
* `zig build test` runs 2,500 random, valid QVM programs (every opcode,
  unaligned access, block copies, forward and backward branches, computed
  jumps and calls, system calls that write VM memory and re-enter the VM)
  through the Zig interpreter, the JIT and the C interpreter they replaced
  (`code/qcommon/vm_interpreted.c`, kept as the reference), and compares
  results, the whole data memory and system calls, in Debug and optimised
  builds; deliberately broken builds of either fail it. The JIT stores what
  the interpreter stores, down to the return addresses it leaves in VM
  stack frames, so memory matches exactly. The same test runs the arm64
  backend under qemu (`-Dtarget=aarch64-linux-musl -fqemu`) and the
  Windows x64 one under Wine (`-Dtarget=x86_64-windows-gnu -fwine`), and
  checks the arm64 instruction encodings against the assembler's. Float arithmetic there only sees finite
  values: which NaN's bits an operation on two NaNs returns is unspecified
  (the optimiser may swap operands), in C and in any JIT too. NaN and
  out-of-range float-to-int, undefined in C, are tested separately (x86's
  INT_MIN).
* In the engine, `URT_VMTRACE=<file>` logs every VM entry and system call.
  In a scripted game (menu, map load, play, `vid_restart`) the Zig and C
  interpreters make the same calls until timing makes runs diverge, as two
  runs of the C one also do: ui ~139,000 calls (the same as C vs C), game
  19,623 (the same), cgame 31,000-37,000 (C vs C reached 230,000 in one
  pair; the split is a snapshot arriving a frame earlier or later); the
  JIT likewise (ui ~140,000, game 19,623, cgame 31,878 with client-time
  values masked). Screenshots match apart from the fps counter, for the
  interpreter and the JIT, on Linux and (JIT) Windows under Wine.
* On x86-64 there are two translators. `flow.zig` checks that a program has
  the shape compilers make: a row of functions, branches that stay inside
  them, and an operand stack whose depth is known at every instruction. If
  so (cgame, ui and game all are), `jit_x64_fast.zig` keeps values in
  registers, puts constants and addresses into the instructions that use
  them, and accesses the stack frame that ENTER checked without a mask;
  other addresses are masked as before. Its code is 3.5 times smaller
  (cgame 1.4 MB, was 4.8, without the call table). A program of another
  shape gets `jit_x64.zig`'s code, which checks everything. What a valid
  QVM can't notice: in the fast code a call that doesn't land on an ENTER, a
  computed jump out of the function or to where a value is on the operand
  stack, and a programStack that runs below 0 are errors, where the slow
  code and the interpreter carry on; and a function that returns nothing
  returns 0, not what the operand stack held. arm64 has only the slow kind.
* `zig build test-vm` runs only the tests of this layer.
* Speed, on a dedicated server with 10 bots at `timescale 8` for 25 s
  (83% of its CPU in the C interpreter): the Zig JIT uses 1.0 s of CPU,
  the C JIT it replaced 1.7 s, the Zig interpreter (threaded dispatch:
  each opcode jumps straight to the next) 2.1-2.4 s, the C interpreter
  2.9-3.3 s. Its code for the game QVM was 8.0 MB on x86-64 (including
  its 2.4 MB jump table; the C JIT's was 9.4 MB), 9.4 MB on arm64.
  The fast code, measured later on a slower day for the machine: 1.0 s
  where the slow code takes 2.0, and 3.9 MB. Replaying a demo, cgame and ui
  take a quarter of the processor cycles they took, as many as in Quake3e.
* The fast code against the interpreter on the real game QVM: `qvmrec`'s
  six scenarios on four maps, up to 400 frames each, make the same system
  calls, and leave the same data segment after every call into the VM.
* arm64: the dedicated server, built static for arm64 Linux, runs the game
  QVM compiled under qemu (bots, `map_restart`). macOS on Apple Silicon
  maps the code `MAP_JIT` and flips it between writable and executable;
  that, and Windows on ARM, compile but have not run.
* Differences from the C interpreter, invisible to a valid QVM, in the
  Zig interpreter and the JIT alike: every data access is masked into the
  VM's memory (the C left stack-relative ones unchecked), the operand stack
  is a ring, jump and call targets are checked (and the interpreter's
  return addresses; the JIT's are native), and integer division by zero
  is an error instead of a crash. The JIT also bounds native recursion
  (128 KiB of stack per VM entry). That closes the VM's own holes against
  a hostile cgame/ui QVM from a server; for its system calls, see below.
  A QVM can still loop forever.
* System-call pointers are checked (`src/vm/args.zig`). Every pointer
  argument in the game, cgame and ui handlers (`sv_game.c`, `cl_cgame.c`,
  `cl_ui.c`) goes through `VMS` (a string: its NUL inside the VM's
  memory), `VMB` (`len` bytes), `VMT` (one struct), `VMV` (a `vec3_t`) or
  `VMN` (`count` structs, overflow-checked). If what the engine will read
  or write leaves the data segment, or a length is negative, that is
  `ERR_DROP`, naming the module and the call. The sizes are what the
  callee actually touches, not the prototype:
  * `CLUI_GetCDKey` writes 17 bytes.
  * `MarkFragments` reads `points[0]` even when there are no points.
  * `PC_SourceFileAndLine` writes a name of unknown length, so it goes
    through an engine buffer and is copied out checked.
  * An entity array from `G_LOCATE_GAME_DATA` must hold `MAX_GENTITIES`
    entities and `MAX_CLIENTS` clients, at least the shared structs' size,
    because the server indexes it up to there later.
  * The strings `GAME_CLIENT_CONNECT` returns are checked too.

  Every shared struct has the same size in the 64-bit engine as in the
  32-bit QVM, except botlib's console message, of which only the part
  before its two pointers is written. Callees that wrote beyond what they
  were given are now bounded:
  * botlib's synonym replacement, which lengthens strings in place,
    including an engine stack buffer that holds players' chat;
  * chat variables appended to a 256-byte stack buffer;
  * `BotMatchVariable`'s read, and size 0;
  * file, character and map names;
  * fuzzy-weight inventory indices, now below 256 at parse time;
  * `BotImport_Print`'s `vsprintf`;
  * `SV_GameSendServerCommand`'s `sscanf`, which had unbounded `%s` into
    32-byte buffers and an unchecked client index, and used fields it
    hadn't parsed;
  * `BOTLIB_USER_COMMAND`'s client number, and `NET_SENDPACKET`'s socket
    and length (the loopback copies into a 1,400-byte buffer).

  `UI_Q_VSNPRINTF`, which takes the module's `va_list`, is refused;
  UrT 4.3.4's ui doesn't use it. A native (dll) module's pointers are
  passed through. Tests:
  * Unit tests cover each check's edges.
  * A generated hostile qagame (23 cases, in the scratch harness only,
    not in `zig build test`) puts each kind of argument exactly at the end
    of the segment, which passes, and one byte further, which drops, on
    the JIT and the interpreter. The previous build lets all 14 bad cases
    through silently.
  * UrT 4.3.4's own modules raise none of these: bots in three game
    types with chat and `map_restart`, the menu, map load, `vid_restart`,
    and demo record and playback. That run caught two things. The game
    reads -1 bytes from a file that failed to open, so `FS_Read` with no
    file checks nothing. And it exposed the `sscanf` bug above.

  Not covered:
  * non-pointer arguments in general (handles and indices are left to
    the callees);
  * `Q_strncpyz`'s `ERR_FATAL` on a zero size, which a module can use to
    quit the game.
* Engine errors raised inside a system call longjmp out through JIT code.
  On Windows the engine's `setjmp` is the plain one
  (`__USE_MINGW_SETJMP_NON_SEH`): the SEH-unwinding one needs unwind
  tables the generated code doesn't have, and hangs (shown under Wine by
  the test).
* In a Debug build the QVM module is still built optimised (ReleaseSafe,
  all safety checks on): unoptimised, the server benchmark above takes
  9.8 s of CPU instead of 3.4 s.

## Images

JPEG (`src/image/jpeg.zig`, client only): the decoder behind texture
loading and the encoder behind `screenshotJPEG` and motion-JPEG `video`,
replacing the IJG JPEG library 6 (`code/jpeg-6`, now only built as the
test's reference) and the libjpeg glue that was in `tr_image.c`.
* Output is bit-for-bit jpeg-6's: the float inverse and forward DCTs,
  "fancy" upsampling, the YCbCr tables, the encoder's subsampling,
  edge padding, quantiser rounding and header layout are ported step for
  step. clang fuses `a * b + c` in that C into a fused multiply-add when
  the target has one (arm64; x86 with FMA, such as a `-mcpu=native`
  build), so the Zig does too, on the same targets.
* `zig build test` decodes 7,680 files made by jpeg-6's own encoder (every
  sampling layout it handles, grayscale, CMYK, YCCK, restart intervals,
  quality 1-100, 24 sizes from 1x1 to 257x13) and 9,589 truncated or damaged ones
  with both decoders and compares the pixels; encodes 400 images both ways
  and compares the bytes; and throws 23,000 files with damaged headers at
  the Zig decoder alone (jpeg-6 reads out of bounds on those). It passes
  natively (with and without FMA), on arm64 under qemu and on Windows
  under Wine; deliberately broken builds fail it. `JPEG_CORPUS=dir` adds
  `dir/00001.jpg, 00002.jpg, ...`: all 3,315 JPEGs in the UrT 4.3.4 pk3s
  decode identically (natively, in ReleaseSafe, and on arm64 under qemu).
  In the game, screenshots (GL and SDL GPU) match the jpeg-6 build's
  except for the clock and what two runs of either build differ in; the
  encoder's exactness rests on the test, as the clock changes the bytes
  of any in-game JPEG. Motion-JPEG `video` (demo playback) writes AVIs
  that ffmpeg decodes.
* Differences: every read is bounds-checked (Q3's jpeg-6 data source read
  4 KiB at a time past the end of the file); a file that ends early
  decodes as if padded with zero bits; an overfull Huffman table is an
  error; RGB files (Adobe transform 0), which Q3's jpeg-6 build refused,
  decode. Refused although jpeg-6 took them: a scan listing the
  components out of frame order, and 2-component files (which LoadJPG
  turned into garbage). A bad
  JPEG drops to the menu (`ERR_DROP`) instead of quitting the game
  (`ERR_FATAL`). The encoder stops at the end of its buffer: the old one
  wrote past it (noise at quality 100 takes more than the 4 bytes a pixel
  it was given); a video frame that does not fit is written empty, which
  AVI players take as a dropped frame.
* Progressive and arithmetic-coded files are still refused, as jpeg-6
  was built without them.
* Decoding works on eight or sixteen values at once (`@Vector`): all
  3,315 JPEGs of the game take 1.9 s, 4.9 s before, with the same pixels.

TGA, BMP, PCX and PNG (`src/image/tga.zig`, `bmp.zig`, `pcx.zig`,
`png.zig`, client only): the decoders behind `LoadTGA`, `LoadBMP`,
`LoadPCX32` and `LoadPNG`, replacing the C ones in `tr_image.c` (now
`test/image_ref_loaders.c`, the test's reference) and `code/qcommon/puff.c`
(their inflate; PNG uses `src/inflate.zig`). `src/render/image.zig` reads
the file and calls `IMG_Load`; each failure still ends as it did: a bad
TGA or BMP drops to the menu with the same message, a bad PCX or PNG
gives no image and the next format is tried.
* `zig build test` loads generated files both ways and compares pixels,
  outcome and message: TGA types 2, 3 and 10 at every depth with RLE
  packets across rows; BMP 8/24/32 bit, negative heights too; PCX with
  runs past the row end; PNG in every colour type and bit depth, every
  filter, Adam7, PLTE, tRNS, split IDATs, stored and compressed; then
  13,000 truncated or damaged copies and every refusal. `IMAGE_CORPUS=dir`
  adds every image in `dir/*.pk3`: the 3,749 TGAs (types 2, 3 and 10, 24
  of them top-down) and 14 PNGs of UrT 4.3.4 decode identically, in
  495 ms against the C's 687 (ReleaseFast). It passes natively, in
  ReleaseSafe, on Windows under Wine and on arm64 under qemu. In the
  game, screenshots differ from the old build's only as much as two runs
  of either build do.
* Every read is bounds-checked: past the end of a file a TGA or BMP reads
  zeros (as the C did from whatever followed it in memory) and the
  console warns that it is truncated.
* Fixed: a BMP's header was read through `long`, 8 bytes on 64-bit Linux
  and macOS, so those builds refused nearly every BMP; it is read as
  32-bit and Windows builds read it. 16-bit BMPs are decoded (the C read
  them from its own output). A PCX run past the end of the last row no
  longer writes past the image. PNG: an RGB 8-bit tRNS colour is matched
  on blue (the C compared the next pixel's first byte); Adam7 images under
  5 pixels wide decode (the C misread every pass after an empty one);
  zero-length chunks no longer derail the chunk walk. Refused, where the C
  overran memory: a PLTE of over 256 entries, chunk lengths of 2 GiB and
  more, sizes whose width x height x 4 wrapped in 32 bits, less than 6
  bytes of image data, and images of over 0x1FFFFFFF pixels.
* Kept: a top-down TGA loads bottom-up with the old warning; BMP rows are
  not padded to 4 bytes and the data offset is ignored; PNG checks no CRC,
  zlib header or Adler sum, and the data must inflate to exactly the
  image's size.

pk3 reading (`src/fs/pk3.zig`, through `code/qcommon/pk3.h`): replaces
`code/qcommon/unzip.c` (unzip 0.15 with a copy of zlib 1.1.3's inflate,
now only built as the test's reference). `files.zig` opens a pk3 once,
parses its central directory into memory and opens a reader per file;
a file read whole is unpacked by `src/inflate.zig`. So is one read in
pieces if it is no bigger than 1 MB, or once a read asks for three quarters
of it (a sound, after its header), and then kept until it is closed; the
rest (music), and any file with something wrong, by `std.compress.flate`.
* The same pk3s load with the same entries, CRCs and sizes, so pure
  checksums (`sv_paks`) are unchanged: unzip.c's rules are kept, down to
  where it looks for the end record, bytes before the archive, a name
  cut at 255 characters or a NUL, and the list ending at the first bad
  directory entry.
* Each open file has its own reader. unzip.c had one "current file" per
  pk3, shared by every file `files.c` opened from it, so opening a second
  one broke a read in progress (and a "unique" open copied the pk3's
  state, pointers included).
* zlib 1.1.3's double free on bad dynamic Huffman tables
  (CVE-2002-0059) was never fixed in Q3's copy: a damaged or crafted pk3,
  which a server can make a client download, freed memory twice and
  decoded with freed tables. Both of ours report bad data instead;
  `PK3_Read` then returns -1 and zeroes the caller's buffer, and the file
  reads as damaged from then on.
* unzip.c read headers past the end of a truncated file as stack garbage
  (its `getShort`/`getLong` ignore short reads); `pk3.zig` treats them as
  missing. It also refuses what unzip.c read as garbage or looped on:
  encrypted entries, entries whose data runs past the end of the file,
  and stored entries whose two sizes differ (unzip.c's read never ended).
  A file in a pk3 that does not open is skipped with a warning, so the
  search goes on to the next pk3. As before, CRCs of the data are not
  checked and Zip64 is not read. Archives over 2 GB seek with 64-bit
  offsets on every OS.
* `zig build test` makes 36 archives (stored and deflated entries, data
  descriptors, a stub before the archive, comments, extra fields, long
  names, names with a NUL, 600 entries, empty files). Both readers must
  refuse 14 of them (no entries and no stub; an end record signature in
  the comment). It damages the other 22 3,980 times and compares the two
  readers: entry lists and which entries open
  must match except where unzip.c reads past the end of the file or
  `pk3.zig` is stricter as above. Intact archives must read back exactly
  what went in, both ways, in odd-sized pieces, after a rewind too.
  Damaged ones are not inflated by unzip.c (the double free), but an
  entry the damage missed must still read back as before. Files of one
  pk3 read interleaved must not disturb each other. It passes natively,
  on arm64 under qemu and on Windows under Wine. `PK3_CORPUS=dir` adds
  `dir/*.pk3`: all 23 UrT 4.3.4 pk3s (1.6 GB, 10,578 files) list and read
  identically, and damaged copies of the small ones behave. In the game,
  the dedicated server's `sv_paks` match the unzip.c build's, bots play,
  the client's screenshots match except for the clock, and the menu music
  streams from its pk3.
* Speed: `PK3_BENCH=dir` reads every file of `dir/*.pk3` both ways: 2,980 MB
  of UrT's took unzip.c 8.0 s, `std.compress.flate` 11.2 s, and take
  `src/inflate.zig` 4.7 s (fast, x86_64).

Unpacking (`src/inflate.zig`), written from RFC 1951: memory to memory, with
all of the packed data there, which is what makes it simple and fast. Several
codes are looked up from 64 bits at once in tables of 2,048 and 512 entries,
and copies go 8 or 16 bytes at a time.
* The data can be a stranger's and a fast build has no bounds checks. So a
  step without checks of its own is only taken while there are 16 more bytes
  to read and room for 276; near either end each bit and byte is checked. A
  copy from before the start is refused everywhere.
* It accepts what `std.compress.flate` accepts. `zig build inflate-test`
  compares the two on packed data and on streams of random codes (codes of 15
  bits, copies from 32 KB back, codes without any distance), whole, cut off
  at any byte and damaged, into rooms of the exact size and smaller: the same
  verdict, and the same bytes up to the damage. `INFLATE_FUZZ=n` for more.
* A file with damage after the size it should have can be refused when read
  in pieces and not when read whole, as std looks further ahead.
* A PNG gets no more memory than its data could fill (1,032 times its size).
* Until a map is up (demo, 1280x720, all of the run from start to quit, about
  3.6 s of which is starting): Oaks 7.36 to 6.69 s and Paris 6.96 to 6.23 s
  with everything on, 6.48 to 5.71 and 6.12 to 5.44 s at low settings, about
  the same on one core. On a Ryzen 5 3600 with a Radeon RX 6500 XT, low
  settings, 0.6 s of it starting: Oaks 4.09 to 3.03 s (Quake3e 3.2) and Paris
  3.71 to 2.65 s (2.8). What is left is mostly unpacking still (23% of the
  samples) and JPEGs (25%).

## Network messages

Network messages (`src/net/msg.zig`, C ABI in `src/net/msg_c.zig`):
replaces `code/qcommon/msg.c` and `huffman.c` (now only built as the
test's reference): the bit stream, the Huffman coding of every packet,
and the delta compression of usercmds, entities and player states.
* What goes over the wire is bit-for-bit what the C code sent and
  accepted, so protocol 68 servers, clients and demos mix freely. The
  message Huffman tree is still built the same way, by feeding the adaptive
  coder msg.c's symbol counts (40 ms at startup, once; msg.c built two
  copies), and then turned into tables: its longest code is 11 bits, so a
  symbol decodes in one lookup. Quirks of the protocol are kept: a key
  masks one bit more than the field (a 16-bit field is xored with 17 key
  bits), and decoding garbage can yield symbol 256 (the tree's NYT leaf).
* A server could crash or take over a client: an entity or player state
  delta's field count is a byte from the packet, and msg.c used it to walk
  its field table, past the end for anything over 51 (48), and in front of
  it for a truncated message (-1); the garbage offsets it found there said
  where in memory to write the next values. Such a delta now drops the
  connection (`ERR_DROP`).
* No read goes past the message's buffer: msg.c read on as long as the
  caller asked (Huffman, byte-aligned and `Huff_Decompress` reads alike);
  past the buffer the port reads zeros. Bytes between the message's end and
  the buffer's end still read as they did.
* No write goes past it either: msg.c checked for 4 free bytes, but a
  Huffman-coded 32-bit value can take 44 bits. A write that does not fit
  now sets `overflowed` and writes nothing, as the next write would have.
* `Huff_Decompress` (connect packets, from anyone) and `Huff_Compress`
  padded their output with uninitialised stack bytes; now zeros.
* (int) of an angle out of int range (NaN, inf, huge) is undefined in C
  and x86 and arm64 builds sent different bytes; the port sends 0
  everywhere, as x86 did.
* `zig build test` runs the port against the C code over the same buffers
  (the C code's followed by zeroed slack, so its over-reads and
  over-writes show): every byte's code; random writes of every width,
  byte-aligned or not, with the only refusals where msg.c ran past the
  buffer; random reads of random bytes; strings, angles, keyed floats;
  usercmd, entity and player state deltas with NaN, inf, -0.0, small
  integers and huge floats, read back from what was written and from
  garbage, `cl_shownet` output included; `Huff_Compress`/`Huff_Decompress`
  of text, random and skewed data, intact and damaged. Errors must match
  (msg.c's `Com_Error`s are caught with `longjmp`). Passes natively, on
  arm64 under qemu and on Windows under Wine. In the game, old servers
  and new clients and the reverse connect and play, bots and all; demos
  recorded by either client play back in both with identical screenshots
  but for the clock; 20,000 random `connect` packets leave the server
  running.
* Speed (`MSG_BENCH=1`, ReleaseFast, x86_64): writing 20,000 snapshots of
  64 entities and a player state takes 264 ms instead of 454 ms; reading
  them 159 ms instead of 205 ms.

## Collision

Collision maps (`src/cm/load.zig`, reading BSP files through
`src/bsp/bsp.zig`): replaces `code/qcommon/cm_load.c` (now only built as the
test's reference), which builds the collision map (`cm`) from a `.bsp` for
the traces, point and leaf queries, PVS and area portals of
`src/cm/query.zig`, `src/cm/boxtrace.zig` and `src/cm/patchcollide.zig`
(below) on the server and the client; the renderer's map loading follows.
* The same maps load into the same structures with the same checksum and
  the same errors. What `cm_load.c` took on trust is now checked, so a map
  cannot send the collision code, the PVS or the area bits out of bounds
  or into a loop:
  * every lump lies within the file;
  * node planes and children are in range;
  * brush sides are in range, including the six a brush's bounds are read
    from;
  * leaf brush and surface ranges are in range, and so are the numbers in
    them;
  * submodel ranges are in range;
  * patch vertexes and shaders are in range;
  * the node tree is a tree (no loops, no node reached by two paths,
    which would make traces exponential) at most 4,096 deep (UrT's deepest
    is 66);
  * a leaf's cluster is -1 or a row of the visibility data, which must be
    as long as its header says;
  * areas number at most 256 (the snapshot's area bits).

  Empty lumps may point anywhere, as before.

  Such a map drops to the menu (`ERR_DROP`) with a message. The entity
  string is always NUL-terminated. Submodels' brush and surface lists now
  live at the end of `cm.leafbrushes` and `cm.leafsurfaces` instead of
  being reached by index arithmetic across the hunk.
* `cm_patch.c` gets two fixes for what only a damaged map has. A patch too
  large or too curved for the 129x129 grid was subdivided past the end of
  that stack array, and a facet with more than 26 bevels was written past
  its arrays, with only a printed "too many bevels". Both now drop the map.
* `zig build test` generates maps (axial and slanted brushes, a random BSP
  tree, areas, clusters with and without visibility data, patches, inline
  models) and loads them both ways. The structures must match, pointers as
  indexes, and so must 400 random box, point and capsule traces, point
  contents, leaf lists, PVS rows and area bits per map, before and after
  area portals open. Maps `cm_load.c` refused must be refused with its
  message. Damaged maps go through the Zig loader alone: each one it accepts
  must pass an invariant check of every index the collision code follows
  (patch facets' planes included), and survive the queries. There are
  3,000 randomly damaged maps, and a map with every word set in turn to
  each boundary value (0, ±1, every lump's count and its neighbours, the
  extremes: 90,000 loads). Patches with control points that are NaN, inf,
  huge, spirals or all equal load the same both ways. `CM_FUZZ=n` runs n
  random maps instead of 3,000: 300,000 pass. `BSP_CORPUS=dir` adds every map in
  `dir/*.pk3`: all 36 maps of UrT 4.3.4 (7,555 patches) match, 3,000
  queries each. In the game, old and new servers and clients play
  together with bots, the new server loads every map, a listen server's
  screenshots match the old build's within noise, and demos play in
  both clients.

Collision queries (`src/cm/query.zig`): replaces `code/qcommon/cm_test.c`
(now only built as the test's reference): the leaf a point is in, the
leaves and brushes a box touches, the contents at a point (also for a moved
and turned model), a cluster's PVS row, and the area flood that area
portals open and close, with the area bits of snapshots. The traces
(`src/cm/boxtrace.zig`, below) use its leaf listing and bounds tests.
* The answers are `cm_test.c`'s, bit for bit, with its errors. Its bounds
  tests add `SURFACE_CLIP_EPSILON`, a double, so they compute in double, as
  the C did; float arithmetic differs near the edges of large boxes.
* With no `cm_noAreas` cvar yet (no map ever loaded), the area queries read
  it as 0 instead of dereferencing NULL.
* The collision map test above now runs these against `cm_test.c`, adding
  transformed point contents, brushes in a box (with lists of 1 to 64),
  areas connected, and runs with `cm_noAreas` set. Some queries start on a
  brush's face or take a box touching one, where `<` and `<=` part; and
  200,000 bounds tests near their edges (sizes up to 2^24) must answer as
  the C does. The C side is built with `-ffp-contract=off`. The 36 UrT
  maps match. Bugs planted in the port (a test done in float, a `<` for
  `<=`, a missed flag, a skipped flood, a wrong sign) fail it.

Collision traces (`src/cm/boxtrace.zig`): replaces `code/qcommon/cm_trace.c`
(now only built as the test's reference): `CM_BoxTrace` and
`CM_TransformedBoxTrace`, sweeping a box, point or capsule through the
world's BSP tree or a model, with position tests (a move that goes nowhere)
and the capsule model handle's sphere, cylinder and capsule shapes.
Patches are traced by `src/cm/patchcollide.zig` (below), through the same
`traceWork_t`.
* The traces are `cm_trace.c`'s, bit for bit. Where its expressions mix
  floats with double constants (`SURFACE_CLIP_EPSILON`, `1.0`, `fabs`)
  they are computed in double and rounded as C stores them; the rest is
  float, in the C's order. Its quirks are kept: the capsule handle is
  model 254 (so only maps of over 254 models can use it, with that model's
  bounds), and a box traced against it keeps the bounds of its unshifted
  move. The C's Debug-only assert that a hit plane has a unit normal is
  left out, as a damaged map can break it. Like the area queries, it reads
  a missing `cm_noCurves` cvar (no map ever loaded) as 0.
* The collision map test compares them with `cm_trace.c` over the same
  maps, now with slanted node planes and, in one map of six, 255 or 256
  models (model 254 about the origin, for the capsule handle). Its queries
  add position tests, point traces, NULL boxes, transformed traces of
  inline models and temporary boxes, traces starting and ending near the
  model traced against or near a patch, boxes flush with brush faces (and
  a quarter unit off), the capsule handle, and runs with `cm_noCurves`.
  120,000 brush, sphere and cylinder cases at their edges (faces nudged by
  ulps, spheres grazed at their radius, slanted sides, turned capsules)
  compare the primitives directly. The 36 UrT maps match, 3,000 queries
  each. Of 20 bugs planted in the port, 13 fail it. The 7 that pass are
  doing in float four of the fractions and bounds that C rounds from
  double, and three comparisons that differ only at an exact tie (`<` for
  `<=`, a sign test at zero): at most an ulp or a tie, which random maps
  do not reach. They are left uncovered.
* In game, bots on casa, abbey, turnpike and algiers play as with the C,
  and a recorded casa bot game plays back the same in every frame (all
  479, but for the HUD clock).

Curved surfaces (`src/cm/patchcollide.zig`): replaces `code/qcommon/cm_patch.c`
and the parts of `cm_polylib.c` it used (both now only built as the test's
reference). `CM_GeneratePatchCollide` flattens a Bezier patch into facets
(a surface plane bounded by border and bevel planes) as a map loads;
`CM_TraceThroughPatchCollide` and `CM_PositionTestInPatchCollide` sweep a
box, point or capsule against them; `CM_DrawDebugSurface` draws the facets
last hit (`r_debugSurface 1`).
* The facets and traces are `cm_patch.c`'s, bit for bit. Where it compares
  a float with a double constant (the 0.1 and 0.0001 epsilons,
  `SURFACE_CLIP_EPSILON`), halves with `0.5` or adds `fabs()` of one, the
  port works in double as C did; the rest is float in the C's order. The
  windings `cm_polylib.c` took from the zone live on the stack.
* Changed, where the C read or wrote outside its arrays (degenerate or
  damaged patches only), in the reference too, so both sides agree:
  * the edge plane of a grid square with no plane at all (its points on a
    line) is none; the C built it from `planes[-1]`, whatever lay before
    the array;
  * a facet with all 26 border slots used is refused ("too many bevels")
    rather than given its back plane one slot past the end;
  * a winding chopped into more points than it holds is refused before it
    is written, not after;
  * a point trace before any map was loaded reads `cm_playerCurveClip` as
    0 instead of dereferencing NULL.
* Beyond the maps (the 36 UrT maps' 7,555 patches match), a direct test
  generates 6,000 patches shaped for `cm_patch.c`'s edge cases: flat and
  axial, curved, bulging exactly to the subdivision threshold, wrapped
  (first and last columns within 0.1, an ulp either side), with repeated
  columns or rows, with points on a line, from 3x3 to 33x17. Both sides
  must build the same facets or refuse with the same message (63 are);
  then boxes, points and capsules are traced and position-tested against
  both (from control points, flush with axial planes, along one axis, with
  `cm_playerCurveClip` on and off), and both draw the same debug surface.
  Of 27 bugs planted in the port, 20 fail it. Of the 7 that pass, four
  cannot change a result (a float rounding where C rounds a double: the
  same float within map bounds; a `<=` against an epsilon no float
  difference can equal), two differ only for a NaN distance or a capsule
  exactly square to a plane, and one (a third repeated column) is not
  reached, as subdivision collapses such columns first.
* In game, the same bot games run as with the C, and the recorded casa
  game plays back the same in every frame.

## The renderer, part by part

World maps for the renderer (`src/render/bsp.zig`, through the same
`src/bsp/bsp.zig`): replaces `code/renderer/tr_bsp.c` (now only built as
the test's reference). `RE_LoadWorldMap` builds the renderer's world
(`s_worldData`, `tr.world`) from a `.bsp`: shaders, lightmaps, planes, fogs,
surfaces (faces, patches, triangle soups, flares), leaf surface lists, the
node tree, inline models, visibility, the entity string and the light grid.
Patch subdivision and LoD crack stitching have files of their own (below).
* The same maps give the same world, registering the same shaders, images
  and models in the same order, with the same messages. What `tr_bsp.c`
  took on trust is now checked, so a map cannot send the renderer out of
  bounds:
  * vertex and index ranges of faces and triangle soups, and face indexes;
  * patch sizes (the control points go to a 32x32 array on the stack);
  * leaf surface lists and their values, and node planes and children,
    with the same tree check as the collision map (the parents are set
    along it, and `R_SetParent` recursed);
  * submodel surface ranges, and a model table that is full (`R_AllocModel`
    returning NULL was only asserted);
  * fog brushes and sides (an unsigned test let every side through when a
    map had fewer than six);
  * leaf clusters and areas, the visibility rows, and the light grid's
    size (a `gridsize` of 0 or a grid larger than its lump);
  * terminated shader names (an unterminated 64-byte name overran
    `R_FindShader`'s `MAX_QPATH` copy) and the entity string (`strcpy` ran
    past an unterminated one).

  Such a map drops to the menu with a message. A surface's fog or lightmap
  number out of range (a lightmap below `LIGHTMAP_2D` indexed
  `tr.lightmaps` with it) or a fog's bad visible side is set to nothing
  with a warning, as `tr_bsp.c` already did for faces of too many points.
  The map file is now freed when a load fails.
  The world's size (for listing) is how far the hunk moved over the load,
  as in `tr_bsp.c`. While temporary memory is in use, as the map file is,
  the hunk keeps whichever side it last chose for permanent memory, which
  can be the high side, growing down; the size is then below 0. The first
  version of the port took it as unsigned, and a Debug or ReleaseSafe
  build stopped with an overflow loading ut4_casa (ReleaseFast does not
  check, and got the same size as `tr_bsp.c`); a test now loads maps with
  a hunk that grows down.
* Stitching (first moved to `tr_stitch.c`, now `src/render/stitch.zig`)
  gets two fixes (made in `tr_bsp.c` too, which stays as the reference the
  tests load maps with):
  * `R_TryStitchingPatch` kept a pointer to its patch across a stitch that
    could replace and free it (a patch stitched to itself), then read the
    freed grid, which `Z_Free` fills with `0xaa`.
  * A stitch found walking an edge backwards inserts the vertex at `k-1`
    but took the LoD error at `k+1`: the wrong vertex's, and for the first
    one past the end of the array. There the zone keeps its trash marker
    (`ZONEID`, about 3e-39 as a float) or a free block's padding. A row is
    drawn while its error is under `r_lodCurveError` over the distance, so
    with the marker the inserted row was drawn at any distance while the
    vertex it matches on the other patch was dropped, a T-junction where
    the crack was, unless `R_FixSharedVertexLodError` later copied the
    other patch's error over it. It now has its own vertex's error.

  The stock maps stitch the same number of cracks as before.
* `zig build test` generates maps (faces, including ones of too many
  points; patches in strips that share edges, so stitching runs, and
  patches cut from one sheet, turned, reversed and shuffled, some in
  another LoD group, some with repeated points or points exactly 0.1 or
  0.01 apart; triangle
  soups; flares; fogs; lightmaps; visibility; a light grid; `gridsize` and
  `remapshader` keys) and loads them both ways under varied settings
  (overbright shifts up and down, `r_vertexLight`, `r_lightmap 2`,
  `r_fullbright`, `r_singleShader`, shared visibility, subdivision). The
  worlds must match, pointers as indexes, and so must a log of what each
  asked of the renderer (shaders, images and a hash of their pixels,
  models, remaps, messages), the inline models and the entity tokens. Maps
  `tr_bsp.c` refused must be refused with its message. The C is built
  without floating-point contraction for this, so its sums round as the
  Zig's do. The test's `ri.Malloc` follows each block with bytes that
  change from call to call and `ri.Free` fills the block with `0xaa`, so a
  read past the end of one or of a freed one shows as a difference (the
  two fixes above were found so). Damaged maps go through the Zig loader alone: each one it
  accepts must pass an invariant check of everything the renderer
  follows. There are 2,000 randomly damaged maps (`R_FUZZ=n` runs n:
  200,000 pass), and a map with every word set in turn to each boundary
  value (108,000 loads). `BSP_CORPUS=dir` adds the 36 maps of UrT 4.3.4, which match
  under the game's settings and under random ones. In the game,
  screenshots of four maps (fog, the most curves, the most lightmaps) and
  of `r_vertexLight 1` match the old build's within noise, with the same
  messages and stitched cracks; bots play and demos play back.

Curved surfaces (`src/render/curve.zig`): replaces
`code/renderer/tr_curve.c` (now only built as the tests' reference).
`R_SubdividePatchToGrid` turns a patch's control points into a grid of
vertexes, subdividing each row and column until it is within
`r_subdivisions` of the curve, dropping colinear ones, and computing
normals (across the seam of a patch that wraps), bounds and the LoD
errors; `R_GridInsertColumn` and `R_GridInsertRow` give a grid the vertex
a stitch adds. Stitching (`src/render/stitch.zig`, called by map loading)
replaces `tr_stitch.c`, which is gone; `tr_bsp.c`
keeps its own copy as the reference.
* The same patches give the same grids. Patches with a side below 3 or
  even are now refused when the map loads ("bad patch size"): subdividing
  one read control points it did not have, and collision loading already
  refused them, so no map that loaded before is refused now. A test gives
  a drawn patch sides of 0 to 4 and 64, and fails with the old check.
* The grid's control points (186 KB) are no longer on the stack.
* As before, a map refused after its patches were subdivided leaves their
  grids allocated with `ri.Malloc` (`tr_bsp.c` did the same).
* `zig build test` subdivides generated patches both ways (smooth, flat,
  wrapping around either side, degenerate with repeated points, whole
  numbers, NaN and infinite points, all one point, long and thin up to
  the 65-vertex limit, under several `r_subdivisions`), then gives each up
  to 12 columns and rows as stitching would, some taking their point from
  the grid being replaced, until one would pass the limit. Every vertex,
  bound, origin, radius and LoD error must match (NaN by class), over an
  `ri.Malloc` that puts guard bytes after each block; `CURVE_CASES=n` runs
  n patches. Map loading compares the stitched grids (above). Of 45 bugs
  planted in the two ports (in subdivision, wrapping, normals, culling,
  flipping, the size limit, each insert, the edge walks, LoD groups and
  the shared errors), 43 were caught; the other two cannot change what
  is drawn (clearing a flag a new grid already has clear, and fixing a
  grid's errors twice).

Shaders (`src/render/shader.zig`): replaces `code/renderer/tr_shader.c`
(now only built as the test's reference). `R_InitShaders` reads the
`scripts/*.shader` text and indexes it by shader name; `R_FindShader` and
the `RE_RegisterShader*` calls parse a shader from that text, or make one
from an image, optimize it (the multitexture and vertex-light collapses,
the fast stage iterators) and keep it in `tr.shaders` and
`tr.sortedShaders`. The text is read with the engine's own tokenizer
(`COM_ParseExt` in `q_shared.zig`).
* A shader made while a frame is put together moves others up in the sorted
  table, and the surfaces that wait to be drawn have to follow. The C
  stopped looking for them at a screenshot's or a video frame's command,
  which comes before the drawing of its frame: that frame could have the
  wrong shaders, and so could any while a video is recorded. Fixed in both
  (seen in the test, with the C as it was, not in the game).
* The same text gives the same shaders, asking for the same images, with
  the same messages, in the same order. Where `tr_shader.c` could be sent
  out of bounds, the result is now defined:
  * names are cut to 63 characters when their extension is stripped (a
    long name, such as a skin file or a worldspawn `remapshader` can give,
    overran a stack buffer);
  * a `tcMod` line keeps the words that fit its 1024-byte buffer (they were
    appended without a bound);
  * a lightmap number below `LIGHTMAP_2D` means no lightmap (it indexed
    `tr.lightmaps`);
  * with no shader files, names are just not found (a NULL table was
    read), and `R_InitShaders` forgets the previous text;
  * a color out of a byte's range gets the value x86 gives it (undefined
    in C), and an `rgbGen const` cut short by a line break has 0 for the
    components it lacks (they were uninitialized);
  * stages without an image are skipped where `tr_shader.c` followed them
    (the flare shader, and the 3Dfx multitexture check).
* Shader files that another one of the same name hides are read too
  (`FS_ReadHidden`), and used for a name that has neither a definition nor
  a picture. A map's pk3 with a `scripts/mc-util.shader` of its own hid the
  game's, so `ut4_docks` had the picture for missing textures (blue, white
  and red bands) on its water and walls, and `ut4_abbey` as its sky. What
  is found the usual way stays as it was: with 159 pk3s of maps installed,
  187 of 191 maps get the same shaders, and four get those they lacked. On
  a pure server only its own pk3s count.
* When shaders are sorted again after a new one, the draw surfaces already
  queued are given the new sort keys. That code put each surface's entity
  number in the low bits (the shift was missing), over its fog and
  dynamic-light bits, so for that frame those surfaces, the world's
  included, could be drawn with the wrong entity, fog and dynamic lights.
  It now shifts the number (fixed in `tr_shader.c` too). This only
  happens when a shader is made while a frame is being queued.
* `zig build test` generates shader files (every keyword, with parameters
  good, missing and unknown; comments; quoted words; line breaks that cut
  a command short; the same name in several files) and runs a script of
  calls both ways (finding shaders with every kind of lightmap,
  registering, from images, remapping, by name and handle, `shaderlist`)
  under varied settings (`r_vertexLight`, `r_detailTextures`,
  `r_ignoreFastPath`, multitexture and `GL_ADD`, 3Dfx, SMP, the number of
  lightmaps). What each call returns, the log of what each asked of the
  renderer, and every field of every shader (pointers as names or indexes,
  the sorted order, the queued sort keys) must match. The test fills the
  stack with a pattern before each call into `tr_shader.c`, so a read of a
  variable it never set fails every time instead of matching by luck.
  Damaged text (`SHADER_FUZZ=n` runs n: 20,000 pass), long names and the
  other cases above go through the Zig side alone and must leave shaders
  that pass an invariant check. `BSP_CORPUS=dir` loads the 208 shader
  files of UrT 4.3.4 both ways, then registers the 4,793 shaders they
  define and the 6,847 shaders the 36 maps name: all match. In the game,
  `shaderlist` and `r_printShaders` output on three maps is the same as
  the old build's, and screenshots of four maps and of `r_vertexLight 1`
  match within noise.

Models (`src/render/model.zig`): replaces `code/renderer/tr_model.c` (now
only built as the test's reference). `RE_RegisterModel` finds a model by
name or loads its MD3 files (`name.md3`, `name_1.md3` and `name_2.md3` for
the levels of detail) onto the hunk; `R_LerpTag` and `R_ModelBounds` read
loaded models for the game, and `R_Modellist_f` lists them. `RE_BeginRegistration`
starts the renderer for the client. The MDR loader was never built (`RAVENMD4` is not defined) and is not ported.
* The same files give the same models, byte for byte, registering the same
  shaders with the same messages. `tr_model.c` trusted a file's counts and
  offsets, and the renderer follows them each time it draws the model. Now
  a model is refused with a warning (as one of the wrong version already
  was) unless:
  * its end offset lies within the file (that many bytes were copied from
    a file of any length);
  * its frames, tags and surfaces, and each surface's shaders, triangles,
    texture coordinates and vertexes for every frame, lie inside it, with
    no count below 0, each surface moving on by at least its own size;
  * no two of those parts overlap (loading writes into each, which could
    change another after it was checked);
  * every triangle names a vertex of its surface.

  Names the file does not end (surfaces, shaders, tags) are cut to 63
  characters. A level of detail with fewer frames than the most detailed
  one gives way to the next more detailed one: the renderer checks an
  entity's frame against the most detailed level only.
* The levels of detail are now filled from the most detailed one loaded,
  so the renderer always finds one. `tr_model.c` left a level empty when a
  model had `name_1.md3` alone, or `name.md3` and `name_2.md3` without
  `name_1.md3`, and the renderer then followed a NULL pointer. When a level
  failed to load, it copied that failed level into the more detailed ones.
* A model that fails keeps no data (`tr_model.c` kept what it had loaded,
  where `R_LerpTag` and `R_ModelBounds` could still find it); the model
  list counts no levels for it.
* MD4 models are refused. None was made for the game, and drawing one
  followed offsets from the file and the entity's frame number unchecked.
* `R_LerpTag` takes a frame below 0 as frame 0 (it read before the tags).
* `zig build test` generates MD3 files (frames, tags, surfaces with
  shaders, triangles, texture coordinates and vertexes; their parts in any
  order, with gaps, unaligned, followed by other bytes; up to three levels
  of detail) and runs a script of calls both ways: registering under
  several spellings and again, tags between frames, bounds, brush models,
  a full model table, the model list. What each call returns, the log of
  what each asked of the renderer, and the model table (each model's data
  by a hash of its bytes, and which levels share data) must match. Files
  `tr_model.c` refused (wrong version, no frames, too many vertexes or
  triangles, not a model) must be refused the same way; 1,500 cases
  compare. The C is called with its stack filled with a pattern, as in the
  shader test. Damaged files (`MODEL_FUZZ=n` runs n: 50,000 pass),
  levels of detail `tr_model.c` left undrawable, MD4 files, frames below 0,
  and a model with every word set in turn to each boundary value go
  through the Zig side alone and must leave models that pass a check of
  everything the renderer reads. Each of the checks above was removed in
  turn to see the tests fail without it. `BSP_CORPUS=dir` registers all 573
  models of UrT 4.3.4 both ways, with their tags and bounds: all match. In
  the game, `modellist` on two maps is the same as the old build's, and
  screenshots of four maps and one with `r_vertexLight 1` match within
  noise.

MD3 drawing (`src/render/mesh.zig`): replaces `code/renderer/tr_mesh.c`
(now only built as the test's reference). `R_AddMD3Surfaces` checks an
entity's frames, picks its level of detail, culls it against the view,
finds the fog it is in, and adds each surface with its shader (the
entity's own, its skin's, or the model's by skin number) and its shadows
to the scene. `tr_animation.c`, which drew MD4 models, is gone: the
loader refuses them, and their surface type draws as a bad one. The
MD3 types moved to `src/render/md3.zig`,
shared with model loading.
* The same entities add the same surfaces, with these differences:
  * a skin number below 0 picks from the surface's shaders counting from
    the end; `tr_mesh.c`'s `%` kept the sign and read before them;
  * a level of detail too large for an int (a projection that divides by
    0, or an absurd `r_lodscale`) is clamped like any other, so a huge one
    gives the least detailed level: C's conversion was undefined, and on
    x86 gave the most detailed;
  * `r_lodbias` is added without overflowing;
  * no more of a skin's surfaces are read than `skin_t` holds;
  * with no world loaded no fog is looked for (`RE_RenderScene` already
    refuses that case).

  What model loading guarantees is relied on: every level of detail is
  there with at least the most detailed one's frames, and frames, surfaces
  and shader indexes lie inside the model.
* `zig build test` adds generated entities (frames in and out of range,
  wrapped frames, render flags, skins and custom shaders, scaled axes) of
  generated models (one to three levels of detail, parts unaligned) to
  generated scenes (views, fogs, portals, `r_lodscale`, `r_lodbias`,
  `r_shadows`; some all whole numbers, so fog edges and the eye's plane
  are met exactly) both ways, over stubs whose culling answers come from
  a hash of the question. What each side asks of the renderer (culls,
  lighting, draw surfaces with their shaders and fogs, messages), the cull
  counters and the entity's frames after must match; `MESH_CASES=n` runs n
  entities (50,000 pass). A sweep along the view compares the level of
  detail near and far. Negative skin numbers, a skin claiming more
  surfaces than `skin_t` holds, and views and cvars C gave no answer for
  run on the Zig side alone. 27 bugs planted in the port (in its
  conditions, bounds, clamps and counters) were each caught. In the game,
  screenshots of five maps (with the view weapon and arms, which are MD3
  models) match the old build's within noise; in a local game with six
  bots, `r_speeds 2` showed models culled in, clipped and out on most
  frames, with no errors.

Images (`src/render/image.zig`): replaces `code/renderer/tr_image.c`, which
stays in the tree as the test's reference. It finds and loads the files,
resizes pictures to powers of two, applies `r_picmip`, makes the mip levels,
keeps the brightness tables (`r_gamma`, `r_intensity`, `r_overBrightBits`),
and makes the renderer's own images (default, white, fog, dynamic light). It
uses the renderer's state through its translated header (`src/c/renderer.h`).
* The same pixels go to the card in the same order, with the same messages.
  Where the C had no defined result, or none at all:
  * a picture over the size limit and so narrow that halving it left no
    width or height (16384x1) was halved forever: the game hung. It now stays
    a pixel wide;
  * `R_FogFactor` of a NaN distance read outside the fog table; it is 0;
  * an `r_intensity` too large for an int made textures black; they are as
    bright as they get;
  * `R_DeleteTextures` also forgets the images' names, which pointed to
    freed images until `R_InitImages`.
* `zig build render-image-test` (part of `zig build test`) runs both over the
  same calls and compares every call below the seam with its pixels, the
  messages, the files read and written, the `image_t`s and tables, the
  caller's pixels afterwards, and that temporary memory is freed in order.
  `IMAGE_CORPUS=dir` adds every picture in `dir/*.pk3` (27,288 in the UrT
  4.3.4 pk3s and a folder of maps, the same both ways); six deliberately
  broken builds fail it. In the game, 25 scenes and eight more with picmip,
  filtered mipmaps, 16 bit textures and other brightness are identical to
  the C build's, on Vulkan.

Drawing with shaders (`src/render/shade.zig`, `shade_calc.zig`): replaces
`code/renderer/tr_shade.c` and `tr_shade_calc.c`, which stay in the tree as
the test's reference. It takes the batch of triangles the surfaces put into
`tess`, works out its colours, texture coordinates and deformations for each
stage of the shader, and sends it below the seam, then the dynamic lights and
the fog.
* The same arithmetic, in single or double precision as in the C. The C was
  built with fused multiply-add where the CPU has one (a native build), the Zig
  is not, so the last bits can differ from such a build.
* Where the C had no defined result: a number too large for an int, or a NaN,
  becomes the lowest int on every CPU, as it did on x86; deformed text ends
  after the 32 characters there is room for, also without a 0 at the end.
* The AltiVec (PowerPC) version of the diffuse light is gone.
* `zig build render-shade-test` (part of `zig build test`) draws the same
  batches with both, the C without fused multiply-add, and compares every draw
  with its vertexes, colours and texture coordinates to the last bit, the
  messages, the counters and the batch left behind: every colour, alpha,
  texture coordinate, modifier and deformation, then random shaders (250,000
  in a long run). Ten deliberately broken builds fail it. In the game, 25
  scenes are identical on Vulkan to a C build without fused multiply-add. They
  have no fog, waving colours, specular or portal alpha, turbulence,
  stretching or deformed text, and don't use the two fast iterators, among
  others: those rest on the test.
* For a batch of 200 vertexes most stages take less time than in the C (a
  lightmapped one 56 ns, not 116); specular light takes a fifth more,
  turbulence a tenth. Drawing a demo takes the same time.

Surfaces (`src/render/surface.zig`): replaces `code/renderer/tr_surface.c`,
which stays in the tree as the test's reference. It puts map faces, curves and
triangles, models, polygons and what entities are drawn as (sprites, beams,
rails, lightning) into the batch that `shade.zig` draws.
* Rails and lightning did not make sure of their room: 251 rails merged into
  one batch ran past its end. They draw a full batch first now, as the other
  surfaces do (fixed in `tr_surface.c` too).
* Triangles whose indexes are not in threes are copied as they are; the C read
  past them. The AltiVec and PowerPC versions of the models' vertexes are gone.
* Curves and triangles added their dynamic lights before a full batch was
  drawn, so the part in the next batch went unlit, and what was already in the
  full one was drawn with lights not its own. They add them to each batch they
  are in (fixed in `tr_surface.c` too).
* `zig build render-surface-test` (part of `zig build test`) puts the same
  surfaces in with both, the C without fused multiply-add, and compares the
  whole batch to the last bit, and when a full one is drawn: every normal a
  model can have, every size of curve, every kind of entity, then random
  surfaces. Eleven deliberately broken builds fail it. In the game, 25 scenes
  are identical on Vulkan to such a C build; they have no beams, rails or
  lightning, which rest on the test.
* Most surfaces take less time than in the C (200 vertexes of triangles 273 ns,
  not 782); models take the same. Drawing a demo takes the same time.

Views (`src/render/main.zig`): replaces `code/renderer/tr_main.c`, which stays
in the tree as the test's reference. It holds the renderer's state (`tr`,
`ri`), sets up a view's matrices and frustum, culls, collects and sorts the
surfaces to draw, and draws the view in a mirror or portal first.
* The list holds 65,536 surfaces for all views of a frame. A full one wrapped
  around: it overwrote the surfaces of earlier views, and those of a later view
  were sorted past its end, over the lights and entities behind it. What
  doesn't fit isn't drawn now (fixed in `tr_main.c` too).
* The plane of a triangle or polygon without an area had a random distance when
  it was a mirror or portal; it is 0 now (fixed in `tr_main.c` too).
* A mirror with 128 vertexes or more no longer ends a debug build: the buffer
  that limit was for was never used.
* `zig build render-main-test` (part of `zig build test`) runs both, the C
  without fused multiply-add, from the same state and compares all of it to the
  last bit, the lists in their order, and the calls to the rest of the
  renderer: culling, matrices, projections, sorting, a full list, entities, then
  random views with mirrors and portals. Sixteen deliberate mistakes and the
  original C fail it. In the game, 25 scenes are identical on Vulkan to such a
  C build but for the clock.
* Culling a box takes 6 ns, not 22; placing an entity 7 ns, not 23; sorting
  3,000 surfaces 33 µs, not 37.

The map and its lights (`src/render/world.zig`, `src/render/light.zig`):
replace `code/renderer/tr_world.c` and `tr_light.c`, which stay in the tree as
the reference of `world_test.zig`: random maps, lights and entities, where both
have to leave the same state and make the same calls.
`zig build render-world-test`, with `R_WORLD_FUZZ=n` for n random maps and
`R_WORLD_BENCH=1` for the speed. Faults of the C, fixed in both:

- Doors, lifts and other moving parts of the map were lit by the first dynamic
  light only, and whether it reached a surface was checked where the part was
  made, not where it has moved to.
- With all 32 dynamic lights in a view the map had none of them.
- Near the far edges of the light grid, samples of the next row or from past
  the grid's end were mixed into the light of entities.
- A point in a wall has no cluster: whether it can be seen was read from
  before the visibility data. It can't be seen now. Leaves without an area
  read before the area mask.
- `R_LightForPoint` without a map crashed; there is no light then.

Scenes and the commands of a frame (`src/render/scene.zig`,
`src/render/commands.zig`): replace `code/renderer/tr_scene.c` and
`tr_cmds.c`, which stay in the tree as the reference of `scene_test.zig`: the
same random frames on both, where the rest of the renderer has to get the same
to the last byte of the list of commands. `zig build render-scene-test`, with
`R_SCENE_FUZZ=n` for n random games and `R_SCENE_BENCH=1` for the speed.
Faults of the C, fixed in both:

- A frame with more pictures and text than fit in the list of commands (about
  5,400) could leave no room for the command that ends it either: it was never
  sent, so the list stayed full and the screen stood still until something else
  emptied it (a change of the gamma, a new map, a restart of the video). What
  doesn't fit is still left out, but the frame is always sent.
- The list had an end only once it was sent. A shader that is loaded before
  reads the list too, and went on into what was left of the frame before.
- A polygon with no corners or a negative number of them was copied.

The back end and the seam to the hardware (`src/render/backend.zig`,
`src/render/rhi.zig`): replace `code/renderer/tr_backend.c` and
`tr_rhi_gpu.c`, which stay in the tree as the reference of
`backend_test.zig`: the same random lists of commands on both, where
`gpu.zig` has to get the same calls with the same contents.
`zig build render-backend-test`, with `R_BACKEND_FUZZ=n` for n random games
and `R_BACKEND_BENCH=1` for the speed. Faults of the C, fixed in both:

- A 2D picture with the same shader as the last surface of the view before it
  was drawn as a part of that: with its fog, its entity and its time.
- 2D pictures asked for before a cinematic were drawn after it, so above it.
- The check for a cinematic with sizes that aren't a power of two had no end
  that C defines for sizes above 2^30.
- A colour outside of 0 to 1 for 2D pictures had no defined result in C. It is
  the low byte now, which is what x86 made of it.

The sky, flares and shadows (`src/render/sky.zig`, `flares.zig`,
`shadows.zig`): replace `code/renderer/tr_sky.c`, `tr_flares.c` and
`tr_shadows.c`, which stay in the tree as the reference of `sky_test.zig`:
the same random games on both, each with other leftovers in the batch, so that
what is read without having been written makes a difference.
`zig build render-sky-test`, with `R_SKY_FUZZ=n` for n random games and
`R_SKY_BENCH=1` for the speed. Faults of the C, fixed in both:

- The vertexes of the clouds were added once for each stage of the sky's shader,
  though all stages draw the first ones. With three stages and a sky all around
  that could be more than a batch holds, which ended the game with an error.
- A side of the sky was missing if it reached very far (about 2^29 times the
  size of the box).
- A flare brighter than white became dark.
- Flares were drawn at the depth of what was in the batch before, and the sun
  with its alpha.

## The bot library

The bot library's script parser (`src/botlib/script.zig`, `precomp.zig`):
replaces `code/botlib/l_script.c` and `l_precomp.c`, which stay in the tree
as the reference of `parse_test.zig` (through `test/botparse_ref*.c`). It is
the first part of the bot library in Zig; the rest is still C and calls it as
before. Besides the bots' characters, chats and weights, it reads the UI's
menus and the cgame's HUD (`PC_ReadTokenHandle`). The test runs random
scripts and include files through the menus' handles, a source's calls and a
script's on both, with the same calls in the same order, and compares what
they give back, print, open and allocate, and what either leaves allocated
fails it; also each length around a token's limit for `#`, `##` and joined
strings, and with `BOT_CORPUS=dir` and `BOT_CORPUS_LIST=file` real files (the
72 menus, HUD and bot files of the game's pk3s, the bot files as the bot
library reads them: 113,706 tokens). It passes built for 32-bit x86 as well,
where a long is 32 bits as on Windows. `zig build botlib-parse-test`, with
`BOT_PARSE_FUZZ=n` for n random programs and `BOT_PARSE_BENCH=1` for the
speed; the test's header lists what helps to look into a difference. The variadic `ScriptError`, `ScriptWarning`, `SourceError` and
`SourceWarning` stay in C, `code/botlib/l_varargs.c`. Faults of the C, fixed
in both:

- After a name longer than a token, `PC_ReadTokenHandle` copied it without
  its zero past the end of the UI's or cgame's token, and at the end of a
  script it copied a token it had never set.
- `__DATE__` and `__TIME__` freed `ctime`'s static buffer.
- `##` made names and strings longer than a token without a check, and
  `#include` copied a name of up to 1023 chars into 64 bytes.
- `#if defined` at the end of a line and a binary operator without its second
  value (`#if ++ 1`) followed null pointers; `#if` arithmetic overflowed,
  divided the smallest long by -1 (a trap) and shifted by any count.
- `#eval`'s and `$evalint`'s tokens and `#` of an argument had values from the
  stack.
- Defines that expand into each other (A as B and B as A) went on until memory
  ran out, which would hang the game on such a menu. Past 1024 expansions with
  no token of the file read between, it is an error now.
- Memory was left by an `#if` or `$evalint` that couldn't be evaluated, a
  `##` that couldn't merge, a define from a string that failed, a file
  included again while open, a define's own name in its body and a macro's
  arguments that couldn't all be read; `PC_RemoveGlobalDefine` freed a define
  it left in the list.
- `PS_NextWhiteSpaceChar` read on past the script's end after a read that
  ended there, and `PC_WhiteSpaceBeforeToken` subtracted from a null pointer;
  in primitive mode (which nothing turns on) a `;` gave an empty token without
  moving on, so skipping to a string never ended.
- An escape with many digits overflowed an int, `1.` read past its string,
  and texts of errors and warnings could overflow their 1024 bytes.

The bot library's route finding (`src/botlib/route.zig`, `routealt.zig`):
replaces `code/botlib/be_aas_route.c` and `be_aas_routealt.c`, which stay in
the tree as the reference of `route_test.zig` (through `test/botroute_ref*.c`).
These work out the bots' travel times and routes between areas through the
AAS clusters and their portals, keep them in caches by goal area and travel
flags (the oldest freed when memory runs low), predict routes, and find
alternative routes, random goals and places to hide. The rest of the AAS code
is still C and calls them as before. The test loads AAS worlds with the C
loader, then on each side sets the routing up, makes the same random calls in
the same order (routes with and without an origin, predictions with every
stop event, areas turned off and on, alternative routes, random goals, hiding
places, memory so short that the oldest caches go), writes the route cache to
a file, sets the routing up again from that file and from broken copies of
it, and compares what the two give back, print, open and allocate, and every
cache they keep (also by age); what either leaves allocated fails it. By
default it runs in 40 made-up worlds (a grid of areas over floors of
different heights, in clusters with portals, with reachabilities of every
travel type and a few that a real map's clustering wouldn't allow), and with
`BOT_ROUTE_MAPS=dir` on real `.aas` files: all 34 maps of the game's pk3s
match, 2,000 calls each (500 on oildepot and raiders, whose large clusters
make routing slow in the C too) and 40 broken files (10). It passes built for
32-bit x86 as well, where a long (which pads the travel times within areas)
is 32 bits as on Windows (on ut4_abbey and 200 made-up worlds). The
original C, unfixed, crashes in the test on the made-up worlds and on
ut4_abbey (in `AAS_NearestHideArea`, which writes past the update fields).
With `BOT_ROUTE_PLAIN=1` the test makes only calls the original handles
(areas with reachabilities, always an origin, no hiding places, alternative
routes or cache read back): then the original C and the fixed one give the
same on 30 of the 34 maps, and on the other 4 (cascade, ramelle, subway, swim)
once the original has only the fix of the cluster update below, so that fix
alone changes routes (on ut4_swim one route took 1427 instead of 1425).
`zig build botlib-route-test`; the test's header lists its switches. Faults
of the C, fixed in both:

- A route to or from an area in no cluster (about half of a real map's areas,
  those no reachability leaves) used cluster 0's cache table, which has no entries, so it read and
  wrote cluster 1's caches or what follows the table.
- When a cluster's cache was updated, a reachability into a portal of other
  clusters or into an area of no cluster was followed, though that area's
  number in the cluster belonged to another area; its time and exit then took
  that area's place (on ut4_ramelle an area with one exit got exit 3).
- The route cache file (`maps/<map>.rcd`, written on request) couldn't be read
  back: each cache's first 4 bytes, its type, were taken as its size, so a
  block of 0 or 1 bytes was written past. Its exits were also put two bytes
  off, its links by age were pointers of the program that wrote it, and its
  size wasn't counted. Nothing in the file was checked (sizes, areas,
  clusters, exits, a short read), a refused file wasn't closed, and the
  message for a file that isn't one named no file.
- Through portals, a route asked for without an origin (as the alternative
  routes do) gave back an exit from the caller's stack, and no route when
  that was negative.
- An area's cache update read its start area's times from a 128 entry array
  by the number of links into it.
- `AAS_NearestHideArea` (not called by the game) used update fields sized for
  the largest cluster by area number, and kept a buffer sized for the first
  map.
- `AAS_AlternativeRouteGoals` wrote a goal when it had room for none.

Kept as the C does them: `AAS_PredictRoute` adds each step's time from the
start point rather than from that step's, and travel times past 65,535 wrap.

The bot library's sampling and movement (`src/botlib/sample.zig`,
`move.zig`): which area a point is in, box and area traces through the AAS
tree, the faces a point is in, entities linked into the areas they touch,
and the prediction of a client's movement frame by frame. They are tested
against the C (`code/botlib/be_aas_sample.c`, `be_aas_move.c`, kept as the
reference in `test/botmove_ref*.c`). Both sides get the same random calls in
the same order, including:

- points and traces in every presence;
- a link heap that runs out;
- weapon jumps, friction and acceleration;
- predictions with every stop event and changed physics settings.

What comes back, what is printed and what is allocated are compared, and so
is what gets filled in, field by field over junk that differs between the
sides. The BSP traces, contents and entity collisions the code calls are
stubs that answer a hash of their arguments, so both sides see the same
world.

By default the test runs in 40 made-up worlds: rooms over floors of
different heights, with ceilings (some so low only crouching fits), solid
cells, walls with ladders, liquids, jump pads and teleporters. With
`BOT_MOVE_MAPS=dir` it also runs the real `.aas` files: all 34 maps of the
game's pk3s match, with 4 runs of 2,000 calls each. Built for 32-bit x86 it
passes on 200 made-up worlds and on ut4_abbey. Run it with
`zig build botlib-move-test`.

Of 13 planted mistakes, 8 are caught (one only on the real maps, whose sloped
planes it needs). The other 5 can't show:

- the trace epsilon added in float: it differs only where the next line
  clamps the result anyway;
- the fall damage squared in float, which differs only at exactly 40;
- a ladder distance compared without C's int truncation, which differs only
  for NaN or past an int's range;
- a link stack check a step later: the overflows do happen (in strip worlds
  whose trees are 140 to 220 deep, and on the real maps with a box over
  everything), but the one more entry taken is a node, never an area;
- a ground face's normal taken as down when it is level, which no ground
  face is.

On the real maps `AAS_AreaGroundFace` and `AAS_TraceEndFace` never find a
face, in the C as in the Zig: an optimized AAS file keeps only ladder faces
(`AAS_KeepFace` in `be_aas_optimize.c`). The made-up worlds cover the faces
being found.

Faults of the C, fixed in both (each is seen with the original C as the
reference):

- `AAS_PointReachabilityAreaIndex` took a portal's front cluster and then
  read the portal again by the minus of that cluster, before the portals
  (wrong indexes: 67 for 16). The index of a point in a portal area changes
  with the fix.
- `AAS_InitAASLinkHeap` with no links (`max_aaslinks` 0 or less) wrote the
  first link and the one before it of an empty heap. The test crashes in
  `AAS_AllocAASLink`.
- `AAS_PredictClientMovement` gave the prediction a bounding box from its
  stack, never set, which stopping on a bounding box reads (it stopped on a
  box of junk). It now drops that stop event; `AAS_ClientMovementHitBBox`
  is the one with a box.

Kept as the C does them:

- on the ground the water friction is used, and in water the ground friction;
- the BFG jump uses the rocket's damage;
- the velocity of a stop for falling damage is per frame, not per second;
- air control does nothing.

The bot library's reachability (`src/botlib/reach.zig`): how a bot gets from
one area to the next, worked out for a map whose AAS file has none (walking,
steps, barrier and water jumps, walking off ledges, jumps, ladders, swimming,
teleporters, elevators, bobbing platforms, jump pads, the grapple and weapon
jumps). It is tested against the C (`code/botlib/be_aas_reach.c`, built with
its names made `ref_*` in `test/botreach_ref_reach.c`). Both sides share one
sampling and movement. Each run makes the same random calls on both sides,
including:

- every reachability function on pairs of areas, mostly nearby ones;
- the questions about areas and faces;
- the best area for a point or a jump pad;
- a link heap that runs out;
- no world loaded.

It then works out the whole map's reachabilities a slice at a time, on a
clock that stands still or moves on. The C and the Zig must give the same
results, prints, allocations and link lists, the same stored reachabilities
and area settings, and the same free entity links. Neither side may change
the shared AAS world. The BSP's entities and models come from a table: the
map's own, or made-up ones with keys missing, doubled, too long or pointing
nowhere.

The made-up worlds (`BOT_REACH_WORLDS`, 200) are grids of rooms that share
faces, edges and vertexes. They have floors at many heights, low ceilings,
columns of two areas with ladders, ladder tops, pools, and thin jump pad
areas. They also have the pads' triggers and targets, teleporters with and
without a `target_teleporter`, plats, bobbing platforms and weapons. The
default run must make every kind of reachability the C counts. With
`BOT_REACH_MAPS=dir` it also runs unoptimized `.aas` files, made from the
game's BSPs with `bspc -bsp2aas` (the shipped ones keep only ladder faces).
`BOT_REACH_BSP=dir` adds those BSPs' entities and models. The real maps
make no ladder, teleporter, plat, jump pad or weapon jump links of their own.
So each map is given some at load, the same on both sides: ladders on a
twelfth of its walls, and two each of jump pads, teleporters, plats or
bobbing platforms, and weapons or quad damage. All 30 maps that bspc converts match, with 2
runs each; bspc failed on 5 others. Built for 32-bit x86 the made-up worlds
pass too. Run it with `zig build botlib-reach-test`.

Under the test, 99.5% of the C's lines run (gcov, made-up worlds and maps).
One of the lines that don't run could: the heap running out inside a jump
pad's air control, which needs a straight-up pad just as the heap empties.
The rest can't run:

- the BFG jump (its loop stops at the rocket);
- the swim branch of the grapple (swim areas return earlier);
- an edge pair swapped in the step (the edge's direction sets the order);
- a link to area 0.

Each of the 23 places that make a link was given a travel time one too high
in turn, and so were the 11 lines that change a time later. The test caught
all but 2, whose times are overwritten before use. Of 11 mistakes planted in
the C arithmetic the Zig copies, 8 are caught:

- the ladder test's int-truncated abs taken in float (only on the real
  maps, whose sloped walls it needs);
- float to unsigned short, and float to int, saturating instead of
  wrapping;
- a vector step in float instead of double;
- a time added after truncating the setting instead of before (with
  negative fractional settings);
- the bobbing platform's flags shifted without wrapping;
- its model number added instead of or'd (with a model number past 65535
  and odd flags).

The other 3 can't show. Two compares made in float instead of double
differ only when a point is exactly the float nearest to another minus 0.1.
The third or's two 16-bit halves with `+` instead of `|`, and every caller
masks or zeroes the low half.

A live run puts an unoptimized `.aas` in a scratch homepath and starts the
dedicated server with `bot_forcereachability 1`. It worked out and wrote
ut4_killroom, ut4_abbey and ut4_uptown. The same run on the build before the
port, made for a baseline CPU, wrote byte-identical files. The old build made
for this machine's CPU differs by a bit or two in 2 points of killroom. The
likely cause is the C compiler fusing multiplies and adds for this CPU,
which Zig doesn't do; the baseline build's match supports that. On the
shipped `.aas` files, the dedicated server ran two bots on ut4_abbey, then
changed map to ut4_killroom. The run was dedicated only, with no client.

Faults of the C, fixed in both (each is seen with the original C as the
reference):

- The jump pad, grapple and weapon jump reachabilities took a face's centre
  by the area's signed face number. For an area on a face's back that is a
  face before the start of the faces: the jump pad's crashes the test, and
  the others aim their traces at the wrong place. The bobbing platform's
  check of the face a point is in did the same (caught by the Zig sampling's
  bounds check).
- A bobbing platform's reachability was written through the heap's answer
  without checking whether the heap had run out (a crash on a full heap).
- A trigger_multiple or trigger_teleport with no model took the model number
  from a buffer that was never set.
- A jump pad pushing sideways faster than 100 left its areas linked. That is
  a link heap entry each, never given back, and later traces differ.

The C's best jump points are now zeroed at the start, as the Zig's are.
Reading them unset never showed up.

Kept as the C does them:

- a ladder face, or a shared edge, counts as vertical when the upward part
  of its normal, cut to an int, is 0;
- a step's vertical plane distance is overwritten by the height found for
  the edge before;
- an elevator's box grows for each spot around it;
- a jump or walk off a ledge adds the second falling damage only when the
  first doesn't apply. That happens only with `phys_falldelta10` set below
  `phys_falldelta5`, never with the defaults;
- a jump pad's air control search starts where its straight prediction
  ended.

The rest of the bot library's AAS layer: loading and writing `.aas` files
(`src/botlib/aasfile.zig`), the AAS world and a map's setup and frames
(`aasmain.zig`), the BSP's entities and the engine queries (`bspq3.zig`),
the game's entities in the AAS (`entity.zig`), clusters and portals
(`cluster.zig`), optimizing a written file (`optimize.zig`) and the debug
drawing (`debug.zig`). It is tested against the C (`code/botlib/be_aas_main.c`,
`be_aas_file.c`, `be_aas_bspq3.c`, `be_aas_entity.c`, `be_aas_cluster.c`,
`be_aas_optimize.c`, `be_aas_debug.c`, with their names made `ref_*` in
`test/botaas_ref_*.c`). Both sides work on the one `aasworld`, so they take
turns. The same world is put in place, one side makes the calls, and what it
returns, prints, allocates and calls is logged together with the world it
leaves. Then the world is cleared and the other side does the same, and the
two logs must match. The rest of the library and the engine are logged stubs
(`test/botaas_ref.c`). The scenarios:

- loading files, and files broken in 17 ways: cut short or just short of a
  header, lumps outside the file or just past its end, negative lengths,
  swapped lumps, the old version, a wrong id, version or checksum, a file
  that can't be read or seeked, writing back, or a write that fails;
- writing back: the Zig's written file must equal the one it loaded;
- optimizing, with more ladders and faces met first from their back;
- clustering, with portals, presence types and reachabilities changed, and
  a world whose clusters can't be found;
- portal areas with more neighbours or faces than a portal can have;
- the BSP's entities (the maps' own, made-up ones, and broken ones) and the
  key questions;
- the game's entities, updated through a mix of states;
- the frames that finish loading a map, with the library variables changed
  or left at their defaults;
- the debug drawing, also with numbers out of range in the face and edge
  indexes.

On 200 made-up worlds, the 30 unoptimized `.aas` files made with bspc, and
the 34 shipped ones (`BOT_AAS_MAPS=dir:dir`, `BOT_AAS_BSP=dir` for the
BSPs' entities) the sides match. They match too when built for 32-bit x86.
Run it with `zig build botlib-aas-test`. `BOT_AAS_CONLY=1` runs only the C,
for a sanitizer to watch it. The test builds for Linux and macOS, not
Windows (it lists the maps with `readdir`, as the other bot tests do). Under
the test 98.5% of the C's lines run. What doesn't run is 19 lines of
clustering error paths that a sane world can't reach (more than 1,024
clusters, a portal with no cluster), and 4 that reuse a debug line made but
hidden, which nothing leaves. Of 12 mistakes planted in the Zig, the test
caught 9. Scenarios were added for the other 3 (a lump just past the end, a
file just short of a header, the library variables left at their defaults),
and it now catches all 12, and 3 more planted in the debug range checks.
Valgrind finds nothing in the Zig.

Live runs used the dedicated server built for a baseline CPU, before the
port and after it. With an unoptimized `.aas` in a scratch homepath and
`bot_forcereachability 1`, both wrote byte-identical files for ut4_turnpike,
with `bot_aasoptimize` 0 and 1, and for ut4_casa with 1. With
`bot_forceclustering 1` on ut4_raiders, the largest map at 32,498 areas, both
found the same 16 clusters and wrote the same file, as on ut4_tombs; the
flood's recursion fit on the stack. On the shipped files, five bots played
ut4_casa, one was kicked, and the map changed to ut4_abbey. Both printed
the same warnings, with no new error. (Their kills and scores matched in that run, but they
depend on timing, and differ between runs of the same build.)

Faults of the C, fixed in both. With the original C, AddressSanitizer saw
the `AAS_Error` overflow, the allocation for a negative length, the
optimizing's vertex write (ut4_herring), the portal's stack arrays and the
debug face's read past the edge index. The hang was seen (stopped by a
timeout), and valgrind saw the lines never handed out. The rest (the swap
back, the edge and face past their arrays, the 128 points, the reachable
areas' number, the short header, the total and the leak) are from reading
the code:

- `AAS_Error` formatted into 1,024 bytes with no bound (a stack overflow),
  and then used the text as a format.
- A lump with a negative length, or lying outside the file, was read anyway.
  A negative length is an allocation of nearly 2^64 bytes. A file shorter
  than its header was taken too.
- Writing a file swapped the world to little endian in place and left it so.
  Only a big-endian machine would see it.
- Optimizing wrote one vertex, edge or face past its array. The vertex
  numbered 0 is kept again when it is next used (ut4_herring).
- A portal area with more than 1,024 faces on one side wrote past two stack
  arrays.
- When the clusters couldn't be found and no portal could be taken away, the
  loop tried again forever, hanging the server. Now the file is unloaded with
  an error.
- The memory/CPU total could overflow an int on a big map.
- The debug drawing printed "out of range" for a face or edge and then used
  it. A face of more than 128 points overran its array. Lines that were never
  handed out were shown (valgrind: values never set). The area flood leaked
  its marks, and the reachable areas took any area number.

Kept as the C does them: `AAS_NearestEntity` tests the distance with the
abs of the direction truncated to an int, and optimizing keeps the first
vertex twice (the written files stay the same). The loader still trusts the indexes inside a
file (an area number in a reachability, say); checking them on loading is
left for later.

The bot library's helpers: its memory (`src/botlib/memory.zig`), variables
(`libvar.zig`), log file (`log.zig`), CRC-16 (`crc.zig`) and structures
read from and written to scripts (`lstruct.zig`). `Log_Write` and
`Log_WriteTimeStamped`, printf-like, stay C in `code/botlib/l_logwrite.c`.
They are tested against the C (`code/botlib/l_memory.c`, `l_libvar.c`,
`l_log.c`, `l_crc.c`, `l_struct.c`, with their names made `ref_*` in
`test/botutil_ref_*.c`). Each side has its own variables and log file, and
the engine's memory and printing are logged stubs (`test/botutil_ref.c`). A
scenario runs on one side and then the other, and what the calls return,
print, allocate, give back and write must be the same:

- CRCs of bytes of all values, a byte at a time and continued;
- zone and hunk blocks, cleared or not, of sizes up to past an int, freed or
  not, with the engine giving none past 1 MB;
- variables set, read and listed, with values of digits, points, signs and
  other characters, long ones and many decimals, and names differing only in
  case;
- the log opened with no name, an empty one, one of more than 1,024
  characters, one that can't be opened, and `/dev/full`, then written,
  stamped, flushed, written through its file and closed, with the "log"
  variable on, off or at its default;
- made-up structures of chars, ints, floats, strings and sub structures,
  arrays and bounds, read from text with numbers at and past the bounds,
  floats, literals, long strings and broken syntax, and written back.

1,500 scenarios (`BOT_UTIL_RUNS`, 300 of each) match, also built for 32-bit
x86. Run it with `zig build botlib-util-test`. `BOT_UTIL_CONLY=1` runs only
the C. Under the test every line of the C runs (gcov), apart from the
memory manager that `l_memory.c` compiles out. Of 16 mistakes planted in the
Zig, the test caught 13 at first. Sizes just under an int and the "log"
variable at its default were added for two of the others. The third (a
bound's `<` made `<=`) chooses the same value either way. Valgrind finds
nothing in the Zig.

A live run used the dedicated server built for a baseline CPU, before the
port and after it. Five bots played ut4_casa, one was kicked, and the map
changed to ut4_abbey. In two runs of each build, all four wrote
byte-identical `botlib.log` files and printed the same warnings, with no
new error. The kills and
scores depend on timing: the build before the port differs from itself
between runs too.

Faults of the C, fixed in both. Each says how it was shown: with the
original C, with the C that has only that fix taken out, or from reading
the code.

- `FreeMemory(NULL)` read the id before address 0 (a crash, original C).
- A block the engine didn't give was cleared anyway (a write to address 0,
  fix taken out).
- A size past an int was cut to one for the engine: 4 GB asked for was a few
  bytes given, and the id written past them (AddressSanitizer, fix taken
  out; with the original C, the test's crash that found it). Such a size
  gets no block now.
- The id in front of a block was an `unsigned long`: 4 bytes on Windows and
  32-bit, which left every block only 4-aligned. It is kept in 8 now (from
  reading the code; the 32-bit build's test passes with it).
- A variable's value ending in its point ("1.") was read on past its end
  (AddressSanitizer, original C).
- A log file name of 1,024 characters or more was kept without its end, and
  printed with the bytes after it (original C).
- A log close that failed (a full disk) kept the closed file, which the next
  close closed again (AddressSanitizer: a double free, original C).
- `CRC_ContinueProcessString` indexed its table with a signed char, so a
  byte of 0x80 or more gave a wrong CRC (original C). It came from before
  the table, by reading the code; AddressSanitizer didn't flag it. Nothing
  calls it.
- Writing a sub structure wrote the structure it is in instead (original
  C).
- A sub structure that failed to read was gone past, and what followed read
  as fields (original C, with the write fixed).
- A value out of range printed its longs with `%d` (from reading the code;
  it prints the same on x86-64).

Kept as the C does them: an int field is bounded to 16 bits; a variable's
value is only digits and a point, so a sign or anything else makes it 0;
the one character after the point is taken as a digit whatever it is ("1.x"
is 8.2); the place of a decimal wraps as an int after the tenth.

The bot library's fuzzy weights (`src/botlib/weight.zig`), weapon AI
(`weap.zig`), genetic selection (`gen.zig`) and characters
(`character.zig`). They are tested against the C (`code/botlib/be_ai_weight.c`,
`be_ai_weap.c`, `be_ai_gen.c`, `be_ai_char.c`, with their names made `ref_*` in
`test/botai_ref_*.c`). The helpers both call (memory, variables, the parser,
structures) are the Zig's, shared. The engine's memory, files and printing are
logged stubs (`test/botai_ref.c`). A scenario runs on the C and then on the
Zig, with the same files, calls and `rand()`. What they return, print, log,
allocate and give back must be the same, and nothing may be left allocated:

- made-up weight files: switches in switches, cases in and out of order,
  defaults (none, two, in the middle), balances, "-" values, broken and cut
  short. These are read with `bot_reloadcharacters` on and off (and changed
  between), up to a full list of kept configs, then weighed (decided and
  undecided) for random inventories with values at the ends of an int, and
  evolved, scaled and interbred;
- made-up weapon configs (bad numbers, no name or projectile, undefined
  projectiles, too many, past memory, a name past 64 characters), weapon
  weights and states: loaded, chosen with, asked for each number, before
  and after the config, and freed;
- rankings for genetic selection (none, negative, infinite, NaN, too many);
- made-up character files (indices at and past the ends, repeated, bad
  values, broken skills) loaded at skills from below 1 to past 5 and NaN, up
  to every handle used, then read as floats, ints and strings (into buffers
  of no size), bounded and freed;
- with `BOT_AI_CORPUS=dir`, each of the 32 shipped bots: its character at
  each skill from 1 to 5 in halves, its weapon weights chosen with, and its
  item and weapon weights weighed.

1,200 scenarios (`BOT_AI_RUNS`, 300 of each kind) and the 32 bots match; built
for 32-bit x86, 800 (the default 200 of each) and the 32 bots. Run it with `zig build botlib-ai-test`.
`BOT_AI_CONLY=1` runs only the C. Under the test (gcov) every line of
`be_ai_weap.c` and `be_ai_gen.c` runs, 316 of 317 of `be_ai_weight.c` and 314
of 315 of `be_ai_char.c` (1,500 of each kind). The lines that don't run can't be reached: a switch
without a default whose list of cases is empty errors out before it, and an
interpolation is never given a handle that isn't valid. The test has a
`rand()` of its own, which can be made to give its top value. Of 21 mistakes
planted in the Zig, the test caught 16 at first, and 19 once skills near a
kept one, scaled evolved balances and the top value of `rand()` were added.
The other two give the same results on every input: `rand()` gives no value
between 0.01 as a float and as a double, and the skill read from a file is a
whole 1, 4 or 5. Valgrind finds nothing in the Zig.

A live run used the dedicated server built for a baseline CPU, before this
part and after it. Five bots played ut4_casa, one was kicked, and the map
changed to ut4_abbey. The two `botlib.log` files differ in 4 bytes: the skill
on the "skill" line of the four characters interpolated to skill 3. It was 0
before (see below) and is 3 now. The servers printed the same warnings.

Faults of the C, fixed in both. Each was shown with the C that has only that
fix taken out (AddressSanitizer, valgrind, a crash, blocks left or a
different result), except where marked:

- A weight file that failed to read left its config allocated (and the
  name of its last weight), unless `bot_reloadcharacters` was set (blocks
  left). A case with an invalid name left its switch allocated (blocks
  left).
- Freeing a weight config went by `bot_reloadcharacters` as it was then. A
  config read with it set was lost if it had been cleared since (blocks
  left, seen before the fix covered this case). One read with it cleared,
  and kept, was freed if it had been set since, and then used and freed
  again from the list (AddressSanitizer: use after free).
- `FuzzyWeight` with a weight number out of range (`FindFuzzyWeight`'s -1)
  read before the weights (a crash).
- Interbreeding took the second config's child for the first's, and raised
  a balance's minimum to its weight instead of lowering it (each a
  different result).
- The weapon number one past the last was taken as valid, and read past the
  weapons (valgrind: a read past the block). Any weapon number with no
  weapon config read address 0 (a crash).
- Weapon weights that failed to load kept the freed weights' index, which
  freeing the state read and freed again (valgrind: a read of freed memory).
  Weights loaded with no weapon config had no index, which choosing a weapon
  later read (a crash).
- A weapon config name of 64 characters or more was kept without its end
  (AddressSanitizer: a read past it). A config too large for memory got no
  block, which was written to (a crash). Where an unsigned long is 32 bits
  (Windows, 32-bit), a size past it wrapped to a small block (by reading the
  code); the size is reckoned in 64 bits now.
- Genetic selection drew a number for its weighted choice and didn't use it,
  so it always took the last bot with a ranking (a different result). Its
  random choice could draw one past the last bot when `rand()`'s 15 bits are
  all set, and read that ranking past the array (AddressSanitizer: a read
  past the rankings).
- A characteristic index of 80, one past the last, was taken and its string
  never freed (blocks left).
- The log's "skill %d" was given a float, so it printed whatever was in the
  register (a different result, and in the live run 0 for 3).
- Two characters of the same skill interpolated to NaN, 0 over 0 (a
  different result).
- A string characteristic asked for into a buffer of no size was copied
  without bound (AddressSanitizer: a negative size).

Kept as the C does them: a "-" before a weight value is warned of as set to
zero, but the value is the number after it. An undecided weight takes the
decided weight of the next case's switch. Interpolated characters aren't
freed. The character's file name goes to the log without a line end.

The bot library's goals (`src/botlib/goal.zig`): items, map locations and
camp spots, the goal stack, avoided goals, and choosing long-term and nearby
item goals. It is tested against the C (`code/botlib/be_ai_goal.c`, its names
made `ref_*` in `test/botgoal_ref_goal.c`) the same way, over a made-up AAS
world (`test/botgoal_aas.c`): areas, reachability, jump pads, travel times
and traces are hashes of their arguments, the map's entities and the game's
are set by the test, and every call is logged with its floats' bits. A
scenario writes item configs (broken, cut short, unknown fields, unquoted
names, classnames past their field, more items than `max_iteminfo`), item
weights and a map (items, `target_location`, `info_camp`, doors, the
`not*` flags, weights, messages), with `g_gametype`, `max_iteminfo`,
`max_levelitems`, `droppedweight` and `itemconfig` (missing, past 64
characters) varied. It then takes goal states (every one, and one more),
loads, reloads and frees their weights, moves, adds and removes the game's
entities (on an item, near it, 30 units off, moved, not seen for a while),
and calls the API in random order: goals pushed past a full stack, popped,
emptied and dumped; avoided and their times; level items, map locations and
camp spots by name and number; goals chosen, touched and in view; goal names
into buffers of no size; interbreeding and mutation; handles out of range.
A third of the scenarios are "rich": whole files, an entity on most items,
no flags keeping them out, so that goals are chosen often.

2,000 scenarios (`BOT_GOAL_RUNS`, the default) match. With `BOT_GOAL_CORPUS=dir`, the shipped `items.c` and the item
weights of each of the 30 shipped bots (4 scenarios each) match. Run it with
`zig build botlib-goal-test`. Under the test (gcov) 699 of 713 lines of
`be_ai_goal.c` run; the 14 that don't are `BotFindEntityForLevelItem`,
which nothing calls (it isn't ported). Of 34 mistakes planted in the Zig the
test catches 32. One gives the same results on every input: the time left
to avoid a goal is 0 whether its end is now or past. The other, the weight
over travel time divided in floats rather than doubles, could change which
of two near-equal goals is chosen, but didn't in 8,000 scenarios. The test found a mistake of the port's own: `be_interface.h` defines
`RANDOMIZE`, which makes the C weigh items with `FuzzyWeightUndecided` (a
random weight in each balance), not `FuzzyWeight`. Valgrind finds nothing in
the Zig.

A live run (as above: five bots on ut4_casa, then ut4_abbey) before this
part and after it gave the same `botlib.log`, byte for byte, and the same
warnings. Those maps have 2 level items each, so the run says little about
choosing goals; that rests on the test.

Faults of the C, fixed in both. Each was shown with the C that has only that
fix taken out, except where marked:

- Interbreeding or mutating with a goal state that isn't one, or one with no
  item weights, read address 0 (a crash).
- An item config name of 64 characters or more was kept without its end
  (AddressSanitizer: a read past it).
- An item config too large for memory got no block, which was written to (a
  crash). Its size is reckoned in 64 bits and refused past an int.
- An item whose name wasn't a string freed the script with `FreeMemory`,
  leaving its tokens and file (blocks left).
- With `max_levelitems` 0 or less the level item heap's size was none or
  below, and it was read and written outside its block (AddressSanitizer: a
  read past the block). It is left empty now, as for a size past an int or
  no block.
- A goal name into a buffer of no size was copied with a size of -1
  (AddressSanitizer: a negative size).
- With no item config a goal's name was left as it was, and the dumps
  logged whatever the buffer held (a different result).
- Loading item weights again lost the ones loaded before (blocks left).
  Freeing them kept the freed pointers, which choosing a goal later read
  (AddressSanitizer: use after free), and which freeing again freed twice
  (by reading the code).
- Whether an item goal in view was not visible was traced to the middle of
  `mins + mins`, not `mins + maxs` (a different result).

Kept as the C does them: camp spot and map location goals keep the number
and flags of the goal given; numbers can be shared; "counldn't load" is
printed as it is.

The bots' movement (`src/botlib/travel.zig`): choosing the reachability to
take towards a goal, and travelling every kind of it (walking, crouching,
barrier jumps, ladders, ledges, jumps, swimming, water jumps, teleporters,
elevators, bobbing platforms, the grapple, rocket and BFG jumps, jump pads),
with avoided reachabilities and spots, view targets and gaps. It is tested
against the C (`code/botlib/be_ai_move.c`, its names made `ref_*` in
`test/bottravel_ref_move.c`) the same way, over a made-up AAS world
(`test/bottravel_aas.c`), with the elementary actions (`EA_*`) logged. A
world has 24 reachabilities of every kind and of kinds there aren't (in a
third of the worlds all of one kind), and platforms with entities at the ends
of their way, between, or none. Bots are put near a reachability's start or
end at the distances the movement decides by, looking about where it wants
them to, on the ground, in the air, in water, at a ladder, on a platform or
another entity. After each call the result, what was pressed and asked, and
the bot's whole move state must be the same.

2,000 scenarios (`BOT_TRAVEL_RUNS`, the default) match, and 20,000 with
another seed. Run it with `zig build botlib-travel-test`. Under the test
(gcov) 1,377 of 1,401 lines of `be_ai_move.c` run; the 24 that don't are
`Intersection` and `BotFinishTravel_Walk`, which nothing calls (they aren't
ported). Of 63 mistakes planted in the Zig the default run catches 57, and
20,000 scenarios 60. Of the other three, returning early from the avoid spots
makes no difference to the only caller; -0.8 as a float rather than a double
matters for one value of a dot product; and predicting a visible position
over 19 hops rather than 20 wasn't reached. Valgrind finds nothing in the Zig.

Live, five bots played team deathmatch on ut4_abbey for 150 seconds, their
positions (to a unit), moves and kills printed by builds made for it: the
server before this part, that one with the fixed C, and the Zig. A run
depends on when it starts. One run of the Zig and two of the fixed C started
alike, and their 11,154 lines are the same. Other runs differ with each
build as much as between them (over four runs before and four after:
97,355 to 107,286 units covered and 99,052 to 109,167; 15 to 21 kills and 15
to 19). On ut4_casa, one run each, the bots got 16 kills before and after.
The bots nearly only walked and walked off ledges (a few barrier jumps); the
other kinds of travel rest on the test.

Faults of the C, fixed in both. Each was shown with the C that has only that
fix taken out: the first two with AddressSanitizer, the others by a different
result:

- A brush model numbered 256 had its type written one past the table.
- Standing on an entity with a model past the table read outside it.
- `BotMoveToGoal` cleared only part of its result, leaving the weapon, the
  direction and the view angles as the caller had them.
- The BFG jump compared the bot's view with angles not set yet, so it hardly
  ever jumped.
- Leaving a bobbing platform at its end, the bot moved the platform's way and
  not towards the reachability's end.
- The distance from an avoid spot to a reachability's end was reckoned and
  dropped, and an older one used.
- On top of an elevator wasn't tested (on top of a bobbing platform was,
  twice).
- Resetting the last avoided reachability looked at the tries one past the
  last, not its own.
- The place of a bobbing platform with no entity was used without being set.

Kept as the C does them: an elevator's distance to its end is a whole number;
a travel's result replaces flags set before it; `offhandgrapple` 0.5 is on in
some tests and off in others.

The bots' chat and elementary actions (`src/botlib/chat.zig`,
`action.zig`): the console messages a bot has seen, matching them with
templates, synonyms, random strings, a bot's own chat lines and replies, and
putting a message together from them; and what a bot presses, where it goes and
looks, and its commands. They are tested against the C
(`code/botlib/be_ai_chat.c` and `be_ea.c`, their names made `ref_*` in
`test/botchat_ref_*.c`) the same way. A scenario writes the five kinds of file
from a few words, so that they meet: broken, cut short, too long, with escape
characters and bytes past 127. Then it queues messages, matches, chats and
replies with messages of the same words, some as long as there is room, in
blocks of their own size.

2,200 scenarios (`BOT_CHAT_RUNS`, 2,000 by default, and a tenth of that for
the actions) match, and 22,000 with another seed. With `BOT_CHAT_CORPUS=dir`
the shipped files match too, with each of the 30 shipped bots' chat lines (8
scenarios each; `dir/botfiles/chats.txt` lists the bots' files). Run it with
`zig build botlib-chat-test`. Under the test (gcov) 1,214 of 1,313 lines of
`be_ai_chat.c` run and 122 of 137 of `be_ea.c`; all but one of the others are
in functions nothing calls (dumps, `BotPrintReplyChatKeys`,
`BotResetChatAI`, `EA_Tell` and four for items), which aren't ported. Of 72
mistakes planted in the Zig the test catches 65; by reading the code, the other
seven change no result. Valgrind finds nothing in 550 scenarios.

Live (five bots, team deathmatch on ut4_abbey for 60 seconds, what each
pressed and the game's chat calls printed by builds made for it), a run of the
Zig and one of the fixed C that started alike gave the same 9,653 lines. The
game queued and matched messages there, and entered chats with nothing in them:
it asked for no chat line and no reply, so those rest on the test.

Faults of the C, fixed in both. Each was shown with the C that has only that
fix taken out (for the signed offset, with the check of a negative length
written for one).

By AddressSanitizer, outside memory:

- `max_messages` below 1; a chat line with a long number or name; a reply's key
  with many bot names.
- A word looked for past the end of a text with a separator there, or after a
  synonym at its end that wasn't replaced.
- A message with variable 8, or one below 0, which a player's text with escape
  characters could hold; a variable with the length of an earlier match; a
  message that filled its buffer.
- A match variable of negative length, or a chat message asked for into a
  buffer of no size.
- An elementary action for a client that isn't one.
- A bot loading other chat lines freed the ones kept for all bots, which were
  used after that.

By a crash:

- The chat lines counted for a bot with no chat file loaded (address 0).
- Synonyms lacking a } were told of with their source already freed (valgrind
  shows the read).

By a different result, or blocks left:

- What matched past character 127 of a message was lost, as its place is kept
  in a signed char; it is read as an unsigned one now. (By reading the code,
  its length was also reckoned from before the string.)
- `random()` can be 1, which chose the one past the last: no random string, chat
  line or reply.
- A reply used in the last 20 seconds was chosen when there were others.
- A chat type's name of 32 characters or more had no end, nor had a message
  that failed half-way, which went on with an older one.
- The second of two tildes stayed in a message, and white space after a longer
  stretch of it.
- Messages were still handed out after a shutdown had freed them.
- Left allocated: the last chat state at a shutdown, chat lines loaded before
  `bot_reloadcharacters` was put off, and the source of a reply file ending at
  a (.

Chat strings are padded to a pointer's size, not a long's, which on Windows is
4 bytes (by reading the code; it only matters there).

Kept as the C does them: a word after two separators isn't found; a key that
didn't match leaves its variables to the others; reply priorities are compared
as whole numbers.

The bot library's interface (`src/botlib/interface.zig`): the table of
functions the engine gets (`GetBotLibAPI`), the library's setup and shutdown,
its variables, and a map, a frame and the entities for the AAS. It is tested
against the C (`code/botlib/be_interface.c`, its names made `ref_*` in
`test/botiface_ref_interface.c`), both over the real rest of the library, with
the engine's side as logged stubs. A scenario goes through a side's table:
setups, also without `weapons.c` or `items.c` or with no shutdown before, a
small made-up map, frames, entities, variables, what a game loads for a bot,
and shutdowns, after which nothing may be left.

2,000 scenarios (`BOT_IFACE_RUNS`) match, and 20,000 with another seed, as do
all the functions in the table. Run it with `zig build
botlib-interface-test`. All of `be_interface.c` that is compiled runs under it
(gcov) but `ValidClientNumber`, which nothing calls and which isn't ported. The
test catches all of 52 mistakes planted in the Zig, and valgrind finds nothing
in 500 scenarios.

Live (five bots on ut4_abbey for 40 seconds, the game's calls for setup, maps,
frames and entities and what each bot pressed printed by builds made for it),
each of five runs of the Zig gave the same lines as a run of the C, some
509,000, of which 504,000 are the results of entity updates and 4,400 inputs. Setups and shutdowns also come in the same order over a
`map_restart`, two changes of map and a quit, and with a broken `weapons.c`.

Faults of the C, fixed in both:

- An entity's number could be the one past the last, and what is past
  the entities was read and written (valgrind shows both with the fix taken
  out).
- After a setup that failed the shutdown did nothing. The log stayed open (seen
  live), what had been loaded was left, and the next setup read the last map's
  freed memory (valgrind, in the test). The shutdown gives it all back now; it still returns
  that the library isn't set up.
- A library variable asked for into a buffer of no size was ended before it
  (AddressSanitizer).
- `Sys_MilliSeconds` reckoned in a long, too small on Windows after 36 minutes
  (by reading the code; it only matters there).

Kept as the C does it: a second setup with no shutdown between loses what the
first one made. The table's `Test` did nothing without `DEBUG`, and returns 0.

What is left of the bot library in C are the printf-like functions
(`l_varargs.c`, `l_logwrite.c`).

`RB_DrawSun` isn't called, as in the C. `RB_AddDlightFlares`, which wasn't
either, is gone.

## The renderer: skins, fonts, start and end

Skins, marks and the shaders' noise (`src/render/skin.zig`, `marks.zig`,
`noise.zig`): replace `code/renderer/tr_skin.c` (moved out of `tr_image.c`),
`tr_marks.c` and `tr_noise.c`, which stay in the tree as the reference of
`skin_test.zig`, `marks_test.zig` and `shade_test.zig`.

`zig build render-marks-test` cuts marks out of random maps both ways and
compares every fragment, what the map's surfaces remember, and what is past
the room there was; `R_MARKS_FUZZ=n` is for n random maps (run the binary of
`render-marks-test-bin` directly) and `R_MARKS_BENCH=1` for the speed. Without
multiply-adds fused in the C the two are the same to the last bit, also for
6.3 million marks on the walls and curves of the 35 maps of UrT 4.3.4 (once,
in a client changed for that). Clang does fuse them for a CPU that can, as in
the engine before: corners were up to 0.02 units elsewhere. Faults of the C,
fixed in both (each shown by AddressSanitizer):

- With no room for a fragment, as many were written as there are.
- For fewer than no points the planes were written before their start.
- Without a map it crashed.
- For a wall whose number of indexes isn't a multiple of 3, the ones after its
  last were read.
- A polygon that isn't convex could be cut into more corners than there is
  room for. (By calling the cutting itself; no random map got there.)

`zig build render-skin-test` runs both over a hunk that puts guard bytes after
every allocation and files followed by bytes that would read as one more
surface, and compares skins, messages and calls for random files
(`R_SKIN_FUZZ=n`). `BSP_CORPUS=dir` loads all 437 skins of UrT 4.3.4 with each
and checks them against a plain reading of their lines (the most has 22
surfaces; none uses quotes). Faults of the C, fixed in both:

- A skin file with more than 32 surfaces wrote past `skin_t` into the hunk;
  the rest are now left out with a warning (as ioquake3 does).
- A shader name used as a skin, and the default skin, got a surface the size of
  a pointer, and its shader was written past it.
- A name shorter than `.skin` was compared from before its start.
- In the skin parser, a quoted token as long as the token buffer wrote its 0
  past the end, and a quote left open at the end of a file went on reading past
  it.

The noise comes from the C library's `rand`, so it isn't the same on every
system, as before.

Fonts (`src/render/font.zig`): replaces `code/renderer/tr_font.c`, which stays
in the tree as the reference of `font_test.zig` (`zig build
render-font-test`; `R_FONT_FUZZ=n` plays n random games and `BSP_CORPUS=dir`
loads the fonts of the pk3s there). The part that made the fonts' files with
FreeType wasn't compiled in, and isn't ported. Faults of the C, fixed in both
(each shown with the old C in the test; the first also in the game):

- A font's file was kept in memory. With one kept, the memory for files being
  read is never cleared as a whole.
- With six fonts loaded, which is as many as there is room for and as UrT has,
  who asked for one of them again got none.
- The last character (255) had the number in the file for its shader.
- A picture's name that fills its 32 bytes went on into what is after it.
- Nowhere to write the font to (address 0) crashed.

The renderer's start and end, its cvars and the screenshots
(`src/render/init.zig`, `screenshot.zig`): replace `code/renderer/tr_init.c`,
the last of the renderer's C, which stays in the tree as the reference of
`init_test.zig`. `zig build render-init-test` plays random games from the
client's table of calls to the end on both, with the pictures read from a
made-up screen into memory with guard bytes (`R_INIT_FUZZ=n` for n games).
Faults of the C, fixed in both (the first three seen in the game; the memory's
end and the last three with the fault put back in the C, in the test):

- With a window whose width isn't a multiple of 4, TGA screenshots and
  levelshots were skewed and without their colours, and were written past the
  end of their memory: rows of three bytes a pixel come padded.
- Several screenshots in one frame all went into the file of the last.
- `screenshot levelshot` without a map crashed.
- The rows of a video without compression weren't padded, as AVI wants it
  (ffmpeg plays both); the size in the file's header too (`cl_avi.c`).
- "Wrote" was printed for a screenshot that the frame had no room for, and
  `shot9999.tga` was never used.
- `r_maxpolys` and `r_maxpolyverts` had no limit, and the size of their memory
  could be too big for an int: there was too little then. The most is 1048576
  and 4194304 now.
- An end before the first start read a cvar that isn't there yet. (No way
  there was found in the game.)

## Ported modules

C sources and defines mirror the old Makefile, now removed (deliberate differences:
no `-ffast-math`/`-funroll-loops` tuning flags; clang needs `-fgnu89-inline`). Engine modules are being
ported to Zig one at a time under `src/`, each exporting the same C ABI as
the file it replaces and checked against it by a differential test:

| Zig module     | Replaces               |
|----------------|------------------------|
| `src/md4.zig`  | `code/qcommon/md4.c`   |
| `src/md5.zig`  | `code/qcommon/md5.c`   |
| `src/sound/mixer.zig` (a loaded sound is brought to the device's rate by a loop made for each sample format and `dmaHD_interpolation`: 1.9 times as fast as through function pointers, with the same samples; left and right are mixed apart and joined at the end, many samples at a time: 0.33 -> 0.20 ms a frame with 37 sounds on an i7-5500U, with the same samples) | `code/client/snd_dma.c`, `snd_dmahd.c`, `snd_mix.c`, `snd_mem.c`, `snd_adpcm.c`, `snd_wavelet.c` |
| `src/sound/codec.zig` | `code/client/snd_codec.c`, `snd_codec_wav.c`, `snd_codec_ogg.c` (WAV and Ogg Vorbis files; Ogg decoding stays in libvorbisfile) |
| `src/sound/main.zig` | `code/client/snd_main.c` (`S_Init` and the `S_*` calls; the OpenAL backend, `snd_openal.c` and `qal.c`, is removed) |
| `src/client/cinematic.zig` | `code/client/cl_cin.c` (RoQ cinematics) |
| `src/client/parse.zig` | `code/client/cl_parse.c`, `cl_net_chan.c` (server messages: gamestates, snapshots, server commands, downloads, and the netchan XOR; the client state comes from `code/client/client.h`, translated by `build.zig`) |
| `src/client/cgame.zig` | `code/client/cl_cgame.c` (the cgame VM: loading it, its system calls, the snapshots, user commands and server commands it asks for, and the client's view of the server's time) |
| `src/client/ui.zig` | `code/client/cl_ui.c` (the ui VM: loading it, its system calls, the server browser's lists and their cache, the key bindings and CD key it reads) |
| `src/client/input.zig` | `code/client/cl_input.c` (the key buttons and their commands, mouse and joystick moves into usercmds, the packets of usercmds and reliable commands the client sends) |
| `src/client/keys.zig` | `code/client/cl_keys.c` (key and char events to the console, menus, cgame, chat or bindings; the edit fields; bind, unbind, bindlist; the console history in q3history) |
| `src/client/console.zig` | `code/client/cl_console.c` (the console's text, word wrap and colours, the notify lines, the drawn console, toggleconsole, messagemode, clear, condump) |
| `src/client/scrn.zig` | `code/client/cl_scrn.c` (drawing at the 640x480 virtual screen: pictures, boxes, chars and strings with colour codes; the demo notice, clock and spree; the debug graph; each frame by connection state) |
| `src/client/avi.zig` | `code/client/cl_avi.c` (recording video: the AVI file of pictures and sound, its index and headers) |
| `src/client/main.zig` | `code/client/cl_main.c` (the client's start and end, its cvars and commands, each frame, `vid_restart`; the variadic `CL_RefPrintf` stays in C, `code/client/cl_refprintf.c`) |
| `src/client/servers.zig` | `code/client/cl_servers.c`, which was in `cl_main.c` (the server browser: the masters' and local network's lists, pings, server status, the CD key check) |
| `src/client/connect.zig` | `code/client/cl_connect.c`, which was in `cl_main.c` (connect, disconnect, reconnect, rcon; the reliable commands; the packets that come; timeouts; which missing maps to download) |
| `src/client/demo.zig` | `code/client/cl_demo.c`, which was in `cl_main.c` (recording and playing demos: record, stoprecord, demo, timedemo's result, nextdemo) |
| `src/client/download.zig`, `http.zig` | `code/client/cl_curl.c` and libcurl (map downloads over HTTP and HTTPS, on Zig's own client; tested against a web server in the test, not the C) |
| `src/server/world.zig` | `code/server/sv_world.c` (where the entities are: linking them into the world's sectors, the entities in a box, traces and point contents against them) |
| `src/server/snapshot.zig` | `code/server/sv_snapshot.c` (what each client is sent: the entities it can see, as the difference from a snapshot it has, the commands it hasn't acknowledged, and how often, by its rate) |
| `src/server/net_chan.zig` | `code/server/sv_net_chan.c` (the server's side of a connection: the netchan XOR, and messages waiting while one goes out in fragments) |
| `src/server/client.zig` | `code/server/sv_client.c` (the clients: connecting and leaving, the gamestate they start from, the pure-pk3 check, downloads, their commands and their moves; most exposed to what anyone sends) |
| `src/server/main.zig` | `code/server/sv_main.c` (what comes without a connection: status, info, rcon and its rate limits, floods of them; commands waiting for each client; masters; pings, timeouts and the frame; the variadic `SV_SendServerCommand`, `SV_BroadcastMessageToClient` and `SV_LogPrintf` stay in C, `code/server/sv_varargs.c`) |
| `src/server/init.zig` | `code/server/sv_init.c` (starting and stopping the server, loading a map, configstrings, client slots, the pk3 list of a pure server, the server's cvars; `src/server/slots.zig` has the client slots there are, which the whole server goes by rather than `sv_maxclients`) |
| `src/server/game.zig` | `code/server/sv_game.c` (the game VM: loading, restarting and ending it, and every system call it makes: the server, the entities and clients it shares, and the bot library behind `botlib_export`'s table, whose script parser, route finding, sampling and movement are Zig and the rest C) |
| `src/server/bot.zig` | `code/server/sv_bot.c` (the bots' side of the server: their slots, the commands and snapshots they read, debug polygons, and the engine that the bot library is given; the variadic `BotImport_Print` stays in C, `code/server/sv_varargs.c`) |
| `src/qcommon/cmd.zig` | `code/qcommon/cmd.c` (the command buffer, cut into lines at a newline or a `;` outside quotes; the tokenizer every command, rcon and server command goes through; the commands and what runs them) |
| `src/qcommon/cvar.zig` | `code/qcommon/cvar.c` (the cvars: found by name in any case, what each may be set to, what goes into userinfo, serverinfo and the config, and their console commands) |
| `src/qcommon/net_chan.zig` | `code/qcommon/net_chan.c` (a connection's sequenced packets, long messages sent in fragments and put back together, the local player's loopback, addresses, and the way every packet goes out; the variadic `NET_OutOfBandPrint` stays in C, `code/qcommon/net_varargs.c`) |
| `src/qcommon/net_ip.zig` | `code/qcommon/net_ip.c` (the UDP socket, packets through a SOCKS5 server, the local addresses, a dedicated server's sleep until a packet comes) |
| `src/sys/unix_main.zig`, `src/sys/terminal.zig`, `src/sys/events.zig` | `code/unix/unix_main.c` (on Linux and macOS: the start and the end, the terminal's console, commands through a pipe, the queue of events, native game modules, the clipboard; the variadic `Sys_Error` and `main` stay in C, `code/unix/sys_varargs.c`) |
| `src/sys/windows.zig`, `windows_main.zig`, `windows_console.zig`, `win32.zig` | `code/win32/win_sys.c` (the same on Windows, with `events.zig` and `sys_varargs.c` too; what it shares with Linux and macOS is in `shared.zig` and `process.zig`). Tested under Wine: `zig build sys-windows -Dtarget=x86_64-windows-gnu -fwine` |
| `src/sys/unix.zig` | `code/unix/unix_shared.c` and `linux_signals.c` (on Linux and macOS: the clock, the paths, what is in a directory, random bytes, an end in good order on a signal: one that asks for it, such as SIGTERM, is only noted and the game ends between two frames, as the C, ending right in the handler, now and then waited for ever for something the graphics driver had locked; after 10 seconds it ends whatever hangs, also after a crash) |
| `src/qcommon/q_shared.zig` | `code/qcommon/q_shared.c` (file names, the tokenizer scripts are read with, strings with limits, colour codes, info strings, byte order; the printf-like `va`, `Com_sprintf`, `COM_ParseError` and `COM_ParseWarning` stay in C, `code/qcommon/q_varargs.c`) |
| `src/qcommon/common.zig`, `src/qcommon/memory.zig`, `src/qcommon/complete.zig` | `code/qcommon/common.c` (printing, errors, the command line, events and their journal, the CD key and config files, the start, the frame; the zone and the hunk; completing a console line; what takes printf arguments or calls `setjmp` is C still, in `code/qcommon/com_varargs.c`) |
| `src/qcommon/files.zig` | `code/qcommon/files.c` (finding a file in the folders and pk3 files of the search path, reading and writing, lists of files and mods, pure servers and which pk3 files a client lacks; the variadic `FS_Printf` stays in C, `code/qcommon/fs_varargs.c`) |
| `src/qcommon/q_math.zig` | `code/qcommon/q_math.c` (vectors, angles, planes, bounds, the 162 byte directions, colours; the collision package for the native qagame and the QVM tools still builds the C) |
| `src/server/ccmds.zig` | `code/server/sv_ccmds.c` (the operator's commands: kick, map, map_restart, status, say, tell, forcecvar and the rest; finding a player by slot or name; server-side demos) |
| `src/vm/vm.zig` | `code/qcommon/vm.c` (QVM loading, VM table; the variadic `VM_Call` / `VM_DllSyscall` stay in C, `code/qcommon/vm_call.c`) |
| `src/vm/interp.zig` | `code/qcommon/vm_interpreted.c` (bytecode interpreter) |
| `src/vm/jit.zig`, `jit_x64.zig`, `jit_a64.zig` | `code/qcommon/vm_x86_64.c`, `vm_x86_64_assembler.c` (JIT; adds Windows x64 and arm64) |
| `src/vm/args.zig` | new: bounds checks for system-call pointer arguments (`VMS`/`VMB`/`VMT`/`VMV`/`VMN`, replacing `VMA`) |
| `src/image/jpeg.zig` | `code/jpeg-6` (IJG JPEG library 6) and the libjpeg glue in `code/renderer/tr_image.c` |
| `src/image/tga.zig`, `bmp.zig`, `pcx.zig`, `png.zig`, `root.zig` | the TGA, BMP, PCX and PNG loaders in `code/renderer/tr_image.c` and `code/qcommon/puff.c` (`IMG_Load`) |
| `src/fs/pk3.zig` | `code/qcommon/unzip.c` (pk3 reading; `src/qcommon/files.zig` uses it) |
| `src/net/msg.zig`, `msg_c.zig` | `code/qcommon/msg.c`, `huffman.c` (network messages, Huffman coding, deltas) |
| `src/cm/load.zig`, `src/bsp/bsp.zig` | `code/qcommon/cm_load.c` (collision map loading from BSP files) |
| `src/cm/query.zig` | `code/qcommon/cm_test.c` (leaf, contents, PVS and area queries) |
| `src/cm/boxtrace.zig` | `code/qcommon/cm_trace.c` (box, point and capsule traces) |
| `src/cm/patchcollide.zig` | `code/qcommon/cm_patch.c`, `cm_polylib.c` (curved surface collision) |
| `src/render/bsp.zig` | `code/renderer/tr_bsp.c` (world map loading for the renderer) |
| `src/render/curve.zig`, `stitch.zig` | `code/renderer/tr_curve.c`, `tr_stitch.c` (patch subdivision, LoD crack stitching) |
| `src/render/image.zig` | `code/renderer/tr_image.c` (finding, loading and resizing images, mip levels, brightness, the renderer's own images; the decoders are in `src/image`) |
| `src/render/main.zig` | `code/renderer/tr_main.c` (the views of a frame: matrices, culling, the sorted list of surfaces, mirrors and portals; the renderer's state) |
| `src/render/world.zig` | `code/renderer/tr_world.c` (the map's surfaces in a view: visible leaves, the tree, culling, the lights of each surface) |
| `src/render/light.zig` | `code/renderer/tr_light.c` (the light of entities from the map's light grid and dynamic lights) |
| `src/render/init.zig`, `src/render/screenshot.zig` | `code/renderer/tr_init.c` (the renderer's start and end, its cvars, the video modes, the client's table of calls; screenshots, levelshots and the frames of a video) |
| `src/render/scene.zig` | `code/renderer/tr_scene.c` (what the game wants in a picture: entities, lights, polygons, the camera) |
| `src/render/commands.zig` | `code/renderer/tr_cmds.c` (the list of commands for the back end, the frame's start and end, `r_speeds`) |
| `src/render/backend.zig` | `code/renderer/tr_backend.c` (carries out the list of commands: views, 2D pictures, cinematics) |
| `src/render/rhi.zig` | `code/renderer/tr_rhi_gpu.c` (the renderer's draw calls for `gpu.zig`, `r_rhiStats`) |
| `src/render/marks.zig` | `code/renderer/tr_marks.c` (marks on the map: the game's polygon, cut to the walls and curves it falls on) |
| `src/render/skin.zig` | `code/renderer/tr_skin.c` (skins: which shader each surface of a player's model has) |
| `src/render/font.zig` | `code/renderer/tr_font.c` (fonts drawn before the game was made) |
| `src/render/noise.zig` | `code/renderer/tr_noise.c` (the noise of the shaders) |
| `src/render/sky.zig` | `code/renderer/tr_sky.c` (the sky box, clouds, the sun) |
| `src/render/flares.zig` | `code/renderer/tr_flares.c` (the glare of lights) |
| `src/render/shadows.zig` | `code/renderer/tr_shadows.c` (shadow volumes and flat shadows) |
| `src/botlib/script.zig` | `code/botlib/l_script.c` (the bot library's lexer: C-like tokens from a script in memory or a file) |
| `src/botlib/precomp.zig` | `code/botlib/l_precomp.c` (the precompiler over it: defines, includes, `#if`, `$evalint`; the menus' and HUD's handles; the variadic error and warning functions stay in C, `code/botlib/l_varargs.c`) |
| `src/botlib/route.zig` | `code/botlib/be_aas_route.c` (route finding: travel times and routes between areas through the AAS clusters and portals, their caches, route prediction, random goals, hiding places) |
| `src/botlib/routealt.zig` | `code/botlib/be_aas_routealt.c` (alternative routes) |
| `src/botlib/sample.zig` | `code/botlib/be_aas_sample.c` (the area a point is in, box and area traces through the AAS tree, faces, entities linked into areas) |
| `src/botlib/move.zig` | `code/botlib/be_aas_move.c` (physics settings, ground, ladders, water, weapon jumps, client movement prediction) |
| `src/botlib/reach.zig` | `code/botlib/be_aas_reach.c` (reachability between areas: walking, steps, jumps, ladders, swimming, teleporters, elevators, bobbing platforms, jump pads, grapple, weapon jumps; the area questions) |
| `src/botlib/aasmain.zig` | `code/botlib/be_aas_main.c` (the AAS world, a map's setup, loading and frames, the config string indexes; `AAS_Error` stays in C, `code/botlib/l_varargs.c`) |
| `src/botlib/aasfile.zig` | `code/botlib/be_aas_file.c` (loading and writing `.aas` files) |
| `src/botlib/bspq3.zig` | `code/botlib/be_aas_bspq3.c` (the BSP's entities and their keys, the engine's traces and PVS) |
| `src/botlib/entity.zig` | `code/botlib/be_aas_entity.c` (the game's entities in the AAS) |
| `src/botlib/cluster.zig` | `code/botlib/be_aas_cluster.c` (clusters and portals) |
| `src/botlib/optimize.zig` | `code/botlib/be_aas_optimize.c` (dropping the geometry the bots don't need from a written file) |
| `src/botlib/debug.zig` | `code/botlib/be_aas_debug.c` (debug lines and polygons: faces, areas, reachabilities) |
| `src/botlib/memory.zig` | `code/botlib/l_memory.c` (blocks from the engine's zone and hunk) |
| `src/botlib/libvar.zig` | `code/botlib/l_libvar.c` (the library's variables) |
| `src/botlib/log.zig` | `code/botlib/l_log.c` (its log file; `Log_Write` and `Log_WriteTimeStamped` stay C in `code/botlib/l_logwrite.c`) |
| `src/botlib/crc.zig` | `code/botlib/l_crc.c` (CRC-16) |
| `src/botlib/lstruct.zig` | `code/botlib/l_struct.c` (structures read from and written to scripts) |
| `src/botlib/weight.zig` | `code/botlib/be_ai_weight.c` (fuzzy weights) |
| `src/botlib/weap.zig` | `code/botlib/be_ai_weap.c` (the weapon AI) |
| `src/botlib/gen.zig` | `code/botlib/be_ai_gen.c` (genetic selection) |
| `src/botlib/character.zig` | `code/botlib/be_ai_char.c` (bot characters) |
| `src/botlib/goal.zig` | `code/botlib/be_ai_goal.c` (item goals, map locations and camp spots, the goal stack, avoided goals) |
| `src/botlib/travel.zig` | `code/botlib/be_ai_move.c` (the bots' movement: choosing reachabilities and travelling them) |
| `src/botlib/chat.zig` | `code/botlib/be_ai_chat.c` (the bots' chat: console messages, match templates, synonyms, chat lines and replies) |
| `src/botlib/action.zig` | `code/botlib/be_ea.c` (the bots' elementary actions) |
| `src/botlib/interface.zig` | `code/botlib/be_interface.c` (the bot library's table of functions, setup and shutdown) |
| `src/render/shade.zig`, `shade_calc.zig` | `code/renderer/tr_shade.c`, `tr_shade_calc.c` (drawing a batch with a shader: colours, waves, texture coordinates, deformations, dynamic lights, fog) |
| `src/render/surface.zig` | `code/renderer/tr_surface.c` (map faces, curves, triangles, models, polygons, sprites, beams, rails and lightning into the batch) |
| `src/render/shader.zig` | `code/renderer/tr_shader.c` (shader scripts, shaders, remapping) |
| `src/render/model.zig` | `code/renderer/tr_model.c` (MD3 model loading, tags, bounds) |
| `src/render/mesh.zig` | `code/renderer/tr_mesh.c` (adding MD3 models to the scene: frames, level of detail, culling, fog, shaders) |
| `src/platform/video.zig` | `code/unix/sdl_glimp.c` (window; a GPU device instead of a GL context) |
| `src/platform/input.zig` | `code/unix/sdl_glimp.c` (keyboard, mouse, joystick) |
| `src/platform/audio.zig` | `code/unix/sdl_snd.c` |
| `src/net/netsim.zig` | packet delay queue in `code/qcommon/net_chan.c` |
| `src/net/timesync.zig` | decision logic of `CL_AdjustTimeDelta` (`cl_timeSync`) |
| `src/net/netstats.zig` | new: `cl_netstats` / `sv_netstats` telemetry |

## Numeric conversions: `cast`

`src/cast.zig` is imported as `const cast = @import("cast").cast;` by the
modules `build.zig` makes of `src/` (`zmod`). `cast(c_int, x)` converts any
integer or float to any integer or float type, of any width: `@intCast`,
`@floatCast`, `@floatFromInt` or `@intFromFloat`, whichever fits, with the
type written where the conversion is. A value the type can't hold panics in
the safe modes, as with those. Bare casts stay where the type comes from the
context (shift amounts, bit fields) or is a vector. `src/game/` doesn't use it
yet.

## Renderer: SDL3 GPU

The game renders through SDL3's GPU API: Vulkan on Linux/Windows/Android,
Metal on macOS (not yet run on a Mac), D3D12 on Windows (SDL's default
there; `SDL_GPU_DRIVER=vulkan` selects Vulkan). The original OpenGL
renderer is gone, after this one had been checked against it (below): there
is no fallback, so without a usable driver the game stops with a message
that says so. To compare with OpenGL again, build the commit before the one
that removed it. A config with `seta r_renderer "gl"` in it still works; the
setting is ignored with a note. So are the other settings that only meant
something to OpenGL (`r_glDriver`, `r_allowExtensions`, the `r_ext_*` ones
except `r_ext_texture_filter_anisotropic`, `r_ext_max_anisotropy` and
`r_ext_multisample`,
`r_colorbits`, `r_depthbits`, `r_stencilbits`, `r_stereo`, `r_finish`,
`r_primitives`, `r_ignorehwgamma`, `r_drawBuffer`, `r_logFile`,
`r_measureOverdraw`, `r_nobind`).

* `code/renderer/tr_rhi.h` is the seam between the Quake 3 renderer and a
  graphics API: one self-contained draw call (state bits, cull, up to two
  textures, vertex/colour/texcoord arrays, indexes), view state (viewport,
  matrices, depth range, clip plane), clears, image upload and readback.
  `src/render/rhi.zig` + `src/render/gpu.zig` implement it. The `GL_*` names left
  in the renderer are plain numbers (`tr_glconst.h`).
* The GPU backend records each frame's draws and replays them in one render
  pass into an offscreen scene texture, which is presented through the
  engine's gamma ramps (`r_gamma`, overbright) in a shader, so gamma works on
  every platform and only affects the game window.
* A frame's vertices and indexes are written straight into the memory the GPU
  copies from (`src/render/upload_list.zig`), not into lists of their own
  first. That memory may be uncached: write it from its start on, and never
  read it back. `src/render/vertex.zig` makes the vertices, 16 bytes at a time.
* The draws of a batch have the same triangles: `sameIndexes` (`tr_rhi.h`) says
  so, and their indexes are copied once. Positions are still copied for each:
  one vertex offset counts for all of a draw's buffers, so sharing them would
  take a bind for each draw, for what is estimated at 1% of a frame's time.
  A stage's texture coordinates come straight from `tess.texCoords` if nothing
  is done to them; `tess.svars.texcoords` isn't written then.
* `r_supersample` below 1 draws the views of the world into smaller targets of
  their own, with all their effects, then enlarges them onto the window's
  (`src/render/shaders/enlarge.slang`, Catmull-Rom without its overshoot), where
  the 2D pictures and the models among them are drawn. `gpu.zig` swaps the two
  sets of targets (`useSmall`); everything that comes in still counts in the
  window's pixels. What the effects keep, such as depths, is as large as the
  smaller of window and scene (`Size.mask`).
* `r_mergeLightmaps` (on by default): the map's lightmaps are put together on a
  few large pages (`src/render/light_pages.zig`), so that surfaces that differ
  only in their lightmap are drawn at once: 14 to 21% fewer draws in timed demos
  of Turnpike and Paris, though hardly more frames a second (0 to 2%) on a fast
  processor. The
  loader moves the surfaces' lightmap coordinates; a surface keeps a lightmap of
  its own if its coordinates go past the edges, or its shader uses them for
  anything but the lightmap. The first numbers in `tr.lightmaps` are the pages,
  the ones after them the single lightmaps. Single pixels where two walls meet
  can come from the other wall. A shader that `R_RemapShader` puts in another's
  place has one lightmap for all surfaces, as before; which one, and so how they
  look, can differ with this on.
* A surface that is in several leaves of the map gets only the dynamic lights
  that reach the first one visited (as in Quake III), unless another surface in
  its batch has the light. So `r_mergeLightmaps` can change which walls a shot
  lights up.
* Shaders: one Slang source per pipeline in `src/render/shaders/*.slang`,
  compiled to SPIR-V (Vulkan), MSL (Metal) and DXIL (D3D12); the outputs
  are committed, so normal builds need no shader tools, and the backend
  picks whichever format the device takes. The sources follow SDL's binding
  rules for all three (Vulkan sets, Metal slots, D3D12 register spaces;
  `TEXCOORDn` semantics for D3D12's input layout). `zig build shaders`
  regenerates all of them (SPIR-V and MSL too) and needs both `slangc`
  (or `-Dslangc=/path/to/slangc`) and the DirectX Shader Compiler's
  `libdxcompiler.so` + `libdxil.so` on the library path. Use Microsoft's
  release (github.com/microsoft/DirectXShaderCompiler/releases, v1.10.2611
  tested): Void's `DirectXShaderCompiler` 1.9 package rejects every shader
  that samples a texture and has no `libdxil` to sign. `-Dd3d12=false`
  leaves the DXIL out (Windows then uses Vulkan).
* `r_rhiStats 1` prints per-call and per-path counters at renderer shutdown;
  `r_gpuDebug 1` enables the Vulkan validation layers.
* Checked against OpenGL, before that was removed, by frame-locked
  screenshots with Vulkan validation on: menu, ut4_casa world (with and without `vid_restart` after the map
  load), fog (ut4_ramelle), the vertex-lit/lightmapped fast paths
  (`r_ignoreFastPath 0`) and `r_showtris`. Differences: the HUD clock, a few
  dozen scattered pixels, and texture edges where GL's `GL_CLAMP` blends in
  the border colour; the GPU path clamps to the edge (as ioquake3 does).
  Later, from demos played back frame by frame: mirrors, dynamic lights,
  stencil shadows (also in a mirror), flares (on ut4_sands and, with a
  patched map, in a mirror), `r_drawSun`, `r_shownormals`, `r_showImages`,
  debug polygons and the axes drawn for a missing model, all no further from
  OpenGL than a plain frame is; the axes are 1 pixel wide instead of 3.
* Only tested on Linux (Vulkan, RADV). The Metal shaders are generated from
  the same source and follow SDL's Metal binding rules, but have not run on
  a Mac yet (no Metal on Linux); Windows can use the Vulkan/SPIR-V path,
  D3D12 has only been run under Wine (vkd3d translates it to Vulkan), where
  it matches Linux Vulkan to a pixel; not yet on a real Windows D3D12 driver.
  Under Wine the D3D12 swapchain cannot change present mode, so it stays
  vsync.
* Speed: depends on the Vulkan driver. Medians of seven runs, 454-frame
  timedemos at 800x600 off-screen on a Radeon RX 6700 XT, with the engine's
  limit of one frame per millisecond taken out: on three maps OpenGL made
  1593, 1555 and 2624 fps; Vulkan with Mesa's driver (RADV) 1780, 1713 and
  3047; with AMD's (amdvlk) 1529, 1493 and 2162. `VK_DRIVER_FILES` chooses
  the driver when both are installed.
* While `timedemo 1` plays a demo, a frame no longer has to take a whole
  millisecond (Quake3e does the same), so that it measures the engine and not
  the clock; older figures above 700 fps or so came out too low. Everywhere
  else that limit stays.
* Flares need to know whether something is in front of them. OpenGL read
  the depth buffer back one flare at a time; the GPU path draws one test
  pixel per flare at its depth and downloads those, once per view
  (`UrtGpu_TestDepth`). It doesn't wait for the answers: they are used when they
  come, a frame or two later, found again by an id made of the light's surface
  and its view, and are good for a second or two. A flare lives only while it is
  seen, so the answers can't be kept with it. On ut4_sands (236 flares, Radeon RX
  6700 XT, 640x360 and 1920x1080) waiting took 0.7 ms a frame: about 850 frames
  a second with `r_flares 1`, 1600 to 2280 now, 1770 to 2630 without flares. None
  of the game's own maps have any.
* Two of these can't be seen in the game as it is: UrT 4.3 sets
  `cg_shadows` back to 0, and the call that draws the sun is compiled out
  (`RB_RenderDrawSurfList`), as in the original Quake 3 source.
* Gone with OpenGL: `r_measureOverdraw`, stereo, drawing to the front
  buffer, the GL call log.

### Flags: a slip in the game's code

Urban Terror 4.3.4's bots fill in what they carry in one function
(`func92227` in the disassembly), which asks for item 1, the red flag, three
times: for the red flag's place, the blue one's and the neutral one's. Everywhere
else the game asks for 1, 2 and 3. So bots of the red team never learned that
they had the blue flag, and went after items or back to the empty stand. When
the server loads the game it changes that one number, the second 1 into a 2
(`src/server/botaid.zig`), in memory, before the code is compiled or prepared
for the interpreter (`vm_codeFix` in `src/vm/vm.zig`). Only if the code's CRC is
that version's, and not with `bot_smarter 0`. A `map_restart` keeps the code it
has. A native module (`vm_game 0`) isn't touched.

Bots with a flag also get no "nearby goal" from the bot library any more: a
third of the time they were after dropped weapons.

Matches of 5 minutes on eight maps, 4 against 4, both with the route files
below. How often the way home was the goal of those with a flag, red and blue:
1% and 64% before, 62% and 68% with the slip put right (16 matches each). Flags
brought home of those taken: 6 of 74 before; 6 of 63 and 13 of 88 with only that, 24 of 75 without the
detours too (16 matches each). Sprinting with enemies in sight made no clear
difference (11 of 61, and 26 of 75 without detours) and was left out. The
finished change against the server before it, 16 other matches each: 22 of 71
against 6 of 59; by team, red 19 of 42 against 0 of 35, blue 3 of 29 against 6 of
24.

### Going with who has a flag

The game has Quake 3's code for this (`func86914`, its `BotCTFSeekGoals`), and
it works, but a bot must happen to see the carrier (`func96843`), and one that
is after the flag itself isn't asked. In matches of eight bots, teammates went
along in 18% of the looks (two a second), while the nearest was about 600 units
away when the flag was taken.

So twice a second `src/server/botaid.zig` gives the two nearest of a carrier's
team, up to 2000 units away, the job as the game itself does it, by writing the
same numbers into the bot's state (`mind`: offsets in `bot_state_t`, which is
9108 bytes a player from 35145324 in the game's memory). It also keeps the job
from ending after ten seconds without a look at the carrier, and lets the bots
stand still near the carrier only while the carrier does: they were left behind.
Bots with orders from a player are left alone. The places are those of 4.3.4, so
this too is only done if the code's CRC is that version's. The carrier may be a
player.

Only in capture the flag: nowhere else does the game end the job. Bots that are
after their own team's stolen flag go on with that, as without it their team
can't score. One that dies on the way still counts as one of the two.

Matches of 5 1/2 minutes on eight maps, 4 against 4, one team helped, each team
in turn. In this form (16 matches) teammates went along in 71% of the looks, 19%
in the other team; 13 of 27 flags taken were brought home, and 8 of 37 without.
With three rounds of earlier forms (64 matches in all): 39 of 97, and 33 of 132.
So more of the flags get home, but fewer are taken, and the gain in captures
themselves is small and may be chance.

### Route files for walls that aren't always there

A `func_wall` (or another `func_*`) with a `gametype` is only there in those
game types, but the shipped `.aas` files have all of them always solid. In the
other game types a map falls apart for the bots: on Sanctuary in capture the flag
29% of the spawns' pairs had a way between them, and no bot moved.

`src/server/botroutes.zig` looks at the map's entities and at what the game has
spawned, which it has before it loads the routes. (Not at the keys: the game has
rules of its own, such as team survivor's walls in freeze tag.) The numbers of
the missing walls' models, in the map's order and each followed by a space, make
an FNV-1a hash of 32 bits: `maps/ut4_sanc_walls_053d16f5.aas`. If that file is
there, the bot library is told that this is the map's name, so its route cache
has a file of its own as well. If it doesn't load, as after a change of the map,
the map's own is loaded.

To make one: in a copy of the `.bsp` rename the classname of the missing walls to
something of the same length that isn't known (`none_wall`), run bspc
(https://github.com/TTimo/bspc, its `Q3_MAX_MAP_*` raised to 0x40000 for the
bigger maps) with `-bsp2aas map.bsp -forcesidesvisible -optimize`, and copy bytes
8 to 11, the map's checksum, from the shipped `.aas`: the copy's isn't the map's.

A pk3 isn't marked as needed by clients for an `.aas` in it.

### Rounder players and weapons

`r_smoothModels` (`src/render/smooth.zig`, `smoothMesh` in `surface.zig`) puts a new
point in the middle of an MD3's edges, out where the normals say the surface
curves (the middle of a PN triangle's edge), so that one triangle becomes up to
four. Which edges is worked out once for a surface, while the map loads
(`R_PrepareModels`; a player's body takes up to 6 ms) or, if it was off then, when
it is first drawn near:

- Only an edge that two triangles share, with the same places and normals in
  every frame. Models have their vertexes split at seams; an edge that bent on
  one side only would leave a crack. `smooth.zig`'s test bends random closed balls
  with random splits and counts that each edge still has two sides.
- Only where the normals are nearly those of the faces (a cosine of 0.74 to 0.82).
  Weapons are boxes with soft shading, and swell without this.
- No further out than 0.12 of the triangle's width at that edge: long thin faces of
  weapons bulged in the middle.
- Only if it is seen: out by a hundredth of the edge in some frame. An edge that
  isn't is left whole on both sides, and its triangles get fewer pieces. This and
  the shorter distance took the cost on Turnpike at 640x360 from 46% to 16%.

A batch takes 1000 vertexes, so a player's body goes out in several (`Part`). The
shadow volumes of `r_shadows 2` need a model in one batch and stay as they were.

### The light on models

`lightingDiffuse` (players, weapons and most other models) is worked out in the
vertex shader (`modelLight` in `q3.slang`) since it took 6 to 8% of a frame's
processor time; what is left of that is about a third. `r_modelLight 0` has the
processor do it (`diffuseColor` in `shade_calc.zig`), which is also what the
tests compare with the C.

* The vertex stays 32 bytes: the normal's x and y take the place of the second
  texture's coordinates, its z that of the colour's red and green
  (`vertex.zig`). So stages with a second texture, with an alpha of their own or
  with colours adjusted for fog are still done by the processor (`litOnGpu` in
  `shade.zig`).
* The light is in the vertex uniforms, with the entity's matrix. It is no part
  of a pipeline's key.
* The colours are cut to whole steps of 1/255 as before; now and then one is a
  step off, where the last bit of the sum differs.

### The map stays on the graphics card

What never changes of a map was copied for each frame, twice: into the batch
(`tess`), then into the frame's upload memory. With `r_mapOnCard` 1 (the
default; it is read when a map is loaded) `src/render/still.zig` puts it into a
buffer once, and those batches have indexes only. That is 2 to 9% more frames a
second (640x360, effects off, five demos; processor cycles 1 to 6% fewer).
Where the graphics card is the limit it hardly shows: half a percent at
3440x1440 with 8 samples and all effects.

* The vertexes are there as a stage sees them (colour and coordinates), so no
  shader or pipeline is different. A map shader's surfaces are one run; if its
  stages see them differently, the run is there once for each (`stillCopy`).
* Shaders whose vertexes change with time, the view or the entity are left out
  (`lookOf`): waves, environment maps, moving textures, `deformVertexes`. So
  are batches in fog, surfaces a dynamic light reaches, and plants that sway.
  A batch is either all from the card or all from `tess`; `still.takes` ends
  it where that changes.
* All of a curve's points are there; the indexes pick the rows and columns that
  are used at this distance. With `r_curveDetail 4` most maps take 2 to 5 MB,
  ut4_prague_v2 14. The console says how much when a map is loaded.
* `isOffscreen` (`main.zig`) reads a mirror's vertexes from the batch and so
  calls `still.never`, which holds for one surface (a batch begun again may be
  the card's). `player_shadows.zig` reads them too, but has a shader of its own
  that no surface of the map has.
* In `gpu.zig` each pass that goes through the frame's commands binds one buffer
  or the other (`Drawer`).
* The test (`render-still-test`) draws random maps both ways and compares the
  triangles.

### Models of one pose stay there too

In a match of 32 nine tenths of the vertexes copied for a frame were models',
80,000 of them, and most of those weapons', which have one pose. With
`r_modelsOnCard` 1 (the default; read when a map is loaded)
`src/render/models_kept.zig` keeps the surfaces of all such models on the card:
114,000 vertexes, 3.5 MB.

* They are there as `vertex.zig` gives them with normals, whatever the shader: a
  model's shader depends on its skin. So a batch is drawn from them only if the
  card works out the light of all its stages and no stage moves the texture, but
  for the reflection that `r_mergeLayers` draws (`allowed`). Else, and in fog,
  the batch has its vertexes in `tess` as ever, as do models that
  `r_smoothModels` rounds.
* Players have many poses and are between two of them most of the time. (In a
  timed demo they seem to stand still: each of its frames is a snapshot.)
* `render-still-test` draws random models both ways and compares them, too.

### Draws that are like the one before

Smoke, tracers, sparks and the letters of a text come as draws of their own, of
two triangles each. `UrtGpu_Draw` adds such a draw's triangles to the command
before if nothing else differs (`joined`): every vertex has its colour by then, so
it doesn't matter whose it is. That is 60 of 611 draws a frame in the busy match.
For it a view state that is set again to what it is stays the same view
(`changeView`), and the viewport is only set for the card when it changes, not for
each entity.

Both together, on the Chromebox's HD 5500 at 640x360 with basic settings (means of
four runs each, in turns):

| a frame of a timed demo | before | now |
| --- | --- | --- |
| 32 players, first demo | 4.32 ms | 3.90 |
| 32 players, second demo | 4.06 ms | 3.70 |
| Turnpike, the usual demo | 2.17 ms | 2.05 |

Pictures of the same frames are the same in every pixel but the clock's, without
effects and with all of them.

### One copy of a shader without a lightmap

A shader is looked for by its name and lightmap. One that is asked for with a
lightmap but doesn't use it gets `LIGHTMAP_NONE`, and then the next surface that
asked for the same didn't find it: `tr_shader.c` made it again, for every such
surface of the map. Each copy was a batch of its own, so what lies next to each
other with the same picture was drawn one piece at a time. On `ut4_oaks_b2`, full
of such models, 1,514 batches of one frame had 178 names, and 290 of them were
the same table. (Quake3e had this right already, which is how it was found: 433
draws a frame there, 1,776 here.)

`askedLightmap` in `shader_t` keeps what it was asked for with: it is found again
for any lightmap, or, if it shows one all the same (with `r_vertexLight` one stage
can), for that one. `tr_shader.c`, the test's reference, has the same change. Two
more tests are in `shader_test.zig`: a shader is shared only if it comes out the
same with either lightmap, and a second request never makes another.

| a frame of a timed demo | draws before | draws now |
| --- | --- | --- |
| Oaks | 1,776 | 494 |
| Paris | 647 | 638 |
| Turnpike | 329 | 328 |
| Austria | 129 | 127 |

On one core, at 640x360 without effects, a frame of Oaks took 1.16 to 1.30 ms
instead of 1.54 to 1.73 (Quake3e: 1.35 to 1.40), leaving
out runs that something else on the machine disturbed.

The picture is the same but for a few pixels, 134 at most in twelve pictures of
Oaks: on a railing and at a table's edge, where pieces of one model overlap and
now follow each other in another order.

### A second thread hands the frames to the graphics card

The game ran on one processor core: with affinity to a single one a timed demo
was as fast as with sixteen. With `r_gpuThread` 1 (the default; not with one
core) `gpu.zig` only records on the main thread, and a helper
(`src/render/helper.zig`) makes the command buffers and submits them while the
next frame is prepared.

At 640x360 five timed demos draw 23 to 31% more frames a second with effects off
and 22 to 52% more with all of them; about as much with two cores, and the same
as before with one. At 3440x1440, where the graphics card is the limit, nothing
changes.

There the helper would even do harm: frames only queue up for the card, and what
the player does was seen 17 ms later instead of 13. Where the processor is the
limit the delay can be a little longer with it (at 640x360 with all effects 2.9
ms instead of 1.7). And a frame that the helper has can't go straight into the
window, as SDL gives the window's image only to the window's thread; it needs a
copy, which on a slow card costs more than the helper saves.

`Overlap` decides, in two steps. How long the card, the screen or the next
frame's time is waited for says whether the helper can be of use: not if its work
would fit into that. But it isn't enough to say that it is. The rule used to ask
for next to no waiting, and at 2000 frames a second getting the window's image
takes 60 to 90 µs with a card that has nothing to do; so on a Radeon RX 6500 XT
at 1920x1080 the helper mostly stayed off, though frames are a quarter faster
with it (and at 3840x2160 a quarter slower). So now it is tried for 24 frames, and
stays if they were 5% faster than those before. What was right is looked at
again, each time after twice as long, up to 1280 frames, for the helper to come,
and ten times as many, for it to go. The longest quarter of the frames doesn't
count: the first version, with a plain average, took the slow frames after
loading a map for the usual ones and kept the helper where it did harm.

Frames a second of a timed demo (Austria, `r_gamma 1`, no effects or
anti-aliasing), means of four runs, together with the next section:

| | before | now | Quake3e |
|---|---|---|---|
| RX 6500 XT, 1920x1080 | 1963 | 2286 | 2079 |
| the same with two processor cores | 1825 | 2210 | 1916 |
| 2560x1440 | 1836 | 1986 | 2074 |
| 3840x2160 | 1198 | 1218 | 1313 |
| Intel HD 5500, 320x180 | 710 | 781 | 775 |
| 1280x720 | 342 | 346 | 369 |
| 1920x1080 | 190 | 191 | 195 |

Runs of the same on the Intel differ by up to 4%. Two longer demos there, with the
slowest frames too (two or three runs each):

| | before | now | slowest 1% | longest frame |
|---|---|---|---|---|
| Oaks, 1920x1080 | 134 | 141 | 77, now 82 | 36 ms, now 16 |
| Turnpike, 1920x1080 | 167 | 180 | 88, now 107 | 35 ms, now 15 |
| Oaks, 640x360 | 285 | 312 | 158, now 169 | 9 ms, now 8 |
| Turnpike, 640x360 | 412 | 449 | 180, now 213 | 12 ms, now 10 |

`r_rhiStats 1` says at the end how many frames the helper had. In a game it seldom
has any on a fast computer: there the frames wait for `com_maxfps`, which Urban
Terror keeps between 30 and 125.

(A trap for such comparisons: with a new profile `Glue_GPU_FinishInit` sets
`r_picmip 1` and a cheaper texture filter, unless `r_lastValidRenderer` is
already "SDL GPU (vulkan)".)

* A frame is a list of jobs. Each has what was recorded since the one before (a
  `Parcel`: vertexes, indexes, commands, views) and says what is done with it:
  draw it, or draw it and then blur, darken, sharpen and so on. There are two
  frames, one recorded and one played, each with its own upload memory.
* SDL lets only the thread that made the window get its picture, and a command
  buffer stays on the thread that acquired it. So the main thread presents, as
  soon as the helper is done: while it waits for `com_maxfps` (`wait`), when it
  looks for keys, and at each entity (`presentIfDone`); at the latest at the end
  of the next frame. Presented only there, each frame would come one later.
* What records has its own copy of what it needs to know of the targets
  (`rec_dims`, `rec_small`). Before it touches anything else that jobs use, it
  has to call `catchUp` (all jobs are done) or `settle` (all that was recorded
  is drawn too). That is slow, so nothing should need it in each frame: at first
  the sun shafts did as long as the sun hadn't been seen, which took all of the
  gain on two maps out of three. Videos in the menus
  do need it.
* The helper mustn't print or read settings: `complain` keeps what it has to say
  for the main thread.

### Weapons in one draw instead of three

Most of the game's weapons, and shiny parts of its players, have three stages: the
texture with the light on the model, a reflection added to it, and the texture
again over both by its alpha, which says how dull it is. Drawn by the graphics
card that is `lerp(saturate(c + e), c, c.a)` (`layered` in `q3.slang`).
`layers.zig` recognises them, and `drawLayers` in `shade.zig` draws them once; the
shader itself keeps its stages, so in any case that isn't quite this one (fog in
the colours, an alpha test, `r_lightmap`, something else on the way) all three are
drawn as before. `r_mergeLayers 0` always does.

* On Austria that is 14340 fewer draws in 1841 frames. An Intel HD 5500 gains 3%
  at 1280x720, a Radeon RX 6500 XT 6% with one processor core and 2% at 3840x2160.
  With all effects and 8 samples a pixel at 3440x1440 an RX 6700 XT gains 1% there
  and 2.6% on Turnpike.
* Where the light is worked out by the graphics card, so are the reflection's
  coordinates (`reflection`): the vertex has no room for them next to the normal.
  They need the eye and how far the texture is moved, which are in the light
  (`gpuModelLight_t`).
* The picture is the same but for rounding: at 3440x1440 some dozens to a thousand
  pixels differ, by 1. Sharpening and the smoothing of edges make more of it at a
  few: with all effects 3 to 16 pixels differ by more than 8.
* What the card did in the way of leaves and fences through `fsMain` got a small
  shader of its own for a trial. It gained nothing on the Intel (0.6%, less than
  runs differ), so it isn't there.

### What eight samples a pixel cost

At 3440x1440 with `r_ext_multisample 8` and effects off Quake3e drew 15 to 25%
more frames a second, though fewer with 0, 2 or 4. Two causes:

* Each frame loaded all samples of the one before, colours and depths, then drew
  a triangle over them to clear the depths. `pass_start.zig` now says what a pass
  clears instead: the picture once it has been shown, and what its first command
  would clear all of. So what a frame doesn't draw is black, no longer what was
  there. Not storing the samples at the end of a frame gained nothing.
* A shader that could `discard` a pixel has the card settle the depth after it.
  `fsSolid` (`q3_solid.frag`) can't, and draws what has no alpha test and isn't
  behind a mirror's plane. Only with several samples: with one it gained nothing,
  and changing shaders took 3% more of the processor.

Turnpike, frames a second on a Radeon RX 6700 XT with AMDVLK:

| samples | before | now | Quake3e |
|---|---|---|---|
| 8 | 984 | 1105 | 1155 |
| 4 | 1337 | 1472 | 1270 |
| 2 | 1496 | 1585 | 1259 |

With eight bits a colour instead of ten it would be level with 8 too (1190), but
smooth shades would show steps again. With RADV it is ahead as it is: 1258
against 1086.

Other demos with 8 samples: Paris 773 before, 829 now, Quake3e 652; Austria 1129
before, 1315 now, Quake3e 1583. The rest of Austria is the next section.

### What the effects cost

With eight samples a pixel, whatever is drawn over the whole picture is done for
all of them, unless something can do without:

* Edge smoothing, sharpening, bloom and sun shafts change the finished picture.
  They work on the average of the samples alone (`scene`), and `scene_ahead`
  says that the samples don't have it. The next pass that goes on in the samples
  starts with a copy of it (`spread.slang`). It reads `scene`, so it is averaged
  into `smoothed` and the two change places: a picture can't be read and drawn
  into in one pass. That mistake showed in no screenshot, only with
  `VK_LAYER_KHRONOS_validation`.
* The samples aren't averaged if the picture is drawn into again before anything
  reads it (`scene_behind`, `average`).
* Text and icons after such an effect are drawn on the average itself
  (`onAverage`, `flatPipeline`), so the samples needn't get the picture back and
  be averaged once more. Only if all that comes is flat: 2D pictures ask for a
  depth test, but pass any. An Intel HD 5500 at 1920x1080 with bloom and 4
  samples: 24.7 ms a frame before, 22.3 after; edges of letters differ a little.
* The glow of `r_bloom` is kept in 32 bits a pixel (`R11G11B10_UFLOAT`) where the
  card can, not 64: 3% of a frame with bloom alone on that Intel, and no pixel
  differs by more than 1.
* The glow is read once for each pixel of the scene (`onScene` in
  `bloom_up.slang`), not at four places: its largest copy is blurred already.
  11.7 ms a frame before, 10.8 after, with bloom alone on that Intel; without
  this last step at all it would be 9.9. Pixels differ by up to 3, or 7 with
  `r_bloom 4`. The first step's thirteen places cost another 1 ms, but they keep
  small lights from flickering.
* The depths for ambient occlusion and those for soft smoke come from one pass
  with two targets, and what has nothing cut out has a shader that reads no
  texture.
* A player's shadow is drawn from the vertexes that were sent for the view
  (`ShadowOf`; `UrtGpu_Draw` notes each batch of one entity, `rhiDraw_t.entity`),
  if all of the model is there: the triangles of its batches, before
  `smooth.zig` makes more, are as many as a level of detail has. The player's own
  body and players out of view are still sent, but not smoothed. Sending them was
  half of what shadows cost on a Radeon RX 6500 XT. The light's picture of a player
  has 512, 256 or 128 pixels across, a pixel for each on the screen or more.
* What each of the user's settings costs on that card (Ryzen 5 3600, RADV,
  1920x1080, 8 samples, frames of 3.4 ms), as ms less without it:

  | | Turnpike | Oaks |
  |---|---|---|
  | shadows of players, before the above | 0.35 | 0.61 |
  | shadows of players, now | 0.19 | 0.26 |
  | occlusion | 0.51 | 0.53 |
  | 8 samples | 0.49 | 0.37 |
  | close-up texture detail, before `grain.zig` (measured again later: 0.24, 0.14) | 0.31 | 0.26 |
  | bloom | 0.28 | 0.27 |
  | reflections | 0.29 | 0 |
  | FXAA | 0.20 | 0.19 |
  | sun shafts | 0.11 | 0 |
  | sharpening | 0.09 | 0.09 |

  Soft smoke, sway, finer curves and filtering cost nothing that shows.
* The shadows of players are put on the box around them only (`shaded.zig`), and
  the mask looks at the surface only where a player is in the way of the light.
* `Gather` reads four pixels at once, from the corner where they meet: in x, y,
  z, w the left and the right below, the right and the left above. Slang says
  that it takes more than SPIR-V 1.0 has, but what it writes doesn't.

Milliseconds a frame with nearly all effects on, 3440x1440, 8 samples, on a
Radeon RX 6700 XT:

| | Turnpike | Paris | Austria | Beijing | Oaks |
|---|---|---|---|---|---|
| before | 4.82 | 4.59 | 3.93 | 4.35 | 4.58 |
| now | 3.84 | 3.58 | 3.10 | 3.41 | 3.59 |

On Turnpike 0.30 of that is from fewer texture reads and less arithmetic for the
grain, 0.25 from the depths, 0.22 from the effects on the average and 0.19 from
not averaging. The picture is the same but for a few pixels at its right and
bottom edge; with bloom or shafts and without edge smoothing also at the edges of
small text.

Then once more, of what was left on Turnpike (each effect off saved, at 3.84:
occlusion about 0.7, bloom 0.4, reflections 0.35, shadows 0.3, FXAA 0.25, shafts
0.1; all of them 2.6):

* Occlusion looks around in smaller copies of the depths where that is 32 or
  more of its pixels away (the levels of `occlusion.half`), each with every other
  pixel of the last. That is not less work, but memory that is close together:
  about 0.15. Doing less arithmetic there saved nothing. With SPIR-V it reads
  them with `Load`, 0.04 faster than `SampleLevel`; Slang's HLSL for that doesn't
  compile. Walls' feet flicker as much as before while the camera turns (Austria
  and Mykonos, `r_ssao` 1.5).
* Bloom on the way up reads four places instead of nine for the same sum: 0.05.
* What reflections see is made half as large with one read: 0.05.

Not worth it: bloom in R11G11B10F (0.03, and its glow is up to 6 steps of 255
off), a shader for how shiny surfaces without holes are (nothing). The HUD at one
sample a pixel isn't measured; without it a frame takes at most 0.1 less.

| | Turnpike | Paris | Austria | Beijing | Oaks |
|---|---|---|---|---|---|
| before | 3.84 | 3.59 | 3.11 | 3.41 | 3.58 |
| now | 3.60 | 3.43 | 2.99 | 3.23 | 3.41 |

0.3 to 3% of the pixels change by more than 1 of 255, less than 0.4% by more than
3. A few hundred single ones change by more than 12, where FXAA then decides
otherwise about an edge.

At 1920x1080 on the RX 6500 XT below it hardly helps: Turnpike 3.45 to 3.40, Oaks 3.42 to 3.43.

On a Radeon RX 6500 XT with a Ryzen 5 3600 and RADV, 1920x1080, the same
settings: Turnpike 4.63 to 3.65, Oaks 4.54 to 3.52. With everything off none of
this is used. Oaks seemed to take 1 to 2.6% longer there, but measured again, 4 to
6 runs of each in turn, it doesn't: 1.453 ms before and 1.432 now on a single core
at 640x360, 1.171 and 1.143 on all of them at 1920x1080. The same code moved by 1
to 4 KB in memory gives 1.430 to 1.449 and 1.133 to 1.174, so a difference of 1 to
3% between two builds says nothing on its own.

### One bit of the depth buffer

SDL (3.4.22) makes every texture with `VK_IMAGE_USAGE_TRANSFER_SRC_BIT`. On a
depth buffer with several samples that costs a lot on AMD's cards, with AMDVLK and
with RADV; on the colour buffer the bit does no harm, and taking it off there makes
it slower. SDL has no switch, but loads Vulkan from a library of our choice:
`src/platform/vulkan_helper.zig`, installed next to the client, passes everything
on and takes off that bit.

The bit has a use: SDL moves textures out of blocks of memory that have holes
(`VULKAN_INTERNAL_DefragmentMemory`), which happens when one map is loaded after
another. A depth buffer without the bit can't be copied then, so the helper clears
the new one instead: at worst a glimpse through walls in that one frame. One demo
under the validation layer doesn't show this; a row of maps does. If a later SDL
asks for functions the helper doesn't know, it leaves the bit alone.

Without the helper, or when no device can be made through it, the game starts as
before. SDL loads Vulkan once more than it unloads it, hence `unloadAll`.

Frames a second at 3440x1440, effects off, AMDVLK, the middle of three runs:

| map, samples | before | now | Quake3e |
|---|---|---|---|
| Austria 8 | 1285 | 1594 | 1563 |
| Austria 4 | 1896 | 2003 | 1967 |
| Austria 2 | 2141 | 2171 | 2116 |
| Austria 0 | 2376 | 2336 | 2529 |
| Turnpike 8 | 1052 | 1287 | 1155 |
| Turnpike 4 | 1430 | 1466 | 1184 |
| Paris 8 | 772 | 829 | 598 |
| Paris 4 | 865 | 881 | 560 |

Without samples nothing changes; the runs differ by a few percent. With RADV
Austria at 8 went from 1579 to 1936 (Quake3e 1969), with most effects on and
AMDVLK from 241 to 257. On an RTX 3060 the helper made no difference (1280x720
and 1920x1080, Turnpike at 8).

Tried for the rest without anti-aliasing: gamma as arithmetic instead of three
reads of a table in the last pass. It gained nothing measurable; a last pass that
does nothing at all would gain about 4% on Austria.

### No copy where the card has the processor's memory

What a frame draws is written into memory of the processor's, and SDL has the card
copy it into its own before it draws. An Intel HD 5500 has none of its own. The
copy was why the engine took 0.5 to 0.8 ms longer a frame there than Quake3e, which
draws from where it wrote: about 1.35 MB of vertexes and 0.27 MB of indexes a frame.
Copying them three times instead of once took 1.2 ms more; four more copies of 16
bytes took nothing, so it is the bytes. A smaller vertex shader gained nothing.

SDL has no way to draw from a transfer buffer, but the helper has. Between two calls
of `urt_vulkan_straight` around the frame's upload in `gpu.zig` it notes the copy
instead of passing it on, and binds the one buffer for the other when it is drawn
from. For that, buffers that are only for copies are also made for drawing. Only on
cards that Vulkan calls integrated, or on the processor; others keep the copy,
which is faster for them than reading over the bus for each pass. The upload may
then only be used in the command buffer it is in. At the end `r_rhiStats 1` says how
many copies were left out, and how often something was drawn from elsewhere
("astray"), which must be 0.

Milliseconds a frame on the HD 5500, plain settings, the middle or mean of 2 to 4
runs (leaving out a round in which the computer was busy):

| demo, size | before | now | Quake3e |
|---|---|---|---|
| Turnpike 640x360 | 3.03 | 2.34 | 2.62 |
| Turnpike 1280x720 | 4.38 | 3.76 | 3.82 |
| Turnpike 1920x1080 | 6.26 | 5.75 | 5.65 |
| Oaks 640x360 | 4.61 | 3.42 | 4.20 |
| Oaks 1280x720 | 6.17 | 5.13 | 5.34 |
| Oaks 1920x1080 | 8.46 | 7.45 | 7.64 |

With most effects on the effects are what takes the time, and it gains 1 to 2% there.
On a Radeon RX 6500 XT, which has memory of its own, no copy is left out and
nothing changed.

Should a later SDL ask for functions that bind buffers in ways the helper doesn't
know (`vkCmdBindVertexBuffers2` and the like), it makes the copies again.

To look at it under the validation layer on a card with memory of its own, set
`shared` to true in `vkCreateDevice`.

### Not too many uploads at a time

SDL (3.4.22, Vulkan) clears away what the card is done with only when a frame is
shown or when it is waited for. Until then each upload, one for every size of a
texture, and each new texture keeps a fence, and each upload its memory. With
NVIDIA's driver a fence holds a file open. While a map loaded, up to 1939 files
were open, and with the usual limit of 1024 (`ulimit -n`) `vkCreateFence` failed
after some 1200 textures; then the driver itself crashed, called by SDL, so there
is nothing to catch. AMD's drivers don't need files for this.

Now `submitUpload` in `gpu.zig` waits for the card after 64 of them or 32 MB
(`pile.zig`). At most 145 files were open on the RTX 3060, in six maps in a row,
and the game also ran with a limit of 256. Maps load as fast as before (Turnpike,
Austria and Paris on a Radeon RX 6700 XT), and the most memory the game takes is
45 to 67 MB less.

### Textures in blocks

The card fetches a texture's pixels from its memory, and a slow one waits for
that: a map whose textures had been redrawn at 4 to 64 times the pixels took
10% longer a frame on an HD 5500, nearly all of it for their size and next to
nothing for 38,000 more triangles. With `r_compressTextures` 1 (the default)
textures are kept as BC1, or BC3 with an alpha channel: an eighth or a quarter
of the bytes (`src/render/blocks.zig`).
* `image.zig` sends the same pixels as before; `rhi.zig` says which images may
  be in blocks, and `UrtGpu_ImageLevel` makes them. Not the renderer's own
  images, reliefs (numbers, not colours), what has no mip levels (menus,
  lightmaps, cinematics) or isn't repeated (skies: the blocks show in smooth
  colours, as a first colour has only 5, 6 and 5 bits).
* Only sides of 64, 128, 256 and so on, with levels down to 4 pixels: Direct3D
  12 wants whole blocks, and SDL passes the size of a level on as it is.
* In BC1 the first colour has to be the larger number, or the fourth step is a
  hole. Blocks of one colour have only first steps.
* The blocks are made while the map loads, by all processors for levels of
  256x256 and more. `developer 1` prints how many, their size and the time.
* On an i7-5500U with HD 5500 (1920x1080, Turnpike's demo): the map with large
  textures 6.06 to 5.60 ms, with all effects 23.6 to 21.5; stock Turnpike 5.57
  to 5.34 and 21.4 to 20.9. Their memory 453 to 63 MB, and 216 to 33. Making
  the blocks takes 2.4 and 1.1 s there, most of which sending less saves again:
  loading takes 0.8 s longer, and as long as before. On an RX 6700 XT at
  3840x2160 with all effects 1.86 to 1.73 ms, and no difference to speak of.
* `zig build render-blocks-test` reads the blocks back as a card does.

### Textures in their own size, and grain up close

Quake 3 resized every picture to powers of two, down by default
(`r_roundImagesDown`), so a 473x473 wall had 256x256 left. With
`r_exactTextures` (1) `image.zig` sends each as it is. The smaller copies of odd
sizes are made with Guthe and Heckbert's box (`Taps`), in which each pixel
counts the same. Santorini, where nearly all textures are odd, takes 7% more
texels, and loads as fast. The C reference doesn't have this: `image_test.zig`
compares with it at 0.

`r_textureDetail` multiplies the map's own textures (`setDetail` in
`shade.zig`: opaque, or drawn onto a lightmap; not moving, cut out or without
smaller copies) with noise from the place in the map (`grainOf` in
`q3.slang`). It has four sizes, from 1.6 units down; each counts only where a
texel is larger than it, and it is larger than a pixel.

Pictures (posters, signs, doors, the sides of boxes) go without: noise on a face
or on letters looks like a fault. `pictures.zig` finds them once a map is loaded,
by how its surfaces use a texture: at least half of them show all of it, and at
most two in five repeat it. The faces of a box (`_front`, `_side`, `_top` and so
on in their names) are also counted together, so that none stands out. That is
up to 4% of a map's area, but 17% on Swim, for its trees. A poster that is blended over a wall shows the wall's
grain through it, so a flat piece of wall that such pictures (`polygonOffset`)
cover by a twentieth or more goes without too, with a copy of its shader
(`R_ShaderWithoutGrain`). On Orbital's poster `r_textureDetail 2` and 0 then give
the same picture.

Its random numbers come from a table (`grain.zig`), 256 x 256, the third
direction moved along in it (as in Inigo Quilez' noise). Green has the next
layer's, so two `Gather`s get the eight corners. On the RX 6500 XT below, with
`r_textureDetail 2`, ms that it costs:

| | Oaks | Turnpike |
|---|---|---|
| worked out for each pixel (before) | 0.14 | 0.24 |
| from the table | 0.08 | 0.12 |

Tried there without a gain: a shader for only this, one `Gather` of whole
numbers that hold both, and leaving out sizes that hardly show. (Walls that are all
white are faster than without grain by 0.1 to 0.2, probably as the card packs
them better; so a broken picture can't be timed.)

### Walls with depth

`r_relief` (`src/render/relief.zig`, `fsRelief` in `q3.slang`) needs two things
from a map, and leaves alone what lacks either:

* `name_relief.png` beside a texture: red and green are the normal (to the
  right and up in the picture, 128 is flat), blue how high each place is (255
  is the surface itself, 0 two units deep), alpha how much light gets into it. A flat
  one, (128, 128, 255, 255), changes nothing;
* where the light of each place of the lightmaps comes from. `q3map2 -light
  -deluxe` writes that as a second lightmap after each one, in the map's own
  axes, and says so only in the world's `_q3map2_cmdline`. `directed` reads
  that, and surfaces must have only even numbers. Such maps are loaded in pairs
  whether `r_relief` is on or not; before, half of their lightmaps' memory was
  spent on pictures that nothing drew.

The shader finds the texture's axes from how its coordinates change between
pixels, so that no vertices grow. Up to 300 units away it looks for the place
that the eye sees in three steps (parallax), then less, and none from 600 on. A
dynamic light (`fsReliefLight`) uses the same picture without directions.
Neither is drawn in portals and mirrors.

### Dynamic lights on walls in several leaves

A wall in several leaves of the map only got the dynamic lights of the leaf that
was looked at first (`addSurface` in `src/render/world.zig`, and the C). What
was left in `dlightBits` from the frame before mostly hid that. Fixed here and
in the C reference (`tr_world.c`): the lights of all its leaves count, and are
cleared at each frame's first view; not at each view, as a mirror's view is
drawn after the front end has done the main one.

### Pipelines are made while the map loads

A GPU pipeline takes some milliseconds to make, and each way to draw (blending,
culling, depth test, ...) and each effect needs its own. They were made when
first used: with all effects on, the first frame of a map took 260 to 350 ms,
and single later frames 16 to 20 ms. `R_PrepareDraws` (`src/render/prepare.zig`)
goes through the map's shaders and the effects that are on at the end of
loading (`RE_EndRegistration`), and makes them there.

* It is a forecast: what it misses is still made when used, and a few are made
  that a map never needs.
* Hats, beards and the like that players wear (`models/players/funstuff`) are
  loaded when someone joins who wears them. `outfits` makes the eight ways almost
  all of them are drawn on every map. Without it a ninja's mask stopped a demo
  on Metropolis for 8 to 10 ms.
* The rules it shares with the drawing are in `src/render/states.zig` (shaders
  and views) and in `stateOf` (`rhi.zig`) and `drawKey` (`gpu.zig`); change
  them there, not in one of the two.
* The effects' textures are as large as the targets of the 3D view
  (`r_supersample`), so `UrtGpu_PrepareEffects` swaps those in; the sharpener
  works at the window's size.
* It comes after `UrtGpu_KeepAlpha`, which throws the pipelines away, and after
  `R_FindSun`. `UrtGpu_PrepareEffects` can do so too, so it is called first. An
  effect turned on during play is made when first used.

### A log of the frame rate

`cl_fpsLog 1` (`src/client/fpslog.zig`) adds a line to `fps.csv` for each map
played. With `com_maxfps` all maps run at the same rate, so two more times are
kept. `work_ms` is the main thread's, from when Com_Frame has waited for the
limit to the end of the client's frame. `card_ms` is the card's (`Card` in
`src/render/gpu.zig`): from the first command buffer of a frame to the fence of
its last, which is looked for every 0.1 ms while the main thread waits for the
limit. If the frame isn't done by then, or the one before still wasn't when it
was handed over, it isn't known; a line has it if it is of half of the frames.

A card with little to do lowers its clock: the Turnpike demo at 3440x1440 with 8
samples and `r_supersample 1.5` took 3.9 ms a frame flat out (`timedemo`), but
6.9 ms at 100 frames a second. So `card_ms` compares maps, and isn't the rate
that could be had without a limit; `timedemo` tells that.

A line ends with the cgame, so `vid_restart` begins a new one, as the settings
may have changed. Nothing is written while the map is played. With the log on,
timedemo's result was the same within 1%, and so were the slowest frames.

### From the mouse to the picture

Measured with a made-up mouse (1000 movements a second) followed to the fence of the
frame that has it, Radeon RX 6700 XT, 3440x1440, 8 samples and effects, 100 frames a
second, 12 bots on Turnpike (2027-01-01):

| | ms |
|---|---|
| until the next frame begins | 5.0 |
| the processor, to the last submission | 1.1 |
| the card | 6.4 |

Each frame has the newest movement: the mouse is read until the frame begins, and none
waits for the one before. What is left is the card, which is at 450 MHz on average of
its 2700. `r_fasterResponse` (`src/platform/card_clock.zig`, off by default) holds
amdgpu's `profile_standard`, 1800 MHz: the card takes 3.1 ms, at 70 W instead of 40. The
highest, `profile_peak`, takes 2.3 ms at 138 W, and isn't offered. The driver lets
go when the file is closed, which was tried with `kill -9`.

### Graphs of the frames and the connection

`cl_graph` (`src/client/graph.zig`) draws them over the game's view; the
arithmetic has its tests there (`zig build hints-test`).

* A frame's four parts are all of the main thread's time and add up to it. What
  the second thread does (`last_work` in `src/render/gpu.zig`) isn't one of them,
  since it overlaps. `UrtGpu_Waited` is a clock that runs while the main thread
  waits for the helper, the card or the screen; what of it falls into the waiting
  for `com_maxfps` is the card's, not the limit's.
* "Picture" is `RenderScene` and `EndFrame` without that waiting, "game" the rest.
  A screenshot is a spike in "picture".
* A lost update is a gap in the snapshots' numbers. How late one is is when it
  came less the server's time in it, compared to the quickest shown. A slow
  frame keeps packets from being read, which isn't the connection's doing: so it
  counts from when the socket was last found empty (`net_when_empty`).
* The speed (`cl_graphSpeed`) is that of each snapshot's player state, not what the
  game predicts. `cg_speedo` takes the length of the velocity's x and y too (from
  the disassembled cgame), and 0.0914077 and 0.0568182 for its kph and mph.
  It is drawn above that meter, whose place isn't in any file: a box at 560, 428 of 70
  by 20, the text ending 79 left of its right side and written on its lower one, 11
  lower if `cg_accelero` is at most 1 and 14 more if `cg_hudWeaponInfo` is 0.
* While someone else is watched their state has their times in it, so there is no
  ping then.

### What a slow graphics card has to do for each pixel

Measured at 7680x4320 with all effects and anti-aliasing off, where the graphics
card is the limit even on a Radeon RX 6700 XT, as a stand-in for a slow one (none
was at hand). Milliseconds a frame in timed demos, with AMD's own Vulkan driver:

| | Turnpike | Austria | Paris | Beijing | Oaks |
|---|---|---|---|---|---|
| before | 2.32 | 2.06 | 2.65 | 2.35 | 2.80 |
| `fsPlain` | 2.12 | 1.85 | 2.35 | 2.14 | 2.57 |
| and straight into the window | 1.38 | 1.25 | 1.84 | 1.41 | 2.01 |
| Quake3e, `r_fbo 0` | 1.26 | 1.23 | 1.69 | 1.36 | 1.63 |

(The last two with `r_gamma 1`; before took 0.03 to 0.10 less with it.) Where
the processor is the limit, one core at 640x360, nothing changed on Turnpike,
and Beijing took 0 to 2% longer.

* `fsPlain` (`q3.slang`) is for what only multiplies its textures, which most of
  a map does; `fsMain` finds out for each pixel that there is no grain, light or
  alpha test. 8 to 12% less time on five demos. `drawKey` chooses it. One
  texture alone is drawn with a white second one: a shader for each made for
  more changes between them.
* Straight into the window (`goesStraight` in `gpu.zig`): the scene is only
  needed if something is done to the picture. Without anti-aliasing, effects,
  `r_supersample`, `r_contrast`, `r_saturation` **and with `r_gamma 1`**, the
  frame is drawn into the swapchain's image. The game's `default.cfg` sets
  `r_gamma` to 1.2, so by default this doesn't happen.
* Each frame decides for itself. The scene gets the window's format when a map
  is loaded (`UrtGpu_PrepareEffects`), so that both take the same pipelines; if
  the settings didn't allow it then, it starts with the next map. The other way
  round, with `r_gamma` raised during play, the scene has eight bits a colour
  until the next map: up to 8 of 255 off in single pixels with 1.6.
* Only the window's thread may ask for its image, so frames that the second
  thread hands over go by the scene. That one is off when the graphics card is
  the limit.
* Screenshots and videos often read the frame before the one being recorded,
  which the scene then doesn't have. So what the last frame was drawn from is
  kept (`straight.frame`) and drawn again if it's asked for, and the next three
  frames go by the scene.
* Colours differ from the way by the scene by up to 3 of 255, as that has ten
  bits a colour. `r_rhiStats 1` says how many frames went straight.
* The copy from the scene costs 0.5 to 0.7 ms of these. A cheaper dither or
  `pow` instead of the ramps save at most 0.12 of that, so they were left. Not
  drawing depth and stencil out to memory gained nothing here.
* `r_fastGamma 1` ("Fast Brightness", off by default) puts `r_gamma` into each
  surface as it's drawn (`fsPlainGamma`, `fsGamma`), so that frames can go
  straight with more than 1 too. At 1.2: 1.59 on Turnpike, 1.36 on Austria, 1.94
  on Paris, 1.62 on Beijing, 2.20 on Oaks, 14 to 26% less than without. On one
  core at 640x360 it takes 1.5 to 3% longer, and a map 0.07 to 0.09 s longer to
  load, for the larger shaders.
* What is in the scene is then to the power of 1 / `r_gamma` already, so what
  goes on it has to be such that the result is too. That is exact for what is
  opaque, multiplies (lightmaps, dynamic lights) or darkens (marks). By alpha
  it's exact for black, and for white on black; what is added is taken to be on
  something dark (0.15). At 1.2, 28 frames each of Turnpike and Oaks differ
  by 0.8 to 1.7 of 255 on average, and by more than 12 in 0.02 to 1.25% of the
  pixels (some of them the game's clock); at 1.75 Turnpike by 1.2 to 4.8, and in
  0.5 to 7.1%.
* It is the way that the whole frame is drawn, chosen between frames
  (`chooseGamma`), and only if nothing else keeps them from going straight. Each
  pipeline says if it is in it (`Key.gamma`), and so whether the scene is still to
  go through the ramps (`scene_level`) for a frame that goes by the scene, a
  screenshot or a video. Ramps that do more than `r_gamma` (overbright bits), or
  darken, leave it off (`surface_gamma.zig`).
* The preset "Low" (`r_preset 1`, `src/qcommon/preset.zig`) sets what
  `system_menu.zig` has a `low` for, and is what frames need to go straight. It is
  checked between frames and before the window is made; that `r_ownGraphics` isn't
  empty means it's in effect, so the preset is applied once and what the player
  changes afterwards stays.
* What is in it was measured. At 7680x4320 on the RX 6700 XT, close-up detail
  took Turnpike from 1.6 to 6.4 ms and Oaks from 2.3 to 6.4. On one core at
  640x360 rounder models cost 12 to 15% on Turnpike. Simple dynamic lights
  gained up to 3% on the card and nothing certain there, so they aren't in it.
* `r_supersample` below 1 isn't either: the frame then has to go by the scene. On a
  Radeon RX 6500 XT (Ryzen 5 3600) at 3840x2160, in ms:

  | | Turnpike | Oaks |
  |---|---|---|
  | low | 1.21, 1.24 | 1.86, 1.86 |
  | without `r_fastGamma` | 1.65, 1.65 | 1.99, 2.00 |
  | 16x anisotropic | 1.24, 1.26 | 1.94, 1.94 |
  | `r_supersample 0.67` | 1.59, 1.59 | 1.94, 1.94 |
  | `r_supersample 0.5` | 1.41, 1.44 | 1.75, 1.75 |

  At 3440x1440 the processor is the limit there: 1.00 and 1.49 with the preset,
  10.85 and 10.20 with 8 samples and most effects.
* `image.zig` still has an older way, for cards without gamma ramps: `r_gamma`
  in the textures themselves (`lightScale`). Not measured.

### Occlusion and player shadows on a slow card

On an Intel HD Graphics 5500 (i7-5500U, Mesa, 1920x1080, one sample, everything
else off, 50 s of rest before each run), ms a frame:

| | Turnpike before | now | Oaks before | now |
|---|---|---|---|---|
| neither | 5.7 | 5.7 | 7.5 | 7.5 |
| player shadows | 16.0 | 11.1 | 18.8 | 14.0 |
| occlusion | 22.5 | 17.2 | 24.3 | 19.3 |
| both | 29.9 | 21.8 | 32.2 | 24.5 |

`INTEL_MEASURE` (Mesa) says how long each pass takes there. On Turnpike, in ms:
the shadow pictures 4.1 before and 0.8 now, looking around for the occlusion 6.0
and 4.2, its four blurs 4.6 and 3.9, drawing the depths again 3.1 and nothing.

* Clearing two shadow pictures of 2048x2048 took longer than drawing the players
  in them. Now only the tiles in use are cleared, with a triangle (`Over.clear`).
* With one sample and Vulkan the scene's depth buffer is read as it is
  (`depth_read`, `Occlude.direct`). For what needs the map alone, smoke and
  shadows, `mapDepths` copies it and draws what isn't the map into the copy, as
  far away as can be; for shadows alone only the part of the screen that they are
  on. With more samples, with reflections in view, and with Metal and Direct3D
  the depths are drawn again as before.
* The occlusion's picture holds the light and the depth it is at in one texel
  (`pack`), so the blur reads one picture instead of two.
* `occlusion_make.slang` is as fast as it has few instructions: the loop is
  unrolled, counts in pixels, turns by a constant instead of `sin` and `cos`, and
  has no branches. The weapon is as far away as the sky in the smaller depths, so
  nothing has to be told apart there.
* Every level of the smaller depths is now half of the last exactly
  (`Occlusion.padded`). Before, with sizes that don't divide, what was looked at
  drifted towards the right and bottom edge, and the occlusion was too weak in the
  last rows (at 1280x720 by up to 5% where it matters, next to the same view in a
  taller window).
* The shadows and soft smoke are the same to the pixel. Of the occlusion, up to
  0.07% of the pixels differ by more than 2 of 255 (3440x1440, 8 samples), most at
  the right edge, others among leaves. It flickers as much as before.
* On a Radeon RX 6700 XT at 3440x1440 both effects alone take 1.29 ms instead of
  1.53, and nearly all effects with 8 samples 3.12 instead of 3.21.

## Network timing

* `cl_timeSync 1` (client, default 0 = legacy): optional jitter smoother for
  the client clock. The client renders inside the newest snapshot with a
  safety margin taken from measured arrival jitter, instead of the legacy
  +1/-2 ms sawtooth. Extra delay is capped at 40 ms over what a clean link
  would use, and it catches up quickly after lag spikes. It does not narrow
  the gap between low- and high-ping players (hit registration is in the
  closed game QVM); it reduces stutter/extrapolation on jittery links.
  Measured in a release build on a local server (sv_fps 20, 8 ms client
  frames): clean link 27.0 vs 27.2 ms mean render margin, no extrapolation
  in either mode; 60 ms +/-30 ms jitter: frames past the newest snapshot
  2.8% -> 0.2%, worst case -13 ms -> -1 ms, for ~9 ms extra delay (30.9 ->
  39.6 ms margin). With 5% snapshot loss both modes extrapolate on lost
  snapshots; the new mode less often. In simulation it adds delay on clean
  links only where legacy itself extrapolates (e.g. 16 ms frames with
  sv_fps 40). Client-only, no protocol change; tested against the stock 4.3
  server binary, not yet on internet servers.
* `cl_netstats 1` / `sv_netstats 1`: one timing line every 5 s (snapshot
  arrival jitter, render margin, extrapolation, clock corrections, server
  tick regularity).
* Simulation (cheat-protected, e.g. under `devmap`): `sv_packetdelay` /
  `cl_packetdelay` now have microsecond timing, `sv_packetjitter` /
  `cl_packetjitter` add order-preserving jitter, and a dedicated server wakes
  up for delayed packets instead of releasing them up to a tick late.
  `com_dropsim` simulates loss.

## A server with 32 players

Measured on a Chromebox (i7-5500U), one server on a core, 32 bots that were
sent everything players are (bots normally aren't sent anything), a frame
every 50 ms. Milliseconds a frame, before and after:

| | Turnpike FFA | Abbey CTF |
|---|---|---|
| all | 19.1 -> 16.4 | 23.2 -> 18.9 |
| the server's settings for the game | 1.4 -> 0.1 | 4.4 -> 0.2 |
| who is behind a wall (`sv_antiWallhack`) | 2.9 -> 1.8 | 0.3 -> 0.2 (varies) |
| what else each player can see | 1.7 -> 1.2 | 0.8 -> 0.6 |
| writing and sending it | 3.2 -> 3.2 | 2.3 -> 2.3 |
| the bots' thinking (players don't need it) | 5.4 -> 5.3 | 9.9 -> 10.0 |

What changed:

* The game asks for the server's settings (`G_GET_SERVERINFO`) several times
  a frame, and each time they were put together anew. `Cvar_InfoString`
  keeps the last one until one of its cvars changes.
* Who is heard is sent, seen or not, so `hide.why` listens before it looks;
  looking is what takes time. With `sv_antiWallhackLog` or
  `sv_antiWallhackView` it still looks first, as those tell why. Someone who
  was both heard and seen doesn't get the half second of "just seen" once the
  sound is over, unless seen again.
* The entities that may be sent are gathered once a frame instead of for each
  player (`Linked` in `snapshot.zig`).

On a Ryzen 7 5700X `sv_antiWallhack` takes 0.2 to 0.45 ms of each 50 ms, 0.4 to
0.9% of a core, on Turnpike, Casa and, at 0.1 to 0.3 ms, Abbey; 1.3% in the worst
ten seconds (2027-01-01: 32 bots as above, as if each had a ping of 60 or 150, two
runs of 60 s each). The first version took up to about 7%.

Tried and left out: a list of numbers for `SV_AreaEntities` instead of the
entities' own links (0.25 ms at best). Copies of their boxes would be quicker
to search but wrong: the game changes some without linking them again.

### The players' moves, and the ban list

What bots don't show is the players' own moves. Measured with 32 stand-ins
made inside the server: clients like any other to the game, that run, turn,
jump and shoot with 125 moves a second each. Same computer, free for all,
milliseconds a frame:

| | Turnpike | Abbey |
|---|---|---|
| all | 23.3 -> 12.9 | 23.6 -> 12.0 |
| the 224 moves | 18.3 -> 7.9 | 19.0 -> 7.5 |

Half of a move was Urban Terror 4.3.4's list of banned addresses. In each one
the game goes through all 4096 places of it, banned or not, to take off bans
that are over (`func252067`, called only from `func150692`), and asks for the
time of day to do so. Their ends are in minutes. So the server puts a system
call of its own in the place of that one call when it loads the game
(`src/server/bans.zig`, as with the slip with the flags above: in memory, only if
the code's CRC is that version's; always, whatever `bot_smarter` is), and does
the same once a server frame. A ban may so last a frame longer. Compared with
the game's own function on the list after each of 119,000 moves, with made-up
bans: no difference.

`Com_RealTime` keeps its answer for the second: `localtime` took 8 us.

Of the 36 us that a move still took, 14 were its six traces: see below.

### The map side by side

In `cm` each node, and each side of a brush, points to a plane somewhere else,
and a leaf's brushes are numbers in a list, so a trace mostly waited for
memory. `src/cm/near.zig` makes a second copy of the map for the traces and the
point tests when it has been loaded (about 1.6 MB for Turnpike): nodes with their
planes, each leaf's list with the brushes' boxes, and the brushes' planes four at a
time, which also lets four be tested at once. The sums are the same and in the same
order, so the answers are too, bit for bit; the tests against the C are as before,
run with and without the copy, and go through both at the edges. Models that
move and the box that stands for a player go the old way. So does everything if
there is no copy: no memory, `cm` put together by hand
(`src/game/worldtrace.zig`), or a damaged map that has a brush with fewer than
no sides.

`SV_AreaEntities` works out where the game's entities are itself now, instead
of a call for each.

The 32 stand-ins on the Chromebox, before and after both, side by side on two
cores (its clock follows load and heat, so only such pairs compare; not these with
the tables above). `SV_AreaEntities` is about 0.2 ms of the frame's gain.

| | Turnpike | Abbey |
|---|---|---|
| a trace, entities and all | 2.42 -> 1.77 us | 3.00 -> 2.06 us |
| a move | 37 -> 32 us | 40 -> 33 us |
| a frame | 14.3 -> 12.8 ms | 14.4 -> 12.7 ms |

`zig build test-cm` runs only the collision tests.

The game's side of such a match (a recorded one, 31 bots on Turnpike, same
computer, basic settings) takes about 4.0 ms a frame at 640x360 where the
usual demo takes 2.3, and 7.6 instead of 5.3 at 1920x1080. The two don't look
at the same things, and the busy one is only 448 frames long. Of the 1.7 ms
more, about 0.65 go to handing draws to the graphics card (`UrtGpu_Draw`, SDL
and the driver: 0.74 -> 1.39) and 0.2 to preparing surfaces; the rest is
spread thin.

## SDL3 platform layer (client)

The client talks to SDL3 only through `src/platform/`; `code/unix/plat_glue.c`
is the small C side that exposes engine state (glConfig, key catchers, cvars,
event queue, sound DMA) to it. The dedicated server links no SDL at all.
Behaviour changes from the SDL 1.2 build:

* `r_mode -2` uses the desktop resolution (borderless fullscreen with
  `r_fullscreen 1`); other modes pick the closest exclusive fullscreen mode.
* The renderer gets the real drawable size in pixels (HiDPI and widescreen
  aware); windowed `r_mode` sizes are honoured in pixels on HiDPI screens.
* Mouse look uses SDL relative mode: raw, unaccelerated deltas, with sub-pixel
  motion carried over instead of dropped. `cl_platformSensitivity` stays 2.0.
* Text input is UTF-8 based; the console key works by physical position on
  any keyboard layout.
* Alt+Enter / `r_fullscreen` changes do a `vid_restart`.
* On X11 SDL's video stays up once started, for `vid_restart` and at the end:
  `XCloseDisplay` (libX11 1.8.14) could free a pointer that isn't one. Events
  without a decoder (extension 146 with AMDVLK, probably Present's) go to its list
  of used events half filled in, and on closing, one whose left-over bytes look
  like XInput's is taken for a cookie with data. About 1 in 128 did, so the game
  crashed in 1 of 100 to 300 quits. To force it: `MALLOC_PERTURB_=124
  GLIBC_TUNABLES=glibc.malloc.tcache_count=0` (0x83 is XInput's opcode, 131).
* With `s_sdlSpeed 0` (the default) the sound device rate comes from `s_khz`
  (default 44: 44100 Hz; 32, 24, 22 and below give 32000, 24000, 22050 and
  11025), as dmaHD documents; it was always 22050. `s_sdlSpeed` set to a
  rate still wins.
* Joystick code is ported from the SDL 1.2 version but untested.
