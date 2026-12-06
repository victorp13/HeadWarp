# HeadWarp

A macOS menu-bar app that uses the camera and Apple Vision to see which part of your desk you're facing.
**Only when you press the configured trigger** (the middle mouse button by default), it focuses the frontmost window in the zone you're facing and puts the cursor in its center. Each display is a zone; displays wider than 2:1 are split into left and right halves. If a zone has no eligible window, the cursor moves to the zone center.

HeadWarp uses coarse head pose, pupil offsets, and face position to select a zone. Eye-direction signals help recognize subtle glances, such as looking down at a laptop without deliberately moving your head. There is no precise gaze-point regression or dot calibration.

The cursor never follows your eyes on its own. While enabled, the configured trigger is swallowed so other apps do not receive it. Use **Set trigger…** in the menu to choose another mouse button or a keyboard shortcut. Left/right clicks cannot be selected; Esc cancels recording.

## Build and run

From the repository directory:

```bash
./build-app.sh && open build/HeadWarp.app
```

Requires macOS 14 or newer and Xcode installed at `/Applications/Xcode.app` (or set `DEVELOPER_DIR` to your Xcode Developer directory). The package, executable, and app bundle are HeadWarp.

On first launch macOS asks for two permissions:

1. **Camera**: allow it.
2. **Accessibility**: open System Settings > Privacy & Security > Accessibility and enable HeadWarp. This allows intercepting the trigger, focusing windows, and moving the cursor. The app retries the trigger hook within a few seconds.

If there is no compatible saved zone calibration, natural calibration starts automatically across all connected displays. The intro shows a live camera preview, the active camera, and whether your face is detected; press C to switch cameras before the first round. Calibration visits every zone at three seating distances: your normal working distance, closer to the screen, and farther back. Each round pauses with a camera preview so you can adjust your position; press Space when your face is detected and you're ready. Stay at that distance while looking naturally at each highlighted area over your real windows. Recording still takes about 9 seconds per zone in total, plus the pauses. Esc cancels without replacing your previous calibration.

HeadWarp uses apparent face width as an approximate distance signal and interpolates between the profiles learned for each zone. It does not measure distance in centimeters or extrapolate beyond your calibrated range. Choose noticeably different but comfortable distances. If the camera cannot distinguish the distances, calibration reports a failure and keeps your previous calibration. Older calibrations continue to work at their original seating position; choose **Calibrate (3 distances)** to enable distance-aware selection. Use **Show zone preview** to check each zone at different distances after calibrating.

### Tuning zone selection

If a zone only gets selected when you exaggerate the movement (typically the laptop below the monitor):

1. Choose **Calibrate (3 distances)** from the menu. Look at each highlighted zone the way you normally do while working, without exaggerating your head movement.
2. If one zone still loses, raise it under **Zone sensitivity**. Each step makes that zone win closer calls.

### Multiple displays

Before calibrating, open System Settings > Displays > Arrange and place the displays the way they physically sit, for example the MacBook centered under the external monitor. Calibration covers all connected displays and stores their zone rectangles. Recalibrate whenever you change the arrangement or move the laptop. The menu warns when the saved display arrangement no longer matches.

The person/viewfinder icon in the menu bar shows camera, face, and permission status, and lets you:

- turn warping on and off,
- pick the camera,
- recalibrate zones across all displays,
- show a **zone preview** outline around the selected area without moving the cursor or focusing a window.

## How it works

| File | Role |
|---|---|
| `FaceTracker.swift` | Camera capture plus `VNDetectFaceLandmarksRequest`. Per frame: pupil offsets, head yaw/pitch, and face measurements. Blinks are dropped. |
| `Calibration.swift` | Natural zone calibration with a camera preview, plus the zone outline overlay. |
| `Zones.swift` | Distance-aware zone classifier (interpolated centroids on head pose and eye features) and window focusing via the window list and Accessibility. |
| `MouseTrigger.swift` | Quartz event tap for the configured mouse button or key combination; moves the cursor without clicking. Zone classification uses median features from the last 0.3 seconds. |
| `AppDelegate.swift` | Menu-bar UI and wiring. |

## Expectations

A webcam is not a precise eye tracker. HeadWarp chooses a coarse area and centers the cursor on a window, not on the exact point you're looking at. Recalibrate if your posture, camera position, or lighting changes significantly. A saved camera choice takes precedence; otherwise an external webcam is preferred, which also works with the lid closed. Switch cameras from the menu; recalibrate after switching because calibration is camera-specific.

## Migration from GazeWarp

HeadWarp uses bundle ID `com.victorp13.HeadWarp`. On first launch it copies camera choice, trigger configuration, enabled state, zone sensitivity, and saved calibration from `com.victorp13.GazeWarp` without overwriting existing HeadWarp settings. The old preferences are left intact. Compatible zone calibration is reused, including zones embedded in the old gaze model; the precise-point regression is not used. If no compatible zone model exists, run natural calibration.

Quit the old GazeWarp app before launching HeadWarp so two trigger hooks do not compete. Camera and Accessibility grants belong to the app identity and cannot be copied with settings, so macOS may ask you to grant them again. If an ad-hoc-signed rebuild loses Accessibility access, remove/re-add `build/HeadWarp.app` in Accessibility settings and relaunch. The build script uses an available Apple Development signing identity when possible; `CODESIGN_IDENTITY` overrides it.

## Settings

Prefer **Set trigger…** in the menu. To reset the trigger to mouse4 from Terminal, quit HeadWarp first, then run (Quartz button numbers start at zero):

```bash
defaults write com.victorp13.HeadWarp triggerKind -string mouse
defaults write com.victorp13.HeadWarp triggerButton -int 3
defaults write com.victorp13.HeadWarp triggerLabel -string "Mouse button 4"
```

Reopen `build/HeadWarp.app`.
