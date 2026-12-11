#!/usr/bin/env python3
"""Lumitree bridge: holds the Bluetooth light strands and exposes them over HTTP.

Runs on a Raspberry Pi near the tree. The strands accept one Bluetooth central at a time, so while this
service is running the Mac and iOS apps cannot connect to them directly.

HTTP API (JSON, default port 8080):

    GET  /api/state             strands and the last look applied
    GET  /api/scenes            names of the built-in controller scenes
    POST /api/look              apply a look, e.g.
                                  {"type": "off"} | {"type": "on"}
                                  {"type": "solid", "color": "#00ffff"}
                                  {"type": "solid", "color": {"h": 180, "s": 100, "v": 100}}
                                  {"type": "palette", "colors": ["#ff0000", "#00ff00"], "brightness": 100}
                                  {"type": "scene", "scene": "Midnight City", "colors": [...], "speed": 80}
                                Add "strands": ["IOTBT0F7", ...] to address some strands only.
    GET  /api/socket            WebSocket used by the Mac and iOS apps (raw commands in, state out)
    GET  /                      a small control page

It also emulates a Philips Hue bridge on port 80 (see hue.py), so an Amazon Echo on the same network
discovers the tree as a colour light named "Lumitree".

The wire protocol mirrors Sources/ElectricitreeKit/Protocol.swift; scenes.json is exported from Scenes.swift.
"""

import asyncio
import colorsys
import json
import logging
import os
import pathlib
import signal

from aiohttp import web
from bleak import BleakClient, BleakScanner

import hue

WRITE_UUID = "0000ff01-0000-1000-8000-00805f9b34fb"
NOTIFY_UUID = "0000ff02-0000-1000-8000-00805f9b34fb"
NAME_PREFIX = "IOTBT"
EXPECTED_STRANDS = int(os.environ.get("LUMITREE_STRANDS", "4"))
PORT = int(os.environ.get("LUMITREE_PORT", "8080"))
HUE_PORT = int(os.environ.get("LUMITREE_HUE_PORT", "80"))  # Echo devices only use port 80
FRAME_GAP = 0.04  # seconds between writes; the link carries about 28 commands a second

HERE = pathlib.Path(__file__).parent
log = logging.getLogger("lumitree")


# ---------------------------------------------------------------- protocol

def hsv(h, s=100, v=100):
    return (int(h) % 360, min(max(int(s), 0), 100), min(max(int(v), 0), 100))


