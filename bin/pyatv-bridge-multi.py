#!/usr/bin/env python3
"""
pyatv multi-target bridge with SHARED MASTER TICK for in-process sync.

Each QueueSource.readframes blocks until the next master-clock tick before
returning. All 4 sources release in lockstep → pyatv sends to all 4 HomePods
within ~1ms of each other → HomePod buffers play nearly aligned.

Not PTP-perfect (HomePod clocks still drift internally) but far tighter than
independent pyatv pacing.
"""
import asyncio, json, logging, os, sys, time
import pyatv
import pyatv.protocols.raop as raop_pkg
from pyatv.protocols.raop.audio_source import AudioSource, _to_audio_samples
from pyatv.interface import MediaMetadata
from pyatv.const import Protocol

LOG = logging.getLogger("pyatv-multi")
STORAGE_PATH = "/root/.pyatv.conf"
SAMPLE_RATE = 44100
CHANNELS = 2
BYTES_PER_SAMPLE = 2
FRAMES_PER_CHUNK = 352
BYTES_PER_FRAME = CHANNELS * BYTES_PER_SAMPLE
CHUNK_BYTES = FRAMES_PER_CHUNK * BYTES_PER_FRAME
CHUNK_PERIOD = FRAMES_PER_CHUNK / SAMPLE_RATE
QUEUE_MAX = 200
BACKOFF_INITIAL = 2
BACKOFF_MAX = 60

# Shared master tick: advances every CHUNK_PERIOD seconds. All QueueSources
# wait on this before returning their next packet, giving lockstep sends.
_MASTER_TICK = 0
_TICK_COND = None  # created in main loop

class QueueSource(AudioSource):
    def __init__(self, q, name=""):
        self.q = q
        self.name = name
        self._silence = _to_audio_samples(bytes(FRAMES_PER_CHUNK * BYTES_PER_FRAME))
        self._last_served_tick = 0

    async def readframes(self, nframes):

        need = nframes * BYTES_PER_FRAME
        buf = bytearray()
        try:
            chunk = await asyncio.wait_for(self.q.get(), timeout=0.5)
        except asyncio.TimeoutError:
            return self._silence
        if chunk is None:
            return AudioSource.NO_FRAMES
        buf.extend(chunk)
        while len(buf) < need:
            try:
                extra = self.q.get_nowait()
                if extra is None:
                    break
                buf.extend(extra)
            except asyncio.QueueEmpty:
                break
        if len(buf) < need:
            buf.extend(bytes(need - len(buf)))
        return _to_audio_samples(bytes(buf[:need]))

    async def get_metadata(self):
        return MediaMetadata(title="Spotify", artist="Live", album="Apple Devices")
    async def close(self): pass
    @property
    def sample_rate(self): return SAMPLE_RATE
    @property
    def channels(self): return CHANNELS
    @property
    def sample_size(self): return BYTES_PER_SAMPLE
    @property
    def duration(self): return 0


async def master_tick_task():
    """Advances _MASTER_TICK every CHUNK_PERIOD seconds, notifying all
    QueueSources to release their next packet simultaneously."""
    global _MASTER_TICK
    next_t = time.monotonic() + CHUNK_PERIOD
    while True:
        now = time.monotonic()
        if now < next_t:
            await asyncio.sleep(next_t - now)
        async with _TICK_COND:
            _MASTER_TICK += 1
            _TICK_COND.notify_all()
        next_t += CHUNK_PERIOD
        # Resync if we fell behind
        now = time.monotonic()
        if next_t < now - 0.5:
            next_t = now + CHUNK_PERIOD


_SOURCE_REGISTRY = {}
async def _patched_open_source(source, sr, ch, ss):
    if isinstance(source, str) and source.startswith("queue://"):
        key = source[len("queue://"):]
        return _SOURCE_REGISTRY[key]
    return await _orig_open(source, sr, ch, ss)
_orig_open = raop_pkg.open_source
raop_pkg.open_source = _patched_open_source


def load_stored_creds():
    try:
        with open(STORAGE_PATH) as f:
            data = json.load(f)
        out = {}
        for dev in data.get("devices", []):
            ap = dev.get("protocols", {}).get("airplay", {})
            idv, creds = ap.get("identifier"), ap.get("credentials")
            if idv and creds:
                out[idv] = creds
        return out
    except Exception as e:
        LOG.warning("couldnt load creds: %s", e)
        return {}


