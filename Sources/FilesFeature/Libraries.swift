import AVFoundation
import Contacts
import EventKit
import Foundation
import MediaPlayer
import UIKit
import UniformTypeIdentifiers
import TetherCore


final class MusicProvider: LibraryProvider {
    let id = "music"
    let title = "Music"
    let icon = IconKind.libraryMusic

    func requestAccess() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            MPMediaLibrary.requestAuthorization { _ in c.resume() }
        }
    }

    func list(_ comps: [String]) async -> Listing {
        var listing = Listing()
        switch MPMediaLibrary.authorizationStatus() {
        case .authorized: break
        case .notDetermined:
            listing.banner = Banner(text: "Tether Files needs permission to show your music library.", action: .request(id))
            return listing
        default:
            listing.banner = Banner(text: "Access to Media and Apple Music is off for Tether Files.", action: .openSettings)
            return listing
        }
        func folder(_ cid: String, _ name: String, _ count: Int) -> Entry {
            Entry(id: cid, name: name, isFolder: true, target: .address(.library(id, comps + [cid])), note: ByteFormat.items(count))
        }
        switch comps.first {
        case nil:
            listing.entries = [
                folder("songs", "Songs", MPMediaQuery.songs().items?.count ?? 0),
                folder("albums", "Albums", MPMediaQuery.albums().collections?.count ?? 0),
                folder("artists", "Artists", MPMediaQuery.artists().collections?.count ?? 0),
                folder("playlists", "Playlists", MPMediaQuery.playlists().collections?.count ?? 0),
                folder("podcasts", "Podcasts", MPMediaQuery.podcasts().items?.count ?? 0),
                folder("audiobooks", "Audiobooks", MPMediaQuery.audiobooks().items?.count ?? 0),
                Entry(id: "csv", name: "Music library.csv", isFolder: false, target: .virtual("music|csv")),
            ]
            listing.titles = ["songs": "Songs", "albums": "Albums", "artists": "Artists", "playlists": "Playlists",
                              "podcasts": "Podcasts", "audiobooks": "Audiobooks"]
        case "songs": listing.entries = (MPMediaQuery.songs().items ?? []).map(entry)
        case "podcasts": listing.entries = (MPMediaQuery.podcasts().items ?? []).map(entry)
        case "audiobooks": listing.entries = (MPMediaQuery.audiobooks().items ?? []).map(entry)
        case "albums", "artists", "playlists":
            let q: MPMediaQuery = comps[0] == "albums" ? .albums() : (comps[0] == "artists" ? .artists() : .playlists())
            let cols = q.collections ?? []
            if comps.count == 1 {
                listing.entries = cols.map { c in
                    let cid = "c\(c.persistentID)"
                    let name = collectionName(c, comps[0])
                    listing.titles[cid] = name
                    return Entry(id: cid, name: name, isFolder: true, target: .address(.library(id, comps + [cid])),
                                 note: ByteFormat.items(c.count))
                }
            } else if let c = cols.first(where: { "c\($0.persistentID)" == comps[1] }) {
                listing.titles[comps[1]] = collectionName(c, comps[0])
                listing.entries = c.items.map(entry)
            }
        default: break
        }
        return listing
    }

    private func collectionName(_ c: MPMediaItemCollection, _ kind: String) -> String {
        if kind == "playlists" { return (c as? MPMediaPlaylist)?.name ?? "Playlist" }
        let item = c.representativeItem
        let name = kind == "albums" ? item?.albumTitle : (item?.albumArtist ?? item?.artist)
        return name?.ifEmpty("Unknown") ?? "Unknown"
    }

    private func exportable(_ i: MPMediaItem) -> Bool {
        i.assetURL != nil && !i.hasProtectedAsset
    }

    private func entry(_ i: MPMediaItem) -> Entry {
        let base = [i.artist, i.title].compactMap { $0 }.joined(separator: " - ").ifEmpty("Untitled")
        let ok = exportable(i)
        var d = [Detail("Title", i.title ?? ""), Detail("Artist", i.artist ?? ""), Detail("Album", i.albumTitle ?? ""),
                 Detail("Genre", i.genre ?? ""), Detail("Duration", String(format: "%d:%02d", Int(i.playbackDuration) / 60, Int(i.playbackDuration) % 60)),
                 Detail("Play count", "\(i.playCount)"), Detail("Persistent ID", "\(i.persistentID)"),
                 Detail("Cloud item", i.isCloudItem ? "Yes" : "No"), Detail("Protected", i.hasProtectedAsset ? "Yes" : "No")]
        if let y = i.releaseDate { d.append(Detail("Released", explorerDate(y))) }
        return Entry(id: "\(i.persistentID)", name: ok ? base + ".m4a" : base, isFolder: false,
                     modified: i.lastPlayedDate, created: i.dateAdded,
                     typeName: ok ? "M4A file" : "Music track", icon: .audio,
                     target: .virtual("music|\(i.persistentID)"),
                     note: ok ? nil : "Protected or not downloaded: metadata only",
                     details: d)
    }

    private func musicCSV() -> String {
        var lines = ["title,artist,album,genre,duration_s,play_count,date_added,protected,cloud"]
        for i in MPMediaQuery.songs().items ?? [] {
            let f = { (s: String?) in CSVIndexWriter.field(s ?? "") }
            lines.append([f(i.title), f(i.artist), f(i.albumTitle), f(i.genre), String(format: "%.1f", i.playbackDuration),
                          "\(i.playCount)", f(i.dateAdded.description), i.hasProtectedAsset ? "yes" : "no", i.isCloudItem ? "yes" : "no"]
                .joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func leafData(_ key: String) async -> Data? {
        // tracks are re-encoded on export, so only the CSV has a cheap exact size
        key == "csv" ? Data(musicCSV().utf8) : nil
    }

    func materialize(_ key: String) async throws -> URL {
        if key == "csv" { return try Exports.write(musicCSV(), name: "Music library.csv") }
        guard let pid = UInt64(key) else { throw ProviderError(message: "Unknown track.") }
        let q = MPMediaQuery()
        q.addFilterPredicate(MPMediaPropertyPredicate(value: NSNumber(value: pid), forProperty: MPMediaItemPropertyPersistentID))
        guard let item = q.items?.first else { throw ProviderError(message: "This track is no longer in the library.") }
        let base = [item.artist, item.title].compactMap { $0 }.joined(separator: " - ").ifEmpty("Untitled")
        guard exportable(item), let assetURL = item.assetURL else {
            let text = entry(item).details.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
            return try Exports.write(text + "\n\niOS does not give apps the audio of protected or cloud-only tracks.\n", name: base + ".txt")
        }
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: assetURL), presetName: AVAssetExportPresetAppleM4A) else {
            throw ProviderError(message: "This track can't be exported.")
        }
        let out = Exports.folder().appendingPathComponent(Exports.safe(base + ".m4a"))
        try await session.export(to: out, as: .m4a)
        return out
    }
}


