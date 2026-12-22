// swift-tools-version: 6.0

import Foundation
import PackageDescription

// Each feature is its own library target (its own Swift namespace); `Tetherly` is the app.
// TETHERLY_HOST_TESTS=1 builds only the Linux-testable cores and their test targets.
let hostTests = ProcessInfo.processInfo.environment["TETHERLY_HOST_TESTS"] != nil

// app intents (#if APP_INTENTS): off for local xtool builds, CI sets TETHERLY_APP_INTENTS=1
// TETHERLY_CONST_VALUES: absolute path for the const values scripts/appintents-metadata.sh reads
let appIntents = ProcessInfo.processInfo.environment["TETHERLY_APP_INTENTS"] == "1"
let intentsDefine: [SwiftSetting] = appIntents ? [.define("APP_INTENTS")] : []
let constValuesPath = ProcessInfo.processInfo.environment["TETHERLY_CONST_VALUES"] ?? ""
// the same for the Controls extension (its own module, so its own file)
let controlsConstValuesPath = ProcessInfo.processInfo.environment["TETHERLY_CONST_VALUES_CONTROLS"] ?? ""
let protocolsFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("scripts/appintents-protocols.json").path
// release only: whole-module builds run one compile job, so one output file
func constValues(_ path: String) -> [SwiftSetting] {
    appIntents && !path.isEmpty ? [
        .unsafeFlags([
            "-Xfrontend", "-const-gather-protocols-file", "-Xfrontend", protocolsFile,
            "-emit-const-values-path", path,
        ], .when(configuration: .release)),
    ] : []
}

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]
// release-only flags for the camera and microphone frame and audio paths
let fastPath: [SwiftSetting] = [
    .unsafeFlags(
        ["-Ounchecked", "-enforce-exclusivity=unchecked", "-Xfrontend", "-disable-stack-protector"],
        .when(configuration: .release)
    ),
]

// C frame and audio paths: -O3 in release (SwiftPM's own C release level is lower). No LTO: each
// module is one translation unit, and the xtool link was never tried with bitcode objects.
let fastC: [CSetting] = [
    .unsafeFlags(["-O3"], .when(configuration: .release)),
]

// The build stamps the deployment target as the SDK version (LC_BUILD_VERSION sdk). Multitasking
// camera access with the voip background mode needs "links against iOS 18 or later", so the app
// binaries say SDK 18.0 while the floor stays 17.0. Keep the second number at 18.0: a higher one
// turns on newer linked-on behaviour (UI changes) without testing.
let linkedOnSDK18: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "ios", "-Xlinker", "17.0", "-Xlinker", "18.0"]),
]

// cores that build and test on Linux
let cores: [Target] = [
    // every user-facing string (en.json, grouped by screen) and the L("group.key") lookup
    .target(name: "L10n", resources: [.copy("en.json")], swiftSettings: swift5),
    .target(name: "FilesCore"),
    .target(name: "ClipboardCore", dependencies: ["L10n"], swiftSettings: [.swiftLanguageMode(.v6)]),
    .target(name: "CameraWire"),
    .target(name: "CameraSettings"),
    // libopus 1.6.1 (BSD, COPYING), float build, no SIMD paths; the PC's microphone-ios crate
    // compiles the same sources. Only the files the encoder and decoder need are here.
    .target(
        name: "COpus",
        exclude: ["COPYING"],
        cSettings: fastC + [
            .headerSearchPath("celt"), .headerSearchPath("silk"), .headerSearchPath("silk/float"),
            .headerSearchPath("src"),
            .define("OPUS_BUILD"), .define("USE_ALLOCA"), .define("HAVE_ALLOCA_H"),
            .define("HAVE_LRINTF"), .define("HAVE_LRINT"), .define("PACKAGE_VERSION", to: "\"1.6.1\""),
            .unsafeFlags(["-w"]),
        ]
    ),
    .target(name: "MicrophoneWire", dependencies: ["COpus"]),
    .target(name: "MicrophoneSettings"),
    // P2P link probe: USB coordination protocol, metrics, stored link (no Network.framework)
    .target(name: "LinkProbeCore", swiftSettings: swift5),
    // permission inventory and result types (no Apple frameworks); host tests check them against Info.plist
    .target(name: "PermissionsCore", swiftSettings: swift5),
    // data link: frames, preamble, control session, mux, keepalive and the
    // carrier-agnostic hub; Network.framework and CoreBluetooth live in DataLink
    .target(name: "DataLinkCore", swiftSettings: swift5),
    // the "photos" service's framing and thumbnail queue order
    .target(name: "PhotosWire", swiftSettings: swift5),
    // the "contacts" service's framing and the sent-state journal (deltas for a returning PC)
    .target(name: "ContactsWire", swiftSettings: swift5),
]

let hostTestTargets: [Target] = [
    .testTarget(name: "L10nTests", dependencies: ["L10n"], swiftSettings: swift5),
    .testTarget(name: "FilesCoreTests", dependencies: ["FilesCore"]),
    .testTarget(name: "ClipboardCoreTests", dependencies: ["ClipboardCore", "L10n"]),
    .testTarget(name: "CameraWireTests", dependencies: ["CameraWire"]),
    .testTarget(name: "CameraSettingsTests", dependencies: ["CameraSettings"]),
    .testTarget(name: "MicrophoneWireTests", dependencies: ["MicrophoneWire"]),
    .testTarget(name: "MicrophoneSettingsTests", dependencies: ["MicrophoneSettings"]),
    .testTarget(name: "LinkProbeCoreTests", dependencies: ["LinkProbeCore"], swiftSettings: swift5),
    .testTarget(name: "PermissionsCoreTests", dependencies: ["PermissionsCore"], swiftSettings: swift5),
    .testTarget(name: "DataLinkCoreTests", dependencies: ["DataLinkCore"], swiftSettings: swift5),
    .testTarget(name: "PhotosWireTests", dependencies: ["PhotosWire"], swiftSettings: swift5),
    .testTarget(name: "ContactsWireTests", dependencies: ["ContactsWire"], swiftSettings: swift5),
]

