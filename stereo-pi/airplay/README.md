# AirPlay 2 on the audio Pi

The audio Pi (Pi 4, 192.168.1.209) shows up as **William's Room Speaker** in AirPlay, next to the Spotify Connect player of the same name.

- `shairport-sync` 5.6.3, built from source with AirPlay 2 (`/usr/local/bin/shairport-sync`), needs `nqptp.service` running.
- Copies of the live files: `shairport-sync.conf` → `/etc/shairport-sync.conf`, `shairport-sync.service` → `/etc/systemd/system/`, `asound.conf` → `/etc/asound.conf`.
- Output goes to the ALSA `music` device: a softvol ("Music") over a dmix of the USB adapter. Spotify's Chromium player uses the same device, so both can play at once, and Jarvis ducks music by turning "Music" down.

- The `music` device runs through a leveler first (`musicleveler`: LADSPA compressor + limiter) because Spotify's Web Playback SDK doesn't normalize volume, so songs swung in loudness. Needs `sudo apt install swh-plugins`; after copying `asound.conf`, restart `spotify-stereo` and `shairport-sync` so they reopen the device. Test it with `aplay -D music /usr/share/sounds/alsa/Front_Center.wav`.

- The dmix runs at 44.1 kHz (what Spotify and AirPlay send), so music isn't resampled; Jarvis's 24 kHz voice is resampled with Speex (`sudo apt install libasound2-plugins`). Changing the dmix rate needs every audio service stopped first: `spotify-stereo shairport-sync jarvis-stream jarvis-speaker`.

Check it is advertised from a Mac: `dns-sd -B _airplay._tcp local`.
