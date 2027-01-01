import Foundation
import Testing
@testable import macSTT

private let testDefaultsKeys = [
    "stt.language",
    "stt.triggers",
    "stt.pendingTranscript",
    "stt.accessibilityPrompted",
]

private final class SttEnvironmentBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: PermissionSnapshot
    private var pendingTranscript: PendingTranscript?
    private var typedTexts: [String] = []

    init(snapshot: PermissionSnapshot, pendingTranscript: PendingTranscript? = nil) {
        self.snapshot = snapshot
        self.pendingTranscript = pendingTranscript
    }

    func currentSnapshot() -> PermissionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func loadPendingTranscript() -> PendingTranscript? {
        lock.lock()
        defer { lock.unlock() }
        return pendingTranscript
    }

    func savePendingTranscript(_ pendingTranscript: PendingTranscript?) {
        lock.lock()
        self.pendingTranscript = pendingTranscript
        lock.unlock()
    }

    func recordTypedText(_ text: String) {
        lock.lock()
        typedTexts.append(text)
        lock.unlock()
    }

    func typedTextsSnapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return typedTexts
    }
}

private actor BatchTranscriptionBox {
    private var result: Result<String, Error>
    private var callCount = 0
    private var lastSampleCount = 0

    init(result: Result<String, Error>) {
        self.result = result
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        callCount += 1
        lastSampleCount = samples.count
        return try result.get()
    }

    func snapshot() -> (callCount: Int, lastSampleCount: Int) {
        return (callCount, lastSampleCount)
    }
}

private func withIsolatedDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
    let suiteName = "macSTTTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    defer {
        defaults.removePersistentDomain(forName: suiteName)
    }
    try body(defaults)
}

@Test func sttActorStartsIdle() async {
    let actor = SttActor()
    let status = await actor.currentStatus
    #expect(status == .idle)
}

@Test func sttConfigRoundTripsCurrentValues() throws {
    try withIsolatedDefaults { defaults in
        testDefaultsKeys.forEach(defaults.removeObject(forKey:))

        let config = SttConfig(
            language: .multilingual,
            triggers: [
                .keyboard(keyCode: 126, modifiers: 0xC0000),
                .mouseButton(3),
            ]
        )

        try config.save(defaults: defaults)
        let loaded = SttConfig.load(defaults: defaults)

        #expect(loaded.language == .multilingual)
        #expect(
            loaded.triggers == [
                .keyboard(keyCode: 126, modifiers: 0xC0000),
                .mouseButton(3),
            ]
        )
    }
}

@Test func sttConfigDropsCorruptedTriggerPayloadAndRecovers() {
    withIsolatedDefaults { defaults in
        let fallbackTriggers = SttConfig.load(defaults: defaults).triggers
        defaults.set(SttLanguage.multilingual.rawValue, forKey: "stt.language")
        let brokenPayload = Data("broken".utf8)
        defaults.set(brokenPayload, forKey: "stt.triggers")

        let loaded = SttConfig.load(defaults: defaults)

        #expect(loaded.language == .multilingual)
        #expect(loaded.triggers == fallbackTriggers)
        #expect(defaults.data(forKey: "stt.triggers") != brokenPayload)
    }
}

@Test func sttConfigDefaultsToControlOptionS() {
    withIsolatedDefaults { defaults in
        #expect(SttConfig.load(defaults: defaults).triggers.map(\.displayName) == ["⌃⌥S"])
    }
}

@Test func heardAudioEndsAtThePressEvenWhenItWasHandledLater() {
    let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    var heard = HeardAudio()
    let buffer = [Float](repeating: 0.5, count: 1_600)
    for index in 0..<10 {
        buffer.withUnsafeBufferPointer { heard.append($0, heardAt: start + Double(index) * 0.1) }
    }

    #expect(heard.start == start)
    #expect(heard.trim(after: start + 2) == 0)
    #expect(heard.samples.count == 16_000)

    #expect(abs(heard.trim(after: start + 0.75) - 0.25) < 0.001)
    #expect(heard.samples.count == 12_000)

    _ = heard.trim(after: DispatchTime(uptimeNanoseconds: 1))
    #expect(heard.samples.isEmpty)
}

@Test func onlyFillerWordsFromShortRoomNoiseCountAsInvented() {
    let second = HeardAudio.sampleRate
    let roomNoise = (0..<second).map { $0.isMultiple(of: 2) ? Float(0.003) : -0.003 }
    let quietWord = [Float](repeating: 0.02, count: second / 10)

    #expect(HeardAudio.isInvented("Mm-hmm.", from: roomNoise))
    #expect(!HeardAudio.isInvented("Send it.", from: roomNoise))
    #expect(!HeardAudio.isInvented("Yeah.", from: roomNoise + quietWord + roomNoise))
    #expect(!HeardAudio.isInvented("Yeah.", from: roomNoise + roomNoise + roomNoise + roomNoise))
}

