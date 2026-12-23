import Foundation
import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Config (saved to ~/Library/Application Support/PhoneDrop/config.json)

struct MacPreset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var path: String
    var openNewestSubfolder = false
}

struct PhonePreset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var path: String
}

struct Config: Codable {
    var mac: [MacPreset]
    var phone: [PhonePreset]
    var defaultPhonePath: String

    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhoneDrop", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    static var defaults: Config {
        let home = NSHomeDirectory()
        return Config(
            mac: [
                MacPreset(name: "Movies", path: home + "/Movies"),
                MacPreset(name: "Downloads", path: home + "/Downloads"),
            ],
            phone: [
                PhonePreset(name: "DCIM", path: "/sdcard/DCIM"),
                PhonePreset(name: "Camera", path: "/sdcard/DCIM/Camera"),
                PhonePreset(name: "Movies", path: "/sdcard/Movies"),
                PhonePreset(name: "Download", path: "/sdcard/Download"),
            ],
            defaultPhonePath: "/sdcard/DCIM")
    }

    static func load() -> Config {
        if let d = try? Data(contentsOf: fileURL), let c = try? JSONDecoder().decode(Config.self, from: d) { return c }
        let c = defaults
        c.save()
        return c
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(self) { try? d.write(to: Config.fileURL) }
    }
}

// MARK: - Mac files

struct MacEntry: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let isDir: Bool
    let isVideo: Bool
    let size: Int64
    let modified: Date
    var name: String { url.lastPathComponent }
}

// MARK: - Transfers

struct Transfer: Identifiable {
    enum Status: Equatable { case waiting, sending, done, failed(String) }
    let id = UUID()
    let local: URL
    let remoteDir: String
    var remoteName: String
    let size: Int64
    let isDir: Bool
    var sent: Int64 = 0
    var status: Status = .waiting
    var historyRef: HistoryRef? = nil   // set when resending something from History
    var fraction: Double { size > 0 ? min(1, Double(sent) / Double(size)) : 0 }
}

// MARK: - App state

@MainActor
final class AppState: ObservableObject {
    @Published var config: Config { didSet { config.save() } }

    // Mac side
    @Published var macDir: URL
    @Published var macEntries: [MacEntry] = []
    @Published var macSelection = Set<URL>() { didSet { updatePreview() } }
    @Published var activeMacPreset: UUID?
    @Published var previewURL: URL?
    let player = AVPlayer()

    // Phone side
    @Published var phone: PhoneState = .searching
    @Published var phoneName = ""
    @Published var phoneDir: String
    @Published var phoneEntries: [PhoneEntry] = []
    @Published var phoneError: String?
    @Published var phoneLoading = false

    // Transfers
    @Published var transfers: [Transfer] = []
    private var running = false

    // History: a new session starts each time a phone is plugged in.
    @Published var history = History.load() { didSet { history.save() } }
    @Published var showHistory = false
    private var sessionID = UUID()

    /// Files being dragged from the Mac list (so multi-select drags carry every selected file).
    var dragURLs: [URL] = []

