import SwiftUI
import AVKit
import UniformTypeIdentifiers

@main
struct PhoneDropApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    init() { NSApplication.shared.setActivationPolicy(.regular) }
    var body: some Scene {
        // Both windows are made by the app delegate, so PhoneDrop can start quietly at login.
        // SwiftUI needs a scene: this one is never shown (the real menu bar icon is in InboxController).
        MenuBarExtra("PhoneDrop", isInserted: .constant(false)) { EmptyView() }
    }
}

/// While "Catch AirDrop photos" is on, PhoneDrop stays in the menu bar after its windows close.
/// It never cuts a transfer off without asking.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var state = AppState()
    private let inbox = InboxController()
    private var main: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
        inbox.openMain = { [weak self] in self?.showMain() }
        inbox.start()
        if !atLogin { showMain() }
    }

    func showMain() {
        if main == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 860),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "PhoneDrop"
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(
                rootView: ContentView().environmentObject(state).frame(minWidth: 1100, minHeight: 700))
            w.setContentSize(NSSize(width: 1400, height: 860))
            w.center()
            w.setFrameAutosaveName("PhoneDropMain")
            main = w
        }
        NSApp.activate(ignoringOtherApps: true)
        main?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !Inbox.shared.enabled && !(AutoSend.isSetUp && UserDefaults.standard.object(forKey: "autoSendOn") as? Bool ?? true)
    }

    /// phonedrop://send?path=… from another app. Links that arrive while the
    /// app is still launching wait in `pending` until AppState exists.
    static var pending: [URL] = []
    func application(_ application: NSApplication, open urls: [URL]) {
        if let s = AppState.current { urls.forEach(s.openURL) } else { AppDelegate.pending += urls }
        showMain()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let busy = AppState.current?.hasActiveTransfers ?? false
        guard busy else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Videos are still being sent to the phone"
        a.informativeText = "If you quit now, the file being copied will be incomplete on the phone."
        a.addButton(withTitle: "Keep sending")
        a.addButton(withTitle: "Quit anyway")
        return a.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}

struct ContentView: View {
    var body: some View {
        HSplitView {
            MacPane().frame(minWidth: 520)
            PhonePane().frame(minWidth: 440)
        }
    }
}

func fmtSize(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

// MARK: - Flow layout for preset buttons

struct Flow: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > w && x > 0 { x = 0; y += row + spacing; row = 0 }
            x += sz.width + spacing; row = max(row, sz.height)
        }
        return CGSize(width: w, height: y + row)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = b.minX, y = b.minY, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > b.maxX && x > b.minX { x = b.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; row = max(row, sz.height)
        }
    }
}

