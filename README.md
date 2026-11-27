# macIV Spotify Radio

Play whatever Spotify is playing on GTA IV's **Independence FM**, live, as a real in-game radio station.

The game itself plays the music: the radio volume slider works, it sounds like it's coming from the car, it stops when you pause, and it dips for phone calls. Skip a song in Spotify and the radio changes about a quarter of a second later. Spotify only plays while you're in a car tuned to the station; get out or change station and it pauses.

- **The radio's own buttons work:** GTA's next / previous track keys skip Spotify forward and back.
- **Now playing:** when you tune in, and whenever the song changes, the artist and title show in the top-left message box for a few seconds (never over mission text).

An opt-in mod for [macIV](https://github.com/tanmayisdumb/macIV), the native Apple Silicon build of GTA IV made with Awis13's [Liberty Pro Max](https://github.com/Awis13/liberty-pro-max) recompiler.

## Requirements

- GTA IV built with macIV (GTAIV.exe **1.0.8.0**, Liberty Pro Max **v0.4.1-beta**)
- Apple Silicon Mac, macOS 14.2 or later (tested on an M1, macOS 27)
- The Spotify desktop app
- Xcode Command Line Tools (`xcode-select --install`)

## Install

```bash
git clone https://github.com/DanishjeetSingh/macIV-spotify-radio
cd macIV-spotify-radio
./install.sh
```

`install.sh` looks for the game at `~/Downloads/Grand Theft Auto IV.app` (pass another path as the first argument). It needs the Liberty Pro Max v0.4.1-beta builder kit: it reuses the one macIV's installer leaves in `/tmp/maciv_builder`, or downloads that release from GitHub. It checks the kit is that exact version, builds the mod and replaces one library in the app (the original is kept next to it).

Then, in the game:

1. **Settings → Audio → Complete Scan** of User Music (once), and set Independence FM to **Sequential**, so next and previous go the right way.
2. Get in a car and tune to **Independence FM**.

The first time, macOS asks to let Grand Theft Auto IV **record audio from other apps** (that's how it hears Spotify) and to **control Spotify** (to play and pause it). Allow both.

## Settings

Louder or quieter than the other stations (decibels, −12 to +12, default +4; applies within seconds, no restart):

```bash
defaults write io.github.awis13.liberty-pro-max SpotifyRadioGainDb -float 6
```

## Uninstall

```bash
./install.sh --uninstall
```

## How it works

- **Capture.** A Core Audio process tap records Spotify's output (and mutes it on your speakers, so you only hear it through the game).
- **The station.** The installer puts three silent 30-minute tracks, `Spotify Live 1–3.mp3`, in the game's User Music folder (the game only plays user music with more than two tracks). The mod replaces the game's Windows Media reader library and recognizes those tracks by name.
- **Why not just feed it through the reader?** GTA IV's radio reads a track about 10 seconds before you hear it, so anything handed to the reader is at least that late.
- **Writing into the radio.** The game plays each channel of the track through a software voice with a 1.37 s ring buffer, read by the mixer at a cursor. The mod finds those voices in the game's memory and keeps the 0.2 s just ahead of the cursor filled with the newest Spotify audio. The game then mixes it like any radio audio. The addresses and structures were found by reverse-engineering GTAIV.exe 1.0.8.0, and the mod checks all of them before writing a byte. If it can't lock on, the station falls back to Spotify about 12 seconds late, never to anything outside the game.
- **Play/pause and skipping.** Spotify plays when the radio comes on and pauses 10 seconds after it goes off. When GTA's next/previous key swaps the playing track early, Spotify skips the same way (via AppleScript).
- **Now playing.** Spotify announces each song to the system; the mod writes it into the game's help box, which fades it in and out by itself.

Everything stays on your Mac: no network access, no accounts. The log is at `~/Library/Logs/spotify-radio.log`.

## Limitations

- Only GTAIV.exe 1.0.8.0 on Liberty Pro Max v0.4.1-beta (memory addresses are version-specific).
- Only the Spotify desktop app.
- Next/previous need Independence FM on Sequential (in Random mode the game picks tracks at random, so the direction can't be told). The game ignores the keys in the first 2 seconds of a track.
- The song name shows in Latin script only (the game's font); other characters are left out.

## Credits

- [macIV](https://github.com/tanmayisdumb/macIV) by tanmayisdumb
- [Liberty Pro Max](https://github.com/Awis13/liberty-pro-max) by Awis13: the recompiler and runtime this builds on. The mod ships its changes to the runtime's `wmvcore.cpp` as a patch, applied at install time to the kit you download.

## License

MIT, for this mod's code (see [LICENSE](LICENSE)). `src/wmvcore.patch` changes Liberty Pro Max's `wmvcore.cpp`, which belongs to its author; the patch is applied to the copy in the kit you download and the original is not redistributed here.
