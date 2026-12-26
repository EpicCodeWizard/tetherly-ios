# Tetherly for iPhone

The iPhone companion app for Tetherly, built with Swift and SwiftUI.

Tetherly for iPhone is the app that serves the iPhone side of Tetherly's features to a Windows PC. The Windows app is at [tetherly](https://github.com/EpicCodeWizard/tetherly).

## Install

Install the app from the [Tetherly](https://github.com/EpicCodeWizard/tetherly) Windows app. It downloads `Tetherly.ipa` from this repo's latest release, signs it with your Apple ID (free or paid) and installs it over the cable. TestFlight coming soon.

The app needs iOS 17 or later (iPhone XR, XS, SE 2nd generation and newer). Background camera streaming needs iOS 18.

To build it you need:

- [xtool](https://github.com/xtool-org/xtool) 1.24 with its iOS SDK, on Linux, WSL or macOS.
- Swift 6 for the host tests.
- rsync and zip. On Windows these go in a WSL distro (`archlinux` by default).

Clone this repo into the same folder as your tetherly checkout, so the two sit side by side.

## Quick start

```sh
./build.sh
```

It ends with the path of the unsigned IPA:

```text
built /home/you/build/tetherly-ios/out/Tetherly.ipa
```

From Git Bash on Windows, `build.sh` builds inside WSL and then copies the IPA to `out\Tetherly.ipa` in this folder. Run `./build.sh debug` for a debug build.

## Usage

On the iPhone the app has two screens:

- "Connect to computer" shows while no PC is connected.
- "Connected" shows once one is. Its "Choose folders for the PC" button picks which iPhone folders show on the PC's drive.

On first launch it asks for every permission at once. After that every feature starts and keeps running, and the PC decides what to use. The phone has no per-feature screens or switches.

The app serves Files, Photos, Contacts, Clipboard, Camera, Microphone and device status to the PC. Screen mirroring doesn't use the app, because the PC relies on the iPhone's built-in screen capture over the cable and AirPlay over Wi-Fi. The PC's Bluetooth Speaker card doesn't use the app either: it plays the iPhone's audio over Bluetooth, AirPlay or the cable.

Clipboard sync on the phone uses two plain shortcuts, Send Clipboard and Get Clipboard. The app's clipboard setup installs them from the links in [tetherly.tools/shortcuts.json](https://tetherly.tools/shortcuts.json). To run them from Control Center, add them with iOS's own Shortcut control. The app has no App Intents or Control Center widgets of its own.

Everything goes through one data link over the USB cable (usbmux), Wi-Fi or Bluetooth LE. The PC picks the link. The phone serves every link that is up and keeps a Bluetooth connection to the PC open in the background.

| Service | Phone ports (127.0.0.1) |
| --- | --- |
| Data link | 47140 |
| Link probe coordination | 47130 |
| Files | 7200, 7201 |
| Status | 7310 |
| Clipboard | 47432, plus `tetherly://` URLs and a "Copy to PC" share extension |
| Camera | 7001 video, 7002 control |
| Microphone | 7101 audio, 7102 control |

## Development

`build.sh` first runs `scripts/fetch-opus.sh`, which downloads libopus 1.6.1, checks its SHA-256 and copies the files in `scripts/opus-files.txt` into `Sources/COpus`. Run it yourself before `swift test` or `xtool` on a fresh checkout.

On Linux or macOS, `build.sh` runs xtool in place. From Git Bash on Windows, it copies the tree into `~/build/tetherly-ios` inside WSL and builds there, because building on `/mnt/c` is slow and can hit a clang module cache race. Set `TETHERLY_WSL_DISTRO` to use a distro other than `archlinux`.

The first build of a clean tree can fail once with `Failed to query serialized dependencies`. If it does, run it again.

Run the host tests:

```sh
TETHERLY_HOST_TESTS=1 swift test
```

They build only the platform-free cores and their tests, so they run on Linux without the iOS SDK. The cores cover the wire formats, settings and the link probe.

`protocol/test-vectors` holds the vectors shared with the Windows app. Its `linkxfer` tests read them from a checkout of this repo next to it.

Layout:

```text
Package.swift, xtool.yml      the SwiftPM package and the xtool app definition
Info.plist, Share-Info.plist  the app's and the share extension's Info.plist
Sources/Tetherly/             the app: connect and connected screens, setup, QR pairing
Sources/<Feature>Feature/     one library target per feature
Sources/DataLink*/            the data link (cable, Wi-Fi and Bluetooth carriers)
Sources/LinkProbe*/           the phone's half of the Wi-Fi link probe
Sources/*Wire/, *Core/        platform-free wire formats and logic, tested on the host
Sources/*Settings/            camera and microphone settings models, tested on the host
Sources/*Runtime/             the C camera and microphone frame and audio paths
Sources/Common/               shared keep-alive, audio session policy and the feature contract
Sources/Share/                the "Copy to PC" share extension
Sources/L10n/en.json          every user-facing string
Sources/COpus/                libopus 1.6.1, fetched by scripts/fetch-opus.sh (not in git)
Tests/                        host tests
protocol/test-vectors/        vectors shared with the Windows app
```

Releases come from `.github/workflows/build-release.yml`. It runs when you push a `v*` tag or start it by hand.

The workflow runs the host tests and builds the app with xtool on macOS. It attaches the unsigned `Tetherly.ipa` and its `SHA256SUMS.txt` to the release. The Tetherly PC app signs the IPA with the user's Apple ID when it installs it. Tetherly's `ios-pin.json` names the tag whose protocol vectors the Windows app tests against.

## Third-party code

The repo holds no third-party source. [libopus](https://opus-codec.org) 1.6.1 (BSD-3-Clause) is fetched at build time by `scripts/fetch-opus.sh`, and the Windows app builds the same version.

## License

AGPL-3.0. See [LICENSE](LICENSE).
