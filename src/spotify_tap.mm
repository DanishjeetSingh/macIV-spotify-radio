// Spotify's audio, captured through a Core Audio process tap (macOS 14.2+;
// by bundle ID on macOS 26+). The tapped audio is muted on the speakers while
// the tap runs, and resampled to 48 kHz s16 stereo into a 60 s ring that the
// radio (radio_inject.cpp, and the reader's fallback) reads from.
//
// Also here: whether the car radio is on the station, Spotify following it
// (play/pause over AppleScript), the gain setting, and the log.

#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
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

#include "spotify_tap.h"

extern char** environ;

namespace spotify_radio {
namespace {

constexpr size_t kRingFrames = kRate * 60;  // the last 60 s of Spotify

NSArray<NSString*>* SpotifyBundleIDs() { return @[ @"com.spotify.client", @"com.spotify.client.helper" ]; }

struct State {
  std::mutex mu;  // guards everything but `published`
  bool running = false;
  AudioObjectID tap = kAudioObjectUnknown;
  AudioObjectID agg = kAudioObjectUnknown;
  AudioDeviceIOProcID proc = nullptr;
  double in_rate = kRate;
  std::vector<AudioObjectID> procs;  // tapped processes (before macOS 26)

  // Frame t of the capture lives at ring[t % kRingFrames]; `written` is the
  // next t, `published` the same as of the last capture callback (read
  // without the lock).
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

// Appends `n` input frames resampled to kRate.
template <typename Get>
void Feed(State& s, size_t n, Get get) {
  const double step = s.in_rate / kRate;  // input frames per output frame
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

// Spotify's audio processes (before macOS 26, taps name processes, not apps).
std::vector<AudioObjectID> SpotifyProcesses() {
  std::vector<AudioObjectID> out;
  AudioObjectPropertyAddress a = {kAudioHardwarePropertyProcessObjectList,
                                  kAudioObjectPropertyScopeGlobal,
                                  kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, nullptr, &size) != noErr)
    return out;
  std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &size, ids.data()) != noErr)
    return out;
  for (AudioObjectID id : ids) {
    CFStringRef bid = nullptr;
    if (GetProp(id, kAudioProcessPropertyBundleID, sizeof bid, &bid) == noErr && bid) {
      if ([(__bridge NSString*)bid hasPrefix:@"com.spotify.client"]) out.push_back(id);
      CFRelease(bid);
    }
  }
  return out;
}

void StopLocked(State& s) {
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
  s.running = false;
  s.have_last = false;
}

// Why the last start failed, so a failure that repeats is logged once.
std::string g_last_failure;

void Fail(const std::string& why) {
  if (why != g_last_failure) Log("%s\n", why.c_str());
  g_last_failure = why;
}

bool StartLocked(State& s) API_AVAILABLE(macos(14.2)) {
  @autoreleasepool {
    CATapDescription* desc = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[]];
    if ([desc respondsToSelector:@selector(setBundleIDs:)]) {
      // macOS 26+: by app, so it follows Spotify across restarts.
      [desc setValue:SpotifyBundleIDs() forKey:@"bundleIDs"];
      s.procs.clear();
    } else {
      s.procs = SpotifyProcesses();
      if (s.procs.empty()) {
        Fail("Spotify is not running; the radio plays it once it is");
        return false;
      }
      NSMutableArray* ids = [NSMutableArray array];
      for (AudioObjectID id : s.procs) [ids addObject:@(id)];
      desc = [[CATapDescription alloc] initStereoMixdownOfProcesses:ids];
    }
    desc.name = @"GTA IV Spotify Radio";
    desc.UUID = [NSUUID UUID];
    desc.privateTap = YES;
    desc.muteBehavior = CATapMutedWhenTapped;

    OSStatus err = AudioHardwareCreateProcessTap(desc, &s.tap);
    if (err != noErr) {
      s.tap = kAudioObjectUnknown;
      Fail("cannot capture Spotify (" + std::to_string(err) +
           "): allow Grand Theft Auto IV to record audio in System Settings > Privacy & "
           "Security");
      return false;
    }
    AudioStreamBasicDescription fmt = {};
    if (GetProp(s.tap, kAudioTapPropertyFormat, sizeof fmt, &fmt) != noErr || fmt.mSampleRate <= 0 ||
        !(fmt.mFormatFlags & kAudioFormatFlagIsFloat)) {
      StopLocked(s);
      Fail("cannot capture Spotify: unexpected audio format");
      return false;
    }
    s.in_rate = fmt.mSampleRate;

    NSDictionary* aggDesc = @{
      @kAudioAggregateDeviceNameKey : @"GTA IV Spotify Radio",
      @kAudioAggregateDeviceUIDKey : [[NSUUID UUID] UUIDString],
      @kAudioAggregateDeviceIsPrivateKey : @YES,
      @kAudioAggregateDeviceIsStackedKey : @NO,
      @kAudioAggregateDeviceTapAutoStartKey : @YES,
      @kAudioAggregateDeviceTapListKey : @[ @{
        @kAudioSubTapUIDKey : desc.UUID.UUIDString,
        @kAudioSubTapDriftCompensationKey : @YES,
      } ],
    };
    err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &s.agg);
    if (err != noErr) {
      s.agg = kAudioObjectUnknown;
      StopLocked(s);
      Fail("cannot capture Spotify: no capture device (" + std::to_string(err) + ")");
      return false;
    }
    const bool non_interleaved = fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved;
    err = AudioDeviceCreateIOProcIDWithBlock(
        &s.proc, s.agg, nullptr,
        ^(const AudioTimeStamp*, const AudioBufferList* in, const AudioTimeStamp*,
          AudioBufferList*, const AudioTimeStamp*) {
          if (!in || in->mNumberBuffers == 0) return;
          State& st = S();
          std::lock_guard<std::mutex> l(st.mu);
          if (non_interleaved) {
            const float* L = static_cast<const float*>(in->mBuffers[0].mData);
            const float* R =
                in->mNumberBuffers > 1 ? static_cast<const float*>(in->mBuffers[1].mData) : L;
            if (!L) return;
            Feed(st, in->mBuffers[0].mDataByteSize / sizeof(float), [&](size_t i, float* l, float* r) {
              *l = L[i];
              *r = R[i];
            });
          } else {
            const AudioBuffer& b = in->mBuffers[0];
            const int ch = std::max<int>(1, b.mNumberChannels);
            const float* p = static_cast<const float*>(b.mData);
            if (!p) return;
            Feed(st, b.mDataByteSize / sizeof(float) / ch, [&](size_t i, float* l, float* r) {
              *l = p[i * ch];
              *r = p[i * ch + (ch > 1 ? 1 : 0)];
            });
          }
          st.published.store(st.written, std::memory_order_release);
        });
    if (err != noErr || (err = AudioDeviceStart(s.agg, s.proc)) != noErr) {
      StopLocked(s);
      Fail("cannot capture Spotify: the capture does not start (" + std::to_string(err) + ")");
      return false;
    }
    s.running = true;
    g_last_failure.clear();
    Log("capturing Spotify (%.0f Hz)\n", s.in_rate);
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

// ---- Spotify follows the radio -----------------------------------------------------
// Radio on: Spotify plays (one "play" each time the radio comes on, so pausing
// Spotify by hand in the car sticks). Radio off for kPauseAfter: Spotify
// pauses, so it does not play on unheard while you are out of the car.

constexpr auto kPauseAfter = std::chrono::seconds(10);
std::mutex g_follow_mu;
bool g_auto_playing = false;

bool SpotifyRunning() {
  @autoreleasepool {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.spotify.client"]
               .count > 0;
  }
}

pid_t SpotifyCommand(const char* verb) {
  char script[256];
  snprintf(script, sizeof script,
           "if application \"Spotify\" is running then\ntell application \"Spotify\"\n%s\nend tell\nend if",
           verb);
  const char* argv[] = {"/usr/bin/osascript", "-e", script, nullptr};
  pid_t pid = 0;
  if (posix_spawn(&pid, argv[0], nullptr, nullptr, const_cast<char**>(argv), environ) != 0) return 0;
  Log("Spotify: %s\n", verb);
  return pid;
}

void SpotifyCommandAsync(const char* verb) {
  if (pid_t pid = SpotifyCommand(verb)) std::thread([pid] { waitpid(pid, nullptr, 0); }).detach();
}

// ---- What Spotify is playing ---------------------------------------------------------
// Spotify announces every change of song or state (a distributed notification
// with the song's name and artist); the first value comes from asking it.

std::mutex g_np_mu;
std::string g_now_playing;
uint64_t g_np_version = 0;

void SetNowPlaying(const std::string& np) {
  std::lock_guard<std::mutex> l(g_np_mu);
  if (np == g_now_playing) return;
  g_now_playing = np;
  g_np_version++;
  if (Verbose()) Log("Spotify is playing: %s\n", np.empty() ? "(nothing)" : np.c_str());
}

std::string Describe(NSString* artist, NSString* name) {
  if (!name.length) return "";
  if (!artist.length) return name.UTF8String;
  return std::string(artist.UTF8String) + " - " + name.UTF8String;
}

void WatchSpotify() {
  static std::once_flag once;
  std::call_once(once, [] {
    static NSOperationQueue* queue = [[NSOperationQueue alloc] init];
    [[NSDistributedNotificationCenter defaultCenter]
        addObserverForName:@"com.spotify.client.PlaybackStateChanged"
                    object:nil
                     queue:queue
                usingBlock:^(NSNotification* n) {
                  NSDictionary* info = n.userInfo;
                  NSString* state = info[@"Player State"];
                  SetNowPlaying([state isEqualToString:@"Stopped"]
                                    ? std::string()
                                    : Describe(info[@"Artist"], info[@"Name"]));
                }];
  });
}

// Asks Spotify what it is playing (once, when the radio first comes on).
void QueryNowPlaying() {
  std::thread([] {
    int fds[2];
    if (pipe(fds) != 0) return;
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    const char* script =
        "if application \"Spotify\" is running then tell application \"Spotify\" to "
        "if player state is not stopped then (artist of current track) & \"\\n\" & "
        "(name of current track)";
    const char* argv[] = {"/usr/bin/osascript", "-e", script, nullptr};
    pid_t pid = 0;
    const bool ok = posix_spawn(&pid, argv[0], &fa, nullptr, const_cast<char**>(argv), environ) == 0;
    posix_spawn_file_actions_destroy(&fa);
    close(fds[1]);
    std::string out;
    char buf[512];
    for (ssize_t n; ok && (n = read(fds[0], buf, sizeof buf)) > 0;) out.append(buf, size_t(n));
    close(fds[0]);
    if (ok) waitpid(pid, nullptr, 0);
    while (!out.empty() && (out.back() == '\n' || out.back() == '\r')) out.pop_back();
    const size_t nl = out.find('\n');
    if (nl == std::string::npos) return;
    @autoreleasepool {
      SetNowPlaying(Describe(@(out.substr(0, nl).c_str()), @(out.substr(nl + 1).c_str())));
    }
  }).detach();
}

void PauseOnExit() {
  std::lock_guard<std::mutex> l(g_follow_mu);
  if (!g_auto_playing) return;
  g_auto_playing = false;
  // The tap goes with the process: pause Spotify so it does not suddenly play
  // on the speakers. Waits at most 1 s, so quitting never hangs on it.
  if (pid_t pid = SpotifyCommand("pause")) {
    for (int i = 0; i < 20 && waitpid(pid, nullptr, WNOHANG) == 0; i++) usleep(50000);
  }
}

void FollowLoop() {
  using Clock = std::chrono::steady_clock;
  bool was_on = false, logged_off = true;
  Clock::time_point off_since{}, next_tick{}, next_retry{}, next_capture_check{};
  int retries = 0;
  for (;;) {
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    const auto now = Clock::now();
    const bool on = RadioOn();
    if (now >= next_tick) {
      next_tick = now + std::chrono::seconds(2);
      RefreshGain();
    }
    if (g_want_capture.load() && now >= next_capture_check) {
      next_capture_check = now + std::chrono::seconds(2);
      State& s = S();
      std::lock_guard<std::mutex> l(s.mu);
      if (@available(macOS 14.2, *)) {
       if (s.running) {
        // Rebuild the tap if Spotify's output changed rate, or (before macOS
        // 26) Spotify was restarted.
        AudioStreamBasicDescription fmt = {};
        const bool rate_changed = GetProp(s.tap, kAudioTapPropertyFormat, sizeof fmt, &fmt) == noErr &&
                                  fmt.mSampleRate > 0 && fmt.mSampleRate != s.in_rate;
        const bool procs_changed = !s.procs.empty() && SpotifyProcesses() != s.procs;
        if (rate_changed || procs_changed) {
          Log("Spotify's audio changed (%s); capturing it again\n",
              rate_changed ? "sample rate" : "restarted");
          StopLocked(s);
          StartLocked(s);
        }
       } else if (now >= next_retry) {
        // Not capturing yet (no permission yet, Spotify not open): try, then
        // retry less and less often.
        if (!StartLocked(s)) {
          retries = std::min(retries + 1, 5);
          next_retry = now + std::chrono::seconds(1 << retries);
        }
       }
      }
    }
    std::lock_guard<std::mutex> l(g_follow_mu);
    if (on && !was_on) {
      static bool asked = false;
      if (!asked && SpotifyRunning()) {
        asked = true;
        QueryNowPlaying();
      }
    }
    if (on && !g_auto_playing && SpotifyRunning()) {
      g_auto_playing = true;
      SpotifyCommandAsync("play");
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
    if (!on && g_auto_playing && now - off_since > kPauseAfter) {
      g_auto_playing = false;
      SpotifyCommandAsync("pause");
    }
    was_on = on;
  }
}

void StartFollowing() {
  static std::once_flag once;
  std::call_once(once, [] {
    RefreshGain();
    WatchSpotify();
    std::thread(FollowLoop).detach();
    atexit(PauseOnExit);
  });
}

}  // namespace

// The capture is started (and retried) by FollowLoop, never on the game's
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

bool Capturing() {
  State& s = S();
  std::lock_guard<std::mutex> l(s.mu);
  return s.running;
}

uint64_t WritePos() { return S().published.load(std::memory_order_acquire); }

size_t ReadAt(int64_t pos, int16_t* out, size_t frames) {
  State& s = S();
  std::lock_guard<std::mutex> l(s.mu);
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

float Gain() { return g_gain.load(std::memory_order_relaxed); }

// Spotify's "previous track" past the first few seconds of a song restarts it;
// from position 0 it goes back a song, like the radio's button.
void SpotifySkip(int direction) {
  SpotifyCommandAsync(direction < 0 ? "set player position to 0\nprevious track" : "next track");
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
