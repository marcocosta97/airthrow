import Foundation
import Network
import SystemConfiguration
import Darwin

enum MediaResourceFailure: Error { case notFound }

/// Session media under an unguessable path; only explicitly registered resources.
@MainActor
public final class MediaHTTPServer {
    public private(set) var url: URL?
    private let listener: NWListener
    private let host: String
    private let file: URL
    private let hls: Bool
    private let mediaName: String
    private let mediaContentType: String
    private let prefix = "/\(UUID().uuidString)/"
    private var path: String { prefix + mediaName }
    private var ready: CheckedContinuation<Void, Error>?
    private var startupTimeout: Task<Void, Never>?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var stopped = false
    private weak var relay: HTTPMediaRelay?
    private var loadResource: (@MainActor @Sendable (String) async throws -> URL)?
    private var releaseResource: (@MainActor @Sendable (URL) -> Void)?
    nonisolated private let fileIO = DispatchQueue(label: "airthrow.media-file", qos: .userInitiated)
    private static let chunkBytes = 1024 * 1024

    // Mutable client state is used exclusively on the main queue, like the listener callbacks.
    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        var request = Data()
        var transfer: DispatchIO?
        var readOffset: off_t = 0
        var readRemaining: Int64 = 0
        var keepAlive = false
        var timeout: Task<Void, Never>?
        var loading: Task<Void, Never>?
        var loadedResource: URL?
        var stream: HTTPRelayStream?
        var peer = ""
        init(_ connection: NWConnection) { self.connection = connection }
        deinit { transfer?.close(flags: .stop); timeout?.cancel(); loading?.cancel() }
    }

    public static func start(file: URL, host: String? = nil, hls: Bool = false,
                             loadResource: (@MainActor @Sendable (String) async throws -> URL)? = nil,
                             releaseResource: (@MainActor @Sendable (URL) -> Void)? = nil) async throws -> MediaHTTPServer {
        try await start(file: file, host: host, hls: hls, loadResource: loadResource, releaseResource: releaseResource, relay: nil)
    }

    static func start(file: URL, host: String? = nil, hls: Bool = false,
                      loadResource: (@MainActor @Sendable (String) async throws -> URL)? = nil,
                      releaseResource: (@MainActor @Sendable (URL) -> Void)? = nil,
                      relay: HTTPMediaRelay?) async throws -> MediaHTTPServer {
        let server = try MediaHTTPServer(file: file, host: host ?? localAddress(), hls: hls,
                                         loadResource: loadResource, releaseResource: releaseResource, relay: relay)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                server.ready = continuation
                server.listener.stateUpdateHandler = { [weak server] state in
                    MainActor.assumeIsolated {
                        guard let server, !server.stopped else { return }
                        switch state {
                        case .ready:
                            guard let port = server.listener.port else { server.stop(); return }
                            server.url = URL(string: "http://\(server.host):\(port.rawValue)\(server.path)")
                            server.ready?.resume(); server.ready = nil
                            server.startupTimeout?.cancel()
                        case .failed: server.stop()
                        default: break
                        }
                    }
                }
                server.listener.newConnectionHandler = { [weak server] connection in
                    MainActor.assumeIsolated { server?.accept(connection) }
                }
                server.listener.start(queue: .main)
                server.startupTimeout = Task { [weak server] in
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled { server?.stop() }
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor in server.stop() }
        }
        return server
    }

    private init(file: URL, host: String, hls: Bool,
                 loadResource: (@MainActor @Sendable (String) async throws -> URL)?,
                 releaseResource: (@MainActor @Sendable (URL) -> Void)?, relay: HTTPMediaRelay?) throws {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { throw PreparationFailure.delivery }
        self.file = file; self.host = host; self.hls = hls
        self.loadResource = loadResource; self.releaseResource = releaseResource; self.relay = relay
        let ext = file.pathExtension.lowercased()
        if hls {
            mediaName = "media.m3u8"
            mediaContentType = "application/vnd.apple.mpegurl"
        } else {
            let safeExtensions = ["mp4", "m4v", "mov", "mkv", "webm"]
            mediaName = safeExtensions.contains(ext) ? "media.\(ext)" : "media"
            mediaContentType = Self.contentType(forExtension: ext)
        }
        if !hls, relay == nil {
            let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { throw PreparationFailure.failed }
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .init(host), port: .any)
        do { listener = try NWListener(using: parameters) }
        catch { throw PreparationFailure.delivery }
    }

    /// Prefer the system's primary LAN interface. Never advertise localhost automatically.
    nonisolated public static func localAddress() throws -> String {
        let store = SCDynamicStoreCreate(nil, "AirThrow" as CFString, nil, nil)
        let primary = (SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString)
                       as? [String: Any])?["PrimaryInterface"] as? String
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { throw PreparationFailure.delivery }
        defer { freeifaddrs(interfaces) }
        var choices: [(String, String)] = []
        var current = interfaces
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let interface = entry.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == AF_INET,
                  interface.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: interface.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            choices.append((name, String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)))
        }
        guard let selected = choices.first(where: { $0.0 == primary }) ?? choices.sorted(by: { $0.0 < $1.0 }).first else {
            throw PreparationFailure.delivery
        }
        return selected.1
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        startupTimeout?.cancel()
        ready?.resume(throwing: PreparationFailure.delivery); ready = nil
        listener.cancel()
        listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil
        for client in Array(clients.values) { finish(client) }
        loadResource = nil; releaseResource = nil; relay = nil
    }

    deinit {
        listener.cancel()
        startupTimeout?.cancel()
        for client in clients.values { client.connection.cancel(); client.timeout?.cancel() }
    }

    static let maximumConnections = 8
    static let maximumConnectionsPerPeer = 4
    static let silentRequestSeconds = 2.0

    static func allowsConnection(total: Int, fromSamePeer: Int) -> Bool {
        total < maximumConnections && fromSamePeer < maximumConnectionsPerPeer
    }

    private func accept(_ connection: NWConnection) {
        let peer = Self.peerAddress(connection)
        let fromPeer = clients.values.filter { $0.peer == peer }.count
        guard !stopped, Self.allowsConnection(total: clients.count, fromSamePeer: fromPeer) else {
            connection.cancel(); return
        }
        let client = Client(connection)
        client.peer = peer
        clients[ObjectIdentifier(client)] = client
        connection.start(queue: .main)
        armTimeout(client, seconds: Self.silentRequestSeconds)
        receive(client)
    }

    private static func peerAddress(_ connection: NWConnection) -> String {
        guard case .hostPort(let host, _) = connection.endpoint else { return "" }
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return "\(address)"
        case .name(let name, _): return name
        @unknown default: return ""
        }
    }

    private func armTimeout(_ client: Client, seconds: Double = 15) {
        client.timeout?.cancel()
        client.timeout = Task { [weak self, weak client] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled, let client { self?.finish(client) }
        }
    }

    private func finish(_ client: Client) {
        client.timeout?.cancel()
        client.loading?.cancel()
        client.connection.cancel()
        let stream = client.stream; client.stream = nil; stream?.cancel()
        client.transfer?.close(flags: .stop); client.transfer = nil
        if let resource = client.loadedResource { releaseResource?(resource); client.loadedResource = nil }
        clients.removeValue(forKey: ObjectIdentifier(client))
    }

    private func receive(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.clients[ObjectIdentifier(client)] != nil else { return }
                if let data {
                    client.request.append(data)
                    if !data.isEmpty { self.armTimeout(client) }
                }
                guard client.request.count <= 8192 else { self.reply(client, code: "431 Request Header Fields Too Large"); return }
                if client.request.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.nextRequest(client)
                } else if complete || error != nil { self.finish(client) }
                else { self.receive(client) }
            }
        }
    }

    private func nextRequest(_ client: Client) {
        guard let end = client.request.range(of: Data("\r\n\r\n".utf8)) else { receive(client); return }
        let header = Data(client.request[..<end.lowerBound])
        client.request.removeSubrange(..<end.upperBound)
        respond(client, header: header)
    }

    private func respond(_ client: Client, header: Data) {
        guard let text = String(data: header, encoding: .utf8) else { reply(client, code: "400 Bad Request"); return }
        let lines = text.components(separatedBy: "\r\n")
        let request = (lines.first ?? "").split(separator: " ")
        guard request.count == 3, ["HTTP/1.1", "HTTP/1.0"].contains(request[2]) else { reply(client, code: "400 Bad Request"); return }
        let requested = String(request[1])
        let resource: URL
        let contentType: String
        if relay != nil {
            resource = file; contentType = mediaContentType
        } else if requested == path {
            resource = file
            contentType = mediaContentType
        } else if hls, requested.hasPrefix(prefix),
                  Self.isRenditionPlaylist(String(requested.dropFirst(prefix.count))) {
            resource = file.deletingLastPathComponent().appendingPathComponent(String(requested.dropFirst(prefix.count)))
            contentType = "application/vnd.apple.mpegurl"
        } else if hls, requested.hasPrefix(prefix),
                  (Self.isSegmentName(String(requested.dropFirst(prefix.count)))
                   || Self.isInitName(String(requested.dropFirst(prefix.count)))
                   || Self.isCachedRenditionResource(String(requested.dropFirst(prefix.count)))) {
            resource = file.deletingLastPathComponent().appendingPathComponent(String(requested.dropFirst(prefix.count)))
            contentType = resource.pathExtension == "vtt" ? "text/vtt; charset=utf-8" : resource.pathExtension == "ts" ? "video/mp2t" : "video/mp4"
        } else { reply(client, code: "404 Not Found"); return }
        guard request[0] == "GET" || request[0] == "HEAD" else { reply(client, code: "405 Method Not Allowed", extra: "Allow: GET, HEAD\r\n"); return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { reply(client, code: "400 Bad Request"); return }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { reply(client, code: "400 Bad Request"); return }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil, headers["content-length"] == nil || headers["content-length"] == "0" else {
            reply(client, code: "400 Bad Request"); return
        }
        client.keepAlive = request[2] == "HTTP/1.1" && headers["connection"]?.lowercased() != "close"
        if let relay {
            client.stream = relay.serve(path: requested, method: String(request[0]), headers: headers,
                send: { [weak self, weak client] data, completed in
                    guard let self, let client, self.clients[ObjectIdentifier(client)] != nil else { return }
                    self.armTimeout(client)
                    client.connection.send(content: data, completion: .contentProcessed { [weak self] error in
                        MainActor.assumeIsolated {
                            guard let self, self.clients[ObjectIdentifier(client)] != nil else { return }
                            if error != nil { self.finish(client) } else { completed() }
                        }
                    })
                }, finish: { [weak self, weak client] in if let client { self?.finish(client) } })
            if client.stream == nil { reply(client, code: "404 Not Found") }
        } else if requested != path, let loadResource,
                  !Self.isRenditionPlaylist(String(requested.dropFirst(prefix.count))) {
            armTimeout(client, seconds: 600)
            let name = String(requested.dropFirst(prefix.count))
            // Stop clears the server's callbacks while this request may still
            // be awaiting its provider. Keep the matching release callback so
            // a resource delivered after cancellation cannot lose its pin.
            let release = releaseResource
            client.loading = Task { [weak self, weak client] in
                guard let self, let client else { return }
                do {
                    let loaded = try await loadResource(name)
                    guard !Task.isCancelled, !self.stopped,
                          self.clients[ObjectIdentifier(client)] != nil else {
                        release?(loaded); return
                    }
                    client.loadedResource = loaded
                    self.deliver(client, resource: loaded, contentType: contentType,
                                 method: String(request[0]), headers: headers)
                } catch {
                    if !Task.isCancelled, self.clients[ObjectIdentifier(client)] != nil {
                        let code = error is MediaResourceFailure ? "404 Not Found" : "503 Service Unavailable"
                        self.reply(client, code: code)
                    }
                }
            }
        } else {
            deliver(client, resource: resource, contentType: contentType,
                    method: String(request[0]), headers: headers)
        }
    }

    private func deliver(_ client: Client, resource: URL, contentType: String,
                         method: String, headers: [String: String]) {
        // Open and stat off the main thread, on one descriptor, so a playlist
        // replaced during the request cannot mix the old length with the new body.
        let path = resource.path
        fileIO.async { [weak self, weak client] in
            let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            var info = stat()
            let readable = fd >= 0 && fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_size > 0
            let size = readable ? Int64(info.st_size) : 0
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let client, self.clients[ObjectIdentifier(client)] != nil else {
                        if fd >= 0 { close(fd) }
                        return
                    }
                    guard readable else {
                        if fd >= 0 { close(fd) }
                        self.reply(client, code: "404 Not Found")
                        return
                    }
                    self.startTransfer(client, fd: fd, size: size, contentType: contentType,
                                       method: method, headers: headers)
                }
            }
        }
    }

    private func startTransfer(_ client: Client, fd: Int32, size: Int64, contentType: String,
                               method: String, headers: [String: String]) {
        var start: Int64 = 0, end = size - 1
        var partial = false
        if method == "GET", let range = headers["range"], headers["if-range"] == nil {
            guard let interval = Self.byteRange(range, size: size) else {
                close(fd)
                reply(client, code: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n")
                return
            }
            (start, end) = interval; partial = true
        }
        let count = end - start + 1
        if method == "GET" {
            // Random access honors the read offset. A stream channel ignores it,
            // so a range request would return the start of the file.
            client.transfer = DispatchIO(type: .random, fileDescriptor: fd, queue: fileIO,
                                          cleanupHandler: Self.discardDescriptor)
            client.readOffset = off_t(start)
            client.readRemaining = count
        } else {
            close(fd)
        }
        let code = partial ? "206 Partial Content" : "200 OK"
        let rangeHeader = partial ? "Content-Range: bytes \(start)-\(end)/\(size)\r\n" : ""
        let connection = client.keepAlive ? "keep-alive" : "close"
        let response = "HTTP/1.1 \(code)\r\nContent-Type: \(contentType)\r\nAccept-Ranges: bytes\r\nContent-Length: \(count)\r\nCache-Control: no-store\r\nConnection: \(connection)\r\n\(rangeHeader)\r\n"
        write(client, data: Data(response.utf8)) {
            if method == "GET" { self.pump(client) } else { self.completeTransfer(client) }
        }
    }

    private func pump(_ client: Client) {
        guard client.readRemaining > 0, let transfer = client.transfer else { completeTransfer(client); return }
        let length = Int(min(client.readRemaining, Int64(Self.chunkBytes)))
        readChunk(client, transfer: transfer, offset: client.readOffset, length: length)
    }

    nonisolated private static func discardDescriptor(_ error: Int32) {}

    /// The read handler must stay off the main actor. DispatchIO calls it on its own queue.
    nonisolated private func readChunk(_ client: Client, transfer: DispatchIO, offset: off_t, length: Int) {
        let accumulated = TransferBytes()
        transfer.read(offset: offset, length: length, queue: fileIO) { [weak self] done, data, error in
            if let data { accumulated.append(data) }
            guard done else { return }
            let payload = accumulated.copied()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.clients[ObjectIdentifier(client)] != nil else { return }
                    guard error == 0, !payload.isEmpty else { self.finish(client); return }
                    client.readOffset += off_t(payload.count)
                    client.readRemaining -= Int64(payload.count)
                    self.write(client, data: payload) {
                        if client.readRemaining > 0 { self.pump(client) } else { self.completeTransfer(client) }
                    }
                }
            }
        }
    }

    private func completeTransfer(_ client: Client) {
        client.transfer?.close(flags: .stop)
        client.transfer = nil
        client.readRemaining = 0
        // The pin lasts only while this response is reading the file. A kept-alive
        // connection serves the next segment, and that segment must be free to
        // replace the one just sent.
        if let resource = client.loadedResource {
            releaseResource?(resource)
            client.loadedResource = nil
        }
        guard client.keepAlive, !stopped, clients[ObjectIdentifier(client)] != nil else { finish(client); return }
        armTimeout(client, seconds: Self.silentRequestSeconds)
        nextRequest(client)
    }

    /// Audio rendition playlists published next to a Dolby master playlist.
    nonisolated static func isRenditionPlaylist(_ name: String) -> Bool {
        ["stream_0.m3u8", "stream_1.m3u8", "stream_2.m3u8", "audio0.m3u8", "audio1.m3u8", "external.m3u8"].contains(name)
            || (0..<8).contains { name == "subtitle\($0).m3u8" }
    }

    nonisolated static func isCachedRenditionResource(_ name: String) -> Bool {
        guard let dash = name.firstIndex(of: "-") else { return false }
        let prefix = String(name[..<dash]), suffix = String(name[name.index(after: dash)...])
        if prefix == "audio0" || prefix == "audio1" { return isSegmentName(suffix) || isInitName(suffix) }
        guard (prefix == "external" || (0..<8).contains(where: { prefix == "subtitle\($0)" })), suffix.hasSuffix(".vtt") else { return false }
        return isSegmentName(String(suffix.dropLast(4)) + ".ts")
    }

    nonisolated static func isSegmentName(_ name: String) -> Bool {
        let suffix = name.hasSuffix(".ts") ? ".ts" : ".m4s"
        guard name.hasPrefix("segment"), name.hasSuffix(suffix) else { return false }
        // ffmpeg's %06d widens past six digits, so the index is not width-fixed.
        let digits = name.dropFirst(7).dropLast(suffix.count)
        return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    nonisolated static func isInitName(_ name: String) -> Bool {
        if name == "init.mp4" { return true }
        guard name.hasPrefix("init"), name.hasSuffix(".mp4") else { return false }
        let digits = name.dropFirst(4).dropLast(4)
        return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    nonisolated static func contentType(forExtension ext: String) -> String {
        switch ext {
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        case "mkv": "video/x-matroska"
        case "webm": "video/webm"
        default: "application/octet-stream"
        }
    }

    static func byteRange(_ value: String, size: Int64) -> (Int64, Int64)? {
        guard size > 0, value.hasPrefix("bytes=") else { return nil }
        let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            return (max(0, size - suffix), size - 1)
        }
        guard let start = Int64(parts[0]), start >= 0, start < size else { return nil }
        let end = parts[1].isEmpty ? size - 1 : Int64(parts[1])
        guard let end, end >= start else { return nil }
        return (start, min(end, size - 1))
    }

    private func reply(_ client: Client, code: String, extra: String = "") {
        client.keepAlive = false
        client.transfer?.close(flags: .stop)
        client.transfer = nil
        write(client, data: Data("HTTP/1.1 \(code)\r\nContent-Length: 0\r\nConnection: close\r\n\(extra)\r\n".utf8)) {
            self.finish(client)
        }
    }

    private func write(_ client: Client, data: Data, then: @escaping @MainActor () -> Void) {
        guard !stopped, clients[ObjectIdentifier(client)] != nil else { return }
        armTimeout(client)
        client.connection.send(content: data, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.clients[ObjectIdentifier(client)] != nil else { return }
                if error != nil { self.finish(client); return }
                then()
            }
        })
    }
}

/// Accumulates one DispatchIO read. The handler may deliver the requested
/// length as several pieces before `done` is true.
private final class TransferBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: DispatchData) {
        var piece = Data()
        piece.reserveCapacity(chunk.count)
        chunk.enumerateBytes { buffer, _, _ in piece.append(contentsOf: buffer) }
        lock.lock(); data.append(piece); lock.unlock()
    }
    func copied() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}
