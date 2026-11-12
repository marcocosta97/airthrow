import SwiftUI
#if SWIFT_PACKAGE
import AirThrowCore
#endif

struct VideoPlaylistNameDraft: Identifiable {
    let id = UUID()
    var playlistID: UUID? = nil
    var name = ""
    var savingQueue = false
}

struct VideoPlaylistNameSheet: View {
    @ObservedObject var controller: PlaybackController
    let draft: VideoPlaylistNameDraft
    let created: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @FocusState private var focused: Bool
    init(controller: PlaybackController, draft: VideoPlaylistNameDraft, created: @escaping (UUID) -> Void) {
        self.controller = controller; self.draft = draft; self.created = created
        _name = State(initialValue: draft.name)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.playlistID == nil ? (draft.savingQueue ? "Save Queue as Playlist" : "New Playlist") : "Rename Playlist")
                .font(.headline)
            TextField("Playlist name", text: $name).focused($focused).onSubmit(save)
            if let error { Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 380)
        .onAppear { focused = true }
    }
    private func save() {
        do {
            if let id = draft.playlistID { try controller.renameVideoPlaylist(id, name: name) }
            else { created(try controller.createVideoPlaylist(name: name, savingQueue: draft.savingQueue)) }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct VideoPlaylistsView: View {
    @ObservedObject var controller: PlaybackController
    var playlistID: UUID?
    let open: (UUID) -> Void
    let editName: (VideoPlaylistNameDraft) -> Void
    let openedQueue: () -> Void
    @State private var deleting = false
    @State private var adding = false
    @State private var input = ""
    @State private var addError: String?
    private var playlist: VideoPlaylist? { controller.videoPlaylists.first { $0.id == playlistID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let playlist {
                LibraryHeader(title: playlist.name) {
                    Button("Load") { load(playlist.id) }.disabled(playlist.entries.isEmpty)
                        .help("Replace the queue with this playlist, following the Autoplay videos preference")
                    Button("Play", systemImage: "play.fill") { load(playlist.id, play: true) }.disabled(playlist.entries.isEmpty)
                    Menu("Edit Playlist", systemImage: "ellipsis") {
                        Button("Add Video…") { input = ""; addError = nil; adding = true }
                        Menu("Add from History") {
                            ForEach(controller.recentPlaybackHistory.filter { $0.kind == .video }) { entry in
                                Button(entry.title) { controller.perform { try controller.addHistoryVideo(entry.id, to: playlist.id) } }
                            }
                        }.disabled(!controller.recentPlaybackHistory.contains { $0.kind == .video })
                        Button("Add Current Queue") { controller.perform { try controller.appendQueue(toVideoPlaylist: playlist.id) } }
                            .disabled(controller.snapshot.state == .idle)
                        Divider()
                        Button("Rename…") { editName(VideoPlaylistNameDraft(playlistID: playlist.id, name: playlist.name)) }
                        Button("Delete Playlist…", role: .destructive) { deleting = true }
                    }
                }
                if playlist.entries.isEmpty {
                    ContentUnavailableView {
                        Label("No videos", systemImage: "film")
                    } description: {
                        Text("Add video links, local files or videos from History. Drag videos to change their order.")
                    } actions: {
                        Button("Add Video…", systemImage: "plus") { input = ""; addError = nil; adding = true }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(Array(playlist.entries.enumerated()), id: \.element.id) { index, entry in
                            HStack(spacing: 8) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                    .frame(minWidth: 24, alignment: .trailing)
                                Button { load(playlist.id, entryID: entry.id) } label: {
                                    HStack {
                                        Text(entry.title).lineLimit(2)
                                        Spacer(minLength: 0)
                                        if !controller.videoPlaylistEntryAvailable(entry) {
                                            Label("Source unavailable", systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).help("Load this video and keep the playlist order")
                                Button { controller.perform { try controller.removeVideoPlaylistEntry(entry.id, from: playlist.id) } } label: {
                                    Image(systemName: "minus.circle")
                                }.buttonStyle(.plain).foregroundStyle(.secondary)
                                    .help("Remove from playlist").accessibilityLabel("Remove \(entry.title) from playlist")
                            }
                            .libraryRowStyle()
                            .contextMenu {
                                Button("Play") { load(playlist.id, entryID: entry.id, play: true) }
                                Button("Move Up") { move(playlist.id, index: index, to: index - 1) }.disabled(index == 0)
                                Button("Move Down") { move(playlist.id, index: index, to: index + 2) }.disabled(index + 1 == playlist.entries.count)
                                Divider()
                                Button("Remove from Playlist", role: .destructive) {
                                    controller.perform { try controller.removeVideoPlaylistEntry(entry.id, from: playlist.id) }
                                }
                            }
                        }
                        .onMove { offsets, destination in
                            controller.perform { try controller.moveVideoPlaylistEntries(in: playlist.id, from: offsets, to: destination) }
                        }
                    }.libraryListStyle()
                    Text("\(playlist.entries.count) \(playlist.entries.count == 1 ? "video" : "videos") · Removing a source from History makes its saved references unavailable.")
                        .font(.caption).foregroundStyle(.secondary).padding(12)
                }
            } else {
                LibraryHeader(title: "Playlists") {
                    Button("New Playlist…", systemImage: "plus") { editName(VideoPlaylistNameDraft()) }
                    Button("Save Current Queue…") { editName(VideoPlaylistNameDraft(name: "Queue", savingQueue: true)) }
                        .disabled(controller.snapshot.state == .idle)
                }
                if controller.videoPlaylists.isEmpty {
                    ContentUnavailableView {
                        Label("No playlists", systemImage: "list.bullet.rectangle")
                    } description: {
                        Text("Create a playlist of videos or save the current queue. Channel connections stay in Sources.")
                    } actions: {
                        Button("New Playlist…", systemImage: "plus") { editName(VideoPlaylistNameDraft()) }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(controller.videoPlaylists) { playlist in
                        Button { open(playlist.id) } label: {
                            HStack {
                                Label(playlist.name, systemImage: "list.bullet.rectangle").lineLimit(2)
                                Spacer()
                                Text(playlist.entries.count == 1 ? "1 video" : "\(playlist.entries.count) videos").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).libraryRowStyle()
                    }.libraryListStyle()
                }
            }
        }
        .confirmationDialog("Delete this playlist?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) {
                if let playlist { controller.perform { try controller.deleteVideoPlaylist(playlist.id) } }
            }
        } message: { Text("The videos and their History entries are kept.") }
        .sheet(isPresented: $adding) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Add Video").font(.headline)
                TextField("Video link or file path", text: $input).textFieldStyle(.roundedBorder)
                    .onSubmit(addVideo).accessibilityLabel("Video link or file path")
                if let addError { Text(addError).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { adding = false }.keyboardShortcut(.cancelAction)
                    Button("Add", action: addVideo).keyboardShortcut(.defaultAction)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(20).frame(width: 420)
        }
    }
    private func addVideo() {
        guard let playlistID else { return }
        do { try controller.addVideo(input, to: playlistID); input = ""; adding = false }
        catch { addError = error.localizedDescription }
    }
    private func load(_ id: UUID, entryID: UUID? = nil, play: Bool = false) {
        do { try controller.loadVideoPlaylist(id, startingAt: entryID, play: play); openedQueue() }
        catch { controller.displayError(error) }
    }
    private func move(_ id: UUID, index: Int, to destination: Int) {
        controller.perform { try controller.moveVideoPlaylistEntries(in: id, from: IndexSet(integer: index), to: destination) }
    }
}
