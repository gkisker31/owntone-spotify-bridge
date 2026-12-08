#!/usr/bin/env python3
"""Spotify metadata forwarder — single atomic write per track_changed."""
import base64, json, os, sys, time, urllib.request

CRED_FILE = "/etc/spotify-webapi.env"
META_FIFO = "/srv/combined/combined.fifo.metadata"
TOKEN_CACHE = "/var/run/spotify-webapi-token.json"

def log(m): print(f"[spotify-metadata] {m}", file=sys.stderr, flush=True)

def load_creds():
    env = {}
    with open(CRED_FILE) as f:
        for line in f:
            if "=" in line and not line.strip().startswith("#"):
                k, v = line.strip().split("=", 1)
                env[k] = v
    return env["SPOTIFY_CLIENT_ID"], env["SPOTIFY_CLIENT_SECRET"]

def get_token(client_id, secret):
    try:
        with open(TOKEN_CACHE) as f:
            c = json.load(f)
        if c["expires_at"] > time.time() + 60:
            return c["token"]
    except Exception:
        pass
    auth = base64.b64encode(f"{client_id}:{secret}".encode()).decode()
    req = urllib.request.Request(
        "https://accounts.spotify.com/api/token",
        data=b"grant_type=client_credentials",
        headers={"Authorization": f"Basic {auth}",
                 "Content-Type": "application/x-www-form-urlencoded"})
    with urllib.request.urlopen(req, timeout=10) as r:
        data = json.loads(r.read())
    with open(TOKEN_CACHE, "w") as f:
        json.dump({"token": data["access_token"],
                   "expires_at": time.time() + data["expires_in"] - 60}, f)
    return data["access_token"]

def fetch_track(token, tid):
    req = urllib.request.Request(
        f"https://api.spotify.com/v1/tracks/{tid}",
        headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.loads(r.read())

def shairport_item(t, c, payload):
    th, ch = t.encode().hex(), c.encode().hex()
    out = f"<item><type>{th}</type><code>{ch}</code><length>{len(payload)}</length>"
    if payload:
        out += "\n<data encoding=\"base64\">\n" + base64.b64encode(payload).decode() + "</data>"
    out += "</item>\n"
    return out.encode()

def assemble(track):
    """All metadata items in one buffer for an atomic pipe write."""
    buf = bytearray()
    buf += shairport_item("ssnc", "mdst", b"")
    pid_bytes = track["id"].encode()[:8].ljust(8, b"\x00")
    pid = int.from_bytes(pid_bytes, "big")
    buf += shairport_item("ssnc", "mper", pid.to_bytes(8, "big"))
    buf += shairport_item("core", "minm", track["name"].encode("utf-8"))
    artist = ", ".join(a["name"] for a in track["artists"])
    buf += shairport_item("core", "asar", artist.encode("utf-8"))
    buf += shairport_item("core", "asal", track["album"]["name"].encode("utf-8"))
    # Album art — only if the entire assembled buffer stays under PIPE_BUF (4096)
    if track["album"].get("images"):
        art_url = track["album"]["images"][-1]["url"]
        try:
            with urllib.request.urlopen(art_url, timeout=10) as r:
                art = r.read()
            # rough base64 overhead + XML wrapper = ~200 bytes
            if len(buf) + len(art) * 4 // 3 + 200 < 3800:
                buf += shairport_item("ssnc", "PICT", art)
                log(f"PICT added ({len(art)} bytes)")
            else:
                log(f"PICT skipped: buf+{len(art)}B would exceed PIPE_BUF")
        except Exception as e:
            log(f"art fetch failed: {e}")
    buf += shairport_item("ssnc", "mden", b"")
    return bytes(buf)

def main():
    if len(sys.argv) != 2 or sys.argv[1] in ("", "NULL", "null"):
        return 0
    tid = sys.argv[1]
    cid, secret = load_creds()
    tok = get_token(cid, secret)
    track = fetch_track(tok, tid)
    log(f'track: "{track["name"]}" by {track["artists"][0]["name"]}')
    buf = assemble(track)
    try:
        fd = os.open(META_FIFO, os.O_WRONLY | os.O_NONBLOCK)
    except OSError as e:
        log(f"metadata fifo not open: {e}")
        return 1
    try:
        n = os.write(fd, buf)
        log(f"wrote {n}/{len(buf)} bytes in 1 atomic call")
    finally:
        os.close(fd)
    return 0

if __name__ == "__main__":
    try: sys.exit(main())
    except Exception as e:
        log(f"ERROR: {e}"); sys.exit(2)