let appTargets: [Target] = [
    // Portal contract, shared keep-alive and audio session policy.
    .target(name: "Common", dependencies: ["L10n"], swiftSettings: swift5),

    // Files
    .target(name: "FilesFeature", dependencies: ["L10n", "FilesCore", "Common", "DataLink"], swiftSettings: swift5),

    // Photos: the library for the PC (PhotoKit)
    .target(name: "PhotosFeature", dependencies: ["L10n", "PhotosWire", "Common", "DataLink"], swiftSettings: swift5,
            linkerSettings: [.linkedFramework("Photos"), .linkedFramework("ImageIO"), .linkedFramework("CoreLocation")]),

    // Contacts: a read-only copy for the PC (Contacts framework)
    .target(name: "ContactsFeature", dependencies: ["L10n", "ContactsWire", "Common", "DataLink"], swiftSettings: swift5,
            linkerSettings: [.linkedFramework("Contacts")]),

    // Status
    .target(name: "StatusFeature", dependencies: ["L10n", "Common", "DataLink"], swiftSettings: swift5),

    // Clipboard and its share extension
    .target(name: "ClipboardFeature", dependencies: ["L10n", "ClipboardCore", "Common", "DataLink"],
            swiftSettings: swift5 + intentsDefine),
    .target(name: "Share", dependencies: ["L10n"], swiftSettings: swift5, linkerSettings: linkedOnSDK18),

    // Camera
    .target(
        name: "CameraRuntime",
        dependencies: ["CameraWire"],
        cSettings: fastC,
        linkerSettings: [
            .linkedFramework("CoreMedia"),
            .linkedFramework("VideoToolbox"),
            .linkedFramework("Foundation"),
        ]
    ),
    .target(
        name: "CameraFeature",
        dependencies: ["CameraRuntime", "CameraSettings", "Common", "DataLink", "L10n"],
        swiftSettings: fastPath
    ),

    // Microphone
    .target(
        name: "MicrophoneRuntime",
        dependencies: ["MicrophoneWire"],
        cSettings: fastC,
        linkerSettings: [
            .linkedFramework("AudioToolbox"),
            .linkedFramework("Foundation"),
        ]
    ),
    .target(
        name: "MicrophoneFeature",
        dependencies: ["MicrophoneRuntime", "MicrophoneSettings", "Common", "DataLink", "L10n"],
        swiftSettings: fastPath
    ),

    // P2P link probe for the onboarding (runs only when the onboarding calls LinkProbe.start)
    .target(
        name: "LinkProbe",
        dependencies: ["LinkProbeCore"],
        swiftSettings: swift5,
        linkerSettings: [.linkedFramework("Network"), .linkedFramework("WebKit")]
    ),

    // the general data layer: listeners on 47140 (wired, wifi) and the BLE data characteristics
    .target(
        name: "DataLink",
        dependencies: ["DataLinkCore", "LinkProbe"],
        swiftSettings: swift5,
        linkerSettings: [.linkedFramework("Network"), .linkedFramework("CoreBluetooth")]
    ),

    // every permission's status and request; setup asks one at a time
    .target(name: "Permissions", dependencies: ["PermissionsCore", "L10n"], swiftSettings: swift5),

    // the app: connect screen and connected screen; the features run without UI
    .target(
        name: "Tetherly",
        dependencies: ["Common", "FilesFeature", "StatusFeature", "ClipboardCore", "ClipboardFeature",
                       "CameraFeature", "MicrophoneFeature", "PhotosFeature", "ContactsFeature", "LinkProbe", "Permissions", "DataLink", "L10n"],
        swiftSettings: swift5 + intentsDefine + constValues(constValuesPath),
        linkerSettings: linkedOnSDK18 + (appIntents ? [.linkedFramework("AppIntents")] : [])
    ),
]

// Control Center controls (WidgetKit), CI only: its intent needs the App Intents metadata step
let controlsTargets: [Target] = appIntents ? [
    .target(name: "Controls", dependencies: ["L10n"], swiftSettings: swift5 + constValues(controlsConstValuesPath),
            linkerSettings: linkedOnSDK18 + [.linkedFramework("AppIntents"), .linkedFramework("WidgetKit")]),
] : []

let package = Package(
    name: "Tetherly",
    platforms: [
        // baseline iOS 17 (Observation). Newer APIs are gated with #available.
        // Multitasking camera access keys off the SDK the app links against (iOS 18+), not this floor.
        .iOS(.v17),
        .macOS(.v14),
    ],
    // extension products are listed under `extensions:` in xtool.yml (Controls: CI adds it)
    products: hostTests ? [] : [
        .library(name: "Tetherly", targets: ["Tetherly"]),
        .library(name: "Share", targets: ["Share"]),
    ] + (appIntents ? [.library(name: "Controls", targets: ["Controls"])] : []),
    targets: hostTests ? cores + hostTestTargets : cores + appTargets + controlsTargets
)
