# Skiff

Control your Mac from your Android phone or tablet, or from another Mac.

![The phone app and the pairing window on the Mac](screens.png)

- `mac/`: one Swift app for macOS 15 or later. It sits in the menu bar, and a Mac can be controlled, control another Mac, or both.
- `android/`: the remote in Kotlin and Jetpack Compose, for phones, tablets and desktop windows. Needs Android 11 or later on a 64-bit ARM device.
- `worker/`: Cloudflare Worker that keeps the list of your devices and introduces them to each other. After that they talk directly, or through Cloudflare's relay when a network blocks direct connections. It also serves the web pages.

Screen, input, terminal, clipboard, sound and files are encrypted between the two devices. Cloudflare can't read them. The Worker does see your devices' names, when they are online and how they connect.

## Set up

You need Xcode, Android Studio, Node.js and a Cloudflare account.

1. Turn on USB debugging on the phone or tablet and connect it by USB. Skip this if you only use other Macs.
2. Run `./setup.sh`. It deploys the Worker, then builds the apps and installs Skiff here and on the Android device. It also asks for a TURN key, which turns on the relay. Press Return to skip that.
3. Click the sailboat in the menu bar and turn on **Allow This Mac to Be Controlled**. Allow Skiff under Accessibility and Screen & System Audio Recording, then quit and reopen it.
4. Choose **Pair a Device** in the same menu, and scan the code with the phone or tablet.
5. For another Mac, copy `mac/Skiff.app` to its Applications folder and open it there. The first time, macOS blocks it: choose Open Anyway under System Settings > Privacy & Security. Then click the sailboat there, choose **Control Another Mac**, and paste the code from **Copy Code** in the pairing window. To control that Mac too, turn on **Allow This Mac to Be Controlled** on it.

Run `./setup.sh` again to update, and copy the app to your other Macs again. Do it at the Mac itself: macOS asks for the permissions again after each update.

## Devices

Every device has its own key. A new one gets in with a code from a device you already use, and each code works once, for 10 minutes. Every Mac keeps its own list of the devices it trusts, so nobody can add one through Cloudflare.

**My devices** shows which Macs are online, and lets you connect, rename and remove. If you lose a phone, remove it there from any other device: that ends its session and locks it out for good, together with the passkeys added from it.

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

Everything you do in the window happens on the other Mac, including shortcuts such as ⌘Q. Pinch to zoom. macOS keeps ⌘Tab, ⌘Space and the like for itself until you click the ⌘ button in the toolbar and allow Skiff under Accessibility. To leave, click outside the window.

### On both

- **Clipboard:** send yours to the Mac, or get the Mac's. It never happens by itself. Text only.
- **Files:** share them to Skiff or choose More > Send files on Android, or drop them on the window on a Mac. They land in the Mac's Downloads folder.
- **Sound:** off until you turn it on. The Mac's own speakers keep playing.
- **Displays:** pick which one to see when the Mac has more than one.
- **Lock When a Device Disconnects**, in the Mac's menu, locks the screen when you leave, or half a minute after the connection drops.

## Share it with others

`./publish.sh 1.1` builds version 1.1 of both apps with your Worker built in and puts them on the Worker's web page. People download Skiff there and make their own account in the app, without Cloudflare or any of the tools above. The first time, it asks for the name and contact on the privacy page, and how many hours a day each account, and all of them together, may use the relay, because you pay for that. Turn on billing alerts in Cloudflare's dashboard too.

- An account is a group of devices. Nobody sees another account's.
- A passkey is optional. With one you can sign in on the web page to remove a lost device, delete the account, or ask to add a device. A device you already use must still approve it, and each of the two shows a code to compare, so nobody can slip in between.
- Skiff looks for updates once a day and installs them when you say so.
- Back up `~/Library/Application Support/Skiff/release`. Without the keys in it nobody can get another update from you.
- The Mac app isn't notarized, so macOS makes people choose Open Anyway the first time.

## Limits

- The Mac must be awake. While it may be controlled, Skiff keeps it awake when it is plugged in or a device is connected. On battery with no device connected it can fall asleep, and closing the lid may put it to sleep at any time.
- After a restart, someone has to unlock the Mac in person first (FileVault).
- One device controls a Mac at a time.
- Files go to the Mac only, one after another. If you leave the app, the rest waits until you come back.
- An account holds at most 20 devices.

## Test

```sh
(cd worker && npm test)
(cd mac && swift test --disable-keychain)
(cd android && ./gradlew testDebugUnitTest)             # needs JAVA_HOME; setup.sh shows the usual path
(cd android && ./gradlew connectedDebugAndroidTest)     # needs a device or emulator
(cd mac && swift run --disable-keychain -c release Bench 1500 80 1)   # kbps, round trip ms, loss %
```

If you move this folder after building, delete `mac/.build` first. Its cached files only work in the old place.
