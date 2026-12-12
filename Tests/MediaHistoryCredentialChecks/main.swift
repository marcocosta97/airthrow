#if SWIFT_PACKAGE
@testable import AirThrowCore
#endif
import Foundation

private struct Failure: Error { let message: String }
@MainActor private final class UnavailableCredentials: MediaHistoryCredentials {
    func save(_ source: URL, reference: String) throws { throw MediaHistoryCredentialFailure.unavailable }
    func source(reference: String) throws -> URL { throw MediaHistoryCredentialFailure.unavailable }
    func remove(reference: String) throws { throw MediaHistoryCredentialFailure.unavailable }
}
@MainActor private final class CountingCredentials: MediaHistoryCredentials {
    let memory = MemoryMediaHistoryCredentials()
    var reads = 0
    var writes = 0
    var readFailure: MediaHistoryCredentialFailure?
    func save(_ source: URL, reference: String) throws { writes += 1; try memory.save(source, reference: reference) }
    func source(reference: String) throws -> URL {
        reads += 1
        if let readFailure { throw readFailure }
        return try memory.source(reference: reference)
    }
    func remove(reference: String) throws { try memory.remove(reference: reference) }
}
@main struct HistoryCredentialChecks {
    @MainActor static func historyChecks() throws {
        var count = 0
        func check(_ value: Bool, _ message: String) throws {
            guard value else { throw Failure(message: message) }
            count += 1; print("PASS", message)
        }
        let suite = "it.mcosta.airthrow.history-store-checks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let historyCredentials = MemoryMediaHistoryCredentials()
        let store = MediaHistoryStore(defaults: defaults, credentials: historyCredentials)
        let resumeURL = URL(string: "https://fixture.example/resume.mp4")!
        let resumeID = store.record(resumeURL, title: "Resume", kind: .video)!
        try check(store.updatePlayback(resumeID, position: 120, duration: 600), "Finite playback creates a checkpoint")
        let restoredResume = MediaHistoryStore(defaults: defaults, credentials: historyCredentials)
        try check(restoredResume.entries.first?.playbackPosition == 120 && restoredResume.entries.first?.playbackDuration == 600,
                  "Resume position and duration survive recreation")
        store.markOpened(resumeID); store.rename(resumeID, title: "Renamed")
        store.record(resumeURL, title: "Reopened", kind: .video)
        try check(store.entries.first?.playbackPosition == 120, "Recency, renaming and reopening preserve resume metadata")
        try check(!store.updatePlayback(resumeID, position: 120, duration: 600), "Unchanged checkpoints do not rewrite history")
        for position in [Double.nan, .infinity, -1, 0, 4, 580, 600, 700] {
            store.updatePlayback(resumeID, position: 120, duration: 600)
            store.updatePlayback(resumeID, position: position, duration: 600)
            try check(store.entries.first?.playbackPosition == nil, "Invalid, initial and nearly completed positions clear the checkpoint")
        }
        store.updatePlayback(resumeID, position: 120, duration: 600)
        store.updatePlayback(resumeID, position: 120, duration: 600, isLive: true)
        try check(store.entries.first?.playbackPosition == nil, "Live playback clears resume metadata")
        store.updatePlayback(resumeID, position: 120, duration: .infinity)
        try check(store.entries.first?.playbackPosition == nil, "An unknown or unbounded duration is not resumable")
        let resumeLegacyData = try JSONEncoder().encode(store.entries)
        var resumeLegacy = try JSONSerialization.jsonObject(with: resumeLegacyData) as! [[String: Any]]
        resumeLegacy[0].removeValue(forKey: "playbackPosition"); resumeLegacy[0].removeValue(forKey: "playbackDuration")
        defaults.set(try JSONSerialization.data(withJSONObject: resumeLegacy), forKey: "mediaHistory.v1")
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.first?.id == resumeID,
                  "History without resume fields remains readable")
        resumeLegacy[0]["playbackPosition"] = "invalid"; resumeLegacy[0]["playbackDuration"] = 600
        defaults.set(try JSONSerialization.data(withJSONObject: resumeLegacy), forKey: "mediaHistory.v1")
        let invalidResume = MediaHistoryStore(defaults: defaults, credentials: historyCredentials)
        try check(invalidResume.entries.first?.id == resumeID && invalidResume.entries.first?.playbackPosition == nil,
                  "Malformed resume metadata does not discard valid history")
        store.clear()
        let signed = URL(string: "https://fixture.example/")!.appendingPathComponent("video.mp4").appending(queryItems: [URLQueryItem(name: "token", value: "a+b&c")])
        store.record(signed, title: "Signed video", kind: .video)
        let savedID = store.entries[0].id
        store.record(signed, title: "Updated video", kind: .video)
        try check(store.entries.count == 1 && store.entries[0].id == savedID && store.entries[0].title == "Updated video", "History deduplicates sources while retaining stable identity")
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.first?.url == signed, "History survives relaunch and preserves the original signed URL")
        store.record(URL(string: "http://user:password@example.test/video")!, title: "Unsafe", kind: .video)
        try check(store.entries.count == 1, "History refuses embedded credentials")
        store.remove(savedID)
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.isEmpty, "Removing one history entry persists")
        store.record(signed, title: "Video", kind: .video)
        store.clear()
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.isEmpty, "Clear History persists across relaunch")
        let missingFile = FileManager.default.temporaryDirectory.appendingPathComponent("remembered-\(UUID()).mp4")
        try Data([0]).write(to: missingFile)
        store.record(missingFile, title: "Local video", kind: .video)
        try FileManager.default.removeItem(at: missingFile)
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.first?.url == missingFile,
                  "Missing local files remain visible and removable in persisted history")
        store.clear()
        for index in 0...MediaHistoryStore.maximumEntries {
            store.record(URL(string: "https://fixture.example/")!.appendingPathComponent("video-\(index).mp4"), title: "Video \(index)", kind: .video)
        }
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.count == MediaHistoryStore.maximumEntries
                  && store.entries.first?.title == "Video 100", "History keeps a bounded recent list across relaunch")
        store.clear()
        store.record(signed, title: "Pinned video", kind: .video)
        let pinnedID = store.entries[0].id
        store.togglePin(pinnedID)
        let newerURL = URL(string: "https://fixture.example/")!.appendingPathComponent("newer.mp4")
        store.record(newerURL, title: "Newer video", kind: .video)
        try check(store.entries.first?.id == pinnedID && store.entries.last?.url == newerURL,
                  "Pinned history stays above newer unpinned sources")
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.first?.isPinned == true,
                  "Pin status and ordering survive relaunch")
        store.record(signed, title: "Reopened pinned video", kind: .video)
        try check(store.entries.first?.id == pinnedID && store.entries.first?.isPinned == true,
                  "Reopening a pinned source preserves its pin and identity")
        store.clear()
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.map(\.id) == [pinnedID],
                  "Clear History removes recent entries and persists pinned sources")
        store.record(newerURL, title: "Newer video", kind: .video)
        store.togglePin(pinnedID)
        try check(store.entries.first?.url == newerURL && !store.entries.last!.isPinned,
                  "Unpin restores normal recency ordering")
        store.togglePin(pinnedID)
        for index in 0...MediaHistoryStore.maximumEntries {
            store.record(URL(string: "https://fixture.example/")!.appendingPathComponent("recent-\(index).mp4"), title: "Recent \(index)", kind: .video)
        }
        try check(MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.count == MediaHistoryStore.maximumEntries
                  && store.entries.first?.id == pinnedID,
                  "History capacity never evicts a pinned source for new recent entries")
        store.remove(pinnedID)
        try check(!MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries.contains(where: { $0.id == pinnedID }),
                  "Explicit removal can delete a pinned entry")
        // Simulate the persisted schema before pin support.
        let encoded = try JSONEncoder().encode(store.entries)
        var legacy = try JSONSerialization.jsonObject(with: encoded) as! [[String: Any]]
        for index in legacy.indices { legacy[index].removeValue(forKey: "isPinned") }
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "mediaHistory.v1")
        let migrated = MediaHistoryStore(defaults: defaults, credentials: historyCredentials).entries
        try check(migrated.count == store.entries.count && migrated.allSatisfy { !$0.isPinned },
                  "Existing saved history loads without losing entries when pin fields are absent")
        print("History store checks: \(count) passed.")
    }
    @MainActor static func main() throws {
        try historyChecks()
        var count = 0
        func check(_ value: Bool, _ message: String) throws {
            guard value else { throw Failure(message: message) }
            count += 1; print("PASS", message)
        }
        let suite = "it.mcosta.airthrow.credential-checks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = MemoryMediaHistoryCredentials()
        let store = MediaHistoryStore(defaults: defaults, credentials: backend)
        let url = URL(string: "https://provider.example/proxy/get.php?username=private%2Buser&password=private%26pass&type=m3u_plus&output=ts&token=a%2Bb")!
        let sessionBackend = CountingCredentials()
        let sessionStore = MediaHistoryStore(defaults: nil, credentials: sessionBackend)
        let sessionID = sessionStore.record(url, title: "Session", kind: .xtream, rememberCredentials: false)!
        try check(sessionBackend.writes == 0 && (try sessionStore.source(for: sessionStore.entries[0])) == url,
                  "Session credentials are usable without a Keychain write")
        sessionStore.record(url, title: "Session refreshed", kind: .xtream)
        try check(sessionBackend.writes == 0, "Refreshing a session source does not persist its credentials")
        let replacement = URL(string: "https://replacement.example/get.php?username=fixture&password=fixture")!
        let replacementID = sessionStore.record(replacement, title: "Edited", kind: .xtream, replacing: sessionID, rememberCredentials: true)
        try check(replacementID == sessionID && sessionStore.entries.count == 1 && sessionBackend.writes == 1,
                  "Editing keeps source identity and applies the explicit retention choice")
        let quotaBackend = CountingCredentials()
        let full = MediaHistoryStore(defaults: nil, credentials: quotaBackend)
        for index in 0..<MediaHistoryStore.maximumEntries {
            let entry = full.record(URL(string: "https://fixture.invalid/\(index).mp4")!, title: "Pinned", kind: .video)!
            full.togglePin(entry)
        }
        let pinned = full.entries
        try check(full.record(url, title: "Overflow", kind: .video) == nil && full.storageError != nil
                  && full.entries == pinned && quotaBackend.writes == 0, "Full pinned history rejects an unsavable ID before writing")
        let held = try full.recordPlaylistVideos([(URL(string: "https://fixture.invalid/saved.mp4")!, "Saved")])
        try check(held.count == 1 && full.entries.count == pinned.count + 1, "Playlist retention has its own quota")
        full.togglePin(pinned[0].id)
        let newID = full.record(url, title: "New", kind: .video)
        try check(newID != nil && full.entries.contains { $0.id == newID } && full.storageError == nil
                  && quotaBackend.writes == 1, "Unpinning a single item frees a slot for a durable entry")
        let counting = CountingCredentials()
        let recent = MediaHistoryStore(defaults: nil, credentials: counting)
        recent.record(url, title: "Account one", kind: .xtream)
        for failure in [MediaHistoryCredentialFailure.locked, .cancelled] {
            counting.readFailure = failure
            do {
                _ = try recent.source(for: recent.entries[0])
                throw Failure(message: "Denied credential access was ignored")
            } catch let error as AppFailure {
                try check(error.message == failure.message,
                          "Keychain denial retains its retry instruction instead of asking to replace the account")
            }
        }
        counting.readFailure = nil
        recent.record(URL(string: url.absoluteString.replacingOccurrences(of: "private%2Buser", with: "another-user"))!, title: "Account two", kind: .xtream)
        let first = recent.entries.last!
        recent.togglePin(first.id)
        let writes = counting.writes, reads = counting.reads
        recent.markOpened(first.id)
        try check(counting.writes == writes && counting.reads == reads && recent.entries.first?.id == first.id
                  && recent.entries.first?.isPinned == true && recent.entries.first?.credentialReference == first.credentialReference,
                  "Reopening history updates recency without reading or rewriting any account credentials")
        let protectedVideo = URL(string: "https://fixture.example/video.mp4?username=synthetic&password=synthetic")!
        let protectedID = recent.record(protectedVideo, title: "Protected fixture", kind: .video)!
        let checkpointReads = counting.reads, checkpointWrites = counting.writes
        recent.updatePlayback(protectedID, position: 120, duration: 600)
        try check(counting.reads == checkpointReads && counting.writes == checkpointWrites,
                  "Numeric playback checkpoints never access source credentials")
        store.record(url, title: "Provider", kind: .xtream)
        let entry = store.entries[0]
        let reference = entry.credentialReference!
        let saved = String(decoding: defaults.data(forKey: "mediaHistory.v1")!, as: UTF8.self)
        try check(!saved.contains("private") && !saved.contains("username") && !saved.contains("password"), "Preferences contain no credential fields or values")
        try check(entry.url.query == "type=m3u_plus&output=ts&token=a%2Bb", "Sanitized location preserves exact nonsensitive query encoding")
        let reopened = MediaHistoryStore(defaults: defaults, credentials: backend)
        try check(try reopened.source(for: reopened.entries[0]) == url, "Reopening obtains exact credential-bearing source from secure store")
        store.togglePin(entry.id); store.record(url, title: "Provider again", kind: .xtream)
        try check(store.entries.count == 1 && store.entries[0].id == entry.id && store.entries[0].isPinned, "Sensitive history deduplicates while preserving ID and pin")
        store.record(URL(string: url.absoluteString.replacingOccurrences(of: "private%2Buser", with: "another-user"))!, title: "Other account", kind: .xtream)
        try check(store.entries.count == 2, "Different accounts on one server retain distinct references")
        store.clear()
        try check((try backend.source(reference: reference)) == url && store.entries.count == 1, "Clear History retains pinned credentials")
        store.remove(entry.id)
        do { _ = try backend.source(reference: reference); throw Failure(message: "Removed secret retained") }
        catch MediaHistoryCredentialFailure.unavailable { try check(true, "Removing pinned entry deletes its secure-store secret") }
        store.record(url, title: "Missing credentials", kind: .xtream)
        try backend.remove(reference: store.entries[0].credentialReference!)
        do { _ = try store.source(for: store.entries[0]); throw Failure(message: "Missing secret silently used sanitized URL") }
        catch let failure as AppFailure { try check(failure.message == MediaHistoryCredentialFailure.unavailable.message, "Missing credentials produce actionable message") }
        let legacy = MediaHistoryEntry(id: UUID(), url: url, title: "Old account", kind: .xtream, openedAt: Date(), isPinned: true)
        defaults.set(try JSONEncoder().encode([legacy]), forKey: "mediaHistory.v1")
        let discarded = MediaHistoryStore(defaults: defaults, credentials: backend)
        try check(discarded.entries.isEmpty && defaults.data(forKey: "mediaHistory.v1") == nil, "Legacy plaintext including pins is discarded without migration")
        let unavailable = MediaHistoryStore(defaults: defaults, credentials: UnavailableCredentials())
        unavailable.record(url, title: "Unavailable", kind: .xtream)
        try check(unavailable.entries.isEmpty && unavailable.storageError != nil && defaults.data(forKey: "mediaHistory.v1") == nil, "Keychain failure never falls back to plaintext")
        store.clearIncludingPinned()
        store.record(url, title: "Evicted", kind: .xtream)
        let evicted = store.entries[0].credentialReference!
        for n in 0..<MediaHistoryStore.maximumEntries { store.record(URL(string: "https://public.example/\(n).mp4")!, title: "Video \(n)", kind: .video) }
        do { _ = try backend.source(reference: evicted); throw Failure(message: "Evicted secret retained") }
        catch MediaHistoryCredentialFailure.unavailable { try check(true, "History eviction deletes unreferenced credentials") }
        store.clearIncludingPinned()
        let stream = URL(string: "https://provider.example/live/private%2Buser/fixture-pass/11.m3u8")!
        store.record(stream, title: "Channel", kind: .video)
        let streamEntry = store.entries[0]
        let streamSaved = String(decoding: defaults.data(forKey: "mediaHistory.v1")!, as: UTF8.self)
        try check(streamEntry.credentialReference != nil && streamEntry.url.path == "/live/11.m3u8"
                  && !streamSaved.contains("private") && !streamSaved.contains("fixture-pass"),
                  "Stream path credentials stay out of preferences")
        let reopenedStream = MediaHistoryStore(defaults: defaults, credentials: backend)
        try check(try reopenedStream.source(for: reopenedStream.entries[0]) == stream,
                  "Stream path credentials reload from the secure store")
        store.record(URL(string: "https://provider.example/live/other-user/other-pass/11.m3u8")!, title: "Other account", kind: .video)
        try check(store.entries.count == 2, "Same channel id on different accounts stays distinct")
        store.record(URL(string: "https://provider.example/user/fixture-pass/123")!, title: "Extensionless", kind: .video)
        try check(store.entries[0].credentialReference != nil && store.entries[0].url.path == "/123",
                  "Extensionless credential paths are stored without their secrets")
        defaults.set(try JSONEncoder().encode([MediaHistoryEntry(id: UUID(), url: stream, title: "Old stream", kind: .video, openedAt: Date())]), forKey: "mediaHistory.v1")
        let droppedStream = MediaHistoryStore(defaults: defaults, credentials: backend)
        try check(droppedStream.entries.isEmpty && defaults.data(forKey: "mediaHistory.v1") == nil,
                  "Legacy plaintext stream credentials are discarded without migration")
        let orphanReference = UUID().uuidString
        try backend.save(stream, reference: orphanReference)
        defaults.set(try JSONEncoder().encode([MediaHistoryEntry(id: UUID(), url: stream, title: "Old stream", kind: .video,
                                                                  openedAt: Date(), credentialReference: orphanReference)]), forKey: "mediaHistory.v1")
        let droppedReference = MediaHistoryStore(defaults: defaults, credentials: backend)
        try check(droppedReference.entries.isEmpty, "Rejected credential history is not loaded")
        do { _ = try backend.source(reference: orphanReference); throw Failure(message: "Dropped history left a Keychain item") }
        catch MediaHistoryCredentialFailure.unavailable {
            try check(true, "Loading history deletes Keychain items for entries it drops")
        }
        if CommandLine.arguments.contains("--keychain") {
        let keychain = KeychainMediaHistoryCredentials(service: suite, allowInteraction: false)
        let testReference = UUID().uuidString
        defer { try? keychain.remove(reference: testReference) }
        try keychain.save(url, reference: testReference)
        let reopenedKeychain = KeychainMediaHistoryCredentials(service: suite, allowInteraction: false)
        try check(try reopenedKeychain.source(reference: testReference) == url, "New session reads encrypted fixture from real Keychain without authentication UI")
        // Delete only this test's newly generated item using a separate session.
        // The already unlocked session must keep working without another read.
        try reopenedKeychain.remove(reference: testReference)
        try check(try keychain.source(reference: testReference) == url, "Active session reuses credentials without another Keychain read")
        try keychain.save(url, reference: testReference)
        try check(try reopenedKeychain.source(reference: testReference) == url,
                  "Saving an unchanged account restores a missing Keychain item")
        let changed = URL(string: url.absoluteString.replacingOccurrences(of: "private%26pass", with: "new-pass"))!
        try keychain.save(changed, reference: testReference)
        try check(try keychain.source(reference: testReference) == changed, "Real Keychain updates existing item")
        let newSession = KeychainMediaHistoryCredentials(service: suite, allowInteraction: false)
        try check(try newSession.source(reference: testReference) == changed, "Changed credentials remain encrypted and readable in a fresh session")
        try keychain.remove(reference: testReference)
        do { _ = try keychain.source(reference: testReference); throw Failure(message: "Real Keychain item retained") }
        catch MediaHistoryCredentialFailure.unavailable { try check(true, "Real Keychain removal verified") }
        }
        print("History credential checks: \(count) passed.")
    }
}
