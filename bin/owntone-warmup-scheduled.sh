#!/bin/bash
# Fires POST /warmup on wake-recover server. Runs before typical listening
# windows so cold AirPlay 2 handshake isn't the user's first-play experience.
# Added 2026-11-07 as part of symptom-2 (startup stall) mitigation.
set -u
TOKEN_FILE=/etc/wake-recover.token
if [ ! -r "$TOKEN_FILE" ]; then
    logger -t owntone-warmup-scheduled "token file $TOKEN_FILE unreadable; aborting"
    exit 0
fi
TOKEN=$(cat "$TOKEN_FILE")
RESULT=$(curl -sS -w '\n%{http_code}' -X POST -H "Authorization: Bearer $TOKEN" --max-time 30 http://127.0.0.1:8787/warmup 2>&1)
HTTP_CODE=$(echo "$RESULT" | tail -1)
BODY=$(echo "$RESULT" | head -n -1 | tr -d '\n' | head -c 200)
logger -t owntone-warmup-scheduled "http=$HTTP_CODE body=$BODY"
exit 0
