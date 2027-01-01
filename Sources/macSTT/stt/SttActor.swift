@preconcurrency import AVFoundation
import Accelerate
import CoreAudio
@preconcurrency import CoreML
@preconcurrency import FluidAudio
import Foundation
import Logging
import Synchronization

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
        case .multilingual: .parakeetV3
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
    case microphoneLost
    case permissionLost
    case shutdown
    case languageSwitch

    var finalizesTranscript: Bool {
        self == .userStop || self == .microphoneLost
    }

    var description: String {
        switch self {
        case .userStop:
            "user stop"
        case .microphoneLost:
            "microphone lost"
        case .permissionLost:
            "permission lost"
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

/// Starting a sound can block for tens of milliseconds, so it never runs on the capture queue.
private final class FeedbackSoundPlayer: @unchecked Sendable {
    private let logger = Logger(label: "com.wixfi.stt.sound-feedback")
    private let queue = DispatchQueue(label: "com.wixfi.stt.sound", qos: .userInteractive)
    // Touched only on `queue`.
    private var players: [FeedbackSound: AVAudioPlayer] = [:]

    func prepare() {
        queue.async { FeedbackSound.allCases.forEach { _ = self.player(for: $0) } }
    }

    func play(_ sound: FeedbackSound) {
        queue.async {
            guard let player = self.player(for: sound) else { return }
            player.stop()
            player.currentTime = 0
            if !player.play() {
                self.logger.error("\(sound.rawValue) feedback sound did not play")
            }
        }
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

/// 16 kHz mono audio that knows when it was heard, so a recording can end at the key press
/// even when the press is handled later.
struct HeardAudio: Sendable {
    static let sampleRate = 16_000

    private(set) var samples: [Float] = []
    private(set) var start: DispatchTime?
    private(set) var end: DispatchTime?

    mutating func append(_ newSamples: UnsafeBufferPointer<Float>, heardAt time: DispatchTime) {
        samples.append(contentsOf: newSamples)
        start = start ?? time
        end = time + Double(newSamples.count) / Double(Self.sampleRate)
    }

    /// RMS of the loudest 50 ms, in dB relative to full scale.
    static func loudness(of samples: [Float]) -> Double {
        let window = sampleRate / 20
        let loudest = stride(from: 0, to: samples.count, by: window)
            .map { vDSP.rootMeanSquare(samples[$0..<min($0 + window, samples.count)]) }
            .max() ?? 0
        return 20 * log10(Double(max(loudest, 1e-6)))
    }

    /// The recognizer hears one of these words in a few seconds of room noise, which an accidental double
    /// press records. Any other word is real speech, even when it is this quiet.
    static func isInvented(_ text: String, from samples: [Float]) -> Bool {
        let inventedWords: Set = ["yeah", "okay", "mm", "mm-hmm", "hmm", "uh", "um"]
        return inventedWords.contains(text.lowercased().trimmingCharacters(in: .punctuationCharacters))
            && samples.count < 4 * sampleRate
            && loudness(of: samples) < -45
    }

    /// Drops everything heard after `cutoff` and returns how many seconds that was.
    mutating func trim(after cutoff: DispatchTime) -> Double {
        guard let end, end > cutoff else { return 0 }
        let excess = min(samples.count, Int((end.seconds(since: cutoff) * Double(Self.sampleRate)).rounded()))
        samples.removeLast(excess)
        self.end = cutoff
        return Double(excess) / Double(Self.sampleRate)
    }
}

extension DispatchTime {
    func seconds(since earlier: DispatchTime) -> Double {
        (Double(uptimeNanoseconds) - Double(earlier.uptimeNanoseconds)) / 1e9
    }

    func milliseconds(since earlier: DispatchTime) -> Int {
        Int((seconds(since: earlier) * 1000).rounded())
    }
}

/// How loud the voice is right now, from 0 to 1. Written by the microphone, read by whatever draws it.
final class VoiceLevel: Sendable {
    private let level = Mutex<Float>(0)

    var current: Float { level.withLock { $0 } }

    func hear(_ samples: UnsafeBufferPointer<Float>) {
        let decibels = 20 * log10(max(vDSP.rootMeanSquare(samples), 1e-6))
        level.withLock { $0 = min(max((decibels + 55) / 40, 0), 1) }
    }

    func reset() {
        level.withLock { $0 = 0 }
    }
}

/// Records one microphone. Opening a session takes longer than starting it, so a recorder is made ahead of
/// time and reused. A stopped session does not use the microphone.
///
/// AVAudioEngine is avoided on purpose: its input node runs on a private aggregate of the microphone and
/// the speakers, which starts slower and crashed CoreAudio's IO thread on stop.
private final class MicrophoneRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let tailTimeout: TimeInterval = 0.5

    let device: AudioDeviceMonitor.DeviceInfo
    // Touched only by the actor that owns the recorder.
    private(set) var isRecording = false

    private let level: VoiceLevel
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.wixfi.stt.microphone", qos: .userInteractive)
    private let arrival = NSCondition()
    // Guarded by `arrival`.
    private var heard = HeardAudio()
    private var startedAt = DispatchTime.now()

    init(device: AudioDeviceMonitor.DeviceInfo, level: VoiceLevel) throws {
        self.device = device
        self.level = level
        super.init()

        guard let deviceUID = AudioDeviceMonitor.getDeviceUID(device.id),
              let captureDevice = AVCaptureDevice(uniqueID: deviceUID) else {
            throw SttError.microphoneUnavailable
        }

        let input = try AVCaptureDeviceInput(device: captureDevice)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: HeardAudio.sampleRate,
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
    }

    func start() throws {
        arrival.withLock {
            heard = HeardAudio()
            startedAt = .now()
        }
        session.startRunning()
        guard session.isRunning else {
            throw SttError.microphoneUnavailable
        }
        isRecording = true
    }

    /// Audio arrives a buffer after it was heard, so this first waits for everything up to `cutoff`.
    func stop(at cutoff: DispatchTime?) -> HeardAudio {
        if let cutoff {
            let deadline = Date(timeIntervalSinceNow: Self.tailTimeout)
            arrival.withLock {
                while heard.end.map({ $0 < cutoff }) ?? true, arrival.wait(until: deadline) {}
            }
        }
        session.stopRunning()
        isRecording = false
        queue.sync {}
        level.reset()
        return arrival.withLock { heard }
    }

    /// Seconds since the microphone last delivered anything.
    var silentFor: Double {
        arrival.withLock { DispatchTime.now().seconds(since: heard.end ?? startedAt) }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let hostClock = CMClockGetHostTimeClock()
        let heardAt = CMSyncConvertTime(
            sampleBuffer.presentationTimeStamp,
            from: session.synchronizationClock ?? hostClock,
            to: hostClock
        )
        guard heardAt.isNumeric else { return }
        let time = DispatchTime(uptimeNanoseconds: UInt64(max(0, heardAt.seconds) * 1e9))

        try? sampleBuffer.dataBuffer?.withContiguousStorage { bytes in
            let samples = bytes.bindMemory(to: Float.self)
            arrival.withLock {
                heard.append(samples, heardAt: time)
                arrival.broadcast()
            }
            level.hear(samples)
        }
    }
}

/// Runs on its own high-priority queue, so a busy Mac or a busy main thread cannot delay a capture.
actor SttActor {
    private static let restartAttempts = 6
    private static let silentMicrophoneLimit = 4.0

    private struct FinalizedCaptureBatch: Sendable {
        let samples: [Float]
        // Holds the recognizer it was recorded for, so a model swap cannot change it mid-transcription.
        let recognizer: AsrManager?
        let backend: SttModelBackend
        let stoppedAt: DispatchTime
    }

    private nonisolated let queue = DispatchSerialQueue(label: "com.wixfi.stt.capture", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    nonisolated let voiceLevel = VoiceLevel()

    private let logger = Logger(label: "com.wixfi.stt.stt")
    private let monitor: AudioDeviceMonitor
    private let feedbackSoundPlayer = FeedbackSoundPlayer()
    private let environment: SttEnvironment

    private var recorder: MicrophoneRecorder?
    private var recognizer: AsrManager?
    private var language: SttLanguage

    private var monitorTask: Task<Void, Never>?
    private var notificationTask: Task<Void, Never>?
    private var captureWatchTask: Task<Void, Never>?
    private var loadTask: Task<Void, Error>?
    private var loadGeneration = 0
    private var aneUpgradeTask: Task<Void, Never>?
    private var finalizationTask: Task<Void, Never>?

    var currentStatus: SttStatus { status.value }
    var currentPermissions: PermissionSnapshot { permissions.value }
    var currentPendingTranscript: PendingTranscript? { pendingTranscript.value }

    private var status = Broadcast(SttStatus.idle)
    private var permissions: Broadcast<PermissionSnapshot>
    private var pendingTranscript: Broadcast<PendingTranscript?>
    private var listening = Broadcast(false)
    private(set) var isCurrentlyCapturing = false {
        didSet { if isCurrentlyCapturing != oldValue { listening.send(isCurrentlyCapturing) } }
    }
    private var isRestarting = false
    private var modelBackend: SttModelBackend = .cpu
    private var capturedSamples: [Float] = []
    private var captureStartedAt = DispatchTime.now()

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
    func listeningUpdates() -> AsyncStream<Bool> { listening.subscribe() }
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

        logger.info(
            "Permissions changed: mic=\(snapshot.microphone.rawValue) ax=\(snapshot.accessibility.rawValue)"
        )
        permissions.send(snapshot)
        prepareRecorder()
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
        guard !currentStatus.canStartCapture else { return }
        guard !currentStatus.isPreparing else { return }
        _ = refreshPermissionState()
        feedbackSoundPlayer.prepare()

        prepareRecorder()

        monitorTask = Task { [weak self] in
            guard let self else { return }
            for await deviceId in self.monitor.deviceChanges {
                await self.handleDeviceChange(deviceId)
            }
        }
        notificationTask = Task { [weak self] in
            let errors = NotificationCenter.default
                .notifications(named: AVCaptureSession.runtimeErrorNotification)
                .map { "\($0.userInfo?[AVCaptureSessionErrorKey] ?? "unknown")" }
            for await error in errors {
                guard let self else { return }
                await self.handleCaptureRuntimeError(error)
            }
        }
        do {
            try await monitor.startMonitoring()
        } catch {
            logger.error("Microphone changes will not be noticed: \(error)")
        }

        do {
            try await downloadAndLoadWithProgress()
        } catch is CancellationError {
            // A language switch replaced this load and now owns the status.
        } catch {
            handleLoadFailure(error)
        }
    }

    /// Takes the time of the press from the trigger thread, so nothing that happens later can move the
    /// boundaries of the recording.
    nonisolated func handleTrigger(pressedAt: DispatchTime, onBlocked: @escaping @Sendable () -> Void) {
        queue.async {
            let result = self.assumeIsolated { $0.toggleCapture(pressedAt: pressedAt) }
            if result == .blockedByPermissions { onBlocked() }
        }
    }

    func toggleCapture(pressedAt: DispatchTime = .now()) -> CaptureToggleResult {
        if isCurrentlyCapturing {
            stopCapturing(reason: .userStop, at: pressedAt)
            return .stopped
        }

        switch beginCapture(pressedAt: pressedAt) {
        case .started:
            return .started
        case .blockedByPermissions:
            return .blockedByPermissions
        case .ignored:
            return .ignored
        }
    }

    func beginCapture(pressedAt: DispatchTime = .now()) -> CaptureAttemptResult {
        let handledAt = DispatchTime.now()
        // Asking macOS for permissions can be slow, so a start trusts the last answer and checks it afterwards.
        guard permissions.value.allGranted || refreshPermissionState().allGranted else {
            logger.warning(
                "Capture blocked, permissions missing: mic=\(currentPermissions.microphone.rawValue) ax=\(currentPermissions.accessibility.rawValue)"
            )
            feedbackSoundPlayer.play(.captureRejected)
            return .blockedByPermissions
        }

        guard currentStatus.canStartCapture else {
            logger.warning("Capture ignored, models not ready: \(currentStatus)")
            feedbackSoundPlayer.play(.captureRejected)
            return .ignored
        }
        guard !isCurrentlyCapturing else { return .ignored }

        feedbackSoundPlayer.play(.captureStarted)
        capturedSamples.removeAll(keepingCapacity: true)
        switchAwayFromBuiltInIfClamshell()

        do {
            try startRecorder()
        } catch {
            logger.error("Failed to start capture: \(error)")
            feedbackSoundPlayer.play(.captureRejected)
            return refreshPermissionState().allGranted ? .ignored : .blockedByPermissions
        }

        isCurrentlyCapturing = true
        captureStartedAt = pressedAt
        startCaptureWatch()
        logger.info(
            "Capture started: handled \(handledAt.milliseconds(since: pressedAt)) ms after press, microphone open at \(DispatchTime.now().milliseconds(since: pressedAt)) ms, load \(Self.systemLoad())"
        )

        guard refreshPermissionState().allGranted else {
            stopCapturing(reason: .permissionLost)
            feedbackSoundPlayer.play(.captureRejected)
            return .blockedByPermissions
        }
        return .started
    }

    private static func systemLoad() -> String {
        var load = 0.0
        getloadavg(&load, 1)
        return String(format: "%.1f", load)
    }

    /// Sleep can leave an open session stale, so the next capture gets a new one.
    func handleWake() async {
        if isCurrentlyCapturing {
            await restartCaptureSession()
        } else {
            recorder = nil
            prepareRecorder()
        }
    }

    /// Returns once no dictation is in progress and its text has been typed.
    func waitUntilIdle() async {
        while isCurrentlyCapturing {
            try? await Task.sleep(for: .milliseconds(500))
        }
        await finalizationTask?.value
    }

    func shutdown() async {
        loadGeneration += 1
        stopCapturing(reason: .shutdown)
        await finalizationTask?.value

        aneUpgradeTask?.cancel()
        aneUpgradeTask = nil
        monitorTask?.cancel()
        notificationTask?.cancel()
        monitorTask = nil
        notificationTask = nil

        recognizer = nil
        recorder = nil
        await monitor.stopMonitoring()

        status.finish()
        permissions.finish()
        pendingTranscript.finish()
        listening.finish()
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
            handleLoadFailure(error)
            throw error
        }

        if wasCapturing {
            _ = beginCapture()
        }
    }

    // MARK: - Model management

    /// A download usually fails because the Mac is offline, so it repeats until it succeeds or another load
    /// replaces it. Files that are complete but do not load will not load next time either.
    private func handleLoadFailure(_ error: Error, attempt: Int = 1) {
        guard !AsrModels.modelsExist(at: Self.modelsDirectory(for: language), version: language.modelVersion) else {
            setStatus(.error("The speech model did not load. Restart macSTT to try again."))
            logger.error("Model load failed: \(error)")
            return
        }

        setStatus(.error("\(error.localizedDescription) Trying again…"))
        let delay = min(15 * attempt, 60)
        logger.error("Model download failed (attempt \(attempt)), next attempt in \(delay) s: \(error)")
        let generation = loadGeneration
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.retryLoad(generation: generation, attempt: attempt + 1)
        }
    }

    private func retryLoad(generation: Int, attempt: Int) async {
        guard generation == loadGeneration else { return }
        do {
            try await downloadAndLoadWithProgress()
        } catch is CancellationError {
            // Another load owns the status now.
        } catch {
            handleLoadFailure(error, attempt: attempt)
        }
    }

    /// Ready as soon as the model runs on the CPU. The faster Neural Engine version replaces it silently.
    private func downloadAndLoadWithProgress() async throws {
        loadGeneration += 1
        let generation = loadGeneration
        let language = language
        let superseded = loadTask
        superseded?.cancel()
        setPreparingStatus(.checkingModelCache)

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

        if !AsrModels.modelsExist(at: dir, version: version) {
            let startedAt = DispatchTime.now()
            logger.info("Downloading the \(language.rawValue) model")
            setPreparingStatus(.downloadingModels(percent: 0))

            // The library counts the download as the first half of its progress.
            try await ModelHub.download(
                language.repo,
                to: dir.deletingLastPathComponent(),
                variant: version == .v3 ? ParakeetEncoderPrecision.int8.rawValue : nil
            ) { [weak self] progress in
                let percent = Int(min(progress.fractionCompleted * 2, 1) * 100)
                self?.reportDownloadProgress(percent, of: language, generation: generation)
            }
            try requireCurrentLoad(generation)
            logger.info("Downloaded the \(language.rawValue) model in \(Self.formatted(startedAt)) s")
        }

        // CPU-only load — fast (~130ms), makes the app usable immediately
        setPreparingStatus(.loadingModels)
        try await loadModels(language, computeUnits: .cpuOnly, generation: generation)
        setReadyStatus()

        // Reload with Neural Engine in background — better inference performance
        aneUpgradeTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.upgradeModelsToNeuralEngine(language, generation: generation)
        }
    }

    private nonisolated func reportDownloadProgress(_ percent: Int, of language: SttLanguage, generation: Int) {
        queue.async {
            self.assumeIsolated { actor in
                guard generation == actor.loadGeneration,
                      case .preparing(.downloadingModels(let shown)) = actor.currentStatus,
                      percent > shown else { return }
                actor.setPreparingStatus(.downloadingModels(percent: percent))
            }
        }
    }

    private static func formatted(_ startedAt: DispatchTime) -> String {
        String(format: "%.1f", DispatchTime.now().seconds(since: startedAt))
    }

    private func loadModels(_ language: SttLanguage, computeUnits: MLComputeUnits, generation: Int) async throws {
        let dir = Self.modelsDirectory(for: language)
        let version = language.modelVersion
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        let startedAt = DispatchTime.now()
        let loadedModels = try await AsrModels.load(from: dir, configuration: config, version: version)
        let newRecognizer = AsrManager(models: loadedModels)

        try requireCurrentLoad(generation)
        recognizer = newRecognizer
        modelBackend = computeUnits == .cpuOnly ? .cpu : .neuralEngine
        logger.info(
            "Loaded the \(language.rawValue) model on \(modelBackend.displayName) in \(Self.formatted(startedAt)) s"
        )
    }

    private func upgradeModelsToNeuralEngine(_ language: SttLanguage, generation: Int) async {
        do {
            try await loadModels(language, computeUnits: .cpuAndNeuralEngine, generation: generation)
        } catch is CancellationError {
            // The language changed, so its own load schedules the next upgrade.
        } catch {
            logger.error("ANE model load failed, continuing with CPU: \(error)")
        }
    }

    // MARK: - Capture session

    private func stopCapturing(reason: CaptureStopReason, at pressedAt: DispatchTime? = nil) {
        guard isCurrentlyCapturing else { return }
        let handledAt = DispatchTime.now()
        let stoppedAt = pressedAt ?? handledAt
        isCurrentlyCapturing = false
        captureWatchTask?.cancel()
        captureWatchTask = nil

        stopRecorder(at: stoppedAt)
        logger.info(
            "Capture stopped (\(reason.description)): handled \(handledAt.milliseconds(since: stoppedAt)) ms after press, closed at \(DispatchTime.now().milliseconds(since: stoppedAt)) ms"
        )
        if let batch = drainCapturedAudioForFinalization(reason: reason, stoppedAt: stoppedAt) {
            startFinalization(batch)
        }
        prepareRecorder()
    }

    /// Opens the default microphone without using it, so the next capture starts right away.
    private func prepareRecorder() {
        guard !isCurrentlyCapturing, currentPermissions.microphone == .granted else { return }
        do {
            _ = try currentRecorder()
        } catch {
            logger.warning("No microphone ready for the next capture: \(error)")
        }
    }

    private func currentRecorder() throws -> MicrophoneRecorder {
        guard let device = AudioDeviceMonitor.getDefaultInputDevice() else {
            recorder = nil
            throw SttError.microphoneUnavailable
        }
        if let recorder, recorder.device.id == device.id {
            return recorder
        }

        recorder = nil
        let newRecorder = try MicrophoneRecorder(device: device, level: voiceLevel)
        recorder = newRecorder
        logger.info("Microphone ready: \"\(device.name)\" (\(device.transport))")
        return newRecorder
    }

    private func startRecorder() throws {
        do {
            try currentRecorder().start()
        } catch {
            logger.warning("Microphone did not start, opening it again: \(error)")
            recorder = nil
            try currentRecorder().start()
        }
    }

    private func stopRecorder(at cutoff: DispatchTime? = nil) {
        guard let recorder, recorder.isRecording else { return }
        var heard = recorder.stop(at: cutoff)
        let trimmed = cutoff.map { heard.trim(after: $0) } ?? 0
        let firstAudio = heard.start.map { "\($0.milliseconds(since: captureStartedAt)) ms after press" } ?? "never"
        logger.info(
            "Recorded \(String(format: "%.2f", Double(heard.samples.count) / Double(HeardAudio.sampleRate))) s from \"\(recorder.device.name)\": first audio \(firstAudio), trimmed \(Int(trimmed * 1000)) ms"
        )
        capturedSamples += heard.samples
        if heard.start == nil {
            // The session may be stale, so the next capture must not reuse it.
            self.recorder = nil
        }
    }

    func commitTranscription(_ finalText: String) async {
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
        guard deviceId != recorder?.device.id else { return }
        logger.info("Default microphone changed, capturing: \(isCurrentlyCapturing)")
        if isCurrentlyCapturing {
            await restartCaptureSession()
        } else {
            prepareRecorder()
        }
    }

    private func handleCaptureRuntimeError(_ error: String) async {
        logger.error("Capture session reported a runtime error: \(error)")
        if isCurrentlyCapturing {
            await restartCaptureSession()
        } else {
            recorder = nil
            prepareRecorder()
        }
    }

    // MARK: - Capture watch

    private func switchAwayFromBuiltInIfClamshell() {
        guard AudioDeviceMonitor.isClamshellClosed(),
              let current = AudioDeviceMonitor.getDefaultInputDevice(),
              current.transport == "BuiltIn",
              let external = AudioDeviceMonitor.bestExternalInputDevice() else { return }
        AudioDeviceMonitor.setDefaultInputDevice(external.id)
        logger.info("Clamshell closed — switched from \"\(current.name)\" to \"\(external.name)\"")
    }

    private func startCaptureWatch() {
        captureWatchTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                await self.checkRunningCapture()
            }
        }
    }

    private func checkRunningCapture() async {
        guard isCurrentlyCapturing else { return }
        switchAwayFromBuiltInIfClamshell()
        if let recorder, recorder.isRecording, recorder.silentFor > Self.silentMicrophoneLimit {
            logger.error("\"\(recorder.device.name)\" stopped delivering audio")
            await restartCaptureSession()
        }
    }

    private func restartCaptureSession() async {
        guard !isRestarting else {
            return
        }
        guard isCurrentlyCapturing else { return }
        isRestarting = true
        defer { isRestarting = false }

        logger.info("Restarting capture session")
        stopRecorder()
        recorder = nil

        // A microphone that just connected can need a moment before it opens.
        for attempt in 1...Self.restartAttempts {
            try? await Task.sleep(for: .milliseconds(attempt == 1 ? 100 : 300))
            guard isCurrentlyCapturing, recorder?.isRecording != true else {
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
        stopCapturing(reason: .microphoneLost)
        _ = refreshPermissionState()
    }

    private func drainCapturedAudioForFinalization(
        reason: CaptureStopReason,
        stoppedAt: DispatchTime
    ) -> FinalizedCaptureBatch? {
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

        return FinalizedCaptureBatch(
            samples: samples,
            recognizer: recognizer,
            backend: modelBackend,
            stoppedAt: stoppedAt
        )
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
        let startedAt = DispatchTime.now()
        let audio = String(
            format: "%.2f s of audio, loudness %.0f dB",
            Double(batch.samples.count) / Double(HeardAudio.sampleRate),
            HeardAudio.loudness(of: batch.samples)
        )

        do {
            let finalText = try await transcribe(batch)
            let transcribedAt = DispatchTime.now()
            guard !finalText.isEmpty, !HeardAudio.isInvented(finalText, from: batch.samples) else {
                logger.info("Nothing was said in \(audio)")
                feedbackSoundPlayer.play(.captureRejected)
                return
            }
            await commitTranscription(finalText)
            logger.info(
                "Transcribed \(audio), on \(batch.backend.displayName) in \(transcribedAt.milliseconds(since: startedAt)) ms: \(finalText.count) characters, done \(DispatchTime.now().milliseconds(since: batch.stoppedAt)) ms after stop"
            )
        } catch {
            logger.error("Transcription failed for \(audio): \(error)")
            feedbackSoundPlayer.play(.captureRejected)
        }
    }

    private func transcribe(_ batch: FinalizedCaptureBatch) async throws -> String {
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: HeardAudio.sampleRate)
        let padding = max(0, minimum - batch.samples.count)
        let samples = batch.samples + [Float](repeating: 0, count: padding)

        if let transcribeCapturedSamples = environment.transcribeCapturedSamples {
            return try await transcribeCapturedSamples(samples)
        }
        guard let recognizer = batch.recognizer else {
            throw SttError.modelsNotLoaded
        }
        var decoderState = TdtDecoderState.make(decoderLayers: await recognizer.decoderLayerCount)
        return try await recognizer.transcribe(samples, decoderState: &decoderState).text
    }

    #if DEBUG
    func appendCapturedSamplesForTesting(_ samples: [Float]) {
        capturedSamples.append(contentsOf: samples)
    }

    func finalizeCapturedAudioForTesting(reason: CaptureStopReason) async {
        guard let finalizedBatch = drainCapturedAudioForFinalization(reason: reason, stoppedAt: .now()) else { return }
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
