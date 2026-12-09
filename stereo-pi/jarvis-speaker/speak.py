#!/usr/bin/env python3
"""Jarvis speaker endpoint: plays audio on the stereo.

POST /speak  body = raw audio bytes (mp3/wav/aac/m4a...)  -> plays it
POST /speak  JSON {"url": "http://..."}                   -> plays that URL
GET  /health                                              -> {"ok": true}
Plays are queued one at a time; mixes over AirPlay music via ALSA dmix.

The wake-up alarm (from the wall iPad):
POST /alarm/start  -> loops alarm.m4a, fading in from very soft over two minutes
POST /alarm/stop   -> stops it
GET  /alarm        -> {"ringing": bool}
It rings until /alarm/stop (a tap on the wall), with a 30-minute safety stop.
"""
import json, os, socket, subprocess, tempfile, threading, time, queue
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("SPEAK_PORT", "8090"))
jobs = queue.Queue()

def worker():
    while True:
        src, tmp = jobs.get()
        try:
            subprocess.run(["mpv", "--no-video", "--really-quiet", "--af=volume=-14dB",
                            "--ao=alsa", "--audio-device=alsa/default", src],
                           timeout=300)
        except Exception as e:
            print("play error:", e, flush=True)
        finally:
            if tmp:
                try: os.unlink(tmp)
                except OSError: pass

threading.Thread(target=worker, daemon=True).start()

# ---- the wake-up alarm

ALARM_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "alarm.m4a")
ALARM_SOCK = "/tmp/jarvis-alarm.sock"
RAMP_SECONDS = 120
START_DB, END_DB = -36.0, -6.0
SAFETY_MINUTES = 30
alarm_lock = threading.Lock()
alarm_proc = None


def alarm_ringing():
    return alarm_proc is not None and alarm_proc.poll() is None


def _alarm_volume(db):
    """Sets the alarm's level (mpv's volume-gain, in dB) over its IPC socket."""
    cmd = json.dumps({"command": ["set_property", "volume-gain", round(db, 1)]}) + "\n"
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(1)
            s.connect(ALARM_SOCK)
            s.sendall(cmd.encode())
    except OSError:
        pass


def _alarm_ramp(proc):
    """Soft to loud over RAMP_SECONDS, in even dB steps (even steps of loudness to the ear)."""
    began = time.monotonic()
    while proc.poll() is None:
        elapsed = time.monotonic() - began
        if elapsed > SAFETY_MINUTES * 60:
            proc.terminate()
            break
        f = min(elapsed / RAMP_SECONDS, 1.0)
        _alarm_volume(START_DB + (END_DB - START_DB) * f)
        time.sleep(1)


def alarm_start():
    global alarm_proc
    with alarm_lock:
        if alarm_ringing():
            return False
        try:
            os.unlink(ALARM_SOCK)
        except OSError:
            pass
        alarm_proc = subprocess.Popen([
            "mpv", "--no-video", "--really-quiet", "--loop-file=inf",
            "--volume-gain-min=-60", f"--volume-gain={START_DB}",
            f"--input-ipc-server={ALARM_SOCK}",
            "--ao=alsa", "--audio-device=alsa/default", ALARM_FILE,
        ])
        threading.Thread(target=_alarm_ramp, args=(alarm_proc,), daemon=True).start()
        print("alarm: ringing", flush=True)
        return True


def alarm_stop():
    global alarm_proc
    with alarm_lock:
        if alarm_ringing():
            alarm_proc.terminate()
            try:
                alarm_proc.wait(3)
            except subprocess.TimeoutExpired:
                alarm_proc.kill()
            print("alarm: stopped", flush=True)
        alarm_proc = None

class H(BaseHTTPRequestHandler):
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/health"):
            return self._send(200, {"ok": True, "queued": jobs.qsize()})
        if self.path.startswith("/alarm"):
            return self._send(200, {"ringing": alarm_ringing()})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if self.path.startswith("/alarm/start"):
            started = alarm_start()
            return self._send(200, {"ringing": alarm_ringing(), "started": started})
        if self.path.startswith("/alarm/stop"):
            alarm_stop()
            return self._send(200, {"ringing": False})
        if not self.path.startswith("/speak"):
            return self._send(404, {"error": "not found"})
        n = int(self.headers.get("Content-Length") or 0)
        data = self.rfile.read(n) if n else b""
        ctype = (self.headers.get("Content-Type") or "").lower()
        if "json" in ctype:
            try:
                url = json.loads(data or b"{}").get("url")
            except ValueError:
                url = None
            if not url:
                return self._send(400, {"error": "need url"})
            jobs.put((url, None))
        else:
            if not data:
                return self._send(400, {"error": "empty body"})
            fd, tmp = tempfile.mkstemp(prefix="speak-")
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            jobs.put((tmp, tmp))
        self._send(202, {"queued": True})

    def log_message(self, *a):
        pass

if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
