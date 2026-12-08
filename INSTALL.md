# Install

## 0. Prereqs
- Raspberry Pi 4 (or similar) on Debian/Raspbian
- HomePods + Apple TV + optional WiiM already set up in your Home app
- Spotify Premium account

## 1. Install packages

```bash
sudo apt update
sudo apt install -y owntone raspotify python3-pip
sudo pip3 install --break-system-packages pyatv "srptools<2.0"  # only if using pyatv fallback bridge
```

## 2. (Optional, recommended) Build + install the patched owntone 29.4 binary

Zeros the metadata-update latency so track info updates instantly on skip
instead of lagging by ~2s (the AirPlay 2 output buffer).

```bash
sudo apt install -y build-essential autoconf automake libtool gettext gawk \
  libjson-c-dev libasound2-dev libmxml-dev libgcrypt20-dev libavahi-client-dev \
  libsqlite3-dev libavcodec-dev libavformat-dev libavfilter-dev libswscale-dev \
  libavutil-dev libconfuse-dev libunistring-dev libtagc0-dev libpulse-dev \
  libwebsockets-dev libcurl4-openssl-dev libprotobuf-c-dev protobuf-c-compiler \
  libplist-dev libsodium-dev libxml2-dev libffi-dev zlib1g-dev libantlr3c-dev \
  antlr3 bison flex pkg-config gperf libevent-dev
cd /tmp && rm -rf owntone-server
git clone --depth 1 --branch 29.4 https://github.com/owntone/owntone-server
cd owntone-server
patch -p1 < /path/to/this/repo/patches/owntone-29.4-zero-metadata-delay.patch
autoreconf -i
./configure --sysconfdir=/etc --localstatedir=/var --prefix=/usr --sbindir=/usr/sbin
make -j4   # ~5 min on Pi 4
sudo systemctl stop owntone raspotify
sudo cp src/owntone /usr/sbin/owntone
sudo cp sqlext/.libs/owntone-sqlext.so /usr/lib/owntone/owntone-sqlext.so
sudo ln -sf /usr/lib/owntone/owntone-sqlext.so /usr/lib/owntone/owntone-sqlext.so.so
sudo apt-mark hold owntone   # prevent apt from overwriting the patched binary
```

## 3. Spotify Web API credentials (for track metadata forwarding)

Register an app at <https://developer.spotify.com/dashboard>:
- Redirect URI: `http://127.0.0.1:8888/callback` (required but unused)
- Enable Web API

Then write credentials:

```bash
echo "SPOTIFY_CLIENT_ID=your_client_id" | sudo tee /etc/spotify-webapi.env
echo "SPOTIFY_CLIENT_SECRET=your_client_secret" | sudo tee -a /etc/spotify-webapi.env
sudo chmod 600 /etc/spotify-webapi.env
```

## 4. Drop scripts + systemd units

```bash
sudo cp bin/* /usr/local/bin/
sudo chmod +x /usr/local/bin/*.sh /usr/local/bin/*.py /usr/local/bin/wake-recover-server
sudo cp systemd/* /etc/systemd/system/
sudo systemctl daemon-reload
```

## 5. Fill in your HomePod + Apple TV identifiers

Find each output's ID by `curl http://localhost:3692/api/outputs | jq`. Then
replace every placeholder in the scripts:

- `__BEDROOM_ID__`, `__OFFICE_ID__`, `__KITCHEN_ID__`, `__APPLE_TV_ID__`
- `__BEDROOM_IP__`, `__OFFICE_IP__`, `__KITCHEN_IP__`, `__APPLE_TV_IP__`, `__WIIM_IP__`, `__PI_IP__`
- `YOUR-NTFY-TOPIC` (or delete the ntfy calls if you don't want push notifications)

Grep across `bin/` and `systemd/` to find all references.

## 6. Create the FIFO + enable services

```bash
sudo mkdir -p /srv/combined
sudo mkfifo /srv/combined/combined.fifo /srv/combined/combined.fifo.metadata
sudo chmod 666 /srv/combined/combined.fifo*
sudo systemctl enable --now owntone raspotify-combined
sudo systemctl enable --now owntone-health-probe.timer
```

## 7. Test

In Spotify app on your phone, pick "Apple Devices" (whatever LIBRESPOT_NAME
you set) and play. All 4 speakers should play synced. Metadata should
appear on Apple TV + HomeKit Now Playing + iPhone Remote.

## Common gotchas

- **owntone-dj can't bind PTP port 319**: owntone-combined grabs it first
  (needed for AirPlay 2 group sync). DJ mode (record player path) falls
  back to NTP timing → slight drift between Bedroom + Office. Accepted
  tradeoff.
- **AirPlay 2 cold-start handshake ~5-10s**: the 29-min warmup in
  `owntone-warmup-scheduled.sh` keeps sessions warm within that window.
- **HomePod firmware updates**: may change device IDs. Grep all scripts
  for old IDs if a HomePod stops responding after a firmware bump.
- **PICT item in `spotify-metadata-forwarder.py`**: capped to Spotify's
  64x64 thumbnail so the full shairport-sync items fit in one atomic
  PIPE_BUF (4096 byte) write — larger payloads split across pipe reads
  and break owntone's XML parser (which then stops reading entirely).
