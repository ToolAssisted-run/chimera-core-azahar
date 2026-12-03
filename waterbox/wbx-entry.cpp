// The chimera guest ABI: azahar-driver wrapped into the miniBox core exports
// (the same surface as the other chimera cores). Compiled for the guest, and
// natively for the gate's reference run - the native build finds its files in
// the working directory, which run-native fills the way the frontend fills
// the sandbox.
// SPDX-License-Identifier: MIT

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include <sys/mman.h>

#include <emulibc.h>
#include <initializer_list>

#include <waterbox_settings.h>
#include <waterbox_slots.h>

#include "azahar-driver.h"
#include "chimera-fs-host.h"
#include "gl-shim.h"
#include "zip-read.h"

/* this core's windows in Chimera's Emulator menu: miniBox's ready-made Export
 * Save Data, built on its exports (Chimera has no tool of its own for a core,
 * Chimera issue 610) */
#define WBX_WINDOWS_IMPLEMENTATION
#include <waterbox_windows.h>

/* Lua functions of this core's own (Chimera issue 711): the game's memory as
 * the game sees it, at its virtual addresses, beside the console's physical
 * memory the domains give. waterbox.config declares them ("luaFunctions");
 * scripts call core.read_virtual and core.write_virtual. Through miniBox's
 * kit, which keeps everything in memory no state carries. */
#define WBX_FUNCTIONS_IMPLEMENTATION
#include <waterbox_functions.h>

namespace
{
/* A text a person reads is a key of languages/en.json, each of its
 * arguments after a TEXT_ARG (chimera docs/translations.md). TEXT_ARG is a
 * string of its own so the byte after it is never read as more of its hex. */
#define TEXT_ARG "\x1f"

char g_loadError[1024];

bool Exists(const char* name)
{
  FILE* f = fopen(name, "rb");
  if (!f)
    return false;
  fclose(f);
  return true;
}

const char* const kButtonNames[ChimeraAzahar::kButtons] = {
    "A", "B", "X", "Y", "Up", "Down", "Left", "Right", "L", "R", "Start", "Select", "ZL", "ZR",
    "Touch"};

int RegionOf(const char* s)
{
  static const char* const names[] = {"jpn", "usa", "eur", "aus", "chn", "kor", "twn"};
  for (int i = 0; i < 7; i++)
    if (!strcmp(s, names[i]))
      return i;
  return -1;
}

// Which of `names` a setting's value is, or -1.
int OneOf(const char* s, std::initializer_list<const char*> names)
{
  int i = 0;
  for (const char* name : names)
  {
    if (!strcmp(s, name))
      return i;
    i++;
  }
  return -1;
}

// Init's answer to a setting it cannot honour.
int Refuse(const char* format, const char* value)
{
  snprintf(g_loadError, sizeof g_loadError, format, value);
  return 0;
}

// The picture and its readback rows are remade every frame from the machine:
// they live where no savestate looks.
uint32_t* PictureMemory(size_t pixels)
{
  return static_cast<uint32_t*>(alloc_invisible(pixels * sizeof(uint32_t)));
}

std::vector<ChimeraAzahar::SaveFile> g_saves;

/* read_virtual(address, length): the bytes the game sees there, nil when one
 * is not mapped. It only reads: the machine is the same after it, byte for
 * byte (azahar-driver.h). */
int ReadVirtualFunction(wbx_fn_call* c)
{
  const int64_t at = wbx_fn_int(c, 0), n = wbx_fn_int(c, 1);
  if (at < 0 || at > 0xFFFFFFFFll || n < 0)
    return wbx_fn_refuse(c, "fn.outside");
  if (!ChimeraAzahar::GameMemoryMapped(static_cast<uint32_t>(at), static_cast<uint64_t>(n)))
  {
    wbx_fn_put_nil(c);
    return 0;
  }
  if (uint8_t* out = wbx_fn_put_space(c, static_cast<uint32_t>(n)))
    ChimeraAzahar::ReadGameMemory(static_cast<uint32_t>(at), out, static_cast<uint64_t>(n));
  return 0;
}

/* write_virtual(address, bytes): written where the game sees them; false, and
 * nothing written, when a byte is not mapped. It changes the machine. */
int WriteVirtualFunction(wbx_fn_call* c)
{
  const int64_t at = wbx_fn_int(c, 0);
  uint32_t n = 0;
  const uint8_t* bytes = wbx_fn_data(c, 1, &n);
  if (at < 0 || at > 0xFFFFFFFFll)
    return wbx_fn_refuse(c, "fn.outside");
  wbx_fn_put_bool(c, ChimeraAzahar::WriteGameMemory(static_cast<uint32_t>(at), bytes, n));
  return 0;
}
}  // namespace

