# owntone-spotify-bridge

A Raspberry Pi-hosted stack that exposes **Spotify Connect** as a "whole-house" AirPlay 2 endpoint, so one tap in Spotify plays synced audio across multiple HomePods + Apple TV. Includes a few hard-won fixes for problems that drove weeks of debugging:

- [owntone 29.4](https://github.com/owntone/owntone-server) handles AirPlay 2 PTP + group sync natively (perfect inter-room sync).
- `raspotify` / `librespot` provides the Spotify Connect endpoint.
- A small Python **metadata forwarder** fetches track info + tiny album art from the Spotify Web API and injects it into owntone via the shairport-sync metadata pipe — so Apple TV / HomeKit / iPhone remotes show real track metadata (title / artist / album / art) not just `combined.fifo`.
- An **owntone binary patch** (`patches/`) zeroes the metadata buffer delay so track info updates instantly on skip (instead of lagging one track behind by the AirPlay 2 output buffer).
- Handful of systemd units + helpers for safe-restart, output-watchdog, mode switching (Spotify ↔ turntable via a Shelly BLU button), warmup, and health checks with ntfy alerts.

## What's in here

```
bin/
  spotify-metadata-forwarder.py   Spotify Web API → shairport-sync metadata (single atomic write)
  librespot-event-combined.sh     librespot --onevent hook: trigger forwarder + Fives flip + EntRoom toggle
  owntone-select-all-homepods.sh  ExecStartPost: re-select 4 outputs after any owntone restart
  owntone-health-probe.sh         Health probe (every 2 min, ntfy on failure)
  owntone-warmup-scheduled.sh     Keep AirPlay RTSP sessions warm every 29 min
  owntone-source-toggle.sh        Flip between Spotify-mode and turntable-mode
  wake-recover-server              Localhost HTTP endpoint serving a silent WAV for warmup
  record-end-detector.py          Watches PipeWire for 20 min of needle-at-end-of-record silence → flips to Spotify mode
  turntable-plug-off.py           Tapo smart plug off when turntable idle (companion to record-end-detector)
  pyatv-bridge.py                 Retired fallback — bypasses owntone entirely via pyatv (kept for reference)
  pyatv-bridge-multi.py           Retired multi-target variant (kept for reference)

systemd/
  raspotify-combined.service       Main librespot "Apple Devices" endpoint
  (drop-ins)                       bind-to-owntone.conf, safe-restart.conf
  owntone-health-probe.{service,timer}
  record-end-detector.service

patches/
  owntone-29.4-zero-metadata-delay.patch  Build owntone from source, apply this, replace /usr/sbin/owntone
```

## Required dependencies on Pi

- `raspotify` (Debian package) — librespot wrapper + systemd unit
- `owntone` 29.4+ (see `patches/` for the recommended local build)
- `python3` with `aiohomekit`, `pyatv`, `srptools<2.0` (only if you want the retired pyatv fallback)
- `linuxptp` is NOT needed — owntone has its own AirPlay 2 PTP
- `libavahi-client-dev`, `libevent-dev`, `gperf`, etc. if building owntone

## Setup sketch

1. Install owntone from distro (`apt install owntone`). Hold it (`apt-mark hold owntone`) if you plan to patch.
2. Apply the delay patch (see `patches/README.md` — just apply + rebuild + drop binary in place).
3. Set up the librespot pipe: librespot writes S16LE PCM to `/srv/combined/combined.fifo`; owntone reads that pipe (declared in `owntone-combined.conf` `library.directories`).
4. Register a Spotify Web API app at <https://developer.spotify.com/dashboard>, write client_id + secret to `/etc/spotify-webapi.env` (mode 0600).
5. Drop scripts into `/usr/local/bin/`, systemd units into `/etc/systemd/system/`, `systemctl daemon-reload`, enable+start.
6. Replace `__BEDROOM_IP__`, `__BEDROOM_ID__`, `<SPOTIFY_CLIENT_ID>`, `YOUR-NTFY-TOPIC` etc. with your values. Everything is grep-able.

## Credits / references

Builds on top of [owntone](https://github.com/owntone/owntone-server), [librespot](https://github.com/librespot-org/librespot), and [pyatv](https://github.com/postlund/pyatv). The metadata format follows [shairport-sync](https://github.com/mikebrady/shairport-sync)'s pipe-metadata convention.

Written over several long sessions in Dec 2026; see git log for context.
