import SwiftUI
import Combine
import LoopKit
import LoopKitUI
import GlookoServiceKit

extension GlookoService: ServiceUI {
    public static var image: UIImage? {
        UIImage(named: "Glooko", in: Bundle(for: GlookoServiceCoordinator.self), compatibleWith: nil)
    }
    public static func setupViewController(colorPalette: LoopUIColorPalette, pluginHost: PluginHost, allowDebugFeatures: Bool) -> SetupUIResult<ServiceViewController, ServiceUI> {
        .userInteractionRequired(GlookoServiceCoordinator(service: nil, allowDebugFeatures: allowDebugFeatures))
    }
    public func settingsViewController(colorPalette: LoopUIColorPalette, allowDebugFeatures: Bool) -> ServiceViewController {
        GlookoServiceCoordinator(service: self, allowDebugFeatures: allowDebugFeatures)
    }
}

final class GlookoServiceCoordinator: UINavigationController, ServiceOnboarding, CompletionNotifying {
    weak var serviceOnboardingDelegate: ServiceOnboardingDelegate?
    weak var completionDelegate: CompletionDelegate?
    private var service: GlookoService?
    private var pendingService: GlookoService?
    private var signInCancelled = false
    private let allowDebugFeatures: Bool

    init(service: GlookoService?, allowDebugFeatures: Bool) {
        self.service = service
        self.allowDebugFeatures = allowDebugFeatures
        GlookoLog.info("screen", "Glooko \(service == nil ? "setup" : "settings") opened. \(Self.environment)")
        super.init(navigationBarClass: UINavigationBar.self, toolbarClass: UIToolbar.self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The plugin build, Loop version, iOS version and phone region, for the top of every shared log.
    static var environment: String {
        let loop = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let loopBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "GlookoService \(StatusView.build.replacingOccurrences(of: "\n", with: ", ")); Loop \(loop) (\(loopBuild)); iOS \(UIDevice.current.systemVersion); phone region \(Locale.current.region?.identifier ?? "none"), language \(Locale.preferredLanguages.first ?? "none")"
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        navigationBar.prefersLargeTitles = true
        setViewControllers([service?.isOnboarded == true ? statusController() : signInController(isSetup: true)], animated: false)
    }

    private func signInController(isSetup: Bool) -> UIViewController {
        let model = SignInModel(email: service?.email ?? "", askForStart: isSetup, options: service?.options)
        model.signIn = { [weak self, weak model] email, password, region, historyStart, remember, insulin, cellular, glucose in
            guard let self else { throw CancellationError() }
            self.signInCancelled = false
            let candidate = self.service ?? GlookoService()
            self.pendingService = candidate
            _ = try await candidate.signIn(email: email, password: password, region: region, historyStart: historyStart, rememberPassword: remember, insulinEnabled: insulin, allowCellular: cellular, glucoseEnabled: glucose)
            try Task.checkCancellation()
            guard !self.signInCancelled else { throw CancellationError() }
            model?.finished = true
            self.pendingService = nil
            if self.service == nil {
                self.service = candidate
                self.serviceOnboardingDelegate?.serviceOnboarding(didCreateService: candidate)
                self.serviceOnboardingDelegate?.serviceOnboarding(didOnboardService: candidate)
                self.completionDelegate?.completionNotifyingDidComplete(self)
            } else { self.setViewControllers([self.statusController()], animated: true) }
        }
        model.cancelled = { [weak self] in
            guard let self else { return }
            self.signInCancelled = true
            self.pendingService?.cancelSignIn()
            if self.service == nil { self.pendingService?.completeDelete() }
            self.pendingService = nil
            if isSetup { self.completionDelegate?.completionNotifyingDidComplete(self) }
            else { self.setViewControllers([self.statusController()], animated: true) }
        }
        let controller = UIHostingController(rootView: SignInView(model: model))
        controller.title = GlookoService.localizedTitle
        return controller
    }

    private func statusController() -> UIViewController {
        let model = StatusModel(service: service!, allowDebugFeatures: allowDebugFeatures)
        model.signInAgain = { [weak self] in
            guard let self else { return }
            self.setViewControllers([self.signInController(isSetup: false)], animated: true)
        }
        model.delete = { [weak self] erase in
            guard let self else { return }
            try self.service?.removeService(eraseLocalData: erase)
            self.completionDelegate?.completionNotifyingDidComplete(self)
        }
        model.done = { [weak self] in
            guard let self else { return }
            self.completionDelegate?.completionNotifyingDidComplete(self)
        }
        let controller = UIHostingController(rootView: StatusView(model: model))
        controller.title = GlookoService.localizedTitle
        return controller
    }
}

@MainActor final class SignInModel: ObservableObject {
    @Published var email: String
    @Published var password = ""
    @Published var region: GlookoRegion
    @Published var busy = false
    @Published var error: String?
    @Published var historyStart = Date()
    @Published var rememberPassword = false
    @Published var insulinEnabled = false
    @Published var glucoseEnabled = true
    @Published var allowCellular = false
    @Published var sharingLog = false
    /// Glooko's website for the region, offered after a refusal so the email and password can be checked there.
    @Published var website: URL?
    let askForStart: Bool
    var signIn: @MainActor (String, String, GlookoRegion, Date?, Bool, Bool, Bool, Bool) async throws -> Void = { _, _, _, _, _, _, _, _ in }
    var cancelled: () -> Void = {}
    private var task: Task<Void, Never>?
    var finished = false

    init(email: String, askForStart: Bool, options: GlookoService.Options?) {
        self.email = email; self.askForStart = askForStart
        region = options?.region ?? GlookoRegion.suggested(forRegionCode: Locale.current.region?.identifier)
        rememberPassword = options?.rememberPassword ?? false; insulinEnabled = options?.insulinEnabled ?? false
        allowCellular = options?.allowCellular ?? false; glucoseEnabled = options?.glucoseEnabled ?? true
    }

    func submit() {
        guard !busy else { return }
        busy = true; error = nil; website = nil
        finished = false
        let action = signIn
        let email = self.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = password
        let region = self.region
        let start = askForStart ? historyStart : nil
        let remember = rememberPassword, insulin = insulinEnabled, cellular = allowCellular, glucose = glucoseEnabled
        GlookoLog.info("screen", "Sign in tapped: region \(region.rawValue) (suggested for this phone: \(GlookoRegion.suggested(forRegionCode: Locale.current.region?.identifier).rawValue)), email \(GlookoLog.maskedEmail(self.email)), password \(GlookoLog.passwordFacts(secret)), first setup \(askForStart)")
        password = ""
        task = Task { [weak self] in
            do { try await action(email, secret, region, start, remember, insulin, cellular, glucose) }
            catch {
                if !Task.isCancelled {
                    GlookoLog.error("screen", "Sign-in screen shows: \(GlookoClient.redact(String(describing: error)))")
                    self?.error = String(describing: error)
                    switch error {
                    case GlookoError.credentialRejected(let status, _, _) where status != 429: self?.website = region.website
                    case GlookoError.listedInAnotherRegion: self?.website = region.website
                    default: break
                    }
                }
            }
            self?.busy = false
            self?.task = nil
        }
    }

    func cancel() {
        GlookoLog.info("screen", "Sign-in screen cancelled")
        task?.cancel(); task = nil; password = ""; busy = false
        cancelled()
    }
    func disappeared() {
        password = ""
        if busy && !finished { cancel() }
    }
}

struct SignInView: View {
    @ObservedObject var model: SignInModel
    var body: some View {
        Form {
            Section(header: Text(LocalizedString("Glooko account", comment: "Glooko settings: section header")), footer: Text(LocalizedString("Use the email address and password you sign in to Glooko with. Glooko keeps each region's accounts on separate servers, so choose the region your account was created in.", comment: "Glooko settings: section footer"))) {
                Picker(LocalizedString("Region", comment: "Glooko settings: picker title"), selection: $model.region) {
                    ForEach(GlookoRegion.allCases, id: \.self) { Text($0.localizedName).tag($0) }
                }.disabled(model.busy).accessibilityIdentifier("glooko-region")
                TextField(LocalizedString("Email", comment: "Glooko settings: text field placeholder"), text: $model.email).textContentType(.username).keyboardType(.emailAddress)
                    .autocapitalization(.none).disableAutocorrection(true).disabled(model.busy)
                    .accessibilityIdentifier("glooko-email")
                SecureField(LocalizedString("Password", comment: "Glooko settings: text field placeholder"), text: $model.password).textContentType(.password).disabled(model.busy)
                    .accessibilityIdentifier("glooko-password")
            }
            Section(footer: Text(LocalizedString("Loop normally keeps only your Glooko session, so you sign in again when it expires. If you save the password, it is kept in this iPhone's Keychain and used to sign in again for you.", comment: "Glooko settings: section footer"))) {
                Toggle(LocalizedString("Save password on this iPhone", comment: "Glooko settings: switch title"), isOn: $model.rememberPassword).disabled(model.busy)
                    .accessibilityIdentifier("glooko-remember-password")
            }
            Section(header: Text(LocalizedString("What to send", comment: "Glooko settings: section header")), footer: Text(LocalizedString("Carbs entered in Loop are always sent. Insulin appears in Glooko named by kind and insulin, such as ‘Automatic bolus · Novolog via Loop’. Glucose appears as Abbott/CSV data, even from a Dexcom. Simulator data is never sent, and nothing in Loop's therapy settings changes.", comment: "Glooko settings: section footer"))) {
                Toggle(LocalizedString("Insulin", comment: "Glooko settings: switch title"), isOn: $model.insulinEnabled).disabled(model.busy).accessibilityIdentifier("glooko-insulin-enabled")
                Toggle(LocalizedString("Glucose", comment: "Glooko settings: switch title"), isOn: $model.glucoseEnabled).disabled(model.busy).accessibilityIdentifier("glooko-glucose-enabled")
            }
            Section(footer: Text(LocalizedString("Without mobile data, Loop waits for Wi-Fi before sending.", comment: "Glooko settings: section footer"))) {
                Toggle(LocalizedString("Use mobile data", comment: "Glooko settings: switch title"), isOn: $model.allowCellular).disabled(model.busy)
            }
            if model.askForStart {
                Section(footer: Text(LocalizedString("Loop can send up to 7 days of history. If this account was connected before, sending carries on from where it stopped.", comment: "Glooko settings: section footer"))) {
                    DatePicker(LocalizedString("Send history from", comment: "Glooko settings: date picker title"), selection: $model.historyStart, in: Date().addingTimeInterval(-7 * 86400)...Date())
                        .disabled(model.busy).accessibilityIdentifier("glooko-history-start")
                }
            }
            if let error = model.error {
                Section(footer: Text(LocalizedString("The log shows each step of the sign-in and Glooko's answers. Email addresses are masked, and passwords are never included. Check it before you share it.", comment: "Glooko settings: footer below the button that shares the sign-in log"))) {
                    GlookoWarning(text: error)
                    if let website = model.website {
                        Link(String(format: LocalizedString("Open %@", comment: "Glooko settings: button that opens Glooko's website, such as my.glooko.com"), website.host ?? "Glooko"), destination: website)
                            .accessibilityIdentifier("glooko-open-website")
                    }
                    Button(LocalizedString("Share sign-in log", comment: "Glooko settings: button title")) { model.sharingLog = true }
                        .accessibilityIdentifier("glooko-share-sign-in-log")
                }
            }
            Section {
                Button(model.busy ? LocalizedString("Signing in…", comment: "Glooko settings: button title") : LocalizedString("Sign in", comment: "Glooko settings: button title")) { model.submit() }
                    .disabled(model.busy || model.email.isEmpty || model.password.isEmpty).accessibilityIdentifier("glooko-sign-in")
                Button(LocalizedString("Cancel", comment: "Glooko settings: button title"), role: .cancel) { model.cancel() }
            }
        }
        .onDisappear { model.disappeared() }
        .sheet(isPresented: $model.sharingLog) {
            GlookoShareSheet(text: GlookoLog.export(header: GlookoServiceCoordinator.environment))
        }
    }
}

struct GlookoShareSheet: UIViewControllerRepresentable {
    let text: String
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [text], applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// The one style for anything that needs the user's attention, so problems read the same on every screen.
struct GlookoWarning: View {
    let text: String
    var body: some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red) }
    }
}

