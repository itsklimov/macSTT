import AppKit
import Logging
@preconcurrency import Sparkle

enum AppAboutPanel {
    static func options(bundle: Bundle = .main) -> [NSApplication.AboutPanelOptionKey: Any] {
        let metadata = resolvedMetadata(bundle: bundle)
        return options(
            appName: metadata.appName,
            shortVersion: metadata.shortVersion,
            buildVersion: metadata.buildVersion,
            icon: resolvedIcon(bundle: bundle)
        )
    }

    static func options(
        appName: String,
        shortVersion: String,
        buildVersion: String,
        icon: NSImage = fallbackIcon()
    ) -> [NSApplication.AboutPanelOptionKey: Any] {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: appName,
            .applicationIcon: icon,
            .credits: credits(for: "Private, local speech-to-text for macOS.")
        ]

        if !shortVersion.isEmpty {
            options[.applicationVersion] = shortVersion
        }

        if !buildVersion.isEmpty {
            options[.version] = buildVersion
        }

        return options
    }

    private static func resolvedMetadata(bundle: Bundle) -> (appName: String, shortVersion: String, buildVersion: String) {
        let bundleAppName = sanitized(bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? sanitized(bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String)
        let bundleShortVersion = sanitized(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let bundleBuildVersion = sanitized(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)

        if let bundleShortVersion, let bundleBuildVersion {
            return (
                appName: bundleAppName ?? ProcessInfo.processInfo.processName,
                shortVersion: bundleShortVersion,
                buildVersion: bundleBuildVersion
            )
        }

        let projectFallback = projectMetadata()
        return (
            appName: bundleAppName ?? projectFallback.appName ?? ProcessInfo.processInfo.processName,
            shortVersion: bundleShortVersion ?? projectFallback.shortVersion ?? "",
            buildVersion: bundleBuildVersion ?? projectFallback.buildVersion ?? ""
        )
    }

    static func projectMetadata(from projectYAML: String) -> (appName: String?, shortVersion: String?, buildVersion: String?) {
        (
            extract(projectYAML, pattern: /PRODUCT_NAME:\s*"([^"]+)"/),
            extract(projectYAML, pattern: /MARKETING_VERSION:\s*"([^"]+)"/),
            extract(projectYAML, pattern: /CURRENT_PROJECT_VERSION:\s*"([^"]+)"/)
        )
    }

    private static func projectMetadata() -> (appName: String?, shortVersion: String?, buildVersion: String?) {
        guard let projectYAML = loadProjectYAML() else {
            return (nil, nil, nil)
        }

        return projectMetadata(from: projectYAML)
    }

    private static func loadProjectYAML() -> String? {
        guard let projectRootURL else {
            return nil
        }

        let candidateURL = projectRootURL.appendingPathComponent("project.yml")
        return try? String(contentsOf: candidateURL, encoding: .utf8)
    }

    private static func extract(_ string: String, pattern: Regex<(Substring, Substring)>) -> String? {
        guard let match = string.firstMatch(of: pattern) else { return nil }
        return String(match.1)
    }

    private static func sanitized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.contains("$(") ? nil : trimmed
    }

    private static func resolvedIcon(bundle: Bundle) -> NSImage {
        if let applicationIcon = bundleIcon(bundle: bundle) {
            return applicationIcon
        }

        if let projectIcon = projectIcon() {
            return projectIcon
        }

        return fallbackIcon()
    }

    private static func credits(for text: String) -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        paragraphStyle.lineSpacing = 2

        return NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraphStyle
            ]
        )
    }

    private static func bundleIcon(bundle: Bundle) -> NSImage? {
        guard bundle.bundleURL.pathExtension == "app" else {
            return nil
        }

        let icon = NSWorkspace.shared.icon(forFile: bundle.bundlePath)
        guard icon.isValid else {
            return nil
        }
        return icon
    }

    private static func projectIcon() -> NSImage? {
        guard let iconURL = projectIconAssetURL() else {
            return nil
        }

        return NSImage(contentsOf: iconURL)
    }

    static func projectIconAssetURL(
        fileManager: FileManager = .default,
        projectRootURL: URL? = projectRootURL
    ) -> URL? {
        guard let projectRootURL else {
            return nil
        }

        let appIconSetURL = projectRootURL
            .appendingPathComponent("Sources/macSTT/Assets.xcassets")
            .appendingPathComponent("AppIcon.appiconset")

        guard
            let assetURLs = try? fileManager.contentsOfDirectory(
                at: appIconSetURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else {
            return nil
        }

        return assetURLs
            .filter { $0.pathExtension.lowercased() == "png" }
            .max { projectIconSortKey(for: $0) < projectIconSortKey(for: $1) }
    }

    private static func projectIconSortKey(for url: URL) -> (Int, Int, String) {
        let fileName = url.deletingPathExtension().lastPathComponent.lowercased()
        let scale = fileName.contains("@2x") ? 2 : 1
        let logicalSize = fileName.firstMatch(of: /(\d+)x(\d+)/).flatMap { match in
            Int(match.1)
        } ?? 0

        return (logicalSize * scale, logicalSize, fileName)
    }

    private static var projectRootURL: URL? {
        let executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        var directoryURL = executableURL.deletingLastPathComponent()

        for _ in 0..<6 {
            let candidateURL = directoryURL.appendingPathComponent("project.yml")
            if FileManager.default.fileExists(atPath: candidateURL.path) {
                return directoryURL
            }
            directoryURL.deleteLastPathComponent()
        }

        let currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let candidateURL = currentDirectoryURL.appendingPathComponent("project.yml")
        guard FileManager.default.fileExists(atPath: candidateURL.path) else {
            return nil
        }

        return currentDirectoryURL
    }

    private static func fallbackIcon() -> NSImage {
        let size = NSSize(width: 128, height: 128)
        let image = NSImage(size: size, flipped: false) { rect in
            let insetRect = rect.insetBy(dx: 10, dy: 10)
            let backgroundPath = NSBezierPath(roundedRect: insetRect, xRadius: 28, yRadius: 28)
            NSColor.windowBackgroundColor.setFill()
            backgroundPath.fill()

            NSColor.separatorColor.withAlphaComponent(0.35).setStroke()
            backgroundPath.lineWidth = 1
            backgroundPath.stroke()

            guard let symbol = NSImage(
                systemSymbolName: "waveform.badge.mic",
                accessibilityDescription: nil
            )?.withSymbolConfiguration(.init(pointSize: 44, weight: .regular)) else {
                return true
            }

            let symbolSize = symbol.size
            let symbolRect = NSRect(
                x: rect.midX - symbolSize.width / 2,
                y: rect.midY - symbolSize.height / 2,
                width: symbolSize.width,
                height: symbolSize.height
            )

            NSColor.labelColor.set()
            symbol.draw(in: symbolRect)
            return true
        }
        image.isTemplate = false
        return image
    }
}

