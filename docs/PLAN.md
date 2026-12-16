# chimera-core-azahar: plan and state

Azahar (the Citra fork) as a Chimera core, for chimera#155. The evaluation
behind it (2026-09-27) recommended going ahead on four conditions, all kept:

1. no Nintendo key material in the package (`ENABLE_BUILTIN_KEYBLOB=OFF`);
   `aes_keys.txt` is optional project firmware;
2. decrypted content first: `.3ds`/`.cci`/`.cxi`/`.app`, `.3dsx`/`.elf`;
3. the software renderer first, with the gate on it; the GPU bridge is its
   own phase;
4. every source of nondeterminism pinned, and the host-time leak in the fs
   read delay patched.

## Phases

| Phase | What | State |
|---|---|---|
| 0 | Azahar's libraries build as a miniBox guest; a native twin from the same CMake | done |
| 1 | the driver: boot, frames, the machine's own filesystem, pinned settings, native == sandbox | done |
| 2 | commercial games, the keys slot, save data in and out, touch, motion, lag | done (motion unproven on a game) |
| - | the software-renderer gate | done: waterbox/run-gate.sh, 50 passed / 0 failed with the four test games; 3 passed / 8 skipped with none |
| 3 | the GPU bridge (OpenGL through Chimera's bridge) | done: Mesa llvmpipe in the gate, and a GTX 1060 on Windows (2026-09-28) |
| 4 | CI, the roster, a release | not started (needs the user) |

## How it is built

Azahar's own CMake builds `citra_core`, `video_core` and `audio_core` twice,
with one option set (`waterbox/configure-flags.sh`): the host toolchain for
the native reference (`build/native`), miniBox's musl toolchain for the guest
(`build/guest`). The adapter in `waterbox/` is compiled against the flags
CMake gave the libraries (`extract-tu-flags.py`) and linked into `run-native`
(`native.mk`) and `core.wbx` (`guest.mk`, `build-core.sh`).

    git submodule update --init extern/azahar
    # the submodules Azahar needs (the rest are frontend, network or Vulkan):
    (cd extern/azahar && git submodule update --init --depth 1 \
        externals/boost externals/cryptopp externals/dds-ktx externals/fmt \
        externals/xbyak externals/dynarmic externals/inih/inih externals/nihstro \
        externals/faad2/faad2 externals/library-headers externals/soundtouch \
        externals/teakra externals/zstd externals/enet externals/libressl \
        externals/lodepng/lodepng externals/xxHash dist/compatibility_list)
    (cd extern/azahar/externals/dynarmic && git submodule update --init --depth 1 \
        externals/mcl externals/robin-map externals/zydis externals/zycore)
    waterbox/build-native.sh && make -C waterbox -f native.mk
    waterbox/build-package.sh -o build/package
    waterbox/run-gate.sh

LibreSSL is checked out because Azahar's externals CMake reads its folder,
but it is not built (patch 0003).

## The machine's filesystem

Azahar keeps the console's NAND, SD card, save data and system data as a host
folder tree. Here FileUtil's primitives go to `waterbox/chimera-fs.cpp`
(patch 0005): an in-memory tree in guest memory, so a savestate carries it.
The project's files are served read-only, each through ONE descriptor opened
at Init in a fixed order (the #118 lesson: a descriptor a savestate cannot
carry must never be relied on across a load). Streams are stdio FILEs made
with `fopencookie`, so FileUtil's own code is unchanged.

## Determinism: what was pinned and where

| Source | Fix |
|---|---|
| RTC at power-on (host clock + DST) | FixedTime, `rtc_start` setting |
| mktime in the host's time zone (made native and sandbox an hour apart) | patch 0012: UTC |
| random initial tick count | Fixed, 0 |
| CryptoPP AutoSeededRandomPool / OpenSSL RAND_bytes (console id, MAC, ssl:C, NFC, AM) | patch 0002: one splitmix64 stream in guest memory |
| async I/O on host threads | `deterministic_async_operations`, `async_fs_operations=false` |
| fs read delay minus host time taken | patch 0007 |
| HTTP on a host thread | patch 0003: fails at once on the machine's thread |
| software rasterizer workers | patch 0011: scanlines in order on the machine's thread |
| HOST_TICK | patch 0009: the machine's clock |
| LLE applets from NAND | HLE applets |
| an IPC reply's unwritten bytes (a pushed u8 or bool) came from the host heap | patch 0013: the command buffer is zeroed |
| audio stretching / FIFO | patch 0006: the null sink takes frames as the DSP makes them |

## The gate

`waterbox/run-gate.sh` (`-q` skips the rebuild). The machine legs run on
decrypted dumps in `tests/roms-local`: `darkwitch.cci` (Legend of Dark
Witch), `drancia.cci` (Drancia Saga), `mlss.3ds` (Mario & Luigi Superstar
Saga + Bowser's Minions, the 800-wide top screen), `cars2.3ds` (Cars 2,
the dump still marked encrypted) and `aikatsu.3ds` (Aikatsu! My No.1 Stage!,
the first start's save window, chimera#345). Every comparison has a control that can
fail: an idle run for the input legs, the top screen for touch, the default
spelled out for the clock, a scrambled ExeFS for the encryption check, and
MALLOC_PERTURB_ for the host heap (that leg found patch 0013). About 22
minutes on this machine; the sandbox runs about half native speed.

## The GPU bridge (renderer: opengl-hw)

Azahar's OpenGL renderer draws on a real GPU outside the sandbox through
miniBox's bridge (`waterbox/gl-shim.cpp`, the generated
`generated-gl/`, `gl-entry-points.txt`). What it took:

- **No mapped buffers** (patch 0014): the stream buffers keep their bytes in
  the machine's memory and hand them over with `glBufferSubData`.
- **The picture**: the screens go straight into a framebuffer the window binds
  (the libretro path), read back on `SwapBuffers`.
- **The GPU's pictures belong in the console's memory at every frame's end**:
  the driver calls the rasterizer's `FlushAll`, so a savestate taken between
  frames holds everything the GPU drew.
- **A load moves the context**: every load (chimera's host mints a new
  context id), and every state opened in a new process, makes the driver
  throw the renderer away and make it again (`GPU::RecreateRenderer`, a
  shader manager for the running title, and `OpenGLState::ChimeraForget`
  because the state cache's belief is a static the load brought back). The
  caches refill from the console's memory. A run loaded around every frame,
  or into a new host, is byte-identical to one that never stopped.

Open on the GPU side:

- **On a real GPU (GTX 1060, Windows, NVIDIA 581.42, chimera-run --gpu,
  2026-09-28):** all four test games draw correctly through 1800 frames
  (Dark Witch, Drancia Saga, Mario & Luigi, Cars 2). On Dark Witch:
  - 20 state loads in one session: the pictures at 1200 and 1500 are
    byte-identical to a run that never loaded.
  - 30 seeks back to frame 1500 (`--rewind-loop 1500,30`): the last frame
    is byte-identical to a straight run's.
  - A state saved in one process and opened in another: the last frame is
    byte-identical too.
  A straight run's `--final-screenshot` is an undrawn buffer (blank); compare
  against `--screenshot <last frame>` instead.
- **Could a same-session load leak what the frames after the save created?**
  The reasoning: the host keeps one context and mints a new id, and objects
  the dropped renderer made and nobody names any more would stay in the
  driver. NOT OBSERVED on the 1060: over the 30 seeks above (each replaying
  300 frames), the process's GPU dedicated memory stayed between 54 and
  89 MB and ended at 54 MB, and private memory settled at about 640 MB.
  Worth re-measuring over thousands of loads before calling it closed.
- Internal resolution above 1x needs the state to carry the renderer's
  surfaces: see "Internal resolution" below.
- The GPU's pictures reach the console's memory, so under opengl-hw the
  machine itself depends on the driver: a movie replays on the same driver.

## The picture's settings, and the user name (user-decided, 2026-10-09, chimera#223)

Asked for: every graphics option BizHawk's 3DS core has, the screen layout
changeable while a game runs, and the user name. The owner took internal
resolution, the screen layout, the user name, and "the texture filter and
other picture options, each only if the machine's memory is unchanged";
asked how a layout would change in an open project, he chose a normal
setting over a new way to change one live - changing it restarts the
machine and clears the greenzone like any other.

**The layout** is Azahar's own. `Screen Layout` (stacked, single, large,
side-by-side), `Swap Screens`, `Upright Screens` and `Large Screen
Proportion` set Azahar's layout settings; the picture's size is
`GetMinimumSizeFromLayout`, fixed at Init, and the window's
layout comes from `UpdateCurrentFramebufferLayout` as in any Azahar
frontend. The OpenGL renderer draws into it. The software renderer has no
presentation of its own, so the adapter puts each LCD into the rectangle
the layout gives it - the nearest pixel where a screen is not at its own
size, turned a quarter when upright - and the two renderers' pictures were
compared by eye in the stacked, large and upright layouts. The package
declares no virtual size any more: a 3DS's pixels are square and the
picture is its own shape, 720x240 side by side.

**A touch** is still a place in the picture, and Azahar maps it through the
layout. So the layout is the picture only, with one consequence the
declaration states: a movie that touches wants the layout it was made
with. The gate touches the same point of the bottom screen stacked and side
by side - (200, 333) of 400x480 and (560, 93) of 720x240 - and the machine
comes out the same.

**What was measured, and what it decided** (Dark Witch, 900 frames, OpenGL
on llvmpipe; RAM digest against 1x stacked):

| setting | RAM | picture | so |
|---|---|---|---|
| large, large + swap, side-by-side | same | differs | the picture only |
| linear filtering off (large + swap) | same | differs | the picture only |
| internal resolution 2x | DIFFERS | 800x960 | a setting of the machine: see the next section |
| texture filter xBRZ (at 2x) | DIFFERS from 2x | differs | not offered |
| texture sampling "linear" | DIFFERS, at 1x and 2x | - | not offered |
| texture sampling "nearest" | same | same | (nothing to offer alone) |

The texture filter and the forced sampling fail the owner's test and stay
off.

On the GTX 1060 (Cars 2, 1300 frames, the engine's Windows build): FCRAM
is the same file stacked, large and swapped, and large and swapped with
linear filtering off; the small screen is visibly sharper with the filter
off; and in the side-by-side layout the frames drawn after a state load are
the pictures they were (0.00% of pixels, 720x240).

**Not taken:** Azahar's stereoscopic options and 3D intensity - the
intensity is the console's 3D slider, which Azahar writes into the shared
page and the pad state games read (shared_page.cpp, hid.cpp), and the
render options show nothing without it; the background colour and the
custom layout (no colour or rectangle setting to declare them with).

**The user name** is the console's own setting (`cfg`'s user name block,
written before anything runs and saved to the NAND as the settings menu
would): one to ten characters, empty for Azahar's AZAHAR. Cars 2 reads it -
another name changes that game's RAM, the default spelled out does not.

The picture and the readback's rows live in invisible memory now: they are
remade every frame, which is nothing a state should carry.

**What the gate had been letting through.** Adding these legs showed the
savestate legs passing on a sandbox that never started: the runner's memory
layout had fallen behind the package's for an hour, every sandboxed run died
at Init, and "save+load around every frame changes nothing" compared two
equally empty outputs and said PASS. Every comparison of two runs now asks
first that the run reported a frame (`alive`), and compares the frames
reported and not the files (`same`) - the sandbox's host says a line of its
own on the same descriptor when invisible memory is first used.

## Internal resolution (user-decided, 2026-10-10, chimera#223)

`Internal Resolution` (1x to 4x) makes the OpenGL renderer draw at a
multiple of the console's resolution. It was measured on 2026-10-09 and left
out, because a savestate loaded at 2x did not give the same run back. The
reporter asked for it and the owner said to do it now. This section says
what was wrong and how it was fixed.

**It is a setting of the machine, not only of the picture.** At the end of
every frame the core writes what the GPU drew into the console's memory, at
the console's size. Scaled down from a 2x drawing, those bytes are not the
bytes a 1x frame leaves. So the RAM differs between resolutions and a movie
wants the resolution it was made with. The setting's description says so.

**Why a load changed the run.** After every load the core throws the
renderer away and makes it again (see "The GPU bridge"). At 1x the new
renderer fills its surface cache from the console's memory, which holds
every surface exactly. Above 1x the console's memory only holds the
scaled-down copies; the full-size pictures existed only as textures on the
graphics card. The rebuilt renderer scaled the small copies back up, which
are not the pixels that were drawn, and everything drawn on top of them
came out slightly different.

**The fix: the state carries the surface cache** (patch 0015,
`waterbox/azahar-surfaces.cpp`). Above 1x:

- Before the engine takes a state it calls the core's `StateSaving` export.
  The core walks every surface registered in Azahar's rasterizer cache and
  writes it into a block of the core's own memory: its parameters, its
  flags, which address ranges of it are valid, and its pixels read back from
  the card at full size. That block is ordinary memory, so it is part of the
  state.
- After a load, once the renderer has been made again, the core re-creates
  each surface from the block, in the order they were first registered, and
  uploads its pixels.
- All registered surfaces are kept, including ordinary 1x textures, not only
  the upscaled ones. Which surfaces the cache holds decides what it does
  next (for example which existing surface a new framebuffer is laid over),
  so a cache rebuilt with only some of them could behave differently later.
- At 1x nothing of this runs. The block is not even mapped.

To keep states small and saving fast, a surface keeps its place in the
block for as long as it stays registered, a surface whose modification
counter has not moved is not read again, and what is read is compared with
the block one memory page at a time so only pages that changed are written
(a state is stored as the pages that changed). The save path allocates
nothing: taking a state must not change the machine, the heap included.

Limits: the block is 1 GiB of address space (pages are only committed when
written) and holds up to 8192 surfaces. If something does not fit, the core
says so once on stderr and those surfaces are rebuilt from the console's
memory after a load, as before the fix.

**Measured on Mesa llvmpipe** (the test script's software GL; "straight" is
a run that never loads, "told" loads a state around every frame, "untold"
does the same with `StateSaving` not called, which is the old behaviour):

| game, resolution, frames | told vs straight | untold vs straight | state size, untold -> told |
|---|---|---|---|
| Dark Witch, 2x, 300 | same | differs from frame 90 | 128 -> 135 MB |
| Dark Witch, 4x, 900 | same | differs from frame 90 | 137 -> 176 MB |
| Cars 2, 2x, 2400 | same | differs from frame 1650 | 163 -> 182 MB |
| Mario & Luigi, 3x, 900 | same | same (nothing in these frames shows it) | 227 -> 259 MB |
| Drancia Saga, 4x, 600 | same | same (nothing in these frames shows it) | 137 -> 185 MB |

In all five, a state saved in one process and loaded in a new one also gave
the straight run, and the native build and the sandbox agreed. "Same" means
the RAM, picture and audio digests of every 30th frame are equal.

**Measured on a real card** (GTX 1060, Windows, NVIDIA 581.42, the engine's
headless runner; Cars 2 with a movie that presses A and touches the screen
until it is in a race, which it is from about frame 3000). At 2x and at 4x,
each of these ended with the same FCRAM, the same VRAM and the same picture
at frame 3650 as a run of 3700 frames that never took a state:

- the same run with a state saved at frame 3400;
- that state opened in a new process and run to frame 3700;
- the same again with a state saved and loaded around every frame;
- at 2x, twenty rewinds from frame 3700 back to 3400 through the greenzone.

With the engine told not to call `StateSaving`
(`CHIMERA_NO_STATE_SAVING=1`), the load-every-frame run ended with another
VRAM and another picture at both resolutions. At 2x the twelve frames drawn
after a greenzone load were each the picture they had been (0.00% of pixels
differ); untold, the first differed in 59% of its pixels and the picture
was not right until the sixth.

What it costs on that card: 3700 frames take 62 s at 2x and 114 s at 4x
with no states taken. With a state stored on every single frame at 2x,
3620 frames took 145 s told and 102 s untold, so about 12 ms for each state
taken in a 3D scene. A saved state was 202 MB at 2x and 238 MB at 4x.

Not tested: 3x on a real card (only on llvmpipe), other drivers, and
TAStudio itself (the runs above are the headless runner).

## A save-data commit takes the console's time (user-decided, 2026-10-22, chimera#345)

Aikatsu! My No.1 Stage! (Japan) stopped on its first start at the window
"Initializing, don't touch the power button". The game opens that window,
creates and writes its save data on a helper thread, and when the save is
done asks the window to close. It accepts the request only once the window
has finished opening; before that it drops it, and then waits for the window
to close, forever. Azahar answers every save-data request at once, so the
whole save took 22 frames and the close request came in the frame the window
finished opening, a moment too early. On a console, writing to the SD card
takes far longer.

What was measured: started with the save its first start had made, the game
goes on normally (it reads the save and asks about extra data on the SD
card). With 50 ms or 200 ms of console time on the commit, the first start
gets through to "Initialized".

The owner's choice is a setting, Save Data Commit Time (`savedata_commit_ms`):
100 ms by default, 0 for the old instant answer. Patch 0016: FS
ControlArchive with action 0 (commit) puts the calling thread to sleep for
that console time and answers after it, through the same delayed reply the
file reads use (deterministic here); the other threads run on. The 100 ms is
an estimate, not a time measured on a console. A movie made with an earlier
build reaches a commit at another time from then on and can desync; its
project needs the setting at 0.

Tests: the test program (`tests/homebrew`) commits once before its first
frame and keeps the result and the console ticks it waited behind the tag
COMMITPROBE; the gate reads them from FCRAM at the default, at 0 and at 250.
With `aikatsu.3ds` in `tests/roms-local` the gate also runs the first start
at the default and at 0: at the default A answers "Initialized" and the game
moves on; at 0 it stays on the "Initializing" window.

## Lag

A game reads its controls straight out of HID's (and IR:RST's) shared
memory; no service call says so. Patch 0008 routes those pages through the
memory system's watchpoint path (the pointer in the page table is cleared,
so dynarmic takes the slow path for them) and marks the frame on a read.

