import Foundation
import AVFoundation
#if SWIFT_PACKAGE
import AirThrowCore
#endif

@MainActor
private final class FakeCredentials: MediaHistoryCredentials {
    var sources: [String: URL] = [:]
    var saves = 0
    var failSaveAt: Int?
    func save(_ source: URL, reference: String) throws {
        saves += 1
        if saves == failSaveAt { throw MediaHistoryCredentialFailure.unavailable }
        sources[reference] = source
    }
    func source(reference: String) throws -> URL {
        guard let source = sources[reference] else { throw MediaHistoryCredentialFailure.unavailable }
        return source
    }
    var removals = 0
    var failFirstRemoval = false
    func remove(reference: String) throws {
        removals += 1
        if failFirstRemoval && removals == 1 { throw MediaHistoryCredentialFailure.unavailable }
        sources[reference] = nil
    }
}

@main
struct VideoPlaylistControllerChecks {
    @MainActor static func main() async throws {
        let suite = "airthrow.playlist-controller-checks." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = MediaHistoryStore(defaults: nil)
        let store = VideoPlaylistStore(defaults: nil)
        // Resolution is held before any AVPlayerItem is created; no network/media fixture is read.
        let controller = PlaybackController(showReceiverWaitingScreen: false, resolveSource: { _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }, historyStore: history, videoPlaylistStore: store, playbackDefaults: defaults,
           xtreamCatalogDefaults: defaults, integratesWithSystemPlayback: false)
        defer { controller.shutdown() }
        func rejected(_ action: () throws -> Void) {
            do { try action(); preconditionFailure("Invalid playlist operation was accepted") } catch {}
        }
        let first = try controller.createVideoPlaylist(name: "Films")
        let second = try controller.createVideoPlaylist(name: "Weekend")
        try controller.addVideo("https://fixture.invalid/one.mp4", to: first)
        try controller.addVideo("https://fixture.invalid/two.mp4", to: first)
        precondition(controller.videoPlaylists.count == 2 && controller.videoPlaylists[0].entries.count == 2)
        let entries = controller.videoPlaylists[0].entries
        try controller.addHistoryVideo(entries[0].historyID, to: second)
        rejected { try controller.addVideo("https://fixture.invalid/channels.m3u", to: first) }
        rejected { try controller.addVideo("https://www.youtube.com/playlist?list=synthetic-list123", to: first) }
        try controller.renameVideoPlaylist(first, name: "Evening")
        try controller.moveVideoPlaylistEntries(in: first, from: IndexSet(integer: 0), to: 2)
        precondition(controller.videoPlaylists[0].entries.map(\.id) == entries.reversed().map(\.id))
        let scratch = try controller.createVideoPlaylist(name: "Scratch")
        try controller.addVideo("https://fixture.invalid/recent.mp4", to: scratch)
        try controller.deleteVideoPlaylist(scratch)
        controller.clearHistory()
        precondition(history.entries.count == 2)
        precondition(controller.notice?.contains("Saved playlist videos remain") == true)
        print("PASS playlist CRUD, add/reorder, source-type validation and Clear History preserves saved sources")

        let player = controller.player
        try controller.loadVideoPlaylist(first)
        precondition(controller.player === player && controller.snapshot.queue?.title == "Evening")
        precondition(controller.snapshot.queue?.items.count == 2 && controller.snapshot.state == .loading)
        precondition(controller.snapshot.state != .playing && player.rate == 0)
        let savedQueue = try controller.createVideoPlaylist(name: "Saved queue", savingQueue: true)
        precondition(controller.videoPlaylists.first { $0.id == savedQueue }?.entries.count == 2)
        try controller.appendQueue(toVideoPlaylist: second)
        precondition(controller.videoPlaylists.first { $0.id == second }?.entries.count == 3)
        try controller.selectQueueItem(at: 1)
        precondition(controller.snapshot.queue?.currentIndex == 1 && controller.player === player)
        controller.stop()
        precondition(controller.snapshot.state == .idle)
        print("PASS playlist loading/saving uses the persistent player and existing selectable queue; Stop cancels resolution")

        controller.removeHistoryEntry(entries[0].historyID)
        precondition(!controller.videoPlaylistEntryAvailable(entries[0]))
        try controller.loadVideoPlaylist(first)
        precondition(controller.snapshot.queue?.items.filter { $0.state == .skipped }.count == 1)
        rejected { try controller.selectQueueItem(at: 1) }
        rejected { try controller.next() }
        precondition(controller.snapshot.state == .loading && controller.snapshot.queue?.currentIndex == 0)
        print("PASS unavailable trailing row and Next preserve the active load")
        controller.stop()
        controller.removeHistoryEntry(entries[1].historyID)
        rejected { try controller.loadVideoPlaylist(first) }
        precondition(controller.snapshot.state == .idle && controller.player === player)
        let empty = try controller.createVideoPlaylist(name: "Empty")
        rejected { try controller.loadVideoPlaylist(empty) }
        try controller.removeVideoPlaylistEntry(entries[0].id, from: first)
        try controller.deleteVideoPlaylist(first)
        precondition(!controller.videoPlaylists.contains { $0.id == first })
        print("PASS missing references skip safely, all-missing/empty loads preserve the session, entries and playlists delete")
        try clearHistoryChecks(defaults: defaults)
        try rejectionIntegrityChecks(defaults: defaults)

    }
    @MainActor private static func clearHistoryChecks(defaults: UserDefaults) throws {
        let credentials = FakeCredentials()
        let history = MediaHistoryStore(defaults: nil, credentials: credentials)
        let playlists = VideoPlaylistStore(defaults: nil)
        let saved = history.record(URL(string: "https://fixture.invalid/saved.mp4")!, title: "Saved", kind: .video)!
        _ = try playlists.create(name: "Saved", entries: [.init(historyID: saved, title: "Saved")])
        let pinned = history.record(URL(string: "https://fixture.invalid/pinned.mp4")!, title: "Pinned", kind: .video)!
        history.togglePin(pinned)
        for i in 0..<3 {
            history.record(URL(string: "https://fixture.invalid/\(i).mp4?username=fixture&password=synthetic")!,
                           title: "Recent", kind: i == 0 ? .playlist : .video)
        }
        let controller = PlaybackController(showReceiverWaitingScreen: false, historyStore: history,
            videoPlaylistStore: playlists, playbackDefaults: defaults, xtreamCatalogDefaults: defaults,
            integratesWithSystemPlayback: false)
        defer { controller.shutdown() }
        credentials.failFirstRemoval = true
        controller.clearHistory()
        precondition(Set(controller.history.map(\.id)) == [saved, pinned])
        precondition(credentials.removals == 3 && credentials.sources.count == 1)
        precondition(history.storageError != nil && controller.notice == history.storageError)
        print("PASS batch clear keeps pins and saved videos and reports an early cleanup failure")
    }

