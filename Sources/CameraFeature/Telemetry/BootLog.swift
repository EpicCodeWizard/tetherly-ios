import os

private let bootLogger = Logger(subsystem: "org.camerafy.ios", category: "boot")

/// Startup checkpoints, setup time only (never per frame).
func bootCheckpoint(_ message: String) {
    bootLogger.notice("BOOT \(message, privacy: .public)")
}
