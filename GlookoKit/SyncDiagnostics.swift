import Foundation
#if canImport(os)
import os
#endif

public struct GlookoDiagnosticEvent: Codable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let category: String
    public let message: String
    public init(category: String, message: String, date: Date = Date()) {
        id = UUID(); self.date = date; self.category = category
        self.message = String(GlookoClient.redact(message).prefix(512))
    }

    private enum CodingKeys: String, CodingKey { case id, date, category, message }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        date = try values.decode(Date.self, forKey: .date)
        category = try values.decode(String.self, forKey: .category)
        message = String(GlookoClient.redact(try values.decode(String.self, forKey: .message)).prefix(512))
    }
}

/// Request metadata only. No headers, bodies, credentials, query parameters or patient identifiers.
public struct GlookoRequestTrace: Sendable {
    public enum Upload: String, Sendable { case insulin, carbs, glucose }
    public let upload: Upload?
    public let method: String
    public let route: String
    public let status: Int?
    public let duration: TimeInterval
    public let sentBytes: Int
    public let receivedBytes: Int
    public let errorCode: Int?
    public var message: String {
        "\(method) \(route) — \(status.map { "HTTP \($0)" } ?? "network error \(errorCode ?? -1)"), \(Int(duration * 1000)) ms, \(sentBytes) B sent, \(receivedBytes) B received"
    }
}

public struct GlookoDiagnostics: Codable, Sendable {
    public private(set) var events: [GlookoDiagnosticEvent] = []
    public var lastDoseCallback: Date?
    public var lastGlucoseCallback: Date?
    public var lastSettingsCallback: Date?
    public var lastInspection: GlookoSyncInspection?
    public var inspectionError: String?
    public init() {}
    public mutating func record(_ event: GlookoDiagnosticEvent) {
        events.append(event)
        trim(now: event.date)
    }
    fileprivate mutating func trim(now: Date) {
        events = Array(events.filter { $0.date >= now.addingTimeInterval(-48 * 3600) }.suffix(250))
    }
}

