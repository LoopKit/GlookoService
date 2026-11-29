import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Glooko keeps each account on one region's servers. Any other region refuses the sign-in as if the password were wrong.
public enum GlookoRegion: String, CaseIterable, Codable, Sendable {
    case unitedStates = "us", canada = "ca", europe = "eu", germanyFrance = "de-fr"

    /// Europe keeps the hosts the service has always used. The other regions follow the same pattern.
    public var servers: GlookoClient.Region {
        switch self {
        case .europe: return .init(signInHosts: ["eu.api.glooko.com", "global.api.glooko.com"], dataHost: "eu.api.glooko.com", id: self)
        default:
            let host = "\(rawValue).api.glooko.com"
            return .init(signInHosts: [host], dataHost: host, id: self)
        }
    }

    public var localizedName: String {
        switch self {
        case .unitedStates: return LocalizedString("United States", comment: "Glooko region: the United States servers")
        case .canada: return LocalizedString("Canada", comment: "Glooko region: the Canadian servers")
        case .europe: return LocalizedString("Europe and UK", comment: "Glooko region: the European and UK servers")
        case .germanyFrance: return LocalizedString("Germany and France", comment: "Glooko region: the German and French servers")
        }
    }

    /// The region to offer first, from the phone's region. Anywhere not listed starts on Europe, as before.
    public static func suggested(forRegionCode code: String?) -> GlookoRegion {
        switch code?.uppercased() {
        case "US", "PR", "GU", "VI", "AS", "MP", "UM": return .unitedStates
        case "CA": return .canada
        default: return .europe
        }
    }

    /// Glooko's own web sign-in for the region, where people can check their email and password or reset them.
    public var website: URL {
        URL(string: self == .unitedStates ? "https://my.glooko.com" : "https://\(rawValue).my.glooko.com")!
    }

    /// Reads a region from an `https://<region>.patient-api.glooko.com` address. Anything else is ignored.
    init?(apiBase: String) {
        guard let url = URLComponents(string: apiBase), url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host.hasSuffix(".patient-api.glooko.com") else { return nil }
        self.init(rawValue: String(host.dropLast(".patient-api.glooko.com".count)))
    }
}

/// Glooko's patient-app session API, as observed from Glooko iOS 6.17.2 traffic. It is undocumented, so every
/// write is confirmed by reading it back.
/// Writes are upserts keyed on a client-generated `guid`; a delete is the same record with `softDeleted: 1`.
public final class GlookoClient: @unchecked Sendable {
    public struct Region: Sendable {
        public var signInHosts: [String]
        public var dataHost: String
        public var id: GlookoRegion?
        /// Answers which region an email's account is in. It isn't region-specific.
        public var lookupHost: String
        public init(signInHosts: [String], dataHost: String, id: GlookoRegion? = nil, lookupHost: String = "global.api.glooko.com") {
            self.signInHosts = signInHosts; self.dataHost = dataHost; self.id = id; self.lookupHost = lookupHost
        }
        public static let eu = Region(signInHosts: ["eu.api.glooko.com", "global.api.glooko.com"],
                                      dataHost: "eu.patient-api.glooko.com", id: .europe)
    }

    public static let sessionCookieName = "_logbook-web_session"

