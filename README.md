# Skiff

Control your Mac from your Android phone or tablet, or from another Mac.

![The phone app and the pairing window on the Mac](screens.png)

- `mac/`: two Swift apps for macOS 15 or later. **Skiff** sits in the menu bar of the Mac you control: it captures the screen, sends video and applies your input. **Skiff Remote** is the window you control it from on another Mac.
- `android/`: the same remote in Kotlin and Jetpack Compose, for phones, tablets and desktop windows. Needs Android 11 or later on a 64-bit ARM device.
- `worker/`: Cloudflare Worker that introduces the two. After that they talk directly, or through Cloudflare's relay when a network blocks direct connections.

Screen, input and terminal traffic is encrypted between the two devices. Cloudflare can't read it.

## Set up

You need Xcode, Android Studio, Node.js and a Cloudflare account.

1. Turn on USB debugging on the phone or tablet and connect it by USB. Skip this if you only use another Mac.
2. Run `./setup.sh`. It deploys the Worker, then builds the apps and installs Skiff here and on the Android device. It also asks for a TURN key, which turns on the relay. Press Return to skip that.
3. Allow Skiff under Accessibility and Screen Recording, then quit and reopen it.
4. Click the sailboat in the menu bar, choose **Pair a Device**, and scan the code with the phone or tablet.
5. For another Mac, copy `mac/Skiff Remote.app` to it. The first time, macOS blocks it: choose Open Anyway under System Settings > Privacy & Security. Then click **Copy Code** in the pairing window and paste the code into Skiff Remote.

Run `./setup.sh` again to update, and copy Skiff Remote over again too: old and new versions don't work together. If you lose a device, run `./setup.sh --new-code`, which locks out every device paired before.

## Use

### With your fingers

| On the phone or tablet | On the Mac |
| --- | --- |
| Slide one finger | Move the pointer |
| Tap, double-tap | Click, double-click |
| Hold, then move | Drag |
| Tap with two fingers | Right-click |
| Slide two fingers | Scroll |
| Pinch | Nothing. It zooms your view, and only that part is sent |
| **Fit window** | Reshapes the front window to fit your screen. Tap again to put it back |
| **Terminal** | Opens a shell, sent as text, so it stays quick on a bad connection |

### With a mouse, trackpad, pen or keyboard on Android

The pointer goes where you point, and every mouse button, the wheel and modifier-clicks work. Hold Ctrl and turn the wheel to zoom. When zoomed in, move towards an edge to see more. An attached keyboard types on the Mac right away.

### From another Mac

Everything you do in the Skiff Remote window happens on the other Mac, including shortcuts such as ⌘Q. Pinch to zoom. macOS keeps ⌘Tab, ⌘Space and the like for itself until you click the ⌘ button in the toolbar and allow Skiff Remote under Accessibility. To leave, click outside the window.

## Limits

- The Mac must be awake. Skiff keeps it awake while it is plugged in or a device is connected. On battery with no device connected it can fall asleep, and closing the lid may put it to sleep at any time.
- After a restart, someone has to unlock the Mac in person first (FileVault).
- Rebuilding the Mac apps makes macOS ask for permissions again.
- One device at a time: a new one takes over from the last. The main display only. No sound or file transfer.

## Test

```sh
(cd worker && npm test)
(cd mac && swift test --disable-keychain)
(cd android && ./gradlew testDebugUnitTest)             # needs JAVA_HOME; setup.sh shows the usual path
(cd android && ./gradlew connectedDebugAndroidTest)     # needs a device or emulator
(cd mac && swift run --disable-keychain -c release Bench 1500 80 1)   # kbps, round trip ms, loss %
```

If you move this folder after building, delete `mac/.build` first. Its cached files only work in the old place.