enum AppLaunchBehavior {
    private static let showReadyAfterPermissionRelaunchKey = "app.showReadyAfterPermissionRelaunch"

    static func shouldOpenSettingsOnLaunch(
        for permissions: PermissionSnapshot,
        shouldShowReadyAfterPermissionRelaunch: Bool
    ) -> Bool {
        shouldShowReadyAfterPermissionRelaunch || permissions.requiresAttention
    }

    static func markReadyAfterPermissionRelaunch(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: showReadyAfterPermissionRelaunchKey)
    }

    static func consumeReadyAfterPermissionRelaunch(defaults: UserDefaults = .standard) -> Bool {
        let shouldShow = defaults.bool(forKey: showReadyAfterPermissionRelaunchKey)
        defaults.removeObject(forKey: showReadyAfterPermissionRelaunchKey)
        return shouldShow
    }
}

enum AppPermissionRelaunchPrompt {
    static func shouldPrompt(
        previous: PermissionSnapshot,
        current: PermissionSnapshot,
        hasAlreadyPrompted: Bool
    ) -> Bool {
        !hasAlreadyPrompted &&
        !previous.allGranted &&
        current.allGranted
    }
}

enum AppRelauncher {
    static func relaunchScript(bundlePath: String, processIdentifier: Int32) -> String {
        """
        while /bin/kill -0 \(processIdentifier) 2>/dev/null; do /bin/sleep 0.1; done
        /usr/bin/open -n \(shellQuoted(bundlePath))
        """
    }

