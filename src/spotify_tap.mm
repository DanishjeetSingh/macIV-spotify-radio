// The Soloist player's audio (soloist.mm), captured through a Core Audio
// process tap (macOS 14.2+). The tapped audio is muted on the speakers while
// the tap runs, and resampled to 48 kHz s16 stereo into a 60 s ring that the
// radio (radio_inject.cpp, and the reader's fallback) reads from.
//
// Also here: whether the car radio is on the station, the player following it
// (play/pause), what it plays for the "now playing" popup, the gain setting,
// and the log.

#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "soloist.h"
#include "spotify_tap.h"

namespace spotify_radio {
namespace {

constexpr size_t kRingFrames = kRate * 60;  // the last 60 s of Spotify

struct State {
  // Tap lifecycle (FollowLoop only). Never taken by the Core Audio IO callback,
  // ReadAt(), or Capturing() — holding a mutex shared with the IO callback
  // across AudioDeviceStop() deadlocks Core Audio.
  std::mutex ctl_mu;
  std::atomic<bool> running{false};
  AudioObjectID tap = kAudioObjectUnknown;
  AudioObjectID agg = kAudioObjectUnknown;
  AudioDeviceIOProcID proc = nullptr;
  double in_rate = kRate;
  std::vector<AudioObjectID> procs;  // the tapped process (the player)
  AudioObjectID out_dev = kAudioObjectUnknown;  // the output device the capture is clocked by
  std::atomic<float> peak{0.f};  // loudest captured sample since last looked at

  // Frame t of the capture lives at ring[t % kRingFrames]; `written` is the
  // next t, `published` the same as of the last capture callback (read
  // without the lock). `ring_mu` is held only around short ring copies and
  // resampler state — never around Core Audio API calls.
  std::mutex ring_mu;
  std::vector<int16_t> ring = std::vector<int16_t>(kRingFrames * 2);
  uint64_t written = 0;
  std::atomic<uint64_t> published{0};

  // Linear resampler: position of the next output frame in input frames.
  double phase = 0.0;
  float last_l = 0.f, last_r = 0.f;
  bool have_last = false;
};

// Never destroyed: threads still use it while the process exits.
State& S() {
  static State* s = new State;
  return *s;
}

void Push(State& s, float l, float r) {
  auto to16 = [](float v) { return int16_t(std::lrint(std::clamp(v, -1.f, 1.f) * 32767.f)); };
  const size_t at = size_t(s.written % kRingFrames);
  s.ring[at * 2] = to16(l);
  s.ring[at * 2 + 1] = to16(r);
  s.written++;
}

// Appends `n` input frames resampled to kRate (caller holds `s.ring_mu`).
template <typename Get>
void Feed(State& s, double in_rate, size_t n, Get get) {
  const double step = in_rate / kRate;  // input frames per output frame
  for (size_t i = 0; i < n; i++) {
    float l, r;
    get(i, &l, &r);
    if (!s.have_last) {
      s.last_l = l;
      s.last_r = r;
      s.have_last = true;
      s.phase = 0.0;
      continue;
    }
    while (s.phase < 1.0) {
      const float t = float(s.phase);
      Push(s, s.last_l + (l - s.last_l) * t, s.last_r + (r - s.last_r) * t);
      s.phase += step;
    }
    s.phase -= 1.0;
    s.last_l = l;
    s.last_r = r;
  }
}

OSStatus GetProp(AudioObjectID obj, AudioObjectPropertySelector sel, UInt32 size, void* out) {
  AudioObjectPropertyAddress a = {sel, kAudioObjectPropertyScopeGlobal,
                                  kAudioObjectPropertyElementMain};
  return AudioObjectGetPropertyData(obj, &a, 0, nullptr, &size, out);
}

// The system's default output device (speakers, AirPods...), and its UID.
AudioObjectID DefaultOutput() {
  AudioObjectID dev = kAudioObjectUnknown;
  GetProp(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, sizeof dev, &dev);
  return dev;
}
NSString* DeviceUID(AudioObjectID dev) {
  CFStringRef uid = nullptr;
  if (dev == kAudioObjectUnknown || GetProp(dev, kAudioDevicePropertyDeviceUID, sizeof uid, &uid) != noErr || !uid)
    return nil;
  return CFBridgingRelease(uid);
}

void NotePeak(State& s, float v) {
  float cur = s.peak.load(std::memory_order_relaxed);
  while (v > cur && !s.peak.compare_exchange_weak(cur, v, std::memory_order_relaxed)) {}
}

// The player's audio process object (none while it is not running).
std::vector<AudioObjectID> PlayerProcesses() {
  std::vector<AudioObjectID> out;
  const pid_t pid = soloist::Pid();
  if (pid <= 0) return out;
  AudioObjectPropertyAddress a = {kAudioHardwarePropertyTranslatePIDToProcessObject,
                                  kAudioObjectPropertyScopeGlobal,
                                  kAudioObjectPropertyElementMain};
  AudioObjectID obj = kAudioObjectUnknown;
  UInt32 size = sizeof obj;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof pid, &pid, &size, &obj) == noErr &&
      obj != kAudioObjectUnknown)
    out.push_back(obj);
  return out;
}

