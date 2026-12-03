import Foundation
import HealthKit
import os.log
import LoopKit

/// Reporting only. All owned state and disk transactions share one queue; external callbacks run outside it.
public final class GlookoService: Service {
    public static let pluginIdentifier = "GlookoService"
    public static let localizedTitle = "Glooko"
    public static let stateDidChange = Notification.Name("GlookoServiceStateDidChange")
    public weak var serviceDelegate: ServiceDelegate? { didSet { changed() } }
    public weak var stateDelegate: StatefulPluggableDelegate?
    public weak var remoteDataServiceDelegate: RemoteDataServiceDelegate?

    public struct Status: Equatable {
        public var lastUploadAt: Date?
        public var lastAttemptAt: Date?
        public var lastError: String?
        public var uploadedThrough: Date?
        public var lastConfirmedAt: Date?
        public var verificationDetail: String?
        public var lastCarbConfirmedAt: Date?
        public var carbDetail: String?
        public var carbError: String?
        public var lastGlucoseConfirmedAt: Date?
        public var glucoseThrough: Date?
        public var glucoseDetail: String?
        public var glucoseError: String?
        public var sourceReplayDetail: String?
        /// Why pump insulin is quietly held, such as no pump set up yet. Not a problem, so it never alerts.
        public var insulinWaiting: String?
        public var lastReportCheckedAt: Date?
        public var reportWarnings: [String] = []
        public var reportError: String?
        public var pumpSourceLabel: String?
        public var pumpSourceLabelVerifiedAt: Date?
        public var pumpSourceLabelError: String?
    }
    public struct Summary {
        public var serial: UInt32
        public var historyStart: Date?
        public var records: Int
        public var pendingDoses: Int
        public var committedThrough: Date?
        public var lateDoses: Int
        public var conflictCount: Int
        public var hasUnuploadedRecords: Bool
        public var sourceName: String?
        public var pumpUploadName: String?
        public var canStartNewPeriod: Bool
        public var pendingCarbs: Int
        public var pendingGlucose: Int
        public var correctedBasalIntervals: Int
    }
    public struct Snapshot {
        public var email: String?
        public var isOnboarded: Bool
        public var status: Status
        public var summary: Summary
        /// Streams that have been waiting for over an hour. Shown in the status screen, never alerted.
        public var delays: [GlookoSyncHealth.Stream: GlookoSyncHealth.Delay] = [:]
    }

    private let queue = DispatchQueue(label: "com.loopkit.GlookoService")
    private let log = OSLog(subsystem: "com.loopkit.GlookoService", category: "GlookoService")
    private let repository: HistoryRepository
    private let carbRepository: CarbOutboxRepository
    private let insulinRepository: InsulinOutboxRepository
    private var insulin: InsulinOutbox?
    private var insulinStorageError: String?
    private var account: GlookoAccount?
    private var accountID: String?
    private var storedEmail: String?
    private var onboarded = false
    private var currentStatus = Status()
    private var history: PumpHistoryLog?
    private var storageError: String?
    private var contexts: [ReportingContext] = []
    /// Persisted: a restored service is not re-queried, so its anchors and these flags carry over until
    /// Loop's next source change. Every changed batch is followed by an empty drain callback.
    private var doseQueryDrained = false
    private var settingsQueryDrained = false
    private var deleted = false
    private var lifecycle = UUID()
    private var signInRequest: UUID?
    private var uploadTask: Task<Void, Never>?
    private var uploading = false
    private var uploadWakeRequested = false
    private var forcedUploadRequested = false
    private var client: GlookoClient?
    private var ownsLegacyCredentials = false
    private var carbs: CarbOutbox?
    private var carbStorageError: String?
    private var carbStorageCreated = false
    private var carbTask: Task<Void, Never>?
    private var carbTaskID: UUID?
    private var carbRetryTask: Task<Void, Never>?
    private var carbRetryID: UUID?
    private var carbWakeRequested = false
    private var carbRetryDelay: TimeInterval = 30
    private var carbIdentityVersion = 1
    private var retiredDataCleanupError: String?
    private var glucoseEnabled = true
    private var glucose: GlucoseOutbox?
    private var glucoseStorageCreated = false
    private var glucoseStorageError: String?
    private var glucoseQueryDrained = false
    private var glucoseTask: Task<Void, Never>?
    private var glucoseTaskID: UUID?
    private var glucoseRetryTask: Task<Void, Never>?
    private var glucoseRetryID: UUID?
    private var glucoseRetryDelay: TimeInterval = 30
    private var glucoseRetryWaitsForRejected = false
    private let glucoseRejectionHold: TimeInterval = 60 * 60
    private var glucoseWakeRequested = false
    private var glucoseRepository: GlucoseOutboxRepository { .init(directory: repository.directory) }
    private let credentials = GlookoCredentials()
    private var rememberPassword = false
    private var credentialProtectionMigrated = false
    private var insulinEnabled = false
    private var allowCellular = false
    private var sourceReplayRequired = false
    private var syncHealth = GlookoSyncHealth()
    private var authenticationTask: Task<GlookoClient, Error>?
    private var authenticationID: UUID?
    private var lastAutomaticAuthentication: Date?
    private var healthTask: Task<Void, Never>?
    private var healthTaskID: UUID?
    private var diagnosticState = GlookoDiagnostics()
    private var diagnosticStorageError: String?
    private var diagnosticPersistenceAvailable = true
    private var inspectionTask: Task<Void, Never>?
    private var inspectionID: UUID?
    private var diagnosticRepository: GlookoDiagnosticsRepository { .init(directory: repository.directory) }
    private let uploadInterval: TimeInterval = 15 * 60
    /// Insulin entries Glooko refused on their own, tried again from these dates. Not saved: a restart finds them again.
    private var insulinHeld: [String: Date] = [:]
    private let insulinRefusalHold: TimeInterval = 60 * 60
    /// The region the account was signed in to. State saved before regions existed was always Europe.
    private var region: GlookoRegion = .europe

