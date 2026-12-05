# monofader

<img src="Resources/icon.png" width="96" alt="monofader icon">

A minimal menu bar sound mixer for macOS. No audio driver, no kernel extension, no dependencies.

<img src="docs/screenshot.png" width="364" alt="monofader menu bar panel with device and app volume sliders">

- Select the output and input device, set volume and mute. A new output also becomes the sound effects device.
- Set volume (0–200%) and mute for each app that plays audio. A limiter handles boost above 100%.
- Send each app to its own output device. Volume is remembered per device.
- Per-app EQ: more bass, less bass, more treble, voice.
- Presets: save all app settings and apply them with one click.
- A separate row for system alert and notification sounds.
- Shortcuts for the app in front: Control+Option+Command with Up (louder), Down (quieter) or M (mute). Control+Option+Command+I mutes the
  microphone, and the menu bar icon shows it.
- Remembers app settings. Optional open at login.
- Tells you when a new version is out. At launch and once a day it asks the GitHub API for the latest release.
  You download it yourself. Turn this off with "Check Automatically" in the ⋯ menu.
- Audio state is event driven: no polling. An app at 100% on the default output is not touched at all.

## Requirements

macOS 14.2 or later (Core Audio process taps). Xcode or the Swift toolchain to build.

## Download

Get the zip from [Releases](https://github.com/mahammadosmanov/monofader/releases/latest), unzip it, and move
`monofader.app` to `/Applications`. The app is not notarized, so macOS blocks the first launch.
Allow it in System Settings > Privacy & Security, or run:

```sh
xattr -dr com.apple.quarantine /Applications/monofader.app
```

Versions before 0.4.0 do not check for updates: download 0.4.0 once by hand. After an update, macOS can block
the first launch and ask for the audio permission again.

## Build from source

```sh
git clone https://github.com/mahammadosmanov/monofader
cd monofader
make install
open /Applications/monofader.app
```

The first time you change an app's volume, macOS asks for permission to record system audio.
monofader processes audio in memory only.

Without an "Apple Development" certificate the app is signed ad-hoc, and macOS can ask for
the permission again after each rebuild.

## Limits

- App audio is mixed to stereo while monofader controls it.
- On first use macOS asks for permission. monofader waits about 30 s for audio before it shows a warning; after you allow it, press Retry.
- Until the permission is confirmed, an app that plays pure silence can trigger that warning.
- Devices without a hardware volume control (some HDMI monitors) show no device slider.
  App sliders are separate from the device slider.
- Other background services are not listed. A system sound that starts the sound daemon can play at full level once.

## Credits

The tap + private aggregate device approach follows [mixbar](https://github.com/lishuangqiang/mixbar) (MIT).

## License

MIT
