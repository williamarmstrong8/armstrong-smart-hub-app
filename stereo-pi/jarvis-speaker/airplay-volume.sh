#!/bin/sh
# Run by shairport-sync whenever the phone sets its AirPlay volume (also when it connects); the
# volume is appended as an argument and ignored here. stream.py sees the file change and clears
# Jarvis's music cut, so the phone's own slider has its full range again.
touch /tmp/airplay-volume-set
