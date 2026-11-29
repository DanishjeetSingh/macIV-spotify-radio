// The Soloist player's audio for the game's user-music station (see
// spotify_tap.mm).
#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <string>

namespace spotify_radio {

// Sample rate of the capture (s16 interleaved stereo).
constexpr int kRate = 48000;

// Starts the player (soloist.h) and capturing it, once (retried off the
// game's threads until it works). The capture then stays up for the session:
// it keeps the player off the speakers, so it is only heard through the radio.
void StartCapture();
bool Capturing();

// The capture as a timeline: WritePos is the next frame to be captured
// (frames since capture began); ReadAt copies frames [pos, pos + frames) into
// `out` (silence where there is none) and returns how many were captured
// frames. The last 60 s are kept.
uint64_t WritePos();
size_t ReadAt(int64_t pos, int16_t* out, size_t frames);

// The car radio's readers of the station. The radio counts as on while one is
// open and keeps reading (it reads every ~2.6 s while it plays; reads stop
// while the game is paused). The player plays when it comes on and pauses
// after 10 s of playing with nothing on the station.
void RadioOpened();
void RadioClosed();
void NoteRadioRead();
// A radio plays the station near you right now.
bool RadioHeard();

// While held (the overlay is open), the player is not paused for playing
// unheard.
void HoldPlayback(bool hold);
// You paused or resumed it by hand (the overlay): while paused, the radio
// does not auto-resume until you resume or tune back in.
void NoteUserPaused(bool paused);

// The player's previous (-1) or next (+1) song: the radio's own previous/next
// track buttons.
void SpotifySkip(int direction);
// What the player is playing, "Artist - Title" (empty if nothing), and a
// number that changes whenever it does.
std::string NowPlaying(uint64_t* version = nullptr);

// The "SpotifyRadioGainDb" setting as a factor (+4 dB if unset, -12 to +12),
// refreshed every 2 s off the game's threads.
float Gain();

// Gain with a soft knee above 0.85 of full scale, so a boost never hard-clips.
inline int16_t Boost(int16_t s, float gain) {
  float x = float(s) / 32768.f * gain;
  const float ax = std::fabs(x);
  if (ax > 0.85f) x = std::copysign(0.85f + 0.15f * std::tanh((ax - 0.85f) / 0.15f), x);
  return int16_t(std::lrint(std::clamp(x, -1.f, 1.f) * 32767.f));
}

// SPOTIFY_RADIO_LOG=1: also log the periodic status lines.
bool Verbose();
// Appends a timestamped line to ~/Library/Logs/spotify-radio.log.
void Log(const char* fmt, ...) __attribute__((format(printf, 1, 2)));

}  // namespace spotify_radio