    public let region: Region
    private let lock = NSLock()
    private var cookie: String?
    public var sessionCookie: String? {
        get { lock.lock(); defer { lock.unlock() }; return cookie }
        set { lock.lock(); defer { lock.unlock() }; cookie = newValue }
    }
    private var traceObserver: (@Sendable (GlookoRequestTrace) -> Void)?
    public var requestObserver: (@Sendable (GlookoRequestTrace) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return traceObserver }
        set { lock.lock(); defer { lock.unlock() }; traceObserver = newValue }
    }
    private let session: URLSession
    public init(region: Region = .eu, sessionCookie: String? = nil, configuration: URLSessionConfiguration = .ephemeral) {
        self.region = region
        self.cookie = sessionCookie
        let config = configuration
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
    }

    /// Cookie names, value lengths and response keys from the last sign-in attempt; never values.
    public private(set) var lastSignInDiagnostics = ""

    public struct HTTPResult: @unchecked Sendable {
        public var status: Int
        public var body: Data
        public var setCookies: [HTTPCookie]
        public var contentType: String? = nil
        public var serverDate: Date? = nil
        public var text: String { String(decoding: body, as: UTF8.self) }
    }

    // MARK: Sign-in

    /// Tries the JSON sign-in on each candidate host and returns the host that issued a session cookie.
    @discardableResult
    public func signIn(email: String, password: String) async throws -> String {
        var failures: [String] = []
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let secrets = [(password, "<password>"), (trimmedEmail, "<email>")]
        GlookoLog.info("sign-in", "Starting: region \(region.id?.rawValue ?? "custom"), sign-in hosts \(region.signInHosts.joined(separator: ", ")), data host \(region.dataHost), email \(GlookoLog.maskedEmail(email)), password \(GlookoLog.passwordFacts(password))")
        // v2 takes `userLogin` (app shape); v3 takes `user` (nightscout-connect after Glooko's 2025 change).
        let attempts: [(String, [String: Any])] = [
            ("/api/v3/users/sign_in", ["user": ["email": email, "password": password]]),
            ("/api/v2/users/sign_in", ["userLogin": ["email": email, "password": password]]),
        ]
        for host in region.signInHosts {
            for (path, body) in attempts {
                try Task.checkCancellation()
                let result: HTTPResult
                GlookoLog.info("sign-in", "Trying \(host)\(path) with a \(body.keys.sorted().joined(separator: ","))-shaped body")
                do {
                    result = try await send("POST", host: host, path: path,
                                            body: try JSONSerialization.data(withJSONObject: body), authenticated: false,
                                            redacting: secrets)
                } catch {
                    if Task.isCancelled { GlookoLog.info("sign-in", "Cancelled"); throw CancellationError() }
                    let failure = error as NSError
                    GlookoLog.error("sign-in", "\(host)\(path): network error \(failure.domain) \(failure.code); trying the next option")
                    failures.append("\(host)\(path): network error \(failure.code)"); continue
                }
                let usableCookie = result.setCookies.last(where: {
                    $0.name == Self.sessionCookieName && !$0.value.isEmpty &&
                    ($0.expiresDate.map { $0 > Date() } ?? true)
                })
                let jsonResponse = result.contentType?.lowercased().contains("text/html") != true
                lastSignInDiagnostics = "HTTP \(result.status); usable session cookie \(usableCookie != nil); non-HTML response \(jsonResponse)"
                let sessionCookies = result.setCookies.filter { $0.name == Self.sessionCookieName }
                let cookieState = usableCookie != nil ? "usable" : sessionCookies.isEmpty ? "missing" :
                    sessionCookies.contains { $0.value.isEmpty } ? "empty" : "expired"
                GlookoLog.info("sign-in", "\(host)\(path) answered HTTP \(result.status), content type \(result.contentType ?? "none"), session cookie \(cookieState)")
                let twoHundredBody = (200..<300).contains(result.status) ?
                    "; body \(GlookoLog.sanitisedBody(result.body, contentType: result.contentType, secrets: secrets))" : ""
                // MFA can issue a provisional cookie. It is not an authorised session.
                if Self.twoFactorRequired(result.body) {
                    GlookoLog.error("sign-in", "Glooko asked for two-step verification, which Loop can't do\(twoHundredBody)")
                    throw GlookoError.twoFactorRequired
                }
                if (200..<300).contains(result.status), jsonResponse, let cookie = usableCookie {
                    sessionCookie = "\(cookie.name)=\(cookie.value)"
                    GlookoLog.info("sign-in", "Signed in through \(host)\(path)")
                    return "\(host)\(path)"
                }
                // Never include server text or transport descriptions in a password-handling failure:
                // either can echo credentials. Status/path metadata are sufficient for diagnostics.
                failures.append("\(host)\(path): HTTP \(result.status); authorised session not established")
                // A credential/account rejection will not improve on another host or payload shape.
                if [401, 403, 423, 429].contains(result.status) {
                    GlookoLog.error("sign-in", "Stopping after HTTP \(result.status) from \(host)\(path). Other hosts and body shapes aren't tried, so a wrong password can't lock the account.")
                    let said = GlookoLog.readableMessage(result.body, secrets: secrets)
                    throw GlookoError.credentialRejected(result.status, region: region.id, glookoSays: said)
                }
                GlookoLog.error("sign-in", "\(host)\(path) didn't give a session (HTTP \(result.status), session cookie \(cookieState), JSON \(jsonResponse))\(twoHundredBody); trying the next option")
            }
        }
        GlookoLog.error("sign-in", "Every option failed: \(failures.joined(separator: " | "))")
        throw GlookoError.signInFailed(failures)
    }

    /// Asks Glooko which region holds an email's account, sending only a SHA-256 hash of the address.
    /// A hint, never a route. Glooko gives a made-up address the same Europe answer as a real European
    /// account, so Europe says nothing and is never reported.
    public func listedRegion(email: String) async -> GlookoRegion? {
        let normalised = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hash = SHA256.hash(data: Data(normalised.utf8)).map { String(format: "%02x", $0) }.joined()
        GlookoLog.info("region lookup", "Asking \(region.lookupHost) which region holds this email (sending only its SHA-256)")
        let result: HTTPResult
        do {
            result = try await send("GET", host: region.lookupHost, path: "/api/v2/users/region?emailHash=\(hash)",
                                    body: nil, authenticated: false)
        } catch {
            if Task.isCancelled { GlookoLog.info("region lookup", "Cancelled"); return nil }
            GlookoLog.error("region lookup", "Network error \((error as NSError).domain) \((error as NSError).code); no hint given")
            return nil
        }
        guard result.status == 200,
              let object = try? JSONSerialization.jsonObject(with: result.body) as? [String: Any],
              let base = (object["urls"] as? [String: Any])?["apiBase"] as? String else {
            GlookoLog.error("region lookup", "No usable answer: HTTP \(result.status), body \(GlookoLog.sanitisedBody(result.body, contentType: result.contentType))")
            return nil
        }
        let listed = GlookoRegion(apiBase: base)
        let host = URLComponents(string: base)?.host ?? "unreadable"
        GlookoLog.info("region lookup", "Glooko lists this email at \(host), which is \(listed?.rawValue ?? "not a known region")" +
            (listed == .europe ? ". Europe is ignored, because Glooko gives the same answer for an address it doesn't know." : ""))
        return listed == .europe ? nil : listed
    }

    // MARK: Requests

    public func get(_ path: String, headers: [String: String] = [:]) async throws -> HTTPResult {
        try await send("GET", host: region.dataHost, path: path, body: nil, authenticated: true, headers: headers)
    }

    /// `PUT /api/v2/<resource>` with `{ "<key>": records }`, the app's upsert shape. The key defaults to the
    /// camelCase last path component (`pumps/normal_boluses` → `normalBoluses`), matching the GET pages.
    public func put(resource: String, records: [[String: Any]], key: String? = nil, host: String? = nil) async throws -> HTTPResult {
        let resourceKey = try Self.resourceKey(resource)
        let key = key ?? resourceKey
        let body = try JSONSerialization.data(withJSONObject: [key: records])
        return try await send("PUT", host: host ?? region.dataHost, path: "/api/v2/\(resource)", body: body, authenticated: true)
    }

    public func send(_ method: String, host: String, path: String, body: Data?, authenticated: Bool,
                     headers: [String: String] = [:], redacting secrets: [(String, String)] = []) async throws -> HTTPResult {
        guard let url = URL(string: "https://\(host)\(path)") else {
            let safePath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
            GlookoLog.error("HTTP", "Couldn't build a URL for \(method) \(host) \(GlookoClient.redact(GlookoLog.scrub(safePath, secrets: secrets)).prefix(80))")
            throw GlookoError.badURL(path)
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("en-GB", forHTTPHeaderField: "glookoOverrideLocale")
        req.setValue("Loop-GlookoService (+https://github.com/Nutcasey/GlookoService)", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if authenticated {
            guard let cookie = sessionCookie else {
                GlookoLog.error("HTTP", "\(method) \(host)\(url.path) not sent: no session cookie")
                throw GlookoError.notSignedIn
            }
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        try Task.checkCancellation()
        let queryNames = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name).joined(separator: ",")
        let request = "\(method) \(host)\(url.path)" + (queryNames.map { "?[\($0)]" } ?? "")
        // Omit sent byte counts on credential-bearing requests so the password's length can't be worked out.
        let sentBytes = secrets.isEmpty ? (body?.count ?? 0) : 0
        let size = secrets.isEmpty ? ", \(body?.count ?? 0) bytes" : ""
        GlookoLog.info("HTTP", "→ \(request)\(size)" +
            (body.map { ", body keys \(Self.keys($0))" } ?? "") + (authenticated ? ", with session cookie" : ", no session cookie"))
        let upload: GlookoRequestTrace.Upload? = method == "PUT" && url.path == "/api/v2/insulins" ? .insulin :
            method == "PUT" && url.path == "/api/v2/foods" ? .carbs :
            method == "POST" && url.path == "/api/v3/device/file/upload" && url.query?.contains("extractorName=LibreviewCSV") == true ? .glucose : nil
        let started = Date()
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: req, delegate: RefuseRedirects.shared) }
        catch {
            let failure = error as NSError
            let detail = GlookoClient.redact(GlookoLog.scrub(failure.localizedDescription, secrets: secrets)).prefix(200)
            GlookoLog.error("HTTP", "← \(request) failed after \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(failure.domain) \(failure.code) \(detail)")
            requestObserver?(.init(upload: upload, method: method, route: url.path, status: nil, duration: Date().timeIntervalSince(started),
                sentBytes: sentBytes, receivedBytes: 0, errorCode: (error as NSError).code))
            throw error
        }
        requestObserver?(.init(upload: upload, method: method, route: url.path, status: (response as? HTTPURLResponse)?.statusCode,
            duration: Date().timeIntervalSince(started), sentBytes: sentBytes, receivedBytes: data.count, errorCode: nil))
        guard let http = response as? HTTPURLResponse else {
            GlookoLog.error("HTTP", "← \(request): not an HTTP response")
            throw GlookoError.invalidResponse
        }
        let fields = http.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        let succeeded = (200..<300).contains(http.statusCode)
        // A successful body can hold account and health data, so only failures show theirs.
        let line = "← \(request): HTTP \(http.statusCode) in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(data.count) bytes, \(contentType ?? "no content type"); headers: \(GlookoLog.headerSummary(http, cookies: cookies, secrets: secrets))" +
            (!succeeded ? "; body \(GlookoLog.sanitisedBody(data, contentType: contentType, secrets: secrets))" : "")
        if succeeded { GlookoLog.info("HTTP", line) } else { GlookoLog.error("HTTP", line) }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX"); clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return HTTPResult(status: http.statusCode, body: data, setCookies: cookies,
                          contentType: http.value(forHTTPHeaderField: "Content-Type"),
                          serverDate: http.value(forHTTPHeaderField: "Date").flatMap(clock.date(from:)))
    }

    static func resourceKey(_ resource: String) throws -> String {
        guard resource.range(of: #"^[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)*(?:/[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)*)*$"#,
                             options: .regularExpression) != nil,
              let last = resource.split(separator: "/").last else { throw GlookoError.invalidResource }
        let parts = last.split(separator: "_")
        guard let first = parts.first else { throw GlookoError.invalidResource }
        return String(first) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    static func keys(_ data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "(non-JSON)" }
        return obj.map { k, v in (v as? [String: Any]).map { "\(k){\($0.keys.sorted().joined(separator: ","))}" } ?? k }
            .sorted().joined(separator: ", ")
    }

    // MARK: Helpers

    public static func errorDescription(_ error: Error) -> String {
        let transport = error as NSError
        if transport.domain == NSURLErrorDomain {
            return String(format: LocalizedString("Network request failed (%1$@, code %2$ld)", comment: "Glooko error: a network request failed. The parameters are the error domain and code."), transport.domain, transport.code)
        }
        return redact(String(describing: error))
    }

    static func twoFactorRequired(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return ["twoFaRequired", "two_fa_required", "twoFactorRequired"].contains { (obj[$0] as? Bool) == true }
    }

    /// Strips anything that looks like a token or e-mail from text shown in diagnostics.
    public static func redact<S: StringProtocol>(_ text: S) -> String {
        var s = String(text)
        // NSError descriptions include failing URLs, including patient IDs in graph queries.
        // Sanitise every URL, not just the deliberately sparse request traces.
        if let expression = try? NSRegularExpression(pattern: #"(?i)https?://[^\s<>\"\]]+"#) {
            for match in expression.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let range = Range(match.range, in: s) else { continue }
                var url = URLComponents(string: String(s[range]))
                url?.user = nil; url?.password = nil; url?.query = nil; url?.fragment = nil
                s.replaceSubrange(range, with: url?.string ?? "<redacted URL>")
            }
        }
        for pattern in [#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+"#, #"(?i)(token|cookie|session)[^,}]*"#] {
            s = s.replacingOccurrences(of: pattern, with: "<redacted>", options: .regularExpression)
        }
        return s
    }

    public static func isoTimestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = RefuseRedirects()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum GlookoError: Error, CustomStringConvertible {
    case signInFailed([String]), twoFactorRequired, notSignedIn, badURL(String), invalidResource, invalidResponse
    case authenticationRequired(Int), requestRejected(String), entriesRefused(status: Int, detail: String)
    /// Glooko refused the email and password, or the account. `glookoSays` is Glooko's own message, with the
    /// email and password taken out.
    case credentialRejected(Int, region: GlookoRegion?, glookoSays: String?)
    /// Refused in the chosen region, and Glooko lists the email in another one.
    case listedInAnotherRegion(tried: GlookoRegion, listed: GlookoRegion)
    public var description: String {
        switch self {
        case .signInFailed(let f): return LocalizedString("Sign-in failed:", comment: "Glooko error: heading before the reasons sign-in failed") + "\n  " + f.joined(separator: "\n  ")
        case .twoFactorRequired: return LocalizedString("This Glooko account uses two-step verification, which Loop can't use yet.", comment: "Glooko error: the account needs two-step verification")
        case .notSignedIn: return LocalizedString("Sign in to Glooko again.", comment: "Glooko error: the user must sign in again")
        case .badURL(let p): return "Bad URL path \(p)"
        case .invalidResource: return "Invalid Glooko resource name"
        case .invalidResponse: return LocalizedString("Glooko sent an unexpected response.", comment: "Glooko error: Glooko's reply couldn't be read")
        case .authenticationRequired: return LocalizedString("The Glooko session has expired. Sign in again.", comment: "Glooko error: the session expired")
        case .credentialRejected(let status, let region, let said):
            return Self.refusal(status: status, region: region, glookoSays: said)
        case .listedInAnotherRegion(let tried, let listed):
            return String(format: LocalizedString("Glooko's %1$@ servers didn't accept this email and password. Glooko's records suggest the account is in the %2$@ region. Choose that region and sign in again.", comment: "Glooko error: the account may be in another region. The parameters are the region tried and the region Glooko suggests."), tried.localizedName, listed.localizedName)
        case .requestRejected(let reason): return reason
        case .entriesRefused(let status, let detail): return String(format: LocalizedString("Glooko refused the insulin entries (HTTP %1$ld): %2$@", comment: "Glooko error: insulin refused. The parameters are the HTTP status code and Glooko's reason."), status, detail)
        }
    }

    /// What Glooko said, in plain words, then what to do about it.
    private static func refusal(status: Int, region: GlookoRegion?, glookoSays: String?) -> String {
        let website = region?.website.host ?? "my.glooko.com"
        let servers = region.map { String(format: LocalizedString("Glooko's %@ servers", comment: "Glooko error: who refused the sign-in. The parameter is the region name."), $0.localizedName) }
            ?? LocalizedString("Glooko", comment: "Glooko error: who refused the sign-in when the region isn't known")
        var text: String
        switch status {
        case 401:
            text = String(format: LocalizedString("%@ didn't accept this email and password.", comment: "Glooko error: wrong email or password. The parameter says who refused it, such as Glooko's United States servers."), servers)
        case 423:
            text = LocalizedString("Glooko says this account is locked, usually after several wrong passwords.", comment: "Glooko error: the account is locked")
        case 429:
            text = LocalizedString("Glooko has had too many sign-in attempts.", comment: "Glooko error: too many sign-in attempts")
        default:
            text = String(format: LocalizedString("%1$@ refused this account (HTTP %2$ld). It may be locked or restricted.", comment: "Glooko error: the account was refused. The parameters say who refused it and give the HTTP status code."), servers, status)
        }
        if let glookoSays, !glookoSays.isEmpty {
            text += " " + String(format: LocalizedString("Glooko says: “%@”", comment: "Glooko error: Glooko's own words about a refused sign-in. The parameter is Glooko's message."), glookoSays)
        }
        text += "\n\n"
        switch status {
        case 401:
            text += String(format: LocalizedString("Check both are typed exactly, with no old password filled in for you. Then try them at %1$@. If the website refuses them too, reset the password there. If your account was made in another region, choose that region.", comment: "Glooko error: what to do about a wrong email or password. The parameter is Glooko's website, such as my.glooko.com."), website)
        case 429:
            text += LocalizedString("Wait a few minutes before trying again.", comment: "Glooko error: what to do after too many sign-in attempts")
        default:
            text += String(format: LocalizedString("Sign in at %1$@ to check the account, or reset the password there. If it still won't work, contact Glooko support.", comment: "Glooko error: what to do about a locked or restricted account. The parameter is Glooko's website, such as my.glooko.com."), website)
        }
        return text
    }
}

/// User-facing text, looked up in this framework's strings. Diagnostic logs stay in English for support.
private class FrameworkBundle {
    static let main = Bundle(for: FrameworkBundle.self)
}

func LocalizedString(_ key: String, tableName: String? = nil, value: String? = nil, comment: String) -> String {
    if let value {
        return NSLocalizedString(key, tableName: tableName, bundle: FrameworkBundle.main, value: value, comment: comment)
    } else {
        return NSLocalizedString(key, tableName: tableName, bundle: FrameworkBundle.main, comment: comment)
    }
}