struct PresetButton: View {
    let title: String
    let active: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .bold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(active ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundStyle(active ? Color.white : Color.primary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Mac pane

struct MacPane: View {
    @EnvironmentObject var s: AppState
    @StateObject private var ui = MacUI()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("MacBook", systemImage: "laptopcomputer").font(.title2.bold())
                Spacer()
                Button { pickFolder(addAsButton: false) } label: { Label("Other folder…", systemImage: "folder") }
            }
            Flow {
                ForEach(s.config.mac) { p in
                    PresetButton(title: p.name, active: s.activeMacPreset == p.id) { s.openPreset(p) }
                        .help(p.path)
                        .contextMenu {
                            Button("Rename…") { ui.newName = p.name; ui.renaming = p }
                            Button(p.openNewestSubfolder ? "✓ Open newest subfolder" : "Open newest subfolder") { s.toggleNewest(p.id) }
                            Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: p.path)) }
                            Divider()
                            Button("Remove button", role: .destructive) { s.removeMacPreset(p.id) }
                        }
                }
                Button { pickFolder(addAsButton: true) } label: {
                    Label("Add button", systemImage: "plus")
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4])))
                }
                .buttonStyle(.plain)
                .help("Pick a folder and add it as a one-click button")
            }
            HStack(spacing: 6) {
                Button { s.openMac(s.macDir.deletingLastPathComponent()) } label: { Image(systemName: "chevron.up") }
                    .help("Up one folder")
                Text(s.macDir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer()
                Button { s.loadMac() } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
                Button { NSWorkspace.shared.open(s.macDir) } label: { Image(systemName: "arrow.up.forward.app") }.help("Show in Finder")
            }

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(s.macEntries) { e in
                        let sel = s.macSelection.contains(e.url)
                        MacRow(entry: e, selected: sel)
                            .contentShape(Rectangle())
                            .onTapGesture { click(e) }
                            .onDrag {
                                if !s.macSelection.contains(e.url) { s.macSelection = [e.url]; ui.anchor = e.url }
                                return s.beginDrag(e.url)
                            }
                    }
                }
                .padding(4)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay {
                if s.macEntries.isEmpty {
                    Text("No videos in this folder").foregroundStyle(.secondary)
                }
            }

            HStack {
                Text(s.macSelection.isEmpty ? "Click a video to preview · ⌘-click / ⇧-click to pick several · drag them to the phone"
                     : "\(s.macSelection.count) selected")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button {
                    s.sendSelected()
                } label: {
                    Label("Send to phone", systemImage: "arrow.right.circle.fill")
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(s.macSelection.isEmpty || s.phone.serial == nil)
                .help("Send selected to the phone folder on the right (⌘↩)")
            }

            if s.previewURL != nil {
                PlayerView(player: s.player)
                    .frame(height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .alert("Rename button", isPresented: Binding(get: { ui.renaming != nil }, set: { if !$0 { ui.renaming = nil } })) {
            TextField("Name", text: $ui.newName)
            Button("Save") { if let r = ui.renaming { s.renameMacPreset(r.id, to: ui.newName) }; ui.renaming = nil }
            Button("Cancel", role: .cancel) { ui.renaming = nil }
        }
    }

    /// Finder-style click: plain = select one, ⌘ = toggle, ⇧ = range. Double-click a folder opens it.
    private func click(_ e: MacEntry) {
        let ev = NSApp.currentEvent
        let mods = ev?.modifierFlags ?? []
        if e.isDir && (ev?.clickCount ?? 1) >= 2 { s.openMac(e.url); return }
        if mods.contains(.command) {
            if s.macSelection.contains(e.url) { s.macSelection.remove(e.url) } else { s.macSelection.insert(e.url) }
            ui.anchor = e.url
        } else if mods.contains(.shift), let a = ui.anchor,
                  let i = s.macEntries.firstIndex(where: { $0.url == a }),
                  let j = s.macEntries.firstIndex(where: { $0.url == e.url }) {
            s.macSelection = Set(s.macEntries[min(i, j)...max(i, j)].map(\.url))
        } else {
            s.macSelection = [e.url]
            ui.anchor = e.url
        }
    }

    private func pickFolder(addAsButton: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = s.macDir
        panel.prompt = addAsButton ? "Add button" : "Open"
        guard panel.runModal() == .OK, let u = panel.url else { return }
        if addAsButton {
            let p = s.addMacPreset(path: u.path)
            s.openPreset(p)
            ui.newName = p.name
            ui.renaming = p
        } else {
            s.openMac(u)
        }
    }
}

struct MacRow: View {
    let entry: MacEntry
    var selected = false
    @StateObject private var box = ThumbBox()

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.12))
                if entry.isDir {
                    Image(systemName: "folder.fill").font(.title2).foregroundStyle(.blue)
                } else if let img = box.thumb?.image {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: entry.isVideo ? "film" : "doc").foregroundStyle(.secondary)
                }
            }
            .frame(width: 72, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                HStack(spacing: 8) {
                    if let d = box.thumb?.duration { Text(d) }
                    if !entry.isDir { Text(fmtSize(entry.size)) }
                    Text(entry.modified, format: .dateTime.day().month().hour().minute())
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(.white).font(.title3) }
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.accentColor : Color.clear))
        .foregroundStyle(selected ? Color.white : Color.primary)
        .task(id: entry.url) {
            if !entry.isDir { box.thumb = await ThumbCache.shared.get(entry.url, isVideo: entry.isVideo) }
        }
    }
}

// MARK: - Phone pane

