#!/usr/bin/env python3
"""The "William's Room Speaker" Spotify Connect speaker, as a real Spotify client.

librespot kept getting its audio keys refused, so this runs Spotify's own Web Playback
SDK (player.html) in headless Chromium instead. Chromium plays through the ALSA "music"
path, so Jarvis's ducking and the music level still apply.

HTTP on :8094.
  From the hub (needs `Authorization: Bearer $STEREO_PLAYER_SECRET`):
    POST /token  {"token": "...", "expiresAt": <epoch ms>, "wake"?: true}  -> {"deviceId": ... | null}
                 wake: Spotify doesn't list the speaker, so the page reconnects.
    GET  /status                                             -> {"deviceId", "chromium", "tokenExpiresAt", "error"}
  From the page (localhost only):
    GET  /            the player page
    GET  /token       the newest token
    GET  /wake        {"wake": n}; the page reconnects when n changes
    POST /device      {"deviceId": ... | null, "error"?}
    POST /event       {"log": "..."} (goes to the journal)

Chromium is started here and restarted if it exits.
"""
import hmac, json, os, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PLAYER_PORT", "8094"))
SECRET = os.environ.get("STEREO_PLAYER_SECRET", "")
HERE = os.path.dirname(os.path.abspath(__file__))
PROFILE = os.environ.get("PLAYER_PROFILE", os.path.expanduser("~/.cache/spotify-stereo"))
ALSA_DEVICE = os.environ.get("PLAYER_ALSA_DEVICE", "music")

state = {"token": None, "expiresAt": 0, "deviceId": None, "error": None, "wake": 0}
lock = threading.Lock()
chromium = None


def log(msg):
    print(msg, flush=True)


def prepare_profile():
    # Debian's Chromium doesn't find the Pi's Widevine CDM on its own; this hint file does it.
    os.makedirs(os.path.join(PROFILE, "WidevineCdm"), exist_ok=True)
    with open(os.path.join(PROFILE, "WidevineCdm", "latest-component-updated-widevine-cdm"), "w") as f:
        json.dump({"Path": "/opt/WidevineCdm"}, f)


def run_chromium():
    global chromium
    prepare_profile()
    env = dict(os.environ)
    # No PulseAudio/PipeWire: Chromium falls back to ALSA and the "music" device.
    env["PULSE_SERVER"] = "unix:/nonexistent"
    env.pop("DBUS_SESSION_BUS_ADDRESS", None)
    args = [
        "/usr/lib/chromium/chromium",
        "--headless=new",
        "--disable-gpu",
        "--password-store=basic",  # without it Chromium waits forever for a desktop keyring
        "--no-first-run",
        "--disable-extensions",
        "--autoplay-policy=no-user-gesture-required",
        f"--alsa-output-device={ALSA_DEVICE}",
        f"--user-data-dir={PROFILE}",
        f"http://127.0.0.1:{PORT}/",
    ]
    while True:
        log("starting chromium")
        chromium = subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        chromium.wait()
        with lock:
            state["deviceId"] = None
        log(f"chromium exited ({chromium.returncode}); restarting in 5 s")
        time.sleep(5)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, body, kind="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _local(self):
        return self.client_address[0] in ("127.0.0.1", "::1")

    def _hub(self):
        given = self.headers.get("Authorization", "")
        return bool(SECRET) and hmac.compare_digest(given, f"Bearer {SECRET}")

    def _json(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return {}

    def do_GET(self):
        if self.path == "/" and self._local():
            with open(os.path.join(HERE, "player.html"), "rb") as f:
                return self._send(200, f.read(), "text/html; charset=utf-8")
        if self.path == "/token" and self._local():
            with lock:
                return self._send(200, {"token": state["token"], "expiresAt": state["expiresAt"]})
        if self.path == "/wake" and self._local():
            with lock:
                return self._send(200, {"wake": state["wake"]})
        if self.path == "/status" and (self._hub() or self._local()):
            with lock:
                return self._send(200, {
                    "deviceId": state["deviceId"],
                    "chromium": chromium is not None and chromium.poll() is None,
                    "tokenExpiresAt": state["expiresAt"],
                    "error": state["error"],
                })
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if self.path == "/token":
            if not self._hub():
                return self._send(403, {"error": "forbidden"})
            body = self._json()
            token, expires = body.get("token"), body.get("expiresAt")
            if not isinstance(token, str) or not isinstance(expires, (int, float)):
                return self._send(400, {"error": "token and expiresAt needed"})
            with lock:
                if expires >= state["expiresAt"]:
                    state["token"], state["expiresAt"] = token, int(expires)
                if body.get("wake"):
                    # The page may still think it's connected after Spotify dropped it.
                    state["wake"] += 1
                    state["deviceId"] = None
                    log("wake: the hub can't see the speaker; reconnecting")
                return self._send(200, {"deviceId": state["deviceId"]})
        if self.path == "/device" and self._local():
            body = self._json()
            with lock:
                state["deviceId"] = body.get("deviceId")
                state["error"] = body.get("error")
            log(f"device {state['deviceId']} {state['error'] or ''}".strip())
            return self._send(200, {})
        if self.path == "/event" and self._local():
            log("page: " + str(self._json().get("log", ""))[:300])
            return self._send(200, {})
        self._send(404, {"error": "not found"})


if __name__ == "__main__":
    if not SECRET:
        log("STEREO_PLAYER_SECRET isn't set; the hub can't push tokens")
    threading.Thread(target=run_chromium, daemon=True).start()
    log(f"listening on :{PORT}")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