    @MainActor
    static func relaunch(
        bundleURL: URL = Bundle.main.bundleURL,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        launchProcess: (URL, [String]) throws -> Void = { executableURL, arguments in
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            try process.run()
        },
        terminate: () -> Void = { NSApp.terminate(nil) }
    ) throws {
        let script = relaunchScript(
            bundlePath: bundleURL.path,
            processIdentifier: processIdentifier
        )
        try launchProcess(URL(fileURLWithPath: "/bin/sh"), ["-c", script])
        terminate()
    }

    private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

/// Remembers that a run is in progress, so a crash or a kill shows up in the log of the next one.
enum AppRunMarker {
    private static let key = "app.unfinishedRun"

    /// Returns the previous run when it never reached `end`.
    static func begin(defaults: UserDefaults = .standard, now: Date = Date()) -> String? {
        let unfinishedRun = defaults.string(forKey: key)
        defaults.set("started \(now.ISO8601Format()), pid \(ProcessInfo.processInfo.processIdentifier)", forKey: key)
        return unfinishedRun
    }

    static func end(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

enum AppActivationPolicy {
    @MainActor
    static func target(settingsWindowVisible: Bool, sparkleUpdateSessionActive: Bool) -> NSApplication.ActivationPolicy {
        (settingsWindowVisible || sparkleUpdateSessionActive) ? .regular : .accessory
    }
}

enum SparkleSupport {
    static func isEnabled(bundle: Bundle = .main) -> Bool {
        isEnabled(infoDictionary: bundle.infoDictionary ?? [:])
    }

    static func isEnabled(infoDictionary: [String: Any]) -> Bool {
        guard
            sanitized(infoDictionary["MacSTTEnableSparkle"] as? String) == "YES",
            sanitized(infoDictionary["SUFeedURL"] as? String) != nil,
            sanitized(infoDictionary["SUPublicEDKey"] as? String) != nil
        else {
            return false
        }

        return true
    }

    @MainActor
    static func makeUpdaterController(
        bundle: Bundle = .main,
        updaterDelegate: SPUUpdaterDelegate? = nil,
        userDriverDelegate: SPUStandardUserDriverDelegate? = nil
    ) -> SPUStandardUpdaterController? {
        guard isEnabled(bundle: bundle) else {
            return nil
        }

        return SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: updaterDelegate,
            userDriverDelegate: userDriverDelegate
        )
    }

    @MainActor
    static func performInitialUpdateCheckIfNeeded(_ updaterController: SPUStandardUpdaterController?) {
        guard
            let updaterController,
            shouldPerformInitialUpdateCheck(automaticallyChecksForUpdates: updaterController.updater.automaticallyChecksForUpdates)
        else {
            return
        }

        updaterController.updater.checkForUpdatesInBackground()
    }

    static func shouldPerformInitialUpdateCheck(automaticallyChecksForUpdates: Bool) -> Bool {
        automaticallyChecksForUpdates
    }

    private static func sanitized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }

        return trimmed.contains("$(") ? nil : trimmed
    }
}

final class SparkleUserDriverDelegateProxy: NSObject, SPUStandardUserDriverDelegate {
    private weak var appDelegate: AppDelegate?

    init(appDelegate: AppDelegate) {
        self.appDelegate = appDelegate
    }

    var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard handleShowingUpdate else { return }

        Task { @MainActor [weak appDelegate] in
            appDelegate?.handleSparkleWillShowUpdate(update)
        }
    }

    func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor [weak appDelegate] in
            appDelegate?.handleSparkleDidFinishUpdateSession()
        }
    }
}

