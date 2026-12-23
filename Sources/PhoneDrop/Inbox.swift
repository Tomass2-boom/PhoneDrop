import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

// Photos that arrive by AirDrop (from Downloads), and photos, files, text and links from the phone app, are moved into
// PhoneDrop's Inbox, shown in their own window, and deleted after a few days unless saved.

struct InboxItem: Identifiable, Hashable {
    let url: URL
    let arrived: Date
    /// What a short text file says. The phone sends shared text and links as .txt files.
    let text: String?
    /// The first web address in the text: apps often share a link with a sentence around it.
    let link: URL?
    var id: URL { url }
    private var type: UTType? { UTType(filenameExtension: url.pathExtension) }
    var isVideo: Bool { type?.conforms(to: .movie) ?? false }
    var isPicture: Bool { isVideo || type?.conforms(to: .image) ?? false }

    init(url: URL, arrived: Date) {
        self.url = url
        self.arrived = arrived
        var text: String?
        if url.pathExtension.lowercased() == "txt",
           let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 200_000 {
            text = try? String(contentsOf: url, encoding: .utf8)
        }
        self.text = text
        link = text.flatMap { t in
            let head = String(t.prefix(5000))
            return (try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue))?
                .matches(in: head, range: NSRange(head.startIndex..., in: head))
                .compactMap(\.url).first { ["http", "https"].contains($0.scheme?.lowercased()) }
        }
    }

    /// The text is nothing but this link.
    var isOnlyLink: Bool {
        guard link != nil, let t = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !t.contains(where: \.isWhitespace)
    }
}

@MainActor
final class Inbox: ObservableObject {
    static let shared = Inbox()

    @Published private(set) var items: [InboxItem] = []
    @Published var selection = Set<URL>()

    let watchDir: URL
    let dir: URL
    var onArrival: () -> Void = {}

    private let defaults = UserDefaults.standard
    private var sources: [DispatchSourceFileSystemObject] = []
    private var timer: Timer?
    private var sizes: [URL: Int] = [:]   // to move a file only once its size stops changing
    private var lastCleanup = Date.distantPast
    private var canReadDownloads = false

