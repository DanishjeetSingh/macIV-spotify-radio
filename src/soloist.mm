// Spotify Soloist, run for as long as the game runs.
//
// The player (one 25 MB executable from Spotify, signed by Spotify) lives in
// ~/Library/Application Support/macIV-spotify-radio/soloist/bin and is
// downloaded from Spotify's own URL the first time, and again when a build
// nears its expiry (Spotify's builds stop working 90 days after they were
// built). Its key and paired session are in .../soloist/data.
//
// It is started under a small shell that stops it when the game goes, even
// if the game crashes (its audio would otherwise play on, on the speakers),
// and at volume 0: the capture turns it up once it holds its audio (and keeps
// it off the speakers), so nothing is heard outside the game.
// The mod talks to it over its WebSocket API on 127.0.0.1: commands go out
// as {"type":"command","command":...}, and its events keep State current.

#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <libproc.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <mutex>
#include <string>
#include <thread>

#include "soloist.h"
#include "spotify_tap.h"

extern char** environ;

using spotify_radio::Log;

namespace soloist {
namespace {

constexpr const char* kUrl = "https://soloist-builds.spotifycdn.com/soloist_release_osx_arm64.tar.gz";
// Spotify's Developer ID, the only signer accepted for the player.
constexpr const char* kRequirement =
    "anchor apple generic and identifier \"com.spotify.soloist\" and "
    "certificate leaf[subject.OU] = \"2FNC3A47ZF\"";
constexpr int kExpiryDays = 90, kRenewDays = 30;
constexpr int kExitExpired = 10;

std::string Home() {
  const char* h = getenv("HOME");
  return h ? h : "/tmp";
}
std::string Base() { return Home() + "/Library/Application Support/macIV-spotify-radio/soloist"; }
std::string Bin() { return Base() + "/bin/soloist"; }
std::string Cache() { return Home() + "/Library/Caches/macIV-spotify-radio/soloist"; }
std::string PlayerLog() { return Home() + "/Library/Logs/spotify-radio-soloist.log"; }

bool Exists(const std::string& p) {
  struct stat st;
  return stat(p.c_str(), &st) == 0;
}

std::string ReadFile(const std::string& p) {
  std::string out;
  if (FILE* f = fopen(p.c_str(), "r")) {
    char buf[256];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) out.append(buf, n);
    fclose(f);
  }
  while (!out.empty() && (out.back() == '\n' || out.back() == '\r' || out.back() == ' ')) out.pop_back();
  return out;
}

int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

// Runs a program, waits, returns its exit code (-1 if it could not run) and
// what it printed.
int Run(const std::vector<std::string>& args, std::string* out = nullptr) {
  int fds[2];
  if (pipe(fds) != 0) return -1;
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
  posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO);
  posix_spawn_file_actions_addclose(&fa, fds[0]);
  posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
  std::vector<char*> argv;
  for (const std::string& a : args) argv.push_back(const_cast<char*>(a.c_str()));
  argv.push_back(nullptr);
  pid_t pid = 0;
  const int rc = posix_spawn(&pid, argv[0], &fa, nullptr, argv.data(), environ);
  posix_spawn_file_actions_destroy(&fa);
  close(fds[1]);
  std::string text;
  char buf[1024];
  for (ssize_t n; rc == 0 && (n = read(fds[0], buf, sizeof buf)) > 0;) text.append(buf, size_t(n));
  close(fds[0]);
  if (out) *out = text;
  if (rc != 0) return -1;
  int status = 0;
  waitpid(pid, &status, 0);
  return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// ---- The player's executable ---------------------------------------------------------

// Its build date as days since 1970 (from "--version": "... (20261127) ..."), or -1.
int BuildDay(const std::string& bin) {
  std::string v;
  if (Run({bin, "--version"}, &v) != 0) return -1;
  for (size_t i = 0; i + 10 <= v.size(); i++) {
    if (v[i] != '(' || v[i + 9] != ')') continue;
    int y, m, d;
    if (sscanf(v.c_str() + i, "(%4d%2d%2d)", &y, &m, &d) != 3 || y < 2024) continue;
    struct tm tm = {};
    tm.tm_year = y - 1900;
    tm.tm_mon = m - 1;
    tm.tm_mday = d;
    return int(timegm(&tm) / 86400);
  }
  return -1;
}

int Today() { return int(time(nullptr) / 86400); }

bool SignedBySpotify(const std::string& path) {
  SecStaticCodeRef code = nullptr;
  SecRequirementRef req = nullptr;
  CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, (const UInt8*)path.c_str(),
                                                         CFIndex(path.size()), false);
  bool ok = url && SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code) == errSecSuccess &&
            SecRequirementCreateWithString(CFSTR("anchor apple generic"), kSecCSDefaultFlags, &req) ==
                errSecSuccess;
  if (req) CFRelease(req);
  req = nullptr;
  CFStringRef r = CFStringCreateWithCString(nullptr, kRequirement, kCFStringEncodingUTF8);
  ok = ok && SecRequirementCreateWithString(r, kSecCSDefaultFlags, &req) == errSecSuccess &&
       SecStaticCodeCheckValidity(code, kSecCSCheckAllArchitectures, req) == errSecSuccess;
  if (r) CFRelease(r);
  if (req) CFRelease(req);
  if (code) CFRelease(code);
  if (url) CFRelease(url);
  return ok;
}

