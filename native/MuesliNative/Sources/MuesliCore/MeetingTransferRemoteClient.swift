import Foundation

/// An ssh destination as the user types it: a Host alias from ~/.ssh/config, `host`,
/// `user@host`, or either with `:port`.
public struct MeetingTransferSSHDestination: Equatable, Sendable {
    public let target: String
    public let port: Int?

    public init(parsing raw: String) throws {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw MeetingTransferRemoteError.invalidDestination("Enter an ssh host.") }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "'\"`$;&|<>()\\"))
        guard !value.hasPrefix("-"), value.rangeOfCharacter(from: forbidden) == nil else {
            throw MeetingTransferRemoteError.invalidDestination("“\(value)” is not an ssh host. Use a Host alias from ~/.ssh/config or user@host[:port].")
        }
        var target = value
        var port: Int?
        if let colon = value.lastIndex(of: ":") {
            let portText = value[value.index(after: colon)...]
            guard let parsed = Int(portText), (1...65_535).contains(parsed), colon != value.startIndex else {
                throw MeetingTransferRemoteError.invalidDestination("“\(value)” has an invalid port.")
            }
            target = String(value[..<colon])
            port = parsed
        }
        let parts = target.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2, !parts.contains(where: \.isEmpty) else {
            throw MeetingTransferRemoteError.invalidDestination("“\(value)” has no host name.")
        }
        self.target = target
        self.port = port
    }

    var sshArguments: [String] {
        (port.map { ["-p", String($0)] } ?? []) + [target]
    }
}

public enum MeetingTransferRemoteError: Error, LocalizedError, Equatable {
    case invalidDestination(String)
    /// ssh itself failed: unreachable host, refused key, unknown host key.
    case connectionFailed(String)
    case muesliNotInstalled
    /// The remote muesli answered with an error (for example a version mismatch).
    case remote(code: String, message: String)
    case unreadableReply(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidDestination(let message):
            return message
        case .connectionFailed(let detail):
            return detail.isEmpty ? "Couldn't connect over ssh." : "Couldn't connect over ssh: \(detail)"
        case .muesliNotInstalled:
            return "muesli isn't installed in Applications on that Mac."
        case .remote(_, let message):
            return message
        case .unreadableReply(let detail):
            return "The other Mac gave an unexpected reply. \(detail)"
        case .cancelled:
            return "Cancelled."
        }
    }

    public var recoverySuggestion: String? {
        guard case .connectionFailed(let detail) = self else { return nil }
        let lowered = detail.lowercased()
        if lowered.contains("host key verification failed") {
            return "Connect once from Terminal with ssh to trust the other Mac's host key."
        }
        if lowered.contains("permission denied") {
            return "muesli connects with your ssh keys and agent and can't type a password. Set up key-based login to that Mac."
        }
        return nil
    }
}

/// What a remote muesli reports about itself.
public struct MeetingTransferHello: Codable, Equatable, Sendable {
    public var instanceID: String
    public var name: String
    public var appVersion: String
    public var formatVersion: Int

    public init(instanceID: String, name: String, appVersion: String, formatVersion: Int) {
        self.instanceID = instanceID
        self.name = name
        self.appVersion = appVersion
        self.formatVersion = formatVersion
    }
}

public struct MeetingTransferInventory: Codable, Equatable, Sendable {
    public var originMeetingIDs: [Int64]

    public init(originMeetingIDs: [Int64]) {
        self.originMeetingIDs = originMeetingIDs
    }
}

/// Talks to the `muesli-cli` of another Mac over the user's own ssh (keys, agent and
/// ~/.ssh/config; never a password prompt). A send is one connection: the bundle streams through
/// ssh as a tar archive into a temporary directory there, and `muesli-cli transfer receive`
/// imports it with that Mac's own store code, whether or not muesli is running there.
public struct MeetingTransferRemoteClient: Sendable {
    public static let defaultCLICandidates = [
        "/Applications/Muesli.app/Contents/MacOS/muesli-cli",
        "$HOME/Applications/Muesli.app/Contents/MacOS/muesli-cli",
    ]

