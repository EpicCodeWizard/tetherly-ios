import Foundation

enum Modals {
    struct Text: Decodable {
        let title: String
        let message: String
    }

    private static let all: [String: Text] = {
        guard let url = Bundle.module.url(forResource: "Modals", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Text].self, from: data) else { return [:] }
        return decoded
    }()

    static func title(_ key: String) -> String { all[key]?.title ?? key }
    static func message(_ key: String) -> String { all[key]?.message ?? "" }

    static let resetSettings = "resetSettings"
    static let applyWhileStreaming = "applyWhileStreaming"
    static let settingsImported = "settingsImported"
    static let settingsImportFailed = "settingsImportFailed"
    static let deleteRecordings = "deleteRecordings"
    static let changeWhileStreaming = "changeWhileStreaming"
}
