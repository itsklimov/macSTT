import AppKit
import ServiceManagement
import Testing
@testable import itsSTT

private func withIsolatedDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
    let suiteName = "itsSTTAppTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    defer {
        defaults.removePersistentDomain(forName: suiteName)
    }
    try body(defaults)
}

@Test @MainActor func appDelegateUsesMenuBarLifecycleDefaults() {
    let delegate = AppDelegate()

    #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared) == false)
    #expect(delegate.applicationSupportsSecureRestorableState(NSApplication.shared) == true)
}

@Test func appAboutPanelShowsTaglineAndVersionMetadata() {
    let options = AppAboutPanel.options(
        appName: "itsSTT",
        shortVersion: "0.0.14",
        buildVersion: "14"
    )

    #expect(options[.applicationName] as? String == "itsSTT")
    #expect(options[.applicationVersion] as? String == "0.0.14")
    #expect(options[.version] as? String == "14")
    #expect((options[.credits] as? NSAttributedString)?.string == "Private, local speech-to-text for macOS.")
}

@Test func appAboutPanelFallsBackToProjectMetadataForDevRuns() {
    let projectYAML = """
    PRODUCT_NAME: "itsSTT"
    MARKETING_VERSION: "0.0.14"
    CURRENT_PROJECT_VERSION: "14"
    """

    let metadata = AppAboutPanel.projectMetadata(from: projectYAML)
    #expect(metadata.appName == "itsSTT")
    #expect(metadata.shortVersion == "0.0.14")
    #expect(metadata.buildVersion == "14")
}

@Test func appLaunchBehaviorOpensSettingsWhenPermissionsAreMissing() {
    #expect(
        AppLaunchBehavior.shouldOpenSettingsOnLaunch(
            for: PermissionSnapshot(microphone: .granted, accessibility: .granted),
            shouldShowReadyAfterPermissionRelaunch: false
        ) == false
    )
    #expect(
        AppLaunchBehavior.shouldOpenSettingsOnLaunch(
            for: PermissionSnapshot(microphone: .notDetermined, accessibility: .granted),
            shouldShowReadyAfterPermissionRelaunch: false
        ) == true
    )
    #expect(
        AppLaunchBehavior.shouldOpenSettingsOnLaunch(
            for: PermissionSnapshot(microphone: .granted, accessibility: .denied),
            shouldShowReadyAfterPermissionRelaunch: false
        ) == true
    )
    #expect(
        AppLaunchBehavior.shouldOpenSettingsOnLaunch(
            for: PermissionSnapshot(microphone: .granted, accessibility: .granted),
            shouldShowReadyAfterPermissionRelaunch: true
        ) == true
    )
}

@Test func appLaunchBehaviorConsumesReadyAfterPermissionRelaunchFlag() {
    withIsolatedDefaults { defaults in
        #expect(AppLaunchBehavior.consumeReadyAfterPermissionRelaunch(defaults: defaults) == false)

        AppLaunchBehavior.markReadyAfterPermissionRelaunch(defaults: defaults)

        #expect(AppLaunchBehavior.consumeReadyAfterPermissionRelaunch(defaults: defaults) == true)
        #expect(AppLaunchBehavior.consumeReadyAfterPermissionRelaunch(defaults: defaults) == false)
    }
}

@Test @MainActor func launchAtLoginTurnsOnOnlyWhenItIsNotRegistered() {
    #expect(LaunchAtLogin.shouldRegisterAfterPermissionRelaunch(isAppBundle: true, status: .notRegistered))
    #expect(!LaunchAtLogin.shouldRegisterAfterPermissionRelaunch(isAppBundle: false, status: .notRegistered))
    #expect(!LaunchAtLogin.shouldRegisterAfterPermissionRelaunch(isAppBundle: true, status: .enabled))
    #expect(!LaunchAtLogin.shouldRegisterAfterPermissionRelaunch(isAppBundle: true, status: .requiresApproval))
}

@Test func permissionRelaunchPromptAppearsWhenVisiblePermissionsBecomeReady() {
    #expect(
        AppPermissionRelaunchPrompt.shouldPrompt(
            previous: PermissionSnapshot(microphone: .granted, accessibility: .notDetermined),
            current: PermissionSnapshot(microphone: .granted, accessibility: .granted),
            hasAlreadyPrompted: false
        ) == true
    )
    #expect(
        AppPermissionRelaunchPrompt.shouldPrompt(
            previous: PermissionSnapshot(microphone: .granted, accessibility: .granted),
            current: PermissionSnapshot(microphone: .granted, accessibility: .granted),
            hasAlreadyPrompted: false
        ) == false
    )
    #expect(
        AppPermissionRelaunchPrompt.shouldPrompt(
            previous: PermissionSnapshot(microphone: .granted, accessibility: .notDetermined),
            current: PermissionSnapshot(microphone: .granted, accessibility: .granted),
            hasAlreadyPrompted: true
        ) == false
    )
}

@Test func appRelauncherBuildsWaitAndOpenScript() {
    let script = AppRelauncher.relaunchScript(
        bundlePath: "/Applications/mac'STT.app",
        processIdentifier: 1234
    )

    #expect(script.contains("/bin/kill -0 1234"))
    #expect(script.contains("/usr/bin/open -n '/Applications/mac'\\''STT.app'"))
}