private final class SparkleLog: NSObject, SPUUpdaterDelegate {
    private let logger = Logger(label: "com.wixfi.stt.updates")

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        logger.info("Update \(item.displayVersionString) found")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        logger.info("Installing update \(item.displayVersionString)")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        // Sparkle also reports "already up to date" here.
        guard (error as NSError).code != Int(SUError.noUpdateError.rawValue) else { return }
        logger.error("Update failed: \(error)")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sttActor: SttActor?
    private var settingsWindowController: SettingsWindowController?
    private var statusItemController: StatusItemController?
    private var triggerMonitor: TriggerMonitor?
    private var permissionObserverTask: Task<Void, Never>?
    private var permissionRelaunchPromptShown = false
    private var sparkleUpdateSessionActive = false
    private var latencyActivity: NSObjectProtocol?

    private let logger = Logger(label: "com.wixfi.stt.app")
    private let sparkleLog = SparkleLog()
    private lazy var sparkleUserDriverDelegate = SparkleUserDriverDelegateProxy(appDelegate: self)
    private lazy var updaterController = SparkleSupport.makeUpdaterController(
        updaterDelegate: sparkleLog,
        userDriverDelegate: sparkleUserDriverDelegate
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        logLaunch()
        observeSleep()
        // App Nap would slow the process down between captures.
        latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "A capture has to start the moment the trigger is pressed"
        )
        SparkleSupport.performInitialUpdateCheckIfNeeded(updaterController)
        setupMainMenu()
        setupApplication()
        refreshPermissionState()
        presentSettingsIfNeededOnLaunch()

