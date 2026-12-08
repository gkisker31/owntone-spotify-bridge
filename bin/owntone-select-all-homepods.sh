#!/bin/bash
# ExecStartPost for owntone-combined. Mode-aware:
#   spotify mode  → select all 4 outputs at vol=100
#   turntable mode → skip (owntone-dj owns Bedroom + Office)
set -u
LOG=/var/log/owntone-combined-select.log
log() { echo "$(date +%FT%T) $*" >> "$LOG"; }

for i in $(seq 1 15); do
    if curl -sf --max-time 2 "http://localhost:3692/api/outputs" > /dev/null; then
        break
    fi
    sleep 1
done

MODE=$(cat /var/lib/owntone-source/mode 2>/dev/null || echo spotify)
log "mode=$MODE"
if [ "$MODE" = "turntable" ]; then
    log "turntable mode active — skipping"
    exit 0
fi

# EntRoom excluded — selected only when music plays (librespot event hook)
for id in __BEDROOM_ID__ __OFFICE_ID__ __KITCHEN_ID__; do
    http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
        -X PUT "http://localhost:3692/api/outputs/$id" \
        -H "Content-Type: application/json" \
        -d "{\"selected\": true, \"volume\": 100}")
    log "select $id → $http"
done
