import AppKit
import Logging

@MainActor
final class SettingsViewController: NSViewController {
    static let contentWidth: CGFloat = 400
    private static let inset: CGFloat = 20
    private static let rowInset: CGFloat = 14
    private static let rowHeight: CGFloat = 46
    private static let activePermissionRefreshInterval: Duration = .milliseconds(500)
    private static let idlePermissionRefreshInterval: Duration = .seconds(2)

    var onConfigChanged: ((SttConfig) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?

    private let sttActor: SttActor
    private let updater: AppUpdater?
    private let logger = Logger(label: "com.wixfi.stt.settings")
    private var observers: [Task<Void, Never>] = []
    private var permissionRefreshTask: Task<Void, Never>?
    private var hideAccessTask: Task<Void, Never>?

    private var config: SttConfig
    private var status = SttStatus.idle
    private var permissions: PermissionSnapshot?
    private var isListening = false
    private var untypedText: String?
    private var isOnScreen = false
    private var shownMoment: AppMoment?

    private let content = NSStackView()
    private let wave: VoiceWaveView
    private let headline = NSStackView()
    private let microphoneRow = AccessRow(title: "Microphone", purpose: "Hears your voice")
    private let accessibilityRow = AccessRow(title: "Accessibility", purpose: "Types the text for you")
    private lazy var accessCard = makeCard([microphoneRow, accessibilityRow])
    private let untypedLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var untypedCard = makeCard([makeUntypedRow()])
    private lazy var copyButton = NSButton(title: "Copy", target: self, action: #selector(copyUntypedText))
    private let triggerRecorder: TriggerRecorderView
    private let languageControl = NSSegmentedControl(
        labels: [SttLanguage.english, .multilingual].map(\.displayName),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let loginSwitch = NSSwitch()
    private let loginNote = SettingsViewController.makeNote("Allow itsSTT in System Settings")
    private let updateSwitch = NSSwitch()
    private let versionLabel = SettingsViewController.makeNote("")
    private let updateButton = NSButton(title: "", target: nil, action: nil)
    private let saveErrorLabel = SettingsViewController.makeNote("")

    init(sttActor: SttActor, initialConfig: SttConfig = SttConfig.load(), updater: AppUpdater? = nil) {
        self.sttActor = sttActor
        self.updater = updater
        self.config = initialConfig
        self.wave = VoiceWaveView(voiceLevel: sttActor.voiceLevel)
        self.triggerRecorder = TriggerRecorderView(initialTriggers: initialConfig.triggers)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        observers.forEach { $0.cancel() }
        permissionRefreshTask?.cancel()
        hideAccessTask?.cancel()
    }

    // MARK: - Layout

    override func loadView() {
        let background = NSBox()
        background.boxType = .custom
        background.borderWidth = 0
        background.cornerRadius = 0
        background.fillColor = Palette.canvas
        background.contentViewMargins = .zero
        view = background

        headline.spacing = 5
        headline.setHuggingPriority(.required, for: .horizontal)
        // As high as a key, so that the window keeps its height when the words change.
        headline.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true

        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 12
        content.edgeInsets = NSEdgeInsets(top: 30, left: Self.inset, bottom: 14, right: Self.inset)
        content.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(content)
        let bottom = content.bottomAnchor.constraint(equalTo: background.bottomAnchor)
        // While the window changes its height, the content keeps its own.
        bottom.priority = .defaultLow
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            content.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            bottom,
        ])

        setupControls()
        let rows = [
            wave,
            headline,
            accessCard,
            untypedCard,
            makeCard([
                makeRow("Shortcut", control: triggerRecorder),
                makeRow("Language", control: languageControl),
            ]),
            saveErrorLabel,
            makeCard([
                makeRow("Open at login", note: loginNote, control: loginSwitch),
                updater == nil ? nil : makeRow("Update automatically", control: updateSwitch),
            ].compactMap { $0 }),
            makeFooter(),
        ]
        rows.forEach(content.addArrangedSubview)
        for row in rows where row !== headline {
            row.widthAnchor.constraint(equalToConstant: Self.contentWidth - Self.inset * 2).isActive = true
        }
        content.setCustomSpacing(4, after: wave)
        content.setCustomSpacing(26, after: headline)

        accessCard.isHidden = true
        untypedCard.isHidden = true
        saveErrorLabel.isHidden = true
        renderMoment()
        renderLogin()
        renderUpdates()
    }

    private func setupControls() {
        microphoneRow.button.target = self
        microphoneRow.button.action = #selector(allowMicrophone)
        accessibilityRow.button.target = self
        accessibilityRow.button.action = #selector(allowAccessibility)

        triggerRecorder.onTriggerChanged = { [weak self] in self?.triggersChanged() }
        triggerRecorder.onRecordingChanged = { [weak self] in self?.onRecordingChanged?($0) }

        languageControl.selectedSegment = config.language == .english ? 0 : 1
        languageControl.target = self
        languageControl.action = #selector(languageChanged)
        languageControl.setAccessibilityLabel("Language")
        languageControl.setToolTip("The most accurate for English", forSegment: 0)
        languageControl.setToolTip("Recognizes 25 European languages by itself", forSegment: 1)

        for (control, label, action) in [
            (loginSwitch, "Open at login", #selector(loginChanged)),
            (updateSwitch, "Update automatically", #selector(autoUpdateChanged)),
        ] {
            control.controlSize = .small
            control.target = self
            control.action = action
            control.setAccessibilityLabel(label)
        }
        saveErrorLabel.textColor = Palette.problem
    }

    private func makeCard(_ rows: [NSView]) -> NSBox {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = NSBox()
                line.boxType = .custom
                line.borderWidth = 0
                line.fillColor = Palette.hairline
                line.heightAnchor.constraint(equalToConstant: 1).isActive = true
                stack.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -Self.rowInset * 2).isActive = true
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 12
        card.borderWidth = 1
        card.borderColor = Palette.hairline
        card.fillColor = Palette.surface
        card.contentViewMargins = .zero
        card.contentView = stack
        return card
    }

    private func makeRow(_ title: String, note: NSTextField? = nil, control: NSView) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13)
        label.textColor = Palette.ink
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let text = NSStackView(views: [label] + (note.map { [$0] } ?? []))
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        let row = NSStackView()
        row.addView(text, in: .leading)
        row.addView(control, in: .trailing)
        row.edgeInsets = NSEdgeInsets(top: 10, left: Self.rowInset, bottom: 10, right: Self.rowInset)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.rowHeight).isActive = true
        return row
    }

    private func makeUntypedRow() -> NSView {
        let title = NSTextField(labelWithString: "This text wasn’t typed")
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = Palette.ink
        untypedLabel.font = .systemFont(ofSize: 13)
        untypedLabel.textColor = Palette.muted
        untypedLabel.isSelectable = true
        untypedLabel.maximumNumberOfLines = 6
        untypedLabel.cell?.truncatesLastVisibleLine = true

        copyButton.bezelColor = .controlAccentColor
        let buttons = NSStackView(views: [copyButton, NSButton(title: "Delete", target: self, action: #selector(deleteUntypedText))])
        let row = NSStackView(views: [title, untypedLabel, buttons])
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 6
        row.setCustomSpacing(12, after: untypedLabel)
        row.edgeInsets = NSEdgeInsets(top: 13, left: Self.rowInset, bottom: 13, right: Self.rowInset)
        untypedLabel.preferredMaxLayoutWidth = Self.contentWidth - (Self.inset + Self.rowInset) * 2
        return row
    }

    private func makeFooter() -> NSView {
        updateButton.target = self
        updateButton.action = #selector(updateAction)
        updateButton.controlSize = .small
        updateButton.isHidden = true
        let footer = NSStackView()
        footer.addView(versionLabel, in: .leading)
        footer.addView(updateButton, in: .trailing)
        footer.edgeInsets = NSEdgeInsets(top: 0, left: Self.rowInset, bottom: 0, right: Self.rowInset)
        footer.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return footer
    }

    private static func makeNote(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = Palette.muted
        label.isSelectable = false
        return label
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        observers = [
            observe({ await $0.statusUpdates() }) { $0.status = $1 },
            observe({ await $0.permissionUpdates() }) { $0.apply($1) },
            observe({ await $0.listeningUpdates() }) { $0.isListening = $1 },
            observe({ await $0.pendingTranscriptUpdates() }) { $0.showUntypedText($1?.text) },
        ]
        refreshPermissionsRepeatedly()
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification, object: nil
        )
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        isOnScreen = true
        renderLogin()
        wave.replay()
        refreshPermissionsRepeatedly()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        isOnScreen = false
    }

    @objc private func windowBecameKey() {
        renderLogin()
        Task { await sttActor.refreshPermissionState() }
    }

    private func observe<Value: Sendable>(
        _ updates: @escaping @Sendable (SttActor) async -> AsyncStream<Value>,
        apply: @escaping @MainActor (SettingsViewController, Value) -> Void
    ) -> Task<Void, Never> {
        Task { [weak self, sttActor] in
            for await value in await updates(sttActor) {
                guard let self, !Task.isCancelled else { return }
                apply(self, value)
                renderMoment()
            }
        }
    }

    private func refreshPermissionsRepeatedly() {
        permissionRefreshTask?.cancel()
        permissionRefreshTask = Task { [weak self, sttActor] in
            while !Task.isCancelled {
                let permissions = await sttActor.refreshPermissionState()

                // Missing permissions are granted in System Settings, often after this window is closed.
                guard self?.isOnScreen == true || permissions.requiresAttention else { return }

                try? await Task.sleep(for: permissions.requiresAttention
                    ? Self.activePermissionRefreshInterval
                    : Self.idlePermissionRefreshInterval)
            }
        }
    }

    // MARK: - Rendering

    private func renderMoment() {
        let moment = AppMoment(
            status: status,
            // Until the first answer, nothing is known to be missing.
            permissions: permissions ?? PermissionSnapshot(microphone: .granted, accessibility: .granted),
            triggers: config.triggers,
            isListening: isListening
        )
        guard moment != shownMoment else { return }
        let onlyPercentChanged = if case (.downloading, .downloading) = (shownMoment, moment) { true } else { false }
        shownMoment = moment
        wave.show(moment)

        let phrase = moment.phrase
        if !onlyPercentChanged { headline.fade() }
        headline.arrangedSubviews.forEach { $0.removeFromSuperview() }
        headline.addArrangedSubview(makeHeadlineLabel(phrase.lead, isProblem: { if case .failed = moment { true } else { false } }()))
        if let shortcut = phrase.shortcut {
            headline.addArrangedSubview(KeyView(text: shortcut, fontSize: 13))
            headline.addArrangedSubview(makeHeadlineLabel(phrase.tail))
        }
        headline.setAccessibilityLabel(moment.text)
        fitWindow()
    }

    private func makeHeadlineLabel(_ text: String, isProblem: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        label.textColor = isProblem ? Palette.problem : Palette.ink
        label.alignment = .center
        label.isSelectable = isProblem
        label.preferredMaxLayoutWidth = Self.contentWidth - Self.inset * 4
        return label
    }

    private func apply(_ newPermissions: PermissionSnapshot) {
        let previous = permissions
        permissions = newPermissions
        microphoneRow.show(newPermissions.microphone)
        accessibilityRow.show(newPermissions.accessibility)

        hideAccessTask?.cancel()
        if newPermissions.requiresAttention {
            reveal(accessCard, true)
        } else if previous?.requiresAttention == true {
            // The check marks stay long enough to be seen.
            hideAccessTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                guard !Task.isCancelled, let self else { return }
                reveal(accessCard, false)
            }
        }
    }

    private func showUntypedText(_ text: String?) {
        untypedText = text
        if let text { untypedLabel.stringValue = text }
        copyButton.title = "Copy"
        reveal(untypedCard, text != nil)
    }

    private func renderLogin() {
        loginSwitch.isEnabled = LaunchAtLogin.isAvailable
        loginSwitch.state = LaunchAtLogin.isOn ? .on : .off
        reveal(loginNote, LaunchAtLogin.needsApproval)
    }

    func renderUpdates() {
        let version = AppAboutPanel.options()[.applicationVersion] as? String ?? ""
        let state = updater?.state ?? .idle
        versionLabel.stringValue = state.statusText(currentVersion: version)
        versionLabel.toolTip = state.failure
        versionLabel.textColor = state.failure == nil ? Palette.muted : Palette.problem
        guard let updater else { return }

        updateSwitch.state = updater.installsAutomatically ? .on : .off
        updateButton.superview?.fade()
        updateButton.isHidden = state.actionTitle == nil
        updateButton.isBordered = state.canInstall
        updateButton.bezelColor = state.canInstall ? .controlAccentColor : nil
        updateButton.contentTintColor = state.canInstall ? nil : .controlAccentColor
        updateButton.title = state.actionTitle ?? ""
    }

    // MARK: - Window height

    private func reveal(_ part: NSView, _ isShown: Bool) {
        guard part.isHidden == isShown else { return }
        content.fade()
        part.isHidden = !isShown
        fitWindow()
    }

    private func fitWindow() {
        guard isViewLoaded, let window = view.window else { return }
        content.layoutSubtreeIfNeeded()
        let height = ceil(content.fittingSize.height)
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: height))
        guard abs(frame.height - window.frame.height) > 1 else { return }
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        let isAnimated = window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = isAnimated ? 0.28 : 0
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            window.animator().setFrame(frame, display: true)
        }
    }

    // MARK: - Actions

    @objc private func allowMicrophone() {
        if permissions?.microphone == .denied {
            openPrivacySettings("Privacy_Microphone")
        } else {
            Task { await sttActor.requestMicrophonePermission() }
        }
    }

    @objc private func allowAccessibility() {
        if permissions?.accessibility == .denied {
            openPrivacySettings("Privacy_Accessibility")
        } else {
            Task { await sttActor.promptAccessibilityPermission() }
        }
    }

    private func openPrivacySettings(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copyUntypedText() {
        guard let untypedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(untypedText, forType: .string)
        copyButton.title = "Copied"
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copyButton.title = "Copy"
        }
    }

    @objc private func deleteUntypedText() {
        Task { await sttActor.dismissPendingTranscript() }
    }

    @objc private func loginChanged() {
        LaunchAtLogin.set(loginSwitch.state == .on)
        renderLogin()
        if LaunchAtLogin.needsApproval { LaunchAtLogin.openApproval() }
    }

    @objc private func autoUpdateChanged() {
        updater?.setInstallsAutomatically(updateSwitch.state == .on)
    }

    @objc private func updateAction() {
        guard let updater else { return }
        if updater.state.canInstall {
            updater.install()
        } else {
            updater.check()
        }
    }

    @objc private func languageChanged() {
        var changed = config
        changed.language = languageControl.selectedSegment == 0 ? .english : .multilingual
        save(changed)
    }

    private func triggersChanged() {
        var changed = config
        changed.triggers = triggerRecorder.triggers
        save(changed)
    }

    private func save(_ changed: SttConfig) {
        do {
            try changed.save()
            config = changed
            reveal(saveErrorLabel, false)
            renderMoment()
            onConfigChanged?(changed)
        } catch {
            logger.error("Failed to save settings: \(error)")
            languageControl.selectedSegment = config.language == .english ? 0 : 1
            triggerRecorder.setTriggers(config.triggers)
            saveErrorLabel.stringValue = error.localizedDescription
            reveal(saveErrorLabel, true)
        }
    }
}

/// Something macOS has to allow, and what itsSTT needs it for.
@MainActor
private final class AccessRow: NSStackView {
    let button = NSButton(title: "Allow", target: nil, action: nil)
    private let check = NSImageView()

    init(title: String, purpose: String) {
        super.init(frame: .zero)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.textColor = Palette.ink
        let purposeLabel = NSTextField(labelWithString: purpose)
        purposeLabel.font = .systemFont(ofSize: 11)
        purposeLabel.textColor = Palette.muted
        let text = NSStackView(views: [titleLabel, purposeLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Allowed")?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        check.contentTintColor = Palette.granted
        check.isHidden = true
        button.bezelColor = .controlAccentColor
        button.setAccessibilityLabel("Allow \(title)")

        addView(text, in: .leading)
        addView(button, in: .trailing)
        addView(check, in: .trailing)
        edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        heightAnchor.constraint(equalToConstant: 54).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: PermissionState) {
        button.title = state == .denied ? "Open Settings" : "Allow"
        let isGranted = state == .granted
        guard check.isHidden == isGranted else { return }
        fade()
        button.isHidden = isGranted
        check.isHidden = !isGranted
        if isGranted { check.addSymbolEffect(.bounce) }
    }
}