@Test func captureStopReasonOnlyFinalizesOnExplicitStop() {
    #expect(CaptureStopReason.userStop.finalizesTranscript == true)
    #expect(CaptureStopReason.microphoneLost.finalizesTranscript == true)
    #expect(CaptureStopReason.permissionLost.finalizesTranscript == false)
    #expect(CaptureStopReason.shutdown.finalizesTranscript == false)
    #expect(CaptureStopReason.languageSwitch.finalizesTranscript == false)
}

@Test func triggerBindingDisplayNameFormatsKeyboardAndMouseTriggers() {
    #expect(TriggerBinding.keyboard(keyCode: 126, modifiers: 0xC0000).displayName == "⌃⌥↑")
    #expect(TriggerBinding.mouseButton(3).displayName == "Mouse 3")
}

@Test func permissionSnapshotRequiresVisiblePermissions() {
    #expect(
        PermissionSnapshot(
            microphone: .granted,
            accessibility: .granted
        ).allGranted == true
    )
    #expect(
        PermissionSnapshot(
            microphone: .granted,
            accessibility: .denied
        ).allGranted == false
    )
}

@Test func appMomentTellsTheOneThingTheUserNeedsToKnow() {
    let granted = PermissionSnapshot(microphone: .granted, accessibility: .granted)
    let missing = PermissionSnapshot(microphone: .granted, accessibility: .denied)
    let downloading = SttStatus.preparing(.downloadingModels(percent: 36))
    func text(
        _ status: SttStatus,
        _ permissions: PermissionSnapshot = granted,
        triggers: [TriggerBinding] = SttConfig.defaultTriggers,
        isListening: Bool = false
    ) -> String {
        AppMoment(status: status, permissions: permissions, triggers: triggers, isListening: isListening).text
    }

    #expect(text(.ready) == "Press ⌃⌥S and speak")
    #expect(text(.ready, isListening: true) == "Press ⌃⌥S again to type")
    #expect(text(.ready, triggers: []) == "Add a shortcut to start")
    #expect(text(downloading) == "Downloading speech model, 36%")
    #expect(text(.preparing(.checkingModelCache)) == "Getting ready…")
    // The user has to act on a missing permission, and can do it while the model downloads.
    #expect(text(downloading, missing) == "Allow access to start")
    #expect(text(.error("No internet"), missing) == "No internet")
}

@Test func voiceLevelFollowsTheVoice() {
    func level(amplitude: Float) -> Float {
        let level = VoiceLevel()
        [Float](repeating: amplitude, count: 800).withUnsafeBufferPointer(level.hear)
        return level.current
    }

    #expect(level(amplitude: 0) == 0)
    #expect(level(amplitude: 0.001) < level(amplitude: 0.02))
    #expect(level(amplitude: 0.02) < level(amplitude: 0.1))
    #expect(level(amplitude: 1) == 1)
}

@Test func pendingTranscriptStoreRoundTripsAndClears() {
    withIsolatedDefaults { defaults in
        let pendingTranscript = PendingTranscript(
            text: "hello world",
            failureReason: "Accessibility permission is required."
        )

        PendingTranscriptStore.save(pendingTranscript, defaults: defaults)
        #expect(PendingTranscriptStore.load(defaults: defaults) == pendingTranscript)

        PendingTranscriptStore.clear(defaults: defaults)
        #expect(PendingTranscriptStore.load(defaults: defaults) == nil)
    }
}

@Test func sttActorBlocksCaptureWhenPermissionsAreMissing() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .denied)
    )
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { false },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { _ in },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) }
        )
    )

    let result = await actor.beginCapture()

    #expect(result == .blockedByPermissions)
    #expect(await actor.isCurrentlyCapturing == false)
}

@Test func sttActorTriggerToggleReportsBlockedPermissions() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .denied)
    )
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { false },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { _ in },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) }
        )
    )

    let result = await actor.toggleCapture()

    #expect(result == .blockedByPermissions)
    #expect(await actor.isCurrentlyCapturing == false)
}

@Test func sttActorStoresPendingTranscriptWhenTypingFails() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .granted)
    )
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { true },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { _ in throw SyntheticTypingError.accessibilityNotGranted },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) }
        )
    )

    await actor.commitTranscription("Recovered transcript")

    let expected = PendingTranscript(
        text: "Recovered transcript",
        failureReason: SyntheticTypingError.accessibilityNotGranted.errorDescription ?? ""
    )

    #expect(await actor.currentPendingTranscript == expected)
    #expect(environmentBox.loadPendingTranscript() == expected)

    await actor.dismissPendingTranscript()

    #expect(await actor.currentPendingTranscript == nil)
    #expect(environmentBox.loadPendingTranscript() == nil)
}

