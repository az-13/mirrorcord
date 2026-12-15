"""Mirrorcord Wi-Fi test: stream the iPhone's screen (iOS 27 CoreDevice DisplayService, RTP over UDP) through the
no-root userspace tunnel, forced over the cable or over Wi-Fi, and serve it on http://127.0.0.1:<port>/ for
wviewer to decode. Also times harmless control round trips over the same tunnel.

Usage: python -I wifi_stream.py usb|wifi [port]

Environment:
  WIFI_TEST_DIR   folder for state and traces (udid, phone_ip, trace files); default: the current folder.
                  Keep it outside the repo: it holds the phone's identifiers.
  WT_APP=1        for start-wifi-test.command: plain messages, no control timing, and quit (for the launcher to
                  reconnect) when nothing has arrived from the phone for 20 s. WT_LOG=<file> copies messages there.
  WT_TRACE=<file> log every video RTP packet ("arrival s,RTP ts,marker,seq,bytes,pt,ssrc") and every RTCP
                  sender report ("SR,arrival s,ntp s,RTP ts,ssrc") for trace_report.py.
  WT_RCTL=1       also send Xcode-style receiver feedback (AVConference RCTL packets).
  WT_CODEC=h264   offer only the codec bank that makes the phone send H.264, and serve that stream (depacketized
                  here) on http://127.0.0.1:<port+1>/ for `WV_CODEC=h264 wviewer`. WT_CODEC=hevc: only the HEVC bank.

Never pairs (autopair=False) and changes no settings. This script sends no touches or button presses itself; the
server it starts accepts them on 127.0.0.1 only, from the viewer window. Written for pymobiledevice3 11.45.
"""
import asyncio
import logging
import os
import re
import statistics
import sys
import time
from pathlib import Path

from pymobiledevice3 import bonjour, usbmux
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


APP = bool(os.environ.get("WT_APP"))
LOG = open(os.environ["WT_LOG"], "a", buffering=1) if os.environ.get("WT_LOG") else None


def say(*a) -> None:
    print(*a, flush=True)
    if LOG:
        LOG.write(time.strftime("%H:%M:%S ") + " ".join(map(str, a)) + "\n")


# --- Wi-Fi: find the phone on the local network and reach it with the pair record this Mac already has ---------

async def phone_udid() -> str:
    """The paired phone's UDID: saved in WIFI_TEST_DIR, or read once over the cable."""
    saved = STATE / "udid"
    if saved.exists():
        return saved.read_text().strip()
    for device in await usbmux.list_devices():
        if device.is_usb:
            saved.write_text(device.serial)
            return device.serial
    raise RuntimeError("Plug the iPhone in with the cable once, so this test can learn which phone is yours.")


async def connect_over_wifi(udid: str, record: dict):
    """Lockdown over Wi-Fi to the paired phone. Tries the last address that worked, then every iPhone this Mac hears
    on the local network (Bonjour _apple-mobdev2, advertised when "Show this iPhone when on Wi-Fi" is on).

    iOS uses a private Wi-Fi address on each network, so the Wi-Fi MAC in the pair record can't pick the phone out
    of the Bonjour list. Instead, each candidate is offered this Mac's pair record: only the paired phone accepts it.
    A phone that isn't ours turns it down without showing anything, since autopair is off."""
    saved = STATE / "phone_ip"
    tried = []

    async def attempt(ip: str):
        tried.append(ip)
        try:
            lockdown = await asyncio.wait_for(
                create_using_tcp(ip, identifier=udid, pair_record=record, autopair=False), 6)
        except Exception:
            return None
        if lockdown.udid != udid:
            await lockdown.close()
            return None
        saved.write_text(ip)
        return lockdown

    if saved.exists() and (lockdown := await attempt(saved.read_text().strip())):
        return lockdown
    try:
        found = await bonjour.browse_mobdev2(timeout=3)
    except Exception as e:
        found = []
        say(f"couldn't look for iPhones on this network: {e}")
    candidates = [a.full_ip for instance in found for a in sorted(instance.addresses, key=lambda a: ":" in a.ip)]
    for ip in dict.fromkeys(candidates):  # IPv4 first, each address once
        if ip not in tried and (lockdown := await attempt(ip)):
            return lockdown
    raise RuntimeError(f"Couldn't find the iPhone on this network (heard {len(found)} iPhone(s), tried "
                       f"{len(tried)} address(es)). Is it on the same Wi-Fi as this Mac, and unlocked once?")


