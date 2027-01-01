@preconcurrency import AVFoundation
import CoreAudio
@preconcurrency import CoreML
@preconcurrency import FluidAudio
import Foundation
import Logging

extension SttLanguage {
    var modelVersion: AsrModelVersion {
        switch self {
        case .english: .v2
        case .multilingual: .v3
        }
    }

    var repo: Repo {
        switch self {
        case .english: .parakeetV2
        case .multilingual: .parakeet
        }
    }
}

enum CaptureAttemptResult: Sendable, Equatable {
    case started
    case blockedByPermissions
    case ignored
}

enum CaptureToggleResult: Sendable, Equatable {
    case started
    case stopped
    case blockedByPermissions
    case ignored
}

enum PermissionAccess {
    private static let accessibilityPromptedKey = "stt.accessibilityPrompted"

    static func snapshot(defaults: UserDefaults = .standard) -> PermissionSnapshot {
        PermissionSnapshot(
            microphone: microphoneStatus(),
            accessibility: accessibilityStatus(defaults: defaults)
        )
    }

    static func microphoneStatus() -> PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            .granted
        case .notDetermined:
            .notDetermined
        case .denied, .restricted:
            .denied
        @unknown default:
            .denied
        }
    }

    static func accessibilityStatus(defaults: UserDefaults = .standard) -> PermissionState {
        if SyntheticTyping.hasAccessibilityPermission() {
            return .granted
        }

        return defaults.bool(forKey: accessibilityPromptedKey) ? .denied : .notDetermined
    }

    static func promptAccessibility(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: accessibilityPromptedKey)
        SyntheticTyping.promptAccessibilityPermission()
    }
}

struct SttEnvironment: Sendable {
    var permissionSnapshot: @Sendable () -> PermissionSnapshot
    var requestMicrophonePermission: @Sendable () async -> Bool
    var promptAccessibilityPermission: @Sendable () -> Void
    var typeTextAtCursor: @Sendable (String) throws -> Void
    var loadPendingTranscript: @Sendable () -> PendingTranscript?
    var savePendingTranscript: @Sendable (PendingTranscript?) -> Void
    var transcribeCapturedSamples: (@Sendable ([Float]) async throws -> String)? = nil

    static let live = SttEnvironment(
        permissionSnapshot: { PermissionAccess.snapshot() },
        requestMicrophonePermission: {
            await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        },
        promptAccessibilityPermission: { PermissionAccess.promptAccessibility() },
        typeTextAtCursor: { try SyntheticTyping.typeAtCursor($0) },
        loadPendingTranscript: { PendingTranscriptStore.load() },
        savePendingTranscript: { pendingTranscript in
            if let pendingTranscript {
                PendingTranscriptStore.save(pendingTranscript)
            } else {
                PendingTranscriptStore.clear()
            }
        }
    )
}

enum CaptureStopReason: Sendable {
    case userStop
    case shutdown
    case languageSwitch

    var finalizesTranscript: Bool {
        self == .userStop
    }

    var description: String {
        switch self {
        case .userStop:
            "user stop"
        case .shutdown:
            "shutdown"
        case .languageSwitch:
            "language switch"
        }
    }
}

private enum FeedbackSound: String, CaseIterable {
    case captureStarted = "Glass"
    case captureRejected = "Basso"

    var fileURL: URL {
        URL(fileURLWithPath: "/System/Library/Sounds/\(rawValue).aiff")
    }
}

private final class FeedbackSoundPlayer {
    private let logger = Logger(label: "com.wixfi.stt.sound-feedback")
    private var players: [FeedbackSound: AVAudioPlayer] = [:]

    func prepare() {
        FeedbackSound.allCases.forEach { _ = player(for: $0) }
    }

    func play(_ sound: FeedbackSound) {
        guard let player = player(for: sound) else { return }
        player.stop()
        player.currentTime = 0
        player.play()
    }

    private func player(for sound: FeedbackSound) -> AVAudioPlayer? {
        if let existing = players[sound] {
            return existing
        }

        do {
            let player = try AVAudioPlayer(contentsOf: sound.fileURL)
            player.volume = 0.33
            player.prepareToPlay()
            players[sound] = player
            return player
        } catch {
            logger.error("Failed to initialize \(sound.rawValue) feedback sound: \(error)")
            return nil
        }
    }
}

