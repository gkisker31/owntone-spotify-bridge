#!/bin/bash
# librespot event hook for combined instance.
#
# Role of EntRoom: Apple TV is also used for video mirroring / TV. We only
# claim its AirPlay 2 audio slot while music is actively playing. On
# playing: select EntRoom. On pause/stop/disconnect: deselect EntRoom so
# the phone can AirPlay mirror video to Apple TV without conflict.
#
# Hardened with verify+retry on play (2026-11-20 lesson).
set -u
logger -t librespot-event-combined "event=${PLAYER_EVENT:-NULL} track=${TRACK_ID:-NULL}"

CMB=http://localhost:3692
FIFO=/srv/combined/combined.fifo
SENT=/var/run/librespot-combined-primed
ENT_ROOM=240416471248975

owntone_state() {
    curl -s --max-time 3 "$CMB/api/player" 2>/dev/null \
      | python3 -c "import sys,json; print(json.load(sys.stdin).get(chr(115)+chr(116)+chr(97)+chr(116)+chr(101),chr(0)))" 2>/dev/null
}

put_play()  { curl -s --max-time 5 -X PUT "$CMB/api/player/play"  -H "Content-Type: application/json" >/dev/null 2>&1; }
put_pause() { curl -s --max-time 5 -X PUT "$CMB/api/player/pause" -H "Content-Type: application/json" >/dev/null 2>&1; }

select_entroom() {
    curl -s --max-time 5 -X PUT "$CMB/api/outputs/$ENT_ROOM" \
        -H "Content-Type: application/json" -d "{\"selected\": true, \"volume\": 100}" \
        -o /dev/null -w "%{http_code}" 2>/dev/null
}
deselect_entroom() {
    curl -s --max-time 5 -X PUT "$CMB/api/outputs/$ENT_ROOM" \
        -H "Content-Type: application/json" -d "{\"selected\": false}" \
        -o /dev/null -w "%{http_code}" 2>/dev/null
}

verify_play_with_retries() {
    local i state
    for i in 1 2 3 4; do
        state=$(owntone_state)
        if [ "$state" = "play" ]; then
            [ $i -gt 1 ] && logger -t librespot-event-combined "play verified on attempt $i"
            return 0
        fi
        logger -t librespot-event-combined "play attempt $i: state=\"$state\" re-PUTing"
        put_play
        sleep 2
    done
    logger -t librespot-event-combined "ERROR: owntone state=\"$state\" after 4 play attempts"
    return 1
}

case "${PLAYER_EVENT:-}" in
    track_changed)
        # Fetch + forward Spotify track metadata SYNCHRONOUSLY so the .metadata
        # pipe is written before the playing event triggers owntone's AirPlay
        # RTSP ANNOUNCE. owntone holds the pipe open at all times, so the write
        # succeeds even while paused between tracks.
        if [ -n "${TRACK_ID:-}" ]; then
            /usr/local/bin/spotify-metadata-forwarder.py "$TRACK_ID" 2>&1 | logger -t spotify-metadata
        fi
        ;;

    session_connected)
        rm -f "$SENT" 2>/dev/null || true
        # Pre-warm HomePods only (EntRoom excluded)
        TOKEN=$(cat /etc/wake-recover.token 2>/dev/null)
        if [ -n "$TOKEN" ]; then
            nohup curl -s -m 15 -X POST -H "Authorization: Bearer $TOKEN" \
                http://127.0.0.1:8787/warmup >/dev/null 2>&1 &
        fi
        ;;
    playing)
        # Select EntRoom now that music is actually starting
        http=$(select_entroom)
        logger -t librespot-event-combined "select EntRoom → $http"
        # Wait for librespot to have bytes in the pipe, then play
        timeout 5 /usr/bin/inotifywait -qq -e modify "$FIFO" 2>/dev/null
        put_play
        verify_play_with_retries || true
        if [ ! -f "$SENT" ]; then
            touch "$SENT"
            nohup /usr/local/bin/klipsch-fives-input.sh tv >/dev/null 2>&1 &
        fi
        ;;
    paused)
        # NOTE: librespot fires paused in a transient loaded-but-not-playing state
        # (between track_changed and playing). Teardown here caused owntone to return
        # 500 on pause + re-do the handshake when playing fires. Skip the teardown
        # for paused; only release on stopped / session_disconnected.
        logger -t librespot-event-combined "pause event (ignored — keep EntRoom + owntone alive)"
        ;;
    session_disconnected|stopped)
        http=$(deselect_entroom)
        logger -t librespot-event-combined "disconnect/stop: deselect EntRoom → $http"
        rm -f "$SENT" 2>/dev/null || true
        put_pause
        ;;
esac
