#!/usr/bin/env python3
"""Train Jarvis's wake word on William's own voice and room.

The wall iPad runs openWakeWord: two frozen models turn audio into one 96-number speech
embedding every 80 ms, and a small head scores the last 16 embeddings (~1.3 s) for the wake
word. The stock head (hey_jarvis_v0.1) was trained on synthetic voices; this script trains a
new head on the clips the iPad saved (WakeRecorder), so it learns:

- yes: William saying "Jarvis" and "Hey Jarvis" (enrolment clips, and real wakes he spoke after),
- no:  his room (TikTok, TV, music, talking), the near-misses, the wakes nobody answered, and
       other voices (macOS's `say`) saying "Jarvis" and words that sound like it: so it answers
       his voice, not the name in a video.

It reuses the iPad's own melspectrogram and embedding ONNX models, chunk for chunk the way
WakeWord.swift runs them, so a score here is the score on the wall.

    python train_wake.py train ~/Downloads/WakeClips          # writes jarvis.json
    python train_wake.py smoke                                 # end-to-end check on synthetic audio

Copy jarvis.json to the iPad (Files › On My iPad › Armstrong-Smart-Hub › WakeModel) and
relaunch the app. Delete it there to go back to the stock model.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import subprocess
import sys
import tempfile
import wave
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
import onnxruntime as ort

HERE = Path(__file__).resolve().parent
MODELS = HERE.parents[1] / "Armstrong-Smart-Hub-App" / "Features" / "Voice" / "WakeWordModels"
CACHE = HERE / ".cache"

RATE = 16_000
CHUNK = 1280  # 80 ms
CONTEXT = 480  # extra samples so each chunk yields full mel frames
EMB_WIN = 76
FEAT_WIN = 16
PAD = 2.0  # seconds of quiet put before each clip, so a short clip still fills a window
HOP = CHUNK / RATE

# Words that sound like "Jarvis", said by other voices: none of these should wake it.
SOUNDALIKES = [
    "Jarvis", "Hey Jarvis", "OK Jarvis", "Jarvis, turn off the lights", "Travis", "hey Travis",
    "service", "nervous", "harvest", "Charlie", "jars", "Java", "Marvin", "hey Siri", "garbage",
    "Jervis Bay", "Davis", "carvings", "hey Chris", "obviously",
]
SENTENCES = [
    "I can't believe that actually worked on the first try.",
    "So anyway, that's when I realised the whole thing was a prank.",
    "Make sure you subscribe and hit the bell for more videos like this.",
    "The weather today is cloudy with a chance of rain this afternoon.",
    "Honestly the best part was the ending, you have to watch it.",
    "Okay so here's the recipe, you're going to need two cups of flour.",
]


# MARK: Audio

def read_wav(path: Path) -> np.ndarray:
    with wave.open(str(path), "rb") as w:
        if w.getsampwidth() != 2 or w.getnchannels() != 1 or w.getframerate() != RATE:
            raise ValueError(f"{path.name}: expected 16 kHz mono 16-bit")
        return np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32)


def write_wav(path: Path, samples: np.ndarray) -> None:
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(np.clip(samples, -32768, 32767).astype("<i2").tobytes())


def say(text: str, voice: str, rate: int | None = None) -> np.ndarray:
    """macOS text to speech, as 16 kHz samples."""
    with tempfile.TemporaryDirectory() as tmp:
        aiff, wav_path = Path(tmp) / "s.aiff", Path(tmp) / "s.wav"
        cmd = ["say", "-v", voice, "-o", str(aiff)] + (["-r", str(rate)] if rate else []) + [text]
        subprocess.run(cmd, check=True, capture_output=True)
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff), str(wav_path)], check=True, capture_output=True)
        return read_wav(wav_path)


def english_voices() -> list[str]:
    out = subprocess.run(["say", "-v", "?"], capture_output=True, text=True).stdout
    voices = []
    for line in out.splitlines():
        parts = line.split("#")[0].split()
        if len(parts) >= 2 and parts[-1].startswith(("en_", "en-")):
            voices.append(" ".join(parts[:-1]))
    return voices


def quiet(seconds: float, rng: np.random.Generator) -> np.ndarray:
    return rng.normal(0, 30, int(seconds * RATE)).astype(np.float32)


def mix(speech: np.ndarray, background: np.ndarray, snr_db: float, rng: np.random.Generator) -> np.ndarray:
    """Speech over a random stretch of background at the given signal-to-noise ratio."""
    if len(background) < len(speech):
        background = np.tile(background, int(np.ceil(len(speech) / max(len(background), 1))) + 1)
    start = rng.integers(0, len(background) - len(speech) + 1)
    bg = background[start:start + len(speech)]
    ps, pb = np.mean(speech ** 2) + 1e-6, np.mean(bg ** 2) + 1e-6
    return speech + bg * np.sqrt(ps / (pb * 10 ** (snr_db / 10)))


def speech_end(samples: np.ndarray) -> float:
    """Where the loudest stretch of speech ends, in seconds (10 ms frames over 20% of the peak)."""
    frames = samples[: len(samples) // 160 * 160].reshape(-1, 160)
    rms = np.sqrt(np.mean(frames ** 2, axis=1))
    if rms.max() <= 0:
        return len(samples) / RATE
    loud = np.nonzero(rms >= max(0.2 * rms.max(), 3 * np.median(rms)))[0]
    return (loud[-1] + 1) * 160 / RATE


# MARK: Features (mirrors WakeWord.swift)

class Features:
    def __init__(self) -> None:
        opts = ort.SessionOptions()
        opts.log_severity_level = 3
        load = lambda name: ort.InferenceSession(str(MODELS / f"{name}.onnx"), opts, providers=["CPUExecutionProvider"])
        self.mel, self.emb, self.stock = load("melspectrogram"), load("embedding_model"), load("hey_jarvis_v0.1")
        self.mel_in, self.emb_in, self.stock_in = (s.get_inputs()[0].name for s in (self.mel, self.emb, self.stock))

    def embeddings(self, samples: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """One embedding per 80 ms chunk, and each one's time (s, at the chunk's end)."""
        mel: list[np.ndarray] = []
        embs, times = [], []
        # WakeWord.swift skips the first chunk (not enough context), then steps every chunk.
        for end in range(2 * CHUNK, len(samples) + 1, CHUNK):
            window = samples[end - CHUNK - CONTEXT:end][None, :].astype(np.float32)
            frames = self.mel.run(None, {self.mel_in: window})[0].reshape(-1, 32) / 10 + 2
            mel.extend(frames)
            mel = mel[-120:]
            if len(mel) < EMB_WIN:
                continue
            x = np.asarray(mel[-EMB_WIN:], dtype=np.float32).reshape(1, EMB_WIN, 32, 1)
            embs.append(self.emb.run(None, {self.emb_in: x})[0].reshape(96))
            times.append(end / RATE)
        return np.asarray(embs, dtype=np.float32).reshape(-1, 96), np.asarray(times)

    def stock_scores(self, windows: np.ndarray) -> np.ndarray:
        return np.asarray([self.stock.run(None, {self.stock_in: w[None]})[0].item() for w in windows], dtype=np.float32)


def windows_of(embs: np.ndarray, times: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Every 16-embedding window, and the time each one ends."""
    if len(embs) < FEAT_WIN:
        return np.zeros((0, FEAT_WIN, 96), np.float32), np.zeros(0)
    idx = np.arange(FEAT_WIN - 1, len(embs))
    return np.stack([embs[i - FEAT_WIN + 1:i + 1] for i in idx]), times[idx]


