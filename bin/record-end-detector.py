#!/usr/bin/env python3
"""
Record-end detector.

Captures audio from the PipeWire sink that WiiM BT feeds (owntone_dj
monitor source), computes RMS in 2-second windows. If RMS stays below a
threshold for 20 minutes continuously while mode==turntable, trigger
`owntone-source-toggle.sh spotify` — assumes the vinyl record ended and the
needle is clicking against the end-groove / sitting silent.

Design notes
- parec supplies raw S16LE stereo @ 44100 Hz
- 2 sec window = 176_400 bytes
- RMS silence floor: ~50 for digital silence; end-of-record clicks push
  peaks high momentarily but AVERAGE RMS stays very low (<200)
- Normal music RMS ~ 3000+
- QUIET_RMS_THRESHOLD = 400 catches end-of-record robustly without
  false-firing on quiet classical passages
"""
import os
import subprocess
import time
import struct
import math
import sys
import logging

MODE_FILE = "/var/lib/owntone-source/mode"
TOGGLE = "/usr/local/bin/owntone-source-toggle.sh"
SOURCE = "owntone_dj.monitor"  # PipeWire monitor for the sink WiiM feeds

SAMPLE_RATE = 44100
CHANNELS = 2
BYTES_PER_SAMPLE = 2
WINDOW_SECONDS = 2
WINDOW_BYTES = SAMPLE_RATE * CHANNELS * BYTES_PER_SAMPLE * WINDOW_SECONDS
QUIET_RMS_THRESHOLD = 400
QUIET_LIMIT_S = 20 * 60   # 20 min of near-silence → flip


def rms(pcm_bytes: bytes) -> float:
    n = len(pcm_bytes) // 2
    if n == 0:
        return 0.0
    samples = struct.unpack(f"<{n}h", pcm_bytes)
    sq = 0.0
    for s in samples:
        sq += s * s
    return math.sqrt(sq / n)


def mode() -> str:
    try:
        with open(MODE_FILE) as f:
            return f.read().strip()
    except FileNotFoundError:
        return ""


def main():
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s record-end: %(message)s",
    )
    LOG = logging.getLogger("record-end")

    quiet_since: float | None = None
    # Launch parec; bytes stream to its stdout
    proc = subprocess.Popen(
        ["parec", "-d", SOURCE, "--raw",
         "--format=s16le", "--rate=44100", "--channels=2"],
        stdout=subprocess.PIPE, bufsize=0,
    )
    LOG.info("parec launched for %s (threshold RMS=%d, limit=%ds)",
             SOURCE, QUIET_RMS_THRESHOLD, QUIET_LIMIT_S)

    try:
        while True:
            buf = bytearray()
            while len(buf) < WINDOW_BYTES:
                piece = proc.stdout.read(WINDOW_BYTES - len(buf))
                if not piece: break
                buf.extend(piece)
            chunk = bytes(buf)
            if len(chunk) < WINDOW_BYTES:
                LOG.warning("short read %d / %d — parec maybe died, restarting", len(chunk), WINDOW_BYTES)
                proc.kill(); proc.wait()
                time.sleep(2)
                proc = subprocess.Popen(
                    ["parec", "-d", SOURCE, "--raw",
                     "--format=s16le", "--rate=44100", "--channels=2"],
                    stdout=subprocess.PIPE, bufsize=0,
                )
                continue

            cur_mode = mode()
            if cur_mode != "turntable":
                # Reset state when not in turntable mode
                quiet_since = None
                continue

            level = rms(chunk)
            now = time.time()
            if level < QUIET_RMS_THRESHOLD:
                if quiet_since is None:
                    quiet_since = now
                    LOG.info("quiet start RMS=%.0f", level)
                elif now - quiet_since >= QUIET_LIMIT_S:
                    LOG.info("quiet %.0fs >= %ds (RMS=%.0f) — flipping to spotify",
                             now - quiet_since, QUIET_LIMIT_S, level)
                    try:
                        subprocess.run([TOGGLE, "spotify"], timeout=15, check=False)
                        # Also cut power to the turntable plug if configured
                        try:
                            subprocess.run(["/usr/local/bin/turntable-plug-off.py", "off"],
                                           timeout=20, check=False)
                        except Exception as e:
                            LOG.warning("plug-off failed: %s", e)
                    except Exception as e:
                        LOG.error("toggle failed: %s", e)
                    quiet_since = None  # reset
            else:
                if quiet_since is not None:
                    LOG.info("audio back RMS=%.0f — quiet reset", level)
                quiet_since = None
    finally:
        proc.kill()


if __name__ == "__main__":
    main()
