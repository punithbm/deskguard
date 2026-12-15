# DeskGuard

A macOS menu bar app that watches your desk while you are away. If someone sits down at your
Mac, covers the camera, unplugs it, or touches the keyboard, DeskGuard locks the screen at once
and, unless you unlock within a grace period, sends a push notification with their photo to
your phone.

<p align="center"><img src="Resources/icon/icon_1024.png" width="160" alt="DeskGuard icon"></p>

- Native Swift (AppKit, AVFoundation, Vision). No dependencies, no server of its own.
- Camera is on only while armed or watching the lock screen.
- Alerts through [ntfy](https://ntfy.sh) (free iOS/Android app, photo attachments) and optionally a
  Slack incoming webhook.
- macOS 14 or later, Apple silicon.

## How it decides it is you

It does not recognise faces. Any person who sits down makes it lock the Mac, you included.
Your unlock is the identity check: Touch ID, password or Apple Watch.

- At the lock it says "This Mac is protected. Unlock within 10 seconds or the owner will be alerted."
- Unlock within the grace period (default 10 s, up to 60): nothing is sent, DeskGuard disarms.
- Nobody unlocks in time: the alert goes out with the photo taken when they sat down.
- Someone unlocks after an alert: a follow-up "Mac unlocked after an alert" is sent.

```mermaid
stateDiagram-v2
    Disarmed --> WaitingForLeave: Arm now / idle 2 min
    WaitingForLeave --> Disarmed: input (idle-armed only)
    WaitingForLeave --> Watching: nobody in frame for 3 s
    Watching --> Alarm: someone seated 2 s / camera covered 3 s / camera unplugged / keyboard or trackpad
    Alarm --> Disarmed: unlock within grace (no alert)
    Alarm --> Alerted: grace expires (photo to phone, spoken warning)
    Alerted --> Disarmed: unlock (follow-up alert)
```

## Arming

- **Automatic:** after 2 minutes with no keyboard or trackpad input (1 to 30 minutes in Settings).
  If you are still at the desk, for example reading, it sees you and keeps waiting.
- **Lock screen:** lock with Ctrl+Cmd+Q when you leave. DeskGuard watches the lock screen and
  alerts if a person, or typing, stays there longer than the grace period.
- **Manual:** menu bar > Arm now.

There is no public macOS API for Apple Watch distance, so "away" means idle time, a manual
arm, or a locked screen. While armed the Mac does not idle-sleep, so alerts can always be sent;
the display still turns off. Closing the lid sleeps the Mac and stops the camera.

## Cameras

With several cameras connected, Automatic tests each one when you press Arm now (you are at
the desk at that moment) and keeps the one that sees your face best. It tests again when
cameras are plugged in or out. iPhone Continuity Camera is skipped because the phone moves
with you. You can also pick a camera in Settings.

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

1. Install **ntfy** on your phone.
2. DeskGuard > Settings > **Generate** a topic > Save.
3. In the ntfy app, subscribe to that exact topic on `ntfy.sh` ("Use another server" off).
4. **Save and send test alert.** It includes a live camera photo.

The topic works like a password: anyone who knows it can read your alerts. Photos pass through
ntfy.sh and are cached there for about 12 hours. For full privacy, self-host ntfy and set the
server and an access token. A Slack incoming webhook can be added for text alerts.

Failed sends wait for the network and retry for about 15 minutes.

## Security model

| Threat | Handling |
|---|---|
| Person sits at the unlocked Mac | Locks after 2 s seated (facing the screen, centred), alert after grace period |
| People walking past | Ignored: side-on, at the frame edge, or there for under 2 s |
| Typing out of camera view | Any keyboard or trackpad input while watching locks |
| Camera covered or unplugged | Locks and alerts; covered at arming time sends a warning |
| Quitting DeskGuard while armed | Sends an alert (and any pending one) before exiting |
| Lock call fails | Verified after 2 s, falls back to display sleep, alert still sent |
| Faked "screen unlocked" notification | Ignored unless the window server reports the session unlocked |
| Other apps borrowing the camera permission | Hardened runtime blocks library injection; diagnostics are compiled out of normal builds |
| Redirected alerts | Topic, token, server and Slack webhook are in the Keychain; redirects are refused; HTTPS only |

Limits: the first minutes after you walk away (before auto-arm) are unprotected unless you arm
or lock. It detects a person, not you. Lights switched off while you are away can look like a
covered camera. Software running as your user can still stop DeskGuard (for example `kill -9`);
it is a physical-access deterrent, not malware protection.

## Troubleshooting

Everything DeskGuard does is logged to `~/Library/Logs/DeskGuard.log` (arming, triggers, locks,
unlocks, alert delivery), with no secrets in it.

`SELFTEST=1 ./build.sh` builds a diagnostics version that accepts
`--selftest --out <file> [--probe] [--topic <t>]`: camera detection rate, camera ranking and an
ntfy round trip. Do not use it as your installed copy.

## Code layout

| File | Role |
|---|---|
| `GuardCore.swift` | State machine, no I/O. Fully covered by `Tests/main.swift` |
| `AppDelegate.swift` | Wires the core to the camera, idle timer, lock events and menu bar |
| `CameraMonitor.swift`, `Cameras.swift` | Capture, Vision person and covered-lens detection, camera ranking |
| `Notifier.swift` | ntfy and Slack delivery with retries |
| `Settings.swift` | Preferences, Keychain, settings window |
| `System.swift`, `EventLog.swift` | Lock, idle time, sleep assertion, log |

Swift 5 language mode; strict concurrency checking is not enabled yet.

## License

MIT. See [LICENSE](LICENSE).
