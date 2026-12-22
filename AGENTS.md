# AGENTS.md

Guide for AI coding agents (and humans) working on DeskGuard. Read this before changing code.

## What it is

A native macOS menu bar app (Swift, AppKit + SwiftUI, AVFoundation, Vision, LocalAuthentication).
While the owner is away it watches the webcam. When someone sits down, stares at the Mac, types,
or covers or unplugs the camera, it alerts the owner's phone (ntfy; photo only if the owner opted
in) at once, covers every screen with a Touch ID / password check, and locks the Mac if that check
fails or times out.

No dependencies, no package manager, nothing to host (alerts go through ntfy.sh or a self-hosted
ntfy). macOS 14+, Apple silicon.

## Commands

```
./test.sh                  # state machine scenario tests (fast; run after every change)
./build.sh                 # build build/DeskGuard.app
./build.sh install         # build, copy to /Applications, restart it
SELFTEST=1 ./build.sh      # diagnostics build (--selftest flags); never install or release it
./release.sh               # ad-hoc signed DMG in build/ for GitHub releases
```

There is no Xcode project and no SwiftPM manifest: `swiftc` compiles `Sources/DeskGuard/*.swift`
directly. SwiftPM does not work with the Command Line Tools 26.x on this setup.

`toolchain-fix/` works around a Command Line Tools 26.x bug (duplicate `SwiftBridging`
modulemap) with a compiler VFS overlay. `build.sh` and `test.sh` source it; keep doing so. Scripts
are bash (`BASH_SOURCE` is used); run them with bash, not by sourcing them in zsh.

## Layout

| Path | Role |
|---|---|
| `Sources/DeskGuard/GuardCore.swift` | The state machine. Pure: no I/O, no clocks, no UI. Inputs are frames, idle time, lock events; output is `[GuardAction]`. |
| `Sources/DeskGuard/AppDelegate.swift` | Performs `GuardAction`s: camera, lock, alerts, speech, verification cover, menu bar. |
| `Sources/DeskGuard/CameraMonitor.swift` | Capture and per-frame analysis (`FrameSample`: person, seated, looking, present, blocked, faceWidth). |
| `Sources/DeskGuard/Cameras.swift` | Camera discovery, fallback order, "best view" probe. |
| `Sources/DeskGuard/CameraUse.swift` | Is any process capturing from a camera (CoreMediaIO; does not open it). |
| `Sources/DeskGuard/Verification.swift` | Full-screen cover + LocalAuthentication prompt. |
| `Sources/DeskGuard/Notifier.swift` | ntfy / Slack delivery, retries, no redirects. |
| `Sources/DeskGuard/Settings.swift` | UserDefaults (non-secret) + Keychain (secrets), settings window. |
| `Sources/DeskGuard/System.swift` | Screen lock, real lock state, idle time, sleep assertion, display state. |
| `Sources/DeskGuard/EventLog.swift` | `~/Library/Logs/DeskGuard.log` (0600, rotated, no secrets). |
| `Sources/DeskGuard/SelfTest.swift` | Diagnostics, compiled only with `-D DESKGUARD_SELFTEST`. |
| `Tests/main.swift` | Scenario tests for `GuardCore` (plain executable; XCTest is not available with CLT). |

## Flow

```
disarmed -> waitingForLeave -> watching -> verifying -> (verified) disarmed
                                                     -> (fail/timeout) alarm (locked) -> unlock -> disarmed
```

Arming waits until nobody is at desk distance for 15 s (`present`: close face, or close body at
low confidence). Keep that test strict on distance: loosening it lets anyone else in the room keep
DeskGuard from ever watching; tightening it makes looking down at a phone count as leaving.

The spoken warning starts 5 s after a trigger (the owner usually verifies first); the alert and
the cover are immediate. A successful verification or an unlock after an alert sends no
notification (`.verified` and `.unlockedAfterAlert` are logged only, see `AppDelegate.sendAlert`),
so the owner coming back gets one push, not two.

Analysis runs at 3 fps with someone in view and 1 fps when the scene is empty, so measure gaps
in `GuardCore` in seconds, never in frame counts.

A camera that is dark from the moment of arming (half-closed lid, dark room) is not "covered":
no `coveredWhileArming` alert and it does not hold off watching. Only clear, then dark, counts.

Triggers while `watching`: seated 2 s, staring 8 s (70% of frames), camera covered 3 s, camera
lost, any keyboard or trackpad input. Each sends the alert first, then starts verification.
A covered camera first switches to another untried camera (`.switchCamera`, never the iPhone);
only when none is left, or the new one shows nothing within 7 s, does it alert.
No camera frame within 30 s of arming switches to keyboard-only watching (`keyboardOnly`, one
`.cameraUnavailable` alert); the first frame that arrives ends it. `cameraLost` is ignored in that
mode, since retries failing is expected there. Frames that stop after arriving (no error, no
disconnect) for 20 s while armed and unlocked do the same, and restart the camera (`.restartCamera`).

Other apps' calls: opening a camera another process is using freezes its picture for 2-3 s
(measured with `--sharetest`); joining after DeskGuard, or DeskGuard closing, does not. So every
capture goes through `AppDelegate.startCapture()`, which waits while the camera is in use, and
auto-arm and camera probes wait while any camera is. `cameraInUseElsewhere` holds `disarmed` and
`waitingForLeave` only; while `watching` a camera taken by another app must still end in
`keyboardOnly`, or any process could switch watching off by opening the camera.

