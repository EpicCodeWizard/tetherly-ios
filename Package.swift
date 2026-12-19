// swift-tools-version: 6.0

import Foundation
import PackageDescription

// Each feature is its own library target (its own Swift namespace); `Tetherly` is the app.
// TETHERLY_HOST_TESTS=1 builds only the Linux-testable cores and their test targets.
let hostTests = ProcessInfo.processInfo.environment["TETHERLY_HOST_TESTS"] != nil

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
    .target(name: "TetherCore"),
    .target(name: "ClipBridgeKit", dependencies: ["L10n"], swiftSettings: [.swiftLanguageMode(.v6)]),
    .target(name: "CamerafyWire"),
    .target(name: "CamerafySettings"),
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
    .target(name: "CMicWire", dependencies: ["COpus"]),
    .target(name: "CMicSettings"),
    // P2P link probe: USB coordination protocol, metrics, stored link (no Network.framework)
    .target(name: "LinkProbeCore", swiftSettings: swift5),
    // route model and loss-tolerant transport (platform-free, sans-IO): path model, per-class plan,
    // FEC + selective ARQ + chunk hashes for datagram paths, live media deadlines, stream integrity
    .target(name: "LinkXfer", swiftSettings: swift5),
    // permission inventory and result types (no Apple frameworks); host tests check them against Info.plist
    .target(name: "PermissionsCore", swiftSettings: swift5),
    // data link (app/docs/datalink.md): frames, preamble, control session, mux, keepalive and the
    // carrier-agnostic hub; Network.framework and CoreBluetooth live in DataLink
    .target(name: "DataLinkCore", swiftSettings: swift5),
    // the "photos" service's framing and thumbnail queue order
    .target(name: "PhotosWire", swiftSettings: swift5),
    // the "contacts" service's framing and the sent-state journal (deltas for a returning PC)
    .target(name: "ContactsWire", swiftSettings: swift5),
]

let hostTestTargets: [Target] = [
    .testTarget(name: "L10nTests", dependencies: ["L10n"], swiftSettings: swift5),
    .testTarget(name: "TetherCoreTests", dependencies: ["TetherCore"]),
    .testTarget(name: "ClipBridgeKitTests", dependencies: ["ClipBridgeKit", "L10n"]),
    .testTarget(name: "CamerafyWireTests", dependencies: ["CamerafyWire"]),
    .testTarget(name: "CamerafySettingsTests", dependencies: ["CamerafySettings"]),
    .testTarget(name: "CMicWireTests", dependencies: ["CMicWire"]),
    .testTarget(name: "CMicSettingsTests", dependencies: ["CMicSettings"]),
    .testTarget(name: "LinkProbeCoreTests", dependencies: ["LinkProbeCore"], swiftSettings: swift5),
    .testTarget(name: "LinkXferTests", dependencies: ["LinkXfer"], swiftSettings: swift5),
    .testTarget(name: "PermissionsCoreTests", dependencies: ["PermissionsCore"], swiftSettings: swift5),
    .testTarget(name: "DataLinkCoreTests", dependencies: ["DataLinkCore"], swiftSettings: swift5),
    .testTarget(name: "PhotosWireTests", dependencies: ["PhotosWire"], swiftSettings: swift5),
    .testTarget(name: "ContactsWireTests", dependencies: ["ContactsWire"], swiftSettings: swift5),
]

let appTargets: [Target] = [
    // Portal contract, shared keep-alive and audio session policy.
    .target(name: "TetherlyKit", dependencies: ["L10n"], swiftSettings: swift5),

    // Tether Files
    .target(name: "FilesFeature", dependencies: ["L10n", "TetherCore", "TetherlyKit", "DataLink"], swiftSettings: swift5),

    // Photos: the library for the PC (PhotoKit)
    .target(name: "PhotosFeature", dependencies: ["L10n", "PhotosWire", "TetherlyKit", "DataLink"], swiftSettings: swift5,
            linkerSettings: [.linkedFramework("Photos"), .linkedFramework("ImageIO"), .linkedFramework("CoreLocation")]),

    // Contacts: a read-only copy for the PC (Contacts framework)
    .target(name: "ContactsFeature", dependencies: ["L10n", "ContactsWire", "TetherlyKit", "DataLink"], swiftSettings: swift5,
            linkerSettings: [.linkedFramework("Contacts")]),

    // Status Mirror
    .target(name: "StatusFeature", dependencies: ["L10n", "TetherlyKit", "DataLink"], swiftSettings: swift5),

    // ClipBridge and its share extension
    .target(name: "ClipboardFeature", dependencies: ["L10n", "ClipBridgeKit", "TetherlyKit", "DataLink"], swiftSettings: swift5),
    .target(name: "ClipBridgeShare", dependencies: ["L10n"], swiftSettings: swift5, linkerSettings: linkedOnSDK18),

    // Camerafy
    .target(
        name: "CamerafyRT",
        dependencies: ["CamerafyWire"],
        cSettings: fastC,
        linkerSettings: [
            .linkedFramework("CoreMedia"),
            .linkedFramework("VideoToolbox"),
            .linkedFramework("Foundation"),
        ]
    ),
    .target(
        name: "CameraFeature",
        dependencies: ["CamerafyRT", "CamerafySettings", "TetherlyKit", "DataLink", "L10n"],
        resources: [.copy("Settings/PrivateCatalogue.json")],
        swiftSettings: fastPath
    ),

    // ContinuityMicrophone
    .target(
        name: "CMicRT",
        dependencies: ["CMicWire"],
        cSettings: fastC,
        linkerSettings: [
            .linkedFramework("AudioToolbox"),
            .linkedFramework("Foundation"),
        ]
    ),
    .target(
        name: "MicrophoneFeature",
        dependencies: ["CMicRT", "CMicSettings", "TetherlyKit", "DataLink", "L10n"],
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

    // Every permission in one place: Permissions.inventory, status, request, requestAll (the onboarding calls it)
    .target(name: "Permissions", dependencies: ["PermissionsCore", "L10n"], swiftSettings: swift5),

    // the app: connect screen and connected screen; the features run without UI
    .target(
        name: "Tetherly",
        dependencies: ["TetherlyKit", "FilesFeature", "StatusFeature", "ClipboardFeature",
                       "CameraFeature", "MicrophoneFeature", "PhotosFeature", "ContactsFeature", "LinkProbe", "Permissions", "DataLink", "L10n"],
        swiftSettings: swift5,
        linkerSettings: linkedOnSDK18
    ),
]

let package = Package(
    name: "Tetherly",
    platforms: [
        // baseline iOS 17 (Observation). Newer APIs are gated with #available; see COMPATIBILITY.md.
        // Multitasking camera access keys off the SDK the app links against (iOS 18+), not this floor.
        .iOS(.v17),
        .macOS(.v14),
    ],
    // the extension product (share) is listed under `extensions:` in xtool.yml
    products: hostTests ? [] : [
        .library(name: "Tetherly", targets: ["Tetherly"]),
        .library(name: "ClipBridgeShare", targets: ["ClipBridgeShare"]),
    ],
    targets: hostTests ? cores + hostTestTargets : cores + appTargets
)
