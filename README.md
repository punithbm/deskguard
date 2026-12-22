# DeskGuard

A macOS menu bar app that watches your desk while you are away. If someone sits down at your
Mac, covers the camera, unplugs it, or touches the keyboard, DeskGuard sends you a push
notification straight away (with their photo, if you turn that on) and asks them to verify
with Touch ID or the password. If they can't within 15 seconds, it locks the Mac.

<p align="center"><img src="Resources/icon/icon_1024.png" width="160" alt="DeskGuard icon"></p>

- Native Swift (AppKit, AVFoundation, Vision). No dependencies, no server of its own.
- Camera is on only while armed or watching the lock screen.
- Alerts through [ntfy](https://ntfy.sh) (free iOS/Android app, photo attachments) and optionally a
  Slack incoming webhook.
- macOS 14 or later, Apple silicon.

## How it decides it is you

It does not recognise faces. Any person who sits down triggers it, you included. Touch ID,
the login password or Apple Watch approval is the identity check.

1. Someone is seated for 2 s, or stands facing the Mac for 8 s (or types, or covers or
   unplugs the camera). People walking past do not count. "Seated" means about as close as you:
   DeskGuard learns your face size on each camera while you are still at the desk, so people at
   the next desk or across the room are not counted.
2. Your phone gets the alert **immediately** (with their photo, if photos are on).
3. Every screen is covered with "Verify it's you" and the system Touch ID / password prompt.
   After 5 s (so you can verify quietly) it says: "The owner has been alerted. Verify with
   Touch ID within 10 seconds, or this Mac will lock." App switching, Force Quit, logout, the
   Dock and the menu bar are disabled. If any other app comes to the front (Spotlight, a
   notification), the cover comes straight back. It locks if that app still has focus 1.5 s later,
   or if apps come forward three times during one check.
4. Verified: the cover closes and DeskGuard disarms. No second notification is sent.
5. "Lock now", failed attempts or 15 s without verifying: the Mac locks and you get
   "Not verified: Mac locked". Unlocking it later sends nothing (the menu shows the time).

```mermaid
stateDiagram-v2
    Disarmed --> WaitingForLeave: Arm now / idle 1 min
    WaitingForLeave --> Disarmed: input (idle-armed only)
    WaitingForLeave --> Watching: nobody at the desk for 15 s (looking away or down does not count)
    WaitingForLeave --> Watching: no camera picture for 30 s (keyboard only, alert sent)
    Watching --> Watching: camera covered 3 s, another camera sees clearly (switches, note sent)
    Watching --> Verifying: seated 2 s / staring 8 s / every camera covered / unplugged / keyboard (alert sent)
    Verifying --> Disarmed: Touch ID or password (no notification)
    Verifying --> Locked: cancel, failure, another app opened, or 15 s ("not verified" sent)
    Locked --> Disarmed: unlock (no notification)
```

## Arming

- **Automatic:** after 1 minute with no keyboard or trackpad input (1 to 30 minutes in Settings).
  If you are still at the desk, for example reading or looking at your phone, it sees you and
  keeps waiting. Only someone at desk distance counts: other people further back in the room
  do not stop it from starting to watch once you leave.
- **Lock screen:** lock with Ctrl+Cmd+Q when you leave. DeskGuard watches the lock screen and
  alerts if a person, or typing, stays there longer than the grace period.
- **Manual:** menu bar > Arm now.

There is no public macOS API for Apple Watch distance, so "away" means idle time, a manual
arm, or a locked screen. While armed the Mac does not idle-sleep, so alerts can always be sent;
the display still turns off. Closing the lid sleeps the Mac and stops the camera.

## Cameras

With several cameras connected, Automatic tests each one for about 3 seconds and keeps the one
that sees your face best. It tests when a camera is plugged in or removed (if you used the Mac in
the last minute, so you are in view), when DeskGuard starts, and before arming if the cameras
changed since the last test. iPhone Continuity Camera is skipped because the phone moves with
you. You can also pick a camera in Settings.

Calls come first. While another app (Zoom, Meet, FaceTime) uses any camera, DeskGuard does not
auto-arm and does not test cameras. It never opens a camera that is already in use, because that
freezes the other app's picture for a few seconds: if you arm by hand or lock the screen during a
call, it starts using that camera when the call ends. An app that keeps a camera on all day
therefore keeps auto-arm off; the menu says so. A call that starts while DeskGuard is already
watching shares the camera without a glitch.

If DeskGuard gets no picture
within 30 s of arming (camera permission off, or a camera that will not open), it sends one
"Camera unavailable" alert and watches the keyboard and trackpad only: any use asks for Touch
ID and locks without it. Normal watching resumes when the camera comes back.

## Download

Get `DeskGuard-<version>.dmg` from [Releases](https://github.com/punithbm/deskguard/releases),
open it and drag DeskGuard into Applications.

The app is not notarized (that needs a paid Apple Developer ID), so the first time you open it
macOS says it cannot verify the developer. Click Done, then go to System Settings > Privacy &
Security, scroll down and click **Open Anyway** next to DeskGuard. Only once. If you prefer, build it
yourself from source as below; the `.sha256` file next to the DMG lets you check the download.

## Build from source

Requires the Xcode Command Line Tools (`xcode-select --install`).

```
./build.sh install     # build, copy to /Applications, start
./test.sh              # state machine tests
./release.sh           # ad-hoc signed DMG for distribution in build/
```

On first arm, macOS asks for camera access. Turn on **Open at login** in the menu bar menu.

`build.sh` signs with the first Apple Development or Developer ID identity in your keychain
(or `SIGN_ID`), with the hardened runtime and only the camera entitlement. Without an identity it
signs ad-hoc, and macOS asks for camera access again after every rebuild.

Command Line Tools 26.x ship a duplicate `SwiftBridging` modulemap that breaks Swift builds. The
scripts hide it with a compiler VFS overlay (`toolchain-fix/`). No system files are changed.

## Phone alerts

[ntfy](https://ntfy.sh) is a free, open source push notification app. No account needed.

1. Install ntfy on your phone: [iPhone (App Store)](https://apps.apple.com/app/ntfy/id1625396347) or [Android (Google Play)](https://play.google.com/store/apps/details?id=io.heckel.ntfy).
2. DeskGuard menu bar icon > **Settings…** > **Generate** a topic > **Save**.
3. In the ntfy app, tap **+** and subscribe to that exact topic on `ntfy.sh` ("Use another
   server" off). Allow notifications when the app asks.
4. Optional: **Attach photo to alerts** in the menu bar menu, or Settings > Privacy (off by
   default).
5. **Save and send test alert.** With photos on, it includes a live camera photo.

The topic works like a password: anyone who knows it can read your alerts, so keep it out of
screenshots and screen recordings. Alerts are not end-to-end encrypted: on ntfy.sh, photos are
kept for about 12 hours at a private link that the ntfy.sh operator can see. That is why photos
are opt-in. For full control, self-host ntfy and set the server and an access token. A Slack
incoming webhook can be added for text alerts.

Failed sends wait for the network and retry for about 15 minutes.

Alerts use ntfy priorities so the important ones stand out: "someone is at your Mac" is high
(sound), "not verified, Mac locked" is urgent. A successful Touch ID check, or unlocking after an
alert, sends nothing (it shows in the menu and the log), so coming back to your own desk means one
notification, not two.

## Security model

| Threat | Handling |
|---|---|
| Person sits at the unlocked Mac | After 2 s seated: alert (photo if enabled), Touch ID/password check, lock after 15 s without it |
| Someone standing and staring | Facing the Mac from nearby for 8 s (70% of frames): same alert and check |
| People walking past | Ignored: side-on, at the frame edge, across the room, or facing it only briefly |
| Typing out of camera view | Any keyboard or trackpad input while watching: alert, verify, lock |
| No camera picture (permission off, camera busy or broken) | After 30 s: "Camera unavailable" alert, then keyboard and trackpad only; normal watching resumes when the camera returns |
| Camera covered | Switches to another connected camera (never the iPhone) and keeps watching; if every camera is covered or shows nothing within 7 s: alert, verify, lock |
| Camera unplugged | Alert, verify, lock; covered at arming time sends a warning |
| Quitting DeskGuard while armed | Sends an alert before exiting; during the Touch ID check it locks first |
| Lock call fails | Verified after 2 s, falls back to display sleep; the alert was already sent |
| Using the Mac during the 15 s check | Cover on every display above other apps' always-on-top windows; app switching, Force Quit, logout, Dock and menu bar disabled; any other app coming forward, or quitting DeskGuard, locks at once |
| Lights turned off while away | Not treated as a covered camera: a dark room still has structure, and a room that goes black when the display turns off is not "covered" |
| Faked "screen locked" or "screen unlocked" notification | Ignored unless the window server confirms the session is locked or unlocked |
| Other apps borrowing the camera permission | Hardened runtime blocks library injection; diagnostics are compiled out of normal builds |
| Redirected alerts | Topic, token, server and Slack webhook are in the Keychain; redirects are refused; HTTPS only |

Limits: during the verification window (15 s, adjustable) the session is unlocked behind the
cover; the cover blocks normal use but is not the lock screen. The first minute or so after
you walk away (1 minute idle, then 15 s out of view) is unprotected unless you arm or lock.
It detects a person, not you. In a very dark room the camera may not see a face at
all; keyboard and trackpad use still trigger. Software running as your user can still stop
DeskGuard (for example `kill -9`); it is a physical-access deterrent, not malware protection.

## Troubleshooting

Everything DeskGuard does is logged to `~/Library/Logs/DeskGuard.log` (arming, triggers, locks,
unlocks, alert delivery, camera choice), with no secrets in it. Useful lines:

- `trigger frame:` the face size and which check fired, for a false alarm.
- `still waiting for you to leave:` what keeps it from watching, if it never seems to arm.

`SELFTEST=1 ./build.sh` builds a diagnostics version that accepts
`--selftest --out <file> [--probe] [--topic <t>] [--seconds <n>] [--verifytest]`: detection
rates and face sizes, camera ranking, an ntfy round trip, and the Touch ID cover without
locking. Do not use it as your installed copy.

## Code layout

| File | Role |
|---|---|
| `GuardCore.swift` | State machine, no I/O. Fully covered by `Tests/main.swift` |
| `AppDelegate.swift` | Wires the core to the camera, idle timer, lock events and menu bar |
| `CameraMonitor.swift`, `Cameras.swift` | Capture, Vision person and covered-lens detection, camera ranking |
| `Verification.swift` | Full-screen cover and the Touch ID / password prompt |
| `Notifier.swift` | ntfy and Slack delivery with retries |
| `Settings.swift` | Preferences, Keychain, settings window |
| `System.swift`, `EventLog.swift` | Lock, idle time, sleep assertion, speech, log |
| `SelfTest.swift` | Diagnostics, only compiled into `SELFTEST=1` builds |

Swift 5 language mode; strict concurrency checking is not enabled yet.

## Battery

The camera is on only while armed (you are away, or the screen is locked with lock-screen
watching on). While it is on:

- The camera sensor runs at 5 frames a second instead of 30.
- Frames are analysed once a second when nothing is in view, 3 a second when someone is.
- Face detection runs on the Neural Engine; body detection only runs when no face is found.
- Measured: about 8% of one CPU core while analysing 3 frames a second.

The Mac is kept from idle sleep while armed, so alerts can still go out; the display still
turns off. That, plus the camera itself, is most of the battery cost. Disarmed, DeskGuard uses
no camera and next to no CPU. To save battery on the go, turn off auto-arm and arm by hand.

## Use it responsibly

DeskGuard photographs whoever sits at your Mac. Use it on your own Mac, and tell the people you
share a home or office with. Recording people without notice is restricted in some places and
workplaces; check what applies to you. It is a deterrent and an alarm, not a replacement for
locking your Mac (Ctrl+Cmd+Q) when you leave it somewhere public.

## Contributing and AI agents

Start with [AGENTS.md](AGENTS.md): commands, code layout, the security rules a change must keep,
and how to add a trigger. `CLAUDE.md` and `llms.txt` point agents to the same place.

## License

MIT. See [LICENSE](LICENSE).
