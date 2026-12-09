#!/usr/bin/env python3
"""Makes the wake-up alarm sound: birdsong on its own, then a slow piano coming in under it.

Everything is synthesized (no samples), so the file is ours to ship. Run with numpy:

    python3 make_alarm.py out.wav

then encode to AAC for the app and the audio Pi:

    afconvert -f m4af -d aac -b 160000 out.wav WakeSound.m4a

The file is meant to loop: it ends quietly and starts again with birds. How loud it plays is up
to whoever plays it (the stereo and the iPad both fade it in over two minutes).
"""
import sys
import wave

import numpy as np

SR = 48_000
LENGTH = 180.0          # seconds, one loop
PIANO_IN = 20.0         # birds alone until here
BPM = 60
rng = np.random.default_rng(7)

N = int(SR * LENGTH)
left = np.zeros(N)
right = np.zeros(N)


def add(signal, start, pan=0.0, gain=1.0):
    """Mixes a mono signal in at `start` seconds, panned -1 (left) .. 1 (right)."""
    i = int(start * SR)
    if i >= N:
        return
    s = signal[: N - i] * gain
    a = (pan + 1) * np.pi / 4
    left[i : i + len(s)] += s * np.cos(a)
    right[i : i + len(s)] += s * np.sin(a)


def smooth(x, taps):
    """A cheap low-pass: a moving average (birds further away sound duller)."""
    if taps <= 1:
        return x
    return np.convolve(x, np.ones(taps) / taps, mode="same")


# ---------------------------------------------------------------- birds

def chirp(freqs, dur, vibrato=0.0, vib_rate=40.0, harm=0.12):
    """One note of birdsong: a pitch glide through `freqs` with a smooth swell and fall."""
    n = int(dur * SR)
    t = np.arange(n) / SR
    f = np.interp(t, np.linspace(0, dur, len(freqs)), freqs)
    if vibrato:
        f = f + vibrato * np.sin(2 * np.pi * vib_rate * t)
    phase = 2 * np.pi * np.cumsum(f) / SR
    env = np.sin(np.pi * np.clip(t / dur, 0, 1)) ** 1.6
    return env * (np.sin(phase) + harm * np.sin(2 * phase))


def robin():
    """A warbled phrase of three to six notes, like a robin's."""
    parts = []
    for _ in range(rng.integers(3, 7)):
        base = rng.uniform(2200, 3400)
        shape = rng.choice(["up", "down", "hump"])
        freqs = {"up": [base, base * 1.25], "down": [base * 1.3, base], "hump": [base, base * 1.3, base * 0.95]}[shape]
        parts.append(chirp(freqs, rng.uniform(0.09, 0.17), vibrato=rng.uniform(60, 180), vib_rate=rng.uniform(30, 55)))
        parts.append(np.zeros(int(rng.uniform(0.04, 0.12) * SR)))
    return np.concatenate(parts)


def two_note():
    """A clear "fee-bee": a high whistle, then a lower one."""
    hi = rng.uniform(3700, 4100)
    return np.concatenate([
        chirp([hi, hi * 0.99], 0.32, harm=0.03),
        np.zeros(int(0.06 * SR)),
        chirp([hi * 0.84, hi * 0.83], 0.38, harm=0.03),
    ])


def trill():
    """A quick run of falling chirps."""
    parts = []
    top = rng.uniform(4500, 5600)
    for _ in range(rng.integers(6, 14)):
        parts.append(chirp([top, top * 0.62], 0.035, harm=0.05))
        parts.append(np.zeros(int(0.018 * SR)))
    return np.concatenate(parts)


def twitter():
    """A tiny, high, far-off twitter."""
    parts = []
    for _ in range(rng.integers(2, 5)):
        f = rng.uniform(5800, 7200)
        parts.append(chirp([f, f * 1.1, f * 0.9], 0.05, harm=0.0))
        parts.append(np.zeros(int(rng.uniform(0.03, 0.09) * SR)))
    return np.concatenate(parts)


def birds():
    """Busy for the first stretch, then fewer birds once the piano is in."""
    t = 0.3
    kinds = [robin, two_note, trill, twitter]
    weights = np.array([0.4, 0.2, 0.15, 0.25])
    # Each bird has a place in the room it sings from.
    spots = {k: (rng.uniform(-0.8, 0.8), rng.uniform(0.35, 1.0)) for k in kinds}
    while t < LENGTH - 4:
        kind = kinds[rng.choice(len(kinds), p=weights)]
        pan, near = spots[kind]
        song = smooth(kind(), int(1 + (1 - near) * 6))
        fade = 1.0 if t < PIANO_IN else 0.6
        if t > LENGTH - 15:
            fade *= (LENGTH - 4 - t) / 11  # thin out before the loop starts again
        add(song, t, pan + rng.uniform(-0.1, 0.1), 0.9 * near * fade * rng.uniform(0.7, 1.0))
        gap = rng.uniform(0.15, 0.8) if t < PIANO_IN else rng.uniform(0.8, 2.6)
        t += len(song) / SR + gap


