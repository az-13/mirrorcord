"""Mirrorcord Wi-Fi test: stream the iPhone's screen (iOS 27 CoreDevice DisplayService, RTP over UDP) through the
no-root userspace tunnel, forced over the cable or over Wi-Fi, and serve it on http://127.0.0.1:<port>/ for
wviewer to decode. Also times harmless control round trips over the same tunnel.

Usage: python -I wifi_stream.py usb|wifi [port]

Environment:
  WIFI_TEST_DIR   folder for state and traces (udid, phone_ip, trace files); default: the current folder.
                  Keep it outside the repo: it holds the phone's identifiers.
  WT_TRACE=<file> log every video RTP packet ("arrival s,RTP ts,marker,seq,bytes,pt,ssrc") and every RTCP
                  sender report ("SR,arrival s,ntp s,RTP ts,ssrc") for trace_report.py.
  WT_RCTL=1       also send Xcode-style receiver feedback (AVConference RCTL packets).
  WT_CODEC=avc    offer only the H.264 (AVC) codec bank instead of HEVC + AVC, and report what the phone picks.

Read-only towards the phone apart from what the stream itself needs: never pairs (autopair=False), changes no
settings, sends no touches, presses no buttons. Written for pymobiledevice3 11.45.
"""
import asyncio
import ipaddress
import logging
import os
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

from pymobiledevice3.lockdown import create_using_tcp, create_using_usbmux
from pymobiledevice3.pair_records import get_usbmux_pairing_record
from pymobiledevice3.remote import tunnel_service
from pymobiledevice3.remote import userspace_tunnel as ut
from pymobiledevice3.remote.core_device import display_service as ds
from pymobiledevice3.remote.core_device import media_stream_offer as offer
from pymobiledevice3.remote.core_device import screen_stream as ss
from pymobiledevice3.remote.core_device.device_info import DeviceInfoService
from pymobiledevice3.remote.core_device.screen_stream import ScreenStreamServer
from pymobiledevice3.services.heartbeat import HeartbeatService

STATE = Path(os.environ.get("WIFI_TEST_DIR", "."))


def say(*a) -> None:
    print(*a, flush=True)


# --- Wi-Fi: reach the phone at its Wi-Fi address with the pair record this Mac already has --------------------

def phone_wifi_ip() -> str:
    """The phone's IPv4 on this Mac's Wi-Fi (en0) subnet, from WIFI_TEST_DIR/phone_ip (find it with
    find_phone.sh). While the cable is in, macOS lists the phone only as USB, so it can't be looked up there."""
    ifconfig = subprocess.run(["ifconfig", "en0"], capture_output=True, text=True).stdout
    m = re.search(r"inet (\S+) netmask (0x[0-9a-f]+)", ifconfig)
    if not m:
        raise RuntimeError("this Mac isn't on Wi-Fi (en0 has no IPv4 address)")
    wifi = ipaddress.IPv4Network(f"{m.group(1)}/{bin(int(m.group(2), 16)).count('1')}", strict=False)
    ip = (STATE / "phone_ip").read_text().strip()
    if ipaddress.IPv4Address(ip) not in wifi:
        raise RuntimeError("phone_ip is not on this Mac's Wi-Fi network")
    return ip


heartbeats: list = []


async def wifi_provider(serial, autopair, remotepairing_fallback=True):
    udid = (STATE / "udid").read_text().strip()
    record = await get_usbmux_pairing_record(udid)
    t0 = time.perf_counter()
    lockdown = await create_using_tcp(phone_wifi_ip(), identifier=udid, pair_record=record, autopair=False)
    say(f"lockdown over Wi-Fi in {time.perf_counter() - t0:.2f} s, iOS {lockdown.product_version}")
    # Over Wi-Fi the phone asks heartbeatd to watch this host: without a live heartbeat session (the phone sends
    # "Marco", the host answers "Polo") it closes the CoreDeviceProxy connection right after the TLS handshake.
    # Over USB no heartbeat is needed.
    heartbeats.append(asyncio.get_running_loop().create_task(HeartbeatService(lockdown).start()))
    await asyncio.sleep(0.3)
    try:
        return await tunnel_service.CoreDeviceTunnelProxy.create(lockdown), lockdown
    except BaseException:
        await lockdown.close()
        raise


async def usb_provider(serial, autopair, remotepairing_fallback=True):
    t0 = time.perf_counter()
    lockdown = await create_using_usbmux(connection_type="USB", autopair=False)
    (STATE / "udid").write_text(lockdown.udid)
    say(f"lockdown over USB in {time.perf_counter() - t0:.2f} s, iOS {lockdown.product_version}")
    try:
        return await tunnel_service.CoreDeviceTunnelProxy.create(lockdown), lockdown
    except BaseException:
        await lockdown.close()
        raise


# --- Packet trace: wrap the UDP receiver the stream server opens -----------------------------------------------