heartbeats: list = []


async def wifi_provider(serial, autopair, remotepairing_fallback=True):
    udid = await phone_udid()
    record = await get_usbmux_pairing_record(udid)
    t0 = time.perf_counter()
    lockdown = await connect_over_wifi(udid, record)
    say(f"found the iPhone on Wi-Fi in {time.perf_counter() - t0:.2f} s (iOS {lockdown.product_version})")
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
        self._probed = 0

    def __getattr__(self, name):
        return getattr(self._inner, name)

    async def recv(self, bufsize: int = 65535) -> bytes:
        data = await self._inner.recv(bufsize)
        t = time.time()
        global LAST_RX
        LAST_RX = t
        if H264 is not None and len(data) >= 12 and (data[1] & 0x7F) == 123:
            H264.packet(data)
        if len(data) >= 12:
            pt = data[1] & 0x7F
            if pt == 72 and len(data) >= 20:  # RTCP sender report (PT 200 shows as 72 after the marker bit)
                ntp = int.from_bytes(data[8:12], "big") - 2208988800 + int.from_bytes(data[12:16], "big") / 2**32
                self._log.write(f"SR,{t:.6f},{ntp:.6f},{int.from_bytes(data[16:20], 'big')},"
                                f"{int.from_bytes(data[4:8], 'big')}\n")
            elif not 64 <= pt <= 95:
                hl = 12 + (data[0] & 0x0F) * 4
                if data[0] & 0x10 and len(data) >= hl + 4:  # header extension
                    hl += 4 + int.from_bytes(data[hl + 2:hl + 4], "big") * 4
                if len(data) > hl + 2 and len(data) > 16 and self._probed < 300:
                    self._probed += 1
                    self._log.write(f"NAL,{pt},{data[hl]},{data[hl + 1]}\n")
                self._log.write(f"{t:.6f},{int.from_bytes(data[4:8], 'big')},{(data[1] >> 7) & 1},"
                                f"{int.from_bytes(data[2:4], 'big')},{len(data)},{pt},{int.from_bytes(data[8:12], 'big')}\n")
        return data


