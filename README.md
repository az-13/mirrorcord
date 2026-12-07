<p align="center">
  <img src="docs/banner.png" alt="Pocketpane: your iPhone, live in a window on your Mac" width="100%">
</p>

<p align="center">
  <a href="https://github.com/az-13/pocketpane/releases/latest"><img alt="Download the latest release" src="https://img.shields.io/github/v/release/az-13/pocketpane?label=download&color=1DB8C8"></a>
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-1DB8C8">
  <img alt="Intel and Apple silicon" src="https://img.shields.io/badge/Intel%20%2B%20Apple%20silicon-supported-4B55D6">
  <img alt="No T2 chip needed" src="https://img.shields.io/badge/T2%20chip-not%20needed-1DB8C8">
  <img alt="Swift 5.9" src="https://img.shields.io/badge/Swift-5.9-F05138">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-4B55D6"></a>
</p>

<p align="center"><b>An open-source alternative to Apple's iPhone Mirroring, for Macs that can't run it.</b><br>
See and control your iPhone from your Mac over a USB cable: click to tap, drag to swipe, type to type.</p>

<p align="center"><a href="https://github.com/az-13/pocketpane/releases/latest"><b>⬇️ Download Pocketpane for Mac</b></a> (universal, macOS 13 or later)</p>

<p align="center">
  <img src="docs/hero.png" alt="Three Pocketpane windows mirroring an iPhone: the Stopwatch, the Calculator, and this project's page on GitHub" width="100%">
</p>

<p align="center"><sub>Real captures from an iPhone SE (2nd gen) on iOS 27, controlled from an Early 2015 MacBook Pro.
The phone's name in the window titles was replaced with "iPhone". The 9:41 clock and full battery are iOS's own
demo status bar for screen capture.</sub></p>

## Features

- 📱 **Live screen** over USB at up to 60 frames a second, drawn about 12 ms after it reaches the Mac
- 🖱️ **Full control:** click to tap, drag to swipe, two-finger trackpad swipes, right-click or hold for long press
- ⌨️ **Typing** straight into the iPhone, plus ⌘V to send the Mac's clipboard
- 🔘 **Hardware buttons:** Home, App Switcher, Volume Up/Down and Lock, from the toolbar or with shortcuts
- 🔊 **iPhone sound on your Mac**, with a mute toggle
- 📸 **Extras:** screenshot to Desktop, Keep on Top, follows the phone's rotation, built-in latency meter
- 💻 **Runs where iPhone Mirroring can't:** macOS 13 Ventura or later, Intel Macs without a T2 chip,
  OpenCore Legacy Patcher Macs
- 🔓 **No jailbreak and nothing hacked:** it uses the iPhone's own screen-capture feed (the one QuickTime uses) and
  the developer input services Xcode uses

## Why I made it