@MainActor final class StatusModel: ObservableObject {
    let service: GlookoService
    let allowDebugFeatures: Bool
    @Published var snapshot: GlookoService.Snapshot
    @Published var options: GlookoService.Options
    @Published var uploading = false
    @Published var recoveryError: String?
    var signInAgain: () -> Void = {}
    var delete: (Bool) throws -> Void = { _ in }
    var done: () -> Void = {}
    private var subscription: AnyCancellable?
    private var task: Task<Void, Never>?

    init(service: GlookoService, allowDebugFeatures: Bool) {
        self.service = service; self.allowDebugFeatures = allowDebugFeatures
        snapshot = service.snapshot; options = service.options
        subscription = NotificationCenter.default.publisher(for: GlookoService.stateDidChange, object: service)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }
    }
    func refresh() { snapshot = service.snapshot; options = service.options }
    func configure(insulin: Bool? = nil, cellular: Bool? = nil, glucose: Bool? = nil) {
        service.configureUploads(insulin: insulin ?? options.insulinEnabled,
            cellular: cellular ?? options.allowCellular, glucose: glucose ?? options.glucoseEnabled); refresh()
    }
    func forgetPassword() {
        do { try service.stopRememberingPassword(); recoveryError = nil; refresh() }
        catch { recoveryError = String(format: LocalizedString("Couldn't forget the saved password: %@", comment: "Glooko settings: warning when the saved password can't be removed. The parameter is the error."), String(describing: error)) }
    }
    func remove(erase: Bool) {
        do { try delete(erase); recoveryError = nil }
        catch { recoveryError = String(format: LocalizedString("Couldn't finish deleting the service: %@", comment: "Glooko settings: warning when deleting the service fails. The parameter is the error."), String(describing: error)); refresh() }
    }
    func uploadNow() {
        guard !uploading else { return }
        uploading = true
        let service = service
        task = Task { [weak self] in
            await service.uploadIfNeeded(force: true)
            self?.refresh(); self?.uploading = false; self?.task = nil
        }
    }
}