    var enabled: Bool {
        get { defaults.object(forKey: "catchAirDrop") as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: "catchAirDrop")
            // Files that arrived while it was off stay where they are.
            if newValue { defaults.set(Date(), forKey: "catchSince") }
        }
    }
    var keepDays: Int {
        get { defaults.object(forKey: "keepDays") as? Int ?? 3 }
        set { defaults.set(newValue, forKey: "keepDays"); cleanUp() }
    }

    init() {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        watchDir = env["PHONEDROP_WATCH"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        dir = env["PHONEDROP_INBOX"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("PhoneDrop/Inbox", isDirectory: true)
    }

    func start() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if defaults.object(forKey: "catchSince") == nil { defaults.set(Date(), forKey: "catchSince") }
        cleanUp()
        reload()
        try? FileManager.default.createDirectory(at: AutoSend.folder, withIntermediateDirectories: true)
        // Shared again while it is still here: nothing new to add, but show it.
        AutoSend.shared.onRepeat = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onArrival() } }
        }
        watch(open(AutoSend.folder.path, O_EVTONLY))
        // Opening Downloads waits for as long as macOS's permission question is on screen, so never on the main thread.
        let downloads = watchDir.path
        DispatchQueue.global().async { [weak self] in
            let fd = open(downloads, O_EVTONLY)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, fd >= 0 else { return }
                    self.watch(fd)
                    self.canReadDownloads = true
                    self.scan()
                }
            }
        }
        // Backstop for a missed event, and the hourly clean-up.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        scan()
    }

    private func watch(_ fd: Int32) {
        guard fd >= 0 else { return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scanSoon() } }
        s.setCancelHandler { close(fd) }
        s.resume()
        sources.append(s)
    }

    private func tick() {
        if Date().timeIntervalSince(lastCleanup) > 3600 { cleanUp(); reload() }
        scan()
    }

    private func scanSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated { self?.scan() }
        }
    }

    private func scan() {
        let moved = scanAirDrop() + scanSync()
        if moved > 0 { reload(); onArrival() }
    }

    /// `AutoSend` only renames a file into place once it is complete (partial files are hidden).
    private func scanSync() -> Int {
        let fm = FileManager.default
        let found = (try? fm.contentsOfDirectory(at: AutoSend.folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        return found.filter { url in
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return false }
            let dest = Self.freeName(url.lastPathComponent, in: dir)
            guard (try? fm.moveItem(at: url, to: dest)) != nil else { return false }
            // Mark it as coming from outside, so macOS checks an app or script before opening it.
            let item = InboxItem(url: dest, arrived: Date())
            if !item.isPicture, item.text == nil {
                Self.setQuarantine("0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));PhoneDrop;", dest)
            }
            return true
        }.count
    }

    private func scanAirDrop() -> Int {
        guard enabled, canReadDownloads else { return 0 }
        let fm = FileManager.default
        let since = defaults.object(forKey: "catchSince") as? Date ?? Date()
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .fileSizeKey, .isRegularFileKey, .contentTypeKey]
        let found = (try? fm.contentsOfDirectory(at: watchDir, includingPropertiesForKeys: Array(keys),
                                                 options: [.skipsHiddenFiles])) ?? []
        var moved = 0
        var waiting = false
        for url in found {
            guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true,
                  let type = v.contentType, type.conforms(to: .image) || type.conforms(to: .movie),
                  let added = v.addedToDirectoryDate, added > since,
                  let size = v.fileSize, size > 0,
                  let tag = Self.quarantine(url), tag.contains(";sharingd;") else { continue }
            guard sizes[url] == size else { sizes[url] = size; waiting = true; continue }
            let dest = Self.freeName(url.lastPathComponent, in: dir)
            do { try fm.moveItem(at: url, to: dest) } catch { continue }
            sizes[url] = nil
            // Keep the quarantine mark, but rename the sender so a saved copy isn't caught again.
            Self.setQuarantine(tag.replacingOccurrences(of: ";sharingd;", with: ";PhoneDrop;"), dest)
            moved += 1
        }
        if waiting { scanSoon() }
        return moved
    }

    func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.addedToDirectoryDateKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        let known = Dictionary(uniqueKeysWithValues: items.map { ($0.url, $0) })
        let new = urls.map { u in
            known[u] ?? InboxItem(url: u, arrived: (try? u.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate ?? Date())
        }.sorted { ($0.arrived, $0.url.lastPathComponent) > ($1.arrived, $1.url.lastPathComponent) }
        if new != items { items = new }
        selection.formIntersection(Set(new.map(\.url)))
    }

    /// Deletes what has been in the Inbox longer than `keepDays`. Only ever touches the Inbox folder.
    private func cleanUp() {
        lastCleanup = Date()
        let limit = Date().addingTimeInterval(-Double(keepDays) * 86400)
        reload()
        for item in items where item.arrived < limit { try? FileManager.default.removeItem(at: item.url) }
        reload()
    }

    // MARK: Actions

    /// The selected files, or everything when nothing is selected.
    var targets: [URL] {
        items.map(\.url).filter { selection.isEmpty || selection.contains($0) }
    }

    func save(to folder: URL) {
        let fm = FileManager.default
        var saved: [URL] = []
        var failed = 0
        for url in targets {
            let dest = Self.freeName(url.lastPathComponent, in: folder)
            do { try fm.copyItem(at: url, to: dest); saved.append(dest) } catch { failed += 1 }
        }
        if failed > 0 {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "\(failed) file\(failed == 1 ? "" : "s") could not be saved"
            a.informativeText = "They are still in PhoneDrop."
            a.runModal()
        } else if !saved.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(saved)
        }
    }

    func chooseFolderAndSave() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = "Save here"
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let u = p.url { save(to: u) }
    }

    /// Text and links are copied as text, anything else as files.
    func copy(_ urls: Set<URL>) {
        let chosen = items.filter { urls.contains($0.url) }
        guard !chosen.isEmpty else { return }
        let texts = chosen.compactMap(\.text)
        let board = NSPasteboard.general
        board.clearContents()
        if texts.count == chosen.count { board.setString(texts.joined(separator: "\n"), forType: .string) }
        else { board.writeObjects(chosen.map { $0.url as NSURL }) }
    }

    func trashSelected() {
        for url in selection { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        reload()
    }

    // MARK: Helpers

    static func freeName(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }

    static func quarantine(_ url: URL) -> String? {
        var buf = [UInt8](repeating: 0, count: 512)
        let n = getxattr(url.path, "com.apple.quarantine", &buf, buf.count, 0, 0)
        return n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : nil
    }

    static func setQuarantine(_ value: String, _ url: URL) {
        let bytes = Array(value.utf8)
        setxattr(url.path, "com.apple.quarantine", bytes, bytes.count, 0, 0)
    }
}

