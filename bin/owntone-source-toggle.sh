#!/bin/bash
# Source toggle: swap HomePod ownership between Spotify (combined:3692) and
# turntable (dj:3698). The button is the sole selector.
#
# Action resolution (no-arg / "toggle"):
#   - If combined is currently PLAYING (Spotify is live) → enter turntable
#   - Else if dj is currently PLAYING (WiiM audio is flowing) → enter spotify
#   - Else fall back to state file: flip the recorded mode
# Explicit modes also work via "spotify" | "turntable" | "apply".
#
# Modes:
#   spotify   → combined owns all 4 HomePods at 100%. dj outputs deselected.
#   turntable → combined paused and all 4 outputs deselected. dj owns Bedroom+Office.
set -u

# 2026-11-15: serialize concurrent invocations so rapid button-presses or a
# button + librespot-event race can't half-apply a mode. Non-blocking; if
# another instance is already running, we exit without doing anything.
exec 9>/var/lock/owntone-source-toggle.lock
if ! flock -n 9; then
    logger -t source-toggle "another instance is running, skipping"
    exit 0
fi


CMB_PORT=3692
DJ_PORT=3698
BEDROOM=__BEDROOM_ID__
OFFICE=__OFFICE_ID__
KITCHEN=__KITCHEN_ID__
ENTROOM=__APPLE_TV_ID__
STATE_FILE=/var/lib/owntone-source/mode
FIVES_HELPER=/usr/local/bin/klipsch-fives-input.sh

# Per-output volume targets (easy to tune).
DJ_BEDROOM_VOL=100
DJ_OFFICE_VOL=40
SPOTIFY_ALL_VOL=100

NTFY_TOPIC="YOUR-NTFY-TOPIC"
LOG_TAG="source-toggle"

log() { logger -t "$LOG_TAG" "$*"; }
ntfy() {
  local title="$1" body="$2" tags="${3:-arrows_counterclockwise,speaker}"
  curl -s --max-time 3 \
    -H "Title: $title" -H "Tags: $tags" -H "Priority: 3" \
    -d "$body" "https://ntfy.sh/$NTFY_TOPIC" >/dev/null 2>&1 || true
}
put_sel() {
  curl -s -o /dev/null --max-time 3 -X PUT \
    -H 'Content-Type: application/json' \
    -d "{\"selected\":$3}" "http://localhost:$1/api/outputs/$2" || true
}
put_vol() {
  curl -s -o /dev/null --max-time 3 -X PUT \
    -H 'Content-Type: application/json' \
    -d "{\"volume\":$3}" "http://localhost:$1/api/outputs/$2" || true
}
player() {
  curl -s -o /dev/null --max-time 3 -X PUT \
    -H 'Content-Type: application/json' \
    "http://localhost:$1/api/player/$2" || true
}
player_state() {
  curl -s --max-time 2 "http://localhost:$1/api/player" \
    | python3 -c 'import sys,json; print(json.load(sys.stdin).get("state","?"))' 2>/dev/null \
    || echo "?"
}

read_mode()  { cat "$STATE_FILE" 2>/dev/null || echo spotify; }
write_mode() { mkdir -p "$(dirname "$STATE_FILE")"; echo "$1" > "$STATE_FILE"; }

enter_spotify() {
  rm -f /var/run/librespot-combined-primed /var/run/librespot-combined-primed.q 2>/dev/null || true
  log "enter_spotify: deselect Bedroom+Office on dj, select all 4 on combined, vols=$SPOTIFY_ALL_VOL"
  put_sel $DJ_PORT $BEDROOM false
  put_sel $DJ_PORT $OFFICE  false
  # EntRoom gets selected only when music actively plays (librespot event hook).
  # Keeps Apple TV free for phone mirroring / TV content when music is idle.
  for id in $BEDROOM $OFFICE $KITCHEN; do
    put_sel $CMB_PORT $id true
    put_vol $CMB_PORT $id $SPOTIFY_ALL_VOL
  done
  put_sel $CMB_PORT $ENTROOM false
  # 2026-11-19: ensure combined.fifo is in the queue so play has something to start.
  # /play returns 500 if queue is empty. clear=true wipes stale items first.
  curl -s -o /dev/null --max-time 5 -X POST 'http://localhost:3692/api/queue/items/add?expression=path%20is%20%22/srv/combined/combined.fifo%22&clear=true&playback=start' || true
  # Fives → TV input (async; retries handled by helper)
  nohup "$FIVES_HELPER" tv >/dev/null 2>&1 &
  write_mode spotify
  # pre-warm AirPlay 2 RTSP so the next play is near-instant
  TOKEN=$(cat /etc/wake-recover.token 2>/dev/null)
  if [ -n "$TOKEN" ]; then
    nohup curl -s -m 15 -X POST -H "Authorization: Bearer $TOKEN" \
      http://127.0.0.1:8787/warmup >/dev/null 2>&1 &
  fi
  ntfy "Spotify mode" "Whole-house Spotify, all 4 HomePods at 100%." "notes,speaker"
}

enter_turntable() {
  rm -f /var/run/librespot-combined-primed /var/run/librespot-combined-primed.q 2>/dev/null || true
  log "enter_turntable: pause combined, deselect all 4 on combined, select Bedroom+Office on dj (B=$DJ_BEDROOM_VOL O=$DJ_OFFICE_VOL)"
  player $CMB_PORT pause
  for id in $BEDROOM $OFFICE $KITCHEN $ENTROOM; do
    put_sel $CMB_PORT $id false
  done
  put_sel $DJ_PORT $BEDROOM true
  put_sel $DJ_PORT $OFFICE  true
  put_vol $DJ_PORT $BEDROOM $DJ_BEDROOM_VOL
  put_vol $DJ_PORT $OFFICE  $DJ_OFFICE_VOL
  # Fives → Phono input (async; retries handled by helper)
  nohup "$FIVES_HELPER" phono >/dev/null 2>&1 &
  write_mode turntable
  ntfy "Turntable mode" "WiiM → Bedroom ($DJ_BEDROOM_VOL%) + Office ($DJ_OFFICE_VOL%). Kitchen + Living Room cut." "record_button,speaker"
}

smart_toggle() {
  local cmb dj mode
  cmb=$(player_state $CMB_PORT)
  dj=$(player_state $DJ_PORT)
  mode=$(read_mode)
  log "smart_toggle: combined=$cmb dj=$dj stored_mode=$mode"
  if [ "$cmb" = "play" ]; then
    enter_turntable
  elif [ "$dj" = "play" ]; then
    enter_spotify
  else
    # Neither is actively playing — flip stored mode.
    if [ "$mode" = "spotify" ]; then enter_turntable; else enter_spotify; fi
  fi
}

action="${1:-toggle}"
case "$action" in
  spotify)   enter_spotify ;;
  turntable) enter_turntable ;;
  apply)
    if [ "$(read_mode)" = "turntable" ]; then enter_turntable; else enter_spotify; fi
    ;;
  toggle|"") smart_toggle ;;
  *) echo "usage: $0 [toggle|spotify|turntable|apply]" >&2; exit 2 ;;
esac
