// Your Spotify library and search for the overlay, from Spotify's Web API
// (see spotify_web.mm). Everything is fetched off the game's threads: the
// overlay asks for a list with Request() and shows Get() as it fills in.
#pragma once

#include <CoreGraphics/CoreGraphics.h>

#include <cstdint>
#include <string>
#include <vector>

namespace spotify_web {

struct Item {
  enum Kind { Track, Playlist, Album, Artist, Heading };
  Kind kind = Track;
  std::string uri, title, subtitle, image;  // image: a small cover URL
  int64_t duration_ms = 0;
  int count = 0;                            // tracks in a playlist or album
};

struct Page {
  std::string title;
  std::vector<Item> items;
  std::string context_uri;  // what its tracks play within ("" = the list itself)
  bool loading = false, more = false;
  std::string error;
  uint64_t version = 0;
};

// Signed in: a saved Spotify login (in macIV-spotify-radio/web-token.json).
bool SignedIn();
// "" when idle, else what the sign-in is doing ("waiting for the browser").
std::string SignInStatus();
// Opens Spotify's sign-in page in the browser; the login is saved when it
// comes back.
void SignIn();

// Lists by key: "liked", "playlists", "recent", "search:<text>",
// "playlist:<id>", "album:<id>", "artist:<id>". Request fetches it (again
// after a while), RequestMore its next page.
void Request(const std::string& key);
void RequestMore(const std::string& key);
Page Get(const std::string& key);
// Changes whenever any list or image arrives.
uint64_t Version();

// Plays `index` of a list: within its playlist or album, or with the list's
// tracks queued after it.
void PlayFrom(const std::string& key, int index);

// A cover image (retained; caller releases), or null while it loads.
CGImageRef Image(const std::string& url);

}  // namespace spotify_web
