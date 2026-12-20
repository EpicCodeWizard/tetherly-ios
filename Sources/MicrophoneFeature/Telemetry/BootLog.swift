import os

private let bootLogger = Logger(subsystem: "com.tetherly.dev", category: "microphone.boot")

/// Startup checkpoints, setup time only (never per buffer).
func bootCheckpoint(_ message: String) {
    bootLogger.notice("BOOT \(message, privacy: .public)")
}