struct PhonePane: View {
    @EnvironmentObject var s: AppState
    @StateObject private var drop = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Phone", systemImage: "candybarphone").font(.title2.bold())
                Spacer()
                Button { s.showHistory = true } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                    .help("Videos you sent before, and which phones have them")
            }
            StatusBanner()
            if let serial = s.phone.serial, let sug = s.history.suggestion(for: serial) {
                ResendBanner(session: sug, serial: serial)
            }

            if s.phone.serial != nil {
                Flow {
                    ForEach(s.config.phone) { p in
                        PresetButton(title: p.name, active: s.phoneDir == p.path) { s.openPhone(p.path) }
                            .help(p.path)
                            .contextMenu {
                                Button("Open this folder when the app starts") { s.setDefaultPhone(p.path) }
                                Button("Remove button", role: .destructive) { s.removePhonePreset(p.id) }
                            }
                    }
                    Button { s.addPhonePreset() } label: {
                        Label("Add this folder", systemImage: "plus")
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4])))
                    }
                    .buttonStyle(.plain)
                    .help("Save the phone folder you're in as a button")
                }

                HStack(spacing: 6) {
                    Button { s.phoneUp() } label: { Image(systemName: "chevron.up") }.help("Up one folder")
                    Text(s.phoneDir).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    if s.phoneLoading { ProgressView().controlSize(.small) }
                    Spacer()
                    Button { Task { await s.loadPhone() } } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
                }

                List {
                    ForEach(s.phoneEntries) { e in
                        PhoneRow(entry: e)
                    }
                }
                .overlay {
                    if let err = s.phoneError {
                        Text(err).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                    } else if s.phoneEntries.isEmpty && !s.phoneLoading {
                        Text("Empty folder").foregroundStyle(.secondary)
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: nil) { s.handleDrop($0, to: s.phoneDir) }

                DropZone(targeted: drop.on)
                    .onDrop(of: [.fileURL], isTargeted: $drop.on) { s.handleDrop($0, to: s.phoneDir) }
            } else {
                Spacer()
            }

            TransferList()
        }
        .padding(14)
        .sheet(isPresented: $s.showHistory) { HistoryView().environmentObject(s) }
    }
}

struct PhoneRow: View {
    @EnvironmentObject var s: AppState
    let entry: PhoneEntry
    @StateObject private var target = Flag()

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isDir ? "folder.fill" : "doc")
                .foregroundStyle(entry.isDir ? Color.blue : Color.secondary)
                .frame(width: 22)
            Text(entry.name).lineLimit(1)
            Spacer()
            if !entry.isDir { Text(fmtSize(entry.size)).font(.caption).foregroundStyle(.secondary) }
            Text(entry.modified).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .background(target.on ? Color.accentColor.opacity(0.25) : .clear)
        .onTapGesture { if entry.isDir { s.openPhone(entry.path) } }
        .onDrop(of: [.fileURL], isTargeted: entry.isDir ? $target.on : .constant(false)) { providers in
            s.handleDrop(providers, to: entry.isDir ? entry.path : s.phoneDir)
        }
    }
}

struct DropZone: View {
    @EnvironmentObject var s: AppState
    let targeted: Bool
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrow.down.to.line.circle.fill").font(.system(size: 34))
            Text("Drop videos here").font(.headline)
            Text("→ \(s.phoneDir)").font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 130)
        .foregroundStyle(targeted ? Color.white : Color.accentColor)
        .background(RoundedRectangle(cornerRadius: 12).fill(targeted ? Color.accentColor : Color.accentColor.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8])))
    }
}

struct StatusBanner: View {
    @EnvironmentObject var s: AppState

    var body: some View {
        let (color, title, detail, showRestart) = info
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(color).frame(width: 12, height: 12).padding(.top, 4)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer()
            if showRestart {
                Button("Restart connection") { s.restartADB() }
            }
            if let serial = s.phone.serial {
                Button { renamePhone(serial) } label: { Image(systemName: "pencil") }
                    .help("Give this phone a name (so History can tell your phones apart)")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.12)))
    }

    private var info: (Color, String, String, Bool) {
        switch s.phone {
        case .connected(let serial, let model):
            let name = s.history.phoneNames[serial] ?? (s.phoneName.isEmpty ? model : s.phoneName)
            return (.green, "Connected: \(name)", "Ready. Drag videos onto the drop zone or a folder.", false)
        case .searching:
            return (.gray, "Looking for your phone…", "", false)
        case .noADB:
            return (.red, "adb is missing", "Run in Terminal: brew install android-platform-tools", false)
        case .none:
            return (.orange, "No phone found",
                    "1. Plug in the USB cable (some cables only charge, try another one).\n2. On the phone: Settings → Additional settings → Developer options → USB debugging ON.\n3. Unlock the phone. You don't need to pick \"File transfer\".", true)
        case .unauthorized:
            return (.orange, "Waiting for permission on the phone",
                    "Unlock the phone and tap Allow on \"Allow USB debugging?\" (tick \"Always allow from this computer\"). No popup? Unplug and plug the cable back in.", true)
        case .offline:
            return (.red, "Phone is connected but not responding",
                    "Unplug and replug the cable, or press Restart connection.", true)
        case .noPermission:
            return (.red, "macOS blocked the USB connection", "Press Restart connection, then replug the cable.", true)
        case .other(let st, let msg):
            return (.red, "Phone is in \"\(st)\" mode", msg, true)
        }
    }
}

