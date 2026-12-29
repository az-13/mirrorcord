#!/usr/bin/env python3
"""Mirrorcord touch helper.

Keeps ONE connection open to the iPhone's CoreDevice input services (the ones Xcode uses, shipped in Apple's
iOS developer disk image) and relays touches, hardware buttons and typing from Mirrorcord.

Transport: the no-root userspace USB tunnel from pymobiledevice3. Nothing here pairs, unlocks or bypasses
anything: the phone must already trust this Mac and have Developer Mode on.

Protocol (JSON lines on 127.0.0.1, one client = Mirrorcord):
  -> {"id": 7, "op": "down"|"move"|"up", "x": 0.5, "y": 0.5}   x/y: 0..1 on the picture as shown (any rotation)
  -> {"id": 8, "op": "path", "points": [[x, y, seconds], ...]} a whole swipe with its timing
  -> {"id": 9, "op": "button", "name": "home"|"lock"|"volumeUp"|"volumeDown"}
  -> {"op": "doubleHome"} / {"op": "type", "text": "hi"} / {"op": "key", "name": "backspace"}
     "type" may carry "exact": true: the text goes through the iPhone's clipboard and arrives as it is, whatever
     keyboard layout the iPhone uses (accents, emoji)
  -> {"op": "typekey", "usage": 4, "shift": false}             one physical key; the iPhone applies its own layout
  -> {"op": "copy", "text": "..."} / {"op": "display"} / {"op": "ping"}
  <- {"id": 7, "ok": true, "ms": 1.3} or {"id": 7, "ok": false, "error": "..."}
Prints "READY <port>" on stdout once connected; exits when stdin closes (Mirrorcord quit).
"""
import argparse
import asyncio
import contextlib
import json
import logging
import os
import subprocess
import sys
import time

from pymobiledevice3.remote.core_device.device_info import DeviceInfoService
from pymobiledevice3.remote.core_device.hid_service import (
    ASCII_TO_HID,
    DIGITIZER_EVENT_END,
    DIGITIZER_EVENT_POSITION,
    DIGITIZER_EVENT_START,
    HID_BUTTON_STATE_DOWN,
    HID_BUTTON_STATE_UP,
    KEY_BACKSPACE,
    KEY_DOWN,
    KEY_ENTER,
    KEY_ESC,
    KEY_LEFT,
    KEY_LEFT_GUI,
    KEY_LEFT_SHIFT,
    KEY_RIGHT,
    KEY_TAB,
    KEY_UP,
    KEY_V,
    IndigoHIDService,
    touch_session,
)
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.remote.core_device.pasteboard_service import GENERAL_PASTEBOARD, PasteboardService, text_item
from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel
from pymobiledevice3.services.amfi import AmfiService

log = logging.getLogger("mirrorcord-helper")

# (usage page, usage code, hold seconds) -- Consumer page, as Xcode sends them.
BUTTONS = {
    "home": (0x0C, 0x40, 0.05),
    "lock": (0x0C, 0x30, 0.05),
    "volumeUp": (0x0C, 0xE9, 0.05),
    "volumeDown": (0x0C, 0xEA, 0.05),
}
KEYS = {
    "backspace": KEY_BACKSPACE, "enter": KEY_ENTER, "tab": KEY_TAB, "escape": KEY_ESC,
    "left": KEY_LEFT, "right": KEY_RIGHT, "up": KEY_UP, "down": KEY_DOWN,
}
TOUCH_OPS = {"down": DIGITIZER_EVENT_START, "move": DIGITIZER_EVENT_POSITION, "up": DIGITIZER_EVENT_END}


def to_panel(u: float, v: float, orientation: str) -> tuple[float, float]:
    """Map a point on the picture as shown (u right, v down) to the panel's native portrait coordinates.

    The video rotates with the interface; the touch panel does not. ``orientation`` is how far
    the picture is turned from the panel (rot0 / rot90 / rot180 / rot270).
    """
    u = min(max(u, 0.0), 1.0)
    v = min(max(v, 0.0), 1.0)
    if orientation == "rot90":
        return v, 1.0 - u
    if orientation == "rot180":
        return 1.0 - u, 1.0 - v
    if orientation == "rot270":
        return 1.0 - v, u
    return u, v


class DeveloperModeOff(Exception):
    pass