// MARK: - Window

struct InboxView: View {
    @ObservedObject var inbox: Inbox

    var body: some View {
        VStack(spacing: 0) {
            if inbox.items.isEmpty {
                Text("Nothing here yet").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PhotoGrid(inbox: inbox, items: inbox.items, selection: inbox.selection)
            }
            Divider()
            HStack {
                Spacer()
                Button("Save to…") { inbox.chooseFolderAndSave() }
                Button(inbox.selection.isEmpty ? "Save all to Downloads" : "Save \(inbox.selection.count) to Downloads") {
                    inbox.save(to: inbox.watchDir)
                }
                .keyboardShortcut("s")
                .buttonStyle(.borderedProminent)
            }
            .disabled(inbox.items.isEmpty)
            .padding(10)
        }
        .frame(minWidth: 420, minHeight: 320)
    }
}

/// An AppKit grid: it gives Finder-style multi-selection and dragging several files at once.
struct PhotoGrid: NSViewRepresentable {
    let inbox: Inbox
    let items: [InboxItem]
    let selection: Set<URL>

    func makeCoordinator() -> Coordinator { Coordinator(inbox) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 168, height: 168)
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let grid = GridView()
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.register(PhotoCell.self, forItemWithIdentifier: PhotoCell.id)
        grid.dataSource = context.coordinator
        grid.delegate = context.coordinator
        // Copy only: dragging into a Finder folder must never move the file out from under the list.
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.onDelete = { [inbox] in inbox.trashSelected() }
        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let grid = scroll.documentView as? NSCollectionView else { return }
        let c = context.coordinator
        if c.items != items {
            c.items = items
            grid.reloadData()
        }
        let paths = Set(items.indices.filter { selection.contains(items[$0].url) }.map { IndexPath(item: $0, section: 0) })
        if grid.selectionIndexPaths != paths { grid.selectionIndexPaths = paths }
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        let inbox: Inbox
        var items: [InboxItem] = []
        init(_ inbox: Inbox) { self.inbox = inbox }

        func collectionView(_ v: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

        func collectionView(_ v: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
            let cell = v.makeItem(withIdentifier: PhotoCell.id, for: path)
            (cell as? PhotoCell)?.show(items[path.item]) { [inbox] in inbox.copy([$0]) }
            return cell
        }

        func collectionView(_ v: NSCollectionView, pasteboardWriterForItemAt path: IndexPath) -> (any NSPasteboardWriting)? {
            let item = items[path.item]
            let dragged = v.selectionIndexPaths.contains(path) ? v.selectionIndexPaths.sorted() : [path]
            let texts = dragged.compactMap { items[$0.item].text }
            // Together with photos or files, everything goes as files.
            guard texts.count == dragged.count else { return item.url as NSURL }
            // Many apps read only the first thing dropped on them, so that one carries all the text, a line each.
            if path == dragged.first { return texts.joined(separator: "\n") as NSString }
            let rest = NSPasteboardItem()
            rest.setString("", forType: NSPasteboard.PasteboardType("local.phonedrop.also"))
            return rest
        }

        func collectionView(_ v: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) { publish(v) }
        func collectionView(_ v: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { publish(v) }

        func publish(_ v: NSCollectionView) {
            inbox.selection = Set(v.selectionIndexPaths.map { items[$0.item].url })
        }
    }
}

final class GridView: NSCollectionView {
    var onDelete: () -> Void = {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }   // drag without clicking the window first
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let coordinator = dataSource as? PhotoGrid.Coordinator
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, window?.isKeyWindow == true else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers {
        case "a":
            selectAll(nil)
            coordinator?.publish(self)
            return true
        case "c":
            guard let inbox = coordinator?.inbox, !inbox.selection.isEmpty else { return false }
            inbox.copy(inbox.selection)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 { onDelete() } else { super.keyDown(with: event) }
    }
    /// Where a Shift-click selects from. A file, not a position: new arrivals move everything along.
    private var anchor: URL?

