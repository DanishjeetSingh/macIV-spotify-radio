// The wheels' game side: runs on the game's own thread, in the runtime's pad
// hook (each XInputGetState of the player's pad), so it can call the game's
// script commands ("natives", the same ones missions use) safely between
// frames, and change what the game reads from the pad.
//
// GTA IV 1.0.8.0 (every address checked in the disassembly):
//   Natives are registered by hash at startup (0x625620: push handler, push
//   hash); the hashes are 1.0.8.0's own (Zolika1351's iv-sdk NativeHashes.h),
//   and each handler takes the script call context {u32* ret, argc, u32* args,
//   vector fix-ups}. The handlers below come from that table.
//   The player's radio is the entity at 0x1171F48: +0x74 the station playing
//   (0xFF off), +0x6C its state (0 off, 3 turning off), +0x7C the last
//   station, +0x80 a retune request (0xFE none; RETUNE_RADIO_TO_STATION_INDEX
//   writes it), +0x84/+0x89 set while the car's radio takes input, +0x28 the
//   audio entity whose b[+0xD8B] mutes it. Turning it off and on is what the
//   game's own radio input does (0x80ECF0): off = 0x894F10(0), +0x6C = 3,
//   b[0x1171F40] = 0, mute; on = +0x74 = station, +0x6C = 1, unmute.
//   The radio HUD's stations: 0..0x893E40() - 1 (the last one is locked until
//   a script unlocks it); GET_RADIO_NAME(i) is its text label.
//   The player: index d[0xF2E0B4] (-1 none), info [0x1100498 + 4 * index],
//   its ped at +0x58C (read before calling natives that would not check).

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstring>
#include <dlfcn.h>
#include <mutex>
#include <string>
#include <vector>

#include <CoreFoundation/CoreFoundation.h>

#include "runtime/runtime.h"
#include "runtime/hle/kernel32_state.h"
#include "soloist.h"
#include "spotify_tap.h"
#include "wheels.h"

using spotify_radio::Log;
using recomp::gaddr;

namespace wheels {
namespace {

using Clock = std::chrono::steady_clock;
using wheel_draw::Slice;
using wheel_draw::View;

// ---- The game (GTAIV.exe 1.0.8.0) ------------------------------------------------------------

enum : uint32_t {
  // Native handlers.
  kGetPlayerChar = 0xB38020,
  kIsPlayerPlaying = 0xB36DB0,
  kIsPlayerControlOn = 0xB37A10,
  kIsCharInAnyCar = 0xB456F0,
  kIsCharDead = 0xB45670,
  kIsPauseMenuActive = 0xB58060,
  kIsScreenFadedOut = 0xB5DB60,
  kIsMinigameInProgress = 0xB51270,
  kGetCurrentEpisode = 0xB51060,
  kGetCurrentCharWeapon = 0xB14E50,
  kGetCharWeaponInSlot = 0xB14F00,
  kGetAmmoInClip = 0xB14F30,
  kGetAmmoInCharWeapon = 0xB14F60,
  kSetCurrentCharWeapon = 0xB14BE0,
  kSetTimeScale = 0xB50B30,
  kRetuneRadioToStationIndex = 0x84E350,
  kGetRadioName = 0x84EB30,
  kGetStringFromTextFile = 0xB59500,
  // Game functions (cdecl).
  kHudStationCount = 0x893E40,  // uint ()
  kRadioHudOff = 0x894F10,      // void (char now)
  // Data.
  kPlayerIndex = 0xF2E0B4,
  kPlayerInfos = 0x1100498,
  kInfoPed = 0x58C,
  kRadio = 0x1171F48,
  kRadioActive = 0x1171F40,
};

uint64_t GuestSize() { return recomp::g_proc->mem.size(); }

bool SafeRead32(gaddr va, uint32_t* v) {
  if (va < 0x10000 || va + 4 > GuestSize()) return false;
  mach_vm_size_t got = 0;
  return mach_vm_read_overwrite(mach_task_self(), mach_vm_address_t(recomp::g_proc->mem.base() + va), 4,
                                mach_vm_address_t(v), &got) == KERN_SUCCESS &&
         got == 4;
}
uint32_t S32(gaddr va) {
  uint32_t v = 0;
  return SafeRead32(va, &v) ? v : 0;
}

// Calls natives through a context in guest memory.
class Natives {
 public:
  explicit Natives(recomp::Ctx& c) : c_(c) {
    static gaddr block = recomp::HeapAllocProcess(0x400, true);
    mem_ = block;
  }
  bool ok() const { return mem_ != 0; }
  uint32_t Call(uint32_t handler, std::initializer_list<uint32_t> args) {
    const gaddr ctx = mem_, a = mem_ + 0x60, ret = mem_ + 0xA0;
    uint32_t n = 0;
    for (uint32_t v : args) recomp::Wr32(a + 4 * n++, v);
    recomp::Wr32(ret, 0);
    recomp::Wr32(ctx + 0, uint32_t(ret));
    recomp::Wr32(ctx + 4, n);
    recomp::Wr32(ctx + 8, uint32_t(a));
    recomp::Wr32(ctx + 12, 0);
    recomp::CallGuest(c_, handler, {ctx});
    return recomp::Rd32(ret);
  }
  uint32_t Fn(uint32_t va, std::initializer_list<uint64_t> args) { return uint32_t(recomp::CallGuest(c_, va, args)); }
  // Out-parameter k (an int the native writes).
  uint32_t Out(int k) const { return uint32_t(mem_ + 0xB0 + 4 * k); }
  uint32_t Get(int k) const { return recomp::Rd32(Out(k)); }

