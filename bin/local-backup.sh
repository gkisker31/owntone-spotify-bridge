#!/bin/bash
# Daily backup of critical state to a local directory. Keep 7-day rolling.
# Also mirror to home NAS when it's reachable (silent skip when offline).
#
# What's backed up:
#   /var/cache/owntone-combined/songs3.db   (Apple TV auth_key, owntone state)
#   /var/cache/owntone-dj/songs3.db          (DJ instance state)
#   /root/.pyatv.conf                        (Apple TV pair credentials)
#   /etc/spotify-webapi.env                  (Spotify API creds)
#   /etc/wake-recover.token                  (warmup auth token)
#   /etc/raspotify/*                         (librespot configs)
#   /etc/owntone*.conf                       (owntone configs)
#   /usr/local/bin/*.sh /*.py                (all our custom scripts — copied by name)
#   /etc/systemd/system/raspotify-* owntone-* record-* wake-* pyatv-* safe-* (service units)
set -u
BACKUP_DIR=/var/backups/owntone-stack
mkdir -p "$BACKUP_DIR"
STAMP=$(date +%Y%m%d)
TMP=$(mktemp -d /tmp/owntone-backup.XXXX)

copy_if_exists() {
    [ -e "$1" ] && cp -a "$1" "$TMP/" 2>/dev/null
}

# Critical creds + state
copy_if_exists /var/cache/owntone-combined/songs3.db
copy_if_exists /var/cache/owntone-dj/songs3.db
copy_if_exists /root/.pyatv.conf
copy_if_exists /etc/spotify-webapi.env
copy_if_exists /etc/wake-recover.token
# Configs
mkdir -p "$TMP/raspotify" && cp -a /etc/raspotify/conf* "$TMP/raspotify/" 2>/dev/null
mkdir -p "$TMP/owntone-confs" && cp -a /etc/owntone*.conf "$TMP/owntone-confs/" 2>/dev/null
# Scripts
mkdir -p "$TMP/bin"
cp -a /usr/local/bin/*.sh /usr/local/bin/*.py /usr/local/bin/wake-recover-server /usr/local/bin/pyatv-bridge* 2>/dev/null "$TMP/bin/" 2>/dev/null
# Systemd units
mkdir -p "$TMP/systemd"
cp -a /etc/systemd/system/raspotify-* /etc/systemd/system/owntone-* /etc/systemd/system/record-* /etc/systemd/system/wake-* /etc/systemd/system/pyatv-* /etc/systemd/system/safe-* /etc/systemd/system/daily-reboot.* /etc/systemd/system/turntable-* /etc/systemd/system/shelly-* 2>/dev/null "$TMP/systemd/" 2>/dev/null
# Drop-ins
cp -ra /etc/systemd/system/owntone-combined.service.d /etc/systemd/system/raspotify-combined.service.d 2>/dev/null "$TMP/systemd/" 2>/dev/null

# Tar + place
tar czf "$BACKUP_DIR/stack-$STAMP.tar.gz" -C "$TMP" . 2>/dev/null
rm -rf "$TMP"

# Rolling 7-day prune
ls -t "$BACKUP_DIR"/stack-*.tar.gz 2>/dev/null | tail -n +8 | xargs -r rm -f

# Mirror to home NAS if reachable (Tailscale)
if ping -c 1 -W 2 __HOME_NAS_IP__ >/dev/null 2>&1; then
    timeout 60 rsync -a --delete "$BACKUP_DIR"/ __HOME_NAS_USER__@__HOME_NAS_IP__:/volume1/NetBackup/pi-backups/graysonpi-final/ 2>&1 | logger -t local-backup
    logger -t local-backup "mirrored $(ls -1 $BACKUP_DIR | wc -l) backups to NAS"
else
    logger -t local-backup "home NAS offline; local-only backup kept"
fi

logger -t local-backup "backup complete: $BACKUP_DIR/stack-$STAMP.tar.gz ($(du -sh $BACKUP_DIR | cut -f1))"