// Caller holds `s.ctl_mu`, NEVER `s.ring_mu` (AudioDeviceStop waits for any
// running IO callback to finish, and the IO callback takes `s.ring_mu`).
void StopLocked(State& s) {
  s.running.store(false, std::memory_order_release);
  if (@available(macOS 14.2, *)) {
    if (s.agg != kAudioObjectUnknown) {
      if (s.proc) {
        AudioDeviceStop(s.agg, s.proc);
        AudioDeviceDestroyIOProcID(s.agg, s.proc);
        s.proc = nullptr;
      }
      AudioHardwareDestroyAggregateDevice(s.agg);
      s.agg = kAudioObjectUnknown;
    }
    if (s.tap != kAudioObjectUnknown) {
      AudioHardwareDestroyProcessTap(s.tap);
      s.tap = kAudioObjectUnknown;
    }
  }
  s.out_dev = kAudioObjectUnknown;
  // Safe now: the IO proc is destroyed so no callback can run concurrently.
  {
    std::lock_guard<std::mutex> rl(s.ring_mu);
    s.have_last = false;
    s.phase = 0.0;
  }
  s.peak.store(0.f, std::memory_order_relaxed);
}

// Why the last start failed, so a failure that repeats is logged once.
std::string g_last_failure;

void Fail(const std::string& why) {
  if (why != g_last_failure) Log("%s\n", why.c_str());
  g_last_failure = why;
}