    @MainActor private static func rejectionIntegrityChecks(defaults: UserDefaults) throws {
        let credentials = FakeCredentials()
        let history = MediaHistoryStore(defaults: defaults, credentials: credentials)
        for i in 0..<100 {
            history.record(URL(string: "https://fixture.invalid/recent-\(i).mp4?username=fixture&password=synthetic")!, title: "Recent \(i)", kind: .video)
        }
        let playlists = VideoPlaylistStore(defaults: nil)
        let empty = try playlists.create(name: "Empty")
        let full = try playlists.create(name: "Full", entries: (0..<100).map { .init(historyID: UUID(), title: "Saved \($0)") })
        let controller = PlaybackController(showReceiverWaitingScreen: false, resolveSource: { _ in
            try await Task.sleep(for: .seconds(60)); throw CancellationError()
        }, historyStore: history, videoPlaylistStore: playlists, playbackDefaults: defaults,
           xtreamCatalogDefaults: defaults, integratesWithSystemPlayback: false)
        defer { controller.shutdown() }
        for i in 0..<100 { try controller.enqueue("https://fixture.invalid/queued-\(i).mp4?username=fixture&password=synthetic") }
        precondition(controller.snapshot.queue?.items.count == 100)
        let before = history.entries
        let beforeData = defaults.data(forKey: "mediaHistory.v1")
        let beforeSecrets = credentials.sources
        let beforePlaylists = playlists.playlists
        func rejected(_ action: () throws -> Void) {
            do { try action(); preconditionFailure("Invalid mutation was accepted") } catch {}
            precondition(history.entries == before && defaults.data(forKey: "mediaHistory.v1") == beforeData)
            precondition(credentials.sources == beforeSecrets && playlists.playlists == beforePlaylists)
        }
        let saves = credentials.saves
        rejected { _ = try controller.createVideoPlaylist(name: String(repeating: "n", count: 101), savingQueue: true) }
        rejected { try controller.appendQueue(toVideoPlaylist: full) }
        rejected { try controller.appendQueue(toVideoPlaylist: UUID()) }
        rejected { try controller.addVideo("https://fixture.invalid/new.mp4?username=fixture&password=synthetic", to: full) }
        rejected { try controller.addVideo("https://fixture.invalid/new.mp4?username=fixture&password=synthetic", to: UUID()) }
        precondition(credentials.saves == saves)
        credentials.failSaveAt = saves + 2
        rejected { try controller.appendQueue(toVideoPlaylist: empty) }
        credentials.failSaveAt = nil
        controller.stop()
        print("PASS rejected name/destination/quota and intermediate credential failure preserve 100 recent entries, dates and secure backing")

        let readonlySuite = "airthrow.playlist-readonly-controller." + UUID().uuidString
        let readonlyDefaults = UserDefaults(suiteName: readonlySuite)!
        defer { readonlyDefaults.removePersistentDomain(forName: readonlySuite) }
        readonlyDefaults.set(Data("broken".utf8), forKey: "videoPlaylists.v1")
        let readonly = PlaybackController(showReceiverWaitingScreen: false, resolveSource: { _ in
            try await Task.sleep(for: .seconds(60)); throw CancellationError()
        }, historyStore: history, videoPlaylistStore: VideoPlaylistStore(defaults: readonlyDefaults),
           playbackDefaults: readonlyDefaults, xtreamCatalogDefaults: readonlyDefaults, integratesWithSystemPlayback: false)
        defer { readonly.shutdown() }
        try readonly.enqueue("https://fixture.invalid/readonly.mp4")
        for action: () throws -> Void in [
            { _ = try readonly.createVideoPlaylist(name: "Saved", savingQueue: true) },
            { try readonly.appendQueue(toVideoPlaylist: UUID()) },
            { try readonly.addVideo("https://fixture.invalid/new.mp4", to: UUID()) }
        ] { rejected(action) }
        for action in [{ readonly.clearHistory() }, { readonly.removeHistoryEntry(before[0].id) }, { readonly.toggleHistoryPin(before[0].id) }] {
            readonly.clearNotice(); action()
            precondition(readonly.notice?.contains("read-only") == true && history.entries == before)
        }
        precondition(credentials.sources == beforeSecrets && defaults.data(forKey: "mediaHistory.v1") == beforeData)
        print("PASS read-only playlist rejection preserves history/backing and blocked Clear/Remove/Pin report recovery mode")
    }

}
