"""Guestbook: a Polaroid wall of everyone who has visited.

Runs on the audio Pi, on the home Wi-Fi only (nothing is reachable from the internet).

  /          the page a guest opens from the TV's QR code: selfie, sign the strip, note on the back
  /wall      the wall the TV shows (inside the Armstrong TV launcher)
  /qr.svg    QR code for the guest page; /wifi.svg joins the Wi-Fi when WIFI_SSID is set

Cards live in DATA_DIR/<id>/ as photo.jpg, thumb.jpg, name.png, note.png (optional), video.mp4 or
video.webm (optional) and card.json. A video card is posted like a photo card (its photo is a frame
of the video) with "video": true; it stays off the wall until the video itself arrives with
PUT /api/cards/<id>/video?token=..., streamed to disk.
Hiding a card needs ADMIN_KEY (the TV passes it). Deleting one (DELETE /api/cards/<id>?key=..., from
the iPhone app) removes its folder from disk for good.

Settings come from the environment (/etc/guestbook.env): PORT, DATA_DIR, GUEST_URL, ADMIN_KEY,
WIFI_SSID, WIFI_PASSWORD.
"""
import base64
import json
import os
import re
import secrets
import shutil
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

HERE = Path(__file__).resolve().parent
STATIC = HERE / "static"
PORT = int(os.environ.get("PORT", "8095"))
DATA = Path(os.environ.get("DATA_DIR", str(Path.home() / "guestbook-data")))
ADMIN_KEY = os.environ.get("ADMIN_KEY", "")
WIFI_SSID = os.environ.get("WIFI_SSID", "")
WIFI_PASSWORD = os.environ.get("WIFI_PASSWORD", "")

MAX_BODY = 12 * 1024 * 1024
LIMITS = {"photo": 5 * 1024 * 1024, "thumb": 1024 * 1024, "name": 2 * 1024 * 1024, "note": 3 * 1024 * 1024}
MAGIC = {"photo": b"\xff\xd8\xff", "thumb": b"\xff\xd8\xff", "name": b"\x89PNG", "note": b"\x89PNG"}
FILES = {"photo": "photo.jpg", "thumb": "thumb.jpg", "name": "name.png", "note": "note.png"}
MAX_VIDEO = 200 * 1024 * 1024   # about a minute from a phone
# .mov from an iPhone is H.264 in a QuickTime box, which the TV's WebView plays when called video/mp4.
TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css",
         ".png": "image/png", ".jpg": "image/jpeg", ".svg": "image/svg+xml", ".json": "application/json",
         ".mp4": "video/mp4", ".webm": "video/webm"}
ID_RE = re.compile(r"^[a-z0-9]{12}$")
# Changes whenever a new server.py or page is deployed; an open wall reloads itself when it sees a new one.
BUILD = format(int(max(f.stat().st_mtime for f in [Path(__file__), *STATIC.iterdir()])), "x")

lock = threading.Lock()
recent = {}  # ip -> upload times, for a simple rate limit


def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.168.1.1", 80))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


GUEST_URL = os.environ.get("GUEST_URL") or f"http://{lan_ip()}:{PORT}/"


def qr_svg(text):
    import qrcode
    import qrcode.image.svg
    img = qrcode.make(text, image_factory=qrcode.image.svg.SvgPathImage, border=1,
                      error_correction=qrcode.constants.ERROR_CORRECT_M)
    return img.to_string()


def wifi_escape(s):
    return re.sub(r'([\\;,":])', r"\\\1", s)


def read_card(d):
    try:
        meta = json.loads((d / "card.json").read_text())
    except (OSError, ValueError):
        return None
    meta["id"] = d.name
    meta["note"] = (d / "note.png").exists()
    meta["thumb"] = (d / "thumb.jpg").exists()
    meta.pop("token", None)
    return meta


def all_cards(include_hidden):
    cards = []
    if DATA.exists():
        for d in DATA.iterdir():
            if d.is_dir() and ID_RE.match(d.name):
                c = read_card(d)
                if c and not c.get("uploading") and (include_hidden or not c.get("hidden")):
                    cards.append(c)
    cards.sort(key=lambda c: c.get("created", 0), reverse=True)
    return cards


