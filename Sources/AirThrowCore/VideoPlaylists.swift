import Foundation

public struct VideoPlaylist: Codable, Equatable, Identifiable, Sendable {
    public struct Entry: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let historyID: UUID
        public let title: String
        public init(id: UUID = UUID(), historyID: UUID, title: String) {
            self.id = id; self.historyID = historyID; self.title = title
        }
    }
    public let id: UUID
    public var name: String
    public var entries: [Entry]
    public init(id: UUID = UUID(), name: String, entries: [Entry] = []) {
        self.id = id; self.name = name; self.entries = entries
    }
}

/// Sources stay in the existing history/Keychain store; this store contains only opaque references.
@MainActor
public final class VideoPlaylistStore {
    public static let maximumPlaylists = 50
    public static let maximumEntries = 100
    public static let maximumTotalEntries = 1_000
    private static let key = "videoPlaylists.v1"
    private struct Document: Codable { let version: Int; let playlists: [VideoPlaylist] }
    private let defaults: UserDefaults?
    public private(set) var playlists: [VideoPlaylist] = []
    public var historyIDs: Set<UUID> { Set(playlists.flatMap { $0.entries.map(\.historyID) }) }
    public var retainedHistoryIDs: Set<UUID>? { isReadOnly ? nil : historyIDs }
    public private(set) var isReadOnly = false

    public init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        guard let stored = defaults?.object(forKey: Self.key) else { return }
        guard let data = stored as? Data, data.count <= 1_048_576 else { isReadOnly = true; return }
        // Accept unwrapped v0 data; write the versioned document only after an edit.
        if let document = try? JSONDecoder().decode(Document.self, from: data) {
            guard document.version == 1 else { isReadOnly = true; return }
            playlists = document.playlists
        } else if let legacy = try? JSONDecoder().decode([VideoPlaylist].self, from: data) {
            playlists = legacy
        } else { isReadOnly = true; return }
        if !Self.valid(playlists) { playlists = []; isReadOnly = true }
    }

    public func validateCreate(name: String, entries: [VideoPlaylist.Entry]) throws {
        _ = try encoded(playlists + [VideoPlaylist(name: try Self.name(name), entries: entries)])
    }
    public func validateAppend(_ entries: [VideoPlaylist.Entry], to id: UUID) throws {
        var next = playlists
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw Self.missing }
        next[index].entries.append(contentsOf: entries)
        _ = try encoded(next)
    }

    @discardableResult
    public func create(name: String, entries: [VideoPlaylist.Entry] = []) throws -> UUID {
        let playlist = VideoPlaylist(name: try Self.name(name), entries: entries)
        try save(playlists + [playlist])
        return playlist.id
    }
    public func rename(_ id: UUID, name: String) throws {
        var next = playlists
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw Self.missing }
        next[index].name = try Self.name(name)
        try save(next)
    }
    public func remove(_ id: UUID) throws {
        guard playlists.contains(where: { $0.id == id }) else { throw Self.missing }
        try save(playlists.filter { $0.id != id })
    }
    public func append(_ entries: [VideoPlaylist.Entry], to id: UUID) throws {
        try edit(id) { $0.entries.append(contentsOf: entries) }
    }
    public func removeEntry(_ entryID: UUID, from id: UUID) throws {
        try edit(id) { $0.entries.removeAll { $0.id == entryID } }
    }
    public func moveEntries(in id: UUID, from offsets: IndexSet, to destination: Int) throws {
        try edit(id) { playlist in
            guard destination >= 0, destination <= playlist.entries.count,
                  offsets.allSatisfy({ playlist.entries.indices.contains($0) }) else { throw Self.missing }
            let moving = offsets.map { playlist.entries[$0] }
            for index in offsets.reversed() { playlist.entries.remove(at: index) }
            playlist.entries.insert(contentsOf: moving, at: destination - offsets.filter { $0 < destination }.count)
        }
    }
    private func edit(_ id: UUID, update: (inout VideoPlaylist) throws -> Void) throws {
        var next = playlists
        guard let index = next.firstIndex(where: { $0.id == id }) else { throw Self.missing }
        try update(&next[index]); try save(next)
    }
    private func save(_ next: [VideoPlaylist]) throws {
        let data = try encoded(next)
        defaults?.set(data, forKey: Self.key)
        playlists = next
    }
    private func encoded(_ next: [VideoPlaylist]) throws -> Data {
        guard !isReadOnly else { throw AppFailure(.invalidRequest, "Saved playlists could not be read. Your saved data has been preserved.") }
        guard Self.valid(next) else {
            throw AppFailure(.invalidRequest, "Use up to 50 playlists, 100 videos per playlist and 1,000 videos in total.")
        }
        let data = try JSONEncoder().encode(Document(version: 1, playlists: next))
        guard data.count <= 1_048_576 else { throw Self.missing }
        return data
    }
    private static var missing: AppFailure { AppFailure(.invalidRequest, "This playlist or video is no longer available.") }
    private static func name(_ text: String) throws -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 100,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw AppFailure(.invalidRequest, "Enter a playlist name of 1–100 characters.")
        }
        return value
    }
    private static func valid(_ playlists: [VideoPlaylist]) -> Bool {
        guard playlists.count <= maximumPlaylists, Set(playlists.map(\.id)).count == playlists.count,
              playlists.reduce(0, { $0 + $1.entries.count }) <= maximumTotalEntries else { return false }
        return playlists.allSatisfy { playlist in
            (try? name(playlist.name)) == playlist.name && playlist.entries.count <= maximumEntries
                && Set(playlist.entries.map(\.id)).count == playlist.entries.count
                && playlist.entries.allSatisfy { entry in
                    !entry.title.isEmpty && entry.title.count <= 200
                        && entry.title.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
                }
        }
    }
}