class TooOld(Exception):
    """This iPhone's iOS has no way in for touch control."""


def control_problem(version, device_class):
    """Why touch control can't run on this device, as the app words it; None when it can, or when the device didn't
    say which version it has. Returns (sentence, hopeless): iOS 17.0 to 17.3 lack the tunnel service this uses, but a
    device paired over the network by hand can still answer."""
    try:
        parts = tuple(int(n) for n in str(version).split(".")[:2])
    except ValueError:
        return None
    parts += (0,) * (2 - len(parts))
    if parts >= (17, 4):
        return None
    device, system = ("iPad", "iPadOS") if device_class == "iPad" else ("iPhone", "iOS")
    return f"touch control needs {system} 17.4 or later, and this {device} has {system} {version}", parts < (17, 0)


class Helper:
    def __init__(self, udid, pmd_cli):
        self.udid = udid
        self.pmd_cli = pmd_cli
        self.tunnel = None
        self.rsd = None
        self.hid = None
        self.orientation = "rot0"
        self.display_asked = self.display_answered = 0
        self.touch_orientation = "rot0"
        self.keyboard = None
        self.keyboard_id = None
        self.keyboard_stack = None
        self.shift_held = False  # Shift is down on the iPhone, between the capitals of a run
        self.too_old = None

    async def check_device(self):
        """Touch control needs iOS 17.4 and Developer Mode. On an older iOS, stop with a TOOOLD error. If Developer Mode
        is off, unhide its switch in the iPhone's Settings (iOS hides it until a developer tool asks) and stop with a
        DEVMODE error. The app explains both to the user."""
        try:
            lockdown = await create_using_usbmux(serial=self.udid)
        except Exception as e:  # not reachable or not trusted yet: let the tunnel report it
            log.info("developer mode check skipped (%s)", e)
            return
        try:
            # Read as it came: product_version says "1.0" when the device didn't answer.
            problem = control_problem(lockdown.all_values.get("ProductVersion"), lockdown.all_values.get("DeviceClass"))
            if problem:
                self.too_old, hopeless = problem
                if hopeless:
                    raise TooOld(self.too_old)
            try:
                on = await lockdown.get_developer_mode_status()
            except Exception as e:  # older iOS without the value: carry on
                log.info("developer mode status unknown (%s)", e)
                return
            if on:
                return
            if self.too_old:  # turning it on wouldn't help
                raise TooOld(self.too_old)
            try:
                await AmfiService(lockdown).reveal_developer_mode_option_in_ui()
                log.info("developer mode is off; revealed its switch in Settings")
            except Exception as e:
                log.info("could not reveal the developer mode switch (%s)", e)
            raise DeveloperModeOff("Developer Mode is off on the iPhone")
        finally:
            with contextlib.suppress(Exception):
                await lockdown.close()

    async def connect(self):
        t0 = time.monotonic()
        await self.check_device()
        self.tunnel = UserspaceRsdTunnel(serial=self.udid)
        try:
            self.rsd = await self.tunnel.aopen()
        except Exception as e:
            if self.too_old:
                raise TooOld(self.too_old) from e
            raise
        log.info("tunnel up in %.2fs", time.monotonic() - t0)
        try:
            await self._open_hid()
        except Exception as e:  # The developer disk image is missing (e.g. after an iOS update): mount it once.
            log.info("input service unavailable (%s); mounting Apple's developer disk image", e)
            self._mount()
            await self._open_hid()
        await self.refresh_display()
        log.info("input service ready in %.2fs, orientation %s", time.monotonic() - t0, self.orientation)

    async def _open_hid(self):
        self.hid = IndigoHIDService(self.rsd)
        await self.hid.connect()

    def _mount(self):
        out = subprocess.run([self.pmd_cli, "mounter", "auto-mount"], capture_output=True, text=True, timeout=300)
        if out.returncode != 0:
            raise RuntimeError("could not mount the developer disk image: " + (out.stderr or out.stdout)[-300:])

    async def refresh_display(self):
        self.display_asked += 1
        asked = self.display_asked
        with contextlib.suppress(Exception):
            async with DeviceInfoService(self.rsd) as info:
                displays = (await info.get_display_info()).get("displays", [])
            main = next((d for d in displays if d.get("displayId") == 1), displays[0] if displays else {})
            # An iPad's touch panel is itself turned from the screen (nativeOrientation), so the two add up.
            turns = sum(int((main.get(k) or "rot0")[3:]) for k in ("currentOrientation", "nativeOrientation"))
            if asked > self.display_answered:  # not an older question's answer that comes late
                self.display_answered = asked
                self.orientation = f"rot{turns % 360}"
        return self.orientation

    async def ensure_keyboard(self):
        if self.keyboard is not None:
            return
        stack = contextlib.AsyncExitStack()
        service = await stack.enter_async_context(touch_session(self.rsd))
        self.keyboard_id = await service.create_keyboard_service(product="Mirrorcord keyboard", manufacturer="Mirrorcord")
        self.keyboard, self.keyboard_stack = service, stack

    async def press_key(self, usages):
        await self.keyboard.send_keyboard(self.keyboard_id, usages)
        await asyncio.sleep(0.03)
        await self.keyboard.send_keyboard(self.keyboard_id, ())
        await asyncio.sleep(0.015)

    async def paste(self, text):
        """Put text on the iPhone's clipboard and press Command-V, for characters it has no key for."""
        async with PasteboardService(self.rsd) as pb:
            await pb.set([text_item(text)], GENERAL_PASTEBOARD)
        await asyncio.sleep(0.05)  # let the iPhone take it before Command-V reads the clipboard
        await self.keyboard.send_keyboard(self.keyboard_id, (KEY_LEFT_GUI,))
        await asyncio.sleep(0.03)
        await self.press_key((KEY_LEFT_GUI, KEY_V))

    async def press_shifted(self, usage):
        """A key with Shift, which stays down for the next one: tapped again for every capital of a run, iOS takes it
        for Caps Lock. It goes down in a report of its own first, or iOS types the plain character."""
        if not self.shift_held:
            await self.keyboard.send_keyboard(self.keyboard_id, (KEY_LEFT_SHIFT,))
            await asyncio.sleep(0.03)
            self.shift_held = True
        await self.keyboard.send_keyboard(self.keyboard_id, (KEY_LEFT_SHIFT, usage))
        await asyncio.sleep(0.03)
        await self.keyboard.send_keyboard(self.keyboard_id, (KEY_LEFT_SHIFT,))
        await asyncio.sleep(0.015)

    async def release_shift(self):
        if self.shift_held:
            self.shift_held = False
            await self.keyboard.send_keyboard(self.keyboard_id, ())

    async def button(self, name, hold=None):
        page, code, default_hold = BUTTONS[name]
        await self.hid.send_button(page, code, HID_BUTTON_STATE_DOWN)
        await asyncio.sleep(default_hold if hold is None else hold)
        await self.hid.send_button(page, code, HID_BUTTON_STATE_UP)

    async def touch(self, op, u, v):
        if op == "down":  # the finger keeps the orientation it started with: a turn mustn't make it jump
            self.touch_orientation = self.orientation
        x, y = to_panel(u, v, self.touch_orientation)
        await self.hid.send_digitizer(x, y, TOUCH_OPS[op])

    async def handle(self, msg):
        op = msg.get("op")
        if op != "typekey" or not msg.get("shift"):
            await self.release_shift()
        if op in TOUCH_OPS:
            await self.touch(op, float(msg["x"]), float(msg["y"]))
        elif op == "path":
            points = msg["points"]
            start = time.monotonic()
            for i, (u, v, t) in enumerate(points):
                delay = start + float(t) - time.monotonic()
                if delay > 0:
                    await asyncio.sleep(delay)
                await self.touch("down" if i == 0 else "move", u, v)
            u, v, _ = points[-1]
            await self.touch("up", u, v)
        elif op == "button":
            await self.button(msg["name"], msg.get("hold"))
        elif op == "doubleHome":  # App Switcher on iPhones with a Home button
            await self.button("home", 0.03)
            await asyncio.sleep(0.06)
            await self.button("home", 0.03)
        elif op == "type":
            await self.ensure_keyboard()
            if msg.get("exact"):
                await self.paste(msg["text"])
                return {}
            skipped = ""
            for ch in msg["text"]:
                mapping = ASCII_TO_HID.get(ch)
                if mapping is None:
                    skipped += ch
                    continue
                usage, shift = mapping
                if shift:
                    await self.press_shifted(usage)
                else:
                    await self.release_shift()
                    await self.press_key((usage,))
            await self.release_shift()
            if skipped:
                return {"skipped": skipped}
        elif op == "typekey":
            await self.ensure_keyboard()
            usage = int(msg["usage"])
            if usage and msg.get("shift"):
                await self.press_shifted(usage)
            elif usage:
                await self.press_key((usage,))
        elif op == "key":
            await self.ensure_keyboard()
            await self.press_key((KEYS[msg["name"]],))
        elif op == "copy":
            async with PasteboardService(self.rsd) as pb:
                await pb.set([text_item(msg["text"])], GENERAL_PASTEBOARD)
        elif op == "ping":
            pass
        else:
            raise ValueError(f"unknown op {op!r}")
        return {}

    async def serve(self, reader, writer):
        """One client. Consecutive finger moves are coalesced so a fast drag never builds a backlog."""
        queue: asyncio.Queue = asyncio.Queue()

        async def read_lines():
            while line := await reader.readline():
                with contextlib.suppress(json.JSONDecodeError):
                    queue.put_nowait(json.loads(line))
            queue.put_nowait(None)

        async def answer(msg, work):
            t0 = time.monotonic()
            try:
                extra = await work or {}
                reply = {"id": msg.get("id"), "ok": True, "ms": round((time.monotonic() - t0) * 1000, 2), **extra}
            except Exception as e:  # report and keep serving
                log.warning("op %s failed: %s", msg.get("op"), e)
                reply = {"id": msg.get("id"), "ok": False, "error": str(e) or type(e).__name__}
            if msg.get("id") is not None:
                writer.write((json.dumps(reply) + "\n").encode())

        async def display():
            return {"orientation": await asyncio.wait_for(self.refresh_display(), 10)}

        asking = set()
        reading = asyncio.create_task(read_lines())
        try:
            while True:
                try:
                    msg = await asyncio.wait_for(queue.get(), 0.5 if self.shift_held else None)
                except asyncio.TimeoutError:  # no other capital follows
                    with contextlib.suppress(Exception):
                        await self.release_shift()
                    continue
                if msg is None:
                    break
                if msg.get("op") == "move" and not queue.empty():
                    nxt = queue._queue[0]  # peek: drop this move if another move is already waiting
                    if nxt and nxt.get("op") == "move":
                        continue
                if msg.get("op") == "display":  # asked every few seconds: touches and keys don't wait for the answer
                    task = asyncio.create_task(answer(msg, display()))
                    asking.add(task)
                    task.add_done_callback(asking.discard)
                    continue
                await answer(msg, self.handle(msg))
                await writer.drain()
        finally:
            reading.cancel()
            for task in asking:
                task.cancel()
            with contextlib.suppress(Exception):
                await self.release_shift()
            writer.close()


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--udid", default=None)
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, stream=sys.stderr, format="helper: %(message)s")
    logging.getLogger("pymobiledevice3").setLevel(logging.WARNING)

    pmd_cli = os.path.join(os.path.dirname(sys.executable), "pymobiledevice3")
    helper = Helper(args.udid, pmd_cli)
    try:
        await helper.connect()
    except DeveloperModeOff as e:
        print(f"ERROR DEVMODE {e}", flush=True)
        raise SystemExit(1)
    except TooOld as e:
        print(f"ERROR TOOOLD {e}", flush=True)
        raise SystemExit(1)
    except Exception as e:
        print(f"ERROR {type(e).__name__}: {e}", flush=True)
        raise SystemExit(1)

    server = await asyncio.start_server(helper.serve, "127.0.0.1", args.port, limit=64 * 1024 * 1024)  # a long paste is one line
    port = server.sockets[0].getsockname()[1]
    print(f"READY {port}", flush=True)

    # Exit when Mirrorcord goes away (it holds our stdin open).
    await asyncio.get_running_loop().run_in_executor(None, sys.stdin.read)
    log.info("stdin closed, exiting")
    server.close()
    with contextlib.suppress(Exception):
        await helper.release_shift()  # or the iPhone is left with Shift down
    with contextlib.suppress(Exception):
        if helper.keyboard_stack:
            await helper.keyboard_stack.aclose()
        await helper.tunnel.aclose()


if __name__ == "__main__":
    asyncio.run(main())