@Test func sttActorBatchFinalizeTranscribesCapturedSamplesOnce() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .granted)
    )
    let transcriptionBox = BatchTranscriptionBox(result: .success("Batch transcript"))
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { true },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { environmentBox.recordTypedText($0) },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) },
            transcribeCapturedSamples: { samples in
                try await transcriptionBox.transcribe(samples)
            }
        )
    )

    await actor.appendCapturedSamplesForTesting(Array(repeating: 0.25, count: 16_000))
    await actor.finalizeCapturedAudioForTesting(reason: .userStop)

    let transcription = await transcriptionBox.snapshot()
    #expect(transcription.callCount == 1)
    #expect(transcription.lastSampleCount == 16_000)
    #expect(environmentBox.typedTextsSnapshot() == ["Batch transcript"])
    #expect(await actor.currentPendingTranscript == nil)
}

@Test func sttActorPadsShortRecordingsToRecognizerMinimum() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .granted)
    )
    let transcriptionBox = BatchTranscriptionBox(result: .success("Short transcript"))
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { true },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { environmentBox.recordTypedText($0) },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) },
            transcribeCapturedSamples: { samples in
                try await transcriptionBox.transcribe(samples)
            }
        )
    )

    await actor.appendCapturedSamplesForTesting(Array(repeating: 0.25, count: 4_000))
    await actor.finalizeCapturedAudioForTesting(reason: .userStop)

    let transcription = await transcriptionBox.snapshot()
    #expect(transcription.callCount == 1)
    #expect(transcription.lastSampleCount == 4_800)
    #expect(environmentBox.typedTextsSnapshot() == ["Short transcript"])
    #expect(await actor.currentPendingTranscript == nil)
}

@Test func sttActorSkipsBatchTranscriptionWhenNoAudioWasCaptured() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .granted)
    )
    let transcriptionBox = BatchTranscriptionBox(result: .success("Should not run"))
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { true },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { environmentBox.recordTypedText($0) },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) },
            transcribeCapturedSamples: { samples in
                try await transcriptionBox.transcribe(samples)
            }
        )
    )

    await actor.finalizeCapturedAudioForTesting(reason: .userStop)

    let transcription = await transcriptionBox.snapshot()
    #expect(transcription.callCount == 0)
    #expect(environmentBox.typedTextsSnapshot().isEmpty)
    #expect(await actor.currentPendingTranscript == nil)
}

@Test func sttActorStoresPendingTranscriptWhenBatchTypingFails() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .granted)
    )
    let transcriptionBox = BatchTranscriptionBox(result: .success("Recovered transcript"))
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { true },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { _ in throw SyntheticTypingError.accessibilityNotGranted },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) },
            transcribeCapturedSamples: { samples in
                try await transcriptionBox.transcribe(samples)
            }
        )
    )

    await actor.appendCapturedSamplesForTesting(Array(repeating: 0.25, count: 16_000))
    await actor.finalizeCapturedAudioForTesting(reason: .userStop)

    let transcription = await transcriptionBox.snapshot()
    let expected = PendingTranscript(
        text: "Recovered transcript",
        failureReason: SyntheticTypingError.accessibilityNotGranted.errorDescription ?? ""
    )

    #expect(transcription.callCount == 1)
    #expect(await actor.currentPendingTranscript == expected)
    #expect(environmentBox.loadPendingTranscript() == expected)
}

@Test func sttActorDeliversEveryPendingTranscriptChangeToEveryObserver() async {
    let environmentBox = SttEnvironmentBox(
        snapshot: PermissionSnapshot(microphone: .granted, accessibility: .granted)
    )
    let actor = SttActor(
        environment: SttEnvironment(
            permissionSnapshot: { environmentBox.currentSnapshot() },
            requestMicrophonePermission: { true },
            promptAccessibilityPermission: {},
            typeTextAtCursor: { _ in throw SyntheticTypingError.accessibilityNotGranted },
            loadPendingTranscript: { environmentBox.loadPendingTranscript() },
            savePendingTranscript: { environmentBox.savePendingTranscript($0) }
        )
    )
    var menu = await actor.pendingTranscriptUpdates().makeAsyncIterator()
    var settings = await actor.pendingTranscriptUpdates().makeAsyncIterator()
    #expect(await menu.next() == .some(nil))
    #expect(await settings.next() == .some(nil))

    for text in ["first", "second"] {
        await actor.commitTranscription(text)
        #expect(await menu.next()??.text == text)
        #expect(await settings.next()??.text == text)
    }
}
