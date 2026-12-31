<p align="center">
  <img src="docs/banner.png" alt="Mirrorcord: your iPhone, live in a window on your Mac" width="100%">
</p>

<p align="center">
  <a href="https://github.com/az-13/mirrorcord/releases/latest"><img alt="Download the latest release" src="https://img.shields.io/github/v/release/az-13/mirrorcord?label=download&color=1DB8C8"></a>
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-1DB8C8">
  <img alt="Intel and Apple silicon" src="https://img.shields.io/badge/Intel%20%2B%20Apple%20silicon-supported-4B55D6">
  <img alt="No T2 chip needed" src="https://img.shields.io/badge/T2%20chip-not%20needed-1DB8C8">
  <img alt="Swift 5.9" src="https://img.shields.io/badge/Swift-5.9-F05138">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-4B55D6"></a>
  <a href="https://github.com/jaywcjlove/awesome-mac"><img alt="Mentioned in Awesome Mac" src="https://awesome.re/mentioned-badge.svg"></a>
</p>

<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a></p>

# Mirrorcord: free iPhone mirroring and control for any Mac

<p align="center"><b>An open-source alternative to Apple's iPhone Mirroring, for Macs that can't run it.</b><br>
See and control your iPhone from your Mac, over a USB cable or Wi-Fi: click to tap, drag to swipe, type to type.<br>
Think <a href="https://github.com/Genymobile/scrcpy">scrcpy</a>, but for iPhone. Free, no jailbreak, no account.</p>

<p align="center"><a href="https://github.com/az-13/mirrorcord/releases/latest"><b>⬇️ Download Mirrorcord for Mac</b></a> (universal, macOS 13 or later)<br>
Tried it? <a href="https://github.com/az-13/mirrorcord/discussions/1">Tell me how it went on your iPhone and Mac</a>.<br>
Useful? A ⭐ star on GitHub helps other people find it.</p>

<p align="center">
  <img src="docs/hero.png" alt="Three Mirrorcord windows mirroring an iPhone: the Stopwatch, the Calculator, and the Mirrorcord website" width="100%">
</p>

<p align="center"><sub>Real captures from an iPhone SE (2nd gen) on iOS 27, controlled from an Early 2015 MacBook Pro.
They show iOS's 9:41 demo status bar instead of the real time and battery.</sub></p>

<p align="center">
  <img src="docs/demo.gif" alt="Mirrorcord in action: clicking the buttons of the iPhone's Calculator from the Mac to work out 355 ÷ 113" width="375">
</p>

<p align="center"><sub>Clicking the iPhone's Calculator from the Mac, recorded with an earlier version. The buttons are in a bar above
the phone now.</sub></p>

## Features

