# macIV Spotify Radio

Your Spotify, live on Independence FM in GTA IV on Mac.

It's played by the game's own radio. The volume slider works, it sounds like it's coming from the car, and it pauses with the game. Skip a song in Spotify and the radio follows in a quarter of a second.

- **Plays when you can hear it.** Spotify plays while the station's on near you (your car, an NPC's, a shop's) and pauses when it's out of earshot.
- **GTA's buttons work.** The radio's next/previous track keys skip Spotify.
- **Now playing.** In your car, the song name pops up top-left when you tune in and when it changes.
- **The city tunes in.** Some NPC cars and about a third of the radios in shops and buildings play Independence FM too. Walk past one and your Spotify plays from it.
- **Bonus: no dark screen after menus.** GTA IV sometimes comes back from a menu or loading screen too dark and takes seconds to adjust; the mod makes it snap to the right brightness instead.

For GTA IV built with [macIV](https://github.com/tanmayisdumb/macIV) on Apple Silicon.

## Install

You need macIV's GTA IV, the Spotify app, and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/DanishjeetSingh/macIV-spotify-radio
cd macIV-spotify-radio
./install.sh
```

Game somewhere other than `~/Downloads`? Pass the app's path: `./install.sh "/path/to/Grand Theft Auto IV.app"`.

Then in the game: **Settings → Audio**, run a **Complete Scan**, and set Independence FM to **Sequential**. Get in a car and tune in.

The first time, macOS asks whether GTA IV may record other apps' audio and control Spotify. Say yes to both.

## Tweaks

Louder or quieter (−12 to +12 dB, default +4, applies within seconds):

```bash
defaults write io.github.awis13.liberty-pro-max SpotifyRadioGainDb -float 6
```

Uninstall: `./install.sh --uninstall`

## How it works

GTA IV's radio loads music about 10 seconds before you hear it, so feeding it Spotify normally means a 10-second lag. Instead, the mod finds the radio's playback buffers in the game's memory and keeps the next 0.2 s filled with whatever Spotify is playing right now. Spotify is captured with a macOS audio tap (and muted on your speakers), and three silent placeholder tracks make the station exist. Everything stays on your Mac.

Logs: `~/Library/Logs/spotify-radio.log`

## Limits

- GTA IV 1.0.8.0 on Liberty Pro Max v0.4.1-beta only (the memory addresses are version-specific).
- Spotify desktop app only.
- Song names show in Latin characters only (the game's font).

## Credits & license

Built on [macIV](https://github.com/tanmayisdumb/macIV) by tanmayisdumb and [Liberty Pro Max](https://github.com/Awis13/liberty-pro-max) by Awis13. MIT licensed. The runtime change ships as a patch applied to the kit you download, so Awis13's code isn't redistributed here.
