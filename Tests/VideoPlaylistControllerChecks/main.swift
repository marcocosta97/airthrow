import Foundation
import AVFoundation
#if SWIFT_PACKAGE
import AirThrowCore
#endif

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
    }
}