        logger.info("Sparkle updater \(self.updaterController == nil ? "disabled" : "enabled") for this build")
    }

    private func logLaunch() {
        let options = AppAboutPanel.options()
        let process = ProcessInfo.processInfo
        logger.info(
            "Launched macSTT \(options[.applicationVersion] ?? "?") (\(options[.version] ?? "?")), pid \(process.processIdentifier), macOS \(process.operatingSystemVersionString), \(process.activeProcessorCount) cores, \(process.physicalMemory >> 30) GB"
        )
        if let unfinishedRun = AppRunMarker.begin() {
            logger.error("The previous run did not quit normally: \(unfinishedRun)")
        }
    }

    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(workspaceWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(workspaceDidWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func workspaceWillSleep() {
        logger.info("Mac is going to sleep")
    }

    @objc private func workspaceDidWake() {
        logger.info("Mac woke up")
        guard let actor = sttActor else { return }
        Task { await actor.handleWake() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshPermissionState()
        syncTriggerMonitor(with: SttConfig.load())
        statusItemController?.refreshLaunchAtLoginState()
    }

    /// Lets a transcription in progress reach the cursor before the app quits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let actor = sttActor else { return .terminateNow }
        stopTriggerMonitor()
        Task {
            await actor.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionObserverTask?.cancel()
        permissionObserverTask = nil
        statusItemController?.shutdown()
        AppRunMarker.end()
        logger.info("Quit")
        LogFile.shared.flush()
    }

    private func setupApplication() {
        let config = SttConfig.load()
        let actor = SttActor(language: config.language)
        let settingsViewController = SettingsViewController(sttActor: actor, initialConfig: config)
        settingsViewController.onConfigChanged = { [weak self] config in
            self?.handleSttConfigChange(config)
        }
        settingsViewController.onRecordingChanged = { [weak self] recording in
            self?.triggerMonitor?.setEnabled(!recording)
        }

        sttActor = actor
        settingsWindowController = SettingsWindowController(contentViewController: settingsViewController)
        statusItemController = StatusItemController(
            sttActor: actor,
            openSettings: { [weak self] in
                self?.openSettings()
            }
        )
        startPermissionObserver(actor: actor)

        syncTriggerMonitor(with: config)

        Task {
            await actor.prepare()
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        let aboutItem = NSMenuItem(title: "About macSTT", action: #selector(showAboutPanel(_:)), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        if updaterController != nil {
            let updatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
            updatesItem.target = self
            appMenu.addItem(updatesItem)
        }
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit macSTT", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        NSApp.mainMenu = mainMenu
    }

    private func presentSettingsIfNeededOnLaunch() {
        guard let actor = sttActor else { return }
        Task { @MainActor [weak self, actor] in
            let permissions = await actor.currentPermissions
            let shouldShowReadyAfterPermissionRelaunch = AppLaunchBehavior.consumeReadyAfterPermissionRelaunch()
            if shouldShowReadyAfterPermissionRelaunch, permissions.allGranted {
                self?.statusItemController?.enableLaunchAtLoginAfterPermissionRelaunchIfNeeded()
            }
            guard AppLaunchBehavior.shouldOpenSettingsOnLaunch(
                for: permissions,
                shouldShowReadyAfterPermissionRelaunch: shouldShowReadyAfterPermissionRelaunch
            ) else { return }
            self?.openSettings()
        }
    }

    private func refreshPermissionState() {
        guard let actor = sttActor else { return }
        Task {
            await actor.refreshPermissionState()
        }
    }

    @objc private func openSettings() {
        settingsWindowController?.open()
        refreshPermissionState()
    }

    @objc private func showAboutPanel(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: AppAboutPanel.options())
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        updaterController?.checkForUpdates(sender)
    }

    private func syncTriggerMonitor(with config: SttConfig) {
        if let triggerMonitor {
            triggerMonitor.update(triggers: config.triggers)
            triggerMonitor.setEnabled(true)
            _ = triggerMonitor.start()
            return
        }

        guard let actor = sttActor else { return }

        let monitor = TriggerMonitor(triggers: config.triggers) { [weak self, actor] pressedAt in
            actor.handleTrigger(pressedAt: pressedAt) {
                Task { @MainActor in self?.openSettings() }
            }
        }
        _ = monitor.start()
        triggerMonitor = monitor
    }

    private func startPermissionObserver(actor: SttActor) {
        permissionObserverTask?.cancel()
        permissionObserverTask = Task { @MainActor [weak self, actor] in
            var previousPermissions = await actor.currentPermissions

            for await permissions in await actor.permissionUpdates() {
                guard !Task.isCancelled else { break }
                let shouldPromptForRelaunch = AppPermissionRelaunchPrompt.shouldPrompt(
                    previous: previousPermissions,
                    current: permissions,
                    hasAlreadyPrompted: self?.permissionRelaunchPromptShown == true
                )
                previousPermissions = permissions

                self?.syncTriggerMonitor(with: SttConfig.load())
                if shouldPromptForRelaunch {
                    self?.permissionRelaunchPromptShown = true
                    self?.presentPermissionRelaunchPrompt()
                }
            }
        }
    }

    private func presentPermissionRelaunchPrompt() {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Restart macSTT?"
        alert.informativeText = "macOS applies Accessibility changes to global shortcuts after the app restarts."
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Later")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            AppLaunchBehavior.markReadyAfterPermissionRelaunch()
            try AppRelauncher.relaunch()
        } catch {
            logger.error("Failed to relaunch after permission grant: \(error)")
        }
    }

    /// The monitor is kept, because its callback can still be running on the trigger thread.
    private func stopTriggerMonitor() {
        triggerMonitor?.setEnabled(false)
        triggerMonitor?.stop()
    }

    private func handleSttConfigChange(_ config: SttConfig) {
        syncTriggerMonitor(with: config)
        guard let actor = sttActor else { return }
        Task { [weak self] in
            do {
                try await actor.switchLanguage(config.language)
            } catch {
                self?.logger.error("Failed to switch STT language: \(error)")
            }
        }
    }

    fileprivate func handleSparkleWillShowUpdate(_ update: SUAppcastItem) {
        sparkleUpdateSessionActive = true
        syncActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
        logger.info("Presenting Sparkle update \(update.displayVersionString)")
    }

    fileprivate func handleSparkleDidFinishUpdateSession() {
        sparkleUpdateSessionActive = false
        syncActivationPolicy()
    }

    private func syncActivationPolicy() {
        let targetPolicy = AppActivationPolicy.target(
            settingsWindowVisible: settingsWindowController?.isVisible == true,
            sparkleUpdateSessionActive: sparkleUpdateSessionActive
        )
        guard NSApp.activationPolicy() != targetPolicy else { return }
        NSApp.setActivationPolicy(targetPolicy)
    }
}