bool StartLocked(State& s) API_AVAILABLE(macos(14.2)) {
  @autoreleasepool {
    s.procs = PlayerProcesses();
    if (s.procs.empty()) {
      Fail("the Soloist player is not running yet; the radio plays it once it is");
      return false;
    }
    NSMutableArray* ids = [NSMutableArray array];
    for (AudioObjectID id : s.procs) [ids addObject:@(id)];
    CATapDescription* desc = [[CATapDescription alloc] initStereoMixdownOfProcesses:ids];
    desc.name = @"GTA IV Spotify Radio";
    desc.UUID = [NSUUID UUID];
    desc.privateTap = YES;
    desc.muteBehavior = CATapMutedWhenTapped;

    OSStatus err = AudioHardwareCreateProcessTap(desc, &s.tap);
    if (err != noErr) {
      s.tap = kAudioObjectUnknown;
      Fail("cannot capture the player (" + std::to_string(err) +
           "): allow Grand Theft Auto IV to record audio in System Settings > Privacy & "
           "Security");
      return false;
    }
    AudioStreamBasicDescription fmt = {};
    if (GetProp(s.tap, kAudioTapPropertyFormat, sizeof fmt, &fmt) != noErr || fmt.mSampleRate <= 0 ||
        !(fmt.mFormatFlags & kAudioFormatFlagIsFloat)) {
      StopLocked(s);
      Fail("cannot capture the player: unexpected audio format");
      return false;
    }
    s.in_rate = fmt.mSampleRate;

    // Clocked by the output device the player plays to, as Apple's tap
    // samples do: without one, a Bluetooth output (AirPods) captures silence.
    s.out_dev = DefaultOutput();
    NSString* out_uid = DeviceUID(s.out_dev);
    NSMutableDictionary* aggDesc = [@{
      @kAudioAggregateDeviceNameKey : @"GTA IV Spotify Radio",
      @kAudioAggregateDeviceUIDKey : [[NSUUID UUID] UUIDString],
      @kAudioAggregateDeviceIsPrivateKey : @YES,
      @kAudioAggregateDeviceIsStackedKey : @NO,
      @kAudioAggregateDeviceTapAutoStartKey : @YES,
      @kAudioAggregateDeviceTapListKey : @[ @{
        @kAudioSubTapUIDKey : desc.UUID.UUIDString,
        @kAudioSubTapDriftCompensationKey : @YES,
      } ],
    } mutableCopy];
    if (out_uid) {
      aggDesc[@kAudioAggregateDeviceMainSubDeviceKey] = out_uid;
      aggDesc[@kAudioAggregateDeviceSubDeviceListKey] = @[ @{@kAudioSubDeviceUIDKey : out_uid} ];
    }
    err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &s.agg);
    if (err != noErr) {
      s.agg = kAudioObjectUnknown;
      StopLocked(s);
      Fail("cannot capture the player: no capture device (" + std::to_string(err) + ")");
      return false;
    }
    const bool non_interleaved = fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved;
    const double in_rate = s.in_rate;
    err = AudioDeviceCreateIOProcIDWithBlock(
        &s.proc, s.agg, nullptr,
        ^(const AudioTimeStamp*, const AudioBufferList* in, const AudioTimeStamp*,
          AudioBufferList*, const AudioTimeStamp*) {
          if (!in || in->mNumberBuffers == 0) return;
          State& st = S();
          uint64_t written = 0;
          float pk = 0.f;
          {
            std::lock_guard<std::mutex> l(st.ring_mu);
            if (non_interleaved) {
              const float* L = static_cast<const float*>(in->mBuffers[0].mData);
              const float* R =
                  in->mNumberBuffers > 1 ? static_cast<const float*>(in->mBuffers[1].mData) : L;
              if (!L) return;
              Feed(st, in_rate, in->mBuffers[0].mDataByteSize / sizeof(float),
                   [&](size_t i, float* l, float* r) {
                     *l = L[i];
                     *r = R[i];
                     pk = std::max(pk, std::max(std::fabs(*l), std::fabs(*r)));
                   });
            } else {
              const AudioBuffer& b = in->mBuffers[0];
              const int ch = std::max<int>(1, b.mNumberChannels);
              const float* p = static_cast<const float*>(b.mData);
              if (!p) return;
              Feed(st, in_rate, b.mDataByteSize / sizeof(float) / ch,
                   [&](size_t i, float* l, float* r) {
                     *l = p[i * ch];
                     *r = p[i * ch + (ch > 1 ? 1 : 0)];
                     pk = std::max(pk, std::max(std::fabs(*l), std::fabs(*r)));
                   });
            }
            written = st.written;
          }
          NotePeak(st, pk);
          st.published.store(written, std::memory_order_release);
        });
    if (err != noErr || (err = AudioDeviceStart(s.agg, s.proc)) != noErr) {
      StopLocked(s);
      Fail("cannot capture the player: the capture does not start (" + std::to_string(err) + ")");
      return false;
    }
    s.peak.store(0.f, std::memory_order_relaxed);
    s.running.store(true, std::memory_order_release);
    g_last_failure.clear();
    Log("capturing the player (%.0f Hz, clocked by %s)\n", s.in_rate,
        out_uid ? out_uid.UTF8String : "no output device");
    // The player starts silent (soloist.mm); now that its audio is held here
    // and muted on the speakers, it can play at full volume.
    soloist::SetVolume(100);
    return true;
  }
}

// ---- Settings and log -------------------------------------------------------------

std::atomic<float> g_gain{1.f};

void RefreshGain() {
  CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
  float db = 4.0f;
  if (CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("SpotifyRadioGainDb"),
                                                      kCFPreferencesCurrentApplication)) {
    if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(CFNumberRef(v), kCFNumberFloatType, &db);
    CFRelease(v);
  }
  g_gain.store(std::pow(10.f, std::clamp(db, -12.f, 12.f) / 20.f), std::memory_order_relaxed);
}

// ---- Is the car radio on the station? --------------------------------------------

uint64_t NowNs() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

