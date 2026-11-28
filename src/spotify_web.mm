// Spotify's Web API for the overlay: sign-in, your library, search, and
// starting a song within its playlist or album on the Soloist player.
//
// Sign-in is OAuth with PKCE in your browser, as your own Spotify app: its
// Client ID is in ~/Library/Application Support/macIV-spotify-radio/client-id
// (./install.sh --client-id), and the app must list the redirect URI
// http://127.0.0.1:8989/login (the one Spotifast's personal app uses too).
// Without one it signs in as Spotify's desktop client identity (port 8898),
// whose shared quota is usually used up. The login (a refresh token) is kept
// in .../macIV-spotify-radio/web-token.json, readable only by you.

#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <functional>
#include <map>
#include <mutex>
#include <set>
#include <thread>

#include "soloist.h"
#include "spotify_tap.h"
#include "spotify_web.h"

using spotify_radio::Log;

namespace spotify_web {
namespace {

constexpr const char* kSharedClientId = "65b708073fc0480ea92a077233ca87bd";

NSString* Dir() {
  return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/macIV-spotify-radio"];
}

// Your app's Client ID (32 hex digits), or the shared one.
NSString* ClientId() {
  NSString* s = [NSString stringWithContentsOfFile:[Dir() stringByAppendingPathComponent:@"client-id"]
                                          encoding:NSUTF8StringEncoding
                                             error:nil];
  s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  return s.length == 32 ? s : @(kSharedClientId);
}
int Port() { return [ClientId() isEqualToString:@(kSharedClientId)] ? 8898 : 8989; }
constexpr const char* kScopes =
    "user-library-read user-library-modify playlist-read-private playlist-read-collaborative "
    "user-read-recently-played user-top-read user-read-private user-read-playback-state "
    "user-modify-playback-state";

NSString* TokenPath() { return [Dir() stringByAppendingPathComponent:@"web-token.json"]; }

dispatch_queue_t Queue() {
  static dispatch_queue_t q = dispatch_queue_create("spotify-radio.web", DISPATCH_QUEUE_SERIAL);
  return q;
}

// A number from JSON (null, missing or not a number: 0).
double JNum(id v) { return [v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]] ? [v doubleValue] : 0; }

std::atomic<uint64_t> g_version{1};
void Bump() { g_version.fetch_add(1); }

// ---- The login ------------------------------------------------------------------------------

std::mutex g_tok_mu;
NSString* g_access = nil;
NSString* g_refresh = nil;
double g_expires = 0;
std::string g_signin_status;
bool g_loaded = false;

void LoadToken() {
  std::lock_guard<std::mutex> l(g_tok_mu);
  if (g_loaded) return;
  g_loaded = true;
  NSData* d = [NSData dataWithContentsOfFile:TokenPath()];
  NSDictionary* j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
  if (![j isKindOfClass:[NSDictionary class]]) return;
  // A login belongs to the app it was made with.
  if (![j[@"client_id"] isEqual:ClientId()]) return;
  g_refresh = [j[@"refresh_token"] isKindOfClass:[NSString class]] ? j[@"refresh_token"] : nil;
  g_access = [j[@"access_token"] isKindOfClass:[NSString class]] ? j[@"access_token"] : nil;
  g_expires = JNum(j[@"expires_at"]);
}

void SaveTokenLocked() {
  NSDictionary* j = @{
    @"refresh_token" : g_refresh ?: @"",
    @"access_token" : g_access ?: @"",
    @"expires_at" : @(g_expires),
    @"client_id" : ClientId(),
  };
  NSData* d = [NSJSONSerialization dataWithJSONObject:j options:0 error:nil];
  [[NSFileManager defaultManager] createDirectoryAtPath:[TokenPath() stringByDeletingLastPathComponent]
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  [d writeToFile:TokenPath() atomically:YES];
  chmod(TokenPath().fileSystemRepresentation, 0600);
}

// POSTs a form to Spotify's token endpoint; the reply's JSON, or nil.
NSDictionary* TokenRequest(NSDictionary<NSString*, NSString*>* form) {
  NSMutableURLRequest* r =
      [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://accounts.spotify.com/api/token"]];
  r.HTTPMethod = @"POST";
  [r setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
  NSMutableArray* parts = [NSMutableArray array];
  NSCharacterSet* ok = [NSCharacterSet characterSetWithCharactersInString:
                                           @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
  for (NSString* k in form)
    [parts addObject:[NSString stringWithFormat:@"%@=%@", k,
                                                [form[k] stringByAddingPercentEncodingWithAllowedCharacters:ok]]];
  r.HTTPBody = [[parts componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
  __block NSDictionary* out = nil;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  [[[NSURLSession sharedSession] dataTaskWithRequest:r
                                   completionHandler:^(NSData* d, NSURLResponse* resp, NSError* e) {
                                     if (d && !e) {
                                       id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                                       if ([j isKindOfClass:[NSDictionary class]]) out = j;
                                     }
                                     dispatch_semaphore_signal(sem);
                                   }] resume];
  dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
  return out;
}

void TakeToken(NSDictionary* j) {
  std::lock_guard<std::mutex> l(g_tok_mu);
  g_access = j[@"access_token"];
  if ([j[@"refresh_token"] isKindOfClass:[NSString class]]) g_refresh = j[@"refresh_token"];
  g_expires = [NSDate date].timeIntervalSince1970 + JNum(j[@"expires_in"]);
  SaveTokenLocked();
}

// A valid access token (refreshed when due), or nil when signed out.
NSString* AccessToken(bool force_refresh = false) {
  LoadToken();
  NSString* refresh;
  {
    std::lock_guard<std::mutex> l(g_tok_mu);
    if (!force_refresh && g_access.length && [NSDate date].timeIntervalSince1970 < g_expires - 60)
      return g_access;
    refresh = g_refresh;
  }
  if (!refresh.length) return nil;
  NSDictionary* j = TokenRequest(@{
    @"grant_type" : @"refresh_token",
    @"refresh_token" : refresh,
    @"client_id" : ClientId(),
  });
  if (![j[@"access_token"] isKindOfClass:[NSString class]]) {
    Log("web: refreshing the login failed: %s\n",
        [[j description] ?: @"no reply" UTF8String]);
    if ([j[@"error"] isEqual:@"invalid_grant"]) {  // revoked: signed out
      std::lock_guard<std::mutex> l(g_tok_mu);
      g_refresh = nil;
      g_access = nil;
      SaveTokenLocked();
      Bump();
    }
    return nil;
  }
  TakeToken(j);
  std::lock_guard<std::mutex> l(g_tok_mu);
  return g_access;
}

NSString* Base64Url(NSData* d) {
  return [[[[d base64EncodedStringWithOptions:0] stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
      stringByReplacingOccurrencesOfString:@"/"
                                withString:@"_"] stringByReplacingOccurrencesOfString:@"="
                                                                           withString:@""];
}

NSString* Random(int n) {
  NSMutableData* d = [NSMutableData dataWithLength:n];
  arc4random_buf(d.mutableBytes, n);
  return Base64Url(d);
}

void SetStatus(const std::string& s) {
  {
    std::lock_guard<std::mutex> l(g_tok_mu);
    g_signin_status = s;
  }
  Bump();
}

std::string Param(const std::string& query, const std::string& key) {
  size_t at = 0;
  while (at < query.size()) {
    size_t amp = query.find('&', at);
    if (amp == std::string::npos) amp = query.size();
    const std::string kv = query.substr(at, amp - at);
    const size_t eq = kv.find('=');
    if (eq != std::string::npos && kv.substr(0, eq) == key) {
      NSString* v = [@(kv.substr(eq + 1).c_str()) stringByRemovingPercentEncoding];
      return v ? v.UTF8String : "";
    }
    at = amp + 1;
  }
  return "";
}

void SignInThread() {
  @autoreleasepool {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    sockaddr_in a = {};
    a.sin_family = AF_INET;
    a.sin_port = htons(Port());
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (fd < 0 || bind(fd, (sockaddr*)&a, sizeof a) != 0 || listen(fd, 4) != 0) {
      if (fd >= 0) close(fd);
      SetStatus("");
      Log("web: cannot listen on 127.0.0.1:%d for the sign-in\n", Port());
      return;
    }
    NSString* verifier = Random(48);
    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
    NSData* vd = [verifier dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA256(vd.bytes, CC_LONG(vd.length), hash);
    NSString* challenge = Base64Url([NSData dataWithBytes:hash length:sizeof hash]);
    NSString* state = Random(12);
    NSString* redirect = [NSString stringWithFormat:@"http://127.0.0.1:%d/login", Port()];
    NSURLComponents* c = [NSURLComponents componentsWithString:@"https://accounts.spotify.com/authorize"];
    c.queryItems = @[
      [NSURLQueryItem queryItemWithName:@"client_id" value:ClientId()],
      [NSURLQueryItem queryItemWithName:@"response_type" value:@"code"],
      [NSURLQueryItem queryItemWithName:@"redirect_uri" value:redirect],
      [NSURLQueryItem queryItemWithName:@"code_challenge_method" value:@"S256"],
      [NSURLQueryItem queryItemWithName:@"code_challenge" value:challenge],
      [NSURLQueryItem queryItemWithName:@"state" value:state],
      [NSURLQueryItem queryItemWithName:@"scope" value:@(kScopes)],
      [NSURLQueryItem queryItemWithName:@"show_dialog" value:@"true"],
    ];
    NSURL* url = c.URL;
    dispatch_async(dispatch_get_main_queue(), ^{
      [[NSWorkspace sharedWorkspace] openURL:url];
    });
    SetStatus("waiting for you to sign in, in your browser");
    // Up to 10 minutes for the browser to come back.
    timeval tv = {600, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    std::string code, error = "timed out";
    for (;;) {
      const int cfd = accept(fd, nullptr, nullptr);
      if (cfd < 0) break;
      timeval ctv = {5, 0};
      setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &ctv, sizeof ctv);
      char buf[4096];
      const ssize_t n = recv(cfd, buf, sizeof buf - 1, 0);
      std::string req(buf, n > 0 ? size_t(n) : 0);
      const size_t sp1 = req.find(' '), sp2 = req.find(' ', sp1 + 1);
      const std::string path = sp1 == std::string::npos || sp2 == std::string::npos
                                   ? ""
                                   : req.substr(sp1 + 1, sp2 - sp1 - 1);
      if (path.rfind("/login?", 0) != 0) {
        const char* nf = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        send(cfd, nf, strlen(nf), 0);
        close(cfd);
        continue;
      }
      const std::string q = path.substr(7);
      const bool ok = Param(q, "state") == state.UTF8String;
      code = ok ? Param(q, "code") : "";
      error = ok ? Param(q, "error") : "the reply did not match";
      const std::string body =
          code.empty()
              ? "<html><body style='font:16px -apple-system;background:#111;color:#eee;padding:40px'>"
                "Spotify sign-in did not finish (" + error + "). Try again from the game.</body></html>"
              : "<html><body style='font:16px -apple-system;background:#111;color:#eee;padding:40px'>"
                "Signed in to Spotify. Go back to GTA IV; this tab can close.</body></html>";
      const std::string resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: " +
                               std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n" + body;
      send(cfd, resp.data(), resp.size(), 0);
      close(cfd);
      break;
    }
    close(fd);
    if (code.empty()) {
      Log("web: sign-in did not finish: %s\n", error.c_str());
      SetStatus("");
      return;
    }
    NSDictionary* j = TokenRequest(@{
      @"grant_type" : @"authorization_code",
      @"code" : @(code.c_str()),
      @"redirect_uri" : redirect,
      @"client_id" : ClientId(),
      @"code_verifier" : verifier,
    });
    if (![j[@"access_token"] isKindOfClass:[NSString class]]) {
      Log("web: sign-in failed: %s\n", [[j description] ?: @"no reply" UTF8String]);
      SetStatus("");
      return;
    }
    TakeToken(j);
    Log("web: signed in\n");
    SetStatus("");
    // Back to the game.
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSApp activateIgnoringOtherApps:YES];
    });
  }
}

// ---- Calls --------------------------------------------------------------------------------

// Calls the Web API (a path under /v1, or a full URL); the JSON reply (an
// empty dictionary for 204), or nil, with the HTTP status in *status.
NSDictionary* Api(NSString* method, NSString* path, NSDictionary* body = nil, long* status = nullptr) {
  for (int attempt = 0; attempt < 3; attempt++) {
    NSString* tok = AccessToken(attempt > 0 && status && *status == 401);
    if (!tok) {
      if (status) *status = 401;
      return nil;
    }
    NSURL* url = [path hasPrefix:@"https://"]
                     ? [NSURL URLWithString:path]
                     : [NSURL URLWithString:[@"https://api.spotify.com/v1" stringByAppendingString:path]];
    NSMutableURLRequest* r = [NSMutableURLRequest requestWithURL:url];
    r.HTTPMethod = method;
    r.timeoutInterval = 20;
    [r setValue:[@"Bearer " stringByAppendingString:tok] forHTTPHeaderField:@"Authorization"];
    if (body) {
      [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
      r.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    }
    __block NSData* data = nil;
    __block long code = 0;
    __block double retry_after = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession]
        dataTaskWithRequest:r
          completionHandler:^(NSData* d, NSURLResponse* resp, NSError* e) {
            data = d;
            if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
              NSHTTPURLResponse* h = (NSHTTPURLResponse*)resp;
              code = h.statusCode;
              retry_after = [[h valueForHTTPHeaderField:@"Retry-After"] doubleValue];
            }
            dispatch_semaphore_signal(sem);
          }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (status) *status = code;
    if (code == 401) continue;  // the token went stale: refresh and retry
    if (code == 429 && attempt < 2) {
      Log("web: rate limited for %.0f s\n", retry_after);
      [NSThread sleepForTimeInterval:std::min(std::max(retry_after, 1.0), 10.0)];
      continue;
    }
    if (code == 204) return @{};
    if (code < 200 || code >= 300) {
      Log("web: %s %s: HTTP %ld\n", method.UTF8String, path.UTF8String, code);
      return nil;
    }
    id j = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : @{};
    return [j isKindOfClass:[NSDictionary class]] ? j : @{};
  }
  return nil;
}

NSString* Enc(const std::string& s) {
  return [@(s.c_str()) stringByAddingPercentEncodingWithAllowedCharacters:
                           [NSCharacterSet characterSetWithCharactersInString:
                                               @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]];
}

NSDictionary* D(id v) { return [v isKindOfClass:[NSDictionary class]] ? v : nil; }
// A number from JSON (null, missing or not a number: 0).
double Num(id v) { return JNum(v); }
NSArray* A(id v) { return [v isKindOfClass:[NSArray class]] ? v : nil; }
std::string Str(id v) { return [v isKindOfClass:[NSString class]] ? std::string([v UTF8String]) : ""; }

// The smallest image of at least 60 px (lists show them small).
std::string SmallImage(NSArray* images) {
  std::string best;
  long best_w = 1 << 30;
  for (id i in images) {
    const long w = long(Num(D(i)[@"width"]));
    const std::string u = Str(D(i)[@"url"]);
    if (u.empty()) continue;
    if (best.empty() || (w >= 60 && w < best_w) || (!w && best_w == (1 << 30))) {
      best = u;
      best_w = w ? w : best_w;
    }
  }
  return best;
}

std::string Join(NSArray* artists) {
  std::string out;
  for (id a in artists) {
    const std::string n = Str(D(a)[@"name"]);
    if (n.empty()) continue;
    if (!out.empty()) out += ", ";
    out += n;
  }
  return out;
}

Item TrackItem(NSDictionary* t, const std::string& image = "") {
  Item it;
  it.kind = Item::Track;
  it.uri = Str(t[@"uri"]);
  it.title = Str(t[@"name"]);
  it.subtitle = Join(A(t[@"artists"]));
  it.image = image.empty() ? SmallImage(A(D(t[@"album"])[@"images"])) : image;
  it.duration_ms = int64_t(Num(t[@"duration_ms"]));
  return it;
}

Item ListItem(NSDictionary* p, Item::Kind kind) {
  Item it;
  it.kind = kind;
  it.uri = Str(p[@"uri"]);
  it.title = Str(p[@"name"]);
  it.image = SmallImage(A(p[@"images"]));
  if (kind == Item::Playlist) {
    it.count = int(Num((D(p[@"tracks"]) ?: D(p[@"items"]))[@"total"]));
    it.subtitle = Str(D(p[@"owner"])[@"display_name"]);
  } else if (kind == Item::Album) {
    it.subtitle = Join(A(p[@"artists"]));
    it.count = int(Num(p[@"total_tracks"]));
  } else if (kind == Item::Artist) {
    it.subtitle = "Artist";
  }
  return it;
}

Item Heading(const char* title) {
  Item it;
  it.kind = Item::Heading;
  it.title = title;
  return it;
}

// ---- Lists ------------------------------------------------------------------------------------

struct Entry {
  Page page;
  std::string next;  // the next page's URL
  double fetched = 0;
};
std::mutex g_mu;
std::map<std::string, Entry> g_pages;

void Store(const std::string& key, const std::function<void(Entry&)>& f) {
  {
    std::lock_guard<std::mutex> l(g_mu);
    Entry& e = g_pages[key];
    f(e);
    e.page.version++;
  }
  Bump();
}

std::string Id(const std::string& key) { return key.substr(key.find(':') + 1); }

// Tracks from a paged list of {track} (liked, recent) or {track|item} (playlist).
void AddTracks(Entry& e, NSArray* items, bool dedupe_runs) {
  for (id x in items) {
    NSDictionary* t = D(D(x)[@"track"]) ?: D(D(x)[@"item"]);
    if (!t || ![t[@"type"] isEqual:@"track"] || Num(t[@"is_local"]) != 0) continue;
    Item it = TrackItem(t);
    if (dedupe_runs && !e.page.items.empty() && e.page.items.back().uri == it.uri) continue;
    e.page.items.push_back(it);
  }
}

// Fetches one page of `key` (from `next` if given).
void Fetch(const std::string& key, const std::string& next) {
  NSString* url = next.empty() ? nil : @(next.c_str());
  long status = 0;
  const bool first = next.empty();
  auto fail = [&](const char* what) {
    Store(key, [&](Entry& e) {
      e.page.loading = false;
      e.page.error = status == 401 ? "not signed in" : what;
    });
  };
  if (key == "liked" || key == "recent" || key.rfind("playlist:", 0) == 0) {
    if (!url) {
      if (key == "liked") url = @"/me/tracks?limit=50";
      else if (key == "recent") url = @"/me/player/recently-played?limit=50";
      else
        url = [NSString stringWithFormat:@"/playlists/%s/tracks?limit=100", Id(key).c_str()];
    }
    NSDictionary* j = Api(@"GET", url, nil, &status);
    if (!j && key.rfind("playlist:", 0) == 0 && first && status == 404) {
      // Spotify renamed this for some apps in 2026.
      url = [NSString stringWithFormat:@"/playlists/%s/items?limit=100", Id(key).c_str()];
      j = Api(@"GET", url, nil, &status);
    }
    const bool playlist = key.rfind("playlist:", 0) == 0;
    if (!j && playlist && first && (status == 403 || status == 404)) {
      // Personal apps may list only your own playlists' songs (Spotify,
      // 2026): offer the playlist itself.
      Store(key, [&](Entry& e) {
        e.page.items.clear();
        Item it;
        it.kind = Item::Playlist;
        it.uri = "spotify:playlist:" + Id(key);
        it.title = "Play this playlist";
        it.subtitle = "Spotify lets apps list songs only in your own playlists";
        e.page.items.push_back(it);
        e.page.context_uri = it.uri;
        e.page.loading = false;
        e.page.error.clear();
      });
      return;
    }
    if (!j) return fail("could not load this list");
    Store(key, [&](Entry& e) {
      if (first) e.page.items.clear();
      AddTracks(e, A(j[@"items"]), key == "recent");
      e.next = key == "recent" ? "" : Str(j[@"next"]);
      e.page.more = !e.next.empty();
      e.page.loading = false;
      e.page.error.clear();
      if (key == "liked") e.page.title = "Liked Songs";
      if (key == "recent") e.page.title = "Recently played";
      if (key.rfind("playlist:", 0) == 0) e.page.context_uri = "spotify:playlist:" + Id(key);
    });
  } else if (key == "playlists") {
    NSDictionary* j = Api(@"GET", url ?: @"/me/playlists?limit=50", nil, &status);
    if (!j) return fail("could not load your playlists");
    Store(key, [&](Entry& e) {
      if (first) e.page.items.clear();
      for (id p in A(j[@"items"]))
        if (D(p)) e.page.items.push_back(ListItem(D(p), Item::Playlist));
      e.next = Str(j[@"next"]);
      e.page.more = !e.next.empty();
      e.page.loading = false;
      e.page.error.clear();
      e.page.title = "Playlists";
    });
  } else if (key.rfind("album:", 0) == 0) {
    NSDictionary* j = Api(@"GET", [NSString stringWithFormat:@"/albums/%s", Id(key).c_str()], nil, &status);
    if (!j) return fail("could not load this album");
    const std::string image = SmallImage(A(j[@"images"]));
    Store(key, [&](Entry& e) {
      e.page.items.clear();
      for (id t in A(D(j[@"tracks"])[@"items"]))
        if (D(t)) e.page.items.push_back(TrackItem(D(t), image));
      e.page.title = Str(j[@"name"]);
      e.page.context_uri = Str(j[@"uri"]);
      e.page.loading = false;
      e.page.error.clear();
    });
  } else if (key.rfind("artist:", 0) == 0) {
    const std::string aid = Id(key);
    NSDictionary* a = Api(@"GET", [NSString stringWithFormat:@"/artists/%s", aid.c_str()], nil, &status);
    NSDictionary* top = Api(@"GET", [NSString stringWithFormat:@"/artists/%s/top-tracks?market=from_token", aid.c_str()]);
    if (!A(top[@"tracks"]).count && a) {
      // Personal apps cannot ask for top tracks (Spotify, 2026): the
      // artist's songs from a search instead.
      const std::string name = Str(a[@"name"]);
      NSDictionary* found = Api(@"GET", [NSString stringWithFormat:@"/search?q=%@&type=track&limit=10",
                                                                   Enc("artist:\"" + name + "\"")]);
      NSMutableArray* tracks = [NSMutableArray array];
      for (id t in A(D(found[@"tracks"])[@"items"]))
        if (D(t)) [tracks addObject:t];
      top = @{@"tracks" : tracks};
    }
    NSDictionary* albums = Api(
        @"GET", [NSString stringWithFormat:@"/artists/%s/albums?include_groups=album,single&limit=10", aid.c_str()]);
    if (!a && !top) return fail("could not load this artist");
    Store(key, [&](Entry& e) {
      e.page.items.clear();
      if (A(top[@"tracks"]).count) e.page.items.push_back(Heading("Popular"));
      for (id t in A(top[@"tracks"]))
        if (D(t)) e.page.items.push_back(TrackItem(D(t)));
      if (A(albums[@"items"]).count) e.page.items.push_back(Heading("Albums and singles"));
      for (id al in A(albums[@"items"]))
        if (D(al)) e.page.items.push_back(ListItem(D(al), Item::Album));
      e.page.title = Str(a[@"name"]);
      e.page.loading = false;
      e.page.error.clear();
    });
  } else if (key.rfind("search:", 0) == 0) {
    NSString* path = [NSString stringWithFormat:@"/search?q=%@&type=track,artist,album,playlist&limit=10",
                                                Enc(Id(key))];
    NSDictionary* j = Api(@"GET", path, nil, &status);
    if (!j) return fail("search failed");
    Store(key, [&](Entry& e) {
      e.page.items.clear();
      NSArray* tracks = A(D(j[@"tracks"])[@"items"]);
      NSArray* artists = A(D(j[@"artists"])[@"items"]);
      NSArray* albums = A(D(j[@"albums"])[@"items"]);
      NSArray* playlists = A(D(j[@"playlists"])[@"items"]);
      if (tracks.count) e.page.items.push_back(Heading("Songs"));
      for (id t in tracks)
        if (D(t)) e.page.items.push_back(TrackItem(D(t)));
      if (artists.count) e.page.items.push_back(Heading("Artists"));
      int n = 0;
      for (id a in artists)
        if (D(a) && n++ < 4) e.page.items.push_back(ListItem(D(a), Item::Artist));
      if (albums.count) e.page.items.push_back(Heading("Albums"));
      n = 0;
      for (id a in albums)
        if (D(a) && n++ < 6) e.page.items.push_back(ListItem(D(a), Item::Album));
      if (playlists.count) e.page.items.push_back(Heading("Playlists"));
      n = 0;
      for (id p in playlists)
        if (D(p) && n++ < 6) e.page.items.push_back(ListItem(D(p), Item::Playlist));
      e.page.title = "Search";
      e.page.loading = false;
      e.page.error = e.page.items.empty() ? "nothing found" : "";
    });
  }
}

// The Soloist player's id in Spotify's device list.
std::string DeviceId() {
  NSDictionary* j = Api(@"GET", @"/me/player/devices");
  for (id d in A(j[@"devices"]))
    if (Str(D(d)[@"name"]) == soloist::kDeviceName) return Str(D(d)[@"id"]);
  return "";
}

std::string g_user_id;

std::string UserId() {
  if (g_user_id.empty()) g_user_id = Str(Api(@"GET", @"/me")[@"id"]);
  return g_user_id;
}

}  // namespace

bool SignedIn() {
  LoadToken();
  std::lock_guard<std::mutex> l(g_tok_mu);
  return g_refresh.length > 0;
}

std::string SignInStatus() {
  std::lock_guard<std::mutex> l(g_tok_mu);
  return g_signin_status;
}

void SignIn() {
  {
    std::lock_guard<std::mutex> l(g_tok_mu);
    if (!g_signin_status.empty()) return;
    g_signin_status = "opening your browser";
  }
  Bump();
  std::thread([] {
    @try {
      SignInThread();
    } @catch (NSException* e) {
      Log("web: sign-in failed: %s\n", e.reason.UTF8String);
      SetStatus("");
    }
  }).detach();
}

void Request(const std::string& key_in) {
  const std::string key = key_in;  // the block below keeps its own copy
  const double now = [NSDate date].timeIntervalSince1970;
  {
    std::lock_guard<std::mutex> l(g_mu);
    Entry& e = g_pages[key];
    // Search results keep; your library refreshes after a few minutes.
    const double max_age = key.rfind("search:", 0) == 0 ? 1e12 : key == "recent" ? 60 : 300;
    if (e.page.loading || (e.fetched > 0 && now - e.fetched < max_age && e.page.error.empty())) return;
    e.page.loading = true;
    e.fetched = now;
  }
  Bump();
  dispatch_async(Queue(), ^{
    @autoreleasepool {
      @try {
        Fetch(key, "");
      } @catch (NSException* e) {
        Log("web: %s failed: %s\n", key.c_str(), e.reason.UTF8String);
        Store(key, [](Entry& en) {
          en.page.loading = false;
          en.page.error = "unexpected reply";
        });
      }
    }
  });
}

void RequestMore(const std::string& key_in) {
  const std::string key = key_in;
  std::string next;
  {
    std::lock_guard<std::mutex> l(g_mu);
    Entry& e = g_pages[key];
    if (e.page.loading || e.next.empty()) return;
    e.page.loading = true;
    next = e.next;
  }
  dispatch_async(Queue(), ^{
    @autoreleasepool {
      @try {
        Fetch(key, next);
      } @catch (NSException* e) {
        Log("web: more of %s failed: %s\n", key.c_str(), e.reason.UTF8String);
        Store(key, [](Entry& en) { en.page.loading = false; });
      }
    }
  });
}

Page Get(const std::string& key) {
  std::lock_guard<std::mutex> l(g_mu);
  auto it = g_pages.find(key);
  return it == g_pages.end() ? Page() : it->second.page;
}

uint64_t Version() { return g_version.load(); }

void PlayFrom(const std::string& key_in, int index) {
  const std::string key = key_in;
  const Page page = Get(key);
  if (index < 0 || index >= int(page.items.size())) return;
  const Item item = page.items[size_t(index)];
  if (item.kind != Item::Track) {
    if (!item.uri.empty()) soloist::Play(item.uri);
    return;
  }
  // A song found by search plays as its radio: the song, then similar ones.
  if (key.rfind("search:", 0) == 0) {
    soloist::Radio(item.uri);
    return;
  }
  // The list's tracks from this one on (for lists that are not a playlist or
  // album: liked songs, recent, search, an artist's top tracks).
  std::vector<std::string> uris;
  for (size_t i = size_t(index); i < page.items.size() && uris.size() < 100; i++)
    if (page.items[i].kind == Item::Track) uris.push_back(page.items[i].uri);
  const std::string context = page.context_uri, track = item.uri;
  dispatch_async(Queue(), ^{
    @autoreleasepool {
     @try {
      const std::string device = DeviceId();
      bool ok = false;
      if (!device.empty()) {
        NSString* path = [NSString stringWithFormat:@"/me/player/play?device_id=%s", device.c_str()];
        long status = 0;
        if (!context.empty()) {
          ok = Api(@"PUT", path, @{@"context_uri" : @(context.c_str()), @"offset" : @{@"uri" : @(track.c_str())}},
                   &status) != nil;
        } else if (key == "liked" && !UserId().empty()) {
          // Liked Songs as itself, so it keeps going past the loaded page.
          const std::string coll = "spotify:user:" + UserId() + ":collection";
          ok = Api(@"PUT", path, @{@"context_uri" : @(coll.c_str()), @"offset" : @{@"uri" : @(track.c_str())}},
                   &status) != nil;
        }
        if (!ok) {
          NSMutableArray* list = [NSMutableArray array];
          for (const std::string& u : uris) [list addObject:@(u.c_str())];
          ok = Api(@"PUT", path, @{@"uris" : list}, &status) != nil;
        }
      }
      if (!ok) {
        Log("web: starting it through Spotify failed; playing the song on its own\n");
        soloist::Play(track);
      }
     } @catch (NSException* e) {
      Log("web: play failed: %s\n", e.reason.UTF8String);
      soloist::Play(track);
     }
    }
  });
}

// ---- Images ------------------------------------------------------------------------------------

namespace {
std::mutex g_img_mu;
std::map<std::string, CGImageRef> g_images;
std::set<std::string> g_loading;
}  // namespace

CGImageRef Image(const std::string& url_in) {
  const std::string url = url_in;  // the completion handler keeps its own copy
  if (url.empty()) return nullptr;
  {
    std::lock_guard<std::mutex> l(g_img_mu);
    auto it = g_images.find(url);
    if (it != g_images.end()) return CGImageRetain(it->second);
    if (g_loading.count(url)) return nullptr;
    g_loading.insert(url);
  }
  NSURL* u = [NSURL URLWithString:@(url.c_str())];
  [[[NSURLSession sharedSession]
        dataTaskWithURL:u
      completionHandler:^(NSData* d, NSURLResponse*, NSError*) {
        CGImageRef img = nullptr;
        if (d.length) {
          if (CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)d, nullptr)) {
            img = CGImageSourceCreateImageAtIndex(src, 0, nullptr);
            CFRelease(src);
          }
        }
        std::lock_guard<std::mutex> l(g_img_mu);
        g_loading.erase(url);
        if (!img) return;
        if (g_images.size() > 400) {  // a few MB at most: start over
          for (auto& [k, v] : g_images) CGImageRelease(v);
          g_images.clear();
        }
        g_images[url] = img;
        Bump();
      }] resume];
  return nullptr;
}

}  // namespace spotify_web