def tuple5(color):
    """The 5-byte wire form: H/2, S | (H&1)<<7, V, CT, W."""
    h, s, v = color
    return [h // 2, s | ((h & 1) << 7), v, 0, 0]


def from_tuple(b):
    return hsv(b[0] * 2 + (b[1] >> 7), b[1] & 0x7F, b[2])


def parse_color(value):
    """Accepts "#rrggbb", {"h","s","v"} or [h, s, v]."""
    if isinstance(value, str):
        text = value.lstrip("#")
        if len(text) != 6:
            raise ValueError(f"bad colour {value!r}")
        r, g, b = (int(text[i:i + 2], 16) / 255 for i in (0, 2, 4))
        h, s, v = colorsys.rgb_to_hsv(r, g, b)
        return hsv(round(h * 360), round(s * 100), round(v * 100))
    if isinstance(value, dict):
        return hsv(value["h"], value.get("s", 100), value.get("v", 100))
    if isinstance(value, (list, tuple)) and len(value) == 3:
        return hsv(*value)
    raise ValueError(f"bad colour {value!r}")


def color_json(color):
    h, s, v = color
    r, g, b = colorsys.hsv_to_rgb(h / 360, s / 100, v / 100)
    return {"h": h, "s": s, "v": v, "hex": "#%02x%02x%02x" % (round(r * 255), round(g * 255), round(b * 255))}


def clamp(value, low, high):
    return min(max(int(value), low), high)


STATE_QUERY = [0xEA, 0x81, 0x8A, 0x8B, 0x59]


def cmd_power(on):
    return [0xE0, 0x01, 0x00, 0x23 if on else 0x24] + [0] * 10


def cmd_solid(color):
    return [0xE0, 0x01, 0x00, 0xC1] + tuple5(color) + [0x00, 0x00, 0x14, 0x00, 0x00]


def cmd_palette(colors, brightness=100):
    return [0xEC, 0x07, 0x00, clamp(brightness, 1, 100), len(colors)] + [b for c in colors for b in tuple5(c)]


class Scene:
    """A built-in controller animation, parsed from an E1 21 payload captured from the vendor app."""

    def __init__(self, name, payload_hex):
        b = bytes.fromhex(payload_hex)
        self.name = name
        self.effect, self.direction, self.option1, self.option2, self.speed = b[4], b[5], b[6], b[7], b[8]
        self.background = list(b[10:15])
        self.colors = [from_tuple(b[16 + i * 5:21 + i * 5]) for i in range(b[15])]

    def command(self, colors=None, speed=None, brightness=100):
        chosen = colors or self.colors
        return ([0xE1, 0x21, 0x00, clamp(brightness, 1, 100), self.effect, self.direction, self.option1,
                 self.option2, clamp(speed or self.speed, 1, 100), 0x00] + self.background + [len(chosen)]
                + [b for c in chosen for b in tuple5(c)])


SCENES = [Scene(s["name"], s["payload"]) for s in json.loads((HERE / "scenes.json").read_text())]


def find_scene(key):
    if isinstance(key, int) and 0 <= key < len(SCENES):
        return SCENES[key]
    for scene in SCENES:
        if scene.name.lower() == str(key).lower():
            return scene
    raise ValueError(f"unknown scene {key!r}")


class Framer:
    """Transport framing (version 0): ctrl seq 80 00 lenHi lenLo (len+1) cmdId payload, no checksum."""

    COMMAND_ID = 0x0A

    def __init__(self):
        self.sequence = 0

    def frames(self, payload, max_write=244):
        self.sequence = 1 if self.sequence == 255 else self.sequence + 1
        limit = min(max_write, 255)
        n = len(payload)
        length = [n >> 8, n & 0xFF]
        if n + 8 <= limit:
            return [bytes([0x00, self.sequence, 0x80, 0x00] + length + [(n + 1) & 0xFF, self.COMMAND_ID] + payload)]
        out = [bytes([0x40, self.sequence, 0x00, 0x00] + length + [limit - 7, self.COMMAND_ID] + payload[:limit - 8])]
        offset, index = limit - 8, 1
        while offset < n:
            end = min(offset + limit - 5, n)
            marker = index | (0x8000 if end == n else 0)
            out.append(bytes([0x40, self.sequence, marker >> 8, marker & 0xFF, end - offset] + payload[offset:end]))
            offset, index = end, index + 1
        return out


def parse_state(notification):
    """Parses an FF02 notification: an 8-byte header, then JSON {"code":0,"payload":"<hex EA 81 ...>"}."""
    try:
        b = bytes.fromhex(json.loads(bytes(notification[8:]))["payload"])
    except (ValueError, KeyError, TypeError):
        return None
    if len(b) < 14 or b[0] != 0xEA or b[1] != 0x81 or b[6] not in (0x23, 0x24):
        return None
    mode, sub = b[7], b[8]
    kind = {(0x24, 0x14): "solid", (0x24, 0x01): "palette"}.get((mode, sub))
    if kind is None:
        kind = "scene" if mode == 0x25 else "music" if mode == 0x62 else "other"
    state = {"on": b[6] == 0x23, "mode": kind, "speed": b[9], "color": color_json(from_tuple(b[11:14])),
             "raw": b[6:].hex()}
    if kind == "scene":
        state["effect"] = sub
    return state


def look_payload(look):
    """Turns a look request into (command payload, whether it lights the strand)."""
    kind = look.get("type")
    if kind == "off":
        return cmd_power(False), False
    if kind == "on":
        return cmd_power(True), True
    if kind == "solid":
        return cmd_solid(parse_color(look["color"])), True
    if kind == "palette":
        colors = [parse_color(c) for c in look["colors"]]
        if not 1 <= len(colors) <= 25:
            raise ValueError("a palette needs 1 to 25 colours")
        return cmd_palette(colors, look.get("brightness", 100)), True
    if kind == "scene":
        colors = [parse_color(c) for c in look.get("colors") or []]
        scene = find_scene(look["scene"])
        return scene.command(colors, look.get("speed"), look.get("brightness", 100)), True
    raise ValueError(f"unknown look type {kind!r}")


# ---------------------------------------------------------------- bluetooth

class Strand:
    def __init__(self, hub, name, address):
        self.hub, self.name, self.address = hub, name, address
        self.connected = False
        self.state = None
        self.writes = 0
        self.error = None
        self.framer = Framer()
        self.pending = None  # latest-wins list of payloads waiting to be written
        self.wake = asyncio.Event()

    def submit(self, payloads):
        self.pending = payloads
        self.wake.set()

    def enqueue(self, payload):
        """Queues one raw payload behind those still waiting; if the link falls behind, the oldest are dropped."""
        self.pending = ((self.pending or []) + [payload])[-4:]
        self.wake.set()

    def json(self):
        return {"name": self.name, "address": self.address, "connected": self.connected, "state": self.state,
                "writes": self.writes, "error": self.error}

    def on_notify(self, _sender, data):
        state = parse_state(data)
        if state:
            self.state = state

    async def run(self):
        while True:
            try:
                await self.session()
            except asyncio.CancelledError:
                raise
            except Exception as error:  # a dropped link is routine: note it and reconnect
                self.error = f"{type(error).__name__}: {error}"
                log.warning("%s: %s", self.name, self.error)
            self.connected = False
            await asyncio.sleep(3)

    async def session(self):
        lost = asyncio.Event()
        async with self.hub.radio:  # BlueZ handles one scan or connection attempt at a time
            device = await BleakScanner.find_device_by_address(self.address, timeout=10)
            if device is None:
                raise RuntimeError("not advertising (another device may be connected to it)")
            client = BleakClient(device, disconnected_callback=lambda _: lost.set())
            await client.connect(timeout=20)
        try:
            backend = getattr(client, "_backend", None)
            if hasattr(backend, "_acquire_mtu"):
                try:
                    await backend._acquire_mtu()
                except Exception:
                    pass
            max_write = max(20, min(client.mtu_size - 3, 244))
            await client.start_notify(NOTIFY_UUID, self.on_notify)
            self.connected, self.error = True, None
            log.info("%s: connected, write size %d", self.name, max_write)
            await self.write(client, STATE_QUERY, max_write)
            unread = False  # commands were written since the state was last read back
            while not lost.is_set():
                waiters = [asyncio.ensure_future(self.wake.wait()), asyncio.ensure_future(lost.wait())]
                await asyncio.wait(waiters, timeout=0.4 if unread else None, return_when=asyncio.FIRST_COMPLETED)
                for waiter in waiters:
                    waiter.cancel()
                if lost.is_set():
                    break
                self.wake.clear()
                payloads, self.pending = self.pending, None
                if payloads:
                    for payload in payloads:
                        await self.write(client, payload, max_write)
                    unread = True
                elif unread:  # the stream has paused, so ask the controller what it is now showing
                    await self.write(client, STATE_QUERY, max_write)
                    unread = False
        finally:
            self.connected = False
            try:
                await client.disconnect()
            except Exception:
                pass

    async def write(self, client, payload, max_write):
        for frame in self.framer.frames(list(payload), max_write):
            await client.write_gatt_char(WRITE_UUID, frame, response=False)
            self.writes += 1
            await asyncio.sleep(FRAME_GAP)


class Hub:
    def __init__(self):
        self.strands = {}
        self.radio = asyncio.Lock()
        self.look = None
        self.tasks = []

    async def release_stale(self):
        """Drops links left open by an earlier run. BlueZ keeps a connection up after its client exits,
        and a connected strand stops advertising, so it would never be found again."""
        try:
            listing = await asyncio.create_subprocess_exec(
                "bluetoothctl", "devices", "Connected", stdout=asyncio.subprocess.PIPE)
            out, _ = await asyncio.wait_for(listing.communicate(), 10)
            for line in out.decode().splitlines():
                parts = line.split()
                if len(parts) >= 3 and parts[0] == "Device" and parts[2].startswith(NAME_PREFIX):
                    log.info("releasing stale link to %s", parts[2])
                    drop = await asyncio.create_subprocess_exec(
                        "bluetoothctl", "disconnect", parts[1], stdout=asyncio.subprocess.DEVNULL)
                    await asyncio.wait_for(drop.wait(), 10)
        except (OSError, asyncio.TimeoutError) as error:
            log.warning("could not check for stale links: %s", error)

    async def discover(self):
        """Looks for strands until the expected number is known; each gets its own connection task."""
        await self.release_stale()
        while True:
            if len(self.strands) < EXPECTED_STRANDS:
                try:
                    async with self.radio:
                        devices = await BleakScanner.discover(timeout=8)
                    for device in devices:
                        name = device.name or ""
                        if name.startswith(NAME_PREFIX) and name not in self.strands:
                            strand = self.strands[name] = Strand(self, name, device.address)
                            self.tasks.append(asyncio.create_task(strand.run()))
                            log.info("found %s at %s", name, device.address)
                except Exception as error:
                    log.warning("scan failed: %s", error)
            await asyncio.sleep(20)

    def apply(self, look):
        body, lights = look_payload(look)
        names = look.get("strands")
        targets = [s for s in self.strands.values() if not names or s.name in names]
        for strand in targets:
            dark = lights and look["type"] != "on" and not (strand.state or {}).get("on", False)
            # A dark strand ignores the first colour command, so wake it and repeat.
            strand.submit([body, cmd_power(True), body] if dark else [body])
        self.look = look
        return [s.name for s in targets if s.connected]

    def json(self):
        return {"strands": [s.json() for s in sorted(self.strands.values(), key=lambda s: s.name)],
                "look": self.look, "expected": EXPECTED_STRANDS}


# ---------------------------------------------------------------- http

async def get_state(request):
    return web.json_response(request.app["hub"].json())


async def get_scenes(_request):
    return web.json_response([{"index": i, "name": s.name, "speed": s.speed,
                               "colors": [color_json(c) for c in s.colors]} for i, s in enumerate(SCENES)])


async def post_look(request):
    try:
        look = await request.json()
        sent = request.app["hub"].apply(look)
    except (ValueError, KeyError, TypeError) as error:
        return web.json_response({"error": str(error)}, status=400)
    return web.json_response({"sent": sent, "state": request.app["hub"].json()})


async def socket(request):
    """A WebSocket for the apps: they send raw command payloads and receive strand state as it changes.

    From the app:  {"strand": "IOTBT0F7", "payload": "<hex command payload>"}
    To the app:    {"strands": [{"name": ..., "connected": true, "raw": "<hex state from the power byte>"}]}
    """
    hub = request.app["hub"]
    ws = web.WebSocketResponse(heartbeat=20)
    await ws.prepare(request)

    async def push():
        last = None
        while not ws.closed:
            snapshot = json.dumps({"strands": [
                {"name": s.name, "connected": s.connected, "raw": (s.state or {}).get("raw")}
                for s in sorted(hub.strands.values(), key=lambda s: s.name)]})
            if snapshot != last:
                await ws.send_str(snapshot)
                last = snapshot
            await asyncio.sleep(0.25)

    pusher = asyncio.create_task(push())
    try:
        async for message in ws:
            if message.type != web.WSMsgType.TEXT:
                continue
            try:
                data = json.loads(message.data)
                strand, payload = hub.strands.get(data["strand"]), bytes.fromhex(data["payload"])
            except (ValueError, KeyError, TypeError):
                continue
            if strand and 0 < len(payload) <= 512:
                strand.enqueue(list(payload))
                hub.look = None  # the app is driving the strands directly now
    finally:
        pusher.cancel()
    return ws


async def get_index(_request):
    return web.FileResponse(HERE / "index.html")


async def serve():
    hub = Hub()
    app = web.Application()
    app["hub"] = hub
    # These fixed paths are registered before the Hue emulation's /api/{username} patterns so they win.
    app.add_routes([web.get("/", get_index), web.get("/api/state", get_state), web.get("/api/scenes", get_scenes),
                    web.post("/api/look", post_look), web.get("/api/socket", socket)])
    hue.setup(app, hub, HUE_PORT)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, port=PORT).start()
    try:
        await web.TCPSite(runner, port=HUE_PORT).start()
        asyncio.create_task(hue.run_discovery(HUE_PORT))
    except OSError as error:
        log.warning("Alexa discovery is off: cannot listen on port %d (%s)", HUE_PORT, error)
    stop = asyncio.Event()
    for name in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(name, stop.set)
    discovery = asyncio.create_task(hub.discover())
    await stop.wait()
    # Cancelling a strand's task runs its disconnect, which frees the strand for the next start.
    for task in [discovery, *hub.tasks]:
        task.cancel()
    await asyncio.gather(discovery, *hub.tasks, return_exceptions=True)
    await runner.cleanup()


def main():
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    asyncio.run(serve())


if __name__ == "__main__":
    main()