constexpr uint64_t kIdleNs = 6'000'000'000ull;  // no read for this long: off (paused)
std::atomic<int> g_open{0};
std::atomic<bool> g_want_capture{false};
std::atomic<uint64_t> g_last_read{0};

bool RadioOn() {
  if (g_open.load(std::memory_order_relaxed) <= 0) return false;
  const uint64_t t = g_last_read.load(std::memory_order_relaxed);
  return t && NowNs() - t < kIdleNs;
}

// ---- The player follows the radio ----------------------------------------------------
// Radio on: the player plays (one "play" each time the radio comes on, so
// pausing it by hand in the car sticks). Radio off for kPauseAfter: it
// pauses, so it does not play on unheard while you are out of the car.

constexpr auto kPauseAfter = std::chrono::seconds(10);
std::atomic<bool> g_hold{false};
std::atomic<bool> g_user_paused{false};  // set only when user pauses in overlay

// ---- What the player is playing -----------------------------------------------------

std::mutex g_np_mu;
std::string g_now_playing, g_np_uri;
uint64_t g_np_version = 0;

void TrackNowPlaying() {
  const soloist::State st = soloist::Get();
  std::string np;
  if (!st.track.title.empty() && st.status != "idle")
    np = st.track.artist.empty() ? st.track.title : st.track.artist + " - " + st.track.title;
  std::lock_guard<std::mutex> l(g_np_mu);
  if (np == g_now_playing && st.track.uri == g_np_uri) return;
  g_now_playing = np;
  g_np_uri = st.track.uri;
  g_np_version++;
  if (Verbose()) Log("playing: %s\n", np.empty() ? "(nothing)" : np.c_str());
}

