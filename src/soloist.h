// Spotify Soloist: Spotify's own headless Spotify Connect player, run by the
// mod as a child process for as long as the game runs (see soloist.mm). It
// plays your Spotify; its audio is captured for the radio (spotify_tap.mm)
// and the overlay drives it through its local WebSocket API.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace soloist {

struct Track {
  std::string uri, title, artist, album;
  std::string cover_small, cover_large;  // image URLs (may be empty)
  int64_t duration_ms = 0;
};

struct State {
  // Setup, in order: the player is installed, has its key, runs, is paired
  // with your account (chosen once in Spotify's device list).
  bool installed = false, has_key = false, running = false, logged_in = false;
  bool active = false;   // the active Spotify Connect device
  std::string problem;   // why it is not running, for the overlay ("" if fine)
  std::string device_name;
  std::string status;    // idle | playing | paused | buffering
  Track track;
  std::string context_uri;
  int64_t position_ms = 0;  // at `position_at_ms` (Unix ms), moving at `speed`
  int64_t position_at_ms = 0;
  double speed = 0;
  bool shuffle = false;
  std::string repeat = "off";  // off | context | track
  std::vector<Track> upcoming;
  uint64_t version = 0;  // changes with every update

  bool Playing() const { return status == "playing" || status == "buffering"; }
  // The position now, interpolated.
  int64_t PositionNow() const;
};

// The name it has in Spotify's device list.
constexpr const char* kDeviceName = "GTA IV Radio";

// Starts it (once; installs or updates the player first if needed, off the
// game's threads) and keeps it running, restarting it if it stops.
void Start();
State Get();
// Its process id (for the audio capture), 0 while it is not running.
int Pid();

// Resumes, or plays `uri` (a track, album, playlist or episode).
void Play(const std::string& uri = "");
void Pause();
void Next();
void Prev();
void Seek(int64_t ms);
void SetShuffle(bool on);
void SetRepeat(const std::string& mode);
void AddToQueue(const std::string& track_uri);
// Spotify's radio for a song, artist, album or playlist (similar music,
// chosen by Spotify); a song's radio starts with the song itself.
void Radio(const std::string& uri);
void SetVolume(int percent);
void Activate();

// Where the player keeps its data (its key, its paired session).
std::string DataDir();
// The command that saves the key (for the overlay's setup hint).
std::string KeyCommand();

}  // namespace soloist
