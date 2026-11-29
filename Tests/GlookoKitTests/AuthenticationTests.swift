import XCTest
@testable import GlookoKit

final class AuthenticationTests: XCTestCase {
    private let secret = "synthetic-password-never-log"
    private func client(_ handler: @escaping (URLRequest, Int) throws -> (Int, [String: String], Data)) -> GlookoClient {
        AuthenticationProtocol.configure(handler)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [AuthenticationProtocol.self]
        return GlookoClient(region: .init(signInHosts: ["eu.glooko.test", "global.glooko.test"], dataHost: "eu.glooko.test"), configuration: config)
    }

    func testRefusedSignInLogsGlookosReasonWithoutTheEmailPasswordOrCookie() async throws {
        let email = "Person.Example@mail.example.test"
        let c = client { _, _ in
            let body = #"{"message":"Invalid email or password for \#(email)","locked":false,"user":{"email":"\#(email)","password":"\#(self.secret)","name":"Hidden Name"}}"#
            return (401, ["Content-Type": "application/json", "Set-Cookie": "_logbook-web_session=cookie-value-never-log; Path=/", "X-Request-Id": "req-123"], Data(body.utf8))
        }
        let before = GlookoLog.lines.count
        do { _ = try await c.signIn(email: " " + email, password: secret); XCTFail("Expected a refusal") }
        catch GlookoError.credentialRejected(401, _, _) { }
        let log = GlookoLog.lines.dropFirst(before).joined(separator: "\n")
        for hidden in [email, email.lowercased(), secret, "cookie-value-never-log", "Hidden Name"] {
            XCTAssertFalse(log.contains(hidden), "Logged \(hidden)")
        }
        XCTAssertTrue(log.contains("Invalid email or password for <email>"))
        XCTAssertTrue(log.contains("locked: false"))
        XCTAssertTrue(log.contains("x-request-id=req-123"))
        XCTAssertTrue(log.contains("_logbook-web_session (set)"))
        XCTAssertTrue(log.contains("leading or trailing spaces, has capitals"))
        XCTAssertTrue(log.contains("Stopping after HTTP 401"))
        XCTAssertFalse(log.contains("bytes, body keys"), "Sign-in logs must not expose the request size")
    }

