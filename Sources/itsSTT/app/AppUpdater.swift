import AppKit
import Logging
@preconcurrency import Sparkle

/// Where the app stands with its own updates. The menu and the settings window show exactly this.
enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate
    /// This run is the first one of a version the user asked for.
    case updated
    case downloading(String)
    /// Waits for the user to ask for it.
    case available(String)
    /// Downloaded and verified. It is installed when the app quits.
    case ready(String)
    case installing(String)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .installing: true
        default: false
        }
    }

    var failure: String? {
        if case .failed(let reason) = self { reason } else { nil }
    }

    /// Whether there is a version the user can install now.
    var canInstall: Bool {
        switch self {
        case .available, .ready: true
        default: false
        }
    }

    func statusText(currentVersion: String) -> String {
        switch self {
        case .idle: "Version \(currentVersion)"
        case .checking: "Checking…"
        case .upToDate: "Version \(currentVersion) is up to date"
        case .updated: "Updated to \(currentVersion)"
        case .downloading(let version): "Downloading \(version)…"
        case .available(let version): "Version \(version) is available"
        case .ready(let version): "Version \(version) is ready"
        case .installing(let version): "Installing \(version)…"
        case .failed: "The update did not work"
        }
    }

    /// `nil` while there is nothing to press.
    var actionTitle: String? {
        switch self {
        case .idle, .upToDate, .updated: "Check for updates"
        case .failed: "Try again"
        case .available: "Update"
        case .ready: "Restart to update"
        case .checking, .downloading, .installing: nil
        }
    }

    var menuTitle: String {
        switch self {
        case .idle, .upToDate, .updated, .failed: "Check for Updates…"
        case .checking: "Checking for Updates…"
        case .available(let version): "Update to \(version)"
        case .ready(let version): "Restart to Update to \(version)"
        case .downloading(let version): "Downloading \(version)…"
        case .installing(let version): "Installing \(version)…"
        }
    }
}

enum SparkleSupport {
    static func isEnabled(infoDictionary: [String: Any]) -> Bool {
        sanitized(infoDictionary["MacSTTEnableSparkle"]) == "YES"
            && sanitized(infoDictionary["SUFeedURL"]) != nil
            && sanitized(infoDictionary["SUPublicEDKey"]) != nil
    }

    private static func sanitized(_ value: Any?) -> String? {
        guard let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }

        return trimmed.contains("$(") ? nil : trimmed
    }
}

enum UpdateFeed {
    /// Newest build in the feed that runs on this macOS.
    static func newestBuild(in feed: Data, macOS: String) -> String? {
        let items = (try? XMLDocument(data: feed).nodes(forXPath: "//item")) ?? []
        return items
            .compactMap { $0 as? XMLElement }
            .filter { item in
                guard let minimum = text("sparkle:minimumSystemVersion", of: item) else { return true }
                return !isNewer(minimum, than: macOS)
            }
            .compactMap { text("sparkle:version", of: $0) }
            .max { isNewer($1, than: $0) }
    }

    static func isNewer(_ version: String, than other: String) -> Bool {
        SUStandardVersionComparator.default.compareVersion(version, toVersion: other) == .orderedDescending
    }

    static func newestBuild(at url: URL) async -> String? {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        guard let (feed, _) = try? await URLSession.shared.data(for: request) else { return nil }
        let macOS = ProcessInfo.processInfo.operatingSystemVersion
        return newestBuild(in: feed, macOS: "\(macOS.majorVersion).\(macOS.minorVersion).\(macOS.patchVersion)")
    }

    private static func text(_ name: String, of item: XMLElement) -> String? {
        item.elements(forName: name).first?.stringValue
    }
}

/// Carries "the user asked for this version" over the restart, so the next run can confirm it.
enum AppUpdateMarker {
    private static let key = "app.updatingToBuild"

    static func begin(build: String, defaults: UserDefaults = .standard) {
        defaults.set(build, forKey: key)
    }

