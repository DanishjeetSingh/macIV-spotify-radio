// Drawing the weapon and radio wheels (a port of Liberty Loadout's wheels
// by Delusional94, Nexus mod 1226, "Liberty" theme): pictures only, no game
// code, so tools/wheel_preview can draw them outside the game.
#pragma once

#include <CoreGraphics/CoreGraphics.h>

#include <string>
#include <vector>

namespace wheel_draw {

enum Kind { kWeapons, kRadio };

struct Slice {
  std::string label;  // the hub's big line when hovered (weapon or station name)
  std::string group;  // the hub's small letter-spaced line (category), weapons only
  std::string icon;   // icon file name in IconDir() without ".png" ("" for none)
  std::string ammo;   // "reserve / mag" under a weapon's icon ("" for none)
  bool empty = false; // a weapon slot with nothing in it
};

struct View {
  Kind kind = kWeapons;
  std::vector<Slice> slices;  // clockwise from the top
  int hovered = -1;
  int held = -1;              // what you are holding, or the station playing
  int page = 0, pages = 1;    // the radio wheel's pages
  int episode = 0;            // 0 IV, 1 The Lost and Damned, 2 The Ballad of Gay Tony
  std::string now_playing;    // the radio hub's second line (the station's song)
};

// Where the icons extracted from the game are (install.sh puts them there):
// ~/Library/Application Support/macIV-spotify-radio/icons.
std::string IconDir();

// The whole screen's picture, `w` x `h` points at `scale` pixels a point.
CGImageRef Render(const View& v, double w, double h, double scale);

}  // namespace wheel_draw