/// Asks for a phone name with a small text box.
@MainActor func renamePhone(_ serial: String) {
    guard let s = AppState.current else { return }
    let a = NSAlert()
    a.messageText = "Name this phone"
    a.informativeText = "Shown in History, e.g. \"Phone A\" or \"Work phone\". Leave empty to use the model name."
    let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    f.stringValue = s.history.phoneNames[serial] ?? ""
    f.placeholderString = s.history.phoneModels[serial] ?? serial
    a.accessoryView = f
    a.addButton(withTitle: "Save")
    a.addButton(withTitle: "Cancel")
    a.window.initialFirstResponder = f
    if a.runModal() == .alertFirstButtonReturn { s.renamePhone(serial, to: f.stringValue) }
}

/// "You sent 10 videos to Phone A. Send them here too?"
struct ResendBanner: View {
    @EnvironmentObject var s: AppState
    let session: HistorySession
    let serial: String

    var body: some View {
        let missing = session.items.filter { $0.sentTo[serial] == nil && $0.existsOnMac }
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath").font(.title2).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(missing.count) video\(missing.count == 1 ? "" : "s") from your last batch \(missing.count == 1 ? "isn't" : "aren't") on this phone yet")
                    .font(.headline)
                Text("Sent to \(s.history.label(session.phone)) · \(session.started.formatted(.dateTime.day().month().hour().minute()))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Choose…") { s.showHistory = true }
            Button { s.resend(session, items: missing) } label: {
                Label("Send all \(missing.count) here", systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            Button { s.dismissSuggestion(session.id) } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Hide this")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
    }
}

// MARK: - History window

struct HistoryView: View {
    @EnvironmentObject var s: AppState
    @Environment(\.dismiss) private var dismiss
    /// Ticked items per session; filled with "not on this phone yet" when first shown.
    @StateObject private var pick = Picks()
    private var picked: [UUID: Set<UUID>] {
        get { pick.v }
        nonmutating set { pick.v = newValue }
    }

