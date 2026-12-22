import Foundation
import FilesCore
import L10n

enum BannerAction: Equatable {
    case request(String)
    case openSettings
    case limitedPhotos
    case addLocation
}

struct Banner: Equatable {
    var text: String
    var action: BannerAction?
}

struct Listing {
    var entries: [Entry] = []
    var banner: Banner?
    var folderURL: URL?
    var writable = false
    var titles: [String: String] = [:]
}
