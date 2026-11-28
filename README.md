# macIV Spotify Radio

Your Spotify, live on Independence FM in GTA IV on Mac, with an in-game Spotify overlay. You don't need the Spotify app.

![The Spotify overlay over GTA IV, with Liked Songs and the song playing](docs/overlay-in-game.jpg)

It's played by the game's own radio. The volume slider works, it sounds like it's coming from the car, and it pauses with the game.

- **Spotify in the game.** Press <kbd>`</kbd> (the key left of 1) for the overlay: search, Liked Songs, your playlists, recently played and the queue, with the song that's playing and its cover. Pick a song and it plays on the radio.
- **No Spotify app.** The mod runs Spotify Soloist, Spotify's own headless player (about 25 MB of memory, against roughly 700 MB for the desktop app), while the game runs, and stops it with the game.
- **Plays when you can hear it.** It plays while the station's on near you (your car, an NPC's, a shop's) and pauses when nothing has played it for 10 seconds.
- **GTA's buttons work.** The radio's next/previous track keys skip songs.
- **Now playing.** In your car, the song name pops up top-left when you tune in and when it changes.
- **The city tunes in.** Some NPC cars and about a third of the radios in shops and buildings play Independence FM too.
- **Your phone works too.** "GTA IV Radio" appears in Spotify's device list, so you can pick songs from your phone as well.
- **Bonus: no dark screen after menus.** GTA IV sometimes comes back from a menu or loading screen too dark; the mod makes it snap to the right brightness instead.

For GTA IV built with [macIV](https://github.com/tanmayisdumb/macIV) on Apple Silicon. Needs **Spotify Premium** (Spotify's players only stream for Premium).

## Install

You need macIV's GTA IV and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/DanishjeetSingh/macIV-spotify-radio
cd macIV-spotify-radio
./install.sh
```

Game somewhere other than `~/Downloads`? Pass the app's path: `./install.sh "/path/to/Grand Theft Auto IV.app"`.

The installer downloads Spotify Soloist from Spotify (11 MB; the mod checks it's signed by Spotify, and fetches new builds when one nears its 90-day expiry).

### One-time setup

1. **Soloist key.** Make a key at [developer.spotify.com/dashboard/soloist](https://developer.spotify.com/dashboard/soloist) with your Premium account, then run `./install.sh --key` and paste it (it's hidden as you type, and saved by Soloist itself).
2. **Your Spotify app, for search and your library.** At [developer.spotify.com/dashboard](https://developer.spotify.com/dashboard), create an app with the Web API, add the redirect URI `http://127.0.0.1:8989/login`, and copy its Client ID. Then run `./install.sh --client-id <Client ID>`. (A Spotifast "personal app" works as is.) Without one, the mod signs in as Spotify's desktop client, whose shared quota is usually used up.
3. **In the game.** Settings → Audio: run a **Complete Scan** and set Independence FM to **Sequential**.
4. **Pair once.** With the game running, open Spotify on your phone (or Mac), tap the devices icon and choose **GTA IV Radio**. It signs in by itself from then on.
5. **Sign in once.** Press <kbd>`</kbd>, then Return: your browser opens Spotify's sign-in. Come back to the game when it says you're signed in.

The first time, macOS asks whether GTA IV may record other apps' audio (that's how Soloist's sound gets into the radio). Say yes.

## The overlay

| Key | |
|---|---|
| <kbd>`</kbd> | Open and close |
| <kbd>←</kbd> <kbd>→</kbd> or <kbd>Tab</kbd> | Search, Liked Songs, Playlists, Recent, Queue |
| <kbd>↑</kbd> <kbd>↓</kbd>, <kbd>Page Up</kbd>/<kbd>Down</kbd> | Move |
| <kbd>Return</kbd> | Play a song (within its playlist or album; a song from Search plays as its radio), or open a playlist, album or artist |
| <kbd>G</kbd> | Radio: Spotify's similar songs, starting from the song (or artist, album, playlist) |
| <kbd>Space</kbd> | Play / pause |
| <kbd>[</kbd> <kbd>]</kbd> | Previous / next song |
| <kbd>S</kbd> / <kbd>R</kbd> | Shuffle / repeat |
| <kbd>Q</kbd> | Add the song to the queue |
| <kbd>⌫</kbd> or <kbd>Esc</kbd> | Back |
| <kbd>/</kbd> | Search |

While it's open, the game doesn't get your keyboard or mouse; it keeps running underneath. A different key: `defaults write io.github.awis13.liberty-pro-max SpotifyRadioOverlayKey F7`.

Spotify's rules for personal apps (2026) mean the overlay lists songs only in playlists you own; for the others it offers "Play this playlist".

## Tweaks

Louder or quieter (−12 to +12 dB, default +4, applies within seconds):

```bash
defaults write io.github.awis13.liberty-pro-max SpotifyRadioGainDb -float 6
```

Uninstall: `./install.sh --uninstall`. Soloist and the logins are in `~/Library/Application Support/macIV-spotify-radio`; delete that folder to remove them too.

## How it works

GTA IV's radio loads music about 10 seconds before you hear it, so feeding it Spotify normally means a 10-second lag. Instead, the mod finds the radio's playback buffers in the game's memory and keeps the next 0.2 s filled with what Soloist is playing right now. Soloist's sound is captured with a macOS audio tap (and muted on your speakers), and three silent placeholder tracks make the station exist.

The overlay is a layer over the game's window, drawn on its own thread; closed, it costs nothing. It controls Soloist through Soloist's local WebSocket API, and gets search and your library from Spotify's Web API.

Logs: `~/Library/Logs/spotify-radio.log` (and Soloist's own in `spotify-radio-soloist.log`).

## Limits

- GTA IV 1.0.8.0 on Liberty Pro Max v0.4.1-beta only (the memory addresses are version-specific).
- Spotify Premium only; macOS 14.2 or later on Apple Silicon.
- The "now playing" popup shows Latin characters only (the game's font); the overlay shows any.

## Credits & license

Built on [macIV](https://github.com/tanmayisdumb/macIV) by tanmayisdumb and [Liberty Pro Max](https://github.com/Awis13/liberty-pro-max) by Awis13. Plays through [Spotify Soloist](https://developer.spotify.com/documentation/soloist), which the installer downloads from Spotify (it's not redistributed here, and it's subject to Spotify's terms). MIT licensed. The runtime change ships as a patch applied to the kit you download, so Awis13's code isn't redistributed here.