    var body: some View {
        let serial = s.phone.serial
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("History").font(.title2.bold())
                Spacer()
                if !s.history.knownPhones.isEmpty {
                    Menu("Name phones") {
                        ForEach(s.history.knownPhones, id: \.self) { p in
                            Button(s.history.label(p)) { renamePhone(p) }
                        }
                    }
                    .fixedSize()
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(serial == nil ? "Plug in a phone to send videos from here."
                 : "Ticked videos go to \(s.phoneLabel), into the same folder as the first time. Already-there videos start unticked.")
                .font(.callout).foregroundStyle(.secondary)

            if s.history.sessions.isEmpty {
                Spacer()
                Text("Nothing sent yet. Videos you drop on a phone will show up here.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(s.history.sessions) { sess in sessionBox(sess, serial: serial) }
                    }
                    .padding(.vertical, 4)
                }
                HStack {
                    Spacer()
                    Button("Clear history", role: .destructive) {
                        let a = NSAlert()
                        a.messageText = "Clear all history?"
                        a.informativeText = "Your videos stay where they are. Only the list of what was sent is removed."
                        a.addButton(withTitle: "Clear"); a.addButton(withTitle: "Cancel")
                        if a.runModal() == .alertFirstButtonReturn { s.clearHistory(); picked = [:] }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 760, height: 620)
    }

    private func defaultPick(_ sess: HistorySession, _ serial: String?) -> Set<UUID> {
        guard let serial else { return [] }
        return Set(sess.items.filter { $0.sentTo[serial] == nil && $0.existsOnMac }.map(\.id))
    }

    private func binding(_ sess: HistorySession, _ serial: String?, _ item: HistoryItem) -> Binding<Bool> {
        Binding(get: { (picked[sess.id] ?? defaultPick(sess, serial)).contains(item.id) },
                set: { on in
                    var set = picked[sess.id] ?? defaultPick(sess, serial)
                    if on { set.insert(item.id) } else { set.remove(item.id) }
                    picked[sess.id] = set
                })
    }

    @ViewBuilder private func sessionBox(_ sess: HistorySession, serial: String?) -> some View {
        let sel = (picked[sess.id] ?? defaultPick(sess, serial))
        let chosen = sess.items.filter { sel.contains($0.id) && $0.existsOnMac }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(sess.items.count) video\(sess.items.count == 1 ? "" : "s") → \(s.history.label(sess.phone))")
                        .font(.headline)
                    Text(sess.started.formatted(.dateTime.weekday().day().month().hour().minute()))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if serial != nil {
                    Button("All") { picked[sess.id] = Set(sess.items.filter(\.existsOnMac).map(\.id)) }
                    Button("None") { picked[sess.id] = [] }
                    Button {
                        s.resend(sess, items: chosen)
                        picked[sess.id] = nil
                        dismiss()
                    } label: { Label("Send \(chosen.count) to \(s.phoneLabel)", systemImage: "arrow.down.circle.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(chosen.isEmpty || s.phone.serial == nil)
                }
            }
            ForEach(sess.items) { item in
                HStack(spacing: 8) {
                    if serial != nil {
                        Toggle("", isOn: binding(sess, serial, item)).labelsHidden().disabled(!item.existsOnMac)
                    }
                    Image(systemName: item.isDir ? "folder.fill" : "film").foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).lineLimit(1)
                        Text(item.existsOnMac ? "→ \(item.remoteDir)" : "Moved or deleted on the Mac, can't resend")
                            .font(.caption).foregroundStyle(item.existsOnMac ? Color.secondary : Color.red)
                    }
                    Spacer()
                    ForEach(item.sentTo.sorted { $0.value < $1.value }, id: \.key) { p, _ in
                        Label(s.history.label(p), systemImage: "checkmark")
                            .font(.caption.bold()).lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(p == serial ? Color.green.opacity(0.25) : Color.secondary.opacity(0.15)))
                    }
                    if let serial, item.sentTo[serial] == nil {
                        Text("not on \(s.history.label(serial))").font(.caption).foregroundStyle(.orange)
                    }
                }
                .opacity(item.existsOnMac ? 1 : 0.55)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }
}

struct TransferList: View {
    @EnvironmentObject var s: AppState

    var body: some View {
        if !s.transfers.isEmpty {
            let done = s.transfers.filter { $0.status == .done }.count
            let failed = s.transfers.filter { if case .failed = $0.status { return true }; return false }.count
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Transfers · \(done)/\(s.transfers.count) done").font(.headline)
                    Spacer()
                    if failed > 0 { Button("Retry failed") { s.retryFailed() } }
                    if done > 0 { Button("Clear done") { s.clearFinished() } }
                }
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(s.transfers) { t in TransferRow(t: t) }
                    }
                }
                .frame(maxHeight: 170)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
        }
    }
}

struct TransferRow: View {
    let t: Transfer
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                icon
                Text(t.remoteName).lineLimit(1)
                Spacer()
                Text(statusText).font(.caption).foregroundStyle(.secondary)
            }
            if t.status == .sending {
                if t.isDir { ProgressView().progressViewStyle(.linear) }
                else { ProgressView(value: t.fraction) }
            }
            if case .failed(let m) = t.status {
                Text(m).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var icon: some View {
        switch t.status {
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case .sending: Image(systemName: "arrow.up.circle").foregroundStyle(Color.accentColor)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    private var statusText: String {
        switch t.status {
        case .waiting: return "waiting"
        case .sending: return t.isDir ? "sending…" : "\(fmtSize(t.sent)) / \(fmtSize(t.size))"
        case .done: return "done → \(t.remoteDir)"
        case .failed: return "failed"
        }
    }
}

/// AppKit player view (SwiftUI's VideoPlayer crashes in builds made without Xcode).
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .inline
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}

final class MacUI: ObservableObject {
    @Published var anchor: URL?
    @Published var renaming: MacPreset?
    @Published var newName = ""
}
final class ThumbBox: ObservableObject { @Published var thumb: Thumb? }
final class Flag: ObservableObject { @Published var on = false }
final class Picks: ObservableObject { @Published var v: [UUID: Set<UUID>] = [:] }