def cached_windows(feats: Features, key: str, samples: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    CACHE.mkdir(exist_ok=True)
    digest = hashlib.sha1(key.encode() + samples.tobytes()).hexdigest()[:20]
    path = CACHE / f"{digest}.npz"
    if path.exists():
        z = np.load(path)
        return z["w"], z["t"]
    w, t = windows_of(*feats.embeddings(samples))
    np.savez_compressed(path, w=w, t=t)
    return w, t


# MARK: Dataset

@dataclass
class Clip:
    id: str
    samples: np.ndarray
    label: int  # 1 wake word (his voice), 0 not
    # Positive clips: where the wake word ends, seconds into `samples`. None for negatives.
    keyword_end: float | None = None
    group: str = ""  # clips from one source share a train/validation split
    source: str = ""
    augmented: bool = False


def load_recordings(folder: Path, overrides: dict[str, int]) -> tuple[list[Clip], dict[str, int]]:
    """Clips from the iPad's WakeClips folder, labelled by what happened after each one."""
    clips_meta: dict[str, dict] = {}
    outcomes: dict[str, str] = {}
    log = folder / "events.jsonl"
    if log.exists():
        for line in log.read_text().splitlines():
            try:
                e = json.loads(line)
            except json.JSONDecodeError:
                continue
            if e.get("type") == "clip":
                clips_meta[e["id"]] = e
            elif e.get("type") == "outcome":
                outcomes[e["id"]] = e.get("outcome", "")
    ordered = sorted(clips_meta.values(), key=lambda e: e["at"])
    counts: dict[str, int] = {}
    out: list[Clip] = []
    for i, e in enumerate(ordered):
        path = folder / e["file"]
        if not path.exists():
            continue
        kind, outcome = e["kind"], outcomes.get(e["id"], "")
        label: int | None = None
        end: float | None = None
        samples = read_wav(path)
        length = len(samples) / RATE
        if kind.startswith("enroll"):
            label, end = 1, speech_end(samples)
        elif kind == "fire":
            # The stock model was sure at the clip's end; the word ended a moment before.
            label = {"spoke": 1, "silent": 0}.get(outcome)
            end = length - 0.15
        elif kind == "name":
            # Saved as 3 s plus the time since the name ended.
            label = {"spoke": 1, "silent": 0}.get(outcome)
            end = min(3.0, length)
        elif kind == "ambient":
            label = 0
        elif kind == "near":
            # A near-miss followed within 15 s by a real conversation was a missed "Hey Jarvis".
            at = e["at"]
            later = [x for x in ordered[i + 1:i + 4] if x["kind"] in ("fire", "name", "tap")
                     and seconds_between(at, x["at"]) <= 15 and outcomes.get(x["id"]) == "spoke"]
            label = 1 if later else 0
            if label:
                scores = e.get("scores") or []
                end = length - (len(scores) - 1 - int(np.argmax(scores))) * HOP if scores else speech_end(samples)
        # tap clips and anything unlabelled are only used when labelled by hand.
        if overrides.get(e["id"]) == -1:
            continue
        if e["id"] in overrides:
            label = overrides[e["id"]]
            if label and end is None:
                end = speech_end(samples)
        if label is None:
            continue
        counts[f"{kind}:{'yes' if label else 'no'}"] = counts.get(f"{kind}:{'yes' if label else 'no'}", 0) + 1
        out.append(Clip(e["id"], samples, label, end, group=e["id"], source=kind))
    return out, counts


def seconds_between(a: str, b: str) -> float:
    from datetime import datetime
    return abs((datetime.fromisoformat(b.replace("Z", "+00:00")) - datetime.fromisoformat(a.replace("Z", "+00:00"))).total_seconds())


def synthetic_negatives(rng: np.random.Generator, exclude: set[str], limit_voices: int = 14) -> list[Clip]:
    """Other voices saying "Jarvis" and words like it."""
    voices = [v for v in english_voices() if v not in exclude]
    random.Random(1).shuffle(voices)
    clips = []
    for v in voices[:limit_voices]:
        for text in SOUNDALIKES:
            try:
                s = say(text, v, rate=int(rng.integers(150, 230)))
            except subprocess.CalledProcessError:
                break
            clips.append(Clip(f"say-{v}-{text}", s, 0, group=f"say-{v}", source="other voice"))
    return clips


def augment(clip: Clip, backgrounds: list[np.ndarray], rng: np.random.Generator, copies: int) -> list[Clip]:
    out = []
    for k in range(copies):
        gain = rng.uniform(0.4, 1.6)
        s = clip.samples * gain
        if backgrounds:
            s = mix(s, backgrounds[rng.integers(len(backgrounds))], rng.uniform(0, 20), rng)
        out.append(Clip(f"{clip.id}~{k}", s.astype(np.float32), clip.label, clip.keyword_end, clip.group, clip.source, True))
    return out


@dataclass
class Windows:
    x: np.ndarray
    y: np.ndarray
    clip: list[str] = field(default_factory=list)  # clip id per window
    t: np.ndarray = field(default_factory=lambda: np.zeros(0))


def to_windows(feats: Features, clips: list[Clip], rng: np.random.Generator) -> Windows:
    xs, ys, ids, ts = [], [], [], []
    for c in clips:
        samples = np.concatenate([quiet(PAD, rng), c.samples])
        w, t = cached_windows(feats, c.id, samples) if not c.augmented else windows_of(*feats.embeddings(samples))
        if not len(w):
            continue
        t = t - PAD
        if c.label:
            # Windows that end just after the word: the moment it should fire.
            keep = (t >= c.keyword_end - 0.05) & (t <= c.keyword_end + 0.4)
            if not keep.any():
                keep = np.abs(t - c.keyword_end) == np.abs(t - c.keyword_end).min()
            w, t = w[keep], t[keep]
        xs.append(w)
        ys.append(np.full(len(w), c.label, np.float32))
        ids += [c.id] * len(w)
        ts.append(t)
    return Windows(np.concatenate(xs), np.concatenate(ys), ids, np.concatenate(ts))


# MARK: Model: 1536 → 64 → 64 → 1 (ReLU, sigmoid), small enough to run in Swift by hand

class Head:
    def __init__(self, rng: np.random.Generator, hidden: int = 64) -> None:
        n = FEAT_WIN * 96
        he = lambda a, b: rng.normal(0, np.sqrt(2 / a), (b, a)).astype(np.float32)
        self.p = {"w1": he(n, hidden), "b1": np.zeros(hidden, np.float32), "w2": he(hidden, hidden),
                  "b2": np.zeros(hidden, np.float32), "w3": he(hidden, 1), "b3": np.zeros(1, np.float32)}

    def forward(self, x: np.ndarray):
        x = x.reshape(len(x), -1)
        h1 = np.maximum(x @ self.p["w1"].T + self.p["b1"], 0)
        h2 = np.maximum(h1 @ self.p["w2"].T + self.p["b2"], 0)
        z = (h2 @ self.p["w3"].T + self.p["b3"])[:, 0]
        return 1 / (1 + np.exp(-np.clip(z, -30, 30))), (x, h1, h2)

    def score(self, x: np.ndarray) -> np.ndarray:
        return np.concatenate([self.forward(x[i:i + 4096])[0] for i in range(0, len(x), 4096)]) if len(x) else np.zeros(0)

    def fit(self, x: np.ndarray, y: np.ndarray, rng: np.random.Generator, epochs: int = 40, lr: float = 1e-3, l2: float = 1e-4) -> None:
        pos_w = (len(y) - y.sum()) / max(y.sum(), 1)
        m = {k: np.zeros_like(v) for k, v in self.p.items()}
        v_ = {k: np.zeros_like(v) for k, v in self.p.items()}
        step = 0
        for epoch in range(epochs):
            order = rng.permutation(len(x))
            loss_sum = 0.0
            for i in range(0, len(x), 256):
                b = order[i:i + 256]
                p, (xi, h1, h2) = self.forward(x[b])
                yb = y[b]
                wt = np.where(yb > 0, pos_w, 1.0).astype(np.float32)
                loss_sum += float(np.sum(-wt * (yb * np.log(p + 1e-7) + (1 - yb) * np.log(1 - p + 1e-7))))
                dz = (wt * (p - yb) / len(b))[:, None]
                g = {"w3": dz.T @ h2, "b3": dz.sum(0)}
                d2 = (dz @ self.p["w3"]) * (h2 > 0)
                g["w2"], g["b2"] = d2.T @ h1, d2.sum(0)
                d1 = (d2 @ self.p["w2"]) * (h1 > 0)
                g["w1"], g["b1"] = d1.T @ xi, d1.sum(0)
                step += 1
                for k in self.p:
                    if k.startswith("w"):
                        g[k] = g[k] + l2 * self.p[k]
                    m[k] = 0.9 * m[k] + 0.1 * g[k]
                    v_[k] = 0.999 * v_[k] + 0.001 * g[k] ** 2
                    self.p[k] -= lr * (m[k] / (1 - 0.9 ** step)) / (np.sqrt(v_[k] / (1 - 0.999 ** step)) + 1e-8)
            if epoch % 10 == 9 or epoch == epochs - 1:
                print(f"  epoch {epoch + 1}: loss {loss_sum / len(x):.4f}")

    def export(self, threshold: float, info: dict, gate: float | None = None) -> dict:
        return {
            "version": 1,
            "input": [FEAT_WIN, 96],
            "threshold": round(threshold, 3),
            # Two windows in a row this high also count (as in WakeWord.swift); off when gated.
            "sustained": 1.01 if gate else round(threshold * 0.7, 3),
            **({"gate": gate} if gate else {}),
            "info": info,
            **{k: [round(float(a), 6) for a in v.reshape(-1)] for k, v in self.p.items()},
            "shapes": {k: list(v.shape) for k, v in self.p.items()},
        }


# MARK: Evaluation

def evaluate(scores: np.ndarray, w: Windows, clips: list[Clip], threshold: float, sustained: float | None = None) -> tuple[float, float, int]:
    """Recall over positive clips; false wakes per hour of negative audio (2 s cooldown)."""
    sustained = threshold * 0.7 if sustained is None else sustained
    by_clip: dict[str, list[int]] = {}
    for i, cid in enumerate(w.clip):
        by_clip.setdefault(cid, []).append(i)
    pos_hit = pos_total = false_wakes = 0
    neg_seconds = 0.0
    for c in clips:
        idx = by_clip.get(c.id, [])
        if not idx:
            continue
        s = scores[idx]
        fired = s >= threshold
        fired[1:] |= (s[1:] >= sustained) & (s[:-1] >= sustained)
        if c.label:
            pos_total += 1
            pos_hit += bool(fired.any())
        else:
            neg_seconds += len(c.samples) / RATE
            last = -1e9
            for k in np.nonzero(fired)[0]:
                if (k - last) * HOP >= 2:
                    false_wakes += 1
                    last = k
    recall = pos_hit / pos_total if pos_total else float("nan")
    per_hour = false_wakes / (neg_seconds / 3600) if neg_seconds else float("nan")
    return recall, per_hour, false_wakes


def pick_threshold(scores: np.ndarray, w: Windows, clips: list[Clip], max_per_hour: float, sustained: float | None = None) -> float:
    """The threshold that catches the most wakes within the false-wake budget; of equals, the
    highest (the most margin against sounds it hasn't heard yet)."""
    best, best_recall = 0.9, -1.0
    for thr in np.arange(0.9, 0.14, -0.05):
        recall, per_hour, _ = evaluate(scores, w, clips, float(thr), sustained)
        if per_hour <= max_per_hour and recall > best_recall + 1e-9:
            best, best_recall = float(thr), recall
    return round(best, 2)


def all_windows(feats: Features, clips: list[Clip], rng: np.random.Generator) -> Windows:
    """Every window of every clip (positives too), for evaluating like the wall would run."""
    xs, ids = [], []
    for c in clips:
        w, _ = cached_windows(feats, c.id, np.concatenate([quiet(PAD, rng), c.samples]))
        if len(w):
            xs.append(w)
            ids += [c.id] * len(w)
    return Windows(np.concatenate(xs), np.zeros(len(ids)), ids)


# MARK: Commands

def train(clips: list[Clip], out: Path, args, rng: np.random.Generator, synthetic: list[Clip]) -> dict:
    feats = Features()
    clips = clips + synthetic
    positives = [c for c in clips if c.label]
    negatives = [c for c in clips if not c.label]
    if len(positives) < 10:
        sys.exit(f"Only {len(positives)} clips of you saying it. Record at least 20 (Settings › Jarvis training › Teach Jarvis your voice).")
    if not any(c.source == "ambient" for c in negatives):
        print("Note: no room recordings yet; false wakes per hour are estimated from other voices only.")

    # A fifth of the "yes" sources and a fifth of the "no" ones are held back to check on.
    val_groups: set[str] = set()
    for label in (1, 0):
        groups = sorted({c.group for c in clips if c.label == label})
        random.Random(7).shuffle(groups)
        val_groups |= set(groups[: max(1, len(groups) // 5)])
    train_clips = [c for c in clips if c.group not in val_groups]
    val_clips = [c for c in clips if c.group in val_groups]
    backgrounds = [c.samples for c in train_clips if c.source in ("ambient", "near") and not c.label]

    aug = [a for c in train_clips if c.label for a in augment(c, backgrounds, rng, args.copies)]
    print(f"Clips: {len(positives)} yes, {len(negatives)} no; training on {len(train_clips)} (+{len(aug)} augmented), checking on {len(val_clips)}.")
    print("Embedding audio (cached after the first run)…")
    tw = to_windows(feats, train_clips + aug, rng)
    print(f"  {int(tw.y.sum())} wake windows, {int(len(tw.y) - tw.y.sum())} other windows")

    head = Head(rng)
    head.fit(tw.x, tw.y, rng, epochs=args.epochs)

    vw = all_windows(feats, val_clips, rng)
    stock = feats.stock_scores(vw.x)
    new = head.score(vw.x)
    if args.gate:
        # Only where the stock model already heard something like it (see WakeWord.swift).
        new = np.where(stock >= args.gate, new, 0.0)
    threshold = pick_threshold(new, vw, val_clips, args.max_false_per_hour, 9 if args.gate else None)
    recall, per_hour, fw = evaluate(new, vw, val_clips, threshold, 9 if args.gate else None)
    s_recall, s_per_hour, s_fw = evaluate(stock, vw, val_clips, 0.3, 0.15)
    neg_hours = sum(len(c.samples) for c in val_clips if not c.label) / RATE / 3600
    print("\nOn clips held back from training:")
    print(f"  stock model (0.3):  catches {s_recall:.0%} of your wakes, {s_fw} false wakes ({s_per_hour:.1f}/hour)")
    print(f"  your model ({threshold:.2f}{f', after stock {args.gate}' if args.gate else ''}): catches {recall:.0%} of your wakes, {fw} false wakes ({per_hour:.1f}/hour)")
    print(f"  over {neg_hours * 60:.1f} minutes of not-wake audio")

    # Final model on everything, with the threshold the held-out check chose.
    all_clips = train_clips + val_clips
    all_bg = [c.samples for c in all_clips if c.source in ("ambient", "near") and not c.label]
    aug_all = [a for c in all_clips if c.label for a in augment(c, all_bg, rng, args.copies)]
    final = Head(np.random.default_rng(args.seed))
    print("\nTraining the final model on all clips…")
    everything = to_windows(feats, all_clips + aug_all, rng)
    final.fit(everything.x, everything.y, rng, epochs=args.epochs)
    info = {"yes": len(positives), "no": len(negatives), "heldOutRecall": round(recall, 3), "heldOutFalsePerHour": round(per_hour, 2),
            "stockRecall": round(s_recall, 3), "stockFalsePerHour": round(s_per_hour, 2)}
    model = final.export(threshold, info, args.gate or None)
    out.write_text(json.dumps(model, separators=(",", ":")))
    print(f"\nWrote {out} ({out.stat().st_size // 1024} KB). Threshold {threshold:.2f}.")
    return info


def cmd_train(args) -> None:
    folder = Path(args.clips).expanduser()
    overrides = {}
    labels = folder / "labels.csv"
    if labels.exists():
        for line in labels.read_text().splitlines():
            if "," in line and not line.startswith("#"):
                cid, lab = [x.strip() for x in line.split(",", 1)]
                if lab in ("1", "0", "yes", "no", "skip"):
                    overrides[cid.removesuffix(".wav")] = -1 if lab == "skip" else 1 if lab in ("1", "yes") else 0
    rng = np.random.default_rng(args.seed)
    clips, counts = load_recordings(folder, overrides)
    print("From the iPad:", ", ".join(f"{k} {v}" for k, v in sorted(counts.items())) or "nothing")
    synthetic = [] if args.no_synthetic else synthetic_negatives(rng, set(), limit_voices=args.voices)
    if synthetic:
        print(f"Other voices: {len(synthetic)} clips")
    train(clips, Path(args.out), args, rng, synthetic)


def cmd_smoke(args) -> None:
    """Synthetic run: one macOS voice stands in for William; others, and their chatter, for the room."""
    rng = np.random.default_rng(args.seed)
    voices = english_voices()
    me = next((v for v in voices if v.startswith("Samantha")), voices[0])
    others = [v for v in voices if v != me]
    random.Random(3).shuffle(others)
    clips: list[Clip] = []
    room = [say(" ".join(SENTENCES), v) for v in others[:4]]
    for i in range(24):
        text = ["Jarvis", "Hey Jarvis"][i % 2]
        s = np.concatenate([quiet(0.3, rng), say(text, me, rate=int(rng.integers(160, 220))), quiet(0.4, rng)])
        s = mix(s, room[i % len(room)], rng.uniform(8, 25), rng)
        clips.append(Clip(f"me-{i}", s.astype(np.float32), 1, speech_end(s), group=f"me-{i}", source="enroll"))
    for j, r in enumerate(room):
        for k in range(0, len(r) - 10 * RATE, 10 * RATE):
            clips.append(Clip(f"room-{j}-{k}", r[k:k + 10 * RATE], 0, group=f"room-{j}", source="ambient"))
    synthetic = synthetic_negatives(rng, {me}, limit_voices=args.voices)
    print(f"Smoke test: '{me}' as you, {len(synthetic)} other-voice clips")
    info = train(clips, Path(args.out), args, rng, synthetic)
    if not (info["heldOutRecall"] >= 0.5):
        sys.exit("Smoke test: the model caught too few wakes; something is off in the pipeline.")
    print("Smoke test passed.")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("train", help="train on the iPad's WakeClips folder")
    t.add_argument("clips", help="the WakeClips folder copied from the iPad")
    s = sub.add_parser("smoke", help="check the pipeline end to end on synthetic audio")
    for q in (t, s):
        q.add_argument("--out", default=str(HERE / "jarvis.json"))
        q.add_argument("--epochs", type=int, default=40)
        q.add_argument("--copies", type=int, default=6, help="noisy copies of each wake clip")
        q.add_argument("--max-false-per-hour", type=float, default=0.5)
        q.add_argument("--seed", type=int, default=1)
        q.add_argument("--voices", type=int, default=40, help="other macOS voices to say Jarvis and words like it")
        q.add_argument("--gate", type=float, default=0.05,
                       help="the stock model's score needed before this one is asked; 0 to run it alone")
    t.add_argument("--no-synthetic", action="store_true", help="skip other voices from macOS say")
    args = p.parse_args()
    {"train": cmd_train, "smoke": cmd_smoke}[args.cmd](args)


if __name__ == "__main__":
    main()