    override func mouseDown(with event: NSEvent) {
        let coordinator = dataSource as? PhotoGrid.Coordinator
        let items = coordinator?.items ?? []
        let clicked = indexPathForItem(at: convert(event.locationInWindow, from: nil))?.item
        if event.modifierFlags.contains(.shift), let clicked {
            window?.makeFirstResponder(self)
            let from = items.firstIndex { $0.url == anchor } ?? selectionIndexPaths.map(\.item).min() ?? clicked
            anchor = items[from].url
            var paths = Set((min(from, clicked)...max(from, clicked)).map { IndexPath(item: $0, section: 0) })
            if event.modifierFlags.contains(.command) { paths.formUnion(selectionIndexPaths) }
            selectionIndexPaths = paths
            coordinator?.publish(self)
            return
        }
        anchor = clicked.map { items[$0].url }
        super.mouseDown(with: event)
        if event.clickCount == 2, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)),
           let item = (dataSource as? PhotoGrid.Coordinator)?.items[path.item] {
            NSWorkspace.shared.open(item.link ?? item.url)
        }
    }
}

/// A photo or video fills the cell. Text and links are a card with a Copy button, other files an icon with their name.
final class PhotoCell: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("photo")
    private let picture = NSImageView()
    private let label = PassiveLabel(wrappingLabelWithString: "")
    private let copyButton = CopyButton(title: "Copy", target: nil, action: nil)
    private var url: URL?
    private var copy: (URL) -> Void = { _ in }

    override func loadView() {
        view = CardView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 8
        view.layer?.borderColor = NSColor.controlAccentColor.cgColor
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.unregisterDraggedTypes()
        view.addSubview(picture)
        label.isSelectable = false
        label.lineBreakMode = .byWordWrapping   // with truncatesLastVisibleLine: "…" only at the very end
        label.cell?.truncatesLastVisibleLine = true
        view.addSubview(label)
        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyText)
        copyButton.frame = NSRect(x: 8, y: 8, width: 152, height: 26)
        view.addSubview(copyButton)
        imageView = picture   // used as the drag preview
    }

    override var isSelected: Bool { didSet { view.layer?.borderWidth = isSelected ? 3 : 0 } }

    func show(_ item: InboxItem, copy: @escaping (URL) -> Void) {
        url = item.url
        self.copy = copy
        copyButton.title = "Copy"
        copyButton.isHidden = item.text == nil
        label.isHidden = item.isPicture
        picture.isHidden = item.text != nil
        (view as? CardView)?.filled = !item.isPicture
        view.toolTip = item.text.map { String($0.prefix(1000)) } ?? item.url.lastPathComponent
        if let text = item.text {
            label.stringValue = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
            label.textColor = item.isOnlyLink ? .linkColor : .labelColor
            label.alignment = .natural
            label.font = .systemFont(ofSize: 13)
            label.maximumNumberOfLines = 7
            label.frame = NSRect(x: 12, y: 42, width: 144, height: 114)
            return
        }
        guard item.isPicture else {
            picture.image = NSWorkspace.shared.icon(forFile: item.url.path)
            picture.frame = NSRect(x: 44, y: 66, width: 80, height: 80)
            label.stringValue = item.url.lastPathComponent
            label.textColor = .labelColor
            label.alignment = .center
            label.font = .systemFont(ofSize: 12)
            label.maximumNumberOfLines = 3
            label.frame = NSRect(x: 8, y: 8, width: 152, height: 50)
            return
        }
        picture.frame = NSRect(x: 0, y: 0, width: 168, height: 168).insetBy(dx: 6, dy: 6)
        picture.image = NSImage(systemSymbolName: item.isVideo ? "film" : "photo", accessibilityDescription: nil)
        Task { [weak self] in
            let t = await ThumbCache.shared.get(item.url, isVideo: item.isVideo, pixels: 400)
            if self?.url == item.url, let img = t.image { self?.picture.image = img }
        }
    }

    @objc private func copyText() {
        guard let url else { return }
        copy(url)
        copyButton.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated { if self?.url == url { self?.copyButton.title = "Copy" } }
        }
    }
}

