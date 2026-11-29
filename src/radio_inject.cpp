// Live Spotify written into the car radio's own playback buffers.
//
// How GTA IV plays a user-music track (GTAIV.exe 1.0.8.0; found by static
// analysis, every address below checked in the disassembly):
//
//   CWMStreamReader::Read (0x78C490) pulls samples from the IWMSyncReader
//   -> the UserTrack's temp buffer (interleaved s16)
//   -> deinterleaved (0x789630) into one of the stream slot's two blocks
//      (each ~2.6 s: a 0x800 header, the left plane, the right plane)
//   -> each channel is played by audVoiceSoft voices (vtable 0xD702A0), each
//      with its own 0x20000-byte mono s16 ring ([voice+0x138], 1.37 s) filled
//      half a ring at a time: when the mixer's cursor enters one half, the
//      half it just left is refilled (0x796E40, 0x796B60)
//   -> the software mixer reads the ring at the cursor [[voice+0x130]+0x0C]
//      (bytes; 0x796DF0, 0xC880F0).
//
// Audio handed to the reader is heard ~10 s later, but nothing rewrites the
// part of a ring just ahead of the cursor before the mixer reads it. A writer
// thread keeps the next kLead of every ring playing the station filled with
// the newest captured Spotify audio, and the game mixes it like any radio
// audio (its volume, the car, pause, ducking).
//
// Finding the rings: the reader's call site has the UserTrack at [esp+0x24]
// and the CWMStreamReader in edi; the stream slot ([0x10EE470] array,
// [0x10EE47C] entries of 0xA0) whose [+0x94] is that UserTrack; the voices in
// use ([[0x10EE42C]] pool, [[0x10EE42C]+0x28] entries of 0x4F0, a byte each at
// [[0x10EE42C]+4] with 0x80 set when free) whose vtable is 0xD702A0 and whose
// [+0x10] is that slot (the car radio uses four: two per channel). A voice's
// channel: where its wave ([voice+0x14]) points in the slot's block.
//
// The game frees a voice's ring when the voice stops (0x796260), on its own
// threads, without a lock this code could take. So everything is checked
// before use and the voice again right before each copy; a copy is at most
// kMaxPass long.

#include "radio_inject.h"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "runtime/runtime.h"
#include "spotify_tap.h"