 private:
  recomp::Ctx& c_;
  gaddr mem_ = 0;
};

uint32_t FloatBits(float f) {
  uint32_t u;
  std::memcpy(&u, &f, 4);
  return u;
}

struct Player {
  uint32_t index = 0, ped = 0;  // script handles
  bool ok = false;
};

Player GetPlayer(Natives& n) {
  Player p;
  const uint32_t index = S32(kPlayerIndex);
  if (index > 31) return p;
  const uint32_t info = S32(kPlayerInfos + 4 * index);
  if (!info || !S32(info + kInfoPed)) return p;
  p.index = index;
  n.Call(kGetPlayerChar, {index, n.Out(0)});
  p.ped = n.Get(0);
  p.ok = p.ped != 0;
  return p;
}

// Where a wheel may open: playing, in control, no menu or fade.
bool Free(Natives& n, const Player& p) {
  return p.ok && !n.Call(kIsPauseMenuActive, {}) && !n.Call(kIsScreenFadedOut, {}) &&
         n.Call(kIsPlayerPlaying, {p.index}) && n.Call(kIsPlayerControlOn, {p.index}) &&
         !n.Call(kIsMinigameInProgress, {}) && !n.Call(kIsCharDead, {p.ped});
}

bool InCar(Natives& n, const Player& p) { return n.Call(kIsCharInAnyCar, {p.ped}) != 0; }

bool RadioTakesInput() {
  uint32_t v = 0;
  return SafeRead32(kRadio + 0x84, &v) && (v & 0xFF) && SafeRead32(kRadio + 0x88, &v) && ((v >> 8) & 0xFF);
}

// ---- Weapons ----------------------------------------------------------------------------------

// The wheel's nine wedges are the game's weapon slots, clockwise from the top.
const char* const kSlotNames[9] = {"Unarmed", "Melee", "Handgun", "Shotgun", "SMG",
                                   "Rifle",   "Sniper", "Heavy",  "Thrown"};

struct WeaponName {
  int episode;  // -1 any
  int type;
  const char* name;
  const char* icon;
};
const WeaponName kWeapons[] = {
    {-1, 0, "Unarmed", "fist_icon"},
    {-1, 1, "Baseball Bat", "w_bat"},
    {-1, 2, "Pool Cue", "w_e1_cue"},
    {-1, 3, "Knife", "w_knife"},
    {-1, 4, "Grenades", "w_grenade"},
    {-1, 5, "Molotov Cocktails", "w_molotov"},
    {-1, 7, "Pistol", "w_glock"},
    {-1, 9, "Combat Pistol", "w_eagle"},
    {-1, 10, "Pump Shotgun", "w_shotgun"},
    {-1, 11, "Combat Shotgun", "w_pumpshot"},
    {-1, 12, "Micro SMG", "w_uzi"},
    {-1, 13, "SMG", "w_mp5"},
    {-1, 14, "Assault Rifle", "w_ak47"},
    {-1, 15, "Carbine Rifle", "w_m4"},
    {-1, 16, "Combat Sniper", "w_psg1"},
    {-1, 17, "Sniper Rifle", "w_rifle"},
    {-1, 18, "RPG", "rpg"},
    {-1, 20, "Minigun", ""},
    // The Lost and Damned (EPISODIC_n is 20 + n).
    {1, 21, "Grenade Launcher", "w_e1_glauncher"},
    {1, 22, "Assault Shotgun", "w_e1_sweeper"},
    {1, 24, "Broken Pool Cue", "w_e1_cuehalf"},
    {1, 25, "Pipe Bombs", "w_e1_pipebomb"},
    {1, 26, "Sawn-off Shotgun", "w_e1_sawnoff"},
    {1, 27, "Automatic 9mm", "w_e1_cz75"},
    // The Ballad of Gay Tony.
    {2, 21, "Grenade Launcher", "w_e2_glauncher"},
    {2, 25, "Grenades", "w_grenade"},
    {2, 29, ".44 Pistol", "w_e2_44amag"},
    {2, 30, "Explosive Shotgun", "w_e2_aa12_exp"},
    {2, 31, "Assault Shotgun", "w_e2_aa12"},
    {2, 32, "Assault SMG", "w_e2_p90"},
    {2, 33, "Gold SMG", "w_e2_uzi"},
    {2, 34, "Advanced MG", "w_e2_m249"},
    {2, 35, "Advanced Sniper", "w_e2_dsr1"},
    {2, 36, "Sticky Bombs", "w_e2_stickybomb"},
};

const WeaponName* Weapon(int episode, int type) {
  for (const auto& w : kWeapons)
    if (w.type == type && w.episode == episode) return &w;
  for (const auto& w : kWeapons)
    if (w.type == type && w.episode < 0) return &w;
  return nullptr;
}

struct Loadout {
  int weapon[9] = {};    // per wedge (0: none, or unarmed for wedge 0)
  bool has[9] = {};
  std::string ammo[9];
  int held_weapon = 0;
  int held = 0;          // wedge
};

Loadout ReadLoadout(Natives& n, const Player& p, int episode, View* v) {
  Loadout l;
  n.Call(kGetCurrentCharWeapon, {p.ped, n.Out(0)});
  l.held_weapon = int(n.Get(0));
  l.has[0] = true;
  for (int s = 1; s < 9; s++) {
    n.Call(kGetCharWeaponInSlot, {p.ped, uint32_t(s), n.Out(0), n.Out(1), n.Out(2)});
    const int w = int(n.Get(0));
    const int ammo = int(n.Get(1));
    if (w <= 0 || w > 60) continue;
    l.weapon[s] = w;
    l.has[s] = s == 1 || ammo > 0;  // melee needs none
    if (s >= 2 && s <= 7) {
      n.Call(kGetAmmoInClip, {p.ped, uint32_t(w), n.Out(3)});
      n.Call(kGetAmmoInCharWeapon, {p.ped, uint32_t(w), n.Out(4)});
      const int clip = int(n.Get(3)), total = int(n.Get(4));
      if (total > 0) l.ammo[s] = std::to_string(std::max(0, total - clip)) + " / " + std::to_string(clip);
    } else if (s == 8 && ammo > 0) {
      l.ammo[s] = std::to_string(ammo);
    }
  }
  for (int s = 0; s < 9; s++)
    if (l.has[s] && l.weapon[s] == l.held_weapon) l.held = s;
  if (v) {
    v->kind = wheel_draw::kWeapons;
    v->episode = episode;
    v->slices.clear();
    for (int s = 0; s < 9; s++) {
      Slice sl;
      sl.group = kSlotNames[s];
      if (const WeaponName* w = Weapon(episode, l.weapon[s]); w && l.has[s]) {
        sl.label = w->name;
        sl.icon = w->icon;
      } else if (l.has[s]) {
        sl.label = kSlotNames[s];
      }
      sl.ammo = l.ammo[s];
      sl.empty = !l.has[s];
      v->slices.push_back(sl);
    }
    v->held = l.held;
  }
  return l;
}

// ---- Radio ------------------------------------------------------------------------------------

struct Station {
  uint32_t index;
  std::string name, icon;
  bool user = false;  // Independence FM (the Spotify station)
};

std::vector<Station> g_stations;  // read once per wheel opening

std::string GuestString(uint32_t va) {
  if (!va) return "";
  std::string s;
  for (int i = 0; i < 128; i++) {
    uint32_t w;
    if (!SafeRead32((va + i) & ~3u, &w)) break;
    const char ch = char(w >> (8 * ((va + i) & 3)));
    if (!ch) break;
    s += ch;
  }
  return s;
}

std::string Lower(std::string s) {
  for (char& ch : s) ch = char(std::tolower(static_cast<unsigned char>(ch)));
  return s;
}

// The logo texture for a station's label (the radio HUD's _col textures).
std::string LogoFor(const std::string& label, const std::string& display) {
  struct Alias {
    const char* has;
    const char* icon;
  };
  static const Alias kAliases[] = {
      {"vibe", "thevibe_col"},       {"rock", "lrr_col"},          {"journey", "thejourney_col"},
      {"massive", "massiveb_col"},   {"k109", "k109_col"},         {"wktt", "wktt_col"},
      {"we know the truth", "wktt_col"},
      {"hardcore", "lchc_col"},      {"lchc", "lchc_col"},         {"beat", "beat_col"},
      {"broker", "radiobroker_col"}, {"vladivostok", "vladivostok_col"},
      {"independence", "independence_col"}, {"fusion", "fusion_col"}, {"electro", "electrochoc_col"},
      {"san juan", "sanjuan_col"},   {"sanjuan", "sanjuan_col"},   {"classics", "theclassics_col"},
      {"integrity", "integrity_col"}, {"jazz", "jnr_col"},         {"jnr", "jnr_col"},
      {"tuff", "tuffgong_col"},      {"public", "plr_col"},        {"plr", "plr_col"},
      {"if99", "if99_col"},          {"if 99", "if99_col"},        {"international funk", "if99_col"},
      {"vice", "vicecityfm_col"},
      {"ramjam", "ramjamfm_col"},    {"ram jam", "ramjamfm_col"},  {"self", "selfactualizationfm_col"},
  };
  const std::string a = Lower(label) + " " + Lower(display);
  for (const auto& al : kAliases)
    if (a.find(al.has) != std::string::npos) return al.icon;
  return "";
}

void ReadStations(Natives& n) {
  g_stations.clear();
  const uint32_t count = n.Fn(kHudStationCount, {});
  // The stations themselves: [[0x112E068]], b[0x112DFD6] of them.
  const uint32_t array = S32(0x112E068), all = (S32(0x112DFD4) >> 16) & 0xFF;
  for (uint32_t i = 0; i < count && i < 40; i++) {
    Station st;
    st.index = i;
    const std::string label = GuestString(n.Call(kGetRadioName, {i}));
    std::string display;
    if (!label.empty()) {
      // GET_STRING_FROM_TEXT_FILE takes the label's address: copy it to guest memory.
      const uint32_t buf = n.Out(16);
      for (size_t k = 0; k <= label.size() && k < 60; k++) recomp::Wr8(buf + k, k < label.size() ? label[k] : 0);
      display = GuestString(n.Call(kGetStringFromTextFile, {buf}));
    }
    st.name = !display.empty() && display.find("NULL") == std::string::npos ? display : label;
    st.icon = LogoFor(label, st.name);
    if (array && i < all) {
      const uint32_t station = S32(array + 4 * i);
      uint32_t w = 0;
      if (station && SafeRead32(station + 0x1930, &w)) st.user = (w & 0xFF) != 0;
    }
    g_stations.push_back(st);
  }
  // Always pin Independence FM (Spotify) first so it sits at 1 o'clock on Page 1.
  std::stable_partition(g_stations.begin(), g_stations.end(), [](const Station& s) { return s.user; });
}

uint32_t RadioStation() {
  const uint32_t st = S32(kRadio + 0x74), state = S32(kRadio + 0x6C);
  return st == 0xFF || state == 0 || state == 3 ? 0xFF : st;
}

bool OnUserStation() {
  const uint32_t playing = RadioStation();
  if (playing == 0xFF) return false;
  const uint32_t array = S32(0x112E068), all = (S32(0x112DFD4) >> 16) & 0xFF;
  if (!array || playing >= all) return false;
  const uint32_t st = S32(array + 4 * playing);
  uint32_t w = 0;
  return st && SafeRead32(st + 0x1930, &w) && (w & 0xFF) != 0;
}

void RadioOff(Natives& n) {
  const uint32_t audio = S32(kRadio + 0x28);
  if (!audio) return;
  n.Fn(kRadioHudOff, {0});
  recomp::Wr32(kRadio + 0x6C, 3);
  recomp::Wr8(kRadioActive, 0);
  recomp::Wr8(audio + 0xD8B, 1);
}

void RadioTune(Natives& n, uint32_t index) {
  if (RadioStation() != 0xFF) {
    n.Call(kRetuneRadioToStationIndex, {index});
    return;
  }
  const uint32_t audio = S32(kRadio + 0x28);
  if (!audio) return;
  recomp::Wr32(kRadio + 0x7C, index);
  recomp::Wr32(kRadio + 0x74, index);
  recomp::Wr32(kRadio + 0x6C, 1);
  recomp::Wr8(audio + 0xD8B, 0);
}

constexpr int kPerPage = 12;  // Liberty Loadout's RadioStationsPerPage

int Pages() { return std::max(1, int((g_stations.size() + kPerPage - 1) / kPerPage)); }
int PerPage() { return int((g_stations.size() + Pages() - 1) / Pages()); }

// The wedges of page `page`: OFF, then its stations. -1 is OFF.
std::vector<int> PageStations(int page) {
  std::vector<int> v{-1};
  const int per = PerPage();
  for (int i = page * per; i < std::min(int(g_stations.size()), (page + 1) * per); i++) v.push_back(i);
  return v;
}

std::string NowPlaying(const Station& st) {
  if (!st.user) return "";
  const soloist::State s = soloist::Get();
  if (s.track.title.empty()) return "";
  return s.track.artist.empty() ? s.track.title : s.track.artist + " - " + s.track.title;
}

// ---- The state machine (game thread) -----------------------------------------------------------

constexpr auto kHold = std::chrono::milliseconds(180);      // snappy unified L1 hold threshold
constexpr auto kTap = std::chrono::milliseconds(110);       // a tap passed on to the game (on foot)
constexpr auto kDoubleTap = std::chrono::milliseconds(350); // double-tap & hold L1 in car = drive-by shoot
constexpr auto kPreview = std::chrono::milliseconds(1500);  // RadioPreviewDelayMs
constexpr float kWeaponSlowMo = 0.20f, kRadioSlowMo = 0.25f;  // GTA V slow-mo while choosing
// Unified L1 controls: Hold L1 on foot = Weapon Wheel, Hold L1 in car = Radio Wheel
// (double-tap & hold L1 in car = drive-by shooting). In a car, D-pad Left/Right
// taps immediately skip Spotify tracks (Prev / Next) instead of changing stations.
constexpr uint16_t kL1 = 0x0100, kR1 = 0x0200, kDpadLeft = 0x0004, kDpadRight = 0x0008;

enum class Source { kNone, kPad, kKeyboard };
enum class Phase { kClosed, kPending, kOpen };

struct State {
  Phase phase = Phase::kClosed;
  wheel_draw::Kind kind = wheel_draw::kWeapons;
  Source source = Source::kNone;
  Clock::time_point pressed{}, hovered_at{}, checked{};
  uint16_t prev_buttons = 0;
  bool prev_tab = false;
  uint16_t tap_bits = 0;
  Clock::time_point tap_until{};
  float cx = 0, cy = 0;  // keyboard: the virtual cursor (mouse)
  int hovered = -1;
  int page = 0;
  bool rb_prev = false, lb_prev = false;
  bool dpad_l_prev = false, dpad_r_prev = false;
  bool dpad_car_suppress = false;
  bool driveby_pass = false;
  Clock::time_point last_car_l1_tap{};
  int episode = 0;
  Loadout loadout;
  View view;
  int last_armed = 0;    // keyboard tap: back to this weapon
  bool slowed = false;
  bool previewed = false;
  uint32_t preview_station = 0xFF;
  pthread_t thread{};
  bool have_thread = false;
};

State g;
std::atomic<bool> g_tab{false};
std::atomic<bool> g_blocked{false};
std::atomic<int> g_wheel{0};
std::atomic<bool> g_takes_mouse{false};
std::mutex g_mouse_mu;
float g_mdx = 0, g_mdy = 0;
bool g_enabled = true;

void SlowMo(Natives& n, bool on, float scale) {
  if (on == g.slowed) return;
  g.slowed = on;
  n.Call(kSetTimeScale, {FloatBits(on ? scale : 1.0f)});
}

// The wedge an aim vector (x right, y up) points at; -1 in the dead zone.
int Aim(float x, float y, float dead, int n) {
  if (n <= 0 || std::hypot(x, y) < dead) return -1;
  double cw = std::atan2(x, y);  // clockwise from the top
  if (cw < 0) cw += 2 * M_PI;
  return int(std::floor(cw / (2 * M_PI) * n + 0.5)) % n;
}

void BuildRadioView() {
  View& v = g.view;
  v.kind = wheel_draw::kRadio;
  v.episode = g.episode;
  v.slices.clear();
  v.page = g.page;
  v.pages = Pages();
  const uint32_t playing = RadioStation();
  v.held = -1;
  v.now_playing.clear();
  const std::vector<int> ids = PageStations(g.page);
  for (size_t k = 0; k < ids.size(); k++) {
    Slice s;
    if (ids[k] < 0) {
      s.label = "Radio Off";
      s.icon = "radio_off";
      if (playing == 0xFF) v.held = int(k);
    } else {
      const Station& st = g_stations[size_t(ids[k])];
      s.label = st.name;
      s.icon = st.icon;
      if (st.index == playing) {
        v.held = int(k);
        v.now_playing = NowPlaying(st);
      }
    }
    v.slices.push_back(s);
  }
}

int StationAt(int wedge) {
  const std::vector<int> ids = PageStations(g.page);
  return wedge >= 0 && wedge < int(ids.size()) ? ids[size_t(wedge)] : -2;
}

void Open(Natives& n, const Player& p, wheel_draw::Kind kind) {
  g.phase = Phase::kOpen;
  g.kind = kind;
  g.episode = int(n.Call(kGetCurrentEpisode, {}));
  g.cx = g.cy = 0;
  {
    std::lock_guard<std::mutex> l(g_mouse_mu);
    g_mdx = g_mdy = 0;
  }
  g_takes_mouse.store(g.source == Source::kKeyboard);
  g_wheel.store(0);
  g.rb_prev = (g.prev_buttons & kR1) != 0;
  g.lb_prev = (g.prev_buttons & kL1) != 0;
  g.dpad_l_prev = (g.prev_buttons & kDpadLeft) != 0;
  g.dpad_r_prev = (g.prev_buttons & kDpadRight) != 0;
  g.previewed = false;
  g.hovered_at = Clock::now();
  if (kind == wheel_draw::kWeapons) {
    g.loadout = ReadLoadout(n, p, g.episode, &g.view);
    g.hovered = g.loadout.held;
    g.view.hovered = g.hovered;
    SlowMo(n, true, kWeaponSlowMo);
  } else {
    ReadStations(n);
    const uint32_t playing = RadioStation();
    g.page = 0;
    if (playing != 0xFF)
      for (size_t i = 0; i < g_stations.size(); i++)
        if (g_stations[i].index == playing) g.page = int(i) / PerPage();
    g.preview_station = playing;
    BuildRadioView();
    g.hovered = g.view.held;
    g.view.hovered = g.hovered;
    SlowMo(n, true, kRadioSlowMo);
    static bool logged = false;
    if (!logged) {
      logged = true;
      std::string list;
      for (const Station& st : g_stations) list += " [" + st.name + "|" + st.icon + (st.user ? "|user" : "") + "]";
      Log("wheels: %zu stations:%s\n", g_stations.size(), list.c_str());
    }
  }
  ShowView(g.view);
}

void Close(Natives& n, bool pick) {
  if (pick && g.hovered >= 0) {
    if (g.kind == wheel_draw::kWeapons) {
      Player p = GetPlayer(n);
      const int s = g.hovered;
      if (p.ok && s < 9 && g.loadout.has[s]) {
        const int w = s == 0 ? 0 : g.loadout.weapon[s];
        if (w != g.loadout.held_weapon) n.Call(kSetCurrentCharWeapon, {p.ped, uint32_t(w), 1});
      }
    } else {
      const int id = StationAt(g.hovered);
      if (id == -1) {
        if (RadioStation() != 0xFF) RadioOff(n);
      } else if (id >= 0 && g_stations[size_t(id)].index != RadioStation()) {
        RadioTune(n, g_stations[size_t(id)].index);
      }
    }
  }
  SlowMo(n, false, 1);
  g.phase = Phase::kClosed;
  g.source = Source::kNone;
  g_takes_mouse.store(false);
  HideView();
}

// A tap (pressed and let go before the hold time) on the keyboard: back to
// unarmed or the last weapon; in a car, the radio off or back on.
void KeyboardTap(Natives& n, const Player& p) {
  if (!p.ok || !Free(n, p)) return;
  if (InCar(n, p)) {
    if (!RadioTakesInput()) return;
    if (RadioStation() != 0xFF) RadioOff(n);
    else RadioTune(n, S32(kRadio + 0x7C));
    return;
  }
  n.Call(kGetCurrentCharWeapon, {p.ped, n.Out(0)});
  const int held = int(n.Get(0));
  if (held != 0) {
    g.last_armed = held;
    n.Call(kSetCurrentCharWeapon, {p.ped, 0, 1});
  } else if (g.last_armed) {
    n.Call(kSetCurrentCharWeapon, {p.ped, uint32_t(g.last_armed), 1});
  }
}

void Hook(void* vctx, uint8_t* pad) {
  if (!g_enabled) return;
  // Only the thread that polls first (the game's own); never re-entered.
  if (!g.have_thread) {
    g.thread = pthread_self();
    g.have_thread = true;
    Log("wheels: on the game's pad thread (main thread: %s)\n", pthread_main_np() ? "yes" : "no");
  } else if (!pthread_equal(g.thread, pthread_self())) {
    return;
  }
  static bool busy = false;
  if (busy) return;
  busy = true;
  Natives n(*static_cast<recomp::Ctx*>(vctx));
  if (!n.ok()) {
    busy = false;
    return;
  }
  const auto now = Clock::now();
  uint16_t buttons = 0;
  float rx = 0, ry = 0;
  if (pad) {
    std::memcpy(&buttons, pad, 2);
    int16_t sx, sy;
    std::memcpy(&sx, pad + 8, 2);
    std::memcpy(&sy, pad + 10, 2);
    rx = sx / 32767.0f;
    ry = sy / 32767.0f;
  }
  const bool tab = g_tab.load();
  if (g_blocked.load(std::memory_order_acquire)) {
    if (g.phase == Phase::kOpen) {
      Close(n, false);
    } else if (g.phase == Phase::kPending) {
      g.phase = Phase::kClosed;
      g.source = Source::kNone;
    }
    g.tap_bits = 0;
    g.dpad_car_suppress = false;
    g.driveby_pass = false;
    g.prev_buttons = buttons;
    g.prev_tab = tab;
    busy = false;
    return;
  }
  const uint16_t pressed = buttons & ~g.prev_buttons;
  const bool tab_pressed = tab && !g.prev_tab;
  g.prev_buttons = buttons;
  g.prev_tab = tab;
  uint16_t hide = 0;  // buttons the game must not see this time

  if (g.driveby_pass) {
    if (!(buttons & kL1)) g.driveby_pass = false;
  }

  // The wheel's own button for the source that opened it (or is opening it).
  auto button_down = [&]() {
    if (g.source == Source::kKeyboard) return tab;
    return (buttons & kL1) != 0;
  };

  switch (g.phase) {
    case Phase::kClosed: {
      // In a vehicle: single press of D-pad Left / Right skips Spotify tracks
      // immediately (no long hold, no GTA IV radio station cycling).
      if (!(buttons & (kDpadLeft | kDpadRight))) {
        g.dpad_car_suppress = false;
      }
      if (pressed & (kDpadLeft | kDpadRight)) {
        Player p = GetPlayer(n);
        if (Free(n, p) && InCar(n, p) && RadioTakesInput()) {
          g.dpad_car_suppress = true;
          if (OnUserStation()) {
            spotify_radio::NoteUserPaused(false);
            if (pressed & kDpadLeft) soloist::Prev();
            else if (pressed & kDpadRight) soloist::Next();
          }
        }
      }
      if (g.dpad_car_suppress && (buttons & (kDpadLeft | kDpadRight))) {
        hide |= kDpadLeft | kDpadRight;
      }

      Source src = Source::kNone;
      if (tab_pressed) {
        src = Source::kKeyboard;
      } else if ((pressed & kL1) && !g.driveby_pass) {
        src = Source::kPad;
      }
      if (src == Source::kNone) break;
      Player p = GetPlayer(n);
      if (!Free(n, p)) break;
      const bool car = InCar(n, p);
      if (src == Source::kPad && car) {
        // Double-tap & hold L1 in a car passes L1 to GTA IV for drive-by shooting.
        if (g.last_car_l1_tap != Clock::time_point{} && (now - g.last_car_l1_tap) <= kDoubleTap) {
          g.last_car_l1_tap = {};
          g.driveby_pass = true;
          break;
        }
      }
      const wheel_draw::Kind kind = car ? wheel_draw::kRadio : wheel_draw::kWeapons;
      if (kind == wheel_draw::kRadio && !RadioTakesInput()) break;
      g.phase = Phase::kPending;
      g.kind = kind;
      g.source = src;
      g.pressed = now;
      if (src == Source::kPad) hide |= kL1;
      break;
    }
    case Phase::kPending: {
      const uint16_t own = g.source == Source::kPad ? kL1 : 0;
      if (button_down()) {
        hide |= own;
        if (now - g.pressed >= kHold) {
          Player p = GetPlayer(n);
          if (Free(n, p) && (g.kind == wheel_draw::kWeapons) != InCar(n, p)) Open(n, p, g.kind);
          else g.phase = Phase::kClosed;
        }
      } else {
        // Released before the hold time: on foot pass L1 tap to GTA IV (context/pickup);
        // in a car suppress L1 tap so you never accidentally fire a shot (double-tap & hold
        // L1 still lets you shoot drive-by whenever you want).
        g.phase = Phase::kClosed;
        if (g.source == Source::kPad) {
          if (g.kind == wheel_draw::kWeapons) {
            g.tap_bits = kL1;
            g.tap_until = now + kTap;
          } else {
            g.last_car_l1_tap = now;
          }
        } else {
          KeyboardTap(n, GetPlayer(n));
        }
        g.source = Source::kNone;
      }
      break;
    }
    case Phase::kOpen: {
      const uint16_t own = g.source == Source::kPad ? kL1 : 0;
      hide |= own;
      // Still allowed? (A cutscene, a menu, death or getting in a car closes it.)
      if (now - g.checked > std::chrono::milliseconds(100)) {
        g.checked = now;
        Player p = GetPlayer(n);
        if (!Free(n, p) || (g.kind == wheel_draw::kWeapons) == InCar(n, p)) {
          Close(n, false);
          break;
        }
      }
      if (!button_down()) {
        Close(n, true);
        break;
      }
      // Keep slow-mo active in case a game/mission tick resets time scale mid-wheel.
      n.Call(kSetTimeScale, {FloatBits(g.kind == wheel_draw::kWeapons ? kWeaponSlowMo : kRadioSlowMo)});
      const int count = int(g.view.slices.size());
      int aim = -1;
      if (g.source == Source::kPad) {
        aim = Aim(rx, ry, 0.5f, count);
        if (pad) std::memset(pad + 8, 0, 4);  // the right stick is the wheel's
        if (g.kind == wheel_draw::kWeapons && pad) {
          pad[2] = pad[3] = 0;  // no shooting meanwhile
          hide |= kR1;          // no accidental cover snap
        }
      } else {
        float dx, dy;
        {
          std::lock_guard<std::mutex> l(g_mouse_mu);
          dx = g_mdx, dy = g_mdy;
          g_mdx = g_mdy = 0;
        }
        g.cx += dx;
        g.cy -= dy;  // screen y is down
        const float r = std::hypot(g.cx, g.cy), lim = 160;
        if (r > lim) g.cx *= lim / r, g.cy *= lim / r;
        aim = Aim(g.cx, g.cy, 40, count);
      }
      bool changed = false;
      if (aim >= 0 && aim != g.hovered) {
        g.hovered = aim;
        g.hovered_at = now;
        g.previewed = false;
        changed = true;
      }
      if (g.kind == wheel_draw::kRadio) {
        // Pages: R1 (or D-pad Left/Right) while holding L1; mouse wheel on keyboard.
        int dir = g_wheel.exchange(0);
        if (pad) {
          const bool rb = (buttons & kR1) != 0;
          const bool dl = (buttons & kDpadLeft) != 0;
          const bool dr = (buttons & kDpadRight) != 0;
          if ((rb && !g.rb_prev) || (dr && !g.dpad_r_prev)) dir = 1;
          if (dl && !g.dpad_l_prev) dir = -1;
          g.rb_prev = rb;
          g.dpad_l_prev = dl;
          g.dpad_r_prev = dr;
          hide |= kL1 | kR1 | kDpadLeft | kDpadRight;
        }
        if (dir && Pages() > 1) {
          g.page = (g.page + dir + Pages()) % Pages();
          BuildRadioView();
          g.hovered = std::min(g.hovered, int(g.view.slices.size()) - 1);
          g.hovered_at = now;
          g.previewed = false;
          changed = true;
        }
        // Rest on a station to hear it while the wheel stays open.
        if (!g.previewed && g.hovered >= 0 && now - g.hovered_at >= kPreview) {
          g.previewed = true;
          const int id = StationAt(g.hovered);
          if (id >= 0 && g_stations[size_t(id)].index != RadioStation()) {
            RadioTune(n, g_stations[size_t(id)].index);
            changed = true;
          }
        }
        // The song line follows the player.
        static Clock::time_point refreshed{};
        if (now - refreshed > std::chrono::milliseconds(500)) {
          refreshed = now;
          const std::string before = g.view.now_playing;
          const int held_before = g.view.held;
          BuildRadioView();
          if (g.view.now_playing != before || g.view.held != held_before) changed = true;
        }
      }
      if (changed) {
        g.view.hovered = g.hovered;
        ShowView(g.view);
      }
      break;
    }
  }
  // A tap being passed on: the button pressed for a moment, then let go.
  if (pad) {
    uint16_t out;
    std::memcpy(&out, pad, 2);
    out &= ~hide;
    if (g.tap_bits && now < g.tap_until) out |= g.tap_bits;
    else g.tap_bits = 0;
    std::memcpy(pad, &out, 2);
  }
  busy = false;
}

bool LoadEnabled() {
  bool on = true;
  CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
  if (CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("SpotifyRadioWheels"), kCFPreferencesCurrentApplication)) {
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) on = CFBooleanGetValue(CFBooleanRef(v));
    CFRelease(v);
  }
  return on;
}

}  // namespace

void Install() {
  g_enabled = LoadEnabled();
  if (!g_enabled) {
    Log("wheels: off (SpotifyRadioWheels)\n");
    return;
  }
  using SetHook = void (*)(void (*)(void*, uint8_t*));
  auto set = reinterpret_cast<SetHook>(dlsym(RTLD_DEFAULT, "RecompSetPadHook"));
  if (!set) {
    Log("wheels: this runtime has no pad hook (RecompSetPadHook); wheels off\n");
    g_enabled = false;
    return;
  }
  set(&Hook);
  Log("wheels: unified hold L1 (weapon wheel on foot / radio wheel in car, R1 flips pages), D-pad L/R tap = Spotify skip in car\n");
}

void SetBlocked(bool blocked) { g_blocked.store(blocked, std::memory_order_release); }

void KeyTab(bool down) { g_tab.store(down); }

void MouseMove(float dx, float dy) {
  std::lock_guard<std::mutex> l(g_mouse_mu);
  g_mdx += dx;
  g_mdy += dy;
}

void MouseWheel(int dir) { g_wheel.store(dir); }

bool TakesMouse() { return g_takes_mouse.load(); }

}  // namespace wheels