    init() {
        let c = Config.load()
        config = c
        phoneDir = c.defaultPhonePath
        if let first = c.mac.first {
            macDir = URL(fileURLWithPath: first.path)
        } else {
            macDir = FileManager.default.homeDirectoryForCurrentUser
        }
        if let first = c.mac.first { openPreset(first) } else { loadMac() }
        startPolling()
        AppState.current = self
        AppDelegate.pending.forEach(openURL); AppDelegate.pending = []
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.player.pause() }
        }
    }

    static weak var current: AppState?
    var hasActiveTransfers: Bool { transfers.contains { $0.status == .sending || $0.status == .waiting } }

    // MARK: Mac

    static let mediaTypes: [UTType] = [.movie, .video, .audio, .image]

    func openPreset(_ p: MacPreset) {
        activeMacPreset = p.id
        var url = URL(fileURLWithPath: p.path)
        if p.openNewestSubfolder,
           let subs = try? FileManager.default.contentsOfDirectory(
               at: url, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
               options: [.skipsHiddenFiles]) {
            let dirs = subs.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            if let newest = dirs.max(by: { modDate($0) < modDate($1) }) { url = newest }
        }
        openMac(url, keepPreset: true)
    }

    func openMac(_ url: URL, keepPreset: Bool = false) {
        if !keepPreset { activeMacPreset = nil }
        macDir = url
        macSelection = []
        loadMac()
    }

    private func modDate(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    func loadMac() {
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey, .contentTypeKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: macDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            macEntries = []
            return
        }
        var out: [MacEntry] = []
        for u in items {
            let v = try? u.resourceValues(forKeys: Set(keys))
            let isDir = v?.isDirectory ?? false
            let type = v?.contentType
            let isMedia = type.map { t in AppState.mediaTypes.contains { t.conforms(to: $0) } } ?? false
            if !isDir && !isMedia { continue }
            if isDir && u.pathExtension == "app" { continue }
            let isVideo = type.map { $0.conforms(to: .movie) || $0.conforms(to: .video) } ?? false
            out.append(MacEntry(url: u, isDir: isDir, isVideo: isVideo,
                                size: Int64(v?.fileSize ?? 0),
                                modified: v?.contentModificationDate ?? .distantPast))
        }
        out.sort {
            if $0.isDir != $1.isDir { return $0.isDir && !$1.isDir }
            return $0.modified > $1.modified
        }
        macEntries = out
        if ProcessInfo.processInfo.environment["PHONEDROP_PREVIEWTEST"] != nil,
           let v = out.first(where: { $0.isVideo }) {
            macSelection = [v.url]
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                print("PREVIEWTEST OK playing=\(self.previewURL?.lastPathComponent ?? "none")"); exit(0)
            }
        }
    }

    private func updatePreview() {
        if macSelection.count == 1, let u = macSelection.first,
           macEntries.first(where: { $0.url == u })?.isVideo == true {
            if previewURL != u {
                previewURL = u
                player.replaceCurrentItem(with: AVPlayerItem(url: u))
                player.play()
            }
        } else if macSelection.isEmpty {
            previewURL = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    func addMacPreset(path: String) -> MacPreset {
        let comps = path.components(separatedBy: "/Claude Projects/")
        let name: String
        if comps.count > 1, let proj = comps[1].split(separator: "/").first {
            name = String(proj).uppercased()
        } else {
            name = (path as NSString).lastPathComponent.uppercased()
        }
        let p = MacPreset(name: name, path: path)
        config.mac.append(p)
        return p
    }

    func renameMacPreset(_ id: UUID, to name: String) {
        if let i = config.mac.firstIndex(where: { $0.id == id }) { config.mac[i].name = name }
    }

    func removeMacPreset(_ id: UUID) { config.mac.removeAll { $0.id == id } }

    func toggleNewest(_ id: UUID) {
        if let i = config.mac.firstIndex(where: { $0.id == id }) { config.mac[i].openNewestSubfolder.toggle() }
    }

    // MARK: Phone

    private func startPolling() {
        Task { [weak self] in
            while let self {
                let s = await ADB.devices()
                if s != self.phone {
                    let oldSerial = self.phone.serial
                    self.phone = s
                    if let serial = s.serial, serial != oldSerial {
                        self.sessionID = self.history.beginConnection(serial)
                        let n = await ADB.shell(serial, "getprop ro.product.marketname").out
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        self.phoneName = n
                        if case let .connected(_, model) = s {
                            let reported = n.isEmpty ? model : n
                            if self.history.phoneModels[serial] != reported { self.history.phoneModels[serial] = reported }
                        }
                        await self.loadPhone()
                        self.runSelfTestIfAsked()
                    }
                    if s.serial == nil { self.phoneEntries = [] }
                }
                // Check often while PhoneDrop is in front, rarely in the background (saves battery).
                let busy = self.transfers.contains { $0.status == .sending || $0.status == .waiting }
                let fast = NSApp.isActive || busy
                try? await Task.sleep(nanoseconds: fast ? 1_500_000_000 : 5_000_000_000)
            }
        }
    }

    /// Dev check: PHONEDROP_SELFTEST=/path/file.mp4 pushes it to /sdcard/Download and prints the result.
    private func runSelfTestIfAsked() {
        guard let f = ProcessInfo.processInfo.environment["PHONEDROP_SELFTEST"] else { return }
        enqueue([URL(fileURLWithPath: f)], to: "/sdcard/Download")
        Task {
            while transfers.contains(where: { $0.status == .waiting || $0.status == .sending }) {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            for t in transfers { print("SELFTEST", t.remoteDir + "/" + t.remoteName, t.status, t.sent, t.size) }
            exit(0)
        }
    }

    func restartADB() {
        phone = .searching
        Task { await ADB.restartServer() }
    }

    func openPhone(_ path: String) {
        phoneDir = path
        Task { await loadPhone() }
    }

    func phoneUp() {
        var p = (phoneDir as NSString).deletingLastPathComponent
        if p.isEmpty || p == "/" || p == "/storage/emulated" { p = "/sdcard" }
        openPhone(p)
    }

    func loadPhone() async {
        guard let serial = phone.serial else { return }
        phoneLoading = true
        let dir = phoneDir
        let r = await ADB.list(serial, dir)
        guard dir == phoneDir else { return }
        phoneLoading = false
        switch r {
        case .success(let e): phoneEntries = e; phoneError = nil
        case .failure(let e):
            let m = e.message
            phoneEntries = []
            phoneError = m.contains("No such file") ? "This folder doesn't exist yet. It will be created when you drop files here." : ADB.friendly(m)
        }
    }

    func addPhonePreset() {
        let name = (phoneDir as NSString).lastPathComponent
        guard !config.phone.contains(where: { $0.path == phoneDir }) else { return }
        config.phone.append(PhonePreset(name: name.isEmpty ? phoneDir : name, path: phoneDir))
    }

    func removePhonePreset(_ id: UUID) { config.phone.removeAll { $0.id == id } }

    func setDefaultPhone(_ path: String) { config.defaultPhonePath = path }

    // MARK: Drag & drop

    func beginDrag(_ url: URL) -> NSItemProvider {
        dragURLs = macSelection.contains(url) ? macEntries.map(\.url).filter { macSelection.contains($0) } : [url]
        return NSItemProvider(object: url as NSURL)
    }

    func handleDrop(_ providers: [NSItemProvider], to dir: String) -> Bool {
        let internalDrag = dragURLs
        var loaded: [URL] = []
        let group = DispatchGroup()
        for p in providers where p.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async {
                    if let u = url, u.isFileURL { loaded.append(u) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            var urls = loaded
            if loaded.count <= 1, let f = loaded.first, internalDrag.contains(f) { urls = internalDrag }
            self.dragURLs = []
            self.send(urls.map { ($0, dir, nil) })
        }
        return true
    }

    /// phonedrop://send?path=/abs/file.mp4[&path=…][&dir=/sdcard/DCIM]
    /// Same as dragging the files onto the phone: duplicate check, queue, history (so they can be
    /// resent to the next phone). Without `dir` they go to the default phone folder.
    func openURL(_ url: URL) {
        guard url.scheme == "phonedrop", url.host == "send",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        let dir = items.first { $0.name == "dir" }?.value ?? config.defaultPhonePath
        let files = items.filter { $0.name == "path" }.compactMap(\.value)
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        // Just launched by the link? Give the phone check a moment, or the send fails as "not connected".
        Task {
            for _ in 0..<32 where phone.serial == nil { try? await Task.sleep(nanoseconds: 250_000_000) }
            send(files.map { ($0, dir, nil) })
        }
    }

    func sendSelected() {
        let urls = macEntries.map(\.url).filter { macSelection.contains($0) }
        send(urls.map { ($0, phoneDir, nil) })
    }

    // MARK: History

    var phoneLabel: String {
        guard let serial = phone.serial else { return "this phone" }
        return history.label(serial)
    }

    func renamePhone(_ serial: String, to name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { history.phoneNames.removeValue(forKey: serial) } else { history.phoneNames[serial] = n }
    }

    /// Sends history items to the connected phone, each into the same folder it went to the first time.
    func resend(_ session: HistorySession, items: [HistoryItem]) {
        send(items.filter(\.existsOnMac).map { ($0.url, $0.remoteDir, HistoryRef(session: session.id, item: $0.id)) })
    }

    func dismissSuggestion(_ id: UUID) { history.dismissed.append(id) }

    func clearHistory() { history.sessions = []; history.dismissed = []; history.current = nil }

    /// Checks for duplicates (already sent to this phone, or same name and size already in the
    /// target folder) and asks before sending them again.
    func send(_ jobs: [(URL, String, HistoryRef?)]) {
        guard !jobs.isEmpty else { return }
        guard let serial = phone.serial else { enqueue(jobs); return }
        Task {
            var dupes: [(Int, String)] = []
            let timeFmt = Date.FormatStyle().day().month().hour().minute()
            for (i, job) in jobs.enumerated() {
                let (u, dir, _) = job
                if let d = history.sentDate(path: u.path, to: serial) {
                    dupes.append((i, "\(u.lastPathComponent) (sent \(d.formatted(timeFmt)))"))
                    continue
                }
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
                if !isDir.boolValue,
                   let local = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap({ $0 }),
                   let remote = await ADB.remoteSize(serial, dir + "/" + u.lastPathComponent),
                   remote == Int64(local) {
                    dupes.append((i, "\(u.lastPathComponent) (already in \((dir as NSString).lastPathComponent))"))
                }
            }
            var chosen = jobs
            if !dupes.isEmpty {
                NSApp.activate(ignoringOtherApps: true)   // a send from another app needs this alert seen
                let a = NSAlert()
                a.alertStyle = .warning
                let n = dupes.count
                a.messageText = n == 1 ? "This video is already on \(history.label(serial))"
                                       : "\(n) of these videos are already on \(history.label(serial))"
                let shown = dupes.prefix(12).map { "• " + $0.1 }
                a.informativeText = (shown + (n > 12 ? ["…and \(n - 12) more"] : [])).joined(separator: "\n")
                let rest = jobs.count - n
                a.addButton(withTitle: rest > 0 ? "Skip duplicates, send \(rest)" : "Don't send")
                a.addButton(withTitle: "Send again anyway")
                a.addButton(withTitle: "Cancel")
                switch a.runModal() {
                case .alertFirstButtonReturn:
                    let skip = Set(dupes.map(\.0))
                    chosen = jobs.enumerated().filter { !skip.contains($0.offset) }.map(\.element)
                case .alertSecondButtonReturn: break
                default: chosen = []
                }
            }
            enqueue(chosen)
        }
    }

    // MARK: Transfer queue

    func enqueue(_ urls: [URL], to dir: String) { enqueue(urls.map { ($0, dir, nil) }) }

    func enqueue(_ jobs: [(URL, String, HistoryRef?)]) {
        for (u, dir, ref) in jobs {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0 ?? 0) } ?? 0
            transfers.append(Transfer(local: u, remoteDir: dir, remoteName: u.lastPathComponent,
                                      size: size, isDir: isDir.boolValue, historyRef: ref))
        }
        runQueue()
    }

    func retryFailed() {
        for i in transfers.indices {
            if case .failed = transfers[i].status { transfers[i].status = .waiting; transfers[i].sent = 0 }
        }
        runQueue()
    }

    func clearFinished() {
        transfers.removeAll { $0.status == .done }
    }

    private func runQueue() {
        guard !running else { return }
        running = true
        Task {
            while let i = transfers.firstIndex(where: { $0.status == .waiting }) {
                await process(i)
            }
            running = false
            await loadPhone()
        }
    }

    private func process(_ i: Int) async {
        let id = transfers[i].id
        func update(_ f: (inout Transfer) -> Void) {
            if let j = transfers.firstIndex(where: { $0.id == id }) { f(&transfers[j]) }
        }
        guard let serial = phone.serial else {
            update { $0.status = .failed("Phone not connected. Plug it in, then press Retry.") }
            return
        }
        update { $0.status = .sending }
        let t = transfers[i]
        _ = await ADB.shell(serial, "mkdir -p \(ADB.q(t.remoteDir))")
        let name = await ADB.uniqueName(serial, dir: t.remoteDir, name: t.local.lastPathComponent)
        update { $0.remoteName = name }
        let remote = t.remoteDir + "/" + name
        let r = await ADB.push(serial, local: t.local, remote: remote) { n in
            Task { @MainActor in update { if $0.status == .sending { $0.sent = n } } }
        }
        if r.ok {
            if !t.isDir {
                // Stamp with "now" so it shows at the top of Gallery / TikTok picker.
                _ = await ADB.shell(serial, "touch \(ADB.q(remote))")
                await ADB.scan(serial, remote)
            }
            update { $0.sent = $0.size; $0.status = .done }
            if let ref = t.historyRef {
                history.markSent(ref, to: serial)
            } else {
                history.record(session: sessionID, phone: serial, local: t.local, size: t.size,
                               isDir: t.isDir, remoteDir: t.remoteDir)
            }
        } else {
            update { $0.status = .failed(ADB.friendly(r.message)) }
        }
    }
}

// MARK: - Thumbnails

struct Thumb {
    let image: NSImage?
    let duration: String?
}

@MainActor
final class ThumbCache {
    static let shared = ThumbCache()
    private final class Box { let t: Thumb; init(_ t: Thumb) { self.t = t } }
    private let cache: NSCache<NSURL, Box> = { let c = NSCache<NSURL, Box>(); c.countLimit = 400; return c }()

    func get(_ url: URL, isVideo: Bool, pixels: Int = 200) async -> Thumb {
        if let b = cache.object(forKey: url as NSURL) { return b.t }
        var t = Thumb(image: nil, duration: nil)
        if isVideo {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: pixels, height: pixels)
            var dur: String?
            if let d = try? await asset.load(.duration), d.seconds.isFinite {
                let s = Int(d.seconds.rounded())
                dur = String(format: "%d:%02d", s / 60, s % 60)
            }
            let at = CMTime(seconds: 1, preferredTimescale: 600)
            if let img = try? await gen.image(at: at).image {
                t = Thumb(image: NSImage(cgImage: img, size: .zero), duration: dur)
            } else {
                t = Thumb(image: nil, duration: dur)
            }
        } else {
            // Decode a small thumbnail off the main thread instead of loading the full photo.
            let cg: CGImage? = await Task.detached(priority: .utility) {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                             kCGImageSourceCreateThumbnailWithTransform: true,
                                             kCGImageSourceThumbnailMaxPixelSize: pixels]
                return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            }.value
            if let cg { t = Thumb(image: NSImage(cgImage: cg, size: .zero), duration: nil) }
        }
        cache.setObject(Box(t), forKey: url as NSURL)
        return t
    }
}