    /// `nil` when the previous run did not restart for an update.
    static func consume(currentBuild: String, defaults: UserDefaults = .standard) -> UpdateState? {
        guard let build = defaults.string(forKey: key) else { return nil }
        defaults.removeObject(forKey: key)
        return UpdateFeed.isNewer(build, than: currentBuild) ? .failed("The update could not be installed.") : .updated
    }
}

/// Keeps the newest version downloaded and ready.
///
/// With automatic updates on, Sparkle stages the update and installs it when the app quits.
/// With automatic updates off, the app downloads it at launch and asks.
@MainActor
final class AppUpdater: NSObject {
    /// What the current check does with the update it finds.
    private enum Goal {
        /// Download it and leave it for the next quit.
        case stage
        /// Only tell that it exists.
        case announce
        /// Download it, then ask the user.
        case ask
        /// Download it if needed and restart into it.
        case install
        /// Drop the staged update.
        case discard
    }

    var onStateChanged: (() -> Void)?
    /// The question at launch would take the keyboard focus away from a dictation.
    var waitForDictation: (() async -> Void)?

    private(set) var state = UpdateState.idle {
        didSet {
            if state != oldValue { onStateChanged?() }
        }
    }

    var installsAutomatically: Bool {
        updater.automaticallyDownloadsUpdates
    }

    private static let stagedBuildKey = "app.stagedBuild"

    private let logger = Logger(label: "com.wixfi.stt.updates")
    private var updater: SPUUpdater!
    private var sessionObservation: NSKeyValueObservation?

    private var foundItem: SUAppcastItem?
    private var goal: Goal?
    private var queuedGoal: Goal?
    /// The user is asked once per run, at launch.
    private var hasAsked = false
    private var isStaging = false
    private var isDropping = false
    private var pendingAnswer: ((SPUUserUpdateChoice) -> Void)?
    private var failedChecks = 0
    private var retryTask: Task<Void, Never>?
    private var replacements = 0

