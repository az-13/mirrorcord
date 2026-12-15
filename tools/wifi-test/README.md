# Wi-Fi mirroring test (15 Dec 2026)

Can Mirrorcord show and control the iPhone over Wi-Fi, with the phone in a bag? A throwaway prototype on top of
pymobiledevice3 11.45 (Python), plus a native viewer that decodes the picture the way Mirrorcord would.

## Verdict

**It works, and it is smooth once the Mac's AirDrop radio (`awdl0`) is off. With that radio on, it stutters.**

- The picture and the touch service both reach the Mac over Wi-Fi. This uses the pairing Mirrorcord already has
  for the cable, so no new pairing is needed. The phone must have "Show this iPhone when on Wi-Fi" on (Finder).
- The phone can send **H.264**, which this Mac decodes in hardware. That costs about **half** the CPU of HEVC:
  about 14–15 % of one core against 28–36 %.
- **The stutter is the Mac's AirDrop radio.** With `awdl0` on (the normal state), Wi-Fi has about 2.2–2.5 hiccups a
  second, and 1 in 20 frames is 250–350 ms late. With `awdl0` off, back to back on the same network: 0–0.03
  hiccups a second, 1 in 20 frames within 45–65 ms, and touch round trips 22–27 ms (p95 33–35 ms). That is about
  what the cable gives.
- The catch: switching `awdl0` off needs an admin password. It also stops AirDrop, Handoff, Sidecar and other
  Continuity features on the Mac until it's switched back on. Mirrorcord can't do it alone, so this is a product
  decision (below).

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

**The AirDrop radio test** (Wi-Fi, back to back, 40 s each; `sudo ifconfig awdl0 down`, then `up` again):

| | awdl0 on, H.264 | awdl0 off, H.264 | awdl0 off, HEVC |
|---|---|---|---|
| Hiccups (gap > 100 ms) | 2.26 /s | 0.03 /s (1 in 29 s) | 0 /s |
| Capture → Mac p50 / p95 / worst | 69 / 292 / 745 ms | 27 / 64 / 128 ms | 12 / 45 / 145 ms |
| Control round trip p50 / p95 / max | 39 / 355 / 467 ms | 27 / 35 / 37 ms | 22 / 33 / 52 ms |
| Video bitrate | 0.07 Mbit/s | 0.9 Mbit/s | 2.9 Mbit/s |
| Decoding CPU (viewer + decoder service) | 12 % | 9 % | 34 % |

With the radio off, the phone's rate control also stops backing off: the bitrate went back up to what the cable
gets.

**Smoothness and lag over Wi-Fi, AirDrop radio on** (capture → arrival at the Mac):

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
- **The stutter comes from the Mac's AirDrop radio.** The same stream over the cable is perfectly even, and the
  phone's capture timestamps stay 17 ms apart on Wi-Fi too. The codec makes no difference, and nor did anything
  tried on 7 Dec (direct UDP, a RemotePairing tunnel, AirDrop off on the phone, keep-awake pings). Taking the Mac's
  `awdl0` down removed it. AWDL makes the Wi-Fi radio leave the network's channel at regular intervals, about
  every 0.4–0.5 s here, matching the hiccup rhythm.
- **The 6–8 s silences come and go.** They happened in 2 of 4 Wi-Fi runs (both HEVC, early on), and not in the
  later HEVC and H.264 runs. Whatever causes them, the app would need a restart watchdog.
- Untested: whether switching AirDrop to "No One" and turning Handoff off is enough to keep `awdl0` idle, without
  the admin command. macOS may also bring `awdl0` back up on its own when something needs it.

## What to decide before building

Wireless is only smooth with the Mac's AirDrop radio idle. The options, cheapest first:

1. **Tell the user.** Show "For smooth Wi-Fi, turn off AirDrop and Handoff on this Mac" (first check whether that
   alone keeps `awdl0` idle).
