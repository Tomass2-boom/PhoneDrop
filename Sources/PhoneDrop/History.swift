import Foundation

// MARK: - Drop history (saved to ~/Library/Application Support/PhoneDrop/history.json)
//
// A "session" is everything sent while one phone stayed plugged in.
// Each item remembers every phone it has reached, so the app can say
// "on Phone A, not yet on Phone B" and resend a whole session in one click.

struct HistoryItem: Codable, Identifiable, Hashable {
    var id = UUID()
    let localPath: String
    let name: String
    let size: Int64
    let isDir: Bool
    let remoteDir: String
    var sentTo: [String: Date] = [:]   // phone serial -> when it arrived

    var url: URL { URL(fileURLWithPath: localPath) }
    var existsOnMac: Bool { FileManager.default.fileExists(atPath: localPath) }
}

struct HistorySession: Codable, Identifiable, Hashable {
    var id = UUID()
    let phone: String          // serial of the phone it was first sent to
    let started: Date
    var items: [HistoryItem] = []
}

struct HistoryRef: Hashable { let session: UUID; let item: UUID }

struct History: Codable {
    var sessions: [HistorySession] = []      // newest first
    var phoneNames: [String: String] = [:]   // names you gave phones
    var phoneModels: [String: String] = [:]  // name the phone reports
    var dismissed: [UUID] = []               // "Send them here" banners you closed
    var current: CurrentBatch?               // the batch being built right now

    struct CurrentBatch: Codable { let session: UUID; let phone: String; var lastDrop: Date }
    static let batchGap: TimeInterval = 2 * 3600

    /// Called when a phone connects. The same phone coming back soon (cable blip, Restart
    /// connection, app reopened) continues its batch; any other phone starts a new one.
    mutating func beginConnection(_ serial: String) -> UUID {
        if let c = current, c.phone == serial, Date().timeIntervalSince(c.lastDrop) < History.batchGap,
           sessions.contains(where: { $0.id == c.session }) {
            return c.session
        }
        if current?.phone != serial { current = nil }
        return UUID()
    }

    static let keepSessions = 60

    static var fileURL: URL {
        Config.fileURL.deletingLastPathComponent().appendingPathComponent("history.json")
    }

    static func load() -> History {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let d = try? Data(contentsOf: fileURL), let h = try? dec.decode(History.self, from: d) { return h }
        return History()
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(self) { try? d.write(to: History.fileURL, options: .atomic) }
    }

    /// Readable phone name. Two phones of the same model get the end of their serial added.
    func label(_ serial: String) -> String {
        if let n = phoneNames[serial], !n.isEmpty { return n }
        let base = phoneModels[serial] ?? serial
        let twins = phoneModels.filter { $0.key != serial && $0.value == base && phoneNames[$0.key] == nil }
        return twins.isEmpty ? base : "\(base) (…\(serial.suffix(4)))"
    }

    /// Every phone that has ever received something, oldest first.
    var knownPhones: [String] {
        var seen: [String] = []
        for s in sessions.reversed() {
            for p in [s.phone] + s.items.flatMap({ $0.sentTo.keys.sorted() }) where !seen.contains(p) { seen.append(p) }
        }
        return seen
    }

    /// When this file was already sent to this phone, if ever.
    func sentDate(path: String, to serial: String) -> Date? {
        sessions.lazy.flatMap(\.items).filter { $0.localPath == path }.compactMap { $0.sentTo[serial] }.max()
    }

    /// The newest session from another phone that still has videos this phone hasn't got.
    func suggestion(for serial: String) -> HistorySession? {
        sessions.first { s in
            s.phone != serial && !dismissed.contains(s.id) &&
            s.items.contains { $0.sentTo[serial] == nil && $0.existsOnMac }
        }
    }

    mutating func markSent(_ ref: HistoryRef, to serial: String) {
        guard let si = sessions.firstIndex(where: { $0.id == ref.session }),
              let ii = sessions[si].items.firstIndex(where: { $0.id == ref.item }) else { return }
        sessions[si].items[ii].sentTo[serial] = Date()
    }

    /// Records a fresh drop into the session `id` (creating it if needed).
    mutating func record(session id: UUID, phone serial: String, local: URL, size: Int64,
                         isDir: Bool, remoteDir: String) {
        if !sessions.contains(where: { $0.id == id }) {
            sessions.insert(HistorySession(id: id, phone: serial, started: Date()), at: 0)
            if sessions.count > History.keepSessions {
                let gone = Set(sessions[History.keepSessions...].map(\.id))
                sessions.removeLast(sessions.count - History.keepSessions)
                dismissed.removeAll { gone.contains($0) }
            }
        }
        guard let si = sessions.firstIndex(where: { $0.id == id }) else { return }
        current = CurrentBatch(session: id, phone: serial, lastDrop: Date())
        if let ii = sessions[si].items.firstIndex(where: { $0.localPath == local.path && $0.remoteDir == remoteDir }) {
            sessions[si].items[ii].sentTo[serial] = Date()
        } else {
            var item = HistoryItem(localPath: local.path, name: local.lastPathComponent, size: size,
                                   isDir: isDir, remoteDir: remoteDir)
            item.sentTo[serial] = Date()
            sessions[si].items.append(item)
        }
    }
}
