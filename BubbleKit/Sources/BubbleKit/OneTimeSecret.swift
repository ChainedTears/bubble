import Foundation

/// A secret built into one copy of the phone app, so that it connects without
/// a code. The first phone to use it is remembered and the secret is deleted.
/// Unused, it stops working after a week.
public struct OneTimeSecret: Sendable {
    static let lifetime: TimeInterval = 7 * 86400
    let file: URL
    public init(file: URL) { self.file = file }

    /// Replaces any earlier one.
    public func create() -> Data? {
        let s = Data.random(32)
        try? FileManager.default.removeItem(at: file)
        return FileManager.default.createFile(atPath: file.path, contents: s, attributes: [.posixPermissions: 0o600]) ? s : nil
    }
    var current: Data? {
        guard let made = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date,
              abs(made.timeIntervalSinceNow) < Self.lifetime, let d = try? Data(contentsOf: file), d.count == 32 else { return nil }
        return d
    }
    /// False if it couldn't be deleted; then it must not be accepted either.
    func spend() -> Bool { (try? FileManager.default.removeItem(at: file)) != nil }
}