/// AsyncStream hands each element to a single iterator, so every observer needs its own stream.
private struct Broadcast<Value: Sendable> {
    private(set) var value: Value
    private var continuations: [AsyncStream<Value>.Continuation] = []

    init(_ value: Value) {
        self.value = value
    }

    /// Yields the current value first, then the latest change.
    mutating func subscribe() -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(value)
        continuations.append(continuation)
        return stream
    }

    mutating func send(_ newValue: Value) {
        value = newValue
        continuations.removeAll { continuation in
            if case .terminated = continuation.yield(newValue) { return true }
            return false
        }
    }

    func finish() {
        continuations.forEach { $0.finish() }
    }
}

/// Records one microphone as 16 kHz mono.
///
/// AVAudioEngine is avoided on purpose: its input node runs on a private aggregate of the microphone and
/// the speakers, which starts slower and crashed CoreAudio's IO thread on stop.
private final class MicrophoneRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.wixfi.stt.microphone", qos: .userInitiated)
    // Touched only on `queue`.
    private var samples: [Float] = []

    func start(deviceUID: String) throws {
        guard let device = AVCaptureDevice(uniqueID: deviceUID) else {
            throw SttError.microphoneUnavailable
        }

        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: SttActor.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)

        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw SttError.microphoneUnavailable
        }
        session.addInput(input)
        session.addOutput(output)
        session.startRunning()

        guard session.isRunning else {
            throw SttError.microphoneUnavailable
        }
    }

    func stop() -> [Float] {
        session.stopRunning()
        return queue.sync { samples }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        try? sampleBuffer.dataBuffer?.withContiguousStorage { bytes in
            samples.append(contentsOf: bytes.bindMemory(to: Float.self))
        }
    }
}

