// Weapon and radio wheels, ported from Liberty Loadout (Delusional94, Nexus
// mod 1226; its controls and look, rebuilt for the Mac port, which cannot load
// Windows plugins), matching official GTA V PS4 controls:
// - On foot: Hold L1 (or Tab) for the Weapon Wheel (tap L1 = GTA IV context/pickup).
// - In a car: Hold D-pad Left (or Tab) for the Radio Wheel (L1/R1 flips pages),
//   L1 stays 100% native drive-by aim/shoot, Square switches drive-by weapons,
//   and quick taps of D-pad Left / Right skip Spotify songs immediately (Prev / Next).
// Aim with the right stick (or the mouse) and let go to pick.
//
// wheels_game.cpp runs on the game's own thread (the runtime's pad hook) and
// talks to the game through its script commands; wheels_ui.mm draws over the
// game's window and takes the keyboard and mouse.
#pragma once

#include <SDL3/SDL.h>

#include "wheel_draw.h"

namespace wheels {

// Hooks the player's pad (from the library's constructor).
void Install();

// Blocks and cancels any active wheel (called while the Spotify panel is open).
void SetBlocked(bool blocked);

// From the overlay's SDL event filter: true when the event is the wheels'
// (taken from the game).
bool OnEvent(SDL_Event* e);

// ---- Between the two halves ----------------------------------------------------------------

// Game side (wheels_game.cpp), called from the main thread.
void KeyTab(bool down);
void MouseMove(float dx, float dy);
void MouseWheel(int dir);
bool TakesMouse();  // a wheel is open from the keyboard

// UI side (wheels_ui.mm), called from the game's thread.
void ShowView(const wheel_draw::View& v);
void HideView();

}  // namespace wheels