public struct GlookoDiagnosticsRepository {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    private func url(_ accountID: String) -> URL {
        directory.appendingPathComponent(GlookoAccount(id: accountID, email: "").storageKey)
            .appendingPathComponent("diagnostics.json")
    }
    public func load(accountID: String) throws -> GlookoDiagnostics {
        do {
            var state = try JSONDecoder().decode(GlookoDiagnostics.self, from: Data(contentsOf: url(accountID)))
            state.inspectionError = state.inspectionError.map(GlookoClient.redact)
            state.trim(now: Date()); return state
        }
        catch CocoaError.fileReadNoSuchFile { return .init() }
    }
    public func save(_ state: GlookoDiagnostics, accountID: String) throws {
        let file = url(accountID)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// A detailed log for troubleshooting. Every line goes to the system log, which Xcode and Console show,
/// with the prefix "Glooko", and to a buffer in memory that the sign-in and diagnostics screens can share.
/// Callers pass text that is already safe to publish: no passwords, session cookies, full email addresses,
/// account IDs or health values. `sanitisedBody` and `maskedEmail` help with that.
public enum GlookoLog {
    public enum Level: String, Sendable { case info = "INFO", error = "ERROR" }

    private static let lock = NSLock()
    private static var buffer: [String] = []
    private static let capacity = 3000
    private static let lineLimit = 900
    #if canImport(os)
    private static let system = OSLog(subsystem: "com.loopkit.GlookoService", category: "GlookoLog")
    #endif

    public static func info(_ category: String, _ message: @autoclosure () -> String) { write(.info, category, message()) }
    public static func error(_ category: String, _ message: @autoclosure () -> String) { write(.error, category, message()) }

    public static func write(_ level: Level, _ category: String, _ message: String) {
        let stamp = GlookoClient.isoTimestamp(Date())
        let parts = split(message)
        lock.lock()
        for (index, part) in parts.enumerated() {
            let counter = parts.count > 1 ? " (\(index + 1)/\(parts.count))" : ""
            let line = "Glooko \(level.rawValue) [\(category)]\(counter) \(part)"
            buffer.append("\(stamp) \(line)")
            #if canImport(os)
            os_log("%{public}@", log: system, type: level == .error ? .error : .default, line)
            #endif
        }
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        lock.unlock()
    }

    /// The buffered lines, oldest first. The buffer lives only while Loop runs.
    public static var lines: [String] { lock.lock(); defer { lock.unlock() }; return buffer }

    public static func export(header: String? = nil) -> String {
        var text = "Glooko detailed log, \(GlookoClient.isoTimestamp(Date()))\n"
        if let header { text += header + "\n" }
        text += "Email addresses are masked. Passwords, session cookies and request contents are never logged.\n\n"
        return text + lines.joined(separator: "\n") + "\n"
    }

    static func split(_ message: String) -> [String] {
        guard message.count > lineLimit else { return [message] }
        var parts: [String] = [], rest = Substring(message)
        while !rest.isEmpty { parts.append(String(rest.prefix(lineLimit))); rest = rest.dropFirst(lineLimit) }
        return parts
    }

    /// "a…z@g…l.com (23 characters)", plus any whitespace or capitals that might stop a sign-in.
    public static func maskedEmail(_ email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        func mask(_ s: Substring) -> String { s.count <= 2 ? String(repeating: "•", count: s.count) : "\(s.first!)…\(s.last!)" }
        var masked: String
        if parts.count == 2 {
            let domain = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            let hasTLD = domain.count > 1 && !domain.last!.isEmpty
            let tld = hasTLD ? "." + domain.last! : ""
            let host = hasTLD ? parts[1].dropLast(tld.count) : parts[1]
            masked = "\(mask(parts[0]))@\(mask(host))\(tld)"
        } else { masked = "<no @ sign>" }
        masked += " (\(trimmed.count) characters"
        if trimmed != email { masked += ", leading or trailing spaces" }
        if trimmed != trimmed.lowercased() { masked += ", has capitals" }
        if trimmed.contains(where: \.isWhitespace) { masked += ", has a space inside" }
        return masked + ")"
    }

    /// Facts about a password that can explain a refusal, without the password or its length.
    public static func passwordFacts(_ password: String) -> String {
        var facts = [password.isEmpty ? "empty" : "not empty"]
        if password != password.trimmingCharacters(in: .whitespacesAndNewlines) { facts.append("leading or trailing spaces") }
        if password.unicodeScalars.contains(where: { !$0.isASCII }) { facts.append("non-ASCII characters") }
        if password.contains(where: \.isNewline) { facts.append("a line break") }
        return facts.joined(separator: ", ")
    }

    /// Replaces listed secrets longest-first so a shorter secret can't leave part of a longer one behind.
    public static func scrub(_ text: String, secrets: [(String, String)]) -> String {
        var result = text
        for (secret, label) in secrets.filter({ !$0.0.isEmpty }).sorted(by: { $0.0.count > $1.0.count }) {
            result = result.replacingOccurrences(of: secret, with: label, options: .caseInsensitive)
        }
        return result
    }

    /// Glooko's own error message from an answer, safe to show: the first `error` or `message` text, with the
    /// listed secrets and anything like an email or token taken out. Nil when there's no such text.
    public static func readableMessage(_ data: Data, secrets: [(String, String)] = []) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func first(_ value: Any?) -> String? {
            switch value {
            case let text as String: return text
            case let list as [Any]: return list.lazy.compactMap(first).first
            case let map as [String: Any]: return map.keys.sorted().lazy.compactMap { first(map[$0]) }.first
            default: return nil
            }
        }
        for key in ["error", "message", "errors", "error_description", "errorMessage"] {
            if let text = first(object[key])?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return String(GlookoClient.redact(scrub(text, secrets: secrets)).prefix(200))
            }
        }
        return nil
    }

    /// Keys whose values Glooko uses for errors and outcomes. Every other value is shown only by type.
    static let readableKeys: Set<String> = [
        "error", "errors", "message", "messages", "status", "code", "reason", "detail", "details", "title",
        "description", "error_description", "success", "result", "locked", "type", "alert", "notice", "flash",
        "info", "warning", "warnings", "statuscode", "errorcode", "errormessage", "region", "base",
    ]