## A program of its own in CI (chimera issue 260, 2026-10-14)

A public runner may not hold a game, so CI ran no machine. The owner's
decision: free programs are built in CI from source. `tests/homebrew` is a
3DS program written for the test (libctru, zlib licence): the top screen is
a colour ramp with a band that moves a column a frame, the bottom screen's
colour is what the pad holds, and the pad's last 64 frames are kept in
memory. It goes through the same machine legs a game does - alive, native
deterministic, the host's heap, native == sandbox exercised, the input
reaches the machine (against an idle run), lag counted, a save and load
around every frame, a state in a new host - and passes them all.

It is built with devkitARM. devkitPro's download servers refuse scripted
access, so CI builds it in devkitPro's own Docker image, pinned by digest;
here devkitARM was installed from the same image's layers. Not covered: the
GPU renderers (the legs above run the software one), sound, and the touch
screen.

## Open

- Phase 3: the GPU bridge. The evaluation's notes: persistent buffer mapping
  must go (PCSX2 patch 0015's shape), and a state load must rebuild the
  rasterizer cache including every cached descriptor (the #153 lesson).
- Speed: the software renderer draws on one thread; Dark Witch's intro runs
  at about 15 frames a second native and 8 in the sandbox. New Super Mario
  Bros. 2 (chimera#599) runs at 6 to 8 frames a second in the sandbox from the
  first frame on (1200 frames: 150 s of processor time in the sandbox, 132 s
  native, on a busy machine), so it is the software renderer, not the
  sandbox. The OpenGL renderer (`opengl-hw`) is the setting for speed.
- Seeded eShop titles and anything needing `aes_keys.txt` are declared but
  not tested (no keys here).
- Motion input is wired and declared but no test game uses it.
- The HLE software keyboard answers with its default text; not seen in a
  game yet.
- Home and Power buttons are not on the panel (they need the HOME menu).

## The GL names a state holds (chimera#367, 2026-10-24)

Built against miniBox 96762cf and later, whose generated GL wrappers keep
the highest name of each kind the driver has given the guest in the guest's
own memory, so every state holds it. After a load Chimera keeps every number
up to those marks from new objects, which covers a state taken by another
process too, such as a project opened again with its greenzone read back
from disk. Before, a rebuild deleting an object by its old number could
delete one it had just made (Dolphin's vertex arrays drew a grey screen
black). Nothing in this core's own code changed: its build generates the
wrappers from miniBox, so this note is the commit that rebuilds it. A test
runner's host half answers the new opcode with nothing (miniBox b7bc1a2).

## .cia files (chimera#598)

A `.cia` as the game, and a project slot `install` (up to 32 files) for more
of them: downloadable content and updates.

- At `Init`, before the machine starts and before anything is sealed, the
  driver installs each file with Azahar's own `Service::AM::InstallCIA`
  (the game first, then the slot's files in order) into the SD card of the
  machine's in-memory filesystem. The game then starts from its installed
  program, the way Azahar's own game list starts an installed title. Nothing
  reads the host's time or randomness there, so every start is the same; a
  state taken later carries only what changed after the install.
- Each file is mounted once, in a fixed order, like the game.
- Azahar's installer refuses a `.cia` whose TMD marks its content encrypted
  (a retail eShop dump), whatever keys the project has. That is upstream's
  behaviour (`InstallStatus::ErrorEncrypted`), kept: the load error says so.
  A decrypted `.cia` (made by the usual decrypting tools) installs.
- The installed files come from the project's own files at every start, so
  `ExportSaveData` leaves out every SD file an install wrote (by a
  fingerprint of its bytes taken after the installs) and exports what the
  game wrote, including a game's own write into an installed folder.
  Without that, a save zip would hold the whole game and the next start would
  meet it already installed.
- Memory: an installed file lives in the machine's memory (the 3 GB heap
  holds the console's 256 MB, the renderer and the installs), so a `.cia` of
  more than a couple of gigabytes does not fit.
- Tests: `tests/cia/make-test-cia.py` writes a small decrypted `.cia` with
  made-up content (a title id of your choice: DLC, update), or, with
  `--ncsd`, a decrypted `.cia` of a decrypted dump you have. The gate's
  leg 3c uses both on `drancia.cci`.

## A pad's sticks pushed up are up on the 3DS (2026-12-02, Chimera issue 720)

The same fault as the Vita3K core's (Chimera issue 720): a gamepad's stick
pushed up reached the 3DS as down, on the Circle Pad and on the C-Stick.
Chimera hands a core a gamepad's sticks as SDL reads them, with the y axis
negative upwards. This core declares both sticks with up positive
(waterbox.config) and hands them on that way (the driver's analog device
gives y/127, and Azahar's HID takes a positive y as up), but the default
bindings multiplied both sticks' y by 1, so a pad pushed up recorded -128,
which is down. The owner decided to fix this core, the PSP core and the Wii
U core together ("Fix all three", user-decided, 2026-12-02). The bindings
are written by gen-config.py, and the files it writes were made again from
it.

**The change.** The default bindings of both sticks' y now multiply them by
-1. The core itself is not changed: a movie made before plays exactly as it
did, and a recorded value keeps its meaning, up positive, as the
declaration says. An older movie made with a pad holds what the pad sent
then, reversed, and still plays as recorded. Someone who saved their own
binding for a stick's y keeps it (Chimera keeps a binding that differs from
the package's), so it stays reversed until they press Flip Axis. A key
bound to a stick's "positive" side now pushes it down, as Chimera applies
the multiplier to keys too; none is bound by default.

**The test.** `waterbox/tests/check-pad-sticks.py` works out, as Chimera does
(gamepads.cpp, bindings.cpp `analogValue`), what the default bindings make
of each stick pushed all the way up, down, left and right, and checks that
each lands on the declared side. The test script runs it as "a pad's sticks
reach the console as pushed".

**Measured.**

- `check-pad-sticks.py` with the bindings as they were fails on both
  sticks' y: pushed up they record -128, pushed down 127. With the change,
  both sticks record up +127, down -128, left -128 and right +127.
- The test script, all of it, with Legend of Dark Witch, Drancia Saga,
  Mario & Luigi: Superstar Saga + Bowser's Minions and Cars 2 (the
  binaries already built, `-q`): 86 tests pass, 0 fail, 4 skipped (the
  builds, as `-q` says; the homebrew's two tests, as there is no
  devkitARM here; aikatsu, no image here).
- On the console, Drancia Saga's title menu at frame 700, each input held
  for 6 frames and the picture taken at frame 760: the Circle Pad at +127
  (what a pad pushed up records now) gives the same picture as D-pad Up,
  and at -128 (a pad pushed down) the same picture as D-pad Down. D-pad Up
  and Down give different pictures, and both differ from no input. So a
  pad pushed up moves the menu up; with the bindings as they were it
  recorded -128 and moved it down.
- Chimera's package contract tests on the package: 25 tests pass, 0 fail.

Not tested: the C-Stick in a game (it is checked through the bindings
only), and a game played with a real gamepad.

## The game's memory, as Lua functions (user-decided, 2026-12-02, chimera#711)

The domains (FCRAM, VRAM, Config Memory, Shared Page) are the console's
physical memory, as its kernel sees it. A script usually wants the memory as
the game sees it: its own virtual addresses, as 3GX plugins and Azahar's GDB
server read it. Chimera's owner decided that a core may give scripts Lua
functions of its own ("allow cores to specify core-specific lua functions via
Chimera's core interface"), and this core gives two:

- `core.read_virtual(address, length)`: the bytes at the game's address, or
  nil when one of them is not mapped. It does not change the machine.
- `core.write_virtual(address, bytes)`: writes them there, and says whether
  it did (not when a byte is not mapped). It changes the machine, as a memory
  write from a script does: the stored states after that frame are dropped,
  and the movie does not hold it.

They are declared in `waterbox.config` (`luaFunctions`, written by
`gen-config.py`) and answered in `wbx-entry.cpp` through miniBox's kit,
`waterbox_functions.h`. The work is the driver's (`azahar-driver.cpp`,
"the game's own memory"):

- The game is the process running an application's or a demo's program
  (title category 0x00040000 or 0x00040002).
- A page is found in that process's page table. Azahar's own `ReadBlock`
  asks the OpenGL renderer to write back its copy of a page it caches (the
  linear heap, VRAM) before reading it (`RasterizerFlushVirtualRegion`, in
  `memory.cpp`; checked in upstream's source on 2026-12-02). That changes the
  renderer's state, so a script that reads would change the machine. The
  driver reads such a page from the console's memory as it is, without the
  flush, as the domains are read. Every frame already ends with the
  renderer's pictures written back.
- Azahar's own lookup of a physical address keeps the last region it found
  in the machine's memory (`GetPhysMemRegionInfo`, in `memory.cpp`), so a
  read that looked VRAM up changed 4 bytes of every later state: the gate's
  opengl-hw leg found it on 2026-12-02. The driver finds VRAM once, at boot,
  and a read looks nothing up.
- A write goes through Azahar's `WriteBlock`, which tells the renderer its
  copy is old, and each CPU forgets the code it translated from there, as
  the GDB server does after a write.

The gate (leg 5b) checks, on Drancia: the code's first bytes as read are
bytes the FCRAM domain holds; address 0 reads nil; a read past 32 bits is
refused in the core's words; a write is read back; `chimera-run
--check-functions` finds the state the same after the example read, byte
for byte; and under opengl-hw a 64 KiB read of what the GPU draws (VRAM or a
linear heap, whichever the game maps) leaves the final state of a run byte
for byte as a run without it.

The same memory is a bus as well, "Game Memory" (user-decided, 2026-12-02,
chimera#711): Chimera's RAM Search, RAM Watch, Hex Editor, freezes, Lua's
`memory` library and the MCP server's memory tools reach the game's 4 GiB of
addresses as they reach the domains. `PeekBus`, `PokeBus` and `ReadBus` go
page by page as `read_virtual` and `write_virtual` do (an unmapped page reads
0), and `GetBusRanges` says what is mapped, so a RAM search covers that
alone. The gate (leg 5c) checks the bus reads what `read_virtual` reads, that
a search names live ranges smaller than 4 GiB, and, under opengl-hw, that
reading the whole bus leaves the final state of a run byte for byte.

## 2026-12-11: the test script runs Chimera's turbo states check

Chimera's Turbo seek runs frames without drawing them
(`SetRenderingEnabled(0)`) and stores states on the way. Such a state must
be the same bytes as one stored after the same frames drawn, or TAStudio's
state history check reports it as bad. The owner decided that every core's
test script checks this (user-decided, 2026-12-10). This core already
passes: it draws every frame whatever it is told (`video.drawEveryFrame`),
and the picture's size it hands out (`g_vw`, `g_vh` in `wbx-entry.cpp`,
written only when Chimera asks for it) is set once, at `Init`, from the
settings, so a frame not asked about cannot leave an older one in a state.

`run-gate.sh` (leg 5d) now runs `chimera-run --check-turbo-states
200,400,600` on the test program (`tests/homebrew`, whose top screen
changes every frame), with the default renderer, and fails when a frame
differs. It ran against the published package of this commit
(nightly-2026-12-04, fe0672e9), through the gate's own lines with its
helpers, not the whole gate: the same at all three frames, states of about
152.8 MB, about 10 s for the check's four runs. Run under opengl-hw instead
it failed, naming 25 bytes, which is how the test was seen to fail. Those
bytes are not the picture: each of the check's runs starts from a load,
and after a load the GPU bridge gives the core a new GL context, with a new
id (`g_glContext`) and new GL object numbers (`g_name_marks`). Two runs in
new processes, one drawn and one not, stored states at frame 400 that
differ only in the 8 bytes two drawn runs also differ in. So the check
runs with the default renderer here.

## 2026-12-12: the turbo states check on the GPU bridge too

With the GL context id out of the state (`g_glContext`, 5504f48) and
Chimera 99aae0d5, which gives a core the same GL names after every load of
one state, the check passes under opengl-hw as well. `run-gate.sh` (leg 5d)
now runs it a second time on the test program, with `--gpu` and
`{"renderer":"opengl-hw"}`, at frames 200, 400 and 600, and fails when a
frame differs. It needs no game. Where the computer gives the bridge no GL
context it says SKIP: there opengl-hw falls back to the software renderer
and the check passes without proving anything about the bridge (seen with
EGL's list of drivers pointed at nothing: the same states as software).

Measured on jaffanator01 (chimera-dev, Chimera 99aae0d5, llvmpipe from Mesa
25.2.8: software GL, no real card), test program built with devkitARM's
image at the version the workflow names:

| | Result |
|---|---|
| The check, opengl-hw, the published package (nightly-2026-12-04, fe0672e9, before 5504f48) | differs at all three frames: `g_glContext`, 8 bytes |
| The check, opengl-hw, this commit's package | the same (states of about 183.5 MB; 7.2 s for the check's four runs) |
| The check, default renderer | the same (about 152.8 MB; 10.3 s) |
| `run-gate.sh` | 18 passed, 0 failed, 16 skipped (games) |
| Contract tests | 0 failed |

## Dead-name reclamation verified against miniBox live-name bitsets (2026-12-16)

Built against miniBox `c655054` and Chimera `fc46f70d` (PR #845), which
keeps live OpenGL name bitsets in guest memory and returns deleted names up
to each kind's mark. No changes to Azahar's own code were required because
its context rebuild already deletes all OpenGL objects before recreating
the renderer; the +2 textures, +1 framebuffer, and +1 program per load
seen before were reclaimed holes from temporary names.

**Tested** on Linux x86-64:

- **NVIDIA GeForce GTX 1060 6GB, 100 chained savestate loads (30 drawn
  frames each) after frame 600 on two 3DS titles:** all eight OpenGL name
  kinds stayed flat from load 1 to load 100 (title 1: `texture=23->15`,
  `buffer=6`, `framebuffer=8->8`, `renderbuffer=1`, `sampler=6->5`,
  `vertexarray=4`, `pipeline=1`, `program=14->12`, `reserveNames` mean
  0.033 ms / max 0.052 ms; title 2: `texture=29->24` and flat at
  `texture=24, buffer=6, framebuffer=12, renderbuffer=1, sampler=6,
  vertexarray=4, pipeline=1, program=15` across loads 2..100, `reserveNames`
  mean 0.034 ms / max 0.039 ms).
- **Pixel check (title 1, post-load settle probe):** 0.00% of pixels
  differed across 20 drawn frames after load, and frames 1..4 matched the
  prior published package bit-for-bit.
- **Test scripts:** Chimera's contract test suite (`test-packages`) passed
  all 28 checks (0 failed); `waterbox/build-native.sh` + `native.mk` built
  with `JOBS=32`; `waterbox/run-gate.sh -q` passed 4, 0 failed, 21 skipped
  (devkitARM homebrew and external 3DS dumps were not in `tests/roms-local`).

**Not proved.** External commercial dumps and homebrew in `run-gate.sh` were
not run locally (CI builds and tests the homebrew program with devkitARM);
Windows and macOS were not run.
