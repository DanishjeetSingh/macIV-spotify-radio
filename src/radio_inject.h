// Live Spotify written into the car radio's own playback buffers, just ahead of
// where the game's mixer reads them, so the game plays and processes it ~0.2 s
// behind Spotify instead of ~12 s. See radio_inject.cpp.
#pragma once

#include <cstdint>

namespace radio_inject {

// A car-radio reader started a track: returns its stream id.
uint32_t Open(const char* track);
// The reader is done with it; `ended`: it played to the end. The playing
// track closing early and another one playing right after is the radio's
// previous/next track button: Spotify then skips the same way.
void Close(uint32_t id, bool ended);
// The game's CWMStreamReader::Read (0x78C490) is fetching a sample of stream
// `id`: `caller` is the return address, `user_track` the dword at [esp+0x24]
// of its call (the UserTrack), `wm_reader` its edi (the CWMStreamReader) and
// `sync_reader` the IWMSyncReader being called.
void NoteRead(uint32_t id, uint32_t caller, uint32_t user_track, uint32_t wm_reader,
              uint32_t sync_reader);
// True when live audio cannot go into the radio's buffers (they were not
// found while it plays): the reader then hands the radio Spotify 12 s late.
// Otherwise the reader hands it silence, heard only where the writer fell
// behind.
bool Failed(uint32_t id);

}  // namespace radio_inject
