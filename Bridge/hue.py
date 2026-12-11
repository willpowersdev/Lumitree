"""A minimal Philips Hue bridge emulation, so an Amazon Echo on the same network finds the tree by itself.

The Echo sends an SSDP search, reads /description.xml, then uses the Hue API v1 under /api/<user>/lights.
The tree appears as one colour light. Response shapes follow Home Assistant's emulated_hue component.
Echo devices only talk to Hue bridges on port 80.
"""

import asyncio
import colorsys
import logging
import socket
import struct
import uuid

from aiohttp import web

LIGHT_NAME = "Lumitree"
LIGHT_ID = "1"
USERNAME = "lumitree"
SSDP_GROUP, SSDP_PORT = "239.255.255.250", 1900

log = logging.getLogger("lumitree.hue")

_mac = "%012x" % uuid.getnode()
SERIAL = f"001788fffe{_mac[6:]}"
BRIDGE_UUID = f"2f402f80-da50-11e1-9b23-{_mac}"
UNIQUE_ID = "00:" + ":".join(_mac[i:i + 2] for i in range(0, 12, 2)) + ":01-0b"

UNAUTHORIZED = [{"error": {"address": "/", "description": "unauthorized user", "type": "1"}}]


def host_ip():
    """The address this machine uses on the local network."""
    probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        probe.connect((SSDP_GROUP, SSDP_PORT))
        return probe.getsockname()[0]
    finally:
        probe.close()


# ---------------------------------------------------------------- discovery

class Responder(asyncio.DatagramProtocol):
    def __init__(self, port):
        self.port = port
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, addr):
        text = data.decode("utf-8", errors="ignore")
        if "M-SEARCH" not in text:
            return
        if "upnp:rootdevice" in text:
            target, usn = "upnp:rootdevice", f"uuid:{BRIDGE_UUID}::upnp:rootdevice"
        else:
            target, usn = "urn:schemas-upnp-org:device:basic:1", f"uuid:{BRIDGE_UUID}"
        try:
            location = f"http://{host_ip()}:{self.port}/description.xml"
        except OSError:
            return
        reply = "\r\n".join([
            "HTTP/1.1 200 OK", "CACHE-CONTROL: max-age=60", "EXT:", f"LOCATION: {location}",
            "SERVER: FreeRTOS/6.0.5, UPnP/1.0, IpBridge/1.16.0", f"hue-bridgeid: {SERIAL.upper()}",
            f"ST: {target}", f"USN: {usn}", "", ""])
        self.transport.sendto(reply.encode(), addr)


async def run_discovery(port):
    """Answers SSDP searches; waits for the network if it is not up yet."""
    while True:
        try:
            address = host_ip()
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, "SO_REUSEPORT"):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(address))
            sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                            struct.pack("4s4s", socket.inet_aton(SSDP_GROUP), socket.inet_aton(address)))
            sock.bind(("", SSDP_PORT))
            sock.setblocking(False)
            await asyncio.get_running_loop().create_datagram_endpoint(lambda: Responder(port), sock=sock)
            log.info("answering Hue discovery as %s on %s:%d", SERIAL, address, port)
            return
        except OSError as error:
            log.warning("discovery not ready: %s", error)
            await asyncio.sleep(10)


# ---------------------------------------------------------------- hue api

class TreeLight:
    """Maps the Hue light model onto bridge looks. Hue ranges: bri 1-254, hue 0-65535, sat 0-254."""

    def __init__(self, hub):
        self.hub = hub
        self.on = None  # what was last asked for, until the strands report back
        self.bri, self.hue, self.sat = 254, 0, 0

    def is_on(self):
        states = [s.state for s in self.hub.strands.values() if s.connected and s.state]
        if self.on is not None:
            return self.on
        return any(state["on"] for state in states)

    def reachable(self):
        return any(s.connected for s in self.hub.strands.values())

    def json(self):
        return {
            "state": {"on": self.is_on(), "reachable": self.reachable(), "mode": "homeautomation",
                      "bri": self.bri, "hue": self.hue, "sat": self.sat, "ct": 153, "effect": "none",
                      "colormode": "hs"},
            "name": LIGHT_NAME, "uniqueid": UNIQUE_ID, "manufacturername": "Home Assistant",
            "swversion": "123", "type": "Extended color light", "modelid": "HASS231",
        }

    def change(self, body):
        """Applies a Hue state change and returns the keys that were accepted."""
        done = {}
        recolour = False
        if "xy" in body:
            x, y = float(body["xy"][0]), float(body["xy"][1])
            self.hue, self.sat = xy_to_hue_sat(x, y)
            done["xy"], recolour = body["xy"], True
        if "ct" in body:  # mired: 153 is cool white, 500 is warm
            warmth = min(max((int(body["ct"]) - 153) / 347, 0), 1)
            self.hue, self.sat = round(30 / 360 * 65535), round(warmth * 0.7 * 254)
            done["ct"], recolour = int(body["ct"]), True
        if "hue" in body:
            self.hue = min(max(int(body["hue"]), 0), 65535)
            done["hue"], recolour = self.hue, True
        if "sat" in body:
            self.sat = min(max(int(body["sat"]), 0), 254)
            done["sat"], recolour = self.sat, True
        if "bri" in body:
            self.bri = min(max(int(body["bri"]), 1), 254)
            done["bri"] = self.bri
        on = body.get("on")
        if on is not None and not isinstance(on, bool):
            raise ValueError("on must be true or false")
        if on is None:
            on = True if done else self.is_on()

        percent = max(1, round(self.bri / 254 * 100))
        last = self.hub.look or {}
        if not on:
            self.hub.apply({"type": "off"})
        elif recolour or ("bri" in done and last.get("type") not in ("scene", "palette")):
            self.hub.apply({"type": "solid", "color": [round(self.hue / 65535 * 360) % 360,
                                                       round(self.sat / 254 * 100), percent]})
        elif "bri" in done:  # keep the running scene or palette, at the new brightness
            self.hub.apply({**last, "brightness": percent})
        else:
            self.hub.apply({"type": "on"})
        self.on = on
        asyncio.get_running_loop().call_later(4, self.forget)
        return {"on": on, **done}

    def forget(self):
        self.on = None


