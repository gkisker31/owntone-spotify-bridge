#!/bin/bash
# Owntone stack health probe. Runs every 2 min via timer. Ntfys on new failures
# (rate-limited to once per 15 min per failure type).
set -u

NTFY_URL="https://ntfy.sh/YOUR-NTFY-TOPIC"
STATE=/var/run/owntone-health-probe
mkdir -p "$STATE"

notify() {
    local title="$1"; local msg="$2"; local prio="${3:-high}"
    local key="$STATE/sent-$(echo "$title" | tr -c "a-zA-Z0-9" "_")"
    if [ -f "$key" ]; then
        local age=$(( $(date +%s) - $(stat -c %Y "$key") ))
        [ $age -lt 900 ] && return
    fi
    curl -s -H "Title: $title" -H "Priority: $prio" -d "$msg" "$NTFY_URL" > /dev/null
    touch "$key"
    logger -t owntone-health-probe "NTFY: $title :: $msg"
}

OK=1

# 1. Core services active
for svc in raspotify-combined owntone-combined owntone-dj owntone-output-watchdog wake-recover record-end-detector; do
    if ! systemctl is-active --quiet "$svc"; then
        notify "owntone stack: $svc not active" "systemctl status: $(systemctl is-active $svc 2>&1)" urgent
        OK=0
    fi
done

# 2. Port 319 held by owntone-combined (required for AirPlay 2 PTP group sync)
port319_pid=$(ss -ulnp 2>/dev/null | grep ":319 " | head -1 | grep -oE "pid=[0-9]+" | head -1 | cut -d= -f2)
if [ -z "$port319_pid" ]; then
    notify "PTP port 319 not bound" "AirPlay 2 group sync requires this. owntone-combined likely crashed." urgent
    OK=0
else
    # Verify it is the combined process (not dj)
    cmd=$(cat /proc/$port319_pid/cmdline 2>/dev/null | tr "\0" " ")
    if ! echo "$cmd" | grep -q "owntone-combined.conf"; then
        notify "PTP port 319 wrong owner" "Held by pid $port319_pid: $cmd" high
        OK=0
    fi
fi

# 3. All 4 HomePods + EntRoom reachable
down=""
for np in "Bedroom:__BEDROOM_IP__" "Office:__OFFICE_IP__" "Kitchen:__KITCHEN_IP__" "EntRoom:__APPLE_TV_IP__"; do
    name=${np%%:*}; ip=${np##*:}
    if ! ping -c 1 -W 2 "$ip" >/dev/null 2>&1; then
        down="$down $name"
    fi
done
if [ -n "$down" ]; then
    notify "owntone: speakers offline" "$down unreachable" high
    OK=0
fi

# 4. Spotify Connect "Apple Devices" still advertising
if ! timeout 10 avahi-browse -rt _spotify-connect._tcp 2>/dev/null | grep -q "Apple Devices"; then
    notify "owntone: Apple Devices mDNS missing" "Spotify picker will not see us" high
    OK=0
fi

# 5. All 4 outputs selected on owntone-combined (safety check)
unselected=""
outputs_json=$(curl -s --max-time 3 http://localhost:3692/api/outputs 2>/dev/null)
for id_name in "__BEDROOM_ID__:Bedroom" "__OFFICE_ID__:Office" "__KITCHEN_ID__:Kitchen" "__APPLE_TV_ID__:EntRoom"; do
    id=${id_name%%:*}; name=${id_name##*:}
    sel=$(echo "$outputs_json" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    for o in d.get(\"outputs\", []):
        if str(o.get(\"id\")) == \"$id\":
            print(o.get(\"selected\")); break
except Exception:
    print(\"?\")
" 2>/dev/null)
    if [ "$sel" != "True" ]; then
        unselected="$unselected $name"
    fi
done
if [ -n "$unselected" ]; then
    notify "owntone outputs deselected" "$unselected — output-watchdog should re-select" high
    # Trigger immediate re-selection
    /usr/local/bin/owntone-select-all-homepods.sh 2>/dev/null &
    OK=0
fi

# 6. RTSP storm detection — >8 "closed RTSP connection" events in 2 min indicates the failure loop
storm=$(sudo journalctl -u owntone-combined --since "2 minutes ago" 2>/dev/null | grep -c "closed RTSP connection")
if [ "$storm" -gt 8 ]; then
    notify "RTSP storm detected" "$storm RTSP closures in last 2 min. owntone may need a safe-restart." urgent
    OK=0
fi

# 7. librespot authenticated recently
if ! sudo journalctl -u raspotify-combined --since "1 hour ago" 2>/dev/null | grep -q "Authenticated as"; then
    # ok if its been authenticated silent, but check it is at least running
    if ! pgrep -f "librespot.*librespot-event-combined.sh" > /dev/null; then
        notify "librespot not running" "raspotify-combined has no librespot process" urgent
        OK=0
    fi
fi

# 8. Librespot stuck in "device became inactive" — Spotify picker goes dead
# after extended idle (librespot 0.8.0 chronic bug). Auto-recover IFF:
#   - recent "device became inactive" events (>=2 in last 20 min)
#   - AND no "active device" recovery in last 5 min
#   - AND owntone is NOT currently playing (don't disrupt active listening)
# Then restart raspotify-combined and ntfy.
recent_inactive=$(sudo journalctl -u raspotify-combined --since "20 minutes ago" 2>/dev/null \
    | grep -c "device became inactive")
recent_active=$(sudo journalctl -u raspotify-combined --since "5 minutes ago" 2>/dev/null \
    | grep -cE "active device <[a-f0-9]")
if [ "$recent_inactive" -ge 2 ] && [ "$recent_active" -eq 0 ]; then
    cur_state=$(curl -s --max-time 3 http://localhost:3692/api/player 2>/dev/null \
        | python3 -c 'import sys,json; print(json.load(sys.stdin).get("state","?"))' 2>/dev/null)
    cur_state=${cur_state:-?}
    if [ "$cur_state" != "play" ]; then
        logger -t owntone-health-probe "librespot stuck (inactive=$recent_inactive active=$recent_active state=$cur_state) — restarting raspotify-combined"
        sudo systemctl restart raspotify-combined
        notify "librespot auto-recovered" "Spotify picker was dead (device-inactive x$recent_inactive, no recovery). Restarted raspotify-combined." default
        OK=0
    else
        logger -t owntone-health-probe "librespot inactive events seen (x$recent_inactive) but state=play — not restarting"
    fi
fi

# Cleanup stale notify-rate-limit flags when all green
if [ $OK -eq 1 ]; then
    for f in $STATE/sent-*; do
        [ -e "$f" ] || continue
        age=$(( $(date +%s) - $(stat -c %Y "$f") ))
        [ $age -gt 600 ] && rm -f "$f"
    done
fi