// Downloads the current build into bin.new, checks Spotify signed it, and
// puts it in place of bin. Never touches a running player's file in place
// (the old directory is renamed away).
bool Download() {
  const std::string base = Base(), fresh = base + "/bin.new", old = base + "/bin.old";
  Run({"/bin/rm", "-rf", fresh, old});
  mkdir(base.c_str(), 0755);
  if (mkdir(fresh.c_str(), 0755) != 0) return false;
  Log("soloist: downloading the player from Spotify\n");
  const std::string tgz = fresh + "/soloist.tar.gz";
  std::string out;
  if (Run({"/usr/bin/curl", "-fsSL", "--max-time", "300", "-o", tgz, kUrl}, &out) != 0) {
    Log("soloist: download failed: %s\n", out.c_str());
    return false;
  }
  if (Run({"/usr/bin/tar", "-xzf", tgz, "-C", fresh}, &out) != 0) {
    Log("soloist: cannot unpack the download: %s\n", out.c_str());
    return false;
  }
  unlink(tgz.c_str());
  if (!SignedBySpotify(fresh + "/soloist")) {
    Log("soloist: the download is not signed by Spotify; not using it\n");
    Run({"/bin/rm", "-rf", fresh});
    return false;
  }
  rename((base + "/bin").c_str(), old.c_str());
  if (rename(fresh.c_str(), (base + "/bin").c_str()) != 0) {
    rename(old.c_str(), (base + "/bin").c_str());
    return false;
  }
  Run({"/bin/rm", "-rf", old});
  Log("soloist: installed build of day %d\n", BuildDay(Bin()));
  return true;
}

// ---- State ------------------------------------------------------------------------------

std::mutex g_mu;
State g_state;
std::atomic<int> g_pid{0};
std::atomic<int> g_want_volume{-1};  // set again whenever the player signs in

template <typename F>
void Update(F f) {
  std::lock_guard<std::mutex> l(g_mu);
  f(g_state);
  g_state.version++;
}

NSString* Str(id v) { return [v isKindOfClass:[NSString class]] ? (NSString*)v : nil; }
NSDictionary* Dict(id v) { return [v isKindOfClass:[NSDictionary class]] ? (NSDictionary*)v : nil; }
NSArray* Arr(id v) { return [v isKindOfClass:[NSArray class]] ? (NSArray*)v : nil; }
std::string S(id v) {
  NSString* s = Str(v);
  return s ? std::string(s.UTF8String) : std::string();
}
int64_t I(id v) { return [v isKindOfClass:[NSNumber class]] ? [v longLongValue] : 0; }
bool B(id v) { return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : false; }
double F(id v) { return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : 0; }

std::string Name(NSDictionary* entity) {
  return S(Dict(Dict(entity[@"decorations"])[@"identity"])[@"name"]);
}