class TracedTransport:
    def __init__(self, inner, log) -> None:
        self._inner, self._log = inner, log

    def __getattr__(self, name):
        return getattr(self._inner, name)

    async def recv(self, bufsize: int = 65535) -> bytes:
        data = await self._inner.recv(bufsize)
        t = time.time()
        if len(data) >= 12:
            pt = data[1] & 0x7F
            if pt == 72 and len(data) >= 20:  # RTCP sender report (PT 200 shows as 72 after the marker bit)
                ntp = int.from_bytes(data[8:12], "big") - 2208988800 + int.from_bytes(data[12:16], "big") / 2**32
                self._log.write(f"SR,{t:.6f},{ntp:.6f},{int.from_bytes(data[16:20], 'big')},"
                                f"{int.from_bytes(data[4:8], 'big')}\n")
            elif not 64 <= pt <= 95:
                self._log.write(f"{t:.6f},{int.from_bytes(data[4:8], 'big')},{(data[1] >> 7) & 1},"
                                f"{int.from_bytes(data[2:4], 'big')},{len(data)},{pt},{int.from_bytes(data[8:12], 'big')}\n")
        return data


def install_trace(path: str) -> None:
    log = open(path, "w", buffering=1)
    real = ss.open_media_receiver

    def traced(svc, rcvbuf_sizes, bind_port=0):
        transport, ip = real(svc, rcvbuf_sizes, bind_port)
        return TracedTransport(transport, log), ip

    ss.open_media_receiver = traced


def install_codec_report(avc_only: bool) -> None:
    """Print the codec the phone picks from each answer; with avc_only, offer only the H.264 bank."""
    if avc_only:
        real_bank = offer._codec_bank

        def bank(payload_type, features, f4, *, res_pair_count):
            if payload_type == 123:  # drop the HEVC bank by giving it a payload type nobody negotiates
                return real_bank(127, "FLS;", f4, res_pair_count=res_pair_count)
            return real_bank(payload_type, features, f4, res_pair_count=res_pair_count)

        offer._codec_bank = bank

    real_start = ds.DisplayService.start_video_stream if hasattr(ds.DisplayService, "start_video_stream") else None
    if real_start is None:
        return

    async def start(self, *a, **kw):
        answer = await real_start(self, *a, **kw)
        cfg = answer.get("connection", {}).get("streamConfig", {}) if isinstance(answer, dict) else {}
        keys = {k: v for k, v in cfg.items() if re.search(r"(?i)payload|codec|width|height|fps|framerate|bitrate", k)}
        say(f"phone's answer: {keys}")
        return answer

    ds.DisplayService.start_video_stream = start


# --- Control round trips: the same XPC-over-tunnel path touches take, with a read-only request -----------------

async def control_probe(rsd, n: int = 30) -> None:
    services = set(rsd.peer_info.get("Services", {}))
    say(f"touch service (hid.indigo) reachable: {'com.apple.coredevice.hid.indigo' in services}; "
        f"keyboard service: {'com.apple.coredevice.hid.universalhidservice' in services}")
    svc = DeviceInfoService(rsd)
    t0 = time.perf_counter()
    await svc.connect()
    say(f"control service opened in {(time.perf_counter() - t0) * 1000:.0f} ms")
    rtts = []
    try:
        for _ in range(n):
            t = time.perf_counter()
            await svc.get_display_info()
            rtts.append((time.perf_counter() - t) * 1000)
            await asyncio.sleep(0.1)
    finally:
        await svc.close()
    rtts.sort()
    say(f"CONTROL round trip over {n}: p50 {statistics.median(rtts):.0f} ms, p95 {rtts[int(0.95 * (n - 1))]:.0f} ms,"
        f" max {rtts[-1]:.0f} ms")


async def main() -> None:
    via = sys.argv[1] if len(sys.argv) > 1 else "wifi"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 8080
    ut._create_no_root_tunnel_provider = wifi_provider if via == "wifi" else usb_provider
    if os.environ.get("WT_TRACE"):
        install_trace(os.environ["WT_TRACE"])
    install_codec_report(os.environ.get("WT_CODEC") == "avc")

    t0 = time.perf_counter()
    tunnel = ut.UserspaceRsdTunnel(autopair=False)
    rsd = await tunnel.aopen()
    try:
        say(f"tunnel up over {via} in {time.perf_counter() - t0:.2f} s")
        await control_probe(rsd)
        # WT_RCTL=1: send the receiver feedback Xcode's own mirror sends (AVConference RCTL), a library option.
        server = ScreenStreamServer(rsd, http_port=port, audio_default_on=False,
                                    rctl_enabled=bool(os.environ.get("WT_RCTL")))
        say(f"serving on http://127.0.0.1:{port}/")
        await server.serve()
    finally:
        await tunnel.aclose()


if __name__ == "__main__":
    logging.basicConfig(level=logging.WARNING, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
