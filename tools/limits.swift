// Codex app-server speaks newline-delimited JSON-RPC over stdio.
import Foundation

struct Limits: Decodable {
    struct Window: Decodable {
        let usedPercent: Int
        let windowDurationMins: Int?
        let resetsAt: TimeInterval?

        var duration: String {
            guard let mins = windowDurationMins, mins > 0 else { return "Limit" }
            if mins == 10080 { return "Weekly" }
            if mins % 1440 == 0 { return "\(mins / 1440)d" }
            if mins % 60 == 0 { return "\(mins / 60)h" }
            return "\(mins)m"
        }

        func summary(at now: Date) -> String {
            let percent = 100 - min(100, max(0, usedPercent))
            let remaining = "\(duration)  ·  \(percent)% left"
            guard let resetsAt else { return remaining + "\nReset time unavailable" }
            let reset = Date(timeIntervalSince1970: resetsAt)
            guard reset > now else { return "\(duration)  ·  Refreshing…" }
            let minutes = Int(ceil(reset.timeIntervalSince(now) / 60))
            let interval = minutes >= 1440 ? "\(minutes / 1440)d \(minutes % 1440 / 60)h"
                         : minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
            let time = reset.formatted(date: Calendar.current.isDate(now, inSameDayAs: reset) ? .omitted : .abbreviated,
                                       time: .shortened)
            return "\(remaining)\nResets in \(interval) · \(time)"
        }
    }

    struct Bucket: Decodable {
        let limitName: String?
        let primary: Window?
        let secondary: Window?
        var windows: [Window] { [primary, secondary].compactMap { $0 } }
    }

    let rateLimits: Bucket
    let rateLimitsByLimitId: [String: Bucket]?

    var groups: [(String, [Window])] {
        if let buckets = rateLimitsByLimitId {
            let available = buckets.keys.sorted().compactMap { key -> (String, [Window])? in
                guard let bucket = buckets[key], !bucket.windows.isEmpty else { return nil }
                return (bucket.limitName ?? key, bucket.windows)
            }
            if !available.isEmpty { return available }
        }
        return [(rateLimits.limitName ?? "Codex", rateLimits.windows)]
    }

    func validUntil(from now: Date) -> Date {
        let resets = groups.flatMap { $0.1 }.compactMap(\.resetsAt).map(Date.init(timeIntervalSince1970:))
        let next = resets.filter { $0 > now }.min() ?? .distantFuture
        // A backend may briefly continue to report the previous window.
        let lifetime: TimeInterval = resets.contains(where: { $0 <= now }) ? 10 : 60
        return min(now.addingTimeInterval(lifetime), next)
    }

    func summary(at now: Date) -> String {
        let sections = groups.map { name, windows in
            let heading = name.lowercased() == "codex" ? "" : name + "\n"
            return heading + windows.map { $0.summary(at: now) }.joined(separator: "\n\n")
        }
        return sections.joined(separator: "\n\n")
    }
}

enum LimitsError: String, Error {
    case unavailable = "Limits unavailable. Try again later."
    case signedOut = "Sign in to ChatGPT in this profile."
    case timeout = "Request timed out. Try again."
    case missing = "Update the Codex desktop app."
}

struct LimitsClient {
    let cli: String
    var timeout: TimeInterval = 10

    // Only called on a worker queue. Keep stdin open until the reply arrives.
    func read(profile: String) throws -> Limits {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [cli, "--limits-server", profile]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        defer {
            try? writer.close()
            try? reader.close()
            // EOF normally shuts down the server cleanly. Bound a stuck request too.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                if process.isRunning { process.terminate() }
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var buffer = Data()
        func receive(_ id: Int) throws -> Data {
            while true {
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: newline)
                    buffer.removeSubrange(...newline)
                    guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          message["id"] as? Int == id, message["method"] == nil else { continue }
                    if let error = message["error"] as? [String: Any] {
                        let description = (error["message"] as? String ?? "").lowercased()
                        if description.contains("authentication required") || description.contains("not logged in") {
                            throw LimitsError.signedOut
                        }
                        throw LimitsError.unavailable
                    }
                    return line
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw LimitsError.timeout }
                var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let count = poll(&fd, 1, Int32(ceil(remaining * 1000)))
                if count < 0 && errno == EINTR { continue }
                if count == 0 { throw LimitsError.timeout }
                guard count > 0 else { throw LimitsError.unavailable }
                let chunk = reader.availableData
                if chunk.isEmpty {
                    // A broken helper can close stdout before exiting.
                    guard !process.isRunning else { throw LimitsError.unavailable }
                    switch process.terminationStatus {
                    case 2: throw LimitsError.signedOut
                    case 3: throw LimitsError.missing
                    default: throw LimitsError.unavailable
                    }
                }
                buffer.append(chunk)
                guard buffer.count < 4_194_304 else { throw LimitsError.unavailable }
            }
        }

        try writer.write(contentsOf: Data("""
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"multicodex","title":"MultiCodex","version":"1.1.0"}}}

        """.utf8))
        _ = try receive(1)
        try writer.write(contentsOf: Data("""
        {"method":"initialized","params":{}}
        {"id":2,"method":"account/rateLimits/read","params":{}}

        """.utf8))
        struct Reply: Decodable { let result: Limits }
        let limits = try JSONDecoder().decode(Reply.self, from: receive(2)).result
        guard limits.groups.contains(where: { !$0.1.isEmpty }) else {
            throw LimitsError.unavailable
        }
        return limits
    }
}