2. **Offer a one-click switch** that asks for the admin password (an AppleScript `do shell script ... with
   administrator privileges` running `ifconfig awdl0 down`) and switches the radio back on when wireless stops.
   macOS may switch it on again by itself, so the app would have to watch for that.
3. **A privileged helper** that keeps `awdl0` down while wireless runs. This is the most robust, but it means
   installing a background helper with root rights, which a self-signed app makes awkward.

## Try it yourself: the test kit

`./make-kit.sh` puts a double-click kit in `~/Mirrorcord Wi-Fi Test` (not the Desktop: macOS guards it, and the
kit would trigger a privacy prompt). `Start Wi-Fi Test.command`:

- switches the AirDrop radio off for the session, if the one-time setup has been run
  (`setup-airdrop-switch.command`, in the kit as "Set Up AirDrop Radio Switch"). The setup asks for the admin
  password once, checks the rule with `visudo -c`, and installs `/etc/sudoers.d/mirrorcord-airdrop-radio`. That
  rule allows exactly `ifconfig awdl0 down` and `ifconfig awdl0 up` without a password, for that user only. The
  launcher then switches the radio off at start, switches it off again within 2 s if macOS turns it on (logged), and
  switches it back on when the test ends, also if the Terminal window is closed. Without the setup it leaves the radio
  alone. Checked with a stand-in `sudo`, then for real once the user installed the rule (15 Dec): off during the test, on
  after it. To undo:
  `sudo rm /etc/sudoers.d/mirrorcord-airdrop-radio`.

- finds the phone with no cable: the last address that worked, then every iPhone heard on Bonjour
  (`_apple-mobdev2`). iOS uses a private Wi-Fi address on each network, so the pair record's Wi-Fi MAC can't
  identify the phone. Each candidate is offered this Mac's pair record, and only the paired phone accepts it
  (autopair is off, so other phones show nothing).