@Test @MainActor func settingsWindowUsesFixedWidth() {
    let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 460))
    let screenFrame = NSRect(x: 0, y: 0, width: 1600, height: 1000)

    let windowFrame = SettingsWindowController.initialWindowFrame(
        for: contentView,
        screenVisibleFrame: screenFrame
    )

    #expect(windowFrame.width == 400)
    #expect(windowFrame.width == SettingsWindowController.fixedWindowWidth)
}

@Test func sparkleSupportStaysDisabledWithoutOfficialBuildSettings() {
    #expect(
        SparkleSupport.isEnabled(
            infoDictionary: [
                "MacSTTEnableSparkle": "NO",
                "SUFeedURL": "https://example.com/appcast.xml",
                "SUPublicEDKey": "pubkey"
            ]
        ) == false
    )
}

@Test func sparkleSupportRequiresFeedAndPublicKey() {
    #expect(
        SparkleSupport.isEnabled(
            infoDictionary: [
                "MacSTTEnableSparkle": "YES",
                "SUPublicEDKey": "pubkey"
            ]
        ) == false
    )
    #expect(
        SparkleSupport.isEnabled(
            infoDictionary: [
                "MacSTTEnableSparkle": "YES",
                "SUFeedURL": "https://example.com/appcast.xml"
            ]
        ) == false
    )
    #expect(
        SparkleSupport.isEnabled(
            infoDictionary: [
                "MacSTTEnableSparkle": "YES",
                "SUFeedURL": "https://example.com/appcast.xml",
                "SUPublicEDKey": "pubkey"
            ]
        ) == true
    )
}

@Test func updateFeedPicksTheNewestBuildThisMacCanRun() {
    let feed = Data("""
    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
    <item><sparkle:version>9</sparkle:version><sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion></item>
    <item><sparkle:version>10</sparkle:version></item>
    <item><sparkle:version>11</sparkle:version><sparkle:minimumSystemVersion>28.0</sparkle:minimumSystemVersion></item>
    </channel></rss>
    """.utf8)

    #expect(UpdateFeed.newestBuild(in: feed, macOS: "27.4.0") == "10")
    #expect(UpdateFeed.newestBuild(in: feed, macOS: "28.0.0") == "11")
    #expect(UpdateFeed.newestBuild(in: Data("<html>".utf8), macOS: "27.4.0") == nil)
}

@Test func appUpdateMarkerConfirmsTheUpdateOnce() {
    let suiteName = "itsSTTTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    #expect(AppUpdateMarker.consume(currentBuild: "33", defaults: defaults) == nil)
    AppUpdateMarker.begin(build: "34", defaults: defaults)
    #expect(AppUpdateMarker.consume(currentBuild: "34", defaults: defaults) == .updated)
    #expect(AppUpdateMarker.consume(currentBuild: "34", defaults: defaults) == nil)

    AppUpdateMarker.begin(build: "34", defaults: defaults)
    #expect(AppUpdateMarker.consume(currentBuild: "33", defaults: defaults)?.failure != nil)
}

@Test func appRunMarkerReportsARunThatNeverEnded() {
    let suiteName = "itsSTTTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    #expect(AppRunMarker.begin(defaults: defaults) == nil)
    AppRunMarker.end(defaults: defaults)
    #expect(AppRunMarker.begin(defaults: defaults, now: Date(timeIntervalSince1970: 0)) == nil)
    #expect(AppRunMarker.begin(defaults: defaults)?.contains("1970-01-01T00:00:00Z") == true)
}

@Test func formerNameMovesTheAppAndItsFoldersOnce() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("itsSTTTests-\(UUID().uuidString)")
    defer { try? files.removeItem(at: root) }
    for folder in ["Applications/macSTT.app", "Library/Application Support/macSTT/Models", "Library/Logs/macSTT"] {
        try files.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    try Data("old".utf8).write(to: root.appendingPathComponent("Library/Logs/macSTT/macSTT-2027-01.log"))

    let moved = FormerName.moveApp(at: root.appendingPathComponent("Applications/macSTT.app"))
    #expect(moved?.lastPathComponent == "itsSTT.app")
    #expect(files.fileExists(atPath: root.appendingPathComponent("Applications/itsSTT.app").path))
    #expect(try FormerName.moveApp(at: #require(moved)) == nil)

    let library = root.appendingPathComponent("Library")
    FormerName.moveFolders(in: library)
    FormerName.moveFolders(in: library)
    #expect(files.fileExists(atPath: library.appendingPathComponent("Application Support/itsSTT/Models").path))
    #expect(!files.fileExists(atPath: library.appendingPathComponent("Application Support/macSTT").path))
    #expect(files.fileExists(atPath: library.appendingPathComponent("Logs/itsSTT/itsSTT-2027-01.log").path))
}

@Test func formerNameKeepsAnAppThatIsAlreadyInstalledUnderTheNewName() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("itsSTTTests-\(UUID().uuidString)")
    defer { try? files.removeItem(at: root) }
    for app in ["macSTT.app", "itsSTT.app"] {
        try files.createDirectory(at: root.appendingPathComponent(app), withIntermediateDirectories: true)
    }

    #expect(FormerName.moveApp(at: root.appendingPathComponent("macSTT.app")) == nil)
    #expect(files.fileExists(atPath: root.appendingPathComponent("macSTT.app").path))
}
