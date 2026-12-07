# Pocketpane

Pocketpane is a small, open-source Mac app. It shows your iPhone's screen live in a window over a USB cable, and
lets you **control** the iPhone from that window:

- a click is a tap
- a drag or two-finger trackpad swipe is a swipe
- typing types
- there are Home, App Switcher, Volume and Lock buttons

It is an independent project. It is not Apple's iPhone Mirroring, contains none of Apple's code, and needs no
jailbreak.

Target: macOS 13 Ventura or later on Intel or Apple silicon, built with Xcode 15.2 / Swift 5.9.

## Status (MacBook Pro, Intel i5, macOS 13.7.8, Xcode 15.2, iPhone SE 2nd gen on iOS 27.0, 6 Dec 2026)

| Feature | Status |
|---|---|
| Live iPhone screen in a window (USB) | **Works.** The picture appears 4–9 s after launch, at 750×1334 and about 60 frames a second. |
| Click / drag / trackpad / buttons -> iPhone | **Works**, through the touch helper (see "How control works"). Ready a few seconds after the picture. |
| Typing | Works for plain English letters, digits and symbols. For other text (accents, emoji), press ⌘V to send it through the iPhone's clipboard. |
| iPhone sound on the Mac, mute | Works |
| Rotation, keep-on-top, screenshot to Desktop | Built. Touches in **landscape** are not yet tested on the phone. |
| Wireless | Not built. See "Wireless?" below. |
| Signature | Temporary (ad-hoc). See "Building". |

## Using it

1. Open `build/Pocketpane.app`. The first time, macOS asks for **Camera** and **Microphone** access. Click OK.
   macOS treats a USB iPhone's screen like a camera and its sound like a microphone. Nothing is recorded or sent
   anywhere.
2. Plug the iPhone in with a USB cable, unlock it, and tap **Trust** if it asks.
3. The screen appears in a few seconds. When the hand button at the bottom turns green, you can control the phone.

Controls:

- **Click** = tap. **Hold** the mouse button = long press. **Right-click** = long press.
- **Drag** = swipe, live, as you move.
- **Two fingers on the trackpad** = swipe in the same direction your fingers move. For example, fingers down on the
  Home Screen opens Search. This doesn't depend on your Mac's "natural scrolling" setting. A mouse wheel follows that
  setting, like any Mac app.
- **Typing**: tap a text field on the iPhone first, then type. ⌘V sends the Mac's clipboard.
- **Window > Show Clicks** draws a circle where you click. It is off unless you turn it on.
- **Device > Show Latency…** shows measured times.

The strip under the screen, left to right: Home, App Switcher, Volume Down, Volume Up, Lock, then Screenshot (saves
a PNG to your Desktop), Keep on Top (pin), and Control on/off (hand). The hand's colour shows the state:

- grey: off
- orange: waiting for the phone or the helper
- yellow: connecting
- green: ready
- red: failed

Shortcuts: Screenshot ⌘S · Keep on Top ⌥⌘T · Home ⇧⌘H · App Switcher ⌃⇧⌘H · Volume ⌘↑ / ⌘↓ · Lock ⌘L ·
Control on/off ⌘K · Reconnect ⌘R · Actual size ⌘0 · Paste to iPhone ⌘V.

**Why the mirrored iPhone shows 9:41 and a full battery.** iOS does this itself whenever its screen is captured over
USB, the same as with QuickTime Player. It shows a tidy "demo" status bar so recordings look clean. The phone's real
time and battery are unchanged, and no app can turn this off.

Limits:

- The iPhone must stay **unlocked**. Pocketpane can lock it, but it never enters your passcode.
- Secure screens (passcode entry, Apple Pay, some banking or password fields) may ignore remote touches or typing.
  That is iOS protecting you.
- Developer Mode must stay on (Settings > Privacy & Security > Developer Mode).

## Delay (measured 6 Dec 2026 on the setup above)

| Step | Time |
|---|---|
| Your click reaches the iPhone | 2–8 ms |
| Letting go of a click -> the iPhone's changed picture reaches Pocketpane | median about 125 ms (12 clicks; 85–200 ms, rarely up to 450 ms) |
| Pocketpane receives a frame -> it is on the Mac's screen | median about 12 ms, one screen refresh (measured by watching the screen) |
| How old each video frame is when it reaches the Mac, by the feed's own timestamps | 10–60 ms, at 30–60 frames/s |

So nearly all of the delay is on the iPhone's side: the app reacting to the tap and starting its animation, then iOS's
own screen-recording feed (the same one QuickTime Player uses). The Mac adds about one screen refresh. Checked:

