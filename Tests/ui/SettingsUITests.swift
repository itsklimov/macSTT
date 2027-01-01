import AppKit
import Testing
@testable import itsSTT

private final class LockedPermissionSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: PermissionSnapshot
    private var reads = 0

    var readCount: Int { lock.withLock { reads } }

    init(_ snapshot: PermissionSnapshot) {
        self.snapshot = snapshot
    }

    func current() -> PermissionSnapshot {
        lock.withLock {
            reads += 1
            return snapshot
        }
    }

    func set(_ snapshot: PermissionSnapshot) {
        lock.withLock {
            self.snapshot = snapshot
        }
    }
}

@MainActor private func makeSettingsViewController(
    permissionSnapshot: @escaping @Sendable () -> PermissionSnapshot = {
        PermissionSnapshot(
            microphone: .granted,
            accessibility: .notDetermined
        )
    },
    requestMicrophonePermission: @escaping @Sendable () async -> Bool = { false },
    pendingTranscript: PendingTranscript? = nil
) -> SettingsViewController {
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: permissionSnapshot,
            requestMicrophonePermission: requestMicrophonePermission,
            promptAccessibilityPermission: {},
            typeTextAtCursor: { _ in },
            loadPendingTranscript: { pendingTranscript },
            savePendingTranscript: { _ in }
        )
    )

    return SettingsViewController(
        sttActor: actor,
        initialConfig: SttConfig(language: .english, triggers: [])
    )
}

@MainActor private func descendants<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
    var matches = [T]()
    if let match = view as? T {
        matches.append(match)
    }
    for subview in view.subviews {
        matches.append(contentsOf: descendants(of: type, in: subview))
    }
    return matches
}

@MainActor private func visibleTextValues(in view: NSView) -> [String] {
    descendants(of: NSTextField.self, in: view)
        .filter { !$0.isHiddenOrHasHiddenAncestor }
        .map(\.stringValue)
}

@MainActor private func visibleButtonTitles(in view: NSView) -> [String] {
    descendants(of: NSButton.self, in: view)
        .filter { !$0.isHiddenOrHasHiddenAncestor }
        .map(\.title)
}

@Test @MainActor func triggerRecorderUsesInjectedInitialTriggers() {
    let expectedTriggers: [TriggerBinding] = [
        .keyboard(keyCode: 126, modifiers: 0xC0000),
        .mouseButton(4),
    ]

    let recorder = TriggerRecorderView(initialTriggers: expectedTriggers)

    #expect(recorder.triggers == expectedTriggers)
}

@Test @MainActor func triggerRecorderRemovesIndexedTrigger() {
    let initialTriggers: [TriggerBinding] = [
        .keyboard(keyCode: 126, modifiers: 0xC0000),
        .mouseButton(3),
        .keyboard(keyCode: 125, modifiers: 0x40000),
    ]
    let recorder = TriggerRecorderView(initialTriggers: initialTriggers)
    var changeCount = 0
    recorder.onTriggerChanged = {
        changeCount += 1
    }

    recorder.removeTrigger(at: 1)
    recorder.removeTrigger(at: 99)

    #expect(recorder.triggers == [
        .keyboard(keyCode: 126, modifiers: 0xC0000),
        .keyboard(keyCode: 125, modifiers: 0x40000),
    ])
    #expect(changeCount == 1)
}

/// The settings follow the state of the app through streams, so a change needs a moment to arrive.
@MainActor private func eventually(_ condition: () -> Bool) async throws -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@Test @MainActor func settingsOffersBothLanguages() throws {
    let languages = try #require(descendants(of: NSSegmentedControl.self, in: makeSettingsViewController().view).first)

    #expect((0..<languages.segmentCount).map(languages.label(forSegment:)) == ["English", "25 languages"])
    #expect(languages.selectedSegment == 0)
}

@Test @MainActor func settingsAsksOnlyForMissingPermissions() async throws {
    let permissions = LockedPermissionSnapshot(
        PermissionSnapshot(microphone: .notDetermined, accessibility: .denied)
    )
    let controller = makeSettingsViewController(permissionSnapshot: { permissions.current() })
    let view = controller.view

    #expect(try await eventually {
        visibleTextValues(in: view).contains("Allow access to start")
            && visibleButtonTitles(in: view).contains("Allow")
            && visibleButtonTitles(in: view).contains("Open Settings")
    })

    permissions.set(PermissionSnapshot(microphone: .granted, accessibility: .granted))

    #expect(try await eventually {
        !visibleTextValues(in: view).contains("Microphone") && !visibleTextValues(in: view).contains("Accessibility")
    })
}

@Test @MainActor func settingsKeepsTextThatWasNotTyped() async throws {
    let controller = makeSettingsViewController(
        pendingTranscript: PendingTranscript(text: "See you at three", failureReason: "")
    )
    let view = controller.view

    #expect(try await eventually { visibleTextValues(in: view).contains("See you at three") })
    #expect(visibleButtonTitles(in: view).contains("Copy"))

    let delete = try #require(descendants(of: NSButton.self, in: view).first { $0.title == "Delete" })
    delete.performClick(nil)

    #expect(try await eventually { !visibleTextValues(in: view).contains("See you at three") })
}

@Test @MainActor func settingsStopsPollingGrantedPermissionsWhileHidden() async throws {
    let permissions = LockedPermissionSnapshot(
        PermissionSnapshot(microphone: .granted, accessibility: .granted)
    )
    let controller = makeSettingsViewController(
        permissionSnapshot: { permissions.current() }
    )
    _ = controller.view
    try await Task.sleep(for: .milliseconds(300))
    let readsAfterLoad = permissions.readCount

    try await Task.sleep(for: .milliseconds(2_200))

    #expect(permissions.readCount == readsAfterLoad)
}
