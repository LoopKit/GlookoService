import XCTest
@testable import GlookoKit

final class SyncHealthTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ hours: Double) -> Date { start.addingTimeInterval(hours * 3600) }

    /// Delays only show in the status screen. A day with nothing reaching Glooko is the one outage alert.
    func testDelaysShowInStatusAndOnlyADayWithoutProgressAlerts() throws {
        var health = GlookoSyncHealth()
        XCTAssertTrue(health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: start).issue.isEmpty)
        XCTAssertNil(health.delay(.insulin, now: at(0.9)))
        XCTAssertTrue(health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: at(1)).issue.isEmpty)
        XCTAssertEqual(health.delay(.insulin, now: at(1)), .notSent(since: start))
        health.submitted(.insulin, at: at(2))
        XCTAssertNil(health.delay(.insulin, now: at(2.5)))
        XCTAssertEqual(health.delay(.insulin, now: at(3)), .notConfirmed(since: at(2)))
        health = try JSONDecoder().decode(GlookoSyncHealth.self, from: JSONEncoder().encode(health))
        XCTAssertTrue(health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: at(23.9)).issue.isEmpty)
        XCTAssertEqual(health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: at(24)).issue, [.uploadsStalled])
        XCTAssertTrue(health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: at(25)).issue.isEmpty, "Issued once")
        XCTAssertEqual(health.notifications(pending: [.insulin], lastConfirmed: at(25), canDeliver: true, now: at(25)).retract, ["uploads-stalled"])
        XCTAssertEqual(health.notifications(pending: [.insulin], lastConfirmed: at(25), canDeliver: true, now: at(49)).issue, [.uploadsStalled],
                       "Measured from the last confirmation once data keeps waiting")
        XCTAssertEqual(health.notifications(pending: [], lastConfirmed: at(25), canDeliver: true, now: at(49.1)).retract, ["uploads-stalled"])
        XCTAssertNil(health.waitingSince)
    }
    /// Steady glucose confirmations mean Glooko is reachable, even while another stream waits.
    func testConfirmationsFromAnyStreamHoldOffTheOutageAlert() {
        var health = GlookoSyncHealth()
        _ = health.notifications(pending: [.carbs, .glucose], lastConfirmed: nil, canDeliver: true, now: start)
        XCTAssertTrue(health.notifications(pending: [.carbs, .glucose], lastConfirmed: at(47.9), canDeliver: true, now: at(48)).issue.isEmpty)
        XCTAssertNotNil(health.delay(.carbs, now: at(48)))
    }
    /// Storage that won't load stops sending before anything is due. It still counts towards the outage alert.
    func testABlockedServiceWithNothingDueStillRaisesTheOutageAlert() {
        var health = GlookoSyncHealth()
        _ = health.notifications(pending: [], blocked: true, lastConfirmed: nil, canDeliver: true, now: start)
        XCTAssertEqual(health.notifications(pending: [], blocked: true, lastConfirmed: nil, canDeliver: true, now: at(24)).issue, [.uploadsStalled])
    }
    /// A refusal that clears on its hourly retry stays quiet. One that survives the retry alerts, and doesn't also count as an outage.
    func testRefusedRecordsAlertOnlyAfterARetryFailsAndRetractOnRecovery() {
        var health = GlookoSyncHealth()
        _ = health.notifications(pending: [.glucose], rejected: [.glucose], lastConfirmed: nil, canDeliver: true, now: start)
        XCTAssertTrue(health.notifications(pending: [.glucose], rejected: [], lastConfirmed: at(1), canDeliver: true, now: at(1)).issue.isEmpty)
        _ = health.notifications(pending: [.glucose], rejected: [.glucose], lastConfirmed: at(1), canDeliver: true, now: at(1))
        XCTAssertTrue(health.notifications(pending: [.glucose], rejected: [.glucose], lastConfirmed: at(1), canDeliver: true, now: at(2.9)).issue.isEmpty)
        XCTAssertEqual(health.notifications(pending: [.glucose], rejected: [.glucose], lastConfirmed: at(1), canDeliver: true, now: at(3)).issue, [.recordsRejected])
        XCTAssertNil(health.delay(.glucose, now: at(3)), "Refused records are reported by the alert and Diagnostics, not as a delay")
        XCTAssertEqual(health.notifications(pending: [.insulin], rejected: [.insulin], lastConfirmed: at(1), canDeliver: true, now: at(40)).issue, [],
                       "Insulin refused from a later moment starts its own clock; the glucose alert is retracted")
        XCTAssertFalse(health.notices(lastConfirmed: at(1), now: at(40)).contains(.uploadsStalled))
        XCTAssertEqual(health.notifications(pending: [], lastConfirmed: at(1), canDeliver: true, now: at(41)).retract, [])
    }
    func testSignInAlertWaitsForAnIssuerAndReplacesTheOthers() {
        var health = GlookoSyncHealth()
        _ = health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: start)
        XCTAssertEqual(health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: at(24)).issue, [.uploadsStalled])
        health.authenticationRequired = "Glooko rejected this account"
        XCTAssertTrue(health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: false, now: at(25)).issue.isEmpty)
        let auth = health.notifications(pending: [.insulin], lastConfirmed: nil, canDeliver: true, now: at(25))
        XCTAssertEqual(auth.issue, [.authenticationNeeded]); XCTAssertEqual(auth.retract, ["uploads-stalled"])
        health.authenticationRequired = nil
        XCTAssertEqual(health.notifications(pending: [], lastConfirmed: at(26), canDeliver: true, now: at(26)).retract, ["authentication-needed"])
    }
    /// Alerts from earlier builds are withdrawn on the first evaluation, and on removal.
    func testAlertsFromEarlierBuildsAreRetracted() throws {
        var health = GlookoSyncHealth()
        health.activeNoticeIDs = ["submission-overdue-insulin", "uploads-paused", "file-rejected-glucose"]
        let decoded = try JSONDecoder().decode(GlookoSyncHealth.self, from: JSONEncoder().encode(health))
        XCTAssertEqual(decoded.activeNoticeIDs, health.activeNoticeIDs)
        XCTAssertEqual(health.notifications(pending: [], lastConfirmed: nil, canDeliver: true, now: start).retract,
                       ["submission-overdue-insulin", "uploads-paused", "file-rejected-glucose"])
        XCTAssertTrue(GlookoSyncHealth.allNoticeIDs.isSuperset(of: ["authentication-needed", "records-rejected", "uploads-stalled", "uploads-paused", "confirmation-overdue-carbs"]))
    }
    /// State saved by an earlier build has no rejection or outage clocks.
    func testHealthSavedByAnEarlierBuildStillDecodes() throws {
        let saved = #"{"streams":{"insulin":{"pendingSince":0}},"activeNoticeIDs":["submission-overdue-insulin"]}"#
        let health = try JSONDecoder().decode(GlookoSyncHealth.self, from: Data(saved.utf8))
        XCTAssertNil(health.waitingSince); XCTAssertNil(health.streams["insulin"]?.rejectedSince)
    }
    func testRetiredGlucoseCacheCleanupPreservesPumpCarbAndOtherAccountHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = HistoryRepository(directory: root)
        for owner in ["one", "two"] {
            let folder = root.appendingPathComponent(GlookoAccount(id: owner, email: "").storageKey)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["pump-history.json", "carbs.json", "glucose.json", "glucose-initialised", "glucose-v2.json", "glucose-v2-initialised"] {
                try Data(name.utf8).write(to: folder.appendingPathComponent(name))
            }
        }
        try repository.removeRetiredGlucoseData(accountID: "one")
        try repository.removeRetiredGlucoseData(accountID: "one")
        let own = root.appendingPathComponent(GlookoAccount(id: "one", email: "").storageKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: own.appendingPathComponent("glucose.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.appendingPathComponent("glucose-v2.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.appendingPathComponent("glucose-v2-initialised").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: own.appendingPathComponent("glucose-initialised").path))
        XCTAssertEqual(try String(contentsOf: own.appendingPathComponent("pump-history.json")), "pump-history.json")
        XCTAssertEqual(try String(contentsOf: own.appendingPathComponent("carbs.json")), "carbs.json")
        let other = root.appendingPathComponent(GlookoAccount(id: "two", email: "").storageKey)
        XCTAssertEqual(try String(contentsOf: other.appendingPathComponent("glucose.json")), "glucose.json")
    }

    func testExplicitPurgeRemovesAllPluginHistoryAndBackupsWithoutTouchingSiblingData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let plugin = root.appendingPathComponent("GlookoService"), other = root.appendingPathComponent("OtherService")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("leave this alone".utf8).write(to: other.appendingPathComponent("history.json"))
        for owner in ["one", "two"] {
            let folder = plugin.appendingPathComponent(GlookoAccount(id: owner, email: "").storageKey).appendingPathComponent("archives")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("private history".utf8).write(to: folder.appendingPathComponent("saved.json"))
        }
        try Data("legacy backup".utf8).write(to: plugin.appendingPathComponent("legacy-backup.json"))
        let repository = HistoryRepository(directory: plugin)
        XCTAssertEqual(try repository.localAccountStorageKeys().count, 2)
        try repository.eraseAllLocalData(); try repository.eraseAllLocalData()
        XCTAssertFalse(FileManager.default.fileExists(atPath: plugin.path))
        XCTAssertEqual(try String(contentsOf: other.appendingPathComponent("history.json")), "leave this alone")
    }
}