// An entity: uri, decorations.identity.name, .creators[].entity...,
// .parent.entity..., .visual_identity.cover[] {url, size}, .playback.duration_ms.
Track ParseTrack(NSDictionary* e) {
  Track t;
  if (!e) return t;
  t.uri = S(e[@"uri"]);
  NSDictionary* dec = Dict(e[@"decorations"]);
  t.title = S(Dict(dec[@"identity"])[@"name"]);
  for (id c in Arr(dec[@"creators"])) {
    const std::string n = Name(Dict(Dict(c)[@"entity"]));
    if (n.empty()) continue;
    if (!t.artist.empty()) t.artist += ", ";
    t.artist += n;
  }
  t.album = Name(Dict(Dict(dec[@"parent"])[@"entity"]));
  for (id c in Arr(Dict(dec[@"visual_identity"])[@"cover"])) {
    const std::string size = S(Dict(c)[@"size"]), url = S(Dict(c)[@"url"]);
    if (url.empty()) continue;
    if (size == "small" || t.cover_small.empty()) t.cover_small = url;
    if (size == "large" || size == "default" || t.cover_large.empty()) {
      if (t.cover_large.empty() || size == "large") t.cover_large = url;
    }
  }
  t.duration_ms = I(Dict(dec[@"playback"])[@"duration_ms"]);
  return t;
}

void ApplyPosition(State& s, NSDictionary* p) {
  if (!p) return;
  s.position_ms = I(p[@"position_ms"]);
  s.position_at_ms = p[@"timestamp_ms"] ? I(p[@"timestamp_ms"]) : NowMs();
  s.speed = [p[@"speed"] isKindOfClass:[NSNumber class]] ? F(p[@"speed"]) : 1.0;
}

void ApplyOptions(State& s, NSDictionary* o) {
  if (!o) return;
  if (o[@"shuffle"]) s.shuffle = B(o[@"shuffle"]);
  if (Str(o[@"repeat"])) s.repeat = S(o[@"repeat"]);
}

void Send(NSDictionary* cmd);

// A new connection to the player: it is asked for its state again once it
// says it is signed in (also after a reconnect, when nothing else changed).
std::atomic<bool> g_fresh_connection{false};

void HandleEvent(NSDictionary* m) {
  const std::string type = S(m[@"type"]);
  if (type == "auth_state") {
    const bool was = Get().logged_in;
    Update([&](State& s) {
      s.logged_in = B(m[@"logged_in"]);
      s.active = B(m[@"is_active"]);
      s.device_name = S(m[@"device_name"]);
    });
    const bool fresh = g_fresh_connection.exchange(false);
    if (Get().logged_in != was) Log("soloist: %s\n", Get().logged_in ? "signed in" : "not paired yet");
    if (Get().logged_in != was || fresh) {
      if (Get().logged_in) {  // what it plays, now that it can say
        Send(@{@"command" : @"get_state"});
        Send(@{@"command" : @"get_queue", @"limit" : @20});
        if (g_want_volume.load() >= 0) Send(@{@"command" : @"set_volume", @"volume" : @(g_want_volume.load())});
      }
    }
  } else if (type == "playback_state") {
    Update([&](State& s) {
      s.status = S(m[@"status"]);
      s.track = ParseTrack(Dict(m[@"item"]));
      s.context_uri = S(Dict(m[@"context"])[@"uri"]);
      ApplyPosition(s, Dict(m[@"position"]));
      ApplyOptions(s, Dict(m[@"options"]));
      if (m[@"is_active"]) s.active = B(m[@"is_active"]);
    });
  } else if (type == "track_changed") {
    Update([&](State& s) { s.track = ParseTrack(Dict(m[@"item"])); });
  } else if (type == "playback_changed") {
    Update([&](State& s) { s.status = S(m[@"status"]); });
  } else if (type == "device_changed") {
    Update([&](State& s) {
      s.active = B(m[@"is_active"]);
      if (Str(m[@"device_name"])) s.device_name = S(m[@"device_name"]);
    });
  } else if (type == "context_changed") {
    Update([&](State& s) { s.context_uri = S(Dict(m[@"context"])[@"uri"]); });
  } else if (type == "options_changed") {
    Update([&](State& s) { ApplyOptions(s, Dict(m[@"options"])); });
  } else if (type == "position_sync") {
    Update([&](State& s) { ApplyPosition(s, Dict(m[@"position"])); });
  } else if (type == "queue_changed") {
    Update([&](State& s) {
      s.upcoming.clear();
      for (id q in Arr(m[@"upcoming"])) s.upcoming.push_back(ParseTrack(Dict(Dict(q)[@"item"])));
    });
  } else if (type == "error") {
    Log("soloist: error: %s\n", S(m[@"message"]).c_str());
  }
}

// ---- The WebSocket ------------------------------------------------------------------------

std::mutex g_ws_mu;
NSURLSessionWebSocketTask* g_ws = nil;  // guarded by g_ws_mu
std::atomic<bool> g_ws_up{false};

