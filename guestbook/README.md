# Guestbook

A Polaroid wall of everyone who has visited. The TV launcher's **Guestbook** tile shows the wall with a QR code. A guest scans it, takes a selfie, signs their name on the Polaroid's strip with a finger, and writes a note on the back. The card develops on the TV and joins the wall.

- `server.py`: Python standard library plus `python3-qrcode`. Runs on the audio Pi as `guestbook.service`, port 8095, on the home Wi-Fi only.
- `static/guest.html`: the phone page. `static/wall.html`: the TV wall, also usable in a browser with the arrow keys, Enter, Esc and `m`.
- `make_frames.py`: draws `static/front.png` and `back.png` (Polaroid 600 proportions) and their `-sm` copies.
- Cards are kept on the Pi in `~/guestbook-data/<id>/`, never in this repo.
- `/etc/guestbook.env` on the Pi: `ADMIN_KEY` (the TV's key for taking cards down) and, optionally, `WIFI_SSID` / `WIFI_PASSWORD` to show a join-the-Wi-Fi QR next to the main one.

On the TV: arrows move, OK opens a card big and flips it, ◀ ▶ step through cards, Menu twice takes one down, Back closes. Left alone for a minute, the wall shows random cards and their notes.

Deploy: `rsync -a server.py static guestbook.service <audio pi>:/opt/guestbook/` then `sudo systemctl restart guestbook`.
