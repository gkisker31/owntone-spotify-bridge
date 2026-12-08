#!/bin/bash
# Daily reboot wrapper. Skip if owntone-combined is actively playing music
# (user still listening — don't interrupt). Next days 04:00 will try again.
#
# Also skip if owntone-dj is playing (record player session active).
set -u
LOG_TAG=safe-daily-reboot

state_of() {
    curl -s --max-time 3 "http://localhost:$1/api/player" 2>/dev/null \
      | python3 -c "import sys,json; print(json.load(sys.stdin).get(chr(39)+chr(115)+chr(116)+chr(97)+chr(116)+chr(101)+chr(39),chr(39)+chr(63)+chr(39)))" 2>/dev/null
}

combined_state=$(state_of 3692)
dj_state=$(state_of 3698)

logger -t "$LOG_TAG" "combined=$combined_state dj=$dj_state"

if [ "$combined_state" = "play" ] || [ "$dj_state" = "play" ]; then
    logger -t "$LOG_TAG" "music actively playing — SKIPPING daily reboot"
    exit 0
fi

logger -t "$LOG_TAG" "no active playback — rebooting"
exec /sbin/reboot
