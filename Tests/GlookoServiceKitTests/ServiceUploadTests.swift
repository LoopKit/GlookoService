import XCTest
import HealthKit
import LoopKit
import ObjectiveC.runtime
import GlookoServiceKit

/// Exercise the real adapter, LoopKit values, filesystem and URLSession in an isolated XCTest runner.
/// Only the session's transport is intercepted; no production injection hooks or copied service logic.
final class ServiceUploadTests: XCTestCase {
    private var services: [GlookoService] = []
    private var accountID = ""
    private var start = Date()
    private var accountFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GlookoService")
            .appendingPathComponent(GlookoAccount(id: accountID, email: "").storageKey)
    }

    override class func setUp() {
        super.setUp()
        let original = class_getClassMethod(URLSessionConfiguration.self, #selector(getter: URLSessionConfiguration.ephemeral))!
        let intercepted = class_getClassMethod(URLSessionConfiguration.self, #selector(URLSessionConfiguration.glookoOfflineConfiguration))!
        method_exchangeImplementations(original, intercepted)
    }

    override class func tearDown() {
        let original = class_getClassMethod(URLSessionConfiguration.self, #selector(getter: URLSessionConfiguration.ephemeral))!
        let intercepted = class_getClassMethod(URLSessionConfiguration.self, #selector(URLSessionConfiguration.glookoOfflineConfiguration))!
        method_exchangeImplementations(original, intercepted)
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        accountID = "offline-\(UUID().uuidString.lowercased())"
        start = Date().addingTimeInterval(-10800)
        OfflineGlooko.reset(accountID: accountID)
    }

    override func tearDown() async throws {
        services.forEach { $0.completeDelete() }
        services = []
        try await Task.sleep(nanoseconds: 100_000_000)
        try? FileManager.default.removeItem(at: accountFolder)
        try await super.tearDown()
    }

    private func signedIn(historyStart: Date = Date(timeIntervalSince1970: 0)) async throws -> GlookoService {
        let service = GlookoService(); services.append(service)
        _ = try await service.signIn(email: "offline@example.test", password: "invented", historyStart: historyStart, rememberPassword: true, insulinEnabled: true, allowCellular: true)
        return service
    }

    private func carb(_ grams: Double, version: Int = 1, operation: LoopKit.Operation = .create, fromLoop: Bool = true) -> SyncCarbObject {
        SyncCarbObject(absorptionTime: nil, createdByCurrentApp: fromLoop, foodType: nil, grams: grams,
                       startDate: start, uuid: nil, provenanceIdentifier: fromLoop ? "offline.loop" : "com.example.foodlog",
                       syncIdentifier: fromLoop ? "carb" : "other-app-carb",
                       syncVersion: version, userCreatedDate: nil, userUpdatedDate: nil, userDeletedDate: nil,
                       operation: operation, addedDate: nil, supercededDate: nil)
    }

    private func stage(_ carb: SyncCarbObject, in service: GlookoService) async throws {
        try await service.uploadCarbData(created: carb.operation == .create ? [carb] : [], updated: carb.operation == .update ? [carb] : [],
                                         deleted: carb.operation == .delete ? [carb] : [])
    }

    private func eventually(timeout: TimeInterval = 5, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(predicate(), "Expected the observable operation to finish before its deadline")
    }

    private func completeSettings(insulinType: InsulinType? = nil, date: Date? = nil, zone: TimeZone = TimeZone(secondsFromGMT: 0)!, pumpDevice: HKDevice? = nil) -> StoredSettings {
        let settings = StoredSettings(date: start.addingTimeInterval(-1), maximumBasalRatePerHour: 3, maximumBolus: 10,
            suspendThreshold: GlucoseThreshold(unit: .milligramsPerDeciliter, value: 75),
            basalRateSchedule: BasalRateSchedule(dailyItems: [.init(startTime: 0, value: 1)], timeZone: zone),
            insulinSensitivitySchedule: InsulinSensitivitySchedule(unit: .milligramsPerDeciliter, dailyItems: [.init(startTime: 0, value: 50)], timeZone: zone),
            carbRatioSchedule: CarbRatioSchedule(unit: .gram, dailyItems: [.init(startTime: 0, value: 12)], timeZone: zone),
            pumpDevice: HKDevice(name: "Offline", manufacturer: "Test", model: "Fixture", hardwareVersion: nil,
                                 firmwareVersion: nil, softwareVersion: nil, localIdentifier: "offline-pump", udiDeviceIdentifier: nil))
        // StoredSettings's target is supplied separately to keep its declaration-order arguments explicit.
        let target = GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: [.init(startTime: 0, value: DoubleRange(minValue: 100, maxValue: 110))], timeZone: zone)!
        let complete = StoredSettings(date: date ?? settings.date, controllerTimeZone: zone, glucoseTargetRangeSchedule: target,
            maximumBasalRatePerHour: settings.maximumBasalRatePerHour, maximumBolus: settings.maximumBolus,
            suspendThreshold: settings.suspendThreshold, insulinType: insulinType, basalRateSchedule: settings.basalRateSchedule,
            insulinSensitivitySchedule: settings.insulinSensitivitySchedule, carbRatioSchedule: settings.carbRatioSchedule,
            pumpDevice: pumpDevice ?? settings.pumpDevice)
        return complete
    }

    /// A logged dose is real insulin whatever the pump is. Glooko must show it as manual, not as the pump's drug.
    func testLoggedDoseIsSentAsManualEvenWithoutARealPump() async throws {
        let service = try await signedIn(historyStart: start)
        let simulator = HKDevice(name: "MockPumpManager", manufacturer: "LoopKit", model: "Simulator", hardwareVersion: nil,
                                 firmwareVersion: nil, softwareVersion: nil, localIdentifier: "simulated", udiDeviceIdentifier: nil)
        try await service.uploadSettingsData([completeSettings(insulinType: .novolog, pumpDevice: simulator)])
        try await service.uploadSettingsData([])
        let logged = DoseEntry(type: .bolus, startDate: start.addingTimeInterval(600), value: 2, unit: .units,
                               deliveredUnits: 2, syncIdentifier: "logged", manuallyEntered: true)
        let simulated = DoseEntry(type: .bolus, startDate: start.addingTimeInterval(900), value: 3, unit: .units,
                                  deliveredUnits: 3, syncIdentifier: "simulated")
        try await service.uploadDoseData(created: [logged, simulated], deleted: [])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        try await eventually { !OfflineGlooko.insulinRecords.isEmpty && service.summary.pendingDoses == 0 }
        let row = try XCTUnwrap(OfflineGlooko.insulinRecords.first)
        XCTAssertEqual(OfflineGlooko.insulinRecords.count, 1, "Simulated delivery must stay out")
        XCTAssertEqual((row["value"] as? NSNumber)?.doubleValue, 2)
        XCTAssertEqual(row["deviceDelivered"] as? Int, 0)
        XCTAssertEqual(row["name"] as? String, "Logged dose · Insulin via Loop")

        try await service.uploadDoseData(created: [], deleted: [logged])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        try await eventually { OfflineGlooko.insulinRecords.first?["softDeleted"] as? Int == 1 }
    }

    /// MedtrumKit names a maker and model but no serial. Loop can also store a snapshot with no pump while it starts,
    /// which must not turn later delivery into insulin from no pump.
    func testAPumpWithoutASerialSendsAlsoAfterASnapshotWithNoPump() async throws {
        let service = try await signedIn(historyStart: start)
        let medtrum = HKDevice(name: "Medtrum Nano", manufacturer: "Medtrum", model: "MD8201", hardwareVersion: nil,
                               firmwareVersion: nil, softwareVersion: nil, localIdentifier: nil, udiDeviceIdentifier: nil)
        var starting = completeSettings(date: start.addingTimeInterval(300))
        starting.pumpDevice = nil
        try await service.uploadSettingsData([completeSettings(insulinType: .novolog, pumpDevice: medtrum), starting])
        try await service.uploadSettingsData([])
        let bolus = DoseEntry(type: .bolus, startDate: start.addingTimeInterval(600), value: 2, unit: .units,
                              deliveredUnits: 2, syncIdentifier: "after-launch")
        try await service.uploadDoseData(created: [bolus], deleted: [])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        try await eventually { !OfflineGlooko.insulinRecords.isEmpty }
        let row = try XCTUnwrap(OfflineGlooko.insulinRecords.first)
        XCTAssertEqual(row["deviceDelivered"] as? Int, 1)
        XCTAssertEqual(row["name"] as? String, "Bolus · Novolog via Loop")
        XCTAssertNil(service.status.insulinWaiting)
        XCTAssertEqual(service.summary.sourceName, "MD8201")
    }

    /// Adding the service again makes Loop send its settings again. A snapshot kept as no real pump is read afresh,
    /// including one older than the latest kept.
    func testASettingsSnapshotSentAgainIsReadAfresh() async throws {
        let service = try await signedIn(historyStart: start)
        func unrecognised(_ name: String) -> HKDevice {
            HKDevice(name: name, manufacturer: nil, model: nil, hardwareVersion: nil, firmwareVersion: nil,
                     softwareVersion: nil, localIdentifier: nil, udiDeviceIdentifier: nil)
        }
        let later = start.addingTimeInterval(1200)
        try await service.uploadSettingsData([completeSettings(pumpDevice: unrecognised("first")),
                                              completeSettings(date: later, pumpDevice: unrecognised("second"))])
        try await service.uploadSettingsData([])
        try await service.uploadSettingsData([completeSettings(insulinType: .novolog), completeSettings(date: later)])
        try await service.uploadSettingsData([])
        let between = DoseEntry(type: .bolus, startDate: start.addingTimeInterval(600), value: 2, unit: .units,
                                deliveredUnits: 2, syncIdentifier: "between")
        try await service.uploadDoseData(created: [between], deleted: [])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        try await eventually { OfflineGlooko.insulinRecords.count == 1 }
    }

    /// The adapter must retain per-dose insulin and time settings fallbacks to delivery, not upload time.
    func testAnInsulinEntryGlookoRefusesDoesntStopTheRest() async throws {
        start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 10800)
        let service = try await signedIn(historyStart: start)
        try await service.uploadSettingsData([completeSettings(insulinType: .novolog)])
        try await service.uploadSettingsData([])
        OfflineGlooko.refuseInsulinEntries(worth: 4)
        let doses = (1...7).map { index in
            DoseEntry(type: .bolus, startDate: start.addingTimeInterval(TimeInterval(index) * 300), value: Double(index), unit: .units,
                      deliveredUnits: Double(index), syncIdentifier: "bolus-\(index)")
        }
        try await service.uploadDoseData(created: doses, deleted: [])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        func boluses() -> [Double] {
            OfflineGlooko.insulinRecords.filter { $0["insulinType"] as? String == "bolus" }.compactMap { ($0["value"] as? NSNumber)?.doubleValue }.sorted()
        }
        try await eventually(timeout: 15) { boluses() == [1, 2, 3, 5, 6, 7] }
        try await eventually { service.status.lastError?.contains("Glooko refused 1 insulin entry.") == true }
        XCTAssertNotNil(service.diagnostics.state.events.first { $0.category == "insulin error" && $0.message.hasPrefix("Glooko refused the bolus at ") })

        OfflineGlooko.refuseInsulinEntries(worth: nil)
        await service.uploadIfNeeded(force: true)
        try await eventually(timeout: 15) { boluses() == [1, 2, 3, 4, 5, 6, 7] }
        try await eventually { service.status.lastError == nil }
    }

    func testABasalHourRefusedOnItsSharedIDMovesToTheAccountsOwnWithOneRowInGlooko() async throws {
        start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 10800)
        let service = try await signedIn(historyStart: start)
        try await service.uploadSettingsData([completeSettings(insulinType: .novolog)])
        try await service.uploadSettingsData([])
        try await service.uploadDoseData(created: [], deleted: [])
        // A queue saved before account IDs, so its hour is on the ID all accounts share.
        var saved = InsulinOutbox(reportingStart: start)
        saved.stage(created: [SourceDose(id: "basal", kind: .tempBasal, start: start, end: start.addingTimeInterval(3600), rate: 1, delivered: 1)], deleted: [])
        saved.refresh(now: Date())
        XCTAssertEqual(saved.due.count, 1)
        try InsulinOutboxRepository(directory: accountFolder.deletingLastPathComponent()).save(saved, accountID: accountID)
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)

        OfflineGlooko.refuseSharedBasalIDs(true)
        await restored.uploadIfNeeded(force: true)
        func basal() -> [[String: Any]] { OfflineGlooko.insulinRecords.filter { $0["insulinType"] as? String == "basal" } }
        try await eventually(timeout: 15) { basal().count == 1 }
        try await eventually { restored.summary.pendingDoses == 0 }
        XCTAssertNil(restored.status.lastError)
        let row = try XCTUnwrap(basal().first)
        XCTAssertEqual((row["value"] as? NSNumber)?.doubleValue, 1)
        XCTAssertEqual(row["externalId"] as? String, "loop:basal:\(GlookoAccount(id: accountID, email: "").storageKey.prefix(8)):\(Int(start.timeIntervalSince1970))")
        XCTAssertNotNil(restored.diagnostics.state.events.first { $0.message.contains("this account's own ID") })
    }

    func testInsulinNamesSayWhoGaveTheDoseAndTheInsulinFromTheDoseOrItsSettings() async throws {
        start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 10800)
        let service = try await signedIn(historyStart: start)
        try await service.uploadSettingsData([
            completeSettings(insulinType: .novolog),
            completeSettings(insulinType: .humalog, date: start.addingTimeInterval(3600))
        ])
        try await service.uploadSettingsData([])
        let doses = [
            DoseEntry(type: .bolus, startDate: start.addingTimeInterval(600), value: 2, unit: .units,
                      deliveredUnits: 2, syncIdentifier: "original-type", insulinType: .lyumjev),
            DoseEntry(type: .bolus, startDate: start.addingTimeInterval(1800), value: 1, unit: .units,
                      deliveredUnits: 1, syncIdentifier: "old-settings"),
            DoseEntry(type: .bolus, startDate: start.addingTimeInterval(5400), value: 3, unit: .units,
                      deliveredUnits: 3, syncIdentifier: "new-settings"),
            DoseEntry(type: .basal, startDate: start.addingTimeInterval(3000), endDate: start.addingTimeInterval(4200),
                      value: 1, unit: .unitsPerHour, syncIdentifier: "spans-drug-change"),
            DoseEntry(type: .bolus, startDate: start.addingTimeInterval(6000), value: 0.4, unit: .units,
                      deliveredUnits: 0.4, syncIdentifier: "automatic", automatic: true)
        ]
        try await service.uploadDoseData(created: doses, deleted: [])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        try await eventually { OfflineGlooko.insulinRecords.filter { $0["insulinType"] as? String == "bolus" }.count == 4 }
        let records = OfflineGlooko.insulinRecords
        for (units, name) in [(2.0, "Bolus · Lyumjev"), (1.0, "Bolus · Novolog"), (3.0, "Bolus · Humalog"), (0.4, "Automatic bolus · Humalog")] {
            let row = try XCTUnwrap(records.first { $0["insulinType"] as? String == "bolus" && ($0["value"] as? NSNumber)?.doubleValue == units })
            XCTAssertEqual(row["name"] as? String, name + " via Loop")
            XCTAssertTrue(row["medicationGuid"] is NSNull)
        }
        let basal = records.filter { $0["insulinType"] as? String == "basal" }
        XCTAssertFalse(basal.isEmpty)
        XCTAssertTrue(basal.allSatisfy { $0["name"] as? String == "Basal hour · Insulin via Loop" }, "A dose spanning a settings change has no single known insulin")
    }

    private func sensor(_ id: String, _ value: Double, at offset: TimeInterval = 0, libre: Bool = false) -> StoredGlucoseSample {
        StoredGlucoseSample(syncIdentifier: id, startDate: start.addingTimeInterval(offset),
            quantity: LoopQuantity(unit: libre ? .millimolesPerLiter : .milligramsPerDeciliter, doubleValue: value),
            device: HKDevice(name: libre ? "Libre 3" : "G7", manufacturer: libre ? "Abbott" : "Dexcom",
                model: libre ? "Libre 3" : "G7", hardwareVersion: nil, firmwareVersion: nil,
                softwareVersion: nil, localIdentifier: nil, udiDeviceIdentifier: nil))
    }

    /// Clocks go back an hour, repeating the hour before the change. Another uploader also holds a different
    /// value at one minute. Neither may stop the readings around them reaching Glooko. The readings must be
    /// recent, because skipped readings are only kept for 14 days, and Foundation has no zone that falls back
    /// on demand, so the system zone changes from UTC+1 to UTC between two pages instead.
    func testTheRepeatedHourAndAnotherSourcesReadingAreSkippedWithoutStallingGlucose() async throws {
        let saved = getenv("TZ").map { String(cString: $0) }
        func useZone(_ zone: String?) {
            if let zone { setenv("TZ", zone, 1) } else { unsetenv("TZ") }
            NSTimeZone.resetSystemTimeZone()
        }
        defer { useZone(saved) }
        let first = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600 - 6 * 3600 + 1200) // 20 past the hour, at UTC+1
        let fallBack = first.addingTimeInterval(2400)
        let service = try await signedIn(historyStart: first.addingTimeInterval(-60))
        service.configureUploads(insulin: false, cellular: true)
        let samples = stride(from: 0, to: 7500, by: 300).map { offset in
            StoredGlucoseSample(syncIdentifier: "dst-\(offset)", startDate: first.addingTimeInterval(TimeInterval(offset)),
                quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 100 + Double(offset / 300)),
                device: HKDevice(name: "G7", manufacturer: "Dexcom", model: "G7", hardwareVersion: nil, firmwareVersion: nil,
                                 softwareVersion: nil, localIdentifier: nil, udiDeviceIdentifier: nil))
        }
        XCTAssertEqual(samples.count, 25) // 8 at UTC+1, then 17 at UTC whose clock hour starts over
        let conflict = fallBack.addingTimeInterval(4800) // the last reading
        let clock = DateFormatter(); clock.locale = Locale(identifier: "en_US_POSIX"); clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "dd-MM-yyyy HH:mm"
        OfflineGlooko.storeGlucose(at: clock.string(from: conflict), mgdl: 180)
        useZone("Etc/GMT-1")
        try await service.uploadGlucoseData(samples.filter { $0.startDate < fallBack })
        useZone("UTC")
        try await service.uploadGlucoseData(samples.filter { $0.startDate >= fallBack })
        try await service.uploadGlucoseData([])
        try await eventually(timeout: 15) { service.summary.pendingGlucose == 0 && service.diagnostics.skippedGlucose == 9 }
        XCTAssertNil(service.status.glucoseError)
        XCTAssertEqual(OfflineGlooko.glucoseValues.count, 25 - 9 + 1, "Every representable reading reached Glooko once")
        XCTAssertEqual(OfflineGlooko.glucoseValues.filter { $0 == 18000 }.count, 1, "The other uploader's value is left alone")
        let messages = service.diagnostics.state.events.filter { $0.category == "glucose skipped" }.map(\.message)
        XCTAssertEqual(messages.count, 7, "Five repeated minutes, a count for the other three, and the Glooko conflict")
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm"
        XCTAssertTrue(messages.contains { $0.contains(clock.string(from: conflict)) && $0.contains("Glooko already has") })
        try await service.uploadGlucoseData(Array(samples.suffix(12)))
        try await service.uploadGlucoseData([])
        XCTAssertEqual(service.diagnostics.skippedGlucose, 9, "A replayed page doesn't count the same readings again")
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        XCTAssertEqual(restored.diagnostics.skippedGlucose, 9)
        XCTAssertEqual(restored.summary.pendingGlucose, 0)
    }

    func testGlucoseDefaultsOnSupportsDexcomLibreAndPersistsOffWithoutLosingPendingReadings() async throws {
        let service = try await signedIn(historyStart: start)
        service.configureUploads(insulin: false, cellular: true)
        XCTAssertTrue(service.options.glucoseEnabled)
        XCTAssertEqual(service.glucoseDataLimit, 500)
        let excluded = [
            StoredGlucoseSample(startDate: start.addingTimeInterval(600), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 200), wasUserEntered: true),
            StoredGlucoseSample(startDate: start.addingTimeInterval(660), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 201), isDisplayOnly: true),
            StoredGlucoseSample(provenanceIdentifier: "com.glooko.app", startDate: start.addingTimeInterval(720), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 202)),
            StoredGlucoseSample(startDate: start.addingTimeInterval(780), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 203),
                device: HKDevice(name: "MockCGMManager", manufacturer: "LoopKit", model: "Simulator", hardwareVersion: nil, firmwareVersion: nil, softwareVersion: nil, localIdentifier: nil, udiDeviceIdentifier: nil))
        ]
        try await service.uploadGlucoseData([sensor("dexcom", 111), sensor("libre", 5.5, at: 120, libre: true)] + excluded)
        XCTAssertEqual(service.summary.pendingGlucose, 2)
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 0, "Wait for the complete source query")
        try await service.uploadGlucoseData([])
        try await eventually { service.summary.pendingGlucose == 0 }
        XCTAssertEqual(OfflineGlooko.glucoseValues.sorted(), [9909, 11100])
        service.configureUploads(insulin: false, cellular: true, glucose: false)
        XCTAssertEqual(service.glucoseDataLimit, 0)
        try await service.uploadGlucoseData([sensor("in-flight", 125, at: 240)])
        try await service.uploadGlucoseData([])
        XCTAssertEqual(service.summary.pendingGlucose, 1)
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 1)
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        XCTAssertFalse(restored.options.glucoseEnabled)
        XCTAssertEqual(restored.summary.pendingGlucose, 1)
        OfflineGlooko.hideGlucoseGraph(true)
        restored.configureUploads(insulin: false, cellular: true, glucose: true)
        try await restored.uploadGlucoseData([])
        try await eventually(timeout: 15) { restored.status.glucoseDetail?.hasPrefix("0 of 1") == true }
        XCTAssertEqual(restored.summary.pendingGlucose, 1, "HTTP acceptance and raw records without the graph cannot acknowledge glucose")
        await restored.uploadIfNeeded(force: true)
        XCTAssertEqual(restored.summary.pendingGlucose, 1, "Its own reading waiting for the graph isn't a different reading in Glooko")
        XCTAssertEqual(restored.diagnostics.skippedGlucose, 0)
        OfflineGlooko.hideGlucoseGraph(false)
        await restored.uploadIfNeeded(force: true)
        XCTAssertEqual(restored.summary.pendingGlucose, 0)
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 2, "Readback of the accepted record must not upload a duplicate")
        await restored.checkGlookoNow()
        XCTAssertEqual(restored.diagnostics.state.lastInspection?.glucose?.matchedStored, 3)
        XCTAssertEqual(restored.diagnostics.state.lastInspection?.glucose?.matchedGraphed, 3)
        XCTAssertTrue(OfflineGlooko.insulinRecords.isEmpty)
    }

    func testDisablingGlucoseCancelsSubmissionAndReenableRetriesWithoutLosingTheReading() async throws {
        let service = try await signedIn(historyStart: start)
        OfflineGlooko.hold("POST /api/v3/device/file/upload")
        try await service.uploadGlucoseData([sensor("cancelled", 120)])
        try await service.uploadGlucoseData([])
        try await eventually { OfflineGlooko.hasHeldRequest }
        service.configureUploads(insulin: false, cellular: true, glucose: false)
        try await eventually { OfflineGlooko.heldRequestCancelled }
        OfflineGlooko.release()
        XCTAssertEqual(service.summary.pendingGlucose, 1)
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 0)
        OfflineGlooko.failNextGlucoseWrite()
        service.configureUploads(insulin: false, cellular: true, glucose: true)
        try await eventually { service.status.glucoseError != nil }
        XCTAssertEqual(service.summary.pendingGlucose, 1)
        await service.uploadIfNeeded(force: true)
        XCTAssertEqual(service.summary.pendingGlucose, 0)
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 2)
        XCTAssertEqual(OfflineGlooko.glucoseValues, [12000])
    }

    func testARejectedGlucoseFileKeepsItsConfirmationsAndLetsNewerReadingsThrough() async throws {
        let service = try await signedIn(historyStart: start)
        service.configureUploads(insulin: false, cellular: true)
        let clock = DateFormatter(); clock.locale = Locale(identifier: "en_US_POSIX"); clock.timeZone = TimeZone(secondsFromGMT: 0); clock.dateFormat = "dd-MM-yyyy HH:mm"
        OfflineGlooko.storeGlucose(at: clock.string(from: start), mgdl: 120)
        OfflineGlooko.rejectGlucoseFiles(true)
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(secondsFromGMT: 0)!
        defer { NSTimeZone.default = saved }
        try await service.uploadGlucoseData([sensor("present", 120), sensor("refused", 121, at: 300)])
        try await service.uploadGlucoseData([])
        try await eventually { service.status.glucoseError?.contains("Glooko refused 1 reading.") == true }
        XCTAssertEqual(service.summary.pendingGlucose, 1, "The reading already in Glooko is confirmed even though the file failed")
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 1)

        OfflineGlooko.rejectGlucoseFiles(false)
        try await service.uploadGlucoseData([sensor("newer", 122, at: 600)])
        try await service.uploadGlucoseData([])
        try await eventually { OfflineGlooko.glucoseValues.contains(12200) }
        try await eventually { service.summary.pendingGlucose == 1 }
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 2, "Only the newer reading went; the rejected one waits for its hour")
        XCTAssertFalse(OfflineGlooko.glucoseValues.contains(12100))
        XCTAssertNotNil(service.status.glucoseError, "Newer readings succeeding doesn't hide the one still owed")
        XCTAssertNotNil(service.diagnostics.state.events.first { $0.category == "glucose error" && $0.message.contains("HTTP 400") })

        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        XCTAssertNotNil(restored.status.glucoseError, "A restart doesn't forget it")
        await service.uploadIfNeeded(force: true)
        try await eventually { service.summary.pendingGlucose == 0 }
        XCTAssertNil(service.status.glucoseError)
        XCTAssertTrue(OfflineGlooko.glucoseValues.contains(12100))
    }

    func testGlucoseAutomaticallyRetriesWithoutAnotherSourceCallback() async throws {
        let service = try await signedIn(historyStart: start)
        OfflineGlooko.failNextGlucoseWrite()
        try await service.uploadGlucoseData([sensor("retry", 121)])
        try await service.uploadGlucoseData([])
        try await eventually { service.status.glucoseError != nil }
        try await eventually(timeout: 40) { service.summary.pendingGlucose == 0 }
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 2)
    }

    func testDamagedAcknowledgedGlucoseStorageRejectsCallbacksWithoutReplacingTheFile() async throws {
        let service = try await signedIn(historyStart: start)
        try await service.uploadGlucoseData([sensor("stored", 122)])
        try await service.uploadGlucoseData([])
        try await eventually { service.summary.pendingGlucose == 0 }
        let file = accountFolder.appendingPathComponent("glucose-v2.json")
        let damaged = Data("damaged confirmed glucose".utf8)
        try damaged.write(to: file)
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        XCTAssertNotNil(restored.status.glucoseError)
        do { try await restored.uploadGlucoseData([sensor("next", 123, at: 120)]); XCTFail("Must retain the source anchor") } catch {}
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 1)
    }

    func testARestoredServiceDoesNotAlertWhileLoopDrainsAChangedDoseBatch() async throws {
        let original = try await signedIn()
        try await original.uploadSettingsData([completeSettings()])
        try await original.uploadSettingsData([])
        let basal = DoseEntry(type: .basal, startDate: start, endDate: start.addingTimeInterval(3600), value: 1, unit: .unitsPerHour, syncIdentifier: "basal")
        try await original.uploadDoseData(created: [basal], deleted: [])
        try await original.uploadDoseData(created: [], deleted: [])
        try await eventually { !OfflineGlooko.insulinRecords.isEmpty }
        // Relaunch long after the service was connected. Loop does not re-query a restored service.
        var state = original.rawState
        state["connectedAt"] = Date().addingTimeInterval(-7200)
        let restored = try XCTUnwrap(GlookoService(rawState: state)); services.append(restored)
        let host = RecordingHost()
        restored.serviceDelegate = host
        await restored.uploadIfNeeded(force: true)
        XCTAssertNil(restored.status.lastError, "Streams drained before the relaunch must not wait for another source event")
        // State written before the flags were stored counts as drained once it holds a settings context.
        state["doseQueryDrained"] = nil; state["settingsQueryDrained"] = nil
        let legacy = try XCTUnwrap(GlookoService(rawState: state)); services.append(legacy)
        await legacy.uploadIfNeeded(force: true)
        XCTAssertNil(legacy.status.lastError)
        await MainActor.run {}
        let next = DoseEntry(type: .basal, startDate: start.addingTimeInterval(3600), endDate: start.addingTimeInterval(4200), value: 0.5, unit: .unitsPerHour, syncIdentifier: "next-basal")
        try await restored.uploadDoseData(created: [next], deleted: [])
        await MainActor.run {}
        try await restored.uploadDoseData(created: [], deleted: [])
        try await Task.sleep(nanoseconds: 200_000_000)
        let issued = await MainActor.run { host.issued }
        XCTAssertTrue(issued.isEmpty, "A changed batch followed by Loop's drain is normal operation: \(issued.map(\.foregroundContent?.body))")
    }

    func testARestoredServiceStillWaitsForAStreamThatWasMidDrain() async throws {
        let original = try await signedIn()
        try await original.uploadSettingsData([completeSettings()])
        try await original.uploadSettingsData([])
        try await original.uploadDoseData(created: [], deleted: [])
        let basal = DoseEntry(type: .basal, startDate: start, endDate: start.addingTimeInterval(3600), value: 1, unit: .unitsPerHour, syncIdentifier: "basal")
        try await original.uploadDoseData(created: [basal], deleted: [])
        let restored = try XCTUnwrap(GlookoService(rawState: original.rawState)); services.append(restored)
        await restored.uploadIfNeeded(force: true)
        XCTAssertNil(restored.status.lastError, "Waiting for Loop is a quiet hold, not an error")
        XCTAssertEqual(restored.status.insulinWaiting, GlookoService.waitingForLoopHistory)
        try await restored.uploadDoseData(created: [], deleted: [])
        XCTAssertNotEqual(restored.status.insulinWaiting, GlookoService.waitingForLoopHistory)
        try await eventually { !OfflineGlooko.insulinRecords.isEmpty }
    }

    func testUploadAndLiveCheckShareOnePasswordRecoveryAndStopAfterCredentialRejection() async throws {
        let service = try await signedIn()
        OfflineGlooko.expireSessionAndRejectPassword()
        OfflineGlooko.hold("POST /api/v3/users/sign_in")
        try await stage(carb(20), in: service)
        try await eventually { OfflineGlooko.hasHeldRequest }
        let check = Task { await service.checkGlookoNow() }
        try await eventually { service.diagnostics.checking }
        OfflineGlooko.release()
        await check.value
        try await eventually { service.options.authenticationRequired != nil }
        await service.uploadIfNeeded(force: true)
        XCTAssertEqual(OfflineGlooko.signInCount, 2, "One interactive login and one shared recovery; no replay after rejection")
        XCTAssertEqual(service.summary.pendingCarbs, 1)
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 0)
        XCTAssertTrue(OfflineGlooko.insulinRecords.isEmpty)
    }

    /// Glooko keeps each region's accounts apart. Everything goes to the chosen region, and a refused
    /// sign-in elsewhere never moves the service or tries the password in another region.
    func testARegionSendsEverythingToItsOwnServersAndARefusedSignInElsewhereChangesNothing() async throws {
        let service = GlookoService(); services.append(service)
        _ = try await service.signIn(email: "offline@example.test", password: "invented", region: .unitedStates,
                                     historyStart: Date(timeIntervalSince1970: 0), rememberPassword: true, insulinEnabled: true, allowCellular: true)
        try await stage(carb(20), in: service)
        try await eventually { OfflineGlooko.foodWriteCount == 1 && service.summary.pendingCarbs == 0 }
        XCTAssertEqual(Set(OfflineGlooko.requestHosts), ["us.api.glooko.com"])
        XCTAssertEqual(service.options.region, .unitedStates)
        XCTAssertEqual(GlookoService(rawState: service.rawState)?.options.region, .unitedStates)
        var older = service.rawState; older["region"] = nil
        XCTAssertEqual(GlookoService(rawState: older)?.options.region, .europe, "State from before regions was always Europe")

        OfflineGlooko.reset(accountID: accountID)
        OfflineGlooko.expireSessionAndRejectPassword()
        OfflineGlooko.listRegion("https://us.patient-api.glooko.com")
        do { _ = try await service.signIn(email: "offline@example.test", password: "invented", region: .canada); XCTFail("Expected refusal") }
        catch GlookoError.listedInAnotherRegion(.canada, .unitedStates) { }
        // Uploads still running for the United States account may also appear; nothing else may.
        let elsewhere = OfflineGlooko.requestHosts.filter { $0 != "us.api.glooko.com" }
        XCTAssertEqual(elsewhere, ["ca.api.glooko.com", "global.api.glooko.com"], "One sign-in in Canada, then only the lookup")
        XCTAssertEqual(service.options.region, .unitedStates)

        OfflineGlooko.reset(accountID: accountID)
        OfflineGlooko.expireSessionAndRejectPassword()
        do { _ = try await service.signIn(email: "offline@example.test", password: "invented", region: .canada); XCTFail("Expected refusal") }
        catch GlookoError.credentialRejected(401, .canada?, _) { }
        XCTAssertEqual(service.options.region, .unitedStates)
    }

    func testAnEditDuringSubmissionIsDrainedAndReadbackUsesRecentUpdateTime() async throws {
        let service = try await signedIn()
        OfflineGlooko.hold("PUT /api/v2/foods")
        try await stage(carb(20), in: service)
        try await eventually { OfflineGlooko.hasHeldRequest }
        try await stage(carb(45, version: 2, operation: .update), in: service)
        OfflineGlooko.release()
        try await eventually { service.summary.pendingCarbs == 0 }
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 2)
        XCTAssertEqual(OfflineGlooko.foodGrams, 45)
        XCTAssertGreaterThan(try XCTUnwrap(OfflineGlooko.foodReadSince), Date().addingTimeInterval(-600))
        XCTAssertGreaterThan(try XCTUnwrap(OfflineGlooko.foodReadSince), start)
    }

    func testCarbsOtherAppsWroteToHealthAreNotSent() async throws {
        let service = try await signedIn()
        try await stage(carb(45, fromLoop: false), in: service)
        try await stage(carb(20), in: service)
        try await eventually { service.summary.pendingCarbs == 0 && OfflineGlooko.foodWriteCount == 1 }
        XCTAssertEqual(OfflineGlooko.foodGrams, 20)
    }

    func testUploadNowRetriesCarbsEvenWithoutAnEligiblePump() async throws {
        let service = try await signedIn()
        OfflineGlooko.failNextFoodWrite()
        try await stage(carb(20), in: service)
        try await eventually { service.status.carbError != nil }
        XCTAssertEqual(service.summary.pendingCarbs, 1)
        await service.uploadIfNeeded(force: true)
        XCTAssertEqual(service.summary.pendingCarbs, 0)
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 2)
        XCTAssertEqual(OfflineGlooko.foodGrams, 20)
    }

    func testFailedCarbsRetryWithoutAnotherSourceCallback() async throws {
        let service = try await signedIn()
        OfflineGlooko.failNextFoodWrite()
        try await stage(carb(20), in: service)
        try await eventually { service.status.carbError != nil }
        try await eventually(timeout: 40) { service.summary.pendingCarbs == 0 }
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 2)
    }

    func testDamagedOrMissingLegacyCarbStorageRejectsDeletionWithoutReplacingIt() async throws {
        let service = try await signedIn()
        try await stage(carb(20), in: service)
        try await eventually { service.summary.pendingCarbs == 0 }
        let file = accountFolder.appendingPathComponent("carbs.json")
        let damaged = Data("damaged acknowledged outbox".utf8)
        try damaged.write(to: file)
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        XCTAssertNotNil(restored.status.carbError)
        do { try await stage(carb(20, operation: .delete), in: restored); XCTFail("Expected staging to be rejected") } catch {}
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 1)

        // The deployed version has a confirmation timestamp but no storage marker or raw-state flag.
        // Losing its file during an upgrade must not re-create confirmed foods under fresh GUIDs.
        var legacyState = service.rawState
        legacyState["carbStorageCreated"] = nil
        XCTAssertNotNil(legacyState["lastCarbConfirmedAt"])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.removeItem(at: accountFolder.appendingPathComponent("carbs-initialised"))
        let legacy = try XCTUnwrap(GlookoService(rawState: legacyState)); services.append(legacy)
        XCTAssertNotNil(legacy.status.carbError)
        do { try await stage(carb(20, operation: .delete), in: legacy); XCTFail("Expected staging to be rejected") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 1)
    }

    func testDeletionCancelsTheMultiRequestCarbOperation() async throws {
        let service = try await signedIn()
        try await stage(carb(20), in: service)
        try await eventually { service.summary.pendingCarbs == 0 }
        let file = accountFolder.appendingPathComponent("carbs.json")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        legacy["format"] = nil
        try JSONSerialization.data(withJSONObject: legacy).write(to: file)
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        OfflineGlooko.hold("PUT /api/v2/meals")
        try await restored.uploadCarbData(created: [], updated: [], deleted: [])
        try await eventually { OfflineGlooko.hasHeldRequest }
        restored.completeDelete()
        OfflineGlooko.release()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(restored.isOnboarded)
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 1, "No food PUT may follow deletion of the service")
        XCTAssertGreaterThan(OfflineGlooko.cancelledRequests, 0)
    }

    func testSourceDeletionDuringAuthenticationIsAppliedBeforeInsulinSubmission() async throws {
        let service = try await signedIn()
        try await service.uploadSettingsData([completeSettings()])
        try await service.uploadSettingsData([])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        // Finish the initial empty-source callbacks before establishing the authentication interleaving.
        try await Task.sleep(nanoseconds: 100_000_000)
        let basal = DoseEntry(type: .basal, startDate: start, endDate: start.addingTimeInterval(3600), value: 1, unit: .unitsPerHour, syncIdentifier: "basal")
        let bolus = DoseEntry(type: .bolus, startDate: start.addingTimeInterval(600), value: 1, unit: .units, deliveredUnits: 1, syncIdentifier: "bolus")
        // Later delivery lets the basal's second clock hour finish; an hour is never sent past the latest evidence.
        let after = DoseEntry(type: .tempBasal, startDate: start.addingTimeInterval(3600), endDate: Date().addingTimeInterval(-1800), value: 0, unit: .unitsPerHour, syncIdentifier: "after")
        OfflineGlooko.hold("GET /api/v2/users")
        try await service.uploadDoseData(created: [basal, bolus, after], deleted: [])
        try await service.uploadDoseData(created: [], deleted: [])
        try await eventually { OfflineGlooko.hasHeldRequest }
        try await service.uploadDoseData(created: [], deleted: [bolus])
        try await service.uploadDoseData(created: [], deleted: [])
        OfflineGlooko.release()
        try await eventually { !OfflineGlooko.insulinRecords.isEmpty && service.summary.pendingDoses == 0 }
        let records = OfflineGlooko.insulinRecords
        XCTAssertFalse(records.contains { $0["insulinType"] as? String == "bolus" }, "The deleted bolus must never be sent")
        XCTAssertEqual(records.filter { $0["insulinType"] as? String == "basal" }.reduce(0) { $0 + (($1["value"] as? NSNumber)?.doubleValue ?? 0) }, 1, accuracy: 0.0005)
        XCTAssertTrue(records.allSatisfy { $0["medicationGuid"] is NSNull && ($0["deviceDelivered"] as? Int) == 1 })
    }

    func testDamagedLegacyPumpHistoryNeverCutsOverToAFreshInsulinOutbox() async throws {
        let service = try await signedIn()
        let state = service.rawState
        services.forEach { $0.completeDelete() }; services = []
        try FileManager.default.removeItem(at: accountFolder.appendingPathComponent("insulin.json"))
        try FileManager.default.removeItem(at: accountFolder.appendingPathComponent("insulin-initialised"))
        try Data("damaged history".utf8).write(to: accountFolder.appendingPathComponent("pump-history.json"))
        let restored = try XCTUnwrap(GlookoService(rawState: state)); services.append(restored)
        let bolus = DoseEntry(type: .bolus, startDate: start, value: 1, unit: .units, deliveredUnits: 1, syncIdentifier: "bolus")
        do {
            try await restored.uploadDoseData(created: [bolus], deleted: [])
            XCTFail("Loop must keep the dose until the history is restored")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: accountFolder.appendingPathComponent("insulin.json").path))
    }

    func testGlucoseReplacementDuringSubmissionKeepsTheValueThatCouldReachGlooko() async throws {
        let service = try await signedIn(historyStart: start)
        service.configureUploads(insulin: false, cellular: true)
        OfflineGlooko.hold("POST /api/v3/device/file/upload")
        let manufacturer = StoredGlucoseSample(provenanceIdentifier: "com.dexcom.app", syncIdentifier: "manufacturer",
            startDate: start, quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 120))
        try await service.uploadGlucoseData([manufacturer])
        try await service.uploadGlucoseData([])
        try await eventually { OfflineGlooko.hasHeldRequest }
        try await service.uploadGlucoseData([sensor("direct", 121)])
        try await service.uploadGlucoseData([])
        OfflineGlooko.release()
        try await eventually { service.summary.pendingGlucose == 0 }
        XCTAssertEqual(OfflineGlooko.glucoseValues, [12000])
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 1)
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        try await restored.uploadGlucoseData([sensor("replay", 121)])
        try await restored.uploadGlucoseData([])
        await restored.uploadIfNeeded(force: true)
        XCTAssertEqual(restored.summary.pendingGlucose, 0)
        XCTAssertEqual(OfflineGlooko.glucoseWriteCount, 1)
    }

    func testTransientAccountFailureAndAnOlderFalseMismatchRecoverWithoutPasswordReplay() async throws {
        let service = try await signedIn()
        OfflineGlooko.setAccountStatus(503)
        try await stage(carb(20), in: service)
        try await eventually { service.status.carbError != nil }
        XCTAssertNil(service.options.authenticationRequired)
        var state = service.rawState
        state.removeValue(forKey: "accountVerificationVersion")
        var health = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(state["syncHealth"] as? Data)) as? [String: Any])
        health["authenticationRequired"] = "Glooko no longer confirms this account's identity. It may be restricted, closed or signed into another account."
        state["syncHealth"] = try JSONSerialization.data(withJSONObject: health)
        let restored = try XCTUnwrap(GlookoService(rawState: state)); services.append(restored)
        XCTAssertNil(restored.options.authenticationRequired)
        OfflineGlooko.setAccountStatus(200)
        await restored.uploadIfNeeded(force: true)
        XCTAssertEqual(restored.summary.pendingCarbs, 0)
        XCTAssertEqual(OfflineGlooko.signInCount, 1)
    }

    func testSigningInAgainResumesRetainedCarbsWithoutAnotherSourceCallback() async throws {
        let service = try await signedIn()
        OfflineGlooko.failNextFoodWrite()
        try await stage(carb(20), in: service)
        try await eventually { service.status.carbError != nil }
        _ = try await service.signIn(email: "offline@example.test", password: "invented", rememberPassword: true,
                                    insulinEnabled: false, allowCellular: true)
        try await eventually { service.summary.pendingCarbs == 0 }
        XCTAssertEqual(OfflineGlooko.foodWriteCount, 2)
        XCTAssertEqual(OfflineGlooko.signInCount, 2)
    }

    /// A storage failure shows in the status screen. It alerts only through the day-long outage alert, never at once.
    func testInsulinStorageFailureShowsInStatusWithoutAnAlert() async throws {
        let service = try await signedIn()
        try Data("damaged insulin".utf8).write(to: accountFolder.appendingPathComponent("insulin.json"))
        let restored = try XCTUnwrap(GlookoService(rawState: service.rawState)); services.append(restored)
        let host = RecordingHost(); restored.serviceDelegate = host
        XCTAssertNotNil(restored.status.lastError)
        await MainActor.run {}
        try await Task.sleep(nanoseconds: 200_000_000)
        let issued = await MainActor.run { host.issued }
        XCTAssertTrue(issued.isEmpty, "\(issued.map(\.identifier.alertIdentifier))")
    }

    /// No pump set up, or a simulator: insulin is held quietly, with no error and no alert.
    func testNoRealPumpHoldsInsulinQuietly() async throws {
        let service = try await signedIn()
        let host = RecordingHost(); service.serviceDelegate = host
        let simulator = HKDevice(name: "MockPumpManager", manufacturer: "LoopKit", model: "Simulator", hardwareVersion: nil,
                                 firmwareVersion: nil, softwareVersion: nil, localIdentifier: "simulated", udiDeviceIdentifier: nil)
        try await service.uploadSettingsData([completeSettings(pumpDevice: simulator)])
        try await service.uploadSettingsData([])
        try await service.uploadDoseData(created: [], deleted: [])
        await service.uploadIfNeeded(force: true)
        XCTAssertNil(service.status.lastError)
        XCTAssertEqual(service.status.insulinWaiting, GlookoService.waitingForPump)
        await MainActor.run {}
        try await Task.sleep(nanoseconds: 200_000_000)
        let issued = await MainActor.run { host.issued }
        XCTAssertTrue(issued.isEmpty, "\(issued.map(\.identifier.alertIdentifier))")
    }

    func testAlertsAreLocalisableAndOnlySignInIsTimeSensitive() {
        let auth = GlookoService.alert(for: .authenticationNeeded)
        XCTAssertEqual(auth.interruptionLevel, .timeSensitive)
        XCTAssertEqual(GlookoService.alert(for: .recordsRejected).interruptionLevel, .active)
        XCTAssertEqual(GlookoService.alert(for: .uploadsStalled).interruptionLevel, .active)
        XCTAssertEqual(auth.foregroundContent?.actions.first?.label, "OK")
        XCTAssertEqual(auth.identifier.alertIdentifier, "authentication-needed")
    }

    func testLegacyReportingClocksSurviveTravelRestartVerificationAndEdits() async throws {
        let service = try await signedIn(historyStart: start)
        try await service.uploadSettingsData([completeSettings()])
        try await service.uploadSettingsData([])
        func bolus(_ units: Double) -> DoseEntry {
            DoseEntry(type: .bolus, startDate: start.addingTimeInterval(600), value: units, unit: .units,
                      deliveredUnits: units, syncIdentifier: "clock-bolus")
        }
        try await service.uploadDoseData(created: [bolus(2)], deleted: [])
        try await service.uploadDoseData(created: [], deleted: [])
        try await stage(carb(27), in: service)
        await service.uploadIfNeeded(force: true)
        try await eventually { OfflineGlooko.insulinRecords.count == 1 && service.summary.pendingCarbs == 0 }
        let insulinStamp = try XCTUnwrap(OfflineGlooko.insulinRecords.first?["timestamp"] as? String)
        let foodStamp = try XCTUnwrap(OfflineGlooko.foodTimestamp)
        let state = service.rawState
        service.configureUploads(insulin: false, cellular: true, glucose: false)
        // Turn the real persisted queues into their pre-offset schema; keep server records intact.
        for (name, fields) in [("insulin.json", ["current", "confirmed"]), ("carbs.json", ["carb", "confirmedCarb"])] {
            let file = accountFolder.appendingPathComponent(name)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var entries = try XCTUnwrap(json["entries"] as? [String: [String: Any]])
            for id in Array(entries.keys) {
                for field in fields {
                    if var record = entries[id]?[field] as? [String: Any] {
                        record.removeValue(forKey: "utcOffset"); entries[id]?[field] = record
                    }
                }
            }
            json["entries"] = entries
            try JSONSerialization.data(withJSONObject: json).write(to: file)
        }
        let restored = try XCTUnwrap(GlookoService(rawState: state)); services.append(restored)
        try await restored.uploadSettingsData([completeSettings(date: Date(), zone: TimeZone(secondsFromGMT: 3600)!)])
        try await restored.uploadSettingsData([])
        try await restored.uploadDoseData(created: [], deleted: [])
        await restored.checkGlookoNow()
        XCTAssertEqual(restored.diagnostics.state.lastInspection?.insulinMatched, 1)
        XCTAssertEqual(restored.diagnostics.state.lastInspection?.insulinMismatched, 0)
        try await stage(carb(35, version: 2, operation: .update), in: restored)
        try await restored.uploadDoseData(created: [bolus(3)], deleted: [])
        try await restored.uploadDoseData(created: [], deleted: [])
        await restored.uploadIfNeeded(force: true)
        try await eventually { restored.summary.pendingCarbs == 0 && restored.summary.pendingDoses == 0 }
        XCTAssertEqual(OfflineGlooko.insulinRecords.count, 1)
        XCTAssertEqual(OfflineGlooko.insulinRecords.first?["timestamp"] as? String, insulinStamp)
        XCTAssertEqual((OfflineGlooko.insulinRecords.first?["value"] as? NSNumber)?.doubleValue, 3)
        XCTAssertEqual(OfflineGlooko.foodTimestamp, foodStamp)
        XCTAssertEqual(OfflineGlooko.foodGrams, 35)
    }

}

