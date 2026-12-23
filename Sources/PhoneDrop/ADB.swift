import Foundation

struct CmdResult {
    let status: Int32
    let out: String
    let err: String
    var ok: Bool { status == 0 }
    var message: String {
        let t = (err.isEmpty ? out : err).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.split(separator: "\n").last.map(String.init) ?? t
    }
}

enum Shell {
    /// Runs a command. With a timeout, a hung process is killed so callers never wait forever.
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval? = nil) async -> CmdResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                let o = Pipe(), e = Pipe()
                p.standardOutput = o
                p.standardError = e
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    cont.resume(returning: CmdResult(status: -1, out: "", err: error.localizedDescription))
                    return
                }
                if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if p.isRunning { p.terminate() }
                    }
                }
                var errData = Data()
                let g = DispatchGroup()
                g.enter()
                DispatchQueue.global().async {
                    errData = e.fileHandleForReading.readDataToEndOfFile()
                    g.leave()
                }
                let outData = o.fileHandleForReading.readDataToEndOfFile()
                g.wait()
                p.waitUntilExit()
                cont.resume(returning: CmdResult(status: p.terminationStatus,
                                                 out: String(decoding: outData, as: UTF8.self),
                                                 err: String(decoding: errData, as: UTF8.self)))
            }
        }
    }
}

enum PhoneState: Equatable {
    case noADB
    case searching
    case none
    case unauthorized(String)
    case offline(String)
    case noPermission(String)
    case other(String, String)
    case connected(serial: String, model: String)

    var serial: String? {
        if case let .connected(s, _) = self { return s }
        return nil
    }
}

struct PhoneEntry: Identifiable, Hashable {
    var id: String { path }
    let name: String
    let path: String
    let isDir: Bool
    let size: Int64
    let modified: String
}

enum ADB {
    static let path: String? = {
        let home = NSHomeDirectory()
        return ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                home + "/Library/Android/sdk/platform-tools/adb"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Single-quote a string for the phone's sh.
    static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quick adb calls get a time limit; long transfers pass timeout: nil.
    static func run(_ args: [String], timeout: TimeInterval? = 20) async -> CmdResult {
        guard let p = path else { return CmdResult(status: -1, out: "", err: "adb not found") }
        return await Shell.run(p, args, timeout: timeout)
    }

    static func shell(_ serial: String, _ cmd: String) async -> CmdResult {
        await run(["-s", serial, "shell", cmd])
    }

    static func devices() async -> PhoneState {
        guard path != nil else { return .noADB }
        let r = await run(["devices", "-l"], timeout: 8)
        if !r.ok { return .other("adb error", r.message) }
        var found: [PhoneState] = []
        for raw in r.out.split(separator: "\n").dropFirst() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("*") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let model = parts.first(where: { $0.hasPrefix("model:") })
                .map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") } ?? serial
            switch parts[1] {
            case "device": found.append(.connected(serial: serial, model: model))
            case "unauthorized", "authorizing": found.append(.unauthorized(serial))
            case "offline": found.append(.offline(serial))
            case "no": found.append(.noPermission(serial))
            default: found.append(.other(parts[1], serial))
            }
        }
        if let c = found.first(where: { $0.serial != nil }) { return c }
        return found.first ?? .none
    }

    static func list(_ serial: String, _ dir: String) async -> Result<[PhoneEntry], ADBError> {
        let d = dir.hasSuffix("/") ? dir : dir + "/"
        let r = await shell(serial, "ls -lA \(q(d))")
        if !r.ok && r.out.isEmpty { return .failure(ADBError(message: r.message)) }
        var entries: [PhoneEntry] = []
        for raw in r.out.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("total") { continue }
            let f = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true).map(String.init)
            guard f.count == 8 else { continue }
            var name = f[7]
            if f[0].hasPrefix("l"), let r = name.range(of: " -> ") { name = String(name[..<r.lowerBound]) }
            let isDir = f[0].hasPrefix("d") || f[0].hasPrefix("l")
            entries.append(PhoneEntry(name: name, path: d + name, isDir: isDir,
                                      size: Int64(f[4]) ?? 0, modified: f[5] + " " + f[6]))
        }
        entries.sort {
            if $0.isDir != $1.isDir { return $0.isDir && !$1.isDir }
            return $0.modified > $1.modified
        }
        return .success(entries)
    }

    static func exists(_ serial: String, _ path: String) async -> Bool {
        let r = await shell(serial, "[ -e \(q(path)) ] && echo YES")
        return r.out.contains("YES")
    }

    static func uniqueName(_ serial: String, dir: String, name: String) async -> String {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = name
        var n = 2
        while await exists(serial, dir + "/" + candidate) {
            candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }

    static func remoteSize(_ serial: String, _ path: String) async -> Int64? {
        let r = await shell(serial, "stat -c %s \(q(path)) 2>/dev/null")
        return Int64(r.out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func push(_ serial: String, local: URL, remote: String,
                     progress: @escaping @Sendable (Int64) -> Void) async -> CmdResult {
        let pushTask = Task { await run(["-s", serial, "push", local.path, remote], timeout: nil) }
        let poller = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { break }
                if let n = await remoteSize(serial, remote) { progress(n) }
            }
        }
        let r = await pushTask.value
        poller.cancel()
        return r
    }

    /// Ask the phone to index the new file so it shows in Gallery / TikTok.
    static func scan(_ serial: String, _ path: String) async {
        let enc = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        _ = await shell(serial, "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \(q("file://" + enc))")
    }

    static func restartServer() async {
        _ = await run(["kill-server"])
        _ = await run(["start-server"])
    }

    /// Turn raw adb errors into plain words.
    static func friendly(_ msg: String) -> String {
        let m = msg.lowercased()
        if m.contains("no space") { return "Phone storage is full." }
        if m.contains("no devices") || m.contains("not found") && m.contains("device") || m.contains("offline") {
            return "Phone disconnected during transfer. Replug the cable and press Retry."
        }
        if m.contains("permission denied") || m.contains("read-only") {
            return "Android won't let apps write in this folder. Pick DCIM, Movies or Download."
        }
        if m.contains("unauthorized") { return "Tap Allow on the phone's USB debugging popup." }
        return msg
    }
}

struct ADBError: Error { let message: String }
