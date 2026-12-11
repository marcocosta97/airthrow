import Foundation
import Darwin

struct HelperExecutables {
    let environment: [String: String]
    func executable(_ name: String, override: String) -> String? {
        let fm = FileManager.default
        if let path = environment[override] {
            return path.hasPrefix("/") && fm.isExecutableFile(atPath: path) ? path : nil
        }
        let paths = ["/opt/homebrew/bin", "/usr/local/bin"]
            + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return paths.filter { $0.hasPrefix("/") }.map { "\($0)/\(name)" }
            .first { fm.isExecutableFile(atPath: $0) }
    }
}

/// A private process group lets cancellation also stop the helper's JS runtime.
/// Pipes are drained without blocking or retaining unbounded extractor output.
enum HelperProcess {
    struct Result: Sendable {
        let output: Data
        /// A bounded prefix of the helper's stderr, for classifying failures.
        /// It is never logged or placed in status; callers must not surface it.
        let stderr: Data
        let succeeded: Bool
    }

    static func run(executable: String, arguments: [String], timeout: Duration? = .seconds(40),
                    outputLimit: Int = 8 * 1024 * 1024,
                    retryableTransfer: Bool = false,
                    monitor: (@Sendable () throws -> Void)? = nil) async throws -> Data {
        let result = try await execute(executable: executable, arguments: arguments, timeout: timeout,
                                       outputLimit: outputLimit, monitor: monitor)
        guard result.succeeded else {
            if retryableTransfer && ["Connection reset", "Operation timed out", "Connection refused",
                                     "HTTP error 5", "Server returned 5", "Stream ends prematurely"]
                .contains(where: { result.stderr.range(of: Data($0.utf8)) != nil }) {
                throw URLError(.networkConnectionLost)
            }
            throw ResolutionFailure.failed
        }
        return result.output
    }

    static func runCapturingStderr(executable: String, arguments: [String], timeout: Duration = .seconds(40),
                                   outputLimit: Int = 8 * 1024 * 1024,
                                   monitor: (@Sendable () throws -> Void)? = nil) async throws -> Result {
        try await execute(executable: executable, arguments: arguments, timeout: timeout,
                          outputLimit: outputLimit, monitor: monitor)
    }

    /// Match only fixed error signatures. Never decode, return or persist the
    /// helper's descriptions, file paths, arguments, metadata or URLs.
    static func failureKind(_ bytes: Data) -> PreparationDiagnostics.HelperFailure {
        let patterns: [(PreparationDiagnostics.HelperFailure, [String])] = [
            (.missingMovieHeader, ["moov atom not found"]),
            (.missingTrackDefaults, ["could not find corresponding trex", "trun track id unknown", "could not find corresponding tfhd"]),
            (.invalidNAL, ["Invalid NAL unit size", "Error splitting the input into NAL units", "No start code is found", "PPS id out of range"]),
            (.fileAccess, ["No such file or directory", "Permission denied"]),
            (.diskFull, ["No space left on device"]),
            (.memoryLimit, ["Cannot allocate memory", "Too many open files"]),
            (.protocolBlocked, ["not on whitelist"]),
            (.network, ["Connection reset", "Connection refused", "HTTP error", "Server returned", "Operation timed out"]),
            (.invalidHeader, ["error reading header", "Error reading header"]),
            (.invalidData, ["Invalid data found when processing input"]),
            (.endOfFile, ["End of file"])
        ]
        for (kind, matches) in patterns where matches.contains(where: { bytes.range(of: Data($0.utf8)) != nil }) { return kind }
        return .other
    }

    private static func execute(executable: String, arguments: [String], timeout: Duration?,
                                outputLimit: Int, monitor: (@Sendable () throws -> Void)?) async throws -> Result {
        try Task.checkCancellation()
        var output: [Int32] = [0, 0]
        var errors: [Int32] = [0, 0]
        guard pipe(&output) == 0 else { throw ResolutionFailure.failed }
        defer { close(output[0]) }
        guard pipe(&errors) == 0 else {
            close(output[1]); throw ResolutionFailure.failed
        }
        defer { close(errors[0]) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, output[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errors[1], STDERR_FILENO)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        // Do not inherit Python paths, proxy credentials or helper-specific environment options.
        let environment = ["PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "LANG=en_US.UTF-8",
                           "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)"]
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let launched = argv.withUnsafeBufferPointer { argv in
            envp.withUnsafeBufferPointer { envp in
                posix_spawn(&pid, executable, &actions, &attributes, argv.baseAddress!, envp.baseAddress!)
            }
        }
        close(output[1]); close(errors[1])
        guard launched == 0 else { throw ResolutionFailure.unavailable }
        var reaped = false
        defer {
            // Always reap the parent and terminate any remaining descendants.
            kill(-pid, SIGKILL)
            if !reaped {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
        }
        for fd in [output[0], errors[0]] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw ResolutionFailure.failed }
        }
        let clock = ContinuousClock()
        let deadline = timeout.map { clock.now.advanced(by: $0) }
        var nextMonitor = clock.now
        var data = Data()
        var stderrData = Data()
        var errorBytes = 0
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var status: Int32 = 0
        var polls = [
            pollfd(fd: output[0], events: Int16(POLLIN), revents: 0),
            pollfd(fd: errors[0], events: Int16(POLLIN), revents: 0),
        ]
        while true {
            try Task.checkCancellation()
            if let deadline, clock.now >= deadline { throw ResolutionFailure.timedOut }
            if clock.now >= nextMonitor {
                try monitor?()
                nextMonitor = clock.now.advanced(by: .milliseconds(250))
            }
            polls[0].revents = 0
            polls[1].revents = 0
            let ready = polls.withUnsafeMutableBufferPointer { buffer in
                poll(buffer.baseAddress, nfds_t(buffer.count), reaped ? 0 : 20)
            }
            if ready < 0 && errno != EINTR { throw ResolutionFailure.failed }
            var readBytes = 0
            if ready > 0 {
                for (index, fd) in [output[0], errors[0]].enumerated() where (polls[index].revents & Int16(POLLIN | POLLHUP)) != 0 {
                    // Bound each pass so a noisy process cannot starve cancellation.
                    for _ in 0..<32 {
                        let count = read(fd, &buffer, buffer.count)
                        if count <= 0 {
                            if count < 0 && errno != EAGAIN && errno != EINTR { throw ResolutionFailure.failed }
                            break
                        }
                        readBytes += count
                        if fd == output[0] {
                            guard data.count + count <= outputLimit else { throw ResolutionFailure.tooMuchOutput }
                            data.append(contentsOf: buffer.prefix(count))
                        } else {
                            errorBytes += count
                            if stderrData.count < 8192 {
                                stderrData.append(contentsOf: buffer.prefix(min(count, 8192 - stderrData.count)))
                            }
                            guard errorBytes <= 256 * 1024 else { throw ResolutionFailure.tooMuchOutput }
                        }
                    }
                }
            }
            // One more drain after exit collects bytes written immediately before termination.
            if reaped && readBytes == 0 {
                if status != 0 {
                    let code = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                    let kind = failureKind(stderrData)
                    PreparationTrace.current?.update { $0.helperExitCode = Int(code); $0.helperFailure = kind }
                }
                return Result(output: data, stderr: stderrData, succeeded: status == 0)
            }
            if !reaped {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid { reaped = true }
                else if result < 0 && errno != EINTR { throw ResolutionFailure.failed }
            }
            // A closed pipe stays readable and returns nothing. Don't spin on it.
            if ready > 0 && readBytes == 0 && !reaped {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }
}