namespace radio_inject {
namespace {

using recomp::gaddr;
using Clock = std::chrono::steady_clock;
using spotify_radio::kRate;
using spotify_radio::Log;

constexpr int64_t kLead = kRate * 200 / 1000;     // written this far ahead of the cursor
constexpr int64_t kSafety = kRate * 30 / 1000;    // and this far behind the capture
constexpr int64_t kGuard = kRate * 40 / 1000;     // never closer to the cursor than this
constexpr int64_t kRelock = kRate * 300 / 1000;   // further from live than planned: relock
constexpr int64_t kMaxPass = kRate * 40 / 1000;   // longest copy per voice per pass
// The writer's pace: every kBusyPass while the station plays, else kIdlePass.
// kLead - kGuard (160 ms) leaves room for a late wake-up.
constexpr auto kBusyPass = std::chrono::milliseconds(10), kIdlePass = std::chrono::milliseconds(50);

// The player's vehicle (0x7CD270): player index d[0xF2E0B4] (-1: none), player
// info [0x1100498 + 4*index], its ped at +0x58C; in a vehicle while
// b[ped+0x26C] & 4, the vehicle at [ped+0xB40]. In a vehicle, only the
// vehicle's own radio plays (city and NPC radios wait until you are on foot).
constexpr uint32_t kPlayerIndex = 0x00F2E0B4, kPlayerInfos = 0x01100498;
constexpr uint32_t kInfoPed = 0x58C, kPedFlags = 0x26C, kPedVehicle = 0xB40;

// GTAIV.exe 1.0.8.0.
constexpr uint32_t kReadCallReturn = 0x0078C554;  // after GetNextSample in CWMStreamReader::Read
constexpr uint32_t kSlotArray = 0x010EE470, kSlotCount = 0x010EE47C, kSlotSize = 0xA0;
constexpr uint32_t kSlotUserTrack = 0x94, kSlotSizeA = 0x0C, kSlotSizeB = 0x10;
constexpr uint32_t kSlotBlock0 = 0x80, kSlotBlock1 = 0x84;
constexpr uint32_t kVoicePool = 0x010EE42C, kPoolFlags = 0x04, kPoolCount = 0x28;
constexpr uint32_t kVoiceSize = 0x4F0, kSoftVoiceVtable = 0x00D702A0;
constexpr uint32_t kVoiceSlot = 0x10, kVoiceWave = 0x14, kVoiceSource = 0x130, kVoiceRing = 0x138;
constexpr uint32_t kVoiceHalves = 0x124, kVoiceStartSample = 0x128;
constexpr uint32_t kSourceLength = 0x08, kSourceCursor = 0x0C, kSourceBuffer = 0x1C;
// The help-message box (top left), at 0xF38668. It has two message slots of
// 600 UTF-16 characters, 0x4B8 apart; slot 0 always goes first (0x8AAEC0), and
// the game's ordinary help (missions, tutorials) waits in slot 1 while slot 0
// holds anything. The per-frame update (0x8AC440) fades in whatever the active
// slot holds and fades it out when the slot empties. The flags that would
// make a message expire by itself are set by the game's own show function
// (0x8ABA20), so a message written here has to be taken down here.
constexpr uint32_t kHelpBox = 0x00F38668;
constexpr uint32_t kHelpSlot0 = kHelpBox + 0x9C6, kHelpSlot1 = kHelpSlot0 + 0x4B8;
constexpr uint32_t kHelpState = kHelpBox + 0x9A8;  // 0: idle (0x8AC7FD)
constexpr uint32_t kHelpChars = 600;
constexpr auto kToastTime = std::chrono::seconds(4);

// Radio stations: [[0x112E068]] array of b[0x112DFD6] audRadioStation*, each
// with its index at b[+0x1918]. The user station (Independence FM) has
// b[+0x1930] = 1. b[0xF2E1A0] set (at start; a script native clears it,
// 0x84CDE0 -> 0x7D5A50): the last station is locked, and only count - 1 can be
// tuned (0x7D6BF0). A station's settings (from game.dat16) at [+0x17D0]: name
// hash at +0x0A, genre at +0x12, copied to d[station+0x1904] (0x7D71DC).
constexpr uint32_t kStations = 0x0112E068, kStationCount = 0x0112DFD6, kLastLocked = 0x00F2E1A0;
constexpr uint32_t kStSettings = 0x17D0, kStGenre = 0x1904, kStIndex = 0x1918, kStUser = 0x1930;
constexpr uint32_t kSetHash = 0x0A, kSetGenre = 0x12;
// The city's radios (shops, buildings): game.dat16's ambient emitters, copied
// to 0x117C880 + i*0xD0; each requests the station whose name hash is at
// +0x9E (0x8444F9 -> 0x80EBD0). Count at +0x8230, loaded flag at +0x4A551.
constexpr uint32_t kEmitters = 0x0117C880, kEmitterSize = 0xD0, kEmitterStation = 0x9E;
constexpr uint32_t kEmitterCount = kEmitters + 0x8230, kEmittersLoaded = kEmitters + 0x4A551;
// NPC car radios pick a station of a genre their driver likes (peds.ide, 1-12);
// Independence FM's genre is 13, which no regular driver lists. 9 is shared
// only with Liberty Rock, and is one of the commonest tastes.
constexpr uint8_t kCarGenre = 9;
constexpr int kCityShare = 3;  // one in this many city radios plays the station

uint64_t GuestSize() { return recomp::g_proc->mem.size(); }

// Reads guest memory that may be gone (freed heap, a stale pointer): no fault,
// just false.
bool SafeRead32(gaddr va, uint32_t* v) {
  if (va < 0x10000 || va + 4 > GuestSize()) return false;
  mach_vm_size_t got = 0;
  return mach_vm_read_overwrite(mach_task_self(),
                                mach_vm_address_t(recomp::g_proc->mem.base() + va), 4,
                                mach_vm_address_t(v), &got) == KERN_SUCCESS &&
         got == 4;
}

uint32_t S32(gaddr va) {
  uint32_t v = 0;
  return SafeRead32(va, &v) ? v : 0;
}

// A byte that may not be readable yet (0xFF then).
uint8_t S8(gaddr va) {
  uint32_t v;
  return SafeRead32(va & ~gaddr(3), &v) ? uint8_t(v >> (8 * (va & 3))) : 0xFF;
}

// `count` entries of `size` bytes at `base`, all readable now. The game's slot
// array and voice pool are made once and stay: after this check they are read
// directly.
bool Readable(gaddr base, uint32_t count, uint32_t size) {
  uint32_t v;
  return base >= 0x10000 && count > 0 && base + uint64_t(count) * size <= GuestSize() &&
         SafeRead32(base, &v) && SafeRead32(base + uint64_t(count) * size - 4, &v);
}

// The player is in a vehicle (read safely: peds come and go).
bool InVehicle() {
  const uint32_t index = S32(kPlayerIndex);
  if (index == 0xFFFFFFFFu || index > 31) return false;
  const uint32_t info = S32(kPlayerInfos + 4 * index), ped = info ? S32(info + kInfoPed) : 0;
  return ped && (S32(ped + kPedFlags) & 4) && S32(ped + kPedVehicle);
}

struct Voice {
  gaddr v = 0, src = 0, ring = 0;
  uint32_t index = 0;   // in the pool
  uint32_t len = 0;     // ring bytes
  int ch = 0;           // 0 left, 1 right
  int64_t abs = -1;     // samples played since the voice started, at the cursor
  uint32_t cursor = 0;  // bytes into the ring
  int64_t next = 0;     // next sample (absolute) to write
};

struct Stream {
  std::string track;
  int number = 0;  // N of "Spotify Live N.mp3"
  // Shared with the game's threads.
  std::atomic<uint32_t> user_track{0};
  std::atomic<bool> closed{false}, failed{false}, bad_frame{false}, playing{false};
  std::atomic<uint64_t> first_read{0}, last_read{0};  // ns
  // The writer's own.
  uint32_t slot = 0, flags = 0;
  std::vector<Voice> voices;  // voices[0] is a left one, the reference
  bool writing = false, warned = false;
  Clock::time_point lost_at{};  // writing stopped because the voices changed
  int64_t offset = 0, last_abs = -1;
  Clock::time_point next_lookup{}, moved{}, report{}, unplayed_since{};
  uint64_t written = 0, late = 0, relocks = 0;
};

uint64_t NowNs() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// Never destroyed: the writer still runs while the process exits.
std::mutex& Mu() {
  static auto* m = new std::mutex;
  return *m;
}
std::map<uint32_t, std::shared_ptr<Stream>>& Streams() {
  static auto* m = new std::map<uint32_t, std::shared_ptr<Stream>>;
  return *m;
}
uint32_t g_next_id = 1;

// The playing track closed early: if another one plays within kSkipWindow,
// that was a skip.
constexpr int kTracks = 3;  // Spotify Live 1-3
constexpr auto kSkipWindow = std::chrono::seconds(5);
// Settings -> Audio -> Independence FM Mode (GTAIV.exe 1.0.8.0):
// 0 = Radio (blocks track skipping completely in 0x008CFE40!),
// 1 = Sequential (deterministic 1->2->3 order for Next/Prev), 2 = Shuffle.
constexpr uint32_t kUserMusicMode = 0x010FC33C;
struct Departed {
  int number = 0;
  Clock::time_point when{};
};
std::mutex& SkipMu() {
  static auto* m = new std::mutex;
  return *m;
}
Departed g_departed;

// A stream started playing: if the track before it closed early just now,
// the radio's previous/next button was pressed; skip Spotify the same way.
void Arrived(const Stream& s) {
  if (!InVehicle()) return;  // a city or NPC radio, not your buttons
  Departed d;
  {
    std::lock_guard<std::mutex> l(SkipMu());
    d = g_departed;
    g_departed = {};
  }
  if (!d.number || !s.number || d.number == s.number || Clock::now() - d.when > kSkipWindow) return;
  const int step = ((s.number - d.number) % kTracks + kTracks) % kTracks;
  const int direction = step == 1 ? +1 : -1;
  Log("radio: %s track (Spotify Live %d -> %d)\n", direction > 0 ? "next" : "previous", d.number,
      s.number);
  spotify_radio::SpotifySkip(direction);
}

std::shared_ptr<Stream> Find(uint32_t id) {
  std::lock_guard<std::mutex> l(Mu());
  auto it = Streams().find(id);
  return it == Streams().end() ? nullptr : it->second;
}

// The channel (0 left, 1 right) a wave pointing at `data` plays: where that
// is in the slot's current block (0x800 header, left plane, right plane).
int ChannelOf(uint32_t slot, uint32_t data) {
  const uint32_t a = recomp::Rd32(slot + kSlotSizeA), b = recomp::Rd32(slot + kSlotSizeB);
  if (a <= b || (a - b) / 2 <= 0x800) return -1;
  const uint32_t half = (a - b) / 2, plane = (half - 0x800) / 2;
  for (uint32_t blk : {recomp::Rd32(slot + kSlotBlock0), recomp::Rd32(slot + kSlotBlock1)})
    if (blk && data >= blk + 0x800 && data < blk + half) return data - blk - 0x800 < plane ? 0 : 1;
  return -1;
}

// The slot playing the stream's UserTrack, and the voices in use playing it.
bool FindVoices(Stream& s) {
  const uint32_t user_track = s.user_track.load();
  const uint32_t slots = recomp::Rd32(kSlotArray), nslots = recomp::Rd32(kSlotCount);
  if (nslots > 256 || !Readable(slots, nslots, kSlotSize)) return false;
  s.slot = 0;
  for (uint32_t i = 0; i < nslots && !s.slot; i++)
    if (recomp::Rd32(slots + i * kSlotSize + kSlotUserTrack) == user_track)
      s.slot = slots + i * kSlotSize;
  if (!s.slot) return false;
  const uint32_t pool = recomp::Rd32(kVoicePool);
  if (!Readable(pool, 1, kPoolCount + 4)) return false;
  const uint32_t base = recomp::Rd32(pool), count = recomp::Rd32(pool + kPoolCount);
  s.flags = recomp::Rd32(pool + kPoolFlags);
  if (count > 1024 || !Readable(base, count, kVoiceSize) || !Readable(s.flags & ~3u, (count + 7) / 4, 4))
    return false;
  std::vector<Voice> found;
  for (uint32_t i = 0; i < count; i++) {
    const gaddr v = base + i * kVoiceSize;
    if (recomp::Rd32(v) != kSoftVoiceVtable || recomp::Rd32(v + kVoiceSlot) != s.slot ||
        (recomp::Rd8(s.flags + i) & 0x80))
      continue;
    Voice x;
    x.v = v;
    x.index = i;
    x.src = recomp::Rd32(v + kVoiceSource);
    x.ring = recomp::Rd32(v + kVoiceRing);
    x.len = S32(x.src + kSourceLength);
    x.ch = ChannelOf(s.slot, S32(S32(v + kVoiceWave)));
    uint32_t probe;
    if (x.ch < 0 || S32(x.src + kSourceBuffer) != x.ring || x.len < 0x1000 || x.len > 0x100000 ||
        (x.len & 3) || x.ring < 0x10000 || x.ring + uint64_t(x.len) > GuestSize() ||
        !SafeRead32(x.ring, &probe) || !SafeRead32(x.ring + x.len - 4, &probe))
      continue;
    found.push_back(x);
  }
  std::stable_sort(found.begin(), found.end(), [](const Voice& a, const Voice& b) { return a.ch < b.ch; });
  if (found.empty() || found.front().ch != 0 || found.back().ch != 1) return false;
  s.voices = found;
  s.writing = false;
  if (spotify_radio::Verbose())
    for (const Voice& x : found)
      Log("radio: %s: voice %u (%s), ring %08llX\n", s.track.c_str(), x.index,
          x.ch ? "right" : "left", (unsigned long long)x.ring);
  return true;
}

// Still in use, playing the same slot from the same ring. Read directly: the
// voice pool stays.
bool StillValid(const Stream& s, const Voice& x) {
  return recomp::Rd32(x.v) == kSoftVoiceVtable && recomp::Rd32(x.v + kVoiceSlot) == s.slot &&
         recomp::Rd32(x.v + kVoiceRing) == x.ring && recomp::Rd32(x.v + kVoiceSource) == x.src &&
         !(recomp::Rd8(s.flags + x.index) & 0x80);
}

// Moves the voice's cursor on, as samples since it started (unwrapped).
bool Advance(Voice& x) {
  uint32_t cur;
  if (!SafeRead32(x.src + kSourceCursor, &cur) || cur >= x.len) return false;
  cur &= ~1u;
  if (x.abs < 0) {
    // The game's own count (0x796DF0): rings refilled, plus the cursor. Just
    // after the cursor wraps and before the refill counts it, it is a ring short.
    const uint32_t halves = recomp::Rd32(x.v + kVoiceHalves);
    int64_t bytes = int64_t(halves >> 1) * x.len + cur;
    if ((halves & 1) && cur < x.len / 2) bytes += x.len;
    x.abs = bytes / 2 + int64_t(recomp::Rd32(x.v + kVoiceStartSample));
  } else {
    int64_t d = int64_t(cur) - int64_t(x.cursor);
    if (d < 0) d += x.len;
    if (d > int64_t(x.len) / 2) {  // missed half a ring: count afresh
      x.abs = -1;
      return Advance(x);
    }
    x.abs += d / 2;
  }
  x.cursor = cur;
  return true;
}

// Places a voice relative to the reference one: they play alongside, never
// half a ring apart.
bool Align(Voice& x, const Voice& ref) {
  uint32_t cur;
  if (!SafeRead32(x.src + kSourceCursor, &cur) || cur >= x.len || x.len != ref.len) return false;
  cur &= ~1u;
  int64_t d = int64_t(cur) - int64_t(ref.cursor);
  if (d >= int64_t(ref.len) / 2) d -= ref.len;
  if (d < -int64_t(ref.len) / 2) d += ref.len;
  x.abs = ref.abs + d / 2;
  x.cursor = cur;
  x.next = x.abs + kGuard;
  return true;
}

// Writes the voice's next stretch, up to kLead ahead of its cursor. False: the
// voice is gone.
bool WriteVoice(Stream& s, Voice& x, int64_t w, float gain, std::vector<int16_t>& stereo,
                std::vector<int16_t>& mono) {
  if (x.next < x.abs + kGuard) {
    s.late += uint64_t(x.abs + kGuard - x.next);
    x.next = x.abs + kGuard;
  }
  const int64_t end = std::min({x.abs + kLead, w - 64 - s.offset, x.next + kMaxPass});
  if (end <= x.next) return true;
  const int64_t n = end - x.next;
  stereo.resize(size_t(n) * 2);
  mono.resize(size_t(n));
  spotify_radio::ReadAt(x.next + s.offset, stereo.data(), size_t(n));
  for (int64_t i = 0; i < n; i++) mono[size_t(i)] = spotify_radio::Boost(stereo[size_t(i) * 2 + size_t(x.ch)], gain);
  if (!StillValid(s, x)) return false;
  const int64_t ring_samples = x.len / 2;
  const int64_t at = (int64_t(x.cursor / 2) + (x.next - x.abs)) % ring_samples;
  const int64_t first = std::min(n, ring_samples - at);
  int16_t* ring = reinterpret_cast<int16_t*>(recomp::GPtr(x.ring));
  std::memcpy(ring + at, mono.data(), size_t(first) * 2);
  if (n > first) std::memcpy(ring, mono.data() + first, size_t(n - first) * 2);
  x.next += n;
  if (&x == &s.voices[0]) s.written += uint64_t(n);
  return true;
}

void Lost(Stream& s, const char* why) {
  if (s.writing) {
    if (spotify_radio::Verbose()) Log("radio: %s: %s\n", s.track.c_str(), why);
    s.lost_at = Clock::now();
  }
  // Look for the new voices right away: until then the radio plays silence.
  s.next_lookup = {};
  s.voices.clear();
  s.writing = false;
  s.playing.store(false);
}

void Update(Stream& s, std::vector<int16_t>& stereo, std::vector<int16_t>& mono) {
  const auto now = Clock::now();
  // Playing: still being read, past the first fill. Playing and not
  // written to for 3 s: give the radio the delayed audio instead of silence.
  const uint64_t ns = NowNs(), first = s.first_read.load(), last = s.last_read.load();
  const bool playing = first && ns - last < 3'000'000'000ull && ns - first > 4'000'000'000ull;
  if (s.writing || !playing) s.unplayed_since = {};
  else if (s.unplayed_since == Clock::time_point{}) s.unplayed_since = now;
  const bool failed = s.bad_frame.load() ||
                      (s.unplayed_since != Clock::time_point{} && now - s.unplayed_since > std::chrono::seconds(3));
  if (failed != s.failed.load()) {
    s.failed.store(failed);
    if (failed) Log("radio: %s: cannot write into the radio; it plays Spotify 12 s late\n", s.track.c_str());
  }

  if (s.voices.empty()) {
    if (!s.user_track.load() || now < s.next_lookup) return;
    s.next_lookup = now + std::chrono::milliseconds(100);
    if (!FindVoices(s)) return;
  }
  Voice& L = s.voices[0];
  if (!StillValid(s, L) || !Advance(L)) return Lost(s, "the radio's voices stopped");
  for (size_t i = 1; i < s.voices.size(); i++) {
    Voice& x = s.voices[i];
    if (!StillValid(s, x) || !(x.abs < 0 ? Align(x, L) : Advance(x)))
      return Lost(s, "the radio's voices stopped");
    if (std::llabs(L.abs - x.abs) > kRate / 10) x.abs = -1;  // drifted: align again next pass
  }
  if (L.abs != s.last_abs) {
    s.last_abs = L.abs;
    s.moved = now;
  }
  if (now - s.moved > std::chrono::milliseconds(150)) return;  // paused
  // Only once Spotify is being captured, or the radio would be fed silence
  // it cannot make up later.
  const int64_t w = int64_t(spotify_radio::WritePos());
  if (!spotify_radio::Capturing() || w < kRate) return;
  if (!s.writing) {
    s.offset = w - L.abs - (kLead + kSafety);
    for (Voice& x : s.voices) x.next = x.abs + kGuard;
    s.writing = true;
    s.playing.store(true);
    s.report = now;
    if (s.lost_at != Clock::time_point{} && now - s.lost_at < std::chrono::seconds(5))
      Log("radio: %s: the radio's voices changed; back after %lld ms\n", s.track.c_str(),
          (long long)std::chrono::duration_cast<std::chrono::milliseconds>(now - s.lost_at).count());
    else
      Log("radio: %s: playing Spotify live (%zu voices)\n", s.track.c_str(), s.voices.size());
    s.lost_at = {};
    Arrived(s);
  }
  // Away from the planned distance behind live (the game was paused, the
  // capture stalled or started late): jump back to it.
  const int64_t lag = w - (L.abs + kLead + s.offset);
  if (lag < 0 || lag > kSafety + kRelock) {
    s.offset = w - L.abs - (kLead + kSafety);
    s.relocks++;
  }
  const float gain = spotify_radio::Gain();
  for (Voice& x : s.voices)
    if (x.abs >= 0 && !WriteVoice(s, x, w, gain, stereo, mono)) return Lost(s, "the radio's voices stopped");
  // Every 10 s with SPOTIFY_RADIO_LOG=1; otherwise only when the writer fell
  // behind the radio (a gap you would hear).
  if (now - s.report > std::chrono::seconds(10) &&
      (spotify_radio::Verbose() || s.late > uint64_t(kRate / 50))) {
    s.report = now;
    Log("radio: %s: %.2f s behind Spotify, wrote %.1f s, %.2f s late, %llu relock(s)\n",
        s.track.c_str(), double(w - (L.abs + s.offset)) / kRate, double(s.written) / kRate,
        double(s.late) / kRate, (unsigned long long)s.relocks);
    s.written = s.late = s.relocks = 0;
  } else if (now - s.report > std::chrono::seconds(10)) {
    s.report = now;
    s.written = s.late = s.relocks = 0;
  }
}

// ---- "Now playing" -------------------------------------------------------------------
// When the radio comes on the station, and whenever Spotify moves to another
// song while it is on, the song shows in the help box for a few seconds: only
// when the box is free (never over mission or tutorial help).

// "Artist - Title" as text the game's font can draw: Latin-1, without "~"
// (GTA's markup).
std::u16string ForHud(const std::string& utf8) {
  std::u16string out;
  bool space = false;
  for (size_t i = 0; i < utf8.size() && out.size() < 90;) {
    const unsigned char c = utf8[i];
    uint32_t cp = c;
    int n = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 1;
    if (n > 1) {
      cp = c & (0xFF >> (n + 1));
      for (int k = 1; k < n && i + k < utf8.size(); k++) cp = (cp << 6) | (utf8[i + k] & 0x3F);
    }
    i += n;
    const bool keep = (cp >= 0x20 && cp < 0x7F && cp != '~') || (cp >= 0xA0 && cp <= 0xFF);
    if (!keep || cp == ' ') {
      space = !out.empty();
      continue;
    }
    if (space) out += u' ';
    space = false;
    out += char16_t(cp);
  }
  return out;
}

struct Toast {
  bool on = false;          // the radio was playing the station last pass
  bool due = false;         // a song waits to be shown
  bool up = false;          // our text is in slot 0
  uint64_t version = 0;     // Spotify's song when last shown (or given up)
  std::u16string text;      // what we put there
  Clock::time_point since{}, shown{}, next{};
};

// Nothing in the box: both slots empty, nothing showing or fading. (The text
// last shown stays in its buffer after it fades, so that is not a sign.)
bool HelpIdle() {
  return recomp::Rd16(kHelpSlot0) == 0 && recomp::Rd16(kHelpSlot1) == 0 &&
         recomp::Rd32(kHelpState) == 0;
}

// Takes our text out of slot 0 (if it is still ours): the box fades it out
// and goes on with whatever the game queued meanwhile.
void TakeDown(Toast& t) {
  if (!t.up) return;
  t.up = false;
  for (size_t i = 0; i < t.text.size(); i++)
    if (recomp::Rd16(kHelpSlot0 + 2 * i) != uint16_t(t.text[i])) return;  // the game's now
  recomp::Wr16(kHelpSlot0, 0);  // first: the slot counts as empty from here
  for (size_t i = 1; i <= t.text.size() && i < kHelpChars; i++) recomp::Wr16(kHelpSlot0 + 2 * i, 0);
}

void ShowNowPlaying(Toast& t, bool station_playing) {
  const auto now = Clock::now();
  // Ours goes as soon as the game has something to say, or after kToastTime.
  if (t.up && (recomp::Rd16(kHelpSlot1) != 0 || now - t.shown > kToastTime)) TakeDown(t);
  if (now < t.next) return;
  t.next = now + std::chrono::milliseconds(250);
  uint64_t version;
  const std::string np = spotify_radio::NowPlaying(&version);
  // Your car radio, not a shop's or an NPC's.
  const bool playing = station_playing && InVehicle();
  if (!playing) {
    t.on = t.due = false;
    return;
  }
  if (!t.on || version != t.version) {
    if (!t.due) t.since = now;
    t.due = true;
    t.version = version;
  }
  t.on = true;
  if (!t.due || np.empty() || t.up) return;
  // Only into an idle box; if it stays busy (a mission), let this song go.
  if (!HelpIdle()) {
    if (now - t.since > std::chrono::seconds(8)) t.due = false;
    return;
  }
  t.text = u"Now playing: " + ForHud(np);
  if (t.text.size() >= kHelpChars) t.text.resize(kHelpChars - 1);
  // Everything but the first character, then the first: the box never sees
  // half a string.
  for (size_t i = 1; i < t.text.size(); i++) recomp::Wr16(kHelpSlot0 + 2 * i, uint16_t(t.text[i]));
  recomp::Wr16(kHelpSlot0 + 2 * t.text.size(), 0);
  recomp::Wr16(kHelpSlot0, uint16_t(t.text[0]));
  t.up = true;
  t.shown = now;
  t.due = false;
  if (spotify_radio::Verbose()) Log("radio: showing \"%s\"\n", np.c_str());
}

// ---- The city tunes in ---------------------------------------------------------------
// NPC cars and the city's radios never play Independence FM, by data alone:
// its genre and the emitters' station names. Both are changed here (again
// every few seconds: a radio reset copies the genre back). Spotify then plays
// whenever one of them streams the station near you, as with your own radio.

struct City {
  bool logged = false;
  std::string skipped;  // why the last pass did nothing (logged once per reason)
  Clock::time_point next{};
};

void Skip(City& c, const char* why) {
  if (c.skipped != why) Log("radio: city radios not tuned yet: %s\n", why);
  c.skipped = why;
}

void TuneCity(City& c) {
  const auto now = Clock::now();
  if (now < c.next) return;
  c.next = now + std::chrono::seconds(5);
  // Read safely: this runs from game start, before all of it is loaded.
  const uint32_t list = S32(kStations), n = S8(kStationCount);
  if (!n || n > 64 || !Readable(list, n, 4)) return Skip(c, "the stations are not loaded yet");
  uint32_t user = 0;
  std::vector<uint32_t> hashes;  // the other stations' names
  for (uint32_t i = 0; i < n; i++) {
    const uint32_t st = S32(list + 4 * i), set = st ? S32(st + kStSettings) : 0;
    uint32_t flag;
    if (!set || !SafeRead32(st + kStUser, &flag)) continue;
    if ((flag & 0xFF) == 1) user = st;
    else hashes.push_back(S32(set + kSetHash));
  }
  const uint32_t uset = user ? S32(user + kStSettings) : 0;
  uint32_t name;  // the station's name hash, as the city's radios refer to it
  if (!uset || !SafeRead32(uset + kSetHash, &name) || !name)
    return Skip(c, "no user-music station among the stations");
  // It has to be one of the stations that can be tuned.
  const uint8_t locked = S8(kLastLocked);
  if (S8(user + kStIndex) >= n - (locked == 1 ? 1 : 0))
    return Skip(c, "the user-music station cannot be tuned yet");
  // Keep Independence FM in Sequential mode (1): Radio mode (0) completely
  // disables both controller D-pad and keyboard B/N track skipping in
  // 0x008CFE40, and Shuffle mode (2) breaks Next vs Previous detection across
  // the 3 dummy tracks. Running here (after stations load) means SETTINGS.CFG
  // has already been loaded and the station's per-frame update (0x007D8F84)
  // picks up the change immediately.
  uint32_t mode = 0;
  if (SafeRead32(kUserMusicMode, &mode) && mode != 1) {
    recomp::Wr32(kUserMusicMode, 1);
    Log("radio: Independence FM mode was %u (%s); set to Sequential so track skipping works\n",
        mode, mode == 0 ? "Radio" : mode == 2 ? "Shuffle" : "other");
  }
  // NPC cars.
  if (S8(uset + kSetGenre) != kCarGenre) *recomp::GPtr(uset + kSetGenre) = kCarGenre;
  if (S32(user + kStGenre) != kCarGenre) recomp::Wr32(user + kStGenre, kCarGenre);
  // The city's radios: one in kCityShare of those that name a station.
  const uint32_t count = S32(kEmitterCount);
  if (S8(kEmittersLoaded) != 1 || !count || count > 160 ||
      !Readable(kEmitters, count, kEmitterSize))
    return Skip(c, "the city's radios are not loaded yet");
  int stations = 0, tuned = 0;
  for (uint32_t i = 0; i < count; i++) {
    const gaddr at = kEmitters + i * kEmitterSize + kEmitterStation;
    const uint32_t h = S32(at);
    if (h == name) {
      tuned++;
      stations++;
    } else if (std::find(hashes.begin(), hashes.end(), h) != hashes.end()) {
      if (stations++ % kCityShare == 0) {
        recomp::Wr32(at, name);
        tuned++;
      }
    }
  }
  if (!c.logged) {
    c.logged = true;
    Log("radio: Independence FM (%08X) is on in the city: %d of %d radios, and NPC cars of genre %d\n",
        name, tuned, stations, kCarGenre);
  }
}

// ---- No dark screen after menus ------------------------------------------------------
// GTA IV adapts exposure like an eye: each frame it moves the adapted
// brightness a little towards the scene's. Coming back from a menu it can
// start far off, and the world stays dark for seconds while it catches up.
// The game snaps exposure at once (instead of adapting) while a counter in
// its post-processing object is above 0 (0x88D735: it zeroes the adaptation
// time and counts down a frame), but only sets it at start-up. Here it is
// kept up for a second after a menu or loading screen closes.
//
// Post-processing object: [0x11F5C7C] (allocated at 0x88E060), counter at
// +0x260. Menu open: b[0x10FC63F] (set 0x7C5BF3). Loading: b[0x18CB06C].
constexpr uint32_t kPostFx = 0x011F5C7C, kPostFxSnap = 0x260;
constexpr uint32_t kMenuOpen = 0x010FC63F, kLoading = 0x018CB06C;
constexpr auto kSnapFor = std::chrono::seconds(1);

struct Exposure {
  uint8_t menu = 0, loading = 0;
  Clock::time_point until{}, next{};
};

void SnapExposure(Exposure& e) {
  const auto now = Clock::now();
  if (now < e.next) return;
  e.next = now + std::chrono::milliseconds(50);
  const uint8_t menu = S8(kMenuOpen), loading = S8(kLoading);
  if (menu > 1 || loading > 1) return;  // not readable (yet)
  if ((e.menu && !menu) || (e.loading && !loading)) {
    e.until = now + kSnapFor;
    if (spotify_radio::Verbose()) Log("exposure: snapping after the %s\n", e.menu ? "menu" : "loading screen");
  }
  e.menu = menu;
  e.loading = loading;
  if (now >= e.until || menu || loading) return;
  const uint32_t pf = S32(kPostFx);
  uint32_t snap;
  if (pf && SafeRead32(pf + kPostFxSnap, &snap) && int32_t(snap) < 2)
    recomp::Wr32(pf + kPostFxSnap, 2);
}

void WriterLoop() {
  // The game's own level: a few small copies every 10 ms, which must not wait
  // behind its busy threads (more than 160 ms late is a gap you hear).
  pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
  // Started when the library loads: wait for the game's memory.
  while (!recomp::g_proc || !recomp::g_proc->mem.base())
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
  std::vector<int16_t> stereo, mono;
  std::vector<std::shared_ptr<Stream>> list;
  Toast toast;
  City city;
  Exposure exposure;
  bool busy = false;
  for (;;) {
    std::this_thread::sleep_for(busy ? kBusyPass : kIdlePass);
    list.clear();
    {
      std::lock_guard<std::mutex> l(Mu());
      for (auto& [id, s] : Streams()) list.push_back(s);
    }
    bool playing = false;
    for (auto& s : list)
      if (!s->closed.load()) {
        Update(*s, stereo, mono);
        playing = playing || s->writing;
      }
    ShowNowPlaying(toast, playing);
    TuneCity(city);
    SnapExposure(exposure);
    busy = playing || !list.empty();
  }
}

void StartWriter() {
  static std::once_flag once;
  std::call_once(once, [] { std::thread(WriterLoop).detach(); });
}

// From the start: the city's radios can play the station before you ever do.
__attribute__((constructor)) void StartWriterAtLoad() { StartWriter(); }

}  // namespace

uint32_t Open(const char* track) {
  StartWriter();
  auto s = std::make_shared<Stream>();
  s->track = track;
  // "Spotify Live N.mp3" (any case): the first digit is N.
  for (const char* p = track; *p; p++)
    if (*p >= '1' && *p <= '9') {
      s->number = *p - '0';
      break;
    }
  std::lock_guard<std::mutex> l(Mu());
  const uint32_t id = g_next_id++;
  Streams()[id] = s;
  return id;
}

void Close(uint32_t id, bool ended) {
  std::shared_ptr<Stream> s;
  {
    std::lock_guard<std::mutex> l(Mu());
    auto it = Streams().find(id);
    if (it == Streams().end()) return;
    s = it->second;
    s->closed.store(true);
    Streams().erase(it);
  }
  if (s->playing.load() && !ended) {
    std::lock_guard<std::mutex> l(SkipMu());
    g_departed = {s->number, Clock::now()};
  }
}

void NoteRead(uint32_t id, uint32_t caller, uint32_t user_track, uint32_t wm_reader,
              uint32_t sync_reader) {
  std::shared_ptr<Stream> s = Find(id);
  if (!s) return;
  const uint64_t now = NowNs();
  s->last_read.store(now);
  uint64_t zero = 0;
  s->first_read.compare_exchange_strong(zero, now);
  if (s->user_track.load() || s->bad_frame.load()) return;
  // Only the radio's reader, and only if the frame is what the code says: the
  // UserTrack's first field is the CWMStreamReader, whose [+4] is the
  // IWMSyncReader being called.
  if (caller == kReadCallReturn && S32(user_track) == wm_reader && S32(wm_reader + 4) == sync_reader) {
    s->user_track.store(user_track);
  } else {
    s->bad_frame.store(true);
    Log("radio: %s: unexpected reader call (from %08X; track %08X, reader %08X, %08X)\n",
        s->track.c_str(), caller, user_track, wm_reader, sync_reader);
  }
}

bool Failed(uint32_t id) {
  std::shared_ptr<Stream> s = Find(id);
  return !s || s->failed.load();
}

}  // namespace radio_inject
