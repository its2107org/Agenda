import Foundation

/// What the owner has said, typed or been offered but not added yet. Kept in a small file so closing the app
/// (or iOS closing it) never loses it.
struct Waiting: Codable, Equatable {
    /// Words handed to the sorter that haven't been sorted yet.
    struct Words: Codable, Equatable, Identifiable {
        var id = UUID()
        var text: String
        var source: Item.Source
    }

    /// A brain dump still being written or spoken.
    var draft = ""
    var words: [Words] = []
    /// Suggestions waiting to be checked and added.
    var proposals: [Proposal] = []
    var note: String?

    static let fileURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("waiting.json")

    /// Nil if the file is there but can't be read just now (nothing should be saved over it until it can).
    static func load(from url: URL = fileURL) -> Waiting? {
        guard FileManager.default.fileExists(atPath: url.path) else { return Waiting() }
        guard let raw = try? Data(contentsOf: url) else { return nil }
        // One that can't be understood any more is of no use: start afresh.
        return (try? JSONDecoder().decode(Waiting.self, from: raw)) ?? Waiting()
    }

    @discardableResult
    func save(to url: URL = fileURL) -> Bool {
        do {
            if self == Waiting() {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                return true
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }
}