final class ContactsProvider: LibraryProvider {
    let id = "contacts"
    let title = "Contacts"
    let icon = IconKind.libraryContacts
    let store = CNContactStore()

    func requestAccess() async {
        _ = try? await store.requestAccess(for: .contacts)
    }

    private var keys: [CNKeyDescriptor] {
        [CNContactVCardSerialization.descriptorForRequiredKeys(),
         CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
         CNContactIdentifierKey as CNKeyDescriptor, CNContactPhoneNumbersKey as CNKeyDescriptor,
         CNContactEmailAddressesKey as CNKeyDescriptor, CNContactOrganizationNameKey as CNKeyDescriptor]
    }

    func list(_ comps: [String]) async -> Listing {
        var listing = Listing()
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: break
        case .limited: listing.banner = Banner(text: "Limited access: only the contacts you shared are shown.", action: .openSettings)
        case .notDetermined:
            listing.banner = Banner(text: "Tether Files needs permission to show your contacts.", action: .request(id))
            return listing
        default:
            listing.banner = Banner(text: "Access to Contacts is off for Tether Files.", action: .openSettings)
            return listing
        }
        if comps.isEmpty {
            let groups = (try? store.groups(matching: nil)) ?? []
            listing.entries = groups.map { g in
                let cid = Address.escape(g.identifier)
                listing.titles[cid] = g.name
                return Entry(id: cid, name: g.name, isFolder: true, target: .address(.library(id, [cid])))
            }
            listing.entries.append(Entry(id: "all", name: "All contacts.vcf", isFolder: false, target: .virtual("contacts|all")))
            listing.entries += contactEntries(predicate: nil)
        } else {
            let gid = Address.unescape(comps[0])
            listing.entries = contactEntries(predicate: CNContact.predicateForContactsInGroup(withIdentifier: gid))
            listing.entries.append(Entry(id: "group", name: "All in this group.vcf", isFolder: false, target: .virtual("contacts|group|" + gid)))
        }
        return listing
    }

    private func fetch(_ predicate: NSPredicate?) -> [CNContact] {
        let req = CNContactFetchRequest(keysToFetch: keys)
        req.predicate = predicate
        req.sortOrder = .userDefault
        var out: [CNContact] = []
        try? store.enumerateContacts(with: req) { c, _ in out.append(c) }
        return out
    }

    private func contactEntries(predicate: NSPredicate?) -> [Entry] {
        let contacts = fetch(predicate)
        func base(_ c: CNContact) -> String {
            Exports.safe(CNContactFormatter.string(from: c, style: .fullName)?.ifEmpty("No name") ?? "No name")
        }
        // stable, order-independent names: a READ by name resolves to the contact ENUMERATE sized
        let names = StableNames.assign(contacts.map { (id: $0.identifier, base: base($0)) }, ext: "vcf")
        return contacts.map { c in
            Entry(id: c.identifier, name: names[c.identifier] ?? (base(c) + ".vcf"), isFolder: false,
                  target: .virtual("contacts|one|" + c.identifier),
                  details: [Detail("Identifier", c.identifier),
                            Detail("Phone numbers", c.phoneNumbers.map { $0.value.stringValue }.joined(separator: ", ")),
                            Detail("Email", c.emailAddresses.map { $0.value as String }.joined(separator: ", ")),
                            Detail("Organization", c.organizationName)])
        }
    }

    func leafData(_ key: String) async -> Data? {
        // vCards carry no timestamps, so the size measured here equals what a read returns
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        switch parts.first {
        case "all": return try? CNContactVCardSerialization.data(with: fetch(nil))
        case "group" where parts.count == 2:
            return try? CNContactVCardSerialization.data(with: fetch(CNContact.predicateForContactsInGroup(withIdentifier: parts[1])))
        case "one" where parts.count == 2:
            guard let c = try? store.unifiedContact(withIdentifier: parts[1], keysToFetch: keys) else { return nil }
            return try? CNContactVCardSerialization.data(with: [c])
        default: return nil
        }
    }

    func materialize(_ key: String) async throws -> URL {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        switch parts.first {
        case "all":
            return try Exports.write(try CNContactVCardSerialization.data(with: fetch(nil)), name: "All contacts.vcf")
        case "group" where parts.count == 2:
            let p = CNContact.predicateForContactsInGroup(withIdentifier: parts[1])
            return try Exports.write(try CNContactVCardSerialization.data(with: fetch(p)), name: "Group.vcf")
        case "one" where parts.count == 2:
            let c = try store.unifiedContact(withIdentifier: parts[1], keysToFetch: keys)
            let name = CNContactFormatter.string(from: c, style: .fullName)?.ifEmpty("Contact") ?? "Contact"
            return try Exports.write(try CNContactVCardSerialization.data(with: [c]), name: name + ".vcf")
        default:
            throw ProviderError(message: "Unknown contact.")
        }
    }
}