    private static var historyDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GlookoService", isDirectory: true)
    }

    public init() {
        repository = HistoryRepository(directory: Self.historyDirectory)
        carbRepository = CarbOutboxRepository(directory: Self.historyDirectory)
        insulinRepository = InsulinOutboxRepository(directory: Self.historyDirectory)
        GlookoLog.info("service", "New Glooko service created for sign-in")
    }

    public init?(rawState: RawStateValue) {
        repository = HistoryRepository(directory: Self.historyDirectory)
        carbRepository = CarbOutboxRepository(directory: Self.historyDirectory)
        insulinRepository = InsulinOutboxRepository(directory: Self.historyDirectory)
        storedEmail = rawState["email"] as? String
        accountID = rawState["accountID"] as? String
        region = (rawState["region"] as? String).flatMap(GlookoRegion.init(rawValue:)) ?? .europe
        ownsLegacyCredentials = rawState["legacyCredentialsOwned"] as? Bool ?? (accountID == nil && storedEmail != nil)
        onboarded = rawState["isOnboarded"] as? Bool ?? false
        rememberPassword = rawState["rememberPassword"] as? Bool ?? onboarded
        credentialProtectionMigrated = rawState["credentialProtectionMigrated"] as? Bool ?? false
        insulinEnabled = rawState["insulinEnabled"] as? Bool ?? onboarded
        allowCellular = rawState["allowCellular"] as? Bool ?? onboarded
        lastAutomaticAuthentication = rawState["lastAutomaticAuthentication"] as? Date
        if let data = rawState["syncHealth"] as? Data, let stored = try? JSONDecoder().decode(GlookoSyncHealth.self, from: data) { syncHealth = stored }
        if (rawState["accountVerificationVersion"] as? Int ?? 0) < 1,
           syncHealth.authenticationRequired == "Glooko no longer confirms this account's identity. It may be restricted, closed or signed into another account." {
            // Recheck identity under the corrected HTTP handling. Every write still requires verification.
            syncHealth.authenticationRequired = nil
        }
        glucoseEnabled = rawState["glucoseEnabled"] as? Bool ?? true
        if rawState["glucoseFormat"] as? Int == 2 {
            glucoseStorageCreated = rawState["glucoseStorageCreated"] as? Bool ?? false
            currentStatus.lastGlucoseConfirmedAt = rawState["lastGlucoseConfirmedAt"] as? Date
            currentStatus.glucoseThrough = rawState["glucoseThrough"] as? Date
        }
        currentStatus.lastUploadAt = rawState["lastUploadAt"] as? Date
        currentStatus.lastAttemptAt = rawState["lastAttemptAt"] as? Date
        currentStatus.lastError = (rawState["lastError"] as? String).map(GlookoClient.redact)
        currentStatus.verificationDetail = (rawState["verificationDetail"] as? String).map(GlookoClient.redact)
        currentStatus.lastCarbConfirmedAt = rawState["lastCarbConfirmedAt"] as? Date
        carbIdentityVersion = rawState["carbIdentityVersion"] as? Int ?? 0
        // Older builds lack the marker, but a confirmation proves that an outbox already existed.
        carbStorageCreated = (rawState["carbStorageCreated"] as? Bool ?? false) || currentStatus.lastCarbConfirmedAt != nil
        currentStatus.lastReportCheckedAt = rawState["lastReportCheckedAt"] as? Date
        currentStatus.reportWarnings = (rawState["reportWarnings"] as? [String] ?? []).map(GlookoClient.redact)
        currentStatus.pumpSourceLabel = rawState["pumpSourceLabel"] as? String
        currentStatus.pumpSourceLabelVerifiedAt = rawState["pumpSourceLabelVerifiedAt"] as? Date
        currentStatus.pumpSourceLabelError = (rawState["pumpSourceLabelError"] as? String).map(GlookoClient.redact)
        if rawState["verificationVersion"] as? Int == 1 {
            currentStatus.lastConfirmedAt = rawState["lastConfirmedAt"] as? Date
            currentStatus.uploadedThrough = rawState["uploadedThrough"] as? Date
        }
        if let data = rawState["reportingContexts"] as? Data {
            do { contexts = try JSONDecoder().decode([ReportingContext].self, from: data) }
            catch { currentStatus.lastError = LocalizedString("Couldn't restore pump settings. Waiting for Loop to share them again.", comment: "Glooko error: saved pump settings couldn't be read") }
        }
        if onboarded {
            do {
                history = try repository.loadExisting(accountID: accountID, legacyEmail: storedEmail)
                if accountID == nil { accountID = history?.ownerID }
                if let data = history?.reportingContextData { contexts = try JSONDecoder().decode([ReportingContext].self, from: data) }
            }
            catch { storageError = String(format: LocalizedString("Couldn't restore pump history: %@", comment: "Glooko error: saved pump history couldn't be read. The parameter is the error."), GlookoClient.errorDescription(error)); currentStatus.lastError = storageError }
        }
        if let accountID { restoreCarbs(accountID) }
        if let accountID { restoreDiagnostics(accountID); removeRetiredGlucoseData(accountID) }
        if let accountID, onboarded { restoreInsulin(accountID); restoreGlucose(accountID) }
        // State from before these flags were stored drained its settings if it kept a context.
        doseQueryDrained = rawState["doseQueryDrained"] as? Bool ?? !contexts.isEmpty
        settingsQueryDrained = rawState["settingsQueryDrained"] as? Bool ?? !contexts.isEmpty
        sourceReplayRequired = onboarded && carbIdentityVersion < 1
        if sourceReplayRequired {
            currentStatus.sourceReplayDetail = LocalizedString("Carbs saved before an earlier update may not reach Glooko. To send them, delete the Glooko service, choose Delete and keep local history, then add Glooko again.", comment: "Glooko warning: old carbs need the service re-adding")
        }
        let service = accountID.map { Self.sessionService($0) } ?? Self.legacySessionService
        let cookie = (try? credentials.get(service)) ??
            (ownsLegacyCredentials ? try? credentials.get(Self.legacySessionService) : nil)
        if let cookie {
            client = makeClient(cookie: cookie, cellular: allowCellular, region: region)
            if let client { observeRequests(client, generation: lifecycle) }
        }
        GlookoLog.info("service", "Restored: onboarded \(onboarded), region \(region.rawValue) (saved value \(rawState["region"] as? String ?? "none")), account ID \(accountID != nil ? "saved" : "none"), email \(storedEmail.map(GlookoLog.maskedEmail) ?? "none"), session cookie \(cookie != nil ? "saved" : "none"), remember password \(rememberPassword), insulin \(insulinEnabled), glucose \(glucoseEnabled), mobile data \(allowCellular), sign-in needed: \(syncHealth.authenticationRequired.map { GlookoClient.redact($0) } ?? "no")" +
            (storageError.map { ", storage error: \(GlookoClient.redact($0))" } ?? ""))
    }

    public var email: String? { queue.sync { storedEmail } }
    public var isOnboarded: Bool { queue.sync { onboarded } }
    public var status: Status { queue.sync { statusNow } }
    /// Called on the state queue. The insulin hold is worked out from current state, so it is right straight after a relaunch.
    private var statusNow: Status {
        var status = currentStatus
        if !insulinEnabled { status.insulinWaiting = nil }
        else if !(doseQueryDrained && settingsQueryDrained) { status.insulinWaiting = Self.waitingForLoopHistory }
        else if contexts.isEmpty { status.insulinWaiting = Self.waitingForPumpSettings }
        else { status.insulinWaiting = pumpContexts.last?.isRealPump == true ? nil : Self.waitingForPump }
        return status
    }
    public var summary: Summary { snapshot.summary }
    public var snapshot: Snapshot {
        queue.sync {
            let now = Date()
            let delays = Dictionary(uniqueKeysWithValues: GlookoSyncHealth.Stream.allCases.compactMap { stream in
                syncHealth.delay(stream, now: now).map { (stream, $0) }
            })
            return Snapshot(email: storedEmail, isOnboarded: onboarded, status: statusNow,
                     summary: Summary(serial: 0, historyStart: insulin?.reportingStart ?? history?.historyStart,
                                      records: insulin?.confirmedEntries.count ?? 0,
                                      pendingDoses: insulin?.due.count ?? 0,
                                      committedThrough: insulin?.basalHorizon(now: Date()), lateDoses: 0, conflictCount: 0,
                                      hasUnuploadedRecords: insulin?.due.isEmpty == false,
                                      sourceName: (pumpContexts.last ?? contexts.last)?.sourceName, pumpUploadName: nil, canStartNewPeriod: false,
                                      pendingCarbs: carbs?.due.count ?? 0, pendingGlucose: glucose?.due.count ?? 0, correctedBasalIntervals: 0),
                     delays: delays)
        }
    }

    public var rawState: RawStateValue {
        queue.sync {
            var value: RawStateValue = ["isOnboarded": onboarded, "verificationVersion": 1]
            value["rememberPassword"] = rememberPassword; value["credentialProtectionMigrated"] = credentialProtectionMigrated
            value["insulinEnabled"] = insulinEnabled
            value["glucoseEnabled"] = glucoseEnabled; value["glucoseFormat"] = 2
            value["glucoseStorageCreated"] = glucoseStorageCreated
            value["lastGlucoseConfirmedAt"] = currentStatus.lastGlucoseConfirmedAt
            value["glucoseThrough"] = currentStatus.glucoseThrough
            value["allowCellular"] = allowCellular
            value["sourceReplayRequired"] = sourceReplayRequired
            value["lastAutomaticAuthentication"] = lastAutomaticAuthentication
            value["syncHealth"] = try? JSONEncoder().encode(syncHealth)
            value["accountVerificationVersion"] = 1
            value["email"] = storedEmail; value["accountID"] = accountID; value["region"] = region.rawValue
            value["legacyCredentialsOwned"] = ownsLegacyCredentials
            value["lastUploadAt"] = currentStatus.lastUploadAt; value["lastAttemptAt"] = currentStatus.lastAttemptAt
            value["lastError"] = currentStatus.lastError; value["uploadedThrough"] = currentStatus.uploadedThrough
            value["verificationDetail"] = currentStatus.verificationDetail
            value["lastConfirmedAt"] = currentStatus.lastConfirmedAt
            value["lastCarbConfirmedAt"] = currentStatus.lastCarbConfirmedAt
            value["carbIdentityVersion"] = carbIdentityVersion
            value["carbStorageCreated"] = carbStorageCreated
            value["lastReportCheckedAt"] = currentStatus.lastReportCheckedAt
            value["reportWarnings"] = currentStatus.reportWarnings
            value["pumpSourceLabel"] = currentStatus.pumpSourceLabel
            value["pumpSourceLabelVerifiedAt"] = currentStatus.pumpSourceLabelVerifiedAt
            value["pumpSourceLabelError"] = currentStatus.pumpSourceLabelError
            value["reportingContexts"] = try? JSONEncoder().encode(contexts)
            value["doseQueryDrained"] = doseQueryDrained; value["settingsQueryDrained"] = settingsQueryDrained
            return value
        }
    }

    private func changed() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.publishHealthAlerts()
            self.stateDelegate?.pluginDidUpdateState(self)
            NotificationCenter.default.post(name: Self.stateDidChange, object: self)
        }
    }

    @discardableResult
    public func signIn(email: String, password: String, region: GlookoRegion = .europe, historyStart: Date? = nil, rememberPassword: Bool = false, insulinEnabled: Bool = false, allowCellular: Bool = false, glucoseEnabled: Bool = true) async throws -> String {
        let request = UUID()
        let generation = try queue.sync { () throws -> UUID in
            guard !deleted else { throw CancellationError() }
            signInRequest = request
            return lifecycle
        }
        GlookoLog.info("service", "Sign-in requested: region \(region.rawValue), email \(GlookoLog.maskedEmail(email)), history from \(historyStart.map(GlookoClient.isoTimestamp) ?? "unchanged"), remember password \(rememberPassword), insulin \(insulinEnabled), glucose \(glucoseEnabled), mobile data \(allowCellular), existing account \(queue.sync { accountID != nil }), onboarded \(queue.sync { onboarded })")
        let fresh = makeClient(cellular: allowCellular, region: region)
        let verified: GlookoAccount
        do {
            do { try await fresh.signIn(email: email, password: password) }
            catch GlookoError.credentialRejected(401, let tried?, let said) {
                // An account in another region gets the same 401 as a wrong password, so say where Glooko lists it.
                if let listed = await fresh.listedRegion(email: email), listed != tried {
                    throw GlookoError.listedInAnotherRegion(tried: tried, listed: listed)
                }
                throw GlookoError.credentialRejected(401, region: tried, glookoSays: said)
            }
            verified = try await fresh.verifiedAccount(expectedEmail: email)
        } catch {
            GlookoLog.error("service", "Sign-in failed: \(Self.logDescription(error))")
            throw error
        }
        try Task.checkCancellation()
        try queue.sync {
            guard !deleted, lifecycle == generation, signInRequest == request else {
                GlookoLog.info("service", "Sign-in finished after it was cancelled or replaced; ignoring it")
                throw CancellationError()
            }
            if let accountID, accountID != verified.id {
                GlookoLog.error("service", "Sign-in refused locally: this is a different account from the one Loop was sending to")
                throw HistoryRepository.Failure.accountMismatch
            }
            if accountID == nil, onboarded, storedEmail?.caseInsensitiveCompare(verified.email) != .orderedSame {
                GlookoLog.error("service", "Sign-in refused locally: the email differs from the saved one")
                throw HistoryRepository.Failure.accountMismatch
            }
            if let storageError { GlookoLog.error("service", "Sign-in blocked by storage: \(GlookoClient.redact(storageError))"); throw ServiceError.blocked(storageError) }
            var owned = try repository.bind(verified, legacyEmail: onboarded ? storedEmail : nil)
            if let data = owned.reportingContextData { contexts = try JSONDecoder().decode([ReportingContext].self, from: data) }
            if owned.records.isEmpty && owned.pending.isEmpty && owned.unclassified.isEmpty { owned.historyStart = historyStart ?? Date() }
            try repository.save(owned)
            try credentials.set(rememberPassword ? password : nil, service: Self.passwordService(verified.id))
            try credentials.set(fresh.sessionCookie, service: Self.sessionService(verified.id))
            removeOwnedLegacyCredentials()
            history = owned; account = verified; accountID = verified.id; storedEmail = verified.email; self.region = region
            if carbs == nil { restoreCarbs(verified.id) }
            restoreDiagnostics(verified.id)
            if insulin == nil { restoreInsulin(verified.id) }
            removeRetiredGlucoseData(verified.id)
            if glucose == nil { restoreGlucose(verified.id) }
            observeRequests(fresh, generation: generation)
            cancelUploads(); lifecycle = UUID()
            self.rememberPassword = rememberPassword; credentialProtectionMigrated = true; self.insulinEnabled = insulinEnabled
            self.allowCellular = allowCellular; self.glucoseEnabled = glucoseEnabled
            syncHealth.authenticationRequired = nil; syncHealth.lastAccountVerified = Date()
            lastAutomaticAuthentication = nil
            observeRequests(fresh, generation: lifecycle)
            client = fresh; onboarded = true; signInRequest = nil; currentStatus.lastError = nil
        }
        GlookoLog.info("service", "Signed in and saved: region \(region.rawValue), account key \(verified.storageKey.prefix(8)); starting the first send")
        changed()
        Task { await uploadIfNeeded(force: true) }
        return verified.email
    }

    /// An error as text that is safe to log, with its type so similar messages can be told apart.
    static func logDescription(_ error: Error) -> String {
        "\(type(of: error)): \(GlookoClient.redact(String(describing: error)))"
    }

    public func cancelSignIn() { GlookoLog.info("service", "Sign-in cancelled"); queue.sync { signInRequest = nil } }

    /// Disconnect keeps local history for reconnection. The UI offers a separate explicit erase action.
    public func completeDelete() {
        do { try removeService(eraseLocalData: false) }
        catch { queue.sync { currentStatus.lastError = String(format: LocalizedString("Couldn't remove the Glooko service: %@", comment: "Glooko error: removing the service failed. The parameter is the error."), GlookoClient.errorDescription(error)) }; changed() }
    }

    public func removeService(eraseLocalData: Bool) throws {
        GlookoLog.info("service", "Removing the Glooko service; erase local data \(eraseLocalData)")
        let keys = try queue.sync { () throws -> Set<String> in
            var keys = Set<String>()
            if let accountID { keys.formUnion([Self.passwordService(accountID), Self.sessionService(accountID)]) }
            if ownsLegacyCredentials || eraseLocalData { keys.formUnion([Self.legacyPasswordService, Self.legacySessionService]) }
            if eraseLocalData {
                for key in try repository.localAccountStorageKeys() {
                    keys.formUnion(["GlookoService.\(key).Password", "GlookoService.\(key).Session"])
                }
            }
            deleted = true; onboarded = false; lifecycle = UUID(); signInRequest = nil
            cancelUploads(); client = nil
            return keys
        }
        for key in keys { try credentials.remove(key) }
        if eraseLocalData { try repository.eraseAllLocalData() }
        if let issuer = serviceDelegate {
            Task { @MainActor in
                for id in GlookoSyncHealth.allNoticeIDs.union([Self.testAlertID]) {
                    await issuer.retractAlert(identifier: .init(managerIdentifier: Self.pluginIdentifier, alertIdentifier: id))
                }
            }
        }
        stateDelegate?.pluginWantsDeletion(self)
        changed()
    }

    /// Called on the state queue. Every request-owning task belongs to this lifecycle.
    private func cancelUploads() {
        uploadTask?.cancel(); uploadTask = nil; uploading = false
        authenticationTask?.cancel(); authenticationTask = nil; authenticationID = nil
        healthTask?.cancel(); healthTask = nil; healthTaskID = nil
        inspectionTask?.cancel(); inspectionTask = nil; inspectionID = nil
        uploadWakeRequested = false; forcedUploadRequested = false
        carbTask?.cancel(); carbTask = nil; carbTaskID = nil
        carbRetryTask?.cancel(); carbRetryTask = nil; carbRetryID = nil
        carbWakeRequested = false
        glucoseTask?.cancel(); glucoseTask = nil; glucoseTaskID = nil
        glucoseRetryTask?.cancel(); glucoseRetryTask = nil; glucoseRetryID = nil
        glucoseWakeRequested = false
    }

    private func check(_ generation: UUID) throws {
        try Task.checkCancellation()
        try queue.sync {
            guard !deleted, onboarded, lifecycle == generation else { throw CancellationError() }
        }
    }

    public struct Options {
        public var rememberPassword: Bool
        public var insulinEnabled: Bool
        public var glucoseEnabled: Bool
        public var allowCellular: Bool
        public var authenticationRequired: String?
        public var region: GlookoRegion
    }
    public var options: Options {
        queue.sync { .init(rememberPassword: rememberPassword, insulinEnabled: insulinEnabled, glucoseEnabled: glucoseEnabled,
            allowCellular: allowCellular,
            authenticationRequired: syncHealth.authenticationRequired, region: region) }
    }
    public func configureUploads(insulin: Bool, cellular: Bool, glucose: Bool? = nil) {
        GlookoLog.info("service", "Options changed: insulin \(insulin), mobile data \(cellular), glucose \(glucose.map { "\($0)" } ?? "unchanged")")
        queue.sync {
            let cookie = client?.sessionCookie
            cancelUploads(); lifecycle = UUID()
            insulinEnabled = insulin; allowCellular = cellular
            if let glucose { glucoseEnabled = glucose }
            client = makeClient(cookie: cookie, cellular: allowCellular, region: region)
            if let client { observeRequests(client, generation: lifecycle) }
        }
        changed()
        Task { await uploadIfNeeded(force: true) }
    }
    public func stopRememberingPassword() throws {
        GlookoLog.info("service", "Forgetting the saved password")
        try queue.sync {
            if let accountID { try credentials.remove(Self.passwordService(accountID)) }
            if ownsLegacyCredentials { try credentials.remove(Self.legacyPasswordService) }
            rememberPassword = false
        }
        changed()
    }
    private func makeClient(cookie: String? = nil, cellular: Bool, region: GlookoRegion) -> GlookoClient {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = cellular
        config.allowsExpensiveNetworkAccess = cellular
        config.allowsConstrainedNetworkAccess = false
        return GlookoClient(region: region.servers, sessionCookie: cookie, configuration: config)
    }

    private func authenticatedClient(_ generation: UUID, replacing failed: GlookoClient? = nil) async throws -> GlookoClient {
        try check(generation)
        let owned = try queue.sync { () throws -> (Task<GlookoClient, Error>, UUID) in
            if let required = syncHealth.authenticationRequired {
                GlookoLog.info("auth", "Not contacting Glooko until the user signs in again: \(GlookoClient.redact(required))")
                throw ServiceError.signInRequired
            }
            if let task = authenticationTask, let id = authenticationID { return (task, id) }
            let id = UUID(), renew = failed != nil && failed === client
            let task = Task<GlookoClient, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.establishClient(generation, renew: renew)
            }
            authenticationTask = task; authenticationID = id
            return (task, id)
        }
        defer { queue.sync { if authenticationID == owned.1 { authenticationTask = nil; authenticationID = nil } } }
        do {
            let result = try await owned.0.value
            try check(generation)
            // A concurrent validation can finish before a caller reports an expired data request.
            // Join an actual renewal, but never retry the rejected client itself.
            if let failed, result === failed {
                queue.sync { if authenticationID == owned.1 { authenticationTask = nil; authenticationID = nil } }
                return try await authenticatedClient(generation, replacing: failed)
            }
            return result
        } catch {
            GlookoLog.error("auth", "Couldn't get a signed-in connection: \(Self.logDescription(error))")
            var reason: String?
            switch error {
            case GlookoError.credentialRejected: reason = GlookoClient.errorDescription(error)
            case GlookoError.twoFactorRequired: reason = LocalizedString("Glooko now asks for a sign-in method Loop can't use.", comment: "Glooko sign-in reason: an unsupported sign-in method is required")
            case ServiceError.signInRequired: reason = LocalizedString("The Glooko session has ended, and there's no saved password to sign in again automatically.", comment: "Glooko sign-in reason: the session ended without a saved password")
            case HistoryRepository.Failure.accountMismatch: reason = LocalizedString("Glooko no longer confirms this account. It may be restricted or closed, or another account may be signed in.", comment: "Glooko sign-in reason: the account couldn't be confirmed")
            default: break
            }
            if let reason {
                GlookoLog.error("auth", "Asking the user to sign in again: \(GlookoClient.redact(reason))")
                queue.sync { if lifecycle == generation, !deleted { syncHealth.authenticationRequired = reason; client = nil } }
                changed()
            }
            throw error
        }
    }

    /// Account identity is verified before every submission, including after restoring a stored cookie.
    private func establishClient(_ generation: UUID, renew: Bool = false) async throws -> GlookoClient {
        try check(generation)
        let saved = queue.sync { (client, accountID, storedEmail, ownsLegacyCredentials, allowCellular, region) }
        guard let email = saved.2 else { GlookoLog.error("auth", "No saved email, so Loop can't sign in by itself"); throw ServiceError.signInRequired }
        var fresh = saved.0
        var verified: GlookoAccount?
        GlookoLog.info("auth", "Preparing a connection to region \(saved.5.rawValue): saved session \(fresh != nil), renew \(renew)")
        if !renew, let existing = fresh {
            do { verified = try await existing.verifiedAccount(expectedID: saved.1, expectedEmail: saved.1 == nil ? email : nil) }
            catch GlookoError.authenticationRequired(let status) { GlookoLog.info("auth", "Saved session ended (HTTP \(status))"); fresh = nil }
            catch GlookoError.notSignedIn { GlookoLog.info("auth", "No saved session"); fresh = nil }
        } else { fresh = nil }
        if fresh == nil {
            try queue.sync {
                guard rememberPassword else { GlookoLog.error("auth", "Session needs renewing and no password is saved"); throw ServiceError.signInRequired }
                if let last = lastAutomaticAuthentication, Date().timeIntervalSince(last) < 300 {
                    GlookoLog.info("auth", "Last automatic sign-in was \(Int(Date().timeIntervalSince(last))) s ago; waiting 5 minutes between tries")
                    throw ServiceError.blocked(LocalizedString("Loop tried to sign in again a few minutes ago and is waiting before the next try. Tap Sign in to try now.", comment: "Glooko error: automatic sign-in is waiting"))
                }
                lastAutomaticAuthentication = Date()
            }
            let service = saved.1.map(Self.passwordService) ?? Self.legacyPasswordService
            let password = (try? credentials.get(service)) ??
                (saved.3 ? try? credentials.get(Self.legacyPasswordService) : nil)
            guard let password else { GlookoLog.error("auth", "The saved password couldn't be read from the Keychain"); throw ServiceError.signInRequired }
            GlookoLog.info("auth", "Signing in again with the saved password")
            let replacement = makeClient(cellular: saved.4, region: saved.5)
            observeRequests(replacement, generation: generation)
            try await replacement.signIn(email: email, password: password)
            verified = try await replacement.verifiedAccount(expectedID: saved.1, expectedEmail: saved.1 == nil ? email : nil)
            fresh = replacement
        }
        guard let fresh, let verified else { throw ServiceError.signInRequired }
        observeRequests(fresh, generation: generation)
        try check(generation)
        try queue.sync {
            guard lifecycle == generation, !deleted else { throw CancellationError() }
            if accountID == nil || ownsLegacyCredentials {
                guard storageError == nil, history != nil else { throw ServiceError.blocked(storageError ?? LocalizedString("Pump history is unavailable", comment: "Glooko error: saved pump history isn't loaded")) }
                let migrated = try repository.bind(verified, legacyEmail: storedEmail)
                if (try? credentials.get(Self.passwordService(verified.id))) == nil,
                   let password = try? credentials.get(Self.legacyPasswordService) {
                    try credentials.set(rememberPassword ? password : nil, service: Self.passwordService(verified.id))
                }
                history = migrated; accountID = verified.id
                if carbs == nil { restoreCarbs(verified.id) }
                restoreDiagnostics(verified.id)
                if insulin == nil { restoreInsulin(verified.id) }
            }
            try credentials.set(fresh.sessionCookie, service: Self.sessionService(verified.id))
            if !credentialProtectionMigrated {
                let password = rememberPassword ? try credentials.get(Self.passwordService(verified.id)) : nil
                try credentials.set(password, service: Self.passwordService(verified.id))
                credentialProtectionMigrated = true
            }
            removeOwnedLegacyCredentials()
            account = verified; storedEmail = verified.email; client = fresh; syncHealth.lastAccountVerified = Date()
        }
        GlookoLog.info("auth", "Connection ready")
        return fresh
    }

    /// Called on the state queue after scoped credentials have been saved. Keep the retry flag on failure.
    private func removeOwnedLegacyCredentials() {
        guard ownsLegacyCredentials else { return }
        do {
            try credentials.remove(Self.legacyPasswordService)
            try credentials.remove(Self.legacySessionService)
            ownsLegacyCredentials = false
        } catch { os_log("Legacy credential cleanup will be retried", log: log, type: .error) }
    }

    public func uploadIfNeeded(force: Bool = false) async {
        // Carbs are independent of pump eligibility and must also be drained by Upload now.
        async let carbUpload: Void = sendCarbs(force: force)
        async let glucoseUpload: Void = sendGlucose(force: force)
        let task = queue.sync { () -> Task<Void, Never>? in
            guard onboarded, !deleted, insulinEnabled else { return nil }
            if uploading {
                uploadWakeRequested = true; forcedUploadRequested = forcedUploadRequested || force
                return uploadTask
            }
            if !force, let last = currentStatus.lastAttemptAt, Date().timeIntervalSince(last) < uploadInterval { return nil }
            return beginUpload(force: force, generation: lifecycle)
        }
        await task?.value
        await carbUpload
        await glucoseUpload
    }

    /// Called on the state queue so cancellation and a follow-up drain cannot lose ownership of a task.
    private func beginUpload(force: Bool, generation: UUID) -> Task<Void, Never> {
        uploading = true; uploadWakeRequested = false; forcedUploadRequested = false
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performUpload(force: force, generation: generation)
        }
        uploadTask = task
        return task
    }

    private func performUpload(force: Bool, generation: UUID) async {
        defer {
            queue.sync {
                guard lifecycle == generation else { return }
                let retry = uploadWakeRequested, forced = forcedUploadRequested
                uploading = false; uploadTask = nil; uploadWakeRequested = false; forcedUploadRequested = false
                if retry, !deleted, onboarded,
                   forced || (currentStatus.lastAttemptAt.map({ Date().timeIntervalSince($0) >= uploadInterval }) ?? true) {
                    _ = beginUpload(force: forced, generation: generation)
                }
            }
            changed()
        }
        do {
            try check(generation)
            let needsSubmission = try queue.sync { () throws -> Bool in
                try reconcileInsulin()
                return insulin?.due.isEmpty == false
            }
            guard needsSubmission else { GlookoLog.info("insulin", "Nothing due"); return }
            GlookoLog.info("insulin", "\(queue.sync { insulin?.due.count ?? 0 }) entries due; force \(force)")
            var transport = try await authenticatedClient(generation)
            do { try await migrateInsulinClocks(transport, generation: generation) }
            catch GlookoError.authenticationRequired {
                transport = try await authenticatedClient(generation, replacing: transport)
                try await migrateInsulinClocks(transport, generation: generation)
            }
            if force { queue.sync { insulinHeld = [:] } }
            var batchLimit = 100, refusedAlone = 0, anyAccepted = false
            for _ in 0..<50 {
                try check(generation)
                let batch = try queue.sync { () throws -> ([InsulinOutbox.Entry], TimeZone)? in
                    guard lifecycle == generation, !deleted else { throw CancellationError() }
                    // Authentication is an await boundary: include every source change received during it.
                    try reconcileInsulin()
                    guard var outbox = insulin else { throw ServiceError.blocked(insulinStorageError ?? LocalizedString("Loop's record of insulin sent to Glooko is unavailable", comment: "Glooko error: saved insulin uploads aren't loaded")) }
                    let now = Date()
                    let due = Array(outbox.due.filter { (insulinHeld[$0.guid] ?? .distantPast) <= now }.prefix(batchLimit))
                    guard !due.isEmpty else { return nil }
                    outbox.markSubmitted(due)
                    try saveInsulin(outbox)
                    currentStatus.lastAttemptAt = Date()
                    uploadWakeRequested = false; forcedUploadRequested = false
                    return (due, contexts.last?.timeZone ?? .current)
                }
                guard let (due, timeZone) = batch else { return }
                queue.sync { recordDiagnostic("insulin", "Sending \(due.count) entries: \(due.filter { $0.kind == .basal }.count) basal hours, \(due.filter { $0.kind == .bolus }.count) boluses, \(due.filter(\.deleted).count) deletions") }
                let result: (confirmed: [InsulinOutbox.Entry], heldDeleted: [InsulinOutbox.Entry], detail: String)
                do { result = try await transport.submitInsulin(due, timeZone: timeZone) }
                catch GlookoError.authenticationRequired {
                    transport = try await authenticatedClient(generation, replacing: transport)
                    try check(generation)
                    result = try await transport.submitInsulin(due, timeZone: timeZone)
                }
                catch GlookoError.entriesRefused(let status, _) {
                    // An ID every account shares may already be taken. Only move it once Glooko is known not to hold it.
                    let movable = due.count == 1 && queue.sync { insulin?.canMoveToAccountID(due[0]) == true }
                    let absent = movable ? await transport.holdsInsulin(due[0]) == false : false
                    // Glooko doesn't say which entry it objects to. Halve the batch until the entry is alone, so the rest
                    // still go. Three lone refusals with nothing accepted looks like Glooko itself failing, so wait for the next cycle.
                    let stop = queue.sync { () -> Bool in
                        guard lifecycle == generation, !deleted else { return true }
                        recordDiagnostic("insulin error", "Glooko refused \(due.count) entries (HTTP \(status))")
                        guard due.count == 1, let entry = due.first else { batchLimit = due.count / 2; return false }
                        if absent, var outbox = insulin, outbox.moveToAccountID(entry), (try? saveInsulin(outbox)) != nil {
                            recordDiagnostic("insulin", "Moved the basal at \(WallClock(timeZone: timeZone).string(entry.start).prefix(16)) to this account's own ID")
                            batchLimit = 100
                            return false
                        }
                        insulinHeld[entry.guid] = Date().addingTimeInterval(insulinRefusalHold)
                        recordDiagnostic("insulin error", "Glooko refused the \(entry.kind.rawValue) at \(WallClock(timeZone: timeZone).string(entry.start).prefix(16)); trying again in an hour")
                        currentStatus.lastError = insulinRefusalMessage
                        batchLimit = 100; refusedAlone += 1
                        return refusedAlone >= 3 && !anyAccepted
                    }
                    changed()
                    if stop { return }
                    continue
                }
                batchLimit = 100; anyAccepted = true
                try check(generation)
                let progressed = try queue.sync { () throws -> Bool in
                    guard lifecycle == generation, !deleted, var outbox = insulin else { throw CancellationError() }
                    for entry in result.confirmed { outbox.confirm(entry); insulinHeld[entry.guid] = nil }
                    for entry in result.heldDeleted { outbox.supersede(entry) }
                    if !result.heldDeleted.isEmpty { outbox.refresh(now: Date(), insulinName: reportedInsulinName(for:), utcOffset: { reportingOffset(for: $0, insulin: true) }, accountKey: accountID.map { GlookoAccount(id: $0, email: "").storageKey }) }
                    try saveInsulin(outbox)
                    currentStatus.lastUploadAt = Date(); currentStatus.verificationDetail = result.detail
                    recordDiagnostic("insulin", result.detail)
                    if !result.confirmed.isEmpty {
                        currentStatus.lastConfirmedAt = Date()
                        currentStatus.uploadedThrough = outbox.confirmedEntries.filter { $0.kind == .basal }.map(InsulinOutbox.hourEnd).max()
                    }
                    currentStatus.lastError = result.confirmed.count == due.count ? insulinRefusalMessage : LocalizedString("Glooko hasn't confirmed every insulin entry yet. Loop will send them again.", comment: "Glooko status: some insulin entries weren't confirmed")
                    return result.confirmed.count == due.count || !result.heldDeleted.isEmpty
                }
                changed()
                if !progressed { return }
            }
        } catch is CancellationError { GlookoLog.info("insulin", "Send stopped: cancelled") }
        // A normal hold, shown by the status screen. Not an error.
        catch ServiceError.waiting(let reason) { GlookoLog.info("insulin", "Not sending yet: \(reason)") }
        catch {
            queue.sync { if lifecycle == generation && !deleted { currentStatus.lastError = GlookoClient.errorDescription(error); recordDiagnostic("insulin error", GlookoClient.errorDescription(error)) } }
        }
    }

    /// Called on the state queue.
    private var insulinRefusalMessage: String? {
        let count = insulin?.due.filter { insulinHeld[$0.guid] != nil }.count ?? 0
        if count == 0 { return nil }
        return count == 1 ? LocalizedString("Glooko refused 1 insulin entry. It's kept and tried again every hour, and the rest keep sending.", comment: "Glooko status: one insulin entry was refused")
            : String(format: LocalizedString("Glooko refused %ld insulin entries. They're kept and tried again every hour, and the rest keep sending.", comment: "Glooko status: several insulin entries were refused. The parameter is the number."), count)
    }

    /// Called on the state queue. Simulator and unknown pump sources are dropped. A logged dose doesn't depend on a pump.
    private func reconcileInsulin() throws {
        guard let accountID else { throw ServiceError.signInRequired }
        if insulin == nil { restoreInsulin(accountID) }
        guard var outbox = insulin else { throw ServiceError.blocked(insulinStorageError ?? LocalizedString("Loop's record of insulin sent to Glooko is unavailable", comment: "Glooko error: saved insulin uploads aren't loaded")) }
        guard doseQueryDrained, settingsQueryDrained else { throw ServiceError.waiting(Self.waitingForLoopHistory) }
        guard !contexts.isEmpty else { throw ServiceError.waiting(Self.waitingForPumpSettings) }
        let captured = pumpContexts
        let before = outbox.doses.count
        outbox.retainDoses { dose in
            let source = captured.last(where: { $0.date <= dose.start }) ?? captured.first
            return dose.manual == true || source?.isRealPump == true
        }
        if outbox.doses.count < before {
            recordDiagnostic("source", "Excluded \(before - outbox.doses.count) doses from a simulator or unknown pump")
        }
        outbox.refresh(now: Date(), insulinName: reportedInsulinName(for:), utcOffset: { reportingOffset(for: $0, insulin: true) }, accountKey: GlookoAccount(id: accountID, email: "").storageKey)
        outbox.prune(now: Date(), utcOffset: { reportingOffset(for: $0, insulin: true) })
        if outbox != insulin { try saveInsulin(outbox) }
        // Between pumps, before one is set up, or on a simulator, there is no pump insulin to send. It is held quietly
        // (see statusNow); doses logged in Loop still go.
    }

    public static var waitingForLoopHistory: String { LocalizedString("Waiting for Loop to load its insulin history. This usually takes a few minutes after Loop starts.", comment: "Glooko status: insulin waits for Loop's history") }
    public static var waitingForPumpSettings: String { LocalizedString("Waiting for a pump to be set up in Loop.", comment: "Glooko status: insulin waits for pump settings") }
    public static var waitingForPump: String { LocalizedString("Loop isn't using a real pump, so there's no pump insulin to send. Doses you log in Loop are still sent.", comment: "Glooko status: no real pump, so pump insulin is held") }

    /// Called on the state queue.
    private var pumpContexts: [ReportingContext] { contexts.filter(\.describesPump) }

    /// An original dose wins. A settings fallback must cover its own delivery time without a drug change.
    private func reportedInsulinName(for dose: SourceDose) -> String? {
        if let name = dose.insulinName { return name }
        let contexts = pumpContexts
        guard dose.manual != true, let context = contexts.last(where: { $0.date <= dose.start }), let name = context.insulinName,
              !contexts.contains(where: { $0.date > dose.start && $0.date < dose.end && $0.insulinName != name }) else { return nil }
        return name
    }

    private func reportingOffset(for date: Date, insulin: Bool) -> Int {
        let context = contexts.last { $0.date <= date }
        let zone = insulin ? context?.timeZone : context?.controllerTimeZone
        return (zone ?? .current).secondsFromGMT(for: date)
    }

    private func migrateInsulinClocks(_ transport: GlookoClient, generation: UUID) async throws {
        let captured = queue.sync { () -> ([String: Date], [String: Int]) in
            let entries = insulin?.legacyClockEntries ?? []
            return (Dictionary(uniqueKeysWithValues: entries.map { ($0.guid, $0.start) }),
                    Dictionary(uniqueKeysWithValues: entries.map { ($0.guid, reportingOffset(for: $0.start, insulin: true)) }))
        }
        let offsets = try await transport.legacyClockOffsets(resource: "insulins", dates: captured.0, fallback: captured.1)
        try check(generation)
        try queue.sync {
            guard lifecycle == generation, !deleted, var outbox = insulin else { throw CancellationError() }
            guard !offsets.isEmpty else { return }
            outbox.pinClockOffsets(offsets)
            try saveInsulin(outbox)
            recordDiagnostic("insulin", "Preserved original reporting clocks for \(offsets.count) older entries")
        }
    }

    private func migrateCarbClocks(_ transport: GlookoClient, generation: UUID) async throws {
        let captured = queue.sync { () -> ([String: Date], [String: Int]) in
            let entries = carbs?.legacyClockCarbs ?? []
            return (Dictionary(uniqueKeysWithValues: entries.map { ($0.guids.food, $0.start) }),
                    Dictionary(uniqueKeysWithValues: entries.map { ($0.guids.food, reportingOffset(for: $0.start, insulin: false)) }))
        }
        let offsets = try await transport.legacyClockOffsets(resource: "foods", dates: captured.0, fallback: captured.1)
        try check(generation)
        try queue.sync {
            guard lifecycle == generation, !deleted, var outbox = carbs else { throw CancellationError() }
            guard !offsets.isEmpty else { return }
            outbox.pinClockOffsets(offsets)
            try saveCarbs(outbox); carbs = outbox
            recordDiagnostic("carbs", "Preserved original reporting clocks for \(offsets.count) older entries")
        }
    }

    /// A failed restoration remains visible. A first run cuts over from the retired pump-file history.
    private func restoreInsulin(_ accountID: String) {
        do {
            if let saved = try insulinRepository.load(accountID: accountID) { insulin = saved }
            else {
                // Never cut over from damaged or missing history: that would silently abandon its unsent doses.
                if let storageError { throw ServiceError.blocked(storageError) }
                guard let history else { throw HistoryRepository.Failure.missingHistory }
                let outbox = InsulinOutbox.cutOver(from: history, now: Date())
                try insulinRepository.save(outbox, accountID: accountID)
                insulin = outbox
                // Status from the retired pump-file route does not describe these entries.
                currentStatus.verificationDetail = nil; currentStatus.uploadedThrough = nil; currentStatus.lastConfirmedAt = nil
                currentStatus.lastUploadAt = nil; currentStatus.reportWarnings = []; currentStatus.lastReportCheckedAt = nil
                currentStatus.pumpSourceLabel = nil; currentStatus.pumpSourceLabelVerifiedAt = nil; currentStatus.pumpSourceLabelError = nil
                recordDiagnostic("insulin", "Insulin entries start at \(GlookoClient.isoTimestamp(outbox.reportingStart)); earlier delivery stays with the previous upload route")
            }
            insulinStorageError = nil
        } catch {
            insulin = nil
            insulinStorageError = String(format: LocalizedString("Couldn't restore insulin uploads: %@", comment: "Glooko error: saved insulin uploads couldn't be read. The parameter is the error."), GlookoClient.errorDescription(error))
            currentStatus.lastError = insulinStorageError
        }
    }

    /// Called on the state queue.
    private func saveInsulin(_ outbox: InsulinOutbox) throws {
        guard let accountID else { throw ServiceError.signInRequired }
        try insulinRepository.save(outbox, accountID: accountID)
        insulin = outbox
    }

    // MARK: Carbs

    /// Carbs use Glooko's meal/food upserts, independent of the pump file: they are sent as soon as Loop reports them.
    private func sendCarbs(force: Bool = false) async {
        let task = queue.sync { () -> Task<Void, Never>? in
            guard onboarded, !deleted, accountID != nil else { return nil }
            if force {
                carbRetryTask?.cancel(); carbRetryTask = nil; carbRetryID = nil
            }
            if let task = carbTask { carbWakeRequested = true; return task }
            guard force || carbRetryTask == nil else { return nil }
            if carbs == nil, let accountID { restoreCarbs(accountID) }
            guard carbStorageError == nil, carbs?.due.isEmpty == false else { return nil }
            let generation = lifecycle, id = UUID()
            carbTaskID = id; carbWakeRequested = false
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.performCarbUploads(generation: generation, id: id)
            }
            carbTask = task
            return task
        }
        await task?.value
    }

    private func performCarbUploads(generation: UUID, id: UUID) async {
        defer {
            queue.sync {
                guard lifecycle == generation, carbTaskID == id else { return }
                carbTask = nil; carbTaskID = nil
                if !deleted, onboarded, carbs?.due.isEmpty == false {
                    scheduleCarbRetry(generation: generation, delay: carbWakeRequested ? 0 : carbRetryDelay)
                    carbRetryDelay = min(carbRetryDelay * 2, uploadInterval)
                } else { carbRetryDelay = 30 }
                carbWakeRequested = false
            }
            changed()
        }
        do {
            GlookoLog.info("carbs", "\(queue.sync { carbs?.due.count ?? 0 }) carb entries due")
            var transport = try await authenticatedClient(generation)
            do { try await migrateCarbClocks(transport, generation: generation) }
            catch GlookoError.authenticationRequired {
                transport = try await authenticatedClient(generation, replacing: transport)
                try await migrateCarbClocks(transport, generation: generation)
            }
            while true {
                try check(generation)
                let batch = try queue.sync { () throws -> ([SourceCarb], Set<String>, TimeZone)? in
                    guard lifecycle == generation, carbTaskID == id, !deleted else { throw CancellationError() }
                    guard var outbox = carbs else { throw ServiceError.blocked(carbStorageError ?? LocalizedString("Loop's record of carbs sent to Glooko is unavailable", comment: "Glooko error: saved carb uploads aren't loaded")) }
                    let due = Array(outbox.due.prefix(100))
                    guard !due.isEmpty else { return nil }
                    outbox.markSubmitted(due)
                    try saveCarbs(outbox)
                    carbs = outbox; carbWakeRequested = false
                    return (due, outbox.retiringMeals, contexts.last?.timeZone ?? .current)
                }
                guard let (due, retiring, timeZone) = batch else { return }
                let result: (confirmed: [SourceCarb], detail: String)
                do { result = try await transport.submitCarbs(due, retiringMeals: retiring, timeZone: timeZone) }
                catch GlookoError.authenticationRequired {
                    transport = try await authenticatedClient(generation, replacing: transport)
                    try check(generation)
                    result = try await transport.submitCarbs(due, retiringMeals: retiring, timeZone: timeZone)
                }
                try check(generation)
                let shouldContinue = try queue.sync { () throws -> Bool in
                    guard lifecycle == generation, carbTaskID == id, !deleted else { throw CancellationError() }
                    guard var outbox = carbs else { throw ServiceError.blocked(LocalizedString("Loop's record of carbs sent to Glooko is unavailable", comment: "Glooko error: saved carb uploads aren't loaded")) }
                    for carb in result.confirmed { outbox.confirm(carb) }
                    try saveCarbs(outbox)
                    carbs = outbox; currentStatus.carbError = nil; currentStatus.carbDetail = result.detail
                    if !result.confirmed.isEmpty { currentStatus.lastCarbConfirmedAt = Date() }
                    let sent = Dictionary(uniqueKeysWithValues: due.map { ($0.storageID, $0) })
                    // Drain edits/new entries immediately. Unchanged unconfirmed rows wait for backoff.
                    return outbox.due.contains { sent[$0.storageID] != $0 }
                }
                changed()
                queue.sync { recordDiagnostic("carbs", currentStatus.carbDetail ?? "Carb readback completed") }
                if !shouldContinue { return }
            }
        } catch is CancellationError { }
        catch {
            queue.sync {
                if lifecycle == generation, !deleted { currentStatus.carbError = "Carbs not sent yet: \(GlookoClient.errorDescription(error))"; recordDiagnostic("carb error", GlookoClient.errorDescription(error)) }
            }
        }
    }

    /// Called on the state queue. The delayed task holds no service while sleeping and is cancelled on deletion.
    private func scheduleCarbRetry(generation: UUID, delay: TimeInterval) {
        carbRetryTask?.cancel()
        let id = UUID(); carbRetryID = id
        carbRetryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            guard let self else { return }
            let ready = self.queue.sync { () -> Bool in
                guard self.lifecycle == generation, self.carbRetryID == id, !self.deleted else { return false }
                self.carbRetryTask = nil; self.carbRetryID = nil
                return true
            }
            if ready { await self.sendCarbs() }
        }
    }

    /// A failed restoration remains visible and never supplies an empty replacement to a source callback.
    private func restoreCarbs(_ accountID: String) {
        do {
            carbs = try carbRepository.load(accountID: accountID, historyStart: history?.historyStart, required: carbStorageCreated)
            carbStorageError = nil; currentStatus.carbError = nil
        } catch {
            carbs = nil
            carbStorageError = String(format: LocalizedString("Couldn't restore carb uploads: %@", comment: "Glooko error: saved carb uploads couldn't be read. The parameter is the error."), GlookoClient.errorDescription(error))
            currentStatus.carbError = carbStorageError
        }
    }

    /// Called on the state queue.
    private func saveCarbs(_ outbox: CarbOutbox) throws {
        guard let accountID else { throw ServiceError.signInRequired }
        try carbRepository.save(outbox, accountID: accountID)
        carbStorageCreated = true
    }

    /// Remove only the retired uploader's own cache; Loop's glucose store is never touched.
    private func removeRetiredGlucoseData(_ accountID: String) {
        do { try repository.removeRetiredGlucoseData(accountID: accountID); retiredDataCleanupError = nil }
        catch { retiredDataCleanupError = String(format: LocalizedString("Couldn't remove an old upload cache: %@", comment: "Glooko error: an old cache couldn't be deleted. The parameter is the error."), GlookoClient.errorDescription(error)) }
    }

    private func restoreGlucose(_ accountID: String) {
        do {
            glucose = try glucoseRepository.load(accountID: accountID, historyStart: insulin?.reportingStart ?? history?.historyStart,
                                                  required: glucoseStorageCreated)
            glucoseStorageError = nil; currentStatus.glucoseError = glucose.flatMap(glucoseRejectionMessage)
        } catch {
            glucose = nil; glucoseStorageError = String(format: LocalizedString("Couldn't restore glucose uploads: %@", comment: "Glooko error: saved glucose uploads couldn't be read. The parameter is the error."), GlookoClient.errorDescription(error))
            currentStatus.glucoseError = glucoseStorageError
        }
    }

    private func glucoseRejectionMessage(_ outbox: GlucoseOutbox) -> String? {
        let count = outbox.rejected.count
        if count == 0 { return nil }
        return count == 1 ? LocalizedString("Glooko refused 1 reading. It's kept and tried again every hour, and newer readings keep sending.", comment: "Glooko status: one glucose reading was refused")
            : String(format: LocalizedString("Glooko refused %ld readings. They're kept and tried again every hour, and newer readings keep sending.", comment: "Glooko status: several glucose readings were refused. The parameter is the number."), count)
    }

    private func saveGlucose(_ outbox: GlucoseOutbox) throws {
        guard let accountID else { throw ServiceError.signInRequired }
        try glucoseRepository.save(outbox, accountID: accountID)
        glucoseStorageCreated = true
    }

    private func sendGlucose(force: Bool = false) async {
        let task = queue.sync { () -> Task<Void, Never>? in
            guard onboarded, !deleted, accountID != nil, glucoseEnabled, glucoseQueryDrained else { return nil }
            if force { glucoseRetryTask?.cancel(); glucoseRetryTask = nil; glucoseRetryID = nil; glucose?.retryRejectedNow() }
            if let task = glucoseTask { glucoseWakeRequested = true; return task }
            // Rejected readings waiting out their hour mustn't delay a newer reading.
            if glucoseRetryWaitsForRejected, glucoseRetryTask != nil, glucose?.sendable(at: Date()).isEmpty == false {
                glucoseRetryTask?.cancel(); glucoseRetryTask = nil; glucoseRetryID = nil
            }
            guard force || glucoseRetryTask == nil, glucoseStorageError == nil, glucose?.due.isEmpty == false else { return nil }
            let generation = lifecycle, id = UUID()
            glucoseTaskID = id; glucoseWakeRequested = false
            let task = Task<Void, Never> { [weak self] in await self?.performGlucoseUploads(generation: generation, id: id) }
            glucoseTask = task
            return task
        }
        await task?.value
    }

    private func performGlucoseUploads(generation: UUID, id: UUID) async {
        defer {
            queue.sync {
                guard lifecycle == generation, glucoseTaskID == id else { return }
                glucoseTask = nil; glucoseTaskID = nil
                if !deleted, onboarded, glucoseEnabled, glucose?.due.isEmpty == false {
                    let now = Date()
                    let wait = glucose?.sendable(at: now).isEmpty == true ? glucose?.nextRetry.map { max(0, $0.timeIntervalSince(now)) } : nil
                    let delay = glucoseWakeRequested ? 0 : wait ?? glucoseRetryDelay
                    glucoseRetryWaitsForRejected = wait != nil
                    let retry = UUID(); glucoseRetryID = retry
                    glucoseRetryTask = Task { [weak self] in
                        do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                        guard let self else { return }
                        let ready = self.queue.sync { () -> Bool in
                            guard self.lifecycle == generation, self.glucoseRetryID == retry, !self.deleted else { return false }
                            self.glucoseRetryTask = nil; self.glucoseRetryID = nil
                            return true
                        }
                        if ready { await self.sendGlucose() }
                    }
                    glucoseRetryDelay = wait == nil ? min(glucoseRetryDelay * 2, uploadInterval) : 30
                } else { glucoseRetryDelay = 30 }
                glucoseWakeRequested = false
            }
            changed()
        }
        do {
            GlookoLog.info("glucose", "\(queue.sync { glucose?.due.count ?? 0 }) readings due")
            var transport = try await authenticatedClient(generation)
            while true {
                try check(generation)
                let batch = try queue.sync { () throws -> [SourceGlucose] in
                    guard lifecycle == generation, glucoseTaskID == id, glucoseEnabled, glucoseQueryDrained else { throw CancellationError() }
                    guard var outbox = glucose else { throw ServiceError.blocked(glucoseStorageError ?? LocalizedString("Loop's record of glucose sent to Glooko is unavailable", comment: "Glooko error: saved glucose uploads aren't loaded")) }
                    let due = Array(outbox.sendable(at: Date()).prefix(500))
                    if !due.isEmpty {
                        outbox.markSubmitted(due)
                        try saveGlucose(outbox); glucose = outbox
                    }
                    return due
                }
                guard !batch.isEmpty else { return }
                let submission: GlucoseSubmission
                queue.sync { recordDiagnostic("glucose", "Checking \(batch.count) readings, \(batch.first!.minute) through \(batch.last!.minute)") }
                do { submission = try await transport.submitGlucose(batch) }
                catch GlookoError.authenticationRequired {
                    transport = try await authenticatedClient(generation, replacing: transport)
                    try check(generation)
                    submission = try await transport.submitGlucose(batch)
                }
                try check(generation)
                let confirmed = submission.confirmed
                try queue.sync {
                    guard lifecycle == generation, glucoseTaskID == id, !deleted, glucoseEnabled, var outbox = glucose else { throw CancellationError() }
                    for reading in confirmed { outbox.confirm(reading) }
                    let skipped = submission.differentInGlooko.compactMap { outbox.skipDifferentInGlooko($0) }
                    outbox.hold(submission.rejected, until: Date().addingTimeInterval(glucoseRejectionHold))
                    outbox.pruneConfirmed(before: Date().addingTimeInterval(-14 * 86400))
                    try saveGlucose(outbox); glucose = outbox
                    currentStatus.glucoseError = glucoseRejectionMessage(outbox)
                    if let status = submission.rejectedStatus {
                        recordDiagnostic("glucose error", "Glooko rejected a file of \(submission.rejected.count) readings (HTTP \(status)); trying again in an hour")
                    }
                    currentStatus.glucoseDetail = String(format: LocalizedString("%1$ld of %2$ld readings verified in Glooko records and graphs", comment: "Glooko status: result of a glucose batch. The parameters are counts."), confirmed.count, batch.count)
                        + (skipped.isEmpty ? "" : "; \(skipped.count) skipped")
                    recordDiagnostic("glucose", "\(confirmed.count) of \(batch.count) readings verified in stored records and graphs")
                    recordSkippedGlucose(skipped)
                    if !confirmed.isEmpty {
                        currentStatus.lastGlucoseConfirmedAt = Date()
                        let latest = confirmed.map(\.date).max()!
                        let minute = Date(timeIntervalSince1970: floor(latest.timeIntervalSince1970 / 60) * 60)
                        currentStatus.glucoseThrough = max(currentStatus.glucoseThrough ?? minute, minute)
                    }
                }
                changed()
                if confirmed.count + submission.differentInGlooko.count + submission.rejected.count < batch.count { return }
            }
        } catch is CancellationError { }
        catch { queue.sync { if lifecycle == generation, !deleted { currentStatus.glucoseError = "Glucose not confirmed: \(GlookoClient.errorDescription(error))"; recordDiagnostic("glucose error", GlookoClient.errorDescription(error)) } } }
    }

    /// Called on the state queue. A few individual minutes, then a count, keeps Recent activity readable.
    private func recordSkippedGlucose(_ skipped: [SkippedGlucose]) {
        for skip in skipped.prefix(5) { recordDiagnostic("glucose skipped", skip.message) }
        if skipped.count > 5 { recordDiagnostic("glucose skipped", "\(skipped.count - 5) more readings skipped") }
    }

    static let testAlertID = "diagnostic-test"

    /// Debug builds only: the settings screen offers this behind Loop's debug features.
    public func sendTestAlert() {
        let content = Alert.Content(title: "Glooko test alert", body: "This checks Loop's Glooko alert delivery. Nothing is wrong.", acknowledgeActionButtonLabel: "OK")
        Task { @MainActor [weak self] in
            guard let self, !self.queue.sync(execute: { self.deleted }) else { return }
            await self.serviceDelegate?.issueAlert(Alert(identifier: .init(managerIdentifier: Self.pluginIdentifier, alertIdentifier: Self.testAlertID),
                foregroundContent: content, backgroundContent: content, trigger: .immediate, interruptionLevel: .active))
        }
    }

    private func publishHealthAlerts() {
        let evaluation = queue.sync { () -> GlookoSyncHealth.Delivery in
            guard !deleted, onboarded else { return .init(issue: [], retract: []) }
            var pending = Set<GlookoSyncHealth.Stream>(), rejected = Set<GlookoSyncHealth.Stream>()
            if insulinEnabled, insulin?.due.isEmpty == false { pending.insert(.insulin) }
            if insulinEnabled, insulin?.due.contains(where: { insulinHeld[$0.guid] != nil }) == true { rejected.insert(.insulin) }
            if carbs?.due.isEmpty == false { pending.insert(.carbs) }
            if glucoseEnabled, glucose?.due.isEmpty == false { pending.insert(.glucose) }
            if glucoseEnabled, glucose?.rejected.isEmpty == false { rejected.insert(.glucose) }
            // Storage that won't load stops sending before anything can wait, so it counts towards the outage alert.
            let blocked = (insulinEnabled && insulinStorageError != nil) || carbStorageError != nil || (glucoseEnabled && glucoseStorageError != nil)
            let lastConfirmed = [currentStatus.lastConfirmedAt, currentStatus.lastCarbConfirmedAt, currentStatus.lastGlucoseConfirmedAt].compactMap { $0 }.max()
            let delivery = syncHealth.notifications(pending: pending, rejected: rejected, blocked: blocked, lastConfirmed: lastConfirmed,
                                                    canDeliver: serviceDelegate != nil)
            scheduleHealthCheck()
            return delivery
        }
        if !evaluation.issue.isEmpty || !evaluation.retract.isEmpty {
            GlookoLog.info("alerts", "Issuing \(evaluation.issue.map(\.rawValue).sorted().joined(separator: ",")); retracting \(evaluation.retract.sorted().joined(separator: ","))")
        }
        guard let issuer = serviceDelegate else { return }
        // One task keeps this evaluation's retractions ahead of its issues.
        Task { @MainActor in
            for id in evaluation.retract {
                await issuer.retractAlert(identifier: .init(managerIdentifier: Self.pluginIdentifier, alertIdentifier: id))
            }
            for notice in evaluation.issue { await issuer.issueAlert(Self.alert(for: notice)) }
        }
    }

    /// Only signing in matches the urgency of Loop's own alerts, as TidepoolService's does. The others can wait out a Focus mode.
    public static func alert(for notice: GlookoSyncHealth.Notice) -> Alert {
        let title: String, body: String, level: Alert.InterruptionLevel
        switch notice {
        case .authenticationNeeded:
            title = LocalizedString("Sign in to Glooko", comment: "Title of the alert raised when Glooko needs the user to sign in again.")
            body = LocalizedString("Loop can't send data to Glooko until you sign in again. Open Loop's Settings, tap Glooko and sign in. Your data is kept and sends once you're signed in.",
                                   comment: "Body of the alert raised when Glooko needs the user to sign in again.")
            level = .timeSensitive
        case .recordsRejected:
            title = LocalizedString("Glooko is refusing some data", comment: "Title of the alert raised when Glooko keeps refusing some records Loop sent.")
            body = LocalizedString("Glooko won't accept some of the data Loop sent. Loop keeps it and tries again every hour, and newer data still sends. To see which entries, open Loop's Settings, tap Glooko, then Diagnostics.",
                                   comment: "Body of the alert raised when Glooko keeps refusing some records Loop sent.")
            level = .active
        case .uploadsStalled:
            title = LocalizedString("Nothing sent to Glooko for a day", comment: "Title of the alert raised when nothing has reached Glooko for 24 hours.")
            body = LocalizedString("Loop hasn't been able to send anything to Glooko for 24 hours. Your data is kept on this iPhone and sends once Loop can reach Glooko. To see why, open Loop's Settings and tap Glooko.",
                                   comment: "Body of the alert raised when nothing has reached Glooko for 24 hours.")
            level = .active
        }
        let content = Alert.Content(title: title, body: body,
                                    acknowledgeActionButtonLabel: LocalizedString("OK", comment: "Button that dismisses a Glooko alert."))
        return Alert(identifier: .init(managerIdentifier: pluginIdentifier, alertIdentifier: notice.rawValue),
                     foregroundContent: content, backgroundContent: content, trigger: .immediate, interruptionLevel: level)
    }

    /// One owned wake-up at a time. BLE/foreground source activity also evaluates health; iOS may suspend
    /// this task while the host is not executing, so it does not replace Loop's own not-running alerts.
    private func scheduleHealthCheck() {
        guard healthTask == nil, !deleted, onboarded, serviceDelegate != nil else { return }
        let id = UUID(), generation = lifecycle; healthTaskID = id
        healthTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            guard let self else { return }
            let ready = self.queue.sync { () -> Bool in
                guard self.lifecycle == generation, self.healthTaskID == id, !self.deleted else { return false }
                self.healthTask = nil; self.healthTaskID = nil; return true
            }
            guard ready else { return }
            self.changed()
        }
    }

    public struct DiagnosticSnapshot {
        public var state: GlookoDiagnostics
        public var storageError: String?
        public var checking: Bool
        public var doseQueryDrained: Bool
        public var settingsQueryDrained: Bool
        public var pendingCarbs: Int
        public var pendingDoses: Int
        public var pendingGlucose: Int
        /// Readings left out in the retention window because Glooko can't represent them.
        public var skippedGlucose: Int
        public var glucoseQueryDrained: Bool
        public var latestSourceDose: Date?
        public var nextPumpAttempt: Date?
    }

    public var diagnostics: DiagnosticSnapshot {
        queue.sync {
            return .init(state: diagnosticState, storageError: diagnosticStorageError ?? retiredDataCleanupError, checking: inspectionTask != nil,
                doseQueryDrained: doseQueryDrained, settingsQueryDrained: settingsQueryDrained,
                pendingCarbs: carbs?.due.count ?? 0,
                pendingDoses: insulin?.due.count ?? 0, pendingGlucose: glucose?.due.count ?? 0,
                skippedGlucose: glucose?.skipped.count ?? 0, glucoseQueryDrained: glucoseQueryDrained, latestSourceDose: insulin?.doses.values.map(\.start).max(),
                nextPumpAttempt: currentStatus.lastAttemptAt?.addingTimeInterval(uploadInterval))
        }
    }

    /// Called on the state queue. Logging failures never block clinical storage or uploads.
    private func restoreDiagnostics(_ accountID: String) {
        do { diagnosticState = try diagnosticRepository.load(accountID: accountID); diagnosticStorageError = nil; diagnosticPersistenceAvailable = true }
        catch {
            diagnosticStorageError = String(format: LocalizedString("Couldn't read saved diagnostics: %@", comment: "Glooko error: saved diagnostics couldn't be read. The parameter is the error."), GlookoClient.errorDescription(error))
            diagnosticPersistenceAvailable = false // Preserve the unreadable file for investigation.
        }
    }

    private func recordDiagnostic(_ category: String, _ message: String) {
        // Requests are already logged in full by the client.
        if category != "HTTP" {
            if category.contains("error") { GlookoLog.error(category, GlookoClient.redact(message)) } else { GlookoLog.info(category, GlookoClient.redact(message)) }
        }
        guard !deleted else { return }
        diagnosticState.record(.init(category: category, message: message))
        guard let accountID, diagnosticPersistenceAvailable else { return }
        do { try diagnosticRepository.save(diagnosticState, accountID: accountID); diagnosticStorageError = nil }
        catch { diagnosticStorageError = String(format: LocalizedString("Couldn't save diagnostics: %@", comment: "Glooko error: diagnostics couldn't be saved. The parameter is the error."), GlookoClient.errorDescription(error)) }
    }

    private func observeRequests(_ transport: GlookoClient, generation: UUID) {
        transport.requestObserver = { [weak self] trace in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.lifecycle == generation, !self.deleted else { return }
                self.recordDiagnostic("HTTP", trace.message)
                if let status = trace.status, (200..<300).contains(status), let upload = trace.upload,
                   let stream = GlookoSyncHealth.Stream(rawValue: upload.rawValue) { self.syncHealth.submitted(stream) }
                self.changed()
            }
        }
    }

    /// A fresh read-only comparison; it neither uploads files nor advances clinical acknowledgements.
    public func checkGlookoNow() async {
        let task = queue.sync { () -> Task<Void, Never>? in
            guard onboarded, !deleted else { return nil }
            if let inspectionTask { return inspectionTask }
            let generation = lifecycle, id = UUID(); inspectionID = id
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                defer {
                    self.queue.sync { if self.inspectionID == id { self.inspectionTask = nil; self.inspectionID = nil } }
                    self.changed()
                }
                do {
                    var transport = try await self.authenticatedClient(generation)
                    do { try await self.migrateInsulinClocks(transport, generation: generation) }
                    catch GlookoError.authenticationRequired {
                        transport = try await self.authenticatedClient(generation, replacing: transport)
                        try await self.migrateInsulinClocks(transport, generation: generation)
                    }
                    let captured = try self.queue.sync { () throws -> ([InsulinOutbox.Entry], TimeZone, [SourceGlucose]) in
                        guard self.lifecycle == generation, !self.deleted, let outbox = self.insulin else {
                            throw ServiceError.blocked(self.insulinStorageError ?? LocalizedString("Loop's record of insulin sent to Glooko is unavailable", comment: "Glooko error: saved insulin uploads aren't loaded"))
                        }
                        self.recordDiagnostic("live check", "Starting read-only insulin entry verification")
                        return (outbox.confirmedEntries, self.contexts.last?.timeZone ?? .current, self.glucose?.entries.values.filter { $0.confirmed }.map(\.reading) ?? [])
                    }
                    let found = try await transport.verifyInsulin(captured.0, timeZone: captured.1)
                    try self.check(generation)
                    let glucoseCheck = try await transport.verifyGlucose(captured.2)
                    try self.check(generation)
                    let report = GlookoSyncInspection(checkedAt: Date(), sourceSnapshotAt: Date(),
                        day: String(WallClock(timeZone: captured.1).string(Date()).prefix(10)),
                        insulinVerified: found.missing == 0 && found.different == 0, insulinMatched: found.matched,
                        insulinMissing: found.missing, insulinMismatched: found.different, insulinDuplicates: 0,
                        insulinDeferred: 0, reportWarnings: [], glucose: glucoseCheck)
                    self.queue.sync {
                        guard self.lifecycle == generation, !self.deleted else { return }
                        self.diagnosticState.lastInspection = report; self.diagnosticState.inspectionError = nil
                        self.recordDiagnostic("live check", "Insulin: \(report.insulinMatched) matched, \(report.insulinMissing) missing, \(report.insulinMismatched) different")
                    }
                } catch is CancellationError { }
                catch {
                    self.queue.sync {
                        guard self.lifecycle == generation, !self.deleted else { return }
                        self.diagnosticState.inspectionError = GlookoClient.errorDescription(error)
                        self.recordDiagnostic("live check error", GlookoClient.errorDescription(error))
                    }
                }
            }
            inspectionTask = task; return task
        }
        await task?.value
    }

    private static let sessionExpiredStatuses: Set<Int> = [301, 302, 303, 307, 308, 401, 403, 421]
    private static let legacyPasswordService = "GlookoServicePassword"
    private static let legacySessionService = "GlookoServiceSession"
    private static func passwordService(_ id: String) -> String { "GlookoService.\(GlookoAccount(id: id, email: "").storageKey).Password" }
    private static func sessionService(_ id: String) -> String { "GlookoService.\(GlookoAccount(id: id, email: "").storageKey).Session" }

    public enum ServiceError: Error, CustomStringConvertible {
        /// `waiting` is a normal hold, such as no pump yet. It shows in the status screen, not as an error.
        case signInRequired, blocked(String), waiting(String)
        public var description: String {
            switch self { case .signInRequired: return LocalizedString("Sign in to Glooko again.", comment: "Glooko error: the user must sign in again"); case let .blocked(reason), let .waiting(reason): return reason }
        }
    }
}