void Receive(NSURLSessionWebSocketTask* task) {
  [task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage* msg, NSError* err) {
    if (err || !msg) {
      bool current = false;
      {
        std::lock_guard<std::mutex> l(g_ws_mu);
        current = (g_ws == task);
      }
      if (current) {
        if (err && err.code != NSURLErrorCancelled)
          Log("soloist: socket receive error: %s\n", err.localizedDescription.UTF8String);
        g_ws_up.store(false);
      }
      return;
    }
    @autoreleasepool {
      NSData* data = msg.type == NSURLSessionWebSocketMessageTypeString
                         ? [msg.string dataUsingEncoding:NSUTF8StringEncoding]
                         : msg.data;
      @try {
        if (NSDictionary* m = Dict([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]))
          HandleEvent(m);
      } @catch (NSException* e) {
        Log("soloist: unexpected message: %s\n", e.reason.UTF8String);
      }
    }
    Receive(task);
  }];
}

void Send(NSDictionary* cmd) {
  @autoreleasepool {
    NSMutableDictionary* m = [cmd mutableCopy];
    m[@"type"] = @"command";
    NSData* d = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
    NSString* s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    NSURLSessionWebSocketTask* task = nil;
    {
      std::lock_guard<std::mutex> l(g_ws_mu);
      if (!g_ws || !g_ws_up.load()) return;
      task = g_ws;
    }
    [task sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:s]
        completionHandler:^(NSError* e) {
          if (!e) return;
          bool current = false;
          {
            std::lock_guard<std::mutex> l(g_ws_mu);
            current = (g_ws == task);
          }
          if (current) {
            if (e.code != NSURLErrorCancelled)
              Log("soloist: socket send error: %s\n", e.localizedDescription.UTF8String);
            g_ws_up.store(false);
          }
        }];
  }
}

bool Connect(int port) {
  @autoreleasepool {
    static NSURLSession* session = [NSURLSession
        sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"ws://127.0.0.1:%d", port]];
    NSURLSessionWebSocketTask* t = [session webSocketTaskWithURL:url];
    t.maximumMessageSize = 4 << 20;
    {
      std::lock_guard<std::mutex> l(g_ws_mu);
      [g_ws cancel];
      g_ws = t;
    }
    g_ws_up.store(true);
    g_fresh_connection.store(true);
    [t resume];
    Receive(t);
    Send(@{@"command" : @"get_auth_state"});  // the rest once it is signed in
    return true;
  }
}

// ---- Running the player ---------------------------------------------------------------------

// Stops a player left over from an earlier run (ours: its pid file and path).
void StopStale() {
  const int pid = atoi(ReadFile(DataDir() + "/soloist.pid").c_str());
  if (pid <= 1) return;
  char path[PROC_PIDPATHINFO_MAXSIZE] = {};
  if (proc_pidpath(pid, path, sizeof path) <= 0) return;
  if (std::string(path).find("macIV-spotify-radio/soloist/bin") == std::string::npos) return;
  Log("soloist: stopping a player left from before (pid %d)\n", pid);
  kill(pid, SIGTERM);
  for (int i = 0; i < 30 && kill(pid, 0) == 0; i++) usleep(100000);
  if (kill(pid, 0) == 0) kill(pid, SIGKILL);
}

// The shell: runs the player in the background and stops it when the game
// (this process) is gone; exits with the player's code when it stops itself.
constexpr const char* kWatch =
    "\"$0\" \"$@\" & s=$!\n"
    "trap 'kill $s 2>/dev/null' EXIT HUP TERM\n"
    "while kill -0 $GTA_PID 2>/dev/null; do\n"
    "  if ! kill -0 $s 2>/dev/null; then wait $s; c=$?; trap - EXIT; exit $c; fi\n"
    "  sleep 1\n"
    "done\n";

