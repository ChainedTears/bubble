import Foundation

/// Sends and receives files over the control channel. Only a little is ever
/// on its way at once, so that clicks and keys sent meanwhile aren't held up.
public final class FileTransfers: @unchecked Sendable {
    public struct Progress: Equatable, Sendable, Identifiable {
        public enum State: Equatable, Sendable { case moving, done, failed }
        public let id: UInt32
        public let name: String
        public let incoming: Bool
        public var size: Int64, moved: Int64
        public var state: State
        /// Where a received file ended up.
        public var file: URL?
        public var fraction: Double { size > 0 ? min(1, Double(moved) / Double(size)) : state == .done ? 1 : 0 }
    }

    static let part = 48 << 10, window: Int64 = 288 << 10
    private struct Outgoing { let handle: FileHandle; var sent: Int64 = 0, acked: Int64 = 0, ended = false; let cleanUp: @Sendable () -> Void }
    private struct Incoming { let handle: FileHandle; let temporary: URL }

    private let queue = DispatchQueue(label: "bubble.files", qos: .utility)
    private let folder: URL
    private let send: @Sendable (ControlMessage) -> Void
    private let changed: @Sendable (Progress) -> Void
    private var outgoing: [UInt32: Outgoing] = [:], incoming: [UInt32: Incoming] = [:], progress: [UInt32: Progress] = [:]

    public init(folder: URL, send: @escaping @Sendable (ControlMessage) -> Void, changed: @escaping @Sendable (Progress) -> Void) {
        self.folder = folder; self.send = send; self.changed = changed
    }

    /// `cleanUp` runs once the file is no longer needed.
    public func send(_ file: URL, name: String? = nil, cleanUp: @escaping @Sendable () -> Void = {}) {
        queue.async { [self] in
            let id = UInt32.random(in: 1...UInt32.max), name = name ?? file.lastPathComponent
            var p = Progress(id: id, name: name, incoming: false, size: 0, moved: 0, state: .moving)
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true,
                  let h = try? FileHandle(forReadingFrom: file) else {
                p.state = .failed
                changed(p)
                return cleanUp()
            }
            p.size = Int64(values.fileSize ?? 0)
            progress[id] = p
            outgoing[id] = Outgoing(handle: h, cleanUp: cleanUp)
            changed(p)
            send(.fileStart(id: id, name: name, size: p.size))
            pump(id)
        }
    }

    private func pump(_ id: UInt32) {
        guard var o = outgoing[id] else { return }
        while !o.ended, o.sent - o.acked < Self.window {
            guard let d = try? o.handle.read(upToCount: Self.part) else {
                if (try? o.handle.offset()) == nil { return stop(id, tell: true) }
                o.ended = true // nothing left
                send(.fileEnd(id: id))
                break
            }
            if d.isEmpty { o.ended = true; send(.fileEnd(id: id)); break }
            o.sent += Int64(d.count)
            send(.filePart(id: id, data: d))
        }
        outgoing[id] = o
    }

    public func cancel(_ id: UInt32) { queue.async { self.stop(id, tell: true) } }
    /// The connection has gone.
    public func stopAll() { queue.async { for id in Array(self.outgoing.keys) + Array(self.incoming.keys) { self.stop(id, tell: false) } } }

    private func stop(_ id: UInt32, tell: Bool) {
        if let o = outgoing.removeValue(forKey: id) { try? o.handle.close(); o.cleanUp() }
        if let i = incoming.removeValue(forKey: id) { try? i.handle.close(); try? FileManager.default.removeItem(at: i.temporary) }
        if tell { send(.fileStop(id: id)) }
        if var p = progress.removeValue(forKey: id), p.state == .moving { p.state = .failed; changed(p) }
    }

    /// True if the message was about a file.
    public func received(_ m: ControlMessage) -> Bool {
        switch m {
        case .fileStart, .filePart, .fileEnd, .fileAck, .fileDone, .fileStop: queue.async { self.handle(m) }; return true
        default: return false
        }
    }

    private func handle(_ m: ControlMessage) {
        switch m {
        case .fileStart(let id, let name, let size):
            guard incoming[id] == nil, outgoing[id] == nil, incoming.count < 64 else { return }
            let clean = Self.safe(name), t = folder.appending(path: ".bubble-\(id).part")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: t.path, contents: nil), let h = try? FileHandle(forWritingTo: t) else { return send(.fileStop(id: id)) }
            incoming[id] = Incoming(handle: h, temporary: t)
            let p = Progress(id: id, name: clean, incoming: true, size: max(0, size), moved: 0, state: .moving)
            progress[id] = p
            changed(p)
        case .filePart(let id, let data):
            guard let i = incoming[id], var p = progress[id] else { return }
            do { try i.handle.write(contentsOf: data) } catch { return stop(id, tell: true) }
            p.moved += Int64(data.count)
            progress[id] = p
            send(.fileAck(id: id, received: p.moved))
            changed(p)
        case .fileEnd(let id):
            guard let i = incoming.removeValue(forKey: id), var p = progress.removeValue(forKey: id) else { return }
            try? i.handle.close()
            if p.moved == p.size, let f = Self.place(i.temporary, in: folder, as: p.name) {
                p.state = .done; p.file = f
                send(.fileDone(id: id))
            } else {
                try? FileManager.default.removeItem(at: i.temporary)
                p.state = .failed
                send(.fileStop(id: id))
            }
            changed(p)
        case .fileAck(let id, let received):
            guard var o = outgoing[id], var p = progress[id], received > o.acked, received <= o.sent else { return }
            o.acked = received
            outgoing[id] = o
            p.moved = received
            progress[id] = p
            changed(p)
            pump(id)
        case .fileDone(let id):
            guard let o = outgoing.removeValue(forKey: id), var p = progress.removeValue(forKey: id) else { return }
            try? o.handle.close()
            o.cleanUp()
            p.moved = p.size; p.state = .done
            changed(p)
        case .fileStop(let id): stop(id, tell: false)
        default: break
        }
    }

    /// A name from the other side is never a path, nor hidden.
    static func safe(_ name: String) -> String {
        var s = String(name.map { c in "/\\:".contains(c) || c.unicodeScalars.contains { $0.properties.generalCategory == .control } ? "_" : c })
        while s.hasPrefix(".") { s.removeFirst() }
        while s.utf8.count > 200 { s.removeFirst() } // keeps the extension
        return s.trimmingCharacters(in: .whitespaces).isEmpty ? "File" : s
    }

    /// Never over an existing file.
    static func place(_ t: URL, in folder: URL, as name: String) -> URL? {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for n in 1..<1000 {
            let f = folder.appending(path: n == 1 ? name : ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            if FileManager.default.fileExists(atPath: f.path) { continue }
            if (try? FileManager.default.moveItem(at: t, to: f)) != nil { return f }
        }
        return nil
    }
}
