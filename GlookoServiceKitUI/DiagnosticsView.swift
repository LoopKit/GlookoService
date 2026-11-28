import SwiftUI
import GlookoServiceKit

@MainActor final class DiagnosticsModel: ObservableObject {
    let service: GlookoService
    @Published var data: GlookoService.DiagnosticSnapshot
    @Published var snapshot: GlookoService.Snapshot
    @Published var checking = false
    init(service: GlookoService) { self.service = service; data = service.diagnostics; snapshot = service.snapshot }
    func refresh() { data = service.diagnostics; snapshot = service.snapshot }
    func check() {
        guard !checking else { return }
        checking = true
        Task { [weak self, service] in
            await service.checkGlookoNow()
            self?.refresh(); self?.checking = false
        }
    }
    func export(build: String) -> String {
        refresh()
        var lines = ["Loop → Glooko diagnostics", "Build: \(build)", "Region: \(service.options.region.rawValue)",
            "Generated: \(Date())",
            "Dose/settings queries drained: \(data.doseQueryDrained)/\(data.settingsQueryDrained)"]
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let report = data.state.lastInspection, let encoded = try? encoder.encode(report) {
            lines += ["Latest read-only verification (JSON):", String(decoding: encoded, as: UTF8.self)]
        }
        for error in [data.storageError, data.state.inspectionError, snapshot.status.lastError,
                      snapshot.status.carbError, snapshot.status.glucoseError].compactMap({ $0 }) {
            lines.append("Error: " + GlookoClient.redact(error))
        }
        lines += data.state.events.map { "\($0.date) [\($0.category)] \($0.message)" }
        lines += ["", GlookoLog.export(header: GlookoServiceCoordinator.environment)]
        return lines.joined(separator: "\n")
    }
}