pid_t Launch() {
  const std::string data = DataDir(), cache = Cache();
  Run({"/bin/mkdir", "-p", data, cache});
  unlink((data + "/ws.port").c_str());
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, PlayerLog().c_str(),
                                   O_WRONLY | O_CREAT | O_TRUNC, 0644);
  posix_spawn_file_actions_adddup2(&fa, STDOUT_FILENO, STDERR_FILENO);
  const std::string bin = Bin();
  std::vector<std::string> args = {"/bin/sh", "-c", kWatch, bin, "--device-name", kDeviceName,
                                   "--data-dir", data, "--cache-dir", cache, "--cache-size", "200",
                                   "--initial-volume", "0", "--ws", "127.0.0.1:0"};
  std::vector<char*> argv;
  for (std::string& a : args) argv.push_back(a.data());
  argv.push_back(nullptr);
  std::vector<std::string> env_s;
  for (char** e = environ; *e; e++) env_s.push_back(*e);
  env_s.push_back("GTA_PID=" + std::to_string(getpid()));
  std::vector<char*> envp;
  for (std::string& e : env_s) envp.push_back(e.data());
  envp.push_back(nullptr);
  pid_t pid = 0;
  const int rc = posix_spawn(&pid, "/bin/sh", &fa, nullptr, argv.data(), envp.data());
  posix_spawn_file_actions_destroy(&fa);
  return rc == 0 ? pid : 0;
}

void SetProblem(const std::string& p) {
  if (Get().problem != p && !p.empty()) Log("soloist: %s\n", p.c_str());
  Update([&](State& s) { s.problem = p; });
}

// Why the player stopped, from its log.
std::string WhyStopped(int code) {
  if (code == kExitExpired) return "expired";
  const std::string log = ReadFile(PlayerLog());
  if (log.find("API key") != std::string::npos || log.find("api key") != std::string::npos ||
      log.find("api-key") != std::string::npos)
    return "no key";
  return "stopped (exit " + std::to_string(code) + ")";
}

void Loop() {
  using namespace std::chrono_literals;
  int failures = 0;
  for (;;) {
    // Installed, and not about to expire.
    if (!Exists(Bin())) {
      Update([](State& s) { s.installed = false; });
      if (!Download()) {
        SetProblem("cannot download the Soloist player (see the log)");
        std::this_thread::sleep_for(60s);
        continue;
      }
    }
    int day = BuildDay(Bin());
    if (day >= 0 && Today() - day >= kExpiryDays - kRenewDays) {
      Log("soloist: the player was built %d days ago; getting a newer one\n", Today() - day);
      if (Download()) day = BuildDay(Bin());
    }
    Update([](State& s) { s.installed = true; });
    if (day >= 0 && Today() - day >= kExpiryDays) {
      SetProblem("the Soloist player expired and no newer one is out yet");
      std::this_thread::sleep_for(6h);
      continue;
    }

    StopStale();
    g_want_volume.store(-1);  // it starts at 0 until the capture holds it
    const pid_t sh = Launch();
    if (!sh) {
      SetProblem("cannot start the Soloist player");
      std::this_thread::sleep_for(30s);
      continue;
    }
    // Up once it has written its port.
    int port = 0;
    for (int i = 0; i < 200 && !port; i++) {
      int status;
      if (waitpid(sh, &status, WNOHANG) == sh) break;
      port = atoi(ReadFile(DataDir() + "/ws.port").c_str());
      if (!port) std::this_thread::sleep_for(100ms);
    }
    if (port) {
      g_pid.store(atoi(ReadFile(DataDir() + "/soloist.pid").c_str()));
      Update([](State& s) {
        s.running = true;
        s.has_key = true;
        s.problem.clear();
      });
      Log("soloist: running (pid %d, port %d)\n", g_pid.load(), port);
      failures = 0;
      Connect(port);
    }
    // Watch it; reconnect the socket if it drops while the player runs.
    int status = 0;
    for (;;) {
      if (waitpid(sh, &status, WNOHANG) == sh) break;
      if (port && !g_ws_up.load()) {
        std::this_thread::sleep_for(1s);
        if (waitpid(sh, &status, WNOHANG) == sh) break;
        Log("soloist: the connection to the player dropped; reconnecting\n");
        Connect(port);
      }
      std::this_thread::sleep_for(500ms);
    }
    g_pid.store(0);
    g_ws_up.store(false);
    const int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    const std::string why = WhyStopped(code);
    Update([&](State& s) {
      s.running = false;
      s.active = false;
      s.status.clear();
      if (why == "no key") s.has_key = false;
    });
    if (why == "expired") {
      Log("soloist: the player expired; getting a newer one\n");
      Download();
      continue;
    }
    SetProblem(why == "no key" ? "no Soloist key saved yet" : "the Soloist player " + why);
    failures = std::min(failures + 1, 6);
    std::this_thread::sleep_for(std::chrono::seconds(why == "no key" ? 10 : 2 << failures));
  }
}