    /// `nil` in builds without an update feed.
    init?(bundle: Bundle) {
        guard SparkleSupport.isEnabled(infoDictionary: bundle.infoDictionary ?? [:]) else { return nil }

        super.init()
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: self)
        // A goal that arrives during another session runs when that session ends.
        sessionObservation = updater.observe(\.sessionInProgress) { [weak self] _, _ in
            Task { @MainActor in self?.runQueuedGoal() }
        }
    }

    /// Returns whether this run has the result of an update to show.
    func start(currentBuild: String) -> Bool {
        let result = AppUpdateMarker.consume(currentBuild: currentBuild)
        if let result {
            logger.info("Restarted for an update: \(result)")
            state = result
        }

        do {
            try updater.start()
            logger.info("Automatic updates are \(installsAutomatically ? "on" : "off")")
            let stagedBuild = UserDefaults.standard.string(forKey: Self.stagedBuildKey)
            UserDefaults.standard.removeObject(forKey: Self.stagedBuildKey)
            if !installsAutomatically {
                run(.ask)
            } else if let stagedBuild, UpdateFeed.isNewer(stagedBuild, than: currentBuild) {
                // For example, the Mac shut down before the installer was done.
                logger.error("Build \(stagedBuild) was not installed when the app quit, installing it now")
                run(.install)
            } else {
                updater.checkForUpdatesInBackground()
            }
        } catch {
            logger.error("Updates are not available: \(error)")
            state = .failed(error.localizedDescription)
        }
        return result != nil
    }

    func check() {
        guard !state.isBusy else { return }
        state = .checking
        run(installsAutomatically ? .stage : .announce)
    }

    func install() {
        run(.install)
    }

    func setInstallsAutomatically(_ isOn: Bool) {
        updater.automaticallyDownloadsUpdates = isOn
        logger.info("Automatic updates turned \(isOn ? "on" : "off")")

        switch state {
        case .available where isOn, .checking where isOn:
            run(.stage)
        case .ready where !isOn:
            run(.discard)
        default:
            break
        }
    }

    /// A staged update is installed when the app quits, so one the user has not agreed to is dropped first.
    func prepareToQuit() async {
        for _ in 0..<60 where hasUnwantedUpdate {
            answer(.skip)
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private var hasUnwantedUpdate: Bool {
        guard !installsAutomatically, goal != .install else { return false }
        if case .ready = state { return true }
        return isStaging
    }

    private func run(_ goal: Goal) {
        queuedGoal = goal
        runQueuedGoal()
    }

    private func runQueuedGoal() {
        guard !isDropping, !updater.sessionInProgress, let goal = queuedGoal else { return }
        queuedGoal = nil
        self.goal = goal
        updater.checkForUpdates()
    }

    private func currentGoal() -> Goal {
        if let goal { return goal }
        // After a launch check that failed, the question is still open.
        let goal: Goal = installsAutomatically ? .stage : hasAsked ? .announce : .ask
        self.goal = goal
        return goal
    }

    /// Sparkle does not read the feed while an update is staged, so a newer version is looked up here.
    private func resumeStaged(_ item: SUAppcastItem, reply: @escaping (SPUUserUpdateChoice) -> Void) async {
        let goal = currentGoal()
        guard goal != .discard else {
            return drop(then: .announce, reply: reply)
        }

        if replacements < 5, let feedURL = updater.feedURL,
           let newest = await UpdateFeed.newestBuild(at: feedURL),
           UpdateFeed.isNewer(newest, than: item.versionString) {
            logger.info("Build \(newest) replaces the downloaded update \(item.displayVersionString)")
            replacements += 1
            return drop(then: goal, reply: reply)
        }

        replacements = 0
        switch goal {
        case .install:
            reply(.install)
        case .ask:
            isStaging = true
            ask(about: item) { [weak self] choice in
                if choice == .skip { self?.drop(then: .announce, reply: reply) } else { reply(choice) }
            }
        case .stage, .announce, .discard:
            stage(item)
            reply(.dismiss)
        }
    }

    /// Sparkle hides a version dropped this way until the next explicit check, so one always follows.
    private func drop(then next: Goal, reply: (SPUUserUpdateChoice) -> Void) {
        queuedGoal = next
        isDropping = true
        UserDefaults.standard.removeObject(forKey: Self.stagedBuildKey)
        state = .checking
        reply(.skip)
        Task {
            // The installer is another process. Until it is gone, a check would pick the same update up again.
            try? await Task.sleep(for: .seconds(1))
            isDropping = false
            runQueuedGoal()
        }
    }

    private func answer(_ choice: SPUUserUpdateChoice) {
        let reply = pendingAnswer
        pendingAnswer = nil
        reply?(choice)
    }

    private func ask(about item: SUAppcastItem, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        pendingAnswer = reply
        Task {
            await waitForDictation?()
            performOnMainRunLoop { self.presentQuestion(about: item) }
        }
    }

    private func presentQuestion(about item: SUAppcastItem) {
        guard pendingAnswer != nil else { return }
        hasAsked = true
        logger.info("Asking whether to install \(item.displayVersionString)")

        let prompt = UpdatePrompt(item: item)
        let wantsInstall = prompt.run()
        logger.info("Answer: \(wantsInstall ? "install" : "later"), automatic updates \(prompt.wantsAutomaticUpdates ? "on" : "off")")
        if prompt.wantsAutomaticUpdates {
            updater.automaticallyDownloadsUpdates = true
        }

        if wantsInstall {
            goal = .install
            answer(.install)
        } else if prompt.wantsAutomaticUpdates {
            goal = .stage
            stage(item)
            answer(.dismiss)
        } else {
            state = .available(item.displayVersionString)
            answer(.skip)
        }
    }

    /// The network is often not up yet when the app starts at login.
    private func retryLater() {
        let delay = Duration.seconds(30 * (1 << min(failedChecks, 9)))
        failedChecks += 1
        retryTask?.cancel()
        retryTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, case .failed = state, !updater.sessionInProgress else { return }
            updater.checkForUpdatesInBackground()
        }
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        foundItem = item
        logger.info("Update \(item.displayVersionString) found")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        hasAsked = true
        if state != .updated { state = .upToDate }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        state = .downloading(item.displayVersionString)
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        stage(item)
        return false
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        logger.info("Installing \(item.displayVersionString)")
        AppUpdateMarker.begin(build: item.versionString)
        state = .installing(item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        goal = nil
        isStaging = false

        switch (error as NSError?)?.code {
        case nil, Int(SUError.noUpdateError.rawValue):
            failedChecks = 0
        case Int(SUError.installationCanceledError.rawValue):
            logger.info("The update was cancelled")
            state = foundItem.map { .available($0.displayVersionString) } ?? .idle
        default:
            logger.error("Update failed: \(error!)")
            state = .failed(error!.localizedDescription)
            retryLater()
        }
    }

    private func stage(_ item: SUAppcastItem) {
        state = .ready(item.displayVersionString)
        guard installsAutomatically else {
            // Turned off while the update was downloading.
            queuedGoal = .discard
            return
        }
        UserDefaults.standard.set(item.versionString, forKey: Self.stagedBuildKey)
        logger.info("Update \(item.displayVersionString) is ready and will be installed when the app quits")
    }
}

extension AppUpdater: SPUUserDriver {
    func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state updateState: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        if updateState.stage == .installing {
            Task { await resumeStaged(appcastItem, reply: reply) }
            return
        }

        let goal = currentGoal()
        // Sparkle hands over a downloaded update when installing it needs a password. Only the user may start that.
        let needsPassword = updateState.stage == .downloaded && !updateState.userInitiated
        if goal == .announce || goal == .discard || needsPassword {
            state = .available(appcastItem.displayVersionString)
            reply(.dismiss)
        } else {
            reply(.install)
        }
    }

    func showDownloadDidStartExtractingUpdate() {
        isStaging = true
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard let item = foundItem else { return reply(.dismiss) }

        switch currentGoal() {
        case .install:
            reply(.install)
        case .ask:
            ask(about: item, reply: reply)
        case .stage, .announce, .discard:
            stage(item)
            reply(.dismiss)
        }
    }

    // The state comes from the updater delegate, so there is nothing else to show.
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
    func dismissUpdateInstallation() {}
}