final class CalendarProvider: LibraryProvider {
    let id: String
    let title: String
    let icon: IconKind
    let entity: EKEntityType
    let store = EKEventStore()

    init(reminders: Bool) {
        entity = reminders ? .reminder : .event
        id = reminders ? "reminders" : "calendars"
        title = reminders ? "Reminders" : "Calendars"
        icon = reminders ? .libraryReminders : .libraryCalendars
    }

    func requestAccess() async {
        if entity == .event { _ = try? await store.requestFullAccessToEvents() }
        else { _ = try? await store.requestFullAccessToReminders() }
        store.reset()
    }

    private var range: (Date, Date) {
        let now = Date()
        return (now.addingTimeInterval(-365 * 86400), now.addingTimeInterval(365 * 86400))
    }

    func list(_ comps: [String]) async -> Listing {
        var listing = Listing()
        switch EKEventStore.authorizationStatus(for: entity) {
        case .fullAccess: break
        case .notDetermined:
            listing.banner = Banner(text: "Tether Files needs permission to show your \(title.lowercased()).", action: .request(id))
            return listing
        case .writeOnly:
            listing.banner = Banner(text: "Tether Files only has add-only access. Allow full access to see items.", action: .openSettings)
            return listing
        default:
            listing.banner = Banner(text: "Access to \(title) is off for Tether Files.", action: .openSettings)
            return listing
        }
        let calendars = store.calendars(for: entity)
        if comps.isEmpty {
            listing.entries = calendars.map { c in
                let cid = Address.escape(c.calendarIdentifier)
                listing.titles[cid] = c.title
                return Entry(id: cid, name: c.title, isFolder: true, target: .address(.library(id, [cid])),
                             note: c.source.title, details: [Detail("Account", c.source.title), Detail("Identifier", c.calendarIdentifier),
                                                              Detail("Can add items", c.allowsContentModifications ? "Yes" : "No")])
            }
            let all = entity == .event ? "All calendars.ics" : "All reminders.ics"
            listing.entries.append(Entry(id: "all", name: all, isFolder: false, target: .virtual("\(id)|all")))
            if entity == .event {
                listing.banner = Banner(text: "Events from one year ago to one year ahead are shown.")
            }
            return listing
        }
        let cid = Address.unescape(comps[0])
        guard let cal = store.calendar(withIdentifier: cid) else {
            listing.banner = Banner(text: "This list no longer exists.")
            return listing
        }
        listing.titles[comps[0]] = cal.title
        var used = Set<String>()
        listing.entries.append(Entry(id: "whole", name: Exports.safe(cal.title) + ".ics", isFolder: false, target: .virtual("\(id)|cal|\(cid)")))
        used.insert(Exports.safe(cal.title).lowercased() + ".ics")
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        if entity == .event {
            for e in events([cal]) {
                let file = UniqueName.make(Exports.safe("\(day.string(from: e.startDate)) \(e.title ?? "Event")"), ext: "ics", existing: used)
                used.insert(file)
                listing.entries.append(Entry(id: e.eventIdentifier ?? UUID().uuidString, name: file, isFolder: false,
                                             modified: e.lastModifiedDate, created: e.creationDate,
                                             target: .virtual("\(id)|event|\(e.eventIdentifier ?? "")"),
                                             details: [Detail("Starts", explorerDate(e.startDate)), Detail("Ends", explorerDate(e.endDate)),
                                                       Detail("Location", e.location ?? "")]))
            }
        } else {
            for r in await reminders([cal]) {
                let file = UniqueName.make(Exports.safe(r.title ?? "Reminder"), ext: "ics", existing: used)
                used.insert(file)
                listing.entries.append(Entry(id: r.calendarItemIdentifier, name: file, isFolder: false,
                                             modified: r.lastModifiedDate, created: r.creationDate,
                                             target: .virtual("\(id)|item|\(r.calendarItemIdentifier)"),
                                             note: r.isCompleted ? "Completed" : nil))
            }
        }
        return listing
    }