- **Drawing:** Pocketpane draws each frame itself as soon as it arrives (`AVSampleBufferDisplayLayer`, "display
  immediately"), which measured about 12 ms from arrival to screen. The older preview-layer path is still there and
  uses about the same CPU (13–15% on this Mac):
  `defaults write app.pocketpane.Pocketpane directDisplay -bool NO` switches to it, live.
  `defaults delete app.pocketpane.Pocketpane directDisplay` switches back.
- **Frame rate:** the feed offers no frame-rate setting. It sends up to about 60 frames/s when the screen moves.
- **Sound:** the picture delay was the same with the iPhone sound on or off. Muting removes the sound path completely.
- **How it's timed:** the clock starts when you **release** the click, because most iPhone buttons act on release. A
  change only counts when a clear part of the picture changes, not the small shimmer of video compression.
  Device > Show Latency… shows the numbers.
- An earlier run timed from the moment the button was pressed, with a simpler change detector: median about 165 ms.

## Wireless?

Not built. On this Mac it would most likely be **slower**, not faster:

- The video feed Pocketpane uses (QuickTime's) only works over the cable.
- iOS 27 has a newer streaming service, the one Xcode 27 uses, and the open-source helper can receive it over Wi-Fi
  after a one-time wireless pairing. But it sends **HEVC** video, and this Mac's Intel chip has no hardware HEVC
  decoder (checked with VideoToolbox: hardware HEVC decode = false). The Mac would decode every frame in software,
  which means more delay, a busy fan and a hot laptop.
- Wi-Fi adds its own delay and hiccups.
- The helper's authors document a smearing glitch in that stream during fast motion.
- It would be a whole new video path: several hours of work, and experimental.

Touch control could go wireless on its own more easily, but the picture would still need the cable.

## How control works

Pocketpane starts `helper/pocketpane_helper.py`, a small Python program built on
[pymobiledevice3](https://github.com/doronz88/pymobiledevice3) (open source, from PyPI). The helper:

1. opens a no-admin tunnel to the iPhone over USB (no `sudo`);
2. connects to the iPhone's own developer input services, the ones Xcode uses, from Apple's developer disk image:
   - `com.apple.coredevice.hid.indigo` for touches and buttons
   - a virtual keyboard for typing
   - the pasteboard service for ⌘V
3. keeps that connection open and passes along each mouse event from Pocketpane over a local socket (127.0.0.1 only).

Nothing is installed on the phone except **Apple's iOS 27 developer disk image**, the same one Xcode mounts.
pymobiledevice3 downloaded it from its project's mirror (github.com/doronz88/DeveloperDiskImage), and Apple's signing
server personalized it for this phone. It stays mounted until the next iOS update. If it's missing (for example after
an update), the helper mounts it again by itself, which takes about 30 s the first time.

To remove the developer image from the phone, run this in the project folder:

```bash
HOME="$PWD/helper/home" helper/.venv/bin/pymobiledevice3 cryptex uninstall com.apple.MobileAsset.DDI
```

Setting up the helper on another Mac (Python 3.13 from python.org; about 190 MB):

```bash
/usr/local/bin/python3 -m venv helper/.venv
```

```bash
helper/.venv/bin/pip install pymobiledevice3==11.70.0
```

The helper keeps its own files in `helper/home`, not in your home folder. Nothing needs re-signing every week.

**Optional, WebDriverAgent instead of the helper.** Pocketpane can also drive Appium's WebDriverAgent if you install
it on the phone yourself: `defaults write app.pocketpane.Pocketpane wdaURL usb`, or an `http://` address for your
own forwarding. To go back to the helper, run `defaults delete app.pocketpane.Pocketpane wdaURL`. WebDriverAgent
can't be installed on iOS 27 with this Mac's Xcode 15.2.

## Building

```bash
scripts/build.sh
```

This regenerates the Xcode project from `project.yml` with XcodeGen, builds Release, and signs with your first
"Apple Development" certificate, or ad-hoc if you have none. The result is `build/Pocketpane.app`. You can also open
`Pocketpane.xcodeproj` in Xcode 15.2.

**First time with your certificate:** macOS shows a keychain window asking whether `codesign` may use your
"Apple Development" key. Type your Mac login password and click **Always Allow**. If nobody answers within a minute,
the script signs ad-hoc instead and tells you so. The app still works, but macOS may ask for Camera and Microphone
permission again after a rebuild. `SIGN_IDENTITY="-" scripts/build.sh` always signs ad-hoc.

```bash
tools/selftest.sh
```

This runs 16 checks of the control code without an iPhone: gesture maths, the exact requests sent, recovery when a
session expires, the USB link to macOS's iPhone service, and the port forwarder.

## How it works

- **Video:** `Pocketpane/ScreenCapture.swift` turns on CoreMediaIO's "allow screen capture devices" setting. The
  iPhone then appears as an `AVCaptureDevice` (model "iOS Device"). An `AVCaptureSession` hands each frame to
  `Pocketpane/DirectVideo.swift`, which shows it at once with `AVSampleBufferDisplayLayer` (an
  `AVCaptureVideoPreviewLayer` stays available as an option). Sound plays through `AVCaptureAudioPreviewOutput`.
  Frames are requested as
  `420v`: the iPhone's "native" format is a muxed audio+video stream (`muxx`), and asking for it gives no frames.
  Every 10 s the log records frame rate, frame age and dropped frames.
- **Control:** `Pocketpane/Control/`
  - `TouchHelper.swift` starts the helper and talks to it.
  - `RemoteControl.swift` turns mouse, trackpad and keys into touches, buttons and typing, and tracks the state.
  - `Latency.swift` holds the timing stats. Its probe watches incoming frames for the first change after a click.
  - `USBMux.swift`, `PortForwarder.swift` and `WDAClient.swift` are for the optional WebDriverAgent route.
- Touch positions are sent as 0–1 on the picture as shown. The helper turns them into the phone's portrait panel
  coordinates using the current rotation.

Logs: `~/Library/Logs/Pocketpane.log` (also in Console.app, subsystem `app.pocketpane`).

## License

MIT. pymobiledevice3 is GPL-3.0-or-later and is installed separately into `helper/.venv`; Pocketpane doesn't include it.
WebDriverAgent, if you install it, is Appium's and BSD-licensed.
