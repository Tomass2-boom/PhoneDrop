import Foundation
import Network
import CryptoKit

/// Receives files from PhoneDrop on the phone over the local network (see android/…/Sender.java
/// for the wire format). Only something holding the shared key can deliver a file.
final class AutoSend: @unchecked Sendable {
    static let shared = AutoSend()
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PhoneDrop", isDirectory: true)
    /// Finished files are put here; `Inbox` picks them up.
    static let folder = support.appendingPathComponent("Received", isDirectory: true)

    static let inbox = support.appendingPathComponent("Inbox", isDirectory: true)

    private let queue = DispatchQueue(label: "phonedrop.receive")
    private var listener: NWListener?
    private var wanted = false
    /// A file came in that is already here. Set once, before listening starts.
    var onRepeat: @Sendable () -> Void = {}

    /// The key android/build.sh made; nil until the phone app has been built once.
    private static var key: SymmetricKey? {
        guard let hex = try? String(contentsOf: support.appendingPathComponent("key"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), hex.count == 64 else { return nil }
        let chars = Array(hex)
        let bytes = stride(from: 0, to: 64, by: 2).compactMap { UInt8(String(chars[$0...$0 + 1]), radix: 16) }
        return bytes.count == 32 ? SymmetricKey(data: bytes) : nil
    }

    static var isSetUp: Bool { key != nil }

    func set(_ on: Bool) {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            wanted = on
            guard on, let key = Self.key else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            // Half-received files from a crash or quit.
            for f in (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
            where f.pathExtension == "part" { try? fm.removeItem(at: f) }
            listen(key)
        }
    }

    private func listen(_ key: SymmetricKey) {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true   // notice a phone that left mid-file
        tcp.keepaliveIdle = 30
        guard let l = try? NWListener(using: NWParameters(tls: nil, tcp: tcp)) else { return }
        l.service = NWListener.Service(name: "PhoneDrop", type: "_phonedrop._tcp")
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard case .failed = state, let self, let l, self.listener === l else { return }
            l.cancel()
            self.listener = nil
            self.queue.asyncAfter(deadline: .now() + 3) {
                if self.wanted, self.listener == nil { self.listen(key) }
            }
        }
        l.newConnectionHandler = { [queue] c in Incoming(c, key: key, queue: queue).start() }
        l.start(queue: queue)
        listener = l
    }
}

/// One file arriving on one connection.
private final class Incoming: @unchecked Sendable {
    private let connection: NWConnection
    private let key: SymmetricKey
    private let queue: DispatchQueue
    private var salt = Data()
    private var chunk: UInt32 = 0
    private var expected = 0, written = 0
    private var name = ""
    private var handle: FileHandle?
    /// Hidden while incomplete, so `Inbox` leaves it alone.
    private let partial = AutoSend.folder.appendingPathComponent(".\(UUID().uuidString).part")

    init(_ c: NWConnection, key: SymmetricKey, queue: DispatchQueue) {
        connection = c; self.key = key; self.queue = queue
    }

    func start() {
        connection.start(queue: queue)
        read(12) { [self] head in
            guard head.prefix(4) == Data("PDR1".utf8) else { return fail() }
            salt = Data(head.suffix(8))
            next()
        }
    }

    private func read(_ count: Int, _ then: @escaping @Sendable (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [self] data, _, _, _ in
            guard let data, data.count == count else { return fail() }
            then(data)
        }
    }

    private func next() {
        read(4) { [self] prefix in
            let length = prefix.reduce(0) { $0 << 8 | Int($1) }
            guard length > 16, length <= (1 << 20) + 16 else { return fail() }
            read(length) { [self] sealed in
                var nonce = salt
                withUnsafeBytes(of: chunk.bigEndian) { nonce.append(contentsOf: $0) }
                guard let n = try? AES.GCM.Nonce(data: nonce),
                      let box = try? AES.GCM.SealedBox(nonce: n, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
                      let plain = try? AES.GCM.open(box, using: key) else { return fail() }
                if chunk == 0 { guard begin(plain) else { return fail() } }
                else {
                    guard (try? handle?.write(contentsOf: plain)) != nil else { return fail() }
                    written += plain.count
                }
                chunk += 1
                if written == expected { finish() } else if written < expected { next() } else { fail() }
            }
        }
    }

    private func begin(_ header: Data) -> Bool {
        let parts = String(decoding: header, as: UTF8.self).split(separator: "\n", maxSplits: 1).map(String.init)
        guard parts.count == 2, let size = Int(parts[0]), size > 0 else { return false }
        expected = size
        name = (parts[1] as NSString).lastPathComponent
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "photo.jpg" }
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else { return false }
        handle = try? FileHandle(forWritingTo: partial)
        return handle != nil
    }

    private func finish() {
        try? handle?.close()
        // Sent again because our answer got lost, or already here by AirDrop: confirm it, keep one copy.
        if [AutoSend.folder, AutoSend.inbox].contains(where: {
            FileManager.default.contentsEqual(atPath: $0.appendingPathComponent(name).path, andPath: partial.path)
        }) {
            try? FileManager.default.removeItem(at: partial)
            AutoSend.shared.onRepeat()
            return confirm()
        }
        var target = AutoSend.folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: target.path) {
            target = AutoSend.folder.appendingPathComponent("\(UUID().uuidString.prefix(4)) \(name)")
        }
        guard (try? FileManager.default.moveItem(at: partial, to: target)) != nil else { return fail() }
        confirm()
    }

    private func confirm() {
        let reply = Data(HMAC<SHA256>.authenticationCode(for: salt, using: key))
        connection.send(content: reply, isComplete: true, completion: .contentProcessed { [self] _ in connection.cancel() })
    }

    private func fail() {
        try? handle?.close()
        try? FileManager.default.removeItem(at: partial)
        connection.cancel()
    }
}
