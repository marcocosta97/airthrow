import Foundation

public struct MediaHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case video, playlist, iptv, xtream }
    public let id: UUID
    public let url: URL
    public let credentialReference: String?
    public let title: String
    public let kind: Kind
    public let openedAt: Date
    public var isPinned: Bool
    public var playbackPosition: Double?
    public var playbackDuration: Double?
    public var location: String { url.isFileURL ? url.lastPathComponent : (url.host ?? "") }

    public init(id: UUID, url: URL, title: String, kind: Kind, openedAt: Date, isPinned: Bool = false, credentialReference: String? = nil, playbackPosition: Double? = nil, playbackDuration: Double? = nil) {
        self.credentialReference = credentialReference
        self.id = id; self.url = url; self.title = title; self.kind = kind
        self.openedAt = openedAt; self.isPinned = isPinned
        self.playbackPosition = kind == .video ? Self.resumePosition(playbackPosition, duration: playbackDuration) : nil
        self.playbackDuration = self.playbackPosition == nil ? nil : playbackDuration
    }

    private enum CodingKeys: String, CodingKey { case id, url, title, kind, openedAt, isPinned, credentialReference, playbackPosition, playbackDuration }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        url = try values.decode(URL.self, forKey: .url)
        credentialReference = try values.decodeIfPresent(String.self, forKey: .credentialReference)
        title = try values.decode(String.self, forKey: .title)
        kind = try values.decode(Kind.self, forKey: .kind)
        openedAt = try values.decode(Date.self, forKey: .openedAt)
        // Existing saved history predates pins.
        isPinned = try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        let position = try? values.decodeIfPresent(Double.self, forKey: .playbackPosition)
        let duration = try? values.decodeIfPresent(Double.self, forKey: .playbackDuration)
        playbackPosition = kind == .video ? Self.resumePosition(position, duration: duration) : nil
        playbackDuration = playbackPosition == nil ? nil : duration
    }
    public static func resumePosition(_ position: Double?, duration: Double?) -> Double? {
        guard let position, let duration, position.isFinite, duration.isFinite,
              duration > 0, duration <= 31_536_000, position >= 5,
              position < duration - min(30, duration * 0.05) else { return nil }
        return position
    }
}

@MainActor
public final class MediaHistoryStore {
    public static let maximumEntries = 100
    private static let key = "mediaHistory.v1"
    private let defaults: UserDefaults?
    private let credentials: any MediaHistoryCredentials
    public private(set) var storageError: String?
    private var sessionOnlyReferences: Set<String> = []
    private var resolvedSources: [String: URL] = [:]
    private var retainedEntryIDs: Set<UUID>
    private var unreadableHistory = false
    public private(set) var isReadOnly: Bool
    private var recordingPlaylist = false
    private var playlistCredentialReferences: Set<String> = []
    private var deferredCredentialRemovals: [MediaHistoryEntry] = []
    public private(set) var entries: [MediaHistoryEntry]

    public init(defaults: UserDefaults? = .standard, credentials: (any MediaHistoryCredentials)? = nil, retainedEntryIDs: Set<UUID>? = []) {
        self.retainedEntryIDs = retainedEntryIDs ?? []
        self.isReadOnly = retainedEntryIDs == nil
        self.defaults = defaults
        self.credentials = credentials ?? (defaults == nil ? MemoryMediaHistoryCredentials() : KeychainMediaHistoryCredentials())
        var seen = Set<String>()
        if let stored = defaults?.object(forKey: Self.key) {
            guard let data = stored as? Data, data.count <= 32 * 1024 * 1024,
                  let decoded = try? JSONDecoder().decode([MediaHistoryEntry].self, from: data) else {
                entries = []
                unreadableHistory = true
                isReadOnly = true
                return
            }
            let removesLegacySecrets = decoded.contains { Self.containsCredentials($0.url) }
            let accepted = decoded.sorted(by: Self.precedes).filter {
                Self.validURL($0.url) && !Self.containsCredentials($0.url) && $0.url.absoluteString.utf8.count <= 16_384
                    && ($0.credentialReference == nil || Self.validReference($0.credentialReference!))
                    && !$0.title.isEmpty && $0.title.count <= 200 && seen.insert(Self.identity($0.url, reference: $0.credentialReference)).inserted
            }
            // Unknown playlist references must not destroy their history or backing secrets.
            entries = retainedEntryIDs.map { Self.trimmed(accepted, retaining: $0) }
                ?? Array(accepted.prefix(Self.maximumEntries + VideoPlaylistStore.maximumTotalEntries))
            let kept = Set(entries.compactMap(\.credentialReference))
            let dropped = Set(decoded.compactMap(\.credentialReference)).subtracting(kept)
            for reference in dropped where !isReadOnly && Self.validReference(reference) {
                try? self.credentials.remove(reference: reference)
            }
            if isReadOnly, removesLegacySecrets {
                // Sanitize all accepted records without applying this version's display limit.
                let encoder = JSONEncoder()
                encoder.outputFormatting = .withoutEscapingSlashes
                if let data = try? encoder.encode(accepted) { defaults?.set(data, forKey: Self.key) }
            }
        } else { entries = [] }
        // Drop legacy plaintext credential entries; never migrate their secrets.
        persist()
    }

