import CoreAudio
import CoreGraphics
import Foundation
import Logging
import Testing
@testable import macSTT

private final class ListenerRegistrationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var added: [AudioDeviceMonitor.MonitoredProperty] = []
    private var removed: [AudioDeviceMonitor.MonitoredProperty] = []
    private let failingStatusByProperty: [AudioDeviceMonitor.MonitoredProperty: OSStatus]

    init(failingStatusByProperty: [AudioDeviceMonitor.MonitoredProperty: OSStatus] = [:]) {
        self.failingStatusByProperty = failingStatusByProperty
    }

    func add(_ property: AudioDeviceMonitor.MonitoredProperty, _ clientData: UnsafeMutableRawPointer?) -> OSStatus {
        lock.lock()
        added.append(property)
        lock.unlock()
        return failingStatusByProperty[property] ?? noErr
    }

    func remove(_ property: AudioDeviceMonitor.MonitoredProperty, _ clientData: UnsafeMutableRawPointer?) -> OSStatus {
        lock.lock()
        removed.append(property)
        lock.unlock()
        return noErr
    }

    func addedSnapshot() -> [AudioDeviceMonitor.MonitoredProperty] {
        lock.lock()
        defer { lock.unlock() }
        return added
    }

    func removedSnapshot() -> [AudioDeviceMonitor.MonitoredProperty] {
        lock.lock()
        defer { lock.unlock() }
        return removed
    }
}

private final class TriggerCountBox: @unchecked Sendable {
    var value = 0
    var pressedAt: DispatchTime?
}

private final class AccessStateBox: @unchecked Sendable {
    var isGranted: Bool

    init(isGranted: Bool) {
        self.isGranted = isGranted
    }
}

@Test func triggerMonitorConsumesKeyboardTriggerAndFiresHandler() {
    let triggerCount = TriggerCountBox()
    let monitor = TriggerMonitor(triggers: [.keyboard(keyCode: 126, modifiers: 0xC0000)]) { _ in
        triggerCount.value += 1
    }

    let result = monitor.handleInputEvent(
        type: .keyDown,
        keyCode: 126,
        modifiers: 0xC0000,
        isAutorepeat: false
    )

    #expect(result == .consume)
    #expect(triggerCount.value == 1)
}

@Test func triggerMonitorConsumesMouseTriggerAndFiresHandler() {
    let triggerCount = TriggerCountBox()
    let monitor = TriggerMonitor(triggers: [.mouseButton(3)]) { pressedAt in
        triggerCount.value += 1
        triggerCount.pressedAt = pressedAt
    }

    let result = monitor.handleInputEvent(
        type: .otherMouseDown,
        buttonNumber: 3,
        pressedAt: DispatchTime(uptimeNanoseconds: 1_000)
    )

    #expect(result == .consume)
    #expect(triggerCount.pressedAt == DispatchTime(uptimeNanoseconds: 1_000))
    #expect(triggerCount.value == 1)
}

@Test func triggerPressTimeUsesTheEventStampOnlyWhenItIsRecent() {
    let now = DispatchTime(uptimeNanoseconds: 100_000_000_000)

    #expect(TriggerMonitor.pressTime(eventTimestamp: 99_500_000_000, now: now).seconds(since: now) == -0.5)
    #expect(TriggerMonitor.pressTime(eventTimestamp: 0, now: now) == now)
    #expect(TriggerMonitor.pressTime(eventTimestamp: 100_000_000_001, now: now) == now)
}

@Test func triggerMonitorPassesThroughWhenDisabled() {
    let triggerCount = TriggerCountBox()
    let monitor = TriggerMonitor(triggers: [.keyboard(keyCode: 126, modifiers: 0xC0000)]) { _ in
        triggerCount.value += 1
    }
    monitor.setEnabled(false)

    let result = monitor.handleInputEvent(
        type: .keyDown,
        keyCode: 126,
        modifiers: 0xC0000,
        isAutorepeat: false
    )

    #expect(result == .passThrough)
    #expect(triggerCount.value == 0)
}

@Test func triggerMonitorRetriesStartAfterPermissionBecomesAvailable() {
    let accessState = AccessStateBox(isGranted: false)
    let activationCount = TriggerCountBox()
    let monitor = TriggerMonitor(
        triggers: [.keyboard(keyCode: 126, modifiers: 0xC0000)],
        handler: { _ in },
        hasEventListeningAccess: { accessState.isGranted },
        createActivation: { _ in
            activationCount.value += 1
            return TriggerMonitor.Activation(
                deactivate: {},
                reEnable: {}
            )
        }
    )

    #expect(monitor.start() == false)
    #expect(activationCount.value == 0)

    accessState.isGranted = true

    #expect(monitor.start() == true)
    #expect(activationCount.value == 1)
    #expect(monitor.start() == true)
    #expect(activationCount.value == 1)
}

@Test func syntheticTypingPromptsAndThrowsWhenAccessibilityIsMissing() {
    var prompted = false
    var thrownError: SyntheticTypingError?
    var unexpectedError: String?

    do {
        try SyntheticTyping.requireAccessibilityPermission(
            isTrusted: { false },
            prompt: { prompted = true }
        )
    } catch let error as SyntheticTypingError {
        thrownError = error
    } catch {
        unexpectedError = String(describing: error)
    }

    #expect(prompted == true)
    #expect(unexpectedError == nil)
    #expect(thrownError == .accessibilityNotGranted)
}

@Test func syntheticTypingReportsGrantedAccessibilityWhenTrusted() {
    #expect(SyntheticTyping.hasAccessibilityPermission(isTrusted: { true }) == true)
    #expect(SyntheticTyping.hasAccessibilityPermission(isTrusted: { false }) == false)
}