- 📱 **Live screen** over USB or Wi-Fi at up to 60 frames a second, drawn about 12 ms after it reaches the Mac
- 📶 **Cable or Wi-Fi, your choice:** Mirrorcord asks each time it opens. Wi-Fi needs iOS 27 or later, and the cable
  once, so the Mac and the iPhone can meet ([more](#wi-fi))
- 🖱️ **Full control:** click to tap, drag to swipe, two-finger trackpad swipes, pinch to zoom, right-click or hold
  for long press
- ⌨️ **Typing** straight into the iPhone, accents and emoji included, plus ⌘V to paste the Mac's clipboard there
- 🔘 **Buttons:** Home and App Switcher in the window; volume, lock, Spotlight and Control Center from the menu bar or
  with shortcuts
- 🕘 **The real time and battery:** iOS shows 9:41 and a full battery in every USB capture. Mirrorcord puts the
  phone's real time and battery back, in iOS's own style
- 🔊 **iPhone sound on your Mac** over the cable, with a mute toggle
- ⚡ **Two control engines:** the built-in Native engine (fast, nothing to install) or the Python one
  (pymobiledevice3). Pick one on the welcome screen or in Device > Control Engine
- 📸 **Extras:** screenshot to Desktop, Keep on Top, follows the phone's rotation, built-in latency meter
- 📲 **iPads too:** touch, the App Switcher, and the real time and battery are tested on an iPad Pro 11-inch over the
  cable. Wi-Fi (iPadOS 27 or later) isn't confirmed on a real iPad yet
- 💻 **Runs where iPhone Mirroring can't:** macOS 13 Ventura or later, Intel Macs without a T2 chip,
  OpenCore Legacy Patcher Macs, and the EU, where Apple keeps iPhone Mirroring switched off
  ([more](https://az-13.github.io/mirrorcord/iphone-mirroring-eu/))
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

| | Apple's iPhone Mirroring | Mirrorcord |
|---|---|---|
| Mac | Apple silicon, or Intel with a T2 chip | Any Mac that runs macOS 13 or later, Intel or Apple silicon, OCLP-patched Macs included |
| macOS | Sequoia 15 or later | 13 Ventura or later |
| iPhone | iOS 18 or later, same Apple Account | iOS 17.4 or later for control, iOS 27 or later for Wi-Fi (older versions don't send their screen that way). Viewing over the cable uses the same feed as QuickTime Player. |
| Works in the EU | No | Yes |
| Connection | Wireless | USB cable or Wi-Fi (Wi-Fi needs the cable once) |
| iPhone setup | Signed in to the same Apple Account | Trust this Mac. Developer Mode on, for control and for Wi-Fi |
| Sound on the Mac | Yes | Over the cable |

To be fair to Apple's version, it's polished and needs no setup and no cable at all. Mirrorcord is a small
independent project and needs the cable once before Wi-Fi works, but it works on Macs that Apple left out.

Mirrorcord was called Pocketpane until version 1.1.

Mirrorcord is not affiliated with or endorsed by Apple. iPhone, Mac and iPhone Mirroring are trademarks of Apple Inc.
Mirrorcord contains none of Apple's code and needs no jailbreak.

Target: macOS 13 Ventura or later on Intel or Apple silicon, built with Xcode 15.2 / Swift 5.9.

## Status (Early 2015 MacBook Pro, Intel i5, macOS 13.7.8 via OpenCore Legacy Patcher, Xcode 15.2, iPhone SE 2nd gen on iOS 27.0, updated 29 Dec 2026 for 2.0.2)

| Feature | Status |
|---|---|
| Live iPhone screen in a window (USB) | **Works.** The picture appears 4–9 s after you pick the cable, at 750×1334 and about 60 frames a second. |
| Live iPhone screen over Wi-Fi (2.0) | **Works** (15 Dec 2026). The picture appears 2–3 s after you pick Wi-Fi, at 750×1334 and 55–60 frames a second with no dropped frames, decoded in hardware, using about 9% of the CPU with the window in front. |
| Click / drag / trackpad / buttons -> iPhone | **Works** with either engine (see "How control works"). In the app, Native (the default) was ready 0.3 s after the picture, Python 6 s. Native needs no setup. Over Wi-Fi, control works too, always with Native. |
| Welcome screen: cable or Wi-Fi, engine | **Works.** Shown on first launch. Cable or Wi-Fi is asked again each time Mirrorcord opens; the engine can be switched any time in Device > Control Engine. |
| Wi-Fi first-time setup (the cable once, then Turn On Wi-Fi) | Built. Since 2.0.2 the window leads through it while the cable is in: Trust, Developer Mode, **Turn On Wi-Fi**. It also says when the iPhone's iOS is too old. Tested with simulated iPhones, not yet with one that had never been plugged into the Mac. |
| Pinch to zoom from the trackpad | Built, Native engine. |
| Typing | Works for plain English letters, digits and symbols. Since 2.0.2, accents typed on the Mac (⌥E then E for é), its Caps Lock, and emoji from Edit > Emoji & Symbols come out right too, and ⌘V pastes any text straight into the text field. The Python engine types again (2.0.0 and 2.0.1 had a bug there). These 2.0.2 changes are tested with simulated iPhones only so far. |
| Loading Apple's developer tools onto the iPhone (first time, or after an iOS update) | Built into the app. Every step has a time limit, and Mirrorcord tries once more by itself. Since 2.0.2, over the cable with the Native engine, it says when it's still loading, and what went wrong if it fails. Tested on the phone up to Apple's signature; the final load is tested only with the Python engine and with a simulated iPhone so far. |
| iPhone sound on the Mac, mute | Works |
| Rotation, keep-on-top, screenshot to Desktop | Built. Touches in **landscape** work on an iPad Pro 11-inch, both ways round; not yet tested on an iPhone. |
| iPad | Touch, the window's shape, the App Switcher, and the real time, date and battery **work** on an iPad Pro 11-inch (iPadOS 26.7.5) over the cable. So do turning it and swipes from its top edge, since 2.0.2. Wi-Fi (iPadOS 27 or later) isn't tested on an iPad yet. |
| Signature | Its own self-signed certificate (no personal name), not notarized. macOS keeps the Camera and Microphone permission across updates from 1.2.2 on. See "Install" for how to open it the first time. |

I test on the one iPhone and one Mac above. Other people have reported it working with an iPhone 15 Pro Max (cable,
Wi-Fi and control), an iPhone 14 Pro Max (picture and control), an iPhone 15 (picture and sound) and an iPad Pro
11-inch, on macOS 14 and 26, some of them on a Hackintosh. If you try it on yours, please
[say how it went](https://github.com/az-13/mirrorcord/discussions/1), whether it worked or not.

## Install

1. Download the **Mirrorcord .dmg** file from the [latest release](https://github.com/az-13/mirrorcord/releases/latest),
   open it, and drag **Mirrorcord** into **Applications**.
2. The app isn't notarized by Apple, so macOS blocks the first open. On any version (13, 14, 15 or later), open
   Mirrorcord once. When macOS says it can't be opened, close that message (not Move to Trash). Then go to
   System Settings > Privacy & Security, scroll down, click **Open Anyway** and confirm. You only do this once.
   - Shortcut that sometimes works on macOS 13 and 14: right-click Mirrorcord in Applications and choose **Open**.
3. On the cable, the picture works straight away: it's the iPhone's own screen-recording feed, which needs no extra
   setup on the phone. For Wi-Fi, see [Wi-Fi](#wi-fi).
4. The first time, a short welcome screen asks whether to connect with the cable or over Wi-Fi, and lets you pick a
   control engine. Both start with the cable; if you pick Wi-Fi, Mirrorcord leads you through the setup. Keep
   **Native** (recommended): nothing to install, no Terminal, no Python. Control does need the iPhone's
   **Developer Mode**, because the input services it uses are part of Apple's
   developer image, and the iPhone only loads that image with Developer Mode on. If it's off, Mirrorcord
   unhides the switch and shows you where to turn it on. Control needs iOS 17.4 or later.

Prefer to build it yourself? See "Building".

## Using it

Each time it opens, Mirrorcord asks **Cable or Wi-Fi?** with your last choice ready, so Return is enough. Switch
any time in Device > Connect With Cable / Connect Over Wi-Fi.

**With the cable:**

1. The first time, the welcome screen shows these steps, and macOS asks for **Camera** and **Microphone** access.
   Click OK. macOS treats a USB iPhone's screen like a camera and its sound like a microphone. Nothing is recorded
   or sent anywhere.
2. Plug the iPhone in with a USB cable, unlock it, and tap **Trust** if it asks.
3. The screen appears in a few seconds. Viewing works without any setup.

**Over Wi-Fi:** after the one-time setup in [Wi-Fi](#wi-fi), keep the iPhone unlocked and on the same Wi-Fi network
as the Mac. The screen appears in 2–3 seconds.

**Control:** it's on from the start. When Mirrorcord says **Control ready**, click, swipe and type.
Device > Control iPhone (⌘K) turns it off and on. The very first time, after an iOS update, and on iOS 17–26 after
every restart of the iPhone, getting ready takes a few seconds longer while Mirrorcord loads Apple's developer tools
onto the phone (a 17 MB download, normally only the first time).

<img src="docs/window.png" alt="The Mirrorcord window with the iPhone Calculator, and above it the bar with the window's buttons, Home, App Switcher and iPhone Size" width="300" align="right">

Controls:

- **Click** = tap. **Hold** the mouse button = long press. **Right-click** = long press.
- **Drag** = swipe, live, as you move.
- **Two fingers on the trackpad** = swipe, live, in the same direction your fingers move. For example, fingers down on the
  Home Screen opens Search. This doesn't depend on your Mac's "natural scrolling" setting. A mouse wheel follows that
  setting, like any Mac app.
- **Pinch** on the trackpad = pinch on the iPhone, centred on the pointer, so photos and maps zoom. A two-finger
  double-tap sends a double tap. (Native engine.)
- **Typing**: tap a text field on the iPhone first, then type. ⌘V pastes the text on the Mac's clipboard there, in any
  language. It goes through the iPhone's clipboard and replaces what was on it, and so do accents, emoji and symbols
  typed with Option. While you type, the iPhone shows that its screen is being shared, and its camera and
  microphone pause (iOS needs a screen stream for the keyboard). Mirrorcord ends it 20 s after your last key, or when
  you quit.
- **Moving the window**: drag it by the bar above the phone. The whole picture belongs to the phone, so a pull from its
  top edge works as it does on the phone itself: it opens Notification Center, for example.
- **Window > Show Clicks** draws a circle where you click. It is off unless you turn it on.
- **Device > Show Latency…** shows measured times.

Move the pointer to the top of the phone to show the bar above it, with the window's red, yellow and green buttons,
Home, App Switcher and iPhone Size (makes the picture as big as the phone in your hand). It hides a second after the
pointer leaves; View > Always Show Toolbar keeps it there. Everything else is in the menu bar: volume, lock, sound,
and cable or Wi-Fi in **Device**, screenshots in **File**, Keep on Top in **Window**.

A hand button joins the bar only while control isn't working. Point at it to see why:

- grey: control is off. Click the hand to turn it on
- orange: waiting for the phone, or something went wrong and Mirrorcord is trying again
- yellow: connecting
- red: control can't work, for example because the iPhone's iOS is older than 17.4

<br clear="right">

Shortcuts: Home ⌘1 · App Switcher ⌘2 · Spotlight ⌘3 · Control Center ⌘4 · Zoom ⌘+ / ⌘- · Actual Size ⌘0 ·
iPhone Size ⌘9 · Volume ⌘↑ / ⌘↓ · Lock ⌘L · Screenshot ⌘S · Paste to iPhone ⌘V · Control on/off ⌘K ·
Reconnect ⌘R · Keep on Top ⌥⌘T.

**Updates and feedback.** Mirrorcord checks GitHub for a newer version once a day and asks before downloading
anything (Mirrorcord > Check for Updates… checks right away). It only reads the public release list: GitHub sees
the Mirrorcord version and, like any web request, your IP address, and nothing about your Mac or iPhone. To turn the daily check off:
`defaults write io.github.az-13.Mirrorcord checkForUpdates -bool NO`. **Help > Send Feedback…** opens the
[how did it go?](https://github.com/az-13/mirrorcord/discussions/1) thread, and **Help > Report a Problem…** opens
the bug report form.

**The time and battery.** Whenever its screen is captured over USB (QuickTime Player too), iOS draws a tidy "demo"
status bar: 9:41, full battery. Nothing on the Mac can switch that off, so Mirrorcord paints over it. It reads the
phone's real clock and battery over USB (the same paired connection Finder uses; no Developer Mode needed) and redraws
them into each frame before it is shown, copying iOS's own font weight and battery shape from the 9:41 it replaces.
It costs about 5% of one CPU core and no delay. Signal and Wi-Fi stay at full bars: the iPhone doesn't share those
over USB. The big clock on the Lock Screen and in Notification Center keeps iOS's 9:41 and 9 January over USB: it stands
right on the wallpaper, in a font and colour of your choice, so it can't be repainted cleanly.
Window > Show Real Time and Battery switches back to iOS's 9:41 in the status bar. Some iPhones don't tell the Mac whether they use
24-hour time, and none say whether the battery percentage is on: set both in Window > iPhone Status Bar. On an iPad,
Mirrorcord also puts the date back; if the time or date comes out wrong there, set it in Window > iPad Status Bar. Over Wi-Fi the iPhone sends its real
status bar itself, signal included, so the time and battery aren't repainted. On iPhones with a Home button,
Mirrorcord only takes out the blue-purple bar iOS shows while the screen is shared.

Limits:

- The iPhone must stay **unlocked**. Mirrorcord can lock it, but it never enters your passcode.
- Secure screens (passcode entry, Apple Pay, some banking or password fields) may ignore remote touches or typing.
  That is iOS protecting you.
- For control, Developer Mode must stay on (Settings > Privacy & Security > Developer Mode). The cable's picture
  works without it; Wi-Fi needs it for the picture too. Control needs iOS 17.4 or later, Wi-Fi iOS 27 or later.
- Over Wi-Fi, the iPhone and the Mac must be on the same network, and the iPhone shows that its screen is being
  shared. iPhone sound comes over the cable only.

## Delay (measured 6 Dec 2026 on the setup above)

| Step | Time |
|---|---|
| Your click reaches the iPhone | 2–8 ms |
| Letting go of a click -> the iPhone's changed picture reaches Mirrorcord | median about 125 ms (12 clicks; 85–200 ms, rarely up to 450 ms) |
| Mirrorcord receives a frame -> it is on the Mac's screen | median about 12 ms, one screen refresh (measured by watching the screen) |
| How old each video frame is when it reaches the Mac, by the feed's own timestamps | 10–60 ms, at 30–60 frames/s |

So nearly all of the delay is on the iPhone's side: the app reacting to the tap and starting its animation, then iOS's
own screen-recording feed (the same one QuickTime Player uses). The Mac adds about one screen refresh. Checked:

- **Drawing:** Mirrorcord draws each frame itself as soon as it arrives (`AVSampleBufferDisplayLayer`, "display
  immediately"), which measured about 12 ms from arrival to screen. The older preview-layer path is still there and
  uses about the same CPU (13–15% on this Mac):
  `defaults write io.github.az-13.Mirrorcord directDisplay -bool NO` switches to it, live.
  `defaults delete io.github.az-13.Mirrorcord directDisplay` switches back.
- **Frame rate:** the feed offers no frame-rate setting. It sends up to about 60 frames/s when the screen moves.
- **Sound:** the picture delay was the same with the iPhone sound on or off. Muting removes the sound path completely.
- **How it's timed:** the clock starts when you **release** the click, because most iPhone buttons act on release. A
  change only counts when a clear part of the picture changes, not the small shimmer of video compression.
  Device > Show Latency… shows the numbers.
- An earlier run timed from the moment the button was pressed, with a simpler change detector: median about 165 ms.

**Over Wi-Fi** (Dec 2026, same Mac and iPhone), the picture is a different stream, the one Xcode uses: letting go
of a click -> the changed picture on the Mac took 30–70 ms in the taps measured. With the Mac's AirDrop radio paused
(see [Wi-Fi](#wi-fi)), frames reach the Mac about 42 ms after the iPhone captures them (median; 50 ms for the slowest
5%), with no hiccups. With the radio on, the median is about 53 ms, but about twice a second a frame is late: the
slowest 5% take 250–300 ms, up to about 575 ms.

## Wi-Fi

New in 2.0, for iPhones on **iOS 27 or later**. Pick **Wi-Fi** when Mirrorcord asks, and it shows and controls the
iPhone over your network, no cable.

**Setting it up, once:**

1. Pick **Wi-Fi**, or choose Device > Connect Over Wi-Fi. Plug the iPhone into the Mac, unlock it, and tap **Trust** if
   it asks. This is the same pairing Finder uses; Mirrorcord needs it to recognise the iPhone over Wi-Fi later.
2. Turn on **Developer Mode** on the iPhone. If it's off, Mirrorcord shows you how. The iPhone restarts; unlock it and
   tap **Turn On**.
3. Keep the cable in. If Mirrorcord shows **Turn On Wi-Fi**, click it. That
   turns on the iPhone's "Show this iPhone when on Wi-Fi", the same switch as in Finder. Mirrorcord only changes it
   when you click.
4. Unplug the cable. From then on, the iPhone shows up whenever it's unlocked and on the same Wi-Fi network as the
   Mac. Plugging it in to charge is fine: Mirrorcord stays on Wi-Fi until you pick the cable.

<p align="center">
  <img src="docs/setup.gif" alt="Two Mirrorcord recordings side by side: the same sum clicked on the iPhone's Calculator, over the USB cable on the left and over Wi-Fi on the right" width="740">
</p>

<p align="center"><sub>The same sum over the cable (left) and over Wi-Fi (right): two recordings put side by side, not a speed test.
The iPhone's real status bar, which Wi-Fi shows, was covered with iOS's 9:41 one for privacy.</sub></p>

Wi-Fi needs **Developer Mode** on the iPhone, for the picture as well as control, because the Wi-Fi picture comes from
the developer services Xcode uses. Mirrorcord loads Apple's developer disk image over Wi-Fi when it's missing. On
macOS 15 or later, click Allow if macOS asks whether Mirrorcord may find devices on your local network. Nothing
leaves your network. Wi-Fi doesn't need Camera access, not even for the setup; the
cable's picture does.

**A smoother picture: the AirDrop radio.** A Mac's AirDrop radio (`awdl0`) borrows the Wi-Fi card for a moment about
twice a second, which shows as a stutter (measured: 2.3 hiccups a second with it on, none with it off). The first time
you mirror over Wi-Fi, Mirrorcord offers to pause it while you mirror. If you agree, macOS asks for your password
once, and Mirrorcord adds a rule, `/etc/sudoers.d/mirrorcord-airdrop-radio`, that lets your account run exactly
`ifconfig awdl0 down` and `ifconfig awdl0 up` without a password. The radio then stays off until you quit
Mirrorcord, even if you switch to the cable (after a crash, until the next launch or a restart). AirDrop and Handoff
pause while it's off.
Device > Pause AirDrop Radio on Wi-Fi turns this on or off, and `sudo rm /etc/sudoers.d/mirrorcord-airdrop-radio`
removes the rule.

**How it works.** Mirrorcord finds the iPhone with Bonjour (`_apple-mobdev2._tcp`), opens the same paired, encrypted
lockdown connection as over USB, answers the heartbeat the iPhone expects over Wi-Fi, and starts the developer
tunnel. Through that tunnel the iPhone's display service sends its screen as **H.264**. Mirrorcord asks for H.264 on
purpose: every Mac decodes it in hardware, while HEVC isn't hardware-decoded on older Intel Macs. VideoToolbox
decodes it. Touches, keys and buttons go through the same tunnel, always with the Native engine. Sound isn't sent
over Wi-Fi. The prototype and measurements behind it are in `tools/wifi-test`.

## How control works

Since version 1.1, the default Native engine is built into the app in Swift. It talks to the iPhone the way Xcode does:

1. it opens an encrypted connection to the iPhone through macOS's own iPhone service (`usbmuxd`), using the pairing
   you made when you tapped **Trust**;
2. it starts the iPhone's developer tunnel over USB (or Wi-Fi), inside the app: no `sudo`, no network settings, no
   extra process;
3. it connects to the iPhone's own developer input services, the ones Xcode uses, from Apple's developer disk image:
   - `com.apple.coredevice.hid.indigo` for touches and buttons
   - a virtual keyboard for typing
   - the pasteboard service for ⌘V

Nothing is installed on the phone except **Apple's developer disk image**, the same one Xcode loads. On iOS 27 it
stays on the phone, through restarts, until the next iOS update; on iOS 17–26 iOS removes it at every restart.
Whenever it's missing, Mirrorcord loads it again by itself when it connects. It downloads the image once (about
17 MB) from the public mirror at github.com/doronz88/DeveloperDiskImage, checks every file against that mirror's
SHA-384 list, keeps it in `~/Library/Application Support/Mirrorcord/DeveloperDiskImage`, and asks Apple's signing
server to personalize it for your phone, as Xcode does.

**Two engines.** Device > Control Engine, or the welcome screen, picks which code talks to the iPhone:

- **Native** (default): the Swift code above, inside the app. Over Wi-Fi, control always uses Native.
- **Python**: `helper/mirrorcord_helper.py`, a small program built on
  [pymobiledevice3](https://github.com/doronz88/pymobiledevice3), which Mirrorcord 1.0 used. Choosing it the first
  time offers a one-time setup: Mirrorcord runs its bundled `scripts/install-helper.sh`, which uses the Mac's Python
  3.9 or later if there is one, otherwise downloads its own Python 3.13 (about 25 MB, from
  [python-build-standalone](https://github.com/astral-sh/python-build-standalone), checked against a pinned SHA-256),
  then installs `pymobiledevice3==11.70.0` from PyPI (about 200 MB) into
  `~/Library/Application Support/Mirrorcord/helper`. Delete that folder to remove it.

Both use the same iPhone services and the same developer disk image, so taps, swipes and buttons feel the same once
running. Pinch to zoom needs Native. Measured 8 Dec 2026 with version 1 on the setup above, same phone, same cable:

| | Native | Python |
|---|---|---|
| Control ready after you turn it on | 0.20–0.22 s | 1.5–1.6 s |
| First key typed (opens the keyboard) | 0.25–0.35 s | 1.3–1.4 s |
| Each further key | about 50 ms | about 50 ms |
| Memory | about 5 MB | about 74 MB |
| Setup | none | one-time, about 200 MB |

**Developer Mode.** iOS hides the Developer Mode switch until a developer tool has talked to the phone. With the
cable, if it's off, Mirrorcord unhides the switch and shows how to turn it on: Settings > Privacy & Security >
Developer Mode, then restart the phone. It connects by itself afterwards.

From a source build, the Python engine uses `helper/.venv` in the project folder if it exists:
`MIRRORCORD_HELPER_DIR="$PWD/helper" bash scripts/install-helper.sh` sets it up.

**Optional, WebDriverAgent instead.** Mirrorcord can also drive Appium's WebDriverAgent if you install
it on the phone yourself: `defaults write io.github.az-13.Mirrorcord wdaURL usb`, or an `http://` address for your
own forwarding. To go back, run `defaults delete io.github.az-13.Mirrorcord wdaURL`. WebDriverAgent
can't be installed on iOS 27 with this Mac's Xcode 15.2.

## Building

```bash
scripts/build.sh
```

This regenerates the Xcode project from `project.yml` with XcodeGen, builds Release and signs it. The result is
`build/Mirrorcord.app`. You can also open `Mirrorcord.xcodeproj` in Xcode 15.2.

**Signing:** macOS remembers the Camera and Microphone permission per signature. Run `scripts/make-signing-cert.sh`
once: it makes a self-signed certificate called "Mirrorcord" in a keychain of its own, and `scripts/build.sh` signs
with it from then on, so a rebuilt app keeps its permissions. It holds no personal details and Apple never sees it.
Without it the script signs ad-hoc, and macOS asks again after every rebuild. `SIGN_IDENTITY="-"` forces ad-hoc;
`SIGN_IDENTITY="<certificate name>"` uses a certificate from your login keychain. The script never picks your own
Apple certificates by itself, since those carry your name into the app.

```bash
scripts/make-dmg.sh
```

This packs `build/Mirrorcord.app` into the installer disk image, `build/Mirrorcord-<version>.dmg`. It includes the
drag-to-Applications background drawn by `scripts/dmg_background.swift`. Finder arranges the window, so the first
time macOS asks whether your terminal may control Finder.

```bash
tools/selftest.sh
```

This runs 16 checks of the control code without an iPhone: gesture maths, the exact requests sent, recovery when a
session expires, the USB link to macOS's iPhone service, and the port forwarder. The native code has its own checks:
`tools/nativetouch` (see the top of `tools/nativetouch/main.swift`).

## How it works

- **Video:** `Mirrorcord/ScreenCapture.swift` turns on CoreMediaIO's "allow screen capture devices" setting. The
  iPhone then appears as an `AVCaptureDevice` (model "iOS Device"). An `AVCaptureSession` hands each frame to
  `Mirrorcord/DirectVideo.swift`, which shows it at once with `AVSampleBufferDisplayLayer` (an
  `AVCaptureVideoPreviewLayer` stays available as an option). Sound plays through `AVCaptureAudioPreviewOutput`.
  Frames are requested as
  `420v`: the iPhone's "native" format is a muxed audio+video stream (`muxx`), and asking for it gives no frames.
  Every 10 s the log records frame rate, frame age and dropped frames.
- **Status bar:** `Mirrorcord/StatusBarPainter.swift` finds iOS's demo time and battery in each frame, erases them,
  and draws the real ones from `Mirrorcord/DeviceInfo.swift` (lockdown values: clock, time zone, battery).
  `Mirrorcord/DeviceModels.swift` says where each iPhone and iPad keeps its status bar.
- **Welcome screen:** `Mirrorcord/Onboarding.swift`. **Cable or Wi-Fi:** `Mirrorcord/ConnectionChoice.swift` (the
  choice and its card); `Mirrorcord/MirrorWindowController.swift` starts the one picked.
- **Wi-Fi:** `Mirrorcord/Wireless/`
  - `WiFiFinder.swift` finds the iPhone with Bonjour and opens lockdown over the network.
  - `Heartbeat.swift` answers the iPhone's "Marco" with "Polo"; without it the iPhone closes the tunnel.
  - `WirelessSession.swift` connects, watches the link and reconnects.
  - `WiFiVideo.swift` receives the H.264 stream (RTP over UDP inside the tunnel) and decodes it with VideoToolbox.
  - `AirDropRadio.swift` and `OfferSheet.swift`: the optional AirDrop radio pause and its offer.
- **Control:** `Mirrorcord/Control/`
  - `NativeControl.swift` connects to the phone and sends touches, buttons, keys and the clipboard.
  - `RemoteControl.swift` turns mouse, trackpad and keys into touches, buttons and typing, and tracks the state.
  - `TouchHelper.swift` runs the Python engine and its one-time setup.
  - `Latency.swift` holds the timing stats. Its probe watches incoming frames for the first change after a click.
  - `USBMux.swift`, `PortForwarder.swift` and `WDAClient.swift` are for the optional WebDriverAgent route.
- **The phone link:** `Mirrorcord/Native/`
  - `Lockdown.swift` and `TLSStream.swift`: the paired, encrypted connection through `usbmuxd`.
  - `UserTunnel.swift`: the developer tunnel, with a small TCP stack of its own.
  - `RemoteXPC.swift` and `XPC.swift`: Apple's RemoteXPC messages over HTTP/2.
  - `NativeTouch.swift`, `Keyboard.swift`: touches, buttons, clipboard and the virtual keyboard.
  - `DeveloperImage.swift`: downloads, signs and loads Apple's developer disk image.
- Touch positions are sent as 0–1 on the picture as shown, then turned into the phone's portrait panel coordinates
  using the current rotation.

Logs: `~/Library/Logs/Mirrorcord.log` (also in Console.app, subsystem `io.github.az-13.mirrorcord`).

## Credits

Made by [az-13](https://github.com/az-13). The native control code follows the protocol work published by [pymobiledevice3](https://github.com/doronz88/pymobiledevice3)
(doronz88 and contributors), which 1.0 used directly.

## License

MIT. The app contains no pymobiledevice3 code. The optional Python engine (`helper/`) uses pymobiledevice3
(GPL-3.0-or-later), which its setup downloads separately; the same goes for Python, when setup has to fetch it
(CPython, PSF license, built by python-build-standalone). WebDriverAgent, if you install it, is Appium's and
BSD-licensed.
