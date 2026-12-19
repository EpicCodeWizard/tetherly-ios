# Tetherly (iOS)

One iPhone app whose features talk to a Windows PC: Files, Status, Clipboard, Camera,
Microphone, Photos and Contacts. The app has two screens: "Connect to computer" while no PC
session is up on the data link, and "Connected" once one is. The first launch asks for every
permission at once (`Permissions.requestAll`), then every feature starts and stays running; the
PC manages them. There are no per-feature screens or switches on the phone. Screen mirroring
needs no app.

| Feature | Phone ports (127.0.0.1) |
|---|---|
| Files | 7200 TetherFS, 7201 TFW1 |
| Status | 7310 JSON lines |
| Clipboard | 47432 control API, 47431 wired, `clipbridge://` URLs, share extension "Copy to PC" |
| Camera | 7001 video, 7002 sideband |
| Microphone | 7101 audio, 7102 sideband |
| Link probe (setup only, `Sources/LinkProbe`) | 47130 USB coordination; while probing also 47001-47011 on Wi-Fi and 47131-47133 |

## Layout

One SwiftPM package (`Package.swift`, `xtool.yml`). Each feature is its own library target under
`Sources/`; `Sources/Tetherly` is the app. `Tests/` holds the host tests of the platform-free
cores and `protocol/test-vectors` the clipboard protocol vectors they use.

## Build and install

Built and installed with [xtool](https://github.com/xtool-org/xtool).

```sh
# host tests of the cores
TETHERLY_HOST_TESTS=1 swift test

# build, sign, install (one free app slot needed, 3-app limit)
xtool dev run --configuration release
```

- `[Verifying] 100%` means the install worked.
- The first build of a clean tree can fail once with `Failed to query serialized dependencies`;
  run it again.
- The first install registers the app and its share extension against the free team's weekly
  App ID quota.

## Known limits

- Keep only one of Tetherly and the standalone apps installed: they use the same ports and both
  claim `clipbridge://`.
- Once started, Camera and Microphone keep their USB listeners bound until the app quits;
  switching them off stops the frames, not the listeners.
- Camera and Microphone share one audio session. Running both at once is the first thing to
  test on a new build.
- Needs iOS 17 or later (iPhone XR, XS, SE 2nd generation and newer). iOS 18 adds background camera streaming; see COMPATIBILITY.md.
