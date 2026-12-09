# Guestbook

A Polaroid wall of everyone who has visited. The TV launcher's **Guestbook** tile shows the wall: Polaroids clipped to copper string lights on an exposed brick wall. ⏯ on the remote shows the QR code (an empty wall shows it by itself). A guest scans it, takes a selfie, types their name (or the occasion), which is written on the Polaroid's strip in handwriting, and draws a note on the back with a finger. The card develops on the TV and joins the wall.

- `server.py`: Python standard library plus `python3-qrcode`. Runs on the audio Pi as `guestbook.service`, port 8095, on the home Wi-Fi only.
- `static/guest.html`: the phone page. `static/wall.html`: the TV wall, also usable in a browser with the arrow keys, Enter, Esc, `m` and `q` (for ⏯).
- `make_brick.py`: draws `static/brick.jpg`.
- `make_frames.py`: draws `static/front.png` and `back.png` (Polaroid 600 proportions) and their `-sm` copies.
- Cards are kept on the Pi in `~/guestbook-data/<id>/`, never in this repo.
- `/etc/guestbook.env` on the Pi: `ADMIN_KEY` (the TV's key for taking cards down) and, optionally, `WIFI_SSID` / `WIFI_PASSWORD` to show a join-the-Wi-Fi QR next to the main one.

On the TV: arrows move, OK opens a card big and flips it, ◀ ▶ step through cards, Menu twice takes one down, ⏯ shows or hides the QR code, Back closes. There is no slideshow. A new card shows its front for 3 s, its back for 3 s, then flies onto its clip on the wire.

Deploy: `rsync -a server.py static guestbook.service <audio pi>:/opt/guestbook/` then `sudo systemctl restart guestbook`.