struct StatusView: View {
    @ObservedObject var model: StatusModel
    @State private var confirmDelete = false
    @State private var confirmErase = false
    @State private var showDiagnostics = false
    static let build: String = {
        let bundle = Bundle(for: GlookoServiceCoordinator.self)
        guard let url = bundle.url(forResource: "GlookoBuild", withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let details = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let commit = details["commit"] as? String,
              let dirty = details["dirty"] as? Bool,
              let date = details["date"] as? Date else { return "Unavailable" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "d MMMM yyyy 'at' HH:mm:ss z"
        return commit + (dirty ? ".dirty" : "") + "\n" + formatter.string(from: date)
    }()
    private func text(_ date: Date?) -> String {
        guard let date else { return LocalizedString("Not yet", comment: "Glooko settings: value when something hasn't happened yet") }
        return GlookoDates.relative(date)
    }
    private var waiting: Int {
        (model.options.insulinEnabled ? model.snapshot.summary.pendingDoses : 0)
            + (model.options.glucoseEnabled ? model.snapshot.summary.pendingGlucose : 0) + model.snapshot.summary.pendingCarbs
    }
    private var problem: Bool {
        let status = model.snapshot.status
        return (model.options.insulinEnabled && status.lastError != nil) || (model.options.glucoseEnabled && status.glucoseError != nil)
            || status.carbError != nil || status.sourceReplayDetail != nil
    }
    private func delay(_ stream: GlookoSyncHealth.Stream) -> GlookoSyncHealth.Delay? {
        switch stream {
        case .insulin: guard model.options.insulinEnabled else { return nil }
        case .glucose: guard model.options.glucoseEnabled else { return nil }
        case .carbs: break
        }
        return model.snapshot.delays[stream]
    }
    private var delayed: Bool { GlookoSyncHealth.Stream.allCases.contains { delay($0) != nil } }
    private var health: (title: String, symbol: String, colour: Color) {
        if model.options.authenticationRequired != nil { return (LocalizedString("Sign in needed", comment: "Glooko settings: status header when the user must sign in again"), "exclamationmark.triangle.fill", .red) }
        if problem { return (LocalizedString("Some data can't be sent", comment: "Glooko settings: status header when a stream has an error"), "exclamationmark.triangle.fill", .red) }
        if delayed { return (LocalizedString("Sending is delayed", comment: "Glooko settings: status header when data has waited over an hour"), "clock.fill", .secondary) }
        if waiting > 0 { return (String(format: LocalizedString("%ld waiting to send", comment: "Glooko settings: status header. The parameter is the number of records waiting."), waiting), "clock.fill", .secondary) }
        return (LocalizedString("Up to date", comment: "Glooko settings: status header when nothing is waiting"), "checkmark.circle.fill", .green)
    }
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 3) {
                    (Text(Image(systemName: health.symbol)).foregroundColor(health.colour) + Text(" " + health.title))
                        .font(.headline).accessibilityLabel(health.title).accessibilityIdentifier("glooko-health")
                    Text(model.snapshot.email ?? LocalizedString("Not signed in", comment: "Glooko settings: shown instead of the account email when signed out")).font(.subheadline).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                if let reason = model.options.authenticationRequired {
                    Text(reason).foregroundColor(.secondary)
                    Button(LocalizedString("Sign in", comment: "Glooko settings: button title")) { model.signInAgain() }
                }
            }
            Section(header: Text(LocalizedString("Insulin", comment: "Glooko settings: section header")), footer: Text(model.options.insulinEnabled ? LocalizedString("Each bolus is one entry. Basal is sent as the total for each clock hour, 15 minutes after the hour ends; Glooko doesn't receive basal rates, temporary basals or suspensions. Changes made later in Loop update the same entries. Older entries may appear under ‘Insulet Omnipod System’. Doses you log in Loop are sent as manual entries. Insulin other apps saved to Apple Health is sent too, as device entries, so if one of those apps also sends to Glooko, that insulin appears twice.", comment: "Glooko settings: section footer") : LocalizedString("Turn on to send the insulin Loop records: pump delivery, doses you log, and insulin other apps saved to Apple Health.", comment: "Glooko settings: section footer"))) {
                Toggle(LocalizedString("Send insulin", comment: "Glooko settings: switch title"), isOn: Binding(get: { model.options.insulinEnabled }, set: { model.configure(insulin: $0) })).accessibilityIdentifier("glooko-insulin-enabled")
                if model.options.insulinEnabled {
                    row(LocalizedString("Pump", comment: "Glooko settings: row title"), model.snapshot.summary.sourceName ?? "Waiting for a pump").accessibilityIdentifier("glooko-pump-upload-source")
                    row(LocalizedString("Last confirmed", comment: "Glooko settings: row title"), text(model.snapshot.status.lastConfirmedAt))
                    row(LocalizedString("Basal sent through", comment: "Glooko settings: row title"), text(model.snapshot.status.uploadedThrough))
                    row(LocalizedString("Waiting to send", comment: "Glooko settings: row title"), String(model.snapshot.summary.pendingDoses)).accessibilityIdentifier("glooko-insulin-waiting")
                    row(LocalizedString("Entries in Glooko", comment: "Glooko settings: row title"), String(model.snapshot.summary.records)).accessibilityIdentifier("glooko-insulin-confirmed")
                    if let detail = model.snapshot.status.verificationDetail { lastSend(detail).accessibilityIdentifier("glooko-insulin-detail") }
                    if let waiting = model.snapshot.status.insulinWaiting {
                        Text(waiting).font(.footnote).foregroundColor(.secondary).accessibilityIdentifier("glooko-insulin-waiting-reason")
                    }
                    delayNote(.insulin)
                    if let error = model.snapshot.status.lastError { GlookoWarning(text: error).accessibilityIdentifier("glooko-error") }
                }
            }
            Section(header: Text(LocalizedString("Glucose", comment: "Glooko settings: section header")), footer: Text(LocalizedString("Sends readings from the CGM connected to Loop. Turn this off if something else already sends glucose to Glooko. Glooko labels these readings Abbott/CSV and rounds them to the minute.", comment: "Glooko settings: section footer"))) {
                Toggle(LocalizedString("Send glucose", comment: "Glooko settings: switch title"), isOn: Binding(get: { model.options.glucoseEnabled }, set: { model.configure(glucose: $0) }))
                    .accessibilityIdentifier("glooko-glucose-enabled")
                if model.options.glucoseEnabled {
                    row(LocalizedString("Last confirmed", comment: "Glooko settings: row title"), text(model.snapshot.status.lastGlucoseConfirmedAt))
                    row(LocalizedString("Readings sent through", comment: "Glooko settings: row title"), text(model.snapshot.status.glucoseThrough))
                    row(LocalizedString("Waiting to send", comment: "Glooko settings: row title"), String(model.snapshot.summary.pendingGlucose)).accessibilityIdentifier("glooko-glucose-waiting")
                    if let detail = model.snapshot.status.glucoseDetail { lastSend(detail) }
                    delayNote(.glucose)
                    if let error = model.snapshot.status.glucoseError { GlookoWarning(text: error) }
                }
            }
            Section(header: Text(LocalizedString("Carbs", comment: "Glooko settings: section header")), footer: Text(LocalizedString("Carbs entered in Loop are always sent, soon after you save them. Edits and deletions update the same Glooko food entry. Find them in Glooko's graphs and history; the Diet panel may stay empty.", comment: "Glooko settings: section footer"))) {
                row(LocalizedString("Last confirmed", comment: "Glooko settings: row title"), text(model.snapshot.status.lastCarbConfirmedAt))
                row(LocalizedString("Waiting to send", comment: "Glooko settings: row title"), String(model.snapshot.summary.pendingCarbs))
                if let detail = model.snapshot.status.carbDetail { lastSend(detail) }
                delayNote(.carbs)
                if let error = model.snapshot.status.carbError { GlookoWarning(text: error) }
                if let detail = model.snapshot.status.sourceReplayDetail { GlookoWarning(text: detail) }
            }
            Section(header: Text(LocalizedString("Sending", comment: "Glooko settings: section header")), footer: Text(LocalizedString("Loop sends new data every 15 minutes. Without mobile data, sending waits for Wi-Fi. Delays show here. Loop only alerts you if you need to sign in again, if Glooko keeps refusing some data, or if nothing has reached Glooko for a day.", comment: "Glooko settings: section footer"))) {
                Button(model.uploading ? LocalizedString("Sending…", comment: "Glooko settings: button title") : LocalizedString("Send now", comment: "Glooko settings: button title")) { model.uploadNow() }
                    .disabled(model.uploading).accessibilityIdentifier("glooko-upload-now")
                Toggle(LocalizedString("Use mobile data", comment: "Glooko settings: switch title"), isOn: Binding(get: { model.options.allowCellular }, set: { model.configure(cellular: $0) }))
                if model.allowDebugFeatures {
                    Button(LocalizedString("Send a test alert", comment: "Glooko settings: button title")) { model.service.sendTestAlert() }.accessibilityIdentifier("glooko-test-alert")
                }
            }
            Section(header: Text(LocalizedString("Account", comment: "Glooko settings: section header"))) {
                row(LocalizedString("Region", comment: "Glooko settings: row title"), model.options.region.localizedName)
                row(LocalizedString("Sending history from", comment: "Glooko settings: row title"), text(model.snapshot.summary.historyStart))
                row(LocalizedString("Password", comment: "Glooko settings: row title"), model.options.rememberPassword ? LocalizedString("Saved on this iPhone", comment: "Glooko settings: password row value") : LocalizedString("Not saved", comment: "Glooko settings: password row value"))
                if model.options.rememberPassword { Button(LocalizedString("Forget saved password", comment: "Glooko settings: button title")) { model.forgetPassword() } }
                Button(LocalizedString("Change account or sign-in options", comment: "Glooko settings: button title")) { model.signInAgain() }
            }
            Section(header: Text(LocalizedString("Help", comment: "Glooko settings: section header"))) {
                Button { showDiagnostics = true } label: {
                    Label(LocalizedString("Diagnostics and Glooko check", comment: "Glooko settings: button title"), systemImage: "stethoscope")
                }.accessibilityIdentifier("glooko-diagnostics")
                row(LocalizedString("Build", comment: "Glooko settings: row title"), Self.build).font(.footnote).accessibilityIdentifier("glooko-build")
            }
            if let error = model.recoveryError { Section { GlookoWarning(text: error) } }
            Section {
                Button(LocalizedString("Delete Glooko service", comment: "Glooko settings: button title"), role: .destructive) { confirmDelete = true }
            }
        }
        .onAppear { model.refresh() }
        .sheet(isPresented: $showDiagnostics) { DiagnosticsView(service: model.service, build: Self.build) }
        .toolbar { Button(LocalizedString("Done", comment: "Glooko settings: button title")) { model.done() } }
        .alert(LocalizedString("Delete the Glooko service?", comment: "Glooko settings: confirmation title"), isPresented: $confirmDelete) {
            Button(LocalizedString("Delete and keep local history", comment: "Glooko settings: button title"), role: .destructive) { model.remove(erase: false) }
            Button(LocalizedString("Delete and erase local data", comment: "Glooko settings: button title"), role: .destructive) { confirmErase = true }
            Button(LocalizedString("Cancel", comment: "Glooko settings: button title"), role: .cancel) {}
        } message: { Text(LocalizedString("Keeping local history lets you reconnect later without sending everything again. Data already in Glooko isn't affected either way.", comment: "Glooko settings: confirmation message")) }
        .alert(LocalizedString("Erase all local Glooko data?", comment: "Glooko settings: confirmation title"), isPresented: $confirmErase) {
            Button(LocalizedString("Delete and erase local data", comment: "Glooko settings: button title"), role: .destructive) { model.remove(erase: true) }
                .accessibilityIdentifier("glooko-erase-local-data")
            Button(LocalizedString("Cancel", comment: "Glooko settings: button title"), role: .cancel) {}
        } message: { Text(LocalizedString("This erases Loop's record of what was sent, its diagnostics and your saved Glooko sign-in. It can't be undone. Data in Glooko and in Loop isn't affected.", comment: "Glooko settings: confirmation message")) }
    }
    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) { Text(title); Spacer(); Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing) }
    }
    /// Delays are normal and lose nothing, so they read as information, not as a warning.
    @ViewBuilder private func delayNote(_ stream: GlookoSyncHealth.Stream) -> some View {
        switch delay(stream) {
        case .notSent(let since):
            Text(String(format: LocalizedString("Waiting to send since %@. Loop keeps trying, and nothing is lost.", comment: "Glooko settings: note when a stream has waited over an hour. The parameter is a time, or a date and time."), GlookoDates.since(since)))
                .font(.footnote).foregroundColor(.secondary).accessibilityIdentifier("glooko-delay-" + stream.rawValue)
        case .notConfirmed(let since):
            Text(String(format: LocalizedString("Glooko hasn't shown everything sent since %@ yet. Loop keeps checking, and nothing is lost.", comment: "Glooko settings: note when Glooko hasn't confirmed data for over an hour. The parameter is a time, or a date and time."), GlookoDates.since(since)))
                .font(.footnote).foregroundColor(.secondary).accessibilityIdentifier("glooko-delay-" + stream.rawValue)
        case nil: EmptyView()
        }
    }
    /// Service details describe the most recent batch, not the totals shown in the rows above them.
    private func lastSend(_ detail: String) -> some View { Text(String(format: LocalizedString("Last send: %@", comment: "Glooko settings: result of the latest batch. The parameter describes it, such as 4 of 4 insulin entries confirmed in Glooko."), detail)).font(.footnote).foregroundColor(.secondary) }
}

/// Dates follow the person's language and region.
enum GlookoDates {
    /// "Today at 10:42", or the date and time.
    static func relative(_ date: Date) -> String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; f.doesRelativeDateFormatting = true
        return f.string(from: date)
    }
    /// A time today, otherwise a short date and time, for use mid-sentence.
    static func since(_ date: Date) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(date) ? "jjmm" : "dMMMjjmm")
        return f.string(from: date)
    }
    /// Diagnostics show seconds.
    static func precise(_ date: Date) -> String {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("dMMMjjmmss")
        return f.string(from: date)
    }
}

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