@Test func syntheticTypingSplitsUtf16PayloadInto20CodeUnitChunks() {
    let chunks = SyntheticTyping.utf16Chunks(for: String(repeating: "a", count: 41))

    #expect(chunks.map(\.count) == [20, 20, 1])
}

@Test func syntheticTypingUsesKnownWorkingEventSemantics() {
    #expect(SyntheticTyping.insertionVirtualKey == 0x31)
    #expect(SyntheticTyping.insertionTapLocation == .cgAnnotatedSessionEventTap)
    #expect(SyntheticTyping.insertionSetsUnicodeOnKeyUp == false)
}

@Test func logFileAppendsByMonthAndKeepsSixMonths() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macSTTTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    func date(_ year: Int, _ month: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: 31 - 3))!
    }
    func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    let file = LogFile(directory: directory)
    file.write("first", date: date(2026, 7))
    file.write("second", date: date(2026, 8))
    file.write("third", date: date(2026, 12))
    file.flush()
    try Data().write(to: directory.appendingPathComponent("macSTT-notes.txt"))
    #expect(try names() == ["macSTT-2026-07.log", "macSTT-2026-08.log", "macSTT-2026-12.log", "macSTT-notes.txt"])

    let reopened = LogFile(directory: directory)
    reopened.write("fourth", date: date(2026, 12))
    reopened.write("fifth", date: date(2027, 1))
    reopened.flush()
    #expect(try names() == ["macSTT-2026-08.log", "macSTT-2026-12.log", "macSTT-2027-01.log", "macSTT-notes.txt"])

    let december = try String(contentsOf: directory.appendingPathComponent("macSTT-2026-12.log"), encoding: .utf8)
    #expect(december.split(separator: "\n").map { $0.split(separator: " ").last } == ["third", "fourth"])
}

@Test func osLogHandlerStoresMetadataAndLogs() {
    var handler = OSLogHandler(label: "com.wixfi.stt.tests")

    handler[metadataKey: "scope"] = "tests"
    handler.log(
        level: .info,
        message: "hello",
        metadata: nil,
        source: "tests",
        file: #fileID,
        function: #function,
        line: #line
    )

    #expect(handler[metadataKey: "scope"] == "tests")
}

@Test func audioDeviceMonitorRollsBackPartialListenerRegistrationFailure() async {
    let recorder = ListenerRegistrationRecorder(
        failingStatusByProperty: [.devices: -50]
    )
    let monitor = AudioDeviceMonitor(
        addPropertyListener: recorder.add,
        removePropertyListener: recorder.remove
    )
    var thrownError: AudioDeviceMonitorError?
    var unexpectedError: String?

    do {
        try await monitor.startMonitoring()
    } catch let error as AudioDeviceMonitorError {
        thrownError = error
    } catch {
        unexpectedError = String(describing: error)
    }

    #expect(unexpectedError == nil)
    #expect(thrownError == .listenerRegistrationFailed(.devices, -50))
    #expect(recorder.addedSnapshot() == [.defaultInputDevice, .devices])
    #expect(recorder.removedSnapshot() == [.defaultInputDevice])

    await monitor.stopMonitoring()

    #expect(recorder.removedSnapshot() == [.defaultInputDevice])
}

@Test func bestExternalInputDeviceExcludesUnsupportedTransports() {
    let devices = [
        AudioDeviceMonitor.DeviceInfo(id: 1, name: "Built-in Mic", transport: "BuiltIn", isAlive: true, isRunning: false),
        AudioDeviceMonitor.DeviceInfo(id: 2, name: "Virtual Mic", transport: "Virtual", isAlive: true, isRunning: false),
        AudioDeviceMonitor.DeviceInfo(id: 3, name: "Aggregate Mic", transport: "Aggregate", isAlive: true, isRunning: false),
        AudioDeviceMonitor.DeviceInfo(id: 4, name: "Unknown Mic", transport: "Unknown(99)", isAlive: true, isRunning: false),
        AudioDeviceMonitor.DeviceInfo(id: 5, name: "USB Mic", transport: "USB", isAlive: true, isRunning: false),
    ]

    let best = AudioDeviceMonitor.selectBestExternalInputDevice(
        from: devices,
        defaultOutputName: nil
    ) { _ in 1 }

    #expect(best?.id == 5)
}

@Test func bestExternalInputDevicePrefersNonSpeakerCandidate() {
    let devices = [
        AudioDeviceMonitor.DeviceInfo(id: 10, name: "Studio Display", transport: "USB", isAlive: true, isRunning: false),
        AudioDeviceMonitor.DeviceInfo(id: 11, name: "USB Mic", transport: "USB", isAlive: true, isRunning: false),
    ]

    let best = AudioDeviceMonitor.selectBestExternalInputDevice(
        from: devices,
        defaultOutputName: "Studio Display"
    ) { deviceId in
        deviceId == 10 ? 2 : 1
    }

    #expect(best?.id == 11)
}

@Test func bestExternalInputDevicePrefersHigherChannelCount() {
    let devices = [
        AudioDeviceMonitor.DeviceInfo(id: 20, name: "Mono Mic", transport: "USB", isAlive: true, isRunning: false),
        AudioDeviceMonitor.DeviceInfo(id: 21, name: "Stereo Mic", transport: "USB", isAlive: true, isRunning: false),
    ]

    let best = AudioDeviceMonitor.selectBestExternalInputDevice(
        from: devices,
        defaultOutputName: nil
    ) { deviceId in
        deviceId == 20 ? 1 : 2
    }

    #expect(best?.id == 21)
}