# ---------------------------------------------------------------- piano

def midi_hz(m):
    return 440.0 * 2 ** ((m - 69) / 12)


def piano(m, vel, hold):
    """One piano note: slightly stretched partials, two detuned strings, a soft hammer and a
    two-stage decay. `hold` is how long it rings (the pedal is down) before it's damped."""
    f0 = midi_hz(m)
    dur = hold + 0.6
    n = int(dur * SR)
    t = np.arange(n) / SR
    out = np.zeros(n)
    tau = np.interp(m, [36, 60, 84], [7.0, 4.0, 1.6])
    bright = 0.6 + 0.6 * vel
    B = 0.00035
    for k in range(1, 13):
        fk = k * f0 * np.sqrt(1 + B * k * k)
        if fk > 12_000:
            break
        amp = (1 / k ** (2.1 - bright)) * (1.0 if k == 1 else 0.8)
        tk = tau / (1 + 0.35 * (k - 1))
        env = 0.65 * np.exp(-t / (tk * 0.18)) + 0.35 * np.exp(-t / tk)
        detune = 1 + 0.0004 * ((k % 3) - 1)
        out += amp * env * (np.sin(2 * np.pi * fk * t) + np.sin(2 * np.pi * fk * detune * t + 0.3)) * 0.5
    attack = np.clip(t / 0.004, 0, 1)
    damp = np.clip((dur - t) / 0.6, 0, 1)
    thump = smooth(rng.standard_normal(int(0.012 * SR)), 12) * np.linspace(1, 0, int(0.012 * SR)) * 0.04
    out[: len(thump)] += thump
    return out * attack * damp * vel


# Fmaj9 → Am7 → Cmaj7/G → Gsus4 → G, gentle and open, four seconds a bar.
CHORDS = [
    (41, [60, 64, 67, 69, 72]),   # F: C E G A C
    (45, [60, 64, 67, 71, 72]),   # Am7(9-ish)
    (43, [59, 64, 67, 72, 76]),   # C/G
    (43, [60, 62, 67, 71, 74]),   # Gsus → G
]
MELODIES = [
    [(0, 76, 2), (2, 74, 1), (3, 72, 1)],
    [(0, 71, 3), (3, 72, 1)],
    [(0, 76, 1.5), (1.5, 79, 0.5), (2, 76, 2)],
    [(0, 74, 2), (2, 71, 2)],
]


def piano_part():
    beat = 60 / BPM
    bar = 4 * beat
    start = PIANO_IN
    bars = int((LENGTH - 6 - start) / bar)
    for b in range(bars):
        t0 = start + b * bar
        # The piano comes in very soft and settles over its first five bars; it fades at the end.
        swell = min(1.0, 0.25 + b * 0.15)
        tail = min(1.0, (bars - b) / 3)
        level = swell * tail
        bass, chord = CHORDS[b % 4]
        add(piano(bass, 0.5 * level, bar * 1.2), t0, -0.25, 0.8)
        add(piano(bass + 12, 0.3 * level, bar), t0 + 2 * beat, -0.2, 0.6)
        # A slow broken chord in eighth notes, a little loose like a person playing.
        order = [0, 2, 1, 3, 4, 3, 2, 1]
        for i, idx in enumerate(order):
            when = t0 + i * beat / 2 + rng.normal(0, 0.012)
            note = chord[idx]
            add(piano(note, (0.28 + 0.06 * (i == 0)) * level * rng.uniform(0.9, 1.05), bar * 0.9),
                when, (note - 66) / 30, 0.8)
        # A melody on top from the third pass of the progression.
        if b >= 8 and (b // 4) % 2 == 0:
            for off, note, length in MELODIES[b % 4]:
                add(piano(note + 12, 0.42 * level, length * beat + 1.5), t0 + off * beat + rng.normal(0, 0.01), 0.15, 0.85)


def reverb(x, seconds=2.4, mix=0.28):
    """A room: the dry sound plus a decaying noise tail, by FFT convolution."""
    n = int(seconds * SR)
    t = np.arange(n) / SR
    ir = rng.standard_normal(n) * np.exp(-t / (seconds / 6.9))
    ir = smooth(ir, 6)
    ir[: int(0.012 * SR)] = 0  # a short pre-delay
    ir /= np.sqrt(np.sum(ir ** 2))
    size = 1 << int(np.ceil(np.log2(len(x) + n)))
    wet = np.fft.irfft(np.fft.rfft(x, size) * np.fft.rfft(ir, size), size)[: len(x)]
    return x * (1 - mix) + wet * mix


def main(path):
    birds()
    piano_part()
    l, r = reverb(left), reverb(right)
    # A soft edge at both ends so the loop doesn't click.
    edge = np.clip(np.minimum(np.arange(N), N - 1 - np.arange(N)) / (0.05 * SR), 0, 1)
    stereo = np.stack([l * edge, r * edge], axis=1)
    stereo *= 10 ** (-1 / 20) / np.max(np.abs(stereo))
    pcm = (stereo * 32767).astype("<i2")
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm.tobytes())


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "alarm.wav")