void FollowLoop() {
  using Clock = std::chrono::steady_clock;
  bool was_on = false, logged_off = true;
  Clock::time_point off_since = Clock::now(), unheard_since{}, unplaying_since{}, next_tick{},
                    next_retry{}, next_capture_check{}, next_nudge{}, last_rebuild{};
  int retries = 0;
  int nudges = 0, last_pid = 0, stalled = 0, silent = 0;
  Clock::time_point next_level_log{};
  uint64_t last_published = 0;
  for (;;) {
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    const auto now = Clock::now();
    const bool on = RadioOn();
    if (now >= next_tick) {
      next_tick = now + std::chrono::seconds(2);
      RefreshGain();
    }
    TrackNowPlaying();
    bool rebuilt = false;
    if (g_want_capture.load() && now >= next_capture_check) {
      State& s = S();
      std::lock_guard<std::mutex> l(s.ctl_mu);
      const bool is_running = s.running.load(std::memory_order_acquire);
      // Up: a check a second. Waiting for the player's audio: ten a second.
      next_capture_check = now + std::chrono::milliseconds(is_running ? 1000 : 100);
      if (@available(macOS 14.2, *)) {
        if (is_running) {
          // Rebuild the tap if the player's output changed rate, or the
          // player was restarted (a new process).
          AudioStreamBasicDescription fmt = {};
          const bool rate_changed = GetProp(s.tap, kAudioTapPropertyFormat, sizeof fmt, &fmt) == noErr &&
                                    fmt.mSampleRate > 0 && fmt.mSampleRate != s.in_rate;
          const bool procs_changed = PlayerProcesses() != s.procs;
          // The capture stopped delivering while the player plays (an output
          // device change can do that): three checks in a row, then rebuild.
          const uint64_t pub = s.published.load(std::memory_order_relaxed);
          const soloist::State pst = soloist::Get();
          const bool player_playing = pst.status == "playing";
          stalled = player_playing && pub == last_published ? stalled + 1 : 0;
          last_published = pub;
          // Captured, but dead-silent, while the player plays (6 s so quiet
          // song intros/outros do not trigger unnecessary rebuilds).
          const float peak = s.peak.exchange(0.f, std::memory_order_relaxed);
          silent = player_playing && peak < 1e-5f ? silent + 1 : 0;
          if (player_playing && now >= next_level_log) {
            next_level_log = now + std::chrono::seconds(60);
            Log("capture level: peak %.3f\n", peak);
          }
          // The output device changed (AirPods connected or gone): the
          // capture is clocked by the old one.
          const bool device_changed = DefaultOutput() != s.out_dev;
          const bool stuck = (stalled >= 3 || silent >= 6) && now - last_rebuild > std::chrono::seconds(5);
          if (rate_changed || procs_changed || device_changed || stuck) {
            Log("the player's audio changed (%s); capturing it again\n",
                rate_changed     ? "sample rate"
                : procs_changed  ? "restarted"
                : device_changed ? "output device"
                : stalled >= 3   ? "no audio for 3 s"
                                 : "silent for 6 s while playing");
            StopLocked(s);
            if (device_changed) std::this_thread::sleep_for(std::chrono::milliseconds(150));
            if (!StartLocked(s)) {
              // Core Audio may still be switching Bluetooth routes: retry shortly.
              retries = 0;
              next_retry = Clock::now() + std::chrono::milliseconds(250);
              next_capture_check = next_retry;
            }
            stalled = 0;
            silent = 0;
            last_published = s.published.load(std::memory_order_relaxed);
            last_rebuild = Clock::now();
            rebuilt = true;
          }
        } else if (now >= next_retry) {
          // Not capturing yet (the player is starting, device settling, no
          // permission yet): try, then retry less and less often.
          if (!StartLocked(s)) {
            const bool waiting = PlayerProcesses().empty();
            retries = waiting ? 0 : std::min(retries + 1, 4);
            next_retry = now + std::chrono::milliseconds(waiting ? 100 : 250 << retries);
          } else {
            retries = 0;
            stalled = 0;
            silent = 0;
            last_published = s.published.load(std::memory_order_relaxed);
            last_rebuild = Clock::now();
            rebuilt = true;
          }
        }
      }
    }
    const soloist::State st = soloist::Get();
    if (on && !was_on) {
      g_user_paused.store(false, std::memory_order_relaxed);
      nudges = 0;
      unplaying_since = st.Playing() ? Clock::time_point{} : now;
      next_nudge = now + std::chrono::seconds(3);
      if (st.logged_in && !st.Playing()) {
        if (!st.active) soloist::Activate();
        soloist::Play();
      }
    }
    // A restarted player or rebuilt capture may come back paused: reset nudge
    // backoff so playback resumes promptly if the radio is on.
    if (const int pid = soloist::Pid(); pid != last_pid) {
      last_pid = pid;
      if (pid > 0) {
        g_user_paused.store(false, std::memory_order_relaxed);
        nudges = 0;
        unplaying_since = now;
        next_nudge = now + std::chrono::seconds(2);
      }
    }
    if (rebuilt && on && !g_user_paused.load(std::memory_order_relaxed) && !st.Playing()) {
      nudges = 0;
      unplaying_since = now;
      next_nudge = now + std::chrono::seconds(2);
    }
    if (st.Playing()) {
      nudges = 0;
      unplaying_since = {};
    } else if (on && !g_user_paused.load(std::memory_order_relaxed) && st.logged_in) {
      // Mid-session recovery: if Soloist pauses/drops active device (e.g.
      // AirPods route change or Spotify Connect hiccup) while the radio is on
      // and the user did not manually pause it, gently nudge it back to play.
      if (unplaying_since == Clock::time_point{}) {
        unplaying_since = now;
        next_nudge = now + std::chrono::seconds(3);
      }
      if (now - unplaying_since >= std::chrono::seconds(3) && nudges < 12 && now >= next_nudge) {
        Log("radio on but the player is %s; asking it to play again\n",
            st.status.empty() ? "not ready" : st.status.c_str());
        if (!st.active) soloist::Activate();
        soloist::SetVolume(100);
        soloist::Play();
        nudges++;
        static constexpr int kBackoffSec[] = {4, 6, 10, 15};
        next_nudge = now + std::chrono::seconds(kBackoffSec[std::min(nudges - 1, 3)]);
      }
    } else {
      unplaying_since = {};
    }
    if (!on && was_on) off_since = now;
    const bool settled_off = !on && now - off_since > std::chrono::seconds(1);
    if (on && logged_off) {
      Log("radio on\n");
      logged_off = false;
    } else if (settled_off && !logged_off) {
      Log("radio %s\n", g_open.load() > 0 ? "off (game paused?)" : "off");
      logged_off = true;
    }
    // Playing unheard (no radio on it) for kPauseAfter, with the overlay
    // closed: pause; the radio coming on plays it on.
    if (on || !st.Playing() || g_hold.load()) {
      unheard_since = now;
    } else if (now - unheard_since > kPauseAfter) {
      Log("pausing: nothing plays the station\n");
      soloist::Pause();
      unheard_since = now;
    }
    was_on = on;
  }
}

