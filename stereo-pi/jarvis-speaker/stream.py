#!/usr/bin/env python3
"""Jarvis live voice -> stereo, low latency.

WebSocket on :8091. Binary messages are 24 kHz mono PCM16 little-endian chunks
(the realtime reply as it streams); they go straight into aplay with a small
buffer. Text message "flush" drops whatever is still queued (barge-in).
One client at a time; a new connection replaces the old one.
"""
import array, asyncio, os, signal, sys, time
import websockets

PORT = int(os.environ.get("STREAM_PORT", "8091"))
# Jarvis's own volume, separate from AirPlay music (which the phone controls).
# Set with STREAM_GAIN_DB in the unit, or live with a "gain:-10" text message.
GAIN = 10 ** (float(os.environ.get("STREAM_GAIN_DB", "-14")) / 20)

def scale(data):
    global GAIN
    if GAIN >= 0.999:
        return data
    a = array.array("h")
    a.frombytes(data[: len(data) // 2 * 2])
    if sys.byteorder != "little":
        a.byteswap()
    g = GAIN
    a = array.array("h", [int(x * g) for x in a])
    if sys.byteorder != "little":
        a.byteswap()
    return a.tobytes()
APLAY = ["aplay", "-q", "-t", "raw", "-f", "S16_LE", "-r", "24000", "-c", "1",
         "-D", "default", "--buffer-time=120000", "--period-time=20000"]

class Player:
    def __init__(self):
        self.proc = None

    async def ensure(self):
        if self.proc is None or self.proc.returncode is not None:
            self.proc = await asyncio.create_subprocess_exec(
                *APLAY, stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        return self.proc

    async def write(self, data):
        p = await self.ensure()
        try:
            p.stdin.write(data)
            await p.stdin.drain()
        except (BrokenPipeError, ConnectionResetError):
            self.proc = None

    def flush(self):
        p, self.proc = self.proc, None
        if p and p.returncode is None:
            try: p.send_signal(signal.SIGKILL)
            except ProcessLookupError: pass

player = Player()
current = None

# Ducking the AirPlay music (ALSA softvol "Music") while Jarvis is up.
DUCK_DB = float(os.environ.get("DUCK_DB", "-14"))   # about 80% quieter
ducked = False
last_activity = 0.0
duck_task = None

# The music level Jarvis sets ("turn the music down"), 0-100, kept across restarts. It's a cut on
# top of the source's own volume, so the last one touched wins: when the phone sets its AirPlay
# volume (shairport-sync runs airplay-volume.sh, which touches AIRPLAY_FLAG, also on connect), the
# cut goes back to 100 and the phone's slider has its whole range again.
LEVEL_FILE = os.path.expanduser("~/.music_level")
try:
    level = max(0, min(100, int(open(LEVEL_FILE).read().strip())))
except (OSError, ValueError):
    level = 100

def level_db(l=None):
    l = level if l is None else l
    return -40.0 if l <= 0 else (l - 100) * 0.4   # 100 = 0 dB, 50 = -20 dB, 0 = silent

def set_level(new):
    global level, duck_task
    level = max(0, min(100, int(round(new))))
    try: open(LEVEL_FILE, "w").write(str(level))
    except OSError: pass
    if duck_task and not duck_task.done():
        duck_task.cancel()
    target = level_db() + (DUCK_DB if ducked else 0.0)
    duck_task = asyncio.ensure_future(set_music(max(target, -40.0)))
    return level

async def set_music(db):
    p = await asyncio.create_subprocess_exec("amixer", "-q", "-c", "Device", "--", "sset", "Music", f"{db:.1f}dB",
                                             stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
    await p.wait()

async def ramp(start, end, seconds, steps):
    for i in range(1, steps + 1):
        await set_music(start + (end - start) * i / steps)
        await asyncio.sleep(seconds / steps)

def duck(on):
    global ducked, last_activity, duck_task
    last_activity = time.monotonic()
    if on == ducked:
        return
    ducked = on
    if duck_task and not duck_task.done():
        duck_task.cancel()
    # Down fast (~80 ms), back up gently (~600 ms).
    base = level_db()
    low = max(base + DUCK_DB, -40.0)
    duck_task = asyncio.ensure_future(ramp(base, low, 0.08, 4) if on else ramp(low, base, 0.6, 12))

AIRPLAY_FLAG = "/tmp/airplay-volume-set"

def flag_time():
    try: return os.stat(AIRPLAY_FLAG).st_mtime
    except OSError: return 0.0

async def airplay_watch():
    seen = flag_time()
    while True:
        await asyncio.sleep(1)
        t = flag_time()
        if t != seen:
            seen = t
            if level != 100:
                print(f"AirPlay volume set on the phone: music cut {level} -> 100", flush=True)
                set_level(100)

async def duck_watchdog():
    # If the iPad goes quiet without saying "unduck", bring the music back after a minute.
    while True:
        await asyncio.sleep(5)
        if ducked and time.monotonic() - last_activity > 60:
            duck(False)

async def handle(ws):
    global current
    if current is not None:
        await current.close()
    current = ws
    try:
        async for msg in ws:
            if isinstance(msg, (bytes, bytearray)):
                global last_activity
                last_activity = time.monotonic()
                await player.write(scale(msg))
            elif msg == "duck":
                duck(True)
            elif msg == "unduck":
                duck(False)
            elif msg.startswith("music"):
                # "music=40" sets it, "music+10" / "music-10" nudges it; answers "music=<level>".
                arg = msg[5:].strip()
                try:
                    if arg.startswith("="): set_level(float(arg[1:]))
                    elif arg.startswith(("+", "-")): set_level(level + float(arg))
                except ValueError:
                    pass
                await ws.send(f"music={level}")
            elif msg.strip() == "flush":
                player.flush()
            elif msg.startswith("gain:"):
                global GAIN
                try: GAIN = 10 ** (float(msg[5:]) / 20)
                except ValueError: pass
            elif msg.strip() == "ping":
                await ws.send("pong")
    except websockets.ConnectionClosed:
        pass
    finally:
        if current is ws:
            current = None
            duck(False)

async def main():
    async with websockets.serve(handle, "0.0.0.0", PORT, compression=None,
                                max_size=2**20, ping_interval=20, ping_timeout=20):
        await set_music(level_db())
        asyncio.ensure_future(duck_watchdog())
        asyncio.ensure_future(airplay_watch())
        await asyncio.Future()

if __name__ == "__main__":
    asyncio.run(main())