Apple's iPhone Mirroring needs [macOS Sequoia 15 or later **and** a Mac with Apple silicon or the Apple T2 Security
Chip](https://support.apple.com/120421). The T2 handles the security check that lets the Mac and the iPhone trust each
other. Software can't add a T2 to a Mac that doesn't have one.

That leaves out every Intel Mac without a T2. That includes the many older Macs kept up to date with
[OpenCore Legacy Patcher](https://github.com/dortania/OpenCore-Legacy-Patcher) (OCLP). OCLP can install a newer macOS
on them, but its own documentation says iPhone Mirroring doesn't work on patched Macs because they have no T2. I hit
exactly that wall on an Early 2015 MacBook Pro running a patched macOS. So I built my own.

| | Apple's iPhone Mirroring | Pocketpane |
|---|---|---|
| Mac | Apple silicon, or Intel with a T2 chip | Any Mac that runs macOS 13 or later, Intel or Apple silicon, OCLP-patched Macs included |
| macOS | Sequoia 15 or later | 13 Ventura or later |
| iPhone | iOS 18 or later, same Apple Account | Tested on iOS 27.0. The picture uses the same feed as QuickTime Player. |
| Connection | Wireless | USB cable |
| iPhone setup | Signed in to the same Apple Account | Trust this Mac. Developer Mode on, for control only |
| Sound on the Mac | Yes | Yes |

To be fair to Apple's version, it's wireless, polished and needs no setup. Pocketpane is wired-only and a small
independent project, but it works on Macs that Apple left out.

Pocketpane is not affiliated with or endorsed by Apple. iPhone, Mac and iPhone Mirroring are trademarks of Apple Inc.
Pocketpane contains none of Apple's code and needs no jailbreak.

Target: macOS 13 Ventura or later on Intel or Apple silicon, built with Xcode 15.2 / Swift 5.9.

## Status (Early 2015 MacBook Pro, Intel i5, macOS 13.7.8 via OpenCore Legacy Patcher, Xcode 15.2, iPhone SE 2nd gen on iOS 27.0, 6 Dec 2026)

| Feature | Status |
|---|---|
| Live iPhone screen in a window (USB) | **Works.** The picture appears 4–9 s after launch, at 750×1334 and about 60 frames a second. |
| Click / drag / trackpad / buttons -> iPhone | **Works**, through the touch helper (see "How control works"). Ready a few seconds after the picture. |
| Typing | Works for plain English letters, digits and symbols. For other text (accents, emoji), press ⌘V to send it through the iPhone's clipboard. |
| iPhone sound on the Mac, mute | Works |
| Rotation, keep-on-top, screenshot to Desktop | Built. Touches in **landscape** are not yet tested on the phone. |
| Wireless | Not built. See "Wireless?" below. |
| Signature | Ad-hoc, not notarized. See "Install" for how to open it the first time. |

## Install

1. Download the **Pocketpane .dmg** file from the [latest release](https://github.com/az-13/pocketpane/releases/latest),
   open it, and drag **Pocketpane** into **Applications**.
2. The app isn't notarized by Apple, so macOS blocks the first open. On any version (13, 14, 15 or later), open
   Pocketpane once. When macOS says it can't be opened, close that message (not Move to Trash). Then go to
   System Settings > Privacy & Security, scroll down, click **Open Anyway** and confirm. You only do this once.
   - Shortcut that sometimes works on macOS 13 and 14: right-click Pocketpane in Applications and choose **Open**.
3. The picture works straight away: it's the iPhone's own screen-recording feed, which needs no extra setup on the
   phone.
4. For touch control, click the hand button in Pocketpane and choose **Set Up**. That's it: no Terminal, and you
   don't need Python already. Control does need the iPhone's **Developer Mode**, because the input services it
   uses are part of Apple's developer image, and iOS 16 and later only load that image with Developer Mode on. If
   it's off, Pocketpane unhides the switch and shows you where to turn it on. See "How control works" for what
   setup installs.

Prefer to build it yourself? See "Building".

## Using it

1. Open Pocketpane. The first time, macOS asks for **Camera** and **Microphone** access. Click OK.
   macOS treats a USB iPhone's screen like a camera and its sound like a microphone. Nothing is recorded or sent
   anywhere.
2. Plug the iPhone in with a USB cable, unlock it, and tap **Trust** if it asks.
3. The screen appears in a few seconds. Viewing works without any setup.
4. For control, click the hand button at the bottom. The first time, it offers to set up touch control (one click,
   a minute or two). When the hand turns green, you can control the phone.

<img src="docs/window.png" alt="The Pocketpane window with the iPhone Calculator and the control strip" width="300" align="right">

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

<br clear="right">

Shortcuts: Screenshot ⌘S · Keep on Top ⌥⌘T · Home ⇧⌘H · App Switcher ⌃⇧⌘H · Volume ⌘↑ / ⌘↓ · Lock ⌘L ·
Control on/off ⌘K · Reconnect ⌘R · Actual size ⌘0 · Paste to iPhone ⌘V.

**Why the mirrored iPhone shows 9:41 and a full battery.** iOS does this itself whenever its screen is captured over
USB, the same as with QuickTime Player. It shows a tidy "demo" status bar so recordings look clean. The phone's real
time and battery are unchanged, and no app can turn this off.

Limits:

- The iPhone must stay **unlocked**. Pocketpane can lock it, but it never enters your passcode.
- Secure screens (passcode entry, Apple Pay, some banking or password fields) may ignore remote touches or typing.
  That is iOS protecting you.
- For control, Developer Mode must stay on (Settings > Privacy & Security > Developer Mode). The picture works without it.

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

**Setting up the helper.** Click the hand button, then **Set Up**. Pocketpane runs its bundled
`scripts/install-helper.sh`, which:

- uses Python 3.9 or later if the Mac already has one (python.org, Homebrew, or Apple's Command Line Tools);
- otherwise downloads its own Python 3.13 (about 25 MB, a self-contained build from
  [python-build-standalone](https://github.com/astral-sh/python-build-standalone)) and checks it against a pinned
  SHA-256. It does the same if the Mac's Python doesn't work for this;
- creates a private Python environment in `~/Library/Application Support/Pocketpane/helper`;
- installs `pymobiledevice3==11.70.0` from PyPI into it (about 200 MB), using only ready-made packages, so no
  compilers or developer tools are needed. A Mac without Python takes about 80 s in total.

The app shows each step as it runs. If something fails, it says what happened and offers **Try Again**. Nothing else
on the Mac changes. To remove it, delete `~/Library/Application Support/Pocketpane`. The helper keeps its own files
in that folder (`helper/home`), not in your home folder. Nothing needs re-signing every week.

**Developer Mode.** iOS hides the Developer Mode switch until a developer tool has talked to the phone. Each time
the helper starts, it checks Developer Mode. If it's off, the helper unhides the switch, and Pocketpane shows how to
turn it on: Settings > Privacy & Security > Developer Mode, then restart the phone. It connects by itself afterwards.

When you build from source, Pocketpane uses `helper/.venv` in the project folder instead, if it exists:

```bash
POCKETPANE_HELPER_DIR="$PWD/helper" bash scripts/install-helper.sh
```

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
scripts/make-dmg.sh
```

This packs `build/Pocketpane.app` into the installer disk image, `build/Pocketpane-<version>.dmg`. It includes the
drag-to-Applications background drawn by `scripts/dmg_background.swift`. Finder arranges the window, so the first
time macOS asks whether your terminal may control Finder.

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

## Credits

Made by [az-13](https://github.com/az-13), built together with [Claude Code](https://claude.com/claude-code)
(Anthropic's AI coding assistant). Claude wrote much of the code and ran the latency measurements. Touch control
stands on [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) by doronz88 and contributors.

## License

MIT. pymobiledevice3 is GPL-3.0-or-later and is downloaded separately during setup; Pocketpane doesn't include it.
The same goes for Python, when setup has to fetch it: that's CPython (PSF license), built by python-build-standalone.
WebDriverAgent, if you install it, is Appium's and BSD-licensed.