def xy_to_hue_sat(x, y):
    """CIE xy (as Hue sends it) to Hue-scaled hue and saturation, at full brightness."""
    if y <= 0:
        return 0, 0
    X, Z = x / y, (1 - x - y) / y
    r = X * 1.656492 - 0.354851 - Z * 0.255038
    g = -X * 0.707196 + 1.655397 + Z * 0.036152
    b = X * 0.051713 - 0.121364 + Z * 1.011530
    top = max(r, g, b, 1e-6)
    r, g, b = (min(max(c / top, 0), 1) for c in (r, g, b))
    h, s, _ = colorsys.rgb_to_hsv(r, g, b)
    return round(h * 65535), round(s * 254)


def setup(app, hub, port):
    light = TreeLight(hub)

    def config():
        return {"name": "Lumitree", "mac": ":".join(_mac[i:i + 2] for i in range(0, 12, 2)),
                "bridgeid": SERIAL.upper(), "swversion": "01003542", "apiversion": "1.17.0",
                "whitelist": {USERNAME: {"name": "Lumitree"}}, "ipaddress": f"{host_ip()}:{port}",
                "linkbutton": True}

    async def description(_request):
        base = f"http://{host_ip()}:{port}/"
        return web.Response(content_type="text/xml", text=f"""<?xml version="1.0" encoding="UTF-8" ?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
<specVersion>
<major>1</major>
<minor>0</minor>
</specVersion>
<URLBase>{base}</URLBase>
<device>
<deviceType>urn:schemas-upnp-org:device:Basic:1</deviceType>
<friendlyName>Lumitree ({host_ip()})</friendlyName>
<manufacturer>Royal Philips Electronics</manufacturer>
<manufacturerURL>http://www.philips.com</manufacturerURL>
<modelDescription>Philips hue Personal Wireless Lighting</modelDescription>
<modelName>Philips hue bridge 2015</modelName>
<modelNumber>BSB002</modelNumber>
<modelURL>http://www.meethue.com</modelURL>
<serialNumber>{SERIAL}</serialNumber>
<UDN>uuid:{BRIDGE_UUID}</UDN>
</device>
</root>
""")

    async def register(request):
        try:
            data = await request.json()
        except ValueError:
            return web.json_response({"message": "Invalid JSON"}, status=400)
        if "devicetype" not in data:
            return web.json_response({"message": "devicetype not specified"}, status=400)
        log.info("registered %s from %s", data["devicetype"], request.remote)
        return web.json_response([{"success": {"username": USERNAME}}])

    async def unauthorized(_request):
        return web.json_response(UNAUTHORIZED)

    async def full_state(_request):
        return web.json_response({"lights": {LIGHT_ID: light.json()}, "config": config()})

    async def get_config(_request):
        return web.json_response(config())

    async def lights(_request):
        return web.json_response({LIGHT_ID: light.json()})

    async def one_light(request):
        if request.match_info["light"] != LIGHT_ID:
            return web.json_response({"message": "Entity not found"}, status=404)
        return web.json_response(light.json())

    async def groups(_request):
        return web.json_response({})

    async def change(request):
        if request.match_info["light"] != LIGHT_ID:
            return web.json_response({"message": "Entity not found"}, status=404)
        try:
            done = light.change(await request.json())
        except (ValueError, KeyError, TypeError, IndexError):
            return web.json_response({"message": "Bad request"}, status=400)
        log.info("%s set %s", request.remote, done)
        return web.json_response([{"success": {f"/lights/{LIGHT_ID}/state/{key}": value}}
                                  for key, value in done.items()])

    app.add_routes([
        web.get("/description.xml", description),
        web.get("/api", unauthorized), web.get("/api/", unauthorized),
        web.post("/api", register), web.post("/api/", register),
        web.get("/api/config", get_config),
        web.get("/api/{username}", full_state),
        web.get("/api/{username}/config", get_config),
        web.get("/api/{username}/lights", lights),
        web.get("/api/{username}/lights/{light}", one_light),
        web.put("/api/{username}/lights/{light}/state", change),
        web.get("/api/{username}/groups", groups),
    ])