private extension URLSessionConfiguration {
    @objc dynamic class func glookoOfflineConfiguration() -> URLSessionConfiguration {
        let configuration = glookoOfflineConfiguration() // The original method after exchange.
        configuration.protocolClasses = [OfflineGlooko.self]
        return configuration
    }
}

private final class OfflineGlooko: URLProtocol {
    private static let lock = NSLock()
    private static var account = ""
    private static var foods: [String: [String: Any]] = [:]
    private static var writes = 0
    private static var failWrite = false
    private static var rejectCredentials = false
    private static var signIns = 0
    private static var heldKey: String?
    private static var held: OfflineGlooko?
    private static var since: Date?
    private static var insulins: [String: [String: Any]] = [:]
    private static var cancellations = 0
    private static var glucose: [String: [String: Any]] = [:]
    private static var glucoseWrites = 0
    private static var failGlucoseWrite = false
    private static var rejectGlucoseFile = false
    private static var refusedInsulinUnits: Double?
    private static var refuseSharedBasal = false
    private static var glucoseGraphHidden = false
    private static var accountStatus = 200
    private static var hosts: [String] = []
    private static var listedRegionBase: String?
    private var stopped = false
    private static func access<T>(_ action: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return action() }

    static func reset(accountID: String) { access { account = accountID; rejectCredentials = false; signIns = 0; foods = [:]; writes = 0; failWrite = false; heldKey = nil; held = nil; since = nil; insulins = [:]; cancellations = 0; glucose = [:]; glucoseWrites = 0; failGlucoseWrite = false; rejectGlucoseFile = false; refusedInsulinUnits = nil; refuseSharedBasal = false; glucoseGraphHidden = false; accountStatus = 200; hosts = []; listedRegionBase = nil } }
    /// Every host asked, in order.
    static var requestHosts: [String] { access { hosts } }
    static func listRegion(_ apiBase: String?) { access { listedRegionBase = apiBase } }
    static func setAccountStatus(_ status: Int) { access { accountStatus = status } }
    static var glucoseWriteCount: Int { access { glucoseWrites } }
    static var glucoseValues: [Int] { access { glucose.values.compactMap { $0["glucoseValue"] as? Int } } }
    static func failNextGlucoseWrite() { access { failGlucoseWrite = true } }
    static func rejectGlucoseFiles(_ rejected: Bool) { access { rejectGlucoseFile = rejected } }
    static func refuseInsulinEntries(worth units: Double?) { access { refusedInsulinUnits = units } }
    static func refuseSharedBasalIDs(_ refused: Bool) { access { refuseSharedBasal = refused } }
    static func hideGlucoseGraph(_ hidden: Bool) { access { glucoseGraphHidden = hidden } }
    /// A reading another uploader already sent, at a wall-clock minute ("dd-MM-yyyy HH:mm").
    static func storeGlucose(at clock: String, mgdl: Double) {
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = TimeZone(secondsFromGMT: 0); format.dateFormat = "dd-MM-yyyy HH:mm"
        let timestamp = GlookoClient.isoTimestamp(format.date(from: clock)!)
        access { glucose[timestamp] = ["guid": UUID().uuidString, "displayTime": timestamp, "systemTime": timestamp,
                                       "glucoseValue": Int((mgdl * 100).rounded()), "softDeleted": false] }
    }
    static var signInCount: Int { access { signIns } }
    static func expireSessionAndRejectPassword() { access { rejectCredentials = true } }
    static func hold(_ key: String) { access { heldKey = key } }
    static var hasHeldRequest: Bool { access { held != nil } }
    static var heldRequestCancelled: Bool { access { held?.stopped == true } }
    static var foodWriteCount: Int { access { writes } }
    static var foodGrams: Double? { access { (foods.values.first?["carbs"] as? NSNumber)?.doubleValue } }
    static var foodTimestamp: String? { access { foods.values.first?["timestamp"] as? String } }
    static var foodReadSince: Date? { access { since } }
    static var insulinRecords: [[String: Any]] { access { Array(insulins.values) } }
    static var cancelledRequests: Int { access { cancellations } }
    static func failNextFoodWrite() { access { failWrite = true } }
    static func release() { let request = access { () -> OfflineGlooko? in let old = held; held = nil; heldKey = nil; return old }; request?.reply() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let key = "\(request.httpMethod ?? "GET") \(request.url!.path)"
        Self.access { Self.hosts.append(request.url!.host ?? "") }
        if Self.access({ if Self.heldKey == key { Self.held = self; return true }; return false }) { return }
        reply()
    }
    override func stopLoading() { Self.access { stopped = true; Self.cancellations += 1 } }
    private func body() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; result.append(buffer, count: count) }
        return result
    }
    private func reply() {
        guard !Self.access({ stopped }) else { return }
        let url = request.url!, path = url.path, data = body()
        var status = 200, payload: [String: Any] = [:]
        let date = DateFormatter(); date.locale = Locale(identifier: "en_US_POSIX"); date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        var headers = ["Content-Type": "application/json", "Date": date.string(from: Date())]
        Self.access {
            if path == "/api/v2/users/region" { payload = ["urls": ["apiBase": Self.listedRegionBase ?? "https://eu.patient-api.glooko.com"]] }
            else if path.contains("sign_in") { Self.signIns += 1; if Self.rejectCredentials { status = 401 } else { headers["Set-Cookie"] = "_logbook-web_session=invented; Path=/; Secure" } }
            else if path == "/api/v2/users", Self.rejectCredentials { status = 401 }
            else if path == "/api/v2/users", Self.accountStatus != 200 { status = Self.accountStatus }
            else if path == "/api/v2/users" { payload = ["users": [["guid": Self.account, "email": "offline@example.test", "softDeleted": false]]] }
            else if path == "/api/v3/session/users" { payload = ["currentUser": ["glookoCode": "offline-patient"]] }
            else if path == "/api/v2/cgm/egvs" { payload = ["egvs": Array(Self.glucose.values)] }
            else if path == "/api/v3/graph/data" {
                let points = Self.glucoseGraphHidden ? [] : Self.glucose.values.map { ["timestamp": $0["displayTime"]!, "value": $0["glucoseValue"]!] }
                payload = ["series": ["cgmHigh": [], "cgmNormal": points, "cgmLow": []]]
            }
            else if path == "/api/v3/device/file/upload" {
                Self.glucoseWrites += 1
                if Self.failGlucoseWrite { Self.failGlucoseWrite = false; status = 500 }
                else if Self.rejectGlucoseFile { status = 400 }
                else {
                    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
                    let clock = DateFormatter(); clock.locale = Locale(identifier: "en_US_POSIX"); clock.timeZone = TimeZone(secondsFromGMT: 0); clock.dateFormat = "yyyy-MM-dd HH:mm"
                    for line in lines.dropFirst(2) {
                        let columns = line.split(separator: ",", omittingEmptySubsequences: false)
                        guard columns.count == 19, let instant = clock.date(from: String(columns[2])), let mgdl = Double(columns[4]) else { status = 400; break }
                        let timestamp = GlookoClient.isoTimestamp(instant)
                        if Self.glucose[timestamp] == nil {
                            Self.glucose[timestamp] = ["guid": UUID().uuidString, "displayTime": timestamp, "systemTime": timestamp,
                                "glucoseValue": Int((mgdl * 100).rounded()), "softDeleted": false]
                        }
                    }
                    if status == 200 { status = 204 }
                }
            }
            else if path == "/api/v2/foods", request.httpMethod == "PUT" {
                Self.writes += 1
                if Self.failWrite { Self.failWrite = false; status = 500 }
                else {
                    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    for food in object?["foods"] as? [[String: Any]] ?? [] { if let id = food["guid"] as? String { Self.foods[id] = food } }
                    status = 204
                }
            } else if path == "/api/v2/foods" {
                let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "lastUpdatedAt" }?.value
                let parser = ISO8601DateFormatter(); parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                Self.since = value.flatMap(parser.date(from:))
                payload = ["foods": Array(Self.foods.values)]
            } else if path == "/api/v2/meals" { status = 204 }
            else if path == "/api/v2/insulins", request.httpMethod == "PUT" {
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let batch = object?["insulins"] as? [[String: Any]] ?? []
                if let refused = Self.refusedInsulinUnits, batch.contains(where: { ($0["value"] as? NSNumber)?.doubleValue == refused }) { status = 500 }
                else if Self.refuseSharedBasal, batch.contains(where: { ($0["externalId"] as? String)?.range(of: #"^loop:basal:\d+$"#, options: .regularExpression) != nil }) { status = 500 }
                else { for entry in batch {
                    // Like Glooko, a soft-deleted GUID is never revived by a later live upsert.
                    guard let id = entry["guid"] as? String, (Self.insulins[id]?["softDeleted"] as? Int) != 1 else { continue }
                    Self.insulins[id] = entry
                }; status = 204 }
            } else if path == "/api/v2/insulins" { payload = ["insulins": Array(Self.insulins.values)] }
            else if path == "/api/v2/pumps" { payload = ["pumps": []] }
            else if path != "/api/v3/users/activities_and_event_data_sync/complete" { status = 500 }
            payload["lastPage"] = true; payload["lastUpdatedAt"] = GlookoClient.isoTimestamp(Date()); payload["lastGuid"] = "offline"
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: payload))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class RecordingHost: ServiceDelegate {
    var issued: [Alert] = []
    let hostIdentifier = "com.loopkit.GlookoServiceKitTests"
    let hostVersion = "1"
    func issueAlert(_ alert: Alert) async { issued.append(alert) }
    func retractAlert(identifier: Alert.Identifier) async {}
    func enactRemoteOverride(name: String, durationTime: TimeInterval?, remoteAddress: String) async throws {}
    func cancelRemoteOverride() async throws {}
    func deliverRemoteCarbs(amountInGrams: Double, absorptionTime: TimeInterval?, foodType: String?, startDate: Date?) async throws {}
    func deliverRemoteBolus(amountInUnits: Double, decisionId: UUID?) async throws {}
}