/// Follows light and dark mode, which a fixed layer colour wouldn't.
private final class CardView: NSView {
    var filled = false { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = filled ? NSColor.quaternaryLabelColor.cgColor : nil
    }
}

/// Clicks and drags on the text belong to the card under it.
private final class PassiveLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class CopyButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }   // one click, even from another app
}

// MARK: - Menu bar icon and the window

@MainActor
final class InboxController: NSObject, NSMenuDelegate, NSWindowDelegate {
    private let inbox = Inbox.shared
    private var status: NSStatusItem?
    private var window: NSWindow?
    var openMain: () -> Void = {}

    func start() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        status = item
        updateIcon()
        inbox.onArrival = { [weak self] in self?.show() }
        inbox.start()
        AutoSend.shared.set(autoSend)
        updateIcon()
    }

    private var autoSend: Bool {
        AutoSend.isSetUp && UserDefaults.standard.object(forKey: "autoSendOn") as? Bool ?? true
    }

    private func updateIcon() {
        let img = NSImage(systemSymbolName: "iphone.and.arrow.forward", accessibilityDescription: "PhoneDrop")
        status?.button?.image = img
        status?.button?.appearsDisabled = !inbox.enabled && !autoSend
    }

    func show() {
        inbox.reload()
        if window == nil {
            let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 440),
                            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
            w.title = "From your phone"
            w.level = .floating               // stays on top while you drag into another app
            w.hidesOnDeactivate = false
            w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]   // also over a full-screen app
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentViewController = NSHostingController(rootView: InboxView(inbox: inbox))
            w.setContentSize(NSSize(width: 580, height: 440))
            w.center()
            w.setFrameAutosaveName("PhoneDropInbox")
            window = w
        }
        // On top, but the app you're working in stays in front and keeps the keyboard.
        window?.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) { inbox.selection = [] }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, on: Bool = false, to m: NSMenu) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            m.addItem(i)
            return i
        }
        _ = add("Show received", #selector(showPhotos), to: menu)
        _ = add("Open PhoneDrop", #selector(showMain), to: menu)
        menu.addItem(.separator())
        _ = add("Receive from phone app", #selector(toggleAutoSend), on: autoSend, to: menu)
        _ = add("Catch AirDrop photos", #selector(toggleCatch), on: inbox.enabled, to: menu)
        let days = NSMenu()
        for d in [1, 3, 7, 30] {
            add(d == 1 ? "1 day" : "\(d) days", #selector(setDays(_:)), on: inbox.keepDays == d, to: days).tag = d
        }
        let parent = NSMenuItem(title: "Delete unsaved after", action: nil, keyEquivalent: "")
        parent.submenu = days
        menu.addItem(parent)
        _ = add("Open at login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled, to: menu)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit PhoneDrop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
    }

    @objc private func showPhotos() { show() }
    @objc private func showMain() { openMain() }
    @objc private func toggleCatch() { inbox.enabled.toggle(); updateIcon() }
    @objc private func toggleAutoSend() {
        let on = !autoSend
        UserDefaults.standard.set(on, forKey: "autoSendOn")
        AutoSend.shared.set(on)
        updateIcon()
    }
    @objc private func setDays(_ sender: NSMenuItem) { inbox.keepDays = sender.tag }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}
