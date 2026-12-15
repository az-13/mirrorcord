# Wi-Fi mirroring test (15 Dec 2026)

Can Mirrorcord show and control the iPhone over Wi-Fi, with the phone in a bag? A throwaway prototype on top of
pymobiledevice3 11.45 (Python), plus a native viewer that decodes the picture the way Mirrorcord would.

## Verdict

**It connects, but the picture isn't smooth enough. Don't build it yet.**

- The picture and the touch service both reach the Mac over Wi-Fi. This uses the pairing Mirrorcord already has
  for the cable, so no new pairing is needed. The phone must have "Show this iPhone when on Wi-Fi" on (Finder).
- Over the cable, the same video stream is smooth: about 55 fps, no hiccups, about 30 ms from capture to the Mac.
- Over Wi-Fi it stutters: about 2.4 hiccups a second. Half of the frames take 50+ ms, and 1 in 20 takes about
  250–350 ms. Worse, the phone stopped sending video for 6–8 seconds at a time, two or three times a minute, while
  its screen kept moving (Mirrorcord's cable picture showed 59 fps during the same time).
- CPU is not the problem on this 2015 Mac. Software HEVC decode takes about 5 ms a frame, and the viewer uses
  3–7 % of one core.

## Measurements

iPhone SE (2nd gen), iOS 27.0, MacBook Pro Early 2015 (macOS 13, no hardware HEVC decode), 5 GHz Wi-Fi
(ch 36/80, about −50 dBm), Mirrorcord running beside it over the cable. Each run is 40–45 s of an animated phone
screen, view only (no touches).

| | Cable (same stream) | Wi-Fi | Wi-Fi + Xcode-style feedback |
|---|---|---|---|
| Video flowing | 100 % of the time | 51 % (3 silences, up to 8.3 s) | 74 % (2 silences, up to 6 s) |
| Frame rate while flowing | 55 fps | 60 fps | 58 fps |
| Hiccups (gap > 100 ms) | 0 /s | 2.5 /s | 2.4 /s |
| Capture → Mac, median | 30 ms | 54 ms | 52 ms |
| Capture → Mac, 95th pct | 43 ms | 272 ms | 247 ms |
| Capture → Mac, worst | 85 ms | 575 ms | 474 ms |
| Video bitrate | 2.6 Mbit/s | 0.8 Mbit/s | 0.7 Mbit/s |
| Control round trip (read-only call) p50 / p95 / max | 13 / 15 / 18 ms | 30 / 265 / 725 ms | 33 / 190 / 253 ms |
| Decode per frame (software HEVC) | 6.1 ms | 5.4 ms | 4.4 ms |
| Viewer CPU (one core = 100 %) | 7 % | 3 % | 5 % |
| Python tunnel + server CPU | 24 % | 12 % | 18 % |

Capture → Mac comes from the phone's RTCP sender reports (each frame's capture time on the phone's clock), with
the clock difference taken from the fastest sender report, so it is good to a few ms. Decode and display add
about 10–20 ms on top. Mirrorcord's own cable picture shows frames 10–45 ms old.

The Python tunnel's CPU would mostly go away in Swift: Mirrorcord's native tunnel is far lighter.

## What we learned

- **Heartbeat.** Over Wi-Fi the phone closes the tunnel right after the TLS handshake unless the Mac keeps a
  `com.apple.mobile.heartbeat` session running. The phone sends "Marco" and the Mac answers "Polo". The phone's
  log shows remotepairingdeviced asking heartbeatd to watch the host, then dropping the connection. Over the cable
  no heartbeat is needed. With it, the Wi-Fi tunnel is up in 1.6–2.2 s. (The 7 Dec test script started no heartbeat
  itself; the pymobiledevice3 11.70 it used may have.)
- **The stutter comes from Wi-Fi, not the phone's encoder.** The same stream over the cable is perfectly even, and
  the phone's capture timestamps stay 17 ms apart on Wi-Fi too. On 7 Dec the stutter stayed the same with direct
  UDP, a RemotePairing tunnel, AirDrop off on the phone, and keep-awake pings. So the cause is the phone's Wi-Fi
  delivery (power save, or the Mac's or phone's AirDrop radio hopping channels). The phone's rate control then
  cuts the bitrate to about a third and sometimes stops sending video altogether.
- **No H.264.** The phone always answers with payload type 100, and the frames are HEVC, even when the offer
  carries no HEVC codec entry. That doesn't matter here, because software HEVC decode is cheap at 752×1344.
- Untested: whether turning off the Mac's AirDrop radio (`awdl0`, needs an admin password) removes the stutter. If
  it did, Wi-Fi would be worth building.

## How to run

```bash
python3 -m venv /tmp/wt-venv && /tmp/wt-venv/bin/pip install pymobiledevice3==11.45.1   # or any venv with it
export WIFI_TEST_DIR=<a folder outside the repo>    # gets udid, phone_ip and the logs
export PMD_PYTHON=/tmp/wt-venv/bin/python
swiftc -O wviewer.swift -o "$WIFI_TEST_DIR/wviewer"
./trial.sh usb1 usb 40          # writes $WIFI_TEST_DIR/udid
echo <phone's Wi-Fi IPv4> > "$WIFI_TEST_DIR/phone_ip"   # dns-sd -B _apple-mobdev2._tcp, then -L / -G
./trial.sh wifi1 wifi 40        # WT_RCTL=1 adds Xcode-style feedback, WT_CODEC=avc offers only H.264
```

While a stream runs, the phone blocks its camera and microphone (screen sharing). It never pairs anything, changes
no settings, and sends no touches.

## If we build it: the Swift port

The cheap route reuses everything Mirrorcord already has over the cable (`Mirrorcord/Native`). The tunnel's inner
TCP stays simple, because the Wi-Fi link underneath is still one reliable, in-order TCP connection. Apple's
RemotePairing route (SRP pairing, ChaCha20, TLS-PSK) isn't needed. That saves roughly 1,500 lines and a new
trusted-host prompt.

| Piece | Lines |
|---|---|
| Find the phone on Wi-Fi: Bonjour `_apple-mobdev2._tcp`, match the pair record's `WiFiMACAddress`, resolve the IP | ~80 |
| Lockdown over a TCP socket to port 62078 instead of usbmux (`Lockdown.swift` takes a transport) | ~60 |
| Heartbeat: open `com.apple.mobile.heartbeat`, answer every Marco with Polo for the whole session | ~40 |
| Tunnel timeouts tuned for Wi-Fi delays up to ~0.7 s | ~20 |
| UDP receive in the userspace IPv6 stack | ~50 |
| Start the DisplayService video stream to a real port (the offer exists in `Keyboard.swift`), RTCP reports every 1 s | ~80 |
| RTP → HEVC depacketizer (single, AP, FU; strip the 14-byte footer; drop a frame on loss; ask for a keyframe) | ~150 |
| VideoToolbox decode into the existing display layer | ~120 |
| Stall watchdog and stream restart, rotation | ~80 |
| UI: "use Wi-Fi when unplugged", status, fall back to the cable | ~100 |
| **Total** | **~750** |

That is about a third of what the native-control port took (`Mirrorcord/Native` is ~2,300 lines). It doesn't fix
the stutter: the app would show the same hiccups and would need its own restart logic for the silences.