While waiting for the owner to leave, typing after the desk has been empty for 10 s
(`arrivedSeconds`) is someone who sat down after the owner left: it alerts like typing while watching.
Typing sooner disarms an idle-arm as before (the owner never left).

Face-size limits are per camera (`FaceScale`): 0.75x (seated) and 0.70x (staring, at desk) the
owner's median seated face width, learned while waiting for them to leave (`FaceCalibration`,
UserDefaults `ownerFaceWidths`, capped), never below the fixed minimums 0.10 / 0.08 / 0.10. Face
width depends on the lens, so fixed limits let people at the next desk count as seated on one
camera and missed the owner on another.

Sleep: the tick runs every 0.5 s while awake; a longer gap means the Mac slept (a DarkWake posts
no `didWakeNotification`). Presence and covered timers reset and the idle-counter reset on waking
is not input; a running verification still times out and locks. Without this, closing the lid at
the lock screen sent a lock-screen alert at every DarkWake all night.

Battery: keep the camera off unless armed, the sensor at 5 fps, analysis at 1 fps when the scene
is empty (3 fps otherwise, and for 3 s after the last detection: dropping to 1 fps on one missed
frame restarted the 2 s seated timer), and avoid per-frame work on the main thread (`config` is read on every
frame and tick, so nothing slow belongs in it).

## Rules that must not break

These are security properties. A change that weakens one needs an explicit reason in the PR.

1. **Alert first, then verify, then lock.** The owner's phone gets the alert before anything
   else; a failed, cancelled or timed-out verification always ends locked. The cover stays up
   until the window server confirms the lock (`verifyLocked`); if neither lock call works in 6 s
   the owner gets an urgent "did not lock" push.
2. **Nothing may end verification except Touch ID / password success.** Quitting DeskGuard or
   `disarm()` while `verifying` must lock (or be refused). Another app coming to the front pulls
   the cover back at once; it locks if that app still has focus 1.5 s later, or on the third
   separate time an app comes forward during one check. Apps that bring themselves forward once
   (Slack did) must not lock the owner out, and closing the password prompt briefly re-activates
   the previous app before the result is delivered.
3. **Never trust `com.apple.screenIsLocked` or `com.apple.screenIsUnlocked` alone.** Confirm with
   `System.isScreenLocked()`; any local process can post either notification, and a fake "locked"
   during verification would remove the cover without locking.
4. **No camera access for other processes.** Keep the hardened runtime and the single camera
   entitlement in `build.sh`. Anything that writes camera frames to disk or accepts a caller's
   output path belongs behind `#if DESKGUARD_SELFTEST`, never in a normal build.
5. **Photos are opt-in** (`sendPhotos`, default off): ntfy is not end-to-end encrypted. Never
   attach a camera image unless that setting is on.
6. **Secrets stay in the Keychain:** ntfy server, topic, token, Slack webhook. Never log them,
   never put them in UserDefaults, never commit them.
7. **Alerts:** HTTPS only (or plain HTTP to localhost, 127.0.0.1 or ::1, checked on the parsed
   host in `Notifier.validatedURL`, never a string prefix), no redirects, topic limited to
   `[A-Za-z0-9_-]{1,64}`, header values ASCII-only.
8. **Releases are ad-hoc signed** (`release.sh` forces `SIGN_ID=-`). Never ship a DMG signed with
   a personal development certificate: it publishes the owner's name and team ID.
9. **People walking past must not trigger.** Changes to detection thresholds need a scenario
   test for the passer-by case as well as the intruder case.

## How to change things

- **Logic change** (new trigger, timing): edit `GuardCore`, add scenarios to `Tests/main.swift`
  covering the trigger, the passer-by / false-positive case, and the owner-returns case. Tests
  use `testConfig()` (fixed timings), not the app defaults.
- **New trigger:** add an `AlertKind` (set `priority` and `withPhoto`), detect it in `sample()` or
  `tick()`, call `triggerAlarm(_:now:)`, and add its title and message in `AppDelegate.sendAlert`.
- **Detection change** (`CameraMonitor.analyse`): verify on real hardware with
  `SELFTEST=1 ./build.sh` and `open -n build/DeskGuard.app --args --selftest --out <file>
  [--seconds n]`. It uses the app's saved camera and reports detection counts, face widths and
  what counted as "present". Add `--replay --nosnap` to run the recorded frames through `GuardCore` (armed, lock screen, waiting to arm) with the learned face-size limits and report what would fire (walk past or sit far away during it). Add `--sharetest` to check that DeskGuard does not disturb another app's capture (see `SelfTest.shareTest`), `--probe` for camera ranking, `--verifytest` for the cover and
  Touch ID prompt (no lock, nothing sent).
- **UI that covers the screen:** the cover's window level must stay below the Touch ID prompt
  (coreautha draws at layer 1000; the cover uses 999). Check with `--verifytest`.

## Conventions

- Swift 5 language mode, no third-party code. Keep `GuardCore` free of AppKit and I/O.
- Comments explain why, not what. User-facing text is plain and short.
- Commit messages: what changed and why, in a few lines.
- Do not commit `build/`. Do not bump the version unless asked; it lives in `Resources/Info.plist`.

## Debugging

`~/Library/Logs/DeskGuard.log` records every state change, action, alert result, camera problem,
camera probe and verification outcome, with timestamps. Read it first. For a false alarm look at
`trigger frame:` (face width, which check fired); for "it never armed" look at `still waiting for
you to leave:`.
