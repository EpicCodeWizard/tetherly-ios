import Foundation
import os

/// App log. Sizes, types, counts, timings and error codes only: never content, names, tokens or addresses.
enum Log {
    private static let logger = Logger(subsystem: "com.epiccodewizard.clipbridge.dev", category: "runtime")

    static func info(_ message: String) { logger.info("\(message, privacy: .public)") }
    static func error(_ message: String) { logger.error("\(message, privacy: .public)") }
}