    private func events(_ cals: [EKCalendar]?) -> [EKEvent] {
        let (a, b) = range
        return store.events(matching: store.predicateForEvents(withStart: a, end: b, calendars: cals))
    }

    private func reminders(_ cals: [EKCalendar]?) async -> [EKReminder] {
        await withCheckedContinuation { (c: CheckedContinuation<[EKReminder], Never>) in
            store.fetchReminders(matching: store.predicateForReminders(in: cals)) { c.resume(returning: $0 ?? []) }
        }
    }

    private func ics(_ e: EKEvent) -> ICSEvent {
        ICSEvent(uid: e.calendarItemExternalIdentifier ?? e.calendarItemIdentifier, title: e.title ?? "",
                 start: e.startDate, end: e.endDate, allDay: e.isAllDay, location: e.location, notes: e.notes,
                 url: e.url?.absoluteString, modified: e.lastModifiedDate)
    }

    private func ics(_ r: EKReminder) -> ICSTodo {
        ICSTodo(uid: r.calendarItemExternalIdentifier ?? r.calendarItemIdentifier, title: r.title ?? "",
                due: r.dueDateComponents?.date ?? r.dueDateComponents.flatMap { Calendar.current.date(from: $0) },
                completed: r.completionDate, isCompleted: r.isCompleted, priority: r.priority, notes: r.notes)
    }