    @discardableResult
    public func record(_ url: URL, title: String, kind: MediaHistoryEntry.Kind, preservingExistingTitle: Bool = false, replacing id: UUID? = nil, rememberCredentials: Bool? = nil, retainForPlaylist: Bool = false) -> UUID? {
        guard !isReadOnly, ((try? MediaInput.source(url.absoluteString)) != nil || Self.isShareVideo(url)),
              url.absoluteString.utf8.count <= 16_384 else { return nil }
        storageError = nil
        let protected = Self.containsCredentials(url)
        let storedURL = protected ? Self.sanitized(url) : url
        // A failed redaction must not fall back to the original secret URL.
        if protected && Self.containsCredentials(storedURL) { return nil }
        let previous = id.flatMap { id in entries.first { $0.id == id } } ?? entries.first { entry in
            guard entry.url == storedURL else { return false }
            if !protected { return entry.credentialReference == nil }
            guard let reference = entry.credentialReference else { return false }
            if let cached = resolvedSources[reference] { return cached == url }
            guard let saved = try? credentials.source(reference: reference) else { return false }
            resolvedSources[reference] = saved
            return saved == url
        }
        let shouldRemember = rememberCredentials ?? previous?.credentialReference.map { !sessionOnlyReferences.contains($0) } ?? sessionOnlyReferences.isEmpty
        let reference = protected ? (id != nil ? UUID().uuidString : (previous?.credentialReference ?? UUID().uuidString)) : nil
        let entryID = previous?.id ?? UUID()
        var retained = retainedEntryIDs
        if retainForPlaylist, retained.count < VideoPlaylistStore.maximumTotalEntries { retained.insert(entryID) }
        let proposedTitle = Self.playlistTitle(title, source: url)
        let displayTitle = preservingExistingTitle ? (previous?.title ?? proposedTitle) : proposedTitle
        var sorted = entries.filter { $0.id != previous?.id }
        sorted.insert(MediaHistoryEntry(id: entryID, url: storedURL, title: displayTitle,
                                         kind: kind, openedAt: Date(), isPinned: previous?.isPinned ?? false, credentialReference: reference,
                                         playbackPosition: previous?.playbackPosition, playbackDuration: previous?.playbackDuration), at: 0)
        sorted.sort(by: Self.precedes)
        let proposed = Self.trimmed(sorted, retaining: retained)
        let keptIDs = Set(proposed.map(\.id))
        guard keptIDs.contains(entryID) else {
            storageError = "History is full. Unpin or remove an item to save new entries."
            return nil
        }
        if let reference {
            do {
                if shouldRemember {
                    if recordingPlaylist { playlistCredentialReferences.insert(reference) }
                    try credentials.save(url, reference: reference)
                    sessionOnlyReferences.remove(reference)
                } else {
                    if previous?.credentialReference != nil && !sessionOnlyReferences.contains(reference) { try credentials.remove(reference: reference) }
                    sessionOnlyReferences.insert(reference)
                }
                resolvedSources[reference] = url
            }
            catch let error as MediaHistoryCredentialFailure { storageError = error.message; return nil }
            catch { storageError = MediaHistoryCredentialFailure.unavailable.message; return nil }
        }
        retainedEntryIDs = retained
        entries = proposed
        deleteCredentials(for: sorted.filter { !keptIDs.contains($0.id) })
        if let previous, previous.credentialReference != reference { deleteCredentials(for: [previous]) }
        persist()
        return entryID
    }

