import AppKit
import Darwin
import Security

enum CodexUsageReader {
    private static let queue = DispatchQueue(label: "theboringteam.boringnotch.codexUsage", qos: .utility)
    private static var lastRead: (date: Date, data: Data?)?

    static func read(with reply: @escaping (Data?) -> Void) {
        queue.async {
            if let lastRead, Date().timeIntervalSince(lastRead.date) < 30 {
                reply(lastRead.data)
                return
            }
            let data = fetch()
            lastRead = (Date(), data)
            reply(data)
        }
    }

    private static func fetch() -> Data? {
        guard let cli = trustedCLI() else { return nil }

        let request = [
            #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"boring_notch","version":"1.0.0"}}}"#,
            #"{"method":"initialized"}"#,
            #"{"id":2,"method":"account/rateLimits/read"}"#,
            ""
        ].joined(separator: "\n")
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = cli
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            defer {
                try? writer.close()
                if process.isRunning { process.terminate() }
            }
            try writer.write(contentsOf: Data(request.utf8))
            guard let response = readResponse(from: output.fileHandleForReading) else { return nil }
            return try JSONEncoder().encode(CodexUsageWindow.readResponse(response))
        } catch {
            return nil
        }
    }

    private static func readResponse(from reader: FileHandle) -> Data? {
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = Data()
        while buffer.count < 512 * 1024 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0,
                  poll(&descriptor, 1, Int32(remaining * 1000)) > 0 else { return nil }
            let chunk = reader.availableData
            guard !chunk.isEmpty else { return nil }
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer.prefix(upTo: end)
                if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   message["id"] as? Int == 2 {
                    return Data(line)
                }
                buffer.removeSubrange(...end)
            }
        }
        return nil
    }

    private static func trustedCLI() -> URL? {
        guard let desktop = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
            return nil
        }
        let resources = desktop.appendingPathComponent("Contents/Resources", isDirectory: true)
        let candidates = ["codex-cli/CodexCLI.app/Contents/MacOS/codex", "codex"]
        let requirementText = #"anchor apple generic and identifier "codex" and certificate leaf[subject.OU] = "2DC432GLL2""#
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return nil }

        return candidates.map { resources.appendingPathComponent($0) }.first { url in
            var code: SecStaticCode?
            return SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess
                && code.map { SecStaticCodeCheckValidity($0, [], requirement) == errSecSuccess } == true
        }
    }
}
