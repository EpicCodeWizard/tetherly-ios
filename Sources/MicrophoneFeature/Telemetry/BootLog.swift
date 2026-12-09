import os

private let bootLogger = Logger(subsystem: "org.continuitymicrophone.ios", category: "boot")

/// Startup checkpoints, setup time only (never per buffer).
func bootCheckpoint(_ message: String) {
    bootLogger.notice("BOOT \(message, privacy: .public)")
}
