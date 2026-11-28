// Tries the mod's Spotify client outside the game: the Soloist player and the
// Web API, through the same code the game uses.
//
//   tools/client_test state            start the player, print its state
//   tools/client_test signin           sign in for search and your library
//   tools/client_test list <key>       print a list (liked, playlists, recent,
//                                      search:<text>, playlist:<id>, ...)
//   tools/client_test play <key> <n>   play item n of a list (quietly: the
//                                      player's volume is lowered first)
//
// Build: tools/build_test.sh
#import <Foundation/Foundation.h>

#include <cstdio>
#include <string>
#include <thread>

#include "soloist.h"
#include "spotify_web.h"

static void Wait(double seconds, bool (*done)()) {
  for (double t = 0; t < seconds && !done(); t += 0.1) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  }
}

static void PrintState() {
  const soloist::State s = soloist::Get();
  printf("installed %d key %d running %d paired %d active %d status '%s' problem '%s'\n", s.installed,
         s.has_key, s.running, s.logged_in, s.active, s.status.c_str(), s.problem.c_str());
  printf("track: %s | %s | %s | %lld/%lld ms | cover %s\n", s.track.title.c_str(), s.track.artist.c_str(),
         s.track.album.c_str(), (long long)s.PositionNow(), (long long)s.track.duration_ms,
         s.track.cover_large.c_str());
  printf("shuffle %d repeat %s, %zu upcoming, context %s\n", s.shuffle, s.repeat.c_str(), s.upcoming.size(),
         s.context_uri.c_str());
}

static void PrintList(const std::string& key) {
  spotify_web::Request(key);
  static std::string k;
  k = key;
  Wait(20, [] {
    const spotify_web::Page p = spotify_web::Get(k);
    return !p.loading && p.version > 0;
  });
  const spotify_web::Page p = spotify_web::Get(key);
  printf("%s: %zu items%s%s, context %s\n", p.title.c_str(), p.items.size(), p.more ? " (more)" : "",
         p.error.empty() ? "" : (" error: " + p.error).c_str(), p.context_uri.c_str());
  for (size_t i = 0; i < p.items.size() && i < 25; i++) {
    const auto& it = p.items[i];
    printf("  %2zu %s %-40.40s %-30.30s %s\n", i, it.kind == spotify_web::Item::Heading ? "==" : it.kind == 0 ? "  " : "->",
           it.title.c_str(), it.subtitle.c_str(), it.uri.c_str());
  }
}

int main(int argc, char** argv) {
  @autoreleasepool {
    const std::string mode = argc > 1 ? argv[1] : "state";
    if (mode == "signin") {
      spotify_web::SignIn();
      Wait(600, [] { return spotify_web::SignedIn() && spotify_web::SignInStatus().empty(); });
      printf("signed in: %d\n", spotify_web::SignedIn());
      return 0;
    }
    if (mode == "list" && argc > 2) {
      PrintList(argv[2]);
      return 0;
    }
    soloist::Start();
    Wait(25, [] {
      const soloist::State s = soloist::Get();
      return s.running && s.logged_in && !s.status.empty();
    });
    PrintState();
    if (mode == "play" && argc > 3) {
      PrintList(argv[2]);
      soloist::SetVolume(3);
      spotify_web::PlayFrom(argv[2], atoi(argv[3]));
      Wait(6, [] { return false; });
      PrintState();
      soloist::Pause();
      Wait(1, [] { return false; });
      soloist::SetVolume(100);
      Wait(1, [] { return false; });
    }
  }
  return 0;
}
