# Skiff

Control your Mac from an Android phone or tablet, or from another Mac.

![The phone app and the pairing window on the Mac](screens.png)

With Skiff you can:

- see your Mac's screen and use its mouse and keyboard
- type commands in a terminal on your Mac
- copy text between your devices
- send files to your Mac, and get files from it on your phone
- use the browser on your Mac, with its tabs and sign-ins, on your phone
- open a website that runs on your Mac, such as `localhost:5173`, on your phone
- hear your Mac's sound
- get an alert on your phone when a long command ends or a coding agent needs you

A small service on your own Cloudflare account helps your devices find each other. After that, they connect directly when they can, and everything you see, type, copy, hear, open or send is encrypted between them.

**On this page:** [Set up](#set-up) · [Use it](#use-it) · [Your devices](#your-devices) · [Privacy](#privacy) · [Limits](#limits) · [Share it with others](#share-it-with-others) · [For developers](#for-developers)

## Set up

### What you need

- A Mac running macOS 15 or later
- An Android phone or tablet running Android 11 or later (64-bit ARM), or a second Mac
- [Xcode](https://developer.apple.com/xcode/), [Android Studio](https://developer.android.com/studio) and [Node.js](https://nodejs.org) on the Mac you set up first
- A [Cloudflare](https://www.cloudflare.com) account

### 1. Install Skiff

1. If you use an Android phone or tablet, turn on USB debugging and connect it to the Mac with a USB cable. Skip this if you only use Macs.
2. Open Terminal in this folder on the Mac and run:

   ```sh
   ./setup.sh
   ```

The script sets up your Cloudflare service, then builds Skiff and installs it on this Mac and the connected Android device.

During setup, it asks for a Cloudflare TURN key. This turns on a relay so your devices can still connect when a network blocks direct connections. Press Return to skip it. You can add it later by running `./setup.sh` again.

### 2. Allow your Mac to be controlled

1. In Skiff's window, click **This Is My First Mac**, then **Allow**.
2. Allow the two permissions that Skiff shows, one for the mouse and keyboard and one for the screen and sound. On macOS 27.3 or later, let Skiff control all apps, not only some. Otherwise your clicks and typing don't reach the rest.
3. Click **Reopen Skiff**.

You can turn this off or on later: click the sailboat in the Mac's menu bar and choose **Allow This Mac to Be Controlled**.

### 3. Pair your phone or tablet

1. On the Mac, click the sailboat and choose **Pair a Device**.
2. Open Skiff on your phone or tablet, tap **Scan code** and scan the code. If you can't scan it, choose **Copy Code** on the Mac, send yourself the code and enter it on the device.

Skiff connects to your Mac right away. Next time, find your Mac under **My devices** and tap **Connect**.

### Add another Mac

1. Copy `mac/Skiff.app` to the other Mac's Applications folder and open it. If you built Skiff on a Mac with Apple silicon, it won't run on an Intel Mac.
2. macOS blocks it the first time. Open **System Settings > Privacy & Security** and choose **Open Anyway**.
3. On the first Mac, click the sailboat, choose **Pair a Device**, then click **Copy Code**.
4. On the other Mac, paste the code into Skiff's window and click **Pair**.
5. Skiff asks whether your other devices may control this Mac too. If you want that, click **Allow** and follow the steps in the window.

### Update Skiff

Run `./setup.sh` again, then copy `mac/Skiff.app` to your other Macs again. Skiff keeps its permissions. Only the first update from a Skiff without its own certificate needs you at the Mac, because macOS then asks for them once more.

## Use it

### With your fingers on Android

Your phone or tablet screen works like a trackpad.

| Do this | On the Mac |
| --- | --- |
| Slide one finger | Move the pointer |
| Tap or double-tap | Click or double-click |
| Hold, then move | Drag |
| Tap with two fingers | Right-click |
| Slide two fingers | Scroll |

Pinch to zoom in on your own view. Nothing changes on the Mac, and Skiff sends little more than the part you're looking at, so small text stays sharp.

**Smart touch** helps you hit small things:

- A tap that just misses a button or link lands on it. If two are about equally close, or you tap on text or a picture, the tap stays exactly where it is. So do dragging, selecting, a mouse and a pen.
- The keyboard opens when you tap into a text field, and your view follows the text cursor while you type.

It works in apps that tell macOS what is on their screen. Some, such as many made with Electron, don't, and taps there are exact. The Mac never sends what is in a text field for this, only where it is. To turn it off, choose **More > Turn smart touch off**.

### With a mouse, trackpad, pen or keyboard on Android

- The Mac's pointer goes where you point. Left, right and middle mouse buttons, the scroll wheel and clicks with a key held down work.
- Hold Ctrl and turn the wheel to zoom. When zoomed in, move towards an edge to see the rest of the screen.
- An attached keyboard types on the Mac right away, except while you write in the writing box.

### From another Mac

- Everything you do in Skiff's window happens on the other Mac, including shortcuts such as ⌘Q.
- Pinch to zoom in on your own view.
- Click outside the window to go back to your own Mac.
- ⌘Tab, ⌘Space and similar shortcuts stay on your own Mac at first. To send them too, click **Allow ⌘Tab** (the ⌘ button in the toolbar) and allow Skiff in the settings that open.

### Tools on Android and Mac

- **Fit a window to your screen:** tap **Fit window** on Android, or click **Fit Window** in the toolbar on a Mac. It reshapes the Mac's front window to match your screen. Choose it again to put the window back.
- **Use a display in the shape of your screen (Android):** choose **More > Use a phone display** (or **tablet display**). The Mac gets an extra display that fills your screen, with text you can read without zooming. The window you're working in moves there, and so does the window of every app you switch to. The Mac's own displays don't change. When you turn it off or leave, those windows go back to their old place and size. Skiff remembers this choice for each Mac.
- **Open the Mac's browser (Android):** choose **More > Browser**. The browser you use on the Mac, with its tabs and sign-ins, comes to the front and fills your screen. If it has no window, it opens one. This also turns on the phone or tablet display from above, which stays on until you turn it off. If your Mac can't add a display, the browser only comes to the front there.
- **Open a terminal:** choose **Terminal** to type commands instead of viewing the screen. Because it only sends text, it stays quick on a slow connection, and keeps running if the connection drops.
- **Use several terminals:** tap **+** above the terminal to open another one in the same folder, up to 10. Each tab shows its folder and what it runs. An orange dot means that something happened there while you looked elsewhere. Closing a tab ends what runs in it.
- **Write a longer text (Android):** tap **Write** in the terminal, or **write** above the buttons when you see the Mac's screen. It's a normal text box, so autocorrect, swiping and dictation work. **Send** also presses Return, and **Type only** doesn't. In the terminal, all lines arrive as one paste. A program that would run each line by itself gets nothing, and Skiff tells you. What isn't sent yet stays there for each terminal until Android closes Skiff.
- **Show something to a coding agent (Android):** while you see the Mac's screen, tap **show** or choose **More > Show to an agent**. Draw on the picture with your finger, write what the agent should know and choose its terminal. **Send** also presses Return, and **Type only** lets you look at it first. This works with agents that take pictures, such as Claude Code and Codex, and they pass the picture on to the company behind them. The Mac keeps the last 50 pictures for up to 7 days, in a folder that only your user account can open.
- **Get alerts from the terminal (Android):** choose **More > Turn alerts on**. When you aren't looking at the terminal, your phone or tablet tells you that a command of 10 seconds or more ended, or that a program such as Claude Code is done or needs you. Tap the alert to open that terminal. Alerts need Google Play services, or an app such as [ntfy](https://ntfy.sh).
- **Copy text:** on Android, choose **More > Send clipboard** or **More > Get clipboard**. On a Mac, click **Send Clipboard** or **Get Clipboard** in the toolbar. Skiff only copies text, and never does it on its own.
- **Stay connected for a moment (Android):** when you switch to another app or lock the screen, Skiff stays connected for 5 minutes, so that you can come back to the same place. A notification shows this and has a **Disconnect** button. The picture stops meanwhile, but sound and files go on. Under **More > When you leave Skiff** you can choose 15 minutes or turn this off. It needs Android's permission to show notifications.
- **Send files:** on Android, choose **More > Send files**, or share files to Skiff from another app. On a Mac, drop files on the window or choose **More > Send Files**. Files arrive in the controlled Mac's `Downloads` folder.
- **Get files from the Mac (Android):** choose **More > Files on the Mac**. Tap folders to open them and files to choose them, then tap **Open** or **Save to Downloads**. If the connection drops, a file goes on where it stopped. The first time, macOS may ask on the Mac's screen whether Skiff may open a folder such as Desktop or Documents.
- **Open the Mac's websites (Android):** choose **More > Website on the Mac**, then pick a program that is waiting for visitors or type its port. You can also tap an address such as `localhost:5173` in the terminal. The page opens inside Skiff, and live reload, cookies and sign-ins work as they do on the Mac. Other apps on the phone can't use the connection. If the page needs another port of the Mac, Skiff asks first. It can't notice a port that is only used for live updates (a WebSocket): open that one once by its number, then go back to the page.
- **Hear sound:** sound starts muted. Turn it on with **sound** (or **More > Turn sound on**) on Android, or **Sound** in the toolbar on a Mac. The Mac's own speakers keep playing.
- **Switch displays:** if the Mac has more than one display, pick the one you want under **More** on Android or **Display** in the toolbar on a Mac.
- **Lock the Mac when you leave:** turn on **Lock When a Device Disconnects** in that Mac's Skiff menu. It locks as soon as you disconnect, or 30 seconds after you switch to another app on your phone or the connection drops. This doesn't lock out your paired devices: they can still open a terminal while the Mac is locked.

## Your devices

**My devices** shows which Macs are online. You can connect to, rename or remove a device there.

To add a device, you need a code from one you already use. Each code works once, for up to 10 minutes. Keep the pairing window or screen open until the new device has joined.

**Lost a phone or Mac?** Remove it under **My devices** on any other device. That ends its connection right away and locks it out for good. Any passkeys added from it stop working too. Then check the list for devices you don't recognize and remove those as well: whoever had the lost one may have added them, and they keep their access.

### Wake or unlock a Mac through another one

If a Mac is asleep, another Mac on the same network that is awake can help. Both need **Allow This Mac to Be Controlled**, and your phone or tablet must have been connected to each of them once with this version of Skiff. This works from Android only.

**Wake it:** under **My devices**, tap **Wake** next to the sleeping Mac. Skiff then connects as soon as it answers. This only works if **Wake for network access** is on in that Mac's System Settings (under **Energy**, or **Battery > Options** on a laptop) and it is plugged in. It can't work if the Mac is shut down or is a laptop with its lid closed. A cable is more reliable than Wi-Fi.

**Unlock it after a restart:** open the menu next to the Mac and choose **Unlock after a restart**, then enter the password of that Mac's user. This needs a Mac with Apple silicon, macOS 26 or later, FileVault, and **Remote Login** turned on under **System Settings > General > Sharing**. Remote Login must have been used once, for example with `ssh localhost` in Terminal, and Skiff must have connected after that.

- This only unlocks the disk. Skiff can't connect until someone has logged in on that Mac, for example with Screen Sharing from the other one.
- The password goes encrypted to the Mac that helps, which hands it on over SSH. It only does that if the other Mac proves with its known key that it's the right one, and says that it is locked. Skiff never saves the password.

## Privacy

Your screen, clicks, typing, terminal, copied text, sound, files and the websites on your Mac are encrypted between your two devices. Cloudflare can't read them, even when they pass through its relay.

The Cloudflare service does see your devices' names, when they are online and how they connect.

Alerts are off until you turn them on. They go from the Mac through Google, or through the app that brings them instead. They are encrypted, so neither can read them, but they do see when an alert is sent and the Mac's internet address.

Every device has its own key, and each Mac keeps its own list of the devices it trusts. Nobody can add a device to that list through Cloudflare.

## Limits

- **The Mac must be awake.** While **Allow This Mac to Be Controlled** is on, Skiff keeps the Mac awake if it is plugged in or a device is connected. On battery with no device connected, it can fall asleep. Closing the lid may put it to sleep at any time. [Another Mac may be able to wake it.](#wake-or-unlock-a-mac-through-another-one)
- **After a restart, someone must log in on the Mac** before Skiff can connect. FileVault, the Mac's disk encryption, keeps macOS locked until then. Another Mac can [unlock the disk](#wake-or-unlock-a-mac-through-another-one) from afar, but not log in.
- **Only one device can control a Mac at a time.**
- **Files go one after another.** On Android, if you leave the app for longer than Skiff stays connected, the remaining files wait until you come back.
- **Folders have to be compressed first** before you can send or get them.
- **Only Android can get files from the Mac and open its websites.** Websites there can't use the camera, choose files to upload or save downloads.
- **You can have up to 20 devices** in an account.

## Share it with others

You can publish Skiff on your Cloudflare Worker's web page so other people can download it and create their own account. They don't need Cloudflare or any developer tools.

After you have run `./setup.sh`, pick a version number and run:

```sh
./publish.sh 1.1
```

The first time, it asks for:

- the name and contact to show on the public privacy page
- how many hours a day the relay may be used, per account and for all accounts together

**You pay Cloudflare for what people use**, mostly the relay. Turn on billing alerts in Cloudflare's dashboard.

**Register the Android app with Google.** From 2027, Android blocks apps from unregistered developers unless they are installed over USB or the owner of the phone turns on a setting that takes a day. Run `./keys.sh` to see the package name and fingerprint, then enter them in the [Android Developer Console](https://developer.android.com/developer-verification). A limited distribution account is free and covers up to 50 devices. A full account costs $25 once and has no device limit. You don't need this for a phone that you install Skiff on with `setup.sh`.

**Back up `~/Library/Application Support/Skiff/release`.** It holds the keys that sign your updates. Without them, people who installed Skiff can't get another update from you.

What people using your Skiff should know:

- An account is a group of devices. Nobody can see another account's devices.
- Skiff checks for updates once a day and asks before installing one.
- The first time they open the Mac app, macOS blocks it because it isn't notarized by Apple. They go to **System Settings > Privacy & Security** and choose **Open Anyway**.
- A passkey is optional. With one, they can sign in on the web page to remove a lost device, delete the account or ask to add a new device.
- A device added with a passkey still has to be approved on a device they already use. Both devices show a code to compare, so nobody can slip in between.

## For developers

| Folder | What it is |
| --- | --- |
| `mac/` | The Mac app, in Swift. The same app can control a Mac, be controlled, or both. |
| `android/` | The Android app for phones, tablets and desktop windows, in Kotlin and Jetpack Compose. |
| `worker/` | The Cloudflare Worker. It keeps the list of devices, introduces them to each other and serves the web pages. |

### Test

Run these from this folder:

```sh
# Cloudflare Worker
(cd worker && npm test)

# Mac app
(cd mac && swift test --disable-keychain)

# Android unit tests (needs JAVA_HOME and ANDROID_HOME; setup.sh shows the usual paths)
(cd android && ./gradlew testDebugUnitTest)

# Android tests on an emulator or a spare device. They uninstall Skiff there afterwards, so a paired device has to be paired again
(cd android && ./gradlew connectedDebugAndroidTest)

# Speed on a simulated network: 1500 kbps, 80 ms round trip, 1% loss
(cd mac && swift run --disable-keychain -c release Bench 1500 80 1)

# The same with a big download next to it
(cd mac && swift run --disable-keychain -c release Bench 1500 80 1 bulk)
```

If you move this folder after building, delete `mac/.build` first. Its cached files only work in the old location.

## License

Skiff is under the [MIT License](LICENSE). The fonts and xterm.js that come with it have their own licenses, which are included.
