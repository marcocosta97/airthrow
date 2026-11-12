import Foundation
#if SWIFT_PACKAGE
import AirThrowCore
#endif

@MainActor
private final class SyntheticCredentials: MediaHistoryCredentials {
    private var sources: [String: URL] = [:]
    var reads = 0
    var saves = 0
    func save(_ source: URL, reference: String) throws { sources[reference] = source; saves += 1 }
    func source(reference: String) throws -> URL {
        reads += 1
        guard let source = sources[reference] else { throw MediaHistoryCredentialFailure.unavailable }
        return source
    }
    func remove(reference: String) throws { sources[reference] = nil }
}

@main
struct VideoPlaylistChecks {
    @MainActor static func main() throws {
        let suite = "airthrow.playlist-checks." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func rejected(_ action: () throws -> Void) {
            do { try action(); preconditionFailure("Invalid playlist input was accepted") } catch {}
        }
        let store = VideoPlaylistStore(defaults: defaults)
        let a = VideoPlaylist.Entry(historyID: UUID(), title: "First")
        let b = VideoPlaylist.Entry(historyID: UUID(), title: "Second")
        let c = VideoPlaylist.Entry(historyID: UUID(), title: "Third")
        let id = try store.create(name: "  Films  ", entries: [a, b, c])
        let other = try store.create(name: "Weekend")
        precondition(store.playlists.map(\.name) == ["Films", "Weekend"])
        try store.rename(id, name: "Evening")
        try store.moveEntries(in: id, from: IndexSet([0, 2]), to: 3)
        precondition(store.playlists[0].entries.map(\.id) == [b.id, a.id, c.id])
        try store.moveEntries(in: id, from: IndexSet(integer: 2), to: 0)
        precondition(store.playlists[0].entries.map(\.id) == [c.id, b.id, a.id])
        let beforeInvalid = store.playlists
        rejected { try store.moveEntries(in: id, from: IndexSet(integer: 99), to: 0) }
        rejected { try store.moveEntries(in: id, from: IndexSet(integer: 0), to: 9) }
        rejected { try store.append([a], to: id) }
        rejected { try store.rename(id, name: "\n") }
        rejected { try store.rename(id, name: String(repeating: "x", count: 101)) }
        rejected { try store.rename(id, name: "Bad\u{0000}name") }
        precondition(store.playlists == beforeInvalid)
        let reopened = VideoPlaylistStore(defaults: defaults)
        precondition(reopened.playlists == store.playlists && reopened.historyIDs == Set([a.historyID, b.historyID, c.historyID]))
        try store.removeEntry(b.id, from: id)
        try store.remove(other)
        precondition(store.playlists.count == 1 && !store.historyIDs.contains(b.historyID))
        print("PASS named playlists, stable references, order, rename/delete and restart persistence")

        // Legacy arrays migrate on the first edit; unknown/corrupt documents stay untouched.
        let legacy = try JSONEncoder().encode(store.playlists)
        defaults.set(legacy, forKey: "videoPlaylists.v1")
        let migrated = VideoPlaylistStore(defaults: defaults)
        precondition(migrated.playlists == store.playlists)
        precondition(defaults.data(forKey: "videoPlaylists.v1") == legacy)
        try migrated.rename(id, name: "Migrated")
        let document = try JSONSerialization.jsonObject(with: defaults.data(forKey: "videoPlaylists.v1")!) as! [String: Any]
        precondition(document["version"] as? Int == 1)
        let unknown = Data("{\"version\":99,\"playlists\":[]}".utf8)
        for invalid in [unknown, Data("broken".utf8), Data(repeating: 0, count: 1_048_577)] {
            defaults.set(invalid, forKey: "videoPlaylists.v1")
            let unreadable = VideoPlaylistStore(defaults: defaults)
            precondition(unreadable.isReadOnly)
            rejected { _ = try unreadable.create(name: "Keep data") }
            precondition(defaults.data(forKey: "videoPlaylists.v1") == invalid)
        }
        defaults.set(try JSONEncoder().encode([store.playlists[0], store.playlists[0]]), forKey: "videoPlaylists.v1")
        precondition(VideoPlaylistStore(defaults: defaults).isReadOnly)
        print("PASS legacy migration, malformed/oversized/duplicate input and future-version preservation")

        let bounded = VideoPlaylistStore(defaults: nil)
        let many = (0..<100).map { VideoPlaylist.Entry(historyID: UUID(), title: "Video \($0)") }
        for i in 0..<10 { _ = try bounded.create(name: "List \(i)", entries: many) }
        rejected { _ = try bounded.create(name: "Overflow", entries: [a]) }
        rejected { try bounded.append([a], to: bounded.playlists[0].id) }
        for i in 10..<50 { _ = try bounded.create(name: "List \(i)") }
        rejected { _ = try bounded.create(name: "Too many") }
        print("PASS per-playlist, total-entry and playlist-count bounds")

        defaults.removeObject(forKey: "videoPlaylists.v1")
        let credentials = SyntheticCredentials()
        let history = MediaHistoryStore(defaults: defaults, credentials: credentials)
        let secret = URL(string: "https://fixture.invalid/video.mp4?username=synthetic-user&password=synthetic-secret")!
        let historyID = history.record(secret, title: "Protected video", kind: .video, retainForPlaylist: true)!
        let safe = VideoPlaylistStore(defaults: defaults)
        let safeID = try safe.create(name: "Protected", entries: [VideoPlaylist.Entry(historyID: historyID, title: "Protected video")])
        history.retainPlaylistEntries(safe.historyIDs)
        let historyPayload = String(decoding: defaults.data(forKey: "mediaHistory.v1")!, as: UTF8.self)
        precondition(!historyPayload.contains("synthetic-secret") && !historyPayload.contains("synthetic-user"))
        let payload = String(decoding: defaults.data(forKey: "videoPlaylists.v1")!, as: UTF8.self)
        precondition(!payload.contains("fixture.invalid") && !payload.contains("synthetic-secret") && !payload.contains("https"))
        for i in 0..<110 { history.record(URL(string: "https://fixture.invalid/\(i).mp4")!, title: "Video \(i)", kind: .video) }
        precondition(history.entries.contains { $0.id == historyID })
        precondition(history.entries.count <= MediaHistoryStore.maximumEntries + safe.historyIDs.count)
        let reads = credentials.reads
        let reloadedHistory = MediaHistoryStore(defaults: defaults, credentials: credentials, retainedEntryIDs: safe.historyIDs)
        precondition(reloadedHistory.entries.contains { $0.id == historyID })
        let reloadedSafe = VideoPlaylistStore(defaults: defaults)
        try reloadedSafe.rename(safeID, name: "Still safe")
        precondition(credentials.reads == reads && credentials.saves == 1)
        let saved = reloadedHistory.entries.first { $0.id == historyID }!
        let restoredSource = try reloadedHistory.source(for: saved)
        precondition(restoredSource == secret)
        reloadedHistory.remove(historyID)
        precondition(!reloadedHistory.entries.contains { $0.id == historyID })
        precondition(reloadedSafe.playlists[0].entries[0].historyID == historyID)
        print("PASS no URL/secret playlist persistence, retained sources survive history churn/restart, explicit source removal")
    }
}
