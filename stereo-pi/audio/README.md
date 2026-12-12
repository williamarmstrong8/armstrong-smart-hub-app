# Audio on the audio Pi

The audio Pi (Pi 4, 192.168.1.209) plays music as **William's Room Speaker**, a Spotify Connect speaker (`spotify-player/`), and Jarvis's voice (`jarvis-speaker/`). There is no AirPlay receiver: AirPlay holds audio about 2 seconds before playing it, so pause and skip came late, while Spotify Connect acts at once.

- `asound.conf` → `/etc/asound.conf`.
- Music goes to the ALSA `music` device: a leveler, then a softvol ("Music"), over a dmix of the USB adapter. Jarvis plays into the same dmix, and ducks music by turning "Music" down.

- The `music` device runs through a leveler first (`musicleveler`: LADSPA compressor + limiter) because Spotify's Web Playback SDK doesn't normalize volume, so songs swung in loudness. Needs `sudo apt install swh-plugins`; after copying `asound.conf`, restart `spotify-stereo` so it reopens the device. Test it with `aplay -D music /usr/share/sounds/alsa/Front_Center.wav`.

- The dmix runs at 44.1 kHz (what Spotify sends), so music isn't resampled; Jarvis's 24 kHz voice is resampled with Speex (`sudo apt install libasound2-plugins`). Changing the dmix rate needs every audio service stopped first: `spotify-stereo jarvis-stream jarvis-speaker`.

## AirPlay was removed

shairport-sync (AirPlay 2, built from source in `/usr/local/bin`) and nqptp used to run here. To take them off a Pi that still has them:

```bash
sudo systemctl disable --now shairport-sync nqptp
```

The binaries can stay; with the services disabled nothing advertises AirPlay. Check from a Mac that it's gone: `dns-sd -B _airplay._tcp local`.