extension GlookoService: RemoteDataService {
    public var pluginIdentifier: String { Self.pluginIdentifier }

    // Loop follows each changed query with an empty callback. Commit only after that drain boundary.
    public var doseDataLimit: Int? { nil }
    public var glucoseDataLimit: Int? { queue.sync { glucoseEnabled ? 500 : 0 } }

    public func uploadDoseData(created: [DoseEntry], deleted: [DoseEntry]) async throws {
        do {
            try queue.sync {
                guard !self.deleted, let accountID else { throw ServiceError.blocked(LocalizedString("Sign in to Glooko before Loop can keep insulin for it.", comment: "Glooko error: insulin arrived while signed out")) }
                if insulin == nil { restoreInsulin(accountID) }
                guard var outbox = insulin else { throw ServiceError.blocked(insulinStorageError ?? LocalizedString("Loop's record of insulin sent to Glooko is unavailable", comment: "Glooko error: saved insulin uploads aren't loaded")) }
                outbox.stage(created: created.compactMap(\.sourceDose), deleted: deleted.compactMap(\.sourceDose))
                try saveInsulin(outbox)
                doseQueryDrained = created.isEmpty && deleted.isEmpty
                diagnosticState.lastDoseCallback = Date()
                recordDiagnostic("source", "Dose callback: \(created.count) created, \(deleted.count) deleted; drained \(doseQueryDrained)")
            }
            changed()
            if created.isEmpty && deleted.isEmpty { Task { await uploadIfNeeded() } }
        } catch {
            queue.sync { currentStatus.lastError = "Could not store source history: \(GlookoClient.errorDescription(error))"; recordDiagnostic("source error", GlookoClient.errorDescription(error)) }
            changed(); throw error
        }
    }