class H264Relay:
    """RTP (RFC 6184: single NAL, STAP-A, FU-A) -> access units of 4-byte-length-prefixed NAL units, served with the
    same framing as the library's /stream.bin ([u32 length][type: 0 key, 1 delta][AU]). A viewer that connects late
    first gets everything since the last keyframe."""

    def __init__(self) -> None:
        self.fu = bytearray()
        self.nals: list = []
        self.last_seq = None
        self.corrupt = False
        self.gop: list = []
        self.clients: set = set()
        self.footers: dict = {}
        self.types: dict = {}
        self.dropped = 0
        self.first: list = []
        self.odd: list = []

    def packet(self, data: bytes) -> None:
        hl = 12 + (data[0] & 0x0F) * 4
        if data[0] & 0x10:
            hl += 4 + int.from_bytes(data[hl + 2:hl + 4], "big") * 4
        payload, marker, seq = data[hl:], data[1] >> 7, int.from_bytes(data[2:4], "big")
        if self.last_seq is not None and seq != (self.last_seq + 1) & 0xFFFF:
            self.corrupt, self.fu = True, bytearray()
        self.last_seq = seq
        if payload:
            kind = payload[0] & 0x1F
            if 1 <= kind <= 23:
                self.nals.append(bytes(payload))
            elif kind == 24:  # STAP-A
                i = 1
                while i + 2 <= len(payload):
                    n = int.from_bytes(payload[i:i + 2], "big")
                    self.nals.append(bytes(payload[i + 2:i + 2 + n]))
                    i += 2 + n
            elif kind not in (24, 28) and len(self.odd) < 5:
                self.odd.append(bytes(payload[:24]).hex())
            if kind == 28 and len(payload) > 2:  # FU-A
                header = payload[1]
                if header & 0x80:
                    self.fu = bytearray([(payload[0] & 0xE0) | (header & 0x1F)]) + payload[2:]
                elif self.fu:
                    self.fu += payload[2:]
                if header & 0x40 and self.fu:
                    self.nals.append(bytes(self.fu))
                    self.fu = bytearray()
        if marker:
            nals, self.nals = self.nals, []
            for nal in nals:
                self.types[nal[0] & 0x1F] = self.types.get(nal[0] & 0x1F, 0) + 1
            if len(self.first) < 3:
                self.first.append([(nal[0] & 0x1F, len(nal)) for nal in nals])
            if self.corrupt or not nals:
                self.dropped += self.corrupt
                self.corrupt = False
                return
            for nal in nals:  # remember slice endings, to spot a constant footer like the HEVC one
                if nal[0] & 0x1F in (1, 5) and len(nal) > 40:
                    self.footers[nal[-14:]] = self.footers.get(nal[-14:], 0) + 1
            nals = [x for nal in nals for x in self.unwrap_parameter_sets(nal)]
            key = any(nal[0] & 0x1F == 5 for nal in nals)
            au = b"".join(len(n).to_bytes(4, "big") + n for n in nals)
            msg = (len(au) + 1).to_bytes(4, "big") + (b"\x00" if key else b"\x01") + au
            if key:
                self.gop = []
            if key or self.gop:
                self.gop = (self.gop + [msg])[-900:]
            for writer in list(self.clients):
                if writer.is_closing():  # that viewer has gone (or reconnected): stop writing to it
                    self.clients.discard(writer)
                    continue
                try:
                    writer.write(msg)
                except Exception:
                    self.clients.discard(writer)

    @staticmethod
    def unwrap_parameter_sets(nal: bytes) -> list:
        """The phone sends no SPS/PPS NAL units. Each keyframe starts with a NAL of type 18 (reserved in H.264) that
        holds a QuickTime 'avc1' sample description; its 'avcC' record carries the SPS and PPS. Turn it into those."""
        if nal[0] & 0x1F != 18 or b"avcC" not in nal:
            return [nal]
        c = nal[nal.index(b"avcC") + 4:]
        out, i = [], 5
        for _ in range(2):  # SPS list, then PPS list
            if i >= len(c):
                break
            count = c[i] & (0x1F if not out else 0xFF)
            i += 1
            for _ in range(count):
                n = int.from_bytes(c[i:i + 2], "big")
                out.append(bytes(c[i + 2:i + 2 + n]))
                i += 2 + n
        return out or [nal]

    async def serve(self, port: int) -> None:
        async def client(reader, writer):
            await reader.read(4096)
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n")
            for msg in self.gop:
                writer.write(msg)
            self.clients.add(writer)

        await asyncio.start_server(client, "127.0.0.1", port)
        if not APP:
            say(f"H.264 relay on http://127.0.0.1:{port}/")

    def report(self) -> None:
        say(f"H.264 NAL types seen: {dict(sorted(self.types.items()))}; access units dropped after a gap: {self.dropped};"
            f" first access units (type, bytes): {self.first}; other payloads: {self.odd}")
        if self.footers:
            tail, n = max(self.footers.items(), key=lambda kv: kv[1])
            say(f"H.264 slices ending in the same 14 bytes: {n} of {sum(self.footers.values())} ({tail.hex()})")


H264 = None
LAST_RX = 0.0


async def quit_when_silent(limit: float = 20.0) -> None:
    """WT_APP: the phone sends something many times a second while the stream is up, even with a still screen (a
    side stream of about 100 small packets a second, and RTCP). If nothing has come for `limit` seconds, the link is
    gone: quit, and the launcher connects again."""
    while True:
        await asyncio.sleep(2)
        if LAST_RX and time.time() - LAST_RX > limit:
            say(f"nothing from the iPhone for {limit:.0f} s: reconnecting")
            os._exit(3)


def install_trace(path: str) -> None:
    log = open(path, "w", buffering=1)
    real = ss.open_media_receiver

    def traced(svc, rcvbuf_sizes, bind_port=0):
        transport, ip = real(svc, rcvbuf_sizes, bind_port)
        return TracedTransport(transport, log), ip

    ss.open_media_receiver = traced


