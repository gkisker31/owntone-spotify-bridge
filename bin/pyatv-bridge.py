#!/usr/bin/env python3
"""pyatv bridge: PCM FIFO → AirPlay 2 → HomePod/Apple TV.
Loads AirPlay credentials from /root/.pyatv.conf and manually injects them
onto the service (works around pyatv 0.18 rp_id mismatch during scan).
Sets volume=100 on connect.
"""
import asyncio, json, logging, os, sys
import pyatv
import pyatv.protocols.raop as raop_pkg
from pyatv.protocols.raop.audio_source import AudioSource, _to_audio_samples
from pyatv.interface import MediaMetadata
from pyatv.const import Protocol

LOG = logging.getLogger("pyatv-bridge")
STORAGE_PATH = "/root/.pyatv.conf"


class RawPCMSource(AudioSource):
    def __init__(self, path, sr=44100, ch=2, ss=2):
        self.path, self._sr, self._ch, self._ss = path, sr, ch, ss
        self._fd = -1

    async def _open(self):
        if self._fd < 0:
            self._fd = await asyncio.get_event_loop().run_in_executor(
                None, os.open, self.path, os.O_RDONLY)
            LOG.info("opened FIFO %s (fd=%d)", self.path, self._fd)

    async def readframes(self, nframes):
        if self._fd < 0: await self._open()
        need = nframes * self._ch * self._ss
        buf = bytearray()
        loop = asyncio.get_event_loop()
        while len(buf) < need:
            chunk = await loop.run_in_executor(None, os.read, self._fd, need - len(buf))
            if not chunk: return _to_audio_samples(bytes(need))
            buf.extend(chunk)
        return _to_audio_samples(bytes(buf))

    async def get_metadata(self):
        return MediaMetadata(title="Spotify", artist="Live", album="")

    async def close(self):
        if self._fd >= 0: os.close(self._fd); self._fd = -1

    @property
    def sample_rate(self): return self._sr
    @property
    def channels(self): return self._ch
    @property
    def sample_size(self): return self._ss
    @property
    def duration(self): return 0


async def _patched_open_source(source, sr, ch, ss):
    if isinstance(source, str) and not source.startswith(("http://", "https://")):
        src = RawPCMSource(source, sr, ch, ss)
        await src._open()
        return src
    return await _orig_open(source, sr, ch, ss)

_orig_open = raop_pkg.open_source
raop_pkg.open_source = _patched_open_source


def load_stored_creds(ip_hint=None):
    """Return dict mapping AirPlay identifier (MAC) → credentials string."""
    out = {}
    try:
        with open(STORAGE_PATH) as f:
            data = json.load(f)
        for dev in data.get("devices", []):
            ap = dev.get("protocols", {}).get("airplay", {})
            idv, creds = ap.get("identifier"), ap.get("credentials")
            if idv and creds:
                out[idv] = creds
    except Exception as e:
        LOG.warning("couldnt load %s: %s", STORAGE_PATH, e)
    return out


async def stream_once(ip, fifo_path):
    loop = asyncio.get_event_loop()
    LOG.info("scanning for %s", ip)
    confs = await pyatv.scan(loop, hosts=[ip], timeout=8)
    if not confs:
        raise RuntimeError(f"no AirPlay device at {ip}")
    conf = confs[0]
    LOG.info("connecting to %s (%s)", conf.name, ip)

    # Attach stored credentials to any matching service
    stored = load_stored_creds()
    for svc in conf.services:
        if svc.protocol == Protocol.AirPlay and svc.identifier in stored:
            svc.credentials = stored[svc.identifier]
            LOG.info("attached stored AirPlay creds for %s", svc.identifier)
        if svc.protocol == Protocol.RAOP and svc.identifier in stored:
            svc.credentials = stored[svc.identifier]
            LOG.info("attached stored RAOP creds for %s", svc.identifier)

    atv = await pyatv.connect(conf, loop)
    try:
        try:
            await atv.audio.set_volume(100)
            LOG.info("set volume=100")
        except Exception as e:
            LOG.warning("set_volume failed: %s", e)
        md = MediaMetadata(title="Spotify", artist="Live", album="")
        LOG.info("stream_file starting with RawPCMSource at %s", fifo_path)
        await atv.stream.stream_file(fifo_path, metadata=md, override_missing_metadata=True)
        LOG.info("stream_file returned")
    finally:
        try: atv.close()
        except Exception as e: LOG.debug("atv.close(): %s", e)


async def main():
    logging.basicConfig(level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    if len(sys.argv) != 3:
        print("usage: pyatv-bridge.py <ip> <fifo>", file=sys.stderr); sys.exit(2)
    ip, fifo = sys.argv[1], sys.argv[2]
    while True:
        try:
            await stream_once(ip, fifo)
        except Exception:
            LOG.exception("stream failed; reconnecting in 5s")
            await asyncio.sleep(5)
        else:
            LOG.info("stream ended; restarting in 2s")
            await asyncio.sleep(2)

if __name__ == "__main__":
    asyncio.run(main())