    public func uploadSettingsData(_ stored: [StoredSettings]) async throws {
        do {
            try queue.sync {
                guard !deleted else { throw CancellationError() }
                var updated = contexts
                for settings in stored.sorted(by: { $0.date < $1.date }) {
                    let context = ReportingContext(settings)
                    // Loop sends its history again when the service is added again. A snapshot already kept is read
                    // afresh, so a pump an earlier version didn't recognise is recognised.
                    if let index = updated.lastIndex(where: { $0.date == context.date }) { updated[index] = context }
                    else if updated.last.map({ context.date >= $0.date && !context.hasSameConfiguration(as: $0) }) ?? true { updated.append(context) }
                }
                guard var owned = history else {
                    contexts = updated // Retain live context so recovery can archive the failed file explicitly.
                    throw HistoryRepository.Failure.missingHistory
                }
                owned.reportingContextData = try JSONEncoder().encode(updated)
                try repository.save(owned)
                history = owned; contexts = updated; settingsQueryDrained = stored.isEmpty
                diagnosticState.lastSettingsCallback = Date()
                recordDiagnostic("source", "Settings callback: \(stored.count) snapshots; drained \(settingsQueryDrained)")
            }
            changed()
            if stored.isEmpty { Task { await uploadIfNeeded() } }
        } catch {
            queue.sync { currentStatus.lastError = "Could not store source settings: \(GlookoClient.errorDescription(error))"; recordDiagnostic("source error", GlookoClient.errorDescription(error)) }
            changed(); throw error
        }
    }