def decode_data_url(value, kind):
    if not isinstance(value, str) or "," not in value:
        raise ValueError(f"{kind} missing")
    raw = base64.b64decode(value.split(",", 1)[1], validate=True)
    if len(raw) > LIMITS[kind]:
        raise ValueError(f"{kind} too large")
    if not raw.startswith(MAGIC[kind]):
        raise ValueError(f"{kind} is the wrong kind of image")
    return raw


class Handler(BaseHTTPRequestHandler):
    server_version = "Guestbook/1"

    def log_message(self, fmt, *args):
        pass

    # ---- helpers ----
    def send(self, code, body=b"", ctype="application/json", cache=None):
        if isinstance(body, str):
            body = body.encode()
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache or "no-store")
        self.end_headers()
        self.wfile.write(body)

    def file(self, path, cache="no-cache"):
        if not path.is_file():
            return self.send(404, {"error": "not found"})
        self.send(200, path.read_bytes(), TYPES.get(path.suffix, "application/octet-stream"), cache)

    def stream(self, path):
        """A video, honouring Range so the player can start before it has the whole file and seek."""
        if not path.is_file():
            return self.send(404, {"error": "not found"})
        size = path.stat().st_size
        start, end = 0, size - 1
        m = re.match(r"^bytes=(\d*)-(\d*)$", self.headers.get("Range") or "")
        if m and (m.group(1) or m.group(2)):
            if m.group(1):
                start = int(m.group(1))
                end = min(int(m.group(2)), size - 1) if m.group(2) else size - 1
            else:
                start = max(0, size - int(m.group(2)))
            if start > end:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        else:
            self.send_response(200)
        self.send_header("Content-Type", TYPES.get(path.suffix, "application/octet-stream"))
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "public, max-age=31536000, immutable")
        self.end_headers()
        try:
            with path.open("rb") as f:
                f.seek(start)
                left = end - start + 1
                while left > 0:
                    chunk = f.read(min(1 << 20, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass   # the player let go of this range

    def is_admin(self, q):
        return bool(ADMIN_KEY) and secrets.compare_digest(q.get("key", [""])[0], ADMIN_KEY)

    # ---- routes ----
    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        p = u.path
        if p in ("/", "/index.html"):
            return self.file(STATIC / "guest.html")
        if p == "/wall":
            print(f"wall opened by {self.client_address[0]}", flush=True)
            return self.file(STATIC / "wall.html")
        if p.startswith("/static/"):
            name = p[len("/static/"):]
            if "/" in name or name.startswith("."):
                return self.send(404, {"error": "not found"})
            return self.file(STATIC / name, "public, max-age=86400")
        if p == "/qr.svg":
            return self.send(200, qr_svg(GUEST_URL), TYPES[".svg"], "public, max-age=3600")
        if p == "/wifi.svg":
            if not WIFI_SSID:
                return self.send(404, {"error": "no wifi set"})
            text = f"WIFI:T:WPA;S:{wifi_escape(WIFI_SSID)};P:{wifi_escape(WIFI_PASSWORD)};;"
            return self.send(200, qr_svg(text), TYPES[".svg"], "public, max-age=3600")
        if p == "/api/config":
            return self.send(200, {"guestUrl": GUEST_URL, "wifi": WIFI_SSID or None})
        if p == "/api/cards":
            return self.send(200, {"cards": all_cards(self.is_admin(q)), "build": BUILD})
        m = re.match(r"^/cards/([a-z0-9]{12})/(photo\.jpg|thumb\.jpg|name\.png|note\.png)$", p)
        if m:
            return self.file(DATA / m.group(1) / m.group(2), "public, max-age=31536000, immutable")
        m = re.match(r"^/cards/([a-z0-9]{12})/(video\.(?:mp4|webm))$", p)
        if m:
            return self.stream(DATA / m.group(1) / m.group(2))
        return self.send(404, {"error": "not found"})

    def do_PUT(self):
        u = urlparse(self.path)
        m = re.match(r"^/api/cards/([a-z0-9]{12})/video$", u.path)
        if not m:
            return self.send(404, {"error": "not found"})
        d = DATA / m.group(1)
        try:
            meta = json.loads((d / "card.json").read_text())
        except (OSError, ValueError):
            return self.send(404, {"error": "not found"})
        token = parse_qs(u.query).get("token", [""])[0]
        if not meta.get("uploading") or not meta.get("token") or not secrets.compare_digest(token, meta["token"]):
            return self.send(403, {"error": "not allowed"})
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            return self.send(400, {"error": "no video"})
        if length > MAX_VIDEO:
            return self.send(413, {"error": "That video is too long. Keep it under a minute."})
        part = d / "video.part"
        head = b""
        with part.open("wb") as f:
            left = length
            while left > 0:
                chunk = self.rfile.read(min(1 << 20, left))
                if not chunk:
                    break
                if len(head) < 16:
                    head += chunk[:16]
                f.write(chunk)
                left -= len(chunk)
        if left > 0:
            part.unlink(missing_ok=True)
            return self.send(400, {"error": "The upload was cut off. Try again."})
        if head[4:8] == b"ftyp":
            name = "video.mp4"
        elif head[:4] == b"\x1a\x45\xdf\xa3":
            name = "video.webm"
        else:
            part.unlink(missing_ok=True)
            return self.send(400, {"error": "That isn't a video the TV can play."})
        part.rename(d / name)
        with lock:
            meta = json.loads((d / "card.json").read_text())
            meta.update(video=name, uploading=False, created=time.time())
            meta.pop("token", None)
            (d / "card.json").write_text(json.dumps(meta))
        return self.send(200, {"ok": True})

    def do_POST(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        p = u.path
        if p == "/api/cards":
            return self.add_card()
        m = re.match(r"^/api/cards/([a-z0-9]{12})/(hide|show)$", p)
        if m:
            if not self.is_admin(q):
                return self.send(403, {"error": "not allowed"})
            d = DATA / m.group(1)
            c = read_card(d)
            if not c:
                return self.send(404, {"error": "not found"})
            with lock:
                meta = json.loads((d / "card.json").read_text())
                meta["hidden"] = m.group(2) == "hide"
                (d / "card.json").write_text(json.dumps(meta))
            return self.send(200, {"ok": True})
        return self.send(404, {"error": "not found"})

    def do_DELETE(self):
        u = urlparse(self.path)
        m = re.match(r"^/api/cards/([a-z0-9]{12})$", u.path)
        if not m:
            return self.send(404, {"error": "not found"})
        if not self.is_admin(parse_qs(u.query)):
            return self.send(403, {"error": "not allowed"})
        d = DATA / m.group(1)
        if not d.is_dir():
            return self.send(404, {"error": "not found"})
        with lock:
            shutil.rmtree(d, ignore_errors=True)
        print(f"card {m.group(1)} deleted by {self.client_address[0]}", flush=True)
        return self.send(200, {"ok": True})

    def add_card(self):
        ip = self.client_address[0]
        now = time.time()
        with lock:
            times = [t for t in recent.get(ip, []) if now - t < 600]
            if len(times) >= 12:
                return self.send(429, {"error": "Too many in a row. Try again in a few minutes."})
            times.append(now)
            recent[ip] = times
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > MAX_BODY:
            return self.send(413, {"error": "too large"})
        try:
            body = json.loads(self.rfile.read(length))
            parts = {"photo": decode_data_url(body.get("photo"), "photo"),
                     "name": decode_data_url(body.get("name"), "name")}
            if body.get("thumb"):
                parts["thumb"] = decode_data_url(body["thumb"], "thumb")
            if body.get("note"):
                parts["note"] = decode_data_url(body["note"], "note")
        except (ValueError, TypeError) as e:
            return self.send(400, {"error": str(e)})
        cid = secrets.token_hex(6)
        d = DATA / cid
        d.mkdir(parents=True)
        for kind, raw in parts.items():
            (d / FILES[kind]).write_bytes(raw)
        label = str(body.get("label") or "").strip()[:60]   # what the strip says, as typed
        meta = {"created": now, "hidden": False, "label": label}
        if body.get("video"):
            # kept off the wall until the video itself is PUT with this token
            meta.update(uploading=True, token=secrets.token_urlsafe(16))
        (d / "card.json").write_text(json.dumps(meta))
        return self.send(201, {"id": cid, "token": meta.get("token")})


if __name__ == "__main__":
    DATA.mkdir(parents=True, exist_ok=True)
    print(f"guestbook on :{PORT}, guests at {GUEST_URL}, cards in {DATA}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