void StopOnExit() {
  const int pid = g_pid.load();
  if (pid > 0) kill(pid, SIGTERM);
}

}  // namespace

int64_t State::PositionNow() const {
  int64_t p = position_ms;
  if (Playing() && position_at_ms > 0) p += int64_t(double(NowMs() - position_at_ms) * (speed > 0 ? speed : 1));
  if (track.duration_ms > 0) p = std::min(p, track.duration_ms);
  return std::max<int64_t>(p, 0);
}

std::string DataDir() { return Base() + "/data"; }

std::string KeyCommand() {
  return "\"" + Bin() + "\" setup-api-key --data-dir \"" + DataDir() + "\"";
}

void Start() {
  static std::once_flag once;
  std::call_once(once, [] {
    std::thread(Loop).detach();
    atexit(StopOnExit);
  });
}

State Get() {
  std::lock_guard<std::mutex> l(g_mu);
  return g_state;
}

int Pid() { return g_pid.load(); }

void Play(const std::string& uri) {
  if (uri.empty()) {
    Send(@{@"command" : @"play"});
  } else {
    Send(@{@"command" : @"play", @"uri" : @(uri.c_str())});
  }
}
void Pause() { Send(@{@"command" : @"pause"}); }
void Next() { Send(@{@"command" : @"skip_next"}); }
void Prev() { Send(@{@"command" : @"skip_prev"}); }
void Seek(int64_t ms) { Send(@{@"command" : @"seek", @"position_ms" : @(ms)}); }
void SetShuffle(bool on) { Send(@{@"command" : @"set_shuffle", @"enabled" : @(on)}); }
void SetRepeat(const std::string& mode) {
  Send(@{@"command" : @"set_repeat_context", @"enabled" : @(mode == "context")});
  Send(@{@"command" : @"set_repeat_track", @"enabled" : @(mode == "track")});
}
void AddToQueue(const std::string& uri) { Send(@{@"command" : @"add_to_queue", @"uri" : @(uri.c_str())}); }
void Activate() { Send(@{@"command" : @"activate"}); }
void Radio(const std::string& uri) {
  // spotify:<kind>:<id> -> spotify:station:<kind>:<id>
  const size_t a = uri.find(':'), b = uri.find(':', a + 1);
  if (a == std::string::npos || b == std::string::npos) return;
  const std::string kind = uri.substr(a + 1, b - a - 1);
  if (kind != "track" && kind != "artist" && kind != "album" && kind != "playlist") return;
  const std::string station = "spotify:station:" + kind + ":" + uri.substr(b + 1);
  std::thread([uri, kind, station] {
    using namespace std::chrono_literals;
    Log("soloist: radio for %s\n", uri.c_str());
    Send(@{@"command" : @"set_shuffle", @"enabled" : @NO});
    Send(@{@"command" : @"set_repeat_context", @"enabled" : @NO});
    Send(@{@"command" : @"set_repeat_track", @"enabled" : @NO});
    const bool seed = kind == "track";
    const int volume = g_want_volume.load();
    // A station starts with a song of its own: muted, the song asked for is
    // queued and skipped to once the station has loaded its first one.
    if (seed && volume > 0) Send(@{@"command" : @"set_volume", @"volume" : @0});
    Send(@{@"command" : @"play", @"uri" : @(station.c_str())});
    if (seed) {
      auto loaded = [&] {
        const State st = Get();
        return st.context_uri == station && !st.track.uri.empty() && st.Playing();
      };
      for (int i = 0; i < 50 && !loaded(); i++) std::this_thread::sleep_for(100ms);
      if (loaded() && Get().track.uri != uri) {
        Send(@{@"command" : @"add_to_queue", @"uri" : @(uri.c_str())});
        std::this_thread::sleep_for(300ms);
        Send(@{@"command" : @"skip_next"});
        for (int i = 0; i < 30 && Get().track.uri != uri; i++) std::this_thread::sleep_for(100ms);
      }
      if (volume > 0) Send(@{@"command" : @"set_volume", @"volume" : @(g_want_volume.load() > 0 ? g_want_volume.load() : volume)});
    }
  }).detach();
}

void SetVolume(int percent) {
  g_want_volume.store(std::clamp(percent, 0, 100));
  Send(@{@"command" : @"set_volume", @"volume" : @(g_want_volume.load())});
}

}  // namespace soloist