actor SttActor {
    fileprivate static let sampleRate = 16_000
    private static let restartAttempts = 6

    private struct FinalizedCaptureBatch: Sendable {
        let samples: [Float]
        // Holds the recognizer it was recorded for, so a model swap cannot change it mid-transcription.
        let recognizer: AsrManager?
        let backend: SttModelBackend
    }

    private let logger = Logger(label: "com.wixfi.stt.stt")
    private let monitor: AudioDeviceMonitor
    private let feedbackSoundPlayer = FeedbackSoundPlayer()
    private let environment: SttEnvironment

    private var recorder: MicrophoneRecorder?
    private var recognizer: AsrManager?
    private var language: SttLanguage
    private var currentDeviceId: AudioDeviceID?

    private var monitorTask: Task<Void, Never>?
    private var notificationTask: Task<Void, Never>?
    private var clamshellCheckTask: Task<Void, Never>?
    private var loadTask: Task<Void, Error>?
    private var loadGeneration = 0
    private var aneUpgradeTask: Task<Void, Never>?
    private var finalizationTask: Task<Void, Never>?

    var currentStatus: SttStatus { status.value }
    var currentPermissions: PermissionSnapshot { permissions.value }
    var currentPendingTranscript: PendingTranscript? { pendingTranscript.value }

    private var status = Broadcast(SttStatus.idle(detail: "Waiting to prepare"))
    private var permissions: Broadcast<PermissionSnapshot>
    private var pendingTranscript: Broadcast<PendingTranscript?>
    private(set) var isCurrentlyCapturing = false
    private var isRestarting = false
    private var modelBackend: SttModelBackend = .cpu
    private var capturedSamples: [Float] = []

    static func modelsDirectory(for language: SttLanguage) -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        return appSupport
            .appendingPathComponent("macSTT", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(language.repo.folderName, isDirectory: true)
    }

    init(language: SttLanguage = .english, environment: SttEnvironment = .live) {
        self.monitor = AudioDeviceMonitor()
        self.language = language
        self.environment = environment
        self.permissions = Broadcast(environment.permissionSnapshot())
        self.pendingTranscript = Broadcast(environment.loadPendingTranscript())
    }

    // MARK: - Status

    func statusUpdates() -> AsyncStream<SttStatus> { status.subscribe() }
    func permissionUpdates() -> AsyncStream<PermissionSnapshot> { permissions.subscribe() }
    func pendingTranscriptUpdates() -> AsyncStream<PendingTranscript?> { pendingTranscript.subscribe() }

    private func setStatus(_ newStatus: SttStatus) {
        status.send(newStatus)
    }

    private func setPreparingStatus(_ phase: SttPreparationPhase) {
        setStatus(.preparing(phase))
    }

    private func setReadyStatus() {
        setStatus(.ready)
    }

    @discardableResult
    func refreshPermissionState() -> PermissionSnapshot {
        let snapshot = environment.permissionSnapshot()
        guard snapshot != permissions.value else {
            return snapshot
        }

        permissions.send(snapshot)
        return snapshot
    }

    func requestMicrophonePermission() async -> PermissionSnapshot {
        _ = await environment.requestMicrophonePermission()
        return refreshPermissionState()
    }

    func promptAccessibilityPermission() -> PermissionSnapshot {
        environment.promptAccessibilityPermission()
        return refreshPermissionState()
    }

    func dismissPendingTranscript() {
        setPendingTranscript(nil)
    }

    private func setPendingTranscript(_ newTranscript: PendingTranscript?) {
        environment.savePendingTranscript(newTranscript)
        pendingTranscript.send(newTranscript)
    }

    // MARK: - Lifecycle

    func prepare() async {
        guard !currentStatus.hasLoadedModels else { return }
        guard !currentStatus.isPreparing else { return }
        _ = refreshPermissionState()
        feedbackSoundPlayer.prepare()

        do {
            try await monitor.startMonitoring()

            monitorTask = Task { [weak self] in
                guard let self else { return }
                for await deviceId in self.monitor.deviceChanges {
                    await self.handleDeviceChange(deviceId)
                }
            }

            notificationTask = Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(
                    named: AVCaptureSession.runtimeErrorNotification
                ) {
                    guard let self else { return }
                    await self.handleCaptureRuntimeError()
                }
            }

            try await downloadAndLoadWithProgress()
            logger.info("STT prepared")
        } catch is CancellationError {
            // A language switch replaced this load and now owns the status.
        } catch {
            setStatus(.error(error.localizedDescription))
            logger.error("Failed to prepare STT: \(error)")
        }
    }

    func beginCapture() async -> CaptureAttemptResult {
        let permissionSnapshot = refreshPermissionState()
        guard permissionSnapshot.allGranted else {
            logger.info(
                "Permissions missing, capture blocked: mic=\(permissionSnapshot.microphone.rawValue) ax=\(permissionSnapshot.accessibility.rawValue)"
            )
            feedbackSoundPlayer.play(.captureRejected)
            return .blockedByPermissions
        }

        guard currentStatus.canStartCapture else {
            logger.info("Models not ready (\(currentStatus)), trigger ignored")
            feedbackSoundPlayer.play(.captureRejected)
            return .ignored
        }
        guard !isCurrentlyCapturing else { return .ignored }

        capturedSamples.removeAll(keepingCapacity: true)
        switchAwayFromBuiltInIfClamshell()

        do {
            try startRecorder()
            isCurrentlyCapturing = true
            startClamshellCheck()
            feedbackSoundPlayer.play(.captureStarted)
            logger.info("Capture started")
            return .started
        } catch {
            logger.error("Failed to start capture: \(error)")
            feedbackSoundPlayer.play(.captureRejected)
            return refreshPermissionState().allGranted ? .ignored : .blockedByPermissions
        }
    }

    func endCapture() async {
        stopCapturing(reason: .userStop)
        logger.info("Capture stop acknowledged")
    }

    func toggleCaptureFromTrigger() async -> CaptureToggleResult {
        if isCurrentlyCapturing {
            await endCapture()
            return .stopped
        }

        switch await beginCapture() {
        case .started:
            return .started
        case .blockedByPermissions:
            return .blockedByPermissions
        case .ignored:
            return .ignored
        }
    }

    func shutdown() async {
        stopCapturing(reason: .shutdown)
        await finalizationTask?.value

        aneUpgradeTask?.cancel()
        aneUpgradeTask = nil
        monitorTask?.cancel()
        notificationTask?.cancel()
        clamshellCheckTask?.cancel()
        monitorTask = nil
        notificationTask = nil
        clamshellCheckTask = nil

        recognizer = nil
        await monitor.stopMonitoring()

        status.finish()
        permissions.finish()
        pendingTranscript.finish()
        logger.info("STT shut down")
    }

    func switchLanguage(_ newLanguage: SttLanguage) async throws {
        guard newLanguage != language else { return }

        let wasCapturing = isCurrentlyCapturing
        if wasCapturing {
            stopCapturing(reason: .languageSwitch)
        }

        aneUpgradeTask?.cancel()
        aneUpgradeTask = nil
        language = newLanguage
        recognizer = nil

        do {
            try await downloadAndLoadWithProgress()
        } catch is CancellationError {
            // A newer switch replaced this load and now owns the status.
            return
        } catch {
            setStatus(.error(error.localizedDescription))
            throw error
        }

        if wasCapturing {
            _ = await beginCapture()
        }

        logger.info("Switched to \(newLanguage.rawValue) model")
    }

    // MARK: - Model management

    /// Unified download + CPU-only load with single progress percentage.
    /// Download phase = 0-90%, CPU load = 90%→Ready. ANE upgrade runs silently after.
    private func downloadAndLoadWithProgress() async throws {
        loadGeneration += 1
        let generation = loadGeneration
        let language = language
        let superseded = loadTask
        superseded?.cancel()
        setPreparingStatus(.checkingModelCache(language: language))

        let task = Task {
            // Two loads must never write the same model folder.
            _ = await superseded?.result
            try await self.downloadAndLoad(language, generation: generation)
        }
        loadTask = task

        do {
            try await task.value
        } catch {
            try requireCurrentLoad(generation)
            throw error
        }
    }

    /// The language can change while a load is suspended. A superseded load must not touch models or status.
    private func requireCurrentLoad(_ generation: Int) throws {
        guard generation == loadGeneration else { throw CancellationError() }
    }

    private func downloadAndLoad(_ language: SttLanguage, generation: Int) async throws {
        try requireCurrentLoad(generation)
        let dir = Self.modelsDirectory(for: language)
        let version = language.modelVersion
        let needsDownload = !AsrModels.modelsExist(at: dir, version: version)

        if needsDownload {
            let trackingItems = Self.downloadTrackingItems
            let parentDir = dir.deletingLastPathComponent()

            setPreparingStatus(.downloadingModels(
                language: language,
                completedFiles: 0,
                totalFiles: trackingItems.count
            ))

            let pollerTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, generation == self.loadGeneration else { break }
                    let completed = Self.countCompleted(items: trackingItems, in: dir)
                    self.setPreparingStatus(.downloadingModels(
                        language: language,
                        completedFiles: completed,
                        totalFiles: trackingItems.count
                    ))
                }
            }
            defer { pollerTask.cancel() }

            try await DownloadUtils.downloadRepo(language.repo, to: parentDir)
            try requireCurrentLoad(generation)
        }

        // CPU-only load — fast (~130ms), makes the app usable immediately
        setPreparingStatus(.loadingModels(
            language: language,
            backend: .cpu,
            detail: "Loading Core ML bundles",
            percent: 92
        ))
        try await loadModels(language, computeUnits: .cpuOnly, generation: generation)
        modelBackend = .cpu
        setReadyStatus()

        // Reload with Neural Engine in background — better inference performance
        aneUpgradeTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.upgradeModelsToNeuralEngine(language, generation: generation)
        }
    }

    private static let downloadTrackingItems = [
        "Preprocessor.mlmodelc/coremldata.bin",
        "Encoder.mlmodelc/coremldata.bin",
        "Decoder.mlmodelc/coremldata.bin",
        "JointDecision.mlmodelc/coremldata.bin",
        "parakeet_vocab.json",
    ]

    private static func countCompleted(items: [String], in directory: URL) -> Int {
        let fm = FileManager.default
        return items.reduce(0) { count, item in
            let path = directory.appendingPathComponent(item)
            return count + (fm.fileExists(atPath: path.path) ? 1 : 0)
        }
    }

    private func loadModels(_ language: SttLanguage, computeUnits: MLComputeUnits, generation: Int) async throws {
        let dir = Self.modelsDirectory(for: language)
        let version = language.modelVersion
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        logger.info("Loading ASR models (version: \(version), computeUnits: \(computeUnits))...")
        let loadedModels = try await AsrModels.load(from: dir, configuration: config, version: version)
        let newRecognizer = AsrManager()
        try await newRecognizer.loadModels(loadedModels)

        try requireCurrentLoad(generation)
        recognizer = newRecognizer
        logger.info("ASR models loaded")
    }

    private func upgradeModelsToNeuralEngine(_ language: SttLanguage, generation: Int) async {
        do {
            try await loadModels(language, computeUnits: .cpuAndNeuralEngine, generation: generation)
            modelBackend = .neuralEngine
            logger.info("Upgraded to ANE models")
        } catch is CancellationError {
            // The language changed, so its own load schedules the next upgrade.
        } catch {
            logger.error("ANE model load failed, continuing with CPU: \(error)")
        }
    }

    // MARK: - Capture session

    private func stopCapturing(reason: CaptureStopReason) {
        guard isCurrentlyCapturing else { return }
        isCurrentlyCapturing = false
        clamshellCheckTask?.cancel()
        clamshellCheckTask = nil

        stopRecorder()
        if let batch = drainCapturedAudioForFinalization(reason: reason) {
            startFinalization(batch)
        }
    }

    private func startRecorder() throws {
        guard let device = AudioDeviceMonitor.getDefaultInputDevice(),
              let deviceUID = AudioDeviceMonitor.getDeviceUID(device.id) else {
            throw SttError.microphoneUnavailable
        }

        let newRecorder = MicrophoneRecorder()
        try newRecorder.start(deviceUID: deviceUID)
        recorder = newRecorder
        currentDeviceId = device.id
        logger.info("Capturing on device: \"\(device.name)\"")
    }

    private func stopRecorder() {
        capturedSamples += recorder?.stop() ?? []
        recorder = nil
        currentDeviceId = nil
    }

    func commitTranscription(_ finalText: String) async {
        guard !finalText.isEmpty else {
            logger.info("No text recognized in this session")
            return
        }

        do {
            try environment.typeTextAtCursor(finalText)
        } catch {
            let pendingTranscript = PendingTranscript(
                text: finalText,
                failureReason: Self.pendingTranscriptFailureReason(for: error)
            )
            setPendingTranscript(pendingTranscript)
            _ = refreshPermissionState()
            logger.error("Failed to type transcription: \(error)")
        }
    }

    private static func pendingTranscriptFailureReason(for error: Error) -> String {
        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription {
            return description
        }

        return error.localizedDescription
    }

    // MARK: - Device change handling

    private func handleDeviceChange(_ deviceId: AudioDeviceID) async {
        guard currentStatus.hasLoadedModels else {
            logger.info("Device change ignored — not ready (id: \(deviceId))")
            return
        }
        guard deviceId != currentDeviceId else {
            logger.info("Device change deduplicated — same device (id: \(deviceId), current: \(currentDeviceId ?? 0))")
            return
        }
        if let device = AudioDeviceMonitor.getDefaultInputDevice() {
            logger.info(
                "Device change: \"\(device.name)\" (id:\(device.id), transport:\(device.transport), alive:\(device.isAlive)) — capturing:\(isCurrentlyCapturing)"
            )
        }
        if isCurrentlyCapturing {
            await restartCaptureSession()
        }
    }

    private func handleCaptureRuntimeError() async {
        guard currentStatus.hasLoadedModels else { return }
        logger.error("Capture session reported a runtime error")
        if isCurrentlyCapturing {
            await restartCaptureSession()
        }
    }

    // MARK: - Clamshell fallback

    private func switchAwayFromBuiltInIfClamshell() {
        guard AudioDeviceMonitor.isClamshellClosed(),
              let current = AudioDeviceMonitor.getDefaultInputDevice(),
              current.transport == "BuiltIn",
              let external = AudioDeviceMonitor.bestExternalInputDevice() else { return }
        AudioDeviceMonitor.setDefaultInputDevice(external.id)
        logger.info("Clamshell closed — switched from \"\(current.name)\" to \"\(external.name)\"")
    }

    private func startClamshellCheck() {
        clamshellCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                guard await self.isCurrentlyCapturing else { return }
                await self.switchAwayFromBuiltInIfClamshell()
            }
        }
    }

    private func restartCaptureSession() async {
        guard !isRestarting else {
            logger.info("Restart skipped — already restarting")
            return
        }
        guard isCurrentlyCapturing else {
            logger.info("Restart skipped — capture is no longer active")
            return
        }
        isRestarting = true
        defer { isRestarting = false }

        logger.info("Restarting capture session...")
        stopRecorder()

        // A microphone that just connected can need a moment before it opens.
        for attempt in 1...Self.restartAttempts {
            try? await Task.sleep(for: .milliseconds(attempt == 1 ? 100 : 300))
            guard isCurrentlyCapturing, recorder == nil else {
                logger.info("Restart aborted — capture was stopped during delay")
                return
            }

            do {
                try startRecorder()
                return
            } catch {
                logger.error("Failed to restart capture session (attempt \(attempt)): \(error)")
            }
        }

        feedbackSoundPlayer.play(.captureRejected)
        stopCapturing(reason: .userStop)
        _ = refreshPermissionState()
    }

    private func drainCapturedAudioForFinalization(reason: CaptureStopReason) -> FinalizedCaptureBatch? {
        let samples = capturedSamples
        capturedSamples = []

        guard reason.finalizesTranscript else {
            logger.info("Discarded \(samples.count) captured samples during \(reason.description)")
            return nil
        }
        guard !samples.isEmpty else {
            logger.error("No audio captured in this session")
            feedbackSoundPlayer.play(.captureRejected)
            return nil
        }

        return FinalizedCaptureBatch(samples: samples, recognizer: recognizer, backend: modelBackend)
    }

    /// Batches are typed in the order they were recorded, and a new capture can start while one is pending.
    private func startFinalization(_ batch: FinalizedCaptureBatch) {
        let previous = finalizationTask
        finalizationTask = Task(priority: .userInitiated) {
            await previous?.value
            await self.processFinalization(batch)
        }
    }

    private func processFinalization(_ batch: FinalizedCaptureBatch) async {
        let durationSeconds = Double(batch.samples.count) / Double(Self.sampleRate)
        logger.info(
            "Transcribing captured batch: \(batch.samples.count) samples (~\(String(format: "%.2f", durationSeconds))s) on \(batch.backend.displayName)"
        )

        do {
            let finalText = try await transcribe(batch)
            logger.info("ASR batch returned \(finalText.count) chars")
            await commitTranscription(finalText)
        } catch {
            logger.error("Batch transcription failed during user stop: \(error)")
            feedbackSoundPlayer.play(.captureRejected)
        }
    }

    private func transcribe(_ batch: FinalizedCaptureBatch) async throws -> String {
        // The recognizer rejects anything shorter than one second.
        let padding = max(0, Self.sampleRate - batch.samples.count)
        let samples = batch.samples + [Float](repeating: 0, count: padding)

        if let transcribeCapturedSamples = environment.transcribeCapturedSamples {
            return try await transcribeCapturedSamples(samples)
        }
        guard let recognizer = batch.recognizer else {
            throw SttError.modelsNotLoaded
        }
        return try await recognizer.transcribe(samples, source: .microphone).text
    }

    #if DEBUG
    func appendCapturedSamplesForTesting(_ samples: [Float]) {
        capturedSamples.append(contentsOf: samples)
    }

    func finalizeCapturedAudioForTesting(reason: CaptureStopReason) async {
        guard let finalizedBatch = drainCapturedAudioForFinalization(reason: reason) else { return }
        await processFinalization(finalizedBatch)
    }

    #endif
}

enum SttError: LocalizedError {
    case modelsNotLoaded
    case microphoneUnavailable

    var errorDescription: String? {
        switch self {
        case .modelsNotLoaded:
            "Speech models are not loaded."
        case .microphoneUnavailable:
            "No microphone is available."
        }
    }
}
