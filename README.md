# LosslessSwitcher

A macOS utility that automatically matches your system output device to the sample rate and bit depth of the audio currently playing in Apple Music.

LosslessSwitcher is designed for listeners using external DACs, audio interfaces, or hi-res-capable output devices. Instead of manually opening **Audio MIDI Setup** every time a track changes from 44.1 kHz to 96 kHz, 192 kHz, or another supported rate, the app detects the playback format and switches the default output device automatically when possible.

> Example: Apple Music starts playing a 24-bit / 96 kHz track while your DAC is currently set to 16-bit / 44.1 kHz. LosslessSwitcher detects the source format and switches the DAC output to 96 kHz with the selected bit-depth behavior.

This project was inspired by the idea and functionality of [vincentneo/LosslessSwitcher](https://github.com/vincentneo/LosslessSwitcher), with custom implementation details around live Console log monitoring, CoreAudio device control, Apple Music metadata detection, and a SwiftUI interface.

---
## Security

The [release workflow](.github/workflows/macos-release.yml) packages an ad-hoc signed app with a separate SHA-256 checksum. The app is not Developer ID signed or notarized. The separate [VirusTotal workflow](.github/workflows/virustotal-scan-manual-only.yml) runs manually on repository files, not on release archives.

## Download

For a personal install, use `~/Applications` (the **Applications** folder in your home folder). Create it in Finder if needed. Use `/Applications` instead to make the app available to all users of the Mac. [Apple's folder guide](https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/FileSystemProgrammingGuide/FileSystemOverview/FileSystemOverview.html)

1. On macOS 15 or later, download the **macOS ZIP** and its matching **.sha256** file from [Releases](https://github.com/Fatblabs/LosslessSwitcher/releases/latest), not GitHub's **Source code** archives. No Xcode is needed. To compile your own copy instead, see [Build from Source](#build-from-source).
2. With both files in the same folder, run this in Terminal from that folder (example for v1.2.0):

   ```bash
   shasum -a 256 -c LosslessSwitcher-v1.2.0-macOS.zip.sha256
   ```

   Substitute the downloaded checksum filename for other versions. Expect `OK`. If verification fails, stop. A matching checksum confirms the ZIP matches the supplied checksum, not the publisher's identity.
3. Double-click the ZIP in Finder to extract **LosslessSwitcher.app**. Quit any running copy, then move the extracted app to your chosen Applications folder **before** opening it.
4. Open the installed app. If macOS can't verify the developer, only proceed if you trust the download. After the first blocked attempt, go to **System Settings > Privacy & Security > Open Anyway** for LosslessSwitcher, if available, and confirm. Do not override malware or damaged-app warnings. [Apple's guidance](https://support.apple.com/en-us/102445)
5. Follow [Apple Music Automation](#apple-music-automation) below.

---

## Features

- **Automatic sample-rate switching**
  - Detects the currently playing Apple Music track.
  - Switches the default macOS output device to the detected sample rate when supported.

- **Bit-depth preference control**
  - Preserve detected bit depth when available.
  - Or force 16-bit, 24-bit, or 32-bit output when supported by the device.

- **Live CoreAudio format detection**
  - Monitors Apple Music, CoreAudio, and CoreMedia log output for real playback format information.
  - Useful for Apple Music streaming tracks where metadata alone may be unreliable.

- **Manual sample-rate switching**
  - Shows supported sample-rate modes for the current default output device.
  - Allows one-click manual switching.

- **Menu bar mode**
  - Optional menu bar item.
  - Optional menu-bar-only mode.
  - Quick access to Auto mode, Match, current source, current output format, and settings.

- **Launch at login**
  - Optional login item support.

- **Track format cache**
  - Remembers reliable detected formats for previously played songs.
  - Cached song formats persist across app restarts.
  - Includes an option to clear remembered song formats.

- **Activity log**
  - Shows recent detections, switches, unsupported rates, and error messages.

---

## How It Works

LosslessSwitcher combines three detection paths:

1. **Apple Music metadata detection**
   - Uses AppleScript automation to read the current Apple Music player state, track name, artist, album, kind, cloud status, persistent ID, sample rate, and bit rate.

2. **Live Console format detection**
   - Runs macOS `log stream` with predicates for:
     - `com.apple.Music`
     - `com.apple.coreaudio`
     - `com.apple.coremedia`
   - Parses recent decoder and AudioQueue messages to detect the actual sample rate and bit depth being used by Apple Music/CoreAudio.

3. **CoreAudio output switching**
   - Reads the current default output device.
   - Reads supported nominal sample-rate ranges.
   - Applies the target sample rate using CoreAudio.
   - Attempts to select the best matching physical output format for the preferred bit depth when available.

---

## Supported Sample Rates

The app can display and switch to rates reported by the current default output device. It also checks common hi-res sample rates, including:

- 44.1 kHz
- 48 kHz
- 88.2 kHz
- 96 kHz
- 176.4 kHz
- 192 kHz
- 352.8 kHz
- 384 kHz
- 705.6 kHz
- 768 kHz

Actual support depends on your DAC, audio interface, or output device.

---

## Requirements

- macOS 15 or later for the release ZIP (Intel and Apple silicon). The local Xcode target has a minimum deployment version of macOS 14.6.
- Apple Music app
- A DAC, audio interface, or output device with multiple supported sample rates
- Apple Music Automation permission
- For source builds only: full Xcode on a [compatible version of macOS](https://developer.apple.com/xcode/system-requirements). The Mac running Xcode may need a newer OS than the built app.

---

## Permissions

### Apple Music Automation

1. Open **Music** and the installed copy of **LosslessSwitcher**. If **Menu Bar Only** is enabled, click the waveform icon in the menu bar and choose **Show**.
2. Click **Allow** when macOS asks whether LosslessSwitcher can control Music. If no prompt appears and detection isn't working, keep Music open and click **Request Music Access** at the bottom of the main window.
3. If you previously denied access, go to **System Settings > Privacy & Security > Automation**, expand **LosslessSwitcher** and enable **Music**. Return to the app and click **Match Now** during playback. [Apple's Automation guide](https://support.apple.com/guide/mac-help/allow-apps-to-automate-and-control-other-apps-mchl108e1718/mac)

To start the app automatically, enable **Preferences > Launch at Login** in the installed copy.

### Console / Log Access

The live format monitor uses `/usr/bin/log stream` to read relevant Apple Music/CoreAudio/CoreMedia messages. Log availability varies by macOS version. If monitoring fails, check **Activity** for **Console Log Access Failed**.

---

## Usage

1. Connect your DAC or audio interface.
2. Set it as the default macOS output device.
3. Open LosslessSwitcher.
4. Check that the top-right switch shows **Auto Match** (on by default).
5. Play a track in Apple Music.
6. The app will detect the source format and switch the output device when the target format is supported.

For manual control, use the **Manual Rates** section to switch to any supported rate reported by the current default output device.

**Match Now** requests a one-time match even with Auto off. An unverified streaming rate is not applied. **Rate only** means the sample rate matches but the requested bit depth is different or unavailable.

**Cache Current View** reads up to 1,000 entries from Music. For songs without reliable metadata or a cached format, it can briefly **play up to 200 distinct songs**, then attempts to restore the prior track, position and playback state. This can interrupt listening and change the queue. Unconfirmed tracks remain eligible for a later scan.

On normal **Quit**, the app attempts to restore connected outputs it changed, provided they still match its last applied format. Closing the window is not quitting. Force Quit bypasses cleanup. Song memory persists until cleared.

---

## Build from Source

For a local install, open the full Xcode app once and complete its setup. Check that `xcodebuild -version` reports Xcode. The [standalone Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools/) do not include `xcodebuild`. If needed, select Xcode under **Xcode > Settings > Locations > Command Line Tools**.

1. In Terminal, clone the repository. If you already have a checkout, go to its root and skip to step 2.

   ```bash
   git clone --depth 1 https://github.com/Fatblabs/LosslessSwitcher.git
   cd LosslessSwitcher
   ```

2. Build a locally signed Release app. No developer team or paid signing certificate is needed:

   ```bash
   xcodebuild -project LosslessSwitcher.xcodeproj -scheme LosslessSwitcher \
     -configuration Release -destination 'generic/platform=macOS' \
     -derivedDataPath .build/local CODE_SIGN_IDENTITY=- \
     CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build
   ```

3. After **BUILD SUCCEEDED**, reveal the app in Finder:

   ```bash
   open -R .build/local/Build/Products/Release/LosslessSwitcher.app
   ```

4. Quit any running copy. Copy **LosslessSwitcher.app** into `~/Applications` for your account or `/Applications` for all users. Open that copy and follow [Apple Music Automation](#apple-music-automation).

**Testing without installing:** Open `LosslessSwitcher.xcodeproj` in Xcode, select **LosslessSwitcher > My Mac**, then press **Command-R**. This runs the build in place; it doesn't install it. Local builds currently show version `1.0` because only the release workflow sets the version from the Git tag.

### Regression tests

Run `swift test` from the repository root on macOS with Swift 6.2 or later. The tests compile the Music scripts without executing them, simulate playback and DAC changes, and use temporary song memory. They do not verify actual Apple Music log availability or hardware behavior.

### Release workflow

- **Preview:** In GitHub Actions, select **Build and Release macOS App** and **Run workflow**. Enter a numeric version such as `1.2.0` (default `0.0.0`). Download the ZIP and checksum from the run's artifacts. Manual runs never publish.
- **Publish:** Push a new `vX.Y.Z` tag on the intended commit. After tests and universal build checks pass, the workflow creates a GitHub release with generated notes. It does not replace existing releases.
- **Verify:** Follow the checksum step under [Download](#download).

---

## Interface Overview

### Main Window

The main window includes:

- **Source**
  - Current track title
  - Artist
  - Detected sample rate / bit depth
  - Format source, such as Music metadata, CoreAudio decoder, CoreMedia AudioQueue, or cached format

- **Output**
  - Current default output device
  - Current device sample rate / bit depth
  - Number of reported sample-rate modes
  - Bit-depth preference selector

- **Manual Rates**
  - One-click buttons for supported sample rates

- **Preferences**
  - Menu Bar Item
  - Menu Bar Only
  - Launch at Login

- **Memory**
  - Cache Current View
  - Song Memory count and Clear button

- **Activity**
  - Recent detection and switching events

### Menu Bar

The menu bar window provides quick access to:

- Auto mode toggle
- Current source format
- Current output device format
- Bit-depth preference
- Match
- Show (opens the main window)
- Preferences and memory controls
- Quit

---

## Project Structure

```text
LosslessSwitcher/
├── AudioModels.swift
├── ConsoleAudioFormatDetector.swift
├── ContentView.swift
├── CoreAudioDeviceManager.swift
├── LiveConsoleAudioFormatMonitor.swift
├── LosslessSwitcher.entitlements
├── LosslessSwitcherApp.swift
├── LosslessSwitcherController.swift
├── MusicSourceDetector.swift
└── TrackFormatCache.swift
```

### Key Files

| File | Purpose |
| --- | --- |
| `LosslessSwitcherApp.swift` | App entry point, menu bar item, settings scene, and main window presentation. |
| `LosslessSwitcherController.swift` | Main app state, detection loop, auto-switch logic, settings, launch-at-login support, and logging. |
| `CoreAudioDeviceManager.swift` | Reads CoreAudio output devices, supported sample rates, current bit depth, and applies sample-rate / physical-format changes. |
| `MusicSourceDetector.swift` | Uses AppleScript to detect Apple Music playback metadata and sample-rate information. |
| `ConsoleAudioFormatDetector.swift` | Parses recent macOS Console entries for CoreAudio/CoreMedia/Music format messages. |
| `LiveConsoleAudioFormatMonitor.swift` | Streams live Console output and reports newly detected audio formats. |
| `ContentView.swift` | SwiftUI main window, settings UI, activity log, and menu bar interface. |
| `TrackFormatCache.swift` | Saves reliable detected song formats to Application Support for reuse across app launches. |
| `AudioModels.swift` | Shared models and formatting helpers for devices, sources, sample rates, bit-depth preferences, and logs. |

---

## Notes and Limitations

- The app currently focuses on **Apple Music**.
- Sample-rate switching only works when the default output device reports support for the target rate.
- Some streaming tracks may not expose reliable sample-rate metadata immediately; in those cases, the app waits for CoreAudio decoder information.
- Bit-depth switching depends on the physical formats exposed by the output stream.
- macOS, Apple Music, and CoreAudio logging behavior may change over time.
- The app does not improve the quality of the source audio; it only attempts to align the output device format with the detected playback format.

---

## Troubleshooting

### Music is not detected

- Make sure Apple Music is open.
- Start playback.
- Click **Request Music Access**.
- Check **System Settings > Privacy & Security > Automation** and allow LosslessSwitcher to access Music.

### Output device does not switch

- Confirm the DAC or audio interface is the default output device.
- Confirm the device supports the target sample rate.
- Try clicking **Refresh Devices**.
- Try using **Manual Rates** to confirm that CoreAudio allows switching.

### Unsupported rate message

The detected source sample rate is not reported as supported by the current output device. Choose a different output device or use a DAC that supports that rate.

### Bit depth does not change

Not all devices expose settable physical formats. The app will still attempt to switch sample rate, but bit-depth behavior depends on the device driver and CoreAudio-reported formats.

---

## Inspiration and Credits

Inspired by [vincentneo/LosslessSwitcher](https://github.com/vincentneo/LosslessSwitcher).

This implementation is built as a SwiftUI macOS app using Apple Music automation, CoreAudio device APIs, live Console log parsing, and local track-format caching.

---

## Disclaimer

This project is experimental audio utility software. Use it at your own risk. Audio device switching behavior depends on macOS, Apple Music, CoreAudio, and your specific DAC or audio interface.
