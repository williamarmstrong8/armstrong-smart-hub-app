# Wake word training

Trains the wall's "Jarvis" / "Hey Jarvis" detector on your voice and your room. Everything runs on this Mac; no API calls.

## 1. Collect

On the wall iPad, under Settings › Jarvis training:

- **Teach Jarvis your voice**: say each phrase 20 times. Move around the room: a few from the couch, a few quiet, a few with the TV on. Do it twice on different days if you can.
- Leave **Record wake-word moments** on for about a week of normal use. When a "Hey Jarvis" is ignored, tap the orb right after, so the miss gets kept.

## 2. Copy the clips

Plug the iPad into the Mac. In Finder, open the iPad › Files › Armstrong-Smart-Hub, and drag `WakeClips` to the Mac (for example to `~/Downloads`).

## 3. Train

```bash
cd scripts/wake-train
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt   # once
.venv/bin/python train_wake.py train ~/Downloads/WakeClips
```

It prints how the stock model and yours do on clips it didn't train on: how many of your wakes each catches, and false wakes per hour. It writes `jarvis.json`.

To correct a label, put a `labels.csv` in the WakeClips folder with one `clip-id,yes`, `clip-id,no` or `clip-id,skip` (leave it out) per line (the id is the file name without `.wav`). Tap clips are only used when labelled there.

## 4. Install

Drag `jarvis.json` into the iPad's Files › Armstrong-Smart-Hub › `WakeModel` folder and relaunch the app. Settings shows "Wake model: Trained on your voice". With your model in, the Apple speech "Jarvis" spotter turns off; the model handles both phrases.

To go back to the stock model, delete `WakeModel/jarvis.json` and relaunch.

`train_wake.py smoke` checks the pipeline end to end with macOS voices standing in for you.
