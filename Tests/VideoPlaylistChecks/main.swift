import Foundation
#if SWIFT_PACKAGE
import AirThrowCore
#endif

@MainActor
private final class SyntheticCredentials: MediaHistoryCredentials {
    var sources: [String: URL] = [:]
    var failSaveAt: Int?
    var reads = 0
    var saves = 0
    func save(_ source: URL, reference: String) throws {
        saves += 1
        if saves == failSaveAt { throw MediaHistoryCredentialFailure.unavailable }
        sources[reference] = source
    }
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
        try preservationAndRollbackChecks()

    }
    @MainActor private static func preservationAndRollbackChecks() throws {
        let suite = "airthrow.playlist-preservation." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = SyntheticCredentials()
        for broken: Any in [Data("[{}]".utf8), "unknown format"] {
            defaults.set(broken, forKey: "mediaHistory.v1")
            let preserved = MediaHistoryStore(defaults: defaults, credentials: credentials)
            preserved.retainPlaylistEntries([])
            precondition(preserved.isReadOnly && preserved.entries.isEmpty)
            precondition(preserved.record(URL(string: "https://fixture.invalid/new.mp4")!, title: "New", kind: .video) == nil)
            preserved.clearIncludingPinned()
            precondition((broken as AnyObject).isEqual(defaults.object(forKey: "mediaHistory.v1")))
        }
        defaults.removeObject(forKey: "mediaHistory.v1")
        print("PASS unreadable history survives launch, playlist refresh and writes")
        let original = MediaHistoryStore(defaults: defaults, credentials: credentials)
        let protected = URL(string: "https://fixture.invalid/old.mp4?username=fixture&password=synthetic")!
        let oldID = original.record(protected, title: "Saved older video", kind: .video, retainForPlaylist: true)!
        let playlists = VideoPlaylistStore(defaults: defaults)
        _ = try playlists.create(name: "Saved", entries: [.init(historyID: oldID, title: "Saved older video")])
        original.retainPlaylistEntries(playlists.historyIDs)
        for i in 0..<100 {
            original.record(URL(string: "https://fixture.invalid/recent-\(i).mp4")!, title: "Recent \(i)", kind: .video)
        }
        precondition(original.entries.count == 101)
        let validPlaylistData = defaults.data(forKey: "videoPlaylists.v1")!
        let originalSecrets = credentials.sources
        let unreadableValues: [NSObject] = [
            Data("{\"version\":99,\"playlists\":[]}".utf8) as NSData,
            Data("broken".utf8) as NSData,
            Data(repeating: 0, count: 1_048_577) as NSData,
            "wrong property-list type" as NSString
        ]
        for unreadable in unreadableValues {
            defaults.set(unreadable, forKey: "videoPlaylists.v1")
            let beforeUnreadableHistoryData = defaults.data(forKey: "mediaHistory.v1")!
            let unreadablePlaylists = VideoPlaylistStore(defaults: defaults)
            let preserved = MediaHistoryStore(defaults: defaults, credentials: credentials, retainedEntryIDs: unreadablePlaylists.retainedHistoryIDs)
            preserved.retainPlaylistEntries(unreadablePlaylists.retainedHistoryIDs)
            precondition(preserved.entries == original.entries && preserved.isReadOnly)
            for i in 0..<110 { precondition(preserved.record(URL(string: "https://fixture.invalid/new-\(i).mp4")!, title: "New", kind: .video) == nil) }
            preserved.markOpened(oldID); preserved.togglePin(oldID); preserved.rename(oldID, title: "Changed")
            preserved.remove(oldID); preserved.clear(); preserved.clearIncludingPinned()
            precondition(!preserved.updatePlayback(oldID, position: 50, duration: 100))
            precondition(defaults.data(forKey: "mediaHistory.v1") == beforeUnreadableHistoryData)
            precondition(credentials.sources == originalSecrets && (defaults.object(forKey: "videoPlaylists.v1") as? NSObject) == unreadable)
            defaults.set(validPlaylistData, forKey: "videoPlaylists.v1")
            let restoredPlaylists = VideoPlaylistStore(defaults: defaults)
            let restored = MediaHistoryStore(defaults: defaults, credentials: credentials, retainedEntryIDs: restoredPlaylists.retainedHistoryIDs)
            precondition(restored.entries.count == 101)
            let source = try restored.source(for: restored.entries.first { $0.id == oldID }!)
            precondition(source == protected && credentials.sources == originalSecrets)
        }
        // Recovery mode still removes old plaintext credentials from history preferences.
        let legacy = MediaHistoryEntry(id: UUID(), url: protected, title: "Legacy", kind: .video, openedAt: Date())
        defaults.set(try JSONEncoder().encode(original.entries + [legacy]), forKey: "mediaHistory.v1")
        let sanitized = MediaHistoryStore(defaults: defaults, credentials: credentials, retainedEntryIDs: nil)
        precondition(sanitized.entries == original.entries)
        let payload = String(decoding: defaults.data(forKey: "mediaHistory.v1")!, as: UTF8.self)
        precondition(!payload.contains("password") && !payload.contains("synthetic") && credentials.sources == originalSecrets)
        let oversizedHistory = (0..<1_101).map { MediaHistoryEntry(id: UUID(), url: URL(string: "https://fixture.invalid/bounded-\($0).mp4")!, title: "Bounded", kind: .video, openedAt: Date()) }
        let oversizedHistoryData = try JSONEncoder().encode(oversizedHistory)
        defaults.set(oversizedHistoryData, forKey: "mediaHistory.v1")
        let boundedRecovery = MediaHistoryStore(defaults: defaults, credentials: credentials, retainedEntryIDs: nil)
        precondition(boundedRecovery.entries.count == 1_100 && defaults.data(forKey: "mediaHistory.v1") == oversizedHistoryData)
        defaults.set(Data("{\"version\":99,\"playlists\":[]}".utf8), forKey: "videoPlaylists.v1")
        defaults.set(try JSONEncoder().encode(oversizedHistory + [legacy]), forKey: "mediaHistory.v1")
        let futurePlaylists = VideoPlaylistStore(defaults: defaults)
        precondition(futurePlaylists.isReadOnly)
        for _ in 0..<2 {
            let sanitizedRecovery = MediaHistoryStore(defaults: defaults, credentials: credentials, retainedEntryIDs: futurePlaylists.retainedHistoryIDs)
            precondition(sanitizedRecovery.entries.count == 1_100)
            let persisted = defaults.data(forKey: "mediaHistory.v1")!
            let persistedEntries = try JSONDecoder().decode([MediaHistoryEntry].self, from: persisted)
            precondition(persistedEntries.count == 1_101 && Set(persistedEntries.map(\.id)) == Set(oversizedHistory.map(\.id)))
            precondition(!String(decoding: persisted, as: UTF8.self).contains("password") && credentials.sources == originalSecrets)
        }
        print("PASS unreadable playlists preserve >100 history sources/secrets through record/prune attempts and valid restore; legacy secrets still rejected")

        defaults.removeObject(forKey: "mediaHistory.v1")
        let batchCredentials = SyntheticCredentials()
        let batch = MediaHistoryStore(defaults: defaults, credentials: batchCredentials)
        let oldSources = (0..<100).map { URL(string: "https://fixture.invalid/old-\($0).mp4?username=fixture&password=synthetic")! }
        for source in oldSources { batch.record(source, title: "Original", kind: .video) }
        let before = batch.entries
        let beforeData = defaults.data(forKey: "mediaHistory.v1")
        let beforeSecrets = batchCredentials.sources
        batchCredentials.failSaveAt = batchCredentials.saves + 3
        do {
            _ = try batch.recordPlaylistVideos([(oldSources[0], "Changed"), (protected, "New"),
                (URL(string: "https://fixture.invalid/failing.mp4?username=fixture&password=synthetic")!, "Failure")])
            preconditionFailure("Partial batch was accepted")
        } catch {}
        precondition(batch.entries == before && defaults.data(forKey: "mediaHistory.v1") == beforeData)
        precondition(batchCredentials.sources == beforeSecrets)
        batchCredentials.failSaveAt = nil
        for i in 0..<100 { batch.record(URL(string: "https://fixture.invalid/churn-\(i).mp4")!, title: "New", kind: .video) }
        precondition(batch.entries.count == 100 && Set(batch.entries.map(\.id)).isDisjoint(with: before.map(\.id)))
        precondition(batchCredentials.sources.isEmpty)
        print("PASS mid-batch credential failure restores dates/order/persistence/retention and removes only new credentials")
    }

}
