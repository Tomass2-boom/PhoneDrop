# PhoneDrop

Mac → Android video transfer over USB using adb (not MTP), and phone → Mac photos over AirDrop.

- AirDrop window: photos and videos received by AirDrop move from Downloads to
  `~/Library/Application Support/PhoneDrop/Inbox`, open in a floating window, and are deleted after 3 days
  unless saved. Menu bar icon: on/off, days, open at login.
- Auto-send (same Wi-Fi): a small Android app (`android/`, install with `android/build.sh`) adds a
  "PhoneDrop" quick-settings tile. While it is on, new camera photos, videos and screenshots are sent
  here, encrypted with a key kept in `~/Library/Application Support/PhoneDrop/key`. Anything captured
  while it is off is never sent, and when off nothing runs on the phone. Menu bar switch stops receiving.
  Honor phones kill the sender when the camera needs memory. It restarts within about 20 s and catches up, but only
  with Settings → App launch → PhoneDrop → manage manually, all three switches on. A phone restart turns it off.
  Phone log: `adb shell cat /sdcard/Android/data/local.phonedrop.send/files/log.txt`

- Share text, links and files: pick "Send to Mac" in any app's Share menu, or open the PhoneDrop app on the phone and tap
  "Paste and send" or "Choose files". Works with the quick-settings button off. It lands in the same Mac window: Copy button on
  text and links, double-click opens (a link opens in the browser), Shift-click selects a range to drag out or copy. Needs the same Wi-Fi and "Receive from phone app" on
  in the menu bar. If the Mac isn't found it stays on the phone and is tried again from the notification, the next share, or when
  the app is opened. Sharing a TikTok or YouTube video sends its link; share a saved video to send the file.

## Install from scratch

Tested on an Apple Silicon Mac (macOS 14+) and an Honor Magic 8 Pro. The phone app needs Android 14+; other phones are untested.

1. On the Mac:
   ```bash
   xcode-select --install
   brew install android-platform-tools openjdk@17
   brew install --cask android-commandlinetools
   sdkmanager --sdk_root="$HOME/Library/Android/sdk" "platforms;android-35" "build-tools;36.0.0"
   ```
2. On the phone: turn on Developer options, then USB debugging. Plug it in and tap Allow.
3. `./build.sh`, then `./android/build.sh` (this creates your own secret key), then quit and reopen PhoneDrop on the Mac.
4. On the phone: add the PhoneDrop button to quick settings. Allow local network access on the Mac if asked.
   On Honor: Settings → App launch → PhoneDrop → Manage manually, all three switches on.

On a new Mac, run `adb uninstall local.phonedrop.send` first: the phone refuses an app signed with a different key.

## Notes

- Rebuild + reinstall: `./build.sh` (installs to /Applications/PhoneDrop.app)
- Buttons/settings: ~/Library/Application Support/PhoneDrop/config.json
- Self-test (dev): `PHONEDROP_SELFTEST=/path/video.mp4 .build/release/PhoneDrop` pushes to /sdcard/Download.
- Send from another app: `open -g "phonedrop://send?path=/abs/file.mp4"` (repeat `path=` for more files,
  optional `dir=/sdcard/Movies`). Works like a drag: duplicate check, queue, History.