/// Asked at launch when automatic updates are off and a new version has been downloaded.
@MainActor
private final class UpdatePrompt: NSObject {
    private let alert = NSAlert()
    private let releaseNotesURL: URL?

    var wantsAutomaticUpdates: Bool {
        alert.suppressionButton?.state == .on
    }

    init(item: SUAppcastItem) {
        releaseNotesURL = item.fullReleaseNotesURL ?? item.releaseNotesURL
        super.init()

        alert.messageText = "itsSTT \(item.displayVersionString) is ready"
        alert.informativeText = "The update takes a few seconds."
        alert.addButton(withTitle: "Restart to Update")
        alert.addButton(withTitle: "Later")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Update automatically"
        // Otherwise the question would keep the Mac from shutting down.
        alert.window.preventsApplicationTerminationWhenModal = false

        if releaseNotesURL != nil {
            let button = NSButton(title: "What’s New", target: self, action: #selector(openReleaseNotes))
            button.bezelStyle = .accessoryBarAction
            button.sizeToFit()
            // The alert centers its accessory. A wider container keeps the button in line with the text.
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 228, height: button.frame.height))
            container.addSubview(button)
            alert.accessoryView = container
        }
    }

    /// Returns whether the user wants to install now.
    func run() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func openReleaseNotes() {
        guard let releaseNotesURL else { return }
        NSWorkspace.shared.open(releaseNotesURL)
    }
}