    /// A safe summary of a response body. JSON is parsed before secret replacement so a secret containing
    /// JSON syntax can't break parsing, and escaped secrets are scrubbed after decoding. Values appear only
    /// for error-like keys and true/false flags. URLs show only their host. HTML shows its title.
    public static func sanitisedBody(_ data: Data, contentType: String?, secrets: [(String, String)] = []) -> String {
        guard !data.isEmpty else { return "(empty body)" }
        if let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return "JSON " + summarise(object, key: nil, depth: 0, secrets: secrets)
        }
        let text = scrub(String(decoding: data, as: UTF8.self), secrets: secrets)
        if contentType?.lowercased().contains("html") == true || text.lowercased().contains("<html") {
            let title = text.range(of: #"(?is)<title[^>]*>(.*?)</title>"#, options: .regularExpression).map {
                text[$0].replacingOccurrences(of: #"(?is)</?title[^>]*>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return "HTML, \(data.count) bytes, title: \(title.map { String(GlookoClient.redact($0).prefix(120)) } ?? "none")"
        }
        let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return "text, \(data.count) bytes: \(GlookoClient.redact(flat.prefix(1000)).prefix(300))"
    }

    static func summarise(_ value: Any, key: String?, depth: Int, secrets: [(String, String)] = []) -> String {
        let readable = key.map { readableKeys.contains($0.lowercased()) } ?? false
        let isErrorMap = key?.lowercased() == "errors"
        switch value {
        case let dictionary as [String: Any]:
            guard depth < 5 else { return "{…}" }
            let fields = dictionary.keys.sorted().prefix(40).map { name in
                let child = dictionary[name]!
                let childKey = isErrorMap && !(child is [String: Any]) ? key : name
                let safeName = GlookoClient.redact(scrub(name, secrets: secrets))
                return "\(safeName): \(summarise(child, key: childKey, depth: depth + 1, secrets: secrets))"
            }
            return "{" + fields.joined(separator: ", ") + (dictionary.count > 40 ? ", …" : "") + "}"
        case let array as [Any]:
            guard depth < 5 else { return "[…]" }
            let items = array.prefix(5).map { item in
                let itemKey = isErrorMap && (item is [String: Any]) ? nil : key
                return summarise(item, key: itemKey, depth: depth + 1, secrets: secrets)
            }
            return "[" + items.joined(separator: ", ") + (array.count > 5 ? ", … \(array.count) items" : "") + "]"
        case let string as String:
            let cleaned = scrub(string, secrets: secrets)
            if let url = URLComponents(string: cleaned), let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http"), let host = url.host {
                return "<URL \(scheme)://\(host)>"
            }
            if readable { return "\"\(GlookoClient.redact(cleaned).prefix(200))\"" }
            return cleaned != string ? "<text>" : "<text, \(string.count) characters>"
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return readable ? number.stringValue : "<number>"
        case is NSNull: return "null"
        default: return "<\(type(of: value))>"
        }
    }

    /// Response headers that help trace a request. Cookies appear by name and state only.
    public static func headerSummary(_ response: HTTPURLResponse, cookies: [HTTPCookie], secrets: [(String, String)] = []) -> String {
        let wanted = ["server", "via", "x-request-id", "x-runtime", "cf-ray", "x-amz-cf-id", "x-amz-cf-pop",
                      "x-cache", "www-authenticate", "retry-after", "x-frame-options", "content-length"]
        var parts: [String] = []
        for (name, value) in response.allHeaderFields {
            let lower = "\(name)".lowercased()
            if wanted.contains(lower) {
                parts.append("\(lower)=\(GlookoClient.redact(scrub("\(value)", secrets: secrets)).prefix(120))")
            }
            if lower == "location", let url = URLComponents(string: "\(value)") {
                let path = GlookoClient.redact(scrub(url.path, secrets: secrets)).prefix(120)
                parts.append("location=\(url.host ?? "(relative)")\(path)")
            }
        }
        let cookieNames = cookies.map { cookie in
            let state = cookie.value.isEmpty ? "empty" : (cookie.expiresDate.map { $0 <= Date() ? "expired" : "set" } ?? "set")
            return "\(cookie.name) (\(state))"
        }
        if !cookieNames.isEmpty { parts.append("set-cookie: " + cookieNames.joined(separator: ", ")) }
        return parts.sorted().joined(separator: "; ")
    }
}