    public func uploadAlertData(_ stored: [SyncAlertObject]) async throws {}
    public func uploadCarbData(created: [SyncCarbObject], updated: [SyncCarbObject], deleted: [SyncCarbObject]) async throws {
        do {
            try queue.sync {
                guard !self.deleted, accountID != nil else { throw ServiceError.blocked(LocalizedString("Sign in to Glooko before Loop can keep carbs for it.", comment: "Glooko error: carbs arrived while signed out")) }
                if carbs == nil, let accountID { restoreCarbs(accountID) }
                guard var outbox = carbs else { throw ServiceError.blocked(carbStorageError ?? LocalizedString("Loop's record of carbs sent to Glooko is unavailable", comment: "Glooko error: saved carb uploads aren't loaded")) }
                // Only carbs entered in Loop, matching insulin. Other apps' entries in Health, Glooko's own
                // included, may already reach Glooko another way and would be counted twice.
                let source = (created + updated + deleted).filter(\.createdByCurrentApp)
                try outbox.stage(source.map { carb in
                    SourceCarb(id: carb.syncIdentifier ?? carb.uuid?.uuidString ?? "carb-\(carb.startDate.timeIntervalSince1970)",
                               start: carb.startDate, grams: carb.grams, version: carb.syncVersion ?? 0, deleted: carb.operation == .delete,
                               provenanceIdentifier: carb.provenanceIdentifier,
                               utcOffset: reportingOffset(for: carb.startDate, insulin: false))
                })
                try saveCarbs(outbox)
                carbs = outbox
                GlookoLog.info("source", "Carb callback: \(created.count) created, \(updated.count) updated, \(deleted.count) deleted; \(source.count) entered in Loop")
            }
            changed()
            Task { await sendCarbs() }
        } catch {
            GlookoLog.error("source", "Carb callback failed: \(Self.logDescription(error))")
            queue.sync { currentStatus.carbError = String(format: LocalizedString("Couldn't save carbs for Glooko: %@", comment: "Glooko error: carbs couldn't be saved. The parameter is the error."), GlookoClient.errorDescription(error)) }
            changed(); throw error
        }
    }
    public func uploadTemporaryOverrideData(updated: [TemporaryScheduleOverride], deleted: [TemporaryScheduleOverride]) async throws {}
    public func uploadDosingDecisionData(_ stored: [StoredDosingDecision]) async throws {}
    /// Persist before acknowledging Loop. An in-flight page received after disabling is retained, never sent.
    public func uploadGlucoseData(_ stored: [StoredGlucoseSample]) async throws {
        do {
            try queue.sync {
                guard !deleted, let accountID else { throw ServiceError.signInRequired }
                if glucose == nil { restoreGlucose(accountID) }
                guard var outbox = glucose else { throw ServiceError.blocked(glucoseStorageError ?? LocalizedString("Loop's record of glucose sent to Glooko is unavailable", comment: "Glooko error: saved glucose uploads aren't loaded")) }
                let eligible = stored.filter { sample in
                    let device = [sample.device?.name, sample.device?.manufacturer, sample.device?.model].compactMap { $0 }.joined(separator: " ").lowercased()
                    return !sample.wasUserEntered && !sample.isDisplayOnly && sample.condition == nil &&
                        !sample.provenanceIdentifier.lowercased().contains("glooko") &&
                        !device.contains("mock") && !device.contains("simulator")
                }
                let readings = eligible.map { sample in
                    SourceGlucose(id: sample.syncIdentifier ?? sample.uuid?.uuidString ?? "glucose-\(sample.startDate.timeIntervalSince1970)",
                        date: sample.startDate, mgdl: sample.quantity.doubleValue(for: .milligramsPerDeciliter),
                        utcOffset: TimeZone.current.secondsFromGMT(for: sample.startDate),
                        origin: sample.provenanceIdentifier == StoredGlucoseSample.defaultProvenanceIdentifier || sample.provenanceIdentifier == Bundle.main.bundleIdentifier ? .directSensor : .manufacturerApp)
                }
                let staged = outbox.stage(readings)
                try saveGlucose(outbox); glucose = outbox
                glucoseQueryDrained = stored.isEmpty
                diagnosticState.lastGlucoseCallback = Date()
                recordDiagnostic("source", "Glucose callback: \(stored.count) received, \(readings.count) eligible; drained \(glucoseQueryDrained)")
                if staged.invalid > 0 { recordDiagnostic("glucose skipped", "Skipped \(staged.invalid) invalid readings from Loop") }
                recordSkippedGlucose(staged.skipped)
            }
            changed()
            if stored.isEmpty { Task { await sendGlucose() } }
        } catch {
            queue.sync { currentStatus.glucoseError = "Could not store glucose: \(GlookoClient.errorDescription(error))"; recordDiagnostic("glucose error", GlookoClient.errorDescription(error)) }
            changed(); throw error
        }
    }
    public func uploadPumpEventData(_ stored: [PersistedPumpEvent]) async throws {}
    public func uploadCgmEventData(_ stored: [PersistedCgmEvent]) async throws {}
    public func remoteNotificationWasReceived(_ notification: [String: AnyObject]) async throws {}
}