    func leafData(_ key: String) async -> Data? {
        // fixed DTSTAMP keeps the bytes deterministic, so the measured size matches the read
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        let stamp = Date(timeIntervalSince1970: 0)
        switch parts.first {
        case "all":
            let text = entity == .event
                ? ICS.calendar(name: title, events: events(nil).map(ics), now: stamp)
                : ICS.calendar(name: title, events: [], todos: await reminders(nil).map(ics), now: stamp)
            return Data(text.utf8)
        case "cal" where parts.count == 2:
            guard let c = store.calendar(withIdentifier: parts[1]) else { return nil }
            let text = entity == .event
                ? ICS.calendar(name: c.title, events: events([c]).map(ics), now: stamp)
                : ICS.calendar(name: c.title, events: [], todos: await reminders([c]).map(ics), now: stamp)
            return Data(text.utf8)
        case "event" where parts.count == 2:
            guard let e = store.event(withIdentifier: parts[1]) else { return nil }
            return Data(ICS.calendar(name: nil, events: [ics(e)], now: stamp).utf8)
        case "item" where parts.count == 2:
            guard let r = store.calendarItem(withIdentifier: parts[1]) as? EKReminder else { return nil }
            return Data(ICS.calendar(name: nil, events: [], todos: [ics(r)], now: stamp).utf8)
        default: return nil
        }
    }

    func materialize(_ key: String) async throws -> URL {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        var name = title
        var calendars: [EKCalendar]? = nil
        switch parts.first {
        case "all": break
        case "cal" where parts.count == 2:
            guard let c = store.calendar(withIdentifier: parts[1]) else { throw ProviderError(message: "This list no longer exists.") }
            calendars = [c]
            name = c.title
        case "event" where parts.count == 2:
            guard let e = store.event(withIdentifier: parts[1]) else { throw ProviderError(message: "This event no longer exists.") }
            return try Exports.write(ICS.calendar(name: nil, events: [ics(e)]), name: (e.title ?? "Event") + ".ics")
        case "item" where parts.count == 2:
            guard let r = store.calendarItem(withIdentifier: parts[1]) as? EKReminder else { throw ProviderError(message: "This reminder no longer exists.") }
            return try Exports.write(ICS.calendar(name: nil, events: [], todos: [ics(r)]), name: (r.title ?? "Reminder") + ".ics")
        default: throw ProviderError(message: "Unknown item.")
        }
        let text: String
        if entity == .event {
            text = ICS.calendar(name: name, events: events(calendars).map(ics))
        } else {
            text = ICS.calendar(name: name, events: [], todos: await reminders(calendars).map(ics))
        }
        return try Exports.write(text, name: name + ".ics")
    }
}


final class ClipboardProvider: LibraryProvider {
    let id = "clipboard"
    let title = "Clipboard"
    let icon = IconKind.libraryClipboard

    func requestAccess() async {}

    /// Lists types without reading data, so iOS asks to allow paste only when a file is opened.
    func list(_ comps: [String]) async -> Listing {
        var listing = Listing()
        let pb = UIPasteboard.general
        let types = pb.types(forItemSet: nil) ?? []
        if types.isEmpty {
            listing.banner = Banner(text: "The clipboard is empty.")
            return listing
        }
        listing.banner = Banner(text: "Opening an item asks iOS for permission to paste. Change count \(pb.changeCount).")
        for (i, itemTypes) in types.enumerated() {
            for t in itemTypes {
                let ut = UTType(t)
                let ext = ut?.preferredFilenameExtension ?? "data"
                listing.entries.append(Entry(id: "\(i)|\(t)", name: "Item \(i + 1) (\(ut?.localizedDescription ?? t)).\(ext)",
                                             isFolder: false, target: .virtual("clipboard|\(i)|\(t)"),
                                             details: [Detail("Uniform type", t), Detail("Item", "\(i + 1)")]))
            }
        }
        return listing
    }

    func leafData(_ key: String) async -> Data? {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let i = Int(parts[0]) else { return nil }
        return UIPasteboard.general.data(forPasteboardType: parts[1], inItemSet: IndexSet(integer: i))?.first
    }

    func materialize(_ key: String) async throws -> URL {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let i = Int(parts[0]) else { throw ProviderError(message: "Unknown item.") }
        let pb = UIPasteboard.general
        guard let data = pb.data(forPasteboardType: parts[1], inItemSet: IndexSet(integer: i))?.first else {
            throw ProviderError(message: "This clipboard item is no longer available, or paste was not allowed.")
        }
        let ext = UTType(parts[1])?.preferredFilenameExtension ?? "data"
        return try Exports.write(data, name: "Clipboard item \(i + 1).\(ext)")
    }
}