    public let destination: MeetingTransferSSHDestination
    let sshExecutable: String
    let cliCandidates: [String]

    public init(destination: MeetingTransferSSHDestination) {
        self.init(destination: destination, sshExecutable: "/usr/bin/ssh", cliCandidates: Self.defaultCLICandidates)
    }

    init(destination: MeetingTransferSSHDestination, sshExecutable: String, cliCandidates: [String]) {
        self.destination = destination
        self.sshExecutable = sshExecutable
        self.cliCandidates = cliCandidates
    }

    public func hello() async throws -> MeetingTransferHello {
        try await run(["hello"], bundle: nil, progress: nil)
    }

    public func inventory(originInstanceID: String) async throws -> MeetingTransferInventory {
        guard UUID(uuidString: originInstanceID) != nil else {
            throw MeetingTransferRemoteError.invalidDestination("Invalid install id.")
        }
        return try await run(["inventory", "--origin", originInstanceID], bundle: nil, progress: nil)
    }

    /// Streams `bundle` to the remote and imports it. `progress` receives the fraction sent.
    public func send(
        bundle: URL,
        replaceExisting: Bool,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> MeetingTransferReceipt {
        try await run(["receive"] + (replaceExisting ? ["--replace"] : []), bundle: bundle, progress: progress)
    }

    // MARK: - Remote command

    /// A POSIX sh script run by the remote login shell; its arguments are fixed tokens.
    var remoteScript: String {
        let candidates = cliCandidates.map { "\"\($0)\"" }.joined(separator: " ")
        return """
        cli=""
        for candidate in \(candidates); do
          if [ -x "$candidate" ]; then cli="$candidate"; break; fi
        done
        if [ -z "$cli" ]; then echo "muesli-transfer: muesli-cli not found" >&2; exit 127; fi
        command="$1"; shift
        if [ "$command" = receive ]; then
          dir=$(mktemp -d "${TMPDIR:-/tmp}/muesli-receive.XXXXXX") || exit 1
          trap 'rm -rf "$dir"' EXIT
          /usr/bin/tar -xf - -C "$dir" || { echo "muesli-transfer: the meeting did not arrive intact" >&2; exit 65; }
          "$cli" transfer receive "$dir" "$@"
          exit $?
        fi
        exec "$cli" transfer "$command" "$@"
        """
    }

    var remoteCommand: (_ arguments: [String]) -> String {
        { arguments in
            (["/bin/sh", "-c", remoteScript, "muesli-transfer"] + arguments).map(Self.shellQuote).joined(separator: " ")
        }
    }

    func sshArguments(_ arguments: [String]) -> [String] {
        [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4",
        ] + destination.sshArguments + [remoteCommand(arguments)]
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Process plumbing

    private struct Envelope<T: Decodable>: Decodable {
        struct Failure: Decodable {
            let code: String
            let message: String
            let fix: String?
        }

        let ok: Bool
        let data: T?
        let error: Failure?
    }

    private func run<T: Decodable>(
        _ arguments: [String],
        bundle: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> T {
        let output = try await Self.execute(
            executable: sshExecutable,
            arguments: sshArguments(arguments),
            bundle: bundle,
            progress: progress
        )
        return try Self.decodeReply(T.self, output: output)
    }

    struct ProcessOutput: Sendable {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    static func decodeReply<T: Decodable>(_ type: T.Type, output: ProcessOutput) throws -> T {
        let stderr = String(decoding: output.stderr, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let start = output.stdout.firstIndex(of: UInt8(ascii: "{")),
           let envelope = try? MeetingTransfer.decoder().decode(Envelope<T>.self, from: output.stdout[start...]) {
            if envelope.ok, let data = envelope.data { return data }
            if let failure = envelope.error {
                throw MeetingTransferRemoteError.remote(code: failure.code, message: failure.message)
            }
        }
        if output.status == 127, stderr.contains(where: { $0.contains("muesli-transfer: muesli-cli not found") }) {
            throw MeetingTransferRemoteError.muesliNotInstalled
        }
        if output.status == 255 {
            throw MeetingTransferRemoteError.connectionFailed(stderr.last ?? "")
        }
        let detail = stderr.last ?? "Exit status \(output.status)."
        throw MeetingTransferRemoteError.unreadableReply(detail)
    }

    static func execute(
        executable: String,
        arguments: [String],
        bundle: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> ProcessOutput {
        let runner = ProcessRunner()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try runner.run(
                            executable: executable, arguments: arguments, bundle: bundle, progress: progress
                        ))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            runner.cancel()
        }
    }
}

/// Runs ssh (and, for a send, a local tar feeding its stdin through a byte-counting relay).
private final class ProcessRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Process] = []
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            processes.forEach { if $0.isRunning { $0.terminate() } }
        }
    }