struct DiagnosticsView: View {
    @StateObject private var model: DiagnosticsModel
    @Environment(\.dismiss) private var dismiss
    @State private var sharedReport: String?
    @State private var showingShare = false
    private let build: String
    private let refresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    init(service: GlookoService, build: String) { _model = StateObject(wrappedValue: DiagnosticsModel(service: service)); self.build = build }
    private func time(_ value: Date?) -> String {
        guard let value else { return LocalizedString("Not yet", comment: "Glooko settings: value when something hasn't happened yet") }
        return GlookoDates.precise(value)
    }
    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) { Text(title); Spacer(); Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing) }
    }
    var body: some View {
        NavigationView {
            Form {
                Section(footer: Text(LocalizedString("Reads back what Glooko has stored and compares it with what Loop sent. It doesn't send or change anything.", comment: "Glooko diagnostics: section footer"))) {
                    Button(model.checking || model.data.checking ? LocalizedString("Checking Glooko…", comment: "Glooko diagnostics: button title") : LocalizedString("Check Glooko now", comment: "Glooko diagnostics: button title")) { model.check() }
                        .disabled(model.checking || model.data.checking).accessibilityIdentifier("glooko-live-check")
                    if let report = model.data.state.lastInspection {
                        row(LocalizedString("Last check", comment: "Glooko diagnostics: row title"), time(report.checkedAt))
                        Group {
                            if report.insulinVerified { Label { Text(LocalizedString("All insulin sent by Loop matches Glooko.", comment: "Glooko diagnostics: explanatory text")) } icon: { Image(systemName: "checkmark.circle.fill").foregroundColor(.green) } }
                            else { GlookoWarning(text: LocalizedString("Some insulin entries don't match Glooko. See Insulin below.", comment: "Glooko diagnostics: warning")) }
                        }.accessibilityIdentifier("glooko-live-check-result")
                    }
                    if let error = model.data.state.inspectionError {
                        GlookoWarning(text: String(format: LocalizedString("The last check failed, so the results below are from the check before it. %@", comment: "Glooko diagnostics: warning when the latest Glooko check failed. The parameter is the error."), error))
                    }
                }
                Section(header: Text(LocalizedString("Insulin", comment: "Glooko diagnostics: section header")), footer: Text(LocalizedString("Boluses are sent 10 minutes after they finish and basal 15 minutes after each hour ends.", comment: "Glooko diagnostics: section footer"))) {
                    row(LocalizedString("Latest dose in Loop", comment: "Glooko diagnostics: row title"), time(model.data.latestSourceDose))
                    row(LocalizedString("Last received from Loop", comment: "Glooko diagnostics: row title"), time(model.data.state.lastDoseCallback))
                    row(LocalizedString("Loop history loaded", comment: "Glooko diagnostics: row title"), model.data.doseQueryDrained ? LocalizedString("Yes", comment: "Glooko diagnostics: value of a yes or no row") : LocalizedString("No", comment: "Glooko diagnostics: value of a yes or no row"))
                    row(LocalizedString("Basal ready through", comment: "Glooko diagnostics: row title"), time(model.snapshot.summary.committedThrough))
                    row(LocalizedString("Last sent", comment: "Glooko diagnostics: row title"), time(model.snapshot.status.lastUploadAt))
                    row(LocalizedString("Last confirmed", comment: "Glooko diagnostics: row title"), time(model.snapshot.status.lastConfirmedAt))
                    row(LocalizedString("Waiting to send", comment: "Glooko diagnostics: row title"), String(model.data.pendingDoses))
                    if let report = model.data.state.lastInspection {
                        row(LocalizedString("Matched in Glooko", comment: "Glooko diagnostics: row title"), String(report.insulinMatched))
                        row(LocalizedString("Missing in Glooko", comment: "Glooko diagnostics: row title"), String(report.insulinMissing))
                        row(LocalizedString("Different in Glooko", comment: "Glooko diagnostics: row title"), String(report.insulinMismatched))
                    }
                    if let error = model.snapshot.status.lastError { GlookoWarning(text: error) }
                }
                Section(header: Text(LocalizedString("Glucose", comment: "Glooko diagnostics: section header"))) {
                    row(LocalizedString("Last received from Loop", comment: "Glooko diagnostics: row title"), time(model.data.state.lastGlucoseCallback))
                    row(LocalizedString("Loop history loaded", comment: "Glooko diagnostics: row title"), model.data.glucoseQueryDrained ? LocalizedString("Yes", comment: "Glooko diagnostics: value of a yes or no row") : LocalizedString("No", comment: "Glooko diagnostics: value of a yes or no row"))
                    row(LocalizedString("Last confirmed", comment: "Glooko diagnostics: row title"), time(model.snapshot.status.lastGlucoseConfirmedAt))
                    row(LocalizedString("Waiting to confirm", comment: "Glooko diagnostics: row title"), String(model.data.pendingGlucose))
                    row(LocalizedString("Skipped (last 14 days)", comment: "Glooko diagnostics: row title"), String(model.data.skippedGlucose)).accessibilityIdentifier("glooko-glucose-skipped")
                    if let glucose = model.data.state.lastInspection?.glucose {
                        row(LocalizedString("Expected in Glooko", comment: "Glooko diagnostics: row title"), String(glucose.expected))
                        row(LocalizedString("Stored in Glooko", comment: "Glooko diagnostics: row title"), String(glucose.matchedStored))
                        row(LocalizedString("Shown on Glooko graphs", comment: "Glooko diagnostics: row title"), String(glucose.matchedGraphed))
                        row(LocalizedString("Duplicate minutes", comment: "Glooko diagnostics: row title"), String(glucose.duplicates))
                    }
                    if let error = model.snapshot.status.glucoseError { GlookoWarning(text: error) }
                }
                Section(header: Text(LocalizedString("Carbs and settings", comment: "Glooko diagnostics: section header"))) {
                    row(LocalizedString("Last carb confirmed", comment: "Glooko diagnostics: row title"), time(model.snapshot.status.lastCarbConfirmedAt))
                    row(LocalizedString("Carbs waiting to confirm", comment: "Glooko diagnostics: row title"), String(model.data.pendingCarbs))
                    row(LocalizedString("Last settings from Loop", comment: "Glooko diagnostics: row title"), time(model.data.state.lastSettingsCallback))
                    row(LocalizedString("Settings history loaded", comment: "Glooko diagnostics: row title"), model.data.settingsQueryDrained ? LocalizedString("Yes", comment: "Glooko diagnostics: value of a yes or no row") : LocalizedString("No", comment: "Glooko diagnostics: value of a yes or no row"))
                    if let error = model.snapshot.status.carbError { GlookoWarning(text: error) }
                }
                Section(header: Text(LocalizedString("Finding data in Glooko", comment: "Glooko diagnostics: section header"))) {
                    Text(LocalizedString("Open the Daily log for insulin and food entries. Glucose appears as Abbott/CSV data.", comment: "Glooko diagnostics: explanatory text"))
                    if let report = model.data.state.lastInspection { ForEach(report.reportWarnings, id: \.self) { GlookoWarning(text: $0) } }
                }
                Section(header: Text(LocalizedString("Recent activity", comment: "Glooko diagnostics: section header")), footer: Text(LocalizedString("Keeps the last 250 events for up to 48 hours. Requests record only the address, result, time taken and size, never their contents. The shared report also includes a detailed log of this session, with Glooko's answers to failed requests and email addresses masked.", comment: "Glooko diagnostics: section footer"))) {
                    if let error = model.data.storageError { GlookoWarning(text: error) }
                    if model.data.state.events.isEmpty { Text(LocalizedString("Activity will appear as Loop receives data or contacts Glooko.", comment: "Glooko diagnostics: explanatory text")).foregroundColor(.secondary) }
                    ForEach(model.data.state.events.reversed()) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(time(event.date)) · \(event.category)").font(.caption).foregroundColor(.secondary)
                            Text(event.message).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                Section(footer: Text(LocalizedString("The shared report includes health-data times, counts and errors. Check it before you share it.", comment: "Glooko diagnostics: section footer"))) {
                    Text(build).font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationTitle(LocalizedString("Diagnostics", comment: "Glooko diagnostics: screen title"))
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(LocalizedString("Done", comment: "Glooko diagnostics: button title")) { dismiss() }.accessibilityIdentifier("glooko-diagnostics-done")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { sharedReport = model.export(build: build); showingShare = true } label: {
                        Image(systemName: "square.and.arrow.up")
                    }.accessibilityLabel("Share diagnostics").accessibilityIdentifier("glooko-share-diagnostics")
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onReceive(refresh) { _ in model.refresh() }
        .sheet(isPresented: $showingShare) { DiagnosticShareSheet(report: sharedReport ?? "") }
    }
}

private struct DiagnosticShareSheet: UIViewControllerRepresentable {
    let report: String
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [report], applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
