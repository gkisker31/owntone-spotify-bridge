#!/usr/bin/env python3
"""
Toggle the Tapo P125 smart plug controlling the record player.
Called by the record-end-detector when 20 min of quiet is detected while
in turntable mode. Credentials in /etc/tapo.env:
  TAPO_IP=192.168.68.XX
  TAPO_USER=you@example.com
  TAPO_PASS=...
Usage: turntable-plug-off.py [on|off]  (default: off)
"""
import asyncio, os, sys
from tapo import ApiClient

async def main():
    action = sys.argv[1] if len(sys.argv) > 1 else "off"
    env = {}
    with open("/etc/tapo.env") as f:
        for line in f:
            if "=" in line:
                k, v = line.strip().split("=", 1); env[k] = v
    client = ApiClient(env["TAPO_USER"], env["TAPO_PASS"])
    device = await client.p125(env["TAPO_IP"])
    if action == "off":
        await device.off(); print(f"plug off ({env[chr(84)+chr(65)+chr(80)+chr(79)+chr(95)+chr(73)+chr(80)]})")
    else:
        await device.on(); print(f"plug on")

asyncio.run(main())