def install_codec_choice(only: str) -> None:
    """WT_CODEC=h264|hevc: offer a single codec bank instead of the library's two, so the phone has nothing else to
    pick. Prints the codec part of every answer.

    pymobiledevice3 11.45 labels its banks the wrong way round. Measured on iOS 27.0 (payload bytes checked):
    the bank it calls HEVC (payload type 123, codec field 1) makes the phone send H.264, and the bank it calls AVC
    (payload type 100, codec field 14) makes it send HEVC. Offered both, the phone picks 100 = HEVC."""
    if only in ("h264", "hevc"):
        def build(session_id, *, allow_rtcp_fb=False, tiles_per_frame=1, ltrp_enabled=False, fec_enabled=True,
                  rtx_enabled=False, hevc_payload_type=123, avc_payload_type=100,
                  hevc_features=offer._DEFAULT_HEVC_FEATURES, avc_features=offer._DEFAULT_AVC_FEATURES,
                  decoder_name=offer.DEFAULT_DECODER_NAME, timestamp=offer._CAPTURED_VIDEO_TIMESTAMP,
                  bitrate_tiers=offer._DEFAULT_VIDEO_BITRATE_TIERS):
            # Same VideoSettings as media_stream_offer.build_media_blob_video, minus the other bank.
            bank = (offer._codec_bank(hevc_payload_type, hevc_features, 1, res_pair_count=4) if only == "h264"
                    else offer._codec_bank(avc_payload_type, avc_features, 14, res_pair_count=2))
            settings = (offer._tag(1, 0) + offer._varint_padded(session_id, 5)
                        + offer._f_varint(2, 1 if allow_rtcp_fb else 0)
                        + offer._f_bytes(3, bank)
                        + (offer._f_varint(6, tiles_per_frame) if tiles_per_frame != 1 else b"")
                        + offer._f_varint(7, 1 if ltrp_enabled else 0)
                        + offer._f_varint(8, 63)
                        + (offer._f_varint(10, 1) if fec_enabled else b"")
                        + (offer._f_varint(11, 1) if rtx_enabled else b"")
                        + offer._f_varint(12, 1))
            return offer._build_top_level(settings_field=5, settings_body=settings, decoder_name=decoder_name,
                                          timestamp=timestamp, bitrate_tiers=bitrate_tiers)

        offer.build_media_blob_video = build
        if not APP:
            say(f"offering only the codec bank that gives {'H.264' if only == 'h264' else 'HEVC'}")

    real_start = ds.DisplayService.start_video_stream

    async def start(self, *a, **kw):
        answer = await real_start(self, *a, **kw)
        cfg = answer.get("connection", {}).get("streamConfig", {}) if isinstance(answer, dict) else {}
        keys = {k: v for k, v in cfg.items() if re.search(r"(?i)payload|codec|width|height|framerate", k)}
        if not APP:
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
    if os.environ.get("WT_TRACE") or os.environ.get("WT_CODEC") == "h264":  # the H.264 relay rides on the trace hook
        install_trace(os.environ.get("WT_TRACE") or os.devnull)
    install_codec_choice(os.environ.get("WT_CODEC", ""))
    global H264
    if os.environ.get("WT_CODEC") == "h264":
        H264 = H264Relay()
        await H264.serve(port + 1)

    t0 = time.perf_counter()
    tunnel = ut.UserspaceRsdTunnel(autopair=False)
    rsd = await tunnel.aopen()
    try:
        say(f"tunnel up over {via} in {time.perf_counter() - t0:.2f} s")
        if APP:
            asyncio.get_running_loop().create_task(quit_when_silent())
        else:
            await control_probe(rsd)
        # WT_RCTL=1: send the receiver feedback Xcode's own mirror sends (AVConference RCTL), a library option.
        server = ScreenStreamServer(rsd, http_port=port, audio_default_on=False,
                                    rctl_enabled=bool(os.environ.get("WT_RCTL")))

        async def warm_touch() -> None:
            # The server opens the phone's touch and button services only when the first input arrives, which takes
            # a moment: that first gesture then reaches the phone squashed or not at all (seen: a lost first swipe).
            # Open them as soon as the stream is flowing instead (starting a stream closes them again). This sends
            # nothing to the phone.
            for _ in range(100):
                if LAST_RX:
                    break
                await asyncio.sleep(0.1)
            await asyncio.sleep(1.0)
            t = time.perf_counter()
            try:
                await server._ensure_hid()
                say(f"touch ready in {(time.perf_counter() - t) * 1000:.0f} ms" if not APP else "touch ready")
            except Exception as e:
                say(f"couldn't open the touch service yet ({e}); it opens on the first touch instead")

        asyncio.get_running_loop().create_task(warm_touch())
        say("connected: the picture should appear in the phone window" if APP else f"serving on http://127.0.0.1:{port}/")
        await server.serve()
    finally:
        if H264 is not None and not APP:
            H264.report()
        await tunnel.aclose()


if __name__ == "__main__":
    logging.basicConfig(level=logging.WARNING, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
    except Exception as e:
        if not APP:
            raise
        say(f"stopped: {e}")
        sys.exit(2)
