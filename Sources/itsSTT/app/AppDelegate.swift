import AppKit
import Logging

enum AppAboutPanel {
    static func options(bundle: Bundle = .main) -> [NSApplication.AboutPanelOptionKey: Any] {
        let metadata = resolvedMetadata(bundle: bundle)
        return options(
            appName: metadata.appName,
            shortVersion: metadata.shortVersion,
            buildVersion: metadata.buildVersion
        )
    }

    static func options(
        appName: String,
        shortVersion: String,
        buildVersion: String
    ) -> [NSApplication.AboutPanelOptionKey: Any] {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: appName,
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

/// For alerts and for quitting. Both hold up their caller, and when that is a task or a main queue block,
/// nothing else on the main queue runs until they return. Quitting then waits for itself forever.
@MainActor
func performOnMainRunLoop(_ body: @escaping @MainActor () -> Void) {
    RunLoop.main.perform { MainActor.assumeIsolated(body) }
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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sttActor: SttActor?
    private var settingsWindowController: SettingsWindowController?
    private var statusItemController: StatusItemController?
    private var triggerMonitor: TriggerMonitor?
    private var permissionObserverTask: Task<Void, Never>?
    private var permissionRelaunchPromptShown = false
    private var latencyActivity: NSObjectProtocol?

    private let logger = Logger(label: "com.wixfi.stt.app")
    private let updater = AppUpdater(bundle: .main)

    func applicationDidFinishLaunching(_ notification: Notification) {
        logLaunch()
        observeSleep()
        // App Nap would slow the process down between captures.
        latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "A capture has to start the moment the trigger is pressed"
        )
        setupMainMenu()
        setupApplication()
        refreshPermissionState()
        presentSettingsIfNeededOnLaunch()
        startUpdater()
    }

    private func logLaunch() {
        let options = AppAboutPanel.options()
        let process = ProcessInfo.processInfo
        logger.info(
            "Launched itsSTT \(options[.applicationVersion] ?? "?") (\(options[.version] ?? "?")), pid \(process.processIdentifier), macOS \(process.operatingSystemVersionString), \(process.activeProcessorCount) cores, \(process.physicalMemory >> 30) GB"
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
    }

    /// Lets a transcription in progress reach the cursor before the app quits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let actor = sttActor else { return .terminateNow }
        stopTriggerMonitor()
        Task {
            await updater?.prepareToQuit()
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
        let settingsViewController = SettingsViewController(sttActor: actor, initialConfig: config, updater: updater)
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
            updater: updater,
            openSettings: { [weak self] in
                self?.openSettings()
            }
        )
        updater?.onStateChanged = { [weak self, weak settingsViewController] in
            settingsViewController?.renderUpdates()
            self?.statusItemController?.refreshUpdateItem()
        }
        updater?.waitForDictation = { await actor.waitUntilIdle() }
        startPermissionObserver(actor: actor)

        syncTriggerMonitor(with: config)

        Task {
            await actor.prepare()
        }
    }

    private func startUpdater() {
        guard let updater else {
            logger.info("Updates are disabled for this build")
            return
        }
        // An update restarts the app within a second, so the next run has to show that it happened.
        if updater.start(currentBuild: AppAboutPanel.options()[.version] as? String ?? "") {
            openSettings()
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu()
        let aboutItem = NSMenuItem(title: "About itsSTT", action: #selector(showAboutPanel(_:)), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        if updater != nil {
            let updatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
            updatesItem.target = self
            appMenu.addItem(updatesItem)
        }
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit itsSTT", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        for (title, item) in [
            ("Edit", NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")),
            ("Window", NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")),
        ] {
            let menu = NSMenu(title: title)
            menu.addItem(item)
            let menuItem = NSMenuItem()
            menuItem.submenu = menu
            mainMenu.addItem(menuItem)
        }

        NSApp.mainMenu = mainMenu
    }

    private func presentSettingsIfNeededOnLaunch() {
        guard let actor = sttActor else { return }
        Task { @MainActor [weak self, actor] in
            let permissions = await actor.currentPermissions
            let shouldShowReadyAfterPermissionRelaunch = AppLaunchBehavior.consumeReadyAfterPermissionRelaunch()
            if shouldShowReadyAfterPermissionRelaunch, permissions.allGranted {
                LaunchAtLogin.turnOnAfterPermissionRelaunch()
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
        openSettings()
        updater?.check()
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
                    performOnMainRunLoop { self?.presentPermissionRelaunchPrompt() }
                }
            }
        }
    }

    private func presentPermissionRelaunchPrompt() {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Restart to finish"
        alert.informativeText = "The shortcut works after itsSTT restarts."
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Later")
        alert.window.preventsApplicationTerminationWhenModal = false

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
}
