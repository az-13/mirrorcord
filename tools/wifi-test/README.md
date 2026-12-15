# Wi-Fi mirroring test (15 Dec 2026)

Can Mirrorcord show and control the iPhone over Wi-Fi, with the phone in a bag? A throwaway prototype on top of
pymobiledevice3 11.45 (Python), plus a native viewer that decodes the picture the way Mirrorcord would.

## Verdict

**It connects, and H.264 keeps the Mac's load low, but the picture isn't smooth enough. Don't build it yet.**

- The picture and the touch service both reach the Mac over Wi-Fi. This uses the pairing Mirrorcord already has
  for the cable, so no new pairing is needed. The phone must have "Show this iPhone when on Wi-Fi" on (Finder).
- The phone can send **H.264**, which this Mac decodes in hardware. That costs about **half** the CPU of HEVC:
  about 14–15 % of one core against 28–36 %.
- Over the cable, the stream is smooth: about 58 fps, no hiccups.
- Over Wi-Fi it stutters, with either codec: about 2.2–2.5 hiccups a second. Half of the frames take 50+ ms, and
  1 in 20 takes about 250–350 ms. In 2 of 4 Wi-Fi runs the phone also stopped sending video for 6–8 seconds at a
  time, while its screen kept moving.

## Measurements

iPhone SE (2nd gen), iOS 27.0, MacBook Pro Early 2015 (macOS 13; hardware decode: H.264 yes, HEVC no), 5 GHz Wi-Fi
(ch 36/80, about −50 dBm), Mirrorcord running beside it over the cable. Each run is 30–45 s of an animated phone
screen, view only (no touches).

**Codec and CPU** (runs with the screen moving the whole time; one core = 100 %):

| | Cable, H.264 | Cable, HEVC | Wi-Fi, H.264 | Wi-Fi, HEVC |
|---|---|---|---|---|
| Decoded by | hardware | software | hardware | software |
| Frame rate | 58 fps | 58 fps | 55 fps | 51 fps |
| Video bitrate | 2.8 Mbit/s | 3.2 Mbit/s | 0.5 Mbit/s | 2.2 Mbit/s |
| Viewer process | 8 % | 8 % | 7 % | 6 % |
| macOS decoder service (VTDecoderXPCService) | 7 % | 28 % | 7 % | 22 % |
| **Decoding in total** | **15 %** | **36 %** | **14 %** | **28 %** |
| Python tunnel + server (prototype only) | 26 % | 26 % | 16 % | 19 % |

In a heavier HEVC moment (4.8 Mbit/s), the decoder service alone took 40 %. The viewer's own share is mostly
reading the stream; Mirrorcord's display adds a little on top. The Python tunnel's CPU would mostly go away in
Swift, because Mirrorcord's native tunnel is far lighter.

**Smoothness and lag over Wi-Fi** (capture → arrival at the Mac):

| | Cable | Wi-Fi HEVC (3 runs) | Wi-Fi H.264 (1 run) |
|---|---|---|---|
| Video flowing | 100 % | 51 %, 74 %, 100 % (silences up to 8.3 s) | 100 % |
| Hiccups (gap > 100 ms) | 0 /s | 2.5, 2.4, 2.4 /s | 2.2 /s |
| Median | 9–61 ms (see below) | 49–54 ms | 54 ms |
| 95th percentile | 40–66 ms | 247–339 ms | 278 ms |
| Worst | 63–182 ms | 474–1,285 ms | 769 ms |
| Control round trip (read-only call) p50 / p95 | 13–18 / 15–23 ms | 30–34 / 190–265 ms | 23 / 196 ms |

Capture → Mac comes from the phone's RTCP sender reports (each frame's capture time on the phone's clock), with
the clock difference taken from the fastest sender report of the stream. It's good to about 10–20 ms, so it
doesn't settle whether H.264 or HEVC is faster: three H.264 cable runs read 57, 61 and 9 ms, and four HEVC ones
read 18–41 ms. Decode and display add about 10–20 ms on top. Mirrorcord's own cable picture shows frames 10–45 ms old.

The first Wi-Fi tables in this folder's history counted only the viewer process (3–7 %). They missed the macOS
decoder service, where most HEVC decoding happens.

## What we learned

- **Heartbeat.** Over Wi-Fi the phone closes the tunnel right after the TLS handshake unless the Mac keeps a
  `com.apple.mobile.heartbeat` session running. The phone sends "Marco" and the Mac answers "Polo". The phone's
  log shows remotepairingdeviced asking heartbeatd to watch the host, then dropping the connection. Over the cable
  no heartbeat is needed. With it, the Wi-Fi tunnel is up in 1.6–2.3 s. (The 7 Dec test script started no heartbeat
  itself; the pymobiledevice3 11.70 it used may have.)
- **H.264 is there, under the other label.** pymobiledevice3 11.45 offers two codec banks and labels them the wrong
  way round. The one it calls HEVC (payload type 123, codec field 1) gets **H.264**. The one it calls AVC (payload
  type 100, codec field 14) gets **HEVC**, and with both offered the phone picks HEVC. Checked on the payload
  bytes. Offering only the PT 123 bank gives H.264 High profile, level 4.0, 752×1344, which VideoToolbox decodes in
  hardware here (`UsingHardwareAcceleratedVideoDecoder` = true).
- **H.264 quirks.** The phone sends no SPS/PPS NAL units. Each keyframe starts with a NAL of type 18 (reserved in
  H.264), which holds a QuickTime `avc1` sample description, and its `avcC` record carries the SPS and PPS. Slices
  end with a 14-byte footer, like the HEVC stream's. VideoToolbox decodes them as they are (0 errors).
- **The stutter comes from Wi-Fi, not the phone's encoder.** The same stream over the cable is perfectly even, and
  the phone's capture timestamps stay 17 ms apart on Wi-Fi too. The codec makes no difference. On 7 Dec the stutter
  stayed the same with direct UDP, a RemotePairing tunnel, AirDrop off on the phone, and keep-awake pings. So the
  cause is the phone's Wi-Fi delivery (power save, or the Mac's or phone's AirDrop radio hopping channels).
- **The 6–8 s silences come and go.** They happened in 2 of 4 Wi-Fi runs (both HEVC, early on), and not in the
  later HEVC and H.264 runs. Whatever causes them, the app would need a restart watchdog.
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
./trial.sh wifi1 wifi 40
WT_CODEC=h264 ./trial.sh wifi-h264 wifi 40   # H.264 (relayed on port 8081 and viewed with WV_CODEC=h264)
WT_CODEC=hevc ./trial.sh wifi-hevc wifi 40   # HEVC only; WT_RCTL=1 adds Xcode-style feedback
```

Run one trial at a time: each uses ports 8080 and 8081. While a stream runs, the phone blocks its camera and
microphone (screen sharing). It never pairs anything, changes no settings, and sends no touches.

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
| Start the DisplayService video stream to a real port, offering only the H.264 bank (the offer exists in `Keyboard.swift`), RTCP reports every 1 s | ~80 |
| RTP → H.264 depacketizer (single NAL, STAP-A, FU-A; SPS/PPS from the type-18 `avcC`; drop a frame on loss; ask for a keyframe) | ~150 |
| VideoToolbox H.264 decode (hardware) into the existing display layer | ~100 |
| Stall watchdog and stream restart, rotation | ~80 |
| UI: "use Wi-Fi when unplugged", status, fall back to the cable | ~100 |
| **Total** | **~730** |

That is about a third of what the native-control port took (`Mirrorcord/Native` is ~2,300 lines). It doesn't fix
the stutter: the app would show the same hiccups and would need restart logic for the silences.