    public static func playlistTitle(_ title: String, source: URL) -> String {
        let clean = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200))
        return clean.isEmpty ? (source.isFileURL ? source.lastPathComponent : (source.host ?? "Video")) : clean
    }

    /// Playlist batches must not evict history or leave partial records if a source cannot be saved.
    public func recordPlaylistVideos(_ videos: [(url: URL, title: String)]) throws -> [MediaHistoryEntry] {
        guard !isReadOnly else { throw AppFailure(.invalidRequest, "Saved playlist history could not be read. Your saved data has been preserved.") }
        guard videos.count <= VideoPlaylistStore.maximumEntries else {
            throw AppFailure(.invalidRequest, "Save up to 100 videos at a time.")
        }
        let previousEntries = entries
        let previousRetained = retainedEntryIDs
        let previousSessionOnly = sessionOnlyReferences
        let previousSources = resolvedSources
        recordingPlaylist = true
        deferredCredentialRemovals = []
        playlistCredentialReferences = []
        defer { playlistCredentialReferences = [] }
        do {
            let saved = try videos.map { video in
                guard let id = record(video.url, title: video.title, kind: .video, retainForPlaylist: true),
                      let entry = entries.first(where: { $0.id == id }) else {
                    throw AppFailure(.invalidRequest, storageError ?? "A queued video could not be saved.")
                }
                return entry
            }
            recordingPlaylist = false
            deleteCredentials(for: deferredCredentialRemovals)
            deferredCredentialRemovals = []
            persist()
            return saved
        } catch {
            let newReferences = playlistCredentialReferences.subtracting(previousEntries.compactMap(\.credentialReference))
            entries = previousEntries
            retainedEntryIDs = previousRetained
            for reference in newReferences where !sessionOnlyReferences.contains(reference) {
                do { try credentials.remove(reference: reference) }
                catch { storageError = "Could not remove saved credentials from Keychain." }
            }
            sessionOnlyReferences = previousSessionOnly
            resolvedSources = previousSources
            recordingPlaylist = false
            deferredCredentialRemovals = []
            throw error
        }
    }

    public static func redactedSource(_ source: URL) -> URL { MediaURLSecrets.sanitized(source) }

    public func source(for entry: MediaHistoryEntry) throws -> URL {
        guard let reference = entry.credentialReference else { return entry.url }
        if sessionOnlyReferences.contains(reference), let cached = resolvedSources[reference] { return cached }
        do {
            let source = try credentials.source(reference: reference)
            guard Self.sanitized(source) == entry.url else {
                throw MediaHistoryCredentialFailure.unavailable
            }
            resolvedSources[reference] = source
            return source
        } catch let error as MediaHistoryCredentialFailure {
            throw AppFailure(.invalidRequest, error.message)
        } catch { throw AppFailure(.invalidRequest, MediaHistoryCredentialFailure.unavailable.message) }
    }

    /// Reopening a known entry only changes recency. It must not compare or
    /// rewrite secrets belonging to this entry or other saved accounts.
    public func markOpened(_ id: UUID) {
        guard !isReadOnly else { return }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries[index]
        entries[index] = MediaHistoryEntry(id: entry.id, url: entry.url, title: entry.title,
            kind: entry.kind, openedAt: Date(), isPinned: entry.isPinned, credentialReference: entry.credentialReference,
            playbackPosition: entry.playbackPosition, playbackDuration: entry.playbackDuration)
        entries.sort(by: Self.precedes)
        persist()
    }
    /// Rename metadata without retrieving or rewriting the saved credentials.
    public func rename(_ id: UUID, title: String) {
        guard !isReadOnly else { return }
        let clean = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries[index]
        entries[index] = MediaHistoryEntry(id: entry.id, url: entry.url, title: clean,
            kind: entry.kind, openedAt: entry.openedAt, isPinned: entry.isPinned, credentialReference: entry.credentialReference,
            playbackPosition: entry.playbackPosition, playbackDuration: entry.playbackDuration)
        persist()
    }

    /// Checkpoints contain numeric metadata only and never retrieve source credentials.
    @discardableResult
    public func updatePlayback(_ id: UUID, position: Double?, duration: Double?, isLive: Bool = false) -> Bool {
        guard !isReadOnly else { return false }
        guard let index = entries.firstIndex(where: { $0.id == id }), entries[index].kind == .video else { return false }
        let position = isLive ? nil : MediaHistoryEntry.resumePosition(position, duration: duration)
        let duration = position == nil ? nil : duration
        guard entries[index].playbackPosition != position || entries[index].playbackDuration != duration else { return false }
        entries[index].playbackPosition = position
        entries[index].playbackDuration = duration
        persist()
        return true
    }

    public func remove(_ id: UUID) { removeEntries { $0.id == id } }

    private func removeEntries(where matches: (MediaHistoryEntry) -> Bool) {
        guard !isReadOnly else { return }
        storageError = nil
        let removed = entries.filter(matches)
        guard !removed.isEmpty else { return }
        entries.removeAll(where: matches)
        deleteCredentials(for: removed)
        persist()
    }
    public func togglePin(_ id: UUID) {
        guard !isReadOnly else { return }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].isPinned.toggle()
        entries.sort(by: Self.precedes)
        persist()
    }
    public func clearPlaybackHistory() {
        removeEntries { ($0.kind == .video || $0.kind == .playlist) && !$0.isPinned && !retainedEntryIDs.contains($0.id) }
    }
    public func clear() { removeEntries { !$0.isPinned } }
    public func clearIncludingPinned() { removeEntries { _ in true } }
    private func deleteCredentials(for removed: [MediaHistoryEntry]) {
        if recordingPlaylist { deferredCredentialRemovals.append(contentsOf: removed); return }
        let references = Set(removed.compactMap(\.credentialReference))
        guard !references.isEmpty else { return }
        for reference in references.subtracting(entries.compactMap(\.credentialReference)) {
            resolvedSources[reference] = nil
            if sessionOnlyReferences.remove(reference) != nil { continue }
            do { try credentials.remove(reference: reference) }
            catch { storageError = "Could not remove saved credentials from Keychain." }
        }
    }
    public func retainPlaylistEntries(_ ids: Set<UUID>?) {
        isReadOnly = unreadableHistory || ids == nil
        retainedEntryIDs = Set((ids ?? []).prefix(VideoPlaylistStore.maximumTotalEntries))
    }
    private static func trimmed(_ entries: [MediaHistoryEntry], retaining ids: Set<UUID>) -> [MediaHistoryEntry] {
        let retained = Set(ids.prefix(VideoPlaylistStore.maximumTotalEntries))
        let recent = Set(entries.lazy.filter { !retained.contains($0.id) }.prefix(maximumEntries).map(\.id))
        return entries.filter { recent.contains($0.id) || retained.contains($0.id) }
    }
    private static func identity(_ url: URL, reference: String?) -> String { reference ?? url.absoluteString }
    private static func validReference(_ value: String) -> Bool { UUID(uuidString: value) != nil }
    private static func containsCredentials(_ url: URL) -> Bool { MediaURLSecrets.contains(url) }
    private static func sanitized(_ url: URL) -> URL { MediaURLSecrets.sanitized(url) }
    private static func precedes(_ lhs: MediaHistoryEntry, _ rhs: MediaHistoryEntry) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        return lhs.openedAt > rhs.openedAt
    }
    private func persist() {
        guard !isReadOnly, !recordingPlaylist else { return }
        guard !entries.isEmpty else { defaults?.removeObject(forKey: Self.key); return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        if let data = try? encoder.encode(entries) { defaults?.set(data, forKey: Self.key) }
    }
    private static func isShareVideo(_ url: URL) -> Bool {
        url.scheme == "airthrow-share" && url.host.flatMap(UUID.init(uuidString:)) != nil
            && url.user == nil && url.password == nil && url.port == nil && url.query == nil && url.fragment == nil
            && url.path.count > 1 && !url.path.contains("\\")
            && !url.path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
    }
    private static func validURL(_ url: URL) -> Bool {
        if isShareVideo(url) { return true }
        // File availability is checked when reopening, so moved/deleted files
        // remain removable history entries rather than disappearing silently.
        if url.isFileURL {
            return (url.host == nil || url.host == "" || url.host == "localhost") && url.path.hasPrefix("/")
                && url.query == nil && url.fragment == nil && url.user == nil && url.password == nil
        }
        return (try? MediaInput.url(url.absoluteString)) != nil
    }
}