void StartFollowing() {
  static std::once_flag once;
  std::call_once(once, [] {
    RefreshGain();
    soloist::Start();
    std::thread(FollowLoop).detach();
  });
}

}  // namespace

// The player and the capture are started (and retried) off the game's
// threads.
void StartCapture() {
  if (@available(macOS 14.2, *)) {
    g_want_capture.store(true);
  } else {
    static std::once_flag once;
    std::call_once(once, [] { Log("the Spotify radio needs macOS 14.2 or later\n"); });
  }
  StartFollowing();
}

bool Capturing() { return S().running.load(std::memory_order_acquire); }

uint64_t WritePos() { return S().published.load(std::memory_order_acquire); }

size_t ReadAt(int64_t pos, int16_t* out, size_t frames) {
  State& s = S();
  std::lock_guard<std::mutex> l(s.ring_mu);
  const int64_t newest = int64_t(s.written), oldest = newest - int64_t(kRingFrames);
  size_t got = 0;
  for (size_t i = 0; i < frames; i++) {
    const int64_t t = pos + int64_t(i);
    if (t < 0 || t < oldest || t >= newest) {
      out[i * 2] = out[i * 2 + 1] = 0;
      continue;
    }
    const size_t at = size_t(uint64_t(t) % kRingFrames);
    out[i * 2] = s.ring[at * 2];
    out[i * 2 + 1] = s.ring[at * 2 + 1];
    got++;
  }
  return got;
}

void RadioOpened() {
  StartFollowing();
  g_open.fetch_add(1);
  g_last_read.store(NowNs());
}

void RadioClosed() { g_open.fetch_sub(1); }

void NoteRadioRead() { g_last_read.store(NowNs(), std::memory_order_relaxed); }

bool RadioHeard() { return RadioOn(); }

float Gain() { return g_gain.load(std::memory_order_relaxed); }

void HoldPlayback(bool hold) { g_hold.store(hold); }

void NoteUserPaused(bool paused) { g_user_paused.store(paused, std::memory_order_relaxed); }

// The radio's previous button goes back a song, not to the start of this one
// (the player's "previous" past the first seconds restarts the song).
void SpotifySkip(int direction) {
  g_user_paused.store(false, std::memory_order_relaxed);
  if (direction > 0) {
    soloist::Next();
  } else {
    soloist::Seek(0);
    soloist::Prev();
  }
}

std::string NowPlaying(uint64_t* version) {
  std::lock_guard<std::mutex> l(g_np_mu);
  if (version) *version = g_np_version;
  return g_now_playing;
}

bool Verbose() {
  static const bool on = [] {
    const char* e = getenv("SPOTIFY_RADIO_LOG");
    return e && *e && *e != '0';
  }();
  return on;
}

void Log(const char* fmt, ...) {
  static std::mutex* mu = new std::mutex;
  static FILE* f = [] {
    const char* home = getenv("HOME");
    const std::string path = std::string(home ? home : "/tmp") + "/Library/Logs/spotify-radio.log";
    // Start over once it passes 1 MB.
    struct stat st;
    const bool big = stat(path.c_str(), &st) == 0 && st.st_size > (1 << 20);
    FILE* fp = fopen(path.c_str(), big ? "w" : "a");
    if (fp) setvbuf(fp, nullptr, _IOLBF, 0);
    return fp;
  }();
  if (!f) return;
  std::lock_guard<std::mutex> l(*mu);
  const time_t t = time(nullptr);
  struct tm tm;
  localtime_r(&t, &tm);
  char ts[32];
  strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", &tm);
  fprintf(f, "%s [%d] ", ts, int(getpid()));
  va_list ap;
  va_start(ap, fmt);
  vfprintf(f, fmt, ap);
  va_end(ap);
}

}  // namespace spotify_radio