extern "C" {

ECL_EXPORT const char* GetLoadError(void)
{
  return g_loadError;
}

ECL_EXPORT int Init(void)
{
  g_loadError[0] = '\0';
  wbx_functions_add("read_virtual", ReadVirtualFunction);
  wbx_functions_add("write_virtual", WriteVirtualFunction);

  // An optional log level, as a mounted file (a guest has no environment):
  // 0 trace .. 5 critical. Diagnostics only; never part of a project.
  if (FILE* f = fopen("loglevel", "rb"))
  {
    int level = 5;
    if (fscanf(f, "%d", &level) == 1)
      ChimeraAzahar::SetLogLevel(level);
    fclose(f);
  }

  // The game: the project mounts it under its own name and names it in the
  // "game" slot; a file opened directly arrives with its name in rom.name.
  char rom[512] = "";
  if (!wbx_slot_first("game", rom, sizeof rom))
  {
    if (FILE* f = fopen("rom.name", "rb"))
    {
      size_t n = fread(rom, 1, sizeof rom - 1, f);
      while (n && (rom[n - 1] == '\n' || rom[n - 1] == '\r'))
        n--;
      rom[n] = '\0';
      fclose(f);
    }
  }
  const char* base = strrchr(rom, '/');
  base = base ? base + 1 : rom;
  // A game opened on its own (no project) is mounted as "game", its real name
  // in rom.name; the machine still sees the real name, whose extension says
  // what kind of file it is.
  const char* host = Exists(base) ? base : "game";
  if (!base[0] || !Exists(host))
  {
    snprintf(g_loadError, sizeof g_loadError, "error.no_file" TEXT_ARG "%s", base);
    return 0;
  }
  // The project's files, each opened once, in this order, every run (see
  // chimera-fs.cpp for why the order matters).
  const std::string romPath = std::string("/game/") + base;
  if (!ChimeraFSHost::MountFile(romPath, host))
  {
    snprintf(g_loadError, sizeof g_loadError, "error.not_opened" TEXT_ARG "%s", base);
    return 0;
  }
  // More .cia files to install (DLC and updates), each opened once, in the
  // slot's order, after the game and before the keys: the order is part of
  // the machine, and so is each one's name (the install's file names).
  std::vector<std::string> installs;
  for (int i = 0, n = wbx_slot_count("install"); i < n; i++)
  {
    char name[512];
    if (!wbx_slot_name("install", i, name, sizeof name))
      break;
    const char* b = strrchr(name, '/');
    b = b ? b + 1 : name;
    const std::string path = std::string("/game/") + b;
    if (!strcmp(b, base) || std::find(installs.begin(), installs.end(), path) != installs.end())
    {
      snprintf(g_loadError, sizeof g_loadError, "error.cia_twice" TEXT_ARG "%s", b);
      return 0;
    }
    if (!Exists(b) || !ChimeraFSHost::MountFile(path, b))
    {
      snprintf(g_loadError, sizeof g_loadError, "error.not_opened" TEXT_ARG "%s", b);
      return 0;
    }
    installs.push_back(path);
  }
  // Keys and seeds, if the project carries them: a decrypted cartridge needs
  // neither. Upstream would compile Nintendo's keys into the core; this one
  // is built without them (ENABLE_BUILTIN_KEYBLOB=OFF).
  for (const char* sys : {"aes_keys.txt", "seeddb.bin"})
    if (Exists(sys) && !ChimeraFSHost::MountFile(std::string("/user/sysdata/") + sys, sys))
    {
      snprintf(g_loadError, sizeof g_loadError, "error.sys_not_opened" TEXT_ARG "%s", sys);
      return 0;
    }

  // What the game already saved: the .zip Export Save Data writes, whose
  // entries are the SD card's files (sdmc/Nintendo 3DS/...). They are the
  // machine's own files from here on - written into its filesystem before
  // Init, so they are part of the sealed machine and not of every savestate.
  char sd[512] = "";
  if (wbx_slot_first("savedata", sd, sizeof sd))
  {
    const char* sdBase = strrchr(sd, '/');
    sdBase = sdBase ? sdBase + 1 : sd;
    std::vector<ZipFile> files;
    std::string error;
    if (!ZipReadAll(sdBase, files, error))
    {
      snprintf(g_loadError, sizeof g_loadError, "error.save_not_zip" TEXT_ARG "%s" TEXT_ARG "%s", sdBase, error.c_str());
      return 0;
    }
    if (files.empty())
    {
      snprintf(g_loadError, sizeof g_loadError, "error.save_empty" TEXT_ARG "%s", sdBase);
      return 0;
    }
    for (const auto& f : files)
    {
      if (f.name.compare(0, 5, "sdmc/") != 0 || f.name.find("..") != std::string::npos)
      {
        snprintf(g_loadError, sizeof g_loadError,
                 "error.save_not_sd" TEXT_ARG "%s", f.name.c_str());
        return 0;
      }
      ChimeraFSHost::WriteFile("/user/" + f.name, f.bytes.data(), f.bytes.size());
    }
  }

  ChimeraAzahar::VideoMemory = PictureMemory;
  ChimeraAzahar::Machine m;
  char val[64];
  if (wbx_setting_str("model", val, sizeof val) > 0)
    m.new3ds = strcmp(val, "old3ds") != 0;
  if (wbx_setting_str("region", val, sizeof val) > 0)
    m.region = RegionOf(val);
  m.rtc_start = static_cast<uint64_t>(wbx_setting_long("rtc_start", 946684800L));
  if (wbx_setting_str("cpu", val, sizeof val) > 0)
    m.cpu_jit = strcmp(val, "interpreter") != 0;
  m.cpu_clock = static_cast<int>(wbx_setting_long("cpu_clock", 100));
  m.commit_ms = static_cast<int>(std::clamp(wbx_setting_long("savedata_commit_ms", 100L), 0L, 10000L));
  m.motion = wbx_setting_bool("motion", 0) != 0;
  if (wbx_setting_str("renderer", val, sizeof val) > 0)
    m.opengl = strcmp(val, "opengl-hw") == 0;
  {
    char name[64];
    if (wbx_setting_str("username", name, sizeof name) > 0)
      m.username = name;
  }
  if (wbx_setting_str("internal_resolution", val, sizeof val) > 0)
  {
    const int scale = OneOf(val, {"1x", "2x", "3x", "4x"});
    if (scale < 0)
      return Refuse("error.no_resolution" TEXT_ARG "%s", val);
    m.scale = scale + 1;
  }
  // Above the console's resolution the OpenGL renderer's surfaces are copied
  // into the core's own memory before every state (azahar-surfaces.cpp): a
  // block of ordinary memory, which a state carries, and a scratch one it does
  // not. NOW and not on first use: whether a page is mapped at all is part of
  // every state, so memory taken after the first state exists is unmapped
  // again by loading it. Address space, not memory - a page is committed when
  // it is first written.
  if (m.opengl && m.scale > 1)
  {
    static const size_t kBlock = static_cast<size_t>(1) << 30, kScratch = static_cast<size_t>(4) << 20;
    void* block = mmap(nullptr, kBlock, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    void* scratch = alloc_invisible(kScratch);
    if (block != MAP_FAILED && scratch)
      ChimeraAzahar::SurfaceMemory(block, kBlock, scratch, kScratch);
    else
      fprintf(stderr, "[azahar] no memory to keep the renderer's surfaces in: a state loaded "
                      "above 1x draws on from the console's memory\n");
  }
  // The picture. A value this build does not know is an error rather than a
  // default: a project that asks for a layout gets that layout or is told.
  if (wbx_setting_str("layout", val, sizeof val) > 0)
  {
    m.layout = OneOf(val, {"stacked", "single", "large", "side-by-side"});
    if (m.layout < 0)
      return Refuse("error.no_layout" TEXT_ARG "%s", val);
  }
  m.swap_screens = wbx_setting_bool("swap_screens", 0) != 0;
  m.upright = wbx_setting_bool("upright", 0) != 0;
  m.large_proportion = static_cast<int>(wbx_setting_long("large_screen_proportion", 4));
  m.linear_filter = wbx_setting_bool("linear_filter", 1) != 0;

  if (!ChimeraAzahar::Init(m, romPath, installs))
  {
    snprintf(g_loadError, sizeof g_loadError, "%s", ChimeraAzahar::Error());
    return 0;
  }
  return 1;
}

ECL_EXPORT int GetButtonCount(void)
{
  return ChimeraAzahar::kButtons;
}

ECL_EXPORT const char* GetButtonName(int32_t index)
{
  return index >= 0 && index < ChimeraAzahar::kButtons ? kButtonNames[index] : "";
}

ECL_EXPORT int IsButtonActive(int32_t index)
{
  return ChimeraAzahar::ButtonActive(index) ? 1 : 0;
}

ECL_EXPORT void SetButton(int32_t index, int32_t state)
{
  ChimeraAzahar::SetButton(index, state != 0);
}

ECL_EXPORT int GetAxisCount(void)
{
  return ChimeraAzahar::kAxes;
}

ECL_EXPORT int IsAxisActive(int32_t index)
{
  return ChimeraAzahar::AxisActive(index) ? 1 : 0;
}

ECL_EXPORT void SetAxis(int32_t index, int32_t value)
{
  ChimeraAzahar::SetAxis(index, value);
}

ECL_EXPORT void FrameAdvance(uint64_t)
{
  ChimeraAzahar::Frame();
}

// The GPU bridge (see gl-shim.cpp): the host hands its callback over BEFORE
// Init, where the renderer is chosen.
ECL_EXPORT void SetGpuBridge(uint64_t addr)
{
  chimera_azahar_install_gpu_bridge(addr);
}

// The engine calls this after every load of the machine, with the machine
// stopped (see CheckGLContext in azahar-driver.cpp).
ECL_EXPORT void StateLoaded(void)
{
  ChimeraAzahar::StateLoaded();
}

// The engine calls this before every state it takes of the machine, between
// frames (see StateSaving in azahar-driver.cpp).
ECL_EXPORT void StateSaving(void)
{
  ChimeraAzahar::StateSaving();
}

ECL_EXPORT int InputWasRead(void)
{
  return ChimeraAzahar::InputWasRead() ? 1 : 0;
}

// Every frame is drawn: the software renderer's picture is the machine's own
// framebuffer read out, so skipping it saves nothing a seek would notice.
ECL_EXPORT void SetRenderingEnabled(int)
{
}

static int g_vw, g_vh, g_an;

ECL_EXPORT uint32_t* GetVideoBgra(void)
{
  return const_cast<uint32_t*>(ChimeraAzahar::Video(&g_vw, &g_vh));
}

ECL_EXPORT int GetVideoWidth(void)
{
  ChimeraAzahar::Video(&g_vw, &g_vh);
  return g_vw;
}

ECL_EXPORT int GetVideoHeight(void)
{
  ChimeraAzahar::Video(&g_vw, &g_vh);
  return g_vh;
}

ECL_EXPORT int16_t* GetAudio(void)
{
  return const_cast<int16_t*>(ChimeraAzahar::Audio(&g_an));
}

ECL_EXPORT int GetAudioSampleCount(void)
{
  ChimeraAzahar::Audio(&g_an);
  return g_an;
}

// The LCDs refresh every 4481136 cycles of the 268111856 Hz ARM11: 59.83 Hz.
ECL_EXPORT int GetVsyncNumerator(void)
{
  return 268111856;
}

ECL_EXPORT int GetVsyncDenominator(void)
{
  return 4481136;
}

/* The game's memory as a bus (Chimera issue 711): "Game Memory", the game's
 * 4 GiB of addresses, as the game, 3GX plugins and Azahar's GDB server see
 * them, read and written page by page as read_virtual and write_virtual do
 * (azahar-driver.h): a page the renderer keeps a copy of is read as the
 * console's memory holds it, never written back first. RAM Search, RAM
 * Watch, the Hex Editor, freezes and Lua's memory library reach it as they
 * reach the domains; GetBusRanges says what is mapped, so a search covers
 * that alone. What a tool reads is kept in invisible memory. */
namespace
{
constexpr int64_t kGameBusSize = int64_t{1} << 32;
constexpr size_t kGameRanges = 4096;
ECL_INVISIBLE uint8_t g_busRun[65536];
ECL_INVISIBLE int64_t g_busRanges[2 * kGameRanges + 2];
}  // namespace

ECL_EXPORT int32_t GetBusCount(void)
{
  return 1;
}

ECL_EXPORT const char* GetBusName(int32_t b)
{
  return b == 0 ? "Game Memory" : "";
}

ECL_EXPORT int64_t GetBusSize(int32_t b)
{
  return b == 0 ? kGameBusSize : 0;
}

ECL_EXPORT int32_t GetBusWritable(int32_t b)
{
  return b == 0 ? 1 : 0;
}

// a 32-bit address: one past 2 GiB comes as a negative number, the same bits
ECL_EXPORT int32_t PeekBus(int32_t b, int32_t addr)
{
  uint8_t v = 0;
  if (b == 0)
    ChimeraAzahar::ReadGameMemory(static_cast<uint32_t>(addr), &v, 1);
  return v;
}

ECL_EXPORT void PokeBus(int32_t b, int32_t addr, int32_t value)
{
  const uint8_t v = static_cast<uint8_t>(value);
  if (b == 0)
    ChimeraAzahar::WriteGameMemory(static_cast<uint32_t>(addr), &v, 1);
}

// up to 64 KiB at once; what is not mapped reads as 0, as PeekBus reads it
ECL_EXPORT const uint8_t* ReadBus(int32_t b, int64_t addr, int32_t len)
{
  if (b != 0 || len < 0 || len > static_cast<int32_t>(sizeof g_busRun) || addr < 0 || addr + len > kGameBusSize)
    return nullptr;
  for (int32_t done = 0; done < len;)
  {
    const int64_t at = addr + done;
    const int32_t take = static_cast<int32_t>(std::min<int64_t>(4096 - (at & 4095), len - done));
    if (!ChimeraAzahar::ReadGameMemory(static_cast<uint32_t>(at), g_busRun + done, static_cast<uint64_t>(take)))
      std::memset(g_busRun + done, 0, static_cast<size_t>(take));
    done += take;
  }
  return g_busRun;
}

ECL_EXPORT const int64_t* GetBusRanges(int32_t b)
{
  if (b != 0)
    return nullptr;
  const size_t n = ChimeraAzahar::GameMemoryRanges(g_busRanges, kGameRanges);
  g_busRanges[2 * n] = 0;
  g_busRanges[2 * n + 1] = 0;
  return g_busRanges;
}

ECL_EXPORT int GetMemoryDomainCount(void)
{
  return static_cast<int>(ChimeraAzahar::Domains().size());
}

ECL_EXPORT const char* GetMemoryDomainName(int i)
{
  const auto d = ChimeraAzahar::Domains();
  return i >= 0 && i < static_cast<int>(d.size()) ? d[i].name : "";
}

ECL_EXPORT uint8_t* GetMemoryDomainPtr(int i)
{
  const auto d = ChimeraAzahar::Domains();
  return i >= 0 && i < static_cast<int>(d.size()) ? d[i].ptr : nullptr;
}

ECL_EXPORT int64_t GetMemoryDomainSize(int i)
{
  const auto d = ChimeraAzahar::Domains();
  return i >= 0 && i < static_cast<int>(d.size()) ? d[i].size : 0;
}

ECL_EXPORT int GetMemoryDomainWritable(int i)
{
  return i >= 0 && i < GetMemoryDomainCount() ? 1 : 0;
}

// Save data: taken fresh when the count is asked for, handed out by index.
ECL_EXPORT int32_t GetSaveDataFileCount(void)
{
  g_saves = ChimeraAzahar::ExportSaveData();
  return static_cast<int32_t>(g_saves.size());
}

ECL_EXPORT const char* GetSaveDataFileName(int32_t i)
{
  return i >= 0 && i < static_cast<int32_t>(g_saves.size()) ? g_saves[i].name.c_str() : "";
}

ECL_EXPORT int64_t GetSaveDataFileSize(int32_t i)
{
  return i >= 0 && i < static_cast<int32_t>(g_saves.size()) ? static_cast<int64_t>(g_saves[i].bytes.size()) : 0;
}

ECL_EXPORT const uint8_t* GetSaveDataFileBuffer(int32_t i)
{
  return i >= 0 && i < static_cast<int32_t>(g_saves.size()) ? g_saves[i].bytes.data() : nullptr;
}

}  // extern "C"