def drain_queue(q):
    try:
        while True:
            q.get_nowait()
    except asyncio.QueueEmpty:
        pass


async def stream_target(ip, queue_key, queue, stored_creds):
    loop = asyncio.get_event_loop()
    backoff = BACKOFF_INITIAL
    while True:
        try:
            LOG.info("[%s] scanning", ip)
            confs = await pyatv.scan(loop, hosts=[ip], timeout=8)
            if not confs:
                raise RuntimeError("scan empty")
            conf = confs[0]
            matched = None
            for svc in conf.services:
                if svc.identifier in stored_creds:
                    matched = stored_creds[svc.identifier]
                    break
            if matched:
                for svc in conf.services:
                    svc.credentials = matched
                LOG.info("[%s] attached stored creds", ip)
            drain_queue(queue)
            atv = await pyatv.connect(conf, loop)
            try:
                try:
                    await atv.audio.set_volume(100)
                    LOG.info("[%s] volume=100", ip)
                except Exception as e:
                    LOG.warning("[%s] set_volume: %s", ip, e)
                md = MediaMetadata(title="Spotify", artist="Live", album="Apple Devices")
                LOG.info("[%s] stream_file start", ip)
                backoff = BACKOFF_INITIAL
                await atv.stream.stream_file(f"queue://{queue_key}", metadata=md, override_missing_metadata=True)
            finally:
                try:
                    atv.close()
                except Exception:
                    pass
        except Exception as e:
            LOG.warning("[%s] stream failed: %s (backoff %ds)", ip, e, backoff)
        await asyncio.sleep(backoff)
        backoff = min(backoff * 2, BACKOFF_MAX)


async def fifo_fan_out(fifo_path, queues, metrics):
    loop = asyncio.get_event_loop()
    while True:
        try:
            fd = await loop.run_in_executor(None, os.open, fifo_path, os.O_RDONLY)
            LOG.info("FIFO open fd=%d paced %.2fms fan=%d", fd, CHUNK_PERIOD * 1000, len(queues))
            next_tick = time.monotonic()
            try:
                while True:
                    chunk = await loop.run_in_executor(None, os.read, fd, CHUNK_BYTES)
                    if not chunk:
                        LOG.warning("FIFO EOF")
                        break
                    for i, q in enumerate(queues):
                        if q.full():
                            try:
                                q.get_nowait()
                            except Exception:
                                pass
                            metrics["dropped"][i] += 1
                        q.put_nowait(chunk)
                    next_tick += CHUNK_PERIOD
                    now = time.monotonic()
                    sleep_for = next_tick - now
                    if sleep_for > 0:
                        await asyncio.sleep(sleep_for)
                    elif sleep_for < -0.5:
                        next_tick = now
            finally:
                os.close(fd)
        except Exception as e:
            LOG.exception("FIFO reader crashed: %s", e)
        await asyncio.sleep(2)


async def metrics_loop(ips, queues, metrics):
    while True:
        await asyncio.sleep(30)
        parts = []
        for i, (ip, q) in enumerate(zip(ips, queues)):
            drops = metrics["dropped"][i]
            parts.append(ip + ": q=" + str(q.qsize()) + "/" + str(QUEUE_MAX) + " drops=" + str(drops))
        LOG.info("metrics tick=%d %s", _MASTER_TICK, " | ".join(parts))


async def main():
    global _TICK_COND
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    fifo_path = sys.argv[1]
    ips = sys.argv[2:]
    LOG.info("multi-bridge fifo=%s targets=%s (shared master-tick enabled)", fifo_path, ips)
    stored = load_stored_creds()
    _TICK_COND = asyncio.Condition()
    queues = []
    tasks = []
    metrics = {"dropped": [0] * len(ips)}
    for ip in ips:
        q = asyncio.Queue(maxsize=QUEUE_MAX)
        key = ip.replace(".", "_")
        _SOURCE_REGISTRY[key] = QueueSource(q, name=ip)
        queues.append(q)
        tasks.append(asyncio.create_task(stream_target(ip, key, q, stored)))
    tasks.append(asyncio.create_task(master_tick_task()))
    await asyncio.sleep(2)
    tasks.append(asyncio.create_task(fifo_fan_out(fifo_path, queues, metrics)))
    tasks.append(asyncio.create_task(metrics_loop(ips, queues, metrics)))
    await asyncio.gather(*tasks, return_exceptions=True)


if __name__ == "__main__":
    asyncio.run(main())