- opens the phone in its own window on the built-in screen (H.264, hardware decode). A click is a tap, a drag is
  a swipe, a two-finger trackpad scroll or a burst of mouse-wheel clicks is a drag (one that reaches the
  screen's edge lifts and starts again in the middle), and typing goes to the phone's keyboard. The Phone menu has
  Home, App Switcher, Lock and volume. Input goes to the stream server's `/touch`, `/key` and `/button` on
  127.0.0.1, one request at a time.
- reconnects by itself: the script quits after 20 s with nothing from the phone, and the launcher starts it
  again.

Logs go to `~/Library/Application Support/Mirrorcord Wi-Fi Test/logs`: per-second fps and stalls from the viewer,
input requests sent and refused (counts only), and connection events. Keys typed are never logged. Each run also keeps a timing log of every video packet
(`<run>-timing-<attempt>.csv`, about 45 MB an hour, the newest 10 kept) for `trace_report.py`. Without it, a pause
in the viewer can't be told apart from a still screen.

The user's touch test (15 Dec, radio off, 84 s with picture, 283 touches sent, none refused) had 17 pauses over
100 ms in 13 of those seconds. Most came at moments when the screen was barely changing (0.0–0.5 Mbit/s), so they
were probably not stutters. One looked real: while the screen was changing a lot (4–5 Mbit/s, no touches), frames
dropped to 23 and then 14 per second, with gaps up to 463 ms, and then came 97 in one second. That is a hold-up and
then a burst, about half a second. That run had no timing log, so it can't say whether the Wi-Fi or the phone's
encoder held them up.

When the user first tried scrolling, the phone didn't respond. Each input request takes 2–4 ms to the server
(measured against a stand-in), so sending was not the problem. The likely cause: the window then ignored mouse
wheels (it only took trackpad scrolls and click-drags). It handles both now.

Checked so far (15 Dec 2026, no cable): found the phone in 0.8 s, tunnel up in 1.9 s, picture within 5 s,
50–60 fps. The window landed on the built-in screen. `WV_SELFTEST=1` sent a tap, a drag, a key and Home to a
stand-in server, and all were correct and in order. Not yet tried by me: input on the real phone (left to the user)
and the trackpad scroll.

**Making it faster with the radio on** (15 Dec, Wi-Fi, H.264, 40 s runs, back to back):

| | Hiccups | Capture → Mac p50 / p95 | Arrival → picture ready p50 / p95 | Control p50 / p95 |
|---|---|---|---|---|
| Viewer decoding one frame at a time (`WV_SYNC=1`) | 2.32 /s | 58 / 274 ms | 6.7 / 49 ms | 29 / 233 ms |
| Viewer decoding asynchronously, newest frame only (now the default) | 2.23 /s | 57 / 260 ms | 6.6 / 20 ms | 35 / 291 ms |
| The same plus Xcode-style RCTL feedback (`WT_RCTL=1`) | 2.51 /s | 52 / 299 ms | 7.1 / 19 ms | 26 / 238 ms |
| Asynchronous viewer, **AirDrop radio off** (`awdl0` down), run 1 | 0 /s | 42 / 49 ms | 3.5 / 12 ms | 26 / 30 ms |
| The same, run 2 | 0 /s | 42 / 50 ms | 3.5 / 12 ms | 24 / 30 ms |

After a hiccup the frames come in a burst. Decoding them one round trip at a time put up to 50 ms more on the
newest one. Now the burst is decoded back to back, and only its newest frame is output, which saves about 30 ms at
p95. RCTL feedback changed nothing. The rest is the radio: the Mac's AirDrop is set to "Contacts Only" and Handoff is
on, and either keeps AWDL listening. `awdl0` carried no packets while idle, so no app was using it. Untested: whether
AirDrop "No One" plus Handoff off lets it go quiet without the admin command.

With the radio off (the user switched it off in Terminal), both 45 s runs had no hiccups at all. Frames were
steady: p95 only about 7 ms above p50, worst 71–97 ms. Taps' round trip was 24–26 ms (p95 30 ms), and the
viewer had the picture ready 12 ms after arrival at p95. A watcher checked `awdl0` every 2 s for the whole
2.5 minutes, and macOS never switched it back on by itself. CPU: tunnel and server 18 %, viewer 6 %, decoder
service 5 % of one core. The kit itself, run view-only for 2 minutes with the radio off: 1 hiccup (142 ms) in
107 s of steady capture, no packets lost, capture → Mac p50 43 / p95 50 ms, picture ready p95 8 ms after arrival.
The phone's screen was mostly still (0.08 Mbit/s, ~42 fps of small changes), so this doesn't yet show smoothness
under heavy motion.

**Under motion** (radio off, with the user's OK): 40 swipes between the first two home screen pages over 56 s,
sent through the server's `/touch` like the viewer does. No stalls in 66 s of steady capture, 50–53 fps while
moving, 1.1 Mbit/s, capture → Mac p50 37 / p95 47 / p99 59 ms, picture ready p95 12 ms after arrival, taps' round
trip p95 32 ms. The only slow frames (up to 0.4 s) came in the burst as the stream started, before any swiping.
CPU: tunnel and server 23 %, viewer 7 %, decoder service 7 % of one core.

That run found a bug: the first swipe was lost, so the phone ended one page off (on the widgets screen) and was
swiped back afterwards. The server opens the phone's touch and button services only when the first input arrives,
and that first gesture reaches the phone squashed or not at all. `wifi_stream.py` now opens them as soon as the
stream is flowing (about 270 ms; this sends nothing to the phone). The very next swipe, the first of a fresh
session, landed. `WV_SNAPSHOT=<file.png>` makes the viewer save its first picture, used here to look at the screen
before and after touching it. The library also holds a power assertion that
keeps the phone's screen awake while the test runs.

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

That is about a third of what the native-control port took (`Mirrorcord/Native` is ~2,300 lines), plus the AirDrop
radio handling chosen above (~30 lines for options 1–2). With the radio on, the app would show the same hiccups.