    private func launch(_ process: Process) throws {
        try lock.withLock {
            guard !cancelled else { throw MeetingTransferRemoteError.cancelled }
            try process.run()
            processes.append(process)
        }
    }

    func run(
        executable: String,
        arguments: [String],
        bundle: URL?,
        progress: (@Sendable (Double) -> Void)?
    ) throws -> MeetingTransferRemoteClient.ProcessOutput {
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: executable)
        ssh.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        ssh.standardOutput = stdout
        ssh.standardError = stderr

        var stdoutData = Data()
        var stderrData = Data()
        let readers = DispatchGroup()
        func drain(_ pipe: Pipe, into keyPath: ReferenceWritableKeyPath<Box, Data>, box: Box) {
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                box[keyPath: keyPath] = data
                readers.leave()
            }
        }
        let box = Box()

        guard let bundle else {
            ssh.standardInput = FileHandle.nullDevice
            try launch(ssh)
            drain(stdout, into: \.stdout, box: box)
            drain(stderr, into: \.stderr, box: box)
            ssh.waitUntilExit()
            readers.wait()
            stdoutData = box.stdout
            stderrData = box.stderr
            return try finish(ssh, stdout: stdoutData, stderr: stderrData)
        }

        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["--no-mac-metadata", "--no-xattrs", "-cf", "-", "-C", bundle.path, "."]
        var environment = ProcessInfo.processInfo.environment
        environment["COPYFILE_DISABLE"] = "1"
        tar.environment = environment
        let tarOutput = Pipe()
        tar.standardOutput = tarOutput
        tar.standardError = FileHandle.nullDevice
        let sshInput = Pipe()
        ssh.standardInput = sshInput

        let total = max(Self.estimatedArchiveSize(of: bundle), 1)
        try launch(ssh)
        drain(stdout, into: \.stdout, box: box)
        drain(stderr, into: \.stderr, box: box)
        do {
            try launch(tar)
        } catch {
            ssh.terminate()
            throw error
        }

        // Relay tar's archive into ssh, reporting how much has gone out.
        let reader = tarOutput.fileHandleForReading
        let writer = sshInput.fileHandleForWriting
        // A write after ssh has exited must fail with EPIPE, not raise SIGPIPE in the app.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        var sent: Int64 = 0
        var lastReported = -1.0
        progress?(0)
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            do {
                try writer.write(contentsOf: chunk)
            } catch {
                // ssh exited early (connection or remote failure); its reply explains why.
                tar.terminate()
                break
            }
            sent += Int64(chunk.count)
            let fraction = min(Double(sent) / Double(total), 0.99)
            if fraction - lastReported >= 0.01 {
                lastReported = fraction
                progress?(fraction)
            }
        }
        try? writer.close()
        tar.waitUntilExit()
        ssh.waitUntilExit()
        readers.wait()
        stdoutData = box.stdout
        stderrData = box.stderr
        let output = try finish(ssh, stdout: stdoutData, stderr: stderrData)
        if output.status == 0 { progress?(1) }
        return output
    }

    private func finish(_ process: Process, stdout: Data, stderr: Data) throws -> MeetingTransferRemoteClient.ProcessOutput {
        if lock.withLock({ cancelled }) { throw MeetingTransferRemoteError.cancelled }
        return .init(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    static func estimatedArchiveSize(of directory: URL) -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(Int64(1_024)) { total, url in
            total + 512 + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private final class Box: @unchecked Sendable {
        var stdout = Data()
        var stderr = Data()
    }
}