    func testSignInLoggingHandlesDuplicateEscapedSyntaxSecretsNestedObjectsAndSuccessfulBodies() async throws {
        // Password equal to email must not crash; a password matching JSON syntax must not break JSON parsing;
        // JSON-escaped secrets must still be scrubbed; nested objects under readable keys must not expose PII.
        let email = "person@example.test"
        for password in [email, email + "-extra-suffix", #"pass"with\slash"#, "false", ":"] {
            let escaped = password.replacingOccurrences(of: #"\"#, with: #"\\"#).replacingOccurrences(of: "\"", with: #"\""#)
            let c = client { _, _ in
                let body = #"{"message":"Rejected \#(escaped) for \#(email)","locked":false,"result":{"user":{"firstName":"Hidden First","glookoCode":"secret-code"},"error":"Denied"},"errors":{"email":["is invalid"]}}"#
                return (401, ["Content-Type": "application/json"], Data(body.utf8))
            }
            let before = GlookoLog.lines.count
            do { _ = try await c.signIn(email: email, password: password); XCTFail("Expected a refusal") }
            catch GlookoError.credentialRejected(401, _, _) { }
            let log = GlookoLog.lines.dropFirst(before).joined(separator: "\n")
            for hidden in [email, "-extra-suffix", #"pass"with\slash"#, "Hidden First", "secret-code"] {
                XCTAssertFalse(log.contains(hidden), "Logged \(hidden) for password \(password)")
            }
            XCTAssertTrue(log.contains(#"error: "Denied""#), "Expected nested error message for \(password)")
            XCTAssertTrue(log.contains(#"email: ["is invalid"]"#), "Expected Rails error map for \(password)")
        }

        // A successful sign-in must never log its response body.
        let ok = client { _, _ in
            (200, ["Content-Type": "application/json", "Set-Cookie": "_logbook-web_session=cookie-value; Path=/; Secure"],
             Data(#"{"success":true,"message":"Welcome marker"}"#.utf8))
        }
        let beforeOK = GlookoLog.lines.count
        _ = try await ok.signIn(email: email, password: secret)
        let okLog = GlookoLog.lines.dropFirst(beforeOK).joined(separator: "\n")
        XCTAssertFalse(okLog.contains("Welcome marker"), "Successful sign-in body must not be logged")
        XCTAssertFalse(okLog.contains("cookie-value"))
    }

    func testARefusedSignInSaysWhatGlookoSaidAndWhereToCheckWithoutEchoingCredentials() async throws {
        AuthenticationProtocol.configure { _, _ in
            (401, ["Content-Type": "application/json"], Data(#"{"error":"Wrong password for someone@example.test"}"#.utf8))
        }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [AuthenticationProtocol.self]
        let c = GlookoClient(region: .init(signInHosts: ["us.glooko.test"], dataHost: "us.glooko.test", id: .unitedStates), configuration: config)
        do { _ = try await c.signIn(email: "someone@example.test", password: secret); XCTFail("Expected a refusal") }
        catch let error as GlookoError {
            guard case .credentialRejected(401, .unitedStates?, let said) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(said, "Wrong password for <email>")
            let text = error.description
            for expected in ["United States", "didn't accept this email and password", "Glooko says: “Wrong password for <email>”", "my.glooko.com", "reset the password"] {
                XCTAssertTrue(text.contains(expected), "Missing \(expected) in \(text)")
            }
            XCTAssertFalse(text.contains("someone@example.test") || text.contains(secret))
        }
        XCTAssertEqual(GlookoRegion.europe.website.host, "eu.my.glooko.com")
        XCTAssertEqual(GlookoRegion.germanyFrance.website.host, "de-fr.my.glooko.com")
        XCTAssertTrue(GlookoError.credentialRejected(423, region: .canada, glookoSays: nil).description.contains("locked"))
        XCTAssertTrue(GlookoError.credentialRejected(429, region: .canada, glookoSays: nil).description.contains("Wait a few minutes"))
    }

    func testAccountChecksDistinguishTransientFailuresFromAnActualIdentityMismatch() async throws {
        for status in [429, 500, 503] {
            let c = client { _, _ in (status, [:], Data("{}".utf8)) }; c.sessionCookie = "offline=owned"
            do { _ = try await c.verifiedAccount(expectedID: "owned"); XCTFail("Expected transient rejection") }
            catch GlookoError.requestRejected { }
        }
        let c = client { _, index in
            let body = index == 0 ? "{}" : #"{"users":[{"guid":"owned","email":"offline@example.test","softDeleted":false}]}"#
            return (200, [:], Data(body.utf8))
        }
        c.sessionCookie = "offline=owned"
        do { _ = try await c.verifiedAccount(expectedID: "owned"); XCTFail("Expected invalid response") }
        catch GlookoError.invalidResponse { }
        let recovered = try await c.verifiedAccount(expectedID: "owned")
        XCTAssertEqual(recovered.id, "owned")
        do { _ = try await c.verifiedAccount(expectedID: "another"); XCTFail("Expected identity rejection") }
        catch HistoryRepository.Failure.accountMismatch { }
    }

    func testAcceptedCarbsOutsideTheRecentCursorStillConfirmIncludingRepeatedDeletion() async throws {
        let stamp = Date(timeIntervalSince1970: 1_790_812_800)
        for deleted in [false, true] {
            let carb = SourceCarb(id: "accepted", start: stamp, grams: 25, version: 1, deleted: deleted)
            let c = client { request, _ in
                if request.httpMethod != "GET" { return (204, [:], Data()) }
                let since = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "lastUpdatedAt" }?.value
                let row: [String: Any] = ["guid": carb.guids.food, "timestamp": "2026-10-01T00:00:00.000Z",
                    "carbs": 25, "mealGuid": NSNull(), "softDeleted": deleted]
                let page: [String: Any] = ["foods": since?.hasPrefix("1970-") == true ? [row] : [],
                    "lastPage": true, "lastUpdatedAt": "2026-10-01T00:00:00.000Z", "lastGuid": carb.guids.food]
                return (200, [:], try JSONSerialization.data(withJSONObject: page))
            }
            c.sessionCookie = "offline=owned"
            let result = try await c.submitCarbs([carb], timeZone: TimeZone(secondsFromGMT: 0)!)
            XCTAssertEqual(result.confirmed, [carb])
        }
    }
    func testRequestsIdentifyLoopWithoutClaimingGlookoAppOrBrowserIdentity() async throws {
        let c = client { request, index in
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Loop-GlookoService (+https://github.com/Nutcasey/GlookoService)")
            for header in ["deviceInformation", "Origin", "Referer"] {
                XCTAssertNil(request.value(forHTTPHeaderField: header), "Unexpected identity header: \(header)")
            }
            if index == 0 {
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: AuthenticationProtocol.body(request)) as? [String: Any])
                XCTAssertNil(body["deviceInformation"])
                return (200, ["Set-Cookie": "_logbook-web_session=owned-session; Path=/; Secure; HttpOnly", "Content-Type": "application/json"], Data("{}".utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "_logbook-web_session=owned-session")
            return (200, ["Content-Type": "application/json"], Data("{}".utf8))
        }
        _ = try await c.signIn(email: "offline@example.test", password: secret)
        _ = try await c.get("/api/v2/users")
        _ = try await c.put(resource: "insulins", records: [])
        _ = try await c.put(resource: "foods", records: [])
        XCTAssertEqual(AuthenticationProtocol.count, 4)
    }
    func testSignInRotatesHostsAndBodyShapesAndUsesOnlyTheIssuedSessionCookie() async throws {
        let c = client { [secret] request, index in
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: AuthenticationProtocol.body(request)) as? [String: Any])
            let shape = index % 2
            XCTAssertEqual(request.url?.host, index < 2 ? "eu.glooko.test" : "global.glooko.test")
            XCTAssertEqual(request.url?.path, shape == 1 ? "/api/v2/users/sign_in" : "/api/v3/users/sign_in")
            let user = try XCTUnwrap(body[shape == 1 ? "userLogin" : "user"] as? [String: Any])
            XCTAssertEqual(user["email"] as? String, "offline@example.test"); XCTAssertEqual(user["password"] as? String, secret)
            return index < 3 ? (index == 2 ? 404 : 422, [:], Data("rejected shape".utf8)) :
                (200, ["Set-Cookie": "_logbook-web_session=owned-session; Path=/; Secure; HttpOnly", "Content-Type": "application/json"], Data("{}".utf8))
        }
        let route = try await c.signIn(email: "offline@example.test", password: secret)
        XCTAssertEqual(route, "global.glooko.test/api/v2/users/sign_in")
        XCTAssertEqual(AuthenticationProtocol.count, 4)
        XCTAssertEqual(c.sessionCookie, "_logbook-web_session=owned-session")
        XCTAssertFalse(c.lastSignInDiagnostics.contains(secret))
    }
    func testCredentialRejectionAndAccountRestrictionsStopPasswordReplayImmediately() async throws {
        for status in [401, 403, 423, 429] {
            let c = client { [secret] _, _ in (status, [:], Data("server echoed \(secret)".utf8)) }
            do { _ = try await c.signIn(email: "offline@example.test", password: secret); XCTFail("Expected rejection") }
            catch GlookoError.credentialRejected(let actual, _, _) { XCTAssertEqual(actual, status) }
            XCTAssertEqual(AuthenticationProtocol.count, 1)
            XCTAssertNil(c.sessionCookie); XCTAssertFalse(c.lastSignInDiagnostics.contains(secret))
        }
    }
    func testMFAHTMLExpiredAndMissingCookiesCannotEstablishAnAuthorisedSessionOrLeakSecrets() async throws {
        for mode in ["mfa", "html", "expired", "missing"] {
            let c = client { [secret] _, _ in
                var headers = ["Content-Type": mode == "html" ? "text/html" : "application/json"]
                if mode != "missing" { headers["Set-Cookie"] = "_logbook-web_session=provisional; Path=/; Secure" + (mode == "expired" ? "; Expires=Thu, 01 Jan 1970 00:00:00 GMT" : "") }
                let body = mode == "mfa" ? "{\"twoFactorRequired\":true}" : "{\"error\":\"\(secret)\"}"
                return (200, headers, Data(body.utf8))
            }
            do { _ = try await c.signIn(email: "offline@example.test", password: secret); XCTFail("Expected unauthorised \(mode)") }
            catch { XCTAssertFalse(String(describing: error).contains(secret)) }
            XCTAssertNil(c.sessionCookie); XCTAssertFalse(c.lastSignInDiagnostics.contains(secret))
            XCTAssertEqual(AuthenticationProtocol.count, mode == "mfa" ? 1 : 4)
        }
    }
    func testTransportFailuresRotateWithoutExposingDescriptionsAndCancellationStopsRotation() async throws {
        let c = client { [secret] _, _ in throw NSError(domain: "offline", code: 999, userInfo: [NSLocalizedDescriptionKey: secret]) }
        let before = GlookoLog.lines.count
        do { _ = try await c.signIn(email: "offline@example.test", password: secret); XCTFail("Expected failure") }
        catch { XCTAssertFalse(String(describing: error).contains(secret)) }
        XCTAssertFalse(GlookoLog.lines.dropFirst(before).joined(separator: "\n").contains(secret), "Transport error must not log password")
        XCTAssertEqual(AuthenticationProtocol.count, 4)
        AuthenticationProtocol.configure { _, _ in throw CancellationError() }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in stream { break }
            return try await c.signIn(email: "offline@example.test", password: self.secret)
        }
        task.cancel(); continuation.finish()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        XCTAssertEqual(AuthenticationProtocol.count, 0)
    }
}

private final class AuthenticationProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest, Int) throws -> (Int, [String: String], Data))?
    private static var requests = 0
    static var count: Int { lock.lock(); defer { lock.unlock() }; return requests }
    static func configure(_ next: @escaping (URLRequest, Int) throws -> (Int, [String: String], Data)) { lock.lock(); defer { lock.unlock() }; handler = next; requests = 0 }
    static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; result.append(buffer, count: n) }
        return result
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix("glooko.test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler!, index = Self.requests; Self.requests += 1; Self.lock.unlock()
        do {
            let (status, headers, data) = try handler(request, index)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class RegionTests: XCTestCase {
    private let secret = "synthetic-password-never-log"
    private func client(_ handler: @escaping (URLRequest, Int) throws -> (Int, [String: String], Data)) -> GlookoClient {
        RegionProtocol.configure(handler)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [RegionProtocol.self]
        return GlookoClient(region: .init(signInHosts: ["us.glooko.test"], dataHost: "us.glooko.test", id: .unitedStates,
                                          lookupHost: "global.glooko.test"), configuration: config)
    }

    func testEuropeKeepsItsHostsAndEveryOtherRegionUsesItsOwnServers() {
        XCTAssertEqual(GlookoRegion.europe.servers.signInHosts, ["eu.api.glooko.com", "global.api.glooko.com"])
        XCTAssertEqual(GlookoRegion.europe.servers.dataHost, "eu.api.glooko.com")
        XCTAssertEqual(GlookoRegion.unitedStates.servers.signInHosts, ["us.api.glooko.com"])
        XCTAssertEqual(GlookoRegion.unitedStates.servers.dataHost, "us.api.glooko.com")
        XCTAssertEqual(GlookoRegion.canada.servers.dataHost, "ca.api.glooko.com")
        XCTAssertEqual(GlookoRegion.germanyFrance.servers.dataHost, "de-fr.api.glooko.com")
        XCTAssertEqual(GlookoRegion.suggested(forRegionCode: "US"), .unitedStates)
        XCTAssertEqual(GlookoRegion.suggested(forRegionCode: "pr"), .unitedStates)
        XCTAssertEqual(GlookoRegion.suggested(forRegionCode: "CA"), .canada)
        XCTAssertEqual(GlookoRegion.suggested(forRegionCode: "GB"), .europe)
        XCTAssertEqual(GlookoRegion.suggested(forRegionCode: nil), .europe)
    }

    func testOnlyAGlookoPatientAPIAddressNamesARegion() {
        XCTAssertEqual(GlookoRegion(apiBase: "https://us.patient-api.glooko.com"), .unitedStates)
        XCTAssertEqual(GlookoRegion(apiBase: "https://de-fr.patient-api.glooko.com/"), .germanyFrance)
        XCTAssertNil(GlookoRegion(apiBase: "http://us.patient-api.glooko.com"))
        XCTAssertNil(GlookoRegion(apiBase: "https://us.patient-api.glooko.com.example.test"))
        XCTAssertNil(GlookoRegion(apiBase: "https://au.patient-api.glooko.com"))
        XCTAssertNil(GlookoRegion(apiBase: "https://us.api.glooko.com"))
    }

    func testARefusalNamesTheRegionAndTheLookupSendsOnlyAHash() async throws {
        let c = client { request, index in
            if index == 0 { return (401, ["Content-Type": "application/json"], Data("{}".utf8)) }
            XCTAssertEqual(request.url?.host, "global.glooko.test")
            XCTAssertEqual(request.url?.path, "/api/v2/users/region")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let query = try XCTUnwrap(request.url?.query)
            // SHA-256 of "person@example.test", after trimming and lowercasing.
            XCTAssertEqual(query, "emailHash=143b53b0840f6e1fcf8537a38513b59a9f326c72f577f17d1da67393eff1d413")
            return (200, [:], Data(#"{"urls":{"apiBase":"https://ca.patient-api.glooko.com","webApp":"https://ca.my.glooko.com"}}"#.utf8))
        }
        do { _ = try await c.signIn(email: "person@example.test", password: secret); XCTFail("Expected rejection") }
        catch GlookoError.credentialRejected(401, .unitedStates?, _) { }
        XCTAssertEqual(RegionProtocol.count, 1, "A refused password is never tried again, in this region or another")
        let listed = await c.listedRegion(email: "  Person@Example.TEST ")
        XCTAssertEqual(listed, .canada)
        let message = GlookoError.listedInAnotherRegion(tried: .unitedStates, listed: .europe).description
        XCTAssertTrue(message.contains("United States") && message.contains("Europe and UK"))
        XCTAssertTrue(GlookoError.credentialRejected(401, region: .canada, glookoSays: nil).description.contains("Canada"))
    }

    func testAnUnreadableOrForeignLookupAnswerIsIgnored() async {
        // Europe is also what Glooko answers for an address it doesn't know.
        for body in ["not json", #"{"urls":{"apiBase":"https://evil.example.test"}}"#, #"{"urls":{}}"#,
                     #"{"urls":{"apiBase":"https://eu.patient-api.glooko.com"}}"#] {
            let c = client { _, _ in (200, [:], Data(body.utf8)) }
            let listed = await c.listedRegion(email: "person@example.test")
            XCTAssertNil(listed)
        }
        let failing = client { _, _ in (500, [:], Data(#"{"urls":{"apiBase":"https://us.patient-api.glooko.com"}}"#.utf8)) }
        let listed = await failing.listedRegion(email: "person@example.test")
        XCTAssertNil(listed)
    }
}

private final class RegionProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest, Int) throws -> (Int, [String: String], Data))?
    private static var requests = 0
    static var count: Int { lock.lock(); defer { lock.unlock() }; return requests }
    static func configure(_ next: @escaping (URLRequest, Int) throws -> (Int, [String: String], Data)) { lock.lock(); defer { lock.unlock() }; handler = next; requests = 0 }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix("glooko.test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler!, index = Self.requests; Self.requests += 1; Self.lock.unlock()
        do {
            let (status, headers, data) = try handler(request, index)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
